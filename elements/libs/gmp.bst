kind: autotools

description: |
  GMP 6.3.0 for Android/Bionic (API 30, 16 KB pages) using portable C
  arithmetic. Required by Nettle/Hogweed for GnuTLS (Wine TLS/bcrypt).

depends:
- filename: sdk/toolchain.bst
  type: build

sources:
- kind: tar
  url: gnu:gmp/gmp-6.3.0.tar.xz
  ref: a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898

variables:
  conf-root: "%{build-root}"
  command-subdir: _build
  conf-local: >-
    --host=%{target-triple}
    --build=x86_64-pc-linux-gnu
    --enable-shared
    --disable-static
    --disable-assembly

environment:
  CC_FOR_BUILD: /usr/bin/gcc
  CPP_FOR_BUILD: /usr/bin/cpp

config:
  strip-commands:
  - |
    find "%{install-root}" -type f -name '*.la' -delete
    find "%{install-root}%{prefix}/lib" -type f -name 'libgmp.so*' \
      -exec "$STRIP" {} +
