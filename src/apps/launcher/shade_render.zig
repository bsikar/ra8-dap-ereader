//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Inline QuickShade Pocket Hold Lock pill and Now Playing + Volume strip
//! renderer, shared by `launcher/render.zig` and `hw_input_wiring.zig` so
//! QuickShade always exposes live playback/volume/hold controls over any app.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const layout = @import("layout.zig");
const interaction = @import("interaction.zig");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub fn formatHalfDb(buf: []u8, half_db: i16, muted: bool) []const u8 {
    if (muted) return "MUTE";
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    if (half_db < 0) w.writeByte('-');
    const abs_h: u16 = @intCast(if (half_db < 0) -@as(i32, half_db) else @as(i32, half_db));
    w.writeUint(abs_h / 2);
    if ((abs_h & 1) != 0) w.writeSlice(".5");
    w.writeSlice("dB");
    return w.written();
}

/// Converts half-dB attenuation (`-199..0`) into an intuitive `0..100` volume scale (`RA8FW-2539`).
pub fn halfDbToPercent(half_db: i16) u8 {
    if (half_db >= 0) return 100;
    if (half_db <= -160) return 0;
    const clamped: i32 = @as(i32, half_db) + 160;
    return @intCast(@min((@as(u32, @intCast(clamped)) * 100 + 80) / 160, 100));
}

pub fn formatVolume(buf: []u8, half_db: i16, muted: bool, use_0_100: bool) []const u8 {
    if (muted) return "Muted";
    if (!use_0_100) return formatHalfDb(buf, half_db, false);
    var w = ui_gfx.fmt.SliceWriter.init(buf);
    w.writeSlice("Vol ");
    w.writeUint(halfDbToPercent(half_db));
    return w.written();
}

pub noinline fn drawHoldLockPill(ctx: RenderCtx, lo: *const layout.Layout, locked: bool) void {
    const r = interaction.holdLockTileRect(lo);
    if (r.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill = if (locked) th.accent else th.surface;
    const fg = if (locked) th.accent_fg else th.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill);
    if (!locked) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border_strong);
    const lbl = if (locked)
        (if (lo.compact) "Hold On" else "Hold Locked")
    else
        (if (lo.compact) "Hold" else "Hold Lock");
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(6, 0), lbl, .center, fg, fill);
}

pub noinline fn drawMediaVolumeStrip(
    ctx: RenderCtx,
    lo: *const layout.Layout,
    playing: bool,
    title: []const u8,
    vol_half_db: i16,
    muted: bool,
) void {
    drawMediaVolumeStripEx(ctx, lo, playing, title, vol_half_db, muted, false);
}

pub noinline fn drawMediaVolumeStripEx(
    ctx: RenderCtx,
    lo: *const layout.Layout,
    playing: bool,
    title: []const u8,
    vol_half_db: i16,
    muted: bool,
    use_0_100: bool,
) void {
    const strip = lo.shade_media_strip;
    if (strip.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_card, strip.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, strip, rad, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, strip, rad, 1, th.border_strong);

    if (!lo.shade_media_title.isEmpty()) {
        const disp = if (title.len > 0) title else (if (playing) "Now Playing" else "Audio Idle");
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.shade_media_title, disp, .left, th.ink, th.surface);
    }

    drawMiniBtn(ctx, lo.shade_media_prev, "|<", false);
    drawMiniBtn(ctx, lo.shade_media_play, if (playing) "||" else ">", playing);
    drawMiniBtn(ctx, lo.shade_media_next, ">|", false);
    drawMiniBtn(ctx, lo.shade_vol_down, "V-", false);

    if (!lo.shade_vol_label.isEmpty()) {
        var vbuf: [16]u8 = undefined;
        const vtxt = formatVolume(&vbuf, vol_half_db, muted, use_0_100);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.shade_vol_label, vtxt, .center, th.ink, th.surface);
    }

    drawMiniBtn(ctx, lo.shade_vol_up, "V+", false);
    drawMiniBtn(ctx, lo.shade_vol_mute, if (muted) "Unmute" else "Mute", muted);
}

fn drawMiniBtn(ctx: RenderCtx, r: Rect, label: []const u8, active: bool) void {
    if (r.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill = if (active) th.accent else th.bg;
    const fg = if (active) th.accent_fg else th.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill);
    if (!active) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(2, 0), label, .center, fg, fill);
}

test "shade_render formats dB and draws hold lock and media volume strip cleanly" {
    var vbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("-20dB", formatHalfDb(&vbuf, -40, false));
    try std.testing.expectEqualStrings("-12.5dB", formatHalfDb(&vbuf, -25, false));
    try std.testing.expectEqualStrings("MUTE", formatHalfDb(&vbuf, -25, true));

    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1408);
    defer std.testing.allocator.free(buf);
    @memset(buf, 0xFF);
    var surf = ui_gfx.Surface.init(1072, 1408, buf, .gray4);
    const th = ui_gfx.Theme.epaper_light;
    const ctx = RenderCtx{ .surf = &surf, .theme = &th };
    const lo = layout.Layout.computeDefault(1072, 1408);
    drawHoldLockPill(ctx, &lo, true);
    drawMediaVolumeStrip(ctx, &lo, true, "Time", -36, false);
}
