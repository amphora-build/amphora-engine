# 缓存

> 两层缓存：**Nix 二进制缓存**（Cloudflare R2，按派生输入命中整份产物）+ **ccache**（派生输入变了时复用单次编译）。缓存只影响快慢，不影响结果：所有源码按 `pins.json` 的哈希校验，丢了就从源码重建。BuildStream 时代的 CAS / Actions cache 快照方案已随 tag `archive/buildstream-last-m3.35` 归档。

## Nix 二进制缓存（R2）

- **位置与信任**：桶 `amphora-nix-cache`（`pins.json` `cache`），所有 `.narinfo` 用 Ed25519 私钥 `amphora-nix-cache-1` 签名；公钥写在 `pins.json` 与 `flake.nix` 的 `nixConfig.extra-trusted-public-keys`，`ci/nix/setup-host.sh` 把它写进 `/etc/nix/nix.custom.conf`。读端只认签名，不认来源。
- **读**：CI 优先用只读公开 HTTPS 地址（`vars.R2_PUBLIC_URL`）作 `extra-substituters`；未配置时给 `nix-daemon` 临时写 `/root/.aws/credentials` 走 `s3://`，step 结束即删。本机同理配置后，`nix build` 命中 CI 产出的闭包，不必重编。
- **写**（`ci/nix/push-cache.sh <target> <paths…>`）：`nix copy` 以 zstd 推送整份闭包。目标名：`android-arm64`（`build.yml`）、`macos-arm64`（`macos.yml`）、`android-lavapipe`（`lavapipe.yml`）。本机推送读取 `~/.config/amphora/nix-cache/r2.env` 与签名私钥。
  - `main`：推送后更新 `roots/<target>.json`（该 target 最新闭包的哈希列表），再运行裁剪。
  - 同仓分支 / PR / `workflow_dispatch`：`--no-prune`，只追加，不改 root、不裁剪；外部 Fork PR 拿不到密钥，只读。
- **裁剪**（`ci/nix/prune-r2-cache.py`）：读取**所有** `roots/*.json`（裁 macOS 时不会删 Android 的最新闭包，反之亦然），算出存活 `.narinfo` 及其引用的 `nar/*`，删除其余对象。fail-closed：任一兄弟 root 读取异常即中止、`DeleteObjects` 返回 `Errors` 即失败；先列桶再读 root 防并发反转；默认 24 h 宽限期内的未引用对象（及其引用的 NAR）不删，避免和并发推送 / PR 合并赛跑。`--dry-run` 可预览。
- **CI 路由**：`build.yml` 的 `plan` 阶段用 `ci/nix/plan-runner.sh probe .#android-runtime`（`nix build --dry-run`）查哪些派生未命中；重型组件真正未命中才上 Blacksmith，否则留在免费 `ubuntu-24.04`。

## ccache

Nix 派生输入一变（换 Wine rev、改补丁）整份产物就不命中，这时靠 ccache 复用没变的 `.o`。

- **接法**（`nix/lib/ccache.nix`）：重型 C/C++ 派生调用 `amphora_ccache_init <platform> <component>`，缓存目录 `/var/cache/ccache/<platform>/<component>`；Linux 经 `extra-sandbox-paths` 挂进沙箱，Darwin 用 `__noChroot`。目录不存在或只读时自动 `CCACHE_DISABLE=1`，不影响构建正确性；`AMPHORA_CCACHE=off` 可强制关闭。
- **正确性**：Nix store 里文件 mtime 全是 1970-01-01，ccache 默认的 mtime 编译器检查失效；每个包装的编译器改用 `CCACHE_COMPILERCHECK=string:<sha256>`，哈希覆盖编译器二进制及同样决定输出的旁路文件（llvm-mingw `*.cfg`、GCC `cc1`/`as`）。包装时保留 `clang++` 的 argv0，避免 C++ 驱动模式被误判。
- **CI**：`build.yml` / `macos.yml` 用 `actions/cache` 恢复 `/var/cache/ccache/{android,macos}`（key 含 `pins.json` 等输入哈希，前缀回退），构建后保存。
- **本机**：`ci/nix/setup-host.sh` 建好 `/var/cache/ccache/{android,macos}` 并设 `nixbld` 可写；devShell 的 `CCACHE_DIR` 指向 `/var/cache/ccache/<platform>/dev`。

## 排查

- 想知道这次会不会重编：`nix build .#android-runtime --dry-run`（列出 `will be built` 的派生）。
- 跨构建器或重大底层变更后，用 `python3 ci/nix/diff-runtime.py <baseline.tar.xz> <candidate.tar.xz>` 做全量结构等价比对（文件清单、ELF 16 KB 对齐 / `NEEDED` / `SONAME` / `DF_1_NODELETE` / 零 `/nix/store` RPATH、PE 头与 ARM64EC `ExtraRFETable`）。
