# UPSTREAM.md — Ready-to-Submit Upstream Bug/Patch Packets

Every patch we carry that upstream would plausibly take, packaged as a
copy-pasteable issue/MR description: exact file/commit context, root cause,
minimal patch summary, and the hardware evidence that justifies it.

Upstream state was re-verified against `ValveSoftware/wine@bleeding-edge`,
`mesa/mesa@main`, and `FEX-Emu/FEX@main` on 2026-12-05: **all five bugs are
still present upstream.**

Full repro data and device logs are tracked in
`amphora/docs/TRACKING.md` (search the cited milestones).

## Patch governance & 3-tier lifecycle policy

- **Single fork rule**: only `proton-wine` carries a maintained fork branch (`amphora/exp-11.0-20261123b`). DXVK, vkd3d-proton, Mesa, FEX, and Fossilize carry **zero forks** — every local change lives as an isolated semantic patch file under `patches/{android,common,macos}/<comp>/`; Android-shipped patches MUST enter `scripts/runtime.sh`'s `gfx-*` fingerprint hash.
- **3-tier lifecycle ledger**:
  - **Class A (Upstreamable / temporary)**: real upstream bugs (e.g., `signal_arm64ec.c` SEH guard, `uffd_tmp_defs.h`, `iphlpapi`, `u_gralloc_fallback`, FEX `suspend-all-threads`). Must state **`Drop our patch when`** and be deleted as soon as the pinned upstream tag includes it (e.g., `maximum-processors-off-by-one.patch` on the next FEX bump past `0188aff2b5`).
  - **Class B (Upstream WONTFIX / Android-permanent)**: e.g., `dxvk-keyed-mutex-kmt-fallback.patch`, `unixlib-android.patch`, `turnip-kgsl-preserve-tp-ubwc-flag-hint.patch`. Must carry (1) a paired minimal regression probe (e.g., `tools/keyedmutex/keyedmutex64.exe`), (2) 1 isolated file per issue avoiding hot shared code, and (3) an explicit long-term exit condition.
  - **Class C (CI-only)**: `patches/android/mesa-lavapipe/*.patch` — never ships in `.#android-runtime`.

## Patch inventory

| Patch / fix | Applies to | Upstream | Status | Drop our patch when | Rebase risk |
|---|---|---|---|---|---|
| `wine-arm64ec@11aac92d08a` — `__NR_userfaultfd` on aarch64 | `proton-wine` branch (`dlls/ntdll/unix/uffd_tmp_defs.h`) | ValveSoftware/wine | [Packet 1](#1-valve-protonwine-__nr_userfaultfd-hardcoded-to-i386-374) | Valve fixes the syscall number (or uses `<asm/unistd.h>`) | trivial |
| `patches/android/mesa-turnip/gralloc-fallback-qcom-ubwc-without-gmsm.patch` | `.#android-turnip` | mesa/mesa (`freedreno`) | [Packet 2](#2-mesa-turnipkgsl-ubwc-flag-missed-on-modern-qti-gralloc) | equivalent merged in a release we pin | low (5-line `else if`, one `#ifdef` block) |
| `patches/android/mesa-turnip/turnip-kgsl-preserve-tp-ubwc-flag-hint.patch` | `.#android-turnip` | mesa/mesa (`freedreno`) | [Packet 3](#3-mesa-turnipkgsl-preserve-tp_ubwc_flag_hint-set-by-host-driver) | equivalent merged in a release we pin | low–medium (`tu_cmd_buffer.cc` sees regular churn; the `magic_regs` switch itself is stable) |
| `patches/android/fex/suspend-all-threads-unlock.patch` | `.#android-fex` | FEX-Emu/FEX | [Packet 4](#4-fex-suspendallthreads-ab-ba-deadlock-at-process-exit) | equivalent merged upstream | medium (~90 lines × 2 files; `Module.cpp` changes often, `SuspendAllThreads` rarely) |
| `wine-arm64ec@5bd1d72eabc` — uninitialized/stale `size` in `dns_info_alloc()` | `proton-wine` branch (`dlls/iphlpapi/iphlpapi_main.c`) | winehq/wine + ValveSoftware/wine | [Packet 5](#5-wine-iphlpapi-uninitialized--stale-buffer-size-in-dns_info_alloc) | equivalent merged upstream | trivial |
| `wine-arm64ec@e918d1385b` — ARM64EC SEH unwind progress guard in `call_seh_handlers()` | `proton-wine` branch (`dlls/ntdll/signal_arm64ec.c`) | winehq/wine + ValveSoftware/wine | upstreamable (mirrors `d5c3d165d9` on `signal_arm64.c`; stops infinite spin when an ARM64EC entry thunk lacks `ExtraRFETable`) | equivalent merged upstream | trivial |
| `patches/common/dxvk/dxvk-keyed-mutex-kmt-fallback.patch` | `.#dxvk` | doitsujin/dxvk (`#5967` rejected WONTFIX for non-exportable fences) | carry-local (Turnip KGSL lacks `OPAQUE_FD` timeline semaphore export; covered by `tools/keyedmutex/keyedmutex64.exe` + Y700 UE5 PUKEY) | Turnip KGSL supports `OPAQUE_FD` timeline semaphore export/import | low–medium (`dxvk_image.cpp`, `dxvk_fence.cpp`, `d3d11_{device,resource,texture}.cpp`) |
| `patches/android/fex/maximum-processors-off-by-one.patch` | `.#android-fex` | FEX-Emu/FEX | **merged upstream** (`0188aff2b5`, 2026-12-10, `#6228`) | drop on next FEX bump past `0188aff2b5` | trivial |
| `patches/android/fex/unixlib-android.patch` | `.#android-fex` | — | not upstreamable (Bionic has no librt/`shm_open`) | — | low |
| `patches/android/mesa-wgl/detect-arch-mingw-arm64ec.patch` | `.#android-mesa-wgl` | mesa/mesa | upstreamable in principle, niche value | — | low |
| `patches/android/mesa-wgl/wgl-prefer-rgba8-for-android-swapchain.patch` | `.#android-mesa-wgl` | — | Android-specific heuristic, keep local | — | low |
| `patches/android/mesa-lavapipe/*.patch` | `.#android-lavapipe` (cloud CI only, never in `.#android-runtime`) | mesa/mesa | upstreamable, low priority (cloud-CI convenience) | — | low |
| `patches/android/fossilize/00*.patch` | `.#android-fossilize` | — | Android/Bionic-specific (`memfd` vs `shm_open`, no `libandroid.so`, Turnip-HAL dlopen), keep local | — | low |

---

## 1. Valve Proton/Wine: `__NR_userfaultfd` hardcoded to i386 `374`

**Target:** issue or MR against `ValveSoftware/wine` (the file exists only in
Valve's Proton tree — it is a stopgap until Steam Runtime headers catch up —
not in winehq upstream).
**Our fix:** `wine-arm64ec` commit `11aac92d08a` *"ntdll: Use the right
userfaultfd syscall number on aarch64."*
**Upstream still broken:** `bleeding-edge` still defines `374` for every
non-`__x86_64__` arch (verified 2026-12-05).

> ### Issue: `uffd_tmp_defs.h` defines `__NR_userfaultfd` as the i386 syscall number on all non-x86_64 arches
>
> `dlls/ntdll/unix/uffd_tmp_defs.h` currently reads:
>
> ```c
> #ifdef __x86_64__
> #define __NR_userfaultfd 323
> #else
> #define __NR_userfaultfd 374
> #endif
> ```
>
> `374` is the **i386** syscall number for `userfaultfd`. On every other
> architecture this constant is wrong — on asm-generic arches (aarch64,
> riscv64, loongarch64) the real number is `282` (`__NR_userfaultfd` in
> `asm-generic/unistd.h`), and on aarch64 syscall `374` is unassigned.
>
> The header is consumed by `dlls/ntdll/unix/virtual.c`
> (`kernel_writewatch_init()` → `syscall(__NR_userfaultfd, O_CLOEXEC |
> O_NONBLOCK | UFFD_USER_MODE_ONLY)` under `USE_UFFD_WRITEWATCH`).
>
> **Impact:**
>
> - glibc aarch64: `syscall(374, …)` returns `ENOSYS`; the kernel
>   write-watch path silently never engages (graceful, but the feature is
>   silently disabled on every arm64 Proton build).
> - Android Bionic app sandbox: the kernel's `untrusted_app` seccomp
>   allowlist kills the process with `SIGSYS` for any syscall it doesn't
>   cover, instead of returning `ENOSYS`. `374` is unassigned on aarch64
>   and unallowlisted, so the first `kernel_writewatch_init()` call kills
>   the process. Verified with an in-sandbox syscall probe on Lenovo
>   Legion Y700 (Android 16): `userfaultfd` (282), `memfd_create`,
>   `pidfd_open` are allowed; `futex_waitv` and `set_robust_list` raise
>   `SIGSYS`. (On older Android, `userfaultfd` itself is also
>   `SIGSYS`-filtered, so on Android we additionally compile the probe out
>   entirely — see below.)
>
> **Suggested fix:** split the fallback per arch (at minimum
> `__aarch64__ → 282`; the same `282` applies to `__riscv` and
> `__loongarch`), and/or prefer `__NR_userfaultfd` from
> `<asm/unistd.h>`/`<sys/syscall.h>` when the build headers already define
> it, keeping the literal constants only for the ancient Steam Runtime
> headers this file works around.
>
> ```c
> #ifndef __NR_userfaultfd
> # if defined(__x86_64__)
> #  define __NR_userfaultfd 323
> # elif defined(__i386__)
> #  define __NR_userfaultfd 374
> # elif defined(__aarch64__)
> #  define __NR_userfaultfd 282
> # endif
> #endif
> ```
>
> (This is the fix we ship — `amphora-build/proton-wine` `11aac92d08a`. On
> Android we additionally compile the probe out entirely with
> `!defined(__ANDROID__)`; that part is platform policy, not needed for
> the syscall-number fix.)

---

## 2. Mesa Turnip/KGSL: UBWC flag missed on modern QTI gralloc

**Target:** MR against `mesa/mesa` (`src/util/u_gralloc/`).
**Our patch:** `patches/android/mesa-turnip/gralloc-fallback-qcom-ubwc-without-gmsm.patch`.
**Upstream still broken:** `main` still only reads the flag when the `gmsm`
magic is present (verified 2026-12-05).

> ### MR: `u_gralloc/fallback`: detect Qualcomm UBWC flag on modern QTI gralloc/snapalloc
>
> `fallback_gralloc_get_buffer_info()` detects QCOM UBWC buffers only via the
> legacy `gmsm` layout:
>
> ```c
> uint32_t gmsm = ('g' << 24) | ('m' << 16) | ('s' << 8) | 'm';
> if (hnd->handle->numInts >= 2 && hnd->handle->data[hnd->handle->numFds] == gmsm) {
>    bool ubwc = hnd->handle->data[hnd->handle->numFds + 1] & 0x08000000;
>    out->modifier = ubwc ? DRM_FORMAT_MOD_QCOM_COMPRESSED : DRM_FORMAT_MOD_LINEAR;
> }
> ```
>
> **Root cause:** current QTI gralloc/snapalloc (Android 14–16, seen on
> Adreno 830/750/740 devices) no longer writes the `gmsm` magic. Its native
> handle instead carries: `int[0] = 0`, `int[1]` = HAL pixel format,
> `int[2]` = private flags, with `int[2] & 0x08000000` =
> `PRIV_FLAGS_UBWC_ALIGNED`. With no magic present, `out->modifier` stays
> `DRM_FORMAT_MOD_INVALID`, so a UBWC-compressed `AHardwareBuffer`
> (`0x10000b00`) is imported as linear — the image decodes as vertical
> stripe corruption, and the DPU's inline rotator (which only accepts UBWC)
> rejects the buffer, forcing `CLIENT` GPU composition at 720p+.
>
> **Patch:** fall back to `int[2]` when the magic is absent:
>
> ```c
>    } else if (hnd->handle->numInts >= 3) {
>       /* Modern QTI gralloc / snapalloc without 'gmsm' magic:
>        * int[0] = 0, int[1] = HAL format, int[2] = flags (0x08000000 = UBWC). */
>       bool ubwc = hnd->handle->data[hnd->handle->numFds + 2] & 0x08000000;
>       out->modifier = ubwc ? DRM_FORMAT_MOD_QCOM_COMPRESSED : DRM_FORMAT_MOD_LINEAR;
>    }
> ```
>
> Both legacy (`gmsm` at `int[0]`, flags at `int[1]`) and modern layouts are
> handled; linear (`0xb00`) and UBWC (`0x10000b00`) buffers each get the
> right modifier. Upstream `u_gralloc_fallback` also serves non-QCOM GPUs,
> so the submitted MR must guard the `int[2]` fallback to QCOM/Adreno
> (e.g. a KGSL/msm driver check) rather than apply it to every handle.
>
> **Hardware verification** (KGSL, Mesa 26.3.1, Turnip HAL loaded directly by
> the app — Lenovo Legion Y700, Adreno 830, Android 16/API 36): with the
> fix, `dumpsys SurfaceFlinger` on a live 1280×720 Vulkan swapchain reports
> `usesClientComposition=false`, `RGBA_8888_UBWC`, `compressed: true`, and
> hardware inline rotation via `SDE Rot-inl-1/2` (previously `CLIENT`
> composition because the linear buffer exceeded IWE writeback bandwidth);
> screenshot-verified zero corruption on both linear and UBWC swapchains.

---

## 3. Mesa Turnip/KGSL: preserve `TP_UBWC_FLAG_HINT` set by host driver

**Target:** MR against `mesa/mesa` (`src/freedreno/vulkan/`).
**Our patch:** `patches/android/mesa-turnip/turnip-kgsl-preserve-tp-ubwc-flag-hint.patch`.
**Upstream still broken:** `main` still overwrites bit 18 from
`enable_tp_ubwc_flag_hint` (`a7xx_gen2` = `False`) on every cmdbuf
(verified 2026-12-05).

> ### MR: `tu/kgsl`: preserve `TPL1_DBG_ECO_CNTL1.TP_UBWC_FLAG_HINT` via `CP_REG_RMW`
>
> **Root cause:** `TPL1_DBG_ECO_CNTL1` bit 18 (`TP_UBWC_FLAG_HINT`) is a
> *global, non-context-saved* register that must match whatever the
> platform's Qualcomm graphics blob (SurfaceFlinger/HWUI) programmed.
> `tu6_init_static_regs()` rewrites it from the per-GPU prop
> `enable_tp_ubwc_flag_hint`, which is `False` for `a7xx_gen2` (A740)
> because "most devices with a740 have blob v6xx which doesn't have this
> hint set". That default is wrong for newer OEM firmware: Samsung One UI 7
> / Android 15 on the same A740 hardware programs bit 18 = 1 (measured
> `0x00040700` via `CP_REG_TO_MEM`). Since the register is global and not
> context-saved, Turnip writing 0 and the system driver writing 1 toggle it
> back and forth across submissions; the resulting UBWC flag-hint mismatch
> produces severe periodic full-screen black-tile corruption in
> Turnip-rendered scenes (the DXVK HUD layer above stays crisp).
>
> A per-device prop/table can't fix this: the *same* `chip_id` (A740) ships
> both behaviours depending on OEM firmware (Android 13 blob → `0x00000724`,
> bit 18 = 0; Android 15 blob → `0x00040700`, bit 18 = 1).
>
> **Patch:** on the KGSL backend only, emit `CP_REG_RMW` for
> `TPL1_DBG_ECO_CNTL1` with mask = `TP_UBWC_FLAG_HINT` and
> value = `value & ~TP_UBWC_FLAG_HINT`, i.e. program the remaining bits
> while atomically preserving bit 18 as configured by the host driver —
> matching how A750/A8xx already inherit host configuration. New
> `tu_physical_device::preserve_tp_ubwc_flag_hint` is set when
> `is_kgsl(instance)` and the user did not pass an explicit
> `FD_DEV_FEATURES=enable_tp_ubwc_flag_hint=0/1` (an explicit override
> still forces the value). The Linux `drm/msm` path is unchanged. This
> carries upstream's existing intent — static props already encode "match
> the platform blob" for A750/A8xx — onto A740 devices where that value is
> firmware-dependent rather than fixed.
>
> **Hardware verification** (Unigine Heaven 4.0 DX11 via DXVK,
> 1280×720 High, no env vars, Mesa 26.3.1):
>
> | Device | GPU / OS | Host `TPL1_DBG_ECO_CNTL1` | Result |
> |---|---|---|---|
> | Galaxy S23 `dm1q` | A740, Android 15 / One UI 7 | `0x00040700` (bit18=1) | upstream default: full-screen black tiles. Patch: 3/3 runs zero corruption, **41.9 FPS** vs `TU_DEBUG=noubwc` 27.8 FPS (**+50.7%**) and vs forced `enable_tp_ubwc_flag_hint=1` 38.2 FPS; reg readback `0x00040700 → 0x00040724` |
> | Galaxy S23 Ultra `dm3q` | A740, Android 13 / One UI 5 | `0x00000724` (bit18=0) | 7/7 tests + 3/3 Heaven scenes clean, 36.1 FPS |
> | Galaxy Tab S8 Ultra `gts8uwifi` | A730, Android 13 | `0x00000700` (bit18=0) | 7/7 tests + 3/3 Heaven scenes clean, 33.8 FPS |
> | Lenovo Y700 | A830, Android 16 | — | smoke suite 7/7, no `CP_PROTECT` fault |
>
> So the RMW form is correct on hosts that program the bit either way,
> eliminating the corruption on new firmware without regressing old
> firmware or A730, and keeping the env override for debugging.

---

## 4. FEX: `SuspendAllThreads()` AB-BA deadlock at process exit

**Target:** PR against `FEX-Emu/FEX`.
**Our patch:** `patches/android/fex/suspend-all-threads-unlock.patch`
(amphora-engine `b19a346` + `1013067`).
**Upstream still broken:** `main` still holds `ThreadCreationMutex` across
`RtlWow64SuspendThread`/`NtGetContextThread` in both
`Source/Windows/ARM64EC/Module.cpp` (~line 821) and
`Source/Windows/WOW64/Module.cpp` (verified 2026-12-05).

> ### PR: `Windows`: fix `SuspendAllThreads()` AB-BA deadlock with exiting threads
>
> **Root cause:** `ProcessTerm(After=false)` (on `NtTerminateProcess`) calls
> `SuspendAllThreads()`, which holds `ThreadCreationMutex` while calling
> `RtlWow64SuspendThread()` + `NtGetContextThread()`. Suspend is
> cooperative: the caller waits for the target to reach its suspend point.
> A thread that is concurrently exiting via `ThreadTerm()` runs with
> `InSyscallCallback = 1` and must acquire `ThreadCreationMutex` (to erase
> itself from `Threads`) before it can reach its self-suspend point in
> `leave_syscall_callback()`. Result: the suspender holds the mutex and
> waits for the target to suspend, while the target holds "must suspend"
> state and waits for the mutex — a permanent AB-BA deadlock at process
> exit. The same hazard exists for any thread blocked in the
> `NotifyMemoryAlloc`/`Free`/`Protect` callbacks, which also take
> `ThreadCreationMutex`.
>
> Reproduced on-device with 100% reliability: any guest that triggers
> `MFShutdown()`-style thread teardown during `NtTerminateProcess` hangs
> the process instead of exiting (Media Foundation `media64`/`media32`
> test binaries on ARM64EC/WoW64 under Wine).
>
> **Patch** (applied identically to `ARM64EC/Module.cpp` and
> `WOW64/Module.cpp`):
>
> - Under `ThreadCreationMutex`, *snapshot* the thread set: for each live
>   TID, `DupHandle(..., THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT)` into
>   a `ScopedHandle` vector, then **release the mutex**. Duplicated
>   handles stay valid even if the target thread exits and closes its
>   handle mid-suspend.
> - Suspend via the duplicated handles outside the lock:
>   `NTSTATUS < 0` → already terminating, mark verified and skip;
>   `SuspendCount != 0` → already suspended, confirm with
>   `NtGetContextThread` and mark verified; `0` → newly suspended this
>   pass.
> - Keep pulsing until every tracked thread is verified suspended and no
>   new threads appeared. From pass 2 onward use `try_lock()` for the
>   re-scan: a thread suspended in an earlier pass may itself have been
>   holding `ThreadCreationMutex` outside `InSyscallCallback`, and
>   blocking on it would reintroduce the same deadlock.
>
> **Verification:** on-device (Lenovo Y700, Adreno 830, Android 16) the
> `media64`/`media32` exit hang is gone — both binaries self-exit cleanly;
> full 39-item runtime regression suite passes with zero hangs.

---

## 5. Wine iphlpapi: uninitialized & stale buffer size in `dns_info_alloc()`

**Target:** issue or MR against `winehq/wine` — the buggy code is in
winehq proper, so it applies verbatim to `ValveSoftware/wine` too.
**Our fix:** `proton-wine` commit `5bd1d72eabc` *"iphlpapi: Initialize
buffer size before calling DnsQueryConfig()."*
**Upstream still broken:** `bleeding-edge` still passes an uninitialized
then stale `size` to `DnsQueryConfig()` (verified 2026-12-05).

> ### MR: `iphlpapi`: initialize buffer size before calling `DnsQueryConfig()`
>
> `dlls/iphlpapi/iphlpapi_main.c:dns_info_alloc()` (~line 1175):
>
> ```c
> char buf[FIELD_OFFSET(DNS_ADDR_ARRAY, AddrArray[3])];
> DWORD err, i, size, attempt, sockaddr_len;   /* size never initialized */
> ...
> while (aa)
> {
>     if (!(flags & GAA_FLAG_SKIP_DNS_SERVER))
>     {
>         servers = (DNS_ADDR_ARRAY *)buf;
>         for (attempt = 0; attempt < 5; attempt++)
>         {
>             err = DnsQueryConfig( query, 0, name, NULL, servers, &size );
> ```
>
> **Root cause — two bugs fixed by one line:**
>
> 1. `size` is used uninitialized on the first call. The unix-side
>    `get_serverlist` (`dlls/dnsapi/libresolv.c`, both the
>    `HAVE_RES_GETSERVERS` and `_res` variants) reads `*params->len` as the
>    *input capacity*: `if (!addrs || *params->len < needed) { *params->len =
>    needed; return addrs ? ERROR_MORE_DATA : ERROR_SUCCESS; }`. A garbage
>    `size >= needed` therefore bypasses the `ERROR_MORE_DATA` grow-retry,
>    and `memset(addrs, 0, needed)` plus the `AddrArray[]` writes run past
>    the 3-slot stack buffer `buf` whenever the resolver returns more than
>    three servers (`needed = 32 + 64*N` vs. `sizeof(buf) = 224`).
> 2. Even when the first call gets lucky, the `DnsConfigSearchList`
>    length probe later in the same loop iteration —
>    `DnsQueryConfig(DnsConfigSearchList, 0, name, NULL, NULL, &size)` —
>    always *writes* `*len` when `buffer == NULL` (verified in both
>    `get_serverlist` implementations, `get_searchlist`, and dnsapi's own
>    `get_dns_server_list`), leaving `size` = the search-list byte count.
>    On adapter N+1 `servers` is reset to `buf` but `size` is not, so the
>    stale length again bypasses the capacity check — no stack garbage
>    required.
>
> **Stack overflow on Android dual-stack Wi-Fi** (`resolv.conf` with 4
> nameservers, `family = AF_UNSPEC` → `found = 4`, `needed = 288`):
> `memset()` and the `AddrArray[3]` stores overwrite the neighbouring
> stack slot; `AddrArray[3].Data.DnsAddrUserDword[0] =
> sizeof(SOCKADDR_IN)` plants `0x10` over the inlined caller's `luids`
> pointer, and the process dies in `NsiFreeTable()` →
> `RtlFreeHeap(0x10)`, faulting at `0x0000000e`. Reproduced running the
> 32-bit .NET 4.x `osu!install.exe` under Wine Mono 10.4.1 on Galaxy S23
> (Adreno 740, API 35), S24 (A750, API 34) and S25 Ultra (A830, API 36).
>
> **Patch:**
>
> ```diff
>          servers = (DNS_ADDR_ARRAY *)buf;
> +        size = sizeof(buf);
>          for (attempt = 0; attempt < 5; attempt++)
> ```
>
> Placed inside the `while (aa)` loop it fixes both the uninitialized
> first call and the stale per-adapter value. (The retry loop itself is
> already correct: after `ERROR_MORE_DATA`, `size` holds the
> `malloc()`'d capacity.) A regression test is impractical — the trigger
> needs >3 configured DNS servers, which the test cannot control
> portably.
>
> **Runtime mitigation already shipped (A/B verified on Galaxy S24):** the
> Amphora SDK caps `resolv.conf` at 3 nameservers (`MAX_SERVERS = 3`,
> matching glibc `MAXNS`), keeping `needed <= sizeof(buf)` on-device.
> Controlled A/B on Galaxy S24 (`e1q`, Android 14, 4 Wi-Fi DNS servers):
> `20261205-080250` crashed 3/3 (S23/S24/S25 Ultra) in `iphlpapi` →
> `NsiFreeTable(0x10)` at `0x0000000e`; with `MAX_SERVERS = 3`
> (`20261205-081510`), `iphlpapi`/`nsi`/`dnsapi` + TLS completed without
> crashing. This is a compatible mitigation for `m3.22`, not a substitute
> for fixing `dns_info_alloc()` upstream.

---

## Submission checklist (per packet)

- [ ] Rebase our patch onto the current upstream pin before posting
      (line numbers above are from Mesa 26.3.1 / FEX `727948a` /
      Proton `experimental-11.0-20261123b`).
- [ ] Attach the device evidence table — upstream reviewers asked for
      repro hardware in past KGSL/UBWC discussions; all numbers above are
      from physical devices, not emulation.
- [ ] When the upstream fix lands in a release we pin: drop the patch file,
      update the element comment, and tick the row off the inventory table.
- [ ] For Packet 1: file it against `ValveSoftware/wine` /
      Proton issue tracker — the header is Valve-only; winehq never had
      it. Packet 5 is winehq code, so it can go to `winehq/wine` directly
      and will flow into Valve's tree.
