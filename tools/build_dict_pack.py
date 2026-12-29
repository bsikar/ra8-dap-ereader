#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Deterministic compiler and verifier for the RA8 E-Reader `"RDIC"` v1 binary
dictionary pack format (`/DICTS/EN.RDIC`).

Supports compiling from:
- TSV lexicon (`word<TAB>pos<TAB>definition` or `word<TAB>definition`)
- Uncompressed StarDict `.idx` + `.dict` files (big-endian u32 offset/size)

Binary layout (`"RDIC"` v1, little-endian):
- Header (64 bytes):
    magic[4]="RDIC", version(u16)=1, flags(u16)=0, entry_count(u32),
    index_offset(u32), data_offset(u32), data_size(u32), total_size(u32),
    crc32(u32 over bytes [32..total_size]), lang_code[8], title[24]
- Prefix bucket table (256 * 8 = 2048 bytes at offset 64):
    per first byte (0..255): start_index(u32), count(u32)
- Sorted index table (entry_count * 16 bytes at index_offset):
    headword_offset(u32), def_offset(u32), word_len(u8), pos(u8),
    def_len(u16), word_prefix[4]
- Payload data section (data_size bytes at data_offset):
    inline UTF-8 headwords and definitions
"""

from __future__ import annotations

import argparse
import struct
import sys
import tempfile
import zlib
from dataclasses import dataclass
from pathlib import Path

RDIC_MAGIC = b"RDIC"
RDIC_VERSION = 1
RDIC_HEADER_SIZE = 64
RDIC_PREFIX_BUCKETS = 256
RDIC_BUCKET_SIZE = 8
RDIC_PREFIX_TABLE_OFFSET = RDIC_HEADER_SIZE
RDIC_MIN_INDEX_OFFSET = RDIC_PREFIX_TABLE_OFFSET + RDIC_PREFIX_BUCKETS * RDIC_BUCKET_SIZE
RDIC_INDEX_RECORD_SIZE = 16

MAX_WORD_LEN = 48
MAX_DEF_LEN = 192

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
    """Read entries from uncompressed StarDict `.idx` (32-bit BE) + `.dict` files."""
    idx_bytes = idx_path.read_bytes()
    dict_bytes = dict_path.read_bytes()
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


def build_rdic_bytes(
    entries: list[RawEntry],
    lang_code: str = "en",
    title: str = "English Core",
) -> bytes:
    """Compile normalized entries into a deterministic `"RDIC"` v1 binary pack."""
    # Deduplicate deterministically by UTF-8 headword bytes (first wins after input scan,
    # then sort strictly by raw UTF-8 headword bytes for binary search).
    dedup: dict[bytes, tuple[int, bytes]] = {}
    for entry in entries:
        hw_bytes = utf8_truncate(normalize_headword(entry.word), MAX_WORD_LEN)
        if not hw_bytes:
            continue
        def_bytes = utf8_truncate(entry.definition.strip(), MAX_DEF_LEN)
        if not def_bytes:
            continue
        if hw_bytes not in dedup:
            dedup[hw_bytes] = (entry.pos & 0xFF, def_bytes)

    sorted_items = sorted(dedup.items(), key=lambda kv: kv[0])
    entry_count = len(sorted_items)

    index_offset = RDIC_MIN_INDEX_OFFSET
    index_size = entry_count * RDIC_INDEX_RECORD_SIZE
    data_offset = index_offset + index_size

    bucket_starts = [0] * RDIC_PREFIX_BUCKETS
    bucket_counts = [0] * RDIC_PREFIX_BUCKETS

    index_buf = bytearray()
    data_buf = bytearray()

    for idx, (hw_bytes, (pos, def_bytes)) in enumerate(sorted_items):
        fb = hw_bytes[0]
        if bucket_counts[fb] == 0:
            bucket_starts[fb] = idx
        bucket_counts[fb] += 1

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
        RDIC_VERSION,
        0,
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
    if version != RDIC_VERSION:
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

    # Verify strict lexicographic sort order and bucket invariants.
    prev_hw: bytes | None = None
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
        if prev_hw is not None and hw <= prev_hw:
            raise ValueError(f"index not strictly sorted at {idx}: {hw!r} <= {prev_hw!r}")
        prev_hw = hw
        fb = hw[0]
        if observed_counts[fb] == 0:
            observed_starts[fb] = idx
        observed_counts[fb] += 1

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
    _, _, _, entry_count, index_offset, data_offset, data_size, _, _ = struct.unpack(
        "<4sHHIIIIII", blob[:32]
    )
    if entry_count == 0:
        return None
    boff = RDIC_PREFIX_TABLE_OFFSET + norm[0] * RDIC_BUCKET_SIZE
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


def write_sample_stardict(idx_path: Path, dict_path: Path, rows: list[tuple[str, str]]) -> None:
    idx_out = bytearray()
    dict_out = bytearray()
    for word, definition in sorted(rows, key=lambda r: r[0].lower()):
        w_bytes = word.encode("utf-8")
        d_bytes = definition.encode("utf-8")
        offset = len(dict_out)
        dict_out.extend(d_bytes)
        idx_out.extend(w_bytes + b"\x00" + struct.pack(">II", offset, len(d_bytes)))
    idx_path.write_bytes(bytes(idx_out))
    dict_path.write_bytes(bytes(dict_out))


def run_selftest() -> int:
    """Generate a compact sample pack from TSV and StarDict, verify determinism & round-trip."""
    sample_tsv = "\n".join(
        [
            "# Sample RA8 dictionary lexicon",
            "alacrity\tn.\tBrisk and cheerful readiness.",
            "arc\tn.\tA curved line segment.",
            "arch\tn.\tA curved symmetrical structure.",
            "archipelago\tn.\tA group or chain of islands.",
            "ephemeral\tadj.\tLasting for a very short time.",
            "glacier\tn.\tA slowly moving river of compacted ice.",
            "resolve\tv.\tTo settle or find a firm solution.",
            "solitude\tn.\tThe state of being alone.",
            "zenith\tn.\tThe highest point reached in the sky.",
            "arc\tn.\tDuplicate entry should be ignored deterministically.",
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

        out_path = root / "EN.RDIC"
        out_path.write_bytes(pack_a)
        meta = verify_rdic_bytes(out_path.read_bytes())
        assert meta["entry_count"] == 9, f"expected 9 unique entries, got {meta['entry_count']}"
        assert meta["lang"] == "en"
        assert meta["title"] == "Selftest EN"

        # Round-trip lookups covering prefix collisions (arc/arch/archipelago), first, last, misses.
        expected = {
            "alacrity": (1, "Brisk and cheerful readiness."),
            "arc": (1, "A curved line segment."),
            "arch": (1, "A curved symmetrical structure."),
            "archipelago": (1, "A group or chain of islands."),
            "EPHEMERAL!": (3, "Lasting for a very short time."),
            "resolve": (2, "To settle or find a firm solution."),
            "zenith": (1, "The highest point reached in the sky."),
        }
        for q, (exp_pos, exp_def) in expected.items():
            hit = lookup_rdic_bytes(pack_a, q)
            assert hit is not None, f"missing expected word {q!r}"
            hw, pos, definition = hit
            assert pos == exp_pos, f"{q!r}: pos {pos} != {exp_pos}"
            assert definition == exp_def, f"{q!r}: def {definition!r} != {exp_def!r}"
            assert hw == normalize_headword(q)

        for miss in ("", "ar", "arche", "archipelagos", "zzzz"):
            assert lookup_rdic_bytes(pack_a, miss) is None, f"unexpected hit for {miss!r}"

        # Corruption detection.
        bad = bytearray(pack_a)
        bad[-1] ^= 0x55
        try:
            verify_rdic_bytes(bytes(bad))
            raise AssertionError("corrupt pack passed verification")
        except ValueError:
            pass

        # StarDict .idx/.dict -> .rdic compilation round-trip.
        sd_idx = root / "mini.idx"
        sd_dict = root / "mini.dict"
        write_sample_stardict(
            sd_idx,
            sd_dict,
            [
                ("Beacon", "n. A guiding light on a high point."),
                ("Kindle", "v. To ignite or arouse an emotion."),
                ("Quasar", "n. An extremely luminous active galactic nucleus."),
            ],
        )
        sd_entries = load_stardict_entries(sd_idx, sd_dict)
        sd_pack = build_rdic_bytes(sd_entries, lang_code="en", title="StarDict Mini")
        sd_meta = verify_rdic_bytes(sd_pack)
        assert sd_meta["entry_count"] == 3
        hit_k = lookup_rdic_bytes(sd_pack, "kindle")
        assert hit_k == ("kindle", 2, "To ignite or arouse an emotion."), f"unexpected {hit_k}"

        # Japanese UTF-8 TSV -> JA.RDIC round-trip + CJK delimiter trimming.
        ja_tsv = root / "ja.tsv"
        ja_tsv.write_text(
            "\n".join(
                [
                    "\u65e5\u672c\u8a9e\tn.\tJapanese language.",
                    "\u66f8\u304f\tv.\tTo write.",
                    "\u7f8e\u3057\u3044\tadj.\tBeautiful.",
                    "\u8aad\u3080\tv.\tTo read.",
                    "\u96fb\u5b50\u66f8\u7c4d\tn.\tElectronic book.",
                    "\u98df\u3079\u308b\tv.\tTo eat.",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        ja_entries = load_tsv_entries(ja_tsv)
        ja_pack_a = build_rdic_bytes(ja_entries, lang_code="ja", title="Selftest JA")
        ja_pack_b = build_rdic_bytes(ja_entries, lang_code="ja", title="Selftest JA")
        assert ja_pack_a == ja_pack_b, "JA RDIC pack not deterministic"
        ja_meta = verify_rdic_bytes(ja_pack_a)
        assert ja_meta["entry_count"] == 6 and ja_meta["lang"] == "ja"
        assert lookup_rdic_bytes(ja_pack_a, "\u300c\u65e5\u672c\u8a9e\u300d") == (
            "\u65e5\u672c\u8a9e",
            1,
            "Japanese language.",
        )
        assert lookup_rdic_bytes(ja_pack_a, "\uff08\u96fb\u5b50\u66f8\u7c4d\uff09") == (
            "\u96fb\u5b50\u66f8\u7c4d",
            1,
            "Electronic book.",
        )

    print("build_dict_pack.py --selftest: ALL PASS (TSV + StarDict + JA -> RDIC v1 round-trip)")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Compile TSV or uncompressed StarDict packs into deterministic RDIC v1."
    )
    parser.add_argument("--tsv", type=Path, help="Input TSV dictionary path")
    parser.add_argument("--stardict-idx", type=Path, help="Input StarDict .idx path")
    parser.add_argument("--stardict-dict", type=Path, help="Input StarDict .dict path")
    parser.add_argument("--output", "-o", type=Path, help="Output .rdic file path")
    parser.add_argument("--lang", default="en", help="ISO language code (max 8 ASCII bytes)")
    parser.add_argument("--title", default="English Core", help="Pack title (max 24 ASCII bytes)")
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

    blob = build_rdic_bytes(entries, lang_code=args.lang, title=args.title)
    meta = verify_rdic_bytes(blob)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(blob)
    print(
        f"Wrote {args.output}: {meta['entry_count']} entries, "
        f"{meta['total_size']} bytes, crc32=0x{meta['crc32']:08x}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
