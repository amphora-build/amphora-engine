kind: meson

description: |
  GStreamer 1.26.1 core libraries and coreelements plugin for Android/Bionic
  (API 30, 16 KB pages), required by Wine's winegstreamer.

depends:
- filename: profiles/android-cross-files.bst
  junction: buildstream-sdk.bst
  type: build
  config:
    location: /opt/amphora-sdk/profiles
- filename: sdk/toolchain.bst
  type: build
- filename: libs/glib.bst
  type: all
  config:
    location: /opt/android-sysroot

sources:
- kind: tar
  url: gstreamer:gstreamer/gstreamer-1.26.1.tar.xz
  ref: 30a4c4a5e48345583eb596aa265d0f53c0feb93011d93a6aaa70dd6e3c519dc4

variables:
  meson-local: >-
    -Dintrospection=disabled
    -Ddoc=disabled
    -Dtests=disabled
    -Dexamples=disabled
    -Dbenchmarks=disabled
    -Dtools=disabled
    -Dbash-completion=disabled
    -Dptp-helper-permissions=none
    -Dgst_parse=false
    -Dnls=disabled

config:
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'libgst*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
