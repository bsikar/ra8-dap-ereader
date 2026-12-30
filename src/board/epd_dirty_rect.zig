//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap EPD gray4 dirty-row / dirty-rect scanner and `FB_PREV`/`FB_BACK`
//! incremental row synchronizer for `epd_port9_driver.zig`.

const std = @import("std");

pub const panel_width: u16 = 1072;
pub const panel_height: u16 = 1448;
pub const gray4_bytes_per_line: usize = panel_width / 2;

pub const GeometryError = error{InvalidGeometry};

/// Tight vertical row span of modified rows between two gray4 framebuffers.
pub const DirtyRowBounds = struct {
    first_row: usize = 0,
    row_count: usize = 0,
    changed_rows: usize = 0,
};

/// Pixel-coordinate bounding rectangle of changed pixels between two gray4 framebuffers.
pub const DirtyRect = struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

/// Scan `[start_row .. start_row + row_count)` comparing `fb` against `prev_fb`
/// (`SDRAM_EPD_FB_PREV` / `SDRAM_EPD_FB_BACK`) and return the tightest vertical span
/// of changed rows (`row_count == 0` when all rows are byte-identical).
pub fn computeDirtyRowBounds(
    fb: []const u8,
    prev_fb: []const u8,
    start_row: usize,
    row_count: usize,
) GeometryError!DirtyRowBounds {
    if (row_count == 0 or start_row >= panel_height or row_count > panel_height - start_row) {
        return error.InvalidGeometry;
    }
    const end_row = start_row + row_count;
    const req_bytes = end_row * gray4_bytes_per_line;
    if (fb.len < req_bytes or prev_fb.len < req_bytes) return error.InvalidGeometry;

    var first: ?usize = null;
    var last: usize = 0;
    var changed: usize = 0;
    var row: usize = start_row;
    while (row < end_row) : (row += 1) {
        const off = row * gray4_bytes_per_line;
        if (!std.mem.eql(u8, fb[off .. off + gray4_bytes_per_line], prev_fb[off .. off + gray4_bytes_per_line])) {
            if (first == null) first = row;
            last = row;
            changed += 1;
        }
    }
    const f = first orelse return .{};
    return .{
        .first_row = f,
        .row_count = (last - f) + 1,
        .changed_rows = changed,
    };
}

/// Compute the pixel bounding rectangle `(x, y, w, h)` of differences between `fb` and
/// `prev_fb` within `[start_row .. start_row + row_count)`. Returns `null` if identical.
pub fn computeDirtyRect(
    fb: []const u8,
    prev_fb: []const u8,
    start_row: usize,
    row_count: usize,
) GeometryError!?DirtyRect {
    const bounds = try computeDirtyRowBounds(fb, prev_fb, start_row, row_count);
    if (bounds.row_count == 0) return null;

    var min_byte: usize = gray4_bytes_per_line;
    var max_byte: usize = 0;
    const end_row = bounds.first_row + bounds.row_count;
    var row: usize = bounds.first_row;
    while (row < end_row) : (row += 1) {
        const off = row * gray4_bytes_per_line;
        const a = fb[off .. off + gray4_bytes_per_line];
        const b = prev_fb[off .. off + gray4_bytes_per_line];
        for (a, b, 0..) |va, vb, col| {
            if (va != vb) {
                if (col < min_byte) min_byte = col;
                if (col > max_byte) max_byte = col;
            }
        }
    }
    if (min_byte >= gray4_bytes_per_line) return null;
    const x0: u16 = @intCast(min_byte * 2);
    const x1_excl: u16 = @intCast((max_byte + 1) * 2);
    return .{
        .x = x0,
        .y = @intCast(bounds.first_row),
        .w = x1_excl - x0,
        .h = @intCast(bounds.row_count),
    };
}

/// Copy only `[start_row .. start_row + row_count)` from `fb` into `prev_fb`
/// (`SDRAM_EPD_FB_PREV` / `SDRAM_EPD_FB_BACK`), returning bytes copied.
pub fn syncPrevFramebufferRows(
    prev_fb: []u8,
    fb: []const u8,
    start_row: usize,
    row_count: usize,
) GeometryError!usize {
    if (row_count == 0 or start_row >= panel_height or row_count > panel_height - start_row) {
        return error.InvalidGeometry;
    }
    const off = start_row * gray4_bytes_per_line;
    const len = row_count * gray4_bytes_per_line;
    if (fb.len < off + len or prev_fb.len < off + len) return error.InvalidGeometry;
    @memcpy(prev_fb[off .. off + len], fb[off .. off + len]);
    return len;
}
