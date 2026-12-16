//! Declarative launch planner, `kqueue` process lifecycle monitor, and Fossilize
//! shader pre-warming.

use std::collections::BTreeMap;
use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use crate::core::backend::{
    resolve_auto_backend, resolve_backend_env, sync_prefix_backend, GraphicsBackend,
};
use crate::core::prefix::{ensure_game_prefix, WINE_USER};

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

pub fn wait_pid_kqueue(pid: u32) {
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

#[derive(Debug, Clone)]
pub struct LaunchRequest {
    pub runtime_dir: PathBuf,
    pub work_dir: PathBuf,
    pub prefix_name: String,
    pub backend: GraphicsBackend,
    pub darwin_sync: bool,
    pub foz_record: Option<PathBuf>,
    pub exe_and_args: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct LaunchPlan {
    pub wine_bin: PathBuf,
    pub wineserver_bin: PathBuf,
    pub prefix_dir: PathBuf,
    pub backend: GraphicsBackend,
    pub args: Vec<String>,
    pub env: BTreeMap<String, String>,
}

fn resolve_target_exe_path(prefix_dir: &Path, exe_arg: Option<&str>) -> Option<PathBuf> {
    let raw = exe_arg?;
    let direct = PathBuf::from(raw);
    if direct.is_file() {
        return Some(direct);
    }
    let norm = raw.replace('\\', "/");
    if let Some(rest) = norm.strip_prefix("C:/").or_else(|| norm.strip_prefix("c:/")) {
        let p = prefix_dir.join("drive_c").join(rest);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Some(rest) = norm.strip_prefix("Z:/").or_else(|| norm.strip_prefix("z:/")) {
        let p = PathBuf::from("/").join(rest);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

pub fn prepare_launch(req: &LaunchRequest) -> io::Result<LaunchPlan> {
    let real_rt = fs::canonicalize(&req.runtime_dir).unwrap_or_else(|_| req.runtime_dir.clone());
    let prefix_dir = ensure_game_prefix(&req.work_dir, &real_rt, &req.prefix_name)?;
    let target_exe = resolve_target_exe_path(&prefix_dir, req.exe_and_args.first().map(String::as_str));
    let effective_backend = resolve_auto_backend(&real_rt, req.backend, target_exe.as_deref());
    let backend_env = resolve_backend_env(&real_rt, effective_backend)?;
    sync_prefix_backend(&real_rt, &prefix_dir, effective_backend)?;

    let mut env_map = BTreeMap::new();
    env_map.insert("WINEPREFIX".into(), prefix_dir.to_string_lossy().into_owned());
    env_map.insert("USER".into(), WINE_USER.into());
    env_map.insert("WINEUSERNAME".into(), WINE_USER.into());
    env_map.insert(
        "WINEDEBUG".into(),
        env::var("WINEDEBUG").unwrap_or_else(|_| "-all".into()),
    );
    env_map.insert(
        "AMPHORA_DARWIN_SYNC".into(),
        if req.darwin_sync { "1" } else { "0" }.into(),
    );
    env_map.insert("DYLD_FALLBACK_LIBRARY_PATH".into(), String::new());
    env_map.insert(
        "GST_PLUGIN_SYSTEM_PATH_1_0".into(),
        real_rt.join("lib/gstreamer-1.0").to_string_lossy().into_owned(),
    );
    env_map.insert("GST_REGISTRY_FORK".into(), "no".into());
    env_map.insert(
        "GST_REGISTRY_1_0".into(),
        prefix_dir
            .join("gst-registry.bin")
            .to_string_lossy()
            .into_owned(),
    );
    env_map.insert("WINEDLLOVERRIDES".into(), backend_env.winedlloverrides);

    if let Some(prepend) = backend_env.amphora_dll_prepend {
        env_map.insert(
            "AMPHORA_DLL_PREPEND".into(),
            prepend.to_string_lossy().into_owned(),
        );
    }
    if let Some(icd) = backend_env.vk_driver_files {
        env_map.insert("VK_DRIVER_FILES".into(), icd.to_string_lossy().into_owned());
    }

    let fex_cfg_dir = real_rt.join("share/fex-emu");
    if fex_cfg_dir.join("Config.json").is_file() {
        let fex_cfg_win = format!("Z:{}\\", fex_cfg_dir.to_string_lossy().replace('/', "\\"));
        env_map.insert(
            "FEX_APP_CONFIG_LOCATION".into(),
            env::var("FEX_APP_CONFIG_LOCATION").unwrap_or(fex_cfg_win),
        );
    }

    if let Some(foz_path) = &req.foz_record {
        env_map.insert(
            "VK_ADD_IMPLICIT_LAYER_PATH".into(),
            real_rt
                .join("lib/wine/aarch64-unix/wine.app/Contents/Resources/vulkan/implicit_layer.d")
                .to_string_lossy()
                .into_owned(),
        );
        env_map.insert("FOSSILIZE".into(), "1".into());
        env_map.insert(
            "FOSSILIZE_DUMP_PATH".into(),
            foz_path.to_string_lossy().into_owned(),
        );
    }

    Ok(LaunchPlan {
        wine_bin: real_rt.join("bin/wine"),
        wineserver_bin: real_rt.join("bin/wineserver"),
        prefix_dir,
        backend: effective_backend,
        args: req.exe_and_args.clone(),
        env: env_map,
    })
}

pub fn execute_launch(plan: &LaunchPlan) -> io::Result<i32> {
    let _ = Command::new(&plan.wineserver_bin)
        .arg("-p15")
        .env("WINEPREFIX", &plan.prefix_dir)
        .env("USER", WINE_USER)
        .env("WINEUSERNAME", WINE_USER)
        .env(
            "AMPHORA_DARWIN_SYNC",
            plan.env
                .get("AMPHORA_DARWIN_SYNC")
                .map(String::as_str)
                .unwrap_or("1"),
        )
        .env("DYLD_FALLBACK_LIBRARY_PATH", "")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    let mut cmd = Command::new(&plan.wine_bin);
    cmd.args(&plan.args);
    for (k, v) in &plan.env {
        cmd.env(k, v);
    }

    let mut child = cmd.spawn()?;
    wait_pid_kqueue(child.id());
    let status = child.wait()?;
    Ok(status.code().unwrap_or(1))
}

pub fn prewarm_fossilize(rt: &Path, foz: &Path, cache_dir: &Path) -> io::Result<bool> {
    fs::create_dir_all(cache_dir)?;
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
        .env("MESA_SHADER_CACHE_DIR", cache_dir)
        .env("MESA_KK_ASYNC_DRAWS", "0")
        .status()?;
    Ok(st.success())
}
