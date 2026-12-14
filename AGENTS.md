# AGENTS.md

Amphora 设备端 runtime 的构建项目：用 BuildStream 构建 Wine、FEX、DXVK、vkd3d-proton、Turnip 与 Vulkan Wrapper，打成 SDK 安装的 runtime 归档。设计和进度在 `../amphora-steam`（`docs/TRACKING.md`、`docs/research/12-REWRITE-DESIGN.md`）；本仓库的细节见 `README.md`、`docs/CACHE.md`、`docs/FROM-IMAGEFS.md`。

## 在哪里跑

BuildStream 与 Wine/DXVK/Mesa 编译**统一在远端 GCP 22 核构建机 `amphora-builder`（`c3-standard-22`，`us-central1-a`）上执行，禁止在本机 Mac / 本地虚拟机上编译**。

- **日常发版与验证（首选）**：将 Wine 改动推到 `amphora-build/proton-wine`（本机目录 `../wine-arm64ec`，分支 `amphora/exp-11.0-20261123b`），更新本仓库 `ref` / `WINE_COMMIT` 后推 `main`（提交信息带 `[gcp]` 或改到重型构建路径时 `.github/workflows/build.yml` 自动拉起 `amphora-builder`；也可手动触发）：

```bash
gh workflow run build.yml -R amphora-build/amphora-engine -f runner=amphora-builder
```

- **直接拉起 / SSH 登录远端 `amphora-builder` 编译调试**（本机若默认激活了 FTL 账号，需显式带 `--account="$GCP_BUILDER_ACCOUNT"`，项目 ID 见 `.github/workflows/build.yml` 的 `GCP_BUILDER_PROJECT`）：

```bash
gcloud compute instances start amphora-builder \
  --account="$GCP_BUILDER_ACCOUNT" --project="$GCP_BUILDER_PROJECT" --zone=us-central1-a
gcloud compute ssh amphora-builder \
  --account="$GCP_BUILDER_ACCOUNT" --project="$GCP_BUILDER_PROJECT" --zone=us-central1-a
```

`amphora-builder` 空闲 15 分钟会自动关机省费。

## 改 Wine

Wine 源码在 `../wine-arm64ec`（分支 `amphora/exp-11.0-20261123b`；勿改动旧目录 `../proton-wine`）。提交信息照上游风格写（`ntdll: Do X.`）。改动验证直接推分支并在 `amphora-builder`（CI `build.yml`）编译产出纯净 runtime；如需临时往设备推单文件仅用于远端产物解包调试：

```bash
ANDROID_SERIAL=<device> dev/push.sh --tree <目录>   # 目录按 runtime 布局摆好
```

## 发布

- 正式 runtime **只由 CI / GCP builder（`amphora-builder`，`c3-standard-22`）构建**（`.github/workflows/build.yml`，main 上发 Release）。不要用本机编译产物作为正式 runtime。
- 升级 Wine 或 FEX：改 source `ref`，同时改重复写的值，即 `runtime.bst` 的 `WINE_COMMIT`，以及 `fex/fex.bst` 的 `FEX_COMMIT`、`FEX_DESCRIBE`。`ci/lint/check-pins.py` 会检查这几处是否一致。
- 升级 DXVK 或 vkd3d-proton（跟 Proton tag 的子模块走）：改 source `ref` 和元素里的 `DXVK_COMMIT` / `DXVK_DESCRIBE`、`VKD3D_COMMIT` / `VKD3D_BUILD` / `VKD3D_DESCRIBE`（怎么得到这些值写在元素的注释里）；子模块的 commit 也要跟着对（嵌套的子模块是单独的 git source）。升级 Mesa：同步改 `elements/mesa/turnip.bst` 和 `elements/mesa/lavapipe.bst` 的 tarball、sha256 和 `MESA_VERSION`（`check-pins.py` 会检查两者一致），并看 `elements/mesa/patches/`、`patches-lvp/` 里的补丁上游有没有了。
- `mesa/lavapipe.bst` 由 `.github/workflows/lavapipe.yml` 独立构建，仅用于云端 `device-smoke` CI，**不进 `runtime.bst`**（正式设备端 runtime 内置 Turnip 供 Adreno、Vulkan Wrapper 供非 Adreno，按 D4 2026-12-07 修订自动路由）。
- DXVK、vkd3d-proton 的 64 位文件现在是 ARM64EC 而不是 Proton tag 的 ARM64X（要 Valve 打过补丁的 llvm-mingw，见 README）。
- Release 出来后，在 `amphora-steam` 的 `sdk/src/main/assets/amphora/recipe.json` 按 `runtime.env` 更新配方。

## 检查（同 `.github/workflows/lint.yml`，兼容 macOS Bash 3.2 与 Linux）

```bash
find . -name '*.sh' -not -path './.git/*' -not -path './.bst/*' -not -path './out/*' -exec shellcheck -S warning -f gcc ./bst {} +
find . -name '*.sh' -not -path './.git/*' -not -path './.bst/*' -not -path './out/*' -print0 | xargs -0 -n1 bash -n
bash -n ./bst
find . -name '*.py' -not -path './.git/*' -not -path './.bst/*' -not -path './out/*' -print0 | xargs -0 python3 -m py_compile
test -x bst
python3 ci/lint/check-bst-inline-sh.py   # 需 pyyaml（若本机缺 pyyaml，由 CI lint.yml 兜底）
python3 ci/lint/check-pins.py
```

## 约定

- 元素里的 `*-commands` 由 dash 执行，inline 只写 POSIX sh；长逻辑放 `scripts/*.sh`（沙箱里跑）。`ci/` 只放宿主上跑的工具。
- API 水位只写在 `project.conf` 的 `target-triple`（API 30）；所有 ELF 要 16 KB 页对齐。
- 新库放 `elements/libs/`，跟着第一个用到它的里程碑加。
- 不在 BuildStream 外维护平行的构建配方；ccache 目录统一存在 BuildStream 的 CAS 里。
- 提交信息：`<范围>: <说明>`，范围如 `wine`、`fex`、`dxvk`、`build`、`docs`。
