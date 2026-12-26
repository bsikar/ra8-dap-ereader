//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Semantic display-agnostic theme palette for `ra8-dap-ereader` (`epaper_light`,
//! `epaper_dark`, and full-color `oled_color` presets).

const surface = @import("surface.zig");
const font_data = @import("font_data.zig");
const Color = surface.Color;
pub const FontId = font_data.FontId;

pub const FontRole = enum(u8) {
    caption,
    body,
    heading,
    display,
    book_body,
    book_heading,
};

pub const DisplayProfile = struct {
    is_epaper: bool,
    supports_color: bool,
    dpi: u16,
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
    radius_pill: u16 = 20,
    pad_screen: u16 = 28,
    card_elevation: u8 = 2,
    prefer_borders: bool = true,
    profile: DisplayProfile = .{ .is_epaper = true, .supports_color = false, .dpi = 300 },
    is_dark: bool = false,

    /// Maps semantic typography roles to concrete baked fonts (1-file change for future font swaps).
    pub fn font(self: *const Theme, role: FontRole) FontId {
        _ = self;
        return switch (role) {
            .caption => .sans_18,
            .body => .sans_24,
            .heading, .display, .book_heading => .sans_34_bold,
            .book_body => .serif_26,
        };
    }

    /// Warm crisp monochrome E-Paper daylight theme (Kindle / Braun / Leica aesthetic).
    pub const epaper_light = Theme{
        .bg = Color.WHITE,
        .surface = Color.PAPER_WARM,
        .surface_alt = Color.PAPER_TINT,
        .ink = Color.BLACK,
        .ink_soft = Color.INK_SOFT,
        .muted = Color.DARK_GRAY,
        .border = Color.SILVER,
        .border_strong = Color.BLACK,
        .accent = Color.BLACK,
        .accent_fg = Color.WHITE,
        .track = Color.LIGHT_GRAY,
        .danger = Color.INK_SOFT,
        .shadow_tint = Color.SILVER,
        .radius_card = 14,
        .radius_pill = 20,
        .pad_screen = 28,
        .card_elevation = 2,
        .prefer_borders = true,
        .profile = .{ .is_epaper = true, .supports_color = false, .dpi = 300 },
        .is_dark = false,
    };

    /// High-contrast Eclipse Dark E-Paper theme (crisp white ink on pure charcoal/black).
    pub const epaper_dark = Theme{
        .bg = Color.BLACK,
        .surface = Color.fromGray4(2),
        .surface_alt = Color.fromGray4(3),
        .ink = Color.WHITE,
        .ink_soft = Color.PAPER_TINT,
        .muted = Color.SILVER,
        .border = Color.SLATE,
        .border_strong = Color.WHITE,
        .accent = Color.WHITE,
        .accent_fg = Color.BLACK,
        .track = Color.DARK_GRAY,
        .danger = Color.PAPER_TINT,
        .shadow_tint = Color.fromGray4(1),
        .radius_card = 14,
        .radius_pill = 20,
        .pad_screen = 28,
        .card_elevation = 1,
        .prefer_borders = true,
        .profile = .{ .is_epaper = true, .supports_color = false, .dpi = 300 },
        .is_dark = true,
    };

    /// Full-color OLED/LCD theme demonstrating display-agnostic RGB565/ARGB8888 support.
    pub const oled_color = Theme{
        .bg = Color.fromRgb(14, 17, 22),
        .surface = Color.fromRgb(24, 29, 36),
        .surface_alt = Color.fromRgb(34, 41, 51),
        .ink = Color.fromRgb(244, 246, 248),
        .ink_soft = Color.fromRgb(210, 216, 224),
        .muted = Color.fromRgb(140, 152, 168),
        .border = Color.fromRgb(56, 66, 80),
        .border_strong = Color.fromRgb(118, 132, 150),
        .accent = Color.fromRgb(232, 168, 73),
        .accent_fg = Color.fromRgb(14, 17, 22),
        .track = Color.fromRgb(46, 54, 66),
        .danger = Color.fromRgb(224, 82, 82),
        .shadow_tint = Color.fromRgb(6, 8, 12),
        .radius_card = 16,
        .radius_pill = 22,
        .pad_screen = 24,
        .card_elevation = 2,
        .prefer_borders = false,
        .profile = .{ .is_epaper = false, .supports_color = true, .dpi = 400 },
        .is_dark = true,
    };
};
