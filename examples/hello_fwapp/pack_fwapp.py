#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Zero-dependency `.fwapp` v3 package builder & inspector for `bsikar/ra8-dap-ereader`.
Matches the unified 224-byte `"FWAP"` v3 wire header shared with `ra8-firmware`
(`libs/os/fw_app` `HeaderV3` and `tools/fwapp_pack.zig`) and `src/board/app_installer.zig`.
"""

from __future__ import annotations

import argparse
import hashlib
import struct
from pathlib import Path

MAGIC = b"FWAP"
FORMAT_VERSION = 3
ABI_MAJOR = 3
ABI_MINOR = 0
HEADER_SIZE = 224
SIG_OFFSET = 160
SHA256_SIZE = 32
SIG_SIZE = 64
ICON_SIZE = 64
APP_ID_WIDTH = 32
DISPLAY_NAME_WIDTH = 32
MIN_STACK_SIZE = 1024
MAX_RAM_BYTES = 512 * 1024
MAX_STACK_BYTES = 64 * 1024
MAX_FLASH_BYTES = 1024 * 1024

FLAG_NONE = 0x0000
FLAG_PIC_CODE = 1 << 0
FLAG_XIP_CAPABLE = 1 << 1
FLAG_DEBUG_BUILD = 1 << 2
KNOWN_FLAGS = FLAG_PIC_CODE | FLAG_XIP_CAPABLE | FLAG_DEBUG_BUILD

# Canonical 64-bit capability bitmask matching `ra8-firmware` `fw_app` `CapMask`.
CAPABILITIES = {
    "display": 1 << 0,
    "fs": 1 << 1,
    "storage": 1 << 1,
    "net": 1 << 2,
    "network": 1 << 2,
    "led": 1 << 3,
    "audio": 1 << 4,
    "camera": 1 << 5,
    "ipc": 1 << 6,
    "crypto": 1 << 7,
    "sensors": 1 << 8,
    "bluetooth": 1 << 9,
    "usb": 1 << 10,
    "timer_hr": 1 << 11,
    "rtc": 1 << 12,
    "power": 1 << 13,
    "clipboard": 1 << 14,
    "notifications": 1 << 15,
}
KNOWN_CAP_MASK = 0x0000_0000_0000_FFFF

# Minimal Thumb-2 stub: `movs r0, #0; bx lr` (4 bytes)
DEFAULT_DEMO_CODE = bytes([0x00, 0x20, 0x70, 0x47])

# Little-endian 224-byte HeaderV3 layout:
# 0x00: magic[4], format_version u32
# 0x08: abi_major u16, abi_minor u16, app_ver_maj u16, app_ver_min u16, app_ver_patch u16, flags u16
# 0x14: entry_offset u32, code_size u32, data_size u32, bss_size u32, stack_size u32, ram_cap u32, flash_cap u32
# 0x30: capability_mask u64
# 0x38: app_id[32], display_name[32]
# 0x78: icon_offset u32, icon_length u32
# 0x80: payload_sha256[32]
# 0xA0: signature[64]
HEADER_STRUCT = struct.Struct("<4sIHHHHHHIIIIIIIQ32s32sII32s64s")
assert HEADER_STRUCT.size == HEADER_SIZE


def _encode_nul_terminated_ascii(value: str, width: int, field_name: str, allow_empty: bool = False) -> bytes:
    raw = value.encode("ascii")
    if not allow_empty and len(raw) == 0:
        raise ValueError(f"{field_name} must not be empty")
    if len(raw) >= width:
        raise ValueError(f"{field_name} must be < {width} ASCII bytes (for NUL terminator): {len(raw)}")
    for ch in raw:
        if ch < 0x20 or ch > 0x7E:
            raise ValueError(f"{field_name} contains non-printable ASCII byte 0x{ch:02x}")
    return raw.ljust(width, b"\x00")


def parse_version(spec: str) -> tuple[int, int, int]:
    parts = spec.strip().split(".")
    if len(parts) != 3:
        raise ValueError(f"version must be MAJOR.MINOR.PATCH, got {spec!r}")
    vals = tuple(int(p, 10) for p in parts)
    for v in vals:
        if v < 0 or v > 0xFFFF:
            raise ValueError(f"version component out of u16 range: {v}")
    return vals  # type: ignore[return-value]


def parse_capabilities(spec: str) -> int:
    s = spec.strip()
    if not s or s.lower() == "none":
        return 0
    try:
        mask = int(s, 0)
        if mask < 0 or (mask & ~KNOWN_CAP_MASK) != 0:
            raise ValueError(f"capability mask 0x{mask:x} has unknown bits (known=0x{KNOWN_CAP_MASK:04x})")
        return mask
    except ValueError:
        pass

    mask = 0
    for token in (part.strip().lower() for part in s.split(",")):
        if not token:
            continue
        if token not in CAPABILITIES:
            valid = ", ".join(sorted(CAPABILITIES))
            raise ValueError(f"unknown capability {token!r}; valid: {valid}")
        mask |= CAPABILITIES[token]
    return mask


def pack_fwapp(
    *,
    app_id: str,
    name: str,
    version: str = "0.1.0",
    capability_mask: int = 0,
    code: bytes = DEFAULT_DEMO_CODE,
    data: bytes = b"",
    icon: bytes | None = None,
    bss_size: int = 0,
    stack_size: int = 4096,
    ram_cap_bytes: int | None = None,
    flash_cap_bytes: int | None = None,
    flags: int = FLAG_PIC_CODE,
    abi_major: int = ABI_MAJOR,
    abi_minor: int = ABI_MINOR,
    entry_offset: int = 0,
    sig_ed25519: bytes = b"\x00" * SIG_SIZE,
) -> bytes:
    """Build a `.fwapp` v3 binary image matching `fw_app` `HeaderV3` (224 bytes)."""
    if len(code) == 0:
        raise ValueError("code_size must be > 0")
    if entry_offset < 0 or entry_offset >= len(code):
        raise ValueError(f"entry_offset {entry_offset} must be < code_size {len(code)}")
    if stack_size < MIN_STACK_SIZE or stack_size > MAX_STACK_BYTES:
        raise ValueError(f"stack_size must be in [{MIN_STACK_SIZE}, {MAX_STACK_BYTES}]")
    if len(sig_ed25519) != SIG_SIZE:
        raise ValueError(f"sig_ed25519 must be exactly {SIG_SIZE} bytes")
    if capability_mask & ~KNOWN_CAP_MASK:
        raise ValueError(f"capability_mask 0x{capability_mask:x} has unknown bits")
    if flags & ~KNOWN_FLAGS:
        raise ValueError(f"flags 0x{flags:x} has unknown bits")
    if icon is not None and len(icon) != ICON_SIZE:
        raise ValueError(f"icon must be exactly {ICON_SIZE} bytes (16x16 2bpp)")

    id_bytes = _encode_nul_terminated_ascii(app_id, APP_ID_WIDTH, "app_id", allow_empty=False)
    id_str = id_bytes.split(b"\x00", 1)[0].decode("ascii")
    if id_str in (".", "..") or any(ord(c) < 0x21 or ord(c) > 0x7E or c in "/\\:" for c in id_str):
        raise ValueError(f"app_id contains invalid characters: {id_str!r}")
    name_bytes = _encode_nul_terminated_ascii(name, DISPLAY_NAME_WIDTH, "name", allow_empty=False)
    ver_maj, ver_min, ver_pat = parse_version(version)

    icon_offset = (len(code) + len(data)) if icon is not None else 0
    icon_length = ICON_SIZE if icon is not None else 0
    payload = code + data + (icon if icon is not None else b"")
    payload_sha256 = hashlib.sha256(payload).digest()

    min_ram = len(data) + bss_size + stack_size
    ram_cap = max(32 * 1024, min_ram) if ram_cap_bytes is None else ram_cap_bytes
    flash_cap = max(64 * 1024, len(payload)) if flash_cap_bytes is None else flash_cap_bytes
    if ram_cap < min_ram or ram_cap > MAX_RAM_BYTES:
        raise ValueError(f"ram_cap_bytes {ram_cap} out of valid range [{min_ram}, {MAX_RAM_BYTES}]")
    if flash_cap < len(payload) or flash_cap > MAX_FLASH_BYTES:
        raise ValueError(f"flash_cap_bytes {flash_cap} out of valid range [{len(payload)}, {MAX_FLASH_BYTES}]")

    header = HEADER_STRUCT.pack(
        MAGIC,
        FORMAT_VERSION,
        abi_major,
        abi_minor,
        ver_maj,
        ver_min,
        ver_pat,
        flags,
        entry_offset,
        len(code),
        len(data),
        bss_size,
        stack_size,
        ram_cap,
        flash_cap,
        capability_mask,
        id_bytes,
        name_bytes,
        icon_offset,
        icon_length,
        payload_sha256,
        sig_ed25519,
    )
    assert len(header) == HEADER_SIZE
    return header + payload


def inspect_fwapp(raw: bytes) -> dict[str, object]:
    """Decode and validate a `.fwapp` v3 224-byte `HeaderV3` binary image."""
    if len(raw) < HEADER_SIZE:
        raise ValueError(f"truncated header ({len(raw)} < {HEADER_SIZE} bytes)")
    (
        magic,
        fmt_ver,
        abi_maj,
        abi_min,
        ver_maj,
        ver_min,
        ver_pat,
        flags,
        entry_off,
        code_sz,
        data_sz,
        bss_sz,
        stack_sz,
        ram_cap,
        flash_cap,
        cap_mask,
        id_b,
        name_b,
        icon_off,
        icon_len,
        pay_sha,
        sig_b,
    ) = HEADER_STRUCT.unpack_from(raw, 0)

    if magic != MAGIC:
        raise ValueError(f"bad magic {magic!r} (expected {MAGIC!r})")
    if fmt_ver != FORMAT_VERSION:
        raise ValueError(f"unsupported format_version {fmt_ver}")
    if flags & ~KNOWN_FLAGS:
        raise ValueError(f"unknown flags 0x{flags:04x}")
    if cap_mask & ~KNOWN_CAP_MASK:
        raise ValueError(f"unknown capability bits 0x{cap_mask:016x}")
    if icon_len not in (0, ICON_SIZE):
        raise ValueError(f"invalid icon_length {icon_len}")

    payload_len = max(code_sz + data_sz, icon_off + icon_len) if icon_len else (code_sz + data_sz)
    payload = raw[HEADER_SIZE:]
    if len(payload) != payload_len:
        raise ValueError(f"payload size mismatch ({len(payload)} != {payload_len})")
    calc_sha = hashlib.sha256(payload).digest()
    if pay_sha != calc_sha:
        raise ValueError(f"payload SHA-256 mismatch (stored {pay_sha.hex()}, calc {calc_sha.hex()})")

    canonical_caps = [
        ("display", 1 << 0),
        ("storage", 1 << 1),
        ("network", 1 << 2),
        ("led", 1 << 3),
        ("audio", 1 << 4),
        ("camera", 1 << 5),
        ("ipc", 1 << 6),
        ("crypto", 1 << 7),
        ("sensors", 1 << 8),
        ("bluetooth", 1 << 9),
        ("usb", 1 << 10),
        ("timer_hr", 1 << 11),
        ("rtc", 1 << 12),
        ("power", 1 << 13),
        ("clipboard", 1 << 14),
        ("notifications", 1 << 15),
    ]
    active_caps = [k for k, bit in canonical_caps if cap_mask & bit]
    sig_kind = "DEV UNSIGNED" if sig_b == b"\x00" * SIG_SIZE else "SIGNED (Ed25519)"
    return {
        "format_version": fmt_ver,
        "abi": f"{abi_maj}.{abi_min}",
        "app_id": id_b.split(b"\x00", 1)[0].decode("ascii"),
        "name": name_b.split(b"\x00", 1)[0].decode("ascii"),
        "version": f"{ver_maj}.{ver_min}.{ver_pat}",
        "flags": f"0x{flags:04x}",
        "capability_mask": f"0x{cap_mask:016x}",
        "capabilities": active_caps,
        "code_size": code_sz,
        "data_size": data_sz,
        "bss_size": bss_sz,
        "stack_size": stack_sz,
        "ram_cap_bytes": ram_cap,
        "flash_cap_bytes": flash_cap,
        "icon_bytes": icon_len,
        "payload_sha256": pay_sha.hex(),
        "entry_offset": entry_off,
        "total_size": len(raw),
        "signature": sig_kind,
    }


def run_selftest() -> int:
    icon = bytes(range(ICON_SIZE))
    pkg = pack_fwapp(
        app_id="hello.fwapp",
        name="Hello E-Reader",
        version="1.2.3",
        capability_mask=parse_capabilities("display,storage,audio"),
        icon=icon,
    )
    assert len(pkg) == HEADER_SIZE + len(DEFAULT_DEMO_CODE) + ICON_SIZE
    assert pkg[:4] == b"FWAP"
    info = inspect_fwapp(pkg)
    assert info["app_id"] == "hello.fwapp"
    assert info["version"] == "1.2.3"
    assert info["capabilities"] == ["display", "storage", "audio"]
    assert info["icon_bytes"] == ICON_SIZE
    assert info["signature"] == "DEV UNSIGNED"

    # Tampered payload byte must fail SHA-256 check.
    bad = bytearray(pkg)
    bad[HEADER_SIZE] ^= 0xFF
    try:
        inspect_fwapp(bytes(bad))
    except ValueError as exc:
        assert "SHA-256" in str(exc)
    else:
        raise AssertionError("expected SHA-256 mismatch")
    print("pack_fwapp.py --selftest: ALL PASS")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Pack or inspect a unified v3 (224 B HeaderV3) .fwapp package."
    )
    parser.add_argument("--selftest", action="store_true", help="Run built-in self-tests")
    parser.add_argument("--inspect", type=Path, help="Inspect an existing .fwapp file")
    parser.add_argument("--app-id", default="hello.fwapp", help="App ID (< 32 ASCII chars)")
    parser.add_argument("--name", default="Hello E-Reader", help="Display name (< 32 ASCII chars)")
    parser.add_argument("--version", default="0.1.0", help="Semantic version MAJOR.MINOR.PATCH")
    parser.add_argument(
        "--capabilities",
        default="display,storage",
        help="Comma-separated capabilities (display,storage,network,led,audio,camera,ipc,crypto,sensors,bluetooth,usb,timer_hr,rtc,power,clipboard,notifications) or integer mask",
    )
    parser.add_argument("--abi-major", type=int, default=ABI_MAJOR, help="Host ABI major version (default 3)")
    parser.add_argument("--abi-minor", type=int, default=ABI_MINOR, help="Host ABI minor version (default 0)")
    parser.add_argument("--entry-offset", type=int, default=0, help="Entry offset inside code segment")
    parser.add_argument("--stack-size", type=int, default=4096, help="Stack size in bytes (>= 1024)")
    parser.add_argument("--bss-size", type=int, default=0, help="Zero-initialized BSS size in bytes")
    parser.add_argument("--code", type=Path, help="Path to compiled flat code binary (omit for built-in Thumb stub)")
    parser.add_argument("--data", type=Path, help="Optional path to initialized data binary")
    parser.add_argument("--icon", type=Path, help="Optional path to 64-byte 16x16 2bpp icon")
    parser.add_argument("--out", type=Path, default=Path("HELLO.FWAPP"), help="Output .fwapp path")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    if args.inspect is not None:
        info = inspect_fwapp(args.inspect.read_bytes())
        for key, val in info.items():
            print(f"{key}: {val}")
        return 0

    code_bytes = args.code.read_bytes() if args.code is not None else DEFAULT_DEMO_CODE
    data_bytes = args.data.read_bytes() if args.data is not None else b""
    icon_bytes = args.icon.read_bytes() if args.icon is not None else None
    cap_mask = parse_capabilities(args.capabilities)

    pkg = pack_fwapp(
        app_id=args.app_id,
        name=args.name,
        version=args.version,
        capability_mask=cap_mask,
        code=code_bytes,
        data=data_bytes,
        icon=icon_bytes,
        bss_size=args.bss_size,
        stack_size=args.stack_size,
        abi_major=args.abi_major,
        abi_minor=args.abi_minor,
        entry_offset=args.entry_offset,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(pkg)
    print(
        f"Wrote {args.out} ({len(pkg)} bytes, app_id={args.app_id!r}, "
        f"capabilities=0x{cap_mask:04x}, status=DEV UNSIGNED; sign with ra8-firmware fwapp_pack for release)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
