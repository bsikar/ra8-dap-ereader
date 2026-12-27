//! EMULATOR-BRIDGE SCOPE (`SPI1` vs Rev 1.1 Port-9 Direct Drive):
//! This module implements a synthetic emulator-only `SPI1` (`0x4035_C100`)
//! guest-to-EPD RLE frame bridge. On Rev 1.1 silicon (`display_epd.kicad_sch`),
//! the `ED060KHE` panel has NO `SPI1` wiring and NO external TCON; it is driven
//! via a 17-signal 8-bit parallel direct-drive bus on `PORT9.PCNTR3`
//! (`EPD_D0..D7` + `EPD_SPH`, atomically strobed via `DMAC0 Ch 0` + `GPT13A`
//! `EPD_CKH`, through `U325`/`U326` `SN74AXC8T245` + `U327` `SN74AXC1T45`).
//! Retained strictly as a fast emulator framebuffer transport until native
//! Port-9 waveform decoding is modeled; do NOT rely on `SPI1` on real silicon.
//!
//! Decodes RLE-compressed 4-bit gray4 frame streams written by CPU0 firmware
//! directly into `EpdPanel.staging` and commits full or partial-rect refreshes
//! gated by `TPS651851`.
//!
//! Wire protocol:
//! - `0xF1`: Begin frame (resets staging cursor & clears pending partial rect)
//! - `0xF2, count_minus_1, byte`: RLE fill (`count_minus_1 + 1` copies of `byte`)
//! - `0xF3, count_minus_1, b0..bn`: Literal byte run (`count_minus_1 + 1` bytes)
//! - `0xF4, mode`: Commit refresh (`1=a2, 2=du, 3=gc4, 4=gc16, 5=glr16, 6=glr16_alt`)
//! - `0xF5, x_hi, x_lo, y_hi, y_lo, w_hi, w_lo, h_hi, h_lo`: Partial dirty rect
//!   (big-endian u16 bounds; multiple `0xF5` commands before `0xF4` union cleanly)
const std = @import("std");
const epd_panel = @import("epd_ed060khe.zig");

pub const EpdSpiBridge = struct {
    pub const cmd_begin_frame: u8 = 0xF1;
    pub const cmd_rle_run: u8 = 0xF2;
    pub const cmd_lit_run: u8 = 0xF3;
    pub const cmd_commit: u8 = 0xF4;
    pub const cmd_partial_rect: u8 = 0xF5;
    pub const cmd_set_dirty_rect: u8 = 0xF5;

    const ParseState = enum(u8) {
        idle,
        rle_count,
        rle_value,
        lit_count,
        lit_bytes,
        commit_mode,
        rect_bytes,
    };

    state: ParseState = .idle,
    cursor: usize = 0,
    pending_count: usize = 0,
    rect_buf: [8]u8 = @splat(0),
    rect_idx: u8 = 0,
    has_partial_rect: bool = false,
    pending_rect: epd_panel.Rect = .{},
    frames_received: u32 = 0,
    partial_frames_received: u32 = 0,

    fn decodeMode(raw: u8) epd_panel.RefreshMode {
        return switch (raw) {
            1 => .a2,
            2 => .du,
            3 => .gc4,
            4 => .gc16,
            5 => .glr16,
            6 => .glr16_alt,
            else => .gc16,
        };
    }

    pub fn reset(self: *EpdSpiBridge) void {
        self.state = .idle;
        self.cursor = 0;
        self.pending_count = 0;
        self.rect_idx = 0;
        self.has_partial_rect = false;
        self.pending_rect = .{};
    }

    pub fn onByte(self: *EpdSpiBridge, panel: *epd_panel.EpdPanel, hv_ok: bool, byte: u8) u8 {
        switch (self.state) {
            .idle => switch (byte) {
                cmd_begin_frame => {
                    self.cursor = 0;
                    self.has_partial_rect = false;
                    self.pending_rect = .{};
                    return 0xA1;
                },
                cmd_rle_run => {
                    self.state = .rle_count;
                    return 0xA2;
                },
                cmd_lit_run => {
                    self.state = .lit_count;
                    return 0xA3;
                },
                cmd_commit => {
                    self.state = .commit_mode;
                    return 0xA4;
                },
                cmd_partial_rect => {
                    self.rect_idx = 0;
                    self.state = .rect_bytes;
                    return 0xA5;
                },
                else => return 0x00,
            },
            .rle_count => {
                self.pending_count = @as(usize, byte) + 1;
                self.state = .rle_value;
                return 0x00;
            },
            .rle_value => {
                const avail = panel.staging.len -| self.cursor;
                const n = @min(self.pending_count, avail);
                if (n > 0) {
                    @memset(panel.staging[self.cursor .. self.cursor + n], byte);
                    self.cursor += n;
                }
                self.pending_count = 0;
                self.state = .idle;
                return 0x00;
            },
            .lit_count => {
                self.pending_count = @as(usize, byte) + 1;
                self.state = .lit_bytes;
                return 0x00;
            },
            .lit_bytes => {
                if (self.cursor < panel.staging.len) {
                    panel.staging[self.cursor] = byte;
                    self.cursor += 1;
                }
                self.pending_count -= 1;
                if (self.pending_count == 0) {
                    self.state = .idle;
                }
                return 0x00;
            },
            .rect_bytes => {
                self.rect_buf[self.rect_idx] = byte;
                self.rect_idx += 1;
                if (self.rect_idx == 8) {
                    const raw_rect: epd_panel.Rect = .{
                        .x = std.mem.readInt(u16, self.rect_buf[0..2], .big),
                        .y = std.mem.readInt(u16, self.rect_buf[2..4], .big),
                        .w = std.mem.readInt(u16, self.rect_buf[4..6], .big),
                        .h = std.mem.readInt(u16, self.rect_buf[6..8], .big),
                    };
                    const clamped = raw_rect.clampToPanel();
                    if (!clamped.isEmpty()) {
                        self.pending_rect = if (self.has_partial_rect)
                            self.pending_rect.unionWith(clamped)
                        else
                            clamped;
                        self.has_partial_rect = true;
                    }
                    self.rect_idx = 0;
                    self.state = .idle;
                }
                return 0x00;
            },
            .commit_mode => {
                self.state = .idle;
                const is_partial = self.has_partial_rect and !self.pending_rect.isEmpty();
                panel.dirty = if (is_partial)
                    self.pending_rect
                else
                    .{ .x = 0, .y = 0, .w = epd_panel.width, .h = epd_panel.height };
                self.has_partial_rect = false;
                self.pending_rect = .{};
                if (panel.commitRefresh(decodeMode(byte), hv_ok)) {
                    self.frames_received +|= 1;
                    if (is_partial) self.partial_frames_received +|= 1;
                    return 0x01;
                }
                return 0xFF;
            },
        }
    }
};

fn sendSlice(bridge: *EpdSpiBridge, panel: *epd_panel.EpdPanel, hv_ok: bool, bytes: []const u8) u8 {
    var last: u8 = 0;
    for (bytes) |b| {
        last = bridge.onByte(panel, hv_ok, b);
    }
    return last;
}

test "EpdSpiBridge preserves 0xF1/0xF2/0xF3/0xF4 full-frame protocol and HV gating" {
    var panel = try epd_panel.EpdPanel.init(std.testing.allocator);
    defer panel.deinit(std.testing.allocator);
    var bridge = EpdSpiBridge{};

    try std.testing.expectEqual(@as(u8, 0xA1), bridge.onByte(&panel, true, EpdSpiBridge.cmd_begin_frame));
    // RLE run of 4 bytes of 0x33, followed by literal run of 2 bytes [0x55, 0x77]
    _ = sendSlice(&bridge, &panel, true, &.{ EpdSpiBridge.cmd_rle_run, 3, 0x33 });
    _ = sendSlice(&bridge, &panel, true, &.{ EpdSpiBridge.cmd_lit_run, 1, 0x55, 0x77 });

    // Commit with hv_ok = false returns 0xFF and leaves visible glass white
    try std.testing.expectEqual(@as(u8, 0xFF), sendSlice(&bridge, &panel, false, &.{ EpdSpiBridge.cmd_commit, 4 }));
    try std.testing.expectEqual(@as(u32, 0), bridge.frames_received);
    try std.testing.expectEqual(@as(u32, 1), panel.hv_not_ready_faults);
    try std.testing.expectEqual(@as(u4, 15), panel.getVisiblePixel(0, 0));

    // Commit with hv_ok = true commits full screen and reports full-panel last_dirty
    try std.testing.expectEqual(@as(u8, 0x01), sendSlice(&bridge, &panel, true, &.{ EpdSpiBridge.cmd_commit, 4 }));
    try std.testing.expectEqual(@as(u32, 1), bridge.frames_received);
    try std.testing.expectEqual(@as(u32, 0), bridge.partial_frames_received);
    try std.testing.expectEqual(@as(u32, 1), panel.full_refresh_count);
    try std.testing.expectEqual(epd_panel.width, panel.last_dirty.w);
    try std.testing.expectEqual(epd_panel.height, panel.last_dirty.h);
    try std.testing.expectEqual(@as(u4, 3), panel.getVisiblePixel(0, 0));
    try std.testing.expectEqual(@as(u4, 5), panel.getVisiblePixel(8, 0));
    try std.testing.expectEqual(@as(u4, 7), panel.getVisiblePixel(10, 0));
}

test "EpdSpiBridge 0xF5 partial-rect command commits exact dirty rect and supports multi-rect union" {
    var panel = try epd_panel.EpdPanel.init(std.testing.allocator);
    defer panel.deinit(std.testing.allocator);
    var bridge = EpdSpiBridge{};

    // Fill visible glass uniformly with gray 2.
    panel.clear(0x2);
    try std.testing.expect(panel.commitRefresh(.gc16, true));

    // Stage gray 0xA across the entire staging buffer, then commit ONLY partial rect (x=40, y=60, w=120, h=80).
    panel.clear(0xA);
    try std.testing.expectEqual(@as(u8, 0xA1), bridge.onByte(&panel, true, EpdSpiBridge.cmd_begin_frame));
    try std.testing.expectEqual(@as(u8, 0xA5), bridge.onByte(&panel, true, EpdSpiBridge.cmd_partial_rect));
    _ = sendSlice(&bridge, &panel, true, &.{
        0x00, 40, // x = 40
        0x00, 60, // y = 60
        0x00, 120, // w = 120
        0x00, 80, // h = 80
    });
    try std.testing.expectEqual(@as(u8, 0x01), sendSlice(&bridge, &panel, true, &.{ EpdSpiBridge.cmd_commit, 2 }));

    try std.testing.expectEqual(@as(u32, 1), bridge.frames_received);
    try std.testing.expectEqual(@as(u32, 1), bridge.partial_frames_received);
    try std.testing.expectEqual(@as(u32, 1), panel.partial_refresh_count);
    try std.testing.expectEqual(epd_panel.RefreshMode.du, panel.last_mode);
    try std.testing.expectEqual(epd_panel.Rect{ .x = 40, .y = 60, .w = 120, .h = 80 }, panel.last_dirty);

    // Inside partial rect updated to 0xA; outside remains 0x2.
    try std.testing.expectEqual(@as(u4, 0xA), panel.getVisiblePixel(40, 60));
    try std.testing.expectEqual(@as(u4, 0xA), panel.getVisiblePixel(159, 139));
    try std.testing.expectEqual(@as(u4, 0x2), panel.getVisiblePixel(39, 60));
    try std.testing.expectEqual(@as(u4, 0x2), panel.getVisiblePixel(160, 139));

    // Multiple 0xF5 rects before 0xF4 union cleanly and clamp to panel bounds.
    panel.clear(0xE);
    _ = sendSlice(&bridge, &panel, true, &.{
        EpdSpiBridge.cmd_partial_rect, 0x00, 10, 0x00, 20, 0x00, 30, 0x00, 40,
        EpdSpiBridge.cmd_partial_rect, 0x04, 0x00, 0x05, 0x90, 0x01, 0x00, 0x01, 0x00, // x=1024, y=1424, w=256->48, h=256->24
        EpdSpiBridge.cmd_commit,       1,
    });
    try std.testing.expectEqual(epd_panel.Rect{ .x = 10, .y = 20, .w = epd_panel.width - 10, .h = epd_panel.height - 20 }, panel.last_dirty);
    try std.testing.expectEqual(epd_panel.RefreshMode.a2, panel.last_mode);
}
