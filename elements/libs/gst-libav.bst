kind: meson

description: |
  GStreamer Libav 1.26.1 plugin linked against our shared LGPL FFmpeg 7.1.1
  libraries on Android/Bionic (API 30, 16 KB pages). Provides avdec_* video
  and audio decoders for winegstreamer.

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
- filename: libs/gstreamer.bst
  type: all
  config:
    location: /opt/android-sysroot
- filename: libs/gst-plugins-base.bst
  type: all
  config:
    location: /opt/android-sysroot
- filename: libs/ffmpeg.bst
  type: all
  config:
    location: /opt/android-sysroot

sources:
- kind: tar
  url: gstreamer:gst-libav/gst-libav-1.26.1.tar.xz
  ref: 350a20b45b6655b6e10265430bdfbb3c436a96e9611b79caabef8f10abe570ea

variables:
  meson-local: >-
    -Ddoc=disabled
    -Dtests=disabled

config:
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'libgst*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
