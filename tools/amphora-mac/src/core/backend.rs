//! Clean per-backend graphics isolation with zero runtime overlay copying.
//!
//! Architecture:
//! - The `_base` prefix stays 100% pure Wine (no pre-seeded DXVK, vkd3d-proton,
//!   or `winemetal.dll` symlinks).
//! - The immutable runtime tree is executed directly (zero copying of `bin/`,
//!   `wine.app`, `ntdll.so`, or `winemetal.so`).
//! - Builtin Direct-Metal sidecars (`dxmt` or `mullion`) are resolved directly
//!   from `<rt>/lib/wine/{dxmt,mullion}` via `AMPHORA_DLL_PREPEND` (Wine 12
//!   patch `0008-ntdll-amphora-dll-prepend.patch`), which searches the sidecar
//!   ahead of `<rt>/lib/wine` for both PE builtins and `aarch64-unix/winemetal.so`.
//! - Native PE translation layers (`dxvk`, `vkd3d-proton`) are linked cleanly
//!   into the target game prefix's `system32` / `syswow64` and reverted back to
//!   Wine stubs whenever a prefix switches backends.

use std::fs;
use std::io;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GraphicsBackend {
    /// Community-consensus macOS routing:
    /// D3D10/11 -> DXMT (Metal), D3D12 -> vkd3d-proton + KosmicKrisp,
    /// D3D8/9 -> DXVK + KosmicKrisp, Vulkan/OpenGL -> KosmicKrisp.
    Auto,
    /// Direct3D 10/11 via DXMT (Metal) + D3D8/9 DXVK + D3D12 vkd3d-proton.
    Dxmt,
    /// Direct3D 10/11/12 via Mullion (Metal 4) + D3D8/9 DXVK.
    Mullion,
    /// All D3D via DXVK + vkd3d-proton over KosmicKrisp (Vulkan 1.4 -> Metal 4).
    Vulkan,
}

impl GraphicsBackend {
    pub fn parse(s: &str) -> Result<Self, String> {
        match s.to_ascii_lowercase().as_str() {
            "auto" => Ok(Self::Auto),
            "dxmt" => Ok(Self::Dxmt),
            "mullion" | "metal" => Ok(Self::Mullion),
            "vulkan" | "kosmickrisp" | "kk" => Ok(Self::Vulkan),
            other => Err(format!(
                "unknown backend '{other}' (expected auto|dxmt|mullion|vulkan)"
            )),
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Dxmt => "dxmt",
            Self::Mullion => "mullion",
            Self::Vulkan => "vulkan",
        }
    }

    /// Optional builtin sidecar directory under `<rt>/lib/wine/`.
    pub fn sidecar_dir_name(self) -> Option<&'static str> {
        match self {
            Self::Auto | Self::Dxmt => Some("dxmt"),
            Self::Mullion => Some("mullion"),
            Self::Vulkan => None,
        }
    }

    /// Native PE DLLs linked into the game prefix's `system32` / `syswow64`.
    pub fn native_mappings(self) -> &'static [(&'static str, &'static [&'static str])] {
        match self {
            Self::Auto | Self::Dxmt => &[
                ("dxvk", &["d3d8.dll", "d3d9.dll"]),
                ("vkd3d-proton", &["d3d12.dll", "d3d12core.dll"]),
            ],
            Self::Mullion => &[("dxvk", &["d3d8.dll", "d3d9.dll"])],
            Self::Vulkan => &[
                (
                    "dxvk",
                    &[
                        "d3d8.dll",
                        "d3d9.dll",
                        "d3d10core.dll",
                        "d3d11.dll",
                        "dxgi.dll",
                    ],
                ),
                ("vkd3d-proton", &["d3d12.dll", "d3d12core.dll"]),
            ],
        }
    }

    pub fn winedlloverrides(self) -> &'static str {
        match self {
            Self::Auto | Self::Dxmt => {
                "mscoree,mshtml=;d3d8,d3d9,d3d12,d3d12core=n;d3d10core,d3d11,dxgi,winemetal=b"
            }
            Self::Mullion => {
                "mscoree,mshtml=;d3d8,d3d9=n;d3d10core,d3d11,d3d12,d3d12core,dxgi,winemetal=b"
            }
            Self::Vulkan => "mscoree,mshtml=;d3d8,d3d9,d3d10core,d3d11,dxgi,d3d12,d3d12core=n",
        }
    }
}

/// All graphics translation DLLs whose prefix symlinks are managed by Amphora.
const MANAGED_D3D_DLLS: &[&str] = &[
    "d3d8.dll",
    "d3d9.dll",
    "d3d10core.dll",
    "d3d11.dll",
    "dxgi.dll",
    "d3d12.dll",
    "d3d12core.dll",
];

#[derive(Debug, Clone)]
pub struct BackendEnv {
    pub amphora_dll_prepend: Option<PathBuf>,
    pub vk_driver_files: Option<PathBuf>,
    pub winedlloverrides: String,
}

/// Validates that the runtime contains the requested backend's sidecar (if any)
/// and computes the environment variables required to launch against the
/// immutable runtime tree with zero binary copies.
pub fn resolve_backend_env(rt: &Path, backend: GraphicsBackend) -> io::Result<BackendEnv> {
    let real_rt = fs::canonicalize(rt).unwrap_or_else(|_| rt.to_path_buf());
    let amphora_dll_prepend = if let Some(sc) = backend.sidecar_dir_name() {
        let dir = real_rt.join("lib/wine").join(sc);
        if !dir.join("aarch64-unix/winemetal.so").is_file() {
            return Err(io::Error::new(
                io::ErrorKind::NotFound,
                format!(
                    "sidecar '{sc}' not found under {} (missing lib/wine/{sc}/aarch64-unix/winemetal.so)",
                    real_rt.display()
                ),
            ));
        }
        Some(dir)
    } else {
        None
    };

    let icd = real_rt.join(
        "lib/wine/aarch64-unix/wine.app/Contents/Resources/vulkan/icd.d/kosmickrisp_icd.json",
    );
    let vk_driver_files = if icd.is_file() { Some(icd) } else { None };

    Ok(BackendEnv {
        amphora_dll_prepend,
        vk_driver_files,
        winedlloverrides: backend.winedlloverrides().to_string(),
    })
}

/// Synchronizes ONLY the target game prefix's managed D3D symlinks to match
/// `backend` + `rt`. Switching backends cleanly reverts previously native-linked
/// DLLs back to Wine's builtin stubs and strips any legacy `winemetal.dll` link.
pub fn sync_prefix_backend(rt: &Path, prefix: &Path, backend: GraphicsBackend) -> io::Result<()> {
    let real_rt = fs::canonicalize(rt).unwrap_or_else(|_| rt.to_path_buf());
    let stamp_path = prefix.join(".amphora-backend");
    let expected = format!("v2:{}:{}\n", backend.id(), real_rt.display());
    if let Ok(cur) = fs::read_to_string(&stamp_path) {
        if cur == expected {
            return Ok(());
        }
    }

    let mappings = backend.native_mappings();
    for (rt_arch, pfx_sub) in [
        ("aarch64-windows", "drive_c/windows/system32"),
        ("i386-windows", "drive_c/windows/syswow64"),
    ] {
        let dst_dir = prefix.join(pfx_sub);
        if !dst_dir.is_dir() {
            continue;
        }
        // Wine 12's PE import loader checks system32/syswow64 for a file entry
        // before resolving a builtin DLL (such as winemetal.dll) from
        // AMPHORA_DLL_PREPEND. Link the active sidecar's winemetal.dll into the
        // game prefix only when using a Metal sidecar, and remove it for Vulkan.
        let wm_dst = dst_dir.join("winemetal.dll");
        if fs::symlink_metadata(&wm_dst).is_ok() {
            let _ = fs::remove_file(&wm_dst);
        }
        if let Some(sc) = backend.sidecar_dir_name() {
            let wm_src = real_rt.join("lib/wine").join(sc).join(rt_arch).join("winemetal.dll");
            if wm_src.is_file() {
                symlink(wm_src, &wm_dst)?;
            }
        }

        for dll in MANAGED_D3D_DLLS {
            let dst = dst_dir.join(dll);
            let native_src = mappings
                .iter()
                .find(|(_, list)| list.contains(dll))
                .map(|(dir, _)| real_rt.join("lib/wine").join(dir).join(rt_arch).join(dll))
                .filter(|p| p.is_file());

            if let Some(src) = native_src {
                let _ = fs::remove_file(&dst);
                symlink(src, &dst)?;
            } else {
                // Revert to Wine's builtin stub (if one exists) or remove stale native link.
                let wine_stub = real_rt.join("lib/wine").join(rt_arch).join(dll);
                let _ = fs::remove_file(&dst);
                if wine_stub.is_file() {
                    symlink(wine_stub, &dst)?;
                }
            }
        }
    }

    fs::write(&stamp_path, expected)?;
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
        let dir = std::env::temp_dir().join(format!("amphora-backend-{tag}-{nanos}"));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn switching_backends_keeps_symlinks_isolated_and_removes_legacy_winemetal() {
        let root = temp_dir("switch");
        let rt = root.join("rt");
        let pfx = root.join("pfx");

        for rel in [
            "lib/wine/aarch64-windows/d3d11.dll",
            "lib/wine/aarch64-windows/dxgi.dll",
            "lib/wine/aarch64-windows/d3d12.dll",
            "lib/wine/dxvk/aarch64-windows/d3d9.dll",
            "lib/wine/dxvk/aarch64-windows/d3d11.dll",
            "lib/wine/dxvk/aarch64-windows/dxgi.dll",
            "lib/wine/vkd3d-proton/aarch64-windows/d3d12.dll",
            "lib/wine/vkd3d-proton/aarch64-windows/d3d12core.dll",
            "lib/wine/dxmt/aarch64-unix/winemetal.so",
            "lib/wine/dxmt/aarch64-windows/winemetal.dll",
            "lib/wine/mullion/aarch64-unix/winemetal.so",
            "lib/wine/mullion/aarch64-windows/winemetal.dll",
        ] {
            let p = rt.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, b"stub").unwrap();
        }
        fs::create_dir_all(pfx.join("drive_c/windows/system32")).unwrap();
        fs::write(pfx.join("drive_c/windows/system32/winemetal.dll"), b"stale").unwrap();

        // 1. Vulkan backend links DXVK d3d11 + vkd3d d3d12 and removes stale winemetal.dll.
        sync_prefix_backend(&rt, &pfx, GraphicsBackend::Vulkan).unwrap();
        assert!(!pfx.join("drive_c/windows/system32/winemetal.dll").exists());
        let d3d11_vk = fs::read_link(pfx.join("drive_c/windows/system32/d3d11.dll")).unwrap();
        assert!(d3d11_vk.to_string_lossy().contains("/dxvk/"));
        let d3d12_vk = fs::read_link(pfx.join("drive_c/windows/system32/d3d12.dll")).unwrap();
        assert!(d3d12_vk.to_string_lossy().contains("/vkd3d-proton/"));

        // 2. Switch to Auto (DXMT D3D11 + vkd3d D3D12): d3d11 reverts to Wine builtin stub,
        //    d3d12 stays vkd3d, and winemetal.dll points at dxmt.
        sync_prefix_backend(&rt, &pfx, GraphicsBackend::Auto).unwrap();
        let d3d11_auto = fs::read_link(pfx.join("drive_c/windows/system32/d3d11.dll")).unwrap();
        assert!(!d3d11_auto.to_string_lossy().contains("/dxvk/"));
        let d3d12_auto = fs::read_link(pfx.join("drive_c/windows/system32/d3d12.dll")).unwrap();
        assert!(d3d12_auto.to_string_lossy().contains("/vkd3d-proton/"));
        let wm_auto = fs::read_link(pfx.join("drive_c/windows/system32/winemetal.dll")).unwrap();
        assert!(wm_auto.to_string_lossy().contains("/dxmt/"));

        // 3. Switch to Mullion: d3d12 reverts to Wine builtin stub and winemetal.dll points at mullion.
        sync_prefix_backend(&rt, &pfx, GraphicsBackend::Mullion).unwrap();
        let d3d12_mul = fs::read_link(pfx.join("drive_c/windows/system32/d3d12.dll")).unwrap();
        assert!(!d3d12_mul.to_string_lossy().contains("/vkd3d-proton/"));
        assert!(!pfx.join("drive_c/windows/system32/d3d12core.dll").exists());
        let wm_mul = fs::read_link(pfx.join("drive_c/windows/system32/winemetal.dll")).unwrap();
        assert!(wm_mul.to_string_lossy().contains("/mullion/"));

        let _ = fs::remove_dir_all(&root);
    }
}
