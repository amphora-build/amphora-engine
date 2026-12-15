kind: manual

description: |
  vkd3d-proton (Direct3D 12 on Vulkan) at the commit Proton's tag
  experimental-11.0-20261123b pins: 30b0eb9 (v3.1-90),
  built the way Proton's Makefile.in builds it (scripts/d3d.sh): 32-bit
  x86 and ARM64EC.

  The artifact is the install tree under /opt/vkd3d-proton, laid out as in
  Proton: lib/wine/vkd3d-proton/{aarch64,i386}-windows.

  patches/vkd3d-mali-fp16-alignment.patch: Allow 16-bit shader ops when only
  minStorageBufferOffsetAlignment > 16 fails (Arm Mali reports 64 with full
  FP16/Int16/storageBuffer16BitAccess), unblocking UE/FSR 16-bit compute
  shaders while dxil-spirv still rejects raw 16-bit load-store cleanly.

depends:
- filename: sdk/toolchain.bst
  type: build
- filename: tools/glslang.bst
  type: build

sources:
- kind: git
  url: github:HansKristian-Work/vkd3d-proton.git
  track: master
  ref: 30b0eb9bc12dc9f40e1a33a2be8c87cf0846447b
  submodules:
    subprojects/dxil-spirv:
      url: github:HansKristian-Work/dxil-spirv
    khronos/Vulkan-Headers:
      url: github:KhronosGroup/Vulkan-Headers
    khronos/SPIRV-Headers:
      url: github:KhronosGroup/SPIRV-Headers
# dxil-spirv's own submodules that the build reads (the git source does not
# recurse); SPIRV-Tools and SPIRV-Cross are only for its tests.
- kind: git
  url: github:KhronosGroup/SPIRV-Headers.git
  ref: c63848ecf2200425511319fd8bf2c17b751e501e
  directory: subprojects/dxil-spirv/third_party/spirv-headers
- kind: git
  url: github:doitsujin/dxbc-spirv.git
  ref: d82d9eaa6cab5c7277a6839f328e1b4d2f146894
  checkout-submodules: false
  directory: subprojects/dxil-spirv/subprojects/dxbc-spirv
- kind: patch
  path: elements/vkd3d-proton/patches/vkd3d-mali-fp16-alignment.patch
# Again as files: their hash goes into the runtime's name (scripts/runtime.sh).
- kind: local
  path: elements/vkd3d-proton/patches
  directory: .bst/patches
- kind: local
  path: scripts/d3d.sh
  directory: .bst/scripts

environment:
  LLVM_MINGW_ROOT: /opt/llvm-mingw
  D3D_PREFIX: /opt/vkd3d-proton
  INSTALL_ROOT: "%{install-root}"
  JOBS: "%{max-jobs}"
  # Must match the git source ref; ci/lint/check-pins.py enforces it.
  # VKD3D_BUILD and VKD3D_DESCRIBE are what Proton writes into vkd3d_build.h
  # and vkd3d_version.h: `git describe --always --exclude='*' --abbrev=15`
  # and `git describe --always --tags` of that commit.
  VKD3D_COMMIT: 30b0eb9bc12dc9f40e1a33a2be8c87cf0846447b
  VKD3D_BUILD: 30b0eb9bc12dc9f
  VKD3D_DESCRIBE: v3.1-90-g30b0eb9b

environment-nocache:
- JOBS

config:
  build-commands:
  - bash .bst/scripts/d3d.sh vkd3d-proton build
  install-commands:
  - bash .bst/scripts/d3d.sh vkd3d-proton install
  strip-commands: []
