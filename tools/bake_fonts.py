#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Deterministic offline 4-bit antialiased font packer for `ra8-dap-ereader` `ui_gfx`.
Bakes Liberation 2 TrueType fonts (SIL Open Font License 1.1) into a compact
byte-aligned nibble-RLE binary (`src/apps/ui_gfx/fonts_pack.bin`) for `@embedFile`.

Pack format v2 (`UIGF` magic):
- 8-byte header: `<4sBBBB` = (magic, version=2, face_count=7, glyph_count=127, composite_count=53)
- Face directory (`face_count * 12` bytes): `<BBBBII` per face
  (ascent, descent, line_height, px_size, table_off, blob_off)
- Per-face table at `table_off`:
  - `glyph_count * 7` bytes of direct GlyphMeta (`<HBBbbB`: data_off, w, h, x_off, y_off, advance)
  - `composite_count * 2` bytes of composite mark offsets (`<bb`: mark_x_off, mark_y_off)
- Per-face RLE4 bitmap blob at `blob_off`.

Baked faces (127 direct RLE4 bitmaps + 53 composite Latin-1 letters = 180 codepoints):
  0: sans_18      - LiberationSans-Regular.ttf  @ 18 px
  1: sans_24      - LiberationSans-Regular.ttf  @ 24 px
  2: sans_34_bold - LiberationSans-Bold.ttf     @ 34 px
  3: serif_20     - LiberationSerif-Regular.ttf @ 20 px
  4: serif_24     - LiberationSerif-Regular.ttf @ 24 px
  5: serif_28     - LiberationSerif-Regular.ttf @ 28 px
  6: serif_34     - LiberationSerif-Regular.ttf @ 34 px
"""

from __future__ import annotations

import argparse
import hashlib
import struct
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

DEFAULT_FONT_DIR = Path("/usr/share/fonts/truetype/liberation2")
DEFAULT_OUT = Path("src/apps/ui_gfx/fonts_pack.bin")
PACK_VERSION = 2
MAX_PACK_BYTES = 80 * 1024

# Exact face list matching `ui_gfx.FontId` enum order.
FACES: list[tuple[str, str, int]] = [
    ("sans_18", "LiberationSans-Regular.ttf", 18),
    ("sans_24", "LiberationSans-Regular.ttf", 24),
    ("sans_34_bold", "LiberationSans-Bold.ttf", 34),
    ("serif_20", "LiberationSerif-Regular.ttf", 20),
    ("serif_24", "LiberationSerif-Regular.ttf", 24),
    ("serif_28", "LiberationSerif-Regular.ttf", 28),
    ("serif_34", "LiberationSerif-Regular.ttf", 34),
]

# 127 direct RLE4 bitmaps per face:
#   0..94:    printable ASCII 0x20..0x7E (note 0x60 grave accent is idx 64)
#   95..102:  typographic punctuation (U+00B7, U+2018, U+2019, U+201C, U+201D, U+2013, U+2014, U+2026)
#   103..108: Western European symbols (U+00A1, U+00AB, U+00B0, U+00BB, U+00BF, U+20AC)
#   109..119: standalone Latin-1 letters/math (U+00C6, U+00D0, U+00D7, U+00D8, U+00DE, U+00DF,
#                                              U+00E6, U+00F0, U+00F7, U+00F8, U+00FE)
#   120:      dotless lowercase i (U+0131, base for U+00EC..U+00EF)
#   121..126: spacing diacritic marks (U+00B4 acute, U+02C6 circumflex, U+02DC tilde,
#                                      U+00A8 diaeresis, U+02DA ring above, U+00B8 cedilla)
CODEPOINTS: list[int] = (
    list(range(0x20, 0x7F))
    + [
        0x00B7,
        0x2018,
        0x2019,
        0x201C,
        0x201D,
        0x2013,
        0x2014,
        0x2026,
    ]
    + [
        0x00A1,
        0x00AB,
        0x00B0,
        0x00BB,
        0x00BF,
        0x20AC,
    ]
    + [
        0x00C6,
        0x00D0,
        0x00D7,
        0x00D8,
        0x00DE,
        0x00DF,
        0x00E6,
        0x00F0,
        0x00F7,
        0x00F8,
        0x00FE,
    ]
    + [
        0x0131,
        0x00B4,
        0x02C6,
        0x02DC,
        0x00A8,
        0x02DA,
        0x00B8,
    ]
)

# 53 composite Latin-1 letters (U+00C0..U+00FF minus the 11 standalone glyphs above),
# sorted strictly ascending by codepoint: (codepoint, base_cp, mark_cp).
COMPOSITES: list[tuple[int, int, int]] = [
    (0x00C0, ord("A"), 0x0060),
    (0x00C1, ord("A"), 0x00B4),
    (0x00C2, ord("A"), 0x02C6),
    (0x00C3, ord("A"), 0x02DC),
    (0x00C4, ord("A"), 0x00A8),
    (0x00C5, ord("A"), 0x02DA),
    (0x00C7, ord("C"), 0x00B8),
    (0x00C8, ord("E"), 0x0060),
    (0x00C9, ord("E"), 0x00B4),
    (0x00CA, ord("E"), 0x02C6),
    (0x00CB, ord("E"), 0x00A8),
    (0x00CC, ord("I"), 0x0060),
    (0x00CD, ord("I"), 0x00B4),
    (0x00CE, ord("I"), 0x02C6),
    (0x00CF, ord("I"), 0x00A8),
    (0x00D1, ord("N"), 0x02DC),
    (0x00D2, ord("O"), 0x0060),
    (0x00D3, ord("O"), 0x00B4),
    (0x00D4, ord("O"), 0x02C6),
    (0x00D5, ord("O"), 0x02DC),
    (0x00D6, ord("O"), 0x00A8),
    (0x00D9, ord("U"), 0x0060),
    (0x00DA, ord("U"), 0x00B4),
    (0x00DB, ord("U"), 0x02C6),
    (0x00DC, ord("U"), 0x00A8),
    (0x00DD, ord("Y"), 0x00B4),
    (0x00E0, ord("a"), 0x0060),
    (0x00E1, ord("a"), 0x00B4),
    (0x00E2, ord("a"), 0x02C6),
    (0x00E3, ord("a"), 0x02DC),
    (0x00E4, ord("a"), 0x00A8),
    (0x00E5, ord("a"), 0x02DA),
    (0x00E7, ord("c"), 0x00B8),
    (0x00E8, ord("e"), 0x0060),
    (0x00E9, ord("e"), 0x00B4),
    (0x00EA, ord("e"), 0x02C6),
    (0x00EB, ord("e"), 0x00A8),
    (0x00EC, 0x0131, 0x0060),
    (0x00ED, 0x0131, 0x00B4),
    (0x00EE, 0x0131, 0x02C6),
    (0x00EF, 0x0131, 0x00A8),
    (0x00F1, ord("n"), 0x02DC),
    (0x00F2, ord("o"), 0x0060),
    (0x00F3, ord("o"), 0x00B4),
    (0x00F4, ord("o"), 0x02C6),
    (0x00F5, ord("o"), 0x02DC),
    (0x00F6, ord("o"), 0x00A8),
    (0x00F9, ord("u"), 0x0060),
    (0x00FA, ord("u"), 0x00B4),
    (0x00FB, ord("u"), 0x02C6),
    (0x00FC, ord("u"), 0x00A8),
    (0x00FD, ord("y"), 0x00B4),
    (0x00FF, ord("y"), 0x00A8),
]


def encode_rle4(alphas: list[int]) -> bytes:
    """Optimal DP encoder for 4-bit alphas (0..15) using the ui_gfx RLE4 codec:
    - 0x00..0x3F: run of (b & 0x3F) + 1 pixels of alpha 0
    - 0x40..0x7F: run of (b & 0x3F) + 1 pixels of alpha 15
    - 0xC0..0xFF: run of ((b >> 4) & 3) + 1 pixels of alpha (b & 0x0F)
    - 0x80..0xBF: literal run of (b & 0x3F) + 1 nibbles packed 2/byte (hi first)
    """
    n = len(alphas)
    if n == 0:
        return b""

    inf = 10**9
    dp = [inf] * (n + 1)
    # choice[i] = (op, count): op 0=zero, 1=full, 2=literal, 3=midrun
    choice: list[tuple[int, int]] = [(0, 0)] * n
    dp[n] = 0

    for i in range(n - 1, -1, -1):
        v = alphas[i]
        best_cost = inf
        best_op = 3
        best_k = 1

        if v == 0 or v == 15:
            op = 0 if v == 0 else 1
            r = 1
            while i + r < n and alphas[i + r] == v and r < 64:
                r += 1
            # Full run and run-1 cover every optimal boundary alignment.
            for k in (r, r - 1) if r > 1 else (1,):
                c = 1 + dp[i + k]
                if c < best_cost:
                    best_cost = c
                    best_op = op
                    best_k = k
        else:
            r = 1
            while i + r < n and alphas[i + r] == v and r < 4:
                r += 1
            for k in range(r, 0, -1):
                c = 1 + dp[i + k]
                if c < best_cost:
                    best_cost = c
                    best_op = 3
                    best_k = k

        # Consider literal runs up to 64 nibbles (stop once a long 0/15 run starts).
        max_k = min(64, n - i)
        zero_or_full_streak = 0
        for k in range(1, max_k + 1):
            cur = alphas[i + k - 1]
            if cur == 0 or cur == 15:
                zero_or_full_streak += 1
                if zero_or_full_streak >= 4:
                    break
            else:
                zero_or_full_streak = 0
            c = 1 + ((k + 1) >> 1) + dp[i + k]
            if c < best_cost:
                best_cost = c
                best_op = 2
                best_k = k

        dp[i] = best_cost
        choice[i] = (best_op, best_k)

    out = bytearray()
    i = 0
    while i < n:
        op, k = choice[i]
        if op == 0:
            out.append(k - 1)
        elif op == 1:
            out.append(0x40 | (k - 1))
        elif op == 3:
            out.append(0xC0 | ((k - 1) << 4) | alphas[i])
        else:
            out.append(0x80 | (k - 1))
            j = 0
            while j < k:
                hi = alphas[i + j]
                lo = alphas[i + j + 1] if (j + 1) < k else 0
                out.append((hi << 4) | lo)
                j += 2
        i += k
    return bytes(out)


def decode_rle4(data: bytes, total_pixels: int) -> list[int]:
    """Reference decoder verifying exact roundtrip of every baked glyph."""
    out: list[int] = []
    pos = 0
    while len(out) < total_pixels:
        b = data[pos]
        pos += 1
        tag = b >> 6
        if tag == 0:
            out.extend([0] * ((b & 0x3F) + 1))
        elif tag == 1:
            out.extend([15] * ((b & 0x3F) + 1))
        elif tag == 3:
            cnt = ((b >> 4) & 0x03) + 1
            out.extend([b & 0x0F] * cnt)
        else:
            cnt = (b & 0x3F) + 1
            byte = 0
            for k in range(cnt):
                if (k & 1) == 0:
                    byte = data[pos]
                    pos += 1
                    out.append(byte >> 4)
                else:
                    out.append(byte & 0x0F)
    if len(out) != total_pixels or pos != len(data):
        raise ValueError(f"RLE4 decode mismatch: got {len(out)}/{total_pixels}, pos {pos}/{len(data)}")
    return out


def rasterize_glyph(
    font: ImageFont.FreeTypeFont,
    cp: int,
    px_size: int,
) -> tuple[int, int, int, int, int, list[list[int]]]:
    """Rasterizes a single codepoint into trimmed 4-bit coverage rows."""
    ch_str = chr(cp)
    adv = max(1, int(round(font.getlength(ch_str))))
    if cp == 0x20:
        return (0, 0, 0, 0, adv, [])

    pad = px_size
    cw = px_size * 3
    ch_h = px_size * 3
    img = Image.new("L", (cw, ch_h), 0)
    draw = ImageDraw.Draw(img)
    draw.text((pad, pad), ch_str, fill=255, font=font)
    bbox = img.getbbox()
    if bbox is None:
        return (0, 0, 0, 0, adv, [])

    x0, y0, x1, y1 = bbox
    raw_rows: list[list[int]] = []
    for py in range(y0, y1):
        row = [(img.getpixel((px, py)) * 15 + 127) // 255 for px in range(x0, x1)]
        raw_rows.append(row)

    min_x, max_x = x1 - x0, -1
    min_y, max_y = y1 - y0, -1
    for ry, row in enumerate(raw_rows):
        for rx, a in enumerate(row):
            if a > 0:
                if rx < min_x:
                    min_x = rx
                if rx > max_x:
                    max_x = rx
                if ry < min_y:
                    min_y = ry
                if ry > max_y:
                    max_y = ry

    if max_x < min_x or max_y < min_y:
        return (0, 0, 0, 0, adv, [])

    gw = max_x - min_x + 1
    gh = max_y - min_y + 1
    gx_off = (x0 + min_x) - pad
    gy_off = (y0 + min_y) - pad
    grid = [row[min_x : max_x + 1] for row in raw_rows[min_y : max_y + 1]]
    return (gw, gh, gx_off, gy_off, adv, grid)


def fit_composite_offset(
    target: tuple[int, int, int, int, int, list[list[int]]],
    base: tuple[int, int, int, int, int, list[list[int]]],
    mark: tuple[int, int, int, int, int, list[list[int]]],
    cp: int,
) -> tuple[int, int]:
    """Finds the exact integer (mark_x_off, mark_y_off) matching FreeType's accented glyph."""
    tw, th, tx, ty, t_adv, tg = target
    bw, bh, bx, by, b_adv, bg = base
    mw, mh, _mx0, _my0, _m_adv, mg = mark

    if t_adv != b_adv:
        raise ValueError(f"Composite U+{cp:04X} advance {t_adv} != base advance {b_adv}")
    if tw == 0 or th == 0 or mw == 0 or mh == 0:
        raise ValueError(f"Empty bitmap in composite U+{cp:04X}")

    tgt_map: dict[tuple[int, int], int] = {}
    for ry in range(th):
        for rx in range(tw):
            v = tg[ry][rx]
            if v:
                tgt_map[(tx + rx, ty + ry)] = v

    base_map: dict[tuple[int, int], int] = {}
    for ry in range(bh):
        for rx in range(bw):
            v = bg[ry][rx]
            if v:
                base_map[(bx + rx, by + ry)] = v

    mark_pts = [
        (rx, ry, mg[ry][rx])
        for ry in range(mh)
        for rx in range(mw)
        if mg[ry][rx] > 0
    ]

    # Search bounded neighborhood covering both above-letter marks and below-letter cedilla.
    x_lo = min(tx, bx) - 4
    x_hi = max(tx + tw, bx + bw) - mw + 4
    y_lo = min(ty, by) - 4
    y_hi = max(ty + th, by + bh) - mh + 4

    best_key = (10**9, 10**9, 10**9, 0, 0)
    best_xy = (0, 0)
    for my in range(y_lo, y_hi + 1):
        for mx in range(x_lo, x_hi + 1):
            comp = dict(base_map)
            for rx, ry, v in mark_pts:
                k = (mx + rx, my + ry)
                if v > comp.get(k, 0):
                    comp[k] = v
            err = 0
            for k, tv in tgt_map.items():
                err += abs(tv - comp.get(k, 0))
            for k, cv in comp.items():
                if k not in tgt_map:
                    err += cv
            cand = (err, abs(mx), abs(my), mx, my)
            if cand < best_key:
                best_key = cand
                best_xy = (mx, my)

    mx, my = best_xy
    if not (-128 <= mx <= 127 and -128 <= my <= 127):
        raise ValueError(f"Composite mark offset out of i8 range for U+{cp:04X}: ({mx}, {my})")
    return (mx, my)


def bake_face(
    ttf_path: Path,
    px_size: int,
) -> tuple[
    tuple[int, int, int, int],
    list[tuple[int, int, int, int, int, int]],
    list[tuple[int, int]],
    bytes,
]:
    """Rasterizes all 127 direct glyphs and fits 53 composite Latin-1 offsets for one TTF face."""
    font = ImageFont.truetype(str(ttf_path), size=px_size)
    ascent, descent = font.getmetrics()
    line_height = ascent + descent

    glyph_entries: list[tuple[int, int, int, int, int, int]] = []
    raster_cache: dict[int, tuple[int, int, int, int, int, list[list[int]]]] = {}
    bitmap_blob = bytearray()

    for cp in CODEPOINTS:
        raster = rasterize_glyph(font, cp, px_size)
        raster_cache[cp] = raster
        gw, gh, gx_off, gy_off, adv, grid = raster
        if gw == 0 or gh == 0:
            glyph_entries.append((0, 0, 0, 0, 0, adv))
            continue

        if not (-128 <= gx_off <= 127 and -128 <= gy_off <= 127):
            raise ValueError(f"Glyph offset out of i8 range for U+{cp:04X}: ({gx_off}, {gy_off})")
        if gw > 255 or gh > 255 or adv > 255:
            raise ValueError(f"Glyph metrics out of u8 range for U+{cp:04X}: {gw}x{gh} adv={adv}")

        alphas = [a for row in grid for a in row]
        encoded = encode_rle4(alphas)
        decoded = decode_rle4(encoded, gw * gh)
        assert decoded == alphas

        off = len(bitmap_blob)
        if off > 0xFFFF:
            raise ValueError(f"Face {ttf_path.name}@{px_size} bitmap exceeds 64 KiB ({off} B)")
        bitmap_blob.extend(encoded)
        glyph_entries.append((off, gw, gh, gx_off, gy_off, adv))

    comp_offsets: list[tuple[int, int]] = []
    for cp, base_cp, mark_cp in COMPOSITES:
        target = rasterize_glyph(font, cp, px_size)
        mx, my = fit_composite_offset(target, raster_cache[base_cp], raster_cache[mark_cp], cp)
        comp_offsets.append((mx, my))

    return (ascent, descent, line_height, px_size), glyph_entries, comp_offsets, bytes(bitmap_blob)


def build_pack(font_dir: Path) -> tuple[bytes, list[tuple[str, int, int, int]]]:
    """Builds the deterministic `fonts_pack.bin` payload."""
    assert len(CODEPOINTS) == 127, f"Expected 127 direct codepoints, got {len(CODEPOINTS)}"
    assert len(COMPOSITES) == 53, f"Expected 53 composite entries, got {len(COMPOSITES)}"
    latin1_direct = {cp for cp in CODEPOINTS if 0x00C0 <= cp <= 0x00FF}
    latin1_comp = {cp for cp, _b, _m in COMPOSITES}
    assert latin1_direct.isdisjoint(latin1_comp)
    assert (latin1_direct | latin1_comp) == set(range(0x00C0, 0x0100))

    baked = []
    for name, filename, px_size in FACES:
        ttf = font_dir / filename
        if not ttf.is_file():
            raise FileNotFoundError(f"Missing required OFL font: {ttf}")
        metrics, entries, comp_offsets, blob = bake_face(ttf, px_size)
        baked.append((name, metrics, entries, comp_offsets, blob))

    face_count = len(baked)
    glyph_count = len(CODEPOINTS)
    comp_count = len(COMPOSITES)
    header_size = 8
    dir_size = face_count * 12
    cursor = header_size + dir_size

    directory = bytearray()
    tables = bytearray()
    blobs = bytearray()
    stats: list[tuple[str, int, int, int]] = []

    table_offsets: list[int] = []
    for _name, _metrics, entries, comp_offsets, _blob in baked:
        table_offsets.append(cursor)
        for off, gw, gh, gx_off, gy_off, adv in entries:
            tables.extend(struct.pack("<HBBbbB", off, gw, gh, gx_off, gy_off, adv))
        for mx, my in comp_offsets:
            tables.extend(struct.pack("<bb", mx, my))
        cursor += len(entries) * 7 + len(comp_offsets) * 2

    for idx, (name, metrics, entries, comp_offsets, blob) in enumerate(baked):
        ascent, descent, lh, px_size = metrics
        blob_off = cursor
        directory.extend(struct.pack("<BBBBII", ascent, descent, lh, px_size, table_offsets[idx], blob_off))
        blobs.extend(blob)
        cursor += len(blob)
        tbl_bytes = len(entries) * 7 + len(comp_offsets) * 2
        stats.append((name, px_size, tbl_bytes, len(blob)))

    header = struct.pack("<4sBBBB", b"UIGF", PACK_VERSION, face_count, glyph_count, comp_count)
    payload = bytes(header) + bytes(directory) + bytes(tables) + bytes(blobs)
    return payload, stats


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Bake Liberation 2 OFL fonts into ui_gfx/fonts_pack.bin")
    parser.add_argument("--font-dir", type=Path, default=DEFAULT_FONT_DIR, help="Directory with Liberation2 TTF files")
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT, help="Output fonts_pack.bin path")
    parser.add_argument("--check", action="store_true", help="Verify existing pack matches freshly baked bytes")
    args = parser.parse_args(argv)

    payload, stats = build_pack(args.font_dir)
    if len(payload) > MAX_PACK_BYTES:
        print(f"FAIL: fonts_pack.bin is {len(payload)} B > {MAX_PACK_BYTES} B cap", file=sys.stderr)
        return 1

    sha = hashlib.sha256(payload).hexdigest()[:16]
    if args.check:
        if not args.out.is_file():
            print(f"FAIL: missing {args.out}", file=sys.stderr)
            return 1
        existing = args.out.read_bytes()
        if existing != payload:
            print(f"FAIL: {args.out} differs from freshly baked pack ({len(existing)} vs {len(payload)} B)", file=sys.stderr)
            return 1
        print(f"OK: {args.out} matches deterministically ({len(payload)} B, sha256={sha})")
        return 0

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(payload)
    print(f"Wrote {args.out}: {len(payload)} B ({len(payload) / 1024.0:.2f} KiB, sha256={sha})")
    for name, px, tbl_b, rle_b in stats:
        print(f"  {name:14s} ({px:2d}px): table={tbl_b:4d} B  rle4={rle_b:5d} B  total={tbl_b + rle_b:5d} B")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
