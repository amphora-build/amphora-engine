#!/usr/bin/env python3
"""Convert Noto Sans CJK static OTC (CFF) to a shared-glyf TrueType TTC.

Wine's FreeType/GDI font loader has inconsistent metrics and rendering on
Android devices whose /system/fonts/NotoSansCJK-Regular.ttc is a variable font
(default weight 100) or CFF2, or varies across OEM ROMs.

Because all 10 faces in Google's static NotoSansCJK-Regular.ttc (5 Sans +
5 Mono for JP/KR/SC/TC/HK) share a single CFF outline table and hmtx/hhea
metrics (Mono selects half-width Latin glyphs via cmap), we convert the shared
CFF outlines to TrueType quadratic curves (cu2qu) once and share the resulting
glyf/loca/maxp/hmtx/post/hhea tables across all 10 faces in a single TTC.

The original OpenType `name` tables and `head.fontRevision` (2.004) are
preserved verbatim so C:\\windows\\Fonts\\NotoSansCJK-Regular.ttc deterministically
wins Wine's full-name deduplication over /system/fonts/NotoSansCJK-Regular.ttc.
"""
from __future__ import annotations

import sys
from pathlib import Path

from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont, newTable
from fontTools.ttLib.tables.DefaultTable import DefaultTable
from fontTools.ttLib.ttCollection import TTCollection

EXPECTED_FULL_NAMES = (
    "Noto Sans CJK JP",
    "Noto Sans CJK KR",
    "Noto Sans CJK SC",
    "Noto Sans CJK TC",
    "Noto Sans CJK HK",
    "Noto Sans Mono CJK JP",
    "Noto Sans Mono CJK KR",
    "Noto Sans Mono CJK SC",
    "Noto Sans Mono CJK TC",
    "Noto Sans Mono CJK HK",
)

SHARED_OUTLINE_TABLES = ("glyf", "loca", "maxp", "hmtx", "post", "hhea")
CU2QU_MAX_ERR = 1.0
# Match Windows Microsoft YaHei vertical line-height ratio (2167/2048 = 1.058,
# 536/2048 = 0.262 -> 1.320x em) on Noto Sans CJK's 1000 UPM. Stock Noto's
# 1160+288 = 1.448x em makes GDI tmHeight overflow tight Win32 single-line
# controls sized for YaHei (e.g. 17pt -> 34px > 31px, 22pt -> 42px > 41px).
WIN_ASCENT = 1058
WIN_DESCENT = 262


def convert_shared_outlines(src: Path) -> tuple[list[str], dict[str, bytes], int]:
    """Convert face 0's CFF outlines to TrueType and return compiled shared tables."""
    font = TTFont(src, fontNumber=0, recalcTimestamp=False)
    try:
        order = font.getGlyphOrder()
        glyph_set = font.getGlyphSet()
        quad_glyphs = {}
        for name in order:
            pen = TTGlyphPen(glyph_set)
            glyph_set[name].draw(Cu2QuPen(pen, CU2QU_MAX_ERR, reverse_direction=True))
            quad_glyphs[name] = pen.glyph()

        font["loca"] = newTable("loca")
        glyf = font["glyf"] = newTable("glyf")
        glyf.glyphOrder = order
        glyf.glyphs = quad_glyphs
        del font["CFF "]
        if "VORG" in font:
            del font["VORG"]

        # Compile glyf first so glyph bounding boxes (xMin) are populated.
        glyf.compile(font)
        hmtx = font["hmtx"]
        for name, glyph in glyf.glyphs.items():
            if hasattr(glyph, "xMin"):
                hmtx[name] = (hmtx[name][0], glyph.xMin)

        maxp = font["maxp"] = newTable("maxp")
        maxp.tableVersion = 0x00010000
        maxp.maxZones = 1
        maxp.maxTwilightPoints = 0
        maxp.maxStorage = 0
        maxp.maxFunctionDefs = 0
        maxp.maxInstructionDefs = 0
        maxp.maxStackElements = 0
        maxp.maxSizeOfInstructions = 0
        maxp.maxComponentElements = max(
            (len(g.components) if hasattr(g, "components") else 0)
            for g in glyf.glyphs.values()
        )
        maxp.numGlyphs = len(order)

        post = font["post"]
        post.formatType = 3.0
        post.extraNames = []
        post.mapping = {}
        post.glyphOrder = order

        font.sfntVersion = "\000\001\000\000"

        hhea = font["hhea"]
        hhea.ascent = WIN_ASCENT
        hhea.descent = -WIN_DESCENT
        hhea.lineGap = 0

        # Compile shared tables in dependency order so loca/head.indexToLocFormat
        # and maxp stats are finalized identically to TTFont.save().
        raw: dict[str, bytes] = {}
        raw["glyf"] = font.getTableData("glyf")
        raw["loca"] = font.getTableData("loca")
        raw["maxp"] = font.getTableData("maxp")
        raw["hmtx"] = font.getTableData("hmtx")
        raw["post"] = font.getTableData("post")
        raw["hhea"] = font.getTableData("hhea")
        index_to_loc_format = font["head"].indexToLocFormat
        if index_to_loc_format not in (0, 1):
            raise RuntimeError(f"unexpected indexToLocFormat: {index_to_loc_format}")
        return order, raw, index_to_loc_format
    finally:
        font.close()


def build_ttc(src: Path, dst: Path) -> None:
    order, raw, index_to_loc_format = convert_shared_outlines(src)

    # Verify every face in the source OTC genuinely shares the same CFF/hmtx/hhea
    # tables before substituting the converted shared tables.
    base_raw: dict[str, bytes] = {}
    faces: list[TTFont] = []
    for i in range(len(EXPECTED_FULL_NAMES)):
        f = TTFont(src, fontNumber=i, recalcTimestamp=False, recalcBBoxes=False, lazy=True)
        for tag in ("CFF ", "hmtx", "hhea"):
            data = f.reader[tag]
            if i == 0:
                base_raw[tag] = data
            elif data != base_raw[tag]:
                raise RuntimeError(f"face {i}: table {tag!r} differs from face 0; cannot share")
        if f.getGlyphOrder() != order:
            raise RuntimeError(f"face {i}: glyph order differs from face 0")

        for tag in list(f.keys()):
            if tag != "GlyphOrder":
                _ = f[tag]
        del f["CFF "]
        if "VORG" in f:
            del f["VORG"]
        for tag in SHARED_OUTLINE_TABLES:
            tb = DefaultTable(tag)
            tb.data = raw[tag]
            f.tables[tag] = tb
        os2 = f["OS/2"]
        os2.usWinAscent = WIN_ASCENT
        os2.usWinDescent = WIN_DESCENT
        f["head"].indexToLocFormat = index_to_loc_format
        f.sfntVersion = "\000\001\000\000"
        faces.append(f)

    collection = TTCollection()
    collection.fonts = faces
    dst.parent.mkdir(parents=True, exist_ok=True)
    collection.save(dst, shareTables=True)
    for f in faces:
        f.close()

    verify_ttc(dst, index_to_loc_format)


def verify_ttc(path: Path, expected_loca_format: int) -> None:
    for i, expected_full in enumerate(EXPECTED_FULL_NAMES):
        f = TTFont(path, fontNumber=i, recalcTimestamp=False)
        try:
            if f.sfntVersion != "\000\001\000\000":
                raise RuntimeError(f"face {i}: unexpected sfntVersion {f.sfntVersion!r}")
            if "glyf" not in f or "CFF " in f:
                raise RuntimeError(f"face {i}: expected TrueType glyf without CFF")
            if f["head"].indexToLocFormat != expected_loca_format:
                raise RuntimeError(f"face {i}: indexToLocFormat mismatch")
            if f["OS/2"].usWeightClass != 400:
                raise RuntimeError(f"face {i}: unexpected usWeightClass {f['OS/2'].usWeightClass}")
            if f["OS/2"].usWinAscent != WIN_ASCENT or f["OS/2"].usWinDescent != WIN_DESCENT:
                raise RuntimeError(
                    f"face {i}: unexpected win metrics {f['OS/2'].usWinAscent}/{f['OS/2'].usWinDescent}"
                )
            got = f["name"].getName(4, 3, 1, 0x0409)
            if got is None or got.toUnicode() != expected_full:
                raise RuntimeError(f"face {i}: nameID 4 mismatch: got {got!r}, expected {expected_full!r}")
            # Spot-check a CJK glyph (U+76F4 '直') actually decodes from glyf.
            gid = f.getBestCmap().get(0x76F4)
            if not gid:
                raise RuntimeError(f"face {i}: missing U+76F4 in cmap")
            glyph = f["glyf"][gid]
            if glyph.numberOfContours <= 0:
                raise RuntimeError(f"face {i}: U+76F4 ({gid}) has empty TrueType outline")
        finally:
            f.close()


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(f"usage: {argv[0]} <src-ttc> <dst-ttc>", file=sys.stderr)
        return 2
    src = Path(argv[1])
    dst = Path(argv[2])
    if not src.is_file():
        raise FileNotFoundError(f"missing source OTC: {src}")
    build_ttc(src, dst)
    print(f"cjk_fonts: {dst.name} ({dst.stat().st_size} bytes, {len(EXPECTED_FULL_NAMES)} faces)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
