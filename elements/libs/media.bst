kind: stack

description: |
  Media decoding stack for Wine's winegstreamer and winedmo on Android/Bionic
  (API 30, 16 KB pages): GLib, LGPL FFmpeg (with static dav1d), GStreamer
  core/base/good/bad/ugly(asfdemux), and gst-libav.

depends:
- filename: libs/glib.bst
- filename: libs/ffmpeg.bst
- filename: libs/gstreamer.bst
- filename: libs/gst-plugins-base.bst
- filename: libs/gst-plugins-good.bst
- filename: libs/gst-plugins-bad.bst
- filename: libs/gst-plugins-ugly.bst
- filename: libs/gst-libav.bst
