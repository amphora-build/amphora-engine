//! Unified `amphora-runtime.json` reader supporting both format 1 (Android)
//! and format 2 (macOS / future cross-platform unified manifest).

use std::fs;
use std::io;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RuntimeManifest {
    pub format: u32,
    pub target: Option<String>,
    pub name: String,
    pub loader: String,
    pub server: String,
}

impl RuntimeManifest {
    pub const FILE_NAME: &'static str = "amphora-runtime.json";

    pub fn load(runtime_dir: &Path) -> io::Result<Self> {
        let path = runtime_dir.join(Self::FILE_NAME);
        let text = fs::read_to_string(&path)?;
        Self::parse(&text)
    }

    pub fn parse(text: &str) -> io::Result<Self> {
        let format = extract_json_u32(text, "format").ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "manifest missing integer 'format'")
        })?;
        if !(1..=2).contains(&format) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported runtime manifest format: {format}"),
            ));
        }
        let name = extract_json_string(text, "name").ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "manifest missing 'name'")
        })?;
        let target = extract_json_string(text, "target");
        let loader = extract_json_string(text, "loader").unwrap_or_else(|| "bin/wine".to_string());
        let server =
            extract_json_string(text, "server").unwrap_or_else(|| "bin/wineserver".to_string());
        Ok(Self {
            format,
            target,
            name,
            loader,
            server,
        })
    }
}

pub(crate) fn extract_json_string(text: &str, key: &str) -> Option<String> {
    let needle = format!("\"{key}\"");
    let mut pos = 0;
    while let Some(idx) = text[pos..].find(&needle) {
        let after_key = pos + idx + needle.len();
        let rest = text[after_key..].trim_start();
        if let Some(after_colon) = rest.strip_prefix(':') {
            let val = after_colon.trim_start();
            if let Some(quoted) = val.strip_prefix('"') {
                return parse_json_str_body(quoted);
            }
        }
        pos = after_key;
    }
    None
}

pub(crate) fn extract_json_u32(text: &str, key: &str) -> Option<u32> {
    extract_json_u64(text, key).and_then(|v| u32::try_from(v).ok())
}

pub(crate) fn extract_json_u64(text: &str, key: &str) -> Option<u64> {
    let needle = format!("\"{key}\"");
    let mut pos = 0;
    while let Some(idx) = text[pos..].find(&needle) {
        let after_key = pos + idx + needle.len();
        let rest = text[after_key..].trim_start();
        if let Some(after_colon) = rest.strip_prefix(':') {
            let val = after_colon.trim_start();
            let digits: String = val.chars().take_while(|c| c.is_ascii_digit()).collect();
            if !digits.is_empty() {
                return digits.parse::<u64>().ok();
            }
        }
        pos = after_key;
    }
    None
}

fn parse_json_str_body(s: &str) -> Option<String> {
    let mut out = String::new();
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        match c {
            '"' => return Some(out),
            '\\' => match chars.next()? {
                '"' => out.push('"'),
                '\\' => out.push('\\'),
                '/' => out.push('/'),
                'b' => out.push('\u{0008}'),
                'f' => out.push('\u{000c}'),
                'n' => out.push('\n'),
                'r' => out.push('\r'),
                't' => out.push('\t'),
                'u' => {
                    let hex: String = (0..4).filter_map(|_| chars.next()).collect();
                    let code = u32::from_str_radix(&hex, 16).ok()?;
                    out.push(char::from_u32(code)?);
                }
                other => out.push(other),
            },
            other => out.push(other),
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_format1_android_and_format2_macos_manifests() {
        let android = r#"{
            "format": 1,
            "target": "android-arm64-bionic",
            "name": "amphora-wine-11.0-abc",
            "loader": "lib/wine/aarch64-unix/wine",
            "server": "bin/wineserver"
        }"#;
        let m1 = RuntimeManifest::parse(android).unwrap();
        assert_eq!(m1.format, 1);
        assert_eq!(m1.target.as_deref(), Some("android-arm64-bionic"));
        assert_eq!(m1.loader, "lib/wine/aarch64-unix/wine");

        let macos = r#"{
            "format": 2,
            "target": "macos-arm64-darwin",
            "name": "amphora-macos-arm64-wine-12.0-rc2",
            "loader": "bin/wine",
            "server": "bin/wineserver"
        }"#;
        let m2 = RuntimeManifest::parse(macos).unwrap();
        assert_eq!(m2.format, 2);
        assert_eq!(m2.target.as_deref(), Some("macos-arm64-darwin"));
        assert_eq!(m2.server, "bin/wineserver");
    }
}
