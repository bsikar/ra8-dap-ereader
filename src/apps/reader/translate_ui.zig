//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Plain-English offline translation UI helpers: custom A/Wen icon drawer,
//! retry banner layout & hit-testing, bubble original-text peek icon cue,
//! and Language Pair Selector / Pack Manager modal. Zero heap.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const translate_mod = @import("translate_overlay.zig");

pub const Rect = ui_gfx.Rect;
pub const RenderCtx = ui_gfx.RenderCtx;

pub const LanguagePairPreset = struct {
    source: translate_mod.Language,
    target: translate_mod.Language,
    label: []const u8,
};

pub const language_pair_presets = [_]LanguagePairPreset{
    .{ .source = .ja, .target = .en, .label = "Japanese -> English" },
    .{ .source = .zh_hans, .target = .en, .label = "Chinese -> English" },
    .{ .source = .ko, .target = .en, .label = "Korean -> English" },
    .{ .source = .en, .target = .ja, .label = "English -> Japanese" },
    .{ .source = .es, .target = .en, .label = "Spanish -> English" },
    .{ .source = .fr, .target = .en, .label = "French -> English" },
};

/// Translates raw hardware/NPU status strings into plain-English user messages.
pub fn humanizeStatusMessage(status: translate_mod.OverlayStatus, raw: []const u8) []const u8 {
    return switch (status) {
        .fallback_no_npu => "Offline translation unavailable; showing original page",
        .fallback_thermal => "Offline translation paused while device cools down",
        .fallback_model_missing => "Language pack not installed - tap Language Pairs to manage",
        .error_recoverable => "Translation failed",
        .detecting_bubbles => "Scanning speech bubbles...",
        .translating => "Translating page...",
        .ready => "Translated (tap bubble to peek original)",
        .disabled => "Translation off",
        .idle => if (raw.len > 0) raw else "Translation ready",
    };
}

/// Draws a clean recognizable `A / Wen` translation icon (zero raw display/monitor glyph).
pub fn drawTranslateGlyphIcon(surf: *ui_gfx.Surface, x: u16, y: u16, size: u16, fg: ui_gfx.Color, bg: ui_gfx.Color) void {
    const s: i32 = @max(@as(i32, size), 16);
    const x0: i32 = x;
    const y0: i32 = y;
    // Left half: crisp geometric 'A'
    ui_gfx.drawLineAA(surf, x0 + 2, y0 + s - 3, x0 + @divTrunc(s, 4) + 1, y0 + 3, 2, fg, bg);
    ui_gfx.drawLineAA(surf, x0 + @divTrunc(s, 4) + 1, y0 + 3, x0 + @divTrunc(s, 2) - 1, y0 + s - 3, 2, fg, bg);
    ui_gfx.drawLineAA(surf, x0 + 4, y0 + @divTrunc(s * 2, 3), x0 + @divTrunc(s, 2) - 3, y0 + @divTrunc(s * 2, 3), 2, fg, bg);
    // Right half: stylized speech-bubble / Wen strokes
    const rx = x0 + @divTrunc(s, 2) + 2;
    const rw = @max(@divTrunc(s, 2) - 3, 6);
    ui_gfx.drawLineAA(surf, rx, y0 + 5, rx + rw, y0 + 5, 2, fg, bg);
    ui_gfx.drawLineAA(surf, rx + @divTrunc(rw, 2), y0 + 2, rx + @divTrunc(rw, 2), y0 + 5, 2, fg, bg);
    ui_gfx.drawLineAA(surf, rx + 1, y0 + 6, rx + rw - 1, y0 + s - 4, 2, fg, bg);
    ui_gfx.drawLineAA(surf, rx + rw - 1, y0 + 6, rx + 1, y0 + s - 4, 2, fg, bg);
}

/// Draws a small peek-eye cue badge in the top-right corner of a translated bubble
/// so users immediately discover tapping reveals original text.
pub fn drawBubblePeekCue(surf: *ui_gfx.Surface, box: Rect, fg: ui_gfx.Color, bg: ui_gfx.Color) void {
    if (box.w < 42 or box.h < 28) return;
    const badge = Rect.init(box.right() -| 22, box.y +| 2, 20, 16);
    ui_gfx.fillRoundedRect(surf, badge, 4, bg);
    ui_gfx.strokeRoundedRect(surf, badge, 4, 1, fg);
    const cx: i32 = @as(i32, badge.x) + 10;
    const cy: i32 = @as(i32, badge.y) + 8;
    ui_gfx.strokeCircleAA(surf, cx, cy, 4, 1, fg, bg);
    surf.fillRect(Rect.init(@intCast(cx - 1), @intCast(cy - 1), 3, 3), fg);
}

pub const RetryBannerLayout = struct {
    banner: Rect,
    retry_btn: Rect,
    lang_btn: Rect,

    pub fn compute(w: u16, h: u16, hud_visible: bool) RetryBannerLayout {
        const y: u16 = if (hud_visible) 72 else 16;
        const bw: u16 = @min(w -| 32, 820);
        const bx: u16 = (w -| bw) / 2;
        const banner = Rect.init(bx, y, bw, 52).clamp(w, h);
        const lang_w: u16 = @min(132, banner.w / 4);
        const retry_w: u16 = @min(104, banner.w / 4);
        const lang_btn = Rect.init(banner.right() -| (lang_w +| 8), banner.y +| 8, lang_w, 36);
        const retry_btn = Rect.init(lang_btn.x -| (retry_w +| 8), banner.y +| 8, retry_w, 36);
        return .{ .banner = banner, .retry_btn = retry_btn, .lang_btn = lang_btn };
    }
};

pub const LangPickerAction = enum(u8) {
    none = 0,
    closed = 1,
    pair_selected = 2,
    retry_requested = 3,
};

pub const LangPickerLayout = struct {
    modal: Rect,
    header: Rect,
    close_btn: Rect,
    rows: [language_pair_presets.len]Rect,
    retry_btn: Rect,

    pub fn compute(w: u16, h: u16) LangPickerLayout {
        const mw: u16 = @min(w -| 48, 760);
        const mh: u16 = @min(h -| 140, 620);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const modal = Rect.init(mx, my, mw, mh);
        const header = Rect.init(modal.x +| 2, modal.y +| 2, modal.w -| 4, 56);
        const close_btn = Rect.init(header.right() -| 54, header.y +| 8, 44, 40);
        var rows: [language_pair_presets.len]Rect = @splat(.{});
        var ry: u16 = header.bottom() +| 14;
        for (0..language_pair_presets.len) |i| {
            rows[i] = Rect.init(modal.x +| 20, ry, modal.w -| 40, 58);
            ry +|= 66;
        }
        const retry_btn = Rect.init(modal.x +| 20, modal.bottom() -| 62, modal.w -| 40, 44);
        return .{ .modal = modal, .header = header, .close_btn = close_btn, .rows = rows, .retry_btn = retry_btn };
    }
};

pub fn handleLangPickerTap(
    overlay: *translate_mod.TranslateOverlay,
    w: u16,
    h: u16,
    x: u16,
    y: u16,
) LangPickerAction {
    const lo = LangPickerLayout.compute(w, h);
    if (!lo.modal.contains(x, y) or lo.close_btn.contains(x, y)) return .closed;
    for (lo.rows, 0..) |r, i| {
        if (r.contains(x, y)) {
            const p = language_pair_presets[i];
            overlay.setLanguages(p.source, p.target);
            return .pair_selected;
        }
    }
    if (lo.retry_btn.contains(x, y)) return .retry_requested;
    return .none;
}

pub fn renderLangPickerModal(overlay: *const translate_mod.TranslateOverlay, ctx: RenderCtx) u32 {
    var ops: u32 = 0;
    const lo = LangPickerLayout.compute(ctx.surf.width(), ctx.surf.height());
    ui_gfx.drawCardElevated(ctx.surf, lo.modal, 12, ctx.theme.bg, ctx.theme.border_strong, 2);
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.header.x +| 18, lo.header.y +| 10, lo.header.w -| 84, 36), "Translation Language Pairs & Packs", .left, ctx.theme.ink, ctx.theme.surface);
    ui_gfx.drawPill(ctx.surf, lo.close_btn, ctx.font(.caption), "X", false, ctx.theme.border_strong, ctx.theme.bg);
    ops += 4;

    for (language_pair_presets, lo.rows) |preset, r| {
        const active = overlay.source_lang == preset.source and overlay.target_lang == preset.target;
        const bg = if (active) ctx.theme.accent else ctx.theme.surface;
        const fg = if (active) ctx.theme.accent_fg else ctx.theme.ink;
        ui_gfx.fillRoundedRect(ctx.surf, r, 8, bg);
        ui_gfx.strokeRoundedRect(ctx.surf, r, 8, 2, if (active) ctx.theme.accent else ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(r.x +| 16, r.y +| 10, r.w -| 160, 38), preset.label, .left, fg, bg);

        const installed = if (overlay.backend) |b|
            b.availabilityForBook(overlay.active_book_id, preset.source, preset.target) == .available
        else
            false;
        const badge = if (installed) "Installed" else "Copy to /MODELS";
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(r.right() -| 144, r.y +| 16, 132, 26), badge, .right, if (active) ctx.theme.accent_fg else ctx.theme.muted, bg);
        ops += 4;
    }

    ui_gfx.drawPill(ctx.surf, lo.retry_btn, ctx.font(.body), "Translate Current Page", true, ctx.theme.accent, ctx.theme.accent_fg);
    ops += 1;
    return ops;
}

test "translate_ui humanizes NPU jargon, selects language pairs, and renders peek cue + icon" {
    try std.testing.expectEqualStrings(
        "Offline translation paused while device cools down",
        humanizeStatusMessage(.fallback_thermal, "NPU paused (thermal limit)"),
    );
    var ov = translate_mod.TranslateOverlay.init(null);
    const lo = LangPickerLayout.compute(1072, 1448);
    try std.testing.expectEqual(LangPickerAction.pair_selected, handleLangPickerTap(&ov, 1072, 1448, lo.rows[1].x + 12, lo.rows[1].y + 12));
    try std.testing.expectEqual(translate_mod.Language.zh_hans, ov.source_lang);
    try std.testing.expectEqual(translate_mod.Language.en, ov.target_lang);

    var fb: [(600 * 700) / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(600, 700, &fb, .gray4);
    drawTranslateGlyphIcon(&surf, 10, 10, 26, ui_gfx.Color.black, ui_gfx.Color.white);
    drawBubblePeekCue(&surf, Rect.init(60, 60, 140, 80), ui_gfx.Color.black, ui_gfx.Color.white);
    const ops = renderLangPickerModal(&ov, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(ops >= 10);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
