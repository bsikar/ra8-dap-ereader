#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Zero-dependency `.fwapp` v3 package builder & inspector for `bsikar/ra8-dap-ereader`.
Matches the exact 196-byte `"FWAP"` v3 binary header in `src/board/app_installer.zig`.
"""

from __future__ import annotations

import argparse
import struct
import sys
import zlib
from pathlib import Path

MAGIC = b"FWAP"
FORMAT_VERSION = 3
ABI_VERSION = 3
HEADER_SIZE = 196
SIG_SIZE = 64
MAX_CODE_SIZE = 256 * 1024
MAX_DATA_SIZE = 128 * 1024

PERMISSIONS = {
    "storage_read": 1 << 0,
    "storage_write": 1 << 1,
    "audio_out": 1 << 2,
    "wifi": 1 << 3,
    "bluetooth": 1 << 4,
    "camera": 1 << 5,
    "frontlight": 1 << 6,
}
KNOWN_PERMS_MASK = sum(PERMISSIONS.values())

# Minimal Thumb-2 stub: `movs r0, #0; bx lr` (4 bytes)
DEFAULT_DEMO_CODE = bytes([0x00, 0x20, 0x70, 0x47])


def _encode_fixed_ascii(value: str, max_len: int, field_name: str, allow_empty: bool = False) -> bytes:
    raw = value.encode("ascii")
    if not allow_empty and len(raw) == 0:
        raise ValueError(f"{field_name} must not be empty")
    if len(raw) > max_len:
        raise ValueError(f"{field_name} exceeds {max_len} ASCII bytes: {len(raw)}")
    for ch in raw:
        if ch < 0x20 or ch > 0x7E:
            raise ValueError(f"{field_name} contains non-printable ASCII byte 0x{ch:02x}")
    return raw.ljust(max_len, b"\x00")


def parse_permissions(spec: str) -> int:
    """Parse comma-separated permission names or an integer bitmask."""
    text = spec.strip()
    if not text or text.lower() == "none":
        return 0
    try:
        mask = int(text, 0)
    except ValueError:
        mask = 0
        for token in text.split(","):
            name = token.strip().lower()
            if not name:
                continue
            if name not in PERMISSIONS:
                valid = ", ".join(PERMISSIONS.keys())
                raise ValueError(f"unknown permission {name!r}; expected one of: {valid}")
            mask |= PERMISSIONS[name]
    if mask & ~KNOWN_PERMS_MASK:
        raise ValueError(f"permissions mask 0x{mask:x} sets unknown bits")
    return mask


def pack_fwapp(
    *,
    app_id: str,
    name: str,
    version: str = "0.1.0",
    author: str = "RA8 Developer",
    permissions_mask: int = 0,
    code: bytes = DEFAULT_DEMO_CODE,
    data: bytes = b"",
    abi_version: int = ABI_VERSION,
    entry_offset: int = 0,
    sig_ed25519: bytes = b"\x00" * SIG_SIZE,
) -> bytes:
    """Build a valid `"FWAP"` v3 binary package matching `src/board/app_installer.zig`."""
    if not code:
        raise ValueError("code payload must not be empty")
    if len(code) > MAX_CODE_SIZE:
        raise ValueError(f"code size {len(code)} exceeds {MAX_CODE_SIZE}")
    if len(data) > MAX_DATA_SIZE:
        raise ValueError(f"data size {len(data)} exceeds {MAX_DATA_SIZE}")
    if entry_offset < 0 or entry_offset >= len(code):
        raise ValueError(f"entry_offset {entry_offset} must be < code_size {len(code)}")
    if len(sig_ed25519) != SIG_SIZE:
        raise ValueError(f"sig_ed25519 must be exactly {SIG_SIZE} bytes")
    if permissions_mask & ~KNOWN_PERMS_MASK:
        raise ValueError(f"permissions_mask 0x{permissions_mask:x} has unknown bits")

    id_bytes = _encode_fixed_ascii(app_id, 24, "app_id", allow_empty=False)
    for b in id_bytes.rstrip(b"\x00"):
        ch = chr(b)
        if not (ch.isalnum() or ch in ".-_"):
            raise ValueError(f"app_id contains invalid character {ch!r}")
    name_bytes = _encode_fixed_ascii(name, 32, "name", allow_empty=False)
    ver_bytes = _encode_fixed_ascii(version, 16, "version", allow_empty=False)
    author_bytes = _encode_fixed_ascii(author, 24, "author", allow_empty=True)

    payload = code + data
    payload_crc32 = zlib.crc32(payload) & 0xFFFFFFFF

    header_body = struct.pack(
        "<4sII24s32s16s24sIIIII64s",
        MAGIC,
        FORMAT_VERSION,
        abi_version,
        id_bytes,
        name_bytes,
        ver_bytes,
        author_bytes,
        permissions_mask,
        len(code),
        len(data),
        entry_offset,
        payload_crc32,
        sig_ed25519,
    )
    assert len(header_body) == 192
    header_crc32 = zlib.crc32(header_body) & 0xFFFFFFFF
    header = header_body + struct.pack("<I", header_crc32)
    assert len(header) == HEADER_SIZE
    return header + payload


def inspect_fwapp(raw: bytes) -> dict[str, object]:
    """Decode and validate a `.fwapp` v3 binary image."""
    if len(raw) < HEADER_SIZE:
        raise ValueError(f"truncated header ({len(raw)} < {HEADER_SIZE} bytes)")
    magic, fmt_ver, abi_ver, id_b, name_b, ver_b, author_b, perms, code_sz, data_sz, entry_off, pay_crc, sig_b, hdr_crc = struct.unpack(
        "<4sII24s32s16s24sIIIII64sI", raw[:HEADER_SIZE]
    )
    if magic != MAGIC:
        raise ValueError(f"bad magic {magic!r}")
    if fmt_ver != FORMAT_VERSION:
        raise ValueError(f"unsupported format_version {fmt_ver}")
    calc_hdr_crc = zlib.crc32(raw[:192]) & 0xFFFFFFFF
    if hdr_crc != calc_hdr_crc:
        raise ValueError(f"header CRC mismatch (stored 0x{hdr_crc:08x}, calc 0x{calc_hdr_crc:08x})")
    payload = raw[HEADER_SIZE:]
    if len(payload) != code_sz + data_sz:
        raise ValueError(f"payload size mismatch ({len(payload)} != {code_sz + data_sz})")
    calc_pay_crc = zlib.crc32(payload) & 0xFFFFFFFF
    if pay_crc != calc_pay_crc:
        raise ValueError(f"payload CRC mismatch (stored 0x{pay_crc:08x}, calc 0x{calc_pay_crc:08x})")

    active_perms = [k for k, bit in PERMISSIONS.items() if perms & bit]
    sig_kind = "DEV UNSIGNED" if sig_b == b"\x00" * SIG_SIZE else "SIGNED (Ed25519)"
    return {
        "format_version": fmt_ver,
        "abi_version": abi_ver,
        "app_id": id_b.split(b"\x00", 1)[0].decode("ascii"),
        "name": name_b.split(b"\x00", 1)[0].decode("ascii"),
        "version": ver_b.split(b"\x00", 1)[0].decode("ascii"),
        "author": author_b.split(b"\x00", 1)[0].decode("ascii"),
        "permissions_mask": perms,
        "permissions": active_perms,
        "code_size": code_sz,
        "data_size": data_sz,
        "entry_offset": entry_off,
        "total_size": len(raw),
        "signature": sig_kind,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Pack or inspect a v3 .fwapp package for ra8-dap-ereader."
    )
    parser.add_argument("--inspect", type=Path, help="Inspect an existing .fwapp file")
    parser.add_argument("--app-id", default="hello.fwapp", help="App ID (max 24 ASCII chars)")
    parser.add_argument("--name", default="Hello E-Reader", help="Display name (max 32 ASCII chars)")
    parser.add_argument("--version", default="0.1.0", help="Semantic version (max 16 ASCII chars)")
    parser.add_argument("--author", default="RA8 Developer", help="Author (max 24 ASCII chars)")
    parser.add_argument(
        "--permissions",
        default="storage_read,frontlight",
        help="Comma-separated permissions (storage_read,storage_write,audio_out,wifi,bluetooth,camera,frontlight) or integer mask",
    )
    parser.add_argument("--abi-version", type=int, default=ABI_VERSION, help="Host ABI version (default 3)")
    parser.add_argument("--entry-offset", type=int, default=0, help="Entry offset inside code segment")
    parser.add_argument("--code", type=Path, help="Path to compiled flat code binary (omit for built-in Thumb stub)")
    parser.add_argument("--data", type=Path, help="Optional path to initialized data binary")
    parser.add_argument("--out", type=Path, default=Path("HELLO.FWAPP"), help="Output .fwapp path")
    args = parser.parse_args(argv)

    if args.inspect is not None:
        info = inspect_fwapp(args.inspect.read_bytes())
        for key, val in info.items():
            print(f"{key}: {val}")
        return 0

    code_bytes = args.code.read_bytes() if args.code is not None else DEFAULT_DEMO_CODE
    data_bytes = args.data.read_bytes() if args.data is not None else b""
    perms_mask = parse_permissions(args.permissions)

    pkg = pack_fwapp(
        app_id=args.app_id,
        name=args.name,
        version=args.version,
        author=args.author,
        permissions_mask=perms_mask,
        code=code_bytes,
        data=data_bytes,
        abi_version=args.abi_version,
        entry_offset=args.entry_offset,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(pkg)
    print(
        f"Wrote {args.out} ({len(pkg)} bytes, app_id={args.app_id!r}, "
        f"permissions=0x{perms_mask:02x}, status=DEV UNSIGNED)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
