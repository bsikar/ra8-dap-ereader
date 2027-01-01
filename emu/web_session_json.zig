//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Structured JSON status/telemetry serialization, ELF validation, and session
//! metadata snapshot helpers for `emu/web_session.zig`.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const web_png = @import("web_png.zig");
const web_sd = @import("web_sd.zig");

const cp = ra8.board.custom_part;
const elf_mod = ra8.board.image.elf;

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const max_elf_name_len: usize = 128;
pub const panel_width: u16 = board.epd_ed060khe.width;
pub const panel_height: u16 = board.epd_ed060khe.height;

pub const ElfSlot = enum {
    cpu0,
    cpu1,
};

pub const TouchAction = enum {
    down,
    move,
    up,
    cancel,

    pub fn toCustomPart(self: TouchAction) cp.TouchAction {
        return switch (self) {
            .down => .down,
            .move => .move,
            .up => .up,
            .cancel => .cancel,
        };
    }
};

pub const Options = struct {
    io: std.Io,
    cpu0_elf: ?[]const u8 = null,
    cpu0_name: []const u8 = "cpu0.elf",
    cpu1_elf: ?[]const u8 = null,
    cpu1_name: []const u8 = "cpu1.elf",
    cpu0_elf_path: ?[]const u8 = null,
    cpu1_elf_path: ?[]const u8 = null,
    sd_image_path: ?[]const u8 = null,
    sd_writable: bool = false,
    sd_new_spec: ?[]const u8 = null,
    cam_image_path: ?[]const u8 = null,
    paused: bool = false,
    cpu0_insns_per_ms: u64 = 250_000,
    cpu1_insns_per_ms: u64 = 20_000,
    tick_ms: u32 = 10,
    png_compression: web_png.Compression = .fast,
};

pub const FrameResult = struct {
    png: ?[]u8,
    refresh_count: u64,
    width: u16,
    height: u16,
    frontlight_cool: u16,
    frontlight_warm: u16,
};

pub const EventState = struct {
    refresh_count: u64,
    audio_seq: u64,
    paused: bool,
    frontlight_cool: u16,
    frontlight_warm: u16,
    fault_count: u32,
    has_critical_fault: bool,
    sim_time_ns: u64,
    boot_generation: u64,
};

pub const SessionError = error{
    NoSession,
    NoBoardState,
    ElfTooLarge,
    InvalidElfMagic,
    InvalidElfImage,
    InvalidTouchCoords,
    TouchInjectFailed,
    SdFileTooLarge,
    NoSpaceLeft,
    InvalidSdPath,
    InvalidFat32Image,
    SdIoError,
};

pub fn validateElfBytes(bytes: []const u8) error{ ElfTooLarge, InvalidElfMagic, InvalidElfImage }!void {
    if (bytes.len > max_elf_bytes) return error.ElfTooLarge;
    if (bytes.len < 52 or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.InvalidElfMagic;
    _ = elf_mod.Image.init(bytes) catch return error.InvalidElfImage;
}

pub fn readBoundedFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > max_bytes) return error.ElfTooLarge;
    const len: usize = @intCast(stat.size);
    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    var rbuf: [4096]u8 = undefined;
    var reader = file.reader(io, &rbuf);
    try reader.interface.readSliceAll(buf);
    return buf;
}

pub const StatusSnapshot = struct {
    part_name: []const u8,
    paused: bool,
    boot_generation: u64,
    sim_time_ns: u64,
    refresh_count: u64,
    frontlight_cool: u16,
    frontlight_warm: u16,
    frontlight_enabled: bool,
    audio_seq: u64,
    audio_snap: cp.AudioSnapshot,
    cpu0_loaded: bool,
    cpu0_name: []const u8,
    cpu0_size: usize,
    cpu0_is_fallback: bool,
    cpu1_loaded: bool,
    cpu1_name: []const u8,
    cpu1_size: usize,
    sd_present: bool,
    sd_mounted: bool,
    sd_capacity_bytes: u64,
    sd_summary: web_sd.SdSummary,
    max_sd_upload_bytes: u64,
    sd_disk_backed: bool,
    telemetry: *const cp.TelemetrySink,
    faults: *const cp.FaultSink,
};

pub fn writeStatusJson(snap: StatusSnapshot, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"board\":");
    try web_sd.writeJsonEscaped(writer, snap.part_name);
    try writer.print(",\"paused\":{},\"boot_generation\":{d},\"sim_time_ns\":{d},\"refresh_count\":{d}", .{
        snap.paused, snap.boot_generation, snap.sim_time_ns, snap.refresh_count,
    });
    try writer.print(",\"panel\":{{\"width\":{d},\"height\":{d}}}", .{ panel_width, panel_height });
    try writer.print(",\"frontlight\":{{\"cool_permille\":{d},\"warm_permille\":{d},\"enabled\":{}}}", .{
        snap.frontlight_cool, snap.frontlight_warm, snap.frontlight_enabled,
    });
    try writer.print(",\"audio_seq\":{d},\"audio\":{{\"seq\":{d},\"sample_rate_hz\":{d},\"muted\":{},\"volume_half_db\":{d},\"route\":", .{
        snap.audio_seq, snap.audio_seq, snap.audio_snap.sample_rate_hz, snap.audio_snap.muted, snap.audio_snap.volume_half_db,
    });
    try web_sd.writeJsonEscaped(writer, snap.audio_snap.route);
    try writer.writeAll(",\"amp_mode\":");
    try web_sd.writeJsonEscaped(writer, snap.audio_snap.amp_mode);
    try writer.writeAll("},\"elfs\":{\"cpu0\":{\"loaded\":");
    try writer.print("{},\"name\":", .{snap.cpu0_loaded});
    try web_sd.writeJsonEscaped(writer, snap.cpu0_name);
    try writer.print(",\"size\":{d},\"fallback\":{}}},\"cpu1\":{{\"loaded\":{},\"name\":", .{
        snap.cpu0_size, snap.cpu0_is_fallback, snap.cpu1_loaded,
    });
    try web_sd.writeJsonEscaped(writer, snap.cpu1_name);
    try writer.print(",\"size\":{d}}}}}", .{snap.cpu1_size});
    try writer.print(
        ",\"sd\":{{\"present\":{},\"mounted\":{},\"capacity_bytes\":{d},\"file_count\":{d},\"total_bytes\":{d},\"max_upload_bytes\":{d},\"disk_backed\":{}}}",
        .{
            snap.sd_present,
            snap.sd_mounted,
            snap.sd_capacity_bytes,
            snap.sd_summary.file_count,
            snap.sd_summary.total_bytes,
            snap.max_sd_upload_bytes,
            snap.sd_disk_backed,
        },
    );
    try web_sd.writeTelemetryAndFaultsJson(snap.telemetry, snap.faults, writer);
}

pub fn buildEventState(
    brd: ?*ra8.board.board.Board,
    audio_seq: u64,
    paused: bool,
    boot_generation: u64,
) EventState {
    var out: EventState = .{
        .refresh_count = 0,
        .audio_seq = audio_seq,
        .paused = paused,
        .frontlight_cool = 0,
        .frontlight_warm = 0,
        .fault_count = 0,
        .has_critical_fault = false,
        .sim_time_ns = 0,
        .boot_generation = boot_generation,
    };
    const b = brd orelse return out;
    if (board.EreaderState.fromBoard(b)) |st| {
        out.refresh_count = st.epd.refresh_count;
        out.frontlight_cool = st.epd.frontlight.cool_permille;
        out.frontlight_warm = st.epd.frontlight.warm_permille;
        out.sim_time_ns = st.now_ns;
    }
    const frep = ra8.session.custom_part.faultReport(b);
    out.fault_count = @intCast(frep.faults.count);
    out.has_critical_fault = frep.hasCritical();
    return out;
}
