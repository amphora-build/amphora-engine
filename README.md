# amphora-engine

<p>
  <strong>English</strong> &nbsp;·&nbsp; <a href="README_ZH.md">简体中文</a>
</p>

> [!NOTE]
> Ongoing development lives under [`amphora-build`](https://github.com/amphora-build). The [`amphora-dev`](https://github.com/amphora-dev) organization is a frozen submission snapshot reserved for the **Kiroween 2026** hackathon.

Pure **Nix Flake** build factory for [Amphora](https://github.com/amphora-build/amphora)'s self-contained Windows-game runtimes:

- **Android ARM64 (Bionic, API 30)**: Valve Proton 11 Wine (`aarch64` Bionic + `arm64ec`/`i386` PE, source in [`amphora-build/proton-wine`](https://github.com/amphora-build/proton-wine)), FEX-Emu, DXVK, vkd3d-proton, Mesa Turnip + Vulkan Wrapper (non-Adreno), Mesa WGL/Zink OpenGL, Fossilize, GStreamer/FFmpeg, GnuTLS and static CJK fonts, packed into one deterministic `.tar.xz`.
- **Apple Silicon macOS (26/27+)**: upstream Wine 12, FEX, KosmicKrisp, DXMT, Mullion, Fossilize, plus the frozen `amphora-mac` validation CLI.

Design decisions and device evidence live in [`amphora-build/amphora`](https://github.com/amphora-build/amphora) (`docs/research/12-REWRITE-DESIGN.md`, `docs/TRACKING.md`). The last BuildStream-era tree is archived at tag [`archive/buildstream-last-m3.35`](https://github.com/amphora-build/amphora-engine/tree/archive/buildstream-last-m3.35); companion repos [`buildstream-sdk`](https://github.com/amphora-build/buildstream-sdk) (BuildStream-era archive) and [`panvk-bionic`](https://github.com/amphora-build/panvk-bionic) (experimental Mali HAL) are not current production dependencies (non-Adreno devices use [`wrapper-bionic`](https://github.com/amphora-build/wrapper-bionic)).

---

## Layout

| Path | Purpose |
|---|---|
| `pins.json` | **Single source of truth** for every upstream version, rev and hash (toolchains, Wine, FEX, Mesa, DXVK, vkd3d-proton, libraries, R2 cache key). Validated by `ci/nix/check-pins.py`. |
| `flake.nix`, `nix/` | Derivations: `nix/android/` (components, Bionic libs), `nix/macos/`, `nix/common/` (DXVK, vkd3d-proton, fonts), `nix/toolchains/` (NDK r29, llvm-mingw), `nix/lib/` (ccache, path helpers). |
| `patches/{android,common,macos}/` | Isolated semantic patches per component (see [`docs/UPSTREAM.md`](docs/UPSTREAM.md)). |
| `scripts/` | Build scripts run inside the Nix sandbox (`runtime.sh` packs, gates and names the Android archive). |
| `ci/nix/` | Host/CI tooling: runner planning, R2 push/prune, `diff-runtime.py` structural equivalence gate. |
| `ci/open-recipe-pr.py` | Pushes the `recipe.json` bump to `amphora-build/amphora` `main` after a Release. |

Main flake outputs: `.#android-runtime` (plus `android-wine`, `android-fex`, `android-turnip`, `android-wrapper`, `android-mesa-wgl`, `android-fossilize`, `android-lavapipe`) on `x86_64-linux`; `.#macos-runtime` and `.#amphora-mac` on `aarch64-darwin`.

## Artifacts & invariants

- Android Release: `amphora-wine-<ver>-<wine12>-fex-<fex7>-gfx-<gfx8>.tar.xz` + `.sha256` + `runtime.env` (consumed by `amphora`'s `recipe.json`). `<gfx8>` hashes graphics component versions, patches and the staged tree, so any change bumps the Release name.
- Every Android ELF is 16 KB page-aligned, H6 SONAME-isolated from Android system libraries (zero `libandroid.so`), and carries zero `/nix/store` RPATH; 64-bit DXVK / vkd3d-proton are ARM64EC with full `ExtraRFETable` unwind coverage.
- `android-lavapipe` is built by `lavapipe.yml` for cloud `device-smoke` CI only and never enters `android-runtime` (Adreno uses Turnip, non-Adreno uses the Vulkan Wrapper, routed automatically).

## CI

- **Android (`build.yml`)**: a `plan` job runs `nix build .#android-runtime --dry-run` against the Cloudflare R2 signed binary cache. Full hits or light packaging stay on free `ubuntu-24.04`; real misses of heavy components route to **Blacksmith 8 vCPU** (override with `[blacksmith]` or `workflow_dispatch` `runner=`). External fork PRs skip `plan` and always use the free runner. Releases and the `recipe.json` push run only on `main`.
- **macOS (`macos.yml`)**: independent workflow on the free `xcode-27` runner, pinned to `pins.json` `macos.deploymentTarget` / `macos.xcodeSdkBuild`.
- **Cache**: R2 Nix binary cache + ccache shared by CI and local machines (see [`docs/CACHE.md`](docs/CACHE.md)).

Official Android runtimes are built **only** by CI; do not compile them on a local Mac or VM.

## Changing a component

1. For Wine, push to `amphora-build/proton-wine` (`amphora/exp-11.0-20261123b`); for others, edit `patches/`.
2. Update `rev`/`hash` in `pins.json`.
3. Open a same-repo PR or push to `main`; CI builds, publishes the Release and bumps `recipe.json`.

## Lint (same as `lint.yml`)

```bash
find ci/nix scripts dev -name '*.sh' -print0 | xargs -0 -n1 bash -n
find ci/nix scripts dev -name '*.sh' -exec shellcheck -S warning -f gcc {} +
find ci scripts -name '*.py' -print0 | xargs -0 python3 -m py_compile
python3 ci/nix/check-pins.py .
python3 -m unittest discover -s ci -p 'test_*.py' -v
python3 -m unittest discover -s ci/nix -p 'test_*.py' -v
nix flake check --no-build
```
