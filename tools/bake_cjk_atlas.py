#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Deterministic offline paged CJK / multilingual glyph-atlas packer (`"UIGC"` v1)
for `ra8-dap-ereader` (`src/apps/ui_gfx/cjk_atlas.zig`).

Binary format (`"UIGC"` v1, little-endian):
- Header (32 bytes):
    0..4:   magic = b"UIGC"
    4:      version = 1 (u8)
    5:      px_size (u8, nominal pixel size e.g. 24)
    6:      ascent (u8)
    7:      descent (u8)
    8:      line_height (u8)
    9:      flags (u8, 0 = standard ui_gfx RLE4)
    10..12: reserved (u16 = 0)
    12..16: glyph_count (u32)
    16..20: index_off (u32, default 32)
    20..24: blob_off (u32)
    24..28: blob_size (u32)
    28..32: header_crc32 (u32, IEEE CRC-32 of bytes 0..28)
- Sorted codepoint index at `index_off` (`glyph_count * 16` bytes, strictly ascending `codepoint`):
    <IIHBBbbBB = (codepoint, data_off, data_len, width, height, x_off, y_off, advance, reserved=0)
- 4-bit antialiased RLE4 glyph blobs at `blob_off` (matching `ui_gfx` codec).

Usage:
  python3 tools/bake_cjk_atlas.py --selftest
  python3 tools/bake_cjk_atlas.py --synthetic --out /tmp/cjk_fixture.uigc
  python3 tools/bake_cjk_atlas.py --font NotoSansCJK-Regular.ttc --px 24 --out CJK_24.UIGC
  python3 tools/bake_cjk_atlas.py --check CJK_24.UIGC
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from dataclasses import dataclass
from pathlib import Path

MAGIC = b"UIGC"
VERSION = 1
HEADER_SIZE = 32
INDEX_ENTRY_SIZE = 16
MAX_GLYPH_RLE_BYTES = 512

# Default multilingual ranges for TTF/OTF baking: Greek, Cyrillic, Hiragana, Katakana, CJK sample.
DEFAULT_RANGES = "0x0370-0x03FF,0x0400-0x04FF,0x3040-0x30FF,0x4E00-0x9FFF"

# Featured multilingual fixture codepoints (intentionally unordered to test sorting):
# Hiragana, Katakana, CJK Ideographs, Cyrillic, Greek.
SYNTHETIC_FEATURED_CODEPOINTS: list[int] = [
    0x65E5,  # CJK sun/day
    0x3042,  # Hiragana a
    0x0414,  # Cyrillic De
    0x03A9,  # Greek Omega
    0x30A2,  # Katakana a
    0x672C,  # CJK origin/book
    0x8A9E,  # CJK language
    0x4E2D,  # CJK middle
    0x4E00,  # CJK one
    0x6708,  # CJK moon
    0x5C71,  # CJK mountain
    0x5DDD,  # CJK river
    0x3044,  # Hiragana i
    0x3046,  # Hiragana u
    0x304B,  # Hiragana ka
    0x306E,  # Hiragana no
    0x30AB,  # Katakana ka
    0x30B5,  # Katakana sa
    0x30BF,  # Katakana ta
    0x0416,  # Cyrillic Zhe
    0x042F,  # Cyrillic Ya
    0x0430,  # Cyrillic a
    0x0431,  # Cyrillic be
    0x044F,  # Cyrillic ya
    0x0391,  # Greek Alpha
    0x0394,  # Greek Delta
    0x03B1,  # Greek alpha
    0x03B2,  # Greek beta
    0x03C0,  # Greek pi
]


@dataclass(frozen=True)
class AtlasGlyphSpec:
    codepoint: int
    width: int
    height: int
    x_off: int
    y_off: int
    advance: int
    alphas: tuple[int, ...]


def encode_rle4(alphas: list[int] | tuple[int, ...]) -> bytes:
    """Encodes 4-bit coverage values (0..15) using the ui_gfx RLE4 codec."""
    n = len(alphas)
    if n == 0:
        return b""

    inf = 10**9
    dp = [inf] * (n + 1)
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

        max_k = min(64, n - i)
        streak = 0
        for k in range(1, max_k + 1):
            cur = alphas[i + k - 1]
            if cur == 0 or cur == 15:
                streak += 1
                if streak >= 4:
                    break
            else:
                streak = 0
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
    """Reference ui_gfx RLE4 decoder for roundtrip validation."""
    out: list[int] = []
    pos = 0
    while len(out) < total_pixels:
        if pos >= len(data):
            raise ValueError(f"RLE4 truncated at pixel {len(out)}/{total_pixels}")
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
                    if pos >= len(data):
                        raise ValueError("RLE4 literal truncated")
                    byte = data[pos]
                    pos += 1
                    out.append(byte >> 4)
                else:
                    out.append(byte & 0x0F)
    if len(out) != total_pixels or pos != len(data):
        raise ValueError(f"RLE4 decode mismatch: got {len(out)}/{total_pixels}, pos {pos}/{len(data)}")
    return out


def pack_atlas(
    glyphs: list[AtlasGlyphSpec],
    px_size: int = 24,
    ascent: int = 20,
    descent: int = 4,
    line_height: int = 24,
) -> bytes:
    """Packs `glyphs` into a deterministic sorted `"UIGC"` v1 binary."""
    # Deduplicate and sort strictly ascending by u32 codepoint.
    by_cp: dict[int, AtlasGlyphSpec] = {}
    for g in glyphs:
        if not (0 <= g.codepoint <= 0x10FFFF):
            raise ValueError(f"Invalid Unicode scalar value: 0x{g.codepoint:X}")
        by_cp[g.codepoint] = g
    ordered = [by_cp[cp] for cp in sorted(by_cp)]

    index_buf = bytearray()
    blob_buf = bytearray()
    for g in ordered:
        if not (-128 <= g.x_off <= 127 and -128 <= g.y_off <= 127):
            raise ValueError(f"Offset out of i8 range for U+{g.codepoint:04X}")
        if not (0 <= g.width <= 255 and 0 <= g.height <= 255 and 0 <= g.advance <= 255):
            raise ValueError(f"Metric out of u8 range for U+{g.codepoint:04X}")
        if len(g.alphas) != g.width * g.height:
            raise ValueError(f"Alpha length mismatch for U+{g.codepoint:04X}")

        encoded = encode_rle4(g.alphas) if (g.width > 0 and g.height > 0) else b""
        if len(encoded) > MAX_GLYPH_RLE_BYTES:
            raise ValueError(
                f"Glyph U+{g.codepoint:04X} RLE size {len(encoded)} > {MAX_GLYPH_RLE_BYTES}"
            )
        if g.width > 0 and g.height > 0:
            decoded = decode_rle4(encoded, g.width * g.height)
            if decoded != list(g.alphas):
                raise ValueError(f"RLE4 roundtrip failed for U+{g.codepoint:04X}")

        data_off = len(blob_buf)
        blob_buf.extend(encoded)
        index_buf.extend(
            struct.pack(
                "<IIHBBbbBB",
                g.codepoint,
                data_off,
                len(encoded),
                g.width,
                g.height,
                g.x_off,
                g.y_off,
                g.advance,
                0,
            )
        )

    glyph_count = len(ordered)
    index_off = HEADER_SIZE
    blob_off = index_off + len(index_buf)
    blob_size = len(blob_buf)

    hdr_prefix = struct.pack(
        "<4sBBBBBBHIIII",
        MAGIC,
        VERSION,
        px_size,
        ascent,
        descent,
        line_height,
        0,
        0,
        glyph_count,
        index_off,
        blob_off,
        blob_size,
    )
    crc = zlib.crc32(hdr_prefix) & 0xFFFFFFFF
    header = hdr_prefix + struct.pack("<I", crc)
    assert len(header) == HEADER_SIZE
    return header + bytes(index_buf) + bytes(blob_buf)


def verify_atlas_bytes(data: bytes) -> dict[str, int]:
    """Validates header, CRC-32, strict codepoint sorting, bounds, and every RLE4 glyph."""
    if len(data) < HEADER_SIZE:
        raise ValueError(f"Atlas too short: {len(data)} B < {HEADER_SIZE} B")
    magic, ver, px_size, ascent, descent, lh, flags, _res, count, idx_off, blob_off, blob_size, stored_crc = (
        struct.unpack("<4sBBBBBBHIIIII", data[:HEADER_SIZE])
    )
    if magic != MAGIC:
        raise ValueError(f"Bad magic: {magic!r}")
    if ver != VERSION:
        raise ValueError(f"Unsupported version: {ver}")
    calc_crc = zlib.crc32(data[:28]) & 0xFFFFFFFF
    if stored_crc != calc_crc:
        raise ValueError(f"Header CRC-32 mismatch: stored=0x{stored_crc:08X} calc=0x{calc_crc:08X}")
    if px_size == 0 or lh == 0 or idx_off < HEADER_SIZE:
        raise ValueError("Invalid header metrics or index_off")
    if idx_off + count * INDEX_ENTRY_SIZE > blob_off:
        raise ValueError("Index overlaps blob region")
    if blob_off + blob_size > len(data):
        raise ValueError("Blob extends past EOF")

    prev_cp = -1
    for i in range(count):
        off = idx_off + i * INDEX_ENTRY_SIZE
        cp, doff, dlen, gw, gh, _xo, _yo, adv, _r = struct.unpack(
            "<IIHBBbbBB", data[off : off + INDEX_ENTRY_SIZE]
        )
        if cp <= prev_cp:
            raise ValueError(f"Index not strictly sorted at {i}: 0x{cp:X} <= 0x{prev_cp:X}")
        prev_cp = cp
        if dlen > MAX_GLYPH_RLE_BYTES or doff + dlen > blob_size:
            raise ValueError(f"Glyph U+{cp:04X} blob out of range ({doff}+{dlen} > {blob_size})")
        if adv == 0:
            raise ValueError(f"Glyph U+{cp:04X} has zero advance")
        blob = data[blob_off + doff : blob_off + doff + dlen]
        if gw > 0 and gh > 0:
            decoded = decode_rle4(blob, gw * gh)
            if len(decoded) != gw * gh:
                raise ValueError(f"Decoded length mismatch for U+{cp:04X}")

    return {
        "version": ver,
        "px_size": px_size,
        "ascent": ascent,
        "descent": descent,
        "line_height": lh,
        "flags": flags,
        "glyph_count": count,
        "blob_size": blob_size,
        "total_bytes": len(data),
    }


def make_synthetic_glyph(cp: int) -> AtlasGlyphSpec:
    """Generates a deterministic 4-bit antialiased 14x16 geometric glyph keyed by codepoint."""
    gw, gh = 14, 16
    grid = [[0] * gw for _ in range(gh)]

    # Script-specific base silhouette + codepoint-derived inner strokes with AA edges.
    if 0x0370 <= cp <= 0x03FF:
        # Greek: arched frame with mid-tone AA corners.
        for x in range(2, gw - 2):
            grid[1][x] = 15
            grid[2][x] = 10
        for y in range(2, gh - 1):
            grid[y][2] = 15
            grid[y][gw - 3] = 15
            grid[y][1] = 6
            grid[y][gw - 2] = 6
        advance = 16
    elif 0x0400 <= cp <= 0x04FF:
        # Cyrillic: serifed box pillars + top bar.
        for x in range(1, gw - 1):
            grid[1][x] = 15
            grid[gh - 2][x] = 12
        for y in range(1, gh - 1):
            grid[y][3] = 15
            grid[y][gw - 4] = 15
        advance = 17
    elif 0x3040 <= cp <= 0x309F:
        # Hiragana: curved loop with soft 4-bit AA diagonals.
        for x in range(3, gw - 3):
            grid[2][x] = 15
            grid[gh - 3][x] = 14
        for y in range(3, gh - 3):
            grid[y][2] = 11
            grid[y][gw - 3] = 15
        grid[3][3] = 8
        grid[gh - 4][gw - 4] = 8
        advance = 22
    elif 0x30A0 <= cp <= 0x30FF:
        # Katakana: angular strokes.
        for x in range(2, gw - 2):
            grid[2][x] = 15
            grid[7][x] = 13
        for y in range(2, gh - 2):
            grid[y][gw - 3] = 15
            grid[y][gw - 4] = 7
        advance = 22
    else:
        # CJK ideograph: outer box + internal cross.
        for x in range(1, gw - 1):
            grid[1][x] = 15
            grid[gh - 2][x] = 15
            grid[gh // 2][x] = 12
        for y in range(1, gh - 1):
            grid[y][1] = 15
            grid[y][gw - 2] = 15
            grid[y][gw // 2] = 12
        advance = 24

    # Stamp a deterministic codepoint bit-signature inside rows 4..11 so every glyph is unique.
    bits = ((cp * 2654435761) >> 8) & 0xFFFF
    for bit_i in range(16):
        ry = 4 + (bit_i // 4) * 2
        rx = 4 + (bit_i % 4) * 2
        if (bits >> bit_i) & 1:
            grid[ry][rx] = 15
            grid[ry][rx + 1] = 9

    alphas = tuple(a for row in grid for a in row)
    return AtlasGlyphSpec(
        codepoint=cp,
        width=gw,
        height=gh,
        x_off=1,
        y_off=4,
        advance=advance,
        alphas=alphas,
    )


def build_synthetic_fixture(extra_cjk_count: int = 44) -> bytes:
    """Builds a compact deterministic `.uigc` fixture (73 glyphs: 29 featured + 44 LRU extra)."""
    cps = list(SYNTHETIC_FEATURED_CODEPOINTS)
    for i in range(extra_cjk_count):
        cps.append(0x6800 + i)
    glyphs = [make_synthetic_glyph(cp) for cp in cps]
    return pack_atlas(glyphs, px_size=24, ascent=20, descent=4, line_height=24)


def parse_ranges(spec: str) -> list[int]:
    """Parses comma-separated hex/dec codepoint ranges like `0x3040-0x309F,0x65E5`."""
    cps: list[int] = []
    for part in spec.split(","):
        tok = part.strip()
        if not tok:
            continue
        if "-" in tok:
            lo_s, hi_s = tok.split("-", 1)
            lo, hi = int(lo_s.strip(), 0), int(hi_s.strip(), 0)
            if hi < lo:
                raise ValueError(f"Inverted codepoint range: {tok}")
            cps.extend(range(lo, hi + 1))
        else:
            cps.append(int(tok, 0))
    return sorted(set(cps))


def bake_from_ttf(font_path: Path, px_size: int, codepoints: list[int], font_index: int = 0) -> bytes:
    """Rasterizes `codepoints` from a TrueType/OpenType font into a `"UIGC"` v1 atlas."""
    from PIL import Image, ImageDraw, ImageFont

    font = ImageFont.truetype(str(font_path), size=px_size, index=font_index)
    ascent, descent = font.getmetrics()
    line_height = ascent + descent

    pad = px_size
    cw = px_size * 3
    ch_h = px_size * 3

    def render_raw(ch_str: str) -> bytes:
        img = Image.new("L", (cw, ch_h), 0)
        ImageDraw.Draw(img).text((pad, pad), ch_str, fill=255, font=font)
        return img.tobytes()

    notdef_sig = render_raw("\uFFFE")
    glyphs: list[AtlasGlyphSpec] = []

    for cp in codepoints:
        ch_str = chr(cp)
        img = Image.new("L", (cw, ch_h), 0)
        ImageDraw.Draw(img).text((pad, pad), ch_str, fill=255, font=font)
        if img.tobytes() == notdef_sig:
            continue
        bbox = img.getbbox()
        adv = max(1, min(255, int(round(font.getlength(ch_str)))))
        if bbox is None:
            continue
        x0, y0, x1, y1 = bbox
        raw_rows = [
            [(img.getpixel((px, py)) * 15 + 127) // 255 for px in range(x0, x1)]
            for py in range(y0, y1)
        ]
        min_x, max_x = x1 - x0, -1
        min_y, max_y = y1 - y0, -1
        for ry, row in enumerate(raw_rows):
            for rx, a in enumerate(row):
                if a > 0:
                    min_x = min(min_x, rx)
                    max_x = max(max_x, rx)
                    min_y = min(min_y, ry)
                    max_y = max(max_y, ry)
        if max_x < min_x or max_y < min_y:
            continue
        gw = max_x - min_x + 1
        gh = max_y - min_y + 1
        gx_off = (x0 + min_x) - pad
        gy_off = (y0 + min_y) - pad
        if gw > 255 or gh > 255 or not (-128 <= gx_off <= 127 and -128 <= gy_off <= 127):
            continue
        alphas = tuple(
            raw_rows[ry][rx]
            for ry in range(min_y, max_y + 1)
            for rx in range(min_x, max_x + 1)
        )
        if len(encode_rle4(alphas)) > MAX_GLYPH_RLE_BYTES:
            continue
        glyphs.append(AtlasGlyphSpec(cp, gw, gh, gx_off, gy_off, adv, alphas))

    return pack_atlas(glyphs, px_size=px_size, ascent=ascent, descent=descent, line_height=line_height)


def _find_zig() -> str | None:
    found = shutil.which("zig")
    if found:
        return found
    candidate = Path("/home/bsikar/opt/zig-0.17.0/zig")
    return str(candidate) if candidate.is_file() else None


def run_selftest() -> int:
    """Runs deterministic generation, RLE roundtrip, header/sort checks, and Zig lookup test."""
    # 1. Adversarial RLE4 roundtrip checks.
    edge_patterns = [
        [0] * 130,
        [15] * 130,
        [7] * 11,
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [1, 14, 2, 13, 3, 12, 4, 11, 5],
        [0, 0, 0, 5, 6, 7, 15, 15, 15, 15, 2, 2, 0],
    ]
    for pat in edge_patterns:
        enc = encode_rle4(pat)
        dec = decode_rle4(enc, len(pat))
        assert dec == pat, f"RLE4 edge roundtrip failed for len={len(pat)}"

    # 2. Deterministic synthetic fixture generation (shuffled inputs -> strictly sorted output).
    fixture_a = build_synthetic_fixture()
    fixture_b = build_synthetic_fixture()
    assert fixture_a == fixture_b, "Fixture generation is not deterministic"
    meta = verify_atlas_bytes(fixture_a)
    assert meta["glyph_count"] == len(SYNTHETIC_FEATURED_CODEPOINTS) + 44

    # 3. Corrupt header CRC rejection.
    corrupt = bytearray(fixture_a)
    corrupt[28] ^= 0x55
    try:
        verify_atlas_bytes(bytes(corrupt))
        raise AssertionError("Expected CRC rejection on corrupted header")
    except ValueError:
        pass

    # 4. Cross-language Zig `cjk_atlas.zig` verification against generated fixture.
    repo_root = Path(__file__).resolve().parent.parent
    cjk_zig = repo_root / "src" / "apps" / "ui_gfx" / "cjk_atlas.zig"
    zig_bin = _find_zig()
    zig_verified = False
    if zig_bin and cjk_zig.is_file():
        with tempfile.TemporaryDirectory(prefix="uigc_selftest_") as tmp:
            tmp_dir = Path(tmp)
            fixture_path = tmp_dir / "fixture.uigc"
            fixture_path.write_bytes(fixture_a)
            harness_path = tmp_dir / "harness.zig"
            harness_path.write_text(
                "\n".join(
                    [
                        'const std = @import("std");',
                        'const cjk = @import("cjk_atlas");',
                        'const FIXTURE: []const u8 = @embedFile("fixture.uigc");',
                        'test "python-baked UIGC fixture mounts and resolves multilingual glyphs" {',
                        "    const reader = cjk.SliceReader.init(FIXTURE);",
                        "    var atlas = cjk.CjkAtlas.init();",
                        "    try atlas.mount(reader.hook());",
                        "    const hdr = atlas.header().?;",
                        "    try std.testing.expectEqual(@as(u8, 24), hdr.px_size);",
                        "    try std.testing.expectEqual(@as(u32, 73), hdr.glyph_count);",
                        "    const samples = [_]struct { cp: u32, adv: u8 }{",
                        "        .{ .cp = 0x03A9, .adv = 16 },",
                        "        .{ .cp = 0x0414, .adv = 17 },",
                        "        .{ .cp = 0x3042, .adv = 22 },",
                        "        .{ .cp = 0x30A2, .adv = 22 },",
                        "        .{ .cp = 0x65E5, .adv = 24 },",
                        "        .{ .cp = 0x672C, .adv = 24 },",
                        "    };",
                        "    for (samples) |s| {",
                        "        const g = atlas.lookup(s.cp) orelse return error.MissingGlyph;",
                        "        try std.testing.expectEqual(s.adv, g.meta.advance);",
                        "        try std.testing.expectEqual(@as(u8, 14), g.meta.width);",
                        "        try std.testing.expectEqual(@as(u8, 16), g.meta.height);",
                        "        try std.testing.expect(g.rle_bytes.len > 0);",
                        "    }",
                        "    // Exercise 64-slot LRU eviction across all 73 glyphs.",
                        "    var cp: u32 = 0x6800;",
                        "    while (cp < 0x6800 + 44) : (cp += 1) {",
                        "        try std.testing.expect(atlas.lookup(cp) != null);",
                        "    }",
                        "    try std.testing.expect(atlas.cachedCount() <= cjk.CACHE_SLOTS);",
                        "    try std.testing.expect(atlas.lookup(0x9FFF) == null);",
                        "}",
                        "",
                    ]
                ),
                encoding="ascii",
            )
            env = os.environ.copy()
            env.setdefault("ZIG_GLOBAL_CACHE_DIR", str(tmp_dir / "zig-global-cache"))
            env.setdefault("ZIG_LOCAL_CACHE_DIR", str(tmp_dir / "zig-local-cache"))
            cmd = [
                zig_bin,
                "test",
                "--dep",
                "cjk_atlas",
                f"-Mroot={harness_path}",
                f"-Mcjk_atlas={cjk_zig}",
            ]
            res = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
            if res.returncode != 0:
                print(res.stdout, file=sys.stderr)
                print(res.stderr, file=sys.stderr)
                return res.returncode
            zig_verified = True

    sha = hashlib.sha256(fixture_a).hexdigest()[:16]
    zig_note = " + zig cjk_atlas lookup PASS" if zig_verified else " (zig binary not on host; python-only)"
    print(
        f"bake_cjk_atlas.py --selftest: ALL PASS "
        f"({meta['glyph_count']} glyphs, {meta['total_bytes']} B, sha256={sha}{zig_note})"
    )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Bake UIGC v1 paged CJK/multilingual glyph atlas")
    parser.add_argument("--selftest", action="store_true", help="Run deterministic self-test & Zig lookup check")
    parser.add_argument("--synthetic", action="store_true", help="Generate synthetic multilingual fixture")
    parser.add_argument("--font", type=Path, help="Input TTF/OTF/TTC font path")
    parser.add_argument("--font-index", type=int, default=0, help="Face index inside TTC collection")
    parser.add_argument("--px", type=int, default=24, help="Nominal pixel size (default: 24)")
    parser.add_argument("--ranges", type=str, default=DEFAULT_RANGES, help="Comma-separated Unicode ranges")
    parser.add_argument("--out", type=Path, help="Output .uigc file path")
    parser.add_argument("--check", type=Path, help="Verify an existing .uigc file")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    if args.check is not None:
        info = verify_atlas_bytes(args.check.read_bytes())
        print(
            f"OK: {args.check} valid UIGC v{info['version']} "
            f"({info['glyph_count']} glyphs, {info['px_size']}px, {info['total_bytes']} B)"
        )
        return 0

    if args.synthetic:
        payload = build_synthetic_fixture()
    elif args.font is not None:
        cps = parse_ranges(args.ranges)
        payload = bake_from_ttf(args.font, args.px, cps, font_index=args.font_index)
    else:
        parser.error("Specify one of --selftest, --synthetic, --font, or --check")
        return 2

    info = verify_atlas_bytes(payload)
    if args.out is None:
        parser.error("--out is required when generating an atlas")
        return 2

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(payload)
    sha = hashlib.sha256(payload).hexdigest()[:16]
    print(
        f"Wrote {args.out}: {info['total_bytes']} B "
        f"({info['glyph_count']} glyphs, {info['px_size']}px, sha256={sha})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
