#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Offline converter and integrity verifier for the native RA8 E-Ink `.RBOOK` v1
pre-baked book/manga pack format matching `src/board/rbook_format.zig`
byte-for-byte.
"""

from __future__ import annotations

import argparse
import io
import posixpath
import re
import struct
import sys
import tempfile
import xml.etree.ElementTree as ET
import zipfile
import zlib
from dataclasses import dataclass
from html.parser import HTMLParser
from pathlib import Path

try:
    from PIL import Image, ImageDraw
except ImportError:
    Image = None
    ImageDraw = None

RBOOK_MAGIC = b"RBOK"
RBOOK_VERSION = 1
HEADER_SIZE = 128
PAGE_RECORD_SIZE = 32
TOC_RECORD_SIZE = 32
HEADER_TITLE_LEN = 44
HEADER_AUTHOR_LEN = 24
TOC_LABEL_LEN = 24

DEFAULT_PANEL_W = 1072
DEFAULT_PANEL_H = 1448

FLAG_RTL = 1 << 0
FLAG_IMAGE_PAGES = 1 << 1
FLAG_REFLOW_TEXT = 1 << 2

CODEC_RAW_GRAY4 = 0
CODEC_RLE_GRAY4 = 1
CODEC_DEFLATE_GRAY4 = 2

RLE_MAX_LITERAL = 128
RLE_MAX_RUN = 129

HEADER_STRUCT = struct.Struct("<4sHHIHHQQQQIII44s24s")
PAGE_RECORD_STRUCT = struct.Struct("<QIIIHHBB6s")
TOC_RECORD_STRUCT = struct.Struct("<II24s")

assert HEADER_STRUCT.size == HEADER_SIZE
assert PAGE_RECORD_STRUCT.size == PAGE_RECORD_SIZE
assert TOC_RECORD_STRUCT.size == TOC_RECORD_SIZE

IMAGE_EXTS = {".png", ".jpg", ".jpeg", ".webp", ".bmp", ".gif", ".pgm"}

# Matches src/apps/ui_gfx/surface.zig BAYER_4X4 + bayer_lut exactly.
BAYER_4X4 = ((0, 8, 2, 10), (12, 4, 14, 6), (3, 11, 1, 9), (15, 7, 13, 5))


def _build_bayer_tables() -> tuple[tuple[int, ...], tuple[int, ...]]:
    bases, thrs = [], []
    for i in range(256):
        scaled = i * 15
        base = scaled // 255
        rem = scaled % 255
        bases.append(base)
        thrs.append(0 if (rem == 0 or base == 15) else (rem * 16) // 255)
    return tuple(bases), tuple(thrs)


_BAYER_BASE, _BAYER_THR = _build_bayer_tables()


@dataclass
class PageRecord:
    offset: int
    stored_len: int
    raw_len: int
    crc32: int
    width: int
    height: int
    codec: int
    flags: int = 0


@dataclass
class TocRecord:
    page_index: int
    flags: int
    label: str


@dataclass
class RbookHeader:
    version: int
    flags: int
    page_count: int
    panel_w: int
    panel_h: int
    page_table_offset: int
    toc_offset: int
    payload_offset: int
    total_size: int
    toc_count: int
    index_crc32: int
    header_crc32: int
    title: str
    author: str


@dataclass
class VerifyResult:
    header: RbookHeader
    pages: list[PageRecord]
    toc: list[TocRecord]
    total_raw_bytes: int
    total_stored_bytes: int


def crc32_ieee(data: bytes) -> int:
    return zlib.crc32(data) & 0xFFFFFFFF


def gray4_page_byte_len(width: int, height: int) -> int:
    if width <= 0 or height <= 0 or width > 4096 or height > 4096:
        raise ValueError(f"invalid page dimensions: {width}x{height}")
    return ((width + 1) // 2) * height


def _pad_utf8(text: str, size: int) -> bytes:
    raw = text.encode("utf-8")[:size]
    return raw + b"\x00" * (size - len(raw))


def _trim_nul(raw: bytes) -> str:
    idx = raw.find(b"\x00")
    return (raw[:idx] if idx >= 0 else raw).decode("utf-8", errors="replace")


def compute_header_crc32(raw_header: bytes) -> int:
    if len(raw_header) != HEADER_SIZE:
        raise ValueError("header must be exactly 128 bytes")
    return crc32_ieee(raw_header[:56] + b"\x00\x00\x00\x00" + raw_header[60:HEADER_SIZE])


def encode_header(hdr: RbookHeader) -> bytes:
    base = HEADER_STRUCT.pack(
        RBOOK_MAGIC, hdr.version, hdr.flags, hdr.page_count, hdr.panel_w, hdr.panel_h,
        hdr.page_table_offset, hdr.toc_offset, hdr.payload_offset, hdr.total_size,
        hdr.toc_count, hdr.index_crc32, 0,
        _pad_utf8(hdr.title, HEADER_TITLE_LEN), _pad_utf8(hdr.author, HEADER_AUTHOR_LEN),
    )
    return base[:56] + struct.pack("<I", compute_header_crc32(base)) + base[60:]


def decode_header(raw: bytes) -> RbookHeader:
    if len(raw) != HEADER_SIZE:
        raise ValueError("truncated header")
    (
        magic, version, flags, page_count, panel_w, panel_h, pt_off, toc_off,
        payload_off, total_size, toc_count, index_crc32, header_crc32,
        title_raw, author_raw,
    ) = HEADER_STRUCT.unpack(raw)
    if magic != RBOOK_MAGIC:
        raise ValueError(f"invalid magic: {magic!r}")
    if version != RBOOK_VERSION:
        raise ValueError(f"unsupported version: {version}")
    if header_crc32 != compute_header_crc32(raw):
        raise ValueError("header CRC-32 mismatch")
    if panel_w == 0 or panel_h == 0 or panel_w > 4096 or panel_h > 4096:
        raise ValueError(f"invalid panel dimensions: {panel_w}x{panel_h}")
    return RbookHeader(
        version, flags, page_count, panel_w, panel_h, pt_off, toc_off,
        payload_off, total_size, toc_count, index_crc32, header_crc32,
        _trim_nul(title_raw), _trim_nul(author_raw),
    )


def encode_page_record(rec: PageRecord) -> bytes:
    return PAGE_RECORD_STRUCT.pack(
        rec.offset, rec.stored_len, rec.raw_len, rec.crc32,
        rec.width, rec.height, rec.codec, rec.flags, b"\x00" * 6,
    )


def decode_page_record(raw: bytes) -> PageRecord:
    if len(raw) != PAGE_RECORD_SIZE:
        raise ValueError("truncated page record")
    offset, stored_len, raw_len, crc32, width, height, codec, flags, reserved = (
        PAGE_RECORD_STRUCT.unpack(raw)
    )
    if reserved != b"\x00" * 6:
        raise ValueError("non-zero reserved bytes in page record")
    if codec not in (CODEC_RAW_GRAY4, CODEC_RLE_GRAY4, CODEC_DEFLATE_GRAY4):
        raise ValueError(f"unsupported codec: {codec}")
    if raw_len != gray4_page_byte_len(width, height):
        raise ValueError("raw_len does not match dimensions")
    if stored_len == 0 or (codec == CODEC_RAW_GRAY4 and stored_len != raw_len):
        raise ValueError(f"invalid stored_len {stored_len} for codec {codec}")
    return PageRecord(offset, stored_len, raw_len, crc32, width, height, codec, flags)


def encode_toc_record(rec: TocRecord) -> bytes:
    return TOC_RECORD_STRUCT.pack(rec.page_index, rec.flags, _pad_utf8(rec.label, TOC_LABEL_LEN))


def decode_toc_record(raw: bytes) -> TocRecord:
    if len(raw) != TOC_RECORD_SIZE:
        raise ValueError("truncated toc record")
    page_index, flags, label_raw = TOC_RECORD_STRUCT.unpack(raw)
    return TocRecord(page_index, flags, _trim_nul(label_raw))


def encode_rle_gray4(src: bytes) -> bytes:
    """PackBits-style byte-run RLE matching src/board/rbook_format.zig exactly."""
    n = len(src)
    out = bytearray()
    i = 0
    while i < n:
        val = src[i]
        limit = min(n - i, RLE_MAX_RUN)
        run = 1
        while run < limit and src[i + run] == val:
            run += 1
        if run >= 3 or (run == 2 and i + 2 == n):
            out.append(128 + (run - 2))
            out.append(val)
            i += run
        else:
            lit_start = i
            lit_len = 0
            while i < n and lit_len < RLE_MAX_LITERAL:
                if i + 2 < n and src[i] == src[i + 1] == src[i + 2]:
                    break
                i += 1
                lit_len += 1
            out.append(lit_len - 1)
            out.extend(src[lit_start : lit_start + lit_len])
    return bytes(out)


def decode_rle_gray4(src: bytes, expected_len: int | None = None) -> bytes:
    """PackBits-style byte-run RLE decoder with strict bounds validation."""
    n = len(src)
    out = bytearray()
    i = 0
    while i < n:
        ctrl = src[i]
        i += 1
        if ctrl < 128:
            count = ctrl + 1
            if i + count > n:
                raise ValueError("corrupt RLE stream: truncated literal run")
            out.extend(src[i : i + count])
            i += count
        else:
            count = (ctrl - 128) + 2
            if i >= n:
                raise ValueError("corrupt RLE stream: missing repeat byte")
            out.extend(bytes([src[i]]) * count)
            i += 1
        if expected_len is not None and len(out) > expected_len:
            raise ValueError("corrupt RLE stream: decoded output exceeds expected length")
    if expected_len is not None and len(out) != expected_len:
        raise ValueError(f"RLE decoded size mismatch: {len(out)} != {expected_len}")
    return bytes(out)


def gray8_to_packed_gray4(gray8: bytes, width: int, height: int) -> bytes:
    """Dithers 8-bit grayscale into packed 4-bit gray4 matching surface.zig."""
    if len(gray8) != width * height:
        raise ValueError(f"gray8 length {len(gray8)} != {width * height}")
    row_bytes = (width + 1) // 2
    out = bytearray(row_bytes * height)
    bases, thrs = _BAYER_BASE, _BAYER_THR
    pairs = width // 2

    for y in range(height):
        brow = BAYER_4X4[y & 3]
        srow = y * width
        drow = y * row_bytes
        for px in range(pairs):
            x0 = px * 2
            g0, g1 = gray8[srow + x0], gray8[srow + x0 + 1]
            v0 = bases[g0] + (1 if thrs[g0] > brow[x0 & 3] else 0)
            v1 = bases[g1] + (1 if thrs[g1] > brow[(x0 + 1) & 3] else 0)
            out[drow + px] = ((v0 & 0x0F) << 4) | (v1 & 0x0F)
        if width & 1:
            x0 = width - 1
            g0 = gray8[srow + x0]
            v0 = bases[g0] + (1 if thrs[g0] > brow[x0 & 3] else 0)
            out[drow + pairs] = (v0 & 0x0F) << 4
    return bytes(out)


def parse_pgm(data: bytes) -> tuple[int, int, bytes]:
    """Pure-stdlib PGM (P5 binary or P2 ASCII) parser returning (w, h, gray8)."""
    idx, n = 0, len(data)

    def next_token() -> bytes:
        nonlocal idx
        while idx < n:
            b = data[idx]
            if b in b" \t\r\n":
                idx += 1
            elif b == ord("#"):
                nl = data.find(b"\n", idx)
                idx = n if nl < 0 else nl + 1
            else:
                break
        start = idx
        while idx < n and data[idx] not in b" \t\r\n#":
            idx += 1
        if start == idx:
            raise ValueError("unexpected EOF in PGM header")
        return data[start:idx]

    magic = next_token()
    if magic not in (b"P5", b"P2"):
        raise ValueError(f"unsupported PGM magic: {magic!r}")
    w, h, maxval = int(next_token()), int(next_token()), int(next_token())
    if w <= 0 or h <= 0 or maxval <= 0 or maxval > 255:
        raise ValueError(f"invalid PGM parameters: {w}x{h} max={maxval}")

    if magic == b"P5":
        if idx >= n:
            raise ValueError("truncated PGM P5 pixel data")
        raw = data[idx + 1 : idx + 1 + w * h]
        if len(raw) != w * h:
            raise ValueError("truncated PGM P5 payload")
        return w, h, raw if maxval == 255 else bytes((b * 255) // maxval for b in raw)

    pixels = bytearray(min(255, (int(next_token()) * 255) // maxval) for _ in range(w * h))
    return w, h, bytes(pixels)


def fit_gray8_stdlib(src_w: int, src_h: int, gray8: bytes, dst_w: int, dst_h: int) -> bytes:
    """Aspect-preserving white-letterboxed resize in pure stdlib."""
    if src_w == dst_w and src_h == dst_h:
        return gray8
    scale = min(dst_w / src_w, dst_h / src_h)
    fit_w = max(1, min(dst_w, int(round(src_w * scale))))
    fit_h = max(1, min(dst_h, int(round(src_h * scale))))
    off_x, off_y = (dst_w - fit_w) // 2, (dst_h - fit_h) // 2
    canvas = bytearray(b"\xff" * (dst_w * dst_h))
    x_map = [min(src_w - 1, (dx * src_w) // fit_w) for dx in range(fit_w)]
    for dy in range(fit_h):
        srow = min(src_h - 1, (dy * src_h) // fit_h) * src_w
        drow = (off_y + dy) * dst_w + off_x
        for dx, sx in enumerate(x_map):
            canvas[drow + dx] = gray8[srow + sx]
    return bytes(canvas)


def decode_image_to_gray4(raw_bytes: bytes, ext: str, dst_w: int, dst_h: int) -> bytes:
    if ext.lower() == ".pgm":
        sw, sh, g8 = parse_pgm(raw_bytes)
        return gray8_to_packed_gray4(fit_gray8_stdlib(sw, sh, g8, dst_w, dst_h), dst_w, dst_h)
    if Image is None:
        raise RuntimeError(f"Pillow (PIL) is required to decode {ext!r} images")
    with Image.open(io.BytesIO(raw_bytes)) as img:
        gray = img.convert("L")
        sw, sh = gray.size
        scale = min(dst_w / sw, dst_h / sh)
        fit_w = max(1, min(dst_w, int(round(sw * scale))))
        fit_h = max(1, min(dst_h, int(round(sh * scale))))
        resample = getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.BICUBIC)
        canvas = Image.new("L", (dst_w, dst_h), 255)
        canvas.paste(gray.resize((fit_w, fit_h), resample), ((dst_w - fit_w) // 2, (dst_h - fit_h) // 2))
        return gray8_to_packed_gray4(canvas.tobytes(), dst_w, dst_h)


def _natural_sort_key(name: str) -> list[int | str]:
    return [int(p) if p.isdigit() else p for p in re.split(r"(\d+)", name.lower())]


def _is_valid_zip_image(name: str) -> bool:
    if name.endswith("/") or "__MACOSX" in name.split("/"):
        return False
    base = posixpath.basename(name)
    return bool(base) and not base.startswith(".") and Path(base).suffix.lower() in IMAGE_EXTS


class _XhtmlExtractor(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.images: list[str] = []
        self.text_chunks: list[str] = []
        self._skip = 0

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        if t in ("script", "style", "head"):
            self._skip += 1
        elif t in ("img", "image"):
            for k, v in attrs:
                if v and k.lower() in ("src", "xlink:href", "href"):
                    self.images.append(v)
        elif t in ("p", "div", "br", "h1", "h2", "h3", "h4", "li"):
            self.text_chunks.append("\n")

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() in ("script", "style", "head") and self._skip > 0:
            self._skip -= 1

    def handle_data(self, data: str) -> None:
        if self._skip == 0:
            self.text_chunks.append(data)


def _render_text_pages_gray4(text: str, dst_w: int, dst_h: int) -> list[bytes]:
    lines: list[str] = []
    cols = max(24, (dst_w - 80) // 10)
    for para in text.splitlines():
        words = para.split()
        if not words:
            if lines and lines[-1] != "":
                lines.append("")
            continue
        cur = words[0]
        for w in words[1:]:
            if len(cur) + 1 + len(w) <= cols:
                cur = f"{cur} {w}"
            else:
                lines.append(cur)
                cur = w
        lines.append(cur)
    if not lines:
        lines = ["(empty chapter)"]

    rows_per_page = max(10, (dst_h - 100) // 24)
    pages: list[bytes] = []
    for start in range(0, len(lines), rows_per_page):
        chunk = lines[start : start + rows_per_page]
        if Image is not None and ImageDraw is not None:
            canvas = Image.new("L", (dst_w, dst_h), 255)
            draw = ImageDraw.Draw(canvas)
            for idx, line in enumerate(chunk):
                draw.text((40, 48 + idx * 22), line, fill=0)
            pages.append(gray8_to_packed_gray4(canvas.tobytes(), dst_w, dst_h))
        else:
            canvas = bytearray(b"\xff" * (dst_w * dst_h))
            for idx, line in enumerate(chunk):
                y = 48 + idx * 22
                bar_w = min(dst_w - 80, len(line) * 8)
                for dy in range(6):
                    if y + dy < dst_h - 40:
                        off = (y + dy) * dst_w + 40
                        canvas[off : off + bar_w] = b"\x22" * bar_w
            pages.append(gray8_to_packed_gray4(bytes(canvas), dst_w, dst_h))
    return pages


def extract_cbz_pages(
    cbz_path: Path, dst_w: int, dst_h: int
) -> tuple[list[bytes], list[TocRecord], str, str, int]:
    with zipfile.ZipFile(cbz_path, "r") as zf:
        names = sorted((n for n in zf.namelist() if _is_valid_zip_image(n)), key=_natural_sort_key)
        if not names:
            raise ValueError(f"no supported image entries found in {cbz_path}")
        pages = [decode_image_to_gray4(zf.read(n), Path(n).suffix, dst_w, dst_h) for n in names]
    return pages, [], cbz_path.stem, "", FLAG_IMAGE_PAGES


def extract_epub_pages(
    epub_path: Path, dst_w: int, dst_h: int
) -> tuple[list[bytes], list[TocRecord], str, str, int]:
    with zipfile.ZipFile(epub_path, "r") as zf:
        names_set = set(zf.namelist())
        title, author, opf_path = epub_path.stem, "", ""
        if "META-INF/container.xml" in names_set:
            for elem in ET.fromstring(zf.read("META-INF/container.xml")).iter():
                if elem.tag.endswith("rootfile") and elem.attrib.get("full-path"):
                    opf_path = elem.attrib["full-path"]
                    break

        manifest: dict[str, tuple[str, str]] = {}
        spine_ids: list[str] = []
        opf_dir = posixpath.dirname(opf_path)
        if opf_path and opf_path in names_set:
            for elem in ET.fromstring(zf.read(opf_path)).iter():
                tag = elem.tag.rsplit("}", 1)[-1]
                if tag == "title" and elem.text and elem.text.strip():
                    title = elem.text.strip()
                elif tag == "creator" and elem.text and elem.text.strip() and not author:
                    author = elem.text.strip()
                elif tag == "item" and elem.attrib.get("id") and elem.attrib.get("href"):
                    href = posixpath.normpath(posixpath.join(opf_dir, elem.attrib["href"]))
                    manifest[elem.attrib["id"]] = (href, elem.attrib.get("media-type", ""))
                elif tag == "itemref" and elem.attrib.get("idref"):
                    spine_ids.append(elem.attrib["idref"])

        pages: list[bytes] = []
        toc: list[TocRecord] = []
        flags = FLAG_IMAGE_PAGES
        for idx, idref in enumerate(spine_ids):
            if idref not in manifest:
                continue
            href, mtype = manifest[idref]
            if href not in names_set:
                continue
            ext = Path(href).suffix.lower()
            if ext in IMAGE_EXTS:
                pages.append(decode_image_to_gray4(zf.read(href), ext, dst_w, dst_h))
            elif "html" in mtype or ext in (".xhtml", ".html", ".htm"):
                parser = _XhtmlExtractor()
                parser.feed(zf.read(href).decode("utf-8", errors="replace"))
                base_dir = posixpath.dirname(href)
                img_added = False
                for img_ref in parser.images:
                    resolved = posixpath.normpath(posixpath.join(base_dir, img_ref))
                    if resolved in names_set and Path(resolved).suffix.lower() in IMAGE_EXTS:
                        pages.append(
                            decode_image_to_gray4(zf.read(resolved), Path(resolved).suffix, dst_w, dst_h)
                        )
                        img_added = True
                if not img_added:
                    text = "".join(parser.text_chunks).strip()
                    if text:
                        toc.append(TocRecord(len(pages), 0, f"Chapter {idx + 1}"))
                        pages.extend(_render_text_pages_gray4(text, dst_w, dst_h))
                        flags |= FLAG_REFLOW_TEXT

        if not pages:
            for name in sorted((n for n in zf.namelist() if _is_valid_zip_image(n)), key=_natural_sort_key):
                pages.append(decode_image_to_gray4(zf.read(name), Path(name).suffix, dst_w, dst_h))
        if not pages:
            raise ValueError(f"no convertible pages found in {epub_path}")
        return pages, toc, title, author, flags


def build_rbook_bytes(
    pages_gray4: list[bytes],
    width: int = DEFAULT_PANEL_W,
    height: int = DEFAULT_PANEL_H,
    codec: int = CODEC_RLE_GRAY4,
    flags: int = FLAG_IMAGE_PAGES,
    title: str = "",
    author: str = "",
    toc: list[TocRecord] | None = None,
) -> bytes:
    """Packs pre-baked gray4 pages into a complete `.RBOOK` v1 byte blob."""
    toc_list = toc or []
    page_count = len(pages_gray4)
    expected_raw = gray4_page_byte_len(width, height)
    for entry in toc_list:
        if entry.page_index >= page_count:
            raise ValueError(f"TOC page_index {entry.page_index} >= {page_count}")

    pt_off = HEADER_SIZE
    pt_bytes = page_count * PAGE_RECORD_SIZE
    toc_bytes = len(toc_list) * TOC_RECORD_SIZE
    toc_off = pt_off + pt_bytes if toc_list else 0
    payload_off = pt_off + pt_bytes + toc_bytes

    cursor = payload_off
    page_table, payloads = bytearray(), bytearray()
    for raw in pages_gray4:
        if len(raw) != expected_raw:
            raise ValueError(f"page gray4 length {len(raw)} != expected {expected_raw}")
        if codec == CODEC_RAW_GRAY4:
            stored = raw
        elif codec == CODEC_RLE_GRAY4:
            stored = encode_rle_gray4(raw)
        elif codec == CODEC_DEFLATE_GRAY4:
            comp = zlib.compressobj(level=6, wbits=-15)
            stored = comp.compress(raw) + comp.flush()
        else:
            raise ValueError(f"unsupported codec: {codec}")
        rec = PageRecord(cursor, len(stored), expected_raw, crc32_ieee(raw), width, height, codec, 0)
        page_table.extend(encode_page_record(rec))
        payloads.extend(stored)
        cursor += len(stored)

    toc_table = b"".join(encode_toc_record(e) for e in toc_list)
    hdr = RbookHeader(
        RBOOK_VERSION, flags, page_count, width, height, pt_off, toc_off, payload_off,
        cursor, len(toc_list), crc32_ieee(bytes(page_table)), 0, title, author,
    )
    return encode_header(hdr) + bytes(page_table) + toc_table + bytes(payloads)


def verify_rbook_bytes(data: bytes) -> VerifyResult:
    """Verifies header CRC, index CRC, bounds, TOC entries, and every page CRC."""
    if len(data) < HEADER_SIZE:
        raise ValueError("file smaller than 128-byte header")
    hdr = decode_header(data[:HEADER_SIZE])
    if hdr.total_size < HEADER_SIZE or hdr.total_size > len(data):
        raise ValueError("invalid total_size")

    pt_end = hdr.page_table_offset + hdr.page_count * PAGE_RECORD_SIZE
    if hdr.page_table_offset < HEADER_SIZE or pt_end > hdr.total_size:
        raise ValueError("page table out of bounds")
    if crc32_ieee(data[hdr.page_table_offset : pt_end]) != hdr.index_crc32:
        raise ValueError("index CRC-32 mismatch")

    toc_list: list[TocRecord] = []
    min_payload = pt_end
    if hdr.toc_count > 0:
        toc_end = hdr.toc_offset + hdr.toc_count * TOC_RECORD_SIZE
        if hdr.toc_offset < HEADER_SIZE or toc_end > hdr.total_size:
            raise ValueError("TOC table out of bounds")
        if hdr.page_table_offset < toc_end and hdr.toc_offset < pt_end:
            raise ValueError("TOC overlaps page table")
        for ti in range(hdr.toc_count):
            off = hdr.toc_offset + ti * TOC_RECORD_SIZE
            rec = decode_toc_record(data[off : off + TOC_RECORD_SIZE])
            if rec.page_index >= hdr.page_count:
                raise ValueError("TOC page_index out of range")
            toc_list.append(rec)
        min_payload = max(min_payload, toc_end)
    if hdr.payload_offset < min_payload or hdr.payload_offset > hdr.total_size:
        raise ValueError("payload_offset out of bounds")

    pages: list[PageRecord] = []
    total_raw = total_stored = 0
    for pi in range(hdr.page_count):
        off = hdr.page_table_offset + pi * PAGE_RECORD_SIZE
        rec = decode_page_record(data[off : off + PAGE_RECORD_SIZE])
        if rec.offset < hdr.payload_offset or rec.offset + rec.stored_len > hdr.total_size:
            raise ValueError(f"page {pi} payload out of bounds")
        stored = data[rec.offset : rec.offset + rec.stored_len]
        if rec.codec == CODEC_RAW_GRAY4:
            decoded = stored
        elif rec.codec == CODEC_RLE_GRAY4:
            decoded = decode_rle_gray4(stored, expected_len=rec.raw_len)
        elif rec.codec == CODEC_DEFLATE_GRAY4:
            decoded = zlib.decompress(stored, wbits=-15)
            if len(decoded) != rec.raw_len:
                raise ValueError(f"page {pi} inflate size mismatch")
        else:
            raise ValueError(f"unsupported codec {rec.codec}")
        if crc32_ieee(decoded) != rec.crc32:
            raise ValueError(f"page {pi} CRC-32 mismatch")
        pages.append(rec)
        total_raw += rec.raw_len
        total_stored += rec.stored_len
    return VerifyResult(hdr, pages, toc_list, total_raw, total_stored)


def convert_file(
    input_path: Path,
    output_path: Path,
    rtl: bool = False,
    width: int = DEFAULT_PANEL_W,
    height: int = DEFAULT_PANEL_H,
    codec_name: str = "rle",
    title_override: str | None = None,
    author_override: str | None = None,
) -> VerifyResult:
    ext = input_path.suffix.lower()
    if ext in (".cbz", ".zip"):
        pages, toc, title, author, flags = extract_cbz_pages(input_path, width, height)
    elif ext == ".epub":
        pages, toc, title, author, flags = extract_epub_pages(input_path, width, height)
    else:
        raise ValueError(f"unsupported input extension: {ext!r}")
    if rtl:
        flags |= FLAG_RTL
    if title_override is not None:
        title = title_override
    if author_override is not None:
        author = author_override
    codec = CODEC_RLE_GRAY4 if codec_name == "rle" else CODEC_RAW_GRAY4
    blob = build_rbook_bytes(pages, width, height, codec, flags, title, author, toc)
    verified = verify_rbook_bytes(blob)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_bytes(blob)
    return verified


def _make_synthetic_pgm(width: int, height: int, kind: str) -> bytes:
    header = f"P5\n{width} {height}\n255\n".encode("ascii")
    buf = bytearray(b"\xff" * (width * height))
    if kind == "manga":
        for y in range(20, height - 20):
            row = y * width
            if y < 26 or y >= height - 26 or (height // 2 - 3 <= y < height // 2 + 3):
                buf[row + 16 : row + width - 16] = b"\x00" * (width - 32)
            else:
                buf[row + 16 : row + 22] = b"\x00" * 6
                buf[row + width - 22 : row + width - 16] = b"\x00" * 6
                if 40 <= y < height // 2 - 20:
                    buf[row + 40 : row + width - 40] = b"\xcc" * (width - 80)
    elif kind == "dark":
        buf[:] = b"\x00" * (width * height)
        for y in range(height // 3, (2 * height) // 3):
            row = y * width
            buf[row + width // 4 : row + (3 * width) // 4] = b"\xff" * (width // 2)
    else:
        for y in range(height):
            row = y * width
            for x in range(width):
                buf[row + x] = (x * 255) // max(1, width - 1)
    return header + bytes(buf)


def run_selftest() -> int:
    w, h = 256, 320
    pgms = [
        _make_synthetic_pgm(w, h, "manga"),
        _make_synthetic_pgm(w, h, "dark"),
        _make_synthetic_pgm(w, h, "gradient"),
    ]
    expected_gray4 = [decode_image_to_gray4(p, ".pgm", w, h) for p in pgms]

    with tempfile.TemporaryDirectory(prefix="rbook_selftest_") as td:
        tmp = Path(td)
        cbz_path = tmp / "sample_manga.cbz"
        with zipfile.ZipFile(cbz_path, "w", compression=zipfile.ZIP_STORED) as zf:
            zf.writestr("page_01.pgm", pgms[0])
            zf.writestr("page_02.pgm", pgms[1])
            zf.writestr("page_10.pgm", pgms[2])

        out_rle = tmp / "sample_manga.rbook"
        res = convert_file(
            cbz_path, out_rle, rtl=True, width=w, height=h, codec_name="rle",
            title_override="Selftest Manga", author_override="RA8 Team",
        )
        blob = out_rle.read_bytes()
        assert res.header.page_count == 3
        assert (res.header.flags & FLAG_RTL) != 0
        for idx, rec in enumerate(res.pages):
            decoded = decode_rle_gray4(blob[rec.offset : rec.offset + rec.stored_len], expected_len=rec.raw_len)
            assert decoded == expected_gray4[idx], f"page {idx} roundtrip mismatch"

        manga_ratio = res.pages[0].raw_len / res.pages[0].stored_len
        assert manga_ratio > 10.0, f"expected manga RLE ratio > 10x, got {manga_ratio:.2f}x"

        out_raw = tmp / "sample_raw.rbook"
        raw_res = convert_file(cbz_path, out_raw, width=w, height=h, codec_name="raw")
        assert raw_res.total_stored_bytes == raw_res.total_raw_bytes

        epub_path = tmp / "sample_book.epub"
        with zipfile.ZipFile(epub_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(
                "META-INF/container.xml",
                '<?xml version="1.0"?><container version="1.0"><rootfiles>'
                '<rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>'
                "</rootfiles></container>",
            )
            zf.writestr(
                "OEBPS/content.opf",
                '<?xml version="1.0"?><package version="3.0">'
                '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">'
                "<dc:title>EPUB Manga</dc:title><dc:creator>Brighton</dc:creator></metadata>"
                '<manifest><item id="p1" href="p1.xhtml" media-type="application/xhtml+xml"/>'
                '<item id="img1" href="img1.pgm" media-type="image/x-portable-graymap"/></manifest>'
                '<spine><itemref idref="p1"/></spine></package>',
            )
            zf.writestr("OEBPS/p1.xhtml", '<html><body><img src="img1.pgm"/></body></html>')
            zf.writestr("OEBPS/img1.pgm", pgms[0])
        epub_res = convert_file(epub_path, tmp / "sample_epub.rbook", width=w, height=h, codec_name="rle")
        assert epub_res.header.page_count == 1 and epub_res.header.title == "EPUB Manga"

        for pos in (60, HEADER_SIZE + 16, res.pages[0].offset + 2):
            tampered = bytearray(blob)
            tampered[pos] ^= 0xFF
            try:
                verify_rbook_bytes(bytes(tampered))
                raise AssertionError(f"tampered byte at {pos} was not rejected")
            except ValueError:
                pass

        for bad_rle in (b"\x03\xaa\xbb", b"\x85"):
            try:
                decode_rle_gray4(bad_rle)
                raise AssertionError("corrupt RLE stream not rejected")
            except ValueError:
                pass

        total_ratio = res.total_raw_bytes / res.total_stored_bytes
        print(
            f"PASS optimize_rbook selftest: pages={res.header.page_count} "
            f"manga_rle={manga_ratio:.1f}x total_rle={total_ratio:.1f}x "
            f"bytes={len(blob)} pil={'yes' if Image is not None else 'no'}"
        )
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description="Convert CBZ/EPUB books into .RBOOK v1 packs.")
    ap.add_argument("input", nargs="?", type=Path, help="Input .cbz or .epub file")
    ap.add_argument("output", nargs="?", type=Path, help="Output .rbook file")
    ap.add_argument("--rtl", action="store_true", help="Set right-to-left manga reading flag")
    ap.add_argument("--width", type=int, default=DEFAULT_PANEL_W, help="Target E-Ink panel width")
    ap.add_argument("--height", type=int, default=DEFAULT_PANEL_H, help="Target E-Ink panel height")
    ap.add_argument("--codec", choices=("rle", "raw"), default="rle", help="Page codec (default: rle)")
    ap.add_argument("--title", default=None, help="Override book title metadata (max 44 bytes)")
    ap.add_argument("--author", default=None, help="Override author metadata (max 24 bytes)")
    ap.add_argument("--selftest", action="store_true", help="Run built-in format self-test")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.selftest:
        return run_selftest()
    if args.input is None or args.output is None:
        print("error: input and output paths are required unless --selftest is set", file=sys.stderr)
        return 2
    res = convert_file(
        args.input, args.output, rtl=args.rtl, width=args.width, height=args.height,
        codec_name=args.codec, title_override=args.title, author_override=args.author,
    )
    ratio = res.total_raw_bytes / max(1, res.total_stored_bytes)
    print(f"wrote {args.output} ({res.header.total_size} bytes, {res.header.page_count} pages, {ratio:.2f}x)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
