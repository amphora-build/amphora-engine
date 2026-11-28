#!/usr/bin/env python3
"""Build Proton-compatible core Western TTF aliases from Liberation Fonts.

Rewrites OpenType `name` table entries (Family, Full, PostScript) to match
Valve Proton's Makefile.in rules, and attaches Proton's 94-byte VDMX table
(from fonts/patches/LiberationMono-Regular.patch) to cour.ttf.
"""
from __future__ import annotations

import sys
from pathlib import Path

from fontTools.ttLib import TTFont, newTable

# Exact 94-byte VDMX table from ValveSoftware/Proton
# fonts/patches/LiberationMono-Regular.patch (version 0, 1 ratio 1:1,
# 13 entries for yPelHeight 8..20).
COUR_VDMX = bytes.fromhex(
    "00000001000101010101000c000d0814"
    "00080006fffe00090009fffd000a0009"
    "fffd000b000bfffd000c000cfffd000d"
    "000cfffc000e000dfffc000f000dfffc"
    "0010000efffc0011000ffffb0012000f"
    "fffb00130010fffb00140011fffb"
)

# (source TTF, output filename, PostScript name, family name, full name, add VDMX)
SPECS = (
    ("LiberationSans-Regular.ttf", "arial.ttf", "Arial", "Arial", "Arial", False),
    ("LiberationSans-Bold.ttf", "arialbd.ttf", "Arial-Bold", "Arial", "Arial Bold", False),
    ("LiberationSerif-Regular.ttf", "times.ttf", "TimesNewRoman", "Times New Roman", "Times New Roman", False),
    ("LiberationSerif-Regular.ttf", "georgia.ttf", "Georgia", "Georgia", "Georgia", False),
    ("LiberationMono-Regular.ttf", "cour.ttf", "CourierNew", "Courier New", "Courier New", True),
    ("LiberationMono-Bold.ttf", "courbd.ttf", "CourierNewPS-BoldMT", "Courier New", "Courier New Bold", False),
)


def rewrite_font(src: Path, dst: Path, ps: str, family: str, full: str, add_vdmx: bool) -> None:
    font = TTFont(src, recalcTimestamp=False)
    name = font["name"]
    replacements = {1: family, 4: full, 6: ps}
    targets: list[tuple[int, int, int, int]] = []
    for rec in list(name.names):
        if rec.nameID in (16, 17):
            name.names.remove(rec)
        elif rec.nameID in replacements:
            targets.append((rec.nameID, rec.platformID, rec.platEncID, rec.langID))
    for name_id, plat_id, enc_id, lang_id in targets:
        name.setName(replacements[name_id], name_id, plat_id, enc_id, lang_id)

    if add_vdmx:
        vdmx = newTable("VDMX")
        vdmx.decompile(COUR_VDMX, font)
        font["VDMX"] = vdmx

    font.save(dst)
    font.close()

    # Verify the written font can be parsed back with the expected Windows names.
    check = TTFont(dst, recalcTimestamp=False)
    try:
        cname = check["name"]
        for name_id, expected in replacements.items():
            got = cname.getName(name_id, 3, 1, 0x0409)
            if got is None or got.toUnicode() != expected:
                raise RuntimeError(f"{dst.name}: nameID {name_id} mismatch: got {got!r}, expected {expected!r}")
        if add_vdmx and "VDMX" not in check:
            raise RuntimeError(f"{dst.name}: missing VDMX table")
    finally:
        check.close()


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(f"usage: {argv[0]} <src-dir> <dst-dir>", file=sys.stderr)
        return 2
    src_dir = Path(argv[1])
    dst_dir = Path(argv[2])
    dst_dir.mkdir(parents=True, exist_ok=True)

    for src_name, dst_name, ps, family, full, add_vdmx in SPECS:
        src = src_dir / src_name
        if not src.is_file():
            raise FileNotFoundError(f"missing source font: {src}")
        dst = dst_dir / dst_name
        rewrite_font(src, dst, ps, family, full, add_vdmx)
        print(f"fonts: {dst_name} <- {src_name} ({family} / {full} / {ps})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
