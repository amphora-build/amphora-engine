kind: meson

description: |
  GLib 2.82.4 for Android/Bionic (API 30, 16 KB pages), required by GStreamer
  and Wine's winegstreamer.

  Links static libiconv, libffi, libpcre2-8, and proxy-libintl, and resolves
  libz.so against Android NDK API 30 so the runtime ships no colliding libz.so,
  libpcre2.so, or extra support libraries.

depends:
- filename: profiles/android-cross-files.bst
  junction: buildstream-sdk.bst
  type: build
  config:
    location: /opt/amphora-sdk/profiles
- filename: sdk/toolchain.bst
  type: build
- filename: libs/libffi.bst
  type: all
  config:
    location: /opt/android-sysroot
- filename: libs/pcre2.bst
  type: all
  config:
    location: /opt/android-sysroot
- filename: libs/libiconv.bst
  type: build
  config:
    location: /opt/android-sysroot

sources:
- kind: tar
  url: gnome:glib/2.82/glib-2.82.4.tar.xz
  ref: 37dd0877fe964cd15e9a2710b044a1830fb1bd93652a6d0cb6b8b2dff187c709
- kind: tar
  url: github:frida/proxy-libintl/archive/refs/tags/0.4.tar.gz
  ref: 13ef3eea0a3bc0df55293be368dfbcff5a8dd5f4759280f28e030d1494a5dffb
  directory: subprojects/proxy-libintl

variables:
  meson-local: >-
    -Dintrospection=disabled
    -Druntime_dir=/usr/var/run
    -Dlibmount=disabled
    -Dman-pages=disabled
    -Dtests=false
    -Dselinux=disabled
    -Dlibelf=disabled
    -Dnls=disabled
    -Dinstalled_tests=false

environment:
  LDFLAGS: >-
    -L/opt/android-sysroot/usr/lib
    -Wl,-z,max-page-size=16384
    -Wl,--allow-shlib-undefined
    -l:libiconv.a

config:
  configure-commands:
  - |
    gnulib="%{conf-root}/glib/gnulib/meson.build"
    if grep -q 'frexpl.*missing or broken' "$gnulib"; then
      sed -i "/error.*frexp.*missing or broken/s/^/# /" "$gnulib"
      sed -i "/gl_cv_func_frexpl_works = false/s/^.*$/  gl_cv_func_frexpl_works = true/" "$gnulib"
      sed -i "/gl_cv_func_frexp_works = false/s/^.*$/  gl_cv_func_frexp_works = true/" "$gnulib"
    fi
  - |
    %{meson}
  strip-commands:
  - |
    libdir="%{install-root}%{prefix}/lib"
    for name in glib-2.0 gobject-2.0 gio-2.0 gmodule-2.0 gthread-2.0; do
      find "$libdir" -type f -name "lib$name.so*" -exec "$STRIP" {} +
    done
