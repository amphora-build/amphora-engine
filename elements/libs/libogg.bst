kind: autotools

description: |
  Static libogg 1.3.5 for gst-plugins-base's oggdemux on Android/Bionic
  (API 30).

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: xiph:ogg/libogg-1.3.5.tar.xz
  ref: c4d91be36fc8e54deae7575241e03f4211eb102afb3fc0775fbbc1b740016705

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
