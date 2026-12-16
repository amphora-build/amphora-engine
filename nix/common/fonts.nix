# Platform-independent Western (Liberation 2.1.5 -> Arial/Times/Courier/Georgia)
# and CJK (Noto Sans CJK 2.004 shared-glyf TrueType TTC) font pack.
# Identical output shared byte-for-byte between Android and macOS runtimes.
{ pkgs, pins, root }:
let
  P = import ../lib/path.nix;
  f = pins.common.fonts;
  fontsPy = P.file (root + "/scripts/fonts.py");
  cjkFontsPy = P.file (root + "/scripts/cjk_fonts.py");
  liberationTar = pkgs.fetchurl {
    url = f.liberation.url;
    sha256 = f.liberation.sha256;
  };
  notoTtc = pkgs.fetchurl {
    url = f.notoCjk.url;
    sha256 = f.notoCjk.sha256;
  };
  pyEnv = pkgs.python3.withPackages (ps: [ ps.fonttools ]);
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-fonts";
  version = "${f.liberation.version}-cjk${f.notoCjk.version}";
  dontUnpack = true;
  dontFixup = true;

  nativeBuildInputs = [ pyEnv pkgs.gnutar pkgs.gzip ];

  buildPhase = ''
    mkdir -p work/liberation "$out/share/fonts"
    tar -xzf "${liberationTar}" -C work/liberation --strip-components=1
    python3 ${fontsPy} work/liberation "$out/share/fonts"
    python3 ${cjkFontsPy} "${notoTtc}" "$out/share/fonts/NotoSansCJK-Regular.ttc"
  '';

  installPhase = ''
    cat > "$out/amphora-fonts.env" <<EOF
FONTS_VERSION=${f.liberation.version}
CJK_FONTS_VERSION=${f.notoCjk.version}
CJK_FONTS_COMMIT=${f.notoCjk.rev}
EOF
  '';
}
