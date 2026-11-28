kind: manual

description: |
  Core Western Windows font aliases (Arial, Times New Roman, Georgia, Courier
  New) built from Liberation Fonts 2.1.5, matching Proton's font set and name
  mappings (Makefile.in) plus Proton's LiberationMono-Regular VDMX table.

  Uses the official prebuilt TTF release with a pure-Python fontTools wheel
  so the host SDK does not need FontForge. Output is /opt/fonts/share/fonts.

depends:
- filename: host/noble-amd64.bst
  junction: buildstream-sdk.bst
  type: build

sources:
- kind: tar
  url: github:liberationfonts/liberation-fonts/files/7261482/liberation-fonts-ttf-2.1.5.tar.gz
  ref: 7191c669bf38899f73a2094ed00f7b800553364f90e2637010a69c0e268f25d0
- kind: remote
  url: pypi:43/ef/3575cacafe63d7d78b639e815bb3637cd0a66c6365efc5aed636a92cdb12/fonttools-4.69.1-py3-none-any.whl
  ref: 20e9dfac71694d9eeae48bb53c877bdf43b914794d69a769940728a1929cc835
  filename: fonttools.whl
- kind: local
  path: scripts/fonts.py
  directory: .bst/scripts

environment:
  # Must match the liberation-fonts tarball version; ci/lint/check-pins.py checks it.
  FONTS_VERSION: 2.1.5
  FONTS_PREFIX: /opt/fonts
  INSTALL_ROOT: "%{install-root}"

config:
  install-commands:
  - |
    set -eu
    python3 -m zipfile -e fonttools.whl /tmp/fonttools
    mkdir -p "$INSTALL_ROOT$FONTS_PREFIX/share/fonts"
    PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/tmp/fonttools \
      python3 .bst/scripts/fonts.py . "$INSTALL_ROOT$FONTS_PREFIX/share/fonts"
    fonts_hash=$(LC_ALL=C sh -c 'cd "$1" && sha256sum *.ttf' _ "$INSTALL_ROOT$FONTS_PREFIX/share/fonts" | sha256sum | cut -c1-8)
    printf 'FONTS_VERSION=%s\nFONTS_HASH=%s\n' "$FONTS_VERSION" "$fonts_hash" > "$INSTALL_ROOT$FONTS_PREFIX/amphora-fonts.env"

  strip-commands: []
