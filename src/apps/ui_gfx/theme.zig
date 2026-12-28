//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Semantic theme palette for `ra8-dap-ereader` (`epaper_light` E-Paper preset).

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

    /// Maps semantic typography roles to concrete baked fonts (1-file change for future font swaps).
    pub fn font(self: *const Theme, role: FontRole) FontId {
        _ = self;
        return switch (role) {
            .caption => .sans_18,
            .body => .sans_24,
            .heading, .display, .book_heading => .sans_34_bold,
            .book_body => .serif_24,
        };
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
    };
};
