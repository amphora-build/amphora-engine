# Apple Silicon (aarch64-darwin) build helpers for Amphora.
#
# Design principles:
#   1. Zero `/opt/homebrew` runtime leakage: every third-party library comes
#      from pinned Nix inputs (with small leaf C libs built static where clean).
#   2. Every linked Mach-O carries `-Wl,-headerpad_max_install_names` so final
#      runtime assembly can rewrite LC_ID_DYLIB/LC_LOAD_DYLIB to `@rpath/` and
#      re-sign deterministically.
#   3. Controlled Xcode 27 / Metal 4 SDK bridge (`__noChroot = true`) is ONLY
#      enabled on derivations that genuinely invoke Apple's Metal compiler,
#      Xcode SDK frameworks, or shared `/var/cache/ccache`.
{ pkgs, pins }:
let
  deploymentTarget = pins.macos.deploymentTarget;
  expectedSdkBuild = pins.macos.xcodeSdkBuild;
in
{
  inherit deploymentTarget expectedSdkBuild;

  # Shell prelude for derivations that use Apple's Xcode SDK (Metal 4 / AppKit / CoreAudio).
  xcodeSdkPrelude = ''
    export DEVELOPER_DIR="''${DEVELOPER_DIR:-$(/usr/bin/xcode-select -p 2>/dev/null || echo /Applications/Xcode.app/Contents/Developer)}"
    export SDKROOT="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)"
    export XCODE_SDK_BUILD="$(/usr/bin/xcrun --sdk macosx --show-sdk-build-version 2>/dev/null || echo unknown)"
    export MACOSX_DEPLOYMENT_TARGET="${deploymentTarget}"
    export XCODE_CC="$(/usr/bin/xcrun --sdk macosx --find clang)"
    export XCODE_CXX="$(/usr/bin/xcrun --sdk macosx --find clang++)"
    test -d "$SDKROOT" || { echo "error: Xcode macOS SDK not found at $SDKROOT" >&2; exit 1; }
    test -x "$XCODE_CC" || { echo "error: Xcode clang not found at $XCODE_CC" >&2; exit 1; }
    if [ "$XCODE_SDK_BUILD" != "${expectedSdkBuild}" ]; then
      echo "error: expected Xcode macOS SDK build ${expectedSdkBuild} (pins.json), got $XCODE_SDK_BUILD (DEVELOPER_DIR=$DEVELOPER_DIR)" >&2
      exit 1
    fi
  '';

  # Standard Mach-O flags for relocatable arm64 binaries/dylibs.
  commonCflags = "-O2 -arch arm64 -mmacosx-version-min=${deploymentTarget}";
  commonLdflags = "-arch arm64 -mmacosx-version-min=${deploymentTarget} -Wl,-headerpad_max_install_names";

  # Build a merged sysroot from static/shared macOS support libraries.
  mkMacosSysroot = name: deps:
    pkgs.symlinkJoin {
      name = "macos-sysroot-${name}";
      paths = deps;
    };
}
