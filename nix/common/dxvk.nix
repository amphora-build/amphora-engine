# Shared Windows PE DXVK (ARM64EC + i386) built identically on Linux or macOS.
# Enforces scripts/check-arm64ec-unwind.py on every ARM64EC DLL at build time.
{ pkgs, pins, root, llvmMingw, dxvkSrc }:
let
  P = import ../lib/path.nix;
  spec = pins.common.dxvk;
  patchDir = P.dir "patches-dxvk" (root + "/patches/common/dxvk");
  d3dSh = P.file (root + "/scripts/d3d.sh");
  checkUnwind = P.file (root + "/scripts/check-arm64ec-unwind.py");
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-dxvk";
  version = spec.describe;
  src = dxvkSrc;

  dontFixup = true;
  dontStrip = true;
  dontUseMesonConfigure = true;
  dontUseNinjaBuild = true;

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

  postPatch = ''
    patchShebangs --build .
  '';

  LLVM_MINGW_ROOT = "${llvmMingw}";
  GLSLANG_ROOT = "${pkgs.glslang}";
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
    bash ${d3dSh} dxvk build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    export INSTALL_ROOT="$PWD/_install"
    mkdir -p "$INSTALL_ROOT"
    bash ${d3dSh} dxvk install
    mkdir -p "$out"
    cp -a "$INSTALL_ROOT/opt/dxvk/." "$out/"
    python3 ${checkUnwind} "$out"/lib/wine/dxvk/aarch64-windows/*.dll
    runHook postInstall
  '';
}
