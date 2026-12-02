kind: manual

description: |
  LGPL FFmpeg 7.1.1 shared libraries (libavutil, libavcodec, libavformat,
  libavfilter, libswresample, libswscale) for Android/Bionic (API 30, 16 KB
  pages, ARM64 NEON).

  Shared by both Wine's winedmo (demuxing for mfsrcsnk/mfmp4srcsnk/mfasfsrcsnk)
  and gst-libav (decoding for winegstreamer: H.264, HEVC, WMV/VC-1, MPEG-1/2/4,
  VP8/VP9, AV1 via static libdav1d, AAC, WMA, MP3, Vorbis, Opus, etc.).

depends:
- filename: sdk/toolchain.bst
  type: build
- filename: libs/dav1d.bst
  type: all
  config:
    location: /opt/android-sysroot

sources:
- kind: tar
  url: ffmpeg:ffmpeg-7.1.1.tar.xz
  ref: 733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1

environment:
  PKG_CONFIG_PATH: ""
  PKG_CONFIG_SYSROOT_DIR: /opt/android-sysroot
  PKG_CONFIG_LIBDIR: "/opt/android-sysroot%{prefix}/lib/pkgconfig:/opt/android-sysroot%{prefix}/share/pkgconfig"
  JOBS: "%{max-jobs}"

environment-nocache:
- JOBS

config:
  configure-commands:
  - |
    mkdir -p _build
    cd _build || exit 1
    ../configure \
      --prefix="%{prefix}" \
      --enable-cross-compile \
      --target-os=android \
      --arch=aarch64 \
      --cpu=armv8-a \
      --cc="$CC" \
      --cxx="$CXX" \
      --ar="$AR" \
      --ranlib="$RANLIB" \
      --nm="$NM" \
      --strip="$STRIP" \
      --pkg-config=pkg-config \
      --extra-cflags="-fPIC -O2 -I/opt/android-sysroot%{prefix}/include" \
      --extra-ldflags="-L/opt/android-sysroot%{prefix}/lib -Wl,-z,max-page-size=16384" \
      --enable-shared \
      --disable-static \
      --enable-pic \
      --enable-neon \
      --enable-asm \
      --disable-programs \
      --disable-doc \
      --disable-debug \
      --disable-avdevice \
      --disable-postproc \
      --disable-network \
      --disable-vulkan \
      --disable-everything \
      --enable-avcodec \
      --enable-avformat \
      --enable-avfilter \
      --enable-swresample \
      --enable-swscale \
      --enable-zlib \
      --disable-bzlib \
      --disable-lzma \
      --enable-libdav1d \
      --enable-demuxers \
      --enable-decoders \
      --enable-parsers \
      --enable-bsfs \
      --enable-protocol=file,pipe \
      --disable-decoder=vvc
  build-commands:
  - |
    make -C _build -j"$JOBS"
  install-commands:
  - |
    make -C _build DESTDIR="%{install-root}" install
  strip-commands:
  - |
    find "%{install-root}%{prefix}/lib" -type f -name 'lib*.so*' \
      -exec "$STRIP" --strip-unneeded {} +
