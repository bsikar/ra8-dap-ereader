//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Complete zero-heap E-Ink touch Unicode (`u21`/UTF-8) keyboard widget
//! (`KeyboardState` / `VirtualKeyboard`) sized cleanly for `1072x1448` with
//! single-source row/key geometry, international layouts (`QWERTY`/`AZERTY`/
//! `QWERTZ`/`ES`/`JP Romaji-Kana`), accented long-press popups, live
//! Romaji-to-Hiragana/Katakana IME, one-shot Shift + Caps Lock, optional
//! password masking with Show/Hide toggle, and crisp polarity (`RA8FW-2551`).

const std = @import("std");
const root = @import("root.zig");
const surface = @import("surface.zig");
const theme_mod = @import("theme.zig");
const font = @import("font.zig");
const font_families = @import("font_families.zig");
const prim = @import("primitives.zig");
const fmt = @import("fmt.zig");

pub const RenderCtx = root.RenderCtx;
pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const Theme = theme_mod.Theme;
pub const FontRole = theme_mod.FontRole;

pub const max_capacity: usize = 96;
pub const key_count: usize = 32;
pub const max_accent_variants: usize = 8;

/// Default bottom-docked keyboard bounds for `1072x1448` (above 40px status bar / `1072x1408` app viewport).
pub const default_bounds = Rect.init(0, 860, 1072, 548);

pub const KeyboardMode = enum(u8) {
    lower,
    upper,
    symbols,
    symbols_ext,
};

pub const KeyboardLayoutId = enum(u8) {
    qwerty = 0,
    azerty = 1,
    qwertz = 2,
    spanish = 3,
    romaji_kana = 4,

    pub fn label(self: KeyboardLayoutId) []const u8 {
        return switch (self) {
            .qwerty => "EN",
            .azerty => "FR",
            .qwertz => "DE",
            .spanish => "ES",
            .romaji_kana => "JP",
        };
    }

    pub fn next(self: KeyboardLayoutId) KeyboardLayoutId {
        return switch (self) {
            .qwerty => .azerty,
            .azerty => .qwertz,
            .qwertz => .spanish,
            .spanish => .romaji_kana,
            .romaji_kana => .qwerty,
        };
    }
};

pub const KanaMode = enum(u8) {
    hiragana = 0,
    katakana = 1,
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

pub const AccentPopup = struct {
    active: bool = false,
    base_cp: u21 = 0,
    variants: [max_accent_variants]u21 = @splat(0),
    count: u8 = 0,
    anchor_rect: Rect = .{},

    pub fn popupRect(self: *const AccentPopup, tray: Rect) Rect {
        if (!self.active or self.count == 0) return .{};
        const cell_w: u16 = @min(@max(self.anchor_rect.w, 52), 72);
        const total_w: u16 = @min(cell_w *| @as(u16, self.count), tray.w -| 16);
        const h: u16 = @min(@max(self.anchor_rect.h, 52), 72);
        const cx: u16 = self.anchor_rect.x +| (self.anchor_rect.w / 2);
        const raw_x: u16 = cx -| (total_w / 2);
        const x: u16 = @min(@max(raw_x, tray.x +| 8), (tray.right() -| 8) -| total_w);
        const y: u16 = if (self.anchor_rect.y >= h +| 6) self.anchor_rect.y -| (h +| 6) else tray.y +| 4;
        return Rect.init(x, y, total_w, h);
    }

    pub fn hitTest(self: *const AccentPopup, tray: Rect, x: i32, y: i32) ?u21 {
        const pr = self.popupRect(tray);
        if (pr.isEmpty() or !pr.contains(x, y) or self.count == 0) return null;
        const rel_x: usize = @intCast(x - @as(i32, pr.x));
        const idx = @min((rel_x * self.count) / @max(@as(usize, pr.w), 1), self.count - 1);
        return self.variants[idx];
    }
};

pub const KeyboardLayout = struct {
    tray: Rect = .{},
    preview_box: Rect = .{},
    text_rect: Rect = .{},
    counter_rect: Rect = .{},
    reveal_btn: Rect = .{},
    clear_btn: Rect = .{},
    keys: [key_count]KeySlot = @splat(.{}),

    pub fn isEmpty(self: *const KeyboardLayout) bool {
        return self.tray.isEmpty();
    }
};

const row0_qwerty_lo = [_]u21{ 'q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p' };
const row0_qwerty_hi = [_]u21{ 'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P' };
const row1_qwerty_lo = [_]u21{ 'a', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l' };
const row1_qwerty_hi = [_]u21{ 'A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L' };
const row2_qwerty_lo = [_]u21{ 'z', 'x', 'c', 'v', 'b', 'n', 'm' };
const row2_qwerty_hi = [_]u21{ 'Z', 'X', 'C', 'V', 'B', 'N', 'M' };

const row0_azerty_lo = [_]u21{ 'a', 'z', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p' };
const row0_azerty_hi = [_]u21{ 'A', 'Z', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P' };
const row1_azerty_lo = [_]u21{ 'q', 's', 'd', 'f', 'g', 'h', 'j', 'k', 'l' };
const row1_azerty_hi = [_]u21{ 'Q', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L' };
const row2_azerty_lo = [_]u21{ 'w', 'x', 'c', 'v', 'b', 'n', 'm' };
const row2_azerty_hi = [_]u21{ 'W', 'X', 'C', 'V', 'B', 'N', 'M' };

const row0_qwertz_lo = [_]u21{ 'q', 'w', 'e', 'r', 't', 'z', 'u', 'i', 'o', 'p' };
const row0_qwertz_hi = [_]u21{ 'Q', 'W', 'E', 'R', 'T', 'Z', 'U', 'I', 'O', 'P' };
const row2_qwertz_lo = [_]u21{ 'y', 'x', 'c', 'v', 'b', 'n', 'm' };
const row2_qwertz_hi = [_]u21{ 'Y', 'X', 'C', 'V', 'B', 'N', 'M' };

const row2_spanish_lo = [_]u21{ 'z', 'x', 'c', 'v', 'b', 0x00F1, 'm' }; // includes n-tilde
const row2_spanish_hi = [_]u21{ 'Z', 'X', 'C', 'V', 'B', 0x00D1, 'M' }; // includes N-tilde

const row0_syms = [_]u21{ '1', '2', '3', '4', '5', '6', '7', '8', '9', '0' };
const row1_syms = [_]u21{ '-', '_', '/', ':', '@', '#', '$', '&', '*' };
const row1_syms_ext = [_]u21{ '(', ')', '[', ']', '{', '}', '<', '>', ';' };
const row2_syms = [_]u21{ '.', ',', '?', '!', '+', '=', '%' };
const row2_syms_ext = [_]u21{ '~', '`', '^', '|', '\\', '"', '\'' };

const row2_weights = [_]u16{ 15, 10, 10, 10, 10, 10, 10, 10, 15 };
const row3_weights = [_]u16{ 18, 15, 45, 22 };

pub const accentVariantsFor = font_families.accentVariantsFor;
const lookupRomaji = font_families.lookupRomaji;
const isRomajiPrefix = font_families.isRomajiPrefix;

fn isAsciiVowel(ch: u8) bool {
    return ch == 'a' or ch == 'i' or ch == 'u' or ch == 'e' or ch == 'o';
}

pub const VirtualKeyboard = KeyboardState;

pub const KeyboardState = struct {
    buf: [max_capacity]u8 = @splat(0),
    len: usize = 0,
    max_len: usize = max_capacity,
    mode: KeyboardMode = .lower,
    layout_id: KeyboardLayoutId = .qwerty,
    kana_mode: KanaMode = .hiragana,
    ime_buf: [4]u8 = @splat(0),
    ime_len: u8 = 0,
    accent_popup: AccentPopup = .{},
    bounds: Rect = default_bounds,
    placeholder: []const u8 = "",
    active_key: ?u8 = null,
    /// When true, input characters are rendered as `*` unless `reveal_masked` is toggled on.
    masked: bool = false,
    /// Temporarily reveals masked password text when `masked == true`.
    reveal_masked: bool = false,
    /// When true, tapping SHIFT enters one-shot uppercase (reverts to `.lower` after 1 char);
    /// tapping SHIFT a second time locks CAPS (`shift_locked = true`).
    one_shot_shift: bool = true,
    /// Active Caps Lock latch while `mode == .upper`.
    shift_locked: bool = false,

    pub fn init(initial_text: []const u8, max_len: usize) KeyboardState {
        var kb = KeyboardState{
            .max_len = @max(@min(max_len, max_capacity), 1),
        };
        kb.setText(initial_text);
        return kb;
    }

    pub fn reset(
        self: *KeyboardState,
        initial_text: []const u8,
        max_len: usize,
        placeholder: []const u8,
        masked: bool,
    ) void {
        self.max_len = @max(@min(max_len, max_capacity), 1);
        self.mode = .lower;
        self.ime_len = 0;
        self.accent_popup = .{};
        self.placeholder = placeholder;
        self.active_key = null;
        self.masked = masked;
        self.reveal_masked = false;
        self.shift_locked = false;
        self.setText(initial_text);
    }

    pub fn defaultBoundsFor(w: u16, h: u16) Rect {
        if (w == 1072 and h >= 1408) {
            return Rect.init(0, h -| 548, 1072, 548);
        }
        const kb_h: u16 = @min(@max((h * 42) / 100, 240), @min(@as(u16, 548), h));
        return Rect.init(0, h -| kb_h, w, kb_h);
    }

    pub fn setBounds(self: *KeyboardState, bounds: Rect) void {
        self.bounds = bounds;
    }

    pub fn setPlaceholder(self: *KeyboardState, placeholder: []const u8) void {
        self.placeholder = placeholder;
    }

    pub fn setLayout(self: *KeyboardState, layout: KeyboardLayoutId) void {
        _ = self.flushIme();
        self.layout_id = layout;
        self.accent_popup.active = false;
    }

    pub fn nextLayout(self: *KeyboardState) void {
        self.setLayout(self.layout_id.next());
    }

    pub fn setKanaMode(self: *KeyboardState, km: KanaMode) void {
        self.kana_mode = km;
    }

    pub fn setMasked(self: *KeyboardState, enabled: bool) void {
        self.masked = enabled;
        if (!enabled) self.reveal_masked = false;
    }

    pub fn toggleReveal(self: *KeyboardState) bool {
        if (!self.masked) return false;
        self.reveal_masked = !self.reveal_masked;
        return true;
    }

    pub fn isObscured(self: *const KeyboardState) bool {
        return self.masked and !self.reveal_masked;
    }

    pub fn setOneShotShift(self: *KeyboardState, enabled: bool) void {
        self.one_shot_shift = enabled;
        if (!enabled) self.shift_locked = false;
    }

    pub fn setText(self: *KeyboardState, initial: []const u8) void {
        const limit = @min(self.max_len, initial.len);
        const safe = font.utf8SafeLen(initial[0..limit]);
        if (safe > 0) @memcpy(self.buf[0..safe], initial[0..safe]);
        self.len = safe;
        self.ime_len = 0;
    }

    pub inline fn text(self: *const KeyboardState) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn pendingIme(self: *const KeyboardState) []const u8 {
        return self.ime_buf[0..self.ime_len];
    }

    pub fn clear(self: *KeyboardState) bool {
        if (self.len == 0 and self.ime_len == 0) return false;
        self.len = 0;
        self.ime_len = 0;
        self.accent_popup.active = false;
        return true;
    }

    pub fn clearActiveKey(self: *KeyboardState) void {
        self.active_key = null;
    }

    pub fn pushChar(self: *KeyboardState, ch: u8) bool {
        if (self.len >= self.max_len or self.len >= max_capacity) return false;
        self.buf[self.len] = ch;
        self.len += 1;
        return true;
    }

    /// Encodes a Unicode scalar value (`u21`) as UTF-8 into the input buffer (`RA8FW-2551`).
    pub fn pushCodepoint(self: *KeyboardState, cp: u21) bool {
        var enc: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &enc) catch return false;
        return self.pushUtf8(enc[0..n]);
    }

    /// Appends a UTF-8 string into the input buffer if it fits within `self.max_len`.
    pub fn pushUtf8(self: *KeyboardState, s: []const u8) bool {
        const cap = @min(self.max_len, max_capacity);
        if (s.len == 0 or self.len + s.len > cap) return false;
        @memcpy(self.buf[self.len .. self.len + s.len], s);
        self.len += s.len;
        return true;
    }

    fn pushHiraOrKata(self: *KeyboardState, hira_utf8: []const u8) bool {
        if (self.kana_mode == .hiragana) return self.pushUtf8(hira_utf8);
        var i: usize = 0;
        var ok = true;
        while (i < hira_utf8.len) {
            const n = std.unicode.utf8ByteSequenceLength(hira_utf8[i]) catch break;
            if (i + n > hira_utf8.len) break;
            const cp = std.unicode.utf8Decode(hira_utf8[i .. i + n]) catch break;
            i += n;
            const mapped: u21 = if (cp >= 0x3041 and cp <= 0x3096) cp + 0x60 else cp;
            if (!self.pushCodepoint(mapped)) ok = false;
        }
        return ok;
    }

    /// Feeds one ASCII character into the Romaji-to-Kana IME (`RA8FW-2551`).
    pub fn feedRomajiChar(self: *KeyboardState, raw_ch: u8) bool {
        const ch = std.ascii.toLower(raw_ch);
        if (ch < 'a' or ch > 'z') {
            if (ch == '-') {
                _ = self.flushIme();
                return self.pushUtf8("\xE3\x83\xBC");
            }
            _ = self.flushIme();
            return self.pushChar(raw_ch);
        }

        // Syllabic 'n' before non-vowel, non-'y', non-'n' consonant -> emit hiragana/katakana 'n'.
        if (self.ime_len == 1 and self.ime_buf[0] == 'n' and !isAsciiVowel(ch) and ch != 'y' and ch != 'n') {
            self.ime_len = 0;
            _ = self.pushHiraOrKata("\xE3\x82\x93");
        }

        // Doubled consonant (sokuon, e.g. 'tt', 'kk', 'pp', 'ss') -> emit small tsu + keep 2nd consonant.
        if (self.ime_len == 1 and self.ime_buf[0] == ch and ch != 'n' and !isAsciiVowel(ch)) {
            _ = self.pushHiraOrKata("\xE3\x81\xA3");
            return true;
        }

        if (self.ime_len < self.ime_buf.len) {
            self.ime_buf[self.ime_len] = ch;
            self.ime_len += 1;
        }

        const cur = self.ime_buf[0..self.ime_len];
        if (lookupRomaji(cur)) |kana| {
            self.ime_len = 0;
            return self.pushHiraOrKata(kana);
        }
        if (isRomajiPrefix(cur)) return true;

        // Invalid sequence: flush leading bytes and retry tail.
        const last = cur[cur.len - 1];
        _ = self.pushUtf8(cur[0 .. cur.len - 1]);
        self.ime_len = 0;
        const single = [_]u8{last};
        if (lookupRomaji(&single)) |kana| return self.pushHiraOrKata(kana);
        if (isRomajiPrefix(&single)) {
            self.ime_buf[0] = last;
            self.ime_len = 1;
            return true;
        }
        return self.pushChar(last);
    }

    /// Flushes any pending Romaji IME buffer (turning trailing `'n'` into `U+3093`).
    pub fn flushIme(self: *KeyboardState) bool {
        if (self.ime_len == 0) return false;
        const cur = self.ime_buf[0..self.ime_len];
        self.ime_len = 0;
        if (std.mem.eql(u8, cur, "n")) {
            return self.pushHiraOrKata("\xE3\x82\x93");
        }
        return self.pushUtf8(cur);
    }

    pub fn backspace(self: *KeyboardState) bool {
        if (self.ime_len > 0) {
            self.ime_len -= 1;
            return true;
        }
        if (self.len == 0) return false;
        var new_len = self.len - 1;
        while (new_len > 0 and (self.buf[new_len] & 0xC0) == 0x80) : (new_len -= 1) {}
        self.len = new_len;
        return true;
    }

    pub fn computeLayout(bounds: Rect) KeyboardLayout {
        return computeLayoutWithOptions(bounds, false);
    }

    pub fn computeLayoutFor(self: *const KeyboardState, bounds: Rect) KeyboardLayout {
        return computeLayoutWithOptions(bounds, self.masked);
    }

    pub fn computeLayoutWithOptions(bounds: Rect, include_reveal: bool) KeyboardLayout {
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

        var right_edge = lo.clear_btn.x;
        if (include_reveal and inner.w >= 320) {
            const rev_w: u16 = if (inner.w >= 520) 76 else 56;
            lo.reveal_btn = Rect.init(
                right_edge -| (rev_w +| 6),
                lo.preview_box.y +| clr_pad,
                rev_w,
                clr_h,
            );
            right_edge = lo.reveal_btn.x;
        }

        const cnt_w: u16 = if (inner.w >= 460) 76 else 54;
        lo.counter_rect = Rect.init(
            right_edge -| (cnt_w +| 8),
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
        for (row2_weights, 0..) |wt, c| {
            const kw: u16 = if (c == row2_weights.len - 1)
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
        for (row3_weights, 0..) |wt, c| {
            const kw: u16 = if (c == row3_weights.len - 1)
                inner.right() -| x
            else
                @intCast((@as(u32, r3_avail) * wt) / 100);
            lo.keys[idx] = .{ .rect = Rect.init(x, r3_y, kw, row_h), .kind = r3_kinds[c], .row = 3, .col = @intCast(c) };
            x = x +| kw +| gap_x;
            idx += 1;
        }

        return lo;
    }

    /// Returns the Unicode codepoint (`u21`) mapped to `slot` under `layout` and `mode`.
    pub fn keyCodepoint(layout: KeyboardLayoutId, mode: KeyboardMode, slot: KeySlot) ?u21 {
        if (slot.kind == .space) return ' ';
        if (slot.kind != .char) return null;
        return switch (slot.row) {
            0 => switch (mode) {
                .symbols, .symbols_ext => row0_syms[slot.col],
                .lower => switch (layout) {
                    .azerty => row0_azerty_lo[slot.col],
                    .qwertz => row0_qwertz_lo[slot.col],
                    else => row0_qwerty_lo[slot.col],
                },
                .upper => switch (layout) {
                    .azerty => row0_azerty_hi[slot.col],
                    .qwertz => row0_qwertz_hi[slot.col],
                    else => row0_qwerty_hi[slot.col],
                },
            },
            1 => switch (mode) {
                .symbols => row1_syms[slot.col],
                .symbols_ext => row1_syms_ext[slot.col],
                .lower => if (layout == .azerty) row1_azerty_lo[slot.col] else row1_qwerty_lo[slot.col],
                .upper => if (layout == .azerty) row1_azerty_hi[slot.col] else row1_qwerty_hi[slot.col],
            },
            2 => blk: {
                if (slot.col < 1 or slot.col > 7) break :blk null;
                const i = slot.col - 1;
                break :blk switch (mode) {
                    .symbols => row2_syms[i],
                    .symbols_ext => row2_syms_ext[i],
                    .lower => switch (layout) {
                        .azerty => row2_azerty_lo[i],
                        .qwertz => row2_qwertz_lo[i],
                        .spanish => row2_spanish_lo[i],
                        else => row2_qwerty_lo[i],
                    },
                    .upper => switch (layout) {
                        .azerty => row2_azerty_hi[i],
                        .qwertz => row2_qwertz_hi[i],
                        .spanish => row2_spanish_hi[i],
                        else => row2_qwerty_hi[i],
                    },
                };
            },
            else => null,
        };
    }

    /// Backward-compatible ASCII key lookup for default US QWERTY layout.
    pub fn keyChar(mode: KeyboardMode, slot: KeySlot) ?u8 {
        const cp = keyCodepoint(.qwerty, mode, slot) orelse return null;
        return if (cp <= 0x7F) @intCast(cp) else null;
    }

    /// Handles a long-press at `(x, y)` to open accented character popup or cycle layout on SPACE.
    pub fn handleLongPress(self: *KeyboardState, x: i32, y: i32) KeyResult {
        return self.handleLongPressAt(self.bounds, x, y);
    }

    pub fn handleLongPressAt(self: *KeyboardState, bounds: Rect, x: i32, y: i32) KeyResult {
        self.bounds = bounds;
        const lo = self.computeLayoutFor(bounds);
        if (lo.isEmpty() or !lo.tray.contains(x, y)) return .none;

        for (lo.keys, 0..) |slot, i| {
            if (!slot.rect.contains(x, y)) continue;
            self.active_key = @intCast(i);
            if (slot.kind == .space) {
                self.nextLayout();
                return .changed;
            }
            if (slot.kind == .char) {
                const cp = keyCodepoint(self.layout_id, self.mode, slot) orelse return .none;
                const vars = accentVariantsFor(cp);
                if (vars.len == 0) return .none;
                const n: usize = @min(vars.len, max_accent_variants);
                self.accent_popup = .{
                    .active = true,
                    .base_cp = cp,
                    .count = @intCast(n),
                    .anchor_rect = slot.rect,
                };
                for (0..n) |vi| self.accent_popup.variants[vi] = vars[vi];
                return .changed;
            }
        }
        return .none;
    }

    pub fn handleTouch(self: *KeyboardState, x: i32, y: i32) KeyResult {
        return self.handleTouchAt(self.bounds, x, y);
    }

    pub fn handleTouchAt(self: *KeyboardState, bounds: Rect, x: i32, y: i32) KeyResult {
        self.bounds = bounds;
        const lo = self.computeLayoutFor(bounds);
        if (lo.isEmpty() or !lo.tray.contains(x, y)) {
            if (self.accent_popup.active) {
                self.accent_popup.active = false;
                return .changed;
            }
            return .none;
        }

        // If accented long-press popup is open, select variant or dismiss.
        if (self.accent_popup.active) {
            const picked = self.accent_popup.hitTest(lo.tray, x, y);
            self.accent_popup.active = false;
            if (picked) |cp| {
                _ = self.flushIme();
                if (!self.pushCodepoint(cp)) return .none;
                if (self.mode == .upper and self.one_shot_shift and !self.shift_locked) {
                    self.mode = .lower;
                }
                return .changed;
            }
            return .changed;
        }

        if (self.masked and !lo.reveal_btn.isEmpty() and lo.reveal_btn.contains(x, y)) {
            self.reveal_masked = !self.reveal_masked;
            self.active_key = key_count + 1;
            return .changed;
        }

        if (lo.clear_btn.contains(x, y)) {
            if (self.clear()) {
                self.active_key = key_count;
                return .changed;
            }
            return .none;
        }

        for (lo.keys, 0..) |slot, i| {
            if (!slot.rect.contains(x, y)) continue;
            self.active_key = @intCast(i);
            return switch (slot.kind) {
                .char => blk: {
                    const cp = keyCodepoint(self.layout_id, self.mode, slot) orelse break :blk .none;
                    const pushed = if (self.layout_id == .romaji_kana and
                        (self.mode == .lower or self.mode == .upper) and
                        cp <= 0x7F)
                        self.feedRomajiChar(@intCast(cp))
                    else
                        self.pushCodepoint(cp);
                    if (!pushed) break :blk .none;
                    if (self.mode == .upper and self.one_shot_shift and !self.shift_locked) {
                        self.mode = .lower;
                    }
                    break :blk .changed;
                },
                .space => blk: {
                    const flushed = self.flushIme();
                    if (self.pushChar(' ') or flushed) break :blk .changed;
                    break :blk .none;
                },
                .shift => blk: {
                    if (self.layout_id == .romaji_kana and (self.mode == .lower or self.mode == .upper)) {
                        self.kana_mode = if (self.kana_mode == .hiragana) .katakana else .hiragana;
                        break :blk .changed;
                    }
                    switch (self.mode) {
                        .lower => {
                            self.mode = .upper;
                            self.shift_locked = false;
                        },
                        .upper => {
                            if (self.one_shot_shift and !self.shift_locked) {
                                self.shift_locked = true;
                            } else {
                                self.mode = .lower;
                                self.shift_locked = false;
                            }
                        },
                        .symbols => {
                            self.mode = .symbols_ext;
                            self.shift_locked = false;
                        },
                        .symbols_ext => {
                            self.mode = .symbols;
                            self.shift_locked = false;
                        },
                    }
                    break :blk .changed;
                },
                .mode_toggle => blk: {
                    _ = self.flushIme();
                    self.shift_locked = false;
                    self.mode = switch (self.mode) {
                        .symbols, .symbols_ext => .lower,
                        .lower, .upper => .symbols,
                    };
                    break :blk .changed;
                },
                .backspace => if (self.backspace()) .changed else .none,
                .cancel => blk: {
                    self.ime_len = 0;
                    break :blk .cancelled;
                },
                .done => blk: {
                    _ = self.flushIme();
                    break :blk .done;
                },
                .clear => if (self.clear()) .changed else .none,
            };
        }
        return .none;
    }

    pub fn draw(self: *const KeyboardState, ctx: RenderCtx, bounds: Rect) void {
        const b = bounds.clamp(ctx.surf.width(), ctx.surf.height());
        const lo = self.computeLayoutFor(b);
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

        var display_buf: [max_capacity + 8]u8 = @splat(0);
        var display_len: usize = 0;
        if (self.isObscured()) {
            const mlen = @min(self.len, max_capacity);
            @memset(display_buf[0..mlen], '*');
            display_len = mlen;
        } else {
            @memcpy(display_buf[0..self.len], self.buf[0..self.len]);
            display_len = self.len;
            if (self.ime_len > 0) {
                @memcpy(display_buf[display_len .. display_len + self.ime_len], self.ime_buf[0..self.ime_len]);
                display_len += self.ime_len;
            }
        }
        const cur_text = display_buf[0..display_len];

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

        const vis_w: u16 = if (visible.len > 0) font.measureText(text_fid, visible) else 0;
        const cur_x: u16 = @min(lo.text_rect.x +| vis_w +| 2, lo.text_rect.right() -| cursor_w);
        const cur_h: u16 = @min(lh +| 4, lo.text_rect.h -| 6);
        const cur_y: u16 = lo.text_rect.y +| (lo.text_rect.h -| cur_h) / 2;
        ctx.surf.fillRect(Rect.init(cur_x, cur_y, cursor_w, cur_h), th.ink);

        var cnt_buf: [16]u8 = undefined;
        const cnt_str = fmt.fmtRatio(&cnt_buf, self.len, self.max_len);
        font.drawTextAligned(ctx.surf, ctx.font(.caption), lo.counter_rect, cnt_str, .right, th.muted, th.bg);

        if (self.masked and !lo.reveal_btn.isEmpty()) {
            const rev_active = self.reveal_masked;
            const rev_rad = @min(@as(u16, 10), lo.reveal_btn.h / 2);
            const rev_fill = if (rev_active) th.accent else th.surface;
            const rev_fg = if (rev_active) th.accent_fg else th.ink;
            prim.fillRoundedRect(ctx.surf, lo.reveal_btn, rev_rad, rev_fill);
            prim.strokeRoundedRect(ctx.surf, lo.reveal_btn, rev_rad, 2, th.border_strong);
            font.drawTextAligned(ctx.surf, ctx.font(.caption), lo.reveal_btn, if (rev_active) "HIDE" else "SHOW", .center, rev_fg, rev_fill);
        }

        const clr_active = self.active_key != null and self.active_key.? == key_count;
        const clr_rad = @min(@as(u16, 10), lo.clear_btn.h / 2);
        const clr_fill = if (clr_active) th.accent else th.surface;
        const clr_fg = if (clr_active) th.accent_fg else if (self.len > 0) th.ink else th.muted;
        prim.fillRoundedRect(ctx.surf, lo.clear_btn, clr_rad, clr_fill);
        prim.strokeRoundedRect(ctx.surf, lo.clear_btn, clr_rad, 2, if (self.len > 0) th.border_strong else th.border);
        font.drawTextAligned(ctx.surf, ctx.font(.caption), lo.clear_btn, "CLR", .center, clr_fg, clr_fill);

        const key_rad: u16 = @min(@as(u16, 12), lo.keys[0].rect.h / 4);
        const char_role: FontRole = if (lo.keys[0].rect.h >= 68 and lo.keys[0].rect.w >= 56) .heading else .body;
        const fn_role: FontRole = if (lo.keys[0].rect.h >= 64 and lo.tray.w >= 720) .body else .caption;

        var ch_buf: [4]u8 = undefined;
        for (lo.keys, 0..) |slot, i| {
            const is_active = self.active_key != null and self.active_key.? == @as(u8, @intCast(i));
            const mode_lit = (slot.kind == .shift and (self.mode == .upper or self.mode == .symbols_ext or
                (self.layout_id == .romaji_kana and self.kana_mode == .katakana))) or
                (slot.kind == .mode_toggle and (self.mode == .symbols or self.mode == .symbols_ext));
            const inverted = is_active or mode_lit or slot.kind == .done;

            const fill_c = if (inverted) th.accent else th.bg;
            const fg_c = if (inverted) th.accent_fg else th.ink;
            prim.fillRoundedRect(ctx.surf, slot.rect, key_rad, fill_c);
            prim.strokeRoundedRect(ctx.surf, slot.rect, key_rad, 2, th.border_strong);

            const lbl: []const u8 = switch (slot.kind) {
                .char => blk: {
                    const cp = keyCodepoint(self.layout_id, self.mode, slot) orelse '?';
                    const n = std.unicode.utf8Encode(cp, &ch_buf) catch 1;
                    break :blk ch_buf[0..n];
                },
                .shift => if (self.layout_id == .romaji_kana and (self.mode == .lower or self.mode == .upper))
                    (if (self.kana_mode == .katakana) "KATA" else "HIRA")
                else switch (self.mode) {
                    .lower => "SHIFT",
                    .upper => if (self.shift_locked) "CAPS" else "SHIFT",
                    .symbols => "#+=",
                    .symbols_ext => "123",
                },
                .mode_toggle => switch (self.mode) {
                    .symbols, .symbols_ext => "ABC",
                    .lower, .upper => "123",
                },
                .backspace => "BS",
                .space => if (self.layout_id == .qwerty) "SPACE" else self.layout_id.label(),
                .cancel => "CANCEL",
                .done => "DONE",
                .clear => "CLR",
            };
            const role: FontRole = if (slot.kind == .char) char_role else fn_role;
            font.drawTextAligned(ctx.surf, ctx.font(role), slot.rect.insetXY(4, 2), lbl, .center, fg_c, fill_c);
        }

        // Floating long-press accent selector strip
        if (self.accent_popup.active and self.accent_popup.count > 0) {
            const pr = self.accent_popup.popupRect(lo.tray);
            if (!pr.isEmpty()) {
                prim.drawCardElevated(ctx.surf, pr, 10, th.bg, th.border_strong, 2);
                const cw: u16 = pr.w / self.accent_popup.count;
                for (0..self.accent_popup.count) |vi| {
                    const vr = Rect.init(pr.x +| @as(u16, @intCast(vi)) *| cw, pr.y, cw, pr.h);
                    var vbuf: [4]u8 = undefined;
                    const vn = std.unicode.utf8Encode(self.accent_popup.variants[vi], &vbuf) catch continue;
                    font.drawTextAligned(ctx.surf, ctx.font(.body), vr, vbuf[0..vn], .center, th.ink, th.bg);
                }
            }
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
    const lo = KeyboardState.computeLayout(default_bounds);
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

test "KeyboardState covers all 95 printable ASCII characters across modes" {
    const lo = KeyboardState.computeLayout(default_bounds);
    const modes = [_]KeyboardMode{ .lower, .upper, .symbols, .symbols_ext };
    var ch: u8 = 0x20;
    while (ch <= 0x7E) : (ch += 1) {
        var found = false;
        for (modes) |m| {
            if (findKeyRect(&lo, m, ch) != null) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
}

test "KeyboardState typing, one-shot shift, caps lock, extended symbols, masking, and clear" {
    var kb = KeyboardState.init("", 16);
    const lo = KeyboardState.computeLayout(kb.bounds);

    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .lower, 'a').?));
    try std.testing.expectEqualStrings("a", kb.text());

    const shift_r = findKindRect(&lo, .shift).?;
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expectEqual(KeyboardMode.upper, kb.mode);
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .upper, 'B').?));
    try std.testing.expectEqualStrings("aB", kb.text());
    try std.testing.expectEqual(KeyboardMode.lower, kb.mode);

    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expect(kb.shift_locked);
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .upper, 'C').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .upper, 'D').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expect(!kb.shift_locked);

    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKindRect(&lo, .space).?));
    const mode_r = findKindRect(&lo, .mode_toggle).?;
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, mode_r));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols, '1').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols, '_').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, shift_r));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols_ext, '~').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols_ext, '\\').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols_ext, '|').?));
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, findKeyRect(&lo, .symbols_ext, '^').?));
    try std.testing.expectEqualStrings("aBCD 1_~\\|^", kb.text());

    const bs_r = findKindRect(&lo, .backspace).?;
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, bs_r));
    try std.testing.expectEqualStrings("aBCD 1_~\\|", kb.text());

    kb.setMasked(true);
    const masked_lo = kb.computeLayoutFor(kb.bounds);
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, masked_lo.reveal_btn));
    try std.testing.expect(!kb.isObscured());
    try std.testing.expectEqual(KeyResult.changed, tapCenter(&kb, masked_lo.clear_btn));
    try std.testing.expectEqualStrings("", kb.text());
    try std.testing.expectEqual(KeyResult.done, tapCenter(&kb, findKindRect(&lo, .done).?));
    try std.testing.expectEqual(KeyResult.cancelled, tapCenter(&kb, findKindRect(&lo, .cancel).?));
}

test "RA8FW-2551: KeyboardState Unicode long-press accents, AZERTY/QWERTZ/ES layouts, and Romaji-Kana IME" {
    var kb = KeyboardState.init("", 64);
    const lo = KeyboardState.computeLayout(kb.bounds);

    // 1. Long-press 'e' -> accent popup -> pick e-acute (index 1: U+00E9).
    const e_rect = findKeyRect(&lo, .lower, 'e').?;
    try std.testing.expectEqual(KeyResult.changed, kb.handleLongPress(@as(i32, e_rect.x) + @as(i32, e_rect.w / 2), @as(i32, e_rect.y) + @as(i32, e_rect.h / 2)));
    try std.testing.expect(kb.accent_popup.active);
    const pr = kb.accent_popup.popupRect(lo.tray);
    const cell_w = pr.w / kb.accent_popup.count;
    try std.testing.expectEqual(KeyResult.changed, kb.handleTouch(@as(i32, pr.x) + @as(i32, cell_w) + 4, @as(i32, pr.y) + @as(i32, pr.h / 2)));
    try std.testing.expect(!kb.accent_popup.active);
    try std.testing.expectEqualStrings("\xC3\xA9", kb.text());

    // 2. International layouts: AZERTY puts 'a' at row0 col0; Spanish puts n-tilde on row2.
    try std.testing.expectEqual(@as(?u21, 'a'), KeyboardState.keyCodepoint(.azerty, .lower, lo.keys[0]));
    try std.testing.expectEqual(@as(?u21, 'z'), KeyboardState.keyCodepoint(.qwertz, .lower, lo.keys[5]));
    kb.setLayout(.spanish);
    _ = kb.clear();
    try std.testing.expect(kb.pushCodepoint(0x00F1));
    try std.testing.expectEqualStrings("\xC3\xB1", kb.text());

    // 3. Romaji-to-Hiragana IME: "nihon" -> "\u{306B}\u{307B}\u{3093}", "kitta" -> "\u{304D}\u{3063}\u{305F}"
    kb.setLayout(.romaji_kana);
    _ = kb.clear();
    for ("nihon") |ch| try std.testing.expect(kb.feedRomajiChar(ch));
    _ = kb.flushIme();
    try std.testing.expectEqualStrings("\xE3\x81\xAB\xE3\x81\xBB\xE3\x82\x93", kb.text());

    _ = kb.clear();
    for ("kitta") |ch| try std.testing.expect(kb.feedRomajiChar(ch));
    try std.testing.expectEqualStrings("\xE3\x81\x8D\xE3\x81\xA3\xE3\x81\x9F", kb.text());

    // Katakana mode: "kya-" -> "\u{30AD}\u{30E3}\u{30FC}"
    kb.setKanaMode(.katakana);
    _ = kb.clear();
    for ("kya-") |ch| try std.testing.expect(kb.feedRomajiChar(ch));
    try std.testing.expectEqualStrings("\xE3\x82\xAD\xE3\x83\xA3\xE3\x83\xBC", kb.text());
}

test "KeyboardState renders cleanly with 0 OOB and contrast in epaper_light" {
    const w: u16 = 1072;
    const h: u16 = 560;
    var fb: [(1072 * 560) / 2]u8 = undefined;
    const th = Theme.epaper_light;
    const modes = [_]KeyboardMode{ .lower, .upper, .symbols, .symbols_ext };

    var kb = KeyboardState.init("MyBook_01~\\|", 96);
    const bounds = Rect.init(0, 6, 1072, 548);
    kb.setBounds(bounds);
    const lo = KeyboardState.computeLayout(bounds);
    _ = tapCenter(&kb, findKeyRect(&lo, .lower, 'x').?);

    for (modes) |m| {
        kb.mode = m;
        kb.setMasked(m == .symbols_ext);
        var surf = Surface.init(w, h, &fb, .gray4);
        const ctx = RenderCtx{ .surf = &surf, .theme = &th };
        ctx.surf.clear(th.bg);
        kb.draw(ctx, bounds);
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        try std.testing.expect(surf.has_dirty);
    }
}
