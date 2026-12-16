# Shared Windows PE DXVK (ARM64EC + i386) built identically on Linux or macOS.
# Enforces scripts/check-arm64ec-unwind.py on every ARM64EC DLL at build time.
{ pkgs, pins, root, llvmMingw, dxvkSrc }:
let
  spec = pins.common.dxvk;
  patchDir = root + "/patches/common/dxvk";
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-dxvk";
  version = spec.describe;
  src = dxvkSrc;

  dontFixup = true;
  dontStrip = true;

  nativeBuildInputs = [
    pkgs.meson
    pkgs.ninja
    pkgs.python3
    pkgs.glslang
    pkgs.coreutils
    pkgs.findutils
    pkgs.gnused
    pkgs.git
  ];

  patches = [
    (patchDir + "/dxvk-keyed-mutex-kmt-fallback.patch")
  ];

  LLVM_MINGW_ROOT = "${llvmMingw}";
  D3D_PREFIX = "/opt/dxvk";
  DXVK_COMMIT = spec.rev;
  DXVK_DESCRIBE = spec.describe;

  preBuild = ''
    export PATH="${pkgs.glslang}/bin:${llvmMingw}/bin:$PATH"
    mkdir -p .bst/patches
    cp -f ${patchDir}/*.patch .bst/patches/
    export JOBS="$NIX_BUILD_CORES"
  '';

  buildPhase = ''
    runHook preBuild
    bash ${root}/scripts/d3d.sh dxvk build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    export INSTALL_ROOT="$PWD/_install"
    mkdir -p "$INSTALL_ROOT"
    bash ${root}/scripts/d3d.sh dxvk install
    mkdir -p "$out"
    cp -a "$INSTALL_ROOT/opt/dxvk/." "$out/"
    python3 ${root}/scripts/check-arm64ec-unwind.py "$out"/lib/wine/dxvk/aarch64-windows/*.dll
    runHook postInstall
  '';
}
