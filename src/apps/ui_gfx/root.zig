//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete display-agnostic UI graphics engine (`ui_gfx`) for `ra8-dap-ereader`.
//! Replaces `canvas: anytype` + raw `u4` pixel coupling with `Surface`, `Color`,
//! `PixelFormat`, `Theme`, `Rect` layout combinators, `fw_ttf` TrueType outline
//! rendering (`literata_latin1.ttf`) with a zero-heap LRU glyph cache, and
//! standard `.TTF`/`.OTF`/`.TTC` multilingual fallback font support.

const std = @import("std");

pub const surface = @import("surface.zig");
pub const theme = @import("theme.zig");
pub const ttf_fallback = @import("ttf_fallback.zig");
pub const font_cache = @import("font_cache.zig");
pub const cjk_fallback_font = @import("cjk_fallback_font.zig");
pub const font_families = @import("font_families.zig");
pub const bidi_shape = @import("bidi_shape.zig");
pub const font = @import("font.zig");
pub const primitives = @import("primitives.zig");
pub const icons = @import("icons.zig");
pub const fmt = @import("fmt.zig");
pub const chrome = @import("chrome.zig");
pub const keyboard = @import("keyboard.zig");
pub const sleep_screen = @import("sleep_screen.zig");
pub const ui_types = @import("ui_types.zig");
pub const RefreshHint = ui_types.RefreshHint;
pub const TouchKind = ui_types.TouchKind;
pub const TouchInput = ui_types.TouchInput;

pub const PixelFormat = surface.PixelFormat;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const Surface = surface.Surface;
pub const BAYER_4X4 = surface.BAYER_4X4;
pub const bayerGray4 = surface.bayerGray4;

pub const Theme = theme.Theme;
pub const ThemePreset = theme.ThemePreset;
pub const FontRole = theme.FontRole;
pub const ui_scale_default_pct = theme.ui_scale_default_pct;
pub const ui_scale_min_pct = theme.ui_scale_min_pct;
pub const ui_scale_max_pct = theme.ui_scale_max_pct;
pub const ui_scale_presets = theme.ui_scale_presets;

/// Lightweight per-frame render context passed to app renderers carrying theme
/// palette and global UI text scale multiplier (`theme.ui_scale_pct`).
pub const RenderCtx = struct {
    surf: *Surface,
    theme: *const Theme,

    pub inline fn font(self: RenderCtx, role: FontRole) FontId {
        return self.theme.font(role);
    }

    pub inline fn fontSpec(self: RenderCtx, role: FontRole) FaceSpec {
        return self.theme.fontSpec(role);
    }

    pub inline fn scalePx(self: RenderCtx, base_px: u16) u16 {
        return self.theme.scalePx(base_px);
    }

    pub inline fn bounds(self: RenderCtx) Rect {
        return self.surf.bounds();
    }
};

pub const FontId = font.FontId;
pub const FaceSpec = font.FaceSpec;
pub const FaceMetrics = font.FaceMetrics;
pub const TextAlign = font.TextAlign;
pub const GlyphCacheStats = font.CacheStats;
pub const lineHeight = font.lineHeight;
pub const ascent = font.ascent;
pub const lineHeightPx = font.lineHeightPx;
pub const ascentPx = font.ascentPx;
pub const measureText = font.measureText;
pub const measureTextPx = font.measureTextPx;
pub const min_px_height = font.min_px_height;
pub const max_px_height = font.max_px_height;
pub const default_panel_dpi = font.default_panel_dpi;
pub const ptToPxHeight = font.ptToPxHeight;
pub const drawText = font.drawText;
pub const drawTextPx = font.drawTextPx;
pub const drawTextAligned = font.drawTextAligned;
pub const drawTextAlignedPx = font.drawTextAlignedPx;
pub const drawTextWrapped = font.drawTextWrapped;
pub const drawTextWrappedPx = font.drawTextWrappedPx;
pub const glyphCacheStats = font.glyphCacheStats;
pub const resetGlyphCache = font.resetGlyphCache;
pub const utf8SafeLen = font.utf8SafeLen;
pub const copyUtf8Trunc = font.copyUtf8Trunc;
pub const copyTrunc = fmt.copyTrunc;
pub const copyTruncZero = fmt.copyTruncZero;
pub const copyBounded = fmt.copyBounded;
pub const copyUtf8Bounded = fmt.copyUtf8Bounded;

pub const FallbackFont = ttf_fallback.FallbackFont;
pub const FontFormat = ttf_fallback.FontFormat;
pub const FontProbeError = ttf_fallback.FontProbeError;
pub const CjkLangHint = ttf_fallback.CjkLangHint;
pub const FaceInfo = ttf_fallback.FaceInfo;
pub const SdFontRole = ttf_fallback.SdFontRole;
pub const ScannedFontEntry = ttf_fallback.ScannedFontEntry;
pub const SdFontCatalog = ttf_fallback.SdFontCatalog;
pub const attachFallbackFont = font.attachFallbackFont;
pub const detachFallbackFont = font.detachFallbackFont;
pub const attachedFallbackFont = font.attachedFallbackFont;
pub const max_fallback_slots = font.max_fallback_slots;
pub const attachFallbackFontSlot = font.attachFallbackFontSlot;
pub const detachFallbackFontSlot = font.detachFallbackFontSlot;
pub const attachedFallbackFontSlot = font.attachedFallbackFontSlot;
pub const detachAllFallbackFonts = font.detachAllFallbackFonts;
pub const mountedFallbackCount = font.mountedFallbackCount;
pub const FontFamilyId = font.FontFamilyId;
pub const FamilyAvailability = font.FamilyAvailability;
pub const attachPrimaryFont = font.attachPrimaryFont;
pub const detachPrimaryFont = font.detachPrimaryFont;
pub const attachedPrimaryFont = font.attachedPrimaryFont;
pub const attachFamilyFont = font.attachFamilyFont;
pub const detachFamilyFont = font.detachFamilyFont;
pub const attachedFamilyFont = font.attachedFamilyFont;
pub const attachCjkMinchoFont = font.attachCjkMinchoFont;
pub const detachCjkMinchoFont = font.detachCjkMinchoFont;
pub const attachCjkGothicFont = font.attachCjkGothicFont;
pub const detachCjkGothicFont = font.detachCjkGothicFont;
pub const setActiveFamily = font.setActiveFamily;
pub const activeFamily = font.activeFamily;
pub const familyAvailability = font.familyAvailability;
pub const isSdFontInstalled = font.isSdFontInstalled;
pub const faceMetricsFamilyPx = font.faceMetricsFamilyPx;
pub const measureTextFamilyPx = font.measureTextFamilyPx;
pub const drawTextFamilyPx = font.drawTextFamilyPx;
pub const drawTextAlignedFamilyPx = font.drawTextAlignedFamilyPx;
pub const drawTextWrappedFamilyPx = font.drawTextWrappedFamilyPx;
pub const bindGlyphCacheSdram = font.bindGlyphCacheSdram;
pub const unbindGlyphCacheSdram = font.unbindGlyphCacheSdram;
pub const isGlyphCacheSdramBacked = font.isGlyphCacheSdramBacked;
pub const sdram_glyph_cache_entries = font.sdram_glyph_cache_entries;
pub const sdram_glyph_cache_recommended_bytes = font.sdram_glyph_cache_recommended_bytes;
pub const MissingCjkCallback = font.MissingCjkCallback;
pub const setMissingCjkCallback = font.setMissingCjkCallback;
pub const hadMissingCjkFallback = font.hadMissingCjkFallback;
pub const consumeMissingCjkHint = font.consumeMissingCjkHint;
pub const clearMissingCjkHint = font.clearMissingCjkHint;
pub const missing_cjk_hint_message = font.missing_cjk_hint_message;
pub const KeyboardLayoutId = keyboard.KeyboardLayoutId;
pub const KanaMode = keyboard.KanaMode;

pub const ChevronDir = primitives.ChevronDir;
pub const fillRectDither = primitives.fillRectDither;
pub const fillRectScrim = primitives.fillRectScrim;
pub const fillRectSoftTint = primitives.fillRectSoftTint;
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

test "ui_gfx fw_ttf Literata AA fonts decode, measure, wrap, and align cleanly" {
    // Embedded standard TrueType font fits strictly below 40 KiB (half of legacy 75.5 KiB UIGF).
    try std.testing.expect(font.embedded_ttf_bytes.len > 1024 and font.embedded_ttf_bytes.len <= 40 * 1024);

    for (std.enums.values(FontId)) |fid| {
        const lh = lineHeight(fid);
        const asc = ascent(fid);
        try std.testing.expect(asc > 0 and lh >= asc);
        // True proportional widths: 'i' strictly narrower than 'W'.
        try std.testing.expect(measureText(fid, "i") < measureText(fid, "W"));
    }

    // Lowercase 'p' extends below baseline while uppercase 'P' stays at/above baseline.
    var fb_p: [(48 * 48) / 2]u8 = undefined;
    var fb_P: [(48 * 48) / 2]u8 = undefined;
    var sp = Surface.init(48, 48, &fb_p, .gray4);
    var sP = Surface.init(48, 48, &fb_P, .gray4);
    sp.clear(Color.white);
    sP.clear(Color.white);
    const top_y: u16 = 4;
    const base_y: u16 = top_y + ascent(.serif_28);
    drawText(&sp, .serif_28, 8, top_y, "p", Color.black, Color.white);
    drawText(&sP, .serif_28, 8, top_y, "P", Color.black, Color.white);
    var p_below = false;
    var P_below = false;
    for (base_y + 2..48) |yy| {
        for (0..48) |xx| {
            if (sp.getPixel(@intCast(xx), @intCast(yy)).toGray4() < 15) p_below = true;
            if (sP.getPixel(@intCast(xx), @intCast(yy)).toGray4() < 15) P_below = true;
        }
    }
    try std.testing.expect(p_below);
    try std.testing.expect(!P_below);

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

test "ui_gfx sub-modules pass ttf_fallback, font, fmt, chrome, and keyboard integration checks" {
    _ = ttf_fallback;
    _ = font;
    _ = fmt;
    _ = chrome;
    _ = keyboard;
    _ = sleep_screen;
    try std.testing.expectEqualStrings("/FONTS/CJK.TTF", ttf_fallback.default_sd_path);
    try std.testing.expect(attachedFallbackFont() == null);
    std.testing.refAllDecls(ttf_fallback);
    std.testing.refAllDecls(font_cache);
    std.testing.refAllDecls(cjk_fallback_font);
    std.testing.refAllDecls(font_families);
    std.testing.refAllDecls(bidi_shape);
    std.testing.refAllDecls(font);
}

test "ui_gfx Theme ui_scale_pct scales chrome and role FaceSpecs from 100% to 200%" {
    const t100 = Theme.epaper_light;
    const t150 = Theme.epaper_light.withUiScale(150);
    const t200 = Theme.epaper_light.withUiScale(200);
    try std.testing.expectEqual(@as(u16, 100), t100.ui_scale_pct);
    try std.testing.expectEqual(@as(u16, 150), t150.ui_scale_pct);
    try std.testing.expectEqual(@as(u16, 200), t200.ui_scale_pct);
    try std.testing.expectEqual(@as(u16, 125), Theme.nextUiScale(100));
    try std.testing.expectEqual(@as(u16, 150), Theme.nextUiScale(125));
    try std.testing.expectEqual(@as(u16, 200), Theme.nextUiScale(150));
    try std.testing.expectEqual(@as(u16, 100), Theme.nextUiScale(200));

    try std.testing.expectEqual(@as(u8, 16), t100.fontSpec(.caption).px_height);
    try std.testing.expectEqual(@as(u8, 24), t150.fontSpec(.caption).px_height);
    try std.testing.expectEqual(@as(u8, 32), t200.fontSpec(.caption).px_height);
    try std.testing.expectEqual(@as(u8, 21), t100.fontSpec(.body).px_height);
    try std.testing.expectEqual(@as(u8, 42), t200.fontSpec(.body).px_height);
    try std.testing.expectEqual(@as(u8, 60), t200.fontSpec(.heading).px_height);
    try std.testing.expectEqual(@as(u16, 42), t150.scalePx(28));

    var fb1: [(360 * 120) / 2]u8 = undefined;
    var fb2: [(360 * 120) / 2]u8 = undefined;
    var s1 = Surface.init(360, 120, &fb1, .gray4);
    var s2 = Surface.init(360, 120, &fb2, .gray4);
    s1.clear(Color.white);
    s2.clear(Color.white);
    chrome.drawTopBar(.{ .surf = &s1, .theme = &t100 }, "Settings", Rect.init(12, 12, 92, 44), "Done", Rect.init(276, 12, 72, 44));
    chrome.drawTopBar(.{ .surf = &s2, .theme = &t200 }, "Settings", Rect.init(12, 12, 92, 44), "Done", Rect.init(276, 12, 72, 44));
    try std.testing.expect(s1.crc32() != s2.crc32());
    try std.testing.expectEqual(@as(u32, 0), s2.oob_writes);
}
