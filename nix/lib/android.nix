# Clean-room Android/Bionic (aarch64-linux-android30, 16 KB ELF page alignment)
# cross-compilation builders for Nix.
#
# Key invariant: EVERY target derivation compiles with `--prefix=/usr`, installs
# via `DESTDIR=$out`, and sets `dontFixup = true` so ZERO `/nix/store` paths
# ever enter Bionic ELF binaries, DT_RUNPATH, or Wine/GStreamer data paths.
{ pkgs, pins, androidNdk }:
let
  lib = pkgs.lib;
  targetTriple = pins.android.targetTriple;
  ndkToolchain = "${androidNdk}/toolchains/llvm/prebuilt/linux-x86_64";
  ndkBin = "${ndkToolchain}/bin";

  mesonCrossFile = pkgs.writeText "meson-${targetTriple}.ini" ''
    [binaries]
    c = '${ndkBin}/${targetTriple}-clang'
    cpp = '${ndkBin}/${targetTriple}-clang++'
    ar = '${ndkBin}/llvm-ar'
    strip = '${ndkBin}/llvm-strip'
    ranlib = '${ndkBin}/llvm-ranlib'
    pkg-config = '${pkgs.pkg-config-unwrapped}/bin/pkg-config'

    [built-in options]
    c_args = ['-fPIC', '-O2']
    cpp_args = ['-fPIC', '-O2']
    c_link_args = ['-Wl,-z,max-page-size=16384', '-Wl,--allow-shlib-undefined']
    cpp_link_args = ['-Wl,-z,max-page-size=16384', '-Wl,--allow-shlib-undefined']

    [properties]
    needs_exe_wrapper = true

    [host_machine]
    system = 'android'
    cpu_family = 'aarch64'
    cpu = 'aarch64'
    endian = 'little'
  '';

  mkAndroidSysroot = name: deps:
    pkgs.symlinkJoin {
      name = "android-sysroot-${name}";
      paths = deps;
    };

  commonEnv = sysroot: {
    TARGET_TRIPLE = targetTriple;
    ANDROID_NDK_HOME = "${androidNdk}";
    CC = "${ndkBin}/${targetTriple}-clang";
    CXX = "${ndkBin}/${targetTriple}-clang++";
    AR = "${ndkBin}/llvm-ar";
    RANLIB = "${ndkBin}/llvm-ranlib";
    NM = "${ndkBin}/llvm-nm";
    STRIP = "${ndkBin}/llvm-strip";
    LC_ALL = "C.UTF-8";
    PKG_CONFIG_PATH = "";
    PKG_CONFIG_SYSROOT_DIR = "${sysroot}";
    PKG_CONFIG_LIBDIR = "${sysroot}/usr/lib/pkgconfig:${sysroot}/usr/share/pkgconfig";
    CFLAGS = "-fPIC -O2 -I${sysroot}/usr/include";
    CPPFLAGS = "-I${sysroot}/usr/include";
    LDFLAGS = "-L${sysroot}/usr/lib -Wl,-z,max-page-size=16384 -Wl,--allow-shlib-undefined";
  };

  mkAndroidAutotools =
    { pname
    , version
    , src
    , deps ? [ ]
    , nativeBuildInputs ? [ ]
    , configureFlags ? [ ]
    , extraEnv ? { }
    , preConfigure ? ""
    , buildPhase ? null
    , installPhase ? null
    , postInstall ? ""
    }:
    let
      sysroot = mkAndroidSysroot pname deps;
    in
    pkgs.stdenvNoCC.mkDerivation ({
      inherit pname version src preConfigure;
      dontFixup = true;
      dontStrip = true;
      nativeBuildInputs = [
        pkgs.gnumake
        pkgs.pkg-config-unwrapped
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnused
        pkgs.gawk
        pkgs.gnugrep
        pkgs.diffutils
        pkgs.file
      ] ++ nativeBuildInputs;

      configurePhase = ''
        patchShebangs --build .
        runHook preConfigure
        mkdir -p _build && cd _build
        ../configure \
          --prefix=/usr \
          --host=${targetTriple} \
          ${lib.escapeShellArgs configureFlags}
        runHook postConfigure
      '';

      buildPhase = if buildPhase != null then buildPhase else ''
        runHook preBuild
        make -j"$NIX_BUILD_CORES"
        runHook postBuild
      '';

      installPhase = if installPhase != null then installPhase else ''
        runHook preInstall
        make DESTDIR="$out" install
        find "$out" -type f -name '*.la' -delete
        ${postInstall}
        runHook postInstall
      '';
    } // (commonEnv sysroot) // extraEnv);

  mkAndroidMeson =
    { pname
    , version
    , src
    , deps ? [ ]
    , nativeBuildInputs ? [ ]
    , mesonFlags ? [ ]
    , extraEnv ? { }
    , postUnpack ? ""
    , preConfigure ? ""
    , postInstall ? ""
    }:
    let
      sysroot = mkAndroidSysroot pname deps;
    in
    pkgs.stdenvNoCC.mkDerivation ({
      inherit pname version src postUnpack preConfigure;
      dontFixup = true;
      dontStrip = true;
      dontUseMesonConfigure = true;
      dontUseNinjaBuild = true;
      nativeBuildInputs = [
        pkgs.meson
        pkgs.ninja
        pkgs.pkg-config-unwrapped
        pkgs.python3
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnused
      ] ++ nativeBuildInputs;

      configurePhase = ''
        patchShebangs --build .
        runHook preConfigure
        meson setup _build . \
          --prefix=/usr \
          --libdir=lib \
          --buildtype=release \
          --cross-file=${mesonCrossFile} \
          -Dc_args="-fPIC -O2 -I${sysroot}/usr/include" \
          -Dcpp_args="-fPIC -O2 -I${sysroot}/usr/include" \
          -Dc_link_args="-L${sysroot}/usr/lib -Wl,-z,max-page-size=16384 -Wl,--allow-shlib-undefined" \
          -Dcpp_link_args="-L${sysroot}/usr/lib -Wl,-z,max-page-size=16384 -Wl,--allow-shlib-undefined" \
          ${lib.escapeShellArgs mesonFlags}
        runHook postConfigure
      '';

      buildPhase = ''
        runHook preBuild
        ninja -C _build -j"$NIX_BUILD_CORES"
        runHook postBuild
      '';

      installPhase = ''
        runHook preInstall
        DESTDIR="$out" meson install -C _build --no-rebuild
        ${postInstall}
        runHook postInstall
      '';
    } // (commonEnv sysroot) // extraEnv);
in
{
  inherit
    targetTriple
    ndkToolchain
    ndkBin
    mesonCrossFile
    mkAndroidSysroot
    commonEnv
    mkAndroidAutotools
    mkAndroidMeson
    ;
}
