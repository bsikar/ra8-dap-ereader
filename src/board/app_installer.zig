//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding `.fwapp` v3 package validator, Ed25519 signature
//! verifier (unified onto `ra8-firmware` `fw_app` 224-byte `HeaderV3`),
//! installed app registry (up to 8 user apps alongside the 6 built-in apps),
//! and versioned CRC-32 `/STATE/APPS.BIN` state codec.

const std = @import("std");
pub const fw_app = @import("fw_app");
pub const sdk = @import("fwapp_sdk.zig");
pub const runner = @import("fwapp_runner.zig");
pub const TrustedKeystore = sdk.TrustedKeystore;
pub const HostAbiV3 = sdk.HostAbiV3;
pub const trusted_keys_path = sdk.trusted_keys_path;

const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const MAGIC: [4]u8 = fw_app.magic;
pub const FORMAT_VERSION: u32 = fw_app.format_version;
pub const ABI_MAJOR: u16 = fw_app.abi_major;
pub const ABI_MINOR: u16 = fw_app.abi_minor;
pub const ABI_VERSION: u32 = ABI_MAJOR;
pub const HEADER_SIZE: usize = fw_app.header_size; // 224 bytes

pub const HeaderV3 = fw_app.HeaderV3;
pub const NormalizedManifest = fw_app.NormalizedManifest;
pub const PlatformLimits = fw_app.PlatformLimits;
pub const CapMask = fw_app.CapMask;
pub const Flags = fw_app.Flags;

pub const max_app_id_len: usize = fw_app.appimg.Width.app_id - 1; // 31 (32 w/ NUL)
pub const max_name_len: usize = fw_app.appimg.Width.display_name - 1; // 31 (32 w/ NUL)
pub const max_version_len: usize = 16;
pub const max_author_len: usize = 24;
pub const max_source_path_len: usize = 48;
pub const sha256_len: usize = fw_app.package_v3.Format.sha256_bytes;
pub const sig_len: usize = fw_app.package_v3.Format.signature_bytes;
pub const icon_bytes: usize = fw_app.package_v3.Format.icon_bytes; // 64 B (16x16 2bpp)

pub const max_user_apps: usize = 8;
pub const max_code_size: u32 = 256 * 1024;
pub const max_data_size: u32 = 128 * 1024;
pub const default_platform_limits: PlatformLimits = .{
    .max_ram_bytes = 256 * 1024,
    .max_stack_bytes = 64 * 1024,
    .max_flash_bytes = 512 * 1024,
    .host_abi_major = ABI_MAJOR,
    .host_abi_minor = ABI_MINOR,
};
pub const max_package_size: usize = HEADER_SIZE + default_platform_limits.max_flash_bytes;

pub const packages_dir: []const u8 = "/APPS";
pub const state_file_path: []const u8 = "/STATE/APPS.BIN";
pub const STATE_MAGIC: [4]u8 = .{ 'R', '8', 'A', 'P' };
pub const STATE_VERSION: u8 = 2;
pub const STATE_ENTRY_WIRE_SIZE: usize = 240;
pub const STATE_WIRE_SIZE: usize = 8 + (max_user_apps * STATE_ENTRY_WIRE_SIZE) + 4; // 1932 bytes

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
    InvalidFlags,
    EmptyCode,
    CodeTooLarge,
    DataTooLarge,
    BudgetExceeded,
    InvalidEntryOffset,
    TruncatedPayload,
    TrailingData,
    PayloadCrcMismatch,
    PayloadDigestMismatch,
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

/// Trust policy for `.fwapp` v3 validation & installation.
/// Production installs (`allow_dev_packages = false`) fail closed unless a
/// non-null, non-zero `trusted_pubkey` is pinned and verifies the Ed25519
/// signature over `header[0..160] || payload`.
pub const TrustMode = struct {
    allow_dev_packages: bool = false,
    trusted_pubkey: ?[Ed25519.PublicKey.encoded_length]u8 = null,
    extra_pubkeys: []const [Ed25519.PublicKey.encoded_length]u8 = &.{},
    limits: PlatformLimits = default_platform_limits,
    granted_caps: u64 = CapMask.known,

    pub fn hasAnyTrustedKey(self: TrustMode) bool {
        if (self.trusted_pubkey) |pk| {
            if (!isAllZero(&pk)) return true;
        }
        for (self.extra_pubkeys) |pk| {
            if (!isAllZero(&pk)) return true;
        }
        return false;
    }
};

/// Canonical 64-bit capability flags aligned 1:1 with `ra8-firmware` `fw_app.CapMask`.
pub const Permission = enum(u6) {
    display = 0,
    storage = 1,
    network = 2,
    led = 3,
    audio = 4,
    camera = 5,
    ipc = 6,
    crypto = 7,
    sensors = 8,
    bluetooth = 9,
    usb = 10,
    timer_hr = 11,
    rtc = 12,
    power = 13,
    clipboard = 14,
    notifications = 15,

    pub fn bit(self: Permission) u64 {
        return @as(u64, 1) << @backingInt(self);
    }

    pub fn label(self: Permission) []const u8 {
        return switch (self) {
            .display => "Display",
            .storage => "Storage",
            .network => "Network",
            .led => "Frontlight",
            .audio => "Audio",
            .camera => "Camera",
            .ipc => "IPC",
            .crypto => "Crypto",
            .sensors => "Sensors",
            .bluetooth => "Bluetooth",
            .usb => "USB",
            .timer_hr => "Timer",
            .rtc => "RTC",
            .power => "Power",
            .clipboard => "Clipboard",
            .notifications => "Alerts",
        };
    }

    pub fn key(self: Permission) []const u8 {
        return switch (self) {
            .display => "display",
            .storage => "storage",
            .network => "network",
            .led => "led",
            .audio => "audio",
            .camera => "camera",
            .ipc => "ipc",
            .crypto => "crypto",
            .sensors => "sensors",
            .bluetooth => "bluetooth",
            .usb => "usb",
            .timer_hr => "timer_hr",
            .rtc => "rtc",
            .power => "power",
            .clipboard => "clipboard",
            .notifications => "notifications",
        };
    }
};

pub const PermissionsMask = struct {
    bits: u64 = 0,

    pub const display: u64 = CapMask.display;
    pub const storage: u64 = CapMask.storage;
    pub const network: u64 = CapMask.network;
    pub const led: u64 = CapMask.led;
    pub const audio: u64 = CapMask.audio;
    pub const camera: u64 = CapMask.camera;
    pub const ipc: u64 = CapMask.ipc;
    pub const crypto: u64 = CapMask.crypto;
    pub const sensors: u64 = CapMask.sensors;
    pub const bluetooth: u64 = CapMask.bluetooth;
    pub const usb: u64 = CapMask.usb;
    pub const timer_hr: u64 = CapMask.timer_hr;
    pub const rtc: u64 = CapMask.rtc;
    pub const power: u64 = CapMask.power;
    pub const clipboard: u64 = CapMask.clipboard;
    pub const notifications: u64 = CapMask.notifications;
    pub const known_mask: u64 = CapMask.known;

    pub const all = [_]Permission{
        .display,
        .storage,
        .network,
        .led,
        .audio,
        .camera,
        .ipc,
        .crypto,
        .sensors,
        .bluetooth,
        .usb,
        .timer_hr,
        .rtc,
        .power,
        .clipboard,
        .notifications,
    };

    pub fn fromBits(bits: u64) PermissionsMask {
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
    abi_major: u16 = ABI_MAJOR,
    abi_minor: u16 = ABI_MINOR,
    abi_version: u32 = ABI_VERSION,
    app_version_major: u16 = 0,
    app_version_minor: u16 = 0,
    app_version_patch: u16 = 0,
    flags: u16 = 0,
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
    bss_size: u32 = 0,
    stack_size: u32 = 0,
    ram_cap_bytes: u32 = 0,
    flash_cap_bytes: u32 = 0,
    entry_offset: u32 = 0,
    icon_offset: u32 = 0,
    icon_length: u32 = 0,
    has_icon: bool = false,
    payload_sha256: [sha256_len]u8 = @splat(0),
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
    bss_size: u32 = 0,
    stack_size: u32 = 0,
    ram_cap_bytes: u32 = 0,
    flash_cap_bytes: u32 = 0,
    entry_offset: u32 = 0,
    payload_sha256: [sha256_len]u8 = @splat(0),
    total_size: u32 = 0,
    has_icon: bool = false,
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
            .bss_size = info.bss_size,
            .stack_size = info.stack_size,
            .ram_cap_bytes = info.ram_cap_bytes,
            .flash_cap_bytes = info.flash_cap_bytes,
            .entry_offset = info.entry_offset,
            .payload_sha256 = info.payload_sha256,
            .total_size = info.total_size,
            .has_icon = info.has_icon,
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

fn isAllZero(bytes: []const u8) bool {
    var acc: u8 = 0;
    for (bytes) |b| acc |= b;
    return acc == 0;
}

fn copyBounded(dst: []u8, src: []const u8) u8 {
    const n = @min(dst.len, src.len);
    @memset(dst, 0);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn appendDecU16(dst: []u8, pos: *usize, val: u16) void {
    var tmp: [5]u8 = undefined;
    var n: usize = 0;
    var v = val;
    if (v == 0) {
        tmp[0] = '0';
        n = 1;
    } else {
        while (v > 0) : (v /= 10) {
            tmp[n] = @intCast('0' + (v % 10));
            n += 1;
        }
    }
    while (n > 0 and pos.* < dst.len) {
        n -= 1;
        dst[pos.*] = tmp[n];
        pos.* += 1;
    }
}

fn formatSemver(dst: *[max_version_len]u8, major: u16, minor: u16, patch: u16) u8 {
    @memset(dst, 0);
    var pos: usize = 0;
    appendDecU16(dst, &pos, major);
    if (pos < dst.len) {
        dst[pos] = '.';
        pos += 1;
    }
    appendDecU16(dst, &pos, minor);
    if (pos < dst.len) {
        dst[pos] = '.';
        pos += 1;
    }
    appendDecU16(dst, &pos, patch);
    return @intCast(pos);
}

fn mapFwAppError(err: fw_app.PackageError, bytes_len: usize) InstallError {
    return switch (err) {
        error.ShortImage => if (bytes_len < HEADER_SIZE) error.TruncatedHeader else error.TruncatedPayload,
        error.InvalidMagic => error.InvalidMagic,
        error.UnsupportedFormat => error.UnsupportedFormat,
        error.UnsupportedAbi => error.AbiMismatch,
        error.InvalidFlags => error.InvalidFlags,
        error.InvalidCapability => error.UnknownPermissions,
        error.InvalidIdentity => error.InvalidMetadata,
        error.BudgetExceeded => error.BudgetExceeded,
        error.OutOfRange => error.InvalidEntryOffset,
        error.DigestMismatch => error.PayloadDigestMismatch,
        error.UnsignedImage => error.SignatureRequired,
        error.AccessDenied => error.UnknownPermissions,
        error.BadSignature => error.InvalidSignature,
        error.BufferTooSmall => error.BufferTooSmall,
        error.SigningFailed => error.InvalidSignature,
    };
}

/// Parses and validates a unified `.fwapp` v3 (224-byte `HeaderV3`) binary image
/// without heap allocation, delegating header/budget/SHA-256/Ed25519 checks to
/// `ra8-firmware`'s `fw_app`.
pub fn parseAndValidate(bytes: []const u8, trust_mode: TrustMode) InstallError!PackageInfo {
    const manifest = fw_app.parseWithLimits(bytes, trust_mode.limits) catch |err| {
        return mapFwAppError(err, bytes.len);
    };

    const expected_total = manifest.header_size + manifest.payload_len;
    if (bytes.len > expected_total) return error.TrailingData;

    const app_id_s = manifest.appIdSlice();
    const display_s = manifest.displayNameSlice();
    if (app_id_s.len == 0 or display_s.len == 0) return error.InvalidMetadata;
    for (display_s) |ch| {
        if (ch < 0x20 or ch > 0x7E) return error.InvalidMetadata;
    }

    const sig_status: SignatureStatus = blk: {
        if (isAllZero(&manifest.signature)) break :blk .dev_unsigned;
        if (trust_mode.trusted_pubkey) |pk| {
            if (!isAllZero(&pk)) {
                if (fw_app.verify(.{
                    .public_key = &pk,
                    .granted_caps = trust_mode.granted_caps,
                    .limits = trust_mode.limits,
                }, bytes)) |_| {
                    break :blk .verified;
                } else |_| {}
            }
        }
        for (trust_mode.extra_pubkeys) |*pk| {
            if (isAllZero(pk)) continue;
            if (fw_app.verify(.{
                .public_key = pk,
                .granted_caps = trust_mode.granted_caps,
                .limits = trust_mode.limits,
            }, bytes)) |_| {
                break :blk .verified;
            } else |_| {}
        }
        break :blk .invalid;
    };

    var info = PackageInfo{
        .format_version = manifest.format_version,
        .abi_major = manifest.abi_major,
        .abi_minor = manifest.abi_minor,
        .abi_version = manifest.abi_major,
        .app_version_major = manifest.app_version_major,
        .app_version_minor = manifest.app_version_minor,
        .app_version_patch = manifest.app_version_patch,
        .flags = manifest.flags,
        .permissions = PermissionsMask.fromBits(manifest.capability_mask),
        .code_size = manifest.code_size,
        .data_size = manifest.data_size,
        .bss_size = manifest.bss_size,
        .stack_size = manifest.stack_size,
        .ram_cap_bytes = manifest.ram_cap_bytes,
        .flash_cap_bytes = manifest.flash_cap_bytes,
        .entry_offset = manifest.entry_offset,
        .icon_offset = manifest.icon_offset,
        .icon_length = manifest.icon_length,
        .has_icon = manifest.icon_length == icon_bytes,
        .payload_sha256 = manifest.payload_sha256,
        .total_size = @intCast(expected_total),
        .signature_status = sig_status,
    };
    info.app_id_len = copyBounded(&info.app_id_buf, app_id_s);
    info.name_len = copyBounded(&info.name_buf, display_s);
    info.version_len = formatSemver(
        &info.version_buf,
        manifest.app_version_major,
        manifest.app_version_minor,
        manifest.app_version_patch,
    );
    const author_lbl = switch (sig_status) {
        .verified => "Signed Publisher",
        .dev_unsigned => "Local Dev",
        .invalid => "Unverified",
    };
    info.author_len = copyBounded(&info.author_buf, author_lbl);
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

    /// Strict production install requiring a pinned non-null, non-zero Ed25519
    /// public key (fail-closed; never permits unsigned dev packages).
    pub fn installSignedPackage(
        self: *InstalledAppRegistry,
        bytes: []const u8,
        pinned_pubkey: *const [Ed25519.PublicKey.encoded_length]u8,
        source_path: []const u8,
    ) InstallError!*const InstalledApp {
        if (isAllZero(pinned_pubkey)) return error.SignatureRequired;
        return self.installPackageFromPath(bytes, .{
            .allow_dev_packages = false,
            .trusted_pubkey = pinned_pubkey.*,
        }, source_path);
    }

    /// Validates, enforces fail-closed signature policy, and installs (or upgrades
    /// in-place) a user `.fwapp` v3 package into the registry.
    pub fn installPackageFromPath(
        self: *InstalledAppRegistry,
        bytes: []const u8,
        trust_mode: TrustMode,
        source_path: []const u8,
    ) InstallError!*const InstalledApp {
        const info = try parseAndValidate(bytes, trust_mode);
        switch (info.signature_status) {
            .verified => {
                // Defense-in-depth: verified must only come from a non-zero pinned or keystore key.
                if (!trust_mode.hasAnyTrustedKey()) return error.SignatureRequired;
            },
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

    pub fn setPermissions(self: *InstalledAppRegistry, app_id: []const u8, bits: u64) InstallError!void {
        const idx = self.findIndex(app_id) orelse return error.NotFound;
        const mask = PermissionsMask.fromBits(bits);
        if (mask.hasUnknownBits()) return error.UnknownPermissions;
        self.entries[idx].permissions = mask;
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
            @memcpy(out[off + 0 .. off + 31], &e.app_id_buf);
            @memcpy(out[off + 31 .. off + 62], &e.name_buf);
            @memcpy(out[off + 62 .. off + 78], &e.version_buf);
            @memcpy(out[off + 78 .. off + 102], &e.author_buf);
            @memcpy(out[off + 102 .. off + 150], &e.source_path_buf);
            out[off + 150] = @min(e.app_id_len, max_app_id_len);
            out[off + 151] = @min(e.name_len, max_name_len);
            out[off + 152] = @min(e.version_len, max_version_len);
            out[off + 153] = @min(e.author_len, max_author_len);
            out[off + 154] = @min(e.source_path_len, max_source_path_len);
            out[off + 155] = @backingInt(e.signature_status);
            out[off + 156] = @intFromBool(e.has_icon);
            std.mem.writeInt(u64, out[off + 160 ..][0..8], e.permissions.bits, .little);
            std.mem.writeInt(u32, out[off + 168 ..][0..4], e.code_size, .little);
            std.mem.writeInt(u32, out[off + 172 ..][0..4], e.data_size, .little);
            std.mem.writeInt(u32, out[off + 176 ..][0..4], e.bss_size, .little);
            std.mem.writeInt(u32, out[off + 180 ..][0..4], e.stack_size, .little);
            std.mem.writeInt(u32, out[off + 184 ..][0..4], e.ram_cap_bytes, .little);
            std.mem.writeInt(u32, out[off + 188 ..][0..4], e.flash_cap_bytes, .little);
            std.mem.writeInt(u32, out[off + 192 ..][0..4], e.entry_offset, .little);
            std.mem.writeInt(u32, out[off + 196 ..][0..4], e.total_size, .little);
            @memcpy(out[off + 200 .. off + 232], &e.payload_sha256);
        }

        const crc = std.hash.Crc32.hash(out[0 .. STATE_WIRE_SIZE - 4]);
        std.mem.writeInt(u32, out[STATE_WIRE_SIZE - 4 ..][0..4], crc, .little);
    }

    /// Zero-copy in-place reset (avoids stack copy on Cortex-M85).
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
            if (PermissionsMask.fromBits(std.mem.readInt(u64, raw[off + 160 ..][0..8], .little)).hasUnknownBits()) {
                return error.CorruptState;
            }
            if (std.enums.fromInt(SignatureStatus, raw[off + 155]) == null) return error.CorruptState;
            const id_len = raw[off + 150];
            const name_len = raw[off + 151];
            const ver_len = raw[off + 152];
            const author_len = raw[off + 153];
            const path_len = raw[off + 154];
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
            @memcpy(&e.app_id_buf, raw[off + 0 .. off + 31]);
            @memcpy(&e.name_buf, raw[off + 31 .. off + 62]);
            @memcpy(&e.version_buf, raw[off + 62 .. off + 78]);
            @memcpy(&e.author_buf, raw[off + 78 .. off + 102]);
            @memcpy(&e.source_path_buf, raw[off + 102 .. off + 150]);
            e.app_id_len = raw[off + 150];
            e.name_len = raw[off + 151];
            e.version_len = raw[off + 152];
            e.author_len = raw[off + 153];
            e.source_path_len = raw[off + 154];
            e.signature_status = std.enums.fromInt(SignatureStatus, raw[off + 155]).?;
            e.has_icon = raw[off + 156] != 0;
            e.permissions = PermissionsMask.fromBits(std.mem.readInt(u64, raw[off + 160 ..][0..8], .little));
            e.code_size = std.mem.readInt(u32, raw[off + 168 ..][0..4], .little);
            e.data_size = std.mem.readInt(u32, raw[off + 172 ..][0..4], .little);
            e.bss_size = std.mem.readInt(u32, raw[off + 176 ..][0..4], .little);
            e.stack_size = std.mem.readInt(u32, raw[off + 180 ..][0..4], .little);
            e.ram_cap_bytes = std.mem.readInt(u32, raw[off + 184 ..][0..4], .little);
            e.flash_cap_bytes = std.mem.readInt(u32, raw[off + 188 ..][0..4], .little);
            e.entry_offset = std.mem.readInt(u32, raw[off + 192 ..][0..4], .little);
            e.total_size = std.mem.readInt(u32, raw[off + 196 ..][0..4], .little);
            @memcpy(&e.payload_sha256, raw[off + 200 .. off + 232]);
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
    app_version_major: u16 = 0,
    app_version_minor: u16 = 1,
    app_version_patch: u16 = 0,
    abi_major: u16 = ABI_MAJOR,
    abi_minor: u16 = ABI_MINOR,
    flags: u16 = Flags.pic_code,
    permissions_mask: u64 = 0,
    entry_offset: u32 = 0,
    bss_size: u32 = 0,
    stack_size: u32 = 4096,
    ram_cap_bytes: u32 = 32 * 1024,
    flash_cap_bytes: u32 = 64 * 1024,
    code: []const u8 = &.{ 0x70, 0x47, 0x00, 0xBF },
    data: []const u8 = &.{},
    icon: ?*const [icon_bytes]u8 = null,
    signing_keypair: ?Ed25519.KeyPair = null,
};

/// Zero-heap `.fwapp` v3 (224-byte `HeaderV3`) packer for tests and fixtures.
/// When `signing_keypair` is set, delegates directly to `fw_app.packInto`.
pub fn packTestPackage(out: []u8, opts: PackOptions) InstallError![]const u8 {
    const spec = fw_app.PackSpec{
        .abi_major = opts.abi_major,
        .abi_minor = opts.abi_minor,
        .app_version_major = opts.app_version_major,
        .app_version_minor = opts.app_version_minor,
        .app_version_patch = opts.app_version_patch,
        .flags = opts.flags,
        .entry_offset = opts.entry_offset,
        .bss_size = opts.bss_size,
        .stack_size = opts.stack_size,
        .ram_cap_bytes = opts.ram_cap_bytes,
        .flash_cap_bytes = opts.flash_cap_bytes,
        .capability_mask = opts.permissions_mask,
        .app_id = opts.app_id,
        .display_name = opts.name,
    };
    if (opts.signing_keypair) |kp| {
        return fw_app.packInto(out, spec, opts.code, opts.data, opts.icon, kp) catch |err| {
            return mapFwAppError(err, out.len);
        };
    }

    // Unsigned dev-mode v3 package with real SHA-256 payload digest and zero signature.
    const need = fw_app.packedSize(opts.code.len, opts.data.len, opts.icon != null);
    if (out.len < need) return error.BufferTooSmall;
    if (opts.app_id.len == 0 or opts.app_id.len > max_app_id_len) return error.InvalidMetadata;
    if (opts.name.len == 0 or opts.name.len > max_name_len) return error.InvalidMetadata;
    if (opts.code.len == 0) return error.EmptyCode;

    const code_u32: u32 = @intCast(opts.code.len);
    const data_u32: u32 = @intCast(opts.data.len);
    const icon_off: u32 = if (opts.icon != null) code_u32 + data_u32 else 0;
    const icon_len: u32 = if (opts.icon != null) icon_bytes else 0;

    var hdr = HeaderV3{
        .magic = MAGIC,
        .format_version = FORMAT_VERSION,
        .abi_major = opts.abi_major,
        .abi_minor = opts.abi_minor,
        .app_version_major = opts.app_version_major,
        .app_version_minor = opts.app_version_minor,
        .app_version_patch = opts.app_version_patch,
        .flags = opts.flags,
        .entry_offset = opts.entry_offset,
        .code_size = code_u32,
        .data_size = data_u32,
        .bss_size = opts.bss_size,
        .stack_size = opts.stack_size,
        .ram_cap_bytes = opts.ram_cap_bytes,
        .flash_cap_bytes = opts.flash_cap_bytes,
        .capability_mask = opts.permissions_mask,
        .icon_offset = icon_off,
        .icon_length = icon_len,
    };
    @memcpy(hdr.app_id[0..opts.app_id.len], opts.app_id);
    @memcpy(hdr.display_name[0..opts.name.len], opts.name);

    const payload = out[HEADER_SIZE..need];
    @memcpy(payload[0..opts.code.len], opts.code);
    @memcpy(payload[opts.code.len .. opts.code.len + opts.data.len], opts.data);
    if (opts.icon) |ic| {
        @memcpy(payload[opts.code.len + opts.data.len ..][0..icon_bytes], ic);
    }
    Sha256.hash(payload, &hdr.payload_sha256, .{});
    @memcpy(out[0..HEADER_SIZE], std.mem.asBytes(&hdr));
    return out[0..need];
}

test "fwapp v3 unified 224B HeaderV3 Ed25519 verify, icon, and fail-closed security" {
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x42);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const wrong_seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x99);
    const wrong_kp = try Ed25519.KeyPair.generateDeterministic(wrong_seed);
    const test_icon: [icon_bytes]u8 = @splat(0xAA);

    var buf: [HEADER_SIZE + 128]u8 = undefined;
    const pkg = try packTestPackage(&buf, .{
        .app_id = "hello.fwapp",
        .name = "Hello E-Reader",
        .app_version_major = 1,
        .app_version_minor = 2,
        .app_version_patch = 3,
        .permissions_mask = PermissionsMask.display | PermissionsMask.storage | PermissionsMask.led,
        .code = &.{ 0x00, 0x20, 0x70, 0x47, 0x00, 0xBF, 0x70, 0x47 },
        .data = &.{ 1, 2, 3, 4 },
        .icon = &test_icon,
        .signing_keypair = kp,
    });

    // Exact on-disk wire magic is ASCII "FWAP" and header is 224 bytes.
    try std.testing.expectEqual(@as(usize, 224), HEADER_SIZE);
    try std.testing.expectEqualStrings("FWAP", pkg[0..4]);

    // 1. Valid pinned public key verifies cleanly.
    const pubkey = kp.public_key.toBytes();
    const info = try parseAndValidate(pkg, .{ .trusted_pubkey = pubkey });
    try std.testing.expectEqualStrings("hello.fwapp", info.appId());
    try std.testing.expectEqualStrings("Hello E-Reader", info.name());
    try std.testing.expectEqualStrings("1.2.3", info.version());
    try std.testing.expectEqual(SignatureStatus.verified, info.signature_status);
    try std.testing.expect(info.has_icon);
    try std.testing.expectEqual(@as(u32, icon_bytes), info.icon_length);
    try std.testing.expect(info.permissions.has(.display));
    try std.testing.expect(info.permissions.has(.storage));
    try std.testing.expect(info.permissions.has(.led));

    // 2. Fail-closed when trusted_pubkey is null or all-zero (even for a validly signed pkg).
    const no_key_info = try parseAndValidate(pkg, .{ .trusted_pubkey = null });
    try std.testing.expectEqual(SignatureStatus.invalid, no_key_info.signature_status);
    const zero_key: [32]u8 = @splat(0);
    const zero_key_info = try parseAndValidate(pkg, .{ .trusted_pubkey = zero_key });
    try std.testing.expectEqual(SignatureStatus.invalid, zero_key_info.signature_status);

    // 3. Wrong public key marks signature invalid.
    const wrong_info = try parseAndValidate(pkg, .{ .trusted_pubkey = wrong_kp.public_key.toBytes() });
    try std.testing.expectEqual(SignatureStatus.invalid, wrong_info.signature_status);

    // 4. Tampered payload byte fails SHA-256 verification.
    var tampered: [HEADER_SIZE + 128]u8 = undefined;
    @memcpy(tampered[0..pkg.len], pkg);
    tampered[HEADER_SIZE] ^= 0x01;
    try std.testing.expectError(error.PayloadDigestMismatch, parseAndValidate(tampered[0..pkg.len], .{ .trusted_pubkey = pubkey }));

    // 5. Wrong magic (including reversed "PAWF") fails with InvalidMagic.
    @memcpy(tampered[0..pkg.len], pkg);
    @memcpy(tampered[0..4], "PAWF");
    try std.testing.expectError(error.InvalidMagic, parseAndValidate(tampered[0..pkg.len], .{ .trusted_pubkey = pubkey }));

    // 6. Legacy v2 format_version rejected.
    @memcpy(tampered[0..pkg.len], pkg);
    std.mem.writeInt(u32, tampered[4..8], 2, .little);
    try std.testing.expectError(error.UnsupportedFormat, parseAndValidate(tampered[0..pkg.len], .{ .trusted_pubkey = pubkey }));

    // 7. Trailing bytes rejected.
    var trailing: [HEADER_SIZE + 129]u8 = undefined;
    @memcpy(trailing[0..pkg.len], pkg);
    trailing[pkg.len] = 0xFF;
    try std.testing.expectError(error.TrailingData, parseAndValidate(trailing[0 .. pkg.len + 1], .{ .trusted_pubkey = pubkey }));

    // 8. RAM budget exceeding platform ceiling rejected with BudgetExceeded.
    const over_ram = try packTestPackage(&buf, .{
        .app_id = "big.ram",
        .name = "Big RAM",
        .ram_cap_bytes = default_platform_limits.max_ram_bytes + 4096,
        .signing_keypair = kp,
    });
    try std.testing.expectError(error.BudgetExceeded, parseAndValidate(over_ram, .{ .trusted_pubkey = pubkey }));

    // 9. ABI mismatch rejected.
    const bad_abi = try packTestPackage(&buf, .{
        .app_id = "future.abi",
        .name = "Future ABI",
        .abi_major = ABI_MAJOR + 1,
        .signing_keypair = kp,
    });
    try std.testing.expectError(error.AbiMismatch, parseAndValidate(bad_abi, .{ .trusted_pubkey = pubkey }));
}

test "InstalledAppRegistry enforces pinned keys, dev mode, built-in protection, 8-app cap, and /STATE/APPS.BIN CRC" {
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x21);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const pubkey = kp.public_key.toBytes();
    const zero_key: [32]u8 = @splat(0);

    var reg = InstalledAppRegistry.init();
    var pkg_buf: [HEADER_SIZE + 128]u8 = undefined;

    // Unsigned dev package blocked when allow_dev_packages=false (fail-closed!).
    const dev_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "hello",
        .name = "Hello App",
        .permissions_mask = PermissionsMask.storage | PermissionsMask.network,
        .signing_keypair = null,
    });
    try std.testing.expectError(error.SignatureRequired, reg.installPackage(dev_pkg, .{ .allow_dev_packages = false }));
    try std.testing.expectError(error.SignatureRequired, reg.installSignedPackage(dev_pkg, &pubkey, "/APPS/HELLO.FWAPP"));
    try std.testing.expectError(error.SignatureRequired, reg.installSignedPackage(dev_pkg, &zero_key, "/APPS/HELLO.FWAPP"));

    // Allowed when dev mode is explicitly enabled.
    const installed = try reg.installPackageFromPath(dev_pkg, .{ .allow_dev_packages = true }, "/APPS/HELLO.FWAPP");
    try std.testing.expectEqualStrings("hello", installed.appId());
    try std.testing.expectEqualStrings("/APPS/HELLO.FWAPP", installed.sourcePath());
    try std.testing.expectEqual(SignatureStatus.dev_unsigned, installed.signature_status);

    // Signed production upgrade with pinned non-null key succeeds with .verified.
    const signed_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "hello",
        .name = "Hello App Signed",
        .permissions_mask = PermissionsMask.storage | PermissionsMask.network,
        .signing_keypair = kp,
    });
    const upgraded = try reg.installSignedPackage(signed_pkg, &pubkey, "/APPS/HELLO.FWAPP");
    try std.testing.expectEqual(SignatureStatus.verified, upgraded.signature_status);
    try std.testing.expectEqualStrings("Hello App Signed", upgraded.name());
    try std.testing.expectEqual(@as(usize, 1), reg.count);

    // Built-in ID collision rejected on install & uninstall.
    const spoof_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "reader",
        .name = "Fake Reader",
        .signing_keypair = kp,
    });
    try std.testing.expectError(error.BuiltinIdReserved, reg.installSignedPackage(spoof_pkg, &pubkey, "/APPS/READER.FWAPP"));
    try std.testing.expectError(error.CoreAppProtected, reg.uninstallById("settings"));

    // Fill remaining 7 slots up to max_user_apps = 8, then verify RegistryFull.
    var id_buf: [16]u8 = undefined;
    for (1..max_user_apps) |i| {
        const id_s = try std.fmt.bufPrint(&id_buf, "app_{d}", .{i});
        const p = try packTestPackage(&pkg_buf, .{
            .app_id = id_s,
            .name = id_s,
            .signing_keypair = kp,
        });
        _ = try reg.installSignedPackage(p, &pubkey, "");
    }
    try std.testing.expectEqual(max_user_apps, reg.count);

    const overflow_pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "app_overflow",
        .name = "Overflow",
        .signing_keypair = kp,
    });
    try std.testing.expectError(error.RegistryFull, reg.installSignedPackage(overflow_pkg, &pubkey, ""));

    // Encode & decode /STATE/APPS.BIN roundtrip + CRC-32 tamper detection.
    var wire: [STATE_WIRE_SIZE]u8 = undefined;
    reg.encodeState(&wire);
    const decoded = try InstalledAppRegistry.decodeState(&wire);
    try std.testing.expectEqual(reg.count, decoded.count);
    const found = decoded.findById("hello") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Hello App Signed", found.name());
    try std.testing.expectEqualStrings("/APPS/HELLO.FWAPP", found.sourcePath());
    try std.testing.expect(found.permissions.has(.storage));
    try std.testing.expect(found.permissions.has(.network));
    try std.testing.expectEqual(SignatureStatus.verified, found.signature_status);

    wire[24] ^= 0x80;
    try std.testing.expectError(error.StateCrcMismatch, InstalledAppRegistry.decodeState(&wire));

    try reg.uninstallById("hello");
    try std.testing.expectEqual(max_user_apps - 1, reg.count);
    try std.testing.expect(reg.findById("hello") == null);
    try std.testing.expectError(error.NotFound, reg.uninstallById("hello"));
}

test "PermissionsMask formats canonical 64-bit CapMask labels deterministically" {
    const sample = PermissionsMask.fromBits(PermissionsMask.display | PermissionsMask.storage | PermissionsMask.audio);
    try std.testing.expectEqual(@as(usize, 3), sample.count());
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("Display, Storage, Audio", sample.formatLabels(&buf));

    const all_caps = PermissionsMask.fromBits(PermissionsMask.known_mask);
    try std.testing.expectEqual(@as(usize, 16), all_caps.count());
    try std.testing.expect(!all_caps.hasUnknownBits());
    try std.testing.expect(PermissionsMask.fromBits(@as(u64, 1) << 16).hasUnknownBits());

    const empty = PermissionsMask.fromBits(0);
    try std.testing.expectEqualStrings("None (Sandboxed)", empty.formatLabels(&buf));
}

test "BUILTIN_APP_IDS reserves files and decodeStateInto restores cleanly without stack copy" {
    try std.testing.expect(isBuiltinId("files"));
    try std.testing.expect(isBuiltinId("FILES"));
    var pkg_buf: [HEADER_SIZE + 32]u8 = undefined;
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

test "RA8FW-2554: TrustedKeystore extra_pubkeys verifies Ed25519 signed packages without Dev Mode" {
    _ = sdk;
    _ = runner;
    const seed: [Ed25519.KeyPair.seed_length]u8 = @splat(0x7A);
    const dev_kp = try Ed25519.KeyPair.generateDeterministic(seed);
    var pkg_buf: [1024]u8 = undefined;
    const code = [_]u8{ 0x00, 0x20, 0x70, 0x47 };
    const pkg = try packTestPackage(&pkg_buf, .{
        .app_id = "signed.fwapp",
        .name = "Signed User App",
        .app_version_major = 2,
        .app_version_minor = 1,
        .app_version_patch = 0,
        .permissions_mask = CapMask.display | CapMask.led,
        .code = &code,
        .signing_keypair = dev_kp,
    });

    var ks = TrustedKeystore.initWithReleaseKey();
    try std.testing.expect(ks.addKey(dev_kp.public_key.bytes));

    const trust = TrustMode{
        .allow_dev_packages = false,
        .trusted_pubkey = ks.primaryKey(),
        .extra_pubkeys = ks.keysSlice(),
    };
    const info = try parseAndValidate(pkg, trust);
    try std.testing.expectEqual(SignatureStatus.verified, info.signature_status);

    var reg = InstalledAppRegistry.init();
    const inst = try reg.installPackageFromPath(pkg, trust, "/APPS/SIGNED.FWAPP");
    try std.testing.expectEqual(SignatureStatus.verified, inst.signature_status);
    try std.testing.expectEqualStrings("signed.fwapp", inst.appId());
}
