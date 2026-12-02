kind: autotools

description: |
  Static libffi 3.4.6 for GLib (gobject) on Android/Bionic (API 30).
  Linked statically into libgobject-2.0.so.0 so the runtime ships no extra
  libffi.so.

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: github:libffi/libffi/releases/download/v3.4.6/libffi-3.4.6.tar.gz
  ref: b0dea9df23c863a7a50e825440f3ebffabd65df1497108e5d437747843895a4e

variables:
  conf-root: "%{build-root}"
  command-subdir: _build
  conf-local: >-
    --host=%{target-triple}
    --enable-static
    --disable-shared
    --disable-docs

config:
  strip-commands:
  - |
    find "%{install-root}" -type f -name '*.la' -delete
