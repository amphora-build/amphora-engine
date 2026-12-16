//! Wine `WINE REGISTRY Version 2` parser, emitter, and `Software\` eligible-vendor
//! diff/replay — byte-aligned with Android's `WineRegistry.kt` so game registry
//! saves transfer seamlessly across Android, macOS, and Linux prefixes.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io;
use std::path::Path;

pub const MAGIC: &str = "WINE REGISTRY Version 2";
pub const REG_USER: &str = "user.reg";
pub const REG_SYSTEM: &str = "system.reg";

const EXCLUDED_VENDORS: &[&str] = &[
    "wine", "classes", "policies", "clients", "odbc", "mono", "khronos",
];

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct PrefixRegistrySnapshot {
    pub user_reg: Option<String>,
    pub system_reg: Option<String>,
}

impl PrefixRegistrySnapshot {
    pub fn is_empty(&self) -> bool {
        self.user_reg.as_deref().map_or(true, |s| s.trim().is_empty())
            && self
                .system_reg
                .as_deref()
                .map_or(true, |s| s.trim().is_empty())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistryValue {
    /// Original-case value name; empty string represents the default `@=` value.
    pub name: String,
    /// Raw Wine registry value text (from right of `=`, including any continuation lines).
    pub raw_rhs: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistrySection {
    pub components: Vec<String>,
    pub stamp: Option<String>,
    pub options: Vec<String>,
    /// Preserves insertion order while matching value names case-insensitively.
    pub value_order: Vec<String>,
    pub values: HashMap<String, RegistryValue>,
}

impl RegistrySection {
    pub fn new(components: Vec<String>, stamp: Option<String>) -> Self {
        Self {
            components,
            stamp,
            options: Vec::new(),
            value_order: Vec::new(),
            values: HashMap::new(),
        }
    }

    pub fn key(&self) -> String {
        normalize(&self.components)
    }

    pub fn add_option(&mut self, line: String) {
        let kind = ["#time=", "#class=", "#link"]
            .into_iter()
            .find(|k| line.starts_with(k));
        if kind == Some("#class=") {
            self.options.retain(|o| !o.starts_with("#class="));
        }
        let exists = self.options.iter().any(|o| match kind {
            Some(k) => o.starts_with(k),
            None => o == &line,
        });
        if !exists {
            self.options.push(line);
        }
    }

    pub fn put(&mut self, name: String, raw_rhs: String) {
        let lower = name.to_ascii_lowercase();
        if let Some(existing) = self.values.get_mut(&lower) {
            existing.raw_rhs = raw_rhs;
        } else {
            self.value_order.push(lower.clone());
            self.values.insert(lower, RegistryValue { name, raw_rhs });
        }
    }
}

#[derive(Debug, Clone)]
pub struct RegistryFile {
    pub preamble: Vec<String>,
    pub sections: Vec<RegistrySection>,
}

#[derive(Debug, Clone)]
pub struct RegistryPatch {
    pub sections: Vec<RegistrySection>,
}

impl RegistryPatch {
    pub fn is_empty(&self) -> bool {
        self.sections.is_empty()
    }
}

pub fn normalize(components: &[String]) -> String {
    components
        .iter()
        .map(|c| c.to_ascii_lowercase())
        .collect::<Vec<_>>()
        .join("\\")
}

/// Exact parity with Android `WineRegistry.isEligible`:
/// Allows `Software\<vendor>\...` and `Software\Wow6432Node\<vendor>\...`,
/// excluding OS/Wine/runtime-owned vendors (`Wine`, `Classes`, `Policies`,
/// `Clients`, `ODBC`, `Mono`, `Khronos`, and `Microsoft` except
/// `Microsoft\Microsoft Games`).
pub fn is_eligible(components: &[String]) -> bool {
    let Some(first) = components.first() else {
        return false;
    };
    if !first.eq_ignore_ascii_case("Software") {
        return false;
    }
    let rest = if components
        .get(1)
        .map_or(false, |c| c.eq_ignore_ascii_case("Wow6432Node"))
    {
        &components[2..]
    } else {
        &components[1..]
    };
    let Some(vendor) = rest.first() else {
        return false;
    };
    let lower = vendor.to_ascii_lowercase();
    if lower == "microsoft" {
        return rest
            .get(1)
            .map_or(false, |c| c.eq_ignore_ascii_case("Microsoft Games"));
    }
    !EXCLUDED_VENDORS.contains(&lower.as_str())
}

pub fn parse(text: &str) -> io::Result<RegistryFile> {
    let lines: Vec<&str> = text
        .strip_suffix('\n')
        .unwrap_or(text)
        .split('\n')
        .map(|l| l.strip_suffix('\r').unwrap_or(l))
        .collect();
    if lines.first().copied() != Some(MAGIC) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "not a WINE REGISTRY Version 2 file",
        ));
    }

    let mut preamble = vec![MAGIC.to_string()];
    let mut section_order: Vec<String> = Vec::new();
    let mut sections_map: HashMap<String, RegistrySection> = HashMap::new();
    let mut current_key: Option<String> = None;
    let mut seen_section = false;

    let mut i = 1;
    while i < lines.len() {
        let raw = lines[i];
        i += 1;
        let line = raw.trim_start();
        if line.is_empty() || line.starts_with(';') {
            if !seen_section {
                preamble.push(raw.to_string());
            }
            continue;
        }
        if line.starts_with('[') {
            seen_section = true;
            if let Some((components, stamp)) = parse_key_line(line) {
                let norm = normalize(&components);
                sections_map
                    .entry(norm.clone())
                    .or_insert_with(|| {
                        section_order.push(norm.clone());
                        RegistrySection::new(components, stamp)
                    });
                current_key = Some(norm);
            } else {
                current_key = None;
            }
        } else if line.starts_with('#') {
            if let Some(ref key) = current_key {
                if let Some(sec) = sections_map.get_mut(key) {
                    sec.add_option(line.to_string());
                }
            } else if !seen_section {
                preamble.push(raw.to_string());
            }
        } else if line.starts_with('@') || line.starts_with('"') {
            let Some(ref key) = current_key else {
                continue;
            };
            if let Some((name, first_rhs)) = split_value_line(line) {
                let mut rhs = first_rhs.to_string();
                while rhs.trim_end().ends_with('\\') && i < lines.len() {
                    rhs.push('\n');
                    rhs.push_str(lines[i]);
                    i += 1;
                }
                if let Some(sec) = sections_map.get_mut(key) {
                    sec.put(name, rhs);
                }
            }
        }
    }

    while preamble.len() > 1 && preamble.last().map_or(false, |l| l.trim().is_empty()) {
        preamble.pop();
    }

    let sections = section_order
        .into_iter()
        .filter_map(|k| sections_map.remove(&k))
        .collect();
    Ok(RegistryFile { preamble, sections })
}

fn parse_key_line(line: &str) -> Option<(Vec<String>, Option<String>)> {
    let inner = line.strip_prefix('[')?;
    let (decoded, after_bracket) = unescape_until(inner, ']')?;
    let rest = after_bracket.trim();
    let stamp = if !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit()) {
        Some(rest.to_string())
    } else {
        None
    };
    let components: Vec<String> = decoded.split('\\').map(|s| s.to_string()).collect();
    Some((components, stamp))
}

fn split_value_line(line: &str) -> Option<(String, &str)> {
    let (name, rest) = if let Some(after_at) = line.strip_prefix('@') {
        (String::new(), after_at)
    } else {
        let inner = line.strip_prefix('"')?;
        unescape_until(inner, '"')?
    };
    let after_eq = rest.trim_start().strip_prefix('=')?;
    Some((name, after_eq.trim_start()))
}

fn unescape_until(s: &str, end: char) -> Option<(String, &str)> {
    let mut out = String::new();
    let mut chars = s.char_indices();
    while let Some((idx, c)) = chars.next() {
        if c == end {
            return Some((out, &s[idx + c.len_utf8()..]));
        }
        if c == '\\' {
            let (_, next_c) = chars.next()?;
            match next_c {
                '\\' => out.push('\\'),
                '"' => out.push('"'),
                ']' => out.push(']'),
                '[' => out.push('['),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                other => {
                    out.push('\\');
                    out.push(other);
                }
            }
        } else {
            out.push(c);
        }
    }
    None
}

fn escape_wine_str(s: &str, escape_chars: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if c == '\\' || escape_chars.contains(c) {
            out.push('\\');
            out.push(c);
        } else {
            out.push(c);
        }
    }
    out
}

pub fn emit(file: &RegistryFile) -> String {
    let mut out = String::new();
    for line in &file.preamble {
        out.push_str(line);
        out.push('\n');
    }
    for sec in &file.sections {
        out.push_str("\n[");
        for (idx, comp) in sec.components.iter().enumerate() {
            if idx > 0 {
                out.push_str("\\\\");
            }
            out.push_str(&escape_wine_str(comp, "[]"));
        }
        out.push(']');
        if let Some(ref stamp) = sec.stamp {
            out.push(' ');
            out.push_str(stamp);
        }
        out.push('\n');
        for opt in &sec.options {
            out.push_str(opt);
            out.push('\n');
        }
        for key in &sec.value_order {
            if let Some(val) = sec.values.get(key) {
                if val.name.is_empty() {
                    out.push_str("@=");
                } else {
                    out.push('"');
                    out.push_str(&escape_wine_str(&val.name, "\""));
                    out.push_str("\"=");
                }
                out.push_str(&val.raw_rhs);
                out.push('\n');
            }
        }
    }
    out
}

pub fn emit_patch(patch: &RegistryPatch) -> String {
    emit(&RegistryFile {
        preamble: vec![MAGIC.to_string()],
        sections: patch.sections.clone(),
    })
}

pub fn parse_eligible_patch(text: &str) -> io::Result<RegistryPatch> {
    let parsed = parse(text)?;
    let sections = parsed
        .sections
        .into_iter()
        .filter(|s| is_eligible(&s.components))
        .collect();
    Ok(RegistryPatch { sections })
}

/// Diffs `current` against a template `baseline` (keeping eligible sections
/// absent from `baseline`, plus any values in eligible sections that differ).
pub fn diff_against_template(template: &RegistryFile, current: &RegistryFile) -> RegistryPatch {
    let base_map: HashMap<String, &RegistrySection> =
        template.sections.iter().map(|s| (s.key(), s)).collect();
    let mut out = Vec::new();
    for sec in &current.sections {
        if !is_eligible(&sec.components) {
            continue;
        }
        let key = sec.key();
        match base_map.get(&key) {
            None => out.push(sec.clone()),
            Some(base_sec) => {
                let mut diff_sec = RegistrySection::new(sec.components.clone(), sec.stamp.clone());
                diff_sec.options = sec.options.clone();
                for vk in &sec.value_order {
                    if let Some(v) = sec.values.get(vk) {
                        let same = base_sec
                            .values
                            .get(vk)
                            .map_or(false, |bv| bv.raw_rhs == v.raw_rhs);
                        if !same {
                            diff_sec.put(v.name.clone(), v.raw_rhs.clone());
                        }
                    }
                }
                if !diff_sec.values.is_empty() {
                    out.push(diff_sec);
                }
            }
        }
    }
    RegistryPatch { sections: out }
}

/// Fallback when no template exists: export all eligible `Software\` sections.
pub fn export_all_eligible(current: &RegistryFile) -> RegistryPatch {
    let sections = current
        .sections
        .iter()
        .filter(|s| is_eligible(&s.components))
        .cloned()
        .collect();
    RegistryPatch { sections }
}

/// Merges `patch` into `target`: overwrites changed values (preserving target's
/// original name casing), merges `#class=`/`#link`, and appends missing sections.
pub fn apply_patch(target: &RegistryFile, patch: &RegistryPatch) -> RegistryFile {
    if patch.is_empty() {
        return target.clone();
    }
    let mut order: Vec<String> = Vec::new();
    let mut merged: BTreeMap<String, RegistrySection> = BTreeMap::new();
    for sec in &target.sections {
        let key = sec.key();
        order.push(key.clone());
        merged.insert(key, sec.clone());
    }
    for psec in &patch.sections {
        if !is_eligible(&psec.components) {
            continue;
        }
        let key = psec.key();
        if let Some(existing) = merged.get_mut(&key) {
            for opt in &psec.options {
                if !opt.starts_with("#time=") {
                    existing.add_option(opt.clone());
                }
            }
            for vk in &psec.value_order {
                if let Some(v) = psec.values.get(vk) {
                    existing.put(v.name.clone(), v.raw_rhs.clone());
                }
            }
        } else {
            order.push(key.clone());
            merged.insert(key, psec.clone());
        }
    }
    let mut seen = HashSet::new();
    let mut sections = Vec::with_capacity(merged.len());
    for key in order {
        if seen.insert(key.clone()) {
            if let Some(sec) = merged.remove(&key) {
                sections.push(sec);
            }
        }
    }
    RegistryFile {
        preamble: target.preamble.clone(),
        sections,
    }
}

pub fn export_prefix_registry(
    prefix_dir: &Path,
    template_dir: Option<&Path>,
) -> io::Result<PrefixRegistrySnapshot> {
    let export_one = |name: &str| -> io::Result<Option<String>> {
        let cur_path = prefix_dir.join(name);
        if !cur_path.is_file() {
            return Ok(None);
        }
        let current = parse(&fs::read_to_string(&cur_path)?)?;
        let patch = if let Some(tpl_dir) = template_dir {
            let tpl_path = tpl_dir.join(name);
            if tpl_path.is_file() {
                let tpl = parse(&fs::read_to_string(&tpl_path)?)?;
                diff_against_template(&tpl, &current)
            } else {
                export_all_eligible(&current)
            }
        } else {
            export_all_eligible(&current)
        };
        Ok(if patch.is_empty() {
            None
        } else {
            Some(emit_patch(&patch))
        })
    };

    Ok(PrefixRegistrySnapshot {
        user_reg: export_one(REG_USER)?,
        system_reg: export_one(REG_SYSTEM)?,
    })
}

pub fn import_prefix_registry(
    prefix_dir: &Path,
    snapshot: &PrefixRegistrySnapshot,
) -> io::Result<()> {
    let import_one = |name: &str, raw: Option<&str>| -> io::Result<()> {
        let Some(text) = raw else {
            return Ok(());
        };
        if text.trim().is_empty() {
            return Ok(());
        }
        let patch = parse_eligible_patch(text)?;
        if patch.is_empty() {
            return Ok(());
        }
        let live_path = prefix_dir.join(name);
        if !live_path.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                format!("prefix missing {name} at {}", live_path.display()),
            ));
        }
        let live = parse(&fs::read_to_string(&live_path)?)?;
        let merged = apply_patch(&live, &patch);
        let tmp_path = prefix_dir.join(format!(".{name}.tmp"));
        fs::write(&tmp_path, emit(&merged))?;
        fs::rename(&tmp_path, &live_path)?;
        Ok(())
    };

    import_one(REG_USER, snapshot.user_reg.as_deref())?;
    import_one(REG_SYSTEM, snapshot.system_reg.as_deref())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eligibility_matches_android_wine_registry_rules() {
        let mk = |parts: &[&str]| parts.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert!(is_eligible(&mk(&["Software", "Valve", "Steam"])));
        assert!(is_eligible(&mk(&[
            "Software",
            "Wow6432Node",
            "MyStudio",
            "Game"
        ])));
        assert!(is_eligible(&mk(&[
            "Software",
            "Microsoft",
            "Microsoft Games",
            "Halo"
        ])));
        assert!(!is_eligible(&mk(&["Software", "Wine", "Mac Driver"])));
        assert!(!is_eligible(&mk(&["Software", "Microsoft", "Windows"])));
        assert!(!is_eligible(&mk(&["Software", "Khronos", "Vulkan"])));
        assert!(!is_eligible(&mk(&["System", "CurrentControlSet"])));
    }

    #[test]
    fn diff_and_replay_roundtrip_game_keys_without_touching_wine_keys() {
        let template_txt = "\
WINE REGISTRY Version 2
;; All keys relative to \\\\User\\\\S-1-5-21

[Software\\\\Wine\\\\Mac Driver] 1700000000
\"AllowSetGamma\"=\"N\"

[Software\\\\MyStudio\\\\MyGame] 1700000000
\"Volume\"=dword:00000050
";
        let current_txt = "\
WINE REGISTRY Version 2
;; All keys relative to \\\\User\\\\S-1-5-21

[Software\\\\Wine\\\\Mac Driver] 1700000001
\"AllowSetGamma\"=\"Y\"

[Software\\\\MyStudio\\\\MyGame] 1700000001
\"Volume\"=dword:00000064
\"SaveSlot\"=\"slot7\"

[Software\\\\NewVendor\\\\SaveData] 1700000002
@=\"ok\"
";
        let tpl = parse(template_txt).unwrap();
        let cur = parse(current_txt).unwrap();
        let patch = diff_against_template(&tpl, &cur);
        assert_eq!(patch.sections.len(), 2);
        let emitted = emit_patch(&patch);
        assert!(emitted.contains("SaveSlot"));
        assert!(!emitted.contains("AllowSetGamma"));

        let parsed_patch = parse_eligible_patch(&emitted).unwrap();
        let replayed = apply_patch(&tpl, &parsed_patch);
        let final_txt = emit(&replayed);
        assert!(final_txt.contains("\"AllowSetGamma\"=\"N\""));
        assert!(final_txt.contains("\"SaveSlot\"=\"slot7\""));
        assert!(final_txt.contains("\"Volume\"=dword:00000064"));
        assert!(final_txt.contains("NewVendor"));
    }
}
