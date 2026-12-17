#!/usr/bin/env bash
# Configure Determinate Nix, shared /var/cache/ccache, and Amphora R2 binary cache
# on macOS (Apple Silicon) or Linux (GCP amphora-builder / GitHub Actions).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PUB_KEY="$(python3 -c "import json; print(json.load(open('$ROOT/pins.json'))['cache']['publicKey'])")"
OS="$(uname -s)"

if ! command -v nix >/dev/null 2>&1; then
  echo "==> Installing Determinate Nix"
  curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix -o /tmp/determinate-nix-installer.sh
  chmod +x /tmp/determinate-nix-installer.sh
  /tmp/determinate-nix-installer.sh install --no-confirm
  rm -f /tmp/determinate-nix-installer.sh
fi

if [ "$OS" = "Darwin" ]; then
  NIX_GRP="$(dscl . -list /Groups | grep -E '^_?nixbld$' | head -n 1 || echo staff)"
  ACTIVE_DEV="$(/usr/bin/xcode-select -p 2>/dev/null || echo /Applications/Xcode.app/Contents/Developer)"
  ACTIVE_XCODE="${ACTIVE_DEV%/Contents/Developer}"
  EXTRA_PATHS="/var/cache/ccache /Applications/Xcode.app /Library/Developer /System/Library/Frameworks /usr/bin/xcrun /usr/bin/codesign /usr/bin/xcode-select"
  if [ "$ACTIVE_XCODE" != "/Applications/Xcode.app" ] && [ -d "$ACTIVE_XCODE" ]; then
    EXTRA_PATHS="${EXTRA_PATHS} ${ACTIVE_XCODE}"
  fi
  SANDBOX_MODE="relaxed"
else
  NIX_GRP="$(getent group nixbld >/dev/null 2>&1 && echo nixbld || id -gn)"
  EXTRA_PATHS="/var/cache/ccache"
  SANDBOX_MODE="true"
fi

echo "==> Configuring /var/cache/ccache (group=${NIX_GRP})"
sudo mkdir -p /var/cache/ccache/macos /var/cache/ccache/android
sudo chown -R "$(id -un):${NIX_GRP}" /var/cache/ccache
sudo chmod -R 2777 /var/cache/ccache

echo "==> Writing /etc/nix/nix.custom.conf"
sudo mkdir -p /etc/nix
sudo tee /etc/nix/nix.custom.conf >/dev/null <<EOF
# Managed by Amphora multiplatform Nix setup
trusted-users = root $(id -un) @admin @wheel
sandbox = ${SANDBOX_MODE}
extra-sandbox-paths = ${EXTRA_PATHS}
extra-trusted-public-keys = ${PUB_KEY}
max-jobs = auto
cores = 0
keep-outputs = true
keep-derivations = true
EOF

if [ "$OS" = "Darwin" ]; then
  sudo launchctl kickstart -k system/systems.determinate.nix-daemon 2>/dev/null || \
    sudo launchctl kickstart -k system/org.nixos.nix-daemon 2>/dev/null || true
else
  sudo systemctl restart nix-daemon 2>/dev/null || true
fi

if [ -n "${GITHUB_PATH:-}" ] && [ -d /nix/var/nix/profiles/default/bin ]; then
  echo "/nix/var/nix/profiles/default/bin" >> "$GITHUB_PATH"
fi

echo "==> Done. Nix $(nix --version 2>/dev/null || /nix/var/nix/profiles/default/bin/nix --version)"
