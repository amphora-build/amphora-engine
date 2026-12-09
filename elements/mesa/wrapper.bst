kind: manual

description: |
  Vulkan-on-Vulkan Android HAL wrapper (libvulkan_wrapper.so) for non-Turnip
  GPUs (Mali, PowerVR, Xclipse, unsupported Adreno). Built from
  amphora-build/wrapper-bionic as a standalone Bionic HAL module exporting
  only HMI and vk_icdGetInstanceProcAddr (-Wl,-Bsymbolic + version script):
  delegates execution to the device's vendor /system/lib64/libvulkan.so while
  providing 32-bit WoW64 VK_EXT_map_memory_placed (dma-heap), GPU BCn->ASTC
  transcoding, DXVK 3.1.1 extensions (depthClipEnable, load_store_op_none,
  maintenance5/6, Vulkan 1.1->1.3 core13 lowering), and a persistent
  disk-backed VkPipelineCache.

  The artifact is /opt/wrapper/lib/libvulkan_wrapper.so, unstripped.

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: git
  url: amphora:wrapper-bionic.git
  track: main
  ref: 089dd5fddb1c2bf3a1fb06d2024d30a841423cc7
  checkout-submodules: false
- kind: local
  path: scripts/wrapper.sh
  directory: .bst/scripts

environment:
  TARGET_TRIPLE: "%{target-triple}"
  ANDROID_NDK_HOME: "%{ndk-root}"
  WRAPPER_PREFIX: /opt/wrapper
  INSTALL_ROOT: "%{install-root}"
  JOBS: "%{max-jobs}"
  # Checked against the git source ref by ci/lint/check-pins.py.
  WRAPPER_COMMIT: 089dd5fddb1c2bf3a1fb06d2024d30a841423cc7

environment-nocache:
- JOBS

config:
  build-commands:
  - bash .bst/scripts/wrapper.sh build
  install-commands:
  - bash .bst/scripts/wrapper.sh install
  strip-commands: []
