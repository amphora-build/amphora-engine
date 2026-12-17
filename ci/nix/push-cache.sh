#!/usr/bin/env bash
# Push Nix closure(s) to Cloudflare R2 S3 binary cache and prune stale versions
# so only the latest closure per target remains in the bucket.
#
# Usage:
#   ci/nix/push-cache.sh [--no-prune] <target-name> <store-path-or-result-symlink>...
#
#   --no-prune  Append store paths to R2 without updating roots/<target>.json or
#               pruning stale objects (safe for trusted feature branches & PRs).
#
# Environment:
#   AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, R2_ENDPOINT, R2_BUCKET
#   NIX_CACHE_SIGNING_KEY_FILE (path to Ed25519 signing key file)
#   Or locally: auto-sources ~/.config/amphora/nix-cache/r2.env if present.
set -euo pipefail

NO_PRUNE=0
if [ "${1:-}" = "--no-prune" ]; then
  NO_PRUNE=1
  shift
fi

if [ "$#" -lt 2 ]; then
  echo "usage: $0 [--no-prune] <target-name> <store-path>..." >&2
  exit 2
fi

TARGET="$1"
shift

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

if [ -z "${AWS_ACCESS_KEY_ID:-}" ] && [ -f "$HOME/.config/amphora/nix-cache/r2.env" ]; then
  # shellcheck disable=SC1091
  source "$HOME/.config/amphora/nix-cache/r2.env"
fi

R2_BUCKET="${R2_BUCKET:-amphora-nix-cache}"
R2_ENDPOINT="${R2_ENDPOINT:?R2_ENDPOINT is required}"
KEY_FILE="${NIX_CACHE_SIGNING_KEY_FILE:-$HOME/.config/amphora/nix-cache/cache-priv-key.pem}"

if [ ! -f "$KEY_FILE" ]; then
  echo "error: signing key file not found: $KEY_FILE" >&2
  exit 1
fi

STORE_PATHS=()
for p in "$@"; do
  STORE_PATHS+=("$(readlink -f "$p")")
done

CACHE_URI="s3://${R2_BUCKET}?endpoint=${R2_ENDPOINT}&region=auto&secret-key=${KEY_FILE}&compression=zstd"

echo "==> Pushing ${#STORE_PATHS[@]} path(s) to s3://${R2_BUCKET} (target=${TARGET}, prune=$((1 - NO_PRUNE)))"
nix copy --to "$CACHE_URI" "${STORE_PATHS[@]}"

if [ "$NO_PRUNE" -eq 1 ]; then
  echo "==> Skipping root update and prune (--no-prune)"
  exit 0
fi

echo "==> Pruning stale cache objects (keeping latest closure per target)"
python3 "$ROOT/ci/nix/prune-r2-cache.py" \
  --bucket "$R2_BUCKET" \
  --endpoint "$R2_ENDPOINT" \
  --keep-target "$TARGET" \
  --keep-paths "${STORE_PATHS[@]}"
