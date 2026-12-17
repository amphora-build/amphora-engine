# Content-hashed ccache helper for Nix derivations.
#
# Nix zeroes store file mtimes to 1970-01-01, breaking ccache's default mtime
# compiler check. Every wrapped compiler therefore receives a deterministic
# `CCACHE_COMPILERCHECK=string:<sha256>` computed from the compiler binary plus
# any sidecar files (such as llvm-mingw `*.cfg` or GCC `cc1`/`as`).
#
# Builds write into `/var/cache/ccache/<platform>/<component>` when mounted via
# `extra-sandbox-paths` (or `__noChroot = true` on Darwin). If the cache dir is
# absent or read-only, wrappers degrade gracefully to `CCACHE_DISABLE=1`.
{ pkgs }:
{
  # Shell snippet to include in build phases of heavy C/C++ derivations.
  # Exports `amphora_ccache_init <platform> <component>` and
  # `amphora_ccache_wrap <wrap-dir> <name> <compiler> [extra-hash-files...]`.
  shellLib = ''
    export PATH="${pkgs.ccache}/bin:$PATH"

    amphora_ccache_init() {
      local platform="$1"
      local component="$2"
      local cache_root="''${AMPHORA_CCACHE_ROOT:-/var/cache/ccache}"
      local target_dir="$cache_root/$platform/$component"

      if [ "''${AMPHORA_CCACHE:-on}" = "off" ]; then
        export CCACHE_DISABLE=1
        echo "amphora-ccache: disabled via AMPHORA_CCACHE=off"
        return 0
      fi

      if [ -d "$cache_root" ]; then
        ( umask 0000 && mkdir -p "$target_dir" ) 2>/dev/null || true
        chmod 2777 "$target_dir" 2>/dev/null || chmod g+w "$target_dir" 2>/dev/null || true
      fi

      if [ -d "$target_dir" ] && [ -w "$target_dir" ]; then
        export CCACHE_DIR="$target_dir"
        export CCACHE_UMASK=000
        export CCACHE_NOHASHDIR=1
        export CCACHE_SLOPPINESS="time_macros,include_file_mtime,include_file_ctime"
        export CCACHE_MAXSIZE="''${AMPHORA_CCACHE_MAXSIZE:-10G}"
        export CCACHE_BASEDIR="''${CCACHE_BASEDIR:-$PWD}"
        unset CCACHE_DISABLE
        ccache --zero-stats >/dev/null 2>&1 || true
        echo "amphora-ccache: active at $CCACHE_DIR (basedir=$CCACHE_BASEDIR)"
      else
        export CCACHE_DISABLE=1
        echo "amphora-ccache: $target_dir not writable; running without ccache"
      fi
    }

    amphora_ccache_wrap() {
      local wrap_dir="$1"
      local name="$2"
      local compiler="$3"
      shift 3
      mkdir -p "$wrap_dir"
      local hash_tool="sha256sum"
      command -v sha256sum >/dev/null 2>&1 || hash_tool="shasum -a 256"
      local real_compiler
      real_compiler="$(readlink -f "$compiler" 2>/dev/null || realpath "$compiler" 2>/dev/null || printf '%s' "$compiler")"
      local id
      id="$({
        $hash_tool "$real_compiler" "$@"
        "$compiler" --version 2>/dev/null | head -n 2 || true
        printf 'name=%s sdk=%s target=%s\n' "$name" "''${XCODE_SDK_BUILD:-}" "''${MACOSX_DEPLOYMENT_TARGET:-}"
      } | $hash_tool | cut -c1-32)"
      cat > "$wrap_dir/$name" <<EOF
#!/bin/sh
CCACHE_COMPILERCHECK=string:$id exec ${pkgs.ccache}/bin/ccache "$compiler" "\$@"
EOF
      chmod +x "$wrap_dir/$name"
    }

    amphora_ccache_report() {
      if [ "''${CCACHE_DISABLE:-0}" != "1" ]; then
        echo "=== amphora-ccache stats ($CCACHE_DIR) ==="
        ccache --show-stats --verbose 2>/dev/null | head -n 20 || ccache -s || true
      fi
    }
  '';
}
