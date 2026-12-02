kind: meson

description: |
  GStreamer Good 1.26.1 plugins required by Wine's winegstreamer (isomp4,
  matroska, avi, wavparse, audioparsers, id3demux, apetag, autodetect,
  deinterlace, videobox, videofilter/videoflip, debugutils/capssetter) on
  Android/Bionic (API 30, 16 KB pages), with zero external library collisions.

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
  url: gstreamer:gst-plugins-good/gst-plugins-good-1.26.1.tar.xz
  ref: fcdcb2f77620a599557b2843d1c6c55c2b660f5fc28222b542847d11d9ca982f

variables:
  meson-local: >-
    -Dauto_features=disabled
    -Dapetag=enabled
    -Daudioparsers=enabled
    -Dautodetect=enabled
    -Davi=enabled
    -Ddebugutils=enabled
    -Ddeinterlace=enabled
    -Dicydemux=enabled
    -Did3demux=enabled
    -Disomp4=enabled
    -Dmatroska=enabled
    -Dvideobox=enabled
    -Dvideofilter=enabled
    -Dwavparse=enabled
    -Dorc=disabled
    -Dnls=disabled

config:
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'libgst*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
