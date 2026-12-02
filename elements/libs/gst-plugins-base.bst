kind: meson

description: |
  GStreamer Base 1.26.1 libraries and core plugins (playback/decodebin,
  typefind, app, audioconvert, audioresample, videoconvertscale, adder,
  pbtypes, ogg, and libgstgl-1.0 for Wine configure) on Android/Bionic
  (API 30, 16 KB pages).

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
- filename: libs/libogg.bst
  type: build
  config:
    location: /opt/android-sysroot

sources:
- kind: tar
  url: gstreamer:gst-plugins-base/gst-plugins-base-1.26.1.tar.xz
  ref: 659553636f84dcf388cad5cf6530e02b0b2d3dc450e76199287ba9db6a6c5226

variables:
  meson-local: >-
    -Dauto_features=disabled
    -Dadder=enabled
    -Dapp=enabled
    -Daudioconvert=enabled
    -Daudioresample=enabled
    -Dogg=enabled
    -Dpbtypes=enabled
    -Dplayback=enabled
    -Dtypefind=enabled
    -Dvideoconvertscale=enabled
    -Dgl=enabled
    -Dgl_platform=egl
    -Dgl_winsys=egl
    -Dgl_api=gles2
    -Dx11=disabled
    -Dorc=disabled
    -Dnls=disabled

config:
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'libgst*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
