# Wine 12.0-rc2 for macOS Apple Silicon (native arm64-apple-darwin + arm64ec,aarch64,i386).
#
# Zero `/opt/homebrew` dependencies: every C/multimedia/Vulkan library comes from
# pinned nixpkgs, linked with `-Wl,-headerpad_max_install_names` so `runtime.nix`
# can cleanly relocate all dylibs to `@rpath/` and pass `check-macho-hygiene.py`.
{ pkgs, pins, root, macosLib, ccacheLib, llvmMingw, wineSrc }:
let
  P = import ../lib/path.nix;
  spec = pins.macos.wine;
  patchDir = P.dir "patches-macos-wine" (root + "/patches/macos/wine");
  gstPkgs = pkgs.gst_all_1;
  wineDeps = [
    pkgs.freetype
    pkgs.gnutls
    pkgs.sdl2-compat
    pkgs.ffmpeg-headless
    pkgs.glib
    gstPkgs.gstreamer
    gstPkgs.gst-plugins-base
    pkgs.vulkan-loader
    pkgs.vulkan-headers
    pkgs.gettext
    pkgs.libpng
    pkgs.zlib
  ];
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-macos-wine";
  version = spec.tag;
  src = wineSrc;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;

  patches = [
    (patchDir + "/0001-macos-id-regs.patch")
    (patchDir + "/0002-suspend-in-dyld.patch")
    (patchDir + "/0003-ime-ascii-layout.patch")
    (patchDir + "/0004-darwin-inproc-sync-fsync-wtab.patch")
    (patchDir + "/0005-cjk-font-replacements.patch")
    (patchDir + "/0006-winemac-disable-gamma-and-emulate-modeset.patch")
    (patchDir + "/0007-winemac-dxmt-metal-view-bridge.patch")
    (patchDir + "/0008-ntdll-amphora-dll-prepend.patch")
  ];

  nativeBuildInputs = [
    pkgs.bison
    pkgs.flex
    pkgs.m4
    pkgs.gnumake
    pkgs.pkg-config
    pkgs.python3
    pkgs.perl
    pkgs.gettext
    pkgs.ccache
    pkgs.coreutils
    pkgs.findutils
    pkgs.gnused
  ];

  buildInputs = wineDeps;

  postPatch = ''
    python3 - loader/wine.inf.in <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
orig = s
s = s.replace(
    'HKLM,Software\\Microsoft\\Wow64\\amd64,,2,"xtajit64.dll"',
    'HKLM,Software\\Microsoft\\Wow64\\amd64,,2,"libarm64ecfex.dll"',
)
s = s.replace(
    'HKLM,Software\\Microsoft\\Wow64\\x86,,2,"xtajit.dll"',
    'HKLM,Software\\Microsoft\\Wow64\\x86,,2,"libwow64fex.dll"',
)
assert s != orig, "wine.inf.in FEX replacement did not match!"
p.write_text(s)
PY
    # Register wine/darwin_inproc_sync.h in include/Makefile.in so tools/makedep
    # resolves `#include "wine/darwin_inproc_sync.h"` on a clean configure.
    python3 - include/Makefile.in <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if "wine/darwin_inproc_sync.h" not in s:
    target = "\twine/list.h \\\n"
    assert target in s, "wine/list.h not found in include/Makefile.in"
    s = s.replace(target, "\twine/darwin_inproc_sync.h \\\n" + target, 1)
    p.write_text(s)
PY
  '';

  configurePhase = ''
    runHook preConfigure
    ${macosLib.xcodeSdkPrelude}
    ${ccacheLib.shellLib}
    amphora_ccache_init macos wine

    WRAP="$PWD/_ccache-wrap"
    amphora_ccache_wrap "$WRAP" clang "$XCODE_CC"
    amphora_ccache_wrap "$WRAP" clang++ "$XCODE_CXX"

    mapfile -t MINGW_CFGS < <(find "${llvmMingw}/bin" -maxdepth 1 -name '*.cfg' | sort)
    amphora_ccache_wrap "$WRAP" mingw-clang "${llvmMingw}/bin/clang" "''${MINGW_CFGS[@]}"
    amphora_ccache_wrap "$WRAP" mingw-clang++ "${llvmMingw}/bin/clang++" "''${MINGW_CFGS[@]}"

    # Keep Xcode /usr/bin ahead of llvm-mingw for host builds; PE uses explicit *_CC vars.
    export PATH="${pkgs.bison}/bin:${pkgs.flex}/bin:${pkgs.m4}/bin:${pkgs.gettext}/bin:${pkgs.pkg-config}/bin:${pkgs.gnumake}/bin:/usr/bin:/bin:/usr/sbin:/sbin:${llvmMingw}/bin:$PATH"

    export CC="$WRAP/clang"
    export CXX="$WRAP/clang++"
    export aarch64_CC="$WRAP/mingw-clang"
    export aarch64_CXX="$WRAP/mingw-clang++"
    export arm64ec_CC="$WRAP/mingw-clang"
    export arm64ec_CXX="$WRAP/mingw-clang++"
    export x86_64_CC="$WRAP/mingw-clang"
    export x86_64_CXX="$WRAP/mingw-clang++"
    export i386_CC="$WRAP/mingw-clang"
    export i386_CXX="$WRAP/mingw-clang++"

    export PKG_CONFIG_PATH="${pkgs.lib.makeSearchPathOutput "dev" "lib/pkgconfig" wineDeps}:${pkgs.lib.makeSearchPath "lib/pkgconfig" wineDeps}:${pkgs.lib.makeSearchPath "share/pkgconfig" wineDeps}"
    INC_FLAGS="${pkgs.lib.concatMapStringsSep " " (d: "-I${pkgs.lib.getDev d}/include") wineDeps} -I${pkgs.lib.getDev pkgs.freetype}/include/freetype2 -I${pkgs.lib.getDev pkgs.glib}/include/glib-2.0 -I${pkgs.lib.getLib pkgs.glib}/lib/glib-2.0/include -I${pkgs.lib.getDev gstPkgs.gstreamer}/include/gstreamer-1.0 -I${pkgs.lib.getDev gstPkgs.gst-plugins-base}/include/gstreamer-1.0"
    LIB_FLAGS="${pkgs.lib.concatMapStringsSep " " (d: "-L${pkgs.lib.getLib d}/lib") wineDeps}"

    export CFLAGS="${macosLib.commonCflags} $INC_FLAGS"
    export CXXFLAGS="$CFLAGS"
    export CROSSCFLAGS="-O2 -mno-incremental-linker-compatible"
    export LDFLAGS="${macosLib.commonLdflags} $LIB_FLAGS"

    mkdir -p _build && cd _build
    ../configure \
      --prefix="$out" \
      --enable-archs=arm64ec,aarch64,i386 \
      --with-mingw=clang \
      --disable-tests \
      --disable-win16 \
      --disable-winedbg \
      --with-coreaudio \
      --with-vulkan \
      --with-freetype \
      --with-gnutls \
      --with-sdl \
      --with-ffmpeg \
      --with-gstreamer \
      --without-x \
      --without-wayland \
      --without-alsa \
      --without-pulse \
      --without-oss \
      --without-dbus \
      --without-udev \
      --without-cups \
      --without-sane \
      --without-gphoto \
      --without-v4l2 \
      --without-pcap \
      --without-pcsclite \
      --without-krb5 \
      --without-gssapi \
      --without-netapi \
      --without-capi \
      --without-usb \
      --without-opencl \
      --without-fontconfig \
      --without-gettextpo
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    make -j"$NIX_BUILD_CORES"
    amphora_ccache_report
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    make install

    # Copy SONAME_* dlopen'd libraries from pinned nixpkgs into $out/lib so
    # runtime.nix can relocate everything cleanly into a self-contained tree.
    UNIX_LIB="$out/lib/wine/aarch64-unix"
    mkdir -p "$out/lib"
    DEP_LIB_DIRS=(${pkgs.lib.concatMapStringsSep " " (d: "\"${pkgs.lib.getLib d}/lib\"") wineDeps})
    for soname in $(sed -n 's/^#define SONAME_[A-Z0-9_]* "\(.*\)"$/\1/p' include/config.h); do
      for d in "''${DEP_LIB_DIRS[@]}"; do
        if [ -e "$d/$soname" ]; then
          cp -fL "$d/$soname" "$out/lib/$soname"
          chmod 755 "$out/lib/$soname"
          ln -sfn "../../$soname" "$UNIX_LIB/$soname"
          break
        fi
      done
    done
    runHook postInstall
  '';
}
