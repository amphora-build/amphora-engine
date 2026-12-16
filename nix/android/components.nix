# Android/Bionic engine components (Wine, FEX, Turnip, Wrapper, Mesa WGL,
# Fossilize) and final runtime archive built cleanly via Nix reusing the
# battle-tested `scripts/*.sh` build logic and shared `/var/cache/ccache`.
{ pkgs, pins, root, androidLib, ccacheLib, androidNdk, llvmMingw, androidLibs, dxvk, vkd3dProton, fonts, sources }:
let
  P = import ../lib/path.nix;
  A = pins.android;
  mesaTar = pkgs.fetchurl {
    url = A.mesa.url;
    sha256 = A.mesa.sha256;
  };
  pyMesa = pkgs.python3.withPackages (ps: [ ps.mako ps.pyyaml ps.packaging ]);
  checkUnwind = P.file (root + "/scripts/check-arm64ec-unwind.py");
  hostFreetype = pkgs.symlinkJoin {
    name = "amphora-host-freetype";
    paths = [
      pkgs.freetype pkgs.freetype.dev
      pkgs.zlib pkgs.zlib.dev
      pkgs.libpng pkgs.libpng.dev
      pkgs.bzip2 pkgs.bzip2.dev
      pkgs.brotli pkgs.brotli.dev
    ];
  };

  fexPatchDir = P.dir "patches-android-fex" (root + "/patches/android/fex");
  fexSh = P.file (root + "/scripts/fex.sh");
  fex = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-fex";
    version = A.fex.describe;
    src = sources.androidFex;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.python3 pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk pkgs.gnugrep ];
    patches = [
      (fexPatchDir + "/unixlib-android.patch")
      (fexPatchDir + "/suspend-all-threads-unlock.patch")
      (fexPatchDir + "/maximum-processors-off-by-one.patch")
      (fexPatchDir + "/fextl-fmt-allocator-mismatch.patch")
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    LLVM_MINGW_ROOT = "${llvmMingw}";
    FEX_PREFIX = "/opt/fex";
    FEX_COMMIT = A.fex.rev;
    FEX_DESCRIBE = A.fex.describe;
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${fexPatchDir}/*.patch .bst/patches/
      export JOBS="$NIX_BUILD_CORES"
      bash ${fexSh} build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${fexSh} install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/fex/." "$out/"
    '';
  };

  turnipPatchDir = P.dir "patches-android-turnip" (root + "/patches/android/mesa-turnip");
  turnipSh = P.file (root + "/scripts/turnip.sh");
  turnip = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-turnip";
    version = A.mesa.version;
    src = mesaTar;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [
      pkgs.meson pkgs.ninja pkgs.bison pkgs.flex pkgs.pkg-config pyMesa pkgs.glslang
      pkgs.gcc pkgs.binutils pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk pkgs.gnugrep
    ];
    patches = [
      (turnipPatchDir + "/gralloc-fallback-qcom-ubwc-without-gmsm.patch")
      (turnipPatchDir + "/nir-lower-explicit-io-keep-32bit-offset-wrap.patch")
      (turnipPatchDir + "/tu-a830-indexed-draw-split.patch")
      (turnipPatchDir + "/tu-a8xx-lrz-reset-cntl-after-flush.patch")
      (turnipPatchDir + "/tu-flush-before-suspended-render-pass-chain.patch")
      (turnipPatchDir + "/tu-keep-retained-lto-nir-serialized.patch")
      (turnipPatchDir + "/tu-release-oversized-cs-bos-on-reset.patch")
      (turnipPatchDir + "/turnip-kgsl-preserve-tp-ubwc-flag-hint.patch")
    ];
    postPatch = ''
      patchShebangs --build .
    '';
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    GLSLANG_ROOT = "${pkgs.glslang}";
    HOST_CC = "${pkgs.gcc}/bin/gcc";
    MESA_VERSION = A.mesa.version;
    TURNIP_PREFIX = "/opt/turnip";
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${turnipPatchDir}/*.patch .bst/patches/
      export JOBS="$NIX_BUILD_CORES"
      bash ${turnipSh} build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${turnipSh} install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/turnip/." "$out/"
    '';
  };

  wrapperSh = P.file (root + "/scripts/wrapper.sh");
  wrapper = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-wrapper";
    version = builtins.substring 0 8 A.wrapper.rev;
    src = sources.androidWrapper;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [
      pkgs.meson pkgs.ninja pkgs.bison pkgs.flex pkgs.pkg-config pyMesa pkgs.glslang
      pkgs.gcc pkgs.binutils pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk pkgs.gnugrep
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    GLSLANG_ROOT = "${pkgs.glslang}";
    WRAPPER_COMMIT = A.wrapper.rev;
    WRAPPER_PREFIX = "/opt/wrapper";
    buildPhase = ''
      export PATH="${pkgs.glslang}/bin:$PATH"
      export JOBS="$NIX_BUILD_CORES"
      bash ${wrapperSh} build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${wrapperSh} install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/wrapper/." "$out/"
    '';
  };

  wglPatchDir = P.dir "patches-android-wgl" (root + "/patches/android/mesa-wgl");
  wglSh = P.file (root + "/scripts/mesa-wgl.sh");
  mesaWgl = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-mesa-wgl";
    version = A.mesa.version;
    src = mesaTar;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [
      pkgs.meson pkgs.ninja pkgs.bison pkgs.flex pkgs.pkg-config pyMesa pkgs.glslang
      pkgs.gcc pkgs.binutils pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk pkgs.gnugrep
    ];
    patches = [
      (wglPatchDir + "/detect-arch-mingw-arm64ec.patch")
      (wglPatchDir + "/wgl-prefer-rgba8-for-android-swapchain.patch")
      (wglPatchDir + "/zink-mali-packed-vertex-and-dual-src-blend.patch")
    ];
    postPatch = ''
      patchShebangs --build .
    '';
    LLVM_MINGW_ROOT = "${llvmMingw}";
    GLSLANG_ROOT = "${pkgs.glslang}";
    HOST_CC = "${pkgs.gcc}/bin/gcc";
    MESA_VERSION = A.mesa.version;
    WGL_PREFIX = "/opt/mesa-wgl";
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${wglPatchDir}/*.patch .bst/patches/
      export PATH="${pkgs.glslang}/bin:${llvmMingw}/bin:$PATH"
      export JOBS="$NIX_BUILD_CORES"
      bash ${wglSh} build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${wglSh} install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/mesa-wgl/." "$out/"
    '';
  };

  fossilizePatchDir = P.dir "patches-android-fossilize" (root + "/patches/android/fossilize");
  fossilizeSh = P.file (root + "/scripts/fossilize.sh");
  fossilize = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-fossilize";
    version = builtins.substring 0 8 pins.common.fossilize.rev;
    src = sources.fossilize;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.python3 pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk pkgs.gnugrep ];
    patches = [
      (fossilizePatchDir + "/0001-android-bionic-env-and-no-libandroid.patch")
      (fossilizePatchDir + "/0002-android-memfd-robust-replayer.patch")
      (fossilizePatchDir + "/0003-android-turnip-hal-loader.patch")
    ];
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    FOSSILIZE_COMMIT = pins.common.fossilize.rev;
    FOSSILIZE_PREFIX = "/opt/fossilize";
    buildPhase = ''
      mkdir -p .bst/patches
      cp -f ${fossilizePatchDir}/*.patch .bst/patches/
      export JOBS="$NIX_BUILD_CORES"
      bash ${fossilizeSh} build
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${fossilizeSh} install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/fossilize/." "$out/"
    '';
  };

  wineSh = P.file (root + "/scripts/wine.sh");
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
      pkgs.autoconf pkgs.automake pkgs.libtool
      pkgs.pkg-config-unwrapped pkgs.python3 pkgs.perl pkgs.gettext pkgs.ccache
      pkgs.coreutils pkgs.findutils pkgs.gnused pkgs.gawk pkgs.gnugrep pkgs.diffutils pkgs.file
    ];
    postPatch = ''
      patchShebangs --build .
    '';
    TARGET_TRIPLE = A.targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    LLVM_MINGW_ROOT = "${llvmMingw}";
    TARGET_SYSROOT = "${androidLibs.wineSysroot}";
    HOST_FREETYPE = "${hostFreetype}";
    WINE_PREFIX = "/opt/wine";
    AMPHORA_CCACHE = "local";
    buildPhase = ''
      export HOME="$TMPDIR"
      ${ccacheLib.shellLib}
      amphora_ccache_init android wine
      export JOBS="$NIX_BUILD_CORES"
      bash ${wineSh} build
      amphora_ccache_report
    '';
    installPhase = ''
      export INSTALL_ROOT="$PWD/_install"
      mkdir -p "$INSTALL_ROOT"
      bash ${wineSh} install
      mkdir -p "$out"
      cp -a "$INSTALL_ROOT/opt/wine/." "$out/"
    '';
  };

  runtimeSh = P.file (root + "/scripts/runtime.sh");
  sysLibsTxt = P.file (root + "/scripts/android-system-libs.txt");
  runtime = pkgs.stdenvNoCC.mkDerivation {
    pname = "amphora-android-runtime";
    version = "${A.wine.upstreamTag}-${builtins.substring 0 12 A.wine.rev}";
    dontUnpack = true;
    dontFixup = true;
    dontStrip = true;
    dontUseMesonConfigure = true;
    dontUseCmakeConfigure = true;
    dontUseNinjaBuild = true;
    nativeBuildInputs = [ pkgs.python3 pkgs.gnutar pkgs.xz pkgs.coreutils pkgs.findutils pkgs.diffutils pkgs.file pkgs.gnused pkgs.gawk pkgs.gnugrep ];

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
      cp -f ${runtimeSh} .bst/scripts/runtime.sh
      cp -f ${sysLibsTxt} .bst/scripts/android-system-libs.txt
      cp -f ${checkUnwind} .bst/scripts/check-arm64ec-unwind.py
      export OUTPUT_DIR="$out/artifacts"
      bash .bst/scripts/runtime.sh
    '';
    installPhase = ''true'';
  };
in
{
  inherit fex turnip wrapper mesaWgl fossilize wine runtime;
}
