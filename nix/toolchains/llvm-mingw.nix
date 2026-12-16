# Pinned llvm-mingw UCRT toolchains (ARM64EC + AArch64 + i386 PE cross-compilers).
#
# - x86_64-linux:  llvm-mingw 20260721 (Android Proton 11 pin)
# - aarch64-darwin: llvm-mingw 20261215 universal (macOS Wine 12 + FEX 2612.1 pin)
{ pkgs, pins }:
let
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  spec = if isDarwin then pins.toolchains.llvmMingwMacos else pins.toolchains.llvmMingwAndroid;
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "llvm-mingw-ucrt";
  version = spec.tag;

  src = pkgs.fetchurl {
    url = spec.url;
    sha256 = spec.sha256;
  };

  nativeBuildInputs = pkgs.lib.optionals (!isDarwin) [ pkgs.autoPatchelfHook ];
  buildInputs = pkgs.lib.optionals (!isDarwin) [
    pkgs.stdenv.cc.cc.lib
    pkgs.zlib
    pkgs.zstd
    pkgs.xz
    pkgs.libxml2
    pkgs.ncurses
  ];

  dontAutoPatchelf = true;
  dontStrip = true;
  dontFixup = isDarwin;
  autoPatchelfIgnoreMissingDeps = [ "libxml2.so.2" ];

  unpackPhase = ''
    mkdir -p src-root
    tar -xf "$src" -C src-root --strip-components=1
  '';

  installPhase = ''
    mkdir -p "$out"
    cp -a src-root/. "$out/"
  '' + pkgs.lib.optionalString (!isDarwin) ''
    autoPatchelf "$out/bin" "$out/lib"
  '';
}
