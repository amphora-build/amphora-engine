//! Thin CLI entrypoint for `amphora-mac`.
//! All reusable control-plane logic lives in `mod core` so it can be extracted
//! cleanly into `amphora-core` (Rust + UniFFI).

mod core;

use std::collections::BTreeMap;
use std::env;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use crate::core::backend::GraphicsBackend;
use crate::core::backup::{
    export_prefix_backup, import_prefix_backup_with_base, BackupExportMeta,
};
use crate::core::manifest::RuntimeManifest;
use crate::core::prefix::{
    base_prefix_path, ensure_base_prefix, ensure_game_prefix, game_prefix_path,
};
use crate::core::runner::{execute_launch, prepare_launch, prewarm_fossilize, LaunchRequest};

fn repo_root() -> PathBuf {
    if let Ok(r) = env::var("AMPHORA_MACOS_ROOT") {
        return PathBuf::from(r);
    }
    if let Ok(cwd) = env::current_dir() {
        for anc in cwd.ancestors() {
            if anc.join("pins.json").is_file() {
                return anc.to_path_buf();
            }
        }
    }
    let exe = env::current_exe().unwrap_or_else(|_| PathBuf::from("."));
    for anc in exe.ancestors() {
        if anc.join("pins.json").is_file() {
            return anc.to_path_buf();
        }
    }
    env::current_dir().unwrap_or_else(|_| PathBuf::from("."))
}

fn work_root(root: &Path) -> PathBuf {
    if let Ok(w) = env::var("AMPHORA_WORK_DIR") {
        return PathBuf::from(w);
    }
    if root.join("pins.json").is_file() {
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

fn cmd_run(root: &Path, work: &Path, args: &[String]) -> ExitCode {
    let mut prefix_name = "default".to_string();
    let mut backend = GraphicsBackend::Auto;
    let mut sync_on = true;
    let mut foz_record: Option<PathBuf> = None;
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
                match GraphicsBackend::parse(&args[idx + 1]) {
                    Ok(b) => backend = b,
                    Err(e) => {
                        eprintln!("error: {e}");
                        return ExitCode::from(2);
                    }
                }
                idx += 2;
            }
            "--sync" if idx + 1 < args.len() => {
                sync_on = args[idx + 1] != "off" && args[idx + 1] != "0";
                idx += 2;
            }
            "--foz-record" if idx + 1 < args.len() => {
                foz_record = Some(PathBuf::from(&args[idx + 1]));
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
        eprintln!("usage: amphora-mac run [--runtime DIR] [--prefix NAME] [--backend auto|dxmt|mullion|vulkan] [--sync on|off] [--foz-record PATH] [--] <exe> [args...]");
        return ExitCode::from(2);
    }

    let rt = resolve_runtime(rt_override.as_deref(), root);
    let req = LaunchRequest {
        runtime_dir: rt,
        work_dir: work.to_path_buf(),
        prefix_name,
        backend,
        darwin_sync: sync_on,
        foz_record,
        exe_and_args: args[idx..].to_vec(),
    };
    let plan = match prepare_launch(&req) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("error preparing launch: {e}");
            return ExitCode::from(1);
        }
    };
    match execute_launch(&plan) {
        Ok(code) => ExitCode::from(code as u8),
        Err(e) => {
            eprintln!("failed to run wine: {e}");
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
    let rt = resolve_runtime(None, root);
    match prewarm_fossilize(&rt, foz, &cache_dir) {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::from(1),
        Err(e) => {
            eprintln!("prewarm failed: {e}");
            ExitCode::from(1)
        }
    }
}

fn cmd_save_export(work: &Path, args: &[String]) -> ExitCode {
    if args.len() < 2 {
        eprintln!(
            "usage: amphora-mac save-export <prefix> <backup.zip> [--title TITLE] [--exe EXE]"
        );
        return ExitCode::from(2);
    }
    let prefix_name = &args[0];
    let archive = Path::new(&args[1]);
    let mut title = prefix_name.clone();
    let mut exe_name = String::new();
    let mut i = 2;
    while i + 1 < args.len() {
        match args[i].as_str() {
            "--title" => {
                title = args[i + 1].clone();
                i += 2;
            }
            "--exe" => {
                exe_name = args[i + 1].clone();
                i += 2;
            }
            _ => i += 1,
        }
    }

    let pfx = match game_prefix_path(work, prefix_name) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("error: {e}");
            return ExitCode::from(2);
        }
    };
    let base = base_prefix_path(work);
    let tpl = if base.join("system.reg").is_file() {
        Some(base.as_path())
    } else {
        None
    };
    let meta = BackupExportMeta {
        game_title: title,
        exe_name,
        prefix_id: prefix_name.clone(),
        settings: BTreeMap::new(),
    };
    match export_prefix_backup(&pfx, tpl, &meta, archive) {
        Ok(res) => {
            eprintln!(
                "==> Exported GameBackup v2 ({} files, {} B, registry={}) to {}",
                res.files,
                res.bytes,
                res.has_registry,
                archive.display()
            );
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("save-export failed: {e}");
            ExitCode::from(1)
        }
    }
}

fn cmd_save_import(root: &Path, work: &Path, args: &[String]) -> ExitCode {
    if args.len() < 2 {
        eprintln!("usage: amphora-mac save-import <prefix> <backup.zip>");
        return ExitCode::from(2);
    }
    let prefix_name = &args[0];
    let archive = Path::new(&args[1]);
    let rt = resolve_runtime(None, root);
    let pfx = match ensure_game_prefix(work, &rt, prefix_name) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("error preparing prefix: {e}");
            return ExitCode::from(1);
        }
    };
    let base = base_prefix_path(work);
    let base_opt = if base.join("drive_c/users").is_dir() {
        Some(base.as_path())
    } else {
        None
    };
    match import_prefix_backup_with_base(&pfx, archive, base_opt) {
        Ok(res) => {
            eprintln!(
                "==> Restored GameBackup v{} ({} files, {} B, registry={}) into prefix '{}'",
                res.format, res.files, res.bytes, res.has_registry, prefix_name
            );
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("save-import failed: {e}");
            ExitCode::from(1)
        }
    }
}

fn cmd_info(root: &Path, args: &[String]) -> ExitCode {
    let rt_ov = if args.len() >= 2 && args[0] == "--runtime" {
        Some(args[1].as_str())
    } else {
        None
    };
    let rt = resolve_runtime(rt_ov, root);
    match RuntimeManifest::load(&rt) {
        Ok(m) => {
            println!("name:   {}", m.name);
            println!("format: {}", m.format);
            println!("target: {}", m.target.as_deref().unwrap_or("unknown"));
            println!("loader: {}", m.loader);
            println!("server: {}", m.server);
            ExitCode::SUCCESS
        }
        Err(e) => {
            eprintln!("failed to read runtime manifest at {}: {e}", rt.display());
            ExitCode::from(1)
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
        eprintln!("  info [--runtime DIR]                                          Inspect runtime manifest");
        eprintln!("  init-base [--runtime DIR]                                     Initialize pure-Wine base prefix");
        eprintln!("  run [--runtime DIR] [--prefix P] [--backend auto|dxmt|mullion|vulkan] [--sync on|off] [--foz-record F] [--] <exe> [args]");
        eprintln!("  prewarm <archive.foz> [cache-dir]                             Pre-warm KosmicKrisp Metal 4 shader cache");
        eprintln!("  save-export <prefix> <backup.zip> [--title T] [--exe E]       Export Android-compatible GameBackup v2 ZIP");
        eprintln!("  save-import <prefix> <backup.zip>                             Import Android-compatible GameBackup v2 ZIP");
        return ExitCode::from(2);
    }
    match args[1].as_str() {
        "info" => cmd_info(&root, &args[2..]),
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
        "save-export" => cmd_save_export(&work, &args[2..]),
        "save-import" => cmd_save_import(&root, &work, &args[2..]),
        other => {
            eprintln!("unknown subcommand: {other}");
            ExitCode::from(2)
        }
    }
}
