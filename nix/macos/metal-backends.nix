# Direct-Metal sidecar backends for macOS Apple Silicon:
#   - DXMT (v0.81): D3D10/D3D11/DXGI -> Metal (ARM64X builtins + arm64 winemetal.so)
#   - Mullion (v0.5.1): D3D10/D3D11/D3D12/DXGI -> Metal 4 (ARM64X builtins + arm64 winemetal.so)
#
# Both are staged as optional sidecars under `lib/wine/{dxmt,mullion}/` so the
# default Vulkan (KosmicKrisp + DXVK) layout in `lib/wine/aarch64-windows/` stays
# untouched. Note that DXMT and Mullion DLLs are Wine builtins (`=b`), not native.
{ pkgs, pins }:
let
  mkMetalBackend = { name, spec }:
    let
      tarball = pkgs.fetchurl {
        url = spec.url;
        sha256 = spec.sha256;
      };
    in
    pkgs.stdenvNoCC.mkDerivation {
      pname = "amphora-macos-${name}";
      version = spec.version;
      dontUnpack = true;
      dontFixup = true;
      dontStrip = true;
      nativeBuildInputs = [ pkgs.gnutar pkgs.gzip ];

      installPhase = ''
        TMP="$PWD/unpack"
        mkdir -p "$TMP"
        tar -xzf "${tarball}" -C "$TMP"

        SRC="$TMP/${spec.version}"
        if [ ! -d "$SRC/aarch64-windows" ]; then
          SRC="$(find "$TMP" -mindepth 1 -maxdepth 2 -type d -name aarch64-windows -exec dirname {} \; | head -n 1)"
        fi
        test -d "$SRC/aarch64-windows"
        test -f "$SRC/aarch64-unix/winemetal.so"

        DST="$out/lib/wine/${name}"
        mkdir -p "$DST/aarch64-windows" "$DST/i386-windows" "$DST/aarch64-unix"
        cp -f "$SRC"/aarch64-windows/*.dll "$DST/aarch64-windows/"
        if [ -d "$SRC/i386-windows" ]; then
          cp -f "$SRC"/i386-windows/*.dll "$DST/i386-windows/"
        fi
        cp -f "$SRC/aarch64-unix/winemetal.so" "$DST/aarch64-unix/winemetal.so"
        chmod 755 "$DST/aarch64-unix/winemetal.so"
      '';
    };
in
{
  dxmt = mkMetalBackend {
    name = "dxmt";
    spec = pins.macos.dxmt;
  };
  mullion = mkMetalBackend {
    name = "mullion";
    spec = pins.macos.mullion;
  };
}
