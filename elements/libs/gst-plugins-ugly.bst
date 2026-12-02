kind: meson

description: |
  GStreamer Ugly 1.26.1 LGPL-only build (gpl=disabled, asfdemux=enabled) so
  DirectShow and wmvcore can demux ASF/WMV/WMA streams via winegstreamer on
  Android/Bionic (API 30, 16 KB pages).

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
  url: gstreamer:gst-plugins-ugly/gst-plugins-ugly-1.26.1.tar.xz
  ref: 34d9bcec8e88b008839d8de33fb043ae75eb04e466df74066fd66ee487a8ec4f

variables:
  meson-local: >-
    -Dauto_features=disabled
    -Dgpl=disabled
    -Dasfdemux=enabled
    -Dnls=disabled

config:
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'libgst*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
