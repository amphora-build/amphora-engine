# Shared Windows PE vkd3d-proton (ARM64EC + i386) built identically on Linux or macOS.
# Enforces scripts/check-arm64ec-unwind.py on every ARM64EC DLL at build time.
{ pkgs, pins, root, llvmMingw, vkd3dSrc }:
let
  spec = pins.common.vkd3dProton;
  patchDir = root + "/patches/common/vkd3d-proton";
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-vkd3d-proton";
  version = spec.describe;
  src = vkd3dSrc;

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
    (patchDir + "/vkd3d-mali-fp16-alignment.patch")
  ];

  LLVM_MINGW_ROOT = "${llvmMingw}";
  D3D_PREFIX = "/opt/vkd3d-proton";
  VKD3D_COMMIT = spec.rev;
  VKD3D_BUILD = spec.build;
  VKD3D_DESCRIBE = spec.describe;

  preBuild = ''
    export PATH="${pkgs.glslang}/bin:${llvmMingw}/bin:$PATH"
    mkdir -p .bst/patches
    cp -f ${patchDir}/*.patch .bst/patches/
    export JOBS="$NIX_BUILD_CORES"
  '';

  buildPhase = ''
    runHook preBuild
    bash ${root}/scripts/d3d.sh vkd3d-proton build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    export INSTALL_ROOT="$PWD/_install"
    mkdir -p "$INSTALL_ROOT"
    bash ${root}/scripts/d3d.sh vkd3d-proton install
    mkdir -p "$out"
    cp -a "$INSTALL_ROOT/opt/vkd3d-proton/." "$out/"
    python3 ${root}/scripts/check-arm64ec-unwind.py "$out"/lib/wine/vkd3d-proton/aarch64-windows/*.dll
    runHook postInstall
  '';
}
