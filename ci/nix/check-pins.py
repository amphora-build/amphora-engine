#!/usr/bin/env python3
"""Validate pins.json schema, hashes, and patch directories."""

from __future__ import annotations

import json
import os
import re
import sys

HEX64 = re.compile(r"^[0-9a-f]{64}$")
HEX40 = re.compile(r"^[0-9a-f]{40}$")
SRI = re.compile(r"^sha256-[A-Za-z0-9+/=]{43,44}$")


def check_node(obj: object, path: str, errors: list[str]) -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            sub = f"{path}.{k}" if path else k
            if k in ("sha256", "srcSha256", "cmakeSha256", "thirdPartySha256"):
                if not isinstance(v, str) or not HEX64.match(v):
                    errors.append(f"{sub}: expected 64-char lowercase hex sha256, got {v!r}")
            elif k == "rev":
                if not isinstance(v, str) or not HEX40.match(v):
                    errors.append(f"{sub}: expected 40-char git commit rev, got {v!r}")
            elif k == "hash":
                if not isinstance(v, str) or not SRI.match(v):
                    errors.append(f"{sub}: expected SRI sha256 hash, got {v!r}")
            else:
                check_node(v, sub, errors)
    elif isinstance(obj, list):
        for i, item in enumerate(obj):
            check_node(item, f"{path}[{i}]", errors)


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else os.getcwd()
    pins_path = os.path.join(root, "pins.json")
    with open(pins_path, encoding="utf-8") as f:
        pins = json.load(f)

    errors: list[str] = []
    for section in ("cache", "toolchains", "common", "macos", "android"):
        if section not in pins:
            errors.append(f"missing top-level section: {section}")

    check_node(pins, "", errors)

    expected_patch_dirs = [
        "patches/common/dxvk",
        "patches/common/vkd3d-proton",
        "patches/android/fex",
        "patches/android/mesa-turnip",
        "patches/android/mesa-wgl",
        "patches/android/mesa-lavapipe",
        "patches/android/fossilize",
        "patches/macos/fex",
        "patches/macos/fossilize",
        "patches/macos/mesa-kosmickrisp",
        "patches/macos/wine",
    ]
    for rel in expected_patch_dirs:
        full = os.path.join(root, rel)
        if not os.path.isdir(full):
            errors.append(f"missing patch directory: {rel}")
            continue
        patches = [fn for fn in os.listdir(full) if fn.endswith(".patch")]
        if not patches:
            errors.append(f"patch directory has no .patch files: {rel}")

    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    print(f"check-pins: PASS ({pins_path})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
