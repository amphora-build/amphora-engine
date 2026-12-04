#!/usr/bin/env bash
# Build Valve Fossilize (VkLayer_fossilize + fossilize-replay) for Android aarch64
# Bionic inside the BuildStream sandbox (element tools/fossilize.bst).
#
#   fossilize.sh build     configure and build libVkLayer_fossilize.so and fossilize-replay
#   fossilize.sh install   install into $INSTALL_ROOT$FOSSILIZE_PREFIX and verify ELF invariants
set -euo pipefail

: "${ANDROID_NDK_HOME:?BuildStream must provide ANDROID_NDK_HOME}"
: "${FOSSILIZE_PREFIX:?BuildStream must provide FOSSILIZE_PREFIX}"
: "${FOSSILIZE_COMMIT:?BuildStream must provide FOSSILIZE_COMMIT}"
TARGET="${TARGET_TRIPLE:?BuildStream must provide TARGET_TRIPLE}"

SRC="$PWD"
OUT="$SRC/_amphora"
JOBS="${JOBS:-$(nproc)}"
API="${TARGET##*android}"
NDK_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin"
export PATH="/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
unset CC CXX AR RANLIB NM STRIP CFLAGS CXXFLAGS CPPFLAGS LDFLAGS

build() {
  cmake -S "$SRC" -B "$OUT/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
    -DANDROID_ABI=arm64-v8a \
    -DANDROID_PLATFORM="android-$API" \
    -DANDROID_STL=c++_static \
    -DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON \
    -DCMAKE_C_FLAGS_INIT="-ffunction-sections -fdata-sections" \
    -DCMAKE_CXX_FLAGS_INIT="-ffunction-sections -fdata-sections" \
    -DCMAKE_SHARED_LINKER_FLAGS_INIT="-Wl,-z,max-page-size=16384 -Wl,--gc-sections" \
    -DCMAKE_EXE_LINKER_FLAGS_INIT="-Wl,-z,max-page-size=16384 -Wl,--gc-sections" \
    -DFOSSILIZE_VULKAN_LAYER=ON \
    -DFOSSILIZE_CLI=ON \
    -DFOSSILIZE_CLI_REPLAY_ONLY=ON \
    -DFOSSILIZE_REPLAYER_SPIRV_VAL=OFF \
    -DFOSSILIZE_TESTS=OFF \
    -DCMAKE_INSTALL_PREFIX="$FOSSILIZE_PREFIX"
  cmake --build "$OUT/build" -j"$JOBS" --target VkLayer_fossilize fossilize-replay
}

install_tree() {
  : "${INSTALL_ROOT:?}"
  local root="$INSTALL_ROOT$FOSSILIZE_PREFIX" layer replayer patches f
  mkdir -p "$root/lib" "$root/bin"

  layer="$OUT/build/layer/libVkLayer_fossilize.so"
  replayer="$OUT/build/cli/fossilize-replay"
  test -f "$layer" || { echo "missing built layer: $layer" >&2; exit 1; }
  test -f "$replayer" || { echo "missing built replayer: $replayer" >&2; exit 1; }

  cp "$layer" "$root/lib/libVkLayer_fossilize.so"
  cp "$replayer" "$root/bin/fossilize-replay"

  patches="$(find "$SRC/.bst/patches" -type f -name '*.patch' | LC_ALL=C sort | xargs cat | sha256sum | cut -c1-8)"
  printf 'FOSSILIZE_COMMIT=%s\nFOSSILIZE_PATCHES=%s\n' "$FOSSILIZE_COMMIT" "$patches" > "$root/amphora-fossilize.env"

  # Layer must export Android Vulkan layer entry points for wineandroid.drv chaining.
  local dyn_syms dyn_sec loads
  dyn_syms="$("$NDK_BIN/llvm-readelf" --dyn-syms -W "$root/lib/libVkLayer_fossilize.so")"
  if ! grep -qE '[[:space:]]vkGetInstanceProcAddr($|@)' <<< "$dyn_syms"; then
    echo "libVkLayer_fossilize.so missing vkGetInstanceProcAddr export" >&2
    exit 1
  fi
  if ! grep -qE '[[:space:]]vkGetDeviceProcAddr($|@)' <<< "$dyn_syms"; then
    echo "libVkLayer_fossilize.so missing vkGetDeviceProcAddr export" >&2
    exit 1
  fi

  # Bionic + liblog only: static C++ STL, zero libandroid.so (H6), 16 KB LOAD alignment, no RUNPATH.
  for f in "$root/lib/libVkLayer_fossilize.so" "$root/bin/fossilize-replay"; do
    dyn_sec="$("$NDK_BIN/llvm-readelf" -dW "$f")"
    if grep NEEDED <<< "$dyn_sec" | grep -qv \
        -e '\[libc\.so\]' -e '\[libdl\.so\]' -e '\[libm\.so\]' -e '\[liblog\.so\]'; then
      echo "${f#"$root"/}: unexpected NEEDED entries:" >&2
      grep NEEDED <<< "$dyn_sec" >&2
      exit 1
    fi
    if grep -q -e RUNPATH -e RPATH <<< "$dyn_sec"; then
      echo "${f#"$root"/} has a RUNPATH" >&2
      exit 1
    fi
    loads="$("$NDK_BIN/llvm-readelf" -lW "$f" | awk '$1 == "LOAD" { print $NF }')"
    if grep -qv '^0x4000$' <<< "$loads"; then
      echo "${f#"$root"/}: LOAD segments are not 16 KB aligned" >&2
      exit 1
    fi
  done
}

case "${1:-}" in
  build) build ;;
  install) install_tree ;;
  *) echo "usage: fossilize.sh {build|install}" >&2; exit 2 ;;
esac
