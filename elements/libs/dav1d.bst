kind: meson

description: |
  Static dav1d 1.5.1 (ARM64 NEON AV1 decoder) for FFmpeg on Android/Bionic
  (API 30). Linked statically into libavcodec.so.61.

depends:
- filename: profiles/android-cross-files.bst
  junction: buildstream-sdk.bst
  type: build
  config:
    location: /opt/amphora-sdk/profiles
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: videolan:dav1d/1.5.1/dav1d-1.5.1.tar.xz
  ref: 401813f1f89fa8fd4295805aa5284d9aed9bc7fc1fdbe554af4292f64cbabe21

variables:
  meson-local: >-
    -Ddefault_library=static
    -Denable_tools=false
    -Denable_tests=false
    -Denable_examples=false
    -Denable_docs=false

config:
  strip-commands: []
