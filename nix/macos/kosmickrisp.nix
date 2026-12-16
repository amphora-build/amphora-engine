# Native Apple Silicon (arm64 macOS 27+ Metal 4) Mesa KosmicKrisp Vulkan ICD.
#
# Uses controlled `__noChroot = true` ONLY to access Apple's Xcode 27 Metal 4
# compiler/SDK and the shared `/var/cache/ccache/macos/kosmickrisp` cache.
# All Mesa build dependencies (LLVM, spirv-tools, spirv-llvm-translator, libclc,
# Python/mako/pyyaml, Meson, Ninja) come strictly from pinned nixpkgs — ZERO
# `/opt/homebrew` references.
{ pkgs, pins, root, macosLib, ccacheLib, mesaSrc }:
let
  spec = pins.macos.mesa;
  patchDir = root + "/patches/macos/mesa-kosmickrisp";
  pyEnv = pkgs.python3.withPackages (ps: [ ps.mako ps.pyyaml ps.packaging ]);
  llvmPkgs = pkgs.llvmPackages_21;
in
pkgs.stdenv.mkDerivation {
  pname = "amphora-macos-kosmickrisp";
  version = "main-${spec.short}";
  src = mesaSrc;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;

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
    pyEnv
    llvmPkgs.llvm.dev
    pkgs.spirv-tools
    pkgs.spirv-llvm-translator
    pkgs.libclc
    pkgs.ccache
  ];

  buildInputs = [
    llvmPkgs.llvm
    pkgs.spirv-tools
    pkgs.spirv-llvm-translator
    pkgs.libclc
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

    export PKG_CONFIG_PATH="${llvmPkgs.llvm.dev}/lib/pkgconfig:${pkgs.spirv-tools}/lib/pkgconfig:${pkgs.spirv-llvm-translator}/lib/pkgconfig:${pkgs.libclc}/share/pkgconfig:''${PKG_CONFIG_PATH:-}"
    export CMAKE_PREFIX_PATH="${llvmPkgs.llvm.dev}:${pkgs.spirv-tools}:${pkgs.spirv-llvm-translator}:${pkgs.libclc}:''${CMAKE_PREFIX_PATH:-}"

    meson setup _build . \
      --prefix="$out" \
      --libdir=lib \
      --buildtype=release \
      --wrap-mode=nodownload \
      -Db_ndebug=true \
      -Dc_args="${macosLib.commonCflags}" \
      -Dcpp_args="${macosLib.commonCflags}" \
      -Dobjc_args="${macosLib.commonCflags}" \
      -Dobjcpp_args="${macosLib.commonCflags}" \
      -Dc_link_args="${macosLib.commonLdflags}" \
      -Dcpp_link_args="${macosLib.commonLdflags}" \
      -Dobjc_link_args="${macosLib.commonLdflags}" \
      -Dobjcpp_link_args="${macosLib.commonLdflags}" \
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
