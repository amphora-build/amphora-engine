#!/usr/bin/env python3
"""Verify that every ARM64EC stp(x29, x30) prologue in the given PE DLLs is
covered by CHPE ExtraRFETable unwind metadata.

Catches LLD `--gc-sections` / strip regressions that leave ExtraRFETable
non-empty while dropping `.pdata` entries for COMDAT entry/exit thunks.
"""

import bisect
import struct
import sys


def rva_to_off(sections, rva):
    for va, vsize, raw_size, raw_ptr in sections:
        if va <= rva < va + max(vsize, raw_size):
            off = raw_ptr + (rva - va)
            return off if off < raw_ptr + raw_size else None
    return None


def check_pe(path):
    with open(path, "rb") as f:
        data = f.read()

    if len(data) < 0x40 or data[:2] != b"MZ":
        return (0, 0, "not a PE file")
    e_lfanew = struct.unpack_from("<I", data, 0x3C)[0]
    if data[e_lfanew : e_lfanew + 4] != b"PE\0\0":
        return (0, 0, "missing PE signature")

    coff = e_lfanew + 4
    _machine, nsec, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", data, coff)
    opt = coff + 20
    magic = struct.unpack_from("<H", data, opt)[0]
    if magic != 0x20B:
        return (0, 0, f"not PE32+ ({magic:#x})")

    image_base = struct.unpack_from("<Q", data, opt + 24)[0]
    dd_off = opt + 112
    lc_rva, _lc_size = struct.unpack_from("<II", data, dd_off + 10 * 8)

    sections = []
    sec_off = opt + opt_size
    for i in range(nsec):
        s = sec_off + i * 40
        vsize, va, raw_size, raw_ptr = struct.unpack_from("<IIII", data, s + 8)
        sections.append((va, vsize, raw_size, raw_ptr))

    if not lc_rva:
        return (0, 0, "missing LoadConfig directory")
    lc_file = rva_to_off(sections, lc_rva)
    if lc_file is None or lc_file + 0xD0 > len(data):
        return (0, 0, "invalid LoadConfig RVA")

    chpe_va = struct.unpack_from("<Q", data, lc_file + 0xC8)[0]
    if not chpe_va:
        return (0, 0, "missing CHPEMetadataPointer")
    chpe_file = rva_to_off(sections, chpe_va - image_base)
    if chpe_file is None or chpe_file + 0x48 > len(data):
        return (0, 0, "invalid CHPE metadata RVA")

    _ver, cmap_rva, cmap_cnt = struct.unpack_from("<III", data, chpe_file)
    rfe_rva, rfe_size = struct.unpack_from("<II", data, chpe_file + 0x40)
    if not rfe_rva or not rfe_size:
        return (0, 0, f"empty ExtraRFETable (rva={rfe_rva:#x}, size={rfe_size})")

    rfe_file = rva_to_off(sections, rfe_rva)
    if rfe_file is None:
        return (0, 0, "invalid ExtraRFETable RVA")

    ranges = []
    for i in range(0, rfe_size, 8):
        begin, unwind = struct.unpack_from("<II", data, rfe_file + i)
        if begin == 0 and unwind == 0:
            continue
        if unwind & 3:
            flen = ((unwind >> 2) & 0x7FF) * 4
        else:
            uoff = rva_to_off(sections, unwind)
            if uoff is None or uoff + 4 > len(data):
                continue
            hdr = struct.unpack_from("<I", data, uoff)[0]
            flen = (hdr & 0x3FFFF) * 4
        if flen > 0:
            ranges.append((begin, begin + flen))
    if not ranges:
        return (0, 0, "ExtraRFETable decoded 0 ranges")

    ranges.sort()
    starts = [r[0] for r in ranges]

    def covered(rva):
        idx = bisect.bisect_right(starts, rva) - 1
        while idx >= 0 and ranges[idx][0] <= rva:
            if rva < ranges[idx][1]:
                return True
            idx -= 1
            if idx >= 0 and rva - ranges[idx][0] > 0x100000:
                break
        return False

    cmap_file = rva_to_off(sections, cmap_rva)
    if cmap_file is None:
        return (0, 0, "invalid CodeMap RVA")

    total_stp = 0
    uncovered = []
    for i in range(cmap_cnt):
        addr_t, length = struct.unpack_from("<II", data, cmap_file + i * 8)
        if (addr_t & 3) != 1:  # 1 == ARM64EC
            continue
        rva = addr_t & ~3
        off = rva_to_off(sections, rva)
        if off is None:
            continue
        for pos in range(0, length, 4):
            if off + pos + 4 > len(data):
                break
            insn = struct.unpack_from("<I", data, off + pos)[0]
            # stp x29, x30, [sp, #-imm]! (0xa9807bfd) / stp x29, x30, [sp, #imm] (0xa9007bfd)
            if (insn & 0xFFC07FFF) in (0xA9807BFD, 0xA9007BFD):
                total_stp += 1
                if not covered(rva + pos):
                    uncovered.append(rva + pos)

    if total_stp == 0:
        return (0, 0, "found 0 ARM64EC stp(x29, x30) prologues")
    return (total_stp, len(uncovered), f"rfe={len(ranges)}" + (
        f" sample={[hex(x) for x in uncovered[:5]]}" if uncovered else ""
    ))


def main():
    if len(sys.argv) < 2:
        print(f"usage: {sys.argv[0]} <arm64ec.dll> [...]", file=sys.stderr)
        return 2
    failed = 0
    for path in sys.argv[1:]:
        total, uncov, detail = check_pe(path)
        if total == 0 or uncov > 0:
            print(f"FAIL {path}: stp={total} uncovered={uncov} ({detail})", file=sys.stderr)
            failed += 1
        else:
            print(f"OK   {path}: stp={total} uncovered=0 ({detail})")
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
