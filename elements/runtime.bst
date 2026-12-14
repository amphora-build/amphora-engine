kind: manual

description: |
  Device runtime archive for the Amphora SDK: the engine Wine, FEX, DXVK,
  vkd3d-proton, Turnip and FreeType, stripped, with amphora-runtime.json.
  Output under /artifacts:
  amphora-wine-<version>-<commit12>-fex-<commit7>-gfx-<graphics8>.tar.xz,
  its .sha256 and runtime.env.

depends:
- filename: sdk/toolchain.bst
  type: build
- filename: wine/wine.bst
  type: build
- filename: fex/fex.bst
  type: build
- filename: dxvk/dxvk.bst
  type: build
- filename: vkd3d-proton/vkd3d-proton.bst
  type: build
- filename: mesa/turnip.bst
  type: build
- filename: mesa/wrapper.bst
  type: build
- filename: mesa/wgl.bst
  type: build
- filename: tools/fossilize.bst
  type: build
- filename: fonts/liberation.bst
  type: build
- filename: fonts/noto-cjk.bst
  type: build
- filename: libs/freetype.bst
  type: build
  config:
    location: /opt/android-sysroot
- filename: libs/gnutls.bst
  type: build
  config:
    location: /opt/android-sysroot
- filename: libs/media.bst
  type: build
  config:
    location: /opt/android-sysroot

sources:
- kind: local
  path: scripts/runtime.sh
  directory: .bst/scripts
- kind: local
  path: scripts/android-system-libs.txt
  directory: .bst/scripts
- kind: local
  path: scripts/check-arm64ec-unwind.py
  directory: .bst/scripts

environment:
  TARGET_TRIPLE: "%{target-triple}"
  ANDROID_NDK_HOME: "%{ndk-root}"
  LLVM_MINGW_ROOT: /opt/llvm-mingw
  TARGET_SYSROOT: /opt/android-sysroot
  WINE_ROOT: /opt/wine
  FEX_ROOT: /opt/fex
  DXVK_ROOT: /opt/dxvk
  VKD3D_ROOT: /opt/vkd3d-proton
  TURNIP_ROOT: /opt/turnip
  WRAPPER_ROOT: /opt/wrapper
  MESA_WGL_ROOT: /opt/mesa-wgl
  FOSSILIZE_ROOT: /opt/fossilize
  FONTS_ROOT: /opt/fonts
  OUTPUT_DIR: "%{install-root}/artifacts"
  # Must match the git source ref of wine/wine.bst (BuildStream strips .git,
  # so the build cannot ask). ci/lint/check-pins.py enforces it.
  WINE_COMMIT: a780ff92860300953636fa23059f17ed0ba161a9
  WINE_UPSTREAM_TAG: experimental-11.0-20261123b
  GSTREAMER_VERSION: "1.26.1"
  FFMPEG_VERSION: "7.1.1"

config:
  install-commands:
  - bash .bst/scripts/runtime.sh
  strip-commands: []
