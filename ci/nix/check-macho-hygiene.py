#!/usr/bin/env python3
"""Enforce Mach-O self-containment hygiene on a staged macOS Amphora runtime.

Fails if ANY arm64 Mach-O binary, dylib, or Wine unixlib (.so):
  1. References /opt/homebrew, /usr/local, or /nix/store in LC_LOAD_DYLIB,
     LC_ID_DYLIB, or LC_RPATH.
  2. Fails `codesign --verify` (unsigned arm64 Mach-O is SIGKILLed on Apple Silicon).
  3. References a non-system absolute path outside /usr/lib and /System/Library.
"""

from __future__ import annotations

import argparse
import os
import struct
import subprocess
import sys

MACHO_MAGICS = {
    0xFEEDFACE,
    0xCEFAEDFE,
    0xFEEDFACF,
    0xCFFAEDFE,
    0xCAFEBABE,
    0xBEBAFECA,
}

ALLOWED_ABS_PREFIXES = (
    "/usr/lib/",
    "/System/Library/",
    "@rpath/",
    "@loader_path/",
    "@executable_path/",
)

FORBIDDEN_PREFIXES = (
    "/opt/homebrew",
    "/usr/local",
    "/nix/store",
    "/Users/",
    "/tmp/",
    "/private/tmp/",
)


def is_macho(path: str) -> bool:
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(4)
        if len(hdr) < 4:
            return False
        magic = struct.unpack(">I", hdr)[0]
        return magic in MACHO_MAGICS
    except OSError:
        return False


def check_binary(path: str, rel: str, verify_sign: bool) -> list[str]:
    errs: list[str] = []

    otool_l = subprocess.run(["/usr/bin/otool", "-L", path], capture_output=True, text=True)
    if otool_l.returncode != 0:
        errs.append(f"{rel}: otool -L failed: {otool_l.stderr.strip()}")
        return errs

    for line in otool_l.stdout.splitlines()[1:]:
        dep = line.strip().split(" (", 1)[0].strip()
        if not dep:
            continue
        if any(dep.startswith(bad) for bad in FORBIDDEN_PREFIXES):
            errs.append(f"{rel}: forbidden LC_LOAD_DYLIB/LC_ID_DYLIB: {dep}")
        elif dep.startswith("/") and not dep.startswith(ALLOWED_ABS_PREFIXES):
            errs.append(f"{rel}: non-system absolute dylib path: {dep}")

    otool_lc = subprocess.run(["/usr/bin/otool", "-l", path], capture_output=True, text=True)
    if otool_lc.returncode == 0:
        lines = otool_lc.stdout.splitlines()
        for i, line in enumerate(lines):
            if "cmd LC_RPATH" in line:
                for nxt in lines[i + 1 : i + 5]:
                    s = nxt.strip()
                    if s.startswith("path "):
                        rpath = s[5:].split(" (offset", 1)[0].strip()
                        if any(rpath.startswith(bad) for bad in FORBIDDEN_PREFIXES):
                            errs.append(f"{rel}: forbidden LC_RPATH: {rpath}")
                        break

    if verify_sign:
        cs = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", path], capture_output=True, text=True)
        if cs.returncode != 0:
            errs.append(f"{rel}: invalid code signature: {cs.stderr.strip()}")

    return errs


def main() -> int:
    ap = argparse.ArgumentParser(description="Check staged macOS runtime for Mach-O hygiene.")
    ap.add_argument("root", help="Path to staged macOS runtime directory")
    ap.add_argument("--no-codesign", action="store_true", help="Skip codesign verification")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    checked = 0
    errors: list[str] = []

    for dirpath, _, filenames in os.walk(root):
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            if not is_macho(full):
                continue
            checked += 1
            rel = os.path.relpath(full, root)
            errors.extend(check_binary(full, rel, verify_sign=not args.no_codesign))

    print(f"check-macho-hygiene: scanned {checked} Mach-O files under {root}")
    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        print(f"check-macho-hygiene: {len(errors)} violation(s)", file=sys.stderr)
        return 1

    print("check-macho-hygiene: PASS (0 forbidden paths, all signed)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
