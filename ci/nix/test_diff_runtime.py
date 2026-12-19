#!/usr/bin/env python3
"""Unit tests for ci/nix/diff-runtime.py."""

from __future__ import annotations

import importlib.util
import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

MOD_PATH = Path(__file__).resolve().parent / "diff-runtime.py"
SPEC = importlib.util.spec_from_file_location("diff_runtime", MOD_PATH)
assert SPEC and SPEC.loader
diff_runtime = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = diff_runtime
SPEC.loader.exec_module(diff_runtime)


def make_synthetic_elf64(
    machine: int = 183,
    align: int = 0x4000,
    needed: tuple[str, ...] = ("libc.so",),
    runpath: str | None = None,
    nodelete: bool = False,
) -> bytes:
    """Build a minimal valid little-endian ELF64 with PT_LOAD + PT_DYNAMIC."""
    strtab = bytearray(b"\x00")
    needed_offs = []
    for name in needed:
        needed_offs.append(len(strtab))
        strtab.extend(name.encode("utf-8") + b"\x00")
    runpath_off = None
    if runpath is not None:
        runpath_off = len(strtab)
        strtab.extend(runpath.encode("utf-8") + b"\x00")

    phoff = 64
    phnum = 2
    phentsize = 56
    dyn_off = phoff + phnum * phentsize

    dyn_entries: list[tuple[int, int]] = []
    for off in needed_offs:
        dyn_entries.append((diff_runtime.DT_NEEDED, off))
    if runpath_off is not None:
        dyn_entries.append((diff_runtime.DT_RUNPATH, runpath_off))
    if nodelete:
        dyn_entries.append((diff_runtime.DT_FLAGS_1, diff_runtime.DF_1_NODELETE))

    # Reserve slot for DT_STRTAB + DT_NULL
    dyn_size = (len(dyn_entries) + 2) * 16
    strtab_off = dyn_off + dyn_size
    dyn_entries.append((diff_runtime.DT_STRTAB, strtab_off))
    dyn_entries.append((diff_runtime.DT_NULL, 0))

    dyn_bytes = b"".join(struct.pack("<qQ", tag, val) for tag, val in dyn_entries)
    total_size = strtab_off + len(strtab)

    ehdr = bytearray(64)
    ehdr[0:4] = b"\x7fELF"
    ehdr[4] = 2  # ELFCLASS64
    ehdr[5] = 1  # ELFDATA2LSB
    ehdr[6] = 1
    struct.pack_into("<H", ehdr, 18, machine)
    struct.pack_into("<Q", ehdr, 32, phoff)
    struct.pack_into("<HH", ehdr, 54, phentsize, phnum)

    ph_load = struct.pack("<IIQQQQQQ", diff_runtime.PT_LOAD, 5, 0, 0, 0, total_size, total_size, align)
    ph_dyn = struct.pack("<IIQQQQQQ", diff_runtime.PT_DYNAMIC, 6, dyn_off, dyn_off, dyn_off, dyn_size, dyn_size, 8)
    return bytes(ehdr) + ph_load + ph_dyn + dyn_bytes + bytes(strtab)


def make_synthetic_pe(machine: int = 0xAA64) -> bytes:
    buf = bytearray(0x80)
    buf[0:2] = b"MZ"
    struct.pack_into("<I", buf, 0x3C, 0x40)
    buf[0x40:0x44] = b"PE\x00\x00"
    struct.pack_into("<H", buf, 0x44, machine)
    return bytes(buf)


def write_runtime(root: Path, *, align: int = 0x4000, runpath: str | None = None, nodelete: bool = True, needed: tuple[str, ...] = ("libc.so",)) -> None:
    (root / "lib/wine/aarch64-unix").mkdir(parents=True, exist_ok=True)
    (root / "lib/wine/aarch64-windows").mkdir(parents=True, exist_ok=True)
    (root / "lib/wine/aarch64-unix/wineaaudio.so").write_bytes(
        make_synthetic_elf64(align=align, needed=needed, runpath=runpath, nodelete=nodelete)
    )
    (root / "lib/wine/aarch64-windows/ntdll.dll").write_bytes(make_synthetic_pe(0xAA64))
    manifest = {
        "target": "android-arm64-bionic",
        "abi": "arm64-v8a",
        "minSdk": 30,
        "loader": "lib/wine/aarch64-unix/wine",
        "server": "bin/wineserver",
        "libraryPath": ["lib", "lib/wine/aarch64-unix"],
        "wine": {"commit": "dce50f8c3ee45a82d02249ef1cbbfed77fdb9fc0"},
        "fex": {"commit": "727948a503f1d90fcfb08c4194a18fdeb3f6a6d0"},
        "dxvk": {"commit": "9e57fa0b2c5b495ba1c890017d659935e5f1df65"},
        "vkd3d": {"commit": "30b0eb9bc12dc9f40e1a33a2be8c87cf0846447b"},
        "mesa": {"version": "26.3.1", "vulkanDriver": "lib/libvulkan_freedreno.so", "vulkanWrapper": "lib/libvulkan_wrapper.so"},
    }
    (root / "amphora-runtime.json").write_text(json.dumps(manifest), encoding="utf-8")


class DiffRuntimeTest(unittest.TestCase):
    def test_identical_trees_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            a = Path(tmp) / "base"
            b = Path(tmp) / "cand"
            write_runtime(a)
            write_runtime(b)
            failures = diff_runtime.compare_runtimes(
                diff_runtime.inspect_runtime(a, check_unwind=False),
                diff_runtime.inspect_runtime(b, check_unwind=False),
            )
            self.assertEqual(failures, [])

    def test_catches_rpath_leak_non_16kb_align_libandroid_and_missing_nodelete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            a = Path(tmp) / "base"
            b = Path(tmp) / "cand"
            write_runtime(a)
            write_runtime(
                b,
                align=0x1000,
                runpath="/nix/store/abc-foo/lib:/usr/lib",
                nodelete=False,
                needed=("libc.so", "libandroid.so"),
            )
            failures = diff_runtime.compare_runtimes(
                diff_runtime.inspect_runtime(a, check_unwind=False),
                diff_runtime.inspect_runtime(b, check_unwind=False),
            )
            joined = "\n".join(failures)
            self.assertIn("non-16KB", joined)
            self.assertIn("libandroid.so", joined)
            self.assertIn("/nix/store", joined)
            self.assertIn("DF_1_NODELETE", joined)


if __name__ == "__main__":
    unittest.main()
