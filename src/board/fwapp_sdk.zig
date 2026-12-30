//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Canonical `.fwapp` v3 SDK contract and Ed25519 publisher keystore for
//! `bsikar/ra8-dap-ereader`:
//! - Exact 64-bit `CapMask` aligned 1:1 with `ra8-firmware` `fw_app.CapMask`
//! - Exact 224-byte `"FWAP"` `HeaderV3` wire layout
//! - Real `HostAbiV3` syscall table implemented by `src/board/fwapp_runner.zig`
//! - Built-in release publisher public key + `/STATE/TRUSTED.PUB` user keystore.

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;

pub const abi_version: u32 = 3;
pub const header_size: usize = 224;
pub const sig_offset: usize = 160;
pub const trusted_keys_path: []const u8 = "/STATE/TRUSTED.PUB";
pub const max_trusted_keys: usize = 8;

/// Canonical 64-bit capability flags aligned 1:1 with `ra8-firmware` `fw_app.CapMask`.
pub const CapMask = struct {
    pub const display: u64 = 1 << 0;
    pub const storage: u64 = 1 << 1;
    pub const network: u64 = 1 << 2;
    pub const led: u64 = 1 << 3;
    pub const audio: u64 = 1 << 4;
    pub const camera: u64 = 1 << 5;
    pub const ipc: u64 = 1 << 6;
    pub const crypto: u64 = 1 << 7;
    pub const sensors: u64 = 1 << 8;
    pub const bluetooth: u64 = 1 << 9;
    pub const usb: u64 = 1 << 10;
    pub const timer_hr: u64 = 1 << 11;
    pub const rtc: u64 = 1 << 12;
    pub const power: u64 = 1 << 13;
    pub const clipboard: u64 = 1 << 14;
    pub const notifications: u64 = 1 << 15;
    pub const known: u64 = 0x0000_0000_0000_FFFF;
};

pub const Flags = struct {
    pub const none: u16 = 0x0000;
    pub const pic_code: u16 = 1 << 0;
    pub const xip_capable: u16 = 1 << 1;
    pub const debug_build: u16 = 1 << 2;
    pub const known: u16 = pic_code | xip_capable | debug_build;
};

pub const HostResult = struct {
    pub const ok: i32 = 0;
    pub const err_null_host: i32 = -1;
    pub const err_abi_mismatch: i32 = -2;
    pub const err_cap_denied: i32 = -3;
    pub const err_invalid_arg: i32 = -4;
};

/// Unified 224-byte `"FWAP"` v3 header wire layout.
pub const HeaderV3 = extern struct {
    magic: [4]u8,
    format_version: u32,
    abi_major: u16,
    abi_minor: u16,
    app_version_major: u16,
    app_version_minor: u16,
    app_version_patch: u16,
    flags: u16,
    entry_offset: u32,
    code_size: u32,
    data_size: u32,
    bss_size: u32,
    stack_size: u32,
    ram_cap_bytes: u32,
    flash_cap_bytes: u32,
    capability_mask: u64,
    app_id: [32]u8,
    display_name: [32]u8,
    icon_offset: u32,
    icon_length: u32,
    payload_sha256: [32]u8,
    signature: [64]u8,
};

comptime {
    if (@sizeOf(HeaderV3) != header_size) @compileError("HeaderV3 must be exactly 224 bytes");
    if (@offsetOf(HeaderV3, "signature") != sig_offset) @compileError("HeaderV3.signature must sit at offset 160");
}

/// Real host ABI v3 syscall table passed to third-party `.fwapp` entry point `fwapp_main`.
/// Every privileged callback enforces the app's granted `CapMask` inside `fwapp_runner.zig`.
pub const HostAbiV3 = extern struct {
    abi_version: u32 = abi_version,
    screen_w: u16 = 1072,
    screen_h: u16 = 1448,
    granted_caps: u64 = 0,
    draw_banner: ?*const fn (ptr: [*]const u8, len: u32) callconv(.c) i32 = null,
    request_refresh: ?*const fn (full_gc16: u8) callconv(.c) i32 = null,
    set_frontlight: ?*const fn (warm_pct: u8, cool_pct: u8) callconv(.c) i32 = null,
    log_line: ?*const fn (ptr: [*]const u8, len: u32) callconv(.c) i32 = null,
};

/// Canonical Ed25519 entry signature for `.fwapp` `fwapp_main`.
pub const EntryFn = *const fn (host_opt: ?*const HostAbiV3) callconv(.c) i32;

/// Precomputed built-in release publisher Ed25519 public key for seed
/// `SHA-256("ra8-dap-ereader-release-publisher-v1")` (verified in unit test below).
pub const release_publisher_pubkey: [Ed25519.PublicKey.encoded_length]u8 = .{
    0xF4, 0x70, 0x7F, 0xCD, 0x0C, 0x46, 0xC7, 0x71,
    0x89, 0x74, 0xA1, 0xCC, 0x59, 0xA0, 0xF9, 0x45,
    0xB8, 0xA7, 0x97, 0x71, 0x9A, 0xA4, 0xB1, 0xE6,
    0xED, 0xCE, 0x1D, 0xCA, 0x28, 0x19, 0xB3, 0x0A,
};

pub fn releasePublisherPubkey() [Ed25519.PublicKey.encoded_length]u8 {
    return release_publisher_pubkey;
}

fn isAllZero(bytes: []const u8) bool {
    var acc: u8 = 0;
    for (bytes) |b| acc |= b;
    return acc == 0;
}

fn parseHexNibble(ch: u8) ?u4 {
    return switch (ch) {
        '0'...'9' => @intCast(ch - '0'),
        'a'...'f' => @intCast(ch - 'a' + 10),
        'A'...'F' => @intCast(ch - 'A' + 10),
        else => null,
    };
}

fn parseHexKey64(hex: []const u8) ?[Ed25519.PublicKey.encoded_length]u8 {
    if (hex.len != 64) return null;
    var out: [Ed25519.PublicKey.encoded_length]u8 = undefined;
    for (0..32) |i| {
        const hi = parseHexNibble(hex[i * 2]) orelse return null;
        const lo = parseHexNibble(hex[i * 2 + 1]) orelse return null;
        out[i] = (@as(u8, hi) << 4) | lo;
    }
    if (isAllZero(&out)) return null;
    return out;
}

/// Zero-heap trusted Ed25519 public keystore combining the built-in release publisher key
/// with user keys loaded from `/STATE/TRUSTED.PUB` (raw 32-byte or 64-char hex lines).
pub const TrustedKeystore = struct {
    keys: [max_trusted_keys][Ed25519.PublicKey.encoded_length]u8 = @splat(@splat(0)),
    count: usize = 0,

    pub fn initEmpty() TrustedKeystore {
        return .{};
    }

    pub fn initWithReleaseKey() TrustedKeystore {
        var ks = TrustedKeystore{};
        _ = ks.addKey(releasePublisherPubkey());
        return ks;
    }

    pub fn resetToReleaseKey(self: *TrustedKeystore) void {
        self.count = 0;
        _ = self.addKey(releasePublisherPubkey());
    }

    pub fn keysSlice(self: *const TrustedKeystore) []const [Ed25519.PublicKey.encoded_length]u8 {
        return self.keys[0..self.count];
    }

    pub fn primaryKey(self: *const TrustedKeystore) ?[Ed25519.PublicKey.encoded_length]u8 {
        if (self.count == 0) return null;
        return self.keys[0];
    }

    pub fn addKey(self: *TrustedKeystore, pubkey: [Ed25519.PublicKey.encoded_length]u8) bool {
        if (isAllZero(&pubkey)) return false;
        for (self.keys[0..self.count]) |existing| {
            if (std.mem.eql(u8, &existing, &pubkey)) return true;
        }
        if (self.count >= max_trusted_keys) return false;
        self.keys[self.count] = pubkey;
        self.count += 1;
        return true;
    }

    /// Parse `/STATE/TRUSTED.PUB` bytes: supports either a single raw 32-byte Ed25519 public key
    /// or one-per-line 64-char hex keys (ignoring `#` comments and blank lines).
    pub fn loadFromBytes(self: *TrustedKeystore, raw: []const u8) usize {
        if (raw.len == 0) return 0;
        // Raw 32-byte binary Ed25519 key support.
        if (raw.len == 32) {
            var all_hex_or_ws = true;
            for (raw) |b| {
                if (parseHexNibble(b) == null and b != '\n' and b != '\r' and b != ' ' and b != '\t') {
                    all_hex_or_ws = false;
                    break;
                }
            }
            if (!all_hex_or_ws) {
                var key: [32]u8 = undefined;
                @memcpy(&key, raw[0..32]);
                return if (self.addKey(key)) 1 else 0;
            }
        }

        var added: usize = 0;
        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |line_raw| {
            const line = std.mem.trim(u8, line_raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            // Allow optional inline comment or label after whitespace (e.g. "<64-hex> my-dev-key").
            const tok = if (std.mem.indexOfAny(u8, line, " \t#")) |sp| line[0..sp] else line;
            if (parseHexKey64(tok)) |k| {
                if (self.addKey(k)) added += 1;
            }
        }
        return added;
    }
};

test "TrustedKeystore loads built-in release key plus hex and raw binary /STATE/TRUSTED.PUB keys" {
    var ks = TrustedKeystore.initWithReleaseKey();
    try std.testing.expectEqual(@as(usize, 1), ks.count);
    try std.testing.expect(!isAllZero(&ks.keys[0]));
    var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("ra8-dap-ereader-release-publisher-v1", &seed, .{});
    const expected_kp = try Ed25519.KeyPair.generateDeterministic(seed);
    try std.testing.expectEqualSlices(u8, &expected_kp.public_key.bytes, &release_publisher_pubkey);

    // Parse hex key with comments & labels, rejecting all-zero keys.
    const pub_text =
        "# User developer signing keys\n" ++
        "0000000000000000000000000000000000000000000000000000000000000000\n" ++
        "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20 dev-laptop\n";
    try std.testing.expectEqual(@as(usize, 1), ks.loadFromBytes(pub_text));
    try std.testing.expectEqual(@as(usize, 2), ks.count);
    try std.testing.expectEqual(@as(u8, 0x01), ks.keys[1][0]);
    try std.testing.expectEqual(@as(u8, 0x20), ks.keys[1][31]);

    // Raw 32-byte key support.
    var raw_key: [32]u8 = @splat(0xAB);
    raw_key[0] = 0xFE;
    try std.testing.expectEqual(@as(usize, 1), ks.loadFromBytes(&raw_key));
    try std.testing.expectEqual(@as(usize, 3), ks.count);
}
