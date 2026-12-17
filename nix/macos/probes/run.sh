#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
OUT="$DIR/build"
mkdir -p "$OUT"

echo "==> Building ad-hoc probe (x18 + MAP_JIT, no restricted entitlements)"
clang -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=27.0 \
  "$DIR/xnu_probe.c" -o "$OUT/xnu_probe"
codesign -f -s - --entitlements "$DIR/entitlements-x18.plist" "$OUT/xnu_probe" >/dev/null

echo "==> Building cross-arch .app probe (8GB __PAGEZERO + -x86_64_layout_emulation + cross-architecture-support)"
APP="$OUT/xnu_probe_xarch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>xnu_probe_xarch</string>
    <key>CFBundleIdentifier</key>
    <string>build.amphora.probe.xarch</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
</dict>
</plist>
EOF
clang -O2 -Wall -Wextra -arch arm64 -mmacosx-version-min=27.0 \
  -Wl,-x86_64_layout_emulation -Wl,-pagezero_size,0x200000000 \
  "$DIR/xnu_probe.c" -o "$APP/Contents/MacOS/xnu_probe_xarch"
codesign -f -s - --entitlements "$DIR/entitlements-xarch.plist" "$APP" >/dev/null

echo ""
echo "================ AD-HOC PROBE (NO AMFI-ALLOW) ================"
"$OUT/xnu_probe" all

echo ""
echo "================ CROSS-ARCH .APP PROBE ================"
set +e
"$APP/Contents/MacOS/xnu_probe_xarch" 4k
rc=$?
set -e
if [ "$rc" -ne 0 ]; then
  echo "xnu_probe_xarch exited rc=$rc (137 = AMFI restricted entitlement; run: sudo amfi-allow allow '$APP/Contents/MacOS/xnu_probe_xarch' then re-run)"
fi
