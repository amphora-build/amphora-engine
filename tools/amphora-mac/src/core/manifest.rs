//! Unified `amphora-runtime.json` reader and zero-dependency strict JSON parser.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JsonValue {
    Null,
    Bool(bool),
    Int(i64),
    Uint(u64),
    Float(String),
    Str(String),
    Array(Vec<JsonValue>),
    Object(BTreeMap<String, JsonValue>),
}

impl JsonValue {
    pub fn as_str(&self) -> Option<&str> {
        match self {
            JsonValue::Str(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            JsonValue::Uint(v) => Some(*v),
            JsonValue::Int(v) if *v >= 0 => Some(*v as u64),
            _ => None,
        }
    }

    pub fn as_u32(&self) -> Option<u32> {
        self.as_u64().and_then(|v| u32::try_from(v).ok())
    }

    pub fn as_object(&self) -> Option<&BTreeMap<String, JsonValue>> {
        match self {
            JsonValue::Object(m) => Some(m),
            _ => None,
        }
    }
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
    depth: usize,
}

impl<'a> JsonParser<'a> {
    const MAX_DEPTH: usize = 64;

    fn new(input: &'a str) -> Self {
        Self {
            bytes: input.as_bytes(),
            pos: 0,
            depth: 0,
        }
    }

    fn err(&self, msg: &str) -> io::Error {
        io::Error::new(
            io::ErrorKind::InvalidData,
            format!("invalid JSON at byte {}: {msg}", self.pos),
        )
    }

    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\t' | b'\r' | b'\n' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self) -> io::Result<JsonValue> {
        self.skip_ws();
        let Some(b) = self.peek() else {
            return Err(self.err("unexpected EOF"));
        };
        match b {
            b'{' => self.parse_object(),
            b'[' => self.parse_array(),
            b'"' => self.parse_string().map(JsonValue::Str),
            b't' => self.parse_lit(b"true", JsonValue::Bool(true)),
            b'f' => self.parse_lit(b"false", JsonValue::Bool(false)),
            b'n' => self.parse_lit(b"null", JsonValue::Null),
            b'-' | b'0'..=b'9' => self.parse_number(),
            _ => Err(self.err("unexpected token")),
        }
    }

    fn parse_lit(&mut self, lit: &[u8], val: JsonValue) -> io::Result<JsonValue> {
        if self.bytes[self.pos..].starts_with(lit) {
            self.pos += lit.len();
            Ok(val)
        } else {
            Err(self.err("invalid literal"))
        }
    }

    fn parse_object(&mut self) -> io::Result<JsonValue> {
        self.depth += 1;
        if self.depth > Self::MAX_DEPTH {
            return Err(self.err("JSON nesting too deep"));
        }
        self.pos += 1; // '{'
        let mut map = BTreeMap::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            self.depth -= 1;
            return Ok(JsonValue::Object(map));
        }
        loop {
            self.skip_ws();
            if self.peek() != Some(b'"') {
                return Err(self.err("expected object key string"));
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(self.err("expected ':' after object key"));
            }
            self.pos += 1;
            let val = self.parse_value()?;
            map.insert(key, val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    self.depth -= 1;
                    return Ok(JsonValue::Object(map));
                }
                _ => return Err(self.err("expected ',' or '}' in object")),
            }
        }
    }

    fn parse_array(&mut self) -> io::Result<JsonValue> {
        self.depth += 1;
        if self.depth > Self::MAX_DEPTH {
            return Err(self.err("JSON nesting too deep"));
        }
        self.pos += 1; // '['
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            self.depth -= 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            items.push(self.parse_value()?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    self.depth -= 1;
                    return Ok(JsonValue::Array(items));
                }
                _ => return Err(self.err("expected ',' or ']' in array")),
            }
        }
    }

    fn parse_hex4(&mut self) -> io::Result<u16> {
        if self.pos + 4 > self.bytes.len() {
            return Err(self.err("truncated \\uXXXX escape"));
        }
        let s = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
            .map_err(|_| self.err("invalid UTF-8 in \\u escape"))?;
        let v = u16::from_str_radix(s, 16).map_err(|_| self.err("invalid hex in \\u escape"))?;
        self.pos += 4;
        Ok(v)
    }

    fn parse_string(&mut self) -> io::Result<String> {
        self.pos += 1; // opening '"'
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b < 0x20 {
                return Err(self.err("unescaped control character in string"));
            }
            if b == b'\\' {
                self.pos += 1;
                let Some(esc) = self.peek() else {
                    return Err(self.err("unterminated string escape"));
                };
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000c}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let hi = self.parse_hex4()?;
                        if (0xD800..=0xDBFF).contains(&hi) {
                            if self.pos + 2 > self.bytes.len()
                                || self.bytes[self.pos] != b'\\'
                                || self.bytes[self.pos + 1] != b'u'
                            {
                                return Err(self.err("unpaired high surrogate"));
                            }
                            self.pos += 2;
                            let lo = self.parse_hex4()?;
                            if !(0xDC00..=0xDFFF).contains(&lo) {
                                return Err(self.err("invalid low surrogate"));
                            }
                            let cp = 0x10000
                                + (((hi as u32 - 0xD800) << 10) | (lo as u32 - 0xDC00));
                            let ch = char::from_u32(cp)
                                .ok_or_else(|| self.err("invalid surrogate scalar"))?;
                            out.push(ch);
                        } else if (0xDC00..=0xDFFF).contains(&hi) {
                            return Err(self.err("unpaired low surrogate"));
                        } else {
                            let ch = char::from_u32(hi as u32)
                                .ok_or_else(|| self.err("invalid unicode scalar"))?;
                            out.push(ch);
                        }
                    }
                    _ => return Err(self.err("invalid escape sequence")),
                }
            } else if b < 0x80 {
                out.push(b as char);
                self.pos += 1;
            } else {
                let tail = std::str::from_utf8(&self.bytes[self.pos..])
                    .map_err(|_| self.err("invalid UTF-8 in string"))?;
                let ch = tail.chars().next().ok_or_else(|| self.err("unexpected EOF"))?;
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err(self.err("unterminated string"))
    }

    fn parse_number(&mut self) -> io::Result<JsonValue> {
        let start = self.pos;
        let negative = if self.peek() == Some(b'-') {
            self.pos += 1;
            true
        } else {
            false
        };
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => return Err(self.err("invalid number")),
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(self.err("expected digit after '.'"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(self.err("expected exponent digit"));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        let raw = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| self.err("invalid UTF-8 in number"))?;
        if is_float {
            Ok(JsonValue::Float(raw.to_string()))
        } else if negative {
            raw.parse::<i64>()
                .map(JsonValue::Int)
                .map_err(|_| self.err("integer out of range"))
        } else {
            raw.parse::<u64>()
                .map(JsonValue::Uint)
                .map_err(|_| self.err("unsigned integer out of range"))
        }
    }
}

pub fn parse_json(text: &str) -> io::Result<JsonValue> {
    let mut p = JsonParser::new(text);
    let val = p.parse_value()?;
    p.skip_ws();
    if p.pos != p.bytes.len() {
        return Err(p.err("trailing data after JSON value"));
    }
    Ok(val)
}

pub fn parse_json_object(text: &str) -> io::Result<BTreeMap<String, JsonValue>> {
    match parse_json(text)? {
        JsonValue::Object(map) => Ok(map),
        _ => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "expected top-level JSON object",
        )),
    }
}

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
        let obj = parse_json_object(text)?;
        let format = obj
            .get("format")
            .and_then(JsonValue::as_u32)
            .ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    "manifest missing integer 'format'",
                )
            })?;
        if !(1..=2).contains(&format) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported runtime manifest format: {format}"),
            ));
        }
        let name = obj
            .get("name")
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned)
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "manifest missing 'name'")
            })?;
        let target = obj
            .get("target")
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned);
        let loader = obj
            .get("loader")
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| "bin/wine".to_string());
        let server = obj
            .get("server")
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| "bin/wineserver".to_string());
        Ok(Self {
            format,
            target,
            name,
            loader,
            server,
        })
    }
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

    #[test]
    fn rejects_malformed_json_and_ignores_nested_key_spoofing() {
        assert!(parse_json_object("{ not json").is_err());
        assert!(parse_json_object("{\"a\": 1} trailing").is_err());

        let spoofed = r#"{
            "gameTitle": "Fake \"fileCount\": 999, \"format\": 1",
            "settings": { "fileCount": "777", "filesSha256": "deadbeef" },
            "format": 2,
            "fileCount": 3,
            "filesSha256": "abc123"
        }"#;
        let obj = parse_json_object(spoofed).unwrap();
        assert_eq!(obj.get("format").and_then(JsonValue::as_u32), Some(2));
        assert_eq!(obj.get("fileCount").and_then(JsonValue::as_u64), Some(3));
        assert_eq!(
            obj.get("filesSha256").and_then(JsonValue::as_str),
            Some("abc123")
        );
    }

    #[test]
    fn decodes_utf16_surrogate_pairs_in_json_strings() {
        let obj = parse_json_object(r#"{"emoji": "\uD83D\uDE80"}"#).unwrap();
        assert_eq!(obj.get("emoji").and_then(JsonValue::as_str), Some("🚀"));
    }
}
