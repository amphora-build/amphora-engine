# Complete Android/Bionic (API 30, 16 KB pages) support & media library stack.
# Every library installs under `/usr` via `DESTDIR=$out` with `dontFixup = true`
# so zero `/nix/store` references enter any Android ELF.
{ pkgs, pins, root, androidLib, androidNdk }:
let
  L = pins.android.libs;
  fetchTar = spec: pkgs.fetchurl { url = spec.url; sha256 = spec.sha256; };

  freetype = androidLib.mkAndroidMeson {
    pname = "android-freetype";
    version = L.freetype.version;
    src = fetchTar L.freetype;
    mesonFlags = [
      "-Dbrotli=disabled"
      "-Dbzip2=disabled"
      "-Dharfbuzz=disabled"
      "-Dpng=disabled"
      "-Dzlib=disabled"
      "-Dtests=disabled"
    ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libfreetype.so*' -exec "$STRIP" {} +
    '';
  };

  gmp = androidLib.mkAndroidAutotools {
    pname = "android-gmp";
    version = L.gmp.version;
    src = fetchTar L.gmp;
    configureFlags = [
      "--build=x86_64-pc-linux-gnu"
      "--enable-shared"
      "--disable-static"
      "--disable-assembly"
    ];
    extraEnv = {
      CC_FOR_BUILD = "${pkgs.gcc}/bin/gcc";
      CPP_FOR_BUILD = "${pkgs.gcc}/bin/cpp";
    };
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgmp.so*' -exec "$STRIP" {} +
    '';
  };

  nettle = let
    sys = androidLib.mkAndroidSysroot "nettle" [ gmp ];
  in androidLib.mkAndroidAutotools {
    pname = "android-nettle";
    version = L.nettle.version;
    src = fetchTar L.nettle;
    deps = [ gmp ];
    nativeBuildInputs = [ pkgs.m4 ];
    configureFlags = [
      "--enable-shared"
      "--disable-static"
      "--disable-documentation"
      "--disable-openssl"
      "--with-include-path=${sys}/usr/include"
      "--with-lib-path=${sys}/usr/lib"
    ];
    extraEnv = {
      CC_FOR_BUILD = "${pkgs.gcc}/bin/gcc";
    };
    postInstall = ''
      test -e "$out/usr/lib/libhogweed.so"
      find "$out/usr/lib" -type f \( -name 'libnettle.so*' -o -name 'libhogweed.so*' \) -exec "$STRIP" {} +
    '';
  };

  gnutls = let
    sys = androidLib.mkAndroidSysroot "gnutls" [ gmp nettle ];
  in androidLib.mkAndroidAutotools {
    pname = "android-gnutls";
    version = L.gnutls.version;
    src = fetchTar L.gnutls;
    deps = [ gmp nettle ];
    configureFlags = [
      "--enable-shared"
      "--disable-static"
      "--disable-cxx"
      "--without-zlib"
      "--without-brotli"
      "--without-zstd"
      "--without-p11-kit"
      "--without-tpm"
      "--without-tpm2"
      "--disable-doc"
      "--disable-tests"
      "--disable-tools"
      "--disable-nls"
      "--disable-libdane"
      "--with-included-libtasn1"
      "--with-included-unistring"
      "--without-idn"
    ];
    extraEnv = {
      NETTLE_CFLAGS = "-I${sys}/usr/include";
      NETTLE_LIBS = "-L${sys}/usr/lib -lnettle";
      HOGWEED_CFLAGS = "-I${sys}/usr/include";
      HOGWEED_LIBS = "-L${sys}/usr/lib -lhogweed -lnettle -lgmp";
      GMP_CFLAGS = "-I${sys}/usr/include";
      GMP_LIBS = "-L${sys}/usr/lib -lgmp";
      gl_cv_func_fmemopen_works = "yes";
    };
    buildPhase = ''
      make -j"$NIX_BUILD_CORES" -C gl
      make -j"$NIX_BUILD_CORES" -C lib
    '';
    installPhase = ''
      make -C lib DESTDIR="$out" install
      test -e "$out/usr/lib/pkgconfig/gnutls.pc"
      find "$out" -type f -name '*.la' -delete
      find "$out/usr/lib" -type f -name 'libgnutls*.so*' -exec "$STRIP" {} +
    '';
  };

  libffi = androidLib.mkAndroidAutotools {
    pname = "android-libffi";
    version = L.libffi.version;
    src = fetchTar L.libffi;
    configureFlags = [ "--enable-static" "--disable-shared" ];
  };

  libiconv = androidLib.mkAndroidAutotools {
    pname = "android-libiconv";
    version = L.libiconv.version;
    src = fetchTar L.libiconv;
    configureFlags = [ "--enable-static" "--disable-shared" ];
  };

  libogg = androidLib.mkAndroidAutotools {
    pname = "android-libogg";
    version = L.libogg.version;
    src = fetchTar L.libogg;
    configureFlags = [ "--enable-static" "--disable-shared" ];
  };

  pcre2 = androidLib.mkAndroidCmake {
    pname = "android-pcre2";
    version = L.pcre2.version;
    src = fetchTar L.pcre2;
    cmakeFlags = [
      "-DBUILD_SHARED_LIBS=OFF"
      "-DBUILD_STATIC_LIBS=ON"
      "-DPCRE2_BUILD_PCRE2GREP=OFF"
      "-DPCRE2_BUILD_TESTS=OFF"
      "-DPCRE2_SUPPORT_UNICODE=ON"
      "-DPCRE2_SUPPORT_JIT=ON"
    ];
  };

  dav1d = androidLib.mkAndroidMeson {
    pname = "android-dav1d";
    version = L.dav1d.version;
    src = fetchTar L.dav1d;
    mesonFlags = [
      "-Ddefault_library=static"
      "-Denable_tools=false"
      "-Denable_tests=false"
      "-Denable_examples=false"
      "-Denable_docs=false"
    ];
  };

  proxyLibintlTar = fetchTar L.proxyLibintl;
  glib = let
    sys = androidLib.mkAndroidSysroot "glib" [ libffi pcre2 libiconv ];
  in androidLib.mkAndroidMeson {
    pname = "android-glib";
    version = L.glib.version;
    src = fetchTar L.glib;
    deps = [ libffi pcre2 libiconv ];
    nativeBuildInputs = [ pkgs.gnutar pkgs.gzip ];
    preConfigure = ''
      mkdir -p subprojects/proxy-libintl
      tar -xzf ${proxyLibintlTar} -C subprojects/proxy-libintl --strip-components=1
      gnulib="glib/gnulib/meson.build"
      if grep -q 'frexpl.*missing or broken' "$gnulib"; then
        sed -i "/error.*frexp.*missing or broken/s/^/# /" "$gnulib"
        sed -i "/gl_cv_func_frexpl_works = false/s/^.*$/  gl_cv_func_frexpl_works = true/" "$gnulib"
        sed -i "/gl_cv_func_frexp_works = false/s/^.*$/  gl_cv_func_frexp_works = true/" "$gnulib"
      fi
    '';
    mesonFlags = [
      "-Dintrospection=disabled"
      "-Druntime_dir=/usr/var/run"
      "-Dlibmount=disabled"
      "-Dman-pages=disabled"
      "-Dtests=false"
      "-Dselinux=disabled"
      "-Dlibelf=disabled"
      "-Dnls=disabled"
      "-Dinstalled_tests=false"
      "-Dc_link_args=-L${sys}/usr/lib -Wl,-z,max-page-size=16384 -Wl,--allow-shlib-undefined -l:libiconv.a"
    ];
    postInstall = ''
      for name in glib-2.0 gobject-2.0 gio-2.0 gmodule-2.0 gthread-2.0; do
        find "$out/usr/lib" -type f -name "lib$name.so*" -exec "$STRIP" {} +
      done
    '';
  };

  ffmpeg = let
    sys = androidLib.mkAndroidSysroot "ffmpeg" [ dav1d ];
  in pkgs.stdenvNoCC.mkDerivation ({
    pname = "android-ffmpeg";
    version = L.ffmpeg.version;
    src = fetchTar L.ffmpeg;
    dontFixup = true;
    dontStrip = true;
    nativeBuildInputs = [ pkgs.gnumake pkgs.pkg-config pkgs.coreutils pkgs.findutils pkgs.gnused ];

    configurePhase = ''
      mkdir -p _build && cd _build
      ../configure \
        --prefix=/usr \
        --enable-cross-compile \
        --target-os=android \
        --arch=aarch64 \
        --cpu=armv8-a \
        --cc="$CC" \
        --cxx="$CXX" \
        --host-cc="${pkgs.gcc}/bin/gcc" \
        --ar="$AR" \
        --ranlib="$RANLIB" \
        --nm="$NM" \
        --strip="$STRIP" \
        --pkg-config=pkg-config \
        --extra-cflags="-fPIC -O2 -I${sys}/usr/include" \
        --extra-ldflags="-L${sys}/usr/lib -Wl,-z,max-page-size=16384" \
        --enable-shared --disable-static --enable-pic --enable-neon --enable-asm \
        --disable-programs --disable-doc --disable-debug --disable-avdevice \
        --disable-postproc --disable-network --disable-vulkan --disable-everything \
        --enable-avcodec --enable-avformat --enable-avfilter --enable-swresample --enable-swscale \
        --enable-zlib --disable-bzlib --disable-lzma --enable-libdav1d \
        --enable-demuxers --enable-decoders --enable-parsers --enable-bsfs \
        --enable-protocol=file,pipe --disable-decoder=vvc
    '';
    buildPhase = ''make -j"$NIX_BUILD_CORES"'';
    installPhase = ''
      make DESTDIR="$out" install
      find "$out/usr/lib" -type f -name 'lib*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  } // (androidLib.commonEnv sys));

  gstHostPkgConfig = pkgs.writeShellScript "pkg-config-for-build" ''
    unset PKG_CONFIG_SYSROOT_DIR PKG_CONFIG_PATH
    export PKG_CONFIG_LIBDIR="${pkgs.glib.dev}/lib/pkgconfig"
    exec "${pkgs.pkg-config-unwrapped}/bin/pkg-config" "$@"
  '';
  gstNativeFile = pkgs.writeText "meson-gst-native.ini" ''
    [binaries]
    pkg-config = '${gstHostPkgConfig}'
    glib-mkenums = '${pkgs.glib.dev}/bin/glib-mkenums'
    glib-genmarshal = '${pkgs.glib.dev}/bin/glib-genmarshal'
  '';

  gstreamer = androidLib.mkAndroidMeson {
    pname = "android-gstreamer";
    version = L.gstreamer.version;
    src = fetchTar L.gstreamer;
    deps = [ glib ];
    nativeBuildInputs = [ pkgs.bison pkgs.flex pkgs.glib.dev ];
    mesonFlags = [
      "--native-file=${gstNativeFile}"
      "-Dintrospection=disabled" "-Ddoc=disabled" "-Dtests=disabled"
      "-Dexamples=disabled" "-Dbenchmarks=disabled" "-Dtools=disabled"
      "-Dbash-completion=disabled" "-Dptp-helper-permissions=none"
      "-Dgst_parse=false" "-Dnls=disabled"
    ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgst*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  };

  gstPluginsBase = androidLib.mkAndroidMeson {
    pname = "android-gst-plugins-base";
    version = L.gstPluginsBase.version;
    src = fetchTar L.gstPluginsBase;
    deps = [ glib gstreamer libogg ];
    nativeBuildInputs = [ pkgs.glib.dev ];
    mesonFlags = [
      "--native-file=${gstNativeFile}"
      "-Dauto_features=disabled" "-Dadder=enabled" "-Dapp=enabled"
      "-Daudioconvert=enabled" "-Daudioresample=enabled" "-Dogg=enabled"
      "-Dpbtypes=enabled" "-Dplayback=enabled" "-Dtypefind=enabled"
      "-Dvideoconvertscale=enabled" "-Dgl=enabled" "-Dgl_platform=egl"
      "-Dgl_api=gles2" "-Dorc=disabled" "-Dnls=disabled"
    ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgst*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  };

  gstPluginsGood = androidLib.mkAndroidMeson {
    pname = "android-gst-plugins-good";
    version = L.gstPluginsGood.version;
    src = fetchTar L.gstPluginsGood;
    deps = [ glib gstreamer gstPluginsBase ];
    nativeBuildInputs = [ pkgs.glib.dev ];
    mesonFlags = [
      "--native-file=${gstNativeFile}"
      "-Dauto_features=disabled" "-Dapetag=enabled" "-Daudioparsers=enabled"
      "-Dautodetect=enabled" "-Davi=enabled" "-Ddebugutils=enabled"
      "-Ddeinterlace=enabled" "-Dicydemux=enabled" "-Did3demux=enabled"
      "-Disomp4=enabled" "-Dmatroska=enabled" "-Dvideobox=enabled"
      "-Dvideofilter=enabled" "-Dwavparse=enabled" "-Dorc=disabled" "-Dnls=disabled"
    ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgst*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  };

  gstPluginsBad = androidLib.mkAndroidMeson {
    pname = "android-gst-plugins-bad";
    version = L.gstPluginsBad.version;
    src = fetchTar L.gstPluginsBad;
    deps = [ glib gstreamer gstPluginsBase ];
    nativeBuildInputs = [ pkgs.glib.dev ];
    mesonFlags = [
      "--native-file=${gstNativeFile}"
      "-Dauto_features=disabled" "-Dvideoparsers=enabled"
      "-Dmpegtsdemux=enabled" "-Daudiobuffersplit=enabled"
      "-Dorc=disabled" "-Dnls=disabled"
    ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgst*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  };

  gstPluginsUgly = androidLib.mkAndroidMeson {
    pname = "android-gst-plugins-ugly";
    version = L.gstPluginsUgly.version;
    src = fetchTar L.gstPluginsUgly;
    deps = [ glib gstreamer gstPluginsBase ];
    nativeBuildInputs = [ pkgs.glib.dev ];
    mesonFlags = [ "--native-file=${gstNativeFile}" "-Dauto_features=disabled" "-Dgpl=disabled" "-Dasfdemux=enabled" "-Dnls=disabled" ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgst*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  };

  gstLibav = androidLib.mkAndroidMeson {
    pname = "android-gst-libav";
    version = L.gstLibav.version;
    src = fetchTar L.gstLibav;
    deps = [ glib gstreamer gstPluginsBase ffmpeg ];
    nativeBuildInputs = [ pkgs.glib.dev ];
    mesonFlags = [ "--native-file=${gstNativeFile}" "-Ddoc=disabled" "-Dtests=disabled" ];
    postInstall = ''
      find "$out/usr/lib" -type f -name 'libgst*.so*' -exec "$STRIP" --strip-unneeded {} +
    '';
  };

  libdrm = androidLib.mkAndroidMeson {
    pname = "android-libdrm";
    version = L.libdrm.version;
    src = fetchTar L.libdrm;
    mesonFlags = [
      "-Dauto_features=disabled" "-Ddefault_library=static"
      "-Dtests=false" "-Dman-pages=disabled"
    ];
  };

  # Minimal compile-time sysroot for Wine (excludes runtime-only GStreamer plugins
  # so plugin changes never invalidate Wine builds).
  wineSysroot = androidLib.mkAndroidSysroot "wine-build" [
    freetype
    gmp
    nettle
    gnutls
    glib
    ffmpeg
    gstreamer
    gstPluginsBase
  ];

  # Full runtime sysroot staged into final runtime assembly.
  sysroot = androidLib.mkAndroidSysroot "runtime-full" [
    freetype
    gmp
    nettle
    gnutls
    glib
    ffmpeg
    gstreamer
    gstPluginsBase
    gstPluginsGood
    gstPluginsBad
    gstPluginsUgly
    gstLibav
  ];
in
{
  inherit
    freetype gmp nettle gnutls libffi libiconv libogg pcre2 dav1d
    glib ffmpeg gstreamer gstPluginsBase gstPluginsGood gstPluginsBad
    gstPluginsUgly gstLibav libdrm wineSysroot sysroot;
}
