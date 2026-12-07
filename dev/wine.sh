#!/usr/bin/env bash
# Fast Wine edit-compile loop for development, outside `bst build`.
#
# `bst build wine/wine.bst` is what CI and releases use. For each run it imports
# the source tree into CAS, restores the previous build tree, runs `make` and
# `make install` over the whole tree, and commits the result back to CAS. That
# is minutes even when one .c file changed. This script keeps the same inputs
# (the element's sandbox: SDK, NDK, llvm-mingw, staged libraries, scripts/wine.sh)
# but keeps the source copy, build tree and ccache directory on local disk
# between runs. Before each build, the ccache directory that the last
# `bst build` stored in BuildStream's cache is merged in (once per stored
# version), and the tree is laid out the same way (build tree at
# <source>/_amphora), so the first build here reuses its compile results:
#
#   dev/wine.sh build      sync $WINE_SRC into the copy, then scripts/wine.sh build
#   dev/wine.sh changed    built files newer than the last `mark`, as runtime paths
#   dev/wine.sh mark       remember "now" for `changed`
#   dev/wine.sh collect <dir> [runtime path...]
#                          copy those outputs (default: what `changed` lists)
#                          into <dir>, laid out as in the runtime (dev/push.sh)
#
# Not a release path: nothing here is cached or reproducible. Anything that
# leaves this machine is built with `./bst build runtime.bst`.
#
# With the checkout on the Mac and this script in the OrbStack VM, an edit
# saved in the last second or two may not be visible to the VM yet (its file
# sharing caches attributes of files it has read); such an edit is built by
# the next run.
#
# Environment:
#   WINE_SRC          Wine checkout to build (default: ../proton-wine, fallback ../wine-arm64ec)
#   AMPHORA_DEV_DIR   state directory on a local Linux filesystem
#                     (default: ~/.cache/amphora-dev/wine)
#   AMPHORA_CCACHE    restore (default): merge in what `bst build` stored;
#                     local: ccache without that; off: no ccache
#                     (scripts/wine.sh; results from here never go back)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PARENT_DIR="$(cd "$ROOT/.." && pwd)"
if [ -z "${WINE_SRC:-}" ]; then
  if [ -d "$PARENT_DIR/proton-wine" ]; then
    WINE_SRC="$PARENT_DIR/proton-wine"
  else
    WINE_SRC="$PARENT_DIR/wine-arm64ec"
  fi
fi
STATE="${AMPHORA_DEV_DIR:-$HOME/.cache/amphora-dev/wine}"
SRC="$STATE/src"
BUILD="$STATE/build"
CCACHE="$STATE/ccache"
# Files the build writes into its source copy (autoreconf, make_requests,
# make_specfiles, make_vulkan). Syncing must neither revert nor delete them,
# or every incremental build would regenerate them and rebuild most of Wine.
GENERATED="$STATE/generated.list"
# Touched after each sync; what the build writes into the copy is newer.
STAMP="$STATE/build.stamp"

sync_src() {
  test -f "$WINE_SRC/configure.ac" || { echo "WINE_SRC=$WINE_SRC is not a Wine tree" >&2; exit 1; }
  mkdir -p "$SRC" "$BUILD" "$CCACHE"
  touch "$GENERATED"
  rsync -a --delete --exclude=/.git --exclude=/_amphora --exclude-from="$GENERATED" "$WINE_SRC/" "$SRC/"
}

# After a build, files in the copy that are newer than the build's start were
# written by the build (rsync keeps the checkout's mtimes): remember them.
# Files edited in the checkout while the build ran are not in the copy yet and
# are synced next time.
record_generated() {
  ( cd "$SRC" && find . -path ./_amphora -prune -o -type f -newer "$STAMP" -print ) |
    sed 's#^\.##' >> "$GENERATED"
  sort -u -o "$GENERATED" "$GENERATED"
}

build() {
  sync_src
  touch "$STAMP"
  local start=$SECONDS
  # The element's own build sandbox; scripts/ is mounted from this checkout so an
  # edited scripts/wine.sh is used without rebuilding wine/script.bst. Its build
  # dependencies must be cached (any earlier `./bst build runtime.bst`).
  # The build tree goes where `bst build` has it (wine.sh's default
  # $SRC/_amphora), so compile command lines are the same.
  local mode
  mode="$(printf %q "${AMPHORA_CCACHE:-restore}")"
  "$ROOT/bst" shell --build wine/wine.bst \
    --mount "$SRC" /src --mount "$BUILD" /src/_amphora --mount "$CCACHE" /ccache \
    --mount "$ROOT/scripts" /dev-scripts \
    -- bash -c "cd /src && CCACHE_DIR=/ccache AMPHORA_CCACHE=$mode bash /dev-scripts/wine.sh build"
  record_generated
  echo "dev/wine.sh: built in $((SECONDS - start)) s ($(wc -l < "$GENERATED") generated files kept)"
}

# Map build-tree outputs to their place in the runtime archive (scripts/runtime.sh):
#   <dir>/<name>.so                    -> lib/wine/aarch64-unix/<name>.so
#   <dir>/aarch64-windows/<file>       -> lib/wine/aarch64-windows/<file>
#   <dir>/i386-windows/<file>          -> lib/wine/i386-windows/<file>
#   loader/wine, server/wineserver     -> lib/wine/aarch64-unix/wine, bin/wineserver
# Only these: Wine's modules and the two programs. Anything else the runtime
# holds (FreeType, FEX, share/) is not built here.
# Prints "<build path><TAB><runtime path>" for every such output, newer than $1 if given.
outputs() {
  ( cd "$BUILD/wine" &&
    find dlls programs loader server -type f ${1:+-newer "$1"} \
      \( -name '*.so' -o -path '*-windows/*' -o -path loader/wine -o -path server/wineserver \) \
      ! -name '*.o' ! -name '*.a' ! -name '*.spec.*' ! -name '*.fake' ! -name '*.res' 2>/dev/null ) |
    sed -e 's#^server/wineserver$#&\tbin/wineserver#' \
        -e 's#^loader/wine$#&\tlib/wine/aarch64-unix/wine#' \
        -e 's#^.*/\(aarch64-windows\|i386-windows\)/\([^/]*\)$#&\tlib/wine/\1/\2#' \
        -e 's#^\(dlls\|programs\)/.*/\([^/]*\.so\)$#&\tlib/wine/aarch64-unix/\2#' |
    awk -F'\t' '$2 ~ /^(bin|lib)\//' | sort -t "$(printf '\t')" -k2 -u
}

changed() {
  local stamp="$STATE/mark"
  test -f "$stamp" || { echo "no mark yet; run: dev/wine.sh mark" >&2; exit 1; }
  outputs "$stamp" | cut -f2
}

# Copies outputs into <dir>, laid out as in the runtime: the ones named as
# runtime paths, or everything `changed` lists. dev/push.sh sends <dir> to the device.
collect() {
  local out="${1:?usage: dev/wine.sh collect <dir> [runtime path...]}" from to n=0
  shift
  local want
  want="$(if [ $# -gt 0 ]; then printf '%s\n' "$@"; else changed; fi)"
  rm -rf "$out"
  mkdir -p "$out"
  while IFS="$(printf '\t')" read -r from to; do
    grep -qxF "$to" <<<"$want" || continue
    mkdir -p "$out/$(dirname "$to")"
    cp "$BUILD/wine/$from" "$out/$to"
    n=$((n + 1))
  done < <(outputs)
  local missing
  missing="$(grep -vxFf <(cd "$out" && find . -type f | sed 's#^\./##') <<<"$want" || true)"
  if [ -n "$missing" ]; then echo "not built: $missing" >&2; exit 1; fi
  echo "dev/wine.sh: $n files in $out"
}

case "${1:-}" in
  build) build ;;
  changed) changed ;;
  mark) mkdir -p "$STATE" && touch "$STATE/mark" ;;
  collect) shift; collect "$@" ;;
  *) echo "usage: $0 build|changed|mark|collect <dir> [runtime path...]" >&2; exit 2 ;;
esac
