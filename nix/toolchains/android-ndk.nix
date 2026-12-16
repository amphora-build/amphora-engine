# Android NDK r29 (Linux x86_64 host) packaged cleanly for Nix sandbox builds.
{ pkgs, pins }:
let
  spec = pins.toolchains.androidNdk;
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "android-ndk";
  version = spec.version;

  src = pkgs.fetchzip {
    url = spec.url;
    sha256 = spec.sha256;
    stripRoot = true;
  };

  nativeBuildInputs = [ pkgs.autoPatchelfHook ];
  buildInputs = [
    pkgs.stdenv.cc.cc.lib
    pkgs.zlib
    pkgs.ncurses5
    pkgs.libxcrypt-legacy
  ];

  # Only patch host x86_64 ELF binaries inside prebuilt/linux-x86_64;
  # never touch Android Bionic target libraries under sysroot/.
  dontAutoPatchelf = true;
  dontStrip = true;

  installPhase = ''
    mkdir -p "$out"
    cp -a . "$out/"
    autoPatchelf "$out/toolchains/llvm/prebuilt/linux-x86_64/bin" \
                 "$out/toolchains/llvm/prebuilt/linux-x86_64/lib" \
                 "$out/prebuilt/linux-x86_64/bin" || true
  '';
}
