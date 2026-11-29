kind: manual

description: |
  Static TrueType Noto Sans CJK Regular collection (JP, KR, SC, TC, HK + 5 Mono
  faces) converted from Google's official Noto Sans CJK 2.004 static OTC (CFF)
  via fontTools cu2qu, with shared glyf tables.

  Bundling static 400-weight TrueType CJK faces under C:\windows\Fonts avoids
  OEM ROM variance (variable fonts with thin weight 100 default, CFF2 outlines,
  or missing CJK regions) while matching Wine's existing wine.inf Replacements
  verbatim. Output is /opt/fonts/share/fonts/NotoSansCJK-Regular.ttc.

depends:
- filename: host/noble-amd64.bst
  junction: buildstream-sdk.bst
  type: build

sources:
- kind: remote
  url: github-raw:notofonts/noto-cjk/523d033d6cb47f4a80c58a35753646f5c3608a78/Sans/OTC/NotoSansCJK-Regular.ttc
  ref: b76b0433203017ca80401b2ee0dd69350349871c4b19d504c34dbdd80541690a
  filename: NotoSansCJK-Regular.ttc
- kind: remote
  url: pypi:43/ef/3575cacafe63d7d78b639e815bb3637cd0a66c6365efc5aed636a92cdb12/fonttools-4.69.1-py3-none-any.whl
  ref: 20e9dfac71694d9eeae48bb53c877bdf43b914794d69a769940728a1929cc835
  filename: fonttools.whl
- kind: local
  path: scripts/cjk_fonts.py
  directory: .bst/scripts

environment:
  # CJK_FONTS_COMMIT must match the noto-cjk source URL above (ci/lint/check-pins.py checks it).
  CJK_FONTS_VERSION: 2.004
  CJK_FONTS_COMMIT: 523d033d6cb47f4a80c58a35753646f5c3608a78
  FONTS_PREFIX: /opt/fonts
  INSTALL_ROOT: "%{install-root}"

config:
  install-commands:
  - |
    set -eu
    python3 -m zipfile -e fonttools.whl /tmp/fonttools
    mkdir -p "$INSTALL_ROOT$FONTS_PREFIX/share/fonts"
    out="$INSTALL_ROOT$FONTS_PREFIX/share/fonts/NotoSansCJK-Regular.ttc"
    PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/tmp/fonttools \
      python3 .bst/scripts/cjk_fonts.py NotoSansCJK-Regular.ttc "$out"
    cjk_hash=$(sha256sum "$out" | cut -c1-8)
    printf 'CJK_FONTS_VERSION=%s\nCJK_FONTS_HASH=%s\n' "$CJK_FONTS_VERSION" "$cjk_hash" \
      > "$INSTALL_ROOT$FONTS_PREFIX/amphora-cjk-fonts.env"

  strip-commands: []
