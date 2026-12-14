#!/usr/bin/env bash
# Build Mesa WGL (desktop OpenGL over Vulkan via Zink) as Windows PE DLLs
# inside the BuildStream sandbox (element mesa/wgl.bst).
#
# Built for the same two PE architectures as DXVK and vkd3d-proton:
#   i386       lib/wine/mesa-wgl/i386-windows      32-bit x86 (WoW64)
#   arm64ec    lib/wine/mesa-wgl/aarch64-windows   x86_64 programs (ARM64EC)
#
# Each tree holds opengl32.dll and libgallium_wgl.dll. At runtime Zink loads
# vulkan-1.dll dynamically, so every OpenGL and WineD3D window flows through
# winevulkan -> wineandroid.drv's AHB swapchain -> Turnip with zero Android
# system EGL/GLES dependency.
#
#   mesa-wgl.sh build     configure and build both trees
#   mesa-wgl.sh install   install into $INSTALL_ROOT$WGL_PREFIX and check
set -euo pipefail

: "${LLVM_MINGW_ROOT:?BuildStream must provide LLVM_MINGW_ROOT}"
: "${WGL_PREFIX:?BuildStream must provide WGL_PREFIX}"
: "${MESA_VERSION:?BuildStream must provide MESA_VERSION}"

SRC="$PWD"
OUT="${WGL_OUT:-$SRC/_amphora}"
JOBS="${JOBS:-$(nproc)}"
# shellcheck disable=SC2206 # intentional word splitting of arch list
ARCHS=(${WGL_ARCHS:-i386 arm64ec})
export PATH="$LLVM_MINGW_ROOT/bin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# project.conf exports the NDK compilers for every element; meson takes PE
# compilers from the cross file and host tools from the native file.
unset CC CXX AR RANLIB NM STRIP CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
# No .pc file of the build machine may satisfy a Windows dependency.
export PKG_CONFIG_LIBDIR="$OUT/no-pkgconfig"
unset PKG_CONFIG_PATH

i386_flags="-mstackrealign -march=nocona -mtune=core-avx2 -mfpmath=sse"
arm64ec_flags="-march=armv8.2-a -mtune=cortex-x3"

# meson list syntax for a string of flags.
quote() {
  local out="" f
  for f in "$@"; do out="$out${out:+, }'$f'"; done
  printf '%s' "$out"
}

# cross_file ARCH TRIPLE CPU_FAMILY CPU FLAGS LINK_FLAGS
cross_file() {
  local arch="$1" triple="$2" family="$3" cpu="$4" flags link
  # shellcheck disable=SC2086
  flags="$(quote $5)"
  # shellcheck disable=SC2086
  link="$(quote $6)"
  cat > "$OUT/cross-$arch.txt" <<CROSS
[binaries]
c = '$LLVM_MINGW_ROOT/bin/$triple-clang'
cpp = '$LLVM_MINGW_ROOT/bin/$triple-clang++'
ar = '$LLVM_MINGW_ROOT/bin/llvm-ar'
strip = '$LLVM_MINGW_ROOT/bin/llvm-strip'
windres = '$LLVM_MINGW_ROOT/bin/$triple-windres'
pkg-config = 'pkg-config'

[built-in options]
c_args = [$flags]
cpp_args = [$flags]
# Zink has C++ files: link libc++/libunwind/winpthread statically so the DLLs
# import only Windows system DLLs that Wine provides.
c_link_args = [$link]
cpp_link_args = [$link]

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'windows'
cpu_family = '$family'
cpu = '$cpu'
endian = 'little'
CROSS
}

MESON_FLAGS=(
  --buildtype=release
  --wrap-mode=nodownload
  -Db_ndebug=true
  -Dplatforms=windows
  -Dgallium-drivers=zink
  -Dvulkan-drivers=
  -Dllvm=disabled
  -Dshared-llvm=disabled
  -Dopengl=true
  -Degl=disabled
  -Dgles1=disabled
  -Dgles2=disabled
  -Dglx=disabled
  -Dgbm=disabled
  -Dglvnd=disabled
  -Dxmlconfig=disabled
  -Dexpat=disabled
  -Dzlib=disabled
  -Dzstd=disabled
  -Dshader-cache=disabled
  -Dvideo-codecs=
  -Dgallium-va=disabled
  -Dgallium-mediafoundation=disabled
  -Dmicrosoft-clc=disabled
  -Dspirv-tools=disabled
  -Dvalgrind=disabled
  -Dlibunwind=disabled
  -Dlmsensors=disabled
  -Dbuild-tests=false
  -Dmin-windows-version=8
)

build() {
  local have
  have="$(tr -d '\n' < "$SRC/VERSION")"
  [ "$have" = "$MESA_VERSION" ] || { echo "the source is Mesa $have, the element says $MESA_VERSION" >&2; exit 1; }

  mkdir -p "$OUT" "$PKG_CONFIG_LIBDIR"
  cat > "$OUT/native.txt" <<NATIVE
[binaries]
c = '/usr/bin/gcc'
cpp = '/usr/bin/g++'
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
NATIVE

  cross_file i386 i686-w64-mingw32 x86 i686 "$i386_flags" "-static -static-libgcc -static-libstdc++ -Wl,--gc-sections"
  # Omit -Wl,--gc-sections on arm64ec (same LLVM 22.1.8 LLD .pdata COMDAT GC bug as d3d.sh).
  cross_file arm64ec arm64ec-w64-mingw32 aarch64 aarch64 "$arm64ec_flags" "-static -static-libgcc -static-libstdc++"

  local arch
  for arch in "${ARCHS[@]}"; do
    if [ ! -f "$OUT/$arch/build.ninja" ]; then
      meson setup "$OUT/$arch" "$SRC" \
        --cross-file="$OUT/cross-$arch.txt" \
        --native-file="$OUT/native.txt" \
        "${MESON_FLAGS[@]}" || {
        tail -120 "$OUT/$arch/meson-logs/meson-log.txt" >&2 || true
        exit 1
      }
    fi
    ninja -C "$OUT/$arch" -j"$JOBS"
  done
}

# Imports Wine provides as builtins. vulkan-1 is loaded dynamically by Zink at
# runtime, so it must not appear here; neither may libc++/libunwind/winpthread.
import_allowed() {
  local lower
  lower="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    kernel32.dll | user32.dll | gdi32.dll | advapi32.dll | ntdll.dll | ws2_32.dll | ucrtbase.dll) return 0 ;;
    api-ms-win-*.dll) return 0 ;;
    libgallium_wgl.dll) [ "$2" = opengl32.dll ] ;;
    *) return 1 ;;
  esac
}

check_dll() {
  local path="$1" want_format="$2" name format imports imp bad=0
  name="$(basename "$path")"
  format="$(llvm-objdump -h "$path" | sed -n 's/.*file format //p')"
  [ "$format" = "$want_format" ] || { echo "$path is $format, expected $want_format" >&2; exit 1; }
  imports="$(llvm-readobj --coff-imports "$path" | awk '$1 == "Name:" && !seen[$2]++ { print $2 }')"
  echo "imports of $path:"
  printf '%s\n' "$imports" | sed 's/^/  /'
  while IFS= read -r imp; do
    [ -n "$imp" ] || continue
    import_allowed "$imp" "$name" || {
      echo "$path imports $imp, which is not on the allow-list" >&2
      bad=1
    }
  done <<< "$imports"
  [ "$bad" = 0 ] || exit 1
}

check_opengl32_exports() {
  local path="$1" arch="$2" exports sym
  exports="$(llvm-readobj --coff-exports "$path" | awk '$1 == "Name:" { print $2 }')"
  for sym in wglCreateContext wglGetProcAddress wglSwapBuffers glBegin; do
    printf '%s\n' "$exports" | grep -qx "$sym" || {
      echo "$path does not export $sym" >&2
      exit 1
    }
  done
  if [ "$arch" = i386 ] && printf '%s\n' "$exports" | grep -q '@'; then
    echo "$path exports stdcall-decorated names:" >&2
    printf '%s\n' "$exports" | grep '@' | head >&2
    exit 1
  fi
}

install_tree() {
  : "${INSTALL_ROOT:?}"
  local root="$INSTALL_ROOT$WGL_PREFIX" dir="lib/wine/mesa-wgl"
  local arch pe want_format dest name found script_hash

  for arch in "${ARCHS[@]}"; do
    if [ "$arch" = arm64ec ]; then
      pe=aarch64-windows
      want_format=coff-arm64ec
    else
      pe=i386-windows
      want_format=coff-i386
    fi
    dest="$root/$dir/$pe"
    mkdir -p "$dest"
    for name in opengl32.dll libgallium_wgl.dll; do
      found="$(find "$OUT/$arch" -name "$name" -type f -print -quit)"
      test -n "$found" || { echo "missing $name under $OUT/$arch" >&2; exit 1; }
      llvm-strip --strip-unneeded -o "$dest/$name" "$found"
      chmod 0644 "$dest/$name"
      check_dll "$dest/$name" "$want_format"
    done
    check_opengl32_exports "$dest/opengl32.dll" "$arch"
    grep -aq 'zink' "$dest/libgallium_wgl.dll" || {
      echo "$dir/$pe/libgallium_wgl.dll has no zink driver" >&2
      exit 1
    }
  done

  script_hash="$( ( cat "$0"; find "$SRC/.bst/patches" -type f -name '*.patch' | LC_ALL=C sort | xargs cat ) | sha256sum | cut -c1-8 )"
  printf 'MESA_WGL_VERSION=%s\nMESA_WGL_SCRIPT=%s\n' "$MESA_VERSION" "$script_hash" > "$root/amphora-mesa-wgl.env"
}

case "${1:-}" in
  build) build ;;
  install) install_tree ;;
  *) echo "usage: $0 build|install" >&2; exit 2 ;;
esac
