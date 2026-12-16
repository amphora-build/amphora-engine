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
//! - `Auto` inspects the target PE's Import + Delay-Import tables: executables
//!   importing `d3d12.dll`/`d3d12core.dll` route to `Mullion` (falling back to
//!   `Vulkan` if Mullion is absent); all other apps route to `Dxmt` with
//!   `d3d12,d3d12core=` disabled so DXMT's Metal `dxgi.dll` is never mixed with
//!   vkd3d-proton's Vulkan `d3d12.dll`.

use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom};
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GraphicsBackend {
    /// Automatic PE-aware macOS routing:
    /// D3D12 imports -> Mullion (Metal 4), otherwise -> DXMT (Metal) with
    /// `d3d12,d3d12core=` disabled + D3D8/9 DXVK + Vulkan/OpenGL KosmicKrisp.
    Auto,
    /// Direct3D 10/11 via DXMT (Metal) + D3D8/9 DXVK (`d3d12,d3d12core=` disabled).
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
            // Never mix DXMT's Metal dxgi.dll with vkd3d-proton's Vulkan d3d12.dll.
            Self::Auto | Self::Dxmt => &[("dxvk", &["d3d8.dll", "d3d9.dll"])],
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
                "mscoree,mshtml,d3d12,d3d12core=;d3d8,d3d9=n;d3d10core,d3d11,dxgi,winemetal=b"
            }
            Self::Mullion => {
                "mscoree,mshtml=;d3d8,d3d9=n;d3d10core,d3d11,d3d12,d3d12core,dxgi,winemetal=b"
            }
            Self::Vulkan => "mscoree,mshtml=;d3d8,d3d9,d3d10core,d3d11,dxgi,d3d12,d3d12core=n",
        }
    }
}

/// Bounded zero-dependency PE32/PE32+ import + delay-import scanner.
/// Returns `true` if `exe_path` statically or delay-imports `d3d12.dll` or `d3d12core.dll`.
pub fn pe_imports_d3d12(exe_path: &Path) -> bool {
    pe_imports_d3d12_inner(exe_path).unwrap_or(false)
}

fn read_exact_at(f: &mut File, off: u64, buf: &mut [u8]) -> io::Result<()> {
    f.seek(SeekFrom::Start(off))?;
    f.read_exact(buf)
}

fn le_u16(b: &[u8], o: usize) -> u16 {
    u16::from_le_bytes([b[o], b[o + 1]])
}

fn le_u32(b: &[u8], o: usize) -> u32 {
    u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
}

fn pe_imports_d3d12_inner(exe_path: &Path) -> io::Result<bool> {
    let mut f = File::open(exe_path)?;
    let mut dos = [0u8; 64];
    read_exact_at(&mut f, 0, &mut dos)?;
    if &dos[0..2] != b"MZ" {
        return Ok(false);
    }
    let e_lfanew = le_u32(&dos, 0x3C) as u64;

    let mut coff = [0u8; 24];
    read_exact_at(&mut f, e_lfanew, &mut coff)?;
    if &coff[0..4] != b"PE\0\0" {
        return Ok(false);
    }
    let num_sections = (le_u16(&coff, 6) as usize).min(96);
    let opt_hdr_size = le_u16(&coff, 20) as usize;
    if opt_hdr_size < 96 || opt_hdr_size > 4096 {
        return Ok(false);
    }

    let mut opt = vec![0u8; opt_hdr_size];
    read_exact_at(&mut f, e_lfanew + 24, &mut opt)?;
    let magic = le_u16(&opt, 0);
    let (num_rva_off, dd_off) = match magic {
        0x010B => (92usize, 96usize),  // PE32
        0x020B => (108usize, 112usize), // PE32+
        _ => return Ok(false),
    };
    if opt.len() < dd_off + 16 {
        return Ok(false);
    }
    let num_rva = (le_u32(&opt, num_rva_off) as usize).min(16);

    let read_dd = |idx: usize| -> Option<(u32, u32)> {
        if idx >= num_rva {
            return None;
        }
        let off = dd_off + idx * 8;
        if off + 8 > opt.len() {
            return None;
        }
        let rva = le_u32(&opt, off);
        let size = le_u32(&opt, off + 4);
        if rva == 0 || size == 0 {
            None
        } else {
            Some((rva, size))
        }
    };

    let import_dir = read_dd(1);
    let delay_dir = read_dd(13);
    if import_dir.is_none() && delay_dir.is_none() {
        return Ok(false);
    }

    let sec_table_off = e_lfanew + 24 + opt_hdr_size as u64;
    let mut sec_buf = vec![0u8; num_sections * 40];
    read_exact_at(&mut f, sec_table_off, &mut sec_buf)?;
    let mut sections: Vec<(u32, u32, u32, u32)> = Vec::with_capacity(num_sections);
    for i in 0..num_sections {
        let s = &sec_buf[i * 40..(i + 1) * 40];
        let vsize = le_u32(s, 8);
        let vaddr = le_u32(s, 12);
        let raw_size = le_u32(s, 16);
        let raw_ptr = le_u32(s, 20);
        sections.push((vaddr, vsize, raw_size, raw_ptr));
    }

    let rva_to_off = |rva: u32| -> Option<u64> {
        for &(va, vsz, rsz, rptr) in &sections {
            let span = vsz.max(rsz);
            if rva >= va && rva < va.saturating_add(span) {
                let delta = rva - va;
                if delta < rsz {
                    return Some(rptr as u64 + delta as u64);
                }
            }
        }
        None
    };

    let is_d3d12_name_rva = |f: &mut File, name_rva: u32| -> bool {
        let Some(off) = rva_to_off(name_rva) else {
            return false;
        };
        if f.seek(SeekFrom::Start(off)).is_err() {
            return false;
        }
        let mut buf = [0u8; 64];
        let n = f.read(&mut buf).unwrap_or(0);
        let end = buf[..n].iter().position(|&b| b == 0).unwrap_or(n);
        let Ok(name) = std::str::from_utf8(&buf[..end]) else {
            return false;
        };
        name.eq_ignore_ascii_case("d3d12.dll") || name.eq_ignore_ascii_case("d3d12core.dll")
    };

    if let Some((imp_rva, _)) = import_dir {
        if let Some(base_off) = rva_to_off(imp_rva) {
            let mut desc = [0u8; 20];
            for idx in 0..512u64 {
                if read_exact_at(&mut f, base_off + idx * 20, &mut desc).is_err() {
                    break;
                }
                if desc.iter().all(|&b| b == 0) {
                    break;
                }
                let name_rva = le_u32(&desc, 12);
                if name_rva != 0 && is_d3d12_name_rva(&mut f, name_rva) {
                    return Ok(true);
                }
            }
        }
    }

    if let Some((del_rva, _)) = delay_dir {
        if let Some(base_off) = rva_to_off(del_rva) {
            let mut desc = [0u8; 32];
            for idx in 0..512u64 {
                if read_exact_at(&mut f, base_off + idx * 32, &mut desc).is_err() {
                    break;
                }
                if desc.iter().all(|&b| b == 0) {
                    break;
                }
                let gr_attrs = le_u32(&desc, 0);
                let sz_name_rva = le_u32(&desc, 4);
                if (gr_attrs & 1) != 0 && sz_name_rva != 0 && is_d3d12_name_rva(&mut f, sz_name_rva)
                {
                    return Ok(true);
                }
            }
        }
    }

    Ok(false)
}

/// Resolves `GraphicsBackend::Auto` to a concrete backend (`Mullion`, `Dxmt`, or `Vulkan`)
/// based on PE import inspection and installed sidecar availability.
pub fn resolve_auto_backend(
    rt: &Path,
    requested: GraphicsBackend,
    exe_path: Option<&Path>,
) -> GraphicsBackend {
    if requested != GraphicsBackend::Auto {
        return requested;
    }
    let real_rt = fs::canonicalize(rt).unwrap_or_else(|_| rt.to_path_buf());
    let has_mullion = real_rt
        .join("lib/wine/mullion/aarch64-unix/winemetal.so")
        .is_file();
    let has_dxmt = real_rt
        .join("lib/wine/dxmt/aarch64-unix/winemetal.so")
        .is_file();

    if let Some(exe) = exe_path {
        if pe_imports_d3d12(exe) {
            return if has_mullion {
                GraphicsBackend::Mullion
            } else {
                GraphicsBackend::Vulkan
            };
        }
    }
    if has_dxmt {
        GraphicsBackend::Dxmt
    } else {
        GraphicsBackend::Vulkan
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
    let expected = format!("v3:{}:{}\n", backend.id(), real_rt.display());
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
        let wm_dst = dst_dir.join("winemetal.dll");
        if fs::symlink_metadata(&wm_dst).is_ok() {
            let _ = fs::remove_file(&wm_dst);
        }
        if let Some(sc) = backend.sidecar_dir_name() {
            let wm_src = real_rt
                .join("lib/wine")
                .join(sc)
                .join(rt_arch)
                .join("winemetal.dll");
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

    fn build_synthetic_pe(pe32_plus: bool, import_dll: Option<&str>, delay_dll: Option<&str>) -> Vec<u8> {
        let mut buf = vec![0u8; 0x600];
        buf[0..2].copy_from_slice(b"MZ");
        buf[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());

        let coff = 0x80usize;
        buf[coff..coff + 4].copy_from_slice(b"PE\0\0");
        buf[coff + 6..coff + 8].copy_from_slice(&1u16.to_le_bytes()); // 1 section
        let opt_size: u16 = if pe32_plus { 240 } else { 224 };
        buf[coff + 20..coff + 22].copy_from_slice(&opt_size.to_le_bytes());

        let opt = coff + 24;
        let magic: u16 = if pe32_plus { 0x020B } else { 0x010B };
        buf[opt..opt + 2].copy_from_slice(&magic.to_le_bytes());
        let (num_rva_off, dd_off) = if pe32_plus { (108, 112) } else { (92, 96) };
        buf[opt + num_rva_off..opt + num_rva_off + 4].copy_from_slice(&16u32.to_le_bytes());

        let sec = opt + opt_size as usize;
        // 1 section: RVA 0x1000, raw_ptr 0x400, size 0x200
        buf[sec + 8..sec + 12].copy_from_slice(&0x200u32.to_le_bytes());
        buf[sec + 12..sec + 16].copy_from_slice(&0x1000u32.to_le_bytes());
        buf[sec + 16..sec + 20].copy_from_slice(&0x200u32.to_le_bytes());
        buf[sec + 20..sec + 24].copy_from_slice(&0x400u32.to_le_bytes());

        if let Some(dll) = import_dll {
            // DataDirectory[1] -> RVA 0x1000 (file 0x400), name at RVA 0x1080 (file 0x480)
            buf[opt + dd_off + 8..opt + dd_off + 12].copy_from_slice(&0x1000u32.to_le_bytes());
            buf[opt + dd_off + 12..opt + dd_off + 16].copy_from_slice(&40u32.to_le_bytes());
            buf[0x400 + 12..0x400 + 16].copy_from_slice(&0x1080u32.to_le_bytes());
            buf[0x480..0x480 + dll.len()].copy_from_slice(dll.as_bytes());
        }
        if let Some(dll) = delay_dll {
            // DataDirectory[13] -> RVA 0x1040 (file 0x440), name at RVA 0x10C0 (file 0x4C0)
            buf[opt + dd_off + 13 * 8..opt + dd_off + 13 * 8 + 4]
                .copy_from_slice(&0x1040u32.to_le_bytes());
            buf[opt + dd_off + 13 * 8 + 4..opt + dd_off + 13 * 8 + 8]
                .copy_from_slice(&64u32.to_le_bytes());
            buf[0x440..0x444].copy_from_slice(&1u32.to_le_bytes()); // grAttrs RVA bit
            buf[0x444..0x448].copy_from_slice(&0x10C0u32.to_le_bytes());
            buf[0x4C0..0x4C0 + dll.len()].copy_from_slice(dll.as_bytes());
        }
        buf
    }

    #[test]
    fn switching_backends_keeps_symlinks_isolated_and_dxmt_never_links_vkd3d() {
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

        // 1. Vulkan links DXVK d3d11 + vkd3d d3d12 and removes stale winemetal.dll.
        sync_prefix_backend(&rt, &pfx, GraphicsBackend::Vulkan).unwrap();
        assert!(!pfx.join("drive_c/windows/system32/winemetal.dll").exists());
        let d3d11_vk = fs::read_link(pfx.join("drive_c/windows/system32/d3d11.dll")).unwrap();
        assert!(d3d11_vk.to_string_lossy().contains("/dxvk/"));
        let d3d12_vk = fs::read_link(pfx.join("drive_c/windows/system32/d3d12.dll")).unwrap();
        assert!(d3d12_vk.to_string_lossy().contains("/vkd3d-proton/"));

        // 2. Switch to Dxmt: d3d11 AND d3d12 revert to Wine builtin stubs (vkd3d-proton
        //    is unlinked, d3d12core.dll removed), and overrides disable d3d12,d3d12core=.
        sync_prefix_backend(&rt, &pfx, GraphicsBackend::Dxmt).unwrap();
        let d3d11_dxmt = fs::read_link(pfx.join("drive_c/windows/system32/d3d11.dll")).unwrap();
        assert!(!d3d11_dxmt.to_string_lossy().contains("/dxvk/"));
        let d3d12_dxmt = fs::read_link(pfx.join("drive_c/windows/system32/d3d12.dll")).unwrap();
        assert!(!d3d12_dxmt.to_string_lossy().contains("/vkd3d-proton/"));
        assert!(!pfx.join("drive_c/windows/system32/d3d12core.dll").exists());
        assert!(GraphicsBackend::Dxmt
            .winedlloverrides()
            .contains("d3d12,d3d12core="));
        let wm_dxmt = fs::read_link(pfx.join("drive_c/windows/system32/winemetal.dll")).unwrap();
        assert!(wm_dxmt.to_string_lossy().contains("/dxmt/"));

        // 3. Switch to Mullion: winemetal.dll points at mullion.
        sync_prefix_backend(&rt, &pfx, GraphicsBackend::Mullion).unwrap();
        let wm_mul = fs::read_link(pfx.join("drive_c/windows/system32/winemetal.dll")).unwrap();
        assert!(wm_mul.to_string_lossy().contains("/mullion/"));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn pe_import_scanner_detects_static_and_delay_d3d12_and_routes_auto() {
        let root = temp_dir("pe");
        let rt = root.join("rt");
        for rel in [
            "lib/wine/dxmt/aarch64-unix/winemetal.so",
            "lib/wine/mullion/aarch64-unix/winemetal.so",
        ] {
            let p = rt.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, b"so").unwrap();
        }

        let d3d11_exe = root.join("dx11.exe");
        let d3d12_static = root.join("dx12_static.exe");
        let d3d12_delay = root.join("dx12_delay.exe");
        let bogus = root.join("not_pe.bin");

        fs::write(&d3d11_exe, build_synthetic_pe(true, Some("d3d11.dll"), None)).unwrap();
        fs::write(&d3d12_static, build_synthetic_pe(true, Some("D3D12.DLL"), None)).unwrap();
        fs::write(&d3d12_delay, build_synthetic_pe(false, Some("kernel32.dll"), Some("d3d12core.dll"))).unwrap();
        fs::write(&bogus, b"hello world").unwrap();

        assert!(!pe_imports_d3d12(&d3d11_exe));
        assert!(pe_imports_d3d12(&d3d12_static));
        assert!(pe_imports_d3d12(&d3d12_delay));
        assert!(!pe_imports_d3d12(&bogus));

        assert_eq!(
            resolve_auto_backend(&rt, GraphicsBackend::Auto, Some(&d3d11_exe)),
            GraphicsBackend::Dxmt
        );
        assert_eq!(
            resolve_auto_backend(&rt, GraphicsBackend::Auto, Some(&d3d12_static)),
            GraphicsBackend::Mullion
        );
        assert_eq!(
            resolve_auto_backend(&rt, GraphicsBackend::Auto, Some(&d3d12_delay)),
            GraphicsBackend::Mullion
        );
        // Explicit override wins over Auto detection.
        assert_eq!(
            resolve_auto_backend(&rt, GraphicsBackend::Vulkan, Some(&d3d12_static)),
            GraphicsBackend::Vulkan
        );

        let _ = fs::remove_dir_all(&root);
    }
}
