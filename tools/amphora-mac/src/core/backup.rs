//! Cross-platform `GameBackup` v2 ZIP archive exporter & atomic importer.
//!
//! 100% wire-compatible with Android's `build.amphora.game.GameBackup` (`format = 2`):
//! - `userdata/<rel-path>`: regular files under `drive_c/users` in ascending path order,
//!   skipping symlinks and `.amphora-*` internal directories.
//! - `registry/system.reg` & `registry/user.reg`: optional `Software\` eligible registry diffs.
//! - `manifest.json`: written last, committing `format`, `gameTitle`, `exeName`, `prefixId`,
//!   `exportedAt`, `settings`, `fileCount`, `totalBytes`, `filesSha256`, and `registrySha256`.
//! - Integrity & security: verifies ZIP CRC32, entry sizes, `filesSha256`, `registrySha256`,
//!   path traversal bounds, 50,000-file cap, 4 GiB uncompressed cap, and atomic staging swap.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::core::manifest::{parse_json_object, JsonValue};
use crate::core::prefix::repair_userdata_from_base;
use crate::core::registry::{self, PrefixRegistrySnapshot};

const MANIFEST_ENTRY: &str = "manifest.json";
const USERDATA_PREFIX: &str = "userdata/";
const REGISTRY_PREFIX: &str = "registry/";
const REGISTRY_USER_ENTRY: &str = "registry/user.reg";
const REGISTRY_SYSTEM_ENTRY: &str = "registry/system.reg";
const MAX_MANIFEST_BYTES: usize = 256 * 1024;
const MAX_REGISTRY_BYTES: usize = 4 * 1024 * 1024;
const MAX_RESTORE_FILES: usize = 50_000;
const MAX_RESTORE_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const FORMAT_V2: u32 = 2;

#[derive(Debug, Clone)]
pub struct BackupExportMeta {
    pub game_title: String,
    pub exe_name: String,
    pub prefix_id: String,
    pub settings: BTreeMap<String, String>,
}

#[derive(Debug, Clone)]
pub struct BackupExportResult {
    pub files: usize,
    pub bytes: u64,
    pub has_registry: bool,
}

#[derive(Debug, Clone)]
pub struct BackupImportResult {
    pub files: usize,
    pub bytes: u64,
    pub has_registry: bool,
    pub format: u32,
}

// ----- Pure-Rust SHA-256 (FIPS 180-4) -----

struct Sha256 {
    state: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_len: u64,
}

impl Sha256 {
    const H0: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    fn new() -> Self {
        Self {
            state: Self::H0,
            buf: [0u8; 64],
            buf_len: 0,
            total_len: 0,
        }
    }

    fn compress(state: &mut [u32; 8], block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[4 * i],
                block[4 * i + 1],
                block[4 * i + 2],
                block[4 * i + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(Self::K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }

    fn update(&mut self, mut data: &[u8]) {
        self.total_len += data.len() as u64;
        if self.buf_len > 0 {
            let take = (64 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let block = self.buf;
                Self::compress(&mut self.state, &block);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let block: [u8; 64] = data[..64].try_into().unwrap();
            Self::compress(&mut self.state, &block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    fn finalize_bytes(mut self) -> [u8; 32] {
        let bit_len = self.total_len * 8;
        self.update(&[0x80]);
        let pad_zeros = if self.buf_len <= 56 {
            56 - self.buf_len
        } else {
            64 - self.buf_len + 56
        };
        self.update(&vec![0u8; pad_zeros]);
        self.update(&bit_len.to_be_bytes());
        let mut out = [0u8; 32];
        for (i, w) in self.state.iter().enumerate() {
            out[4 * i..4 * i + 4].copy_from_slice(&w.to_be_bytes());
        }
        out
    }

    fn finalize_hex(self) -> String {
        let bytes = self.finalize_bytes();
        let mut s = String::with_capacity(64);
        for b in bytes {
            s.push_str(&format!("{b:02x}"));
        }
        s
    }

    /// Matches Android `GameBackup.kt`: `update(path); update(0); update(entryHash)`.
    fn record_entry(&mut self, path: &str, entry_hash: &[u8; 32]) {
        self.update(path.as_bytes());
        self.update(&[0u8]);
        self.update(entry_hash);
    }
}

fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(data);
    h.finalize_bytes()
}

// ----- zlib FFI (raw Deflate / Inflate + CRC32) -----

const Z_OK: i32 = 0;
const Z_STREAM_END: i32 = 1;
const Z_DEFLATED: i32 = 8;
const Z_DEFAULT_COMPRESSION: i32 = -1;
const Z_DEFAULT_STRATEGY: i32 = 0;
const Z_FINISH: i32 = 4;

#[repr(C)]
struct ZStream {
    next_in: *const u8,
    avail_in: u32,
    total_in: usize,
    next_out: *mut u8,
    avail_out: u32,
    total_out: usize,
    msg: *const i8,
    state: *mut core::ffi::c_void,
    zalloc: *mut core::ffi::c_void,
    zfree: *mut core::ffi::c_void,
    opaque: *mut core::ffi::c_void,
    data_type: i32,
    adler: usize,
    reserved: usize,
}

extern "C" {
    fn crc32(crc: usize, buf: *const u8, len: u32) -> usize;
    fn zlibVersion() -> *const i8;
    fn deflateInit2_(
        strm: *mut ZStream,
        level: i32,
        method: i32,
        window_bits: i32,
        mem_level: i32,
        strategy: i32,
        version: *const i8,
        stream_size: i32,
    ) -> i32;
    fn deflate(strm: *mut ZStream, flush: i32) -> i32;
    fn deflateEnd(strm: *mut ZStream) -> i32;
    fn inflateInit2_(
        strm: *mut ZStream,
        window_bits: i32,
        version: *const i8,
        stream_size: i32,
    ) -> i32;
    fn inflate(strm: *mut ZStream, flush: i32) -> i32;
    fn inflateEnd(strm: *mut ZStream) -> i32;
}

fn compute_crc32(data: &[u8]) -> u32 {
    let mut c: usize = 0;
    for chunk in data.chunks(1 << 20) {
        c = unsafe { crc32(c, chunk.as_ptr(), chunk.len() as u32) };
    }
    c as u32
}

fn deflate_raw(input: &[u8]) -> io::Result<Vec<u8>> {
    let mut strm: ZStream = unsafe { core::mem::zeroed() };
    let rc = unsafe {
        deflateInit2_(
            &mut strm,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -15, // raw deflate (PKZIP method 8)
            8,
            Z_DEFAULT_STRATEGY,
            zlibVersion(),
            core::mem::size_of::<ZStream>() as i32,
        )
    };
    if rc != Z_OK {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            format!("deflateInit2 failed: {rc}"),
        ));
    }
    let mut out = Vec::with_capacity(input.len() / 2 + 64);
    let mut chunk = vec![0u8; 32 * 1024];
    strm.next_in = input.as_ptr();
    strm.avail_in = input.len() as u32;
    loop {
        strm.next_out = chunk.as_mut_ptr();
        strm.avail_out = chunk.len() as u32;
        let ret = unsafe { deflate(&mut strm, Z_FINISH) };
        let produced = chunk.len() - strm.avail_out as usize;
        out.extend_from_slice(&chunk[..produced]);
        if ret == Z_STREAM_END {
            break;
        }
        if ret != Z_OK {
            unsafe { deflateEnd(&mut strm) };
            return Err(io::Error::new(
                io::ErrorKind::Other,
                format!("deflate failed: {ret}"),
            ));
        }
    }
    unsafe { deflateEnd(&mut strm) };
    Ok(out)
}

fn inflate_raw(input: &[u8], max_out: usize) -> io::Result<Vec<u8>> {
    let mut strm: ZStream = unsafe { core::mem::zeroed() };
    let rc = unsafe {
        inflateInit2_(
            &mut strm,
            -15, // raw deflate (PKZIP method 8)
            zlibVersion(),
            core::mem::size_of::<ZStream>() as i32,
        )
    };
    if rc != Z_OK {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("inflateInit2 failed: {rc}"),
        ));
    }
    let mut out = Vec::new();
    let mut chunk = vec![0u8; 32 * 1024];
    strm.next_in = input.as_ptr();
    strm.avail_in = input.len() as u32;
    loop {
        strm.next_out = chunk.as_mut_ptr();
        strm.avail_out = chunk.len() as u32;
        let ret = unsafe { inflate(&mut strm, 0) };
        let produced = chunk.len() - strm.avail_out as usize;
        if out.len() + produced > max_out {
            unsafe { inflateEnd(&mut strm) };
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "ZIP entry exceeds maximum allowed uncompressed size",
            ));
        }
        out.extend_from_slice(&chunk[..produced]);
        if ret == Z_STREAM_END {
            break;
        }
        if ret != Z_OK {
            unsafe { inflateEnd(&mut strm) };
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("corrupt deflate stream: {ret}"),
            ));
        }
    }
    unsafe { inflateEnd(&mut strm) };
    Ok(out)
}

// ----- Minimal PKZIP Writer & Reader -----

struct ZipEntryMeta {
    name: Vec<u8>,
    method: u16,
    crc: u32,
    comp_size: u32,
    uncomp_size: u32,
    local_offset: u32,
}

struct ZipWriter<W: Write> {
    out: W,
    offset: u64,
    entries: Vec<ZipEntryMeta>,
}

impl<W: Write> ZipWriter<W> {
    fn new(out: W) -> Self {
        Self {
            out,
            offset: 0,
            entries: Vec::new(),
        }
    }

    fn write_entry(&mut self, name: &str, data: &[u8]) -> io::Result<()> {
        let crc = compute_crc32(data);
        let compressed = deflate_raw(data)?;
        let (method, payload): (u16, &[u8]) = if compressed.len() < data.len() {
            (8, &compressed)
        } else {
            (0, data)
        };
        let name_bytes = name.as_bytes();
        let local_offset = u32::try_from(self.offset)
            .map_err(|_| io::Error::new(io::ErrorKind::Other, "ZIP archive exceeds 4 GiB"))?;
        let comp_size = u32::try_from(payload.len())
            .map_err(|_| io::Error::new(io::ErrorKind::Other, "ZIP entry exceeds 4 GiB"))?;
        let uncomp_size = u32::try_from(data.len())
            .map_err(|_| io::Error::new(io::ErrorKind::Other, "ZIP entry exceeds 4 GiB"))?;

        let mut hdr = Vec::with_capacity(30 + name_bytes.len());
        hdr.extend_from_slice(&0x04034b50u32.to_le_bytes()); // local file header sig
        hdr.extend_from_slice(&20u16.to_le_bytes()); // version needed (2.0)
        hdr.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 flag
        hdr.extend_from_slice(&method.to_le_bytes());
        hdr.extend_from_slice(&0u16.to_le_bytes()); // mod time
        hdr.extend_from_slice(&0x5421u16.to_le_bytes()); // mod date (2022-01-01)
        hdr.extend_from_slice(&crc.to_le_bytes());
        hdr.extend_from_slice(&comp_size.to_le_bytes());
        hdr.extend_from_slice(&uncomp_size.to_le_bytes());
        hdr.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        hdr.extend_from_slice(&0u16.to_le_bytes()); // extra len
        hdr.extend_from_slice(name_bytes);

        self.out.write_all(&hdr)?;
        self.out.write_all(payload)?;
        self.offset += (hdr.len() + payload.len()) as u64;
        self.entries.push(ZipEntryMeta {
            name: name_bytes.to_vec(),
            method,
            crc,
            comp_size,
            uncomp_size,
            local_offset,
        });
        Ok(())
    }

    fn finish(mut self) -> io::Result<()> {
        let cd_offset = u32::try_from(self.offset)
            .map_err(|_| io::Error::new(io::ErrorKind::Other, "ZIP archive exceeds 4 GiB"))?;
        let mut cd_size: u64 = 0;
        for e in &self.entries {
            let mut rec = Vec::with_capacity(46 + e.name.len());
            rec.extend_from_slice(&0x02014b50u32.to_le_bytes());
            rec.extend_from_slice(&20u16.to_le_bytes()); // version made by
            rec.extend_from_slice(&20u16.to_le_bytes()); // version needed
            rec.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 flag
            rec.extend_from_slice(&e.method.to_le_bytes());
            rec.extend_from_slice(&0u16.to_le_bytes());
            rec.extend_from_slice(&0x5421u16.to_le_bytes());
            rec.extend_from_slice(&e.crc.to_le_bytes());
            rec.extend_from_slice(&e.comp_size.to_le_bytes());
            rec.extend_from_slice(&e.uncomp_size.to_le_bytes());
            rec.extend_from_slice(&(e.name.len() as u16).to_le_bytes());
            rec.extend_from_slice(&0u16.to_le_bytes()); // extra
            rec.extend_from_slice(&0u16.to_le_bytes()); // comment
            rec.extend_from_slice(&0u16.to_le_bytes()); // disk start
            rec.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
            rec.extend_from_slice(&0u32.to_le_bytes()); // external attrs
            rec.extend_from_slice(&e.local_offset.to_le_bytes());
            rec.extend_from_slice(&e.name);
            self.out.write_all(&rec)?;
            cd_size += rec.len() as u64;
        }
        let count = u16::try_from(self.entries.len())
            .map_err(|_| io::Error::new(io::ErrorKind::Other, "too many ZIP entries"))?;
        let mut eocd = Vec::with_capacity(22);
        eocd.extend_from_slice(&0x06054b50u32.to_le_bytes());
        eocd.extend_from_slice(&0u16.to_le_bytes());
        eocd.extend_from_slice(&0u16.to_le_bytes());
        eocd.extend_from_slice(&count.to_le_bytes());
        eocd.extend_from_slice(&count.to_le_bytes());
        eocd.extend_from_slice(&(cd_size as u32).to_le_bytes());
        eocd.extend_from_slice(&cd_offset.to_le_bytes());
        eocd.extend_from_slice(&0u16.to_le_bytes());
        self.out.write_all(&eocd)?;
        self.out.flush()
    }
}

struct ParsedZipEntry {
    name: String,
    method: u16,
    crc: u32,
    comp_size: usize,
    uncomp_size: usize,
    data_offset: usize,
}

fn read_u16(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

fn read_u32(b: &[u8], off: usize) -> u32 {
    u32::from_le_bytes([b[off], b[off + 1], b[off + 2], b[off + 3]])
}

fn parse_zip_directory(buf: &[u8]) -> io::Result<Vec<ParsedZipEntry>> {
    if buf.len() < 22 {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "truncated ZIP"));
    }
    let search_start = buf.len().saturating_sub(22 + 65535);
    let mut eocd_pos = None;
    for pos in (search_start..=buf.len() - 22).rev() {
        if read_u32(buf, pos) == 0x06054b50 {
            let comment_len = read_u16(buf, pos + 20) as usize;
            if pos + 22 + comment_len == buf.len() {
                eocd_pos = Some(pos);
                break;
            }
        }
    }
    let eocd = eocd_pos.ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidData, "missing ZIP central directory")
    })?;
    let total_entries = read_u16(buf, eocd + 10) as usize;
    if total_entries > MAX_RESTORE_FILES + 3 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "too many ZIP archive entries",
        ));
    }
    let cd_size = read_u32(buf, eocd + 12) as usize;
    let cd_off = read_u32(buf, eocd + 16) as usize;
    if cd_off.checked_add(cd_size).map_or(true, |end| end > eocd) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "corrupt ZIP central directory bounds",
        ));
    }

    let mut entries = Vec::with_capacity(total_entries);
    let mut p = cd_off;
    for _ in 0..total_entries {
        if p + 46 > cd_off + cd_size || read_u32(buf, p) != 0x02014b50 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "corrupt ZIP central directory entry",
            ));
        }
        let method = read_u16(buf, p + 10);
        let crc = read_u32(buf, p + 16);
        let comp_size = read_u32(buf, p + 20) as usize;
        let uncomp_size = read_u32(buf, p + 24) as usize;
        let name_len = read_u16(buf, p + 28) as usize;
        let extra_len = read_u16(buf, p + 30) as usize;
        let comment_len = read_u16(buf, p + 32) as usize;
        let local_off = read_u32(buf, p + 42) as usize;
        if p + 46 + name_len + extra_len + comment_len > cd_off + cd_size {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "truncated ZIP entry metadata",
            ));
        }
        let name = String::from_utf8(buf[p + 46..p + 46 + name_len].to_vec()).map_err(|_| {
            io::Error::new(io::ErrorKind::InvalidData, "non-UTF-8 ZIP entry name")
        })?;
        p += 46 + name_len + extra_len + comment_len;

        if local_off + 30 > buf.len() || read_u32(buf, local_off) != 0x04034b50 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "corrupt ZIP local file header",
            ));
        }
        let l_name_len = read_u16(buf, local_off + 26) as usize;
        let l_extra_len = read_u16(buf, local_off + 28) as usize;
        let data_offset = local_off + 30 + l_name_len + l_extra_len;
        if data_offset
            .checked_add(comp_size)
            .map_or(true, |end| end > buf.len())
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "truncated ZIP entry payload",
            ));
        }
        entries.push(ParsedZipEntry {
            name,
            method,
            crc,
            comp_size,
            uncomp_size,
            data_offset,
        });
    }
    Ok(entries)
}

fn read_zip_entry(buf: &[u8], entry: &ParsedZipEntry, max_bytes: usize) -> io::Result<Vec<u8>> {
    if entry.uncomp_size > max_bytes {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("ZIP entry exceeds size limit: {}", entry.name),
        ));
    }
    let slice = &buf[entry.data_offset..entry.data_offset + entry.comp_size];
    let data = match entry.method {
        0 => slice.to_vec(),
        8 => inflate_raw(slice, max_bytes)?,
        m => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported ZIP compression method {m} for {}", entry.name),
            ))
        }
    };
    if data.len() != entry.uncomp_size {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("incorrect ZIP size: {}", entry.name),
        ));
    }
    if compute_crc32(&data) != entry.crc {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("corrupt ZIP entry CRC: {}", entry.name),
        ));
    }
    Ok(data)
}

// ----- Public GameBackup v2 Export & Import -----

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn collect_regular_files(
    dir: &Path,
    root: &Path,
    out: &mut Vec<(String, PathBuf)>,
) -> io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let meta = fs::symlink_metadata(&path)?;
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() {
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            if name_str.starts_with(".amphora-") {
                continue;
            }
            collect_regular_files(&path, root, out)?;
        } else if meta.is_file() {
            let rel = path
                .strip_prefix(root)
                .map_err(|e| io::Error::new(io::ErrorKind::Other, e))?
                .to_string_lossy()
                .into_owned();
            out.push((rel, path));
        }
    }
    Ok(())
}

fn validate_rel_path(rel: &str) -> io::Result<String> {
    if rel.starts_with('/') || rel.contains('\0') {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unsafe archive path: {rel}"),
        ));
    }
    let parts: Vec<&str> = rel.split('/').collect();
    for seg in &parts {
        if seg.is_empty() || *seg == "." || *seg == ".." {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsafe archive path: {rel}"),
            ));
        }
    }
    Ok(parts.join("/"))
}

pub fn export_prefix_backup(
    prefix_dir: &Path,
    template_dir: Option<&Path>,
    meta: &BackupExportMeta,
    archive_path: &Path,
) -> io::Result<BackupExportResult> {
    let users_dir = prefix_dir.join("drive_c/users");
    if !users_dir.is_dir() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!("prefix has no drive_c/users at {}", users_dir.display()),
        ));
    }

    let mut regular_files = Vec::new();
    collect_regular_files(&users_dir, &users_dir, &mut regular_files)?;
    regular_files.sort_by(|a, b| a.0.cmp(&b.0));

    let reg_snapshot = registry::export_prefix_registry(prefix_dir, template_dir)?;
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;

    if let Some(parent) = archive_path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    let mut tmp_os = OsString::from(archive_path.as_os_str());
    tmp_os.push(".tmp");
    let tmp_archive = PathBuf::from(tmp_os);
    let file = fs::File::create(&tmp_archive)?;
    let mut zip = ZipWriter::new(io::BufWriter::new(file));

    let mut files_digest = Sha256::new();
    let mut files_count = 0usize;
    let mut total_bytes = 0u64;

    for (rel, path) in &regular_files {
        if files_count >= MAX_RESTORE_FILES || rel.contains('\\') {
            let _ = fs::remove_file(&tmp_archive);
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported backup entry: {rel}"),
            ));
        }
        let data = fs::read(path)?;
        total_bytes += data.len() as u64;
        if total_bytes > MAX_RESTORE_BYTES {
            let _ = fs::remove_file(&tmp_archive);
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "backup exceeds 4 GiB restore size limit",
            ));
        }
        zip.write_entry(&format!("{USERDATA_PREFIX}{rel}"), &data)?;
        let hash = sha256_bytes(&data);
        files_digest.record_entry(rel, &hash);
        files_count += 1;
    }

    let mut reg_entries: Vec<(&str, &str)> = Vec::new();
    if let Some(ref s) = reg_snapshot.system_reg {
        if !s.trim().is_empty() {
            reg_entries.push((REGISTRY_SYSTEM_ENTRY, s.as_str()));
        }
    }
    if let Some(ref u) = reg_snapshot.user_reg {
        if !u.trim().is_empty() {
            reg_entries.push((REGISTRY_USER_ENTRY, u.as_str()));
        }
    }
    let registry_sha256 = if reg_entries.is_empty() {
        None
    } else {
        let mut reg_digest = Sha256::new();
        for (entry_name, content) in &reg_entries {
            let bytes = content.as_bytes();
            if bytes.len() > MAX_REGISTRY_BYTES {
                let _ = fs::remove_file(&tmp_archive);
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "registry backup exceeds 4 MiB limit",
                ));
            }
            zip.write_entry(entry_name, bytes)?;
            let hash = sha256_bytes(bytes);
            reg_digest.record_entry(entry_name, &hash);
        }
        Some(reg_digest.finalize_hex())
    };

    let files_sha256 = files_digest.finalize_hex();
    let settings_json = if meta.settings.is_empty() {
        "{}".to_string()
    } else {
        let pairs: Vec<String> = meta
            .settings
            .iter()
            .map(|(k, v)| format!("    {}: {}", json_escape(k), json_escape(v)))
            .collect();
        format!("{{\n{}\n  }}", pairs.join(",\n"))
    };
    let reg_sha_json = match &registry_sha256 {
        Some(h) => json_escape(h),
        None => "null".to_string(),
    };
    let manifest_json = format!(
        "{{\n  \"format\": {FORMAT_V2},\n  \"gameTitle\": {},\n  \"exeName\": {},\n  \"prefixId\": {},\n  \"exportedAt\": {now_ms},\n  \"settings\": {settings_json},\n  \"fileCount\": {files_count},\n  \"totalBytes\": {total_bytes},\n  \"filesSha256\": {},\n  \"registrySha256\": {reg_sha_json}\n}}\n",
        json_escape(&meta.game_title),
        json_escape(&meta.exe_name),
        json_escape(&meta.prefix_id),
        json_escape(&files_sha256),
    );
    zip.write_entry(MANIFEST_ENTRY, manifest_json.as_bytes())?;
    zip.finish()?;
    fs::rename(&tmp_archive, archive_path)?;

    Ok(BackupExportResult {
        files: files_count,
        bytes: total_bytes,
        has_registry: registry_sha256.is_some(),
    })
}

pub fn import_prefix_backup(
    prefix_dir: &Path,
    archive_path: &Path,
) -> io::Result<BackupImportResult> {
    import_prefix_backup_with_base(prefix_dir, archive_path, None)
}

pub fn import_prefix_backup_with_base(
    prefix_dir: &Path,
    archive_path: &Path,
    base_prefix: Option<&Path>,
) -> io::Result<BackupImportResult> {
    let users_dir = prefix_dir.join("drive_c/users");
    let parent = users_dir.parent().ok_or_else(|| {
        io::Error::new(io::ErrorKind::InvalidInput, "invalid prefix users path")
    })?;
    fs::create_dir_all(parent)?;

    let archive_meta = fs::metadata(archive_path)?;
    if archive_meta.len() > MAX_RESTORE_BYTES + 128 * 1024 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "backup archive exceeds maximum allowed size",
        ));
    }
    let buf = fs::read(archive_path)?;
    let entries = parse_zip_directory(&buf)?;

    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let staging = parent.join(format!(".users.restore-{stamp}"));
    fs::create_dir_all(&staging)?;

    let result = (|| -> io::Result<BackupImportResult> {
        let mut manifest_text: Option<String> = None;
        let mut reg_entries: BTreeMap<String, Vec<u8>> = BTreeMap::new();
        let mut files_digest = Sha256::new();
        let mut files_count = 0usize;
        let mut total_bytes = 0u64;

        for entry in &entries {
            let raw_name = entry.name.replace('\\', "/");
            if raw_name == MANIFEST_ENTRY && !raw_name.ends_with('/') {
                if manifest_text.is_some() {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "duplicate backup manifest",
                    ));
                }
                let bytes = read_zip_entry(&buf, entry, MAX_MANIFEST_BYTES)?;
                manifest_text = Some(String::from_utf8(bytes).map_err(|_| {
                    io::Error::new(io::ErrorKind::InvalidData, "invalid UTF-8 manifest")
                })?);
            } else if raw_name.starts_with(REGISTRY_PREFIX) && !raw_name.ends_with('/') {
                if raw_name != REGISTRY_USER_ENTRY && raw_name != REGISTRY_SYSTEM_ENTRY {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("unsupported registry backup entry: {raw_name}"),
                    ));
                }
                if reg_entries.contains_key(&raw_name) {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("duplicate registry backup entry: {raw_name}"),
                    ));
                }
                let bytes = read_zip_entry(&buf, entry, MAX_REGISTRY_BYTES)?;
                reg_entries.insert(raw_name, bytes);
            } else if let Some(rel) = raw_name.strip_prefix(USERDATA_PREFIX) {
                if rel.is_empty() || raw_name.ends_with('/') {
                    continue;
                }
                let rel_safe = validate_rel_path(rel)?;
                files_count += 1;
                if files_count > MAX_RESTORE_FILES {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "backup archive contains too many files",
                    ));
                }
                let remaining = (MAX_RESTORE_BYTES.saturating_sub(total_bytes)) as usize;
                let data = read_zip_entry(&buf, entry, remaining)?;
                total_bytes += data.len() as u64;
                let dst = staging.join(&rel_safe);
                if let Some(p) = dst.parent() {
                    fs::create_dir_all(p)?;
                }
                let mut f = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&dst)?;
                f.write_all(&data)?;
                let hash = sha256_bytes(&data);
                files_digest.record_entry(&rel_safe, &hash);
            } else if raw_name.starts_with('/') || raw_name.contains("..") {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("unsafe archive entry: {raw_name}"),
                ));
            }
        }

        let mtext = manifest_text.ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidData, "missing backup manifest.json")
        })?;
        let mobj = parse_json_object(&mtext)?;
        let format = mobj
            .get("format")
            .and_then(JsonValue::as_u32)
            .ok_or_else(|| {
                io::Error::new(io::ErrorKind::InvalidData, "manifest missing 'format'")
            })?;
        if !(1..=FORMAT_V2).contains(&format) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported backup format version: {format}"),
            ));
        }

        let actual_files_sha = files_digest.finalize_hex();
        let actual_reg_sha = if reg_entries.is_empty() {
            None
        } else {
            let mut reg_digest = Sha256::new();
            for (name, bytes) in &reg_entries {
                let hash = sha256_bytes(bytes);
                reg_digest.record_entry(name, &hash);
            }
            Some(reg_digest.finalize_hex())
        };

        let expected_count = mobj.get("fileCount").and_then(JsonValue::as_u64);
        let expected_bytes = mobj.get("totalBytes").and_then(JsonValue::as_u64);
        let expected_files_sha = mobj
            .get("filesSha256")
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned);
        let expected_reg_sha = mobj
            .get("registrySha256")
            .and_then(JsonValue::as_str)
            .map(ToOwned::to_owned);

        let complete = format >= 2;
        if (complete || expected_count.is_some()) && expected_count != Some(files_count as u64)
            || (complete || expected_bytes.is_some()) && expected_bytes != Some(total_bytes)
            || (complete || expected_files_sha.is_some())
                && expected_files_sha.as_deref() != Some(actual_files_sha.as_str())
            || expected_reg_sha != actual_reg_sha
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "incomplete or corrupt backup (digest/count mismatch)",
            ));
        }

        let reg_snapshot = PrefixRegistrySnapshot {
            user_reg: reg_entries
                .get(REGISTRY_USER_ENTRY)
                .map(|b| String::from_utf8(b.clone()))
                .transpose()
                .map_err(|_| {
                    io::Error::new(io::ErrorKind::InvalidData, "invalid UTF-8 registry/user.reg")
                })?,
            system_reg: reg_entries
                .get(REGISTRY_SYSTEM_ENTRY)
                .map(|b| String::from_utf8(b.clone()))
                .transpose()
                .map_err(|_| {
                    io::Error::new(
                        io::ErrorKind::InvalidData,
                        "invalid UTF-8 registry/system.reg",
                    )
                })?,
        };

        if files_count == 0
            && reg_snapshot.is_empty()
            && users_dir.is_dir()
            && fs::read_dir(&users_dir)?.next().is_some()
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "an empty backup cannot replace existing saves",
            ));
        }

        // Apply registry first (validates eligible Software\ patch before mutating saves)
        if !reg_snapshot.is_empty() {
            registry::import_prefix_registry(prefix_dir, &reg_snapshot)?;
        }

        if files_count > 0 || !users_dir.exists() {
            swap_directory(&staging, &users_dir, stamp)?;
            if let Some(base) = base_prefix {
                let _ = repair_userdata_from_base(base, prefix_dir);
            }
        } else {
            let _ = fs::remove_dir_all(&staging);
        }

        Ok(BackupImportResult {
            files: files_count,
            bytes: total_bytes,
            has_registry: !reg_snapshot.is_empty(),
            format,
        })
    })();

    if result.is_err() {
        let _ = fs::remove_dir_all(&staging);
    }
    result
}

fn swap_directory(staging: &Path, target: &Path, stamp: u128) -> io::Result<()> {
    let parent = target.parent().unwrap();
    let prev = parent.join(format!(".users.prev-{stamp}"));
    let had_target = target.exists();
    if had_target {
        fs::rename(target, &prev)?;
    }
    if let Err(e) = fs::rename(staging, target) {
        if had_target {
            let _ = fs::rename(&prev, target);
        }
        return Err(e);
    }
    if had_target {
        let _ = fs::remove_dir_all(&prev);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("amphora-backup-{tag}-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn sha256_known_vector() {
        let mut h = Sha256::new();
        h.update(b"abc");
        assert_eq!(
            h.finalize_hex(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn backup_v2_zip_roundtrip_with_users_and_registry_diff() {
        let root = temp_dir("roundtrip");
        let tpl = root.join("tpl");
        let pfx_src = root.join("pfx-src");
        let pfx_dst = root.join("pfx-dst");
        let zip_path = root.join("game-saves.zip");

        fs::create_dir_all(&tpl).unwrap();
        fs::create_dir_all(pfx_src.join("drive_c/users/steamuser/AppData/Local/Game")).unwrap();
        fs::create_dir_all(pfx_dst.join("drive_c/users/steamuser")).unwrap();

        let base_reg = "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\Mac Driver] 1\n\"AllowSetGamma\"=\"N\"\n";
        let game_reg = "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\Mac Driver] 2\n\"AllowSetGamma\"=\"Y\"\n\n[Software\\\\IndieDev\\\\CoolGame] 2\n\"SaveSlot\"=\"slot7\"\n";
        fs::write(tpl.join("user.reg"), base_reg).unwrap();
        fs::write(tpl.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();
        fs::write(pfx_src.join("user.reg"), game_reg).unwrap();
        fs::write(pfx_src.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();
        fs::write(pfx_dst.join("user.reg"), base_reg).unwrap();
        fs::write(pfx_dst.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();

        fs::write(
            pfx_src.join("drive_c/users/steamuser/AppData/Local/Game/save01.dat"),
            b"hello-save-payload-1234567890",
        )
        .unwrap();

        let meta = BackupExportMeta {
            game_title: "Cool Game".into(),
            exe_name: "CoolGame.exe".into(),
            prefix_id: "cool-game".into(),
            settings: BTreeMap::new(),
        };
        let exp = export_prefix_backup(&pfx_src, Some(&tpl), &meta, &zip_path).unwrap();
        assert_eq!(exp.files, 1);
        assert!(exp.has_registry);

        let imp = import_prefix_backup(&pfx_dst, &zip_path).unwrap();
        assert_eq!(imp.format, 2);
        assert_eq!(imp.files, 1);
        assert!(imp.has_registry);

        let restored_save = fs::read(
            pfx_dst.join("drive_c/users/steamuser/AppData/Local/Game/save01.dat"),
        )
        .unwrap();
        assert_eq!(restored_save, b"hello-save-payload-1234567890");
        let dst_reg = fs::read_to_string(pfx_dst.join("user.reg")).unwrap();
        assert!(dst_reg.contains("\"SaveSlot\"=\"slot7\""));
        assert!(dst_reg.contains("\"AllowSetGamma\"=\"N\""));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn rejects_tampered_backup_without_destroying_existing_saves() {
        let root = temp_dir("tamper");
        let pfx = root.join("pfx");
        let zip_path = root.join("bad.zip");
        fs::create_dir_all(pfx.join("drive_c/users/me")).unwrap();
        fs::write(pfx.join("drive_c/users/me/important.sav"), b"keep-me").unwrap();
        fs::write(pfx.join("user.reg"), "WINE REGISTRY Version 2\n").unwrap();
        fs::write(pfx.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();

        let meta = BackupExportMeta {
            game_title: "T".into(),
            exe_name: "t.exe".into(),
            prefix_id: "t".into(),
            settings: BTreeMap::new(),
        };
        export_prefix_backup(&pfx, None, &meta, &zip_path).unwrap();

        // Corrupt a byte inside the archive
        let mut raw = fs::read(&zip_path).unwrap();
        let mid = raw.len() / 2;
        raw[mid] ^= 0xff;
        fs::write(&zip_path, raw).unwrap();

        assert!(import_prefix_backup(&pfx, &zip_path).is_err());
        assert_eq!(
            fs::read(pfx.join("drive_c/users/me/important.sav")).unwrap(),
            b"keep-me"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn golden_fixture_v2_matches_android_kotlin_digests_and_registry_bytes() {
        let root = temp_dir("golden");
        let tpl = root.join("tpl");
        let pfx = root.join("pfx");
        let dst = root.join("dst");
        let zip_path = root.join("golden.zip");

        fs::create_dir_all(tpl.join("drive_c/users/Public")).unwrap();
        fs::create_dir_all(pfx.join("drive_c/users/steamuser/AppData/Local/Studio/Game")).unwrap();
        fs::create_dir_all(pfx.join("drive_c/users/steamuser/Documents/My Games/Save")).unwrap();
        fs::create_dir_all(dst.join("drive_c/users/steamuser")).unwrap();

        let template_reg = "\
WINE REGISTRY Version 2

[Software\\\\Wine\\\\Mac Driver] 1700000000
\"AllowSetGamma\"=\"N\"

[Software\\\\Studio\\\\Caf\\xe9] 1700000000
\"Flags\"=dword:0000002A
\"Volume\"=dword:00000050
";
        let current_reg = "\
WINE REGISTRY Version 2

[Software\\\\Wine\\\\Mac Driver] 1700000001
\"AllowSetGamma\"=\"Y\"

[Software\\\\Studio\\\\Caf\\xe9] 1700000001
\"Flags\"=dword:0000002a
\"Volume\"=dword:00000064
\"Title\"=\"\\x4e2d\\x6587\\nLine2\\t\\a\\0010\\x00e9a\"
\"Blob\"=hex:00,01,02,03,04,05,06,07,08,09,0a,0b,0c,0d,0e,0f,10,11,12,13,14,15,\\
  16,17,18,19,1a,1b,1c,1d,1e,1f

[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion] 1700000001
\"Hidden\"=\"nope\"

[Software\\\\Microsoft\\\\Microsoft Games\\\\Halo] 1700000001
@=\"ok\"
";
        fs::write(tpl.join("user.reg"), template_reg).unwrap();
        fs::write(tpl.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();
        fs::write(pfx.join("user.reg"), current_reg).unwrap();
        fs::write(pfx.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();
        fs::write(dst.join("user.reg"), template_reg).unwrap();
        fs::write(dst.join("system.reg"), "WINE REGISTRY Version 2\n").unwrap();

        fs::write(
            pfx.join("drive_c/users/steamuser/AppData/Local/Studio/Game/config.ini"),
            b"fps=60\nlang=zh_CN\n",
        )
        .unwrap();
        fs::write(
            pfx.join("drive_c/users/steamuser/Documents/My Games/Save/slot01.bin"),
            b"\x00\x01\x02amphora-golden-v2\xff",
        )
        .unwrap();

        let meta = BackupExportMeta {
            game_title: "Golden Game".into(),
            exe_name: "Game.exe".into(),
            prefix_id: "golden".into(),
            settings: BTreeMap::new(),
        };
        let exp = export_prefix_backup(&pfx, Some(&tpl), &meta, &zip_path).unwrap();
        assert_eq!(exp.files, 2);
        assert!(exp.has_registry);

        let raw = fs::read(&zip_path).unwrap();
        let entries = parse_zip_directory(&raw).unwrap();
        let manifest_entry = entries.iter().find(|e| e.name == "manifest.json").unwrap();
        let manifest_str =
            String::from_utf8(read_zip_entry(&raw, manifest_entry, MAX_MANIFEST_BYTES).unwrap())
                .unwrap();
        let mobj = parse_json_object(&manifest_str).unwrap();
        assert_eq!(
            mobj.get("filesSha256").and_then(JsonValue::as_str),
            Some("d398d257e41b5951a553675a064956b2758b21bb2dc3933f5452fb25f71a9976")
        );
        assert_eq!(
            mobj.get("registrySha256").and_then(JsonValue::as_str),
            Some("1f53f2139c340c70661bcaf4a19783288de8166a5b701c9f91a92c56964ee526")
        );

        let imp = import_prefix_backup_with_base(&dst, &zip_path, Some(&tpl)).unwrap();
        assert_eq!(imp.files, 2);
        assert!(imp.has_registry);
        assert!(dst.join("drive_c/users/Public").is_dir());

        let _ = fs::remove_dir_all(&root);
    }
}
