//! Prefix lifecycle management: pure-Wine `_base` template + APFS `clonefile(2)`
//! thin clones + runtime font symlinking.

use std::ffi::CString;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

const CLONE_NOFOLLOW: u32 = 0x0001;

extern "C" {
    fn clonefile(src: *const i8, dst: *const i8, flags: u32) -> i32;
}

pub fn apfs_clone(src: &Path, dst: &Path) -> io::Result<()> {
    let c_src = CString::new(src.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in src path"))?;
    let c_dst = CString::new(dst.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in dst path"))?;
    let rc = unsafe { clonefile(c_src.as_ptr(), c_dst.as_ptr(), CLONE_NOFOLLOW) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub fn prefixes_root(work: &Path) -> PathBuf {
    work.join("Prefixes.noindex")
}

pub fn base_prefix_path(work: &Path) -> PathBuf {
    prefixes_root(work).join("_base")
}

pub fn game_prefix_path(work: &Path, name: &str) -> PathBuf {
    prefixes_root(work).join(name)
}

pub fn link_runtime_fonts(rt: &Path, prefix: &Path) {
    let dst_fonts = prefix.join("drive_c/windows/Fonts");
    let _ = fs::create_dir_all(&dst_fonts);
    for rel in ["share/fonts", "share/wine/fonts"] {
        let src_dir = rt.join(rel);
        let Ok(entries) = fs::read_dir(&src_dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let p = entry.path();
            let Some(ext) = p.extension().and_then(|e| e.to_str()) else {
                continue;
            };
            if matches!(
                ext.to_ascii_lowercase().as_str(),
                "ttf" | "ttc" | "otf" | "otc"
            ) {
                let dst = dst_fonts.join(entry.file_name());
                if !dst.exists() {
                    let target = fs::canonicalize(&p).unwrap_or(p);
                    let _ = symlink(target, dst);
                }
            }
        }
    }
}

/// Initializes a 100% pure-Wine `_base` template prefix (zero DXVK/vkd3d/winemetal
/// pre-seeding, so every cloned game prefix starts backend-clean).
pub fn ensure_base_prefix(work: &Path, rt: &Path) -> io::Result<PathBuf> {
    let base = base_prefix_path(work);
    if base.join("system.reg").is_file() {
        link_runtime_fonts(rt, &base);
        return Ok(base);
    }
    fs::create_dir_all(&base)?;
    let t0 = Instant::now();
    eprintln!("==> Initializing pure-Wine base prefix at {}", base.display());
    let st = Command::new(rt.join("bin/wine"))
        .arg("wineboot")
        .arg("--init")
        .env("WINEPREFIX", &base)
        .env("WINEDEBUG", "-all")
        .env("AMPHORA_DARWIN_SYNC", "1")
        .env("DYLD_FALLBACK_LIBRARY_PATH", "")
        .env("WINEDLLOVERRIDES", "mscoree,mshtml=")
        .stdin(Stdio::null())
        .status()?;
    if !st.success() {
        return Err(io::Error::new(
            io::ErrorKind::Other,
            "wineboot --init failed",
        ));
    }
    let _ = Command::new(rt.join("bin/wineserver"))
        .arg("-w")
        .env("WINEPREFIX", &base)
        .status();

    link_runtime_fonts(rt, &base);
    eprintln!("==> Base prefix ready in {:.2}s", t0.elapsed().as_secs_f64());
    Ok(base)
}

/// Clones `_base` via APFS `clonefile(2)` on first use of a named game prefix.
pub fn ensure_game_prefix(work: &Path, rt: &Path, name: &str) -> io::Result<PathBuf> {
    let pfx = game_prefix_path(work, name);
    if pfx.join("system.reg").is_file() {
        link_runtime_fonts(rt, &pfx);
        return Ok(pfx);
    }
    let base = ensure_base_prefix(work, rt)?;
    if pfx.exists() {
        fs::remove_dir_all(&pfx)?;
    }
    let t0 = Instant::now();
    apfs_clone(&base, &pfx)?;
    eprintln!(
        "==> APFS clonefile(2) thin prefix '{}' ready in {:.2} ms",
        name,
        t0.elapsed().as_secs_f64() * 1000.0
    );
    Ok(pfx)
}
