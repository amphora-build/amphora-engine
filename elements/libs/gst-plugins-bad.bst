kind: meson

description: |
  GStreamer Bad 1.26.1 plugins required by Wine's winegstreamer (videoparsers
  for h264parse/h265parse/vc1parse/mpegvideoparse/av1parse, mpegtsdemux, and
  audiobuffersplit) on Android/Bionic (API 30, 16 KB pages).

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

sources:
- kind: tar
  url: gstreamer:gst-plugins-bad/gst-plugins-bad-1.26.1.tar.xz
  ref: 9b8415b1bb3726a499578fb39907952981716643f660215fe68628fbd8629197

variables:
  meson-local: >-
    -Dauto_features=disabled
    -Dvideoparsers=enabled
    -Dmpegtsdemux=enabled
    -Daudiobuffersplit=enabled
    -Dorc=disabled
    -Dnls=disabled

config:
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'libgst*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
