//! Wine `WINE REGISTRY Version 2` parser, emitter, and `Software\` eligible-vendor
//! diff/replay — byte-for-byte aligned with Android's `WineRegistry.kt` (`load_keys`
//! and `save_subkeys`) so game registry saves transfer seamlessly across Android,
//! macOS, and Linux prefixes.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io;
use std::path::Path;

pub const MAGIC: &str = "WINE REGISTRY Version 2";
pub const REG_USER: &str = "user.reg";
pub const REG_SYSTEM: &str = "system.reg";

const WRAP_COLUMN: usize = 76;
const REG_NONE: u32 = 0;
const REG_SZ: u32 = 1;
const REG_EXPAND_SZ: u32 = 2;
const REG_BINARY: u32 = 3;
const REG_DWORD: u32 = 4;
const REG_MULTI_SZ: u32 = 7;

/// `dump_strW` control-char escape table: index = ASCII 0..31, `.` = octal fallback.
const C_ESCAPES: &[u8; 32] = b".......abtnvfr.............e....";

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

/// Typed Wine registry value: `reg_type` is `REG_*`, `data` is raw bytes
/// (UTF-16LE with NUL terminator for string types, 4-byte LE for `REG_DWORD`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistryValue {
    pub reg_type: u32,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NamedValue {
    /// Original-case value name (UTF-16 code units preserved); empty is `@=`.
    pub name: Vec<u16>,
    pub value: RegistryValue,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RegistrySection {
    pub components: Vec<Vec<u16>>,
    pub stamp: Option<u64>,
    pub options: Vec<String>,
    /// Preserves insertion order while matching value names case-insensitively.
    pub value_order: Vec<String>,
    pub values: HashMap<String, NamedValue>,
}

impl RegistrySection {
    pub fn new(components: Vec<Vec<u16>>, stamp: Option<u64>) -> Self {
        Self {
            components,
            stamp,
            options: Vec::new(),
            value_order: Vec::new(),
            values: HashMap::new(),
        }
    }

    pub fn key(&self) -> String {
        normalize_u16(&self.components)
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

    pub fn put(&mut self, name: Vec<u16>, value: RegistryValue) {
        let lower = utf16_lowercase(&name);
        if let Some(existing) = self.values.get_mut(&lower) {
            existing.value = value;
        } else {
            self.value_order.push(lower.clone());
            self.values.insert(lower, NamedValue { name, value });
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

fn utf16_to_lossy_string(units: &[u16]) -> String {
    String::from_utf16_lossy(units)
}

fn utf16_lowercase(units: &[u16]) -> String {
    // Matches Kotlin Char.lowercase() on BMP UTF-16 code units.
    let mut out = String::with_capacity(units.len());
    for &u in units {
        if let Some(c) = char::from_u32(u as u32) {
            for lc in c.to_lowercase() {
                out.push(lc);
            }
        } else {
            out.push_str(&format!("\\u{u:04x}"));
        }
    }
    out
}

pub fn normalize_u16(components: &[Vec<u16>]) -> String {
    components
        .iter()
        .map(|c| utf16_lowercase(c))
        .collect::<Vec<_>>()
        .join("\\")
}

fn eq_ascii_ignore_case_u16(units: &[u16], ascii: &str) -> bool {
    if units.len() != ascii.len() {
        return false;
    }
    units
        .iter()
        .zip(ascii.bytes())
        .all(|(&u, b)| u < 128 && (u as u8).eq_ignore_ascii_case(&b))
}

/// Exact parity with Android `WineRegistry.isEligible`:
/// Allows `Software\<vendor>\...` and `Software\Wow6432Node\<vendor>\...`,
/// excluding OS/Wine/runtime-owned vendors (`Wine`, `Classes`, `Policies`,
/// `Clients`, `ODBC`, `Mono`, `Khronos`, and `Microsoft` except
/// `Microsoft\Microsoft Games`).
pub fn is_eligible_u16(components: &[Vec<u16>]) -> bool {
    let Some(first) = components.first() else {
        return false;
    };
    if !eq_ascii_ignore_case_u16(first, "Software") {
        return false;
    }
    let rest = if components
        .get(1)
        .map_or(false, |c| eq_ascii_ignore_case_u16(c, "Wow6432Node"))
    {
        &components[2..]
    } else {
        &components[1..]
    };
    let Some(vendor) = rest.first() else {
        return false;
    };
    let lower = utf16_lowercase(vendor);
    if lower == "microsoft" {
        return rest
            .get(1)
            .map_or(false, |c| eq_ascii_ignore_case_u16(c, "Microsoft Games"));
    }
    !EXCLUDED_VENDORS.contains(&lower.as_str())
}

pub fn is_eligible(components: &[String]) -> bool {
    let u16s: Vec<Vec<u16>> = components.iter().map(|s| s.encode_utf16().collect()).collect();
    is_eligible_u16(&u16s)
}

fn is_c_space(b: u8) -> bool {
    b == b' ' || (0x09..=0x0D).contains(&b)
}

fn skip_space(s: &str, mut from: usize) -> usize {
    let bytes = s.as_bytes();
    while from < bytes.len() && is_c_space(bytes[from]) {
        from += 1;
    }
    from
}

fn hex_val(b: u8) -> Option<u32> {
    match b {
        b'0'..=b'9' => Some((b - b'0') as u32),
        b'a'..=b'f' => Some((b - b'a' + 10) as u32),
        b'A'..=b'F' => Some((b - b'A' + 10) as u32),
        _ => None,
    }
}

fn is_hex_u16(u: u16) -> bool {
    u < 128 && hex_val(u as u8).is_some()
}

/// `strtoul(s, &end, 16)`: skips leading C whitespace, saturates at u64::MAX.
fn strtoul_hex(s: &str, from: usize) -> (u64, usize) {
    let bytes = s.as_bytes();
    let mut p = skip_space(s, from);
    if p >= bytes.len() || hex_val(bytes[p]).is_none() {
        return (0, from);
    }
    let mut v: u64 = 0;
    while p < bytes.len() {
        let Some(d) = hex_val(bytes[p]) else {
            break;
        };
        v = if v > (u64::MAX >> 4) {
            u64::MAX
        } else {
            (v << 4) | (d as u64)
        };
        p += 1;
    }
    (v, p)
}

/// `parse_strW`: decodes Wine registry string from `from` up to `end`, returning
/// UTF-16 code units and the byte offset immediately after `end`.
fn parse_str_w(s: &str, from: usize, end: u8) -> Option<(Vec<u16>, usize)> {
    let bytes = s.as_bytes();
    let mut out: Vec<u16> = Vec::new();
    let mut p = from;
    while p < bytes.len() && bytes[p] != end {
        if bytes[p] == b'\\' {
            p += 1;
            if p >= bytes.len() {
                break;
            }
            let esc = bytes[p];
            p += 1;
            if esc != b'.' {
                if let Some(code) = C_ESCAPES.iter().position(|&x| x == esc) {
                    out.push(code as u16);
                    continue;
                }
            }
            if esc == b'x' {
                let start = p;
                let mut v: u32 = 0;
                while p < bytes.len() && p - start < 4 {
                    let Some(d) = hex_val(bytes[p]) else {
                        break;
                    };
                    v = (v << 4) | d;
                    p += 1;
                }
                if p > start {
                    out.push(v as u16);
                } else {
                    out.push(b'x' as u16);
                }
            } else if (b'0'..=b'7').contains(&esc) {
                let start = p;
                let mut v: u32 = (esc - b'0') as u32;
                while p < bytes.len() && p - start < 2 && (b'0'..=b'7').contains(&bytes[p]) {
                    v = (v << 3) | ((bytes[p] - b'0') as u32);
                    p += 1;
                }
                out.push(v as u16);
            } else if esc < 0x80 {
                out.push(esc as u16);
            } else {
                // Non-ASCII char after backslash stands for itself.
                let tail = &s[p - 1..];
                let ch = tail.chars().next()?;
                let mut buf = [0u16; 2];
                out.extend_from_slice(ch.encode_utf16(&mut buf));
                p = (p - 1) + ch.len_utf8();
            }
        } else if bytes[p] < 0x80 {
            out.push(bytes[p] as u16);
            p += 1;
        } else {
            let tail = &s[p..];
            let ch = tail.chars().next()?;
            let mut buf = [0u16; 2];
            out.extend_from_slice(ch.encode_utf16(&mut buf));
            p += ch.len_utf8();
        }
    }
    if p < bytes.len() {
        Some((out, p + 1))
    } else {
        None
    }
}

fn utf16le_encode_nul(units: &[u16]) -> Vec<u8> {
    let mut data = Vec::with_capacity((units.len() + 1) * 2);
    for &u in units {
        data.extend_from_slice(&u.to_le_bytes());
    }
    data.extend_from_slice(&0u16.to_le_bytes());
    data
}

fn utf16le_decode(data: &[u8], byte_len: usize) -> Vec<u16> {
    let mut out = Vec::with_capacity(byte_len / 2);
    for i in (0..byte_len).step_by(2) {
        out.push(u16::from_le_bytes([data[i], data[i + 1]]));
    }
    out
}

fn parse_key_line(line: &str) -> Option<(Vec<Vec<u16>>, Option<u64>)> {
    let (decoded, end) = parse_str_w(line, 1, b']')?;
    let from = skip_space(line, end);
    let digits: String = line[from..]
        .chars()
        .take_while(|c| c.is_ascii_digit())
        .collect();
    let stamp = digits.parse::<u64>().ok();
    let mut components: Vec<Vec<u16>> = Vec::new();
    let mut cur: Vec<u16> = Vec::new();
    for u in decoded {
        if u == b'\\' as u16 {
            components.push(std::mem::take(&mut cur));
        } else {
            cur.push(u);
        }
    }
    components.push(cur);
    Some((components, stamp))
}

fn parse_hex(lines: &[&str], idx: &mut usize, first: &str, mut p: usize) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let mut line = first;
    loop {
        let bytes = line.as_bytes();
        while p < bytes.len() && hex_val(bytes[p]).is_some() {
            let (byte, end) = strtoul_hex(line, p);
            if byte > 0xFF {
                return None;
            }
            out.push(byte as u8);
            p = skip_space(line, end);
            if p < bytes.len() && bytes[p] == b',' {
                p = skip_space(line, p + 1);
            }
        }
        p = skip_space(line, p);
        if p == bytes.len() {
            return Some(out);
        }
        if bytes[p] != b'\\' {
            return None;
        }
        if *idx >= lines.len() {
            return None;
        }
        line = lines[*idx];
        *idx += 1;
        p = skip_space(line, 0);
    }
}

fn parse_data(lines: &[&str], idx: &mut usize, line: &str, p: usize) -> Option<RegistryValue> {
    const STRING_TAGS: &[(&str, u32)] = &[
        ("\"", REG_SZ),
        ("str:\"", REG_SZ),
        ("str(2):\"", REG_EXPAND_SZ),
        ("str(7):\"", REG_MULTI_SZ),
    ];
    let rest = &line[p..];
    for &(tag, reg_type) in STRING_TAGS {
        if rest.starts_with(tag) {
            let (units, _) = parse_str_w(line, p + tag.len(), b'"')?;
            return Some(RegistryValue {
                reg_type,
                data: utf16le_encode_nul(&units),
            });
        }
    }
    if rest.starts_with("hex:") {
        let data = parse_hex(lines, idx, line, p + 4)?;
        return Some(RegistryValue {
            reg_type: REG_BINARY,
            data,
        });
    }
    if rest.starts_with("dword:") {
        let (v, _) = strtoul_hex(line, p + 6);
        let dword = v as u32;
        return Some(RegistryValue {
            reg_type: REG_DWORD,
            data: dword.to_le_bytes().to_vec(),
        });
    }
    if rest.starts_with("hex(") {
        let (ty, end) = strtoul_hex(line, p + 4);
        if !line[end..].starts_with("):") {
            return None;
        }
        let data = parse_hex(lines, idx, line, end + 2)?;
        return Some(RegistryValue {
            reg_type: ty as u32,
            data,
        });
    }
    None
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
        let line = &raw[skip_space(raw, 0)..];
        let first = line.as_bytes().first().copied();
        match first {
            None | Some(b';') => {
                if !seen_section {
                    preamble.push(raw.to_string());
                }
            }
            Some(b'[') => {
                seen_section = true;
                if let Some((components, stamp)) = parse_key_line(line) {
                    let norm = normalize_u16(&components);
                    sections_map.entry(norm.clone()).or_insert_with(|| {
                        section_order.push(norm.clone());
                        RegistrySection::new(components, stamp)
                    });
                    current_key = Some(norm);
                } else {
                    current_key = None;
                }
            }
            Some(b'#') => {
                if let Some(ref key) = current_key {
                    if let Some(sec) = sections_map.get_mut(key) {
                        sec.add_option(line.to_string());
                    }
                } else if !seen_section {
                    preamble.push(raw.to_string());
                }
            }
            Some(b'@') | Some(b'"') => {
                let Some(ref key) = current_key else {
                    continue;
                };
                let (name, after_name) = if line.as_bytes()[0] == b'@' {
                    (Vec::new(), 1usize)
                } else if let Some(parsed) = parse_str_w(line, 1, b'"') {
                    parsed
                } else {
                    continue;
                };
                let mut p = skip_space(line, after_name);
                if line.as_bytes().get(p).copied() != Some(b'=') {
                    continue;
                }
                p = skip_space(line, p + 1);
                let val = parse_data(&lines, &mut i, line, p).unwrap_or(RegistryValue {
                    reg_type: REG_NONE,
                    data: Vec::new(),
                });
                if let Some(sec) = sections_map.get_mut(key) {
                    sec.put(name, val);
                }
            }
            _ => {}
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

/// `dump_strW`: exact parity with `WineRegistry.kt:330-342` and Wine `save_subkeys`.
fn dump_str_w(out: &mut String, units: &[u16], escape: &[u8]) {
    for i in 0..units.len() {
        let code = units[i];
        let next = units.get(i + 1).copied().unwrap_or(b' ' as u16);
        if code > 127 {
            if is_hex_u16(next) {
                out.push_str(&format!("\\x{code:04x}"));
            } else {
                out.push_str(&format!("\\x{code:x}"));
            }
        } else if code < 32 && C_ESCAPES[code as usize] != b'.' {
            out.push('\\');
            out.push(C_ESCAPES[code as usize] as char);
        } else if code < 32 {
            if (b'0' as u16..=b'7' as u16).contains(&next) {
                out.push_str(&format!("\\{code:03o}"));
            } else {
                out.push_str(&format!("\\{code:o}"));
            }
        } else {
            let b = code as u8;
            if b == b'\\' || escape.contains(&b) {
                out.push('\\');
            }
            out.push(b as char);
        }
    }
}

fn dump_value(out: &mut String, named: &NamedValue) {
    let line_start = out.len();
    if named.name.is_empty() {
        out.push_str("@=");
    } else {
        out.push('"');
        dump_str_w(out, &named.name, b"\"");
        out.push_str("\"=");
    }
    let reg_type = named.value.reg_type;
    let data = &named.value.data;
    let terminated = data.len() >= 2
        && data.len() % 2 == 0
        && data[data.len() - 1] == 0
        && data[data.len() - 2] == 0;
    if matches!(reg_type, REG_SZ | REG_EXPAND_SZ | REG_MULTI_SZ) && terminated {
        if reg_type != REG_SZ {
            out.push_str(&format!("str({reg_type:x}):"));
        }
        out.push('"');
        let units = utf16le_decode(data, data.len() - 2);
        dump_str_w(out, &units, b"\"");
        out.push_str("\"\n");
        return;
    }
    if reg_type == REG_DWORD && data.len() == 4 {
        let dword = u32::from_le_bytes([data[0], data[1], data[2], data[3]]);
        out.push_str(&format!("dword:{dword:08x}\n"));
        return;
    }
    if reg_type == REG_BINARY {
        out.push_str("hex:");
    } else {
        out.push_str(&format!("hex({reg_type:x}):"));
    }
    let mut count = out.len() - line_start;
    for (i, &b) in data.iter().enumerate() {
        out.push_str(&format!("{b:02x}"));
        count += 2;
        if i + 1 < data.len() {
            out.push(',');
            count += 1;
            if count > WRAP_COLUMN {
                out.push_str("\\\n  ");
                count = 2;
            }
        }
    }
    out.push('\n');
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
            dump_str_w(&mut out, comp, b"[]");
        }
        out.push(']');
        if let Some(stamp) = sec.stamp {
            out.push(' ');
            out.push_str(&stamp.to_string());
        }
        out.push('\n');
        for opt in &sec.options {
            out.push_str(opt);
            out.push('\n');
        }
        for key in &sec.value_order {
            if let Some(val) = sec.values.get(key) {
                dump_value(&mut out, val);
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
        .filter(|s| is_eligible_u16(&s.components))
        .collect();
    Ok(RegistryPatch { sections })
}

/// Diffs `current` against a template `baseline` using typed `(reg_type, data)`
/// semantic equality (matching Android `WineRegistry.diff`).
pub fn diff_against_template(template: &RegistryFile, current: &RegistryFile) -> RegistryPatch {
    let base_map: HashMap<String, &RegistrySection> =
        template.sections.iter().map(|s| (s.key(), s)).collect();
    let mut out = Vec::new();
    for sec in &current.sections {
        if !is_eligible_u16(&sec.components) {
            continue;
        }
        let key = sec.key();
        match base_map.get(&key) {
            None => out.push(sec.clone()),
            Some(base_sec) => {
                let mut diff_sec = RegistrySection::new(sec.components.clone(), sec.stamp);
                diff_sec.options = sec.options.clone();
                for vk in &sec.value_order {
                    if let Some(v) = sec.values.get(vk) {
                        let same = base_sec
                            .values
                            .get(vk)
                            .map_or(false, |bv| bv.value == v.value);
                        if !same {
                            diff_sec.put(v.name.clone(), v.value.clone());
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
        .filter(|s| is_eligible_u16(&s.components))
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
        if !is_eligible_u16(&psec.components) {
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
                    existing.put(v.name.clone(), v.value.clone());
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

#[allow(dead_code)]
fn _keep_lossy_helper_visible(u: &[u16]) -> String {
    utf16_to_lossy_string(u)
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
\"Flags\"=dword:0000002A
\"Label\"=str:\"same\"
";
        let current_txt = "\
WINE REGISTRY Version 2
;; All keys relative to \\\\User\\\\S-1-5-21

[Software\\\\Wine\\\\Mac Driver] 1700000001
\"AllowSetGamma\"=\"Y\"

[Software\\\\MyStudio\\\\MyGame] 1700000001
\"Volume\"=dword:00000064
\"Flags\"=dword:0000002a
\"Label\"=\"same\"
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
        // Semantically identical DWORD case / str:"same" vs "same" must NOT diff!
        assert!(!emitted.contains("Flags"));
        assert!(!emitted.contains("Label"));

        let parsed_patch = parse_eligible_patch(&emitted).unwrap();
        let replayed = apply_patch(&tpl, &parsed_patch);
        let final_txt = emit(&replayed);
        assert!(final_txt.contains("\"AllowSetGamma\"=\"N\""));
        assert!(final_txt.contains("\"SaveSlot\"=\"slot7\""));
        assert!(final_txt.contains("\"Volume\"=dword:00000064"));
        assert!(final_txt.contains("NewVendor"));
    }

    #[test]
    fn preserves_wine_unicode_control_escapes_and_continued_hex_byte_for_byte() {
        let input = "\
WINE REGISTRY Version 2

[Software\\\\Studio\\\\Caf\\xe9] 1700000001
\"Title\"=\"\\x4e2d\\x6587\\nLine2\\t\\a\\0010\\x00e9a\"
\"Expand\"=str(2):\"%APPDATA%\\\\Game\"
\"Multi\"=str(7):\"a\\0b\\0\"
\"Blob\"=hex:00,01,02,03,04,05,06,07,08,09,0a,0b,0c,0d,0e,0f,10,11,12,13,14,15,\\
  16,17,18,19,1a,1b,1c,1d,1e,1f
\"Custom\"=hex(b):01,02,03,04,05,06,07,08
";
        let parsed = parse(input).unwrap();
        let reemitted = emit(&parsed);
        assert_eq!(reemitted, input);
    }
}
