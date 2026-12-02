kind: autotools

description: |
  GNU libiconv 1.17 static library for GLib on Android/Bionic (API 30).

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: gnu:libiconv/libiconv-1.17.tar.gz
  ref: 8f74213b56238c85a50a5329f77e06198771e70dd9a739779f4c02f65d971313

variables:
  conf-root: "%{build-root}"
  command-subdir: _build
  conf-local: >-
    --host=%{target-triple}
    --enable-static
    --disable-shared

config:
  strip-commands:
  - |
    find "%{install-root}" -type f -name '*.la' -delete
