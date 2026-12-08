#!/usr/bin/env bash
# Build wrapper-bionic, Amphora's standalone Bionic Android Vulkan HAL wrapper
# for non-Turnip GPUs (element mesa/wrapper.bst).
#
#   wrapper.sh build     configure and build libvulkan_wrapper.so
#   wrapper.sh install   install into $INSTALL_ROOT$WRAPPER_PREFIX and check ELF hygiene
set -euo pipefail

: "${ANDROID_NDK_HOME:?BuildStream must provide ANDROID_NDK_HOME}"
: "${WRAPPER_PREFIX:?BuildStream must provide WRAPPER_PREFIX}"
: "${WRAPPER_COMMIT:?BuildStream must provide WRAPPER_COMMIT}"
TARGET="${TARGET_TRIPLE:?BuildStream must provide TARGET_TRIPLE}"

SRC="$PWD"
OUT="$SRC/_amphora"
JOBS="${JOBS:-$(nproc)}"
API="${TARGET##*android}"
NDK_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin"
export PATH="/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
unset CC CXX AR RANLIB NM STRIP CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
export PKG_CONFIG_LIBDIR="$OUT/no-pkgconfig"
unset PKG_CONFIG_PATH

build() {
  mkdir -p "$OUT" "$PKG_CONFIG_LIBDIR"
  cat > "$OUT/cross.txt" <<CROSS
[binaries]
c = '$NDK_BIN/$TARGET-clang'
cpp = '$NDK_BIN/$TARGET-clang++'
ar = '$NDK_BIN/llvm-ar'
strip = '$NDK_BIN/llvm-strip'
pkg-config = 'pkg-config'

[built-in options]
cpp_link_args = ['-static-libstdc++', '-Wl,--as-needed', '-Wl,-z,max-page-size=16384']
c_link_args = ['-Wl,--as-needed', '-Wl,-z,max-page-size=16384']

[properties]
needs_exe_wrapper = true

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'aarch64'
endian = 'little'
CROSS
  cat > "$OUT/native.txt" <<NATIVE
[binaries]
c = '/usr/bin/gcc'
cpp = '/usr/bin/g++'
ar = '/usr/bin/ar'
strip = '/usr/bin/strip'
NATIVE

  meson setup "$OUT/build" "$SRC" \
    --cross-file "$OUT/cross.txt" --native-file "$OUT/native.txt" \
    --prefix="$WRAPPER_PREFIX" --libdir=lib \
    --buildtype=release --wrap-mode=nodownload -Db_ndebug=true \
    -Dplatforms=android \
    -Dplatform-sdk-version="$API" \
    -Dandroid-stub=true \
    -Dandroid-strict=false \
    -Dandroid-libbacktrace=disabled \
    -Dvulkan-drivers=wrapper \
    -Dgallium-drivers= \
    -Dvulkan-layers= \
    -Dtools= \
    -Dopengl=false -Degl=disabled -Dgles1=disabled -Dgles2=disabled -Dglx=disabled -Dgbm=disabled \
    -Dllvm=disabled -Dshared-llvm=disabled \
    -Dxmlconfig=disabled -Dzstd=disabled -Dvalgrind=disabled -Dlibunwind=disabled \
    -Dlmsensors=disabled -Dperfetto=false -Dvideo-codecs= -Dbuild-tests=false
  ninja -C "$OUT/build" -j"$JOBS" src/vulkan/wrapper/libvulkan_wrapper.so
}

install_tree() {
  : "${INSTALL_ROOT:?}"
  local root="$INSTALL_ROOT$WRAPPER_PREFIX" so
  mkdir -p "$root/lib"
  so="$root/lib/libvulkan_wrapper.so"
  cp "$OUT/build/src/vulkan/wrapper/libvulkan_wrapper.so" "$so"
  if command -v patchelf >/dev/null 2>&1; then
    patchelf --remove-rpath "$so"
  fi
  printf 'WRAPPER_COMMIT=%s\n' "$WRAPPER_COMMIT" > "$root/amphora-wrapper.env"

  READELF="$NDK_BIN/llvm-readelf" bash "$SRC/packaging/check-so.sh" "$so"
}

case "${1:-}" in
  build) build ;;
  install) install_tree ;;
  *) echo "usage: $0 build|install" >&2; exit 2 ;;
esac
