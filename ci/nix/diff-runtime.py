#!/usr/bin/env python3
"""Structural equivalence gate comparing two Amphora Android runtime archives/trees.

Compares a baseline runtime (e.g., BuildStream release) against a candidate runtime
(e.g., Nix build) across:
  1. File inventory (added/removed paths and regular-vs-symlink kind mismatches)
  2. `amphora-runtime.json` semantic fields (format, abi, minSdk, loader/server, pins)
  3. ELF64 binary invariants (AArch64, 16 KB PT_LOAD p_align, DT_NEEDED parity,
     zero `libandroid.so`, zero `/nix/store` or `/usr/lib` RUNPATH/RPATH,
     `DF_1_NODELETE` preserved on `wineaaudio.so` and any baseline NODELETE ELF)
  4. PE32/PE32+ header parity (`MZ`/`PE`, Machine) + 100% ARM64EC `ExtraRFETable`
     unwind coverage on all core graphics & FEX DLLs via `check-arm64ec-unwind.py`.

Zero external tools required (pure Python stdlib).
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import struct
import sys
import tarfile
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

EM_AARCH64 = 183
PT_LOAD = 1
PT_DYNAMIC = 2
DT_NULL = 0
DT_NEEDED = 1
DT_STRTAB = 5
DT_RPATH = 15
DT_RUNPATH = 29
DT_FLAGS_1 = 0x6FFFFFFB
DF_1_NODELETE = 0x00000008

CORE_ARM64EC_DLLS = (
    "lib/wine/aarch64-windows/libarm64ecfex.dll",
    "lib/wine/dxvk/aarch64-windows/d3d8.dll",
    "lib/wine/dxvk/aarch64-windows/d3d9.dll",
    "lib/wine/dxvk/aarch64-windows/d3d10core.dll",
    "lib/wine/dxvk/aarch64-windows/d3d11.dll",
    "lib/wine/dxvk/aarch64-windows/dxgi.dll",
    "lib/wine/vkd3d-proton/aarch64-windows/d3d12.dll",
    "lib/wine/vkd3d-proton/aarch64-windows/d3d12core.dll",
    "lib/wine/mesa-wgl/aarch64-windows/libgallium_wgl.dll",
    "lib/wine/mesa-wgl/aarch64-windows/opengl32.dll",
)

FORBIDDEN_RPATH_PREFIXES = ("/nix/store", "/opt/homebrew", "/usr/lib")


@dataclass
class ElfInfo:
    machine: int
    load_aligns: list[int]
    needed: set[str]
    rpaths: list[str]
    flags_1: int


@dataclass
class PeInfo:
    machine: int
    size: int


@dataclass
class TreeSummary:
    files: dict[str, str] = field(default_factory=dict)  # rel -> "file" | "symlink:<target>"
    manifest: dict[str, Any] | None = None
    elfs: dict[str, ElfInfo] = field(default_factory=dict)
    pes: dict[str, PeInfo] = field(default_factory=dict)
    errors: list[str] = field(default_factory=list)


def _load_unwind_checker() -> Any:
    mod_path = Path(__file__).resolve().parents[2] / "scripts" / "check-arm64ec-unwind.py"
    spec = importlib.util.spec_from_file_location("check_arm64ec_unwind", mod_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {mod_path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def parse_elf64(data: bytes) -> ElfInfo | None:
    if len(data) < 64 or data[:4] != b"\x7fELF":
        return None
    ei_class, ei_data = data[4], data[5]
    if ei_class != 2 or ei_data != 1:  # ELF64 little-endian
        return ElfInfo(machine=-1, load_aligns=[], needed=set(), rpaths=[], flags_1=0)
    e_machine = struct.unpack_from("<H", data, 18)[0]
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 54)

    loads: list[tuple[int, int, int]] = []  # (vaddr, filesz, offset)
    load_aligns: list[int] = []
    dyn_off: int | None = None
    dyn_size = 0

    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        if off + 56 > len(data):
            break
        p_type, _p_flags, p_offset, p_vaddr, _p_paddr, p_filesz, _p_memsz, p_align = struct.unpack_from(
            "<IIQQQQQQ", data, off
        )
        if p_type == PT_LOAD:
            loads.append((p_vaddr, p_filesz, p_offset))
            load_aligns.append(p_align)
        elif p_type == PT_DYNAMIC:
            dyn_off = p_offset
            dyn_size = p_filesz

    def vaddr_to_off(vaddr: int) -> int | None:
        for va, fsz, foff in loads:
            if va <= vaddr < va + fsz:
                return foff + (vaddr - va)
        return None

    needed_offsets: list[int] = []
    rpath_offsets: list[int] = []
    strtab_vaddr: int | None = None
    flags_1 = 0

    if dyn_off is not None and dyn_off + dyn_size <= len(data):
        pos = dyn_off
        end = dyn_off + dyn_size
        while pos + 16 <= end:
            d_tag, d_val = struct.unpack_from("<qQ", data, pos)
            pos += 16
            if d_tag == DT_NULL:
                break
            if d_tag == DT_NEEDED:
                needed_offsets.append(d_val)
            elif d_tag == DT_STRTAB:
                strtab_vaddr = d_val
            elif d_tag in (DT_RPATH, DT_RUNPATH):
                rpath_offsets.append(d_val)
            elif d_tag == DT_FLAGS_1:
                flags_1 = d_val

    def read_cstr(str_off: int) -> str | None:
        if strtab_vaddr is None:
            return None
        base = vaddr_to_off(strtab_vaddr)
        if base is None:
            return None
        start = base + str_off
        if start < 0 or start >= len(data):
            return None
        nul = data.find(b"\x00", start)
        if nul < 0:
            return None
        return data[start:nul].decode("utf-8", errors="replace")

    needed = {s for off in needed_offsets if (s := read_cstr(off))}
    rpaths = [s for off in rpath_offsets if (s := read_cstr(off))]
    return ElfInfo(machine=e_machine, load_aligns=load_aligns, needed=needed, rpaths=rpaths, flags_1=flags_1)


def parse_pe(data: bytes) -> PeInfo | None:
    if len(data) < 0x40 or data[:2] != b"MZ":
        return None
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if e_lfanew + 6 > len(data) or data[e_lfanew : e_lfanew + 4] != b"PE\0\0":
        return None
    machine = struct.unpack_from("<H", data, e_lfanew + 4)[0]
    return PeInfo(machine=machine, size=len(data))


def _scan_dir(root: Path, check_unwind: bool) -> TreeSummary:
    summary = TreeSummary()
    unwind_mod = _load_unwind_checker() if check_unwind else None

    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        filenames.sort()
        for fn in filenames:
            full = Path(dirpath) / fn
            rel = full.relative_to(root).as_posix()
            if full.is_symlink():
                summary.files[rel] = f"symlink:{os.readlink(full)}"
                continue
            summary.files[rel] = "file"
            if rel == "amphora-runtime.json":
                try:
                    summary.manifest = json.loads(full.read_text(encoding="utf-8"))
                except Exception as exc:
                    summary.errors.append(f"invalid amphora-runtime.json: {exc}")
                continue
            try:
                data = full.read_bytes()
            except OSError as exc:
                summary.errors.append(f"unreadable file {rel}: {exc}")
                continue
            if data[:4] == b"\x7fELF":
                elf = parse_elf64(data)
                if elf is not None:
                    summary.elfs[rel] = elf
            elif rel.startswith("lib/wine/") and ("-windows/" in rel) and rel.endswith((".dll", ".exe", ".drv", ".cpl", ".ocx", ".sys")):
                pe = parse_pe(data)
                if pe is None:
                    summary.errors.append(f"{rel}: invalid PE header")
                else:
                    summary.pes[rel] = pe

    if unwind_mod is not None:
        for dll_rel in CORE_ARM64EC_DLLS:
            dll_path = root / dll_rel
            if not dll_path.is_file():
                continue
            total, uncov, detail = unwind_mod.check_pe(str(dll_path))
            if total == 0 or uncov > 0:
                summary.errors.append(f"{dll_rel}: ARM64EC ExtraRFETable check failed (stp={total} uncovered={uncov} {detail})")

    return summary


def inspect_runtime(path: Path, check_unwind: bool = True) -> TreeSummary:
    if path.is_dir():
        return _scan_dir(path, check_unwind=check_unwind)
    with tempfile.TemporaryDirectory(prefix="amphora-diff-") as tmp:
        tmp_path = Path(tmp)
        with tarfile.open(path, "r:*") as tf:
            for member in tf.getmembers():
                # Reject path traversal in untrusted archives.
                norm = os.path.normpath(member.name)
                if norm.startswith("..") or os.path.isabs(norm):
                    raise ValueError(f"unsafe tar entry: {member.name}")
            tf.extractall(tmp_path)
        return _scan_dir(tmp_path, check_unwind=check_unwind)


def _get_nested(d: dict[str, Any] | None, path: str) -> Any:
    cur: Any = d
    for part in path.split("."):
        if not isinstance(cur, dict):
            return None
        cur = cur.get(part)
    return cur


def compare_runtimes(base: TreeSummary, cand: TreeSummary) -> list[str]:
    failures: list[str] = []
    for err in base.errors:
        failures.append(f"[baseline] {err}")
    for err in cand.errors:
        failures.append(f"[candidate] {err}")

    # 1. File inventory parity
    base_keys = set(base.files)
    cand_keys = set(cand.files)
    missing = sorted(base_keys - cand_keys)
    extra = sorted(cand_keys - base_keys)
    if missing:
        failures.append(f"missing {len(missing)} file(s) vs baseline: {missing[:10]}")
    if extra:
        failures.append(f"extra {len(extra)} file(s) vs baseline: {extra[:10]}")
    for rel in sorted(base_keys & cand_keys):
        if base.files[rel] != cand.files[rel]:
            failures.append(f"entry kind mismatch for {rel}: baseline={base.files[rel]} candidate={cand.files[rel]}")

    # 2. Manifest semantic parity
    if base.manifest is None or cand.manifest is None:
        failures.append("missing amphora-runtime.json in baseline or candidate")
    else:
        for field_path in (
            "format",
            "abi",
            "minSdk",
            "loader",
            "server",
            "libraryPath",
            "wine.commit",
            "fex.commit",
            "dxvk.commit",
            "vkd3d.commit",
            "mesa.version",
            "mesa.vulkanDriver",
            "mesa.vulkanWrapper",
        ):
            bv = _get_nested(base.manifest, field_path)
            cv = _get_nested(cand.manifest, field_path)
            if bv != cv:
                failures.append(f"manifest.{field_path} mismatch: baseline={bv!r} candidate={cv!r}")

    # 3. ELF64 invariants + baseline parity
    for rel, celf in sorted(cand.elfs.items()):
        if celf.machine != EM_AARCH64:
            failures.append(f"ELF {rel}: expected EM_AARCH64 (183), got {celf.machine}")
        bad_aligns = [a for a in celf.load_aligns if a != 0x4000]
        if bad_aligns:
            failures.append(f"ELF {rel}: non-16KB PT_LOAD alignment {[hex(a) for a in bad_aligns]}")
        if "libandroid.so" in celf.needed:
            failures.append(f"ELF {rel}: forbidden DT_NEEDED libandroid.so (H6)")
        for rp in celf.rpaths:
            for entry in rp.split(":"):
                if any(entry.startswith(p) for p in FORBIDDEN_RPATH_PREFIXES):
                    failures.append(f"ELF {rel}: forbidden RUNPATH/RPATH {entry!r}")
        if rel.endswith("/wineaaudio.so") and not (celf.flags_1 & DF_1_NODELETE):
            failures.append(f"ELF {rel}: missing DF_1_NODELETE")

        belf = base.elfs.get(rel)
        if belf is not None:
            if belf.needed != celf.needed:
                failures.append(
                    f"ELF {rel}: DT_NEEDED diff baseline={sorted(belf.needed)} candidate={sorted(celf.needed)}"
                )
            if (belf.flags_1 & DF_1_NODELETE) and not (celf.flags_1 & DF_1_NODELETE):
                failures.append(f"ELF {rel}: lost DF_1_NODELETE vs baseline")

    # 4. PE32/PE32+ machine parity
    for rel in sorted(set(base.pes) & set(cand.pes)):
        if base.pes[rel].machine != cand.pes[rel].machine:
            failures.append(
                f"PE {rel}: Machine mismatch baseline={base.pes[rel].machine:#x} candidate={cand.pes[rel].machine:#x}"
            )

    return failures


def main() -> int:
    ap = argparse.ArgumentParser(description="Structural equivalence gate for Amphora Android runtimes.")
    ap.add_argument("baseline", type=Path, help="Baseline runtime .tar.xz or unpacked directory")
    ap.add_argument("candidate", type=Path, help="Candidate runtime .tar.xz or unpacked directory")
    ap.add_argument("--skip-unwind", action="store_true", help="Skip ARM64EC ExtraRFETable check (tests only)")
    args = ap.parse_args()

    base = inspect_runtime(args.baseline, check_unwind=not args.skip_unwind)
    cand = inspect_runtime(args.candidate, check_unwind=not args.skip_unwind)
    failures = compare_runtimes(base, cand)

    print(
        f"diff-runtime: baseline={len(base.files)} files ({len(base.elfs)} ELFs, {len(base.pes)} PEs), "
        f"candidate={len(cand.files)} files ({len(cand.elfs)} ELFs, {len(cand.pes)} PEs)"
    )
    if failures:
        for f in failures:
            print(f"FAIL: {f}", file=sys.stderr)
        return 1
    print("diff-runtime: PASS (structurally equivalent)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
