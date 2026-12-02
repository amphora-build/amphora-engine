kind: autotools

description: |
  GnuTLS 3.8.11 for Wine TLS (schannel/secur32) and bcrypt crypto on
  Android/Bionic (API 30, 16 KB pages).

  Built with --without-zlib and --disable-cxx so the runtime does not ship
  libz.so (which would collide with Android's platform libz.so) or
  libc++_shared.so. Only LGPL gnulib and libgnutls are built.

depends:
- filename: sdk/toolchain.bst
  type: build
- filename: libs/gmp.bst
  type: all
  config:
    location: /opt/android-sysroot
- filename: libs/nettle.bst
  type: all
  config:
    location: /opt/android-sysroot

sources:
- kind: tar
  url: gnutls:v3.8/gnutls-3.8.11.tar.xz
  ref: 91bd23c4a86ebc6152e81303d20cf6ceaeb97bc8f84266d0faec6e29f17baa20

variables:
  conf-root: "%{build-root}"
  command-subdir: _build
  conf-local: >-
    --host=%{target-triple}
    --enable-shared
    --disable-static
    --disable-cxx
    --without-zlib
    --without-brotli
    --without-zstd
    --without-p11-kit
    --without-tpm
    --without-tpm2
    --disable-doc
    --disable-tests
    --disable-tools
    --disable-nls
    --disable-libdane
    --with-included-libtasn1
    --with-included-unistring
    --without-idn

environment:
  NETTLE_CFLAGS: "-I/opt/android-sysroot/usr/include"
  NETTLE_LIBS: "-L/opt/android-sysroot/usr/lib -lnettle"
  HOGWEED_CFLAGS: "-I/opt/android-sysroot/usr/include"
  HOGWEED_LIBS: "-L/opt/android-sysroot/usr/lib -lhogweed -lnettle -lgmp"
  GMP_CFLAGS: "-I/opt/android-sysroot/usr/include"
  GMP_LIBS: "-L/opt/android-sysroot/usr/lib -lgmp"
  gl_cv_func_fmemopen_works: "yes"
  JOBS: "%{max-jobs}"

environment-nocache:
- JOBS

config:
  build-commands:
  - |
    make -j"$JOBS" -C gl
    make -j"$JOBS" -C lib
  install-commands:
  - |
    make -C lib DESTDIR="%{install-root}" install
    test -e "%{install-root}%{prefix}/lib/pkgconfig/gnutls.pc"
  strip-commands:
  - |
    find "%{install-root}" -type f -name '*.la' -delete
    find "%{install-root}%{prefix}/lib" -type f -name 'libgnutls*.so*' \
      -exec "$STRIP" {} +
