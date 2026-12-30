//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding header and container validators aligning
//! `ra8-dap-ereader` with `ra8-firmware`'s `NPU1` (`.npub`) Ethos-U55 model
//! container and `fw-translate`'s `TMNT` (`.tmnt`) NMT + `TRN1` (`.trn1`)
//! translation sidecar contracts, plus explicit diagnostics for legacy raw
//! `.vela` / `TFL3` files that require `.npub` packaging.

const std = @import("std");

pub const npu1_magic: u32 = 0x3155_504E; // Little-endian "NPU1"
pub const npu1_version: u32 = 1;
pub const npu1_header_bytes: usize = 32;
pub const npu1_region_desc_bytes: usize = 16;
pub const npu1_max_regions: u32 = 8;
pub const npu1_arena_align: u32 = 16;
pub const npu1_rflag_baked: u32 = 0x1;
pub const npu1_rflag_alias: u32 = 0x2;
pub const npu1_rflag_known: u32 = npu1_rflag_baked | npu1_rflag_alias;
pub const fnv1a_offset: u32 = 0x811C_9DC5;
pub const fnv1a_prime: u32 = 0x0100_0193;

pub const tmnt_magic: u32 = 0x544E_4D54; // Little-endian "TMNT"
pub const tmnt_version: u16 = 1;
pub const tmnt_header_bytes: usize = 84;
pub const tmnt_prefix_bytes: usize = 56;
pub const tmnt_known_flags: u16 = 0x001F;
pub const tmnt_flag_decoder_ssru: u16 = 0x0008;
pub const tmnt_max_vocab: u32 = 262_144;

pub const trn1_magic: u32 = 0x314E_5254; // Little-endian "TRN1"
pub const trn1_version: u16 = 1;
pub const trn1_header_bytes: usize = 96;
pub const trn1_prefix_bytes: usize = 64;
pub const trn1_page_bytes: usize = 12;
pub const trn1_bubble_bytes: usize = 44;
pub const trn1_flag_in_progress: u16 = 1 << 0;
pub const trn1_known_flags: u16 = trn1_flag_in_progress;

pub const raw_vela_magic: u32 = 0x414C_4556; // Little-endian "VELA"
pub const raw_tfl3_magic: u32 = 0x334C_4654; // Little-endian "TFL3"

pub const ContainerError = error{
    TruncatedHeader,
    InvalidMagic,
    UnsupportedVersion,
    InvalidFlags,
    SizeMismatch,
    OutOfRange,
    ChecksumMismatch,
};

pub const ModelContainerFormat = enum(u8) {
    unknown = 0,
    npu1 = 1,
    tmnt = 2,
    trn1 = 3,
};

/// Explains why a probed model or sidecar file succeeded or failed validation.
pub const DiagnosticReason = enum(u8) {
    ok = 0,
    missing = 1,
    truncated_header = 2,
    invalid_magic = 3,
    unsupported_version = 4,
    invalid_flags = 5,
    size_mismatch = 6,
    out_of_range = 7,
    checksum_mismatch = 8,
    legacy_raw_vela = 9,
    legacy_raw_tfl3 = 10,
    wrong_container = 11,
    buffer_too_small = 12,

    pub fn label(self: DiagnosticReason) []const u8 {
        return switch (self) {
            .ok => "OK",
            .missing => "MISSING",
            .truncated_header => "TRUNCATED",
            .invalid_magic => "BAD_MAGIC",
            .unsupported_version => "BAD_VER",
            .invalid_flags => "BAD_FLAGS",
            .size_mismatch => "SIZE_MISMATCH",
            .out_of_range => "OUT_OF_RANGE",
            .checksum_mismatch => "BAD_CRC",
            .legacy_raw_vela => "RAW_VELA_USE_NPUB",
            .legacy_raw_tfl3 => "RAW_TFL3_USE_NPUB",
            .wrong_container => "WRONG_FMT",
            .buffer_too_small => "NEEDS_LARGER_BUF",
        };
    }
};

pub const Npu1RegionRole = enum(u32) {
    weights = 0,
    scratch = 1,
    input = 2,
    output = 3,
    other = 4,
};

pub const Npu1Header = struct {
    version: u32 = 0,
    total_bytes: u32 = 0,
    region_count: u32 = 0,
    cmd_offset: u32 = 0,
    cmd_bytes: u32 = 0,
    accel: u32 = 0,
    checksum: u32 = 0,
};

pub const Npu1Region = struct {
    role: u32 = 0,
    flags: u32 = 0,
    size: u32 = 0,
    data_offset: u32 = 0,

    pub fn isBaked(self: Npu1Region) bool {
        return (self.flags & npu1_rflag_baked) != 0;
    }

    pub fn isAlias(self: Npu1Region) bool {
        return (self.flags & npu1_rflag_alias) != 0;
    }
};

pub const Npu1BlobInfo = struct {
    header: Npu1Header = .{},
    regions: [npu1_max_regions]Npu1Region = @splat(.{}),
    arena_bytes: u32 = 0,
    baked_count: u8 = 0,
};

pub const TmntHeader = struct {
    version: u16 = 0,
    model_flags: u16 = 0,
    total_bytes: u32 = 0,
    meta_crc32: u32 = 0,
    payload_crc32: u32 = 0,
    nmt_model: u8 = 0,
    num_heads: u8 = 0,
    num_enc_layers: u8 = 0,
    num_dec_layers: u8 = 0,
    d_model: u16 = 0,
    d_ff: u16 = 0,
    max_seq_len: u16 = 0,
    vocab_size: u32 = 0,
    ln_eps: f32 = 0,
    vocab_off: u32 = 0,
    vocab_bytes: u32 = 0,
    shortlist_off: u32 = 0,
    shortlist_bytes: u32 = 0,
    tensor_count: u32 = 0,
    weights_off: u32 = 0,
    weights_bytes: u32 = 0,
    full_header_checked: bool = false,
};

pub const Trn1Header = struct {
    format_version: u16 = 0,
    flags: u16 = 0,
    total_bytes: u32 = 0,
    file_crc32: u32 = 0,
    chapter_hash: [32]u8 = @splat(0),
    detector_model_version: u32 = 0,
    ocr_model_version: u32 = 0,
    nmt_model_version: u32 = 0,
    glossary_revision: u32 = 0,
    source_lang: u8 = 0,
    page_count: u16 = 0,
    bubble_count: u32 = 0,
    line_break_count: u32 = 0,
    text_pool_bytes: u32 = 0,
    full_header_checked: bool = false,
};

fn readU16Le(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

fn readU32Le(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn spanOk(offset: u32, size: u32, limit: u32) bool {
    return size <= limit and offset <= (limit - size);
}

fn alignUp(val: u32, alignment: u32) ?u32 {
    const mask = alignment - 1;
    if (val > std.math.maxInt(u32) - mask) return null;
    return (val + mask) & ~mask;
}

/// Computes FNV-1a 32-bit checksum matching `ra8_hal`'s `npu_loader.zig`.
pub fn computeFnv1a(bytes: []const u8) u32 {
    var digest: u32 = fnv1a_offset;
    for (bytes) |b| {
        digest = (digest ^ b) *% fnv1a_prime;
    }
    return digest;
}

/// Identifies the container format from the first 4 magic bytes.
pub fn detectContainerFormat(head: []const u8) ModelContainerFormat {
    if (head.len < 4) return .unknown;
    return switch (readU32Le(head, 0)) {
        npu1_magic => .npu1,
        tmnt_magic => .tmnt,
        trn1_magic => .trn1,
        else => .unknown,
    };
}

/// Detects legacy raw uncontainerized `"VELA"` or FlatBuffers `"TFL3"` prefixes
/// so pack diagnostics can tell the user to repackage into `.NPUB`.
pub fn detectLegacyRawDiagnostic(head: []const u8) ?DiagnosticReason {
    if (head.len >= 4 and readU32Le(head, 0) == raw_vela_magic) {
        return .legacy_raw_vela;
    }
    if (head.len >= 8 and readU32Le(head, 4) == raw_tfl3_magic) {
        return .legacy_raw_tfl3;
    }
    return null;
}

pub fn diagnosticFromError(err: ContainerError) DiagnosticReason {
    return switch (err) {
        error.TruncatedHeader => .truncated_header,
        error.InvalidMagic => .invalid_magic,
        error.UnsupportedVersion => .unsupported_version,
        error.InvalidFlags => .invalid_flags,
        error.SizeMismatch => .size_mismatch,
        error.OutOfRange => .out_of_range,
        error.ChecksumMismatch => .checksum_mismatch,
    };
}

/// Validates a 32-byte `NPU1` (`.npub`) header prefix without loading the payload.
pub fn validateNpu1Header(head: []const u8, file_size: ?u64) ContainerError!Npu1Header {
    if (head.len < npu1_header_bytes) return error.TruncatedHeader;
    if (readU32Le(head, 0) != npu1_magic) return error.InvalidMagic;
    const version = readU32Le(head, 4);
    if (version != npu1_version) return error.UnsupportedVersion;

    const total_bytes = readU32Le(head, 8);
    const region_count = readU32Le(head, 12);
    const cmd_offset = readU32Le(head, 16);
    const cmd_bytes = readU32Le(head, 20);
    const accel = readU32Le(head, 24);
    const checksum = readU32Le(head, 28);

    if (total_bytes < npu1_header_bytes) return error.OutOfRange;
    if (file_size) |sz| {
        if (sz != total_bytes) return error.SizeMismatch;
    }
    if (region_count > npu1_max_regions) return error.OutOfRange;
    if (cmd_bytes == 0) return error.OutOfRange;

    const rtable_bytes: u32 = region_count * @as(u32, npu1_region_desc_bytes);
    if (!spanOk(@as(u32, npu1_header_bytes), rtable_bytes, total_bytes)) return error.OutOfRange;
    if (!spanOk(cmd_offset, cmd_bytes, total_bytes)) return error.OutOfRange;
    if (cmd_offset < @as(u32, npu1_header_bytes) + rtable_bytes) return error.OutOfRange;

    return .{
        .version = version,
        .total_bytes = total_bytes,
        .region_count = region_count,
        .cmd_offset = cmd_offset,
        .cmd_bytes = cmd_bytes,
        .accel = accel,
        .checksum = checksum,
    };
}

/// Fully validates an `NPU1` (`.npub`) container: 32-byte header, all 16-byte
/// region descriptors, 16-byte aligned arena planning, and payload FNV-1a digest.
pub fn validateNpu1Blob(blob: []const u8) ContainerError!Npu1BlobInfo {
    const hdr = try validateNpu1Header(blob, blob.len);
    const payload_start = npu1_header_bytes;
    const digest = computeFnv1a(blob[payload_start..hdr.total_bytes]);
    if (digest != hdr.checksum) return error.ChecksumMismatch;

    var info = Npu1BlobInfo{ .header = hdr };
    const rtable_end: u32 = @as(u32, npu1_header_bytes) + hdr.region_count * @as(u32, npu1_region_desc_bytes);
    var arena_used: u32 = 0;

    var r: u32 = 0;
    while (r < hdr.region_count) : (r += 1) {
        const off = npu1_header_bytes + @as(usize, r) * npu1_region_desc_bytes;
        const reg = Npu1Region{
            .role = readU32Le(blob, off + 0),
            .flags = readU32Le(blob, off + 4),
            .size = readU32Le(blob, off + 8),
            .data_offset = readU32Le(blob, off + 12),
        };
        if ((reg.flags & ~npu1_rflag_known) != 0) return error.InvalidFlags;
        if (reg.isBaked()) {
            if (!spanOk(reg.data_offset, reg.size, hdr.total_bytes)) return error.OutOfRange;
            if (reg.size > 0 and reg.data_offset < rtable_end) return error.OutOfRange;
            info.baked_count += 1;
        } else if (!reg.isAlias()) {
            const aligned = alignUp(arena_used, npu1_arena_align) orelse return error.OutOfRange;
            arena_used = std.math.add(u32, aligned, reg.size) catch return error.OutOfRange;
        }
        info.regions[r] = reg;
    }
    info.arena_bytes = arena_used;
    return info;
}

/// Extracts an embedded baked region with matching `role` and 4-byte magic (e.g. `"TCHR"`
/// charset table embedded inside an OCR `.npub` container).
pub fn findBakedRegionByMagic(blob: []const u8, role: Npu1RegionRole, magic: u32) ?[]const u8 {
    const info = validateNpu1Blob(blob) catch return null;
    const target_role: u32 = @backingInt(role);
    var r: u32 = 0;
    while (r < info.header.region_count) : (r += 1) {
        const reg = info.regions[r];
        if (!reg.isBaked() or reg.role != target_role or reg.size < 4) continue;
        const start: usize = @intCast(reg.data_offset);
        const end: usize = start + @as(usize, @intCast(reg.size));
        if (end > blob.len) continue;
        if (readU32Le(blob[start..end], 0) == magic) {
            return blob[start..end];
        }
    }
    return null;
}

/// Validates a `TMNT` (`.tmnt`) header from either a 56..83 byte SD prefix or
/// the complete 84-byte fixed header.
pub fn validateTmntHeader(head: []const u8, file_size: ?u64) ContainerError!TmntHeader {
    if (head.len < tmnt_prefix_bytes) return error.TruncatedHeader;
    if (readU32Le(head, 0x00) != tmnt_magic) return error.InvalidMagic;

    const version = readU16Le(head, 0x04);
    if (version != tmnt_version) return error.UnsupportedVersion;
    const model_flags = readU16Le(head, 0x06);
    if ((model_flags & ~tmnt_known_flags) != 0) return error.InvalidFlags;

    const total_bytes = readU32Le(head, 0x08);
    if (total_bytes < tmnt_header_bytes) return error.OutOfRange;
    if (file_size) |sz| {
        if (sz != total_bytes) return error.SizeMismatch;
    }

    const nmt_model = head[0x14];
    const num_heads = head[0x15];
    const num_enc = head[0x16];
    const num_dec = head[0x17];
    const d_model = readU16Le(head, 0x18);
    const d_ff = readU16Le(head, 0x1A);
    const max_seq_len = readU16Le(head, 0x1C);
    const reserved_hdr = readU16Le(head, 0x1E);
    const vocab_size = readU32Le(head, 0x20);
    const unk_id = readU32Le(head, 0x24);
    const bos_id = readU32Le(head, 0x28);
    const eos_id = readU32Le(head, 0x2C);
    const pad_id = readU32Le(head, 0x30);
    const ln_eps: f32 = @bitCast(readU32Le(head, 0x34));

    if (nmt_model == 0 or nmt_model > 3) return error.OutOfRange;
    if (num_heads == 0 or num_heads > 16) return error.OutOfRange;
    if (num_enc == 0 or num_enc > 32) return error.OutOfRange;
    if (num_dec == 0 or num_dec > 32) return error.OutOfRange;
    if (d_model == 0 or d_model > 2048 or (d_model % num_heads) != 0) return error.OutOfRange;
    if (d_ff == 0 or d_ff > 8192) return error.OutOfRange;
    if (max_seq_len == 0 or max_seq_len > 2048) return error.OutOfRange;
    if (reserved_hdr != 0) return error.InvalidFlags;
    if (vocab_size == 0 or vocab_size > tmnt_max_vocab) return error.OutOfRange;
    if (unk_id >= vocab_size or bos_id >= vocab_size or eos_id >= vocab_size or pad_id >= vocab_size) {
        return error.OutOfRange;
    }
    if (!std.math.isFinite(ln_eps) or ln_eps <= 0.0) return error.OutOfRange;

    var hdr = TmntHeader{
        .version = version,
        .model_flags = model_flags,
        .total_bytes = total_bytes,
        .meta_crc32 = readU32Le(head, 0x0C),
        .payload_crc32 = readU32Le(head, 0x10),
        .nmt_model = nmt_model,
        .num_heads = num_heads,
        .num_enc_layers = num_enc,
        .num_dec_layers = num_dec,
        .d_model = d_model,
        .d_ff = d_ff,
        .max_seq_len = max_seq_len,
        .vocab_size = vocab_size,
        .ln_eps = ln_eps,
    };

    if (head.len >= tmnt_header_bytes) {
        hdr.vocab_off = readU32Le(head, 0x38);
        hdr.vocab_bytes = readU32Le(head, 0x3C);
        hdr.shortlist_off = readU32Le(head, 0x40);
        hdr.shortlist_bytes = readU32Le(head, 0x44);
        hdr.tensor_count = readU32Le(head, 0x48);
        hdr.weights_off = readU32Le(head, 0x4C);
        hdr.weights_bytes = readU32Le(head, 0x50);

        const dec_stride: u32 = if ((model_flags & tmnt_flag_decoder_ssru) != 0) 21 else 26;
        const expected_tensors: u32 = 8 + 16 * @as(u32, num_enc) + dec_stride * @as(u32, num_dec);
        if (hdr.tensor_count != expected_tensors) return error.OutOfRange;
        const dir_end = std.math.add(u32, @as(u32, tmnt_header_bytes), hdr.tensor_count * 24) catch return error.OutOfRange;
        const expected_woff = alignUp(dir_end, 4) orelse return error.OutOfRange;
        if (hdr.weights_off != expected_woff) return error.OutOfRange;
        if (!spanOk(hdr.weights_off, hdr.weights_bytes, total_bytes)) return error.OutOfRange;
        if (hdr.vocab_bytes > 0) {
            if (!spanOk(hdr.vocab_off, hdr.vocab_bytes, total_bytes)) return error.OutOfRange;
        } else if (hdr.vocab_off != 0) {
            return error.OutOfRange;
        }
        if (hdr.shortlist_bytes > 0) {
            if (!spanOk(hdr.shortlist_off, hdr.shortlist_bytes, total_bytes)) return error.OutOfRange;
        } else if (hdr.shortlist_off != 0) {
            return error.OutOfRange;
        }
        hdr.full_header_checked = true;
    }

    return hdr;
}

/// Validates a `TRN1` (`.trn1`) sidecar header from either a 64..95 byte SD
/// prefix or the complete 96-byte fixed header.
pub fn validateTrn1Header(head: []const u8, file_size: ?u64) ContainerError!Trn1Header {
    if (head.len < trn1_prefix_bytes) return error.TruncatedHeader;
    if (readU32Le(head, 0x00) != trn1_magic) return error.InvalidMagic;

    const version = readU16Le(head, 0x04);
    if (version != trn1_version) return error.UnsupportedVersion;
    const flags = readU16Le(head, 0x06);
    if ((flags & ~trn1_known_flags) != 0) return error.InvalidFlags;

    const total_bytes = readU32Le(head, 0x08);
    if (total_bytes < trn1_header_bytes) return error.OutOfRange;
    if (file_size) |sz| {
        if (sz != total_bytes) return error.SizeMismatch;
    }

    const det_ver = readU32Le(head, 0x30);
    const ocr_ver = readU32Le(head, 0x34);
    const nmt_ver = readU32Le(head, 0x38);
    if (det_ver == 0 or ocr_ver == 0 or nmt_ver == 0) return error.OutOfRange;

    var hdr = Trn1Header{
        .format_version = version,
        .flags = flags,
        .total_bytes = total_bytes,
        .file_crc32 = readU32Le(head, 0x0C),
        .detector_model_version = det_ver,
        .ocr_model_version = ocr_ver,
        .nmt_model_version = nmt_ver,
        .glossary_revision = readU32Le(head, 0x3C),
    };
    @memcpy(&hdr.chapter_hash, head[0x10..0x30]);

    if (head.len >= trn1_header_bytes) {
        const src_lang = head[0x40];
        if (src_lang > 3) return error.OutOfRange;
        if (head[0x41] != 0 or head[0x42] != 0 or head[0x43] != 0) return error.InvalidFlags;
        const page_count = readU16Le(head, 0x44);
        const bubble_count = readU32Le(head, 0x48);
        const line_break_count = readU32Le(head, 0x4C);
        const text_pool_bytes = readU32Le(head, 0x50);

        const pages_sz: u64 = @as(u64, page_count) * trn1_page_bytes;
        const bubbles_sz: u64 = @as(u64, bubble_count) * trn1_bubble_bytes;
        const breaks_sz: u64 = @as(u64, line_break_count) * 2;
        const expected_total: u64 = @as(u64, trn1_header_bytes) + pages_sz + bubbles_sz + breaks_sz + text_pool_bytes;
        if (expected_total != total_bytes) return error.OutOfRange;

        hdr.source_lang = src_lang;
        hdr.page_count = page_count;
        hdr.bubble_count = bubble_count;
        hdr.line_break_count = line_break_count;
        hdr.text_pool_bytes = text_pool_bytes;
        hdr.full_header_checked = true;
    }

    return hdr;
}

/// Validates a full `TRN1` sidecar image including IEEE CRC-32 with `[0x0C..0x10)` zeroed.
pub fn validateTrn1Sidecar(blob: []const u8) ContainerError!Trn1Header {
    if (blob.len < trn1_header_bytes) return error.TruncatedHeader;
    const hdr = try validateTrn1Header(blob, blob.len);
    var hasher = std.hash.Crc32.init();
    hasher.update(blob[0..0x0C]);
    hasher.update(&[_]u8{ 0, 0, 0, 0 });
    hasher.update(blob[0x10..hdr.total_bytes]);
    if (hasher.final() != hdr.file_crc32) return error.ChecksumMismatch;
    return hdr;
}

pub fn isValidNpu1Header(head: []const u8) bool {
    return if (validateNpu1Header(head, null)) |_| true else |_| false;
}

pub fn isValidTmntHeader(head: []const u8) bool {
    return if (validateTmntHeader(head, null)) |_| true else |_| false;
}

pub fn isValidTrn1Header(head: []const u8) bool {
    return if (validateTrn1Header(head, null)) |_| true else |_| false;
}

/// Returns true iff `head` carries a valid `NPU1` (`.npub`) or `TMNT` (`.tmnt`)
/// model header. Strictly rejects raw uncontainerized `"TFL3"` / `"VELA"` bytes.
pub fn isValidModelHeader(head: []const u8) bool {
    return switch (detectContainerFormat(head)) {
        .npu1 => isValidNpu1Header(head),
        .tmnt => isValidTmntHeader(head),
        else => false,
    };
}

/// Canonical container-header validator alias (reconciles legacy `isValidVelaHeader` naming).
pub fn isValidContainerHeader(head: []const u8) bool {
    return switch (detectContainerFormat(head)) {
        .npu1 => isValidNpu1Header(head),
        .tmnt => isValidTmntHeader(head),
        .trn1 => isValidTrn1Header(head),
        .unknown => false,
    };
}

/// Validates a header prefix and returns both the detected format and exact diagnostic reason.
pub fn probeHeaderDiagnostic(head: []const u8, file_size: ?u64) struct {
    format: ModelContainerFormat,
    reason: DiagnosticReason,
} {
    const fmt = detectContainerFormat(head);
    switch (fmt) {
        .npu1 => {
            _ = validateNpu1Header(head, file_size) catch |err| {
                return .{ .format = .npu1, .reason = diagnosticFromError(err) };
            };
            return .{ .format = .npu1, .reason = .ok };
        },
        .tmnt => {
            _ = validateTmntHeader(head, file_size) catch |err| {
                return .{ .format = .tmnt, .reason = diagnosticFromError(err) };
            };
            return .{ .format = .tmnt, .reason = .ok };
        },
        .trn1 => {
            _ = validateTrn1Header(head, file_size) catch |err| {
                return .{ .format = .trn1, .reason = diagnosticFromError(err) };
            };
            return .{ .format = .trn1, .reason = .ok };
        },
        .unknown => {
            if (detectLegacyRawDiagnostic(head)) |legacy| {
                return .{ .format = .unknown, .reason = legacy };
            }
            if (head.len < 4) return .{ .format = .unknown, .reason = .truncated_header };
            return .{ .format = .unknown, .reason = .invalid_magic };
        },
    }
}

test "npu_model_probe validates NPU1 header, regions, FNV-1a checksum and rejects TFL3/VELA" {
    var blob: [112]u8 = @splat(0);
    std.mem.writeInt(u32, blob[0..4], npu1_magic, .little);
    std.mem.writeInt(u32, blob[4..8], npu1_version, .little);
    std.mem.writeInt(u32, blob[8..12], blob.len, .little);
    std.mem.writeInt(u32, blob[12..16], 2, .little);
    std.mem.writeInt(u32, blob[16..20], 64, .little);
    std.mem.writeInt(u32, blob[20..24], 16, .little);
    std.mem.writeInt(u32, blob[24..28], 1, .little);

    std.mem.writeInt(u32, blob[32..36], @backingInt(Npu1RegionRole.weights), .little);
    std.mem.writeInt(u32, blob[36..40], npu1_rflag_baked, .little);
    std.mem.writeInt(u32, blob[40..44], 32, .little);
    std.mem.writeInt(u32, blob[44..48], 80, .little);

    std.mem.writeInt(u32, blob[48..52], @backingInt(Npu1RegionRole.scratch), .little);
    std.mem.writeInt(u32, blob[52..56], 0, .little);
    std.mem.writeInt(u32, blob[56..60], 100, .little);
    std.mem.writeInt(u32, blob[60..64], 0, .little);

    @memset(blob[64..80], 0xAA);
    @memset(blob[80..112], 0x55);
    std.mem.writeInt(u32, blob[28..32], computeFnv1a(blob[32..]), .little);

    const info = try validateNpu1Blob(&blob);
    try std.testing.expectEqual(@as(u32, 2), info.header.region_count);
    try std.testing.expectEqual(@as(u8, 1), info.baked_count);
    try std.testing.expectEqual(@as(u32, 100), info.arena_bytes);
    try std.testing.expect(isValidNpu1Header(blob[0..64]));
    try std.testing.expect(isValidModelHeader(blob[0..64]));
    try std.testing.expect(isValidContainerHeader(blob[0..64]));

    blob[90] ^= 0x01;
    try std.testing.expectError(error.ChecksumMismatch, validateNpu1Blob(&blob));

    const tfl3 = "\x20\x00\x00\x00TFL3extra0000000000000000000000000";
    const vela = "VELA\x01\x00\x00\x000000000000000000000000000000";
    try std.testing.expect(!isValidModelHeader(tfl3));
    try std.testing.expect(!isValidModelHeader(vela));
    try std.testing.expectEqual(DiagnosticReason.legacy_raw_tfl3, probeHeaderDiagnostic(tfl3, tfl3.len).reason);
    try std.testing.expectEqual(DiagnosticReason.legacy_raw_vela, probeHeaderDiagnostic(vela, vela.len).reason);
}

test "npu_model_probe validates TMNT and TRN1 headers and CRC-32 sidecar" {
    var tmnt: [tmnt_header_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, tmnt[0x00..0x04], tmnt_magic, .little);
    std.mem.writeInt(u16, tmnt[0x04..0x06], tmnt_version, .little);
    std.mem.writeInt(u16, tmnt[0x06..0x08], tmnt_flag_decoder_ssru, .little);
    std.mem.writeInt(u32, tmnt[0x08..0x0C], 2048, .little);
    tmnt[0x14] = 2;
    tmnt[0x15] = 4;
    tmnt[0x16] = 1;
    tmnt[0x17] = 1;
    std.mem.writeInt(u16, tmnt[0x18..0x1A], 256, .little);
    std.mem.writeInt(u16, tmnt[0x1A..0x1C], 1024, .little);
    std.mem.writeInt(u16, tmnt[0x1C..0x1E], 256, .little);
    std.mem.writeInt(u32, tmnt[0x20..0x24], 32000, .little);
    std.mem.writeInt(u32, tmnt[0x24..0x28], 0, .little);
    std.mem.writeInt(u32, tmnt[0x28..0x2C], 1, .little);
    std.mem.writeInt(u32, tmnt[0x2C..0x30], 2, .little);
    std.mem.writeInt(u32, tmnt[0x30..0x34], 3, .little);
    std.mem.writeInt(u32, tmnt[0x34..0x38], @bitCast(@as(f32, 1e-6)), .little);
    std.mem.writeInt(u32, tmnt[0x48..0x4C], 45, .little);
    std.mem.writeInt(u32, tmnt[0x4C..0x50], 1164, .little);
    std.mem.writeInt(u32, tmnt[0x50..0x54], 884, .little);

    const t_pre = try validateTmntHeader(tmnt[0..64], 2048);
    try std.testing.expect(!t_pre.full_header_checked);
    const t_full = try validateTmntHeader(&tmnt, 2048);
    try std.testing.expect(t_full.full_header_checked);
    try std.testing.expect(isValidTmntHeader(tmnt[0..64]));
    try std.testing.expect(isValidModelHeader(tmnt[0..64]));

    std.mem.writeInt(u16, tmnt[0x18..0x1A], 255, .little);
    try std.testing.expectError(error.OutOfRange, validateTmntHeader(&tmnt, 2048));

    var trn: [trn1_header_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, trn[0x00..0x04], trn1_magic, .little);
    std.mem.writeInt(u16, trn[0x04..0x06], trn1_version, .little);
    std.mem.writeInt(u32, trn[0x08..0x0C], trn1_header_bytes, .little);
    std.mem.writeInt(u32, trn[0x30..0x34], 1, .little);
    std.mem.writeInt(u32, trn[0x34..0x38], 1, .little);
    std.mem.writeInt(u32, trn[0x38..0x3C], 1, .little);
    trn[0x40] = 2;
    var crc = std.hash.Crc32.init();
    crc.update(trn[0..0x0C]);
    crc.update(&[_]u8{ 0, 0, 0, 0 });
    crc.update(trn[0x10..]);
    std.mem.writeInt(u32, trn[0x0C..0x10], crc.final(), .little);

    const sh = try validateTrn1Sidecar(&trn);
    try std.testing.expectEqual(@as(u8, 2), sh.source_lang);
    try std.testing.expect(isValidTrn1Header(trn[0..64]));
    try std.testing.expect(isValidContainerHeader(trn[0..64]));

    trn[0x40] = 1;
    try std.testing.expectError(error.ChecksumMismatch, validateTrn1Sidecar(&trn));
}

test "npu_model_probe accepts TMNT up to 32 enc/dec layers and max_seq_len 2048 (M5)" {
    var tmnt: [tmnt_header_bytes]u8 = @splat(0);
    std.mem.writeInt(u32, tmnt[0x00..0x04], tmnt_magic, .little);
    std.mem.writeInt(u16, tmnt[0x04..0x06], tmnt_version, .little);
    std.mem.writeInt(u16, tmnt[0x06..0x08], tmnt_flag_decoder_ssru, .little);
    std.mem.writeInt(u32, tmnt[0x08..0x0C], 30_000, .little);
    tmnt[0x14] = 2;
    tmnt[0x15] = 8;
    tmnt[0x16] = 32;
    tmnt[0x17] = 32;
    std.mem.writeInt(u16, tmnt[0x18..0x1A], 512, .little);
    std.mem.writeInt(u16, tmnt[0x1A..0x1C], 2048, .little);
    std.mem.writeInt(u16, tmnt[0x1C..0x1E], 2048, .little);
    std.mem.writeInt(u32, tmnt[0x20..0x24], 32000, .little);
    std.mem.writeInt(u32, tmnt[0x24..0x28], 0, .little);
    std.mem.writeInt(u32, tmnt[0x28..0x2C], 1, .little);
    std.mem.writeInt(u32, tmnt[0x2C..0x30], 2, .little);
    std.mem.writeInt(u32, tmnt[0x30..0x34], 3, .little);
    std.mem.writeInt(u32, tmnt[0x34..0x38], @bitCast(@as(f32, 1e-6)), .little);
    std.mem.writeInt(u32, tmnt[0x48..0x4C], 1192, .little);
    std.mem.writeInt(u32, tmnt[0x4C..0x50], 28692, .little);
    std.mem.writeInt(u32, tmnt[0x50..0x54], 1308, .little);

    const hdr = try validateTmntHeader(&tmnt, 30_000);
    try std.testing.expectEqual(@as(u8, 32), hdr.num_enc_layers);
    try std.testing.expectEqual(@as(u8, 32), hdr.num_dec_layers);
    try std.testing.expectEqual(@as(u16, 2048), hdr.max_seq_len);

    var bad_layers = tmnt;
    bad_layers[0x16] = 33;
    try std.testing.expectError(error.OutOfRange, validateTmntHeader(&bad_layers, 30_000));
    var bad_seq = tmnt;
    std.mem.writeInt(u16, bad_seq[0x1C..0x1E], 2049, .little);
    try std.testing.expectError(error.OutOfRange, validateTmntHeader(&bad_seq, 30_000));
}
