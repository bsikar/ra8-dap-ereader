#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Deterministic offline 4-bit antialiased font packer for `ra8-dap-ereader` `ui_gfx`.
Bakes Liberation 2 TrueType fonts (SIL Open Font License 1.1) into a compact
byte-aligned nibble-RLE binary (`src/apps/ui_gfx/fonts_pack.bin`) for `@embedFile`.

Baked faces (103 glyphs each: printable ASCII 0x20..0x7E + U+00B7 middle dot +
U+2018/2019/201C/201D smart quotes + U+2013 en-dash + U+2014 em-dash + U+2026 ellipsis):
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
MAX_PACK_BYTES = 72 * 1024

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

# 95 printable ASCII (0x20..0x7E) + 8 typographic punctuation glyphs (103 total):
#   idx 95 (0x7F): U+00B7 middle dot
#   idx 96 (0x80): U+2018 left single quote
#   idx 97 (0x81): U+2019 right single quote
#   idx 98 (0x82): U+201C left double quote
#   idx 99 (0x83): U+201D right double quote
#   idx 100 (0x84): U+2013 en-dash
#   idx 101 (0x85): U+2014 em-dash
#   idx 102 (0x86): U+2026 horizontal ellipsis
CODEPOINTS: list[int] = list(range(0x20, 0x7F)) + [
    0x00B7,
    0x2018,
    0x2019,
    0x201C,
    0x201D,
    0x2013,
    0x2014,
    0x2026,
]


def encode_rle4(alphas: list[int]) -> bytes:
    """Encodes a flat list of 4-bit alphas (0..15) using the ui_gfx RLE4 codec:
    - 0x00..0x3F: run of (b & 0x3F) + 1 pixels of alpha 0
    - 0x40..0x7F: run of (b & 0x3F) + 1 pixels of alpha 15
    - 0xC0..0xFF: run of ((b >> 4) & 3) + 1 pixels of alpha (b & 0x0F)
    - 0x80..0xBF: literal run of (b & 0x3F) + 1 nibbles packed 2/byte (hi first)
    """
    out = bytearray()
    n = len(alphas)
    i = 0
    while i < n:
        v = alphas[i]
        run = 1
        while i + run < n and alphas[i + run] == v and run < 64:
            run += 1

        if v == 0:
            out.append(run - 1)
            i += run
            continue
        if v == 15:
            out.append(0x40 | (run - 1))
            i += run
            continue
        if run >= 2:
            take = min(run, 4)
            out.append(0xC0 | ((take - 1) << 4) | v)
            i += take
            continue

        # Collect short run of varied mid-tone AA pixels (1..14) as packed nibbles
        # when >= 2 pixels save bytes over individual 0xC0 singletons.
        lit_start = i
        j = i
        while j < n and (j - lit_start) < 64:
            cur = alphas[j]
            # Stop literal run if we hit a 0 or 15 run of length >= 2, or repeated midtone >= 3.
            r = 1
            while j + r < n and alphas[j + r] == cur and r < 4:
                r += 1
            if (cur in (0, 15) and r >= 2) or r >= 3:
                break
            j += 1
        lit_len = j - lit_start
        if lit_len <= 1:
            out.append(0xC0 | v)
            i += 1
        elif lit_len == 2:
            # 2 singletons = 2 bytes, literal header + 1 byte = 2 bytes; singleton is simpler.
            out.append(0xC0 | alphas[lit_start])
            out.append(0xC0 | alphas[lit_start + 1])
            i += 2
        else:
            out.append(0x80 | (lit_len - 1))
            k = 0
            while k < lit_len:
                hi = alphas[lit_start + k]
                lo = alphas[lit_start + k + 1] if (k + 1) < lit_len else 0
                out.append((hi << 4) | lo)
                k += 2
            i += lit_len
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


def bake_face(ttf_path: Path, px_size: int) -> tuple[tuple[int, int, int, int], list[tuple[int, int, int, int, int, int]], bytes]:
    """Rasterizes all 103 codepoints of a TTF face into tight 4-bit AA RLE glyphs."""
    font = ImageFont.truetype(str(ttf_path), size=px_size)
    ascent, descent = font.getmetrics()
    line_height = ascent + descent

    # Render onto a fixed scratch canvas big enough for any glyph + bearing.
    pad = px_size
    cw = px_size * 3
    ch = px_size * 3
    glyph_entries: list[tuple[int, int, int, int, int, int]] = []
    bitmap_blob = bytearray()

    for cp in CODEPOINTS:
        ch_str = chr(cp)
        adv = max(1, int(round(font.getlength(ch_str))))
        if cp == 0x20:
            glyph_entries.append((0, 0, 0, 0, 0, adv))
            continue

        img = Image.new("L", (cw, ch), 0)
        draw = ImageDraw.Draw(img)
        # Draw with baseline at y = pad + ascent, pen at x = pad.
        draw.text((pad, pad), ch_str, fill=255, font=font)
        bbox = img.getbbox()
        if bbox is None:
            glyph_entries.append((0, 0, 0, 0, 0, adv))
            continue

        x0, y0, x1, y1 = bbox
        # Quantize 8-bit grayscale to 4-bit coverage (0..15) and re-trim empty borders.
        raw_rows: list[list[int]] = []
        for py in range(y0, y1):
            row = [(img.getpixel((px, py)) * 15 + 127) // 255 for px in range(x0, x1)]
            raw_rows.append(row)

        # Tighten bounds after 4-bit quantization so zero-alpha border rows/cols are stripped.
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
            glyph_entries.append((0, 0, 0, 0, 0, adv))
            continue

        gw = max_x - min_x + 1
        gh = max_y - min_y + 1
        gx_off = (x0 + min_x) - pad
        gy_off = (y0 + min_y) - pad
        if not (-128 <= gx_off <= 127 and -128 <= gy_off <= 127):
            raise ValueError(f"Glyph offset out of i8 range for U+{cp:04X}: ({gx_off}, {gy_off})")
        if gw > 255 or gh > 255 or adv > 255:
            raise ValueError(f"Glyph metrics out of u8 range for U+{cp:04X}: {gw}x{gh} adv={adv}")

        alphas = [raw_rows[ry][rx] for ry in range(min_y, max_y + 1) for rx in range(min_x, max_x + 1)]
        encoded = encode_rle4(alphas)
        decoded = decode_rle4(encoded, gw * gh)
        assert decoded == alphas

        off = len(bitmap_blob)
        if off > 0xFFFF:
            raise ValueError(f"Face {ttf_path.name}@{px_size} bitmap exceeds 64 KiB ({off} B)")
        bitmap_blob.extend(encoded)
        glyph_entries.append((off, gw, gh, gx_off, gy_off, adv))

    return (ascent, descent, line_height, px_size), glyph_entries, bytes(bitmap_blob)


def build_pack(font_dir: Path) -> tuple[bytes, list[tuple[str, int, int, int]]]:
    """Builds the deterministic `fonts_pack.bin` payload."""
    baked = []
    for name, filename, px_size in FACES:
        ttf = font_dir / filename
        if not ttf.is_file():
            raise FileNotFoundError(f"Missing required OFL font: {ttf}")
        metrics, entries, blob = bake_face(ttf, px_size)
        baked.append((name, metrics, entries, blob))

    face_count = len(baked)
    glyph_count = len(CODEPOINTS)
    header_size = 8
    dir_size = face_count * 12
    cursor = header_size + dir_size

    directory = bytearray()
    tables = bytearray()
    blobs = bytearray()
    stats: list[tuple[str, int, int, int]] = []

    table_offsets: list[int] = []
    for _name, _metrics, entries, _blob in baked:
        table_offsets.append(cursor)
        for off, gw, gh, gx_off, gy_off, adv in entries:
            tables.extend(struct.pack("<HBBbbB", off, gw, gh, gx_off, gy_off, adv))
        cursor += len(entries) * 7

    for idx, (name, metrics, entries, blob) in enumerate(baked):
        ascent, descent, lh, px_size = metrics
        blob_off = cursor
        directory.extend(struct.pack("<BBBBII", ascent, descent, lh, px_size, table_offsets[idx], blob_off))
        blobs.extend(blob)
        cursor += len(blob)
        stats.append((name, px_size, len(entries) * 7, len(blob)))

    header = struct.pack("<4sBBBB", b"UIGF", 1, face_count, glyph_count, 1)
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
