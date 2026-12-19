# amphora-engine

<p>
  <a href="README.md">English</a> &nbsp;·&nbsp; <strong>简体中文</strong>
</p>

> [!NOTE]
> 后续持续开发均在 [`amphora-build`](https://github.com/amphora-build) 组织下进行。原 [`amphora-dev`](https://github.com/amphora-dev) 组织仅作为 **Kiroween 2026** 参赛提交快照保留，已封锁只读供评审查看。

[Amphora](https://github.com/amphora-build/amphora) 自包含 Windows 游戏运行时的纯 **Nix Flake** 构建工厂：

- **Android ARM64（Bionic，API 30）**：Valve Proton 11 Wine（`aarch64` Bionic + `arm64ec`/`i386` PE，源码在 [`amphora-build/proton-wine`](https://github.com/amphora-build/proton-wine)）、FEX-Emu、DXVK、vkd3d-proton、Mesa Turnip + Vulkan Wrapper（非 Adreno）、Mesa WGL/Zink OpenGL、Fossilize、GStreamer/FFmpeg、GnuTLS 与静态 CJK 字体，打成一个确定性 `.tar.xz`。
- **Apple Silicon macOS（26/27+）**：上游 Wine 12、FEX、KosmicKrisp、DXMT、Mullion、Fossilize，以及冻结维护的 `amphora-mac` 验证 CLI。

设计决策与真机证据见 [`amphora-build/amphora`](https://github.com/amphora-build/amphora)（`docs/research/12-REWRITE-DESIGN.md`、`docs/TRACKING.md`）。BuildStream 时代最后一版归档在 tag [`archive/buildstream-last-m3.35`](https://github.com/amphora-build/amphora-engine/tree/archive/buildstream-last-m3.35)；配套仓库 [`buildstream-sdk`](https://github.com/amphora-build/buildstream-sdk)（BuildStream 时代归档）与 [`panvk-bionic`](https://github.com/amphora-build/panvk-bionic)（Mali 实验性 HAL）均非当前生产依赖（非 Adreno 设备现行方案为 [`wrapper-bionic`](https://github.com/amphora-build/wrapper-bionic)）。

---

## 目录

| 路径 | 用途 |
|---|---|
| `pins.json` | 所有上游版本、rev 与哈希的**单一真相来源**（工具链、Wine、FEX、Mesa、DXVK、vkd3d-proton、各依赖库、R2 缓存公钥），由 `ci/nix/check-pins.py` 校验 |
| `flake.nix`、`nix/` | 派生：`nix/android/`（组件、Bionic 依赖库）、`nix/macos/`、`nix/common/`（DXVK、vkd3d-proton、字体）、`nix/toolchains/`（NDK r29、llvm-mingw）、`nix/lib/`（ccache、路径工具） |
| `patches/{android,common,macos}/` | 按组件隔离的语义补丁（见 [`docs/UPSTREAM.md`](docs/UPSTREAM.md)） |
| `scripts/` | 在 Nix 沙箱内运行的构建脚本（`runtime.sh` 负责 Android 归档打包、门禁与命名） |
| `ci/nix/` | 宿主/CI 工具：runner 路由、R2 推送与裁剪、`diff-runtime.py` 结构等价门禁 |
| `ci/open-recipe-pr.py` | Release 发布后把 `recipe.json` 更新直推 `amphora-build/amphora` `main` |

主要 flake 输出：`x86_64-linux` 上的 `.#android-runtime`（及 `android-wine`、`android-fex`、`android-turnip`、`android-wrapper`、`android-mesa-wgl`、`android-fossilize`、`android-lavapipe`）；`aarch64-darwin` 上的 `.#macos-runtime` 与 `.#amphora-mac`。

## 产物与不变量

- Android Release：`amphora-wine-<ver>-<wine12>-fex-<fex7>-gfx-<gfx8>.tar.xz` + `.sha256` + `runtime.env`（供 `amphora` 的 `recipe.json` 使用）。`<gfx8>` 覆盖图形组件版本、补丁与暂存目录内容，任何改动都会换 Release 名。
- 所有 Android ELF 16 KB 页对齐、按 H6 与 Android 系统库隔离（零 `libandroid.so`）、零 `/nix/store` RPATH；64 位 DXVK / vkd3d-proton 为 ARM64EC，`ExtraRFETable` 展开表全覆盖。
- `android-lavapipe` 由 `lavapipe.yml` 独立构建，只给云端 `device-smoke` CI 用，不进 `android-runtime`（Adreno 用 Turnip，非 Adreno 用 Vulkan Wrapper，自动路由）。

## CI

- **Android（`build.yml`）**：`plan` 阶段对 Cloudflare R2 签名二进制缓存跑 `nix build .#android-runtime --dry-run`。全命中或仅轻量打包留在免费 `ubuntu-24.04`；重型组件真正未命中时自动路由到 **Blacksmith 8 vCPU**（可用提交信息 `[blacksmith]` 或 `workflow_dispatch` 的 `runner=` 指定）。外部 Fork PR 跳过 `plan`，强制走免费 runner。Release 与 `recipe.json` 推送只在 `main` 上执行。
- **macOS（`macos.yml`）**：独立工作流，跑在免费 `xcode-27` runner 上，锁定 `pins.json` 的 `macos.deploymentTarget` / `macos.xcodeSdkBuild`。
- **缓存**：R2 Nix 二进制缓存 + ccache，本机与 CI 共用（见 [`docs/CACHE.md`](docs/CACHE.md)）。

正式 Android runtime **只由 CI 构建**，不要在本机 Mac / 虚拟机上编译。

## 改组件

1. Wine 改动推到 `amphora-build/proton-wine`（`amphora/exp-11.0-20261123b`）；其他组件改 `patches/`。
2. 更新 `pins.json` 里对应的 `rev` / `hash`。
3. 开同仓 PR 或推 `main`：CI 构建、发布 Release 并自动更新 `recipe.json`。

## 检查（同 `lint.yml`）

```bash
find ci/nix scripts dev -name '*.sh' -print0 | xargs -0 -n1 bash -n
find ci/nix scripts dev -name '*.sh' -exec shellcheck -S warning -f gcc {} +
find ci scripts -name '*.py' -print0 | xargs -0 python3 -m py_compile
python3 ci/nix/check-pins.py .
python3 -m unittest discover -s ci -p 'test_*.py' -v
python3 -m unittest discover -s ci/nix -p 'test_*.py' -v
nix flake check --no-build
```
