//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! E-Ink `.wbf` waveform header / temperature-zone lookup, gray4 gamma LUTs,
//! and 0/90/180/270 packed gray4 framebuffer rotation (`RA8FW-2380`, `RA8FW-2559`).

const std = @import("std");

/// Packed gray4 gamma LUTs for `gamma_idx` (0=High Contrast, 1=Standard, 2=Soft).
pub const gamma_luts = [3][16]u4{
    .{ 0, 0, 1, 2, 3, 4, 5, 7, 8, 10, 11, 13, 14, 15, 15, 15 },
    .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
    .{ 1, 2, 3, 4, 5, 6, 7, 8, 8, 9, 10, 11, 12, 13, 14, 14 },
};

/// Minimal `.wbf` E-Ink waveform file header & temperature-zone lookup (`RA8FW-2559`).
pub const WaveformTable = struct {
    pub const temp_bounds_dc = [_]i16{ 0, 50, 100, 150, 200, 250, 300, 350, 400, 450 };

    valid: bool = false,
    checksum: u32 = 0,
    file_size: u32 = 0,
    mode_count: u8 = 0,
    temp_range_count: u8 = 0,

    pub fn parseHeader(bytes: []const u8) WaveformTable {
        if (bytes.len < 64) return .{};
        const csum = std.mem.readInt(u32, bytes[0..4], .little);
        const fsz = std.mem.readInt(u32, bytes[4..8], .little);
        if (fsz == 0 or fsz > bytes.len) return .{};
        return .{
            .valid = true,
            .checksum = csum,
            .file_size = fsz,
            .mode_count = bytes[0x24],
            .temp_range_count = bytes[0x25],
        };
    }

    pub fn selectTempZone(temp_dc: i16) u8 {
        for (temp_bounds_dc, 0..) |bound, idx| {
            if (temp_dc < bound) return @intCast(idx);
        }
        return @intCast(temp_bounds_dc.len);
    }
};

/// Rotate a packed 4-bpp gray4 framebuffer into `dst` for `0/90/180/270` scanout (`RA8FW-2380`).
pub fn blitRotatedGray4(
    dst: []u8,
    dst_w: u16,
    dst_h: u16,
    src: []const u8,
    src_w: u16,
    src_h: u16,
    rot_deg: u16,
) bool {
    const dst_stride = @as(usize, dst_w) / 2;
    const src_stride = @as(usize, src_w) / 2;
    if ((dst_w & 1) != 0 or (src_w & 1) != 0) return false;
    if (dst.len < dst_stride * dst_h or src.len < src_stride * src_h) return false;
    if (rot_deg == 0) {
        if (dst_w != src_w or dst_h != src_h) return false;
        @memcpy(dst[0 .. dst_stride * dst_h], src[0 .. src_stride * src_h]);
        return true;
    }
    if (rot_deg == 180) {
        if (dst_w != src_w or dst_h != src_h) return false;
        var y: usize = 0;
        while (y < src_h) : (y += 1) {
            const sy = (@as(usize, src_h) - 1) - y;
            var x: usize = 0;
            while (x < src_stride) : (x += 1) {
                const sb = src[sy * src_stride + (src_stride - 1 - x)];
                dst[y * dst_stride + x] = ((sb & 0x0F) << 4) | (sb >> 4);
            }
        }
        return true;
    }
    if (rot_deg != 90 and rot_deg != 270) return false;
    if (dst_w != src_h or dst_h != src_w) return false;
    @memset(dst[0 .. dst_stride * dst_h], 0);
    var sy: usize = 0;
    while (sy < src_h) : (sy += 1) {
        var sx: usize = 0;
        while (sx < src_w) : (sx += 1) {
            const sbyte = src[sy * src_stride + (sx >> 1)];
            const pix: u8 = if ((sx & 1) == 0) (sbyte >> 4) else (sbyte & 0x0F);
            const dx: usize = if (rot_deg == 90) (@as(usize, dst_w) - 1) - sy else sy;
            const dy: usize = if (rot_deg == 90) sx else (@as(usize, dst_h) - 1) - sx;
            const didx = dy * dst_stride + (dx >> 1);
            if ((dx & 1) == 0) {
                dst[didx] = (dst[didx] & 0x0F) | (pix << 4);
            } else {
                dst[didx] = (dst[didx] & 0xF0) | pix;
            }
        }
    }
    return true;
}

test "RA8FW-2380 + RA8FW-2559: blitRotatedGray4 handles 0/90/180/270 and WaveformTable selects temp zones" {
    const src = [_]u8{ 0x12, 0x34, 0x56, 0x78 };
    var dst180: [4]u8 = @splat(0);
    try std.testing.expect(blitRotatedGray4(&dst180, 4, 2, &src, 4, 2, 180));
    try std.testing.expectEqual(@as(u8, 0x87), dst180[0]);
    try std.testing.expectEqual(@as(u8, 0x65), dst180[1]);
    try std.testing.expectEqual(@as(u8, 0x43), dst180[2]);
    try std.testing.expectEqual(@as(u8, 0x21), dst180[3]);

    var dst90: [4]u8 = @splat(0);
    try std.testing.expect(blitRotatedGray4(&dst90, 2, 4, &src, 4, 2, 90));
    try std.testing.expectEqual(@as(u8, 0x51), dst90[0]);
    try std.testing.expectEqual(@as(u8, 0x62), dst90[1]);

    try std.testing.expectEqual(@as(u8, 0), WaveformTable.selectTempZone(-50));
    try std.testing.expectEqual(@as(u8, 5), WaveformTable.selectTempZone(225));
    var wbf: [64]u8 = @splat(0);
    std.mem.writeInt(u32, wbf[0..4], 0xAABB_CCDD, .little);
    std.mem.writeInt(u32, wbf[4..8], 64, .little);
    wbf[0x24] = 5;
    wbf[0x25] = 10;
    const wt = WaveformTable.parseHeader(&wbf);
    try std.testing.expect(wt.valid);
    try std.testing.expectEqual(@as(u8, 5), wt.mode_count);
    try std.testing.expectEqual(@as(u8, 10), wt.temp_range_count);
}
