# amphora-engine

<p>
  <strong>English</strong> &nbsp;·&nbsp; <a href="README_ZH.md">简体中文</a>
</p>

> [!NOTE]
> Ongoing development lives under [`amphora-build`](https://github.com/amphora-build). The [`amphora-dev`](https://github.com/amphora-dev) organization is a frozen submission snapshot reserved for the **Kiroween 2026** hackathon.

Hermetic **BuildStream 2.8** build system for [Amphora](https://github.com/amphora-build/amphora)'s Android device runtime — cross-compiling Valve **Proton 11** (`aarch64` Bionic + `arm64ec`/`i386` PE), **FEX-Emu**, **DXVK 3.1.1**, **vkd3d-proton**, **Mesa Turnip 26.3.1** (+ WGL/Zink OpenGL), **Fossilize** (loaderless Vulkan layer + Turnip HAL replayer), **GStreamer 1.26.1 / FFmpeg 7.1.1**, **GnuTLS 3.8.11**, and static CJK fonts into a single deterministic **82.3 MiB `.tar.xz`** archive (`575.7 MiB` unpacked, 1,801 files).

- Design decisions & hardware evidence: [`amphora-build/amphora`](https://github.com/amphora-build/amphora) (`docs/research/12-REWRITE-DESIGN.md`, `docs/TRACKING.md`)
- Shared immutable toolchain junction: [`amphora-build/buildstream-sdk`](https://github.com/amphora-build/buildstream-sdk)
- Legacy migration notes (read-only): [`docs/FROM-IMAGEFS.md`](docs/FROM-IMAGEFS.md) · Cache design: [`docs/CACHE.md`](docs/CACHE.md)

---

## Output Artifacts (`runtime.bst` → `/artifacts/`)

| Artifact | Purpose |
|---|---|
| `amphora-wine-<ver>-<wine12>-fex-<fex7>-gfx-<gfx8>.tar.xz` | Deterministic XZ archive (`-6 --block-size=24MiB`, 8 MiB dict, ART-safe for pure-Java `org.tukaani:xz`) containing the runtime tree + `amphora-runtime.json`. `<gfx8>` hashes DXVK, vkd3d-proton, Mesa versions & patches so any change bumps the Release name. |
| `*.tar.xz.sha256` & `runtime.env` | SHA-256 digest, exact archive/unpacked byte counts, and file count consumed by CI and `amphora`'s `recipe.json`. |

### Target & Build Invariants
- **ABI**: Android `aarch64` Bionic **API 30** (pinned once in `project.conf`), **16 KB ELF & ARM64/ARM64EC PE alignment**, PE `--strip-all` + Mesa/D3D `--gc-sections`.
- **Integrity Gates**: Every build checks zero-byte files, valid `MZ` PE headers, and **H6 SONAME isolation** against `scripts/android-system-libs.txt` (1,068 Android 16 system libraries — zero `libandroid.so` leakage).
- **Graphics Stack**:
  - **DXVK (`9e57fa0`) & vkd3d-proton (`30b0eb9`)**: Pinned to the Proton tag submodules (`lib/wine/{dxvk,vkd3d-proton}/{aarch64,i386}-windows`; 64-bit built as ARM64EC via upstream `llvm-mingw`).
  - **Mesa Turnip (`26.3.1`)**: KGSL-only Android Vulkan HAL (`lib/libvulkan_freedreno.so`) loaded directly via `WINE_ANDROID_VULKAN_HAL`, patched for QTI snapalloc UBWC and Adreno 7xx `CP_REG_RMW` `TP_UBWC_FLAG_HINT` preservation (`elements/mesa/patches/`).
  - **Fossilize (`556da9ff`)**: Loaderless `libVkLayer_fossilize.so` chained in `wineandroid.drv` + `memfd_create` multi-process `fossilize-replay` targeting Turnip HAL directly (`elements/tools/fossilize.bst`).
  - **Mesa Lavapipe (`mesa/lavapipe.bst`)**: Built independently by `.github/workflows/lavapipe.yml` solely for cloud Arm `device-smoke` CI (**never bundled** in `runtime.bst`, D4).

---

## Element Graph

```text
runtime.bst                     Strip, 16 KB check, H6 sys-lib gate, manifest, .tar.xz (scripts/runtime.sh)
├── wine/wine.bst               Proton 11 + wineandroid (UBWC, present_wait{,2}, Fossilize layer, 3D present timestamps) + Android fsync + wineaaudio + winebus + dnsapi
│   ├── libs/freetype.bst       Target FreeType (+ wine/host-freetype for sfnt2fon)
│   ├── libs/gnutls.bst         GnuTLS 3.8.11 (nettle + gmp) for bcrypt / secur32 TLS
│   ├── libs/media.bst          GLib 2.82.4 + LGPL FFmpeg 7.1.1 (NEON dav1d) + GStreamer 1.26.1
│   └── tools/ccache.bst        Per-element ccache snapshot stored inside BuildStream CAS
├── fex/fex.bst                 libarm64ecfex.dll + libwow64fex.dll + Bionic patches (727948a)
├── dxvk/dxvk.bst               DXVK 3.1.1 (scripts/d3d.sh, shared tools/glslang.bst)
├── vkd3d-proton/vkd3d-proton.bst  vkd3d-proton D3D12 (scripts/d3d.sh)
├── mesa/turnip.bst             Mesa 26.3.1 Turnip KGSL HAL (mesa/glslang.bst 16.5.0)
├── mesa/wgl.bst                Mesa WGL / Zink OpenGL (opengl32.dll + libgallium_wgl.dll)
├── tools/fossilize.bst         Valve Fossilize 556da9ff (libVkLayer_fossilize.so + Turnip HAL fossilize-replay)
├── fonts/{liberation,noto-cjk}.bst  Liberation + YaHei-metric static Noto Sans CJK 2.004 TTC
└── sdk/toolchain.bst           Host SDK + Android NDK r29 + llvm-mingw (junction: buildstream-sdk.bst)
```

> **CI & Official Releases (`.github/workflows/build.yml`)**: PRs and light changes run on `ubuntu-24.04`; heavy `main` builds auto-spin a 22-core GCP runner (`amphora-builder`, Spot with automatic on-demand fallback, ~7m40s build, 15m idle shutdown). **Official device runtimes are published exclusively by CI.**

---

## Build on x86_64 Linux (`amphora-builder`)

Requires x86_64 Linux (run on remote GCP `amphora-builder`; do not compile locally on macOS):

```bash
sudo apt-get install bubblewrap fuse3 git lzip patch python3-venv xz-utils
bash ci/setup/install-buildstream.sh

./bst build runtime.bst
./bst artifact checkout runtime.bst --directory out/runtime
```

For fast incremental Wine iteration on `amphora-builder` (Linux host) without BuildStream workspaces:

```bash
dev/wine.sh mark      # record timestamp
dev/wine.sh build     # incremental build reusing CAS ccache (defaults to ../wine-arm64ec)
dev/wine.sh changed   # list modified outputs
dev/push.sh --tree <dir>   # push remote-built artifacts onto connected Android device (checks non-zero & MZ)
```

## Lint & Conventions

- Inline `*-commands` run under POSIX `dash`; non-trivial logic belongs in `scripts/*.sh` (sandbox) or `ci/` (host).
- Run the exact CI lint gate before pushing:
  ```bash
  python3 ci/lint/check-bst-inline-sh.py
  python3 ci/lint/check-pins.py
  ```
