//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Paper renderer for the first-party Home Launcher.
//! Renders the 2x2 featured core app cards (E-Reader, Music, Camera, Settings),
//! "Currently Reading" editorial hero card (or discovered MPU `.fwapp` cards),
//! Recent Activity feed, compact bottom Now Playing mini-bar, and pull-down
//! Quick Controls shade with tactile sliders and toggle cards.

const std = @import("std");
const canvas4 = @import("canvas4");
const launcher_app = @import("app.zig");
const registry = @import("registry.zig");

pub const RenderStats = struct {
    shade_open: bool,
    core_cards_drawn: usize = 0,
    fwapp_tiles_drawn: usize = 0,
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(canvas4.WHITE);

            // 2x2 Core First-Party Featured Cards (preserves exact interaction.zig & e2e_boot.zig hitboxes)
            const card_gap: u16 = 28;
            const card_w: u16 = (w -| (card_gap * 3)) / 2;
            const card_h: u16 = 220;
            var core_drawn: usize = 0;
            for (app.reg.entries[0..@min(app.reg.count, 4)], 0..) |*entry, i| {
                const col: u16 = @intCast(i % 2);
                const row: u16 = @intCast(i / 2);
                const x: u16 = card_gap +| col *| (card_w +| card_gap);
                const y: u16 = 32 +| row *| (card_h +| card_gap);
                const sel = (i == app.reg.selected_index);

                canvas4.drawCard(
                    canvas,
                    x,
                    y,
                    card_w,
                    card_h,
                    18,
                    if (sel) canvas4.PAPER_WARM else canvas4.WHITE,
                    canvas4.BLACK,
                    if (sel) 3 else 2,
                    sel,
                );
                // Framed monochrome vector icon badge
                canvas4.fillRoundedRect(canvas, x +| 26, y +| 24, 80, 80, 14, if (sel) canvas4.BLACK else canvas4.PAPER_WARM);
                if (!sel) {
                    canvas4.strokeRoundedRect(canvas, x +| 26, y +| 24, 80, 80, 14, 2, canvas4.BLACK);
                }
                const icon_kind: canvas4.IconKind = switch (entry.icon) {
                    .reader => .book,
                    .music => .music,
                    .camera => .camera,
                    .settings => .settings,
                    else => .info,
                };
                canvas4.drawIcon(
                    canvas,
                    icon_kind,
                    x +| 36,
                    y +| 34,
                    60,
                    if (sel) canvas4.WHITE else canvas4.BLACK,
                    if (sel) canvas4.BLACK else canvas4.PAPER_WARM,
                );
                // Top-right navigation chevron
                if (card_w > 160) {
                    canvas4.drawChevron(canvas, x +| card_w -| 42, y +| 40, 18, .right, canvas4.SLATE);
                }
                // Editorial title & hardware capability subtitle
                canvas4.drawTextBold(canvas, x +| 26, y +| 128, entry.title(), canvas4.BLACK, 3);
                const sub = switch (entry.icon) {
                    .reader => "Library & EPUB Reflow",
                    .music => "ES9039Q2M Hi-Res Audio",
                    .camera => "IMX708 Monochrom Live",
                    .settings => "Display, 2S Power & OTA",
                    else => "MPU Sandbox Module",
                };
                canvas4.drawTextFit(canvas, x +| 26, y +| 176, card_w -| 52, sub, canvas4.SLATE, 2, false);
                core_drawn += 1;
            }

            // Middle Section: discovered .fwapp tiles OR "Currently Reading" editorial hero card
            const mid_top: u16 = 32 + (card_h + card_gap) * 2 + 12;
            var fwapp_drawn: usize = 0;
            const tile_w: u16 = (w -| 112) / 3;
            const tile_y: u16 = mid_top +| 52;
            for (app.reg.entries[0..app.reg.count]) |*entry| {
                if (entry.kind == .third_party_fwapp) fwapp_drawn += 1;
            }
            if (fwapp_drawn > 0) {
                canvas4.drawRule(canvas, 28, mid_top, w -| 56, canvas4.SILVER, false);
                canvas4.drawTextBold(canvas, 28, mid_top +| 16, "APPS (.FWAPP MPU SANDBOX)", canvas4.DARK_GRAY, 2);
                var drawn: usize = 0;
                for (app.reg.entries[0..app.reg.count], 0..) |*entry, idx| {
                    if (entry.kind != .third_party_fwapp) continue;
                    if (drawn >= 3) break;
                    const tx: u16 = 28 +| @as(u16, @intCast(drawn)) *| (tile_w +| 28);
                    const sel = (idx == app.reg.selected_index);
                    canvas4.drawCard(canvas, tx, tile_y, tile_w, 148, 14, if (sel) canvas4.PAPER_WARM else canvas4.WHITE, canvas4.BLACK, if (sel) 3 else 2, sel);
                    canvas4.drawTextFit(canvas, tx +| 16, tile_y +| 18, tile_w -| 32, entry.title(), canvas4.BLACK, 2, true);
                    canvas4.drawTextFit(canvas, tx +| 16, tile_y +| 56, tile_w -| 32, entry.version(), canvas4.SLATE, 2, false);
                    const badge = if (entry.signature_verified) "MPU VERIFIED" else "DEV UNSIGNED";
                    canvas4.drawPill(canvas, tx +| 14, tile_y +| 98, @min(tile_w -| 28, 220), 34, badge, entry.signature_verified, canvas4.BLACK, canvas4.WHITE, 1);
                    drawn += 1;
                }
                fwapp_drawn = drawn;
            } else {
                drawCurrentlyReadingHero(canvas, w, mid_top);
            }

            // Recent Activity feed (lower third, reserving bottom 96px for Now Playing mini-bar)
            const recent_y: u16 = @intCast((@as(u32, h) * 68) / 100);
            const mini_bar_y: u16 = h -| 92;
            canvas4.drawRule(canvas, 28, recent_y, w -| 56, canvas4.BLACK, true);
            canvas4.drawTextBold(canvas, 28, recent_y +| 16, "RECENT ACTIVITY", canvas4.BLACK, 2);
            const items = app.recent_feed.slice();
            for (items, 0..) |*item, i| {
                if (i >= 4) break;
                const ry_u32: u32 = @as(u32, recent_y) + 56 + @as(u32, @intCast(i)) * 72;
                if (ry_u32 + 66 > mini_bar_y -| 10) break;
                const ry: u16 = @intCast(ry_u32);
                canvas4.drawCard(canvas, 28, ry, w -| 56, 62, 12, canvas4.WHITE, canvas4.SILVER, 2, false);
                const r_icon: canvas4.IconKind = switch (item.kind) {
                    .book_read => .book,
                    .audio_play => .music,
                    .photo_capture => .camera,
                    .app_launch => .settings,
                };
                canvas4.drawIcon(canvas, r_icon, 42, ry +| 15, 32, canvas4.BLACK, canvas4.WHITE);
                canvas4.drawTextFit(canvas, 88, ry +| 10, w -| 168, item.label(), canvas4.BLACK, 2, true);
                canvas4.drawTextFit(canvas, 88, ry +| 36, w -| 168, item.subtitle(), canvas4.SLATE, 2, false);
                if (w > 100) {
                    canvas4.drawChevron(canvas, w -| 62, ry +| 23, 14, .right, canvas4.MID_GRAY);
                }
            }
            if (items.len == 0) {
                canvas4.drawText(canvas, 28, recent_y +| 64, "Open a book, track, or camera capture to populate history", canvas4.MID_GRAY, 2);
            }

            // Compact bottom "Now Playing" mini-bar
            if (h > 140) {
                drawNowPlayingMiniBar(app, canvas, w, mini_bar_y);
            }

            if (app.shade.open) {
                drawQuickShade(app, canvas, w, h);
                return .{
                    .shade_open = true,
                    .core_cards_drawn = core_drawn,
                    .fwapp_tiles_drawn = fwapp_drawn,
                };
            }

            return .{
                .shade_open = false,
                .core_cards_drawn = core_drawn,
                .fwapp_tiles_drawn = fwapp_drawn,
            };
        }

        fn drawCurrentlyReadingHero(canvas: *Os.Canvas, w: u16, top_y: u16) void {
            canvas4.drawRule(canvas, 28, top_y, w -| 56, canvas4.SILVER, false);
            canvas4.drawTextBold(canvas, 28, top_y +| 16, "CURRENTLY READING", canvas4.DARK_GRAY, 2);

            const card_y: u16 = top_y +| 50;
            const card_h: u16 = 236;
            canvas4.drawCard(canvas, 28, card_y, w -| 56, card_h, 18, canvas4.PAPER_WARM, canvas4.BLACK, 2, true);

            // Miniature typographic monochrome book cover on left
            const cov_x: u16 = 52;
            const cov_y: u16 = card_y +| 26;
            const cov_w: u16 = 128;
            const cov_h: u16 = 184;
            canvas4.drawCard(canvas, cov_x, cov_y, cov_w, cov_h, 6, canvas4.WHITE, canvas4.BLACK, 2, true);
            canvas.fillRect(.{ .x = cov_x, .y = cov_y, .w = 14, .h = cov_h }, canvas4.BLACK);
            canvas4.drawRule(canvas, cov_x +| 24, cov_y +| 24, cov_w -| 36, canvas4.BLACK, true);
            canvas4.drawTextBold(canvas, cov_x +| 28, cov_y +| 52, "ALICE", canvas4.BLACK, 2);
            canvas4.drawText(canvas, cov_x +| 28, cov_y +| 84, "Wonder", canvas4.DARK_GRAY, 2);
            canvas4.drawRule(canvas, cov_x +| 24, cov_y +| 124, cov_w -| 36, canvas4.MID_GRAY, false);
            canvas4.drawText(canvas, cov_x +| 26, cov_y +| 142, "Carroll", canvas4.SLATE, 1);

            // Book metadata, reading progress bar, and Resume pill
            const tx: u16 = cov_x +| cov_w +| 32;
            const tw: u16 = w -| (tx +| 56);
            canvas4.drawTextFit(canvas, tx, card_y +| 30, tw, "Alice's Adventures in Wonderland", canvas4.BLACK, 2, true);
            canvas4.drawTextFit(canvas, tx, card_y +| 66, tw, "Lewis Carroll  -  Ch. I: Down the Rabbit-Hole", canvas4.SLATE, 2, false);

            const bar_w: u16 = @min(tw -| 90, 560);
            canvas4.drawProgressBar(canvas, tx, card_y +| 116, bar_w, 16, 340, canvas4.BLACK, canvas4.WHITE, canvas4.BLACK, false);
            canvas4.drawTextBold(canvas, tx +| bar_w +| 18, card_y +| 114, "34%", canvas4.BLACK, 2);

            canvas4.drawPill(canvas, tx, card_y +| 158, 200, 48, "RESUME >", true, canvas4.BLACK, canvas4.WHITE, 2);
            if (tw > 420) {
                canvas4.drawPill(canvas, tx +| 218, card_y +| 158, 190, 48, "EPUB 300PPI", false, canvas4.DARK_GRAY, canvas4.WHITE, 2);
            }
        }

        fn drawNowPlayingMiniBar(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas, w: u16, y: u16) void {
            canvas4.drawCard(canvas, 28, y, w -| 56, 68, 16, canvas4.PAPER_WARM, canvas4.BLACK, 2, false);
            canvas4.drawCircle(canvas, 66, @as(i32, @intCast(y)) + 34, 20, canvas4.BLACK, true);
            canvas4.drawRing(canvas, 66, @as(i32, @intCast(y)) + 34, 13, 1, canvas4.MID_GRAY);
            canvas4.drawCircle(canvas, 66, @as(i32, @intCast(y)) + 34, 5, canvas4.WHITE, true);
            canvas4.drawTextBold(canvas, 102, y +| 14, "NOW PLAYING", canvas4.BLACK, 2);
            const route_lbl = app.shade.audio_route.label();
            var sbuf: [64]u8 = undefined;
            const sub = std.fmt.bufPrint(&sbuf, "ES9039Q2M Ready  -  {s}", .{route_lbl}) catch "ES9039Q2M Ready";
            canvas4.drawTextFit(canvas, 102, y +| 40, w -| 220, sub, canvas4.SLATE, 2, false);
            if (w > 140) {
                canvas4.drawCircle(canvas, @as(i32, @intCast(w -| 68)), @as(i32, @intCast(y)) + 34, 20, canvas4.BLACK, true);
                canvas4.drawIcon(canvas, .play, w -| 80, y +| 22, 24, canvas4.WHITE, canvas4.BLACK);
            }
        }

        fn drawQuickShade(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const shade_h: u16 = @min(h, 480);
            canvas4.fillRoundedRect(canvas, 0, 0, w, shade_h, 20, canvas4.PAPER_WARM);
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 24 }, canvas4.PAPER_WARM);
            canvas.fillRect(.{ .x = 0, .y = shade_h -| 4, .w = w, .h = 4 }, canvas4.BLACK);
            // Centered drag handle pill at bottom of shade
            canvas4.fillRoundedRect(canvas, (w -| 96) / 2, shade_h -| 18, 96, 6, 3, canvas4.MID_GRAY);

            canvas4.drawTextBold(canvas, 28, 24, "QUICK CONTROLS", canvas4.BLACK, 2);
            if (w > 320) {
                canvas4.drawText(canvas, w - 280, 26, "Swipe up to close", canvas4.SLATE, 2);
            }
            canvas4.drawRule(canvas, 28, 62, w -| 56, canvas4.SILVER, false);

            // Warm & Cool Frontlight Sliders (exact interaction.zig hitboxes: x=148, y=148 & y=220)
            var wbuf: [16]u8 = undefined;
            const wtxt = std.fmt.bufPrint(&wbuf, "{d}%", .{app.shade.frontlight_warm_pct}) catch "";
            canvas4.drawIcon(canvas, .warmth, 28, 148, 32, canvas4.BLACK, canvas4.PAPER_WARM);
            canvas4.drawTextBold(canvas, 68, 156, "WARM", canvas4.BLACK, 2);
            canvas4.drawSlider(canvas, 148, 148, w -| 268, 32, app.shade.frontlight_warm_pct, canvas4.BLACK, canvas4.WHITE, canvas4.WHITE);
            if (w > 110) canvas4.drawTextBold(canvas, w - 104, 156, wtxt, canvas4.BLACK, 2);

            var cbuf: [16]u8 = undefined;
            const ctxt = std.fmt.bufPrint(&cbuf, "{d}%", .{app.shade.frontlight_cool_pct}) catch "";
            canvas4.drawIcon(canvas, .cool, 28, 220, 32, canvas4.BLACK, canvas4.PAPER_WARM);
            canvas4.drawTextBold(canvas, 68, 228, "COOL", canvas4.BLACK, 2);
            canvas4.drawSlider(canvas, 148, 220, w -| 268, 32, app.shade.frontlight_cool_pct, canvas4.BLACK, canvas4.WHITE, canvas4.WHITE);
            if (w > 110) canvas4.drawTextBold(canvas, w - 104, 228, ctxt, canvas4.BLACK, 2);

            // 4 Quick Toggle Tiles (exact interaction.zig hitboxes: y=316..420)
            const tile_w: u16 = (w -| 100) / 4;
            const ty: u16 = 316;
            const tiles = [_]struct { lbl: []const u8, icon: canvas4.IconKind, active: bool }{
                .{ .lbl = if (app.shade.wifi_enabled) "WI-FI ON" else "WI-FI OFF", .icon = .wifi, .active = app.shade.wifi_enabled },
                .{ .lbl = if (app.shade.bt_enabled) "BT ON" else "BT OFF", .icon = .bluetooth, .active = app.shade.bt_enabled },
                .{ .lbl = app.shade.audio_route.label(), .icon = .music, .active = app.shade.desktop_amp_active },
                .{ .lbl = app.shade.refresh_mode.label(), .icon = .display, .active = false },
            };
            for (tiles, 0..) |t, i| {
                const tx: u16 = 20 +| @as(u16, @intCast(i)) *| (tile_w +| 20);
                const bg = if (t.active) canvas4.BLACK else canvas4.WHITE;
                const fg = if (t.active) canvas4.WHITE else canvas4.BLACK;
                canvas4.drawCard(canvas, tx, ty, tile_w, 104, 14, bg, canvas4.BLACK, 2, false);
                canvas4.drawIcon(canvas, t.icon, tx +| (tile_w -| 34) / 2, ty +| 14, 34, fg, bg);
                canvas4.drawTextCentered(canvas, .{ .x = tx +| 8, .y = ty +| 58, .w = tile_w -| 16, .h = 34 }, t.lbl, fg, 2, t.active);
            }
        }
    };
}

test "launcher renderer draws 2x2 core cards, fwapp tiles, recent feed, and quick shade with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var home = launcher_app.LauncherApp.init();
    const s1 = R.draw(&home, &canvas);
    try std.testing.expectEqual(@as(usize, 4), s1.core_cards_drawn);
    try std.testing.expectEqual(@as(usize, 0), s1.fwapp_tiles_drawn);
    const crc_base = canvas.crc32();

    home.handleAction(.{ .register_fwapp = .{
        .id = "chess.fwapp",
        .title = "E-Ink Chess",
        .version = "1.0.0",
        .signature_verified = true,
    } });
    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Dune",
        .subtitle = "42%",
        .timestamp_s = 500,
    } });
    const s2 = R.draw(&home, &canvas);
    try std.testing.expectEqual(@as(usize, 1), s2.fwapp_tiles_drawn);
    const crc_with_fwapp = canvas.crc32();

    home.handleAction(.shade_open);
    home.handleAction(.shade_toggle_wifi);
    home.handleAction(.{ .shade_set_warm = 80 });
    const s3 = R.draw(&home, &canvas);
    try std.testing.expect(s3.shade_open);
    const crc_shade = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_base != crc_with_fwapp);
    try std.testing.expect(crc_with_fwapp != crc_shade);
}

test "launcher renderer handles narrow canvases across home grid and quick shade with zero OOB" {
    const R = Renderer(canvas4);
    var home = launcher_app.LauncherApp.init();
    home.handleAction(.{ .register_fwapp = .{
        .id = "notes.fwapp",
        .title = "Notes",
        .version = "1.0.0",
        .signature_verified = true,
    } });
    for (0..4) |i| {
        home.handleAction(.{ .record_activity = .{
            .kind = .book_read,
            .app_id = "reader",
            .label = "Book",
            .subtitle = "Page",
            .timestamp_s = 100 + i,
        } });
    }
    home.shade.frontlight_warm_pct = 255;
    home.shade.frontlight_cool_pct = 255;

    const dims = [_]struct { w: u16, h: u16 }{
        .{ .w = 0, .h = 0 },
        .{ .w = 16, .h = 16 },
        .{ .w = 64, .h = 64 },
        .{ .w = 200, .h = 200 },
    };

    for (dims) |d| {
        const buf_len = (@as(usize, d.w) * d.h + 1) / 2;
        const buf = try std.testing.allocator.alloc(u8, buf_len);
        defer std.testing.allocator.free(buf);
        var canvas = canvas4.Canvas{ .w = d.w, .h = d.h, .pixels = buf };

        home.shade.open = false;
        _ = R.draw(&home, &canvas);
        home.shade.open = true;
        _ = R.draw(&home, &canvas);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}
