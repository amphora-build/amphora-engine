kind: manual

description: |
  Mesa WGL (desktop OpenGL over Vulkan via Zink) built as Windows PE DLLs
  (opengl32.dll + libgallium_wgl.dll) for 32-bit x86 (WoW64) and ARM64EC,
  from the same Mesa 26.3.1 tarball as Turnip.

  At runtime Zink loads vulkan-1.dll dynamically, routing desktop OpenGL and
  WineD3D through winevulkan and wineandroid.drv's AHB swapchain directly to
  Turnip without Android system EGL/GLES.

  patches-wgl/zink-mali-packed-vertex-and-dual-src-blend.patch: Rebased from
  GameNative/mesa#67 onto Mesa 26.3.1 so Zink exposes GL 3.3 on Mali drivers
  lacking native 10/10/10/2 vertex formats (unpacked from R32_UINT in VS) or
  dualSrcBlend (emulated via coherent fbfetch + nir_lower_blend).

  The artifact is /opt/mesa-wgl/lib/wine/mesa-wgl/{aarch64,i386}-windows.

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: mesa:mesa-26.3.1.tar.xz
  ref: 4e4e438eac7b840a9383988cbb7c08dad8041da544b9319fc26d319fa7348961
- kind: patch
  path: elements/mesa/patches-wgl/detect-arch-mingw-arm64ec.patch
- kind: patch
  path: elements/mesa/patches-wgl/wgl-prefer-rgba8-for-android-swapchain.patch
- kind: patch
  path: elements/mesa/patches-wgl/zink-mali-packed-vertex-and-dual-src-blend.patch
# Again as files: their hash goes into the runtime's name (scripts/runtime.sh).
- kind: local
  path: elements/mesa/patches-wgl
  directory: .bst/patches
- kind: local
  path: scripts/mesa-wgl.sh
  directory: .bst/scripts

environment:
  LLVM_MINGW_ROOT: /opt/llvm-mingw
  WGL_PREFIX: /opt/mesa-wgl
  INSTALL_ROOT: "%{install-root}"
  JOBS: "%{max-jobs}"
  # Checked against the source's VERSION file and kept equal to mesa/turnip.bst.
  MESA_VERSION: 26.3.1

environment-nocache:
- JOBS

config:
  build-commands:
  - bash .bst/scripts/mesa-wgl.sh build
  install-commands:
  - bash .bst/scripts/mesa-wgl.sh install
  strip-commands: []
