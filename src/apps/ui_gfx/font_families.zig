//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Distinct reading font families (`Serif`, `Sans`, `Mono`, `OpenDyslexic`,
//! `CJK Mincho`, `CJK Gothic`, `Custom Primary`) keyed by a 3-bit `family_id`
//! in `CacheKey.flags` (`RA8FW-2531`, `RA8FW-2551`, `RA8FW-2557`).
//!
//! Provides:
//! - Optional SD font pack slots per family + availability/badge query API so
//!   `ReaderSettings` clearly distinguishes installed SD packs from built-in styles.
//! - Distinct built-in optical geometry, East Asian Width monospace cell metrics,
//!   and bitmap shaping per family so selecting OpenDyslexic/Sans/Mono/Mincho
//!   never produces identical pixels to Literata Serif even without SD packs.

const std = @import("std");
const ttf_fallback = @import("ttf_fallback.zig");
const bidi_shape = @import("bidi_shape.zig");

/// 3-bit font family identifier stored in `CacheKey.flags` bits `1..3`.
/// Ordinal values `0..4` match `reader.settings.FontFamily` 1-to-1.
pub const FontFamilyId = enum(u3) {
    serif = 0,
    sans = 1,
    mono = 2,
    dyslexic = 3,
    cjk_mincho = 4,
    cjk_gothic = 5,
    custom_primary = 6,
    reserved = 7,

    pub fn fromSettingsOrdinal(ord: u8) FontFamilyId {
        return switch (ord) {
            0 => .serif,
            1 => .sans,
            2 => .mono,
            3 => .dyslexic,
            4 => .cjk_mincho,
            5 => .cjk_gothic,
            6 => .custom_primary,
            else => .serif,
        };
    }

    pub fn label(self: FontFamilyId) []const u8 {
        return switch (self) {
            .serif => "Serif",
            .sans => "Sans",
            .mono => "Mono",
            .dyslexic => "OpenDyslexic",
            .cjk_mincho => "Mincho",
            .cjk_gothic => "Gothic",
            .custom_primary => "Custom",
            .reserved => "Serif",
        };
    }

    pub fn sdPathHint(self: FontFamilyId) []const u8 {
        return switch (self) {
            .serif => "/FONTS/SERIF.TTF",
            .sans => ttf_fallback.default_sans_path,
            .mono => ttf_fallback.default_mono_path,
            .dyslexic => ttf_fallback.default_dyslexic_path,
            .cjk_mincho => ttf_fallback.default_cjk_mincho_path,
            .cjk_gothic => ttf_fallback.default_cjk_gothic_path,
            .custom_primary => ttf_fallback.default_sd_dir,
            .reserved => ttf_fallback.default_sd_path,
        };
    }
};

pub const FamilyAvailability = struct {
    installed_sd_font: bool,
    has_distinct_builtin: bool,
    badge_label: []const u8,
};

pub const FamilyOpticalProfile = struct {
    scale_x: f32,
    scale_y: f32,
    extra_tracking_px: i16,
    word_space_mul_num: u16,
    word_space_mul_den: u16,
    line_height_pct: u16,
};

pub fn opticalProfile(family: FontFamilyId) FamilyOpticalProfile {
    return switch (family) {
        .serif, .reserved => .{
            .scale_x = 1.00,
            .scale_y = 1.00,
            .extra_tracking_px = 0,
            .word_space_mul_num = 1,
            .word_space_mul_den = 1,
            .line_height_pct = 100,
        },
        .sans => .{
            .scale_x = 1.02,
            .scale_y = 0.98,
            .extra_tracking_px = 0,
            .word_space_mul_num = 1,
            .word_space_mul_den = 1,
            .line_height_pct = 100,
        },
        .mono => .{
            .scale_x = 0.96,
            .scale_y = 0.98,
            .extra_tracking_px = 0,
            .word_space_mul_num = 1,
            .word_space_mul_den = 1,
            .line_height_pct = 104,
        },
        .dyslexic => .{
            // OpenDyslexic-inspired wider tracking, clearer word separation, taller x-height feel.
            .scale_x = 1.06,
            .scale_y = 1.04,
            .extra_tracking_px = 2,
            .word_space_mul_num = 4,
            .word_space_mul_den = 3,
            .line_height_pct = 112,
        },
        .cjk_mincho => .{
            .scale_x = 0.98,
            .scale_y = 1.02,
            .extra_tracking_px = 1,
            .word_space_mul_num = 1,
            .word_space_mul_den = 1,
            .line_height_pct = 108,
        },
        .cjk_gothic => .{
            .scale_x = 1.00,
            .scale_y = 1.00,
            .extra_tracking_px = 0,
            .word_space_mul_num = 1,
            .word_space_mul_den = 1,
            .line_height_pct = 106,
        },
        .custom_primary => .{
            .scale_x = 1.00,
            .scale_y = 1.00,
            .extra_tracking_px = 0,
            .word_space_mul_num = 1,
            .word_space_mul_den = 1,
            .line_height_pct = 100,
        },
    };
}

/// Computes exact East Asian Width monospace advance in pixels (`RA8FW-2551`).
/// Combining marks/isolates advance 0; Latin/narrow advance 1 cell; CJK/Kana/Hangul/
/// Fullwidth/Ext B+ advance 2 full cells so wide characters never clip or overlap.
pub fn monoAdvancePx(px_h: u8, bold: bool, cp: u21) u16 {
    const eaw = bidi_shape.eastAsianWidth(cp);
    if (eaw == .zero) return 0;
    const cell: u16 = @max(@as(u16, @intFromFloat(@round(@as(f32, @floatFromInt(px_h)) * 0.62))), 4);
    const base: u16 = if (eaw == .wide) cell * 2 else cell;
    return base + @as(u16, @intFromBool(bold));
}

/// Computes final horizontal advance for `family` given base TTF advance `raw_adv`.
pub fn adjustAdvancePx(family: FontFamilyId, px_h: u8, bold: bool, cp: u21, raw_adv: u16, using_sd_family_face: bool) u16 {
    if (bidi_shape.isCombiningMark(cp) or bidi_shape.isInvisibleFormat(cp)) return 0;
    if (family == .mono and !using_sd_family_face) {
        return monoAdvancePx(px_h, bold, cp);
    }
    if (family == .mono and using_sd_family_face) {
        // Even with an SD mono face, enforce East Asian Width >= 2 cells for wide CJK glyphs.
        const eaw = bidi_shape.eastAsianWidth(cp);
        if (eaw == .wide) {
            const min_wide = monoAdvancePx(px_h, bold, cp);
            return @max(raw_adv, min_wide);
        }
        return raw_adv;
    }
    if (using_sd_family_face) return raw_adv;

    const prof = opticalProfile(family);
    var adv: i32 = @intCast(raw_adv);
    if (cp == ' ') {
        adv = @divTrunc(adv * @as(i32, prof.word_space_mul_num), @as(i32, prof.word_space_mul_den));
    } else if (adv > 0) {
        adv += prof.extra_tracking_px;
    }
    return @intCast(std.math.clamp(adv, if (raw_adv > 0) @as(i32, 1) else 0, 512));
}

/// Applies built-in optical bitmap shaping when an optional SD font pack is not mounted
/// so every `FontFamilyId` renders visually distinct glyphs (`RA8FW-2531`).
pub fn applyBuiltinFamilyTransform(
    family: FontFamilyId,
    gray: []u8,
    w: usize,
    h: usize,
    using_sd_family_face: bool,
) void {
    if (using_sd_family_face or w < 2 or h < 3) return;
    switch (family) {
        .serif, .custom_primary, .reserved => {},
        .dyslexic => {
            // Heavy bottom-weighted stems (bottom 42% of glyph) + subtle horizontal anchor
            // matching OpenDyslexic's weighted-bottom anti-flip visual cue.
            const heavy_start: usize = (h * 58) / 100;
            var ry: usize = heavy_start;
            while (ry < h) : (ry += 1) {
                const row = gray[ry * w .. ry * w + w];
                var rx: usize = w - 1;
                while (rx > 0) : (rx -= 1) {
                    const prev = row[rx - 1];
                    const cur = row[rx];
                    const boosted: u8 = @intCast(@min(@as(u16, @max(cur, prev)) + (@as(u16, cur) >> 2), 255));
                    row[rx] = boosted;
                }
                if (ry > heavy_start) {
                    const above = gray[(ry - 1) * w .. (ry - 1) * w + w];
                    for (0..w) |rx2| {
                        row[rx2] = @max(row[rx2], above[rx2] >> 1);
                    }
                }
            }
        },
        .sans => {
            // Trim delicate horizontal serif feet on top/bottom rows and equalize vertical stems.
            const top_band = @min(@as(usize, 2), h / 4);
            const bot_start = h -| @min(@as(usize, 2), h / 4);
            for (0..h) |ry| {
                const row = gray[ry * w .. ry * w + w];
                const in_cap_or_base = (ry < top_band or ry >= bot_start);
                if (in_cap_or_base) {
                    for (0..w) |rx| {
                        const left_nz = rx > 0 and row[rx - 1] > 96;
                        const right_nz = rx + 1 < w and row[rx + 1] > 96;
                        // Dampen isolated thin serif tips without hurting main stems.
                        if (!left_nz or !right_nz) {
                            row[rx] = @intCast((@as(u16, row[rx]) * 3) >> 2);
                        }
                    }
                } else {
                    for (0..w) |rx| {
                        if (row[rx] > 64) {
                            row[rx] = @intCast(@min(@as(u16, row[rx]) + 20, 255));
                        }
                    }
                }
            }
        },
        .mono => {
            // Crisp uniform-stroke monospace contrast enhancement.
            for (gray[0 .. w * h]) |*px| {
                if (px.* >= 96) {
                    px.* = @intCast(@min(@as(u16, px.*) + 28, 255));
                } else if (px.* < 48) {
                    px.* = 0;
                }
            }
        },
        .cjk_mincho => {
            // Mincho / Song contrast: crisp thin horizontals, slightly emphasized vertical strokes.
            for (0..h) |ry| {
                const row = gray[ry * w .. ry * w + w];
                const has_above = ry > 0;
                const has_below = ry + 1 < h;
                for (0..w) |rx| {
                    if (row[rx] == 0) continue;
                    const up = if (has_above) gray[(ry - 1) * w + rx] else 0;
                    const dn = if (has_below) gray[(ry + 1) * w + rx] else 0;
                    if (up > 100 and dn > 100) {
                        row[rx] = @intCast(@min(@as(u16, row[rx]) + 32, 255));
                    } else if (up < 40 and dn < 40) {
                        row[rx] = @intCast((@as(u16, row[rx]) * 3) >> 2);
                    }
                }
            }
        },
        .cjk_gothic => {
            // Gothic / Hei uniform boldish stroke presence.
            for (gray[0 .. w * h]) |*px| {
                if (px.* >= 64) {
                    px.* = @intCast(@min(@as(u16, px.*) + 36, 255));
                }
            }
        },
    }
}

fn noopPost(_: []u8, _: usize, _: usize) void {}
fn sansPost(g: []u8, w: usize, h: usize) void {
    applyBuiltinFamilyTransform(.sans, g, w, h, false);
}
fn monoPost(g: []u8, w: usize, h: usize) void {
    applyBuiltinFamilyTransform(.mono, g, w, h, false);
}
fn dyslexicPost(g: []u8, w: usize, h: usize) void {
    applyBuiltinFamilyTransform(.dyslexic, g, w, h, false);
}
fn minchoPost(g: []u8, w: usize, h: usize) void {
    applyBuiltinFamilyTransform(.cjk_mincho, g, w, h, false);
}
fn gothicPost(g: []u8, w: usize, h: usize) void {
    applyBuiltinFamilyTransform(.cjk_gothic, g, w, h, false);
}

pub fn postFnFor(family: FontFamilyId, using_sd_family_face: bool) *const fn ([]u8, usize, usize) void {
    if (using_sd_family_face) return &noopPost;
    return switch (family) {
        .sans => &sansPost,
        .mono => &monoPost,
        .dyslexic => &dyslexicPost,
        .cjk_mincho => &minchoPost,
        .cjk_gothic => &gothicPost,
        else => &noopPost,
    };
}

/// Optional SD-mounted family font table (indexed by `@intFromEnum(FontFamilyId)`).
pub const FamilyRegistry = struct {
    slots: [8]?*const ttf_fallback.FallbackFont = @splat(null),

    pub fn attach(self: *FamilyRegistry, family: FontFamilyId, fb: *const ttf_fallback.FallbackFont) void {
        self.slots[@backingInt(family)] = fb;
    }

    pub fn detach(self: *FamilyRegistry, family: FontFamilyId) void {
        self.slots[@backingInt(family)] = null;
    }

    pub fn detachAll(self: *FamilyRegistry) void {
        @memset(&self.slots, null);
    }

    pub fn get(self: *const FamilyRegistry, family: FontFamilyId) ?*const ttf_fallback.FallbackFont {
        const fb = self.slots[@backingInt(family)] orelse return null;
        return if (fb.isMounted()) fb else null;
    }

    pub fn isSdInstalled(self: *const FamilyRegistry, family: FontFamilyId) bool {
        return self.get(family) != null;
    }

    pub fn availability(self: *const FamilyRegistry, family: FontFamilyId) FamilyAvailability {
        const installed = self.isSdInstalled(family);
        if (installed) {
            return .{
                .installed_sd_font = true,
                .has_distinct_builtin = true,
                .badge_label = family.label(),
            };
        }
        return switch (family) {
            .serif, .reserved => .{
                .installed_sd_font = true,
                .has_distinct_builtin = true,
                .badge_label = "Serif",
            },
            .sans => .{
                .installed_sd_font = false,
                .has_distinct_builtin = true,
                .badge_label = "Sans",
            },
            .mono => .{
                .installed_sd_font = false,
                .has_distinct_builtin = true,
                .badge_label = "Mono",
            },
            .dyslexic => .{
                .installed_sd_font = false,
                .has_distinct_builtin = true,
                .badge_label = "OpenDyslexic (install on SD)",
            },
            .cjk_mincho => .{
                .installed_sd_font = false,
                .has_distinct_builtin = true,
                .badge_label = "Mincho (install on SD)",
            },
            .cjk_gothic => .{
                .installed_sd_font = false,
                .has_distinct_builtin = true,
                .badge_label = "Gothic (install on SD)",
            },
            .custom_primary => .{
                .installed_sd_font = false,
                .has_distinct_builtin = false,
                .badge_label = "Custom (install on SD)",
            },
        };
    }
};

/// Accented character variants for international keyboard long-press popups (`RA8FW-2551`).
pub fn accentVariantsFor(cp: u21) []const u21 {
    return switch (cp) {
        'a' => &.{ 0x00E0, 0x00E1, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x0101 },
        'A' => &.{ 0x00C0, 0x00C1, 0x00C2, 0x00C4, 0x00C3, 0x00C5, 0x0100 },
        'e' => &.{ 0x00E8, 0x00E9, 0x00EA, 0x00EB, 0x0113 },
        'E' => &.{ 0x00C8, 0x00C9, 0x00CA, 0x00CB, 0x0112 },
        'i' => &.{ 0x00EC, 0x00ED, 0x00EE, 0x00EF, 0x012B },
        'I' => &.{ 0x00CC, 0x00CD, 0x00CE, 0x00CF, 0x012A },
        'o' => &.{ 0x00F2, 0x00F3, 0x00F4, 0x00F6, 0x00F5, 0x00F8, 0x014D },
        'O' => &.{ 0x00D2, 0x00D3, 0x00D4, 0x00D6, 0x00D5, 0x00D8, 0x014C },
        'u' => &.{ 0x00F9, 0x00FA, 0x00FB, 0x00FC, 0x016B },
        'U' => &.{ 0x00D9, 0x00DA, 0x00DB, 0x00DC, 0x016A },
        'c' => &.{ 0x00E7, 0x0107, 0x010D },
        'C' => &.{ 0x00C7, 0x0106, 0x010C },
        'n' => &.{ 0x00F1, 0x0144 },
        'N' => &.{ 0x00D1, 0x0143 },
        's' => &.{ 0x00DF, 0x015B, 0x0161 },
        'S' => &.{ 0x015A, 0x0160 },
        'y' => &.{ 0x00FD, 0x00FF },
        'Y' => &.{ 0x00DD, 0x0178 },
        'z' => &.{ 0x017A, 0x017C, 0x017E },
        'Z' => &.{ 0x0179, 0x017B, 0x017D },
        'l' => &.{0x0142},
        'L' => &.{0x0141},
        'g' => &.{0x011F},
        'G' => &.{0x011E},
        else => &.{},
    };
}

const RomajiEntry = struct { romaji: []const u8, hira: []const u8 };

const romaji_table = [_]RomajiEntry{
    .{ .romaji = "shi", .hira = "\xE3\x81\x97" },
    .{ .romaji = "chi", .hira = "\xE3\x81\xA1" },
    .{ .romaji = "tsu", .hira = "\xE3\x81\xA4" },
    .{ .romaji = "kya", .hira = "\xE3\x81\x8D\xE3\x82\x83" },
    .{ .romaji = "kyu", .hira = "\xE3\x81\x8D\xE3\x82\x85" },
    .{ .romaji = "kyo", .hira = "\xE3\x81\x8D\xE3\x82\x87" },
    .{ .romaji = "sha", .hira = "\xE3\x81\x97\xE3\x82\x83" },
    .{ .romaji = "shu", .hira = "\xE3\x81\x97\xE3\x82\x85" },
    .{ .romaji = "sho", .hira = "\xE3\x81\x97\xE3\x82\x87" },
    .{ .romaji = "cha", .hira = "\xE3\x81\xA1\xE3\x82\x83" },
    .{ .romaji = "chu", .hira = "\xE3\x81\xA1\xE3\x82\x85" },
    .{ .romaji = "cho", .hira = "\xE3\x81\xA1\xE3\x82\x87" },
    .{ .romaji = "nya", .hira = "\xE3\x81\xAB\xE3\x82\x83" },
    .{ .romaji = "nyu", .hira = "\xE3\x81\xAB\xE3\x82\x85" },
    .{ .romaji = "nyo", .hira = "\xE3\x81\xAB\xE3\x82\x87" },
    .{ .romaji = "hya", .hira = "\xE3\x81\xB2\xE3\x82\x83" },
    .{ .romaji = "hyu", .hira = "\xE3\x81\xB2\xE3\x82\x85" },
    .{ .romaji = "hyo", .hira = "\xE3\x81\xB2\xE3\x82\x87" },
    .{ .romaji = "mya", .hira = "\xE3\x81\xBF\xE3\x82\x83" },
    .{ .romaji = "myu", .hira = "\xE3\x81\xBF\xE3\x82\x85" },
    .{ .romaji = "myo", .hira = "\xE3\x81\xBF\xE3\x82\x87" },
    .{ .romaji = "rya", .hira = "\xE3\x82\x8A\xE3\x82\x83" },
    .{ .romaji = "ryu", .hira = "\xE3\x82\x8A\xE3\x82\x85" },
    .{ .romaji = "ryo", .hira = "\xE3\x82\x8A\xE3\x82\x87" },
    .{ .romaji = "gya", .hira = "\xE3\x81\x8E\xE3\x82\x83" },
    .{ .romaji = "gyu", .hira = "\xE3\x81\x8E\xE3\x82\x85" },
    .{ .romaji = "gyo", .hira = "\xE3\x81\x8E\xE3\x82\x87" },
    .{ .romaji = "bya", .hira = "\xE3\x81\xB3\xE3\x82\x83" },
    .{ .romaji = "byu", .hira = "\xE3\x81\xB3\xE3\x82\x85" },
    .{ .romaji = "byo", .hira = "\xE3\x81\xB3\xE3\x82\x87" },
    .{ .romaji = "pya", .hira = "\xE3\x81\xB4\xE3\x82\x83" },
    .{ .romaji = "pyu", .hira = "\xE3\x81\xB4\xE3\x82\x85" },
    .{ .romaji = "pyo", .hira = "\xE3\x81\xB4\xE3\x82\x87" },
    .{ .romaji = "jya", .hira = "\xE3\x81\x98\xE3\x82\x83" },
    .{ .romaji = "jyu", .hira = "\xE3\x81\x98\xE3\x82\x85" },
    .{ .romaji = "jyo", .hira = "\xE3\x81\x98\xE3\x82\x87" },
    .{ .romaji = "ka", .hira = "\xE3\x81\x8B" },
    .{ .romaji = "ki", .hira = "\xE3\x81\x8D" },
    .{ .romaji = "ku", .hira = "\xE3\x81\x8F" },
    .{ .romaji = "ke", .hira = "\xE3\x81\x91" },
    .{ .romaji = "ko", .hira = "\xE3\x81\x93" },
    .{ .romaji = "sa", .hira = "\xE3\x81\x95" },
    .{ .romaji = "si", .hira = "\xE3\x81\x97" },
    .{ .romaji = "su", .hira = "\xE3\x81\x99" },
    .{ .romaji = "se", .hira = "\xE3\x81\x9B" },
    .{ .romaji = "so", .hira = "\xE3\x81\x9D" },
    .{ .romaji = "ta", .hira = "\xE3\x81\x9F" },
    .{ .romaji = "ti", .hira = "\xE3\x81\xA1" },
    .{ .romaji = "tu", .hira = "\xE3\x81\xA4" },
    .{ .romaji = "te", .hira = "\xE3\x81\xA6" },
    .{ .romaji = "to", .hira = "\xE3\x81\xA8" },
    .{ .romaji = "na", .hira = "\xE3\x81\xAA" },
    .{ .romaji = "ni", .hira = "\xE3\x81\xAB" },
    .{ .romaji = "nu", .hira = "\xE3\x81\xAC" },
    .{ .romaji = "ne", .hira = "\xE3\x81\xAD" },
    .{ .romaji = "no", .hira = "\xE3\x81\xAE" },
    .{ .romaji = "ha", .hira = "\xE3\x81\xAF" },
    .{ .romaji = "hi", .hira = "\xE3\x81\xB2" },
    .{ .romaji = "fu", .hira = "\xE3\x81\xB5" },
    .{ .romaji = "hu", .hira = "\xE3\x81\xB5" },
    .{ .romaji = "he", .hira = "\xE3\x81\xB8" },
    .{ .romaji = "ho", .hira = "\xE3\x81\xBB" },
    .{ .romaji = "ma", .hira = "\xE3\x81\xBE" },
    .{ .romaji = "mi", .hira = "\xE3\x81\xBF" },
    .{ .romaji = "mu", .hira = "\xE3\x82\x80" },
    .{ .romaji = "me", .hira = "\xE3\x82\x81" },
    .{ .romaji = "mo", .hira = "\xE3\x82\x82" },
    .{ .romaji = "ya", .hira = "\xE3\x82\x84" },
    .{ .romaji = "yu", .hira = "\xE3\x82\x86" },
    .{ .romaji = "yo", .hira = "\xE3\x82\x88" },
    .{ .romaji = "ra", .hira = "\xE3\x82\x89" },
    .{ .romaji = "ri", .hira = "\xE3\x82\x8A" },
    .{ .romaji = "ru", .hira = "\xE3\x82\x8B" },
    .{ .romaji = "re", .hira = "\xE3\x82\x8C" },
    .{ .romaji = "ro", .hira = "\xE3\x82\x8D" },
    .{ .romaji = "wa", .hira = "\xE3\x82\x8F" },
    .{ .romaji = "wo", .hira = "\xE3\x82\x92" },
    .{ .romaji = "nn", .hira = "\xE3\x82\x93" },
    .{ .romaji = "ga", .hira = "\xE3\x81\x8C" },
    .{ .romaji = "gi", .hira = "\xE3\x81\x8E" },
    .{ .romaji = "gu", .hira = "\xE3\x81\x90" },
    .{ .romaji = "ge", .hira = "\xE3\x81\x92" },
    .{ .romaji = "go", .hira = "\xE3\x81\x94" },
    .{ .romaji = "za", .hira = "\xE3\x81\x96" },
    .{ .romaji = "ji", .hira = "\xE3\x81\x98" },
    .{ .romaji = "zi", .hira = "\xE3\x81\x98" },
    .{ .romaji = "zu", .hira = "\xE3\x81\x9A" },
    .{ .romaji = "ze", .hira = "\xE3\x81\x9C" },
    .{ .romaji = "zo", .hira = "\xE3\x81\x9E" },
    .{ .romaji = "da", .hira = "\xE3\x81\xA0" },
    .{ .romaji = "di", .hira = "\xE3\x81\xA2" },
    .{ .romaji = "du", .hira = "\xE3\x81\xA5" },
    .{ .romaji = "de", .hira = "\xE3\x81\xA7" },
    .{ .romaji = "do", .hira = "\xE3\x81\xA9" },
    .{ .romaji = "ba", .hira = "\xE3\x81\xB0" },
    .{ .romaji = "bi", .hira = "\xE3\x81\xB3" },
    .{ .romaji = "bu", .hira = "\xE3\x81\xB6" },
    .{ .romaji = "be", .hira = "\xE3\x81\xB9" },
    .{ .romaji = "bo", .hira = "\xE3\x81\xBC" },
    .{ .romaji = "pa", .hira = "\xE3\x81\xB1" },
    .{ .romaji = "pi", .hira = "\xE3\x81\xB4" },
    .{ .romaji = "pu", .hira = "\xE3\x81\xB7" },
    .{ .romaji = "pe", .hira = "\xE3\x81\xBA" },
    .{ .romaji = "po", .hira = "\xE3\x81\xBD" },
    .{ .romaji = "ja", .hira = "\xE3\x81\x98\xE3\x82\x83" },
    .{ .romaji = "ju", .hira = "\xE3\x81\x98\xE3\x82\x85" },
    .{ .romaji = "jo", .hira = "\xE3\x81\x98\xE3\x82\x87" },
    .{ .romaji = "a", .hira = "\xE3\x81\x82" },
    .{ .romaji = "i", .hira = "\xE3\x81\x84" },
    .{ .romaji = "u", .hira = "\xE3\x81\x86" },
    .{ .romaji = "e", .hira = "\xE3\x81\x88" },
    .{ .romaji = "o", .hira = "\xE3\x81\x8A" },
    .{ .romaji = "-", .hira = "\xE3\x83\xBC" },
};

pub fn lookupRomaji(s: []const u8) ?[]const u8 {
    for (romaji_table) |e| {
        if (std.mem.eql(u8, e.romaji, s)) return e.hira;
    }
    return null;
}

pub fn isRomajiPrefix(s: []const u8) bool {
    for (romaji_table) |e| {
        if (e.romaji.len > s.len and std.mem.startsWith(u8, e.romaji, s)) return true;
    }
    return false;
}

test "font_families reports SD pack availability badges and East Asian Width mono metrics" {
    var reg = FamilyRegistry{};
    const dys_before = reg.availability(.dyslexic);
    try std.testing.expect(!dys_before.installed_sd_font);
    try std.testing.expect(dys_before.has_distinct_builtin);
    try std.testing.expect(std.mem.indexOf(u8, dys_before.badge_label, "SD") != null);

    const min_before = reg.availability(.cjk_mincho);
    try std.testing.expect(!min_before.installed_sd_font);
    try std.testing.expect(std.mem.indexOf(u8, min_before.badge_label, "SD") != null);

    // Mount synthetic SD OpenDyslexic font -> badge clears SD prompt.
    const cps = [_]u16{ 'A', 'b', 'd' };
    var ttf_buf: [2048]u8 = undefined;
    const ttf_bytes = ttf_fallback.buildSyntheticTestTtf(&ttf_buf, &cps, 700);
    var fb = ttf_fallback.FallbackFont.init();
    try fb.mountBytes(ttf_bytes);
    reg.attach(.dyslexic, &fb);
    const dys_after = reg.availability(.dyslexic);
    try std.testing.expect(dys_after.installed_sd_font);
    try std.testing.expectEqualStrings("OpenDyslexic", dys_after.badge_label);

    // Monospace East Asian Width: CJK kanji is strictly 2x narrow ASCII cell, combining mark is 0.
    const w_ascii = monoAdvancePx(24, false, 'A');
    const w_cjk = monoAdvancePx(24, false, 0x65E5);
    const w_extb = monoAdvancePx(24, false, 0x20000);
    const w_comb = monoAdvancePx(24, false, 0x0301);
    try std.testing.expectEqual(w_ascii * 2, w_cjk);
    try std.testing.expectEqual(w_ascii * 2, w_extb);
    try std.testing.expectEqual(@as(u16, 0), w_comb);
}
