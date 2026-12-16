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

use crate::core::manifest::RuntimeManifest;

const CLONE_NOFOLLOW: u32 = 0x0001;
const BASE_STAMP_FILE: &str = ".amphora-base-runtime";
pub const WINE_USER: &str = "steamuser";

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

/// Validates a game prefix name so `--prefix` / `save-export` / `save-import`
/// can never escape `Prefixes.noindex/` or clobber `_base`.
pub fn validate_prefix_name(name: &str) -> io::Result<()> {
    if name.is_empty() || name.len() > 128 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("invalid prefix name '{name}': length must be 1..=128"),
        ));
    }
    if name == "."
        || name == ".."
        || name == "_base"
        || name.starts_with('.')
        || name.ends_with('.')
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("invalid prefix name '{name}': reserved or dot-bounded"),
        ));
    }
    if !name
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "invalid prefix name '{name}': only [A-Za-z0-9._-] characters are permitted"
            ),
        ));
    }
    Ok(())
}

pub fn prefixes_root(work: &Path) -> PathBuf {
    work.join("Prefixes.noindex")
}

pub fn base_prefix_path(work: &Path) -> PathBuf {
    prefixes_root(work).join("_base")
}

pub fn game_prefix_path(work: &Path, name: &str) -> io::Result<PathBuf> {
    validate_prefix_name(name)?;
    Ok(prefixes_root(work).join(name))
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
                let target = fs::canonicalize(&p).unwrap_or(p);
                if let Ok(meta) = fs::symlink_metadata(&dst) {
                    if meta.file_type().is_symlink() {
                        if fs::read_link(&dst).ok().as_deref() == Some(target.as_path()) {
                            continue;
                        }
                        let _ = fs::remove_file(&dst);
                    } else {
                        // Preserve real user/game-installed font files.
                        continue;
                    }
                }
                let _ = symlink(target, dst);
            }
        }
    }
}

fn base_runtime_stamp(real_rt: &Path) -> String {
    let rt_name = RuntimeManifest::load(real_rt)
        .map(|m| m.name)
        .unwrap_or_else(|_| "unknown".to_string());
    format!("v2:{WINE_USER}:{rt_name}:{}\n", real_rt.display())
}

/// Initializes a 100% pure-Wine `_base` template prefix (zero DXVK/vkd3d/winemetal
/// pre-seeding, uniform `steamuser` identity) atomically, refreshing whenever the
/// runtime changes or an older unstamped prefix is present.
pub fn ensure_base_prefix(work: &Path, rt: &Path) -> io::Result<PathBuf> {
    let real_rt = fs::canonicalize(rt).unwrap_or_else(|_| rt.to_path_buf());
    let root = prefixes_root(work);
    fs::create_dir_all(&root)?;
    let base = base_prefix_path(work);
    let expected_stamp = base_runtime_stamp(&real_rt);

    if base.join("system.reg").is_file() {
        if let Ok(cur) = fs::read_to_string(base.join(BASE_STAMP_FILE)) {
            if cur == expected_stamp {
                link_runtime_fonts(&real_rt, &base);
                return Ok(base);
            }
        }
    }

    let pid = std::process::id();
    let staging = root.join(format!(".base-staging-{pid}"));
    if fs::symlink_metadata(&staging).is_ok() {
        let _ = fs::remove_dir_all(&staging);
    }
    fs::create_dir_all(&staging)?;

    let t0 = Instant::now();
    eprintln!(
        "==> Initializing pure-Wine base prefix (user={WINE_USER}) at {}",
        base.display()
    );
    let init_res = (|| -> io::Result<()> {
        let st = Command::new(real_rt.join("bin/wine"))
            .arg("wineboot")
            .arg("--init")
            .env("WINEPREFIX", &staging)
            .env("USER", WINE_USER)
            .env("WINEUSERNAME", WINE_USER)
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
        let _ = Command::new(real_rt.join("bin/wineserver"))
            .arg("-w")
            .env("WINEPREFIX", &staging)
            .env("USER", WINE_USER)
            .env("WINEUSERNAME", WINE_USER)
            .status();

        link_runtime_fonts(&real_rt, &staging);
        fs::write(staging.join(BASE_STAMP_FILE), &expected_stamp)?;
        Ok(())
    })();

    if let Err(e) = init_res {
        let _ = fs::remove_dir_all(&staging);
        return Err(e);
    }

    let prev = root.join(format!(".base-prev-{pid}"));
    if fs::symlink_metadata(&prev).is_ok() {
        let _ = fs::remove_dir_all(&prev);
    }
    let had_base = fs::symlink_metadata(&base).is_ok();
    if had_base {
        fs::rename(&base, &prev)?;
    }
    if let Err(e) = fs::rename(&staging, &base) {
        if had_base {
            let _ = fs::rename(&prev, &base);
        }
        let _ = fs::remove_dir_all(&staging);
        return Err(e);
    }
    if had_base {
        let _ = fs::remove_dir_all(&prev);
    }

    eprintln!(
        "==> Base prefix ready in {:.2}s",
        t0.elapsed().as_secs_f64()
    );
    Ok(base)
}

/// Clones `_base` via APFS `clonefile(2)` on first use of a named game prefix.
pub fn ensure_game_prefix(work: &Path, rt: &Path, name: &str) -> io::Result<PathBuf> {
    let pfx = game_prefix_path(work, name)?;
    if pfx.join("system.reg").is_file() {
        link_runtime_fonts(rt, &pfx);
        return Ok(pfx);
    }
    let base = ensure_base_prefix(work, rt)?;
    if let Ok(meta) = fs::symlink_metadata(&pfx) {
        if meta.file_type().is_dir() && !meta.file_type().is_symlink() {
            fs::remove_dir_all(&pfx)?;
        } else {
            fs::remove_file(&pfx)?;
        }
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

/// Repairs missing Wine standard user directories/symlinks (e.g. `Public/`,
/// `steamuser/Desktop`) from `_base/drive_c/users` without overwriting any
/// restored game save files (parity with Android `PrefixStore.repairUserdata`).
pub fn repair_userdata_from_base(base_prefix: &Path, game_prefix: &Path) -> io::Result<()> {
    let src_root = base_prefix.join("drive_c/users");
    let dst_root = game_prefix.join("drive_c/users");
    if !src_root.is_dir() {
        return Ok(());
    }
    fs::create_dir_all(&dst_root)?;
    copy_missing_tree(&src_root, &dst_root)
}

fn copy_missing_tree(src: &Path, dst: &Path) -> io::Result<()> {
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let s_path = entry.path();
        let d_path = dst.join(entry.file_name());
        let meta = fs::symlink_metadata(&s_path)?;
        if meta.file_type().is_symlink() {
            if fs::symlink_metadata(&d_path).is_err() {
                let target = fs::read_link(&s_path)?;
                let _ = symlink(target, &d_path);
            }
        } else if meta.is_dir() {
            if fs::symlink_metadata(&d_path).is_err() {
                fs::create_dir_all(&d_path)?;
            }
            if d_path.is_dir() {
                copy_missing_tree(&s_path, &d_path)?;
            }
        } else if meta.is_file() && fs::symlink_metadata(&d_path).is_err() {
            let _ = fs::copy(&s_path, &d_path);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("amphora-prefix-{tag}-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn prefix_name_validation_blocks_traversal_and_reserved_names() {
        for bad in [
            "",
            ".",
            "..",
            "_base",
            ".hidden",
            "trailing.",
            "../escape",
            "a/b",
            "a\\b",
            "/Users/sky",
            "has space",
            "null\0byte",
        ] {
            assert!(
                validate_prefix_name(bad).is_err(),
                "expected '{bad}' to be rejected"
            );
        }
        for good in ["default", "yarg", "hollow-knight_1.0", "047e7d19687f"] {
            assert!(
                validate_prefix_name(good).is_ok(),
                "expected '{good}' to be accepted"
            );
        }
    }

    #[test]
    fn link_runtime_fonts_replaces_dangling_symlinks_and_keeps_real_files() {
        let root = temp_dir("fonts");
        let rt = root.join("rt");
        let pfx = root.join("pfx");
        fs::create_dir_all(rt.join("share/fonts")).unwrap();
        fs::create_dir_all(pfx.join("drive_c/windows/Fonts")).unwrap();

        let font_a = rt.join("share/fonts/LiberationSans.ttf");
        let font_b = rt.join("share/fonts/Custom.ttf");
        fs::write(&font_a, b"ttf-a").unwrap();
        fs::write(&font_b, b"ttf-b").unwrap();

        // Pre-seed a dangling symlink for font_a and a real user file for font_b.
        let dst_a = pfx.join("drive_c/windows/Fonts/LiberationSans.ttf");
        let dst_b = pfx.join("drive_c/windows/Fonts/Custom.ttf");
        symlink("/nix/store/deleted-old-runtime/LiberationSans.ttf", &dst_a).unwrap();
        fs::write(&dst_b, b"user-custom-font").unwrap();

        link_runtime_fonts(&rt, &pfx);

        assert_eq!(
            fs::read_link(&dst_a).unwrap(),
            fs::canonicalize(&font_a).unwrap()
        );
        assert_eq!(fs::read(&dst_b).unwrap(), b"user-custom-font");

        let _ = fs::remove_dir_all(&root);
    }
}
