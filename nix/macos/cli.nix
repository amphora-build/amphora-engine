# Zero-dependency native arm64-apple-darwin thin-prefix runner CLI (`amphora-mac`).
{ pkgs, root }:
let
  P = import ../lib/path.nix;
  cliSrc = P.dir "amphora-mac-src" (root + "/tools/amphora-mac");
in
pkgs.stdenv.mkDerivation {
  pname = "amphora-mac";
  version = "0.1.0";
  src = cliSrc;

  nativeBuildInputs = [ pkgs.rustc ];

  buildPhase = ''
    rustc -O --edition 2021 -o amphora-mac src/main.rs
  '';

  installPhase = ''
    mkdir -p "$out/bin"
    install -m 755 amphora-mac "$out/bin/amphora-mac"
  '';
}
