kind: cmake

description: |
  Static PCRE2 10.44 (8-bit, Unicode + JIT) for GLib on Android/Bionic
  (API 30). Linked statically into libglib-2.0.so.0 so the runtime ships no
  libpcre2*.so (Android's platform ships libpcre2.so).

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: github:PCRE2Project/pcre2/releases/download/pcre2-10.44/pcre2-10.44.tar.bz2
  ref: d34f02e113cf7193a1ebf2770d3ac527088d485d4e047ed10e5d217c6ef5de96

variables:
  cmake-local: >-
    -DBUILD_SHARED_LIBS=OFF
    -DBUILD_STATIC_LIBS=ON
    -DPCRE2_BUILD_PCRE2GREP=OFF
    -DPCRE2_BUILD_TESTS=OFF
    -DPCRE2_SUPPORT_UNICODE=ON
    -DPCRE2_SUPPORT_JIT=ON

config:
  strip-commands: []
