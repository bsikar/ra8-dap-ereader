#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Deterministic compiler and verifier for the RA8 E-Reader `"RDIC"` v1/v2 binary
dictionary pack format (`/DICTS/*.RDIC`).

Supports compiling from:
- TSV lexicon (`word<TAB>pos<TAB>definition` or `word<TAB>definition`)
- StarDict `.idx` + `.dict` or dictzip/gzip-compressed `.dict.dz` files
- Homograph / multi-sense merging (preserving multiple readings & senses)
- Full `>= 1024 B` UTF-8 definitions (default `MAX_DEF_LEN = 1024`)
- RDIC v1 (byte-0 prefix buckets) and optional RDIC v2 (`--v2` 2-byte hash buckets)
"""

from __future__ import annotations

import argparse
import gzip
import struct
import tempfile
import zlib
from dataclasses import dataclass
from pathlib import Path

RDIC_MAGIC = b"RDIC"
RDIC_VERSION = 1
RDIC_VERSION_V2 = 2
RDIC_FLAG_HASH2_BUCKETS = 0x0001
RDIC_HEADER_SIZE = 64
RDIC_PREFIX_BUCKETS = 256
RDIC_BUCKET_SIZE = 8
RDIC_PREFIX_TABLE_OFFSET = RDIC_HEADER_SIZE
RDIC_MIN_INDEX_OFFSET = RDIC_PREFIX_TABLE_OFFSET + RDIC_PREFIX_BUCKETS * RDIC_BUCKET_SIZE
RDIC_INDEX_RECORD_SIZE = 16

MAX_WORD_LEN = 48
MAX_DEF_LEN = 1024

POS_MAP = {
    "": 0,
    "unknown": 0,
    "n": 1,
    "n.": 1,
    "noun": 1,
    "v": 2,
    "v.": 2,
    "verb": 2,
    "adj": 3,
    "adj.": 3,
    "adjective": 3,
    "adv": 4,
    "adv.": 4,
    "adverb": 4,
    "conj": 5,
    "conj.": 5,
    "conjunction": 5,
}

POS_NAMES = {
    0: "unknown",
    1: "n.",
    2: "v.",
    3: "adj.",
    4: "adv.",
    5: "conj.",
}


@dataclass(frozen=True)
class RawEntry:
    word: str
    pos: int
    definition: str


def rdic_bucket_key(word_bytes: bytes, hash2: bool = False) -> int:
    """Compute the 256-entry bucket index matching `sd_dict.zig:rdicBucketKey`."""
    if not word_bytes:
        return 0
    if not hash2 or len(word_bytes) == 1:
        return word_bytes[0]
    b0 = word_bytes[0]
    b1 = word_bytes[1]
    return (((b0 << 4) ^ b1 ^ (b0 >> 4)) & 0xFF)


def utf8_truncate(text: str, max_bytes: int) -> bytes:
    """Encode `text` as UTF-8 and truncate cleanly at a codepoint boundary."""
    raw = text.encode("utf-8")
    if len(raw) <= max_bytes:
        return raw
    end = max_bytes
    while end > 0 and (raw[end] & 0xC0) == 0x80:
        end -= 1
    return raw[:end]


CJK_DELIMITERS = frozenset(
    "\u3000\u3001\u3002\u300a\u300b\u300c\u300d\u300e\u300f"
    "\u3010\u3011\u30fb\uff01\uff08\uff09\uff0c\uff0e\uff1f"
)


def normalize_headword(raw_word: str) -> str:
    """Strip surrounding ASCII/CJK punctuation and fold ASCII to lowercase."""
    s = raw_word.strip()
    start = 0
    end = len(s)
    while start < end and (
        s[start] in CJK_DELIMITERS
        or (ord(s[start]) < 0x80 and not s[start].isalpha())
    ):
        start += 1
    while end > start and (
        s[end - 1] in CJK_DELIMITERS
        or (ord(s[end - 1]) < 0x80 and not s[end - 1].isalpha())
    ):
        end -= 1
    trimmed = s[start:end]
    out_chars = []
    for ch in trimmed:
        if "A" <= ch <= "Z":
            out_chars.append(chr(ord(ch) + 32))
        else:
            out_chars.append(ch)
    return "".join(out_chars)


def parse_pos_tag(raw_pos: str) -> int:
    return POS_MAP.get(raw_pos.strip().lower(), 0)


def extract_leading_pos(definition: str) -> tuple[int, str]:
    trimmed = definition.strip()
    for prefix, code in (
        ("conj. ", 5),
        ("adj. ", 3),
        ("adv. ", 4),
        ("n. ", 1),
        ("v. ", 2),
    ):
        if trimmed.startswith(prefix):
            return code, trimmed[len(prefix) :].strip()
    return 0, trimmed


def read_dict_payload_bytes(dict_path: Path) -> bytes:
    """Read raw `.dict` or transparently decompress gzip/dictzip `.dict.dz` (`RA8FW-2557`)."""
    raw = dict_path.read_bytes()
    is_gz_name = dict_path.name.lower().endswith((".dz", ".gz"))
    is_gz_magic = len(raw) >= 2 and raw[0] == 0x1F and raw[1] == 0x8B
    if is_gz_name or is_gz_magic:
        return gzip.decompress(raw)
    return raw


def load_tsv_entries(path: Path) -> list[RawEntry]:
    """Read entries from a UTF-8 TSV file (`word\\tpos\\tdef` or `word\\tdef`)."""
    entries: list[RawEntry] = []
    text = path.read_text(encoding="utf-8")
    for line_no, raw_line in enumerate(text.splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        parts = raw_line.split("\t")
        if len(parts) == 2:
            word = parts[0]
            pos, definition = extract_leading_pos(parts[1])
        elif len(parts) >= 3:
            word = parts[0]
            pos = parse_pos_tag(parts[1])
            definition = "\t".join(parts[2:]).strip()
        else:
            raise ValueError(f"{path}:{line_no}: expected 2 or 3 tab-separated columns")
        norm = normalize_headword(word)
        if not norm or not definition:
            continue
        entries.append(RawEntry(word=norm, pos=pos, definition=definition))
    return entries


def load_stardict_entries(idx_path: Path, dict_path: Path) -> list[RawEntry]:
    """Read entries from StarDict `.idx` (32-bit BE) + `.dict` or `.dict.dz` files."""
    idx_bytes = idx_path.read_bytes()
    dict_bytes = read_dict_payload_bytes(dict_path)
    entries: list[RawEntry] = []
    cur = 0
    total = len(idx_bytes)

    while cur < total:
        nul = idx_bytes.find(b"\x00", cur)
        if nul < 0 or nul + 9 > total:
            raise ValueError(f"truncated StarDict .idx entry at offset {cur}")
        raw_key = idx_bytes[cur:nul].decode("utf-8", errors="replace")
        offset, length = struct.unpack(">II", idx_bytes[nul + 1 : nul + 9])
        cur = nul + 9
        if offset + length > len(dict_bytes):
            raise ValueError(
                f"StarDict payload out of range for {raw_key!r}: {offset}+{length} > {len(dict_bytes)}"
            )
        raw_def = dict_bytes[offset : offset + length].decode("utf-8", errors="replace")
        norm = normalize_headword(raw_key)
        pos, clean_def = extract_leading_pos(raw_def)
        if not norm or not clean_def:
            continue
        entries.append(RawEntry(word=norm, pos=pos, definition=clean_def))
    return entries


def _merge_homograph_senses(senses: list[tuple[int, str]], max_def_len: int) -> tuple[int, bytes]:
    """Deterministically merge distinct homograph senses while preserving POS & readings."""
    primary_pos = 0
    unique_senses: list[tuple[int, str]] = []
    seen_texts: set[str] = set()
    for pos, text in senses:
        clean = text.strip()
        if not clean:
            continue
        if primary_pos == 0 and pos != 0:
            primary_pos = pos
        if clean not in seen_texts:
            seen_texts.add(clean)
            unique_senses.append((pos, clean))

    if not unique_senses:
        return 0, b""
    if len(unique_senses) == 1:
        pos0, def0 = unique_senses[0]
        return pos0 & 0xFF, utf8_truncate(def0, max_def_len)

    parts: list[str] = []
    distinct_pos = {p for p, _ in unique_senses if p != 0}
    show_pos = len(distinct_pos) > 1
    for idx, (pos, clean) in enumerate(unique_senses, 1):
        if show_pos and pos in POS_NAMES and pos != 0:
            parts.append(f"{idx}. ({POS_NAMES[pos]}) {clean}")
        else:
            parts.append(f"{idx}. {clean}")
    merged = " | ".join(parts)
    return primary_pos & 0xFF, utf8_truncate(merged, max_def_len)


def build_rdic_bytes(
    entries: list[RawEntry],
    lang_code: str = "en",
    title: str = "English Core",
    *,
    max_def_len: int = MAX_DEF_LEN,
    merge_homographs: bool = True,
    use_v2_hash2: bool = False,
) -> bytes:
    """Compile normalized entries into a deterministic `"RDIC"` v1 or v2 binary pack."""
    if max_def_len < 1 or max_def_len > 65535:
        raise ValueError(f"max_def_len out of u16 range: {max_def_len}")

    grouped: dict[bytes, list[tuple[int, str]]] = {}
    for entry in entries:
        hw_bytes = utf8_truncate(normalize_headword(entry.word), MAX_WORD_LEN)
        if not hw_bytes:
            continue
        clean_def = entry.definition.strip()
        if not clean_def:
            continue
        if hw_bytes not in grouped:
            grouped[hw_bytes] = [(entry.pos & 0xFF, clean_def)]
        elif merge_homographs:
            grouped[hw_bytes].append((entry.pos & 0xFF, clean_def))

    compiled: list[tuple[bytes, int, bytes]] = []
    for hw_bytes, senses in grouped.items():
        pos, def_bytes = _merge_homograph_senses(senses, max_def_len)
        if def_bytes:
            compiled.append((hw_bytes, pos, def_bytes))

    if use_v2_hash2:
        compiled.sort(key=lambda item: (rdic_bucket_key(item[0], True), item[0]))
    else:
        compiled.sort(key=lambda item: item[0])

    entry_count = len(compiled)
    version = RDIC_VERSION_V2 if use_v2_hash2 else RDIC_VERSION
    flags = RDIC_FLAG_HASH2_BUCKETS if use_v2_hash2 else 0

    index_offset = RDIC_MIN_INDEX_OFFSET
    index_size = entry_count * RDIC_INDEX_RECORD_SIZE
    data_offset = index_offset + index_size

    bucket_starts = [0] * RDIC_PREFIX_BUCKETS
    bucket_counts = [0] * RDIC_PREFIX_BUCKETS

    index_buf = bytearray()
    data_buf = bytearray()

    for idx, (hw_bytes, pos, def_bytes) in enumerate(compiled):
        bk = rdic_bucket_key(hw_bytes, use_v2_hash2)
        if bucket_counts[bk] == 0:
            bucket_starts[bk] = idx
        bucket_counts[bk] += 1

        hw_off = len(data_buf)
        data_buf.extend(hw_bytes)
        def_off = len(data_buf)
        data_buf.extend(def_bytes)

        prefix4 = hw_bytes[:4].ljust(4, b"\x00")
        index_buf.extend(
            struct.pack(
                "<IIBBH4s",
                hw_off,
                def_off,
                len(hw_bytes),
                pos,
                len(def_bytes),
                prefix4,
            )
        )

    data_size = len(data_buf)
    total_size = data_offset + data_size

    lang_raw = lang_code.encode("ascii", errors="ignore")[:8].ljust(8, b"\x00")
    title_raw = title.encode("ascii", errors="ignore")[:24].ljust(24, b"\x00")

    bucket_buf = bytearray()
    for b in range(RDIC_PREFIX_BUCKETS):
        bucket_buf.extend(struct.pack("<II", bucket_starts[b], bucket_counts[b]))

    body_after_crc = lang_raw + title_raw + bytes(bucket_buf) + bytes(index_buf) + bytes(data_buf)
    crc32 = zlib.crc32(body_after_crc) & 0xFFFFFFFF

    header_prefix = struct.pack(
        "<4sHHIIIIII",
        RDIC_MAGIC,
        version,
        flags,
        entry_count,
        index_offset,
        data_offset,
        data_size,
        total_size,
        crc32,
    )
    out = header_prefix + body_after_crc
    assert len(out) == total_size
    return out


def verify_rdic_bytes(blob: bytes) -> dict[str, object]:
    """Validate header, CRC-32, bucket table, sorted order, and payload bounds."""
    if len(blob) < RDIC_MIN_INDEX_OFFSET:
        raise ValueError("file smaller than minimum RDIC header + prefix table")
    (
        magic,
        version,
        flags,
        entry_count,
        index_offset,
        data_offset,
        data_size,
        total_size,
        crc32,
    ) = struct.unpack("<4sHHIIIIII", blob[:32])
    if magic != RDIC_MAGIC:
        raise ValueError(f"bad magic: {magic!r}")
    if version not in (RDIC_VERSION, RDIC_VERSION_V2):
        raise ValueError(f"unsupported version: {version}")
    if total_size != len(blob):
        raise ValueError(f"total_size mismatch: header={total_size} actual={len(blob)}")
    if index_offset < RDIC_MIN_INDEX_OFFSET:
        raise ValueError(f"invalid index_offset: {index_offset}")
    if index_offset + entry_count * RDIC_INDEX_RECORD_SIZE > data_offset:
        raise ValueError("index overlaps data section")
    if data_offset + data_size > total_size:
        raise ValueError("data section exceeds total_size")

    actual_crc = zlib.crc32(blob[32:total_size]) & 0xFFFFFFFF
    if actual_crc != crc32:
        raise ValueError(f"CRC-32 mismatch: expected=0x{crc32:08x} actual=0x{actual_crc:08x}")

    lang = blob[32:40].split(b"\x00", 1)[0].decode("ascii")
    title = blob[40:64].split(b"\x00", 1)[0].decode("ascii")
    use_hash2 = version >= RDIC_VERSION_V2 and (flags & RDIC_FLAG_HASH2_BUCKETS) != 0

    prev_key: tuple[int, bytes] | None = None
    observed_counts = [0] * RDIC_PREFIX_BUCKETS
    observed_starts = [0] * RDIC_PREFIX_BUCKETS

    for idx in range(entry_count):
        rec_off = index_offset + idx * RDIC_INDEX_RECORD_SIZE
        hw_off, def_off, word_len, pos, def_len, prefix4 = struct.unpack(
            "<IIBBH4s", blob[rec_off : rec_off + RDIC_INDEX_RECORD_SIZE]
        )
        if word_len == 0 or word_len > MAX_WORD_LEN:
            raise ValueError(f"invalid word_len at index {idx}: {word_len}")
        if hw_off + word_len > data_size or def_off + def_len > data_size:
            raise ValueError(f"payload out of bounds at index {idx}")
        hw = blob[data_offset + hw_off : data_offset + hw_off + word_len]
        if hw[:4].ljust(4, b"\x00") != prefix4:
            raise ValueError(f"prefix mismatch at index {idx}")
        bk = rdic_bucket_key(hw, use_hash2)
        cur_key = (bk, hw)
        if prev_key is not None and cur_key <= prev_key:
            raise ValueError(f"index not strictly sorted at {idx}: {cur_key!r} <= {prev_key!r}")
        prev_key = cur_key
        if observed_counts[bk] == 0:
            observed_starts[bk] = idx
        observed_counts[bk] += 1

    for b in range(RDIC_PREFIX_BUCKETS):
        boff = RDIC_PREFIX_TABLE_OFFSET + b * RDIC_BUCKET_SIZE
        b_start, b_count = struct.unpack("<II", blob[boff : boff + RDIC_BUCKET_SIZE])
        if b_start != observed_starts[b] or b_count != observed_counts[b]:
            raise ValueError(
                f"bucket {b} mismatch: header=({b_start},{b_count}) actual=({observed_starts[b]},{observed_counts[b]})"
            )

    return {
        "version": version,
        "flags": flags,
        "entry_count": entry_count,
        "total_size": total_size,
        "crc32": crc32,
        "lang": lang,
        "title": title,
    }


def lookup_rdic_bytes(blob: bytes, query: str) -> tuple[str, int, str] | None:
    """Reference binary-search lookup matching `src/apps/reader/sd_dict.zig`."""
    norm = normalize_headword(query).encode("utf-8")
    if not norm or len(norm) > MAX_WORD_LEN:
        return None
    _, version, flags, entry_count, index_offset, data_offset, data_size, _, _ = struct.unpack(
        "<4sHHIIIIII", blob[:32]
    )
    if entry_count == 0:
        return None
    use_hash2 = version >= RDIC_VERSION_V2 and (flags & RDIC_FLAG_HASH2_BUCKETS) != 0
    bk = rdic_bucket_key(norm, use_hash2)
    boff = RDIC_PREFIX_TABLE_OFFSET + bk * RDIC_BUCKET_SIZE
    b_start, b_count = struct.unpack("<II", blob[boff : boff + RDIC_BUCKET_SIZE])
    if b_count == 0:
        return None

    lo = b_start
    hi = b_start + b_count
    while lo < hi:
        mid = lo + (hi - lo) // 2
        rec_off = index_offset + mid * RDIC_INDEX_RECORD_SIZE
        hw_off, def_off, word_len, pos, def_len, prefix4 = struct.unpack(
            "<IIBBH4s", blob[rec_off : rec_off + RDIC_INDEX_RECORD_SIZE]
        )
        cmp_len = min(4, len(norm), word_len)
        if norm[:cmp_len] < prefix4[:cmp_len]:
            hi = mid
            continue
        if norm[:cmp_len] > prefix4[:cmp_len]:
            lo = mid + 1
            continue
        if len(norm) <= 4 or word_len <= 4:
            if len(norm) < word_len:
                hi = mid
                continue
            if len(norm) > word_len:
                lo = mid + 1
                continue
            hw_bytes = norm
        else:
            if hw_off + word_len > data_size:
                return None
            hw_bytes = blob[data_offset + hw_off : data_offset + hw_off + word_len]
            if norm < hw_bytes:
                hi = mid
                continue
            if norm > hw_bytes:
                lo = mid + 1
                continue

        if def_off + def_len > data_size:
            return None
        def_bytes = blob[data_offset + def_off : data_offset + def_off + def_len]
        return hw_bytes.decode("utf-8"), pos, def_bytes.decode("utf-8")
    return None


def write_sample_stardict(
    idx_path: Path,
    dict_path: Path,
    rows: list[tuple[str, str]],
    *,
    compress_dz: bool = False,
) -> None:
    idx_out = bytearray()
    dict_out = bytearray()
    for word, definition in sorted(rows, key=lambda r: r[0].lower()):
        w_bytes = word.encode("utf-8")
        d_bytes = definition.encode("utf-8")
        offset = len(dict_out)
        dict_out.extend(d_bytes)
        idx_out.extend(w_bytes + b"\x00" + struct.pack(">II", offset, len(d_bytes)))
    idx_path.write_bytes(bytes(idx_out))
    payload = bytes(dict_out)
    dict_path.write_bytes(gzip.compress(payload) if compress_dz else payload)


def run_selftest() -> int:
    """Verify TSV, StarDict `.dict` & `.dict.dz`, homograph merging, >=1024 B defs, and v1/v2 RDIC."""
    long_def = "A" * 400 + " detailed etymology and usage notes " + "B" * 450
    assert len(long_def.encode("utf-8")) > 800

    sample_tsv = "\n".join(
        [
            "# Sample RA8 dictionary lexicon",
            "alacrity\tn.\tBrisk and cheerful readiness.",
            "arc\tn.\tA curved line segment.",
            "arc\tv.\tTo move along a curved trajectory.",
            "arch\tn.\tA curved symmetrical structure.",
            "archipelago\tn.\tA group or chain of islands.",
            "ephemeral\tadj.\tLasting for a very short time.",
            "glacier\tn.\tA slowly moving river of compacted ice.",
            "resolve\tv.\tTo settle or find a firm solution.",
            "solitude\tn.\tThe state of being alone.",
            f"verbose\tadj.\t{long_def}",
            "zenith\tn.\tThe highest point reached in the sky.",
        ]
    )

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        tsv_path = root / "sample.tsv"
        tsv_path.write_text(sample_tsv + "\n", encoding="utf-8")

        entries = load_tsv_entries(tsv_path)
        pack_a = build_rdic_bytes(entries, lang_code="en", title="Selftest EN")
        pack_b = build_rdic_bytes(entries, lang_code="en", title="Selftest EN")
        assert pack_a == pack_b, "RDIC compiler output is not byte-for-byte deterministic"

        meta = verify_rdic_bytes(pack_a)
        assert meta["entry_count"] == 10, f"expected 10 unique entries, got {meta['entry_count']}"

        # Homograph merging preserves both noun and verb senses of "arc" instead of discarding the second!
        hit_arc = lookup_rdic_bytes(pack_a, "arc")
        assert hit_arc is not None
        assert "curved line segment" in hit_arc[2] and "curved trajectory" in hit_arc[2], f"homograph dropped: {hit_arc}"

        # >= 1024 B definition budget preserves full 886-byte definition without legacy 192 B truncation!
        hit_verbose = lookup_rdic_bytes(pack_a, "verbose")
        assert hit_verbose is not None and len(hit_verbose[2]) == len(long_def), f"def truncated: {len(hit_verbose[2])}"

        # Legacy --no-merge-homographs option still supported.
        pack_nomerge = build_rdic_bytes(entries, lang_code="en", title="NoMerge", merge_homographs=False)
        hit_arc_nm = lookup_rdic_bytes(pack_nomerge, "arc")
        assert hit_arc_nm is not None and hit_arc_nm[2] == "A curved line segment."

        # Corruption detection.
        bad = bytearray(pack_a)
        bad[-1] ^= 0x55
        try:
            verify_rdic_bytes(bytes(bad))
            raise AssertionError("corrupt pack passed verification")
        except ValueError:
            pass

        # StarDict .idx + gzip-compressed .dict.dz round-trip (`RA8FW-2557`)!
        sd_idx = root / "mini.idx"
        sd_dict_dz = root / "mini.dict.dz"
        write_sample_stardict(
            sd_idx,
            sd_dict_dz,
            [
                ("Beacon", "n. A guiding light on a high point."),
                ("Kindle", "v. To ignite or arouse an emotion."),
                ("Quasar", "n. An extremely luminous active galactic nucleus."),
                ("Lead", "n. A dense malleable metallic element."),
                ("Lead", "v. To guide or direct on a course."),
            ],
            compress_dz=True,
        )
        sd_entries = load_stardict_entries(sd_idx, sd_dict_dz)
        sd_pack = build_rdic_bytes(sd_entries, lang_code="en", title="StarDict DZ")
        sd_meta = verify_rdic_bytes(sd_pack)
        assert sd_meta["entry_count"] == 4
        hit_lead = lookup_rdic_bytes(sd_pack, "lead")
        assert hit_lead is not None and "metallic" in hit_lead[2] and "guide" in hit_lead[2]

        # Japanese UTF-8 TSV with multi-reading kanji homograph + RDIC v2 hash2 buckets.
        ja_tsv = root / "ja.tsv"
        ja_tsv.write_text(
            "\n".join(
                [
                    "\u65e5\u672c\u8a9e\tn.\tJapanese language.",
                    "\u751f\tn.\t[nama] raw, fresh.",
                    "\u751f\tn.\t[sei] life, living.",
                    "\u66f8\u304f\tv.\tTo write.",
                    "\u8aad\u3080\tv.\tTo read.",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        ja_entries = load_tsv_entries(ja_tsv)
        ja_pack_v2 = build_rdic_bytes(ja_entries, lang_code="ja", title="Selftest JA v2", use_v2_hash2=True)
        ja_meta = verify_rdic_bytes(ja_pack_v2)
        assert ja_meta["version"] == RDIC_VERSION_V2 and ja_meta["entry_count"] == 4
        hit_sei = lookup_rdic_bytes(ja_pack_v2, "\u751f")
        assert hit_sei is not None and "[nama]" in hit_sei[2] and "[sei]" in hit_sei[2]

    print("build_dict_pack.py --selftest: ALL PASS (TSV + StarDict .dict.dz + homograph merge + 1024B defs + v1/v2)")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Compile TSV or StarDict (.dict/.dict.dz) packs into deterministic RDIC v1/v2."
    )
    parser.add_argument("--tsv", type=Path, help="Input TSV dictionary path")
    parser.add_argument("--stardict-idx", type=Path, help="Input StarDict .idx path")
    parser.add_argument("--stardict-dict", type=Path, help="Input StarDict .dict or .dict.dz path")
    parser.add_argument("--output", "-o", type=Path, help="Output .rdic file path")
    parser.add_argument("--lang", default="en", help="ISO language code (max 8 ASCII bytes)")
    parser.add_argument("--title", default="English Core", help="Pack title (max 24 ASCII bytes)")
    parser.add_argument("--max-def-len", type=int, default=MAX_DEF_LEN, help="Max UTF-8 definition bytes (default 1024)")
    parser.add_argument("--no-merge-homographs", action="store_true", help="Disable homograph sense merging")
    parser.add_argument("--v2", action="store_true", help="Emit RDIC v2 with 2-byte hash buckets (best for CJK)")
    parser.add_argument("--verify", type=Path, help="Verify an existing .rdic file")
    parser.add_argument("--lookup", help="Look up a word inside --verify pack")
    parser.add_argument("--selftest", action="store_true", help="Run built-in self-tests")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    if args.verify is not None:
        blob = args.verify.read_bytes()
        meta = verify_rdic_bytes(blob)
        print(
            f"OK {args.verify}: RDIC v{meta['version']} entries={meta['entry_count']} "
            f"bytes={meta['total_size']} crc32=0x{meta['crc32']:08x} lang={meta['lang']!r}"
        )
        if args.lookup is not None:
            hit = lookup_rdic_bytes(blob, args.lookup)
            if hit is None:
                print(f"MISS: {args.lookup!r}")
                return 1
            hw, pos, definition = hit
            print(f"HIT: {hw} ({POS_NAMES.get(pos, 'unknown')}) {definition}")
        return 0

    entries: list[RawEntry] = []
    if args.tsv is not None:
        entries.extend(load_tsv_entries(args.tsv))
    if args.stardict_idx is not None or args.stardict_dict is not None:
        if args.stardict_idx is None or args.stardict_dict is None:
            parser.error("--stardict-idx and --stardict-dict must be provided together")
        entries.extend(load_stardict_entries(args.stardict_idx, args.stardict_dict))

    if not entries or args.output is None:
        parser.error("provide (--tsv or --stardict-idx/--stardict-dict) with --output, or --verify / --selftest")

    blob = build_rdic_bytes(
        entries,
        lang_code=args.lang,
        title=args.title,
        max_def_len=args.max_def_len,
        merge_homographs=not args.no_merge_homographs,
        use_v2_hash2=args.v2,
    )
    meta = verify_rdic_bytes(blob)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(blob)
    print(
        f"Wrote {args.output}: RDIC v{meta['version']} {meta['entry_count']} entries, "
        f"{meta['total_size']} bytes, crc32=0x{meta['crc32']:08x}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
