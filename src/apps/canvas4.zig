//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared freestanding 4-bit grayscale E-Paper design system for `ra8-dap-ereader`:
//! - Proportional 8x14 bitmap typography (0x20..0x7E + middle dot) with tabular digits,
//!   true descenders (`g, j, p, q, y`), optional 4-bit AA smoothing, alignment, and wrapping
//! - Backwards-compatible Stage 3 5x9 monospace typography (`glyph5x9`, `textWidth`, `drawText*`)
//! - 4-bit blending, 4x4 Bayer dithering/gradients, AA lines/circles/arcs/gauges, elevated cards
//! - 31 crisp monochrome 24px/32px+ vector icons + live battery/Wi-Fi helpers

const std = @import("std");
const self_mod = @This();

pub const BLACK: u4 = 0;
pub const INK: u4 = 0;
pub const INK_SOFT: u4 = 2;
pub const DARK_GRAY: u4 = 4;
pub const SLATE: u4 = 6;
pub const MID_GRAY: u4 = 8;
pub const SILVER: u4 = 11;
pub const LIGHT_GRAY: u4 = 12;
pub const PAPER_TINT: u4 = 13;
pub const PAPER_WARM: u4 = 14;
pub const WHITE: u4 = 15;

pub const BAYER_4X4: [4][4]u8 = .{ .{ 0, 8, 2, 10 }, .{ 12, 4, 14, 6 }, .{ 3, 11, 1, 9 }, .{ 15, 7, 13, 5 } };

pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
pub const ChevronDir = enum(u8) { left, right, up, down };
pub const TextAlign = enum(u8) { left, center, right };
pub const FontStyle = struct { scale: u8 = 2, bold: bool = false, aa: bool = true, tracking: i8 = 0, line_height: u16 = 0 };
pub const Glyph8x14 = struct { advance: u8, rows: [14]u8 };
pub const IconKind = enum(u8) {
    book,
    music,
    camera,
    settings,
    wifi,
    bluetooth,
    display,
    battery,
    storage,
    thermal,
    ota,
    info,
    reset,
    play,
    pause,
    prev,
    next,
    warmth,
    cool,
    check,
    vinyl,
    sun,
    moon,
    back,
    shuffle,
    repeat,
    bookmark,
    toc,
    sliders,
    jack_35,
    jack_44,
};

// Quarter-wave sine LUT (Q8 0..255; 91 B), octant atan LUT (qdeg; 33 B), 96x8x14 font (1,440 B), 95x5x9 font (855 B).
const LATIN1_FOLD: *const [64]u8 = "AAAAAA?CEEEEIIII?NOOOOO?OUUUUY??aaaaaa?ceeeeiiii?nooooo?ouuuuy?y";
const MIDDLE_DOT_CODE: u8 = 0x7F;
const SIN_Q8: *const [91]u8 =
    "\x00\x04\x09\x0D\x12\x16\x1B\x1F\x23\x28\x2C\x31\x35\x39\x3E\x42\x46\x4B\x4F\x53\x57\x5B\x60\x64\x68\x6C\x70\x74\x78\x7C\x7F\x83\x87\x8B\x8F\x92\x96\x99\x9D\xA0\xA4\xA7\xAB\xAE\xB1\xB4\xB7\xBA\xBE\xC0\xC3\xC6\xC9\xCC\xCE\xD1\xD3\xD6\xD8\xDB\xDD\xDF\xE1\xE3\xE5\xE7\xE9\xEB\xEC\xEE\xF0\xF1\xF3\xF4\xF5\xF6\xF7\xF8\xF9\xFA\xFB\xFC\xFD\xFD\xFE\xFE\xFE\xFF\xFF\xFF\xFF";
const ATAN_Q4: *const [33]u8 =
    "\x00\x07\x0E\x15\x1D\x24\x2A\x31\x38\x3F\x45\x4C\x52\x58\x5F\x64\x6A\x70\x75\x7B\x80\x85\x8A\x8F\x93\x98\x9C\xA1\xA5\xA9\xAD\xB0\xB4";
const FONT8X14_RAW: *const [1440]u8 =
    "\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\x60\x60\x60\x60\x60\x60\x60\x60\x00\x60\x60\x00\x00\x00\x05\x90\x90\x90\x90\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x08\x00\x24\x24\xFE\x24\x24\x48\xFE\x48\x48\x00\x00\x00\x00\x08\x10\x7C\xD6\xD0\x78\x1C\x16\xD6\x7C\x10\x10\x00\x00\x00\x09\x62\x92\x94\x64\x08\x10\x10\x26\x29\x49\x46\x00\x00\x00\x08\x38\x44\x44\x38\x68\x8A\x84\x84\x8C\x7A\x00\x00\x00\x00\x03\x80\x80\x80\x80\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
    "\x05\x30\x40\x40\x80\x80\x80\x80\x80\x40\x40\x30\x00\x00\x00\x05\xC0\x20\x20\x10\x10\x10\x10\x10\x20\x20\xC0\x00\x00\x00\x07\x00\x30\x30\xFC\x78\x48\x00\x00\x00\x00\x00\x00\x00\x00\x07\x00\x00\x30\x30\x30\xFC\xFC\x30\x30\x30\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x60\x60\x40\x80\x00\x06\x00\x00\x00\x00\x00\xF8\xF8\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\xC0\xC0\x00\x00\x00\x06\x08\x08\x10\x10\x20\x20\x20\x40\x40\x80\x80\x00\x00\x00" ++
    "\x07\x78\xCC\xCC\xDC\xDC\xEC\xEC\xCC\xCC\xCC\x78\x00\x00\x00\x07\x30\x70\xF0\x30\x30\x30\x30\x30\x30\x30\xFC\x00\x00\x00\x07\x78\xCC\x0C\x0C\x18\x30\x60\xC0\xC0\xC0\xFC\x00\x00\x00\x07\x78\xCC\x0C\x0C\x38\x0C\x0C\x0C\x0C\xCC\x78\x00\x00\x00\x07\x18\x38\x78\xD8\xD8\xD8\xFC\x18\x18\x18\x18\x00\x00\x00\x07\xFC\xC0\xC0\xF8\x0C\x0C\x0C\x0C\x0C\xCC\x78\x00\x00\x00\x07\x38\x60\xC0\xC0\xF8\xCC\xCC\xCC\xCC\xCC\x78\x00\x00\x00\x07\xFC\x0C\x0C\x18\x18\x30\x30\x60\x60\x60\x60\x00\x00\x00" ++
    "\x07\x78\xCC\xCC\xCC\x78\xCC\xCC\xCC\xCC\xCC\x78\x00\x00\x00\x07\x78\xCC\xCC\xCC\xCC\x7C\x0C\x0C\x18\x30\x70\x00\x00\x00\x04\x00\x00\x00\x00\xC0\xC0\x00\x00\x00\xC0\xC0\x00\x00\x00\x04\x00\x00\x00\x00\x60\x60\x00\x00\x00\x60\x60\x40\x80\x00\x06\x00\x18\x30\x60\xC0\xC0\x60\x30\x18\x00\x00\x00\x00\x00\x07\x00\x00\x00\xFC\xFC\x00\x00\xFC\xFC\x00\x00\x00\x00\x00\x06\x00\xC0\x60\x30\x18\x18\x30\x60\xC0\x00\x00\x00\x00\x00\x07\x78\xCC\x0C\x0C\x18\x30\x30\x00\x00\x30\x30\x00\x00\x00" ++
    "\x09\x3C\x42\x9D\xA5\xA5\xA5\xA7\x9A\x80\x42\x3C\x00\x00\x00\x08\x10\x38\x38\x6C\x6C\xC6\xFE\xC6\xC6\xC6\xC6\x00\x00\x00\x08\xFC\xC6\xC6\xC6\xFC\xC6\xC6\xC6\xC6\xC6\xFC\x00\x00\x00\x08\x3C\x66\xC0\xC0\xC0\xC0\xC0\xC0\xC0\x66\x3C\x00\x00\x00\x08\xF8\xCC\xC6\xC6\xC6\xC6\xC6\xC6\xC6\xCC\xF8\x00\x00\x00\x07\xFC\xC0\xC0\xC0\xF8\xC0\xC0\xC0\xC0\xC0\xFC\x00\x00\x00\x07\xFC\xC0\xC0\xC0\xF8\xC0\xC0\xC0\xC0\xC0\xC0\x00\x00\x00\x08\x3C\x66\xC0\xC0\xC0\xCE\xC6\xC6\xC6\x66\x3C\x00\x00\x00" ++
    "\x08\xC6\xC6\xC6\xC6\xFE\xC6\xC6\xC6\xC6\xC6\xC6\x00\x00\x00\x05\xF0\x60\x60\x60\x60\x60\x60\x60\x60\x60\xF0\x00\x00\x00\x07\x3C\x0C\x0C\x0C\x0C\x0C\x0C\x0C\xCC\xCC\x78\x00\x00\x00\x08\xC6\xCC\xD8\xF0\xE0\xF0\xD8\xCC\xC6\xC6\xC6\x00\x00\x00\x07\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xFC\x00\x00\x00\x09\xC3\xE7\xFF\xDB\xDB\xC3\xC3\xC3\xC3\xC3\xC3\x00\x00\x00\x08\xC6\xE6\xF6\xDE\xCE\xC6\xC6\xC6\xC6\xC6\xC6\x00\x00\x00\x08\x7C\xC6\xC6\xC6\xC6\xC6\xC6\xC6\xC6\xC6\x7C\x00\x00\x00" ++
    "\x08\xFC\xC6\xC6\xC6\xC6\xFC\xC0\xC0\xC0\xC0\xC0\x00\x00\x00\x08\x7C\xC6\xC6\xC6\xC6\xC6\xC6\xD6\xCE\x7C\x06\x00\x00\x00\x08\xFC\xC6\xC6\xC6\xFC\xD8\xCC\xC6\xC6\xC6\xC6\x00\x00\x00\x08\x7C\xC6\xC0\xC0\x78\x1C\x06\x06\xC6\xC6\x7C\x00\x00\x00\x07\xFC\xFC\x30\x30\x30\x30\x30\x30\x30\x30\x30\x00\x00\x00\x08\xC6\xC6\xC6\xC6\xC6\xC6\xC6\xC6\xC6\xC6\x7C\x00\x00\x00\x08\xC6\xC6\xC6\xC6\xC6\x6C\x6C\x6C\x38\x38\x10\x00\x00\x00\x09\xC3\xC3\xC3\xC3\xDB\xDB\xDB\xFF\x7E\x66\x66\x00\x00\x00" ++
    "\x08\xC6\xC6\x6C\x6C\x38\x10\x38\x6C\x6C\xC6\xC6\x00\x00\x00\x07\xCC\xCC\xCC\x78\x78\x30\x30\x30\x30\x30\x30\x00\x00\x00\x07\xFC\x0C\x18\x18\x30\x30\x60\x60\xC0\xC0\xFC\x00\x00\x00\x05\xE0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xE0\x00\x00\x00\x06\x80\x80\x40\x40\x20\x20\x20\x10\x10\x08\x08\x00\x00\x00\x05\xE0\x60\x60\x60\x60\x60\x60\x60\x60\x60\xE0\x00\x00\x00\x07\x30\x78\xCC\x84\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\xFC\x00" ++
    "\x04\x80\x40\x20\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\x00\x00\x00\x00\x78\x0C\x7C\xCC\xCC\xCC\x7C\x00\x00\x00\x07\xC0\xC0\xC0\xC0\xF8\xCC\xCC\xCC\xCC\xCC\xF8\x00\x00\x00\x07\x00\x00\x00\x00\x78\xCC\xC0\xC0\xC0\xCC\x78\x00\x00\x00\x07\x0C\x0C\x0C\x0C\x7C\xCC\xCC\xCC\xCC\xCC\x7C\x00\x00\x00\x07\x00\x00\x00\x00\x78\xCC\xFC\xC0\xC0\xCC\x78\x00\x00\x00\x05\x30\x60\x60\xF0\x60\x60\x60\x60\x60\x60\x60\x00\x00\x00\x07\x00\x00\x00\x00\x7C\xCC\xCC\xCC\xCC\xCC\x7C\x0C\xCC\x78" ++
    "\x07\xC0\xC0\xC0\xC0\xF8\xCC\xCC\xCC\xCC\xCC\xCC\x00\x00\x00\x03\x00\xC0\xC0\x00\xC0\xC0\xC0\xC0\xC0\xC0\xC0\x00\x00\x00\x05\x00\x30\x30\x00\x30\x30\x30\x30\x30\x30\x30\x30\xB0\x60\x07\xC0\xC0\xC0\xC0\xCC\xD8\xF0\xE0\xF0\xD8\xCC\x00\x00\x00\x03\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\x00\x00\x00\x09\x00\x00\x00\x00\xDA\xFF\xDB\xDB\xDB\xDB\xDB\x00\x00\x00\x07\x00\x00\x00\x00\xF8\xCC\xCC\xCC\xCC\xCC\xCC\x00\x00\x00\x07\x00\x00\x00\x00\x78\xCC\xCC\xCC\xCC\xCC\x78\x00\x00\x00" ++
    "\x07\x00\x00\x00\x00\xF8\xCC\xCC\xCC\xCC\xCC\xF8\xC0\xC0\xC0\x07\x00\x00\x00\x00\x7C\xCC\xCC\xCC\xCC\xCC\x7C\x0C\x0C\x0C\x06\x00\x00\x00\x00\xD8\xE0\xC0\xC0\xC0\xC0\xC0\x00\x00\x00\x07\x00\x00\x00\x00\x78\xCC\xC0\x78\x0C\xCC\x78\x00\x00\x00\x05\x00\x60\x60\xF0\x60\x60\x60\x60\x60\x60\x30\x00\x00\x00\x07\x00\x00\x00\x00\xCC\xCC\xCC\xCC\xCC\xCC\x7C\x00\x00\x00\x07\x00\x00\x00\x00\xCC\xCC\xCC\xCC\x78\x78\x30\x00\x00\x00\x09\x00\x00\x00\x00\xC3\xC3\xDB\xDB\xFF\x66\x66\x00\x00\x00" ++
    "\x07\x00\x00\x00\x00\xCC\xCC\x78\x30\x78\xCC\xCC\x00\x00\x00\x07\x00\x00\x00\x00\xCC\xCC\xCC\xCC\xCC\xCC\x7C\x0C\xCC\x78\x07\x00\x00\x00\x00\xFC\x0C\x18\x30\x60\xC0\xFC\x00\x00\x00\x05\x30\x60\x60\x60\x60\xC0\x60\x60\x60\x60\x30\x00\x00\x00\x03\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\xC0\x00\x00\x00\x05\xC0\x60\x60\x60\x60\x30\x60\x60\x60\x60\xC0\x00\x00\x00\x07\x00\x00\x00\x00\x68\xB0\x00\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00\x00\x60\x60\x00\x00\x00\x00\x00\x00\x00";
const FONT5X9_RAW: *const [855]u8 =
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\x04\x04\x04\x04\x00\x04\x00\x00\x0A\x0A\x00\x00\x00\x00\x00\x00\x00\x0A\x1F\x0A\x0A\x1F\x0A\x00\x00\x00\x04\x0F\x14\x0E\x05\x1E\x04\x00\x00\x19\x1A\x04\x04\x0B\x13\x00\x00\x00\x0C\x12\x14\x08\x15\x12\x0D\x00\x00\x04\x04\x08\x00\x00\x00\x00\x00\x00\x02\x04\x08\x08\x08\x04\x02\x00\x00\x08\x04\x02\x02\x02\x04\x08\x00\x00\x00\x0A\x04\x1F\x04\x0A\x00\x00\x00\x00\x04\x04\x1F\x04\x04\x00\x00\x00\x00\x00\x00\x00\x00\x04\x04\x08\x00\x00\x00\x00\x1F\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0C\x0C\x00\x00\x01\x01\x02\x04\x08\x10\x10\x00\x00\x0E\x11\x13\x15\x19\x11\x0E\x00\x00\x04\x0C\x04\x04\x04\x04\x0E\x00\x00\x0E\x11\x01\x02\x04\x08\x1F\x00\x00" ++
    "\x0E\x11\x01\x06\x01\x11\x0E\x00\x00\x02\x06\x0A\x12\x1F\x02\x02\x00\x00\x1F\x10\x1E\x01\x01\x11\x0E\x00\x00\x06\x08\x10\x1E\x11\x11\x0E\x00\x00\x1F\x01\x02\x04\x08\x08\x08\x00\x00\x0E\x11\x11\x0E\x11\x11\x0E\x00\x00\x0E\x11\x11\x0F\x01\x02\x0C\x00\x00\x00\x00\x04\x00\x00\x04\x00\x00\x00\x00\x00\x04\x00\x00\x04\x04\x08\x00\x02\x04\x08\x10\x08\x04\x02\x00\x00\x00\x00\x1F\x00\x1F\x00\x00\x00\x00\x08\x04\x02\x01\x02\x04\x08\x00\x00\x0E\x11\x01\x02\x04\x00\x04\x00\x00\x0E\x11\x17\x15\x17\x10\x0E\x00\x00\x0E\x11\x11\x1F\x11\x11\x11\x00\x00\x1E\x11\x11\x1E\x11\x11\x1E\x00\x00\x0E\x11\x10\x10\x10\x11\x0E\x00\x00\x1C\x12\x11\x11\x11\x12\x1C\x00\x00\x1F\x10\x10\x1E\x10\x10\x1F\x00\x00" ++
    "\x1F\x10\x10\x1E\x10\x10\x10\x00\x00\x0E\x11\x10\x17\x11\x11\x0F\x00\x00\x11\x11\x11\x1F\x11\x11\x11\x00\x00\x0E\x04\x04\x04\x04\x04\x0E\x00\x00\x07\x02\x02\x02\x02\x12\x0C\x00\x00\x11\x12\x14\x18\x14\x12\x11\x00\x00\x10\x10\x10\x10\x10\x10\x1F\x00\x00\x11\x1B\x15\x15\x11\x11\x11\x00\x00\x11\x19\x15\x13\x11\x11\x11\x00\x00\x0E\x11\x11\x11\x11\x11\x0E\x00\x00\x1E\x11\x11\x1E\x10\x10\x10\x00\x00\x0E\x11\x11\x11\x15\x12\x0D\x00\x00\x1E\x11\x11\x1E\x14\x12\x11\x00\x00\x0E\x11\x10\x0E\x01\x11\x0E\x00\x00\x1F\x04\x04\x04\x04\x04\x04\x00\x00\x11\x11\x11\x11\x11\x11\x0E\x00\x00\x11\x11\x11\x11\x11\x0A\x04\x00\x00\x11\x11\x11\x15\x15\x1B\x11\x00\x00\x11\x11\x0A\x04\x0A\x11\x11\x00\x00" ++
    "\x11\x11\x0A\x04\x04\x04\x04\x00\x00\x1F\x01\x02\x04\x08\x10\x1F\x00\x00\x0E\x08\x08\x08\x08\x08\x0E\x00\x00\x10\x10\x08\x04\x02\x01\x01\x00\x00\x0E\x02\x02\x02\x02\x02\x0E\x00\x00\x04\x0A\x11\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x1F\x00\x08\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0E\x01\x0F\x11\x0F\x00\x00\x10\x10\x1E\x11\x11\x11\x1E\x00\x00\x00\x00\x0E\x11\x10\x11\x0E\x00\x00\x01\x01\x0F\x11\x11\x11\x0F\x00\x00\x00\x00\x0E\x11\x1F\x10\x0E\x00\x00\x06\x08\x1E\x08\x08\x08\x08\x00\x00\x00\x00\x0F\x11\x11\x11\x0F\x01\x0E\x10\x10\x1E\x11\x11\x11\x11\x00\x00\x04\x00\x0C\x04\x04\x04\x0E\x00\x00\x02\x00\x06\x02\x02\x02\x02\x12\x0C\x10\x10\x12\x14\x18\x14\x12\x00\x00" ++
    "\x0C\x04\x04\x04\x04\x04\x0E\x00\x00\x00\x00\x1A\x15\x15\x15\x15\x00\x00\x00\x00\x1E\x11\x11\x11\x11\x00\x00\x00\x00\x0E\x11\x11\x11\x0E\x00\x00\x00\x00\x1E\x11\x11\x11\x1E\x10\x10\x00\x00\x0F\x11\x11\x11\x0F\x01\x01\x00\x00\x16\x19\x10\x10\x10\x00\x00\x00\x00\x0F\x10\x0E\x01\x1E\x00\x00\x08\x08\x1E\x08\x08\x09\x06\x00\x00\x00\x00\x11\x11\x11\x13\x0D\x00\x00\x00\x00\x11\x11\x11\x0A\x04\x00\x00\x00\x00\x11\x11\x15\x15\x0A\x00\x00\x00\x00\x11\x0A\x04\x0A\x11\x00\x00\x00\x00\x11\x11\x11\x0F\x01\x02\x0C\x00\x00\x1F\x02\x04\x08\x1F\x00\x00\x02\x04\x04\x08\x04\x04\x02\x00\x00\x04\x04\x04\x04\x04\x04\x04\x00\x00\x08\x04\x04\x02\x04\x04\x08\x00\x00\x00\x08\x15\x02\x00\x00\x00\x00\x00";

fn sinQ8(deg: i32) i32 {
    const d: usize = @intCast(@mod(deg, 360));
    if (d <= 90) return SIN_Q8[d];
    if (d <= 180) return SIN_Q8[180 - d];
    if (d <= 270) return -@as(i32, SIN_Q8[d - 180]);
    return -@as(i32, SIN_Q8[360 - d]);
}
fn cosQ8(deg: i32) i32 {
    return sinQ8(deg + 90);
}
fn atan2ClockDeg4(dx: i32, dy: i32) u16 {
    const ax: u32 = @abs(dx);
    const ay: u32 = @abs(dy);
    const mv = @max(ax, ay);
    if (mv == 0) return 0;
    const sc = @min(ax, ay) * 32;
    const i: usize = @intCast(@min(sc / mv, 32));
    const oct: u16 = if (i >= 32) 180 else @intCast(@as(u32, ATAN_Q4[i]) + ((@as(u32, ATAN_Q4[i + 1]) - ATAN_Q4[i]) * (sc % mv) + mv / 2) / mv);
    if (dx >= 0 and dy <= 0) return if (ax <= ay) oct else 360 - oct;
    if (dx >= 0 and dy > 0) return if (ax >= ay) 360 + oct else 720 - oct;
    if (dx < 0 and dy >= 0) return if (ax <= ay) 720 + oct else 1080 - oct;
    return if (ax >= ay) 1080 + oct else 1440 - oct;
}

pub fn clampRect(r: Rect, max_w: u16, max_h: u16) Rect {
    if (r.x >= max_w or r.y >= max_h) return .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    return .{ .x = r.x, .y = r.y, .w = @min(r.w, max_w - r.x), .h = @min(r.h, max_h - r.y) };
}

pub fn utf8SafeLen(slice: []const u8) usize {
    if (slice.len == 0) return 0;
    var end = slice.len;
    var cont: usize = 0;
    while (end > 0 and (slice[end - 1] & 0xC0) == 0x80 and cont < 4) : (cont += 1) end -= 1;
    if (end == 0) return 0;
    const expected: usize = std.unicode.utf8ByteSequenceLength(slice[end - 1]) catch return end - 1;
    return if (expected <= slice.len - (end - 1)) slice.len else end - 1;
}

pub fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    const safe_n = utf8SafeLen(src[0..@min(dst.len, src.len)]);
    @memcpy(dst[0..safe_n], src[0..safe_n]);
    return @intCast(safe_n);
}

fn CanvasBaseType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
}

inline fn safeFillRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, color: u4) void {
    const cw = canvas.width();
    const ch = canvas.height();
    if (w == 0 or h == 0 or x >= cw or y >= ch) return;
    canvas.fillRect(.{ .x = x, .y = y, .w = @min(w, cw - x), .h = @min(h, ch - y) }, color);
}

inline fn safeSetPixel(canvas: anytype, x: u16, y: u16, color: u4) void {
    if (x >= canvas.width() or y >= canvas.height()) return;
    if (@hasDecl(CanvasBaseType(@TypeOf(canvas)), "setPixel")) canvas.setPixel(x, y, color) else canvas.fillRect(.{ .x = x, .y = y, .w = 1, .h = 1 }, color);
}

inline fn safeGetPixel(canvas: anytype, x: u16, y: u16, fallback: u4) u4 {
    if (x >= canvas.width() or y >= canvas.height()) return fallback;
    return if (@hasDecl(CanvasBaseType(@TypeOf(canvas)), "getPixel")) canvas.getPixel(x, y) else fallback;
}

/// Linearly blends 4-bit grayscale `fg` over `bg` using `alpha` in `0..15` (`0 = bg`, `15 = fg`).
pub fn blendGray4(fg: u4, bg: u4, alpha: u4) u4 {
    if (alpha == 0) return bg;
    if (alpha == 15) return fg;
    return @intCast((@as(u16, fg) * alpha + @as(u16, bg) * (15 - alpha) + 7) / 15);
}

inline fn blendPixelCov16(canvas: anytype, x: u16, y: u16, fg: u4, bg_fb: u4, cov: u5) void {
    if (cov == 0) return;
    if (cov >= 16) return safeSetPixel(canvas, x, y, fg);
    const base = safeGetPixel(canvas, x, y, bg_fb);
    safeSetPixel(canvas, x, y, @intCast((@as(u16, fg) * cov + @as(u16, base) * (16 - cov) + 8) >> 4));
}

/// Returns the proportional 8x14 glyph metrics and 14-row bitmap for ASCII (`0x20..0x7E`) or middle dot (`0x7F`).
pub fn glyph8x14(ch: u8) Glyph8x14 {
    const idx: usize = if (ch >= 0x20 and ch <= 0x7F) ch - 0x20 else '?' - 0x20;
    return .{ .advance = FONT8X14_RAW[idx * 15], .rows = FONT8X14_RAW[idx * 15 + 1 ..][0..14].* };
}
/// Audited 5x9 monochrome e-paper font covering all 95 printable ASCII glyphs (`0x20..0x7E`).
pub fn glyph5x9(ch: u8) [9]u8 {
    const idx: usize = if (ch >= 0x20 and ch <= 0x7E) ch - 0x20 else '?' - 0x20;
    return FONT5X9_RAW[idx * 9 ..][0..9].*;
}
const Utf8FoldIter = struct {
    text: []const u8,
    idx: usize = 0,
    pending: [2]u8 = .{ 0, 0 },
    p_len: u8 = 0,
    p_idx: u8 = 0,
    fn next(self: *Utf8FoldIter) ?u8 {
        if (self.p_idx < self.p_len) {
            self.p_idx += 1;
            return self.pending[self.p_idx - 1];
        }
        if (self.idx >= self.text.len) return null;
        const b = self.text[self.idx];
        if (b < 0x80) {
            self.idx += 1;
            return if (b == '\n') '\n' else if (b >= 0x20 and b <= 0x7E) b else ' ';
        }
        if ((b == 0xC2 or b == 0xC3) and self.idx + 1 < self.text.len) {
            const b1 = self.text[self.idx + 1];
            self.idx += 2;
            if (b == 0xC2) return if (b1 == 0xA0) ' ' else if (b1 == 0xB7) MIDDLE_DOT_CODE else if (b1 == 0xB0) '*' else '-';
            return if (b1 >= 0x80 and b1 <= 0xBF) LATIN1_FOLD[b1 - 0x80] else '?';
        }
        if (b == 0xE2 and self.idx + 2 < self.text.len and self.text[self.idx + 1] == 0x80) {
            const b2 = self.text[self.idx + 2];
            self.idx += 3;
            if (b2 == 0x94 or b2 == 0xA6) {
                self.pending = if (b2 == 0x94) .{ '-', 0 } else .{ '.', '.' };
                self.p_len = if (b2 == 0x94) 1 else 2;
                self.p_idx = 0;
                return if (b2 == 0x94) '-' else '.';
            }
            return if (b2 == 0x98 or b2 == 0x99) '\'' else if (b2 == 0x9C or b2 == 0x9D) '"' else if (b2 == 0x93) '-' else if (b2 == 0xA2) MIDDLE_DOT_CODE else ' ';
        }
        self.idx += @min(std.unicode.utf8ByteSequenceLength(b) catch 1, self.text.len - self.idx);
        return '?';
    }
};
pub fn fontLineHeight(style: FontStyle) u16 {
    return if (style.line_height > 0) style.line_height else 16 * @as(u16, @max(style.scale, 1));
}
inline fn glyphAdvancePx(ch: u8, style: FontStyle) u16 {
    const s: i32 = @max(style.scale, 1);
    return @intCast(@max(@as(i32, glyph8x14(ch).advance) * s + (if (style.bold and ch != ' ') @as(i32, 1) else 0) + style.tracking, 1));
}
pub fn measureTextPx(text: []const u8, style: FontStyle) u16 {
    var it = Utf8FoldIter{ .text = text };
    var total: u32 = 0;
    var count: usize = 0;
    while (it.next()) |ch| : (count += 1) {
        if (ch == '\n') break;
        total += glyphAdvancePx(ch, style);
    }
    if (count == 0) return 0;
    const trim: u32 = @as(u32, @max(style.scale, 1)) + @as(u32, @intCast(@max(@as(i32, style.tracking), 0)));
    return @intCast(@min(if (total > trim) total - trim else total, std.math.maxInt(u16)));
}
inline fn glyphBit(rows: [14]u8, rx: i32, ry: i32) bool {
    return rx >= 0 and rx < 8 and ry >= 0 and ry < 14 and ((rows[@intCast(ry)] >> @intCast(7 - rx)) & 1) != 0;
}

fn drawGlyph8x14On(canvas: anytype, x: u16, y: u16, ch: u8, color: u4, bg: u4, style: FontStyle) void {
    const s: u16 = @max(style.scale, 1);
    if (ch == ' ' or x >= canvas.width() or y >= canvas.height()) return;
    const g = glyph8x14(ch);
    const bold_w: u16 = if (style.bold) s +| @max(s / 2, 1) else s;
    const do_aa = style.aa and s >= 2;
    const aa_in = blendGray4(color, bg, 6);
    const aa_out = blendGray4(color, bg, 10);
    const corners = [_][2]i32{ .{ -1, -1 }, .{ 1, -1 }, .{ -1, 1 }, .{ 1, 1 } };
    var ry: i32 = 0;
    while (ry < 14) : (ry += 1) {
        const py: u16 = y +| @as(u16, @intCast(ry)) *| s;
        if (py >= canvas.height()) break;
        if (g.rows[@intCast(ry)] == 0 and !do_aa) continue;
        var rx: i32 = 0;
        while (rx < 8) : (rx += 1) {
            const px: u16 = x +| @as(u16, @intCast(rx)) *| s;
            if (px >= canvas.width()) break;
            if (glyphBit(g.rows, rx, ry)) {
                safeFillRect(canvas, px, py, bold_w, s, color);
                if (do_aa and !style.bold) {
                    for (corners) |d| {
                        if (!glyphBit(g.rows, rx + d[0], ry) and !glyphBit(g.rows, rx, ry + d[1]) and glyphBit(g.rows, rx - d[0], ry + d[1]) and glyphBit(g.rows, rx + d[0], ry - d[1])) {
                            safeSetPixel(canvas, px +| (if (d[0] > 0) s - 1 else 0), py +| (if (d[1] > 0) s - 1 else 0), aa_out);
                        }
                    }
                }
            } else if (do_aa) {
                for (corners) |d| {
                    if (glyphBit(g.rows, rx + d[0], ry) and glyphBit(g.rows, rx, ry + d[1]) and !glyphBit(g.rows, rx + d[0], ry + d[1])) {
                        safeSetPixel(canvas, px +| (if (d[0] > 0) s - 1 else 0), py +| (if (d[1] > 0) s - 1 else 0), aa_in);
                    }
                }
            }
        }
    }
}

/// Draws proportional 8x14 text at `(x, y)` with optional faux-bold and 4-bit AA smoothing.
pub fn drawTextProp(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, bg: u4, style: FontStyle) void {
    var it = Utf8FoldIter{ .text = text };
    var gx: u16 = x;
    while (it.next()) |ch| {
        if (ch == '\n' or gx >= canvas.width()) break;
        drawGlyph8x14On(canvas, gx, y, ch, color, bg, style);
        gx = gx +| glyphAdvancePx(ch, style);
    }
}

fn drawTextPropClipped(canvas: anytype, x: u16, y: u16, max_w: u16, text: []const u8, color: u4, bg: u4, style: FontStyle) void {
    if (max_w == 0 or text.len == 0) return;
    if (measureTextPx(text, style) <= max_w) return drawTextProp(canvas, x, y, text, color, bg, style);
    const ell_w = measureTextPx("...", style);
    const limit_w = if (max_w > ell_w) max_w - ell_w else max_w;
    var it = Utf8FoldIter{ .text = text };
    var gx: u16 = x;
    var used: u16 = 0;
    while (it.next()) |ch| {
        const adv = glyphAdvancePx(ch, style);
        if (ch == '\n' or used +| adv > limit_w) break;
        drawGlyph8x14On(canvas, gx, y, ch, color, bg, style);
        gx = gx +| adv;
        used = used +| adv;
    }
    if (max_w >= ell_w) drawTextProp(canvas, gx, y, "...", color, bg, style);
}

inline fn alignX(r: Rect, content_w: u16, align_h: TextAlign) u16 {
    const cw = @min(content_w, r.w);
    return if (align_h == .left) r.x else if (align_h == .center) r.x +| (r.w -| cw) / 2 else r.x +| (r.w -| cw);
}
pub fn drawTextAligned(canvas: anytype, r: Rect, text: []const u8, align_h: TextAlign, color: u4, bg: u4, style: FontStyle) void {
    if (r.w == 0 or r.h == 0 or text.len == 0) return;
    const cap_h: u16 = 11 * @as(u16, @max(style.scale, 1));
    drawTextPropClipped(canvas, alignX(r, measureTextPx(text, style), align_h), if (r.h > cap_h) r.y +| (r.h - cap_h) / 2 else r.y, r.w, text, color, bg, style);
}
pub fn drawTextWrapped(canvas: anytype, r: Rect, text: []const u8, align_h: TextAlign, color: u4, bg: u4, style: FontStyle) u16 {
    const gh: u16 = 14 * @as(u16, @max(style.scale, 1));
    const lh = fontLineHeight(style);
    if (r.w == 0 or r.h < gh or text.len == 0) return 0;
    var cur_y: u16 = r.y;
    var lines: u16 = 0;
    var pos: usize = 0;
    while (pos < text.len and cur_y +| gh <= r.y +| r.h) {
        if (lines > 0) while (pos < text.len and text[pos] == ' ') : (pos += 1) {};
        if (pos >= text.len) break;
        if (text[pos] == '\n') {
            pos += 1;
            cur_y = cur_y +| lh;
            lines += 1;
            continue;
        }
        const start = pos;
        var last_sp = start;
        var scan = start;
        var fit = start;
        while (scan < text.len and text[scan] != '\n') {
            const nxt = @min(scan + (std.unicode.utf8ByteSequenceLength(text[scan]) catch 1), text.len);
            if (measureTextPx(text[start..nxt], style) > r.w) break;
            fit = nxt;
            if (text[scan] == ' ') last_sp = scan;
            scan = nxt;
        }
        var end = if (scan < text.len and text[scan] != '\n' and last_sp > start) last_sp else @max(fit, @min(start + (std.unicode.utf8ByteSequenceLength(text[start]) catch 1), text.len));
        const next_pos = if (scan < text.len and text[scan] == '\n') scan + 1 else if (scan < text.len and last_sp > start) last_sp + 1 else end;
        while (end > start and text[end - 1] == ' ') : (end -= 1) {}
        var rem = next_pos;
        while (rem < text.len and (text[rem] == ' ' or text[rem] == '\n')) : (rem += 1) {}
        if (cur_y +| lh +| gh > r.y +| r.h and rem < text.len) {
            drawTextPropClipped(canvas, r.x, cur_y, r.w, text[start..text.len], color, bg, style);
            return lines + 1;
        }
        drawTextProp(canvas, alignX(r, measureTextPx(text[start..end], style), align_h), cur_y, text[start..end], color, bg, style);
        lines += 1;
        cur_y = cur_y +| lh;
        pos = next_pos;
    }
    return lines;
}
fn foldUtf8ToAscii(text: []const u8, out: []u8) usize {
    var it = Utf8FoldIter{ .text = text };
    var oi: usize = 0;
    while (oi < out.len) : (oi += 1) {
        const c = it.next() orelse break;
        out[oi] = if (c == MIDDLE_DOT_CODE) '.' else if (c == '\n') ' ' else c;
    }
    return oi;
}
pub fn textWidth(text: []const u8, scale: u8) u16 {
    var folded: [160]u8 = undefined;
    const n = foldUtf8ToAscii(text, &folded);
    if (n == 0) return 0;
    const s: u16 = @max(scale, 1);
    return @intCast(@min(n * @as(usize, 6 * s) - @as(usize, s), std.math.maxInt(u16)));
}

fn drawTextRaw(canvas: anytype, x: u16, y: u16, ascii: []const u8, color: u4, scale: u8, bold: bool) void {
    const s: u16 = @max(scale, 1);
    const dot_w: u16 = if (bold) s +| 1 else s;
    var gx: u16 = x;
    for (ascii) |ch| {
        if (gx >= canvas.width()) break;
        if (ch != ' ') for (glyph5x9(ch), 0..) |bits, ry| {
            const py: u16 = y +| @as(u16, @intCast(ry)) *| s;
            if (bits == 0 or py >= canvas.height()) continue;
            var rx: u16 = 0;
            while (rx < 5) : (rx += 1) if (((bits >> @intCast(4 - rx)) & 1) != 0) safeFillRect(canvas, gx +| rx *| s, py, dot_w, s, color);
        };
        gx = gx +| 6 * s;
    }
}

pub fn drawText(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
    drawTextEx(canvas, x, y, text, color, scale, false);
}
pub fn drawTextBold(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
    drawTextEx(canvas, x, y, text, color, scale, true);
}
pub fn drawTextEx(canvas: anytype, x: u16, y: u16, text: []const u8, color: u4, scale: u8, bold: bool) void {
    var folded: [160]u8 = undefined;
    drawTextRaw(canvas, x, y, folded[0..foldUtf8ToAscii(text, &folded)], color, scale, bold);
}
pub fn drawTextFit(canvas: anytype, x: u16, y: u16, max_w: u16, text: []const u8, color: u4, scale: u8, bold: bool) void {
    const adv: u16 = 6 * @as(u16, @max(scale, 1));
    if (max_w < adv or text.len == 0) return;
    var folded: [160]u8 = undefined;
    const n = foldUtf8ToAscii(text, &folded);
    const max_c: usize = max_w / adv;
    if (n <= max_c or max_c <= 3) return drawTextRaw(canvas, x, y, folded[0..@min(n, max_c)], color, scale, bold);
    @memcpy(folded[max_c - 3 .. max_c], "...");
    drawTextRaw(canvas, x, y, folded[0..max_c], color, scale, bold);
}
pub fn drawTextCentered(canvas: anytype, r: Rect, text: []const u8, color: u4, scale: u8, bold: bool) void {
    const tw = textWidth(text, scale);
    const th: u16 = 7 * @as(u16, @max(scale, 1));
    drawTextFit(canvas, if (r.w > tw) r.x +| (r.w - tw) / 2 else r.x, if (r.h > th) r.y +| (r.h - th) / 2 else r.y, r.w, text, color, scale, bold);
}

/// Quantizes 8-bit grayscale (`0..255`) to 4-bit E-Ink (`0..15`) via ordered 4x4 Bayer dithering.
pub fn bayerGray4(x: u16, y: u16, gray8: u8) u4 {
    const scaled: u16 = @as(u16, gray8) * 15;
    const base: u4 = @intCast(scaled / 255);
    const rem: u16 = scaled % 255;
    return if (rem == 0 or base == 15) base else if ((rem * 16) / 255 > BAYER_4X4[y & 3][x & 3]) base + 1 else base;
}

/// Fills `r` with ordered 4x4 Bayer-dithered 8-bit luminance (`0..255`).
pub fn fillRectDither(canvas: anytype, r: Rect, gray8: u8) void {
    const c = clampRect(r, canvas.width(), canvas.height());
    if (c.w == 0 or c.h == 0) return;
    if ((gray8 % 17) == 0) return safeFillRect(canvas, c.x, c.y, c.w, c.h, @intCast(gray8 / 17));
    var py: u16 = c.y;
    while (py < c.y +| c.h) : (py += 1) {
        var px: u16 = c.x;
        while (px < c.x +| c.w) : (px += 1) safeSetPixel(canvas, px, py, bayerGray4(px, py, gray8));
    }
}

/// Fills a rounded rectangle with ordered 4x4 Bayer-dithered 8-bit luminance (`0..255`).
pub fn fillRoundedRectDither(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, gray8: u8) void {
    if (w == 0 or h == 0) return;
    const r = @min(radius, @min(w / 2, h / 2));
    if (r <= 1) return fillRectDither(canvas, .{ .x = x, .y = y, .w = w, .h = h }, gray8);
    var row: u16 = 0;
    while (row < r) : (row += 1) {
        const ins = cornerInset(r, row);
        fillRectDither(canvas, .{ .x = x +| ins, .y = y +| row, .w = w -| (ins * 2), .h = 1 }, gray8);
        fillRectDither(canvas, .{ .x = x +| ins, .y = y +| (h - 1 - row), .w = w -| (ins * 2), .h = 1 }, gray8);
    }
    if (h > r * 2) fillRectDither(canvas, .{ .x = x, .y = y +| r, .w = w, .h = h - r * 2 }, gray8);
}

/// Draws a smooth ordered-dithered luminance gradient across `r` (`vertical` top->bottom or horizontal left->right).
pub fn drawGradientBand(canvas: anytype, r: Rect, start_gray8: u8, end_gray8: u8, vertical: bool) void {
    const c = clampRect(r, canvas.width(), canvas.height());
    if (c.w == 0 or c.h == 0) return;
    if (start_gray8 == end_gray8) return fillRectDither(canvas, c, start_gray8);
    const s0: i32 = start_gray8;
    const diff: i32 = @as(i32, end_gray8) - s0;
    const denom: i32 = @max(@as(i32, if (vertical) c.h else c.w) - 1, 1);
    var dy: u16 = 0;
    while (dy < c.h) : (dy += 1) {
        var dx: u16 = 0;
        while (dx < c.w) : (dx += 1) {
            const g8: u8 = @intCast(@max(@min(s0 + @divTrunc(diff * @as(i32, if (vertical) dy else dx), denom), 255), 0));
            safeSetPixel(canvas, c.x +| dx, c.y +| dy, bayerGray4(c.x +| dx, c.y +| dy, g8));
        }
    }
}

/// Blits an 8-bit grayscale buffer into `dst` using ordered 4x4 Bayer dithering.
pub fn blitGray8Dither(canvas: anytype, dst: Rect, src: []const u8, src_stride: u16) void {
    const c = clampRect(dst, canvas.width(), canvas.height());
    var dy: u16 = 0;
    while (dy < c.h) : (dy += 1) {
        const off: usize = @as(usize, dy) * src_stride;
        var dx: u16 = 0;
        while (dx < c.w and off + dx < src.len) : (dx += 1) safeSetPixel(canvas, c.x +| dx, c.y +| dy, bayerGray4(c.x +| dx, c.y +| dy, src[off + dx]));
    }
}

fn cornerInset(r: u16, dy: u16) u16 {
    if (r == 0 or dy >= r) return 0;
    const ri: i32 = @intCast(r);
    const dist: i32 = ri - 1 - @as(i32, @intCast(dy));
    const rem: i32 = ri * ri - dist * dist;
    if (rem <= 0) return r;
    const inset: i32 = ri - @as(i32, @intCast(std.math.sqrt(@as(u32, @intCast(rem)))));
    return if (inset > 0) @intCast(inset) else 0;
}

pub fn fillRoundedRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, color: u4) void {
    fillRoundedRectDither(canvas, x, y, w, h, radius, @as(u8, color) * 17);
}

pub fn strokeRoundedRect(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, thickness: u16, color: u4) void {
    if (w == 0 or h == 0) return;
    const t = @max(thickness, 1);
    const r = @min(radius, @min(w / 2, h / 2));
    if (r <= 1) {
        safeFillRect(canvas, x, y, w, @min(t, h), color);
        safeFillRect(canvas, x, (y +| h) -| t, w, @min(t, h), color);
        safeFillRect(canvas, x, y, @min(t, w), h, color);
        safeFillRect(canvas, (x +| w) -| t, y, @min(t, w), h, color);
        return;
    }
    var row: u16 = 0;
    while (row < h) : (row += 1) {
        const dy: u16 = if (row < r) row else if (row >= h - r) h - 1 - row else r;
        const ins = cornerInset(r, dy);
        if (row < t or row >= h -| t) {
            safeFillRect(canvas, x +| ins, y +| row, w -| (ins * 2), 1, color);
        } else {
            const inner_ins = if (dy >= t) cornerInset(r -| t, dy -| t) else r;
            const side_w = @min(@max(t, (inner_ins +| t) -| ins), w -| (ins * 2));
            safeFillRect(canvas, x +| ins, y +| row, side_w, 1, color);
            safeFillRect(canvas, (x +| w) -| (ins +| side_w), y +| row, side_w, 1, color);
        }
    }
}

pub fn drawCard(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, fill: u4, border: u4, thickness: u16, shadow: bool) void {
    if (shadow) fillRoundedRect(canvas, x +| 3, y +| 3, w, h, radius, SILVER);
    fillRoundedRect(canvas, x, y, w, h, radius, fill);
    if (thickness > 0) strokeRoundedRect(canvas, x, y, w, h, radius, thickness, border);
}

/// Draws a subtle elevated paper card with layered Bayer drop shadow (`elevation` 0..3) and top highlight.
pub fn drawCardElevated(canvas: anytype, x: u16, y: u16, w: u16, h: u16, radius: u16, fill: u4, border: u4, elevation: u8) void {
    if (w == 0 or h == 0) return;
    const dark = fill <= DARK_GRAY;
    if (elevation >= 1) {
        const off: u16 = @min(@as(u16, elevation) * 2, 6);
        if (elevation >= 2) fillRoundedRectDither(canvas, x +| off, y +| (off + 2), w, h, radius, if (dark) 28 else 228);
        fillRoundedRectDither(canvas, x +| @max(off / 2, 1), y +| @max(off, 2), w, h, radius, if (dark) 10 else 188);
    }
    fillRoundedRect(canvas, x, y, w, h, radius, fill);
    const bt: u16 = if (elevation >= 3) 2 else 1;
    strokeRoundedRect(canvas, x, y, w, h, radius, bt, border);
    if (!dark and fill < WHITE and w > radius * 2 + 4 and h > 4) safeFillRect(canvas, x +| @max(radius, 2), y +| bt, w -| (@max(radius, 2) * 2), 1, WHITE);
}

pub fn drawPill(canvas: anytype, x: u16, y: u16, w: u16, h: u16, text: []const u8, filled: bool, fg: u4, bg: u4, scale: u8) void {
    fillRoundedRect(canvas, x, y, w, h, h / 2, if (filled) fg else bg);
    if (!filled) strokeRoundedRect(canvas, x, y, w, h, h / 2, 2, fg);
    drawTextCentered(canvas, .{ .x = x, .y = y, .w = w, .h = h }, text, if (filled) bg else fg, scale, filled);
}

pub fn drawRule(canvas: anytype, x: u16, y: u16, w: u16, color: u4, double_rule: bool) void {
    safeFillRect(canvas, x, y, w, 1, color);
    if (double_rule) safeFillRect(canvas, x, y +| 4, w, 1, color);
}

/// Draws a 4-bit grayscale anti-aliased line segment `(x0, y0) -> (x1, y1)` of `thickness` px.
pub fn drawLineAA(canvas: anytype, x0: i32, y0: i32, x1: i32, y1: i32, thickness: u8, fg: u4, bg: u4) void {
    const t: i32 = @max(thickness, 1);
    const cw: i32 = @intCast(canvas.width());
    const ch: i32 = @intCast(canvas.height());
    if (cw == 0 or ch == 0) return;
    const vx: i64 = @as(i64, x1) - x0;
    const vy: i64 = @as(i64, y1) - y0;
    const len2: i64 = vx * vx + vy * vy;
    if (len2 == 0) return fillCircleAA(canvas, x0, y0, @max(@divTrunc(t, 2), 1), fg, bg);
    const pad: i32 = @divTrunc(t, 2) + 2;
    const hw16: i32 = t * 8;
    const xm = @abs(x1 - x0) >= @abs(y1 - y0);
    var a: i32 = @max(@min(if (xm) x0 else y0, if (xm) x1 else y1) - pad, 0);
    const a_hi = @min(@max(if (xm) x0 else y0, if (xm) x1 else y1) + pad, (if (xm) cw else ch) - 1);
    while (a <= a_hi) : (a += 1) {
        const est: i32 = if (xm) y0 + @as(i32, @intCast(@divTrunc(@as(i64, a - x0) * vy, vx))) else x0 + @as(i32, @intCast(@divTrunc(@as(i64, a - y0) * vx, vy)));
        var b: i32 = @max(est - pad - 1, 0);
        const b_hi = @min(est + pad + 1, (if (xm) ch else cw) - 1);
        while (b <= b_hi) : (b += 1) {
            const px = if (xm) a else b;
            const py = if (xm) b else a;
            const wx: i64 = @as(i64, px) - x0;
            const wy: i64 = @as(i64, py) - y0;
            const dot: i64 = wx * vx + wy * vy;
            const d2: u64 = if (dot <= 0) @intCast((wx * wx + wy * wy) * 256) else if (dot >= len2) @intCast(((@as(i64, px) - x1) * (@as(i64, px) - x1) + (@as(i64, py) - y1) * (@as(i64, py) - y1)) * 256) else (@as(u64, @intCast((wx * vy - wy * vx) * (wx * vy - wy * vx))) * 256) / @as(u64, @intCast(len2));
            const diff: i32 = hw16 + 8 - @as(i32, @intCast(std.math.sqrt(d2)));
            if (diff > 0) blendPixelCov16(canvas, @intCast(px), @intCast(py), fg, bg, @intCast(@min(diff, 16)));
        }
    }
}

pub fn drawCircle(canvas: anytype, cx: i32, cy: i32, r: i32, color: u4, filled: bool) void {
    drawRing(canvas, cx, cy, r, if (filled) r else 1, color);
}

pub fn drawRing(canvas: anytype, cx: i32, cy: i32, r: i32, thickness: i32, color: u4) void {
    if (r <= 0 or thickness <= 0) return;
    const cw: i32 = @intCast(canvas.width());
    const ch: i32 = @intCast(canvas.height());
    const ri = @max(r - thickness, 0);
    var dy: i32 = -r;
    while (dy <= r) : (dy += 1) {
        const py = cy + dy;
        if (py < 0 or py >= ch or r * r < dy * dy) continue;
        const do: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(r * r - dy * dy))));
        if (ri * ri <= dy * dy) {
            if (@min(cx + do, cw - 1) >= @max(cx - do, 0)) safeFillRect(canvas, @intCast(@max(cx - do, 0)), @intCast(py), @intCast(@min(cx + do, cw - 1) - @max(cx - do, 0) + 1), 1, color);
        } else {
            const di: i32 = @intCast(std.math.sqrt(@as(u32, @intCast(ri * ri - dy * dy))));
            if (@min(cx - di, cw - 1) >= @max(cx - do, 0)) safeFillRect(canvas, @intCast(@max(cx - do, 0)), @intCast(py), @intCast(@min(cx - di, cw - 1) - @max(cx - do, 0) + 1), 1, color);
            if (@min(cx + do, cw - 1) >= @max(cx + di, 0)) safeFillRect(canvas, @intCast(@max(cx + di, 0)), @intCast(py), @intCast(@min(cx + do, cw - 1) - @max(cx + di, 0) + 1), 1, color);
        }
    }
}

pub fn fillCircleAA(canvas: anytype, cx: i32, cy: i32, r: i32, fg: u4, bg: u4) void {
    if (r > 0) drawArcAA(canvas, cx, cy, r, r, 0, 360, fg, bg);
}
pub fn strokeCircleAA(canvas: anytype, cx: i32, cy: i32, r: i32, thickness: i32, fg: u4, bg: u4) void {
    if (r > 0 and thickness > 0) drawArcAA(canvas, cx, cy, r, @min(thickness, r), 0, 360, fg, bg);
}

/// Draws an anti-aliased circular arc/ring/disk (`start_deg` 0 = 12 o'clock clockwise, `sweep_deg` 0..360).
pub fn drawArcAA(canvas: anytype, cx: i32, cy: i32, r: i32, thickness: i32, start_deg: i16, sweep_deg: u16, fg: u4, bg: u4) void {
    if (r <= 0 or thickness <= 0 or sweep_deg == 0) return;
    const full = sweep_deg >= 360;
    const disk = full and thickness >= r;
    const cw: i32 = @intCast(canvas.width());
    const ch: i32 = @intCast(canvas.height());
    const start4: u16 = @intCast(@mod(@as(i32, start_deg), 360) * 4);
    const sweep4: u16 = @as(u16, @min(sweep_deg, 360)) * 4;
    const r_in: i32 = @max(r - thickness, 0);
    const r_skip: i32 = if (disk) @max(r - 1, 0) else @max(r_in - 1, 0);
    var dy: i32 = -(r + 1);
    while (dy <= r + 1) : (dy += 1) {
        const py = cy + dy;
        const dy2: i64 = @as(i64, dy) * dy;
        const ro2: i64 = @as(i64, r + 1) * (r + 1);
        if (py < 0 or py >= ch or ro2 < dy2) continue;
        const dx_o: i32 = @intCast(std.math.sqrt(@as(u64, @intCast(ro2 - dy2))));
        const rs2: i64 = @as(i64, r_skip) * r_skip;
        const dx_s: i32 = if (r_skip > 0 and rs2 > dy2) @intCast(std.math.sqrt(@as(u64, @intCast(rs2 - dy2)))) else -1;
        if (disk and dx_s >= 0 and @min(cx + dx_s, cw - 1) >= @max(cx - dx_s, 0)) safeFillRect(canvas, @intCast(@max(cx - dx_s, 0)), @intCast(py), @intCast(@min(cx + dx_s, cw - 1) - @max(cx - dx_s, 0) + 1), 1, fg);
        var dx: i32 = -dx_o;
        while (dx <= dx_o) : (dx += 1) {
            if (dx_s >= 0 and dx >= -dx_s and dx <= dx_s) {
                dx = dx_s;
                continue;
            }
            const px = cx + dx;
            if (px < 0 or px >= cw or (!full and (atan2ClockDeg4(dx, dy) + 1440 - start4) % 1440 > sweep4)) continue;
            const d16: i32 = @intCast(std.math.sqrt(@as(u64, @intCast((@as(i64, dx) * dx + dy2) * 256))));
            const cov_o = @max(@min(r * 16 + 8 - d16, 16), 0);
            const cov: u5 = @intCast(if (disk) cov_o else @min(cov_o, @max(@min(d16 - (r_in * 16 - 8), 16), 0)));
            if (cov > 0) blendPixelCov16(canvas, @intCast(px), @intCast(py), fg, bg, cov);
        }
    }
    if (!full and thickness >= 3) {
        const rm = r - @divTrunc(thickness, 2);
        const cr = @divTrunc(thickness, 2);
        const ed: i32 = @as(i32, start_deg) + sweep_deg;
        fillCircleAA(canvas, cx + @divTrunc(rm * sinQ8(start_deg), 255), cy - @divTrunc(rm * cosQ8(start_deg), 255), cr, fg, bg);
        fillCircleAA(canvas, cx + @divTrunc(rm * sinQ8(ed), 255), cy - @divTrunc(rm * cosQ8(ed), 255), cr, fg, bg);
    }
}

/// Draws a complete anti-aliased rotary arc gauge (track + active `permille` 0..1000 fill).
pub fn drawArcGauge(canvas: anytype, cx: i32, cy: i32, r: i32, thickness: i32, start_deg: i16, sweep_deg: u16, permille: u16, fg: u4, track: u4, bg: u4) void {
    if (r <= 0 or thickness <= 0 or sweep_deg == 0) return;
    const sw = @min(sweep_deg, 360);
    drawArcAA(canvas, cx, cy, r, thickness, start_deg, sw, track, bg);
    const active: u16 = @intCast((@as(u32, sw) * @min(permille, 1000) + 500) / 1000);
    if (active > 0) drawArcAA(canvas, cx, cy, r, thickness, start_deg, active, fg, bg);
}

pub fn drawProgressBar(canvas: anytype, x: u16, y: u16, w: u16, h: u16, permille: u16, fg: u4, track_bg: u4, border: u4, rtl: bool) void {
    fillRoundedRect(canvas, x, y, w, h, h / 2, track_bg);
    strokeRoundedRect(canvas, x, y, w, h, h / 2, 1, border);
    const iw = w -| 2;
    const fw: u16 = @intCast((@as(u32, iw) * @min(permille, 1000)) / 1000);
    if (fw > 0) fillRoundedRect(canvas, if (rtl) x +| 1 +| (iw -| fw) else x +| 1, y +| 1, fw, h -| 2, (h -| 2) / 2, fg);
}

pub fn drawSlider(canvas: anytype, x: u16, y: u16, w: u16, h: u16, pct: u8, fg: u4, bg: u4, track: u4) void {
    const th: u16 = @max(@min(h / 3, 10), 6);
    const ty: u16 = y +| (h -| th) / 2;
    fillRoundedRect(canvas, x, ty, w, th, th / 2, track);
    strokeRoundedRect(canvas, x, ty, w, th, th / 2, 1, fg);
    const fw: u16 = @intCast((@as(u32, @min(pct, 100)) * w) / 100);
    if (fw > 0) fillRoundedRect(canvas, x, ty, fw, th, th / 2, fg);
    const kr: i32 = @max(@as(i32, @intCast(h / 2)) - 1, 10);
    const cx: i32 = @as(i32, @intCast(x)) + fw;
    const cy: i32 = @as(i32, @intCast(y)) + @as(i32, @intCast(h / 2));
    fillCircleAA(canvas, cx, cy, kr, bg, bg);
    strokeCircleAA(canvas, cx, cy, kr, 3, fg, bg);
    fillCircleAA(canvas, cx, cy, @max(@divTrunc(kr, 3), 3), fg, bg);
}

pub fn drawToggle(canvas: anytype, x: u16, y: u16, on: bool, fg: u4, bg: u4) void {
    fillRoundedRect(canvas, x, y, 96, 44, 22, if (on) fg else bg);
    if (!on) strokeRoundedRect(canvas, x, y, 96, 44, 22, 2, fg);
    fillCircleAA(canvas, @as(i32, @intCast(x)) + (if (on) @as(i32, 72) else 24), @as(i32, @intCast(y)) + 22, if (on) 15 else 14, if (on) bg else fg, if (on) fg else bg);
}

fn drawSegs16(canvas: anytype, ix: i32, iy: i32, si: i32, segs: []const [4]u8, t: u8, fg: u4, bg: u4) void {
    for (segs) |sg| drawLineAA(canvas, ix + @divTrunc(si * sg[0], 16), iy + @divTrunc(si * sg[1], 16), ix + @divTrunc(si * sg[2], 16), iy + @divTrunc(si * sg[3], 16), t, fg, bg);
}

pub fn drawChevron(canvas: anytype, x: u16, y: u16, size: u16, dir: ChevronDir, color: u4) void {
    const t: u8 = @intCast(@max(@min(size / 8, 4), 2));
    const bg: u4 = if (color <= SLATE) WHITE else BLACK;
    const segs: [2][4]u8 = switch (dir) {
        .right => .{ .{ 4, 2, 12, 8 }, .{ 12, 8, 4, 14 } },
        .left => .{ .{ 12, 2, 4, 8 }, .{ 4, 8, 12, 14 } },
        .down => .{ .{ 2, 4, 8, 12 }, .{ 8, 12, 14, 4 } },
        .up => .{ .{ 2, 12, 8, 4 }, .{ 8, 4, 14, 12 } },
    };
    drawSegs16(canvas, @intCast(x), @intCast(y), @max(@as(i32, @intCast(size)), 8), &segs, t, color, bg);
}

/// Draws a battery icon with proportional charge fill (`pct` 0..100) and optional charging bolt.
pub fn drawBatteryIcon(canvas: anytype, x: u16, y: u16, size: u16, pct: u8, charging: bool, fg: u4, bg: u4) void {
    if (size < 12) return;
    const bw: u16 = size * 3 / 4;
    const bh: u16 = size / 2;
    const bx: u16 = x +| 2;
    const by: u16 = y +| (size -| bh) / 2;
    const st: u16 = if (size >= 28) 2 else 1;
    strokeRoundedRect(canvas, bx, by, bw, bh, 3, st, fg);
    fillRoundedRect(canvas, bx +| bw, by +| (bh -| @max(bh / 2, 4)) / 2, @max(size / 10, 2), @max(bh / 2, 4), 1, fg);
    const pad = st + 2;
    const fw: u16 = @intCast((@as(u32, bw -| pad * 2) * @min(pct, 100) + 50) / 100);
    if (fw > 0 and bh > pad * 2) fillRoundedRect(canvas, bx +| pad, by +| pad, fw, bh -| pad * 2, 1, if (pct <= 15) blendGray4(fg, bg, 10) else fg);
    if (charging and size >= 20) drawSegs16(canvas, @intCast(bx), @intCast(by), @intCast(bh), &.{ .{ 11, 2, 6, 8 }, .{ 6, 8, 10, 8 }, .{ 10, 8, 5, 14 } }, 2, if (pct >= 50) bg else fg, fg);
}

/// Draws a transparent Wi-Fi signal arc icon (`bars` 0..3) using anti-aliased upper arcs.
pub fn drawWifiIcon(canvas: anytype, x: u16, y: u16, size: u16, bars: u8, fg: u4, bg: u4) void {
    if (size < 12) return;
    const s: i32 = @intCast(size);
    const cx: i32 = @as(i32, @intCast(x)) + @divTrunc(s, 2);
    const by: i32 = @as(i32, @intCast(y)) + @divTrunc(s * 4, 5);
    const tk: i32 = @max(@divTrunc(s, 12), 2);
    const muted = blendGray4(fg, bg, 4);
    drawArcAA(canvas, cx, by, @divTrunc(s * 9, 16), tk, -46, 92, if (bars >= 3) fg else muted, bg);
    drawArcAA(canvas, cx, by, @divTrunc(s * 6, 16), tk, -46, 92, if (bars >= 2) fg else muted, bg);
    drawArcAA(canvas, cx, by, @divTrunc(s * 3, 16), tk, -44, 88, if (bars >= 1) fg else muted, bg);
    fillCircleAA(canvas, cx, by, @max(@divTrunc(s, 11), 2), if (bars >= 1) fg else muted, bg);
}

fn drawRadialSpokes(canvas: anytype, cx: i32, cy: i32, r0: i32, r1: i32, t: u8, fg: u4, bg: u4) void {
    var deg: i32 = 0;
    while (deg < 360) : (deg += 45) drawLineAA(canvas, cx + @divTrunc(r0 * sinQ8(deg), 255), cy - @divTrunc(r0 * cosQ8(deg), 255), cx + @divTrunc(r1 * sinQ8(deg), 255), cy - @divTrunc(r1 * cosQ8(deg), 255), t, fg, bg);
}

fn drawTriH(canvas: anytype, x: u16, y: u16, h: u16, point_right: bool, fg: u4) void {
    var row: u16 = 0;
    while (row < h) : (row += 1) {
        const w: u16 = @max((if (row < h / 2) row else h - 1 - row) + 2, 2);
        safeFillRect(canvas, if (point_right) x else x -| w, y +| row, w, 1, fg);
    }
}

/// Draws crisp monochrome geometric vector icons scaled cleanly to `size` x `size`.
pub fn drawIcon(canvas: anytype, kind: IconKind, x: u16, y: u16, size: u16, fg: u4, bg: u4) void {
    if (size < 12) return;
    const s = size;
    const si: i32 = @intCast(s);
    const ix: i32 = @intCast(x);
    const iy: i32 = @intCast(y);
    const cx: i32 = ix + @divTrunc(si, 2);
    const cy: i32 = iy + @divTrunc(si, 2);
    const t: u8 = @intCast(@max(@min(s / 12, 4), 2));
    const ti: i32 = @intCast(t);

    switch (kind) {
        .book => {
            strokeRoundedRect(canvas, x +| s / 10, y +| s / 6, s -| s / 5, s * 2 / 3, 3, t, fg);
            drawSegs16(canvas, ix, iy, si, &.{ .{ 8, 3, 8, 13 }, .{ 3, 6, 6, 6 }, .{ 3, 9, 6, 9 }, .{ 10, 6, 13, 6 }, .{ 10, 9, 13, 9 } }, @max(t -| 1, 1), fg, bg);
            safeFillRect(canvas, x +| s * 7 / 10, y +| s / 6, @max(s / 10, 3), s / 6, fg);
        },
        .music => {
            const nr: i32 = @max(@divTrunc(si, 8), 3);
            fillCircleAA(canvas, ix + @divTrunc(si * 5, 16), iy + @divTrunc(si * 12, 16), nr, fg, bg);
            fillCircleAA(canvas, ix + @divTrunc(si * 11, 16), iy + @divTrunc(si * 10, 16), nr, fg, bg);
            drawSegs16(canvas, ix, iy, si, &.{ .{ 7, 12, 7, 4 }, .{ 13, 10, 13, 3 }, .{ 7, 4, 13, 3 } }, t, fg, bg);
        },
        .vinyl => {
            const ro = @divTrunc(si * 4, 9);
            const gr = blendGray4(fg, bg, 6);
            strokeCircleAA(canvas, cx, cy, ro, ti, fg, bg);
            strokeCircleAA(canvas, cx, cy, @divTrunc(ro * 3, 4), 1, gr, bg);
            strokeCircleAA(canvas, cx, cy, @divTrunc(ro * 9, 16), 1, gr, bg);
            drawArcAA(canvas, cx, cy, @divTrunc(ro * 13, 16), 2, -55, 40, fg, bg);
            strokeCircleAA(canvas, cx, cy, @max(@divTrunc(ro, 3), 3), ti, fg, bg);
            fillCircleAA(canvas, cx, cy, @max(@divTrunc(si, 14), 2), fg, bg);
        },
        .camera => {
            fillRoundedRect(canvas, x +| s / 5, y +| s / 6, s / 3, s / 7, 2, fg);
            strokeRoundedRect(canvas, x +| s / 10, y +| s * 7 / 24, s * 4 / 5, s * 7 / 12, 5, t, fg);
            fillCircleAA(canvas, ix + @divTrunc(si * 3, 4), iy + @divTrunc(si * 5, 12), @max(@divTrunc(si, 16), 2), fg, bg);
            strokeCircleAA(canvas, cx, cy + @divTrunc(si, 12), @divTrunc(si * 7, 32), ti, fg, bg);
            fillCircleAA(canvas, cx, cy + @divTrunc(si, 12), @max(@divTrunc(si, 12), 2), fg, bg);
        },
        .settings => {
            const rr = @divTrunc(si * 5, 16);
            strokeCircleAA(canvas, cx, cy, rr, @max(ti, 2), fg, bg);
            strokeCircleAA(canvas, cx, cy, @max(@divTrunc(si, 8), 2), 1, fg, bg);
            drawRadialSpokes(canvas, cx, cy, rr - 1, @divTrunc(si * 7, 16), @max(t, 2), fg, bg);
        },
        .wifi => drawWifiIcon(canvas, x, y, s, 3, fg, bg),
        .bluetooth => drawSegs16(canvas, ix, iy, si, &.{ .{ 8, 2, 8, 14 }, .{ 8, 2, 12, 5 }, .{ 12, 5, 4, 11 }, .{ 4, 5, 12, 11 }, .{ 12, 11, 8, 14 } }, t, fg, bg),
        .display, .warmth, .sun => {
            const rc = @max(@divTrunc(si, 5), 3);
            if (kind == .display) strokeCircleAA(canvas, cx, cy, rc, ti, fg, bg) else fillCircleAA(canvas, cx, cy, rc, fg, bg);
            drawRadialSpokes(canvas, cx, cy, rc + @max(@divTrunc(si, 10), 3), @divTrunc(si * 7, 16), @max(t -| 1, 2), fg, bg);
        },
        .cool, .moon => {
            const rm = @max(@divTrunc(si * 3, 8), 5);
            fillCircleAA(canvas, cx, cy, rm, fg, bg);
            fillCircleAA(canvas, cx + @divTrunc(si, 6), cy - @divTrunc(si, 10), @max(@divTrunc(rm * 4, 5), 4), bg, bg);
        },
        .battery => drawBatteryIcon(canvas, x, y, s, 75, false, fg, bg),
        .storage => {
            strokeRoundedRect(canvas, x +| s / 5, y +| s / 8, s * 3 / 5, s * 3 / 4, 3, t, fg);
            drawSegs16(canvas, ix, iy, si, &.{ .{ 5, 4, 5, 7 }, .{ 8, 4, 8, 7 }, .{ 11, 4, 11, 7 } }, 2, fg, bg);
        },
        .thermal => {
            fillCircleAA(canvas, cx, iy + @divTrunc(si * 3, 4), @max(@divTrunc(si, 6), 4), fg, bg);
            strokeRoundedRect(canvas, x +| s / 2 -| 4, y +| s / 8, 8, s * 5 / 8, 4, 2, fg);
            safeFillRect(canvas, x +| s / 2 -| 2, y +| s / 3, 4, s * 3 / 8, fg);
        },
        .ota => drawSegs16(canvas, ix, iy, si, &.{ .{ 8, 2, 8, 11 }, .{ 4, 8, 8, 12 }, .{ 12, 8, 8, 12 }, .{ 3, 14, 13, 14 } }, t, fg, bg),
        .info => {
            strokeCircleAA(canvas, cx, cy, @divTrunc(si * 2, 5), ti, fg, bg);
            fillCircleAA(canvas, cx, iy + @divTrunc(si * 3, 10), @max(@divTrunc(si, 14), 2), fg, bg);
            drawSegs16(canvas, ix, iy, si, &.{.{ 8, 7, 8, 11 }}, t, fg, bg);
        },
        .reset => {
            drawArcAA(canvas, cx, cy, @divTrunc(si * 3, 8), ti, 35, 290, fg, bg);
            drawSegs16(canvas, ix, iy, si, &.{ .{ 9, 3, 12, 5 }, .{ 12, 2, 12, 5 } }, t, fg, bg);
        },
        .play => {
            const ht: u16 = s * 2 / 3;
            var row: u16 = 0;
            while (row < ht) : (row += 1) safeFillRect(canvas, x +| s * 7 / 24, y +| (s -| ht) / 2 +| row, @max((if (row < ht / 2) row else ht - 1 - row) * 2 + 2, 2), 1, fg);
        },
        .pause => {
            const bw: u16 = @max(s / 5, 4);
            const bh: u16 = s * 2 / 3;
            fillRoundedRect(canvas, x +| s / 4, y +| (s -| bh) / 2, bw, bh, 2, fg);
            fillRoundedRect(canvas, x +| s -| s / 4 -| bw, y +| (s -| bh) / 2, bw, bh, 2, fg);
        },
        .prev, .next => {
            const bh: u16 = s * 3 / 5;
            const py = y +| (s -| bh) / 2;
            const bw: u16 = @max(s / 8, 3);
            fillRoundedRect(canvas, if (kind == .prev) x +| s / 5 else x +| s * 4 / 5 -| bw, py, bw, bh, 1, fg);
            drawTriH(canvas, if (kind == .prev) x +| s * 4 / 5 else x +| s / 5, py, bh, kind == .next, fg);
        },
        .check => drawSegs16(canvas, ix, iy, si, &.{ .{ 3, 9, 6, 12 }, .{ 6, 12, 13, 4 } }, @max(t, 3), fg, bg),
        .back => drawChevron(canvas, x, y, s, .left, fg),
        .shuffle => drawSegs16(canvas, ix, iy, si, &.{ .{ 2, 5, 8, 11 }, .{ 8, 11, 14, 11 }, .{ 2, 11, 8, 5 }, .{ 8, 5, 14, 5 }, .{ 12, 3, 14, 5 }, .{ 12, 7, 14, 5 }, .{ 12, 9, 14, 11 }, .{ 12, 13, 14, 11 } }, t, fg, bg),
        .repeat => {
            strokeRoundedRect(canvas, x +| s / 6, y +| s / 4, s * 2 / 3, s / 2, @max(s / 6, 4), t, fg);
            drawSegs16(canvas, ix, iy, si, &.{ .{ 9, 2, 11, 4 }, .{ 9, 6, 11, 4 }, .{ 7, 10, 5, 12 }, .{ 7, 14, 5, 12 } }, t, fg, bg);
        },
        .bookmark => {
            const bw: u16 = s / 2;
            const bh: u16 = s * 3 / 4;
            const bx: u16 = x +| (s -| bw) / 2;
            const by: u16 = y +| s / 8;
            fillRoundedRect(canvas, bx, by, bw, bh, 2, fg);
            var row: u16 = 0;
            while (row < @max(bh / 4, 4)) : (row += 1) safeFillRect(canvas, bx +| (bw -| @min((row + 1) * 2, bw -| 4)) / 2, by +| bh -| 1 -| row, @min((row + 1) * 2, bw -| 4), 1, bg);
        },
        .toc => for ([_]i32{ iy + @divTrunc(si, 4), cy, iy + @divTrunc(si * 3, 4) }) |ry| {
            fillCircleAA(canvas, ix + @divTrunc(si * 7, 32), ry, @max(@divTrunc(si, 12), 2), fg, bg);
            fillRoundedRect(canvas, x +| s * 3 / 8, @intCast(@max(ry - @divTrunc(ti, 2), 0)), s / 2, @max(t, 2), 1, fg);
        },
        .sliders => for ([_]i32{ iy + @divTrunc(si, 4), cy, iy + @divTrunc(si * 3, 4) }, [_]i32{ ix + @divTrunc(si * 3, 8), ix + @divTrunc(si * 5, 8), ix + @divTrunc(si * 7, 16) }) |ry, kx| {
            const kr: i32 = @max(@divTrunc(si, 9), 3);
            safeFillRect(canvas, x +| s / 8, @intCast(@max(ry - 1, 0)), s * 3 / 4, 2, fg);
            fillCircleAA(canvas, kx, ry, kr, bg, bg);
            strokeCircleAA(canvas, kx, ry, kr, @max(ti - 1, 2), fg, bg);
        },
        .jack_35, .jack_44 => {
            const bal = kind == .jack_44;
            const gw: u16 = if (bal) @max(s * 7 / 16, 8) else @max(s * 5 / 16, 6);
            const sw: u16 = if (bal) @max(s / 4, 6) else @max(s / 6, 4);
            const gh: u16 = s * 5 / 12;
            const gy: u16 = y +| s -| gh -| s / 12;
            const sx: u16 = x +| (s -| sw) / 2;
            const sy: u16 = gy -| gh;
            fillRoundedRect(canvas, x +| (s -| gw) / 2, gy, gw, gh, if (bal) 3 else 2, fg);
            fillRoundedRect(canvas, sx, sy, sw, gh, if (bal) 2 else 1, fg);
            const rings: u16 = if (bal) 4 else 2;
            var ri: u16 = 1;
            while (ri <= rings) : (ri += 1) safeFillRect(canvas, sx, sy +| (gh * ri) / (rings + 1), sw, 1, bg);
            if (bal) {
                safeFillRect(canvas, x +| (s -| gw) / 2 +| 2, gy +| gh / 3, gw -| 4, 1, bg);
                safeFillRect(canvas, x +| (s -| gw) / 2 +| 2, gy +| gh * 2 / 3, gw -| 4, 1, bg);
            } else fillCircleAA(canvas, cx, @intCast(sy), @max(@as(i32, @intCast(sw / 2)), 2), fg, bg);
        },
    }
}

/// Packed 4-bit grayscale framebuffer canvas (`2 pixels/byte`, high nibble = even X).
pub const Canvas = struct {
    w: u16,
    h: u16,
    pixels: []u8,
    oob_writes: u32 = 0,

    pub fn init(w: u16, h: u16, pixels: []u8) Canvas {
        return .{ .w = w, .h = h, .pixels = pixels };
    }
    pub fn width(self: *const Canvas) u16 {
        return self.w;
    }
    pub fn height(self: *const Canvas) u16 {
        return self.h;
    }
    pub fn clear(self: *Canvas, color: u4) void {
        @memset(self.pixels, (@as(u8, color) << 4) | color);
    }
    pub fn setPixel(self: *Canvas, x: u16, y: u16, color: u4) void {
        const idx: usize = (@as(usize, y) * self.w + x) / 2;
        if (x >= self.w or y >= self.h or idx >= self.pixels.len) {
            self.oob_writes += 1;
            return;
        }
        self.pixels[idx] = if ((x & 1) == 0) (self.pixels[idx] & 0x0F) | (@as(u8, color) << 4) else (self.pixels[idx] & 0xF0) | color;
    }
    pub fn getPixel(self: *const Canvas, x: u16, y: u16) u4 {
        const idx: usize = (@as(usize, y) * self.w + x) / 2;
        if (x >= self.w or y >= self.h or idx >= self.pixels.len) return WHITE;
        return if ((x & 1) == 0) @truncate(self.pixels[idx] >> 4) else @truncate(self.pixels[idx] & 0x0F);
    }
    pub fn fillRect(self: *Canvas, r: Rect, color: u4) void {
        const c = clampRect(r, self.w, self.h);
        var y: u32 = c.y;
        while (y < @as(u32, c.y) + c.h) : (y += 1) {
            var x: u32 = c.x;
            while (x < @as(u32, c.x) + c.w) : (x += 1) self.setPixel(@intCast(x), @intCast(y), color);
        }
    }
    pub fn strokeRect(self: *Canvas, r: Rect, thickness: u16, color: u4) void {
        const t = @max(thickness, 1);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = r.w, .h = @min(t, r.h) }, color);
        self.fillRect(.{ .x = r.x, .y = (r.y +| r.h) -| t, .w = r.w, .h = @min(t, r.h) }, color);
        self.fillRect(.{ .x = r.x, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
        self.fillRect(.{ .x = (r.x +| r.w) -| t, .y = r.y, .w = @min(t, r.w), .h = r.h }, color);
    }
    pub fn drawHLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
        self.fillRect(.{ .x = x, .y = y, .w = len, .h = 1 }, color);
    }
    pub fn drawVLine(self: *Canvas, x: u16, y: u16, len: u16, color: u4) void {
        self.fillRect(.{ .x = x, .y = y, .w = 1, .h = len }, color);
    }
    pub fn drawText(self: *Canvas, x: u16, y: u16, text: []const u8, color: u4, scale: u8) void {
        drawTextEx(self, x, y, text, color, scale, false);
    }
    pub fn blitGray8(self: *Canvas, dst: Rect, src: []const u8, src_stride: u16) void {
        var dy: u16 = 0;
        while (dy < dst.h) : (dy += 1) {
            const off: usize = @as(usize, dy) * src_stride;
            var dx: u16 = 0;
            while (dx < dst.w and off + dx < src.len) : (dx += 1) self.setPixel(dst.x +| dx, dst.y +| dy, @truncate(src[off + dx] >> 4));
        }
    }
    pub fn blitGray8Dither(self: *Canvas, dst: Rect, src: []const u8, src_stride: u16) void {
        self_mod.blitGray8Dither(self, dst, src, src_stride);
    }
    pub fn crc32(self: *const Canvas) u32 {
        return std.hash.Crc32.hash(self.pixels);
    }
};

test "canvas4 audited 5x9 font descenders (g, j, p, q, y) and uppercase P vs lowercase p" {
    for ([_]u8{ 'p', 'g', 'q', 'y' }) |ch| {
        const g = glyph5x9(ch);
        try std.testing.expectEqual(@as(u8, 0), g[0]);
        try std.testing.expectEqual(@as(u8, 0), g[1]);
        try std.testing.expect(g[7] != 0 or g[8] != 0);
    }
    const gj = glyph5x9('j');
    try std.testing.expect(gj[0] != 0 and gj[1] == 0 and gj[7] != 0 and gj[8] != 0);
    const gP = glyph5x9('P');
    try std.testing.expect(gP[0] != 0 and gP[7] == 0 and gP[8] == 0 and !std.mem.eql(u8, &gP, &glyph5x9('p')));
    var ch: u8 = 0x21;
    while (ch <= 0x7E) : (ch += 1) {
        var sum: u16 = 0;
        for (glyph5x9(ch)) |row| sum += row;
        try std.testing.expect(sum > 0);
    }
}

test "canvas4 Stage 4A proportional 8x14 typography metrics, descenders, AA, align, and wrapping" {
    try std.testing.expect(glyph8x14('i').advance < glyph8x14('a').advance);
    try std.testing.expect(glyph8x14('a').advance < glyph8x14('W').advance);
    for ("0123456789") |d| try std.testing.expectEqual(@as(u8, 7), glyph8x14(d).advance);
    for ([_]u8{ 'g', 'p', 'q', 'y' }) |ch| {
        const g = glyph8x14(ch);
        try std.testing.expectEqual(@as(u8, 0), g.rows[0]);
        try std.testing.expectEqual(@as(u8, 0), g.rows[3]);
        try std.testing.expect(g.rows[11] != 0 and g.rows[13] != 0);
    }
    const gj = glyph8x14('j');
    try std.testing.expect(gj.rows[1] != 0 and gj.rows[3] == 0 and gj.rows[13] != 0);
    var ch: u8 = 0x21;
    while (ch <= 0x7E) : (ch += 1) {
        const g = glyph8x14(ch);
        var sum: u32 = 0;
        for (g.rows) |r| sum += r;
        try std.testing.expect(sum > 0 and g.advance >= 3 and g.advance <= 9);
    }

    const st = FontStyle{ .scale = 2, .bold = false, .aa = true };
    try std.testing.expect(measureTextPx("ill", st) < measureTextPx("MWW", st));
    try std.testing.expectEqual(@as(u16, 32), fontLineHeight(st));

    var fb: [(320 * 160) / 2]u8 = undefined;
    var canvas = Canvas.init(320, 160, &fb);
    canvas.clear(WHITE);
    drawTextAligned(&canvas, .{ .x = 8, .y = 8, .w = 304, .h = 36 }, "FLAC \xC2\xB7 96kHz/24-bit", .center, BLACK, WHITE, .{ .scale = 2, .bold = false, .aa = true });
    var has_aa = false;
    var y: u16 = 8;
    while (y < 44) : (y += 1) {
        var x: u16 = 8;
        while (x < 312) : (x += 1) {
            const p = canvas.getPixel(x, y);
            if (p > BLACK and p < WHITE) has_aa = true;
        }
    }
    try std.testing.expect(has_aa);
    const lines = drawTextWrapped(
        &canvas,
        .{ .x = 12, .y = 52, .w = 296, .h = 96 },
        "Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do.",
        .left,
        INK,
        WHITE,
        .{ .scale = 1, .aa = false },
    );
    try std.testing.expect(lines >= 2 and lines <= 6);
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
}

test "canvas4 Stage 4A Bayer dithering, gradients, AA circles/arcs/gauges, elevated cards, and 31 icons" {
    try std.testing.expectEqual(@as(u4, 0), bayerGray4(3, 2, 0));
    try std.testing.expectEqual(@as(u4, 15), bayerGray4(1, 3, 255));
    try std.testing.expectEqual(@as(u4, 8), bayerGray4(0, 0, 8 * 17));
    try std.testing.expectEqual(@as(u4, 8), bayerGray4(3, 3, 8 * 17));

    var fb: [(320 * 240) / 2]u8 = undefined;
    var canvas = Canvas.init(320, 240, &fb);
    canvas.clear(WHITE);
    drawCardElevated(&canvas, 10, 10, 140, 90, 12, PAPER_WARM, BLACK, 2);
    fillRoundedRectDither(&canvas, 160, 10, 140, 40, 10, 196);
    drawGradientBand(&canvas, .{ .x = 160, .y = 56, .w = 140, .h = 44 }, 32, 240, false);
    fillCircleAA(&canvas, 50, 145, 28, BLACK, WHITE);
    strokeCircleAA(&canvas, 120, 145, 28, 4, BLACK, WHITE);
    drawArcGauge(&canvas, 195, 145, 30, 6, -135, 270, 680, BLACK, LIGHT_GRAY, WHITE);
    drawLineAA(&canvas, 245, 120, 305, 170, 3, BLACK, WHITE);
    try std.testing.expect(canvas.getPixel(162, 70) < canvas.getPixel(296, 70));

    const all_icons = std.enums.values(IconKind);
    try std.testing.expectEqual(@as(usize, 31), all_icons.len);
    for (all_icons, 0..) |kind, idx| {
        drawIcon(&canvas, kind, @intCast((idx % 10) * 30 + 4), @intCast(184 + (idx / 10) * 18), 24, BLACK, WHITE);
    }
    drawBatteryIcon(&canvas, 250, 200, 32, 62, true, BLACK, WHITE);
    drawWifiIcon(&canvas, 286, 200, 32, 2, BLACK, WHITE);
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);

    const MinCanvas = struct {
        fills: u32 = 0,
        pub fn width(_: *const @This()) u16 {
            return 128;
        }
        pub fn height(_: *const @This()) u16 {
            return 128;
        }
        pub fn fillRect(self: *@This(), _: Rect, _: u4) void {
            self.fills += 1;
        }
    };
    var mc = MinCanvas{};
    drawTextAligned(&mc, .{ .x = 4, .y = 4, .w = 120, .h = 32 }, "Hello", .center, BLACK, WHITE, .{ .scale = 2, .aa = true });
    drawArcGauge(&mc, 64, 80, 24, 4, -135, 270, 500, BLACK, SILVER, WHITE);
    drawIcon(&mc, .vinyl, 10, 90, 28, BLACK, WHITE);
    drawIcon(&mc, .jack_44, 50, 90, 28, BLACK, WHITE);
    try std.testing.expect(mc.fills > 20);
}

test "canvas4 primitives, rounded cards, icons, sliders, toggles, clampRect, and utf8SafeLen" {
    var fb: [(160 * 120) / 2]u8 = undefined;
    var canvas = Canvas.init(160, 120, &fb);
    canvas.clear(WHITE);
    const crc_clear = canvas.crc32();

    drawCard(&canvas, 8, 8, 144, 104, 12, PAPER_WARM, BLACK, 2, true);
    drawTextBold(&canvas, 16, 16, "peeped upon", BLACK, 2);
    drawPill(&canvas, 16, 44, 80, 24, "SYNC", true, BLACK, WHITE, 1);
    drawSlider(&canvas, 16, 76, 120, 24, 60, BLACK, WHITE, PAPER_TINT);
    drawIcon(&canvas, .book, 112, 40, 28, BLACK, PAPER_WARM);
    try std.testing.expect(crc_clear != canvas.crc32());
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);

    var gray8: [16]u8 = .{ 0x00, 0x40, 0x80, 0xC0, 0xF0, 0x20, 0x60, 0xA0, 0xE0, 0x10, 0x50, 0x90, 0xD0, 0x30, 0x70, 0xB0 };
    canvas.blitGray8(.{ .x = 8, .y = 18, .w = 4, .h = 4 }, &gray8, 4);
    try std.testing.expectEqual(@as(u4, 0), canvas.getPixel(8, 18));
    try std.testing.expectEqual(@as(u4, 4), canvas.getPixel(9, 18));

    const cl = clampRect(.{ .x = 60, .y = 30, .w = 20, .h = 20 }, 64, 32);
    try std.testing.expectEqual(@as(u16, 4), cl.w);
    try std.testing.expectEqual(@as(u16, 2), cl.h);
    try std.testing.expectEqual(@as(usize, 2), utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), utf8SafeLen("hi\xE2\x82\xAC"));
}
