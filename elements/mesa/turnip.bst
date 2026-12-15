kind: manual

description: |
  Turnip: Mesa 26.3.1's Vulkan driver for Adreno, on the KGSL kernel
  interface Android has, the only GPU driver the runtime uses. Built as an
  Android Vulkan HAL module (libvulkan_freedreno.so, the one export is
  HMI); Wine's Android driver opens it itself instead of the platform's
  libvulkan.so, so nothing sits between Wine and the driver.

  Proton has no Mesa pin (SteamOS ships Mesa); this follows Mesa's latest
  stable release.

  patches/gralloc-fallback-qcom-ubwc-without-gmsm.patch: Qualcomm's current
  gralloc / snapalloc no longer writes the legacy 'gmsm' magic at int[0];
  instead int[0] is 0, int[1] is the HAL pixel format, and int[2] holds the
  private flags (0x08000000 = UBWC). Reads int[1] when 'gmsm' is present and
  int[2] otherwise so both linear and UBWC swapchains get the right modifier.

  patches/turnip-kgsl-preserve-tp-ubwc-flag-hint.patch: On KGSL (Android),
  TPL1_DBG_ECO_CNTL1 bit 18 (TP_UBWC_FLAG_HINT) is a global non-context-saved
  bit that must match the vendor Qualcomm driver. Use CP_REG_RMW to preserve
  bit 18 while writing the remaining bits (unless explicitly overridden via
  FD_DEV_FEATURES), eliminating UBWC tile corruption on Adreno 740 devices
  running newer Android 15 firmware (e.g. One UI 7) without breaking older
  v6xx firmware or Adreno 730.

  patches/tu-a8xx-lrz-reset-cntl-after-flush.patch: Reset LRZ controls after
  end-of-pass LRZ flush on A8XX to avoid GPU hangs on large fast-cleared LRZ
  buffers.

  patches/nir-lower-explicit-io-keep-32bit-offset-wrap.patch: Preserve 32-bit
  SSBO byte-offset wrap when NIR pre-shifts array strides (vkd3d-proton UE5
  Nanite hardware-raster cluster stores).

  patches/tu-flush-before-suspended-render-pass-chain.patch: Emit pending
  cache flushes before a suspended dynamic render pass chain starts so
  indirect draws across split command buffers see compute writes on A8XX.

  patches/tu-keep-retained-lto-nir-serialized.patch: Keep retained LTO NIR
  serialized in pipeline libraries so massive pipeline cache pre-warms (CS2)
  do not exhaust Android scudo memory mappings.

  patches/tu-release-oversized-cs-bos-on-reset.patch: Release kept CS BOs on
  reset when >4x larger than recorded dwords so recycled command buffers do
  not grow unboundedly.

  patches/tu-a830-indexed-draw-split.patch: Split safe long indexed
  triangle-list draws (>6144 indices) on Adreno 830/831 to work around the
  Cyberpunk 2077 RBBM GPC hang (Mesa #17166).

  The artifact is /opt/turnip/lib/libvulkan_freedreno.so, unstripped.

depends:
- filename: sdk/toolchain.bst
  type: build
- filename: mesa/glslang.bst
  type: build

sources:
- kind: tar
  url: mesa:mesa-26.3.1.tar.xz
  ref: 4e4e438eac7b840a9383988cbb7c08dad8041da544b9319fc26d319fa7348961
- kind: patch
  path: elements/mesa/patches/gralloc-fallback-qcom-ubwc-without-gmsm.patch
- kind: patch
  path: elements/mesa/patches/turnip-kgsl-preserve-tp-ubwc-flag-hint.patch
- kind: patch
  path: elements/mesa/patches/tu-a8xx-lrz-reset-cntl-after-flush.patch
- kind: patch
  path: elements/mesa/patches/nir-lower-explicit-io-keep-32bit-offset-wrap.patch
- kind: patch
  path: elements/mesa/patches/tu-flush-before-suspended-render-pass-chain.patch
- kind: patch
  path: elements/mesa/patches/tu-keep-retained-lto-nir-serialized.patch
- kind: patch
  path: elements/mesa/patches/tu-release-oversized-cs-bos-on-reset.patch
- kind: patch
  path: elements/mesa/patches/tu-a830-indexed-draw-split.patch
# Again as files: their hash goes into the runtime's name (scripts/runtime.sh).
- kind: local
  path: elements/mesa/patches
  directory: .bst/patches
- kind: local
  path: scripts/turnip.sh
  directory: .bst/scripts

environment:
  TARGET_TRIPLE: "%{target-triple}"
  ANDROID_NDK_HOME: "%{ndk-root}"
  TURNIP_PREFIX: /opt/turnip
  INSTALL_ROOT: "%{install-root}"
  JOBS: "%{max-jobs}"
  # Checked against the source's VERSION file.
  MESA_VERSION: 26.3.1

environment-nocache:
- JOBS

config:
  build-commands:
  - bash .bst/scripts/turnip.sh build
  install-commands:
  - bash .bst/scripts/turnip.sh install
  strip-commands: []
