#!/usr/bin/env python3
"""Keep only the latest Nix closures in the Cloudflare R2 S3 binary cache.

Usage:
  python3 ci/nix/prune-r2-cache.py \
    --bucket amphora-nix-cache \
    --endpoint "$R2_ENDPOINT" \
    --keep-target macos-arm64 \
    --keep-paths /nix/store/... [/nix/store/...]

How it works:
  1. For each target (e.g. `macos-arm64`, `android-arm64`), stores the latest
     closure hash list in `roots/<target>.json` inside the R2 bucket.
  2. Reads ALL `roots/*.json` manifests so pruning after a macOS build NEVER
     evicts the latest Android closure (and vice versa).
  3. Computes the union of live store hashes + live `nar/*` URLs referenced by
     those live `.narinfo` files.
  4. Deletes every `.narinfo` and `nar/*` object in the bucket not in that
     live union (keeping `nix-cache-info` and `roots/*.json`).

Requires `aws` CLI (preinstalled on GitHub runners and local macOS) and
`AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` in the environment.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
from typing import Any

STORE_HASH_RE = re.compile(r"^/nix/store/([0-9a-z]{32})-")


def aws_json(endpoint: str, *args: str) -> Any:
    cmd = ["aws", "s3api", "--endpoint-url", endpoint, *args, "--output", "json"]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"aws {' '.join(args)} failed ({r.returncode}): {r.stderr.strip()}")
    return json.loads(r.stdout) if r.stdout.strip() else {}


def parse_s3_timestamp(raw: str | None) -> datetime.datetime | None:
    if not raw:
        return None
    s = raw.strip()
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.datetime.fromisoformat(s)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt


def list_all_objects(
    bucket: str, endpoint: str, prefix: str = ""
) -> list[tuple[str, datetime.datetime | None]]:
    items: list[tuple[str, datetime.datetime | None]] = []
    token: str | None = None
    while True:
        args = ["list-objects-v2", "--bucket", bucket]
        if prefix:
            args += ["--prefix", prefix]
        if token:
            args += ["--continuation-token", token]
        resp = aws_json(endpoint, *args)
        for obj in resp.get("Contents", []):
            items.append((obj["Key"], parse_s3_timestamp(obj.get("LastModified"))))
        if not resp.get("IsTruncated"):
            break
        token = resp.get("NextContinuationToken")
    return items


def list_all_keys(bucket: str, endpoint: str, prefix: str = "") -> list[str]:
    return [k for k, _ in list_all_objects(bucket, endpoint, prefix=prefix)]


def is_not_found_stderr(stderr: str) -> bool:
    low = stderr.lower()
    return "nosuchkey" in low or "(404)" in low or "not found" in low


def get_object_text(bucket: str, endpoint: str, key: str) -> str | None:
    with tempfile.NamedTemporaryFile(delete=False) as tf:
        tmp = tf.name
    try:
        r = subprocess.run(
            ["aws", "s3api", "--endpoint-url", endpoint, "get-object", "--bucket", bucket, "--key", key, tmp],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            if is_not_found_stderr(r.stderr):
                return None
            raise RuntimeError(f"get-object {key} failed ({r.returncode}): {r.stderr.strip()}")
        with open(tmp, encoding="utf-8", errors="replace") as f:
            return f.read()
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def put_object_json(bucket: str, endpoint: str, key: str, payload: dict[str, Any]) -> None:
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as tf:
        json.dump(payload, tf, indent=2, sort_keys=True)
        tf.write("\n")
        tmp = tf.name
    try:
        r = subprocess.run(
            [
                "aws",
                "s3api",
                "--endpoint-url",
                endpoint,
                "put-object",
                "--bucket",
                bucket,
                "--key",
                key,
                "--content-type",
                "application/json",
                "--body",
                tmp,
            ],
            capture_output=True,
            text=True,
        )
        if r.returncode != 0:
            raise RuntimeError(f"put-object {key} failed: {r.stderr.strip()}")
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def delete_keys(bucket: str, endpoint: str, keys: list[str]) -> int:
    deleted = 0
    for i in range(0, len(keys), 500):
        batch = keys[i : i + 500]
        payload = {"Objects": [{"Key": k} for k in batch], "Quiet": True}
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as tf:
            json.dump(payload, tf)
            tmp = tf.name
        try:
            r = subprocess.run(
                [
                    "aws",
                    "s3api",
                    "--endpoint-url",
                    endpoint,
                    "delete-objects",
                    "--bucket",
                    bucket,
                    "--delete",
                    f"file://{tmp}",
                ],
                capture_output=True,
                text=True,
            )
            if r.returncode != 0:
                raise RuntimeError(f"delete-objects failed: {r.stderr.strip()}")
            deleted += len(batch)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
    return deleted


def resolve_closure_hashes(store_paths: list[str]) -> list[str]:
    if not store_paths:
        return []
    r = subprocess.run(["nix", "path-info", "-r", *store_paths], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"nix path-info -r failed: {r.stderr.strip()}")
    hashes: set[str] = set()
    for line in r.stdout.splitlines():
        m = STORE_HASH_RE.match(line.strip())
        if m:
            hashes.add(m.group(1))
    return sorted(hashes)


def plan_stale_deletions(
    all_objects: list[tuple[str, datetime.datetime | None]],
    live_narinfo_keys: set[str],
    live_nar_keys: set[str],
    now: datetime.datetime,
    min_age_seconds: int,
) -> tuple[list[str], list[str], int]:
    """Return (stale_narinfos, stale_nars, skipped_recent_count).

    Always returns stale `.narinfo` keys separately from `nar/*` keys so callers
    can delete `.narinfo` before `nar/*` and never expose dangling pointers.
    Objects newer than `min_age_seconds` are skipped to prevent racing against
    concurrent pushes whose `roots/<target>.json` has not been committed yet.
    """
    cutoff = now - datetime.timedelta(seconds=max(0, min_age_seconds))
    stale_narinfos: list[str] = []
    stale_nars: list[str] = []
    skipped_recent = 0
    for k, mtime in all_objects:
        if k == "nix-cache-info" or k.startswith("roots/"):
            continue
        is_narinfo = k.endswith(".narinfo")
        is_nar = k.startswith("nar/")
        if not is_narinfo and not is_nar:
            continue
        if (is_narinfo and k in live_narinfo_keys) or (is_nar and k in live_nar_keys):
            continue
        if min_age_seconds > 0 and mtime is not None and mtime > cutoff:
            skipped_recent += 1
            continue
        if is_narinfo:
            stale_narinfos.append(k)
        else:
            stale_nars.append(k)
    return stale_narinfos, stale_nars, skipped_recent


def main() -> int:
    ap = argparse.ArgumentParser(description="Keep only the latest Nix closures per target in R2.")
    ap.add_argument("--bucket", default=os.environ.get("R2_BUCKET", "amphora-nix-cache"))
    ap.add_argument("--endpoint", default=os.environ.get("R2_ENDPOINT", ""))
    ap.add_argument("--keep-target", required=True, help="Logical target name, e.g. macos-arm64 or android-arm64")
    ap.add_argument("--keep-paths", nargs="*", default=[], help="Top-level /nix/store/... paths whose closure to keep")
    ap.add_argument("--keep-hashes-file", help="Optional newline-separated list of 32-char store hashes")
    ap.add_argument(
        "--min-age-seconds",
        type=int,
        default=3600,
        help="Grace window (seconds) before deleting unreferenced objects to avoid racing concurrent pushes (default: 3600)",
    )
    ap.add_argument("--dry-run", action="store_true", help="Print what would be deleted without modifying R2")
    args = ap.parse_args()

    if not args.endpoint:
        print("error: --endpoint or R2_ENDPOINT is required", file=sys.stderr)
        return 2

    target_hashes = set(resolve_closure_hashes(args.keep_paths))
    if args.keep_hashes_file:
        with open(args.keep_hashes_file, encoding="utf-8") as f:
            for line in f:
                h = line.strip()
                if len(h) == 32:
                    target_hashes.add(h)

    if not target_hashes:
        print("error: resolved 0 store hashes to keep; refusing to wipe bucket", file=sys.stderr)
        return 2

    root_key = f"roots/{args.keep_target}.json"
    root_doc = {
        "target": args.keep_target,
        "updatedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "hashes": sorted(target_hashes),
    }

    if not args.dry_run:
        put_object_json(args.bucket, args.endpoint, root_key, root_doc)
    print(f"Updated root {root_key} with {len(target_hashes)} store hashes (dry_run={args.dry_run}).")

    # Collect union of all target roots so updating one target preserves the latest closure of other targets.
    live_hashes = set(target_hashes)
    root_keys = list_all_keys(args.bucket, args.endpoint, prefix="roots/")
    for rk in root_keys:
        if not rk.endswith(".json") or rk == root_key:
            continue
        raw = get_object_text(args.bucket, args.endpoint, rk)
        if not raw:
            continue
        try:
            doc = json.loads(raw)
            other = doc.get("hashes", [])
            live_hashes.update(h for h in other if isinstance(h, str) and len(h) == 32)
            print(f"Preserving {len(other)} store hashes from sibling root {rk}.")
        except json.JSONDecodeError:
            print(f"warning: skipping malformed root manifest {rk}", file=sys.stderr)

    # Resolve every live .narinfo -> referenced NAR URL(s) concurrently.
    live_narinfo_keys = {f"{h}.narinfo" for h in live_hashes}
    live_nar_keys: set[str] = set()
    missing_narinfo = 0

    def _fetch_narinfo(key: str) -> tuple[str, str | None]:
        return key, get_object_text(args.bucket, args.endpoint, key)

    with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
        for _, body in pool.map(_fetch_narinfo, sorted(live_narinfo_keys)):
            if body is None:
                missing_narinfo += 1
                continue
            for line in body.splitlines():
                if line.startswith("URL:"):
                    nar_rel = line.split(":", 1)[1].strip().lstrip("/")
                    if nar_rel:
                        live_nar_keys.add(nar_rel)

    if missing_narinfo:
        print(f"note: {missing_narinfo} live hashes had no .narinfo in R2 (expected if provided by cache.nixos.org).")

    all_objects = list_all_objects(args.bucket, args.endpoint)
    now = datetime.datetime.now(datetime.timezone.utc)
    stale_narinfos, stale_nars, skipped_recent = plan_stale_deletions(
        all_objects=all_objects,
        live_narinfo_keys=live_narinfo_keys,
        live_nar_keys=live_nar_keys,
        now=now,
        min_age_seconds=args.min_age_seconds,
    )
    stale = stale_narinfos + stale_nars

    print(
        f"Bucket objects: {len(all_objects)} total, {len(live_narinfo_keys)} live narinfos, "
        f"{len(live_nar_keys)} live nars, {len(stale)} stale to delete "
        f"({len(stale_narinfos)} narinfo, {len(stale_nars)} nar; {skipped_recent} recent skipped)."
    )
    if args.dry_run:
        for k in stale[:30]:
            print(f"  [dry-run delete] {k}")
        if len(stale) > 30:
            print(f"  ... and {len(stale) - 30} more")
        return 0

    if stale:
        deleted = 0
        # Always remove .narinfo metadata before underlying nar/* blobs.
        if stale_narinfos:
            deleted += delete_keys(args.bucket, args.endpoint, stale_narinfos)
        if stale_nars:
            deleted += delete_keys(args.bucket, args.endpoint, stale_nars)
        print(f"Deleted {deleted} stale objects from s3://{args.bucket}.")
    else:
        print("Nothing stale to delete.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
