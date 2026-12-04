kind: manual

description: |
  Valve Fossilize (Vulkan pipeline recording layer and offline replayer) for
  Android aarch64 Bionic: produces lib/libVkLayer_fossilize.so (chained inside
  wineandroid.drv without a Vulkan loader) and bin/fossilize-replay (loads
  Turnip directly via WINE_ANDROID_VULKAN_HAL, with memfd_create multi-process
  crash isolation and zero libandroid.so dependency).

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: git
  url: github:ValveSoftware/Fossilize.git
  track: master
  ref: 556da9ff7d7616704dda515756219ab1dab693ec
  checkout-submodules: false
- kind: git
  url: github:miloyip/rapidjson.git
  ref: 8f4c021fa2f1e001d2376095928fc0532adf2ae6
  directory: rapidjson
  checkout-submodules: false
- kind: git
  url: github:zeux/volk.git
  ref: 8a2387afabdf1336f132e0a8bf38701df9838130
  directory: cli/volk
  checkout-submodules: false
- kind: git
  url: github:KhronosGroup/SPIRV-Headers.git
  ref: 496543121ce6419f23d6fa5d7194ba66c36212d2
  directory: cli/SPIRV-Headers
  checkout-submodules: false
- kind: patch
  path: elements/tools/patches-fossilize/0001-android-bionic-env-and-no-libandroid.patch
- kind: patch
  path: elements/tools/patches-fossilize/0002-android-memfd-robust-replayer.patch
- kind: patch
  path: elements/tools/patches-fossilize/0003-android-turnip-hal-loader.patch
- kind: local
  path: elements/tools/patches-fossilize
  directory: .bst/patches
- kind: local
  path: scripts/fossilize.sh
  directory: .bst/scripts

environment:
  TARGET_TRIPLE: "%{target-triple}"
  ANDROID_NDK_HOME: "%{ndk-root}"
  FOSSILIZE_PREFIX: /opt/fossilize
  INSTALL_ROOT: "%{install-root}"
  JOBS: "%{max-jobs}"
  # Checked against the git source ref by ci/lint/check-pins.py.
  FOSSILIZE_COMMIT: 556da9ff7d7616704dda515756219ab1dab693ec

environment-nocache:
- JOBS

config:
  build-commands:
  - bash .bst/scripts/fossilize.sh build
  install-commands:
  - bash .bst/scripts/fossilize.sh install
  strip-commands: []
