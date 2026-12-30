#!/usr/bin/env python3
"""SPDX-License-Identifier: MIT
Copyright (c) 2026 Brighton Sikarskie

Zero-dependency `.fwapp` v3 package builder, Ed25519 signer, and inspector for
`bsikar/ra8-dap-ereader`. Matches the unified 224-byte `"FWAP"` v3 wire header
shared with `ra8-firmware` (`libs/os/fw_app` `HeaderV3`) and
`src/board/app_installer.zig` (`<= 256 KiB` RAM, `<= 512 KiB` flash).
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
MAX_RAM_BYTES = 256 * 1024
MAX_STACK_BYTES = 64 * 1024
MAX_FLASH_BYTES = 512 * 1024

FLAG_NONE = 0x0000
FLAG_PIC_CODE = 1 << 0
FLAG_XIP_CAPABLE = 1 << 1
FLAG_DEBUG_BUILD = 1 << 2
KNOWN_FLAGS = FLAG_PIC_CODE | FLAG_XIP_CAPABLE | FLAG_DEBUG_BUILD
FLAG_NAMES = {
    "none": FLAG_NONE,
    "pic": FLAG_PIC_CODE,
    "xip": FLAG_XIP_CAPABLE,
    "debug": FLAG_DEBUG_BUILD,
}

# Canonical 64-bit capability bitmask matching `ra8-firmware` `fw_app` `CapMask`.
CAPABILITIES = {
    "display": 1 << 0,
    "fs": 1 << 1,
    "storage": 1 << 1,
    "net": 1 << 2,
    "network": 1 << 2,
    "led": 1 << 3,
    "frontlight": 1 << 3,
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

HEADER_STRUCT = struct.Struct("<4sIHHHHHHIIIIIIIQ32s32sII32s64s")
assert HEADER_STRUCT.size == HEADER_SIZE


# ---------------------------------------------------------------------------
# Minimal pure-Python RFC 8032 Ed25519 (zero external dependencies)
# ---------------------------------------------------------------------------
_ED_P = 2**255 - 19
_ED_L = 2**252 + 27742317777372353535851937790883648493
_ED_D = (-121665 * pow(121666, _ED_P - 2, _ED_P)) % _ED_P
_ED_I = pow(2, (_ED_P - 1) // 4, _ED_P)


def _ed_recover_x(y: int, sign: int) -> int | None:
    if y >= _ED_P:
        return None
    x2 = ((y * y - 1) * pow(_ED_D * y * y + 1, _ED_P - 2, _ED_P)) % _ED_P
    if x2 == 0:
        return None if sign else 0
    x = pow(x2, (_ED_P + 3) // 8, _ED_P)
    if (x * x - x2) % _ED_P != 0:
        x = (x * _ED_I) % _ED_P
    if (x * x - x2) % _ED_P != 0:
        return None
    if (x & 1) != sign:
        x = _ED_P - x
    return x


def _ed_point_add(p1: tuple[int, int, int, int], p2: tuple[int, int, int, int]) -> tuple[int, int, int, int]:
    x1, y1, z1, t1 = p1
    x2, y2, z2, t2 = p2
    a = ((y1 - x1) * (y2 - x2)) % _ED_P
    b = ((y1 + x1) * (y2 + x2)) % _ED_P
    c = (2 * t1 * t2 * _ED_D) % _ED_P
    d = (2 * z1 * z2) % _ED_P
    e = (b - a) % _ED_P
    f = (d - c) % _ED_P
    g = (d + c) % _ED_P
    h = (b + a) % _ED_P
    return ((e * f) % _ED_P, (g * h) % _ED_P, (f * g) % _ED_P, (e * h) % _ED_P)


def _ed_scalarmult(pt: tuple[int, int, int, int], n: int) -> tuple[int, int, int, int]:
    acc = (0, 1, 1, 0)
    cur = pt
    while n > 0:
        if n & 1:
            acc = _ed_point_add(acc, cur)
        cur = _ed_point_add(cur, cur)
        n >>= 1
    return acc


def _ed_encode_point(pt: tuple[int, int, int, int]) -> bytes:
    x, y, z, _ = pt
    zi = pow(z, _ED_P - 2, _ED_P)
    ax = (x * zi) % _ED_P
    ay = (y * zi) % _ED_P
    return (ay | ((ax & 1) << 255)).to_bytes(32, "little")


def _ed_decode_point(raw: bytes) -> tuple[int, int, int, int] | None:
    if len(raw) != 32:
        return None
    v = int.from_bytes(raw, "little")
    y = v & ((1 << 255) - 1)
    sign = (v >> 255) & 1
    x = _ed_recover_x(y, sign)
    if x is None:
        return None
    return (x, y, 1, (x * y) % _ED_P)


_ED_GY = (4 * pow(5, _ED_P - 2, _ED_P)) % _ED_P
_ED_GX = _ed_recover_x(_ED_GY, 0)
assert _ED_GX is not None
_ED_BASE = (_ED_GX, _ED_GY, 1, (_ED_GX * _ED_GY) % _ED_P)


def ed25519_pubkey_from_seed(seed: bytes) -> bytes:
    if len(seed) != 32:
        raise ValueError(f"Ed25519 seed must be 32 bytes, got {len(seed)}")
    h = hashlib.sha512(seed).digest()
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    return _ed_encode_point(_ed_scalarmult(_ED_BASE, a))


def ed25519_sign(seed: bytes, msg: bytes) -> bytes:
    if len(seed) != 32:
        raise ValueError(f"Ed25519 seed must be 32 bytes, got {len(seed)}")
    h = hashlib.sha512(seed).digest()
    a = int.from_bytes(h[:32], "little")
    a &= (1 << 254) - 8
    a |= 1 << 254
    prefix = h[32:]
    pub = _ed_encode_point(_ed_scalarmult(_ED_BASE, a))
    r = int.from_bytes(hashlib.sha512(prefix + msg).digest(), "little") % _ED_L
    r_enc = _ed_encode_point(_ed_scalarmult(_ED_BASE, r))
    k = int.from_bytes(hashlib.sha512(r_enc + pub + msg).digest(), "little") % _ED_L
    s = (r + k * a) % _ED_L
    return r_enc + s.to_bytes(32, "little")


def ed25519_verify(pubkey: bytes, msg: bytes, sig: bytes) -> bool:
    if len(pubkey) != 32 or len(sig) != 64:
        return False
    a_pt = _ed_decode_point(pubkey)
    r_pt = _ed_decode_point(sig[:32])
    if a_pt is None or r_pt is None:
        return False
    s = int.from_bytes(sig[32:], "little")
    if s >= _ED_L:
        return False
    k = int.from_bytes(hashlib.sha512(sig[:32] + pubkey + msg).digest(), "little") % _ED_L
    lhs = _ed_scalarmult(_ED_BASE, s)
    rhs = _ed_point_add(r_pt, _ed_scalarmult(a_pt, k))
    return _ed_encode_point(lhs) == _ed_encode_point(rhs)


def load_key32(path: Path) -> bytes:
    raw = path.read_bytes()
    if len(raw) == 32:
        try:
            text = raw.decode("ascii").strip()
            if len(text) == 64:
                return bytes.fromhex(text)
        except UnicodeDecodeError:
            pass
        return raw
    text = raw.decode("ascii").strip()
    for line in text.splitlines():
        tok = line.strip().split("#", 1)[0].strip()
        if not tok:
            continue
        tok = tok.split()[0]
        if len(tok) == 64:
            return bytes.fromhex(tok)
    raise ValueError(f"{path}: expected 32-byte raw key or 64-char hex key")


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


def parse_flags(spec: str) -> int:
    s = spec.strip()
    if not s or s.lower() == "none":
        return FLAG_NONE
    try:
        val = int(s, 0)
        if val < 0 or (val & ~KNOWN_FLAGS) != 0:
            raise ValueError(f"flags 0x{val:x} has unknown bits (known=0x{KNOWN_FLAGS:04x})")
        return val
    except ValueError:
        pass

    flags = 0
    for token in (part.strip().lower() for part in s.split(",")):
        if not token:
            continue
        if token not in FLAG_NAMES:
            valid = ", ".join(sorted(FLAG_NAMES))
            raise ValueError(f"unknown flag {token!r}; valid: {valid}")
        flags |= FLAG_NAMES[token]
    return flags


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
    sign_seed: bytes | None = None,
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

    header_unsigned = HEADER_STRUCT.pack(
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
    assert len(header_unsigned) == HEADER_SIZE
    if sign_seed is not None:
        sig = ed25519_sign(sign_seed, header_unsigned[:SIG_OFFSET] + payload)
        header = header_unsigned[:SIG_OFFSET] + sig
    else:
        header = header_unsigned
    return header + payload


def inspect_fwapp(raw: bytes, verify_pubkey: bytes | None = None) -> dict[str, object]:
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
    if ram_cap > MAX_RAM_BYTES:
        raise ValueError(f"ram_cap_bytes {ram_cap} exceeds board limit {MAX_RAM_BYTES}")
    if flash_cap > MAX_FLASH_BYTES:
        raise ValueError(f"flash_cap_bytes {flash_cap} exceeds board limit {MAX_FLASH_BYTES}")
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
    if sig_b == b"\x00" * SIG_SIZE:
        sig_kind = "DEV UNSIGNED"
    elif verify_pubkey is not None:
        ok = ed25519_verify(verify_pubkey, raw[:SIG_OFFSET] + payload, sig_b)
        if not ok:
            raise ValueError("Ed25519 signature verification FAILED")
        sig_kind = "VERIFIED (Ed25519)"
    else:
        sig_kind = "SIGNED (Ed25519)"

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
    # 1. Unsigned dev package with aligned RAM/flash caps.
    pkg = pack_fwapp(
        app_id="hello.fwapp",
        name="Hello E-Reader",
        version="1.2.3",
        capability_mask=parse_capabilities("display,led,storage"),
        icon=icon,
        ram_cap_bytes=64 * 1024,
        flash_cap_bytes=128 * 1024,
        flags=parse_flags("pic,debug"),
    )
    assert len(pkg) == HEADER_SIZE + len(DEFAULT_DEMO_CODE) + ICON_SIZE
    assert pkg[:4] == b"FWAP"
    info = inspect_fwapp(pkg)
    assert info["app_id"] == "hello.fwapp"
    assert info["version"] == "1.2.3"
    assert info["capabilities"] == ["display", "storage", "led"]
    assert info["ram_cap_bytes"] == 64 * 1024
    assert info["flash_cap_bytes"] == 128 * 1024
    assert info["flags"] == "0x0005"
    assert info["signature"] == "DEV UNSIGNED"

    # 2. Enforce app_installer.zig 256 KiB RAM / 512 KiB flash limits.
    for bad_kw in ({"ram_cap_bytes": 512 * 1024}, {"flash_cap_bytes": 1024 * 1024}):
        try:
            pack_fwapp(app_id="big.fwapp", name="Too Big", **bad_kw)
        except ValueError:
            pass
        else:
            raise AssertionError(f"expected cap overflow rejection for {bad_kw}")

    # 3. Real RFC 8032 Ed25519 sign + verify + tamper detection.
    seed = hashlib.sha256(b"ra8-dap-ereader-selftest-seed").digest()
    pubkey = ed25519_pubkey_from_seed(seed)
    signed_pkg = pack_fwapp(
        app_id="signed.fwapp",
        name="Signed Demo",
        version="1.0.0",
        capability_mask=parse_capabilities("display,led"),
        sign_seed=seed,
    )
    sinfo = inspect_fwapp(signed_pkg, verify_pubkey=pubkey)
    assert sinfo["signature"] == "VERIFIED (Ed25519)"

    # Tampered signature fails verification.
    bad_sig = bytearray(signed_pkg)
    bad_sig[SIG_OFFSET] ^= 0x01
    try:
        inspect_fwapp(bytes(bad_sig), verify_pubkey=pubkey)
    except ValueError as exc:
        assert "Ed25519" in str(exc)
    else:
        raise AssertionError("expected Ed25519 signature failure")

    # Tampered payload fails SHA-256 check.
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
        description="Pack, Ed25519-sign, or inspect a unified v3 (224 B HeaderV3) .fwapp package."
    )
    parser.add_argument("--selftest", action="store_true", help="Run built-in self-tests")
    parser.add_argument("--inspect", type=Path, help="Inspect an existing .fwapp file")
    parser.add_argument("--verify-key", type=Path, help="Optional 32-byte/64-hex Ed25519 public key for --inspect")
    parser.add_argument("--app-id", default="hello.fwapp", help="App ID (< 32 ASCII chars)")
    parser.add_argument("--name", default="Hello E-Reader", help="Display name (< 32 ASCII chars)")
    parser.add_argument("--version", default="0.1.0", help="Semantic version MAJOR.MINOR.PATCH")
    parser.add_argument(
        "--capabilities",
        default="display,led",
        help="Comma-separated capabilities (display,storage,network,led,audio,camera,ipc,crypto,sensors,bluetooth,usb,timer_hr,rtc,power,clipboard,notifications) or integer mask",
    )
    parser.add_argument("--abi-major", type=int, default=ABI_MAJOR, help="Host ABI major version (default 3)")
    parser.add_argument("--abi-minor", type=int, default=ABI_MINOR, help="Host ABI minor version (default 0)")
    parser.add_argument("--entry-offset", type=int, default=0, help="Entry offset inside code segment")
    parser.add_argument("--stack-size", type=int, default=4096, help="Stack size in bytes (>= 1024, <= 65536)")
    parser.add_argument("--bss-size", type=int, default=0, help="Zero-initialized BSS size in bytes")
    parser.add_argument("--ram-cap", type=int, default=None, help="RAM cap in bytes (<= 262144)")
    parser.add_argument("--flash-cap", type=int, default=None, help="Flash cap in bytes (<= 524288)")
    parser.add_argument("--flags", default="pic", help="Flags bitmask or comma-separated (pic,xip,debug)")
    parser.add_argument("--sign-key", type=Path, default=None, help="Optional 32-byte/64-hex Ed25519 signing seed")
    parser.add_argument("--pubkey-out", type=Path, default=None, help="Write derived 64-hex public key for /STATE/TRUSTED.PUB")
    parser.add_argument("--code", type=Path, help="Path to compiled flat code binary (omit for built-in Thumb stub)")
    parser.add_argument("--data", type=Path, help="Optional path to initialized data binary")
    parser.add_argument("--icon", type=Path, help="Optional path to 64-byte 16x16 2bpp icon")
    parser.add_argument("--out", type=Path, default=Path("HELLO.FWAPP"), help="Output .fwapp path")
    args = parser.parse_args(argv)

    if args.selftest:
        return run_selftest()

    if args.inspect is not None:
        vkey = load_key32(args.verify_key) if args.verify_key is not None else None
        info = inspect_fwapp(args.inspect.read_bytes(), verify_pubkey=vkey)
        for key, val in info.items():
            print(f"{key}: {val}")
        return 0

    code_bytes = args.code.read_bytes() if args.code is not None else DEFAULT_DEMO_CODE
    data_bytes = args.data.read_bytes() if args.data is not None else b""
    icon_bytes = args.icon.read_bytes() if args.icon is not None else None
    cap_mask = parse_capabilities(args.capabilities)
    flags_val = parse_flags(args.flags)
    sign_seed = load_key32(args.sign_key) if args.sign_key is not None else None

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
        ram_cap_bytes=args.ram_cap,
        flash_cap_bytes=args.flash_cap,
        flags=flags_val,
        abi_major=args.abi_major,
        abi_minor=args.abi_minor,
        entry_offset=args.entry_offset,
        sign_seed=sign_seed,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_bytes(pkg)
    if args.pubkey_out is not None:
        if sign_seed is None:
            raise SystemExit("--pubkey-out requires --sign-key")
        pub = ed25519_pubkey_from_seed(sign_seed)
        args.pubkey_out.parent.mkdir(parents=True, exist_ok=True)
        args.pubkey_out.write_text(pub.hex() + "\n", encoding="ascii")
    sig_lbl = "SIGNED (Ed25519)" if sign_seed is not None else "DEV UNSIGNED"
    print(
        f"Wrote {args.out} ({len(pkg)} bytes, app_id={args.app_id!r}, "
        f"capabilities=0x{cap_mask:04x}, flags=0x{flags_val:04x}, status={sig_lbl})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
