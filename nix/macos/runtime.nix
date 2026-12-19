# Self-contained, de-Nixified Apple Silicon macOS runtime archive.
#
# Assembles Wine 12 + FEX 2612.1 + KosmicKrisp + shared DXVK/vkd3d-proton/Fonts
# + Fossilize, rewrites every Mach-O to `@rpath/` (zero `/nix/store` or
# `/opt/homebrew` references), enforces `check-macho-hygiene.py` and
# `check-arm64ec-unwind.py`, and emits a reproducible `.tar.xz` + `.sha256` +
# `runtime.env` ready for GitHub Release & `amphora-cache`.
{ pkgs, pins, root, wine, fex, kosmickrisp, dxvk, vkd3dProton, dxmt, mullion, fonts, fossilize }:
let
  P = import ../lib/path.nix;
  relocateMacho = P.file (root + "/ci/nix/relocate-macho.py");
  checkMachoHygiene = P.file (root + "/ci/nix/check-macho-hygiene.py");
  checkUnwind = P.file (root + "/scripts/check-arm64ec-unwind.py");
  wineShort = builtins.substring 0 12 pins.macos.wine.rev;
  fexShort = builtins.substring 0 7 pins.macos.fex.rev;
  mesaShort = pins.macos.mesa.short;
  namePrefix = "amphora-macos-arm64-wine-${pins.macos.wine.tag}-${wineShort}-fex-${fexShort}";
in
pkgs.stdenvNoCC.mkDerivation {
  pname = "amphora-macos-runtime";
  version = "${pins.macos.wine.tag}-${wineShort}";
  dontUnpack = true;

  __noChroot = true;
  dontFixup = true;
  dontStrip = true;

  nativeBuildInputs = [
    pkgs.python3
    pkgs.gnutar
    pkgs.xz
    pkgs.coreutils
    pkgs.findutils
  ];

  buildPhase = ''
    STAGE="$PWD/stage"
    mkdir -p "$STAGE"

    echo "==> Staging Wine 12 (${pins.macos.wine.tag})"
    cp -a ${wine}/. "$STAGE/"
    chmod -R u+w "$STAGE"

    UNIX_LIB="$STAGE/lib/wine/aarch64-unix"
    WIN_LIB="$STAGE/lib/wine/aarch64-windows"
    mkdir -p "$UNIX_LIB" "$WIN_LIB" "$STAGE/lib" "$STAGE/share/fonts"

    echo "==> Staging FEX ${pins.macos.fex.version} (PE + Darwin hardware-TSO UnixLib + Proton Config.json)"
    cp -f ${fex}/lib/wine/aarch64-windows/libarm64ecfex.dll "$WIN_LIB/"
    cp -f ${fex}/lib/wine/aarch64-windows/libwow64fex.dll "$WIN_LIB/"
    cp -f ${fex}/lib/wine/aarch64-unix/libarm64ecfex.so "$UNIX_LIB/"
    cp -f ${fex}/lib/wine/aarch64-unix/libwow64fex.so "$UNIX_LIB/"
    mkdir -p "$STAGE/share/fex-emu"
    cat > "$STAGE/share/fex-emu/Config.json" <<'EOF'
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
EOF

    echo "==> Staging Mesa KosmicKrisp (${mesaShort})"
    cp -f ${kosmickrisp}/lib/libvulkan_kosmickrisp.dylib "$STAGE/lib/"
    ln -sfn "../../libvulkan_kosmickrisp.dylib" "$UNIX_LIB/libvulkan_kosmickrisp.dylib"
    ICD_DIR="$UNIX_LIB/wine.app/Contents/Resources/vulkan/icd.d"
    mkdir -p "$ICD_DIR"
    cat > "$ICD_DIR/kosmickrisp_icd.json" <<'EOF'
{
    "file_format_version": "1.0.1",
    "ICD": {
        "library_path": "../../../../../libvulkan_kosmickrisp.dylib",
        "api_version": "1.4.0"
    }
}
EOF

    echo "==> Staging shared DXVK & vkd3d-proton ARM64EC/i386 PE DLLs"
    mkdir -p "$STAGE/lib/wine/dxvk" "$STAGE/lib/wine/vkd3d-proton"
    cp -a ${dxvk}/lib/wine/dxvk/. "$STAGE/lib/wine/dxvk/"
    cp -a ${vkd3dProton}/lib/wine/vkd3d-proton/. "$STAGE/lib/wine/vkd3d-proton/"

    echo "==> Staging Direct-Metal sidecars (DXMT ${pins.macos.dxmt.version} + Mullion ${pins.macos.mullion.version})"
    mkdir -p "$STAGE/lib/wine/dxmt" "$STAGE/lib/wine/mullion"
    cp -a ${dxmt}/lib/wine/dxmt/. "$STAGE/lib/wine/dxmt/"
    cp -a ${mullion}/lib/wine/mullion/. "$STAGE/lib/wine/mullion/"

    echo "==> Staging shared Liberation + Noto CJK fonts (symlinked into share/wine/fonts)"
    mkdir -p "$STAGE/share/wine/fonts"
    cp -a ${fonts}/share/fonts/. "$STAGE/share/fonts/"
    for f in "$STAGE"/share/fonts/*; do
      [ -f "$f" ] || continue
      ln -sfn "../../fonts/$(basename "$f")" "$STAGE/share/wine/fonts/$(basename "$f")"
    done

    echo "==> Staging curated GStreamer 1.0 plugins (Android parity + macOS applemedia VideoToolbox + gst-libav)"
    mkdir -p "$STAGE/lib/gstreamer-1.0"
    GST_PKG_DIRS=(
      "${pkgs.lib.getLib pkgs.gst_all_1.gstreamer}/lib/gstreamer-1.0"
      "${pkgs.lib.getLib pkgs.gst_all_1.gst-plugins-base}/lib/gstreamer-1.0"
      "${pkgs.lib.getLib pkgs.gst_all_1.gst-plugins-good}/lib/gstreamer-1.0"
      "${pkgs.lib.getLib pkgs.gst_all_1.gst-plugins-bad}/lib/gstreamer-1.0"
      "${pkgs.lib.getLib pkgs.gst_all_1.gst-plugins-ugly}/lib/gstreamer-1.0"
      "${pkgs.lib.getLib pkgs.gst_all_1.gst-libav}/lib/gstreamer-1.0"
    )
    GST_PLUGINS=(
      coreelements
      adder app audioconvert audioresample ogg pbtypes playback typefindfunctions videoconvertscale opengl
      audioparsers autodetect avi deinterlace id3demux apetag isomp4 matroska mpg123 videofilter wavparse
      applemedia audiobuffersplit mpegtsdemux videoparsersbad
      asf
      libav
    )
    for plug in "''${GST_PLUGINS[@]}"; do
      found=""
      for d in "''${GST_PKG_DIRS[@]}"; do
        for ext in dylib so; do
          if [ -e "$d/libgst$plug.$ext" ]; then
            cp -fL "$d/libgst$plug.$ext" "$STAGE/lib/gstreamer-1.0/libgst$plug.$ext"
            found="$d/libgst$plug.$ext"
            break 2
          fi
        done
      done
      if [ -z "$found" ]; then
        echo "ERROR: required GStreamer plugin libgst$plug not found in nixpkgs" >&2
        exit 1
      fi
    done

    echo "==> Staging native Darwin Fossilize (implicit_layer.d + CLI tools)"
    cp -f ${fossilize}/bin/fossilize-* "$STAGE/bin/"
    cp -f ${fossilize}/lib/libVkLayer_fossilize.dylib "$STAGE/lib/"
    ln -sfn "../../libVkLayer_fossilize.dylib" "$UNIX_LIB/libVkLayer_fossilize.dylib"
    LAYER_DIR="$UNIX_LIB/wine.app/Contents/Resources/vulkan/implicit_layer.d"
    mkdir -p "$LAYER_DIR"
    cat > "$LAYER_DIR/VkLayer_fossilize.json" <<'EOF'
{
    "file_format_version": "1.0.0",
    "layer": {
        "name": "VK_LAYER_fossilize",
        "type": "GLOBAL",
        "library_path": "../../../../../libVkLayer_fossilize.dylib",
        "api_version": "1.4.303",
        "implementation_version": "1",
        "description": "Fossilize capture layer",
        "functions": {
            "vkGetInstanceProcAddr": "VK_LAYER_fossilize_GetInstanceProcAddr",
            "vkGetDeviceProcAddr": "VK_LAYER_fossilize_GetDeviceProcAddr"
        },
        "enable_environment": {
            "FOSSILIZE": "1"
        },
        "disable_environment": {
            "DISABLE_FOSSILIZE": "1"
        }
    }
}
EOF

    # Drop headers / manpages / static archives / PE import libs not needed at runtime.
    rm -rf "$STAGE/include" "$STAGE/share/man" "$STAGE/lib/pkgconfig"
    find "$STAGE/lib/wine" -type f \( -name '*.a' -o -name '*.def' \) -delete

    echo "==> De-Nixifying & relocating all Mach-O binaries to @rpath"
    chmod -R u+w "$STAGE"
    python3 ${relocateMacho} "$STAGE" --identity -

    # Ensure fossilize-replay can dlopen bundled libvulkan.1.dylib via volkInitialize()
    # without needing DYLD_FALLBACK_LIBRARY_PATH.
    if [ -f "$STAGE/bin/fossilize-replay" ]; then
      /usr/bin/install_name_tool -add_rpath "@executable_path/../lib/wine/aarch64-unix" "$STAGE/bin/fossilize-replay" 2>/dev/null || true
      /usr/bin/codesign -f -s - "$STAGE/bin/fossilize-replay" >/dev/null
    fi

    echo "==> Gate 1: Mach-O self-containment & signature hygiene"
    python3 ${checkMachoHygiene} "$STAGE"

    echo "==> Gate 2: ARM64EC ExtraRFETable unwind coverage"
    python3 ${checkUnwind} \
      "$WIN_LIB/libarm64ecfex.dll" \
      "$STAGE"/lib/wine/dxvk/aarch64-windows/*.dll \
      "$STAGE"/lib/wine/vkd3d-proton/aarch64-windows/*.dll

    dll_names() {
      find "$1/aarch64-windows" -maxdepth 1 -name '*.dll' -exec basename {} .dll \; | LC_ALL=C sort |
        sed 's/.*/"&"/' | paste -sd, - | sed 's/,/, /g'
    }

    STAGE_HASH="$(python3 -c '
import hashlib, os, sys
root = sys.argv[1]
h = hashlib.sha256()
entries = []
for r, ds, fs in os.walk(root):
    ds.sort()
    for f in sorted(fs):
        full = os.path.join(r, f)
        rel = os.path.relpath(full, root)
        entries.append((rel, full))
entries.sort()
for rel, full in entries:
    h.update(rel.encode("utf-8") + b"\0")
    if os.path.islink(full):
        h.update(b"L" + os.readlink(full).encode("utf-8") + b"\0")
    else:
        h.update(b"F")
        with open(full, "rb") as fp:
            for chunk in iter(lambda: fp.read(65536), b""):
                h.update(chunk)
print(h.hexdigest()[:8])
' "$STAGE")"
    GFX_HASH="$(printf 'fex=%s\nkk=%s\ndxvk=%s\nvkd3d=%s\ndxmt=%s\nmullion=%s\nfossilize=%s\nstage=%s\narchive=ustar.xz\nmanifest=target-only\n' \
      "${pins.macos.fex.rev}" "${pins.macos.mesa.rev}" "${pins.common.dxvk.rev}" "${pins.common.vkd3dProton.rev}" \
      "${pins.macos.dxmt.version}" "${pins.macos.mullion.version}" "${pins.common.fossilize.rev}" "$STAGE_HASH" \
      | sha256sum | cut -c1-8)"
    RUNTIME_NAME="${namePrefix}-gfx-$GFX_HASH"

    # Count regular payload files only (excluding symlinks and amphora-runtime.json),
    # matching Android's runtime.sh and amphora-core's ExtractSummary.
    FILES="$(find "$STAGE" -type f | wc -l | tr -d ' ')"
    BYTES="$(python3 -c 'import os,sys; print(sum(os.lstat(os.path.join(r,f)).st_size for r,_,fs in os.walk(sys.argv[1]) for f in fs if not os.path.islink(os.path.join(r,f)) and os.path.isfile(os.path.join(r,f))))' "$STAGE")"
    cat > "$PWD/runtime-meta.env" <<META
RUNTIME_NAME=$RUNTIME_NAME
FILES=$FILES
BYTES=$BYTES
META

    cat > "$STAGE/amphora-runtime.json" <<EOF
{
  "target": "macos-arm64-darwin",
  "name": "$RUNTIME_NAME",
  "abi": "arm64",
  "minOs": "${pins.macos.deploymentTarget}",
  "wine": {
    "version": "${pins.macos.wine.tag}",
    "tag": "${pins.macos.wine.tag}",
    "commit": "${pins.macos.wine.rev}",
    "archs": ["aarch64", "arm64ec", "i386"]
  },
  "fex": {
    "version": "FEX-${pins.macos.fex.version}-g${fexShort}",
    "commit": "${pins.macos.fex.rev}",
    "configDir": "share/fex-emu"
  },
  "dxvk": {
    "version": "${pins.common.dxvk.describe}",
    "commit": "${pins.common.dxvk.rev}",
    "dir": "lib/wine/dxvk",
    "dlls": [$(dll_names "$STAGE/lib/wine/dxvk")]
  },
  "vkd3d": {
    "version": "${pins.common.vkd3dProton.describe}",
    "commit": "${pins.common.vkd3dProton.rev}",
    "dir": "lib/wine/vkd3d-proton",
    "dlls": [$(dll_names "$STAGE/lib/wine/vkd3d-proton")]
  },
  "kosmickrisp": {
    "commit": "${pins.macos.mesa.rev}",
    "vulkanDriver": "lib/libvulkan_kosmickrisp.dylib",
    "icd": "lib/wine/aarch64-unix/wine.app/Contents/Resources/vulkan/icd.d/kosmickrisp_icd.json"
  },
  "dxmt": {
    "version": "${pins.macos.dxmt.version}",
    "dir": "lib/wine/dxmt",
    "dlls": [$(dll_names "$STAGE/lib/wine/dxmt")]
  },
  "mullion": {
    "version": "${pins.macos.mullion.version}",
    "dir": "lib/wine/mullion",
    "dlls": [$(dll_names "$STAGE/lib/wine/mullion")]
  },
  "media": {
    "pluginDir": "lib/gstreamer-1.0"
  },
  "fossilize": {
    "commit": "${pins.common.fossilize.rev}",
    "layer": "lib/libVkLayer_fossilize.dylib",
    "replayer": "bin/fossilize-replay"
  },
  "loader": "bin/wine",
  "server": "bin/wineserver",
  "libraryPath": ["lib"],
  "files": $FILES,
  "bytes": $BYTES
}
EOF
    python3 -m json.tool "$STAGE/amphora-runtime.json" >/dev/null
  '';

  installPhase = ''
    # shellcheck source=/dev/null
    . "$PWD/runtime-meta.env"
    mkdir -p "$out/artifacts" "$out/unpacked"
    cp -a "$PWD/stage/." "$out/unpacked/"

    ARCHIVE="$out/artifacts/$RUNTIME_NAME.tar.xz"
    ( cd "$PWD/stage" && find . -mindepth 1 -printf '%P\n' | LC_ALL=C sort ) > "$PWD/runtime.list"
    tar --format=ustar --no-recursion --numeric-owner --owner=0 --group=0 \
      --mtime='UTC 2026-01-01' -C "$PWD/stage" -T "$PWD/runtime.list" -cf - | \
      xz -6 --threads=4 --block-size=24MiB --memlimit-compress=0 > "$ARCHIVE"

    SHA256="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
    SIZE="$(wc -c < "$ARCHIVE" | tr -d ' ')"

    printf '%s  %s\n' "$SHA256" "$RUNTIME_NAME.tar.xz" > "$ARCHIVE.sha256"
    cat > "$out/artifacts/runtime.env" <<EOF
RUNTIME_TARGET=macos-arm64-darwin
RUNTIME_NAME=$RUNTIME_NAME
RUNTIME_ARCHIVE=$RUNTIME_NAME.tar.xz
RUNTIME_SHA256=$SHA256
RUNTIME_SIZE=$SIZE
RUNTIME_FILES=$FILES
RUNTIME_BYTES=$BYTES
WINE_VERSION=${pins.macos.wine.tag}
WINE_COMMIT=${pins.macos.wine.rev}
FEX_VERSION=FEX-${pins.macos.fex.version}-g${fexShort}
DXVK_VERSION=${pins.common.dxvk.describe}
VKD3D_VERSION=${pins.common.vkd3dProton.describe}
DXMT_VERSION=${pins.macos.dxmt.version}
MULLION_VERSION=${pins.macos.mullion.version}
MESA_VERSION=main-${mesaShort}
EOF
  '';
}
