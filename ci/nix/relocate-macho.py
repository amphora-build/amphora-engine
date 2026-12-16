#!/usr/bin/env python3
"""De-Nixify and relocate a staged macOS runtime tree into a self-contained bundle.

1. Walks all arm64 Mach-O binaries/dylibs/unixlibs under <root>.
2. Recursively copies any referenced external non-system dylib (e.g. from /nix/store)
   into <root>/lib/ (and symlinks into lib/wine/aarch64-unix/ for Wine SONAME dlopen).
3. Strips all /nix/store, /opt/homebrew, /usr/local LC_RPATH entries.
4. Rewrites LC_ID_DYLIB and LC_LOAD_DYLIB to @rpath/<basename> and adds clean
   relative @loader_path RPATHs pointing to <root>/lib.
5. Re-signs every modified Mach-O (preserving existing entitlements if present,
   or applying ad-hoc signature when no identity is provided).
"""

from __future__ import annotations

import argparse
import os
import shutil
import struct
import subprocess
import sys
import tempfile

MACHO_MAGICS = {
    0xFEEDFACE,
    0xCEFAEDFE,
    0xFEEDFACF,
    0xCFFAEDFE,
    0xCAFEBABE,
    0xBEBAFECA,
}

SYSTEM_PREFIXES = (
    "/usr/lib/",
    "/System/Library/",
)


def is_macho(path: str) -> bool:
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(4)
        return len(hdr) == 4 and struct.unpack(">I", hdr)[0] in MACHO_MAGICS
    except OSError:
        return False


def get_dylibs(path: str) -> tuple[str | None, list[str]]:
    r = subprocess.run(["/usr/bin/otool", "-D", path], capture_output=True, text=True, check=True)
    id_lines = [ln.strip() for ln in r.stdout.splitlines()[1:] if ln.strip()]
    dylib_id = id_lines[0] if id_lines else None

    r2 = subprocess.run(["/usr/bin/otool", "-L", path], capture_output=True, text=True, check=True)
    deps: list[str] = []
    for line in r2.stdout.splitlines()[1:]:
        dep = line.strip().split(" (", 1)[0].strip()
        if dep and dep != dylib_id:
            deps.append(dep)
    return dylib_id, deps


def get_rpaths(path: str) -> list[str]:
    r = subprocess.run(["/usr/bin/otool", "-l", path], capture_output=True, text=True, check=True)
    rpaths: list[str] = []
    lines = r.stdout.splitlines()
    for i, line in enumerate(lines):
        if "cmd LC_RPATH" in line:
            for nxt in lines[i + 1 : i + 5]:
                s = nxt.strip()
                if s.startswith("path "):
                    rpaths.append(s[5:].split(" (offset", 1)[0].strip())
                    break
    return rpaths


def resolve_dep(dep: str, parent_path: str, search_dirs: list[str]) -> str | None:
    if os.path.isabs(dep) and os.path.exists(dep):
        return os.path.realpath(dep)
    if dep.startswith("@loader_path/"):
        cand = os.path.join(os.path.dirname(parent_path), dep[len("@loader_path/") :])
        if os.path.exists(cand):
            return os.path.realpath(cand)
    if dep.startswith("@rpath/"):
        tail = dep[len("@rpath/") :]
        for rp in get_rpaths(parent_path):
            if rp.startswith("@loader_path"):
                base = os.path.join(os.path.dirname(parent_path), rp[len("@loader_path") :].lstrip("/"))
            else:
                base = rp
            cand = os.path.join(base, tail)
            if os.path.exists(cand):
                return os.path.realpath(cand)
        for sd in search_dirs:
            cand = os.path.join(sd, tail)
            if os.path.exists(cand):
                return os.path.realpath(cand)
    return None


def main() -> int:
    ap = argparse.ArgumentParser(description="Relocate staged macOS runtime Mach-O files.")
    ap.add_argument("root", help="Staged runtime root directory")
    ap.add_argument("--identity", default="-", help="codesign identity (default: ad-hoc '-')")
    ap.add_argument("--search-dir", action="append", default=[], help="Extra dirs to resolve @rpath dylibs")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    lib_dir = os.path.join(root, "lib")
    os.makedirs(lib_dir, exist_ok=True)

    # Phase 1: discover and bundle all transitive external dylibs into <root>/lib
    queue: list[str] = []
    seen_files: set[str] = set()
    bundled_names: dict[str, str] = {}

    for dirpath, _, filenames in os.walk(root):
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            if is_macho(full):
                queue.append(full)

    while queue:
        cur = queue.pop(0)
        real_cur = os.path.realpath(cur)
        if real_cur in seen_files:
            continue
        seen_files.add(real_cur)

        _, deps = get_dylibs(cur)
        for dep in deps:
            if dep.startswith(SYSTEM_PREFIXES):
                continue
            if dep.startswith(("@loader_path/", "@executable_path/")):
                continue
            resolved = resolve_dep(dep, cur, [lib_dir, *args.search_dir])
            if resolved is None:
                continue
            if resolved.startswith(root + os.sep):
                continue
            base = os.path.basename(dep)
            dst = os.path.join(lib_dir, base)
            if not os.path.exists(dst):
                shutil.copy2(resolved, dst)
                os.chmod(dst, 0o755)
                bundled_names[base] = dst
                queue.append(dst)

    # Phase 2: rewrite LC_ID_DYLIB, LC_LOAD_DYLIB, LC_RPATH on every Mach-O in <root>
    macho_files: list[str] = []
    for dirpath, _, filenames in os.walk(root):
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            if is_macho(full):
                macho_files.append(full)

    for path in macho_files:
        os.chmod(path, os.stat(path).st_mode | 0o200)
        dylib_id, deps = get_dylibs(path)
        rpaths = get_rpaths(path)
        cmd: list[str] = ["/usr/bin/install_name_tool"]
        changed = False

        if dylib_id and not dylib_id.startswith("@rpath/"):
            cmd += ["-id", f"@rpath/{os.path.basename(path)}"]
            changed = True

        for dep in deps:
            if dep.startswith(SYSTEM_PREFIXES):
                continue
            if dep.startswith("@rpath/"):
                continue
            if dep.startswith("@loader_path/"):
                continue
            cmd += ["-change", dep, f"@rpath/{os.path.basename(dep)}"]
            changed = True

        rel_to_lib = os.path.relpath(lib_dir, os.path.dirname(path))
        desired_rpath = "@loader_path" if rel_to_lib == "." else f"@loader_path/{rel_to_lib}"

        for rp in rpaths:
            if rp.startswith(("/nix/store", "/opt/homebrew", "/usr/local", "/Users/", "/tmp/")):
                cmd += ["-delete_rpath", rp]
                changed = True

        if desired_rpath not in rpaths:
            cmd += ["-add_rpath", desired_rpath]
            changed = True

        if changed:
            cmd.append(path)
            r = subprocess.run(cmd, capture_output=True, text=True)
            if r.returncode != 0:
                print(f"error relocating {path}: {r.stderr.strip()}", file=sys.stderr)
                return 1

        # Preserve existing entitlements if the binary already had any.
        # Use `--xml` and write the temp plist outside the staged tree so we
        # never leave stray files inside an `.app` bundle during signing.
        ent_r = subprocess.run(
            ["/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", path],
            capture_output=True,
        )
        cs_cmd = ["/usr/bin/codesign", "-f", "-s", args.identity]
        ent_tmp = None
        xml_idx = ent_r.stdout.find(b"<?xml")
        if ent_r.returncode == 0 and xml_idx != -1 and b"<plist" in ent_r.stdout[xml_idx:]:
            with tempfile.NamedTemporaryFile(prefix="amphora-ent-", suffix=".plist", delete=False) as ef:
                ef.write(ent_r.stdout[xml_idx:])
                ent_tmp = ef.name
            cs_cmd += ["--entitlements", ent_tmp]
        cs_cmd.append(path)
        try:
            cs_res = subprocess.run(cs_cmd, capture_output=True, text=True)
            if cs_res.returncode != 0:
                print(f"error signing {path}: {cs_res.stderr.strip()}", file=sys.stderr)
                return 1
        finally:
            if ent_tmp and os.path.exists(ent_tmp):
                os.unlink(ent_tmp)

    print(f"relocate-macho: bundled {len(bundled_names)} external dylib(s), relocated & signed {len(macho_files)} Mach-O files.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
