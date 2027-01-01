//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap runtime A/B MRAM OTA updater (`RA8FW-2387`):
//! - Parses compact JSON OTA manifests (`version`, `size_bytes`, `sha256`,
//!   `sig_ed25519`, `url`)
//! - Verifies Ed25519 signature over canonical manifest payload + SHA-256 of
//!   staged Slot B (`mram_app_slot_b`) image before committing bank swap
//! - Enforces a bounded 10-second check timeout so UI never hangs indefinitely
//!   in `Checking...`.

const std = @import("std");
const device_state = @import("device_state.zig");
const linker_contract = @import("linker_contract.zig");

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_slot_b_bytes: u32 = @intCast(linker_contract.mram_app_slot_a.size);
pub const check_timeout_ms: u32 = 10_000;

pub const OtaError = error{
    Offline,
    Timeout,
    ServerUnavailable,
    InvalidManifest,
    ImageTooLarge,
    BadSignature,
    HashMismatch,
    WriteFailed,
};

pub const OtaManifest = struct {
    version_buf: [24]u8 = @splat(0),
    version_len: u8 = 0,
    url_buf: [128]u8 = @splat(0),
    url_len: u8 = 0,
    size_bytes: u32 = 0,
    sha256: [32]u8 = @splat(0),
    sig_ed25519: [64]u8 = @splat(0),
    has_sig: bool = false,

    pub fn version(self: *const OtaManifest) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn url(self: *const OtaManifest) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

fn decodeHex(hex: []const u8, out: []u8) bool {
    if (hex.len != out.len * 2) return false;
    for (out, 0..) |*dst, i| {
        const hi = hexNibble(hex[i * 2]) orelse return false;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return false;
        dst.* = (@as(u8, hi) << 4) | lo;
    }
    return true;
}

fn hexNibble(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(10 + (c - 'a')),
        'A'...'F' => @intCast(10 + (c - 'A')),
        else => null,
    };
}

/// Parse a compact JSON OTA manifest (`{"version":"0.2.0","size_bytes":123456,"sha256":"...","sig_ed25519":"...","url":"..."}`).
pub fn parseManifestJson(raw: []const u8) OtaError!OtaManifest {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
        return error.InvalidManifest;
    }
    var m: OtaManifest = .{};
    const ver_raw = device_state.extractJsonStringRaw(trimmed, "version") orelse return error.InvalidManifest;
    const ver = device_state.unescapeJsonString(ver_raw, &m.version_buf) catch return error.InvalidManifest;
    if (ver.len == 0) return error.InvalidManifest;
    m.version_len = @intCast(ver.len);

    const sz = device_state.parseJsonU32(trimmed, "size_bytes") orelse return error.InvalidManifest;
    if (sz == 0) return error.InvalidManifest;
    if (sz > max_slot_b_bytes) return error.ImageTooLarge;
    m.size_bytes = sz;

    const sha_raw = device_state.extractJsonStringRaw(trimmed, "sha256") orelse return error.InvalidManifest;
    if (!decodeHex(sha_raw, &m.sha256)) return error.InvalidManifest;

    if (device_state.extractJsonStringRaw(trimmed, "sig_ed25519")) |sig_raw| {
        if (!decodeHex(sig_raw, &m.sig_ed25519)) return error.InvalidManifest;
        m.has_sig = true;
    }
    if (device_state.extractJsonStringRaw(trimmed, "url")) |url_raw| {
        const u = device_state.unescapeJsonString(url_raw, &m.url_buf) catch return error.InvalidManifest;
        m.url_len = @intCast(u.len);
    }
    return m;
}

/// Build canonical signing message: `"RA8-OTA-V1|" || version || "|" || size_le4 || sha256`.
pub fn formatManifestSigningBytes(m: *const OtaManifest, out: *[96]u8) []const u8 {
    const prefix = "RA8-OTA-V1|";
    var pos: usize = 0;
    @memcpy(out[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    const v = m.version();
    @memcpy(out[pos .. pos + v.len], v);
    pos += v.len;
    out[pos] = '|';
    pos += 1;
    std.mem.writeInt(u32, out[pos..][0..4], m.size_bytes, .little);
    pos += 4;
    @memcpy(out[pos .. pos + 32], &m.sha256);
    pos += 32;
    return out[0..pos];
}

/// Verify Ed25519 signature of `manifest` against a pinned 32-byte release public key.
pub fn verifyManifestSignature(m: *const OtaManifest, pubkey_bytes: [32]u8) OtaError!void {
    if (!m.has_sig) return error.BadSignature;
    const pk = Ed25519.PublicKey.fromBytes(pubkey_bytes) catch return error.BadSignature;
    const sig = Ed25519.Signature.fromBytes(m.sig_ed25519);
    var msg_buf: [96]u8 = undefined;
    const msg = formatManifestSigningBytes(m, &msg_buf);
    sig.verify(msg, pk) catch return error.BadSignature;
}

pub const OtaStageState = enum(u8) {
    idle = 0,
    checking = 1,
    available = 2,
    downloading = 3,
    ready_to_reboot = 4,
    failed = 5,
};

pub const OtaUpdater = struct {
    state: OtaStageState = .idle,
    manifest: OtaManifest = .{},
    has_manifest: bool = false,
    staged_bytes: u32 = 0,
    hasher: Sha256 = Sha256.init(.{}),
    check_elapsed_ms: u32 = 0,
    slot_b_swap_armed: bool = false,
    last_error: ?OtaError = null,

    pub fn beginCheck(self: *OtaUpdater, wifi_connected: bool) OtaError!void {
        self.last_error = null;
        if (!wifi_connected) {
            self.state = .failed;
            self.last_error = error.Offline;
            return error.Offline;
        }
        self.state = .checking;
        self.check_elapsed_ms = 0;
    }

    pub fn tickCheck(self: *OtaUpdater, dt_ms: u32) bool {
        if (self.state != .checking) return false;
        self.check_elapsed_ms +|= dt_ms;
        if (self.check_elapsed_ms >= check_timeout_ms) {
            self.state = .failed;
            self.last_error = error.Timeout;
            return true;
        }
        return false;
    }

    pub fn acceptManifest(self: *OtaUpdater, raw_json: []const u8, pubkey_bytes: [32]u8) OtaError!void {
        const m = parseManifestJson(raw_json) catch |err| {
            self.state = .failed;
            self.last_error = err;
            return err;
        };
        verifyManifestSignature(&m, pubkey_bytes) catch |err| {
            self.state = .failed;
            self.last_error = err;
            return err;
        };
        self.manifest = m;
        self.has_manifest = true;
        self.staged_bytes = 0;
        self.hasher = Sha256.init(.{});
        self.slot_b_swap_armed = false;
        self.state = .available;
        self.last_error = null;
    }

    pub fn stageChunk(self: *OtaUpdater, chunk: []const u8) OtaError!void {
        if (!self.has_manifest) return error.InvalidManifest;
        if (self.staged_bytes +| @as(u32, @intCast(chunk.len)) > self.manifest.size_bytes) {
            self.state = .failed;
            self.last_error = error.ImageTooLarge;
            return error.ImageTooLarge;
        }
        self.state = .downloading;
        self.hasher.update(chunk);
        self.staged_bytes +|= @intCast(chunk.len);
    }

    pub fn finalizeAndArmSlotB(self: *OtaUpdater) OtaError!void {
        if (!self.has_manifest or self.staged_bytes != self.manifest.size_bytes) {
            self.state = .failed;
            self.last_error = error.HashMismatch;
            return error.HashMismatch;
        }
        var digest: [32]u8 = undefined;
        self.hasher.final(&digest);
        if (!std.mem.eql(u8, &digest, &self.manifest.sha256)) {
            self.state = .failed;
            self.last_error = error.HashMismatch;
            return error.HashMismatch;
        }
        self.slot_b_swap_armed = true;
        self.state = .ready_to_reboot;
        self.last_error = null;
    }
};

test "RA8FW-2387: OtaUpdater verifies Ed25519 manifest, SHA-256 Slot B staging, and 10s check timeout" {
    var updater: OtaUpdater = .{};
    try std.testing.expectError(error.Offline, updater.beginCheck(false));
    try updater.beginCheck(true);
    try std.testing.expect(!updater.tickCheck(5000));
    try std.testing.expect(updater.tickCheck(5000));
    try std.testing.expectEqual(OtaStageState.failed, updater.state);
    try std.testing.expectEqual(@as(?OtaError, error.Timeout), updater.last_error);

    // Build signed manifest over test firmware image
    var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    Sha256.hash("ra8-ota-test-key", &seed, .{});
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);

    const payload = "RA8P1-SLOT-B-FIRMWARE-IMAGE-V0.2.0";
    var digest: [32]u8 = undefined;
    Sha256.hash(payload, &digest, .{});

    var tmp_m = OtaManifest{ .size_bytes = payload.len, .sha256 = digest };
    @memcpy(tmp_m.version_buf[0..5], "0.2.0");
    tmp_m.version_len = 5;
    var msg_buf: [96]u8 = undefined;
    const msg = formatManifestSigningBytes(&tmp_m, &msg_buf);
    const sig = try kp.sign(msg, null);

    var sha_hex: [64]u8 = undefined;
    var sig_hex: [128]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        sha_hex[i * 2] = hex_chars[b >> 4];
        sha_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    for (sig.toBytes(), 0..) |b, i| {
        sig_hex[i * 2] = hex_chars[b >> 4];
        sig_hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }

    var json_buf: [384]u8 = undefined;
    const json = try std.fmt.bufPrint(
        &json_buf,
        "{{\"version\":\"0.2.0\",\"size_bytes\":{d},\"sha256\":\"{s}\",\"sig_ed25519\":\"{s}\",\"url\":\"https://ota.locked.cv/v0.2.0.bin\"}}",
        .{ payload.len, sha_hex, sig_hex },
    );
    try updater.acceptManifest(json, kp.public_key.toBytes());
    try std.testing.expectEqual(OtaStageState.available, updater.state);
    try updater.stageChunk(payload[0..16]);
    try updater.stageChunk(payload[16..]);
    try updater.finalizeAndArmSlotB();
    try std.testing.expect(updater.slot_b_swap_armed);
    try std.testing.expectEqual(OtaStageState.ready_to_reboot, updater.state);
}
