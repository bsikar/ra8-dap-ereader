//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Semantic theme palettes for `ra8-dap-ereader` (`epaper_light` and
//! `epaper_dark` E-Paper presets) with configurable global UI text scale
//! multiplier (`ui_scale_pct`).

const std = @import("std");
const surface = @import("surface.zig");
const font_mod = @import("font.zig");
const Color = surface.Color;
pub const FontId = font_mod.FontId;
pub const FaceSpec = font_mod.FaceSpec;

pub const ui_scale_default_pct: u16 = 100;
pub const ui_scale_min_pct: u16 = 100;
pub const ui_scale_max_pct: u16 = 200;
pub const ui_scale_presets = [_]u16{ 100, 125, 150, 200 };

pub const FontRole = enum(u8) {
    caption,
    body,
    heading,
    display,
    book_body,
    book_heading,
};

pub const Theme = struct {
    bg: Color,
    surface: Color,
    surface_alt: Color,
    ink: Color,
    ink_soft: Color,
    muted: Color,
    border: Color,
    border_strong: Color,
    accent: Color,
    accent_fg: Color,
    track: Color,
    danger: Color,
    shadow_tint: Color,
    radius_card: u16 = 14,
    radius_pill: u16 = 36,
    pad_screen: u16 = 28,
    card_elevation: u8 = 2,
    prefer_borders: bool = true,
    ui_scale_pct: u16 = ui_scale_default_pct,

    /// Returns a copy of `self` with `ui_scale_pct` clamped to `[100, 200]`.
    pub fn withUiScale(self: Theme, scale_pct: u16) Theme {
        var copy = self;
        copy.ui_scale_pct = clampUiScale(scale_pct);
        return copy;
    }

    /// Clamps an arbitrary UI scale percentage to the supported `[100, 200]` range.
    pub fn clampUiScale(scale_pct: u16) u16 {
        return std.math.clamp(scale_pct, ui_scale_min_pct, ui_scale_max_pct);
    }

    /// Cycles through the accessibility UI scale presets: `100 -> 125 -> 150 -> 200 -> 100`.
    pub fn nextUiScale(scale_pct: u16) u16 {
        for (ui_scale_presets, 0..) |preset, idx| {
            if (scale_pct < preset) return preset;
            if (scale_pct == preset) return ui_scale_presets[(idx + 1) % ui_scale_presets.len];
        }
        return ui_scale_presets[0];
    }

    /// Scales a pixel dimension by `ui_scale_pct` with integer rounding.
    pub fn scalePx(self: *const Theme, base_px: u16) u16 {
        const pct = clampUiScale(self.ui_scale_pct);
        if (pct == 100) return base_px;
        const scaled: u32 = (@as(u32, base_px) * @as(u32, pct) + 50) / 100;
        return @intCast(@min(scaled, std.math.maxInt(u16)));
    }

    /// Maps semantic typography roles to discrete `FontId` faces, stepping up
    /// automatically when `ui_scale_pct > 100` for callers that pass `FontId`.
    pub fn font(self: *const Theme, role: FontRole) FontId {
        const pct = clampUiScale(self.ui_scale_pct);
        return switch (role) {
            .caption => if (pct >= 175) .sans_34_bold else if (pct >= 125) .sans_24 else .sans_18,
            .body => if (pct >= 140) .sans_34_bold else .sans_24,
            .heading, .display, .book_heading => .sans_34_bold,
            .book_body => if (pct >= 150) .serif_34 else if (pct >= 125) .serif_28 else .serif_24,
        };
    }

    /// Maps semantic typography roles to continuous scaled `FaceSpec` pixel heights,
    /// honoring `ui_scale_pct` (`100..200%`) without clamping at 30 px.
    pub fn fontSpec(self: *const Theme, role: FontRole) FaceSpec {
        const base: FaceSpec = switch (role) {
            .caption => font_mod.faceSpec(.sans_18),
            .body => font_mod.faceSpec(.sans_24),
            .heading, .display, .book_heading => font_mod.faceSpec(.sans_34_bold),
            .book_body => font_mod.faceSpec(.serif_24),
        };
        const pct = clampUiScale(self.ui_scale_pct);
        if (pct == 100) return base;
        const scaled: u32 = (@as(u32, base.px_height) * @as(u32, pct) + 50) / 100;
        const clamped: u8 = @intCast(std.math.clamp(scaled, font_mod.min_px_height, font_mod.max_px_height));
        return .{ .px_height = clamped, .bold = base.bold };
    }

    /// Returns true when the theme renders light ink on a dark background.
    pub fn isDark(self: *const Theme) bool {
        return self.bg.toGray8() < self.ink.toGray8();
    }

    /// Selects `epaper_dark` or `epaper_light` by boolean flag.
    pub fn forDarkMode(dark: bool) *const Theme {
        return if (dark) &epaper_dark else &epaper_light;
    }

    /// Warm crisp monochrome E-Paper daylight theme (Kindle / Braun / Leica aesthetic).
    pub const epaper_light = Theme{
        .bg = Color.white,
        .surface = Color.paper_warm,
        .surface_alt = Color.paper_tint,
        .ink = Color.black,
        .ink_soft = Color.ink_soft,
        .muted = Color.dark_gray,
        .border = Color.silver,
        .border_strong = Color.black,
        .accent = Color.black,
        .accent_fg = Color.white,
        .track = Color.light_gray,
        .danger = Color.ink_soft,
        .shadow_tint = Color.silver,
        .radius_card = 14,
        .radius_pill = 36,
        .pad_screen = 28,
        .card_elevation = 2,
        .prefer_borders = true,
        .ui_scale_pct = ui_scale_default_pct,
    };

    /// High-contrast night-invert E-Paper dark theme (pure white ink on true black).
    pub const epaper_dark = Theme{
        .bg = Color.black,
        .surface = Color.ink_soft,
        .surface_alt = Color.dark_gray,
        .ink = Color.white,
        .ink_soft = Color.paper_warm,
        .muted = Color.silver,
        .border = Color.slate,
        .border_strong = Color.paper_tint,
        .accent = Color.white,
        .accent_fg = Color.black,
        .track = Color.dark_gray,
        .danger = Color.paper_warm,
        .shadow_tint = Color.ink_soft,
        .radius_card = 14,
        .radius_pill = 36,
        .pad_screen = 28,
        .card_elevation = 2,
        .prefer_borders = true,
        .ui_scale_pct = ui_scale_default_pct,
    };
};

test "Theme.epaper_dark provides inverted night palette with high contrast" {
    try std.testing.expect(!Theme.epaper_light.isDark());
    try std.testing.expect(Theme.epaper_dark.isDark());
    try std.testing.expectEqual(@as(u8, 0), Theme.epaper_dark.bg.toGray8());
    try std.testing.expectEqual(@as(u8, 255), Theme.epaper_dark.ink.toGray8());
    try std.testing.expect(Theme.epaper_dark.accent.toGray8() > Theme.epaper_dark.accent_fg.toGray8());
    try std.testing.expect(Theme.forDarkMode(true) == &Theme.epaper_dark);
    try std.testing.expect(Theme.forDarkMode(false) == &Theme.epaper_light);
    const scaled = Theme.epaper_dark.withUiScale(150);
    try std.testing.expect(scaled.isDark());
    try std.testing.expectEqual(@as(u16, 150), scaled.ui_scale_pct);
}
