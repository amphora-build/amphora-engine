# AGENTS.md

Amphora 多平台 runtime 的纯 Nix Flake 构建仓库：统一构建 Android ARM64EC/Bionic 运行时（Wine、FEX、DXVK、vkd3d-proton、Turnip、Vulkan Wrapper、Mesa WGL、Fossilize）与 Apple Silicon macOS 运行时（Wine 12、FEX、KosmicKrisp、DXMT、Mullion、Fossilize、`amphora-mac` CLI）。设计与进度见 `../amphora-steam`（`docs/TRACKING.md`、`docs/research/12-REWRITE-DESIGN.md`）；旧 BuildStream 最后一版归档在 tag `archive/buildstream-last-m3.35`。

## 在哪里跑

- **Android 运行时（正式构建）**：**统一由 GitHub Actions CI 构建，禁止在本机 Mac / 本地虚拟机上编译 Android 正式 runtime**。
  - `.github/workflows/build.yml` 与 `.github/workflows/lavapipe.yml` 的 `plan` 阶段会先校验信任边界（外部 Fork PR / `schedule` 强制落免费 `ubuntu-24.04`），再对受信任事件（`main` push、同仓 PR、`workflow_dispatch`）通过 `nix build <target> --dry-run`（[ci/nix/plan-runner.sh](ci/nix/plan-runner.sh)）查询 Cloudflare R2 签名二进制缓存命中情况：
    - 缓存全命中或仅轻量打包 → 留在免费 `ubuntu-24.04`；
    - 重型组件（Wine/FEX/Turnip/Wrapper/Mesa/DXVK/vkd3d/LLVM/GStreamer 等）真正未命中缓存 → 自动路由到 **Blacksmith 8 vCPU（`blacksmith-8vcpu-ubuntu-2404`）**，并复用 R2 二进制缓存 + `/var/cache/ccache/android`；
    - 也可在 commit 信息加 `[blacksmith]` 或手动 dispatch 指定 `runner=blacksmith-8vcpu-ubuntu-2404` / `blacksmith-16vcpu-ubuntu-2404` / `blacksmith-32vcpu-ubuntu-2404`：
      ```bash
      gh workflow run build.yml -R amphora-build/amphora-engine
      ```
- **macOS 运行时（Apple Silicon）**：
  - 独立工作流 `.github/workflows/macos.yml` 仅监听 macOS 与公共路径，在 `main` push / PR / 手动触发时自动运行于公开仓免费的 GitHub **`xcode-27`** runner，与 Android 完全解耦互不阻塞；
  - 精确锁定 `pins.json` 的 `macos.deploymentTarget`（`27.0`）与 `macos.xcodeSdkBuild`（`26B118`，对应 `Xcode_27.2.app`），本机 M4 Pro 与 `xcode-27` 共享 R2 缓存。
- **R2 二进制缓存策略（[ci/nix/push-cache.sh](ci/nix/push-cache.sh)）**：
  - 受信任同仓分支 / PR / `workflow_dispatch` 使用 `--no-prune` 追加上传新闭包（不覆盖 `main` root、不裁剪）；
  - 仅 `refs/heads/main` 更新 `roots/<target>.json` 并按 24 h 宽限期运行 `ci/nix/prune-r2-cache.py`；外部 Fork PR 只读。

## 改 Wine

- Android Wine 源码在 `../wine-arm64ec`（分支 `amphora/exp-11.0-20261123b`；勿改动旧目录 `../proton-wine`）。提交信息照上游风格写（`ntdll: Do X.`）。
- 改动验证推分支后更新本仓库 `pins.json` 的 `android.wine.rev` 与 `hash`，通过同仓 PR 或推 `main` 由 CI 产出纯净 runtime；如需临时往设备推单文件仅用于远端产物解包调试：

```bash
ANDROID_SERIAL=<device> dev/push.sh --tree <目录>   # 目录按 runtime 布局摆好
```

## 发布与升级

- **所有上游组件版本与哈希集中在 [pins.json](pins.json)**（单一真相来源，`ci/nix/check-pins.py` 校验格式与补丁目录）。
- 正式 Android runtime 只由 `.github/workflows/build.yml` 在 `main` 上幂等发布 GitHub Release，并通过 `ci/open-recipe-pr.py` 自动向 `amphora-build/amphora` `main` 推送 `recipe.json` 更新。
- `android-lavapipe` 由 `.github/workflows/lavapipe.yml` 独立构建，仅用于云端 `device-smoke` CI，**不进 `android-runtime`**（正式设备端 runtime 内置 Turnip 供 Adreno、Vulkan Wrapper 供非 Adreno，按 D4 自动路由）。
- DXVK、vkd3d-proton 的 64 位文件保持 ARM64EC（使用 `pins.json` 锁定的 `llvm-mingw`）。
- 跨构建器/重大底层变更可用 `python3 ci/nix/diff-runtime.py <baseline.tar.xz> <candidate.tar.xz>` 做全量结构等价门禁（文件清单、ELF 16 KB 对齐/`NEEDED`/`SONAME`/`DF_1_NODELETE`/零 `/nix/store` RPATH、PE 导出表与 9 个图形 ARM64EC DLL `ExtraRFETable`）。

## 检查（同 `.github/workflows/lint.yml`，兼容 macOS 与 Linux）

```bash
find ci/nix scripts dev -name '*.sh' -print0 | xargs -0 -n1 bash -n
find ci/nix scripts dev -name '*.sh' -exec shellcheck -S warning -f gcc {} +
find ci scripts -name '*.py' -print0 | xargs -0 python3 -m py_compile
python3 ci/nix/check-pins.py .
python3 -m unittest discover -s ci -p 'test_*.py' -v
python3 -m unittest discover -s ci/nix -p 'test_*.py' -v
nix flake check --no-build
nix eval --raw .#packages.x86_64-linux.android-runtime.drvPath
nix eval --raw .#packages.x86_64-linux.android-lavapipe.drvPath
nix eval --raw .#packages.aarch64-darwin.macos-runtime.drvPath
nix eval --raw .#packages.aarch64-darwin.amphora-mac.drvPath
```

## 约定

- `scripts/*.sh` 在 Nix 沙箱内运行（Linux 沙箱无 `/usr/bin/env`，脚本内生成的可执行包装脚本用 `#!$(command -v bash)` 或 `/bin/sh`）；`ci/` 只放宿主/CI 工具。
- Android API 水位只写在 `pins.json` 的 `android.targetTriple`（API 30）；所有 Android ELF 必须 16 KB 页对齐，且最终 `android-runtime` 零 `/nix/store` RPATH 泄漏。
- 不在 Nix Flake 外维护平行的构建配方；`tools/amphora-mac`（macOS 运行时验证 CLI）将在 amphora-core S1 迁入 `amphora-build/amphora` 仓库根的 `core/`（D20）并换成标准 crate，此后本仓只做纯运行时构建工厂；迁移前冻结，不再往里堆零依赖手搓基础库。
- **纯开发期 / 无线上用户**：项目尚无外部线上用户，不为未发布版本背历史兼容包袱（如多版本 manifest/recipe 兜底、过渡格式双支持）；发现格式或协议不合理时，直接在关联仓同步收敛成一套最干净的统一定义。
- 提交信息：`<范围>: <说明>`，范围如 `wine`、`fex`、`dxvk`、`macos`、`build`、`docs`。
