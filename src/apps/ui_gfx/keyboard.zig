//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete zero-heap E-Ink touch QWERTY keyboard widget (`KeyboardState`)
//! sized cleanly for `1072x1448` with single-source row/key geometry and
//! crisp polarity in both `Theme.epaper_light` and `Theme.epaper_dark`.

const std = @import("std");
const root = @import("root.zig");
const surface = @import("surface.zig");
const theme_mod = @import("theme.zig");
const font = @import("font.zig");
const prim = @import("primitives.zig");
const fmt = @import("fmt.zig");

pub const RenderCtx = root.RenderCtx;
pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const Theme = theme_mod.Theme;
pub const FontRole = theme_mod.FontRole;

pub const MAX_CAPACITY: usize = 96;
pub const KEY_COUNT: usize = 32;

/// Default bottom-docked keyboard bounds for `1072x1448` (above 40px status bar / `1072x1408` app viewport).
pub const DEFAULT_BOUNDS = Rect.init(0, 860, 1072, 548);

pub const KeyboardMode = enum(u8) {
    lower,
    upper,
    symbols,
};

pub const KeyResult = enum(u8) {
    none,
    changed,
    done,
    cancelled,
};

pub const KeyKind = enum(u8) {
    char,
    shift,
    mode_toggle,
    backspace,
    space,
    cancel,
    done,
    clear,
};

pub const KeySlot = struct {
    rect: Rect = .{},
    kind: KeyKind = .char,
    row: u8 = 0,
    col: u8 = 0,
};

pub const KeyboardLayout = struct {
    tray: Rect = .{},
    preview_box: Rect = .{},
    text_rect: Rect = .{},
    counter_rect: Rect = .{},
    clear_btn: Rect = .{},
    keys: [KEY_COUNT]KeySlot = @splat(.{}),

    pub fn isEmpty(self: *const KeyboardLayout) bool {
        return self.tray.isEmpty();
    }
};

const ROW0_LOWER: *const [10]u8 = "qwertyuiop";
const ROW0_UPPER: *const [10]u8 = "QWERTYUIOP";
const ROW0_SYMS: *const [10]u8 = "1234567890";

const ROW1_LOWER: *const [9]u8 = "asdfghjkl";
const ROW1_UPPER: *const [9]u8 = "ASDFGHJKL";
const ROW1_SYMS: *const [9]u8 = "-_/:@#$&*";

const ROW2_LOWER: *const [7]u8 = "zxcvbnm";
const ROW2_UPPER: *const [7]u8 = "ZXCVBNM";
const ROW2_SYMS: *const [7]u8 = ".,?!+=%";

const ROW2_WEIGHTS = [_]u16{ 15, 10, 10, 10, 10, 10, 10, 10, 15 };
const ROW3_WEIGHTS = [_]u16{ 18, 15, 45, 22 };

pub const KeyboardState = struct {
    buf: [MAX_CAPACITY]u8 = @splat(0),
    len: usize = 0,
    max_len: usize = MAX_CAPACITY,
    mode: KeyboardMode = .lower,
    bounds: Rect = DEFAULT_BOUNDS,
    placeholder: []const u8 = "",
    active_key: ?u8 = null,

    pub fn init(initial_text: []const u8, max_len: usize) KeyboardState {
        var kb = KeyboardState{
            .max_len = @max(@min(max_len, MAX_CAPACITY), 1),
        };
        kb.setText(initial_text);
        return kb;
    }

    pub fn setBounds(self: *KeyboardState, bounds: Rect) void {
        self.bounds = bounds;
    }

    pub fn setPlaceholder(self: *KeyboardState, placeholder: []const u8) void {
        self.placeholder = placeholder;
    }

    pub fn setText(self: *KeyboardState, initial: []const u8) void {
        const limit = @min(self.max_len, initial.len);
        const safe = font.utf8SafeLen(initial[0..limit]);
        if (safe > 0) @memcpy(self.buf[0..safe], initial[0..safe]);
        self.len = safe;
    }

    pub inline fn text(self: *const KeyboardState) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn clear(self: *KeyboardState) bool {
        if (self.len == 0) return false;
        self.len = 0;
        return true;
    }

    pub fn clearActiveKey(self: *KeyboardState) void {
        self.active_key = null;
    }

    pub fn pushChar(self: *KeyboardState, ch: u8) bool {
        if (self.len >= self.max_len or self.len >= MAX_CAPACITY) return false;
        self.buf[self.len] = ch;
        self.len += 1;
        return true;
    }

    pub fn backspace(self: *KeyboardState) bool {
        if (self.len == 0) return false;
        var new_len = self.len - 1;
        while (new_len > 0 and (self.buf[new_len] & 0xC0) == 0x80) : (new_len -= 1) {}
        self.len = new_len;
        return true;
    }

    /// Computes exact single-source geometry for preview bar, clear button, and all 32 keys.
    pub fn computeLayout(bounds: Rect) KeyboardLayout {
        var lo = KeyboardLayout{};
        if (bounds.w < 260 or bounds.h < 220) return lo;
        lo.tray = bounds;

        const pad_x: u16 = if (bounds.w >= 720) 16 else 8;
        const pad_y: u16 = if (bounds.h >= 420) 14 else 8;
        const gap_x: u16 = if (bounds.w >= 720) 8 else 4;
        const gap_y: u16 = if (bounds.h >= 420) 10 else 6;

        const inner = bounds.insetXY(pad_x, pad_y);
        if (inner.w < 200 or inner.h < 180) return lo;

        const preview_h: u16 = @min(@max(inner.h / 7, 46), 76);
        lo.preview_box = Rect.init(inner.x, inner.y, inner.w, preview_h);

        const clr_w: u16 = @min(@max(preview_h, 58), 86);
        const clr_pad: u16 = 7;
        const clr_h: u16 = preview_h -| (clr_pad * 2);
        lo.clear_btn = Rect.init(
            lo.preview_box.right() -| (clr_w +| clr_pad),
            lo.preview_box.y +| clr_pad,
            clr_w,
            clr_h,
        );

        const cnt_w: u16 = if (inner.w >= 460) 76 else 58;
        lo.counter_rect = Rect.init(
            lo.clear_btn.x -| (cnt_w +| 8),
            lo.preview_box.y +| 4,
            cnt_w,
            preview_h -| 8,
        );
        lo.text_rect = Rect.init(
            lo.preview_box.x +| 14,
            lo.preview_box.y +| 4,
            lo.counter_rect.x -| (lo.preview_box.x +| 20),
            preview_h -| 8,
        );

        const rows_y0: u16 = lo.preview_box.bottom() +| gap_y +| 2;
        const rows_avail_h: u16 = inner.bottom() -| rows_y0;
        const row_h: u16 = (rows_avail_h -| (gap_y * 3)) / 4;
        if (row_h < 24) return lo;

        var idx: usize = 0;

        // Row 0: 10 equal keys
        const r0_y = rows_y0;
        const r0_w: u16 = (inner.w -| (gap_x * 9)) / 10;
        const r0_rem: usize = (inner.w -| (gap_x * 9)) % 10;
        var x: u16 = inner.x;
        for (0..10) |c| {
            const kw: u16 = r0_w +| (if (c < r0_rem) @as(u16, 1) else 0);
            lo.keys[idx] = .{ .rect = Rect.init(x, r0_y, kw, row_h), .kind = .char, .row = 0, .col = @intCast(c) };
            x = x +| kw +| gap_x;
            idx += 1;
        }

        // Row 1: 9 keys, inset half a key width on both sides
        const r1_y = r0_y +| row_h +| gap_y;
        const r1_inset: u16 = (r0_w +| gap_x) / 2;
        const r1_span: u16 = inner.w -| (r1_inset * 2);
        const r1_w: u16 = (r1_span -| (gap_x * 8)) / 9;
        const r1_rem: usize = (r1_span -| (gap_x * 8)) % 9;
        x = inner.x +| r1_inset;
        for (0..9) |c| {
            const kw: u16 = r1_w +| (if (c < r1_rem) @as(u16, 1) else 0);
            lo.keys[idx] = .{ .rect = Rect.init(x, r1_y, kw, row_h), .kind = .char, .row = 1, .col = @intCast(c) };
            x = x +| kw +| gap_x;
            idx += 1;
        }

        // Row 2: SHIFT (1.5u) + 7 chars (1.0u each) + BS (1.5u) = 10.0u
        const r2_y = r1_y +| row_h +| gap_y;
        const r2_avail: u16 = inner.w -| (gap_x * 8);
        x = inner.x;
        for (ROW2_WEIGHTS, 0..) |wt, c| {
            const kw: u16 = if (c == ROW2_WEIGHTS.len - 1)
                inner.right() -| x
            else
                @intCast((@as(u32, r2_avail) * wt) / 100);
            const kind: KeyKind = if (c == 0) .shift else if (c == 8) .backspace else .char;
            lo.keys[idx] = .{ .rect = Rect.init(x, r2_y, kw, row_h), .kind = kind, .row = 2, .col = @intCast(c) };
            x = x +| kw +| gap_x;
            idx += 1;
        }

        // Row 3: CANCEL (1.8u) + 123/ABC (1.5u) + SPACE (4.5u) + DONE (2.2u) = 10.0u
        const r3_y = r2_y +| row_h +| gap_y;
        const r3_avail: u16 = inner.w -| (gap_x * 3);
        const r3_kinds = [_]KeyKind{ .cancel, .mode_toggle, .space, .done };
        x = inner.x;
        for (ROW3_WEIGHTS, 0..) |wt, c| {
            const kw: u16 = if (c == ROW3_WEIGHTS.len - 1)
                inner.right() -| x
            else
                @intCast((@as(u32, r3_avail) * wt) / 100);
            lo.keys[idx] = .{ .rect = Rect.init(x, r3_y, kw, row_h), .kind = r3_kinds[c], .row = 3, .col = @intCast(c) };
            x = x +| kw +| gap_x;
            idx += 1;
        }

        return lo;
    }

    pub fn keyChar(mode: KeyboardMode, slot: KeySlot) ?u8 {
        if (slot.kind == .space) return ' ';
        if (slot.kind != .char) return null;
        return switch (slot.row) {
            0 => switch (mode) {
                .lower => ROW0_LOWER[slot.col],
                .upper => ROW0_UPPER[slot.col],
                .symbols => ROW0_SYMS[slot.col],
            },
            1 => switch (mode) {
                .lower => ROW1_LOWER[slot.col],
                .upper => ROW1_UPPER[slot.col],
                .symbols => ROW1_SYMS[slot.col],
            },
            2 => blk: {
                if (slot.col < 1 or slot.col > 7) break :blk null;
                const i = slot.col - 1;
                break :blk switch (mode) {
                    .lower => ROW2_LOWER[i],
                    .upper => ROW2_UPPER[i],
                    .symbols => ROW2_SYMS[i],
                };
            },
            else => null,
        };
    }

    /// Handles a touch at `(x, y)` using `self.bounds` (single-source geometry with `draw`).
    pub fn handleTouch(self: *KeyboardState, x: i32, y: i32) KeyResult {
        return self.handleTouchAt(self.bounds, x, y);
    }

    /// Handles a touch at `(x, y)` against explicit `bounds` (and stores `self.bounds = bounds`).
    pub fn handleTouchAt(self: *KeyboardState, bounds: Rect, x: i32, y: i32) KeyResult {
        self.bounds = bounds;
        const lo = computeLayout(bounds);
        if (lo.isEmpty() or !lo.tray.contains(x, y)) return .none;

        if (lo.clear_btn.contains(x, y)) {
            if (self.clear()) {
                self.active_key = KEY_COUNT;
                return .changed;
            }
            return .none;
        }

        for (lo.keys, 0..) |slot, i| {
            if (!slot.rect.contains(x, y)) continue;
            self.active_key = @intCast(i);
            return switch (slot.kind) {
                .char, .space => blk: {
                    const ch = keyChar(self.mode, slot) orelse break :blk .none;
                    break :blk if (self.pushChar(ch)) .changed else .none;
                },
                .shift => blk: {
                    self.mode = switch (self.mode) {
                        .lower => .upper,
                        .upper, .symbols => .lower,
                    };
                    break :blk .changed;
                },
                .mode_toggle => blk: {
                    self.mode = if (self.mode == .symbols) .lower else .symbols;
                    break :blk .changed;
                },
                .backspace => if (self.backspace()) .changed else .none,
                .cancel => .cancelled,
                .done => .done,
                .clear => if (self.clear()) .changed else .none,
            };
        }
        return .none;
    }

    /// Renders the keyboard tray, input preview bar with cursor and clear button, and all 4 key rows.
    pub fn draw(self: *const KeyboardState, ctx: RenderCtx, bounds: Rect) void {
        const b = bounds.clamp(ctx.surf.width(), ctx.surf.height());
        const lo = computeLayout(b);
        if (lo.isEmpty()) return;

        const th = ctx.theme;
        const tray_rad = @min(th.radius_card, 16);
        prim.fillRoundedRect(ctx.surf, lo.tray, tray_rad, th.surface);
        prim.strokeRoundedRect(ctx.surf, lo.tray, tray_rad, 2, th.border_strong);

        // Input preview bar
        const prev_rad = @min(@as(u16, 12), lo.preview_box.h / 2);
        prim.fillRoundedRect(ctx.surf, lo.preview_box, prev_rad, th.bg);
        prim.strokeRoundedRect(ctx.surf, lo.preview_box, prev_rad, 2, th.border_strong);

        const text_role: FontRole = if (lo.preview_box.h >= 54) .body else .caption;
        const text_fid = ctx.font(text_role);
        const cur_text = self.text();
        const cursor_w: u16 = 3;
        const avail_w: u16 = lo.text_rect.w -| (cursor_w +| 4);
        var visible: []const u8 = cur_text;
        while (visible.len > 0 and font.measureText(text_fid, visible) > avail_w) {
            const step = std.unicode.utf8ByteSequenceLength(visible[0]) catch 1;
            visible = visible[@min(step, visible.len)..];
        }

        const lh = font.lineHeight(text_fid);
        const ty: i32 = @as(i32, lo.text_rect.y) + @as(i32, (lo.text_rect.h -| lh) / 2);
        if (visible.len > 0) {
            font.drawText(ctx.surf, text_fid, lo.text_rect.x, ty, visible, th.ink, th.bg);
        } else if (self.placeholder.len > 0) {
            font.drawTextAligned(ctx.surf, text_fid, lo.text_rect, self.placeholder, .left, th.muted, th.bg);
        }

        // Crisp vertical cursor bar
        const vis_w: u16 = if (visible.len > 0) font.measureText(text_fid, visible) else 0;
        const cur_x: u16 = @min(lo.text_rect.x +| vis_w +| 2, lo.text_rect.right() -| cursor_w);
        const cur_h: u16 = @min(lh +| 4, lo.text_rect.h -| 6);
        const cur_y: u16 = lo.text_rect.y +| (lo.text_rect.h -| cur_h) / 2;
        ctx.surf.fillRect(Rect.init(cur_x, cur_y, cursor_w, cur_h), th.ink);

        // Character counter (`len/max_len`)
        var cnt_buf: [16]u8 = undefined;
        const cnt_str = fmt.fmtRatio(&cnt_buf, self.len, self.max_len);
        font.drawTextAligned(ctx.surf, ctx.font(.caption), lo.counter_rect, cnt_str, .right, th.muted, th.bg);

        // Clear button
        const clr_active = self.active_key != null and self.active_key.? == KEY_COUNT;
        const clr_rad = @min(@as(u16, 10), lo.clear_btn.h / 2);
        const clr_fill = if (clr_active) th.accent else th.surface;
        const clr_fg = if (clr_active) th.accent_fg else if (self.len > 0) th.ink else th.muted;
        prim.fillRoundedRect(ctx.surf, lo.clear_btn, clr_rad, clr_fill);
        prim.strokeRoundedRect(ctx.surf, lo.clear_btn, clr_rad, 2, if (self.len > 0) th.border_strong else th.border);
        font.drawTextAligned(ctx.surf, ctx.font(.caption), lo.clear_btn, "CLR", .center, clr_fg, clr_fill);

        // 4 rows of keys
        const key_rad: u16 = @min(@as(u16, 12), lo.keys[0].rect.h / 4);
        const char_role: FontRole = if (lo.keys[0].rect.h >= 68 and lo.keys[0].rect.w >= 56) .heading else .body;
        const fn_role: FontRole = if (lo.keys[0].rect.h >= 64 and lo.tray.w >= 720) .body else .caption;

        var ch_buf: [1]u8 = undefined;
        for (lo.keys, 0..) |slot, i| {
            const is_active = self.active_key != null and self.active_key.? == @as(u8, @intCast(i));
            const mode_lit = (slot.kind == .shift and self.mode == .upper) or
                (slot.kind == .mode_toggle and self.mode == .symbols);
            const inverted = is_active or mode_lit or slot.kind == .done;

            const fill_c = if (inverted) th.accent else th.bg;
            const fg_c = if (inverted) th.accent_fg else th.ink;
            prim.fillRoundedRect(ctx.surf, slot.rect, key_rad, fill_c);
            prim.strokeRoundedRect(ctx.surf, slot.rect, key_rad, 2, th.border_strong);

            const lbl: []const u8 = switch (slot.kind) {
                .char => blk: {
                    ch_buf[0] = keyChar(self.mode, slot) orelse '?';
                    break :blk ch_buf[0..1];
                },
                .shift => if (self.mode == .symbols) "ABC" else "SHIFT",
                .mode_toggle => if (self.mode == .symbols) "ABC" else "123",
                .backspace => "BS",
                .space => "SPACE",
                .cancel => "CANCEL",
                .done => "DONE",
                .clear => "CLR",
            };
            const role: FontRole = if (slot.kind == .char) char_role else fn_role;
            font.drawTextAligned(ctx.surf, ctx.font(role), slot.rect.insetXY(4, 2), lbl, .center, fg_c, fill_c);
        }
    }
};

fn tapCenter(kb: *KeyboardState, r: Rect) KeyResult {
    return kb.handleTouch(@as(i32, r.x) + @as(i32, r.w / 2), @as(i32, r.y) + @as(i32, r.h / 2));
}

fn findKeyRect(lo: *const KeyboardLayout, mode: KeyboardMode, ch: u8) ?Rect {
    for (lo.keys) |slot| {
        if (KeyboardState.keyChar(mode, slot)) |c| {
            if (c == ch) return slot.rect;
        }
    }
    return null;
}

fn findKindRect(lo: *const KeyboardLayout, kind: KeyKind) ?Rect {
    for (lo.keys) |slot| {
        if (slot.kind == kind) return slot.rect;
    }
    return null;
}

test "KeyboardState geometry is non-overlapping and generous on 1072x1448" {
    const lo = KeyboardState.computeLayout(DEFAULT_BOUNDS);
    try std.testing.expect(!lo.isEmpty());
    try std.testing.expect(lo.preview_box.h >= 60);
    try std.testing.expect(lo.clear_btn.w >= 58);

    for (lo.keys, 0..) |a, i| {
        try std.testing.expect(a.rect.w >= 72);
        try std.testing.expect(a.rect.h >= 84);
        try std.testing.expect(lo.tray.contains(a.rect.x, a.rect.y));
        try std.testing.expect(lo.tray.contains(a.rect.right() - 1, a.rect.bottom() - 1));
        for (lo.keys[i + 1 ..]) |b| {
            try std.testing.expect(a.rect.intersect(b.rect).isEmpty());
        }
    }
}

test "KeyboardState typing, modes, backspace, clear, max_len, done, and cancel" {
    var kb = KeyboardState.init("", 8);
    const lo = KeyboardState.computeLayout(kb.bounds);

    // Lowercase 'a'
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .lower, 'a').?));
    try std.testing.expectEqualStrings("a", kb.text());

    // SHIFT -> uppercase 'B' -> SHIFT back to lower
    const shift_r = findKindRect(&lo, .shift).?;
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expectEqual(KeyboardMode.upper, kb.mode);
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .upper, 'B').?));
    try std.testing.expectEqualStrings("aB", kb.text());
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expectEqual(KeyboardMode.lower, kb.mode);

    // Space + Symbols ('1', '_')
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKindRect(&lo, .space).?));
    const mode_r = findKindRect(&lo, .mode_toggle).?;
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, mode_r));
    try std.testing.expectEqual(KeyboardMode.symbols, kb.mode);
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols, '1').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols, '_').?));
    try std.testing.expectEqualStrings("aB 1_", kb.text());

    // Backspace removes '_'
    const bs_r = findKindRect(&lo, .backspace).?;
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, bs_r));
    try std.testing.expectEqualStrings("aB 1", kb.text());

    // Enforce max_len = 8 cleanly without overflow
    for (0..6) |_| {
        _ = tapCenter(&kb, findKeyRect(&lo, .symbols, '9').?);
    }
    try std.testing.expectEqual(@as(usize, 8), kb.text().len);
    try std.testing.expectEqualStrings("aB 19999", kb.text());
    try std.testing.expectEqual(KeyResult.none, tapCenter(&kb, findKeyRect(&lo, .symbols, '0').?));

    // Clear button resets to empty; second tap is no-op
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, lo.clear_btn));
    try std.testing.expectEqualStrings("", kb.text());
    try std.testing.expectEqual(KeyResult.none, tapCenter(&kb, lo.clear_btn));
    try std.testing.expectEqual(KeyResult.none, tapCenter(&kb, bs_r));

    // Done, Cancel, and outside-bounds taps
    try std.testing.expectEqual(KeyResult.done, tapCenter(&kb, findKindRect(&lo, .done).?));
    try std.testing.expectEqual(KeyResult.cancelled, tapCenter(&kb, findKindRect(&lo, .cancel).?));
    try std.testing.expectEqual(KeyResult.none, kb.handleTouch(10, 10));

    // max_len clamping (0 -> 1, >96 -> 96) and UTF-8 backspace
    var kb_min = KeyboardState.init("abc", 0);
    try std.testing.expectEqual(@as(usize, 1), kb_min.max_len);
    try std.testing.expectEqualStrings("a", kb_min.text());

    var kb_utf8 = KeyboardState.init("a\xC3\xA9", 200);
    try std.testing.expectEqual(@as(usize, MAX_CAPACITY), kb_utf8.max_len);
    try std.testing.expect(kb_utf8.backspace());
    try std.testing.expectEqualStrings("a", kb_utf8.text());
}

test "KeyboardState renders cleanly with 0 OOB and contrast in epaper_light and epaper_dark" {
    const w: u16 = 1072;
    const h: u16 = 560;
    var fb: [(1072 * 560) / 2]u8 = undefined;
    const themes = [_]Theme{ Theme.epaper_light, Theme.epaper_dark };
    const modes = [_]KeyboardMode{ .lower, .upper, .symbols };

    var kb = KeyboardState.init("MyBook_01.epub", 96);
    const bounds = Rect.init(0, 6, 1072, 548);
    kb.setBounds(bounds);
    const lo = KeyboardState.computeLayout(bounds);
    _ = tapCenter(&kb, findKeyRect(&lo, .lower, 'x').?);

    for (themes) |th| {
        for (modes) |m| {
            kb.mode = m;
            var surf = Surface.init(w, h, &fb, .gray4);
            const ctx = RenderCtx{ .surf = &surf, .theme = &th };
            ctx.surf.clear(th.bg);
            kb.draw(ctx, bounds);

            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
            try std.testing.expect(surf.has_dirty);

            // Check both dark and light pixels exist in preview bar and DONE key.
            const done_r = findKindRect(&lo, .done).?;
            var has_dark = false;
            var has_light = false;
            var y: u16 = done_r.y;
            while (y < done_r.bottom()) : (y += 1) {
                var x: u16 = done_r.x;
                while (x < done_r.right()) : (x += 1) {
                    const g4 = surf.getPixel(x, y).toGray4();
                    if (g4 <= 2) has_dark = true;
                    if (g4 >= 13) has_light = true;
                }
            }
            try std.testing.expect(has_dark and has_light);

            // Verify active key inverted polarity vs background of DONE/standard keys.
            const done_corner = surf.getPixel(done_r.x + 8, done_r.y + 8).toGray4();
            const cancel_r = findKindRect(&lo, .cancel).?;
            const cancel_corner = surf.getPixel(cancel_r.x + 8, cancel_r.y + 8).toGray4();
            if (th.is_dark) {
                try std.testing.expect(done_corner >= 13);
                try std.testing.expect(cancel_corner <= 2);
            } else {
                try std.testing.expect(done_corner <= 2);
                try std.testing.expect(cancel_corner >= 13);
            }
        }
    }
}
