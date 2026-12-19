#!/usr/bin/env bash
# Package the device runtime archive the Amphora SDK installs
# (element runtime.bst).
#
# Input: the Wine install tree (wine/wine.bst, staged at $WINE_ROOT), FEX's
# Wine modules (fex/fex.bst, at $FEX_ROOT), DXVK (dxvk/dxvk.bst, at
# $DXVK_ROOT), vkd3d-proton (vkd3d-proton/vkd3d-proton.bst, at $VKD3D_ROOT),
# Turnip (mesa/turnip.bst, at $TURNIP_ROOT) and the target FreeType
# (libs/freetype.bst, staged at $TARGET_SYSROOT).
# Output in $OUTPUT_DIR:
#   <name>.tar.xz          ustar, sorted, fixed mtime/owner; <name> is
#                          amphora-wine-<version>-<commit12>-fex-<fex commit7>-gfx-<graphics8>,
#                          where <graphics8> identifies the DXVK, vkd3d-proton
#                          and Mesa versions together
#   <name>.tar.xz.sha256
#   runtime.env                                 name/sha256/size for CI and manifests
#
# Archive layout (paths relative to the runtime root on the device):
#   amphora-runtime.json          what this is, for the SDK installer
#   bin/wineserver
#   lib/libfreetype.so            on LD_LIBRARY_PATH
#   lib/libgnutls.so              on LD_LIBRARY_PATH (plus libnettle.so.8,
#                                 libhogweed.so.6, libgmp.so)
#   lib/libvulkan_freedreno.so    Turnip, the Vulkan driver (an Android HAL
#                                 module, opened by Wine's display driver)
#   lib/wine/aarch64-unix/        wine (loader), ntdll.so, ... (no preloader),
#                                 libarm64ecfex.so, libwow64fex.so
#   lib/wine/aarch64-windows/     ARM64X PE files, libarm64ecfex.dll (x86_64),
#                                 libwow64fex.dll (32-bit x86)
#   lib/wine/i386-windows/        32-bit PE files (WoW64)
#   lib/wine/dxvk/                DXVK, laid out as in Proton: aarch64-windows
#                                 (ARM64EC) and i386-windows; the SDK links
#                                 them into prefixes
#   lib/wine/vkd3d-proton/        vkd3d-proton, likewise
#   share/fonts/                  core Western TTF aliases (Liberation) and
#                                 static TrueType Noto Sans CJK Regular TTC
#   share/wine/                   nls, fonts, wine.inf
#   share/fex-emu/Config.json     FEX defaults (FEX_APP_CONFIG_LOCATION)
# Executables need no exec bit on the device: the SDK and Wine start them
# through /system/bin/linker64.
set -euo pipefail

: "${WINE_ROOT:?}" "${FEX_ROOT:?}" "${DXVK_ROOT:?}" "${VKD3D_ROOT:?}" "${TURNIP_ROOT:?}" "${WRAPPER_ROOT:?}" "${MESA_WGL_ROOT:?}" "${FOSSILIZE_ROOT:?}" "${FONTS_ROOT:?}" "${TARGET_SYSROOT:?}" "${OUTPUT_DIR:?}" "${ANDROID_NDK_HOME:?}" "${LLVM_MINGW_ROOT:?}"
: "${WINE_COMMIT:?}" "${WINE_UPSTREAM_TAG:?}" "${TARGET_TRIPLE:?}" "${GSTREAMER_VERSION:?}" "${FFMPEG_VERSION:?}"
# Everything in the archive is built for this API level, so it is the floor.
min_sdk="${TARGET_TRIPLE##*android}"

NDK_BIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin"
SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-0}"
STAGE=/tmp/amphora-runtime

rm -rf "$STAGE"
mkdir -p "$STAGE/bin" "$STAGE/lib/gstreamer-1.0" "$STAGE/share"
cp -a "$WINE_ROOT/bin/wineserver" "$STAGE/bin/"
cp -a "$WINE_ROOT/lib/wine" "$STAGE/lib/"
cp -a "$WINE_ROOT/share/wine" "$STAGE/share/"
cp -a "$FONTS_ROOT/share/fonts" "$STAGE/share/"
chmod -R u+w "$STAGE"
syslibs=(
  libfreetype.so
  libgmp.so libnettle.so.8 libhogweed.so.6 libgnutls.so
  libintl.so libglib-2.0.so libgmodule-2.0.so libgobject-2.0.so libgio-2.0.so
  libavutil.so libswresample.so libavcodec.so libavformat.so libavfilter.so
  libgstreamer-1.0.so libgstbase-1.0.so libgstapp-1.0.so libgstaudio-1.0.so
  libgstvideo-1.0.so libgsttag-1.0.so libgstpbutils-1.0.so libgstgl-1.0.so
  libgstriff-1.0.so libgstrtp-1.0.so libgstrtsp-1.0.so libgstsdp-1.0.so
  libgstcodecparsers-1.0.so libgstmpegts-1.0.so
)
for lib in "${syslibs[@]}"; do
  cp -L "$TARGET_SYSROOT/usr/lib/$lib" "$STAGE/lib/$lib"
done
gst_plugins=()
for p in "$TARGET_SYSROOT/usr/lib/gstreamer-1.0"/*.so; do
  [ -e "$p" ] || continue
  base="$(basename "$p")"
  case "$base" in
    libgstcoretracers.so|libgstnavigationtest.so|libgstopengl.so) continue ;;
  esac
  cp -L "$p" "$STAGE/lib/gstreamer-1.0/$base"
  gst_plugins+=("gstreamer-1.0/$base")
done
test "${#gst_plugins[@]}" -ge 20 || { echo "too few GStreamer plugins staged (${#gst_plugins[@]})" >&2; exit 1; }
for f in lib/wine/aarch64-windows/libarm64ecfex.dll lib/wine/aarch64-windows/libwow64fex.dll \
         lib/wine/aarch64-unix/libarm64ecfex.so lib/wine/aarch64-unix/libwow64fex.so; do
  cp "$FEX_ROOT/$f" "$STAGE/$f"
done
cp -a "$DXVK_ROOT/lib/wine/dxvk" "$VKD3D_ROOT/lib/wine/vkd3d-proton" "$MESA_WGL_ROOT/lib/wine/mesa-wgl" "$STAGE/lib/wine/"
cp "$TURNIP_ROOT/lib/libvulkan_freedreno.so" "$STAGE/lib/libvulkan_freedreno.so"
cp "$WRAPPER_ROOT/lib/libvulkan_wrapper.so" "$STAGE/lib/libvulkan_wrapper.so"
cp "$FOSSILIZE_ROOT/lib/libVkLayer_fossilize.so" "$STAGE/lib/libVkLayer_fossilize.so"
cp "$FOSSILIZE_ROOT/bin/fossilize-replay" "$STAGE/bin/fossilize-replay"
chmod -R u+w "$STAGE"
# Proton's FEX_Config.json at the tag the Wine follows: FEX's global defaults.
# The SDK points FEX_APP_CONFIG_LOCATION here; per-game values go in FEX_APP_CONFIG.
# AppOverrides disables X87ReducedPrecision only for installers (Inno Setup's *.tmp
# child processes and setup/unins/install executables) so games keep full speed.
mkdir -p "$STAGE/share/fex-emu"
cat > "$STAGE/share/fex-emu/Config.json" <<'JSON'
{
    "Config": {
        "ProfileStats": "0",
        "X87ReducedPrecision": "1",
        "TSOEnabled": "1",
        "VectorTSOEnabled": "0",
        "MemcpySetTSOEnabled": "0",
        "HalfBarrierTSOEnabled": "1",
        "MaxInst": "500",
        "Multiblock": "1"
    },
    "AppOverrides": {
        "*.tmp": { "X87ReducedPrecision": "0" },
        "*.TMP": { "X87ReducedPrecision": "0" },
        "setup*.exe": { "X87ReducedPrecision": "0" },
        "Setup*.exe": { "X87ReducedPrecision": "0" },
        "SETUP*.EXE": { "X87ReducedPrecision": "0" },
        "unins*.exe": { "X87ReducedPrecision": "0" },
        "Unins*.exe": { "X87ReducedPrecision": "0" },
        "UNINS*.EXE": { "X87ReducedPrecision": "0" },
        "*install*.exe": { "X87ReducedPrecision": "0" },
        "*Install*.exe": { "X87ReducedPrecision": "0" },
        "*INSTALL*.EXE": { "X87ReducedPrecision": "0" }
    }
}
JSON

# Development-only files: import libraries for winegcc and Wine's own symlinks.
find "$STAGE/lib/wine" -name '*.a' -delete
find "$STAGE" -type l -delete

# Strip everything; the unstripped tree stays in the wine/wine.bst artifact.
find "$STAGE" -type f -print0 | while IFS= read -r -d '' f; do
  case "$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')" in
    7f454c46) "$NDK_BIN/llvm-strip" --strip-unneeded "$f" ;;      # ELF
    4d5a*)  # MZ: PE images only; .fon files are NE and must stay untouched
      pe_off="$(od -An -tu4 -j60 -N4 "$f" | tr -d ' ')"
      if [ "$(od -An -tx1 -j"$pe_off" -N4 "$f" 2>/dev/null | tr -d ' \n')" = 50450000 ]; then
        # PE exports live in .edata, not the COFF symbol table; --strip-unneeded leaves
        # ~157 MiB of unused COFF symtabs behind, whereas --strip-all keeps all PE sections intact.
        "$LLVM_MINGW_ROOT/bin/llvm-strip" --strip-all "$f"
      fi ;;
  esac
done

# Files that lost their content: a local build once staged 481 i386 DLLs as
# runs of zeros of the right size, and the strip loop above skips whatever is
# neither ELF nor MZ. Nothing we ship is all zeros, and everything Wine, FEX,
# DXVK and vkd3d-proton install into the PE directories starts with MZ,
# data-only modules such as .tlb included (fonts, NLS and other data go under
# share/). A file that is meant to be there without being PE needs an
# exception in the case below.
bad=/tmp/amphora-runtime.bad
find "$STAGE" -type f -print0 | while IFS= read -r -d '' f; do
  rel="${f#"$STAGE"/}"
  size="$(stat -c%s "$f")"
  if [ "$size" -gt 0 ] && cmp -s -n "$size" "$f" /dev/zero; then
    echo "$rel: all zero bytes"
    continue
  fi
  case "$rel" in
    lib/wine/*-windows/*)   # the * also match the / of lib/wine/dxvk/i386-windows
      if [ "$(head -c 2 "$f" | od -An -tx1 | tr -d ' \n')" != 4d5a ]; then
        echo "$rel: no MZ header (not a PE file)"
      fi ;;
  esac
done > "$bad"
if [ -s "$bad" ]; then
  echo "corrupt files in the runtime: $(wc -l < "$bad"), the first 20:" >&2
  head -n 20 "$bad" >&2
  exit 1
fi
rm -f "$bad"

# Post-strip PE metadata guard: ARM64X core DLLs must retain non-empty .pdata
# (ExceptionTableSize > 0) and LoadConfigTable; pure ARM64EC DLLs carry CHPE
# metadata via LoadConfigTableSize > 0. Catch any llvm-strip regression early.
for pe_rel in \
  lib/wine/aarch64-windows/ntdll.dll \
  lib/wine/aarch64-windows/kernelbase.dll
do
  pe_path="$STAGE/$pe_rel"
  test -f "$pe_path" || { echo "$pe_rel: missing expected core ARM64X DLL" >&2; exit 1; }
  hdrs="$("$LLVM_MINGW_ROOT/bin/llvm-readobj" --file-headers "$pe_path")"
  exc_size="$(printf '%s\n' "$hdrs" | awk '$1 == "ExceptionTableSize:" { print $2; exit }')"
  cfg_size="$(printf '%s\n' "$hdrs" | awk '$1 == "LoadConfigTableSize:" { print $2; exit }')"
  if [ -z "$exc_size" ] || [ "$exc_size" = "0x0" ] || [ -z "$cfg_size" ] || [ "$cfg_size" = "0x0" ]; then
    echo "$pe_rel: missing unwind/load-config metadata after llvm-strip (exc=$exc_size cfg=$cfg_size)" >&2
    exit 1
  fi
done
for pe_rel in \
  lib/wine/aarch64-windows/libarm64ecfex.dll \
  lib/wine/dxvk/aarch64-windows/d3d8.dll \
  lib/wine/dxvk/aarch64-windows/d3d9.dll \
  lib/wine/dxvk/aarch64-windows/d3d10core.dll \
  lib/wine/dxvk/aarch64-windows/d3d11.dll \
  lib/wine/dxvk/aarch64-windows/dxgi.dll \
  lib/wine/vkd3d-proton/aarch64-windows/d3d12.dll \
  lib/wine/vkd3d-proton/aarch64-windows/d3d12core.dll \
  lib/wine/mesa-wgl/aarch64-windows/libgallium_wgl.dll \
  lib/wine/mesa-wgl/aarch64-windows/opengl32.dll
do
  pe_path="$STAGE/$pe_rel"
  test -f "$pe_path" || { echo "$pe_rel: missing expected core ARM64EC DLL" >&2; exit 1; }
  cfg_size="$("$LLVM_MINGW_ROOT/bin/llvm-readobj" --file-headers "$pe_path" \
    | awk '$1 == "LoadConfigTableSize:" { print $2; exit }')"
  rfe_size="$("$LLVM_MINGW_ROOT/bin/llvm-readobj" --coff-load-config "$pe_path" \
    | awk '$1 == "ExtraRFETableSize:" { print $2; exit }')"
  if [ -z "$cfg_size" ] || [ "$cfg_size" = "0x0" ] || [ -z "$rfe_size" ] || [ "$rfe_size" = "0x0" ]; then
    echo "$pe_rel: missing CHPE/ExtraRFETable metadata after llvm-strip (cfg=$cfg_size rfe=$rfe_size)" >&2
    exit 1
  fi
done
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Verify 100% ExtraRFETable coverage of every ARM64EC stp(x29, x30) prologue across
# all graphics DLLs (catches LLD --gc-sections / strip regressions that drop COMDAT .pdata).
python3 "${CHECK_UNWIND_PY:-$SCRIPT_DIR/check-arm64ec-unwind.py}" \
  "$STAGE/lib/wine/dxvk/aarch64-windows/d3d8.dll" \
  "$STAGE/lib/wine/dxvk/aarch64-windows/d3d9.dll" \
  "$STAGE/lib/wine/dxvk/aarch64-windows/d3d10core.dll" \
  "$STAGE/lib/wine/dxvk/aarch64-windows/d3d11.dll" \
  "$STAGE/lib/wine/dxvk/aarch64-windows/dxgi.dll" \
  "$STAGE/lib/wine/vkd3d-proton/aarch64-windows/d3d12.dll" \
  "$STAGE/lib/wine/vkd3d-proton/aarch64-windows/d3d12core.dll" \
  "$STAGE/lib/wine/mesa-wgl/aarch64-windows/libgallium_wgl.dll" \
  "$STAGE/lib/wine/mesa-wgl/aarch64-windows/opengl32.dll"

# 16 KB page devices: every ELF we ship needs 16 KB LOAD alignment (wine.sh
# checks Wine's own; this covers the libraries next to it).
find "$STAGE" -type f -print0 | while IFS= read -r -d '' f; do
  "$NDK_BIN/llvm-readelf" -h "$f" >/dev/null 2>&1 || continue
  if "$NDK_BIN/llvm-readelf" -lW "$f" | awk '$1 == "LOAD" { print $NF }' | grep -qv '^0x4000$'; then
    echo "${f#"$STAGE"/}: LOAD segments are not 16 KB aligned" >&2
    exit 1
  fi
done

# H6: prevent LD_LIBRARY_PATH libraries from shadowing Android platform libs,
# verify every ELF's DT_NEEDED resolves cleanly, and verify Wine's SONAME_*
# macros match what the runtime or NDK provides.
ndk_sysroot_libs="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/$min_sdk"
android_sys_list="${ANDROID_SYSTEM_LIBS_TXT:-$SCRIPT_DIR/android-system-libs.txt}"
test -d "$ndk_sysroot_libs" || { echo "missing NDK sysroot libs dir: $ndk_sysroot_libs" >&2; exit 1; }
test -f "$android_sys_list" || { echo "missing Android system libs snapshot: $android_sys_list" >&2; exit 1; }

declare -A ndk_libs=()
for f in "$ndk_sysroot_libs"/lib*.so; do
  [ -e "$f" ] || continue
  ndk_libs["$(basename "$f")"]=1
done
if [ "${#ndk_libs[@]}" -lt 10 ]; then
  echo "NDK sysroot lib list unexpectedly small (${#ndk_libs[@]})" >&2
  exit 1
fi

declare -A android_sys_libs=()
while IFS= read -r line; do
  case "$line" in
    ''|'#'*) continue ;;
  esac
  android_sys_libs["$line"]=1
done < "$android_sys_list"
for sentinel in libz.so libssl.so libcrypto.so libexpat.so libxml2.so \
                libpng.so libjpeg.so libsqlite.so libEGL.so libGLESv2.so libvulkan.so; do
  if [ -z "${android_sys_libs[$sentinel]+x}" ]; then
    echo "$android_sys_list: missing sentinel entry '$sentinel'" >&2
    exit 1
  fi
done

declare -A shipped_libs=()
declare -A wine_unix_libs=()
for f in "$STAGE/lib"/*; do
  [ -f "$f" ] || continue
  "$NDK_BIN/llvm-readelf" -h "$f" >/dev/null 2>&1 || continue
  base="$(basename "$f")"
  soname="$("$NDK_BIN/llvm-readelf" -dW "$f" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')"
  if [ -n "${ndk_libs[$base]+x}" ] || [ -n "${android_sys_libs[$base]+x}" ]; then
    echo "H6: lib/$base collides with Android platform library" >&2
    exit 1
  fi
  if [ -n "$soname" ]; then
    if [ -n "${ndk_libs[$soname]+x}" ] || [ -n "${android_sys_libs[$soname]+x}" ]; then
      echo "H6: lib/$base SONAME '$soname' collides with Android platform library" >&2
      exit 1
    fi
    if [ "$soname" != "$base" ]; then
      echo "H6: lib/$base has mismatched SONAME '$soname'" >&2
      exit 1
    fi
  fi
  shipped_libs["$base"]=1
done
for f in "$STAGE/lib/wine/aarch64-unix"/*; do
  [ -f "$f" ] || continue
  wine_unix_libs["$(basename "$f")"]=1
done

while IFS= read -r -d '' f; do
  "$NDK_BIN/llvm-readelf" -h "$f" >/dev/null 2>&1 || continue
  rel="${f#"$STAGE"/}"
  dyn_sec="$("$NDK_BIN/llvm-readelf" -dW "$f")"
  while IFS= read -r needed; do
    [ -n "$needed" ] || continue
    # H6: never let runtime ELFs link libandroid.so or libandroid_runtime.so directly;
    # wineandroid.so dlopens libandroid.so only inside the JVM host process (JNI_OnLoad).
    if [ "$needed" = "libandroid.so" ] || [ "$needed" = "libandroid_runtime.so" ]; then
      echo "H6: $rel must not have DT_NEEDED '$needed'" >&2
      exit 1
    fi
    if [ -n "${shipped_libs[$needed]+x}" ] || [ -n "${ndk_libs[$needed]+x}" ] || [ -n "${wine_unix_libs[$needed]+x}" ]; then
      continue
    fi
    # Turnip and Wrapper are Android Vulkan HAL modules loaded directly from the runtime.
    if [ "$rel" = "lib/libvulkan_freedreno.so" ] && { [ "$needed" = "libcutils.so" ] || [ "$needed" = "libhardware.so" ]; }; then
      continue
    fi
    if [ "$rel" = "lib/libvulkan_wrapper.so" ] && [ "$needed" = "libhardware.so" ]; then
      continue
    fi
    echo "H6: $rel has unexpected DT_NEEDED '$needed'" >&2
    exit 1
  done < <(printf '%s\n' "$dyn_sec" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p')
  while IFS= read -r rp; do
    [ -n "$rp" ] || continue
    IFS=':' read -ra rp_entries <<< "$rp"
    for rpe in "${rp_entries[@]}"; do
      case "$rpe" in
        /*)
          echo "H6: $rel has forbidden absolute RPATH/RUNPATH '$rpe'" >&2
          exit 1
          ;;
      esac
    done
  done < <(printf '%s\n' "$dyn_sec" | sed -En 's/.*\((RPATH|RUNPATH)\).*\[([^]]*)\]/\2/p')
  if [ "$rel" != "lib/wine/aarch64-unix/wineandroid.so" ]; then
    if grep -aFq "libandroid.so" "$f" || grep -aFq "libandroid_runtime.so" "$f"; then
      echo "H6: $rel references forbidden libandroid.so / libandroid_runtime.so" >&2
      exit 1
    fi
  fi
done < <(find "$STAGE" -type f -print0)

# wineaaudio.so links libaaudio.so (Binder/libaudioclient). It must stay
# resident (DF_1_NODELETE) so FreeLibrary(mmdevapi.dll) never unloads
# libaudioclient.so mid-process (crashes Samsung PlayerBase on reload).
"$NDK_BIN/llvm-readelf" -dW "$STAGE/lib/wine/aarch64-unix/wineaaudio.so" \
  | grep -q 'NODELETE' || {
  echo "wineaaudio.so is missing DF_1_NODELETE (-Wl,-z,nodelete)" >&2
  exit 1
}

# Wine's configure-detected SONAME_* libraries must be provided by $STAGE/lib or NDK.
wine_sonames="$WINE_ROOT/amphora-wine-sonames.txt"
test -f "$wine_sonames" || { echo "H6: missing $wine_sonames (update scripts/wine.sh)" >&2; exit 1; }
while IFS='=' read -r macro soname; do
  [ -n "$macro" ] || continue
  case "$macro" in
    # Wine defines SONAME_LIBODBC unconditionally even when ODBC is absent.
    SONAME_LIBODBC) continue ;;
  esac
  if [ -z "${shipped_libs[$soname]+x}" ] && [ -z "${ndk_libs[$soname]+x}" ]; then
    echo "H6: Wine $macro='$soname' is neither shipped in lib/ nor in NDK API $min_sdk" >&2
    exit 1
  fi
done < "$wine_sonames"

# shellcheck source=/dev/null
. "$WINE_ROOT/amphora-wine.env"
version="${WINE_VERSION:?amphora-wine.env has no WINE_VERSION}"
commit12="$(printf '%s' "$WINE_COMMIT" | cut -c1-12)"
# shellcheck source=/dev/null
. "$FEX_ROOT/amphora-fex.env"
: "${FEX_VERSION:?amphora-fex.env has no FEX_VERSION}" "${FEX_COMMIT:?amphora-fex.env has no FEX_COMMIT}" "${FEX_PATCHES:?amphora-fex.env has no FEX_PATCHES}"
# shellcheck source=/dev/null
. "$DXVK_ROOT/amphora-dxvk.env"
: "${DXVK_VERSION:?amphora-dxvk.env has no DXVK_VERSION}" "${DXVK_COMMIT:?amphora-dxvk.env has no DXVK_COMMIT}" "${DXVK_PATCHES:?amphora-dxvk.env has no DXVK_PATCHES}"
# shellcheck source=/dev/null
. "$VKD3D_ROOT/amphora-vkd3d-proton.env"
: "${VKD3D_VERSION:?amphora-vkd3d-proton.env has no VKD3D_VERSION}" "${VKD3D_COMMIT:?amphora-vkd3d-proton.env has no VKD3D_COMMIT}" "${VKD3D_PATCHES:?amphora-vkd3d-proton.env has no VKD3D_PATCHES}"
# shellcheck source=/dev/null
. "$TURNIP_ROOT/amphora-turnip.env"
: "${MESA_VERSION:?amphora-turnip.env has no MESA_VERSION}" "${MESA_PATCHES:?amphora-turnip.env has no MESA_PATCHES}"
# shellcheck source=/dev/null
. "$WRAPPER_ROOT/amphora-wrapper.env"
: "${WRAPPER_COMMIT:?amphora-wrapper.env has no WRAPPER_COMMIT}"
# shellcheck source=/dev/null
. "$MESA_WGL_ROOT/amphora-mesa-wgl.env"
: "${MESA_WGL_VERSION:?amphora-mesa-wgl.env has no MESA_WGL_VERSION}" "${MESA_WGL_SCRIPT:?amphora-mesa-wgl.env has no MESA_WGL_SCRIPT}"
# shellcheck source=/dev/null
. "$FOSSILIZE_ROOT/amphora-fossilize.env"
: "${FOSSILIZE_COMMIT:?amphora-fossilize.env has no FOSSILIZE_COMMIT}" "${FOSSILIZE_PATCHES:?amphora-fossilize.env has no FOSSILIZE_PATCHES}"
# shellcheck source=/dev/null
. "$FONTS_ROOT/amphora-fonts.env"
: "${FONTS_VERSION:?amphora-fonts.env has no FONTS_VERSION}" "${FONTS_HASH:?amphora-fonts.env has no FONTS_HASH}"
# shellcheck source=/dev/null
. "$FONTS_ROOT/amphora-cjk-fonts.env"
: "${CJK_FONTS_VERSION:?amphora-cjk-fonts.env has no CJK_FONTS_VERSION}" "${CJK_FONTS_HASH:?amphora-cjk-fonts.env has no CJK_FONTS_HASH}"
# A release is named after its archive and recipes pin it by name and hash, so
# the name must change with anything that changes the staged content.
stage_hash="$( ( cd "$STAGE" && find . -type f -printf '%P\0' | LC_ALL=C sort -z | xargs -0 sha256sum ) | sha256sum | cut -c1-8 )"
graphics="$(printf 'fex=%s+%s\ndxvk=%s+%s+%s\nvkd3d-proton=%s+%s+%s\nmesa=%s+%s\nwrapper=%s\nmesa-wgl=%s+%s\nfossilize=%s+%s\nfonts=%s+%s\ncjk-fonts=%s+%s\nstage=%s\npe-strip=all\narchive=tar.xz\nmanifest=target-only\n' \
  "$FEX_COMMIT" "$FEX_PATCHES" "$DXVK_COMMIT" "$DXVK_PATCHES" "${DXVK_SCRIPT:-none}" "$VKD3D_COMMIT" "$VKD3D_PATCHES" "${VKD3D_SCRIPT:-none}" "$MESA_VERSION" "$MESA_PATCHES" "$WRAPPER_COMMIT" "$MESA_WGL_VERSION" "$MESA_WGL_SCRIPT" \
  "$FOSSILIZE_COMMIT" "$FOSSILIZE_PATCHES" \
  "$FONTS_VERSION" "$FONTS_HASH" "$CJK_FONTS_VERSION" "$CJK_FONTS_HASH" "$stage_hash" |
  sha256sum | cut -c1-8)"
name="amphora-wine-${version}-${commit12}-fex-$(printf '%s' "$FEX_COMMIT" | cut -c1-7)-gfx-${graphics}"

# The DLLs of a Direct3D implementation as a JSON list of names.
dll_names() {
  find "$1/aarch64-windows" -name '*.dll' -printf '%f\n' | LC_ALL=C sort |
    sed 's/\.dll$//; s/.*/"&"/' | paste -sd, - | sed 's/,/, /g'
}

files="$(find "$STAGE" -type f | wc -l)"
bytes="$(find "$STAGE" -type f -printf '%s\n' | awk '{ s += $1 } END { print s }')"
cat > "$STAGE/amphora-runtime.json" <<JSON
{
  "target": "android-arm64-bionic",
  "name": "$name",
  "abi": "arm64-v8a",
  "minSdk": $min_sdk,
  "wine": {
    "version": "$version",
    "commit": "$WINE_COMMIT",
    "upstreamTag": "$WINE_UPSTREAM_TAG",
    "archs": ["aarch64", "arm64ec", "i386"]
  },
  "fex": {
    "version": "$FEX_VERSION",
    "commit": "$FEX_COMMIT"
  },
  "dxvk": {
    "version": "$DXVK_VERSION",
    "commit": "$DXVK_COMMIT",
    "dir": "lib/wine/dxvk",
    "dlls": [$(dll_names "$STAGE/lib/wine/dxvk")]
  },
  "vkd3d": {
    "version": "$VKD3D_VERSION",
    "commit": "$VKD3D_COMMIT",
    "dir": "lib/wine/vkd3d-proton",
    "dlls": [$(dll_names "$STAGE/lib/wine/vkd3d-proton")]
  },
  "mesa": {
    "version": "$MESA_VERSION",
    "vulkanDriver": "lib/libvulkan_freedreno.so",
    "vulkanWrapper": "lib/libvulkan_wrapper.so",
    "wrapperCommit": "$WRAPPER_COMMIT",
    "wgl": {
      "dir": "lib/wine/mesa-wgl",
      "dlls": [$(dll_names "$STAGE/lib/wine/mesa-wgl")]
    }
  },
  "media": {
    "gstreamerVersion": "$GSTREAMER_VERSION",
    "ffmpegVersion": "$FFMPEG_VERSION",
    "pluginDir": "lib/gstreamer-1.0"
  },
  "fossilize": {
    "commit": "$FOSSILIZE_COMMIT",
    "layer": "lib/libVkLayer_fossilize.so",
    "replayer": "bin/fossilize-replay"
  },
  "loader": "lib/wine/aarch64-unix/wine",
  "server": "bin/wineserver",
  "libraryPath": ["lib"],
  "files": $files,
  "bytes": $bytes
}
JSON
python3 -m json.tool "$STAGE/amphora-runtime.json" >/dev/null

mkdir -p "$OUTPUT_DIR"
archive="$OUTPUT_DIR/$name.tar.xz"
( cd "$STAGE" && find . -mindepth 1 -printf '%P\n' | LC_ALL=C sort ) > /tmp/amphora-runtime.list
# Fixed >=2 threads + block size keeps xz output byte-identical across hosts,
# while preset -6 keeps the LZMA2 dictionary at 8 MiB for ART heap safety.
tar --format=ustar --no-recursion --numeric-owner --owner=0 --group=0 \
    --mode='u+rwX,go+rX,go-w' --mtime="@$SOURCE_DATE_EPOCH" \
    -C "$STAGE" -T /tmp/amphora-runtime.list -cf - |
  xz -6 --threads=4 --block-size=24MiB --memlimit-compress=0 > "$archive"
( cd "$OUTPUT_DIR" && sha256sum "$name.tar.xz" > "$name.tar.xz.sha256" )
sha="$(cut -d' ' -f1 "$archive.sha256")"
size="$(stat -c%s "$archive")"
cat > "$OUTPUT_DIR/runtime.env" <<ENV
RUNTIME_TARGET=android-arm64-bionic
RUNTIME_NAME=$name
RUNTIME_ARCHIVE=$name.tar.xz
RUNTIME_SHA256=$sha
RUNTIME_SIZE=$size
RUNTIME_FILES=$files
RUNTIME_BYTES=$bytes
WINE_VERSION=$version
WINE_COMMIT=$WINE_COMMIT
FEX_VERSION=$FEX_VERSION
FEX_COMMIT=$FEX_COMMIT
DXVK_VERSION=$DXVK_VERSION
DXVK_COMMIT=$DXVK_COMMIT
VKD3D_VERSION=$VKD3D_VERSION
VKD3D_COMMIT=$VKD3D_COMMIT
MESA_VERSION=$MESA_VERSION
WRAPPER_COMMIT=$WRAPPER_COMMIT
FOSSILIZE_COMMIT=$FOSSILIZE_COMMIT
GSTREAMER_VERSION=$GSTREAMER_VERSION
FFMPEG_VERSION=$FFMPEG_VERSION
FONTS_VERSION=$FONTS_VERSION
CJK_FONTS_VERSION=$CJK_FONTS_VERSION
ENV
echo "runtime: $archive ($size bytes, $files files, $bytes bytes unpacked, sha256 $sha)"
