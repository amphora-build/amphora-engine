# Android NDK r29 (Linux x86_64 host) packaged cleanly for Nix sandbox builds.
{ pkgs, pins }:
let
  spec = pins.toolchains.androidNdk;
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "android-ndk";
  version = spec.version;

  src = pkgs.fetchurl {
    url = spec.url;
    sha256 = spec.sha256;
  };

  nativeBuildInputs = [ pkgs.autoPatchelfHook pkgs.unzip ];
  buildInputs = [
    pkgs.stdenv.cc.cc.lib
    pkgs.zlib
    pkgs.zstd
    pkgs.libxml2
    pkgs.ncurses5
    pkgs.libxcrypt-legacy
  ];

  # Only patch host x86_64 ELF binaries inside prebuilt/linux-x86_64;
  # never touch Android Bionic target libraries under sysroot/.
  dontAutoPatchelf = true;
  dontStrip = true;

  unpackPhase = ''
    unzip -q "$src" -d unpack-root
    mv unpack-root/* src-root
  '';

  installPhase = ''
    mkdir -p "$out"
    cp -a src-root/. "$out/"
    autoPatchelf "$out/toolchains/llvm/prebuilt/linux-x86_64/bin" \
                 "$out/toolchains/llvm/prebuilt/linux-x86_64/lib" \
                 "$out/prebuilt/linux-x86_64/bin" || true
  '';
}
