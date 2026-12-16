# FEX 2612.1 for macOS Apple Silicon:
#   - ARM64EC (`libarm64ecfex.dll`) and AArch64 WoW64 (`libwow64fex.dll`) PE DLLs
#     built with llvm-mingw 20261215 (`HAS_CLANG_PRESERVE_ALL=FALSE` so Clang 23
#     preserves full ExtraRFETable unwind metadata, verified by gate script).
#   - Native Darwin `FEXUnixLib` (`libarm64ecfex.so`, `libwow64fex.so`) keeping
#     Apple Silicon hardware TSO (`thread_set_x86_64_compat(1)`) enabled.
{ pkgs, pins, root, macosLib, ccacheLib, llvmMingw, fexSrc }:
let
  P = import ../lib/path.nix;
  spec = pins.macos.fex;
  shortRev = builtins.substring 0 7 spec.rev;
  lazyAfpPatch = P.file (root + "/patches/macos/fex/0001-fex-apple-silicon-lazy-afp-fpcr-elision.patch");
  checkUnwind = P.file (root + "/scripts/check-arm64ec-unwind.py");
  fexUnixLibCpp = P.file ./fex-unixlib.cpp;
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-macos-fex";
  version = "${spec.version}-g${shortRev}";
  src = fexSrc;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;
  dontUseCmakeConfigure = true;
  dontUseNinjaBuild = true;

  patches = [
    lazyAfpPatch
  ];

  nativeBuildInputs = [
    pkgs.cmake
    pkgs.ninja
    pkgs.python3
    pkgs.ccache
    pkgs.coreutils
    pkgs.findutils
  ];

  buildPhase = ''
    runHook preBuild
    ${macosLib.xcodeSdkPrelude}
    ${ccacheLib.shellLib}
    amphora_ccache_init macos fex

    export PATH="${llvmMingw}/bin:$PATH"

    common=(
      -G Ninja
      -DCMAKE_BUILD_TYPE=Release
      -DENABLE_FEXCORE_PROFILER=True
      -DENABLE_LTO=False
      -DENABLE_ASSERTIONS=False
      -DENABLE_JEMALLOC_GLIBC_ALLOC=False
      -DBUILD_TESTING=False
      -DTUNE_ARCH=generic
      -DTUNE_CPU=none
      -DRANGES_NATIVE=OFF
      -DBUILD_STEAM_SUPPORT=True
      -DENABLE_CCACHE=False
      -DCMAKE_CXX_SCAN_FOR_MODULES=OFF
      -DFMT_MODULE=OFF
      -DHAS_CLANG_PRESERVE_ALL:BOOL=FALSE
      -DOVERRIDE_VERSION="FEX-${spec.version}-g${shortRev}"
      -DOVERRIDE_HASH="${shortRev}"
      -DCMAKE_INSTALL_PREFIX="$out"
    )

    for triple in aarch64-w64-mingw32 arm64ec-w64-mingw32; do
      echo "==> Building FEX ($triple)"
      cmake -S . -B "_build/$triple" "''${common[@]}" \
        -DCMAKE_TOOLCHAIN_FILE="$PWD/Data/CMake/toolchain_mingw.cmake" \
        -DMINGW_TRIPLE="$triple" \
        -DCMAKE_INSTALL_LIBDIR=lib/wine/aarch64-windows
      cmake --build "_build/$triple" -j"$NIX_BUILD_CORES"
    done

    amphora_ccache_report
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/lib/wine/aarch64-windows" "$out/lib/wine/aarch64-unix"

    for triple in aarch64-w64-mingw32 arm64ec-w64-mingw32; do
      cmake --install "_build/$triple"
    done

    # Hard build gate: every ARM64EC prologue must be covered by ExtraRFETable.
    python3 ${checkUnwind} \
      "$out/lib/wine/aarch64-windows/libarm64ecfex.dll"

    # Build native Darwin hardware-TSO FEXUnixLib (.so Mach-O dylibs).
    for lib in libarm64ecfex.so libwow64fex.so; do
      "$XCODE_CXX" ${macosLib.commonCflags} -std=c++20 \
        -dynamiclib -install_name "@rpath/$lib" \
        -Wl,-headerpad_max_install_names \
        -I"$PWD/Source/Windows/UnixLib" \
        ${fexUnixLibCpp} \
        -o "$out/lib/wine/aarch64-unix/$lib"
      /usr/bin/codesign -f -s - "$out/lib/wine/aarch64-unix/$lib" >/dev/null
    done
    runHook postInstall
  '';
}
