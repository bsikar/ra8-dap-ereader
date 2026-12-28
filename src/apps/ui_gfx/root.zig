//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic UI graphics engine (`ui_gfx`) for `ra8-dap-ereader`.
//! Replaces `canvas: anytype` + raw `u4` pixel coupling with `Surface`, `Color`,
//! `PixelFormat`, `Theme`, `Rect` layout combinators, pre-baked 4-bit AA
//! Liberation 2 fonts (`fonts_pack.bin`), and paged CJK/multilingual atlas support.

const std = @import("std");

pub const surface = @import("surface.zig");
pub const theme = @import("theme.zig");
pub const font_data = @import("font_data.zig");
pub const cjk_atlas = @import("cjk_atlas.zig");
pub const font = @import("font.zig");
pub const primitives = @import("primitives.zig");
pub const icons = @import("icons.zig");
pub const fmt = @import("fmt.zig");
pub const chrome = @import("chrome.zig");
pub const keyboard = @import("keyboard.zig");
pub const sleep_screen = @import("sleep_screen.zig");
pub const mock_os = @import("mock_os.zig");

pub const PixelFormat = surface.PixelFormat;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const Surface = surface.Surface;
pub const BAYER_4X4 = surface.BAYER_4X4;
pub const bayerGray4 = surface.bayerGray4;

pub const Theme = theme.Theme;
pub const FontRole = theme.FontRole;

/// Lightweight per-frame render context passed to app renderers (future global UI
/// parameters like font-scale multiplier or high-contrast flags are a 1-field edit).
pub const RenderCtx = struct {
    surf: *Surface,
    theme: *const Theme,

    pub inline fn font(self: RenderCtx, role: FontRole) FontId {
        return self.theme.font(role);
    }

    pub inline fn bounds(self: RenderCtx) Rect {
        return self.surf.bounds();
    }
};

pub const FontId = font.FontId;
pub const TextAlign = font.TextAlign;
pub const lineHeight = font.lineHeight;
pub const ascent = font.ascent;
pub const measureText = font.measureText;
pub const drawText = font.drawText;
pub const drawTextAligned = font.drawTextAligned;
pub const drawTextWrapped = font.drawTextWrapped;
pub const utf8SafeLen = font.utf8SafeLen;
pub const copyUtf8Trunc = font.copyUtf8Trunc;
pub const copyTrunc = fmt.copyTrunc;
pub const copyTruncZero = fmt.copyTruncZero;
pub const copyBounded = fmt.copyBounded;
pub const copyUtf8Bounded = fmt.copyUtf8Bounded;

pub const CjkAtlas = cjk_atlas.CjkAtlas;
pub const AtlasReadHook = cjk_atlas.AtlasReadHook;
pub const AtlasHeader = cjk_atlas.AtlasHeader;
pub const AtlasGlyph = cjk_atlas.AtlasGlyph;
pub const AtlasSliceReader = cjk_atlas.SliceReader;
pub const attachCjkAtlas = font.attachCjkAtlas;
pub const detachCjkAtlas = font.detachCjkAtlas;
pub const attachedCjkAtlas = font.attachedCjkAtlas;

pub const ChevronDir = primitives.ChevronDir;
pub const fillRectDither = primitives.fillRectDither;
pub const fillRectScrim = primitives.fillRectScrim;
pub const fillRoundedRect = primitives.fillRoundedRect;
pub const fillRoundedRectDither = primitives.fillRoundedRectDither;
pub const strokeRoundedRect = primitives.strokeRoundedRect;
pub const drawGradientBand = primitives.drawGradientBand;
pub const drawCard = primitives.drawCard;
pub const drawCardElevated = primitives.drawCardElevated;
pub const drawPill = primitives.drawPill;
pub const drawRule = primitives.drawRule;
pub const drawLineAA = primitives.drawLineAA;
pub const fillCircleAA = primitives.fillCircleAA;
pub const strokeCircleAA = primitives.strokeCircleAA;
pub const drawArcAA = primitives.drawArcAA;
pub const drawArcGauge = primitives.drawArcGauge;
pub const drawProgressBar = primitives.drawProgressBar;
pub const drawSlider = primitives.drawSlider;
pub const drawToggle = primitives.drawToggle;
pub const drawChevron = primitives.drawChevron;

pub const IconKind = icons.IconKind;
pub const drawIcon = icons.drawIcon;
pub const drawBatteryIcon = icons.drawBatteryIcon;
pub const drawWifiIcon = icons.drawWifiIcon;

test "ui_gfx Rect layout combinators and Color conversions" {
    const root = Rect.init(0, 0, 1072, 1408);
    try std.testing.expect(root.contains(0, 0));
    try std.testing.expect(root.contains(1071, 1407));
    try std.testing.expect(!root.contains(-1, 10));
    try std.testing.expect(!root.contains(1072, 10));

    const hdr_split = root.splitTop(68);
    try std.testing.expectEqual(@as(u16, 68), hdr_split.top.h);
    try std.testing.expectEqual(@as(u16, 68), hdr_split.rest.y);
    try std.testing.expectEqual(@as(u16, 1340), hdr_split.rest.h);

    const bot_split = hdr_split.rest.splitBottom(76);
    try std.testing.expectEqual(@as(u16, 1332), bot_split.bottom.y);
    try std.testing.expectEqual(@as(u16, 1264), bot_split.rest.h);

    const lr = bot_split.rest.insetXY(28, 16);
    const left_s = lr.splitLeft(300);
    const right_s = left_s.rest.splitRight(200);
    try std.testing.expectEqual(@as(u16, 300), left_s.left.w);
    try std.testing.expectEqual(@as(u16, 200), right_s.right.w);

    const c0 = lr.gridCell(2, 2, 0, 0, 28, 28);
    const c1 = lr.gridCell(2, 2, 1, 1, 28, 28);
    try std.testing.expectEqual(c0.w, c1.w);
    try std.testing.expectEqual(c0.h, c1.h);
    try std.testing.expect(c0.intersect(c1).isEmpty());
    try std.testing.expectEqual(@as(u16, 50), Rect.init(10, 10, 100, 100).intersect(Rect.init(60, 60, 100, 100)).w);

    // Exact Gray4 roundtrip across all 16 levels + Gray8 conversion.
    var g: u5 = 0;
    while (g < 16) : (g += 1) {
        const g4: u4 = @intCast(g);
        try std.testing.expectEqual(g4, Color.fromGray4(g4).toGray4());
    }
    try std.testing.expectEqual(@as(u8, 128), Color.fromGray8(128).toGray8());
}

test "ui_gfx renders across gray4 and gray8 PixelFormats with the epaper_light Theme" {
    const formats = [_]PixelFormat{ .gray4, .gray8 };
    const themes = [_]Theme{Theme.epaper_light};
    const w: u16 = 192;
    const h: u16 = 160;
    var buf: [192 * 160]u8 = undefined;

    for (formats) |pf| {
        const needed: usize = Surface.bytesPerRow(w, pf) * h;
        for (themes) |th| {
            var surf = Surface.init(w, h, buf[0..needed], pf);
            const ctx = RenderCtx{ .surf = &surf, .theme = &th };
            ctx.surf.clear(ctx.theme.bg);
            const crc_empty = ctx.surf.crc32();

            drawCardElevated(ctx.surf, Rect.init(8, 8, 176, 144), ctx.theme.radius_card, ctx.theme.surface, ctx.theme.border_strong, ctx.theme.card_elevation);
            drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(14, 14, 164, 30), "FLAC \xC2\xB7 96kHz", .center, ctx.theme.ink, ctx.theme.surface);
            drawPill(ctx.surf, Rect.init(16, 50, 88, 28), ctx.font(.caption), "PLAY", true, ctx.theme.accent, ctx.theme.surface);
            drawArcGauge(ctx.surf, 142, 74, 24, 5, -135, 270, 720, ctx.theme.accent, ctx.theme.track, ctx.theme.surface);
            drawGradientBand(ctx.surf, Rect.init(16, 108, 160, 14), 32, 240, false);
            drawIcon(ctx.surf, .vinyl, 16, 124, 24, ctx.theme.ink, ctx.theme.surface);
            drawBatteryIcon(ctx.surf, 48, 124, 24, 68, true, ctx.theme.ink, ctx.theme.surface);
            drawWifiIcon(ctx.surf, 80, 124, 24, 3, ctx.theme.ink, ctx.theme.surface);
            drawIcon(ctx.surf, .jack_44, 112, 124, 24, ctx.theme.ink, ctx.theme.surface);

            try std.testing.expect(ctx.surf.crc32() != crc_empty);
            try std.testing.expectEqual(@as(u32, 0), ctx.surf.oob_writes);
            try std.testing.expect(ctx.surf.has_dirty);
            try std.testing.expectEqual(FontId.serif_24, ctx.font(.book_body));
            try std.testing.expectEqual(FontId.sans_34_bold, ctx.font(.heading));
        }
    }
}

test "ui_gfx baked Liberation 2 AA fonts decode, measure, wrap, and align cleanly" {
    try std.testing.expectEqualStrings(font_data.MAGIC, font_data.pack_bytes[0..4]);
    try std.testing.expectEqual(@as(u8, 7), font_data.faceCount());
    try std.testing.expect(font_data.pack_bytes.len <= 80 * 1024);

    for (std.enums.values(FontId)) |fid| {
        const hdr = font_data.faceHeader(fid);
        try std.testing.expect(hdr.ascent > 0 and hdr.line_height >= hdr.ascent);
        // True proportional widths: 'i' narrower than 'W'; tabular digits '0'..'9'.
        const adv_i = font_data.glyphMeta(fid, 'i' - 0x20).advance;
        const adv_W = font_data.glyphMeta(fid, 'W' - 0x20).advance;
        try std.testing.expect(adv_i < adv_W);
        const adv_0 = font_data.glyphMeta(fid, '0' - 0x20).advance;
        for ("123456789") |d| {
            try std.testing.expectEqual(adv_0, font_data.glyphMeta(fid, d - 0x20).advance);
        }
        // Lowercase 'p' extends below baseline (`y_off + height > ascent`), uppercase 'P' does not.
        const mp = font_data.glyphMeta(fid, 'p' - 0x20);
        const mP = font_data.glyphMeta(fid, 'P' - 0x20);
        try std.testing.expect(@as(i16, mp.y_off) + mp.height > hdr.ascent);
        try std.testing.expect(@as(i16, mP.y_off) + mP.height <= @as(i16, hdr.ascent) + 1);
    }

    var fb: [(320 * 180) / 2]u8 = undefined;
    var surf = Surface.init(320, 180, &fb, .gray4);
    surf.clear(Color.white);

    drawTextAligned(&surf, .sans_34_bold, Rect.init(8, 8, 304, 42), "Peeped upon \xC2\xB7 Caf\xC3\xA9", .center, Color.black, Color.white);
    // Verify genuine 4-bit antialiased mid-tones exist in rendered heading.
    var has_aa_midtone = false;
    for (8..50) |y_idx| {
        const y: u16 = @intCast(y_idx);
        for (8..312) |x_idx| {
            const x: u16 = @intCast(x_idx);
            const g4 = surf.getPixel(x, y).toGray4();
            if (g4 > 0 and g4 < 15) has_aa_midtone = true;
        }
    }
    try std.testing.expect(has_aa_midtone);

    const lines = drawTextWrapped(
        &surf,
        .serif_24,
        Rect.init(12, 56, 296, 116),
        "Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do.",
        .left,
        Color.ink,
        Color.white,
        4,
    );
    try std.testing.expect(lines >= 2 and lines <= 4);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expectEqual(@as(usize, 2), utf8SafeLen("hi\xE2\x82"));
    try std.testing.expectEqual(@as(usize, 5), utf8SafeLen("hi\xE2\x82\xAC"));
}

test "ui_gfx zero-copy fw_os.Canvas adapter, subSurface, and all 37 icons" {
    const FakeFwCanvas = struct {
        const FakeFormat = enum(u8) { gray4_packed = 0, gray8 = 1 };
        const FakeRect = struct { x: u16, y: u16, w: u16, h: u16 };
        pixels: ?[]u8,
        fb_width: u16,
        fb_height: u16,
        format: FakeFormat = .gray4_packed,
        viewport: FakeRect,
        dirty_calls: u32 = 0,
        last_dirty: FakeRect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
        pub fn markDirty(self: *@This(), r: FakeRect) void {
            self.dirty_calls += 1;
            self.last_dirty = r;
        }
    };
    var fb: [(320 * 240) / 2]u8 = @splat(0xFF);
    var fw_c = FakeFwCanvas{
        .pixels = &fb,
        .fb_width = 320,
        .fb_height = 240,
        .viewport = .{ .x = 0, .y = 40, .w = 320, .h = 200 },
    };
    var surf = Surface.fromFwOsCanvas(&fw_c);
    try std.testing.expectEqual(@as(u16, 320), surf.width());
    try std.testing.expectEqual(@as(u16, 200), surf.height());
    for (std.enums.values(IconKind), 0..) |kind, idx| {
        drawIcon(&surf, kind, @intCast((idx % 10) * 30 + 6), @intCast((idx / 10) * 36 + 6), 24, Color.black, Color.white);
    }
    surf.commitToFwOsCanvas(&fw_c);
    try std.testing.expectEqual(@as(u32, 1), fw_c.dirty_calls);
    try std.testing.expect(fw_c.last_dirty.w > 200);
    // Verify top 40px status bar above viewport remained untouched pure white (0xFF).
    for (fb[0 .. (320 * 40) / 2]) |b| try std.testing.expectEqual(@as(u8, 0xFF), b);

    // SubSurface clips cleanly to its own bounds without mutating parent outside sub-rect.
    var sub = surf.subSurface(Rect.init(10, 150, 80, 40));
    sub.clear(Color.black);
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(20, 160).toGray4());
    try std.testing.expectEqual(@as(u32, 0), sub.oob_writes);
}

test "ui_gfx sub-modules pass font_data, font, cjk_atlas, fmt, chrome, and keyboard integration checks" {
    _ = font_data;
    _ = cjk_atlas;
    _ = font;
    _ = fmt;
    _ = chrome;
    _ = keyboard;
    _ = sleep_screen;
    try std.testing.expectEqualStrings("/FONTS/CJK_24.UIGC", cjk_atlas.default_sd_path);
    try std.testing.expect(attachedCjkAtlas() == null);
    std.testing.refAllDecls(font_data);
    std.testing.refAllDecls(cjk_atlas);
    std.testing.refAllDecls(font);
}
