# Android/Bionic engine components (Wine, FEX, Turnip, Wrapper, Mesa WGL,
# Fossilize) and final runtime archive built cleanly via Nix reusing the
# battle-tested `scripts/*.sh` build logic and shared `/var/cache/ccache`.
{ pkgs, pins, root, androidLib, ccacheLib, androidNdk, llvmMingw, androidLibs, dxvk, vkd3dProton, fonts, sources }:
let
  A = pins.android;
  mesaTar = pkgs.fetchurl {
    url = A.mesa.url;
    sha256 = A.mesa.sha256;
  };
  pyMesa = pkgs.python3.withPackages (ps: [ ps.mako ps.pyyaml ps.packaging ]);

  fex = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-fex";
    version = A.fex.describe;
    src = sources.androidFex;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.python3 pkgs.coreutils pkgs.findutils ];
    patches = [
      (root + "/patches/android/fex/unixlib-android.patch")
      (root + "/patches/android/fex/suspend-all-threads-unlock.patch")
      (root + "/patches/android/fex/maximum-processors-off-by-one.patch")
      (root + "/patches/android/fex/fextl-fmt-allocator-mismatch.patch")
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    LLVM_MINGW_ROOT = "${llvmMingw}";
    FEX_PREFIX = "/opt/fex";
    FEX_COMMIT = A.fex.rev;
    FEX_DESCRIBE = A.fex.describe;
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${root}/patches/android/fex/*.patch .bst/patches/
      export JOBS="$NIX_BUILD_CORES"
      bash ${root}/scripts/fex.sh build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${root}/scripts/fex.sh install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/fex/." "$out/"
      python3 ${root}/scripts/check-arm64ec-unwind.py "$out/lib/wine/aarch64-windows/libarm64ecfex.dll"
    '';
  };

  turnip = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-turnip";
    version = A.mesa.version;
    src = mesaTar;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.meson pkgs.ninja pkgs.bison pkgs.flex pkgs.pkg-config pyMesa pkgs.glslang pkgs.coreutils pkgs.findutils ];
    patches = [
      (root + "/patches/android/mesa-turnip/gralloc-fallback-qcom-ubwc-without-gmsm.patch")
      (root + "/patches/android/mesa-turnip/nir-lower-explicit-io-keep-32bit-offset-wrap.patch")
      (root + "/patches/android/mesa-turnip/tu-a830-indexed-draw-split.patch")
      (root + "/patches/android/mesa-turnip/tu-a8xx-lrz-reset-cntl-after-flush.patch")
      (root + "/patches/android/mesa-turnip/tu-flush-before-suspended-render-pass-chain.patch")
      (root + "/patches/android/mesa-turnip/tu-keep-retained-lto-nir-serialized.patch")
      (root + "/patches/android/mesa-turnip/tu-release-oversized-cs-bos-on-reset.patch")
      (root + "/patches/android/mesa-turnip/turnip-kgsl-preserve-tp-ubwc-flag-hint.patch")
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    MESA_VERSION = A.mesa.version;
    TURNIP_PREFIX = "/opt/turnip";
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${root}/patches/android/mesa-turnip/*.patch .bst/patches/
      export PATH="${pkgs.glslang}/bin:$PATH"
      export JOBS="$NIX_BUILD_CORES"
      bash ${root}/scripts/turnip.sh build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${root}/scripts/turnip.sh install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/turnip/." "$out/"
    '';
  };

  wrapper = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-wrapper";
    version = builtins.substring 0 8 A.wrapper.rev;
    src = sources.androidWrapper;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.meson pkgs.ninja pkgs.bison pkgs.flex pkgs.pkg-config pyMesa pkgs.glslang pkgs.coreutils pkgs.findutils ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    WRAPPER_COMMIT = A.wrapper.rev;
    WRAPPER_PREFIX = "/opt/wrapper";
    buildPhase = ''
      export PATH="${pkgs.glslang}/bin:$PATH"
      export JOBS="$NIX_BUILD_CORES"
      bash ${root}/scripts/wrapper.sh build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${root}/scripts/wrapper.sh install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/wrapper/." "$out/"
    '';
  };

  mesaWgl = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-mesa-wgl";
    version = A.mesa.version;
    src = mesaTar;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.meson pkgs.ninja pkgs.bison pkgs.flex pkgs.pkg-config pyMesa pkgs.glslang pkgs.coreutils pkgs.findutils ];
    patches = [
      (root + "/patches/android/mesa-wgl/detect-arch-mingw-arm64ec.patch")
      (root + "/patches/android/mesa-wgl/wgl-prefer-rgba8-for-android-swapchain.patch")
      (root + "/patches/android/mesa-wgl/zink-mali-packed-vertex-and-dual-src-blend.patch")
    ];
    LLVM_MINGW_ROOT = "${llvmMingw}";
    MESA_VERSION = A.mesa.version;
    MESA_WGL_PREFIX = "/opt/mesa-wgl";
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${root}/patches/android/mesa-wgl/*.patch .bst/patches/
      export PATH="${pkgs.glslang}/bin:${llvmMingw}/bin:$PATH"
      export JOBS="$NIX_BUILD_CORES"
      bash ${root}/scripts/mesa-wgl.sh build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${root}/scripts/mesa-wgl.sh install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/mesa-wgl/." "$out/"
    '';
  };

  fossilize = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-fossilize";
    version = builtins.substring 0 8 pins.common.fossilize.rev;
    src = sources.fossilize;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.python3 pkgs.coreutils pkgs.findutils ];
    patches = [
      (root + "/patches/android/fossilize/0001-android-bionic-env-and-no-libandroid.patch")
      (root + "/patches/android/fossilize/0002-android-memfd-robust-replayer.patch")
      (root + "/patches/android/fossilize/0003-android-turnip-hal-loader.patch")
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    FOSSILIZE_COMMIT = pins.common.fossilize.rev;
    FOSSILIZE_PREFIX = "/opt/fossilize";
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${root}/patches/android/fossilize/*.patch .bst/patches/
      export JOBS="$NIX_BUILD_CORES"
      bash ${root}/scripts/fossilize.sh build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${root}/scripts/fossilize.sh install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/fossilize/." "$out/"
    '';
  };

  wine = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-wine";
    version = "${A.wine.upstreamTag}-${builtins.substring 0 12 A.wine.rev}";
    src = sources.androidWine;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [
      pkgs.gcc pkgs.binutils pkgs.gnumake pkgs.bison pkgs.flex pkgs.m4
      pkgs.pkg-config pkgs.python3 pkgs.perl pkgs.gettext pkgs.ccache
      pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    LLVM_MINGW_ROOT = "${llvmMingw}";
    TARGET_SYSROOT = "${androidLibs.sysroot}";
    HOST_FREETYPE = "${pkgs.freetype.dev}";
    WINE_PREFIX = "/opt/wine";
    AMPHORA_CCACHE = "local";
    buildPhase = ''
      ${ccacheLib.shellLib}
      amphora_ccache_init android wine
      export JOBS="$NIX_BUILD_CORES"
      bash ${root}/scripts/wine.sh build
      amphora_ccache_report
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${root}/scripts/wine.sh install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/wine/." "$out/"
    '';
  };

  runtime = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-runtime";
    version = "${A.wine.upstreamTag}-${builtins.substring 0 12 A.wine.rev}";
    dontUnpack = true;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.python3 pkgs.gnutar pkgs.xz pkgs.coreutils pkgs.findutils pkgs.file ];

    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    LLVM_MINGW_ROOT = "${llvmMingw}";
    TARGET_SYSROOT = "${androidLibs.sysroot}";
    WINE_ROOT = "${wine}";
    FEX_ROOT = "${fex}";
    DXVK_ROOT = "${dxvk}";
    VKD3D_ROOT = "${vkd3dProton}";
    TURNIP_ROOT = "${turnip}";
    WRAPPER_ROOT = "${wrapper}";
    MESA_WGL_ROOT = "${mesaWgl}";
    FOSSILIZE_ROOT = "${fossilize}";
    FONTS_ROOT = "${fonts}";
    WINE_COMMIT = A.wine.rev;
    WINE_UPSTREAM_TAG = A.wine.upstreamTag;
    GSTREAMER_VERSION = A.libs.gstreamer.version;
    FFMPEG_VERSION = A.libs.ffmpeg.version;

    buildPhase = ''
      mkdir -p .bst/scripts "$out/artifacts"
      cp -f ${root}/scripts/runtime.sh ${root}/scripts/android-system-libs.txt ${root}/scripts/check-arm64ec-unwind.py .bst/scripts/
      export OUTPUT_DIR="$out/artifacts"
      bash .bst/scripts/runtime.sh
    '';
    installPhase = ''true'';
  };
in
{
  inherit fex turnip wrapper mesaWgl fossilize wine runtime;
}
