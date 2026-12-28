//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding `.fwapp` v3 package validator, Ed25519 signature
//! verifier, installed app registry (up to 8 user apps alongside the 5
//! built-in apps), and versioned CRC-32 `/STATE/APPS.BIN` state codec.

const std = @import("std");
const Ed25519 = std.crypto.sign.Ed25519;

pub const MAGIC: [4]u8 = .{ 'F', 'W', 'A', 'P' };
pub const FORMAT_VERSION: u32 = 3;
pub const ABI_VERSION: u32 = 3;

pub const max_app_id_len: usize = 24;
pub const max_name_len: usize = 32;
pub const max_version_len: usize = 16;
pub const max_author_len: usize = 24;
pub const max_source_path_len: usize = 48;
pub const sig_len: usize = 64;

pub const OFF_MAGIC: usize = 0x00;
pub const OFF_FORMAT_VERSION: usize = 0x04;
pub const OFF_ABI_VERSION: usize = 0x08;
pub const OFF_APP_ID: usize = 0x0C;
pub const OFF_NAME: usize = 0x24;
pub const OFF_VERSION: usize = 0x44;
pub const OFF_AUTHOR: usize = 0x54;
pub const OFF_PERMISSIONS_MASK: usize = 0x6C;
pub const OFF_CODE_SIZE: usize = 0x70;
pub const OFF_DATA_SIZE: usize = 0x74;
pub const OFF_ENTRY_OFFSET: usize = 0x78;
pub const OFF_PAYLOAD_CRC32: usize = 0x7C;
pub const OFF_SIG_ED25519: usize = 0x80;
pub const OFF_HEADER_CRC32: usize = 0xC0;
pub const HEADER_SIZE: usize = 0xC4; // 196 bytes

pub const max_user_apps: usize = 8;
pub const max_code_size: u32 = 256 * 1024;
pub const max_data_size: u32 = 128 * 1024;
pub const max_package_size: usize = HEADER_SIZE + max_code_size + max_data_size;

pub const packages_dir: []const u8 = "/APPS";
pub const state_file_path: []const u8 = "/STATE/APPS.BIN";
pub const STATE_MAGIC: [4]u8 = .{ 'R', '8', 'A', 'P' };
pub const STATE_VERSION: u8 = 1;
pub const STATE_ENTRY_WIRE_SIZE: usize = 176;
pub const STATE_WIRE_SIZE: usize = 8 + (max_user_apps * STATE_ENTRY_WIRE_SIZE) + 4; // 1420 bytes

pub const builtin_app_ids = [_][]const u8{
    "launcher",
    "reader",
    "dap",
    "camera",
    "settings",
    "files",
};

pub const InstallError = error{
    TruncatedHeader,
    InvalidMagic,
    UnsupportedFormat,
    HeaderCrcMismatch,
    AbiMismatch,
    UnknownPermissions,
    EmptyCode,
    CodeTooLarge,
    DataTooLarge,
    InvalidEntryOffset,
    TruncatedPayload,
    TrailingData,
    PayloadCrcMismatch,
    InvalidMetadata,
    SignatureRequired,
    InvalidSignature,
    BuiltinIdReserved,
    CoreAppProtected,
    RegistryFull,
    NotFound,
    BufferTooSmall,
    CorruptState,
    StateCrcMismatch,
};

pub const SignatureStatus = enum(u8) {
    verified = 0,
    dev_unsigned = 1,
    invalid = 2,

    pub fn badge(self: SignatureStatus) []const u8 {
        return switch (self) {
            .verified => "VERIFIED",
            .dev_unsigned => "DEV UNSIGNED",
            .invalid => "INVALID",
        };
    }
};

pub const TrustMode = struct {
    allow_dev_packages: bool = false,
    trusted_pubkey: ?[Ed25519.PublicKey.encoded_length]u8 = null,
};

pub const Permission = enum(u5) {
    storage_read = 0,
    storage_write = 1,
    audio_out = 2,
    wifi = 3,
    bluetooth = 4,
    camera = 5,
    frontlight = 6,

    pub fn bit(self: Permission) u32 {
        return @as(u32, 1) << @backingInt(self);
    }

    pub fn label(self: Permission) []const u8 {
        return switch (self) {
            .storage_read => "Storage Read",
            .storage_write => "Storage Write",
            .audio_out => "Audio Output",
            .wifi => "Wi-Fi",
            .bluetooth => "Bluetooth",
            .camera => "Camera",
            .frontlight => "Frontlight",
        };
    }

    pub fn key(self: Permission) []const u8 {
        return switch (self) {
            .storage_read => "storage_read",
            .storage_write => "storage_write",
            .audio_out => "audio_out",
            .wifi => "wifi",
            .bluetooth => "bluetooth",
            .camera => "camera",
            .frontlight => "frontlight",
        };
    }
};

pub const PermissionsMask = struct {
    bits: u32 = 0,

    pub const storage_read: u32 = Permission.storage_read.bit();
    pub const storage_write: u32 = Permission.storage_write.bit();
    pub const audio_out: u32 = Permission.audio_out.bit();
    pub const wifi: u32 = Permission.wifi.bit();
    pub const bluetooth: u32 = Permission.bluetooth.bit();
    pub const camera: u32 = Permission.camera.bit();
    pub const frontlight: u32 = Permission.frontlight.bit();
    pub const known_mask: u32 =
        storage_read | storage_write | audio_out | wifi | bluetooth | camera | frontlight;

    pub const all = [_]Permission{
        .storage_read,
        .storage_write,
        .audio_out,
        .wifi,
        .bluetooth,
        .camera,
        .frontlight,
    };

    pub fn fromBits(bits: u32) PermissionsMask {
        return .{ .bits = bits };
    }

    pub fn has(self: PermissionsMask, perm: Permission) bool {
        return (self.bits & perm.bit()) != 0;
    }

    pub fn hasUnknownBits(self: PermissionsMask) bool {
        return (self.bits & ~known_mask) != 0;
    }

    pub fn count(self: PermissionsMask) usize {
        return @popCount(self.bits & known_mask);
    }

    pub fn collectLabels(self: PermissionsMask, out: *[all.len][]const u8) [][]const u8 {
        var n: usize = 0;
        for (all) |perm| {
            if (self.has(perm)) {
                out[n] = perm.label();
                n += 1;
            }
        }
        return out[0..n];
    }

    pub fn formatLabels(self: PermissionsMask, out: []u8) []const u8 {
        var labels: [all.len][]const u8 = undefined;
        const active = self.collectLabels(&labels);
        if (active.len == 0) {
            const none_str = "None (Sandboxed)";
            const n = @min(none_str.len, out.len);
            @memcpy(out[0..n], none_str[0..n]);
            return out[0..n];
        }
        var pos: usize = 0;
        for (active, 0..) |lbl, idx| {
            if (idx > 0) {
                if (pos + 2 > out.len) break;
                @memcpy(out[pos .. pos + 2], ", ");
                pos += 2;
            }
            const n = @min(lbl.len, out.len - pos);
            @memcpy(out[pos .. pos + n], lbl[0..n]);
            pos += n;
        }
        return out[0..pos];
    }
};

pub const PackageInfo = struct {
    format_version: u32 = FORMAT_VERSION,
    abi_version: u32 = ABI_VERSION,
    app_id_buf: [max_app_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    version_buf: [max_version_len]u8 = @splat(0),
    version_len: u8 = 0,
    author_buf: [max_author_len]u8 = @splat(0),
    author_len: u8 = 0,
    permissions: PermissionsMask = .{},
    code_size: u32 = 0,
    data_size: u32 = 0,
    entry_offset: u32 = 0,
    payload_crc32: u32 = 0,
    header_crc32: u32 = 0,
    total_size: u32 = 0,
    signature_status: SignatureStatus = .invalid,

    pub fn appId(self: *const PackageInfo) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }

    pub fn name(self: *const PackageInfo) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn version(self: *const PackageInfo) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn author(self: *const PackageInfo) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn isInstallAllowed(self: *const PackageInfo, trust_mode: TrustMode) bool {
        return switch (self.signature_status) {
            .verified => true,
            .dev_unsigned => trust_mode.allow_dev_packages,
            .invalid => false,
        };
    }
};

pub const InstalledApp = struct {
    app_id_buf: [max_app_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    version_buf: [max_version_len]u8 = @splat(0),
    version_len: u8 = 0,
    author_buf: [max_author_len]u8 = @splat(0),
    author_len: u8 = 0,
    source_path_buf: [max_source_path_len]u8 = @splat(0),
    source_path_len: u8 = 0,
    permissions: PermissionsMask = .{},
    code_size: u32 = 0,
    data_size: u32 = 0,
    entry_offset: u32 = 0,
    payload_crc32: u32 = 0,
    total_size: u32 = 0,
    signature_status: SignatureStatus = .dev_unsigned,

    pub fn appId(self: *const InstalledApp) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }

    pub fn name(self: *const InstalledApp) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn version(self: *const InstalledApp) []const u8 {
        return self.version_buf[0..self.version_len];
    }

    pub fn author(self: *const InstalledApp) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn sourcePath(self: *const InstalledApp) []const u8 {
        return self.source_path_buf[0..self.source_path_len];
    }

    pub fn fromPackageInfo(info: *const PackageInfo, source_path: []const u8) InstalledApp {
        var entry = InstalledApp{
            .app_id_buf = info.app_id_buf,
            .app_id_len = info.app_id_len,
            .name_buf = info.name_buf,
            .name_len = info.name_len,
            .version_buf = info.version_buf,
            .version_len = info.version_len,
            .author_buf = info.author_buf,
            .author_len = info.author_len,
            .permissions = info.permissions,
            .code_size = info.code_size,
            .data_size = info.data_size,
            .entry_offset = info.entry_offset,
            .payload_crc32 = info.payload_crc32,
            .total_size = info.total_size,
            .signature_status = info.signature_status,
        };
        const pn = @min(source_path.len, max_source_path_len);
        @memcpy(entry.source_path_buf[0..pn], source_path[0..pn]);
        entry.source_path_len = @intCast(pn);
        return entry;
    }
};

pub fn isBuiltinId(app_id: []const u8) bool {
    for (builtin_app_ids) |bid| {
        if (std.ascii.eqlIgnoreCase(app_id, bid)) return true;
    }
    return false;
}

fn validateFixedField(field: []const u8, allow_empty: bool, id_chars_only: bool) InstallError!u8 {
    var len: usize = 0;
    var seen_nul = false;
    for (field) |ch| {
        if (ch == 0) {
            seen_nul = true;
            continue;
        }
        if (seen_nul) return error.InvalidMetadata;
        if (id_chars_only) {
            const ok = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_';
            if (!ok) return error.InvalidMetadata;
        } else {
            if (ch < 0x20 or ch > 0x7E) return error.InvalidMetadata;
        }
        len += 1;
    }
    if (!allow_empty and len == 0) return error.InvalidMetadata;
    return @intCast(len);
}

fn isAllZero(bytes: []const u8) bool {
    var acc: u8 = 0;
    for (bytes) |b| acc |= b;
    return acc == 0;
}

fn verifySignature(
    header_signed: []const u8,
    payload: []const u8,
    sig_bytes: *const [sig_len]u8,
    trust_mode: TrustMode,
) SignatureStatus {
    if (isAllZero(sig_bytes)) return .dev_unsigned;
    const pubkey_bytes = trust_mode.trusted_pubkey orelse return .invalid;
    const pk = Ed25519.PublicKey.fromBytes(pubkey_bytes) catch return .invalid;
    const sig = Ed25519.Signature.fromBytes(sig_bytes.*);
    var verifier = sig.verifier(pk) catch return .invalid;
    verifier.update(header_signed);
    verifier.update(payload);
    verifier.verify() catch return .invalid;
    return .verified;
}

/// Parses and validates a `.fwapp` v3 binary image without heap allocation.
/// Rejects corrupt magic, unsupported format, CRC mismatches, ABI mismatch,
/// invalid metadata, unknown permission bits, truncated/trailing payloads,
/// and oversized code/data segments.
pub fn parseAndValidate(bytes: []const u8, trust_mode: TrustMode) InstallError!PackageInfo {
    if (bytes.len < HEADER_SIZE) return error.TruncatedHeader;
    if (!std.mem.eql(u8, bytes[OFF_MAGIC .. OFF_MAGIC + 4], &MAGIC)) {
        return error.InvalidMagic;
    }

    const fmt_ver = std.mem.readInt(u32, bytes[OFF_FORMAT_VERSION..][0..4], .little);
    if (fmt_ver != FORMAT_VERSION) return error.UnsupportedFormat;

    const stored_hdr_crc = std.mem.readInt(u32, bytes[OFF_HEADER_CRC32..][0..4], .little);
    const calc_hdr_crc = std.hash.Crc32.hash(bytes[0..OFF_HEADER_CRC32]);
    if (stored_hdr_crc != calc_hdr_crc) return error.HeaderCrcMismatch;

    const abi_ver = std.mem.readInt(u32, bytes[OFF_ABI_VERSION..][0..4], .little);
    if (abi_ver != ABI_VERSION) return error.AbiMismatch;

    const perm_bits = std.mem.readInt(u32, bytes[OFF_PERMISSIONS_MASK..][0..4], .little);
    const perms = PermissionsMask.fromBits(perm_bits);
    if (perms.hasUnknownBits()) return error.UnknownPermissions;

    const code_size = std.mem.readInt(u32, bytes[OFF_CODE_SIZE..][0..4], .little);
    const data_size = std.mem.readInt(u32, bytes[OFF_DATA_SIZE..][0..4], .little);
    const entry_offset = std.mem.readInt(u32, bytes[OFF_ENTRY_OFFSET..][0..4], .little);
    const stored_payload_crc = std.mem.readInt(u32, bytes[OFF_PAYLOAD_CRC32..][0..4], .little);

    if (code_size == 0) return error.EmptyCode;
    if (code_size > max_code_size) return error.CodeTooLarge;
    if (data_size > max_data_size) return error.DataTooLarge;
    if (entry_offset >= code_size) return error.InvalidEntryOffset;

    const payload_len: usize = @as(usize, code_size) + @as(usize, data_size);
    const expected_total: usize = HEADER_SIZE + payload_len;
    if (bytes.len < expected_total) return error.TruncatedPayload;
    if (bytes.len > expected_total) return error.TrailingData;

    const payload = bytes[HEADER_SIZE..expected_total];
    const calc_payload_crc = std.hash.Crc32.hash(payload);
    if (stored_payload_crc != calc_payload_crc) return error.PayloadCrcMismatch;

    const app_id_slice = bytes[OFF_APP_ID .. OFF_APP_ID + max_app_id_len];
    const name_slice = bytes[OFF_NAME .. OFF_NAME + max_name_len];
    const ver_slice = bytes[OFF_VERSION .. OFF_VERSION + max_version_len];
    const author_slice = bytes[OFF_AUTHOR .. OFF_AUTHOR + max_author_len];

    const id_len = try validateFixedField(app_id_slice, false, true);
    const name_len = try validateFixedField(name_slice, false, false);
    const ver_len = try validateFixedField(ver_slice, false, false);
    const author_len = try validateFixedField(author_slice, true, false);

    const sig_ptr: *const [sig_len]u8 = bytes[OFF_SIG_ED25519..][0..sig_len];
    const sig_status = verifySignature(bytes[0..OFF_SIG_ED25519], payload, sig_ptr, trust_mode);

    var info = PackageInfo{
        .format_version = fmt_ver,
        .abi_version = abi_ver,
        .app_id_len = id_len,
        .name_len = name_len,
        .version_len = ver_len,
        .author_len = author_len,
        .permissions = perms,
        .code_size = code_size,
        .data_size = data_size,
        .entry_offset = entry_offset,
        .payload_crc32 = stored_payload_crc,
        .header_crc32 = stored_hdr_crc,
        .total_size = @intCast(expected_total),
        .signature_status = sig_status,
    };
    @memcpy(&info.app_id_buf, app_id_slice);
    @memcpy(&info.name_buf, name_slice);
    @memcpy(&info.version_buf, ver_slice);
    @memcpy(&info.author_buf, author_slice);
    return info;
}

pub const InstalledAppRegistry = struct {
    entries: [max_user_apps]InstalledApp = @splat(.{}),
    count: usize = 0,
    allow_dev_packages: bool = false,

    pub fn init() InstalledAppRegistry {
        return .{};
    }

    pub fn installedSlice(self: *const InstalledAppRegistry) []const InstalledApp {
        return self.entries[0..self.count];
    }

    pub fn findIndex(self: *const InstalledAppRegistry, app_id: []const u8) ?usize {
        for (self.entries[0..self.count], 0..) |*e, idx| {
            if (std.mem.eql(u8, e.appId(), app_id)) return idx;
        }
        return null;
    }

    pub fn findById(self: *const InstalledAppRegistry, app_id: []const u8) ?*const InstalledApp {
        const idx = self.findIndex(app_id) orelse return null;
        return &self.entries[idx];
    }

    pub fn installPackage(
        self: *InstalledAppRegistry,
        bytes: []const u8,
        trust_mode: TrustMode,
    ) InstallError!*const InstalledApp {
        return self.installPackageFromPath(bytes, trust_mode, "");
    }

    /// Validates, checks signature policy, and installs (or upgrades in-place)
    /// a user `.fwapp` package into the registry.
    pub fn installPackageFromPath(
        self: *InstalledAppRegistry,
        bytes: []const u8,
        trust_mode: TrustMode,
        source_path: []const u8,
    ) InstallError!*const InstalledApp {
        const info = try parseAndValidate(bytes, trust_mode);
        switch (info.signature_status) {
            .verified => {},
            .dev_unsigned => {
                if (!trust_mode.allow_dev_packages) return error.SignatureRequired;
            },
            .invalid => return error.InvalidSignature,
        }
        if (isBuiltinId(info.appId())) return error.BuiltinIdReserved;

        const record = InstalledApp.fromPackageInfo(&info, source_path);
        if (self.findIndex(info.appId())) |existing_idx| {
            self.entries[existing_idx] = record;
            return &self.entries[existing_idx];
        }
        if (self.count >= max_user_apps) return error.RegistryFull;
        const slot = self.count;
        self.entries[slot] = record;
        self.count += 1;
        return &self.entries[slot];
    }

    pub fn uninstallById(self: *InstalledAppRegistry, app_id: []const u8) InstallError!void {
        if (isBuiltinId(app_id)) return error.CoreAppProtected;
        const idx = self.findIndex(app_id) orelse return error.NotFound;
        var i = idx;
        while (i + 1 < self.count) : (i += 1) {
            self.entries[i] = self.entries[i + 1];
        }
        self.count -= 1;
        self.entries[self.count] = .{};
    }

    /// Encodes registry + `allow_dev_packages` policy into versioned CRC-32 `/STATE/APPS.BIN`.
    pub fn encodeState(self: *const InstalledAppRegistry, out: *[STATE_WIRE_SIZE]u8) void {
        @memset(out, 0);
        @memcpy(out[0..4], &STATE_MAGIC);
        out[4] = STATE_VERSION;
        out[5] = @as(u8, @intFromBool(self.allow_dev_packages));
        out[6] = @intCast(@min(self.count, max_user_apps));
        out[7] = 0;

        for (self.entries[0..@min(self.count, max_user_apps)], 0..) |*e, idx| {
            const off = 8 + idx * STATE_ENTRY_WIRE_SIZE;
            @memcpy(out[off + 0 .. off + 24], &e.app_id_buf);
            @memcpy(out[off + 24 .. off + 56], &e.name_buf);
            @memcpy(out[off + 56 .. off + 72], &e.version_buf);
            @memcpy(out[off + 72 .. off + 96], &e.author_buf);
            @memcpy(out[off + 96 .. off + 144], &e.source_path_buf);
            std.mem.writeInt(u32, out[off + 144 ..][0..4], e.permissions.bits, .little);
            std.mem.writeInt(u32, out[off + 148 ..][0..4], e.code_size, .little);
            std.mem.writeInt(u32, out[off + 152 ..][0..4], e.data_size, .little);
            std.mem.writeInt(u32, out[off + 156 ..][0..4], e.entry_offset, .little);
            std.mem.writeInt(u32, out[off + 160 ..][0..4], e.payload_crc32, .little);
            std.mem.writeInt(u32, out[off + 164 ..][0..4], e.total_size, .little);
            out[off + 168] = @backingInt(e.signature_status);
            out[off + 169] = @min(e.app_id_len, max_app_id_len);
            out[off + 170] = @min(e.name_len, max_name_len);
            out[off + 171] = @min(e.version_len, max_version_len);
            out[off + 172] = @min(e.author_len, max_author_len);
            out[off + 173] = @min(e.source_path_len, max_source_path_len);
        }

        const crc = std.hash.Crc32.hash(out[0 .. STATE_WIRE_SIZE - 4]);
        std.mem.writeInt(u32, out[STATE_WIRE_SIZE - 4 ..][0..4], crc, .little);
    }

    /// Zero-copy in-place reset (avoids ~1.5 KiB by-value stack copy on Cortex-M85).
    pub fn resetInPlace(self: *InstalledAppRegistry) void {
        @memset(std.mem.asBytes(&self.entries), 0);
        self.count = 0;
        self.allow_dev_packages = false;
    }

    /// Decodes and CRC-32 verifies `/STATE/APPS.BIN` directly into `self` with zero stack copy.
    /// Validates every entry before mutating `self` so corrupt files leave existing state intact.
    pub fn decodeStateInto(self: *InstalledAppRegistry, raw: []const u8) InstallError!void {
        if (raw.len < STATE_WIRE_SIZE) return error.CorruptState;
        if (!std.mem.eql(u8, raw[0..4], &STATE_MAGIC) or raw[4] != STATE_VERSION) {
            return error.CorruptState;
        }
        const stored_crc = std.mem.readInt(u32, raw[STATE_WIRE_SIZE - 4 ..][0..4], .little);
        if (stored_crc != std.hash.Crc32.hash(raw[0 .. STATE_WIRE_SIZE - 4])) {
            return error.StateCrcMismatch;
        }
        const count = raw[6];
        if (count > max_user_apps) return error.CorruptState;
        for (0..count) |idx| {
            const off = 8 + idx * STATE_ENTRY_WIRE_SIZE;
            if (PermissionsMask.fromBits(std.mem.readInt(u32, raw[off + 144 ..][0..4], .little)).hasUnknownBits()) return error.CorruptState;
            if (std.enums.fromInt(SignatureStatus, raw[off + 168]) == null) return error.CorruptState;
            const id_len = raw[off + 169];
            const name_len = raw[off + 170];
            const ver_len = raw[off + 171];
            const author_len = raw[off + 172];
            const path_len = raw[off + 173];
            if (id_len == 0 or id_len > max_app_id_len or name_len == 0 or name_len > max_name_len or
                ver_len == 0 or ver_len > max_version_len or author_len > max_author_len or path_len > max_source_path_len)
            {
                return error.CorruptState;
            }
        }
        self.resetInPlace();
        self.count = count;
        self.allow_dev_packages = (raw[5] & 1) != 0;
        for (0..count) |idx| {
            const off = 8 + idx * STATE_ENTRY_WIRE_SIZE;
            var e = &self.entries[idx];
            e.app_id_len = raw[off + 169];
            e.name_len = raw[off + 170];
            e.version_len = raw[off + 171];
            e.author_len = raw[off + 172];
            e.source_path_len = raw[off + 173];
            e.permissions = PermissionsMask.fromBits(std.mem.readInt(u32, raw[off + 144 ..][0..4], .little));
            e.code_size = std.mem.readInt(u32, raw[off + 148 ..][0..4], .little);
            e.data_size = std.mem.readInt(u32, raw[off + 152 ..][0..4], .little);
            e.entry_offset = std.mem.readInt(u32, raw[off + 156 ..][0..4], .little);
            e.payload_crc32 = std.mem.readInt(u32, raw[off + 160 ..][0..4], .little);
            e.total_size = std.mem.readInt(u32, raw[off + 164 ..][0..4], .little);
            e.signature_status = std.enums.fromInt(SignatureStatus, raw[off + 168]).?;
            @memcpy(&e.app_id_buf, raw[off + 0 .. off + 24]);
            @memcpy(&e.name_buf, raw[off + 24 .. off + 56]);
            @memcpy(&e.version_buf, raw[off + 56 .. off + 72]);
            @memcpy(&e.author_buf, raw[off + 72 .. off + 96]);
            @memcpy(&e.source_path_buf, raw[off + 96 .. off + 144]);
        }
    }

    /// Decodes and CRC-32 verifies `/STATE/APPS.BIN` back into an `InstalledAppRegistry`.
    pub fn decodeState(raw: []const u8) InstallError!InstalledAppRegistry {
        var reg: InstalledAppRegistry = undefined;
        try reg.decodeStateInto(raw);
        return reg;
    }
};

pub const PackOptions = struct {
    app_id: []const u8,
    name: []const u8,
    version: []const u8 = "0.1.0",
    author: []const u8 = "RA8 Developer",
    abi_version: u32 = ABI_VERSION,
    permissions_mask: u32 = 0,
    entry_offset: u32 = 0,
    code: []const u8 = &.{ 0x70, 0x47, 0x00, 0xBF },
    data: []const u8 = &.{},
    signing_keypair: ?Ed25519.KeyPair = null,
};

fn writePaddedField(dst: []u8, src: []const u8) InstallError!void {
    if (src.len > dst.len) return error.InvalidMetadata;
    @memset(dst, 0);
    @memcpy(dst[0..src.len], src);
}

/// Zero-heap `.fwapp` v3 test & E2E package builder. Emits an unsigned
/// (`.dev_unsigned`) package when `signing_keypair == null`, or an Ed25519
/// signed (`.verified`) package when a keypair is provided.
pub fn packTestPackage(out: []u8, opts: PackOptions) InstallError![]u8 {
    if (opts.code.len == 0) return error.EmptyCode;
    if (opts.code.len > max_code_size) return error.CodeTooLarge;
    if (opts.data.len > max_data_size) return error.DataTooLarge;
    if (opts.entry_offset >= opts.code.len) return error.InvalidEntryOffset;

    const total = HEADER_SIZE + opts.code.len + opts.data.len;
    if (out.len < total) return error.BufferTooSmall;
    @memset(out[0..HEADER_SIZE], 0);

    @memcpy(out[OFF_MAGIC .. OFF_MAGIC + 4], &MAGIC);
    std.mem.writeInt(u32, out[OFF_FORMAT_VERSION..][0..4], FORMAT_VERSION, .little);
    std.mem.writeInt(u32, out[OFF_ABI_VERSION..][0..4], opts.abi_version, .little);
    try writePaddedField(out[OFF_APP_ID .. OFF_APP_ID + max_app_id_len], opts.app_id);
    try writePaddedField(out[OFF_NAME .. OFF_NAME + max_name_len], opts.name);
    try writePaddedField(out[OFF_VERSION .. OFF_VERSION + max_version_len], opts.version);
    try writePaddedField(out[OFF_AUTHOR .. OFF_AUTHOR + max_author_len], opts.author);
    std.mem.writeInt(u32, out[OFF_PERMISSIONS_MASK..][0..4], opts.permissions_mask, .little);
    std.mem.writeInt(u32, out[OFF_CODE_SIZE..][0..4], @intCast(opts.code.len), .little);
    std.mem.writeInt(u32, out[OFF_DATA_SIZE..][0..4], @intCast(opts.data.len), .little);
    std.mem.writeInt(u32, out[OFF_ENTRY_OFFSET..][0..4], opts.entry_offset, .little);

    const payload_start = HEADER_SIZE;
    @memcpy(out[payload_start .. payload_start + opts.code.len], opts.code);
    if (opts.data.len > 0) {
        @memcpy(out[payload_start + opts.code.len .. total], opts.data);
    }
    const payload = out[payload_start..total];
    const payload_crc = std.hash.Crc32.hash(payload);
    std.mem.writeInt(u32, out[OFF_PAYLOAD_CRC32..][0..4], payload_crc, .little);

    if (opts.signing_keypair) |kp| {
        var nonce_hasher = std.crypto.hash.sha2.Sha256.init(.{});
        nonce_hasher.update(out[0..OFF_SIG_ED25519]);
        nonce_hasher.update(payload);
        var base_nonce: [32]u8 = undefined;
        nonce_hasher.final(&base_nonce);
        var signer = kp.signerWithBaseNonce(base_nonce, null) catch return error.InvalidSignature;
        signer.update(out[0..OFF_SIG_ED25519]);
        signer.update(payload);
        const sig = signer.finalize();
        @memcpy(out[OFF_SIG_ED25519 .. OFF_SIG_ED25519 + sig_len], &sig.toBytes());
    }

    const hdr_crc = std.hash.Crc32.hash(out[0..OFF_HEADER_CRC32]);
    std.mem.writeInt(u32, out[OFF_HEADER_CRC32..][0..4], hdr_crc, .little);
    return out[0..total];
}

test "fwapp v3 header layout and signed vs dev-unsigned validation" {
    try std.testing.expectEqual(@as(usize, 196), HEADER_SIZE);
    try std.testing.expectEqual(@as(usize, 1420), STATE_WIRE_SIZE);

    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x42);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    var pkg_buf: [512]u8 = undefined;

    // 1. Signed package verifies cleanly with matching pubkey and reports .invalid with wrong key.
    const signed = try packTestPackage(&pkg_buf, .{
        .app_id = "chess.ra8",
        .name = "E-Ink Chess",
        .version = "1.2.0",
        .author = "RA8 Community",
        .permissions_mask = PermissionsMask.storage_read | PermissionsMask.frontlight,
        .code = &.{ 0x00, 0xBF, 0x70, 0x47, 0x01, 0x20, 0x70, 0x47 },
        .data = "CHESS!",
        .signing_keypair = kp,
    });
    const info_ok = try parseAndValidate(signed, .{ .trusted_pubkey = kp.public_key.toBytes() });
    try std.testing.expectEqual(SignatureStatus.verified, info_ok.signature_status);
    try std.testing.expectEqualStrings("chess.ra8", info_ok.appId());
    try std.testing.expectEqualStrings("E-Ink Chess", info_ok.name());
    try std.testing.expectEqualStrings("1.2.0", info_ok.version());
    try std.testing.expectEqualStrings("RA8 Community", info_ok.author());
    try std.testing.expect(info_ok.permissions.has(.storage_read));
    try std.testing.expect(info_ok.permissions.has(.frontlight));
    try std.testing.expect(!info_ok.permissions.has(.wifi));
    try std.testing.expect(info_ok.isInstallAllowed(.{ .allow_dev_packages = false }));

    var wrong_pk = kp.public_key.toBytes();
    wrong_pk[0] ^= 0xFF;
    const info_bad_key = try parseAndValidate(signed, .{ .trusted_pubkey = wrong_pk });
    try std.testing.expectEqual(SignatureStatus.invalid, info_bad_key.signature_status);
    try std.testing.expect(!info_bad_key.isInstallAllowed(.{ .allow_dev_packages = true }));

    // Non-zero signature with no pinned key is honestly .invalid (never .verified).
    const info_no_key = try parseAndValidate(signed, .{ .trusted_pubkey = null });
    try std.testing.expectEqual(SignatureStatus.invalid, info_no_key.signature_status);

    // 2. Dev-unsigned package parses as .dev_unsigned and requires allow_dev_packages to install.
    const unsigned = try packTestPackage(&pkg_buf, .{
        .app_id = "hello.fwapp",
        .name = "Hello FWAPP",
        .version = "0.1.0",
        .author = "Local Dev",
        .permissions_mask = PermissionsMask.audio_out,
    });
    const dev_info = try parseAndValidate(unsigned, .{});
    try std.testing.expectEqual(SignatureStatus.dev_unsigned, dev_info.signature_status);
    try std.testing.expect(!dev_info.isInstallAllowed(.{ .allow_dev_packages = false }));
    try std.testing.expect(dev_info.isInstallAllowed(.{ .allow_dev_packages = true }));
}

test "parseAndValidate rejects corrupt magic, CRCs, ABI mismatch, truncation, and oversized code" {
    var buf: [512]u8 = undefined;
    const valid = try packTestPackage(&buf, .{
        .app_id = "notes.app",
        .name = "Quick Notes",
        .code = &.{ 0x70, 0x47, 0x00, 0xBF },
        .data = "DATA",
    });

    // Truncated header
    try std.testing.expectError(error.TruncatedHeader, parseAndValidate(valid[0..100], .{}));

    // Bad magic
    var bad = buf;
    bad[0] = 'X';
    try std.testing.expectError(error.InvalidMagic, parseAndValidate(bad[0..valid.len], .{}));

    // Unsupported format version
    bad = buf;
    std.mem.writeInt(u32, bad[OFF_FORMAT_VERSION..][0..4], 2, .little);
    try std.testing.expectError(error.UnsupportedFormat, parseAndValidate(bad[0..valid.len], .{}));

    // Header CRC corruption
    bad = buf;
    bad[OFF_NAME] ^= 0x01;
    try std.testing.expectError(error.HeaderCrcMismatch, parseAndValidate(bad[0..valid.len], .{}));

    // ABI mismatch (with recomputed header CRC)
    const bad_abi = try packTestPackage(&bad, .{
        .app_id = "notes.app",
        .name = "Quick Notes",
        .abi_version = ABI_VERSION + 1,
    });
    try std.testing.expectError(error.AbiMismatch, parseAndValidate(bad_abi, .{}));

    // Truncated payload
    try std.testing.expectError(error.TruncatedPayload, parseAndValidate(valid[0 .. valid.len - 2], .{}));

    // Payload CRC corruption
    bad = buf;
    bad[HEADER_SIZE] ^= 0xFF;
    try std.testing.expectError(error.PayloadCrcMismatch, parseAndValidate(bad[0..valid.len], .{}));

    // Oversized code_size (> MAX_CODE_SIZE) with recomputed header CRC
    bad = buf;
    std.mem.writeInt(u32, bad[OFF_CODE_SIZE..][0..4], max_code_size + 4, .little);
    std.mem.writeInt(u32, bad[OFF_HEADER_CRC32..][0..4], std.hash.Crc32.hash(bad[0..OFF_HEADER_CRC32]), .little);
    try std.testing.expectError(error.CodeTooLarge, parseAndValidate(bad[0..valid.len], .{}));

    // Unknown permissions bit rejected
    bad = buf;
    std.mem.writeInt(u32, bad[OFF_PERMISSIONS_MASK..][0..4], 1 << 31, .little);
    std.mem.writeInt(u32, bad[OFF_HEADER_CRC32..][0..4], std.hash.Crc32.hash(bad[0..OFF_HEADER_CRC32]), .little);
    try std.testing.expectError(error.UnknownPermissions, parseAndValidate(bad[0..valid.len], .{}));
}

test "InstalledAppRegistry enforces trust policy, 8-app cap, builtin protection, and STATE/APPS.BIN roundtrip" {
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x77);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    var reg = InstalledAppRegistry.init();
    var pkg_buf: [512]u8 = undefined;

    // Unsigned rejected when allow_dev_packages == false.
    const dev_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "hello",
        .name = "Hello App",
        .permissions_mask = PermissionsMask.storage_read | PermissionsMask.wifi,
    });
    try std.testing.expectError(
        error.SignatureRequired,
        reg.installPackageFromPath(dev_pkg, .{ .allow_dev_packages = false }, "/APPS/HELLO.FWAPP"),
    );

    // Allowed when allow_dev_packages == true.
    reg.allow_dev_packages = true;
    const installed = try reg.installPackageFromPath(dev_pkg, .{ .allow_dev_packages = true }, "/APPS/HELLO.FWAPP");
    try std.testing.expectEqualStrings("hello", installed.appId());
    try std.testing.expectEqualStrings("/APPS/HELLO.FWAPP", installed.sourcePath());
    try std.testing.expectEqual(SignatureStatus.dev_unsigned, installed.signature_status);

    // Built-in ID collision rejected on install & uninstall.
    const spoof_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "reader",
        .name = "Fake Reader",
        .signing_keypair = kp,
    });
    try std.testing.expectError(
        error.BuiltinIdReserved,
        reg.installPackage(spoof_pkg, .{ .trusted_pubkey = kp.public_key.toBytes() }),
    );
    try std.testing.expectError(error.CoreAppProtected, reg.uninstallById("settings"));

    // Fill remaining 7 slots up to MAX_USER_APPS = 8, then verify RegistryFull.
    var id_buf: [16]u8 = undefined;
    for (1..max_user_apps) |i| {
        const id_s = try std.fmt.bufPrint(&id_buf, "app_{d}", .{i});
        const p = try packTestPackage(&pkg_buf, .{
            .app_id = id_s,
            .name = id_s,
            .signing_keypair = kp,
        });
        _ = try reg.installPackage(p, .{ .trusted_pubkey = kp.public_key.toBytes() });
    }
    try std.testing.expectEqual(max_user_apps, reg.count);

    const overflow_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "app_overflow",
        .name = "Overflow",
        .signing_keypair = kp,
    });
    try std.testing.expectError(
        error.RegistryFull,
        reg.installPackage(overflow_pkg, .{ .trusted_pubkey = kp.public_key.toBytes() }),
    );

    // Encode & decode /STATE/APPS.BIN roundtrip + CRC-32 tamper detection.
    var wire: [STATE_WIRE_SIZE]u8 = undefined;
    reg.encodeState(&wire);
    const decoded = try InstalledAppRegistry.decodeState(&wire);
    try std.testing.expectEqual(reg.count, decoded.count);
    try std.testing.expectEqual(reg.allow_dev_packages, decoded.allow_dev_packages);
    const found = decoded.findById("hello") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Hello App", found.name());
    try std.testing.expectEqualStrings("/APPS/HELLO.FWAPP", found.sourcePath());
    try std.testing.expect(found.permissions.has(.storage_read));
    try std.testing.expect(found.permissions.has(.wifi));

    // Bit flip triggers StateCrcMismatch.
    wire[24] ^= 0x80;
    try std.testing.expectError(error.StateCrcMismatch, InstalledAppRegistry.decodeState(&wire));

    // Uninstall compacts registry cleanly.
    try reg.uninstallById("hello");
    try std.testing.expectEqual(max_user_apps - 1, reg.count);
    try std.testing.expect(reg.findById("hello") == null);
    try std.testing.expectError(error.NotFound, reg.uninstallById("hello"));
}

test "PermissionsMask formats all 7 permission labels deterministically" {
    const all_perms = PermissionsMask.fromBits(PermissionsMask.known_mask);
    try std.testing.expectEqual(@as(usize, 7), all_perms.count());
    var buf: [160]u8 = undefined;
    const formatted = all_perms.formatLabels(&buf);
    try std.testing.expectEqualStrings(
        "Storage Read, Storage Write, Audio Output, Wi-Fi, Bluetooth, Camera, Frontlight",
        formatted,
    );
    const empty = PermissionsMask.fromBits(0);
    try std.testing.expectEqualStrings("None (Sandboxed)", empty.formatLabels(&buf));
}

test "BUILTIN_APP_IDS reserves files and decodeStateInto restores cleanly without stack copy" {
    try std.testing.expect(isBuiltinId("files"));
    try std.testing.expect(isBuiltinId("FILES"));
    var pkg_buf: [HEADER_SIZE + 16]u8 = undefined;
    const pkg = try packTestPackage(&pkg_buf, .{ .app_id = "files", .name = "Spoofed Files" });
    var reg = InstalledAppRegistry.init();
    try std.testing.expectError(
        error.BuiltinIdReserved,
        reg.installPackageFromPath(pkg, .{ .allow_dev_packages = true }, "/APPS/files.fwapp"),
    );
    const ok_pkg = try packTestPackage(&pkg_buf, .{ .app_id = "notes", .name = "Notes" });
    _ = try reg.installPackageFromPath(ok_pkg, .{ .allow_dev_packages = true }, "/APPS/notes.fwapp");
    var wire: [STATE_WIRE_SIZE]u8 = undefined;
    reg.encodeState(&wire);
    var restored = InstalledAppRegistry.init();
    try restored.decodeStateInto(&wire);
    try std.testing.expectEqual(@as(usize, 1), restored.count);
    try std.testing.expectEqualStrings("notes", restored.installedSlice()[0].appId());
}
