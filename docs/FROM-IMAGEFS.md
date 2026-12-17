# 从 imagefs 搬什么

> **历史归档**：本文记录 2026-11 从 imagefs 分仓、BuildStream 时代的搬迁过程，文中 `elements/*.bst`、`buildstream-sdk` 等路径已不存在。当前构建为纯 Nix Flake（见 [`../README_ZH.md`](../README_ZH.md)、`pins.json`）；BuildStream 最后一版树见 tag [`archive/buildstream-last-m3.35`](https://github.com/amphora-build/amphora-engine/tree/archive/buildstream-last-m3.35)。

> 2026-11-08 从 `amphora-dev/imagefs`（分支 `wip/engine-wine`）分出本仓库。imagefs 冻结，不再开发，旧 App 的发布链原样留着（D11：不保兼容，也不去动它）。

旧产品跑的是 Box64 里的 x86_64 Wine，imagefs 给它配 aarch64 rootfs（API 26），DXVK / vkd3d / Box64 / wrapper 各自打 WCP 发布。新引擎的 Wine unix 侧本身就是 aarch64 Bionic，所以：

- **淘汰的是组织方式**：rootfs 包（`imagefs.txz`）、WCP 打包和固定 Release、双 ABI 配方同步（`sync-arch-elements.py`）、x86_64 子图。
- **大部分组件还要**，只是目标改了：API 30（不是 26）、链进 runtime 归档；PE 组件改成 ARM64X / arm64ec + i386，版本跟 Proton tag 走。

搬的时候不整份复制：用到哪个再搬哪个，改到新目标，构建通过、上设备验证过才算搬完。

## 已搬（分仓时）

| imagefs | 本仓库 | 改动 |
|---|---|---|
| `engine/wine.bst`、`engine/wine-script.bst`、`ci/engine/wine.sh` | `wine/wine.bst`、`wine/script.bst`、`scripts/wine.sh` | 只改路径（后来从 `ci/` 挪到 `scripts/`） |
| `engine/runtime.bst`、`ci/engine/runtime.sh` | `runtime.bst`、`scripts/runtime.sh` | 加了所有 ELF 的 16 KB 对齐检查 |
| `engine/freetype.bst` | `libs/freetype.bst` | meson profile 从 android26 改成 android30（SDK 新增 `meson-aarch64-android30.ini`） |
| `wine/host-freetype.bst`、`tools/recc.bst` | `wine/host-freetype.bst` 同名；recc 后来换成 `tools/ccache.bst` | recc 的命中开销太大，见 `docs/CACHE.md` |
| `ci/setup/*`、`ci/lint/check-bst-inline-sh.py`、`.github/actions/setup-buildstream` | 同名 | 工具目录改为 `~/.cache/amphora-buildstream/tools` |
| —（imagefs 里只有注释提到） | `ci/lint/check-pins.py` | 新写：Wine commit、API 水位两处一致 |

## 以后按里程碑搬

| 组件 | imagefs 里的 | 什么时候 | 要改的 |
|---|---|---|---|
| gnutls ← nettle ← gmp | `crypto/*` | **已搬（`2026.11-m3.4`）**：`libs/{gmp,nettle,gnutls}.bst` | API 30、16 KB 页对齐、`--without-zlib --disable-cxx`；Wine 启用 `--with-gnutls` 且通过 H6 碰撞检查 |
| zlib、zstd、brotli、libpng、libffi、libexpat、pcre2、libiconv、glib | `compress/*`、`text/*` | 跟着 GStreamer / fontconfig 一起 | 只搬依赖链上真用到的 |
| GStreamer、gst-plugins-base | `media/*` | 媒体解码（贴近 Proton 的 winegstreamer） | 插件集合按 Proton 定，不止 base |
| fontconfig | `text/fontconfig.bst` | 需要找系统字体时；Wine 现在 `--without-fontconfig` | 可能用不上（已内置 Liberation + 静态 Noto CJK TTC） |
| SDL2 | `media/sdl2.bst` | 手柄方案拍板后确认（大概率不搬） | 候选方案倾向在 `winebus.sys` 直接加 `bus_android.c` 经宿主转发，不走假 SDL2 |
| DXVK | `l1/dxvk-wcp.bst`、`ci/dxvk/` | **已搬（M3）**：`dxvk/dxvk.bst` | ARM64EC + i386（ARM64X 要 Valve 的 llvm-mingw，见 README）；版本按 Proton tag（`a78a467`）；不带 gplasync，也不带 Sarek；不打 WCP |
| vkd3d-proton | `l1/vkd3d-wcp.bst`、`ci/vkd3d/` | **已搬（M3）**：`vkd3d-proton/vkd3d-proton.bst` | 同上（`cae2e00`） |
| glslang（宿主） | `host/glslang.bst` | **已搬（M3）**：`tools/glslang.bst`（Proton 钉的版本，从源码）、`mesa/glslang.bst`（Mesa 要更新的） | 不再用发布的二进制 |
| Turnip | `l1/turnip.bst`（`wip/turnip-build` 分支） | **已搬（M3）**：`mesa/turnip.bst` | 不打 adrenotools 包：Wine 的显示驱动直接打开这个 HAL 模块。Mesa 26.3.1 已带 MR 44838，只剩 gralloc 一个补丁 |
| Mesa WGL（Zink） | `l1/mesa-wgl.bst`、`ci/mesa-wgl/` | **已搬（`2026.11-m3.10`）**：`mesa/wgl.bst` | arm64ec + i386 PE（`lib/wine/mesa-wgl`），补 llvm-mingw `__arm64ec__` 架构识别与 WGL RGBA8 优先像素格式以匹配 Android AHB 交换链 |

## 不搬

| imagefs 里的 | 为什么 |
|---|---|
| `l1/box64-wcp.bst`、`vendor/box64-patches` | D5：不要 Box64 |
| `l1/wrapper-tzst.bst`、`vendor/wrapper-patches`、`graphics/mesa-gl.bst`、`vendor/mesa-gl-patches` | 不要 wrapper / adrenotools；原生 Bionic GL 是给 X11 路径用的 |
| `graphics/vulkan-headers.bst`、`vulkan-loader.bst` | 不要 loader：Wine 的显示驱动直接打开 Turnip（12 §3.1），DXVK 和 vkd3d-proton 自带头文件 |
| `l1/proton-wine-wcp.bst`、`wine/x86_64/*`、`wine/sysroot-x86_64.bst`、`wine/prefix-pack-x86_64.bst`、`vendor/proton-prefix` | x86_64 Wine；前缀改为薄前缀模板（D13） |
| `l1/dxvk-d3d89-wcp.bst` | 只是绕开高通系统驱动不认固定功能着色器的问题；runtime 只用 Turnip，M3 矩阵里 dx8 / dx9 在它上面正常 |
| `x11/*` | 没有 X，出画走 wineandroid.drv |
| `android/*`（sysvshm、shmem、spawn、sysv-semaphore、libcxx-shared） | 给旧 rootfs 里的程序补 libc 缺口；新 Wine 没用到。哪个库真要了再说 |
| `imagefs/*`、`tests/*`、`recipes/`、`sync-arch-elements.py` | rootfs 打包和双 ABI 同步 |
| `audio/alsa-lib.bst`、`alsa-android-aserver.bst` | 已落地 Wine 原生 `wineaaudio.drv`（AAudio 回调模式），无 PulseAudio daemon、无 ALSA 中间层 |
| `ci/gate`、`ci/publish`、`ci/verify`、`.github/actions/bump-manifest`、8 条构建 workflow | WCP 发布链；本仓库已改为 `.github/workflows/build.yml`（main 上发 runtime Release）与 `lavapipe.yml`（独立构建云端 CI 软渲染） |
| `vendor/winlator-bionic`、`crypto/openssl.bst` | 旧产品专用 |
