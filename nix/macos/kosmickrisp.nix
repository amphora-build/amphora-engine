# Native Apple Silicon (arm64 macOS 27+ Metal 4) Mesa KosmicKrisp Vulkan ICD.
#
# Uses controlled `__noChroot = true` ONLY to access Apple's Xcode 27 Metal 4
# compiler/SDK and the shared `/var/cache/ccache/macos/kosmickrisp` cache.
# All Mesa build dependencies (LLVM, spirv-tools, spirv-llvm-translator, libclc,
# Python/mako/pyyaml, Meson, Ninja) come strictly from pinned nixpkgs — ZERO
# `/opt/homebrew` references.
{ pkgs, pins, root, macosLib, ccacheLib, mesaSrc }:
let
  P = import ../lib/path.nix;
  spec = pins.macos.mesa;
  patchDir = P.dir "patches-macos-mesa" (root + "/patches/macos/mesa-kosmickrisp");
  pyEnv = pkgs.python3.withPackages (ps: [ ps.mako ps.pyyaml ps.packaging ]);
  llvmPkgs = pkgs.llvmPackages_21;
  # Mesa's meson.build searches for libclang-cpp strictly inside `llvm-config --libdir`.
  # Merge llvm and libclang into one prefix and wrap llvm-config so --libdir/--includedir
  # expose both LLVM and Clang libraries/headers cleanly.
  llvmMerged = pkgs.symlinkJoin {
    name = "amphora-llvm-clang-21";
    paths = [
      llvmPkgs.llvm.dev
      llvmPkgs.llvm.lib
      llvmPkgs.libclang.dev
      llvmPkgs.libclang.lib
    ];
  };
  llvmConfigWrap = pkgs.writeShellScriptBin "llvm-config" ''
    case "$*" in
      *--libdir*) echo "${llvmMerged}/lib" ;;
      *--includedir*) echo "${llvmMerged}/include" ;;
      *) exec "${llvmPkgs.llvm.dev}/bin/llvm-config" "$@" ;;
    esac
  '';
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-macos-kosmickrisp";
  version = "main-${spec.short}";
  src = mesaSrc;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;
  dontUseMesonConfigure = true;
  dontUseNinjaBuild = true;
  dontUseCmakeConfigure = true;

  patches = [
    (patchDir + "/0001-wsi-metal-keep-three-drawables.patch")
    (patchDir + "/0002-wsi-metal-retire-old-swapchain-present-wait.patch")
    (patchDir + "/0003-kk-enable-fill-mode-non-solid.patch")
  ];

  nativeBuildInputs = [
    pkgs.meson
    pkgs.ninja
    pkgs.pkg-config
    pkgs.bison
    pkgs.flex
    pkgs.cmake
    pkgs.coreutils
    pkgs.findutils
    pkgs.gnused
    pyEnv
    llvmConfigWrap
    llvmMerged
    pkgs.spirv-tools
    pkgs.spirv-llvm-translator
    pkgs.mesa-libclc
    pkgs.ccache
  ];

  buildInputs = [
    llvmMerged
    pkgs.spirv-tools
    pkgs.spirv-llvm-translator
    pkgs.mesa-libclc
  ];

  configurePhase = ''
    runHook preConfigure
    ${macosLib.xcodeSdkPrelude}
    ${ccacheLib.shellLib}
    amphora_ccache_init macos kosmickrisp

    WRAP="$PWD/_ccache-wrap"
    amphora_ccache_wrap "$WRAP" clang "$XCODE_CC"
    amphora_ccache_wrap "$WRAP" clang++ "$XCODE_CXX"
    export CC="$WRAP/clang"
    export CXX="$WRAP/clang++"
    export OBJC="$WRAP/clang"
    export OBJCXX="$WRAP/clang++"

    export PATH="${llvmConfigWrap}/bin:${llvmMerged}/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
    export PKG_CONFIG_PATH="${llvmMerged}/lib/pkgconfig:${pkgs.spirv-tools}/lib/pkgconfig:${pkgs.spirv-llvm-translator}/lib/pkgconfig:${pkgs.mesa-libclc}/share/pkgconfig:''${PKG_CONFIG_PATH:-}"
    export CMAKE_PREFIX_PATH="${llvmMerged}:${pkgs.spirv-tools}:${pkgs.spirv-llvm-translator}:${pkgs.mesa-libclc}:''${CMAKE_PREFIX_PATH:-}"

    SDK_FLAGS="-isysroot $SDKROOT -I${llvmMerged}/include"
    LINK_FLAGS="-isysroot $SDKROOT -L${llvmMerged}/lib"
    meson setup _build . \
      --prefix="$out" \
      --libdir=lib \
      --buildtype=release \
      --wrap-mode=nodownload \
      -Db_ndebug=true \
      -Dc_args="${macosLib.commonCflags} $SDK_FLAGS" \
      -Dcpp_args="${macosLib.commonCflags} $SDK_FLAGS" \
      -Dobjc_args="${macosLib.commonCflags} $SDK_FLAGS" \
      -Dobjcpp_args="${macosLib.commonCflags} $SDK_FLAGS" \
      -Dc_link_args="${macosLib.commonLdflags} $LINK_FLAGS" \
      -Dcpp_link_args="${macosLib.commonLdflags} $LINK_FLAGS" \
      -Dobjc_link_args="${macosLib.commonLdflags} $LINK_FLAGS" \
      -Dobjcpp_link_args="${macosLib.commonLdflags} $LINK_FLAGS" \
      -Dplatforms=macos \
      -Dvulkan-drivers=kosmickrisp \
      -Dgallium-drivers= \
      -Dopengl=false \
      -Degl=disabled \
      -Dgles1=disabled \
      -Dgles2=disabled \
      -Dglx=disabled \
      -Dgbm=disabled \
      -Dxmlconfig=disabled \
      -Dzstd=disabled \
      -Dvalgrind=disabled \
      -Dlibunwind=disabled \
      -Dlmsensors=disabled \
      -Dperfetto=false \
      -Dvideo-codecs= \
      -Dbuild-tests=false
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    ninja -C _build -j"$NIX_BUILD_CORES"
    amphora_ccache_report
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    meson install -C _build --no-rebuild
    DYLIB="$out/lib/libvulkan_kosmickrisp.dylib"
    test -f "$DYLIB"
    /usr/bin/codesign -f -s - "$DYLIB" >/dev/null

    mkdir -p "$out/share/vulkan/icd.d"
    cat > "$out/share/vulkan/icd.d/kosmickrisp_mesa_icd.json" <<'EOF'
{
    "file_format_version": "1.0.1",
    "ICD": {
        "library_path": "../../../lib/libvulkan_kosmickrisp.dylib",
        "api_version": "1.4.0"
    }
}
EOF
    runHook postInstall
  '';
}
