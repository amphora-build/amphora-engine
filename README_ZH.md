# amphora-engine

<p>
  <a href="README.md">English</a> &nbsp;·&nbsp; <strong>简体中文</strong>
</p>

> [!NOTE]
> 后续持续开发均在 [`amphora-build`](https://github.com/amphora-build) 组织下进行。原 [`amphora-dev`](https://github.com/amphora-dev) 组织仅作为 **Kiroween 2026** 参赛提交快照保留，已封锁只读供评审查看。

[Amphora](https://github.com/amphora-build/amphora) 设备端运行时的可复现 **BuildStream 2.8** 构建仓库：从源码交叉编译 Valve **Proton 11**（`aarch64` Bionic + `arm64ec`/`i386` PE）、**FEX-Emu**、**DXVK 3.1.1**、**vkd3d-proton**、**Mesa Turnip 26.3.1**（+ WGL/Zink OpenGL）、**Fossilize**（无 Loader Vulkan 层 + Turnip HAL 离线重放器）、**GStreamer 1.26.1 / FFmpeg 7.1.1**、**GnuTLS 3.8.11** 与静态 CJK 字体，打成确定性 **`82.3 MiB` `.tar.xz`** 归档（解包 `575.7 MiB`，1,801 文件）。

- 设计决策与真机证据：[`amphora-build/amphora`](https://github.com/amphora-build/amphora)（`docs/research/12-REWRITE-DESIGN.md`、`docs/TRACKING.md`）
- 共享工具链基座：[`amphora-build/buildstream-sdk`](https://github.com/amphora-build/buildstream-sdk)
- 迁移说明：[`docs/FROM-IMAGEFS.md`](docs/FROM-IMAGEFS.md) · 缓存方案：[`docs/CACHE.md`](docs/CACHE.md)

---

## 产物（`runtime.bst` → `/artifacts/`）

- `amphora-wine-<version>-<commit12>-fex-<FEX commit7>-gfx-<graphics8>.tar.xz`：确定性 XZ 归档（`-6 --block-size=24MiB`，8 MiB 字典，由 `:sdk` 纯 Java `org.tukaani:xz` 解包），内含 `amphora-runtime.json`。`<graphics8>` 哈希 DXVK、vkd3d-proton、Mesa 版本与补丁，内容变动即自动变更 Release 名称。
- 同名 `.sha256` 与 `runtime.env`（名称、sha256、归档/解包字节数与文件数，供 CI 与 `recipe.json` 消费）。

### 目标与构建铁律
- **目标架构**：`aarch64` Android Bionic **API 30**（仅在 `project.conf` 写一次），**16 KB ELF 与 ARM64/ARM64EC PE 对齐**，PE `--strip-all` + Mesa/D3D `--gc-sections`。
- **完整性门禁**：构建期强制校验零字节文件、`MZ` PE 头与 **H6 平台库碰撞检查**（对照 `scripts/android-system-libs.txt` 的 1,068 个 Android 16 系统库，确保零 `libandroid.so` 污染）。
- **图形栈**：
  - **DXVK (`9e57fa0`) / vkd3d-proton (`30b0eb9`)**：跟 Proton tag 子模块走（64 位按上游 `llvm-mingw` 编为 ARM64EC）。
  - **Turnip (`26.3.1`)**：仅 KGSL 后端的 `lib/libvulkan_freedreno.so`，由 `wineandroid.drv` 直接 `dlopen`（`WINE_ANDROID_VULKAN_HAL`），附高通 snapalloc UBWC 与 Adreno 7xx `CP_REG_RMW` 保留 `TP_UBWC_FLAG_HINT` 补丁（`elements/mesa/patches/`）。
  - **Fossilize (`556da9ff`)**：由 `wineandroid.drv` 免 Loader 串联的 `libVkLayer_fossilize.so` 与直连 Turnip HAL 的 `memfd_create` 多进程 `fossilize-replay`（`elements/tools/fossilize.bst`）。
  - **Lavapipe (`mesa/lavapipe.bst`)**：由 `.github/workflows/lavapipe.yml` 独立构建，仅用于云端 `device-smoke` CI，**不进 `runtime.bst`**（D4）。

---

## 元素树

```text
runtime.bst                     strip、16 KB 校验、H6 系统库门禁、manifest 与 .tar.xz（scripts/runtime.sh）
├── wine/wine.bst               Proton 11 + wineandroid（UBWC、`present_wait{,2}`、Fossilize 层、3D 帧时间戳）+ Android fsync + wineaaudio + winebus + dnsapi
│   ├── libs/freetype.bst       目标 FreeType（+ 宿主 wine/host-freetype 供 sfnt2fon）
│   ├── libs/gnutls.bst         GnuTLS 3.8.11（nettle + gmp；供 bcrypt / secur32 TLS）
│   ├── libs/media.bst          GLib 2.82.4 + LGPL FFmpeg 7.1.1（NEON dav1d）+ GStreamer 1.26.1
│   └── tools/ccache.bst        存在 BuildStream CAS 里的单次编译缓存
├── fex/fex.bst                 libarm64ecfex.dll + libwow64fex.dll + Bionic 补丁（727948a）
├── dxvk/dxvk.bst               DXVK 3.1.1（scripts/d3d.sh，复用 tools/glslang.bst）
├── vkd3d-proton/vkd3d-proton.bst  vkd3d-proton D3D12（scripts/d3d.sh）
├── mesa/turnip.bst             Mesa 26.3.1 Turnip KGSL HAL（mesa/glslang.bst 16.5.0）
├── mesa/wgl.bst                Mesa WGL / Zink 桌面 OpenGL（opengl32.dll + libgallium_wgl.dll）
├── tools/fossilize.bst         Valve Fossilize 556da9ff（libVkLayer_fossilize.so + Turnip HAL fossilize-replay）
├── fonts/{liberation,noto-cjk}.bst  Liberation + 雅黑度量静态 Noto Sans CJK 2.004 TTC
└── sdk/toolchain.bst           宿主 SDK + NDK r29 + llvm-mingw（junction: buildstream-sdk.bst）
```

> **CI 分流（`.github/workflows/build.yml`）**：PR 与轻改动跑 `ubuntu-24.04`；`main` 重型组件变更自动拉起 22 核 GCP runner `amphora-builder`（优先 Spot，缺货自动切按需，约 7 分 40 秒编完，空闲 15 分钟自动关机）。**正式设备 runtime 仅由 CI 发布。**

---

## x86_64 Linux 远端构建（`amphora-builder`）

需要 x86_64 Linux（统一在远端 GCP `amphora-builder` 构建，禁止在 Mac 本机编译）：

```bash
sudo apt-get install bubblewrap fuse3 git lzip patch python3-venv xz-utils
bash ci/setup/install-buildstream.sh

./bst build runtime.bst
./bst artifact checkout runtime.bst --directory out/runtime
```

在远端 Linux 构建机上做 Wine 增量调试可用 `dev/wine.sh`（复用 CAS 里的 ccache）：

```bash
dev/wine.sh mark
dev/wine.sh build
dev/wine.sh changed
dev/push.sh --tree <目录>   # 把远端产物解包目录换进设备已装 runtime（含全零与 MZ 头检查）
```

## 约定与检查

- 元素内联 `*-commands` 跑在 POSIX `dash` 下；长逻辑放 `scripts/*.sh`（沙箱）或 `ci/`（宿主）。
- 推送前执行：`python3 ci/lint/check-bst-inline-sh.py && python3 ci/lint/check-pins.py`。
