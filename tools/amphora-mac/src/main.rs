use std::env;
use std::ffi::CString;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::time::Instant;

const CLONE_NOFOLLOW: u32 = 0x0001;
const EVFILT_PROC: i16 = -5;
const EV_ADD: u16 = 0x0001;
const EV_ONESHOT: u16 = 0x0010;
const NOTE_EXIT: u32 = 0x80000000;

#[repr(C)]
#[derive(Clone, Copy)]
struct Kevent {
    ident: usize,
    filter: i16,
    flags: u16,
    fflags: u32,
    data: isize,
    udata: *mut core::ffi::c_void,
}

extern "C" {
    fn clonefile(src: *const i8, dst: *const i8, flags: u32) -> i32;
    fn kqueue() -> i32;
    fn kevent(
        kq: i32,
        changelist: *const Kevent,
        nchanges: i32,
        eventlist: *mut Kevent,
        nevents: i32,
        timeout: *const core::ffi::c_void,
    ) -> i32;
    fn close(fd: i32) -> i32;
}

fn apfs_clone(src: &Path, dst: &Path) -> io::Result<()> {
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

fn copy_dir_recursive(src: &Path, dst: &Path) -> io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let s = entry.path();
        let d = dst.join(entry.file_name());
        let meta = fs::symlink_metadata(&s)?;
        if meta.file_type().is_symlink() {
            let target = fs::read_link(&s)?;
            symlink(target, d)?;
        } else if meta.is_dir() {
            copy_dir_recursive(&s, &d)?;
        } else {
            fs::copy(&s, &d)?;
            let mut perms = meta.permissions();
            let _ = fs::set_permissions(&d, perms.clone());
            // Keep writable for overlay updates if needed.
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                perms.set_mode(perms.mode() | 0o200);
                let _ = fs::set_permissions(&d, perms);
            }
        }
    }
    Ok(())
}

fn wait_pid_kqueue(pid: u32) {
    let kq = unsafe { kqueue() };
    if kq < 0 {
        return;
    }
    let chg = Kevent {
        ident: pid as usize,
        filter: EVFILT_PROC,
        flags: EV_ADD | EV_ONESHOT,
        fflags: NOTE_EXIT,
        data: 0,
        udata: core::ptr::null_mut(),
    };
    let mut ev = chg;
    let _ = unsafe { kevent(kq, &chg, 1, &mut ev, 1, core::ptr::null()) };
    unsafe { close(kq) };
}

fn repo_root() -> PathBuf {
    if let Ok(r) = env::var("AMPHORA_MACOS_ROOT") {
        return PathBuf::from(r);
    }
    if let Ok(cwd) = env::current_dir() {
        for anc in cwd.ancestors() {
            if anc.join("pins.json").is_file() || anc.join("pins.env").is_file() {
                return anc.to_path_buf();
            }
        }
    }
    let exe = env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
    for anc in exe.ancestors() {
        if anc.join("pins.json").is_file() || anc.join("pins.env").is_file() {
            return anc.to_path_buf();
        }
    }
    env::current_dir().unwrap_or_else(|_| PathBuf::from("."))
}

fn work_root(root: &Path) -> PathBuf {
    if let Ok(w) = env::var("AMPHORA_WORK_DIR") {
        return PathBuf::from(w);
    }
    if root.join("pins.json").is_file() || root.join("pins.env").is_file() {
        return root.join("work");
    }
    if let Ok(home) = env::var("HOME") {
        return PathBuf::from(home).join("Library/Caches/Amphora");
    }
    root.join("work")
}

fn resolve_runtime(override_rt: Option<&str>, root: &Path) -> PathBuf {
    if let Some(p) = override_rt {
        return PathBuf::from(p);
    }
    if let Ok(r) = env::var("AMPHORA_RUNTIME_DIR") {
        return PathBuf::from(r);
    }
    let candidates = [
        root.join("result/unpacked"),
        root.join("out/runtime-dist"),
        root.join("out/runtime"),
    ];
    for c in &candidates {
        if c.join("bin/wine").is_file() {
            return c.clone();
        }
    }
    if let Ok(exe) = env::current_exe() {
        if let Some(share_rt) = exe
            .parent()
            .and_then(|p| p.parent())
            .map(|p| p.join("share/amphora-runtime"))
        {
            if share_rt.join("bin/wine").is_file() {
                return share_rt;
            }
        }
    }
    candidates[0].clone()
}

fn prefixes_root(work: &Path) -> PathBuf {
    work.join("Prefixes.noindex")
}

fn link_dir_entries(src_dir: &Path, dst_dir: &Path) -> io::Result<()> {
    fs::create_dir_all(dst_dir)?;
    for entry in fs::read_dir(src_dir)? {
        let entry = entry?;
        let dst = dst_dir.join(entry.file_name());
        let _ = fs::remove_file(&dst);
        symlink(entry.path(), dst)?;
    }
    Ok(())
}

/// Materializes a lightweight overlay runtime (<3 MiB on disk, cross-volume safe)
/// that combines the base runtime with a Direct-Metal sidecar (`mullion` or `dxmt`)
/// while keeping the exact same `wine` binary cdhash for `amfi-allow`.
fn ensure_metal_runtime(work: &Path, rt: &Path, sidecar: &str) -> io::Result<PathBuf> {
    let real_rt = fs::canonicalize(rt)?;
    let sidecar_dir = real_rt.join("lib/wine").join(sidecar);
    if !sidecar_dir.join("aarch64-unix/winemetal.so").is_file() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!(
                "sidecar '{}' not found under {} (expected lib/wine/{}/aarch64-unix/winemetal.so)",
                sidecar,
                real_rt.display(),
                sidecar
            ),
        ));
    }

    let overlay = work.join(format!("runtime-{sidecar}"));
    let stamp = overlay.join(".amphora-source");
    let expected = real_rt.to_string_lossy().to_string();
    if stamp.is_file() {
        if let Ok(cur) = fs::read_to_string(&stamp) {
            if cur.trim() == expected && overlay.join("bin/wine").is_file() {
                return Ok(overlay);
            }
        }
    }

    let t0 = Instant::now();
    if overlay.exists() {
        fs::remove_dir_all(&overlay)?;
    }
    fs::create_dir_all(&overlay)?;

    // Copy bin/ so Wine resolves ../lib/wine relative to the overlay root while
    // preserving the exact binary bytes & cdhash.
    copy_dir_recursive(&real_rt.join("bin"), &overlay.join("bin"))?;

    // Symlink share/ and any top-level metadata files.
    for entry in fs::read_dir(&real_rt)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == "bin" || name == "lib" {
            continue;
        }
        symlink(entry.path(), overlay.join(name))?;
    }

    // Build lib/ with symlinks to all shared dylibs & gstreamer-1.0, plus
    // overlayable lib/wine/{aarch64-unix,aarch64-windows,i386-windows}.
    let ov_lib = overlay.join("lib");
    fs::create_dir_all(&ov_lib)?;
    for entry in fs::read_dir(real_rt.join("lib"))? {
        let entry = entry?;
        let name = entry.file_name();
        if name == "wine" {
            continue;
        }
        symlink(entry.path(), ov_lib.join(name))?;
    }

    let ov_wine = ov_lib.join("wine");
    fs::create_dir_all(&ov_wine)?;
    for entry in fs::read_dir(real_rt.join("lib/wine"))? {
        let entry = entry?;
        let name = entry.file_name();
        if name == "aarch64-unix" || name == "aarch64-windows" || name == "i386-windows" {
            continue;
        }
        symlink(entry.path(), ov_wine.join(name))?;
    }

    // aarch64-unix: copy wine.app & ntdll.so (ntdll uses dladdr() to resolve
    // its relative dll_dir, so symlinking ntdll.so would resolve back to the
    // Nix store base runtime), symlink all other unixlibs, then overlay winemetal.so.
    let src_unix = real_rt.join("lib/wine/aarch64-unix");
    let dst_unix = ov_wine.join("aarch64-unix");
    fs::create_dir_all(&dst_unix)?;
    for entry in fs::read_dir(&src_unix)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == "wine.app" {
            copy_dir_recursive(&entry.path(), &dst_unix.join("wine.app"))?;
        } else if name == "ntdll.so" {
            fs::copy(entry.path(), dst_unix.join("ntdll.so"))?;
        } else {
            symlink(entry.path(), dst_unix.join(name))?;
        }
    }
    let _ = fs::remove_file(dst_unix.join("winemetal.so"));
    fs::copy(
        sidecar_dir.join("aarch64-unix/winemetal.so"),
        dst_unix.join("winemetal.so"),
    )?;

    // aarch64-windows & i386-windows: symlink base DLLs, then overlay sidecar builtins.
    for arch in ["aarch64-windows", "i386-windows"] {
        let base_arch = real_rt.join("lib/wine").join(arch);
        if !base_arch.is_dir() {
            continue;
        }
        let dst_arch = ov_wine.join(arch);
        link_dir_entries(&base_arch, &dst_arch)?;
        let sc_arch = sidecar_dir.join(arch);
        if sc_arch.is_dir() {
            for entry in fs::read_dir(&sc_arch)? {
                let entry = entry?;
                let dst = dst_arch.join(entry.file_name());
                let _ = fs::remove_file(&dst);
                symlink(entry.path(), dst)?;
            }
        }
    }

    fs::write(&stamp, format!("{expected}\n"))?;
    eprintln!(
        "==> Materialized thin '{}' overlay runtime in {:.1} ms",
        sidecar,
        t0.elapsed().as_secs_f64() * 1000.0
    );
    Ok(overlay)
}

fn link_runtime_fonts(rt: &Path, prefix: &Path) {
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

fn ensure_base_prefix(work: &Path, rt: &Path) -> io::Result<PathBuf> {
    let base = prefixes_root(work).join("_base");
    if base.join("system.reg").is_file() {
        link_runtime_fonts(rt, &base);
        return Ok(base);
    }
    fs::create_dir_all(&base)?;
    let t0 = Instant::now();
    eprintln!("==> Initializing base Wine prefix at {}", base.display());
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

    for (dir, dlls) in [
        (
            "dxvk",
            &[
                "d3d8.dll",
                "d3d9.dll",
                "d3d10core.dll",
                "d3d11.dll",
                "dxgi.dll",
            ][..],
        ),
        ("vkd3d-proton", &["d3d12.dll", "d3d12core.dll"][..]),
    ] {
        for dll in dlls {
            let src64 = rt
                .join("lib/wine")
                .join(dir)
                .join("aarch64-windows")
                .join(dll);
            let dst64 = base.join("drive_c/windows/system32").join(dll);
            if src64.is_file() {
                let _ = fs::remove_file(&dst64);
                let _ = symlink(fs::canonicalize(&src64).unwrap_or(src64), &dst64);
            }
            let src32 = rt
                .join("lib/wine")
                .join(dir)
                .join("i386-windows")
                .join(dll);
            let dst32 = base.join("drive_c/windows/syswow64").join(dll);
            if src32.is_file() {
                let _ = fs::remove_file(&dst32);
                let _ = symlink(fs::canonicalize(&src32).unwrap_or(src32), &dst32);
            }
        }
    }
    eprintln!("==> Base prefix ready in {:.2}s", t0.elapsed().as_secs_f64());
    Ok(base)
}

fn ensure_game_prefix(work: &Path, rt: &Path, name: &str) -> io::Result<PathBuf> {
    let pfx = prefixes_root(work).join(name);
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

fn cmd_run(root: &Path, work: &Path, args: &[String]) -> ExitCode {
    let mut prefix_name = "default".to_string();
    let mut backend = "vulkan".to_string();
    let mut sync_on = true;
    let mut foz_record: Option<String> = None;
    let mut rt_override: Option<String> = None;
    let mut idx = 0;

    while idx < args.len() {
        match args[idx].as_str() {
            "--runtime" if idx + 1 < args.len() => {
                rt_override = Some(args[idx + 1].clone());
                idx += 2;
            }
            "--prefix" if idx + 1 < args.len() => {
                prefix_name = args[idx + 1].clone();
                idx += 2;
            }
            "--backend" if idx + 1 < args.len() => {
                backend = args[idx + 1].clone();
                idx += 2;
            }
            "--sync" if idx + 1 < args.len() => {
                sync_on = args[idx + 1] != "off" && args[idx + 1] != "0";
                idx += 2;
            }
            "--foz-record" if idx + 1 < args.len() => {
                foz_record = Some(args[idx + 1].clone());
                idx += 2;
            }
            "--" => {
                idx += 1;
                break;
            }
            _ => break,
        }
    }
    if idx >= args.len() {
        eprintln!("usage: amphora-mac run [--runtime DIR] [--prefix NAME] [--backend vulkan|metal|dxmt] [--sync on|off] [--foz-record PATH] [--] <exe> [args...]");
        return ExitCode::from(2);
    }

    let base_rt = resolve_runtime(rt_override.as_deref(), root);
    let rt = match backend.as_str() {
        "metal" | "mullion" => match ensure_metal_runtime(work, &base_rt, "mullion") {
            Ok(p) => p,
            Err(e) => {
                eprintln!("error preparing Mullion Metal runtime: {e}");
                return ExitCode::from(1);
            }
        },
        "dxmt" => match ensure_metal_runtime(work, &base_rt, "dxmt") {
            Ok(p) => p,
            Err(e) => {
                eprintln!("error preparing DXMT Metal runtime: {e}");
                return ExitCode::from(1);
            }
        },
        _ => base_rt.clone(),
    };

    let pfx = match ensure_game_prefix(work, &base_rt, &prefix_name) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("error preparing prefix: {e}");
            return ExitCode::from(1);
        }
    };

    // Wine 12's loader requires a file entry in system32/syswow64 to resolve a
    // builtin DLL imported by DXMT/Mullion (e.g. winemetal.dll). Ensure it is
    // linked into the prefix when using a Direct-Metal sidecar backend.
    if matches!(backend.as_str(), "metal" | "mullion" | "dxmt") {
        for (src_sub, dst_sub) in [
            ("lib/wine/aarch64-windows/winemetal.dll", "drive_c/windows/system32/winemetal.dll"),
            ("lib/wine/i386-windows/winemetal.dll", "drive_c/windows/syswow64/winemetal.dll"),
        ] {
            let src = rt.join(src_sub);
            let dst = pfx.join(dst_sub);
            if src.exists() {
                let _ = fs::remove_file(&dst);
                let _ = symlink(fs::canonicalize(&src).unwrap_or(src), &dst);
            }
        }
    }

    let _ = Command::new(rt.join("bin/wineserver"))
        .arg("-p15")
        .env("WINEPREFIX", &pfx)
        .env("AMPHORA_DARWIN_SYNC", if sync_on { "1" } else { "0" })
        .env("DYLD_FALLBACK_LIBRARY_PATH", "")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let fex_cache = work.join("fex-diskcache");
    let _ = fs::create_dir_all(&fex_cache);
    let fex_cache_win = format!(
        "Z:{}\\",
        fex_cache.to_string_lossy().replace('/', "\\")
    );

    let mut cmd = Command::new(rt.join("bin/wine"));
    cmd.args(&args[idx..])
        .env("WINEPREFIX", &pfx)
        .env(
            "WINEDEBUG",
            env::var("WINEDEBUG").unwrap_or_else(|_| "-all".into()),
        )
        .env("AMPHORA_DARWIN_SYNC", if sync_on { "1" } else { "0" })
        .env("DYLD_FALLBACK_LIBRARY_PATH", "")
        .env("GST_PLUGIN_SYSTEM_PATH_1_0", rt.join("lib/gstreamer-1.0"))
        .env("GST_REGISTRY_FORK", "no")
        .env("GST_REGISTRY_1_0", pfx.join("gst-registry.bin"))
        .env(
            "FEX_DISKCACHE",
            env::var("FEX_DISKCACHE").unwrap_or_else(|_| "1".into()),
        )
        .env(
            "FEX_DISKCACHEPATH",
            env::var("FEX_DISKCACHEPATH").unwrap_or(fex_cache_win),
        );

    if backend == "metal" || backend == "mullion" {
        cmd.env("WINEDLLPATH", rt.join("lib/wine")).env(
            "WINEDLLOVERRIDES",
            "mscoree,mshtml=;d3d10core,d3d11,d3d12,d3d12core,dxgi,winemetal=b",
        );
    } else if backend == "dxmt" {
        cmd.env("WINEDLLPATH", rt.join("lib/wine")).env(
            "WINEDLLOVERRIDES",
            "mscoree,mshtml=;d3d10core,d3d11,dxgi,winemetal=b",
        );
    } else {
        cmd.env(
            "VK_DRIVER_FILES",
            rt.join("lib/wine/aarch64-unix/wine.app/Contents/Resources/vulkan/icd.d/kosmickrisp_icd.json"),
        )
        .env(
            "WINEDLLOVERRIDES",
            "mscoree,mshtml=;d3d8,d3d9,d3d10core,d3d11,dxgi,d3d12,d3d12core=n",
        );
    }

    if let Some(foz_path) = foz_record {
        cmd.env(
            "VK_ADD_IMPLICIT_LAYER_PATH",
            rt.join("lib/wine/aarch64-unix/wine.app/Contents/Resources/vulkan/implicit_layer.d"),
        )
        .env("FOSSILIZE", "1")
        .env("FOSSILIZE_DUMP_PATH", foz_path);
    }

    match cmd.spawn() {
        Ok(mut child) => {
            wait_pid_kqueue(child.id());
            match child.wait() {
                Ok(st) => ExitCode::from(st.code().unwrap_or(1) as u8),
                Err(e) => {
                    eprintln!("wait failed: {e}");
                    ExitCode::from(1)
                }
            }
        }
        Err(e) => {
            eprintln!("failed to spawn wine: {e}");
            ExitCode::from(1)
        }
    }
}

fn cmd_prewarm(root: &Path, work: &Path, args: &[String]) -> ExitCode {
    if args.is_empty() {
        eprintln!("usage: amphora-mac prewarm <archive.foz> [cache-dir]");
        return ExitCode::from(2);
    }
    let foz = Path::new(&args[0]);
    let cache_dir = if args.len() > 1 {
        PathBuf::from(&args[1])
    } else {
        work.join("shader-cache")
    };
    let _ = fs::create_dir_all(&cache_dir);
    let rt = resolve_runtime(None, root);
    let replay = rt.join("bin/fossilize-replay");
    let icd = rt.join(
        "lib/wine/aarch64-unix/wine.app/Contents/Resources/vulkan/icd.d/kosmickrisp_icd.json",
    );
    let cache_bin = cache_dir.join("kk_pipeline_cache.bin");
    let st = Command::new(&replay)
        .args(["--num-threads", "4", "--on-disk-pipeline-cache"])
        .arg(&cache_bin)
        .arg(foz)
        .env("DYLD_FALLBACK_LIBRARY_PATH", "")
        .env("VK_DRIVER_FILES", &icd)
        .env("MESA_SHADER_CACHE_DIR", &cache_dir)
        .env("MESA_KK_ASYNC_DRAWS", "0")
        .status();
    match st {
        Ok(s) if s.success() => ExitCode::SUCCESS,
        _ => ExitCode::from(1),
    }
}

fn cmd_save_snapshot(root: &Path, work: &Path, export: bool, args: &[String]) -> ExitCode {
    if args.len() < 2 {
        eprintln!(
            "usage: amphora-mac {} <prefix-name> <snapshot.tar.gz>",
            if export { "save-export" } else { "save-import" }
        );
        return ExitCode::from(2);
    }
    let pfx = prefixes_root(work).join(&args[0]);
    let users_dir = pfx.join("drive_c/users");
    let archive = Path::new(&args[1]);
    if export {
        if !users_dir.is_dir() {
            eprintln!("prefix '{}' has no drive_c/users directory", args[0]);
            return ExitCode::from(1);
        }
        let st = Command::new("tar")
            .args(["-czf"])
            .arg(archive)
            .args(["-C"])
            .arg(pfx.join("drive_c"))
            .arg("users")
            .status();
        match st {
            Ok(s) if s.success() => {
                eprintln!("==> Exported UserSnapshot to {}", archive.display());
                ExitCode::SUCCESS
            }
            _ => ExitCode::from(1),
        }
    } else {
        let rt = resolve_runtime(None, root);
        if let Err(e) = ensure_game_prefix(work, &rt, &args[0]) {
            eprintln!("error preparing prefix: {e}");
            return ExitCode::from(1);
        }
        let st = Command::new("tar")
            .args(["-xzf"])
            .arg(archive)
            .args(["-C"])
            .arg(pfx.join("drive_c"))
            .status();
        match st {
            Ok(s) if s.success() => {
                eprintln!("==> Imported UserSnapshot into prefix '{}'", args[0]);
                ExitCode::SUCCESS
            }
            _ => ExitCode::from(1),
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = env::args().collect();
    let root = repo_root();
    let work = work_root(&root);
    if args.len() < 2 {
        eprintln!("amphora-mac — native ARM64 macOS Amphora runtime CLI");
        eprintln!("Commands:");
        eprintln!("  init-base [--runtime DIR]                                  Initialize base prefix template");
        eprintln!("  run [--runtime DIR] [--prefix P] [--backend vulkan|metal|dxmt] [--sync on|off] [--foz-record F] [--] <exe> [args]");
        eprintln!("  prewarm <archive.foz> [cache-dir]                          Pre-warm KosmicKrisp Metal 4 shader cache");
        eprintln!("  save-export <prefix> <snapshot.tar.gz>                     Export Android<->Mac UserSnapshot");
        eprintln!("  save-import <prefix> <snapshot.tar.gz>                     Import Android<->Mac UserSnapshot");
        return ExitCode::from(2);
    }
    match args[1].as_str() {
        "init-base" => {
            let rt_ov = if args.len() >= 4 && args[2] == "--runtime" {
                Some(args[3].as_str())
            } else {
                None
            };
            let rt = resolve_runtime(rt_ov, &root);
            match ensure_base_prefix(&work, &rt) {
                Ok(_) => ExitCode::SUCCESS,
                Err(e) => {
                    eprintln!("init-base failed: {e}");
                    ExitCode::from(1)
                }
            }
        }
        "run" => cmd_run(&root, &work, &args[2..]),
        "prewarm" => cmd_prewarm(&root, &work, &args[2..]),
        "save-export" => cmd_save_snapshot(&root, &work, true, &args[2..]),
        "save-import" => cmd_save_snapshot(&root, &work, false, &args[2..]),
        other => {
            eprintln!("unknown subcommand: {other}");
            ExitCode::from(2)
        }
    }
}
