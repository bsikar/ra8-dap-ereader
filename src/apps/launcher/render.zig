//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Stage 4 Industrial E-Paper renderer (1072x1448 4-bit grayscale) for the
//! first-party Home Launcher. Features proportional 8x14 typography, elevated
//! tactile 2x2 core app cards with crisp 32px icons and live status subtitles,
//! an editorial "Currently Reading" hero card with Bayer-dithered sculpted
//! cover art (or discovered MPU `.fwapp` cards), a clean Recent Activity feed,
//! a sleek bottom Now Playing mini-bar, and a refined pull-down QuickShade.

const std = @import("std");
const canvas4 = @import("canvas4");
const launcher_app = @import("app.zig");
const quick_shade = @import("quick_shade.zig");
const recent = @import("recent.zig");
const registry = @import("registry.zig");

pub const RenderStats = struct {
    shade_open: bool,
    core_cards_drawn: usize = 0,
    fwapp_tiles_drawn: usize = 0,
};

const STYLE_TITLE: canvas4.FontStyle = .{ .scale = 3, .bold = true, .aa = true };
const STYLE_SUB: canvas4.FontStyle = .{ .scale = 2, .bold = false, .aa = true };
const STYLE_BODY_BOLD: canvas4.FontStyle = .{ .scale = 2, .bold = true, .aa = true };
const STYLE_EYEBROW: canvas4.FontStyle = .{ .scale = 1, .bold = true, .aa = false, .tracking = 2 };
const STYLE_CAPTION: canvas4.FontStyle = .{ .scale = 1, .bold = false, .aa = false, .tracking = 1 };

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(canvas4.WHITE);
            if (w == 0 or h == 0) {
                return .{ .shade_open = app.shade.open };
            }

            const latest_book = findLatestActivity(app, .book_read);
            const latest_audio = findLatestActivity(app, .audio_play);
            const latest_photo = findLatestActivity(app, .photo_capture);

            // 1. 2x2 Tactile Core App Cards (preserves exact interaction.zig & e2e_boot.zig hitboxes)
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
                drawCoreAppCard(app, canvas, entry, x, y, card_w, card_h, sel, latest_book, latest_photo);
                core_drawn += 1;
            }

            // 2. Middle Editorial Section: discovered `.fwapp` strip OR "Currently Reading" hero card
            const mid_top: u16 = 32 + (card_h + card_gap) * 2 + 12;
            var fwapp_total: usize = 0;
            for (app.reg.entries[0..app.reg.count]) |*entry| {
                if (entry.kind == .third_party_fwapp) fwapp_total += 1;
            }
            var fwapp_drawn: usize = 0;
            if (fwapp_total > 0) {
                fwapp_drawn = drawFwappSection(app, canvas, w, mid_top, fwapp_total);
            } else {
                drawCurrentlyReadingHero(canvas, w, mid_top, latest_book);
            }

            // 3. Recent Activity Feed (lower third, cleanly above bottom Now Playing mini-bar)
            const recent_y: u16 = @intCast((@as(u32, h) * 68) / 100);
            const mini_bar_y: u16 = h -| 88;
            drawRecentActivity(app, canvas, w, recent_y, mini_bar_y);

            // 4. Sleek Bottom "Now Playing" Mini-Bar (active audiophile strip or whisper-quiet standby)
            if (h > 140) {
                drawNowPlayingMiniBar(app, canvas, w, mini_bar_y, latest_audio);
            }

            // 5. Pull-down Quick Controls Shade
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

        fn drawCoreAppCard(
            app: *const launcher_app.LauncherApp,
            canvas: *Os.Canvas,
            entry: *const registry.AppEntry,
            x: u16,
            y: u16,
            card_w: u16,
            card_h: u16,
            sel: bool,
            latest_book: ?*const recent.RecentItem,
            latest_photo: ?*const recent.RecentItem,
        ) void {
            const bg: u4 = if (sel) canvas4.PAPER_WARM else canvas4.WHITE;
            const border: u4 = if (sel) canvas4.BLACK else canvas4.SLATE;
            canvas4.drawCardElevated(canvas, x, y, card_w, card_h, 20, bg, border, if (sel) 3 else 1);

            // Subtle tactile accent bar on active card
            if (sel and card_h > 48) {
                canvas4.fillRoundedRect(canvas, x +| 6, y +| 26, 4, card_h -| 52, 2, canvas4.BLACK);
            }

            // Sculpted 64x64 medallion with crisp 32px vector icon
            const med_x: u16 = x +| 28;
            const med_y: u16 = y +| 24;
            const icon_kind: canvas4.IconKind = switch (entry.icon) {
                .reader => .book,
                .music => .music,
                .camera => .camera,
                .settings => .settings,
                else => .info,
            };
            if (card_w >= 110) {
                if (sel) {
                    canvas4.fillRoundedRect(canvas, med_x, med_y, 64, 64, 16, canvas4.BLACK);
                    canvas4.drawIcon(canvas, icon_kind, med_x +| 16, med_y +| 16, 32, canvas4.WHITE, canvas4.BLACK);
                } else {
                    canvas4.fillRoundedRectDither(canvas, med_x, med_y, 64, 64, 16, 238);
                    canvas4.strokeRoundedRect(canvas, med_x, med_y, 64, 64, 16, 1, canvas4.SILVER);
                    canvas4.drawIcon(canvas, icon_kind, med_x +| 16, med_y +| 16, 32, canvas4.BLACK, canvas4.PAPER_WARM);
                }
            }

            // Editorial category kicker + crisp navigation chevron in top-right
            if (card_w > 180) {
                const kicker = switch (entry.icon) {
                    .reader => "LIBRARY",
                    .music => "HI-RES DAP",
                    .camera => "OPTICS",
                    .settings => "SYSTEM",
                    else => "SANDBOX",
                };
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = med_x +| 76, .y = med_y +| 22, .w = card_w -| 162, .h = 20 },
                    kicker,
                    .right,
                    canvas4.SLATE,
                    bg,
                    STYLE_CAPTION,
                );
                canvas4.drawChevron(canvas, x +| card_w -| 42, med_y +| 24, 16, .right, if (sel) canvas4.BLACK else canvas4.MID_GRAY);
            }

            // Proportional bold title + live hardware/state subtitle
            const text_w: u16 = card_w -| 56;
            canvas4.drawTextAligned(
                canvas,
                .{ .x = x +| 28, .y = y +| 106, .w = text_w, .h = 44 },
                entry.title(),
                .left,
                canvas4.BLACK,
                bg,
                STYLE_TITLE,
            );

            var sub_buf: [64]u8 = undefined;
            const sub = formatCoreSubtitle(app, entry.icon, latest_book, latest_photo, &sub_buf);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = x +| 28, .y = y +| 158, .w = text_w, .h = 32 },
                sub,
                .left,
                canvas4.SLATE,
                bg,
                STYLE_SUB,
            );
        }

        fn drawFwappSection(
            app: *const launcher_app.LauncherApp,
            canvas: *Os.Canvas,
            w: u16,
            mid_top: u16,
            fwapp_total: usize,
        ) usize {
            canvas4.drawRule(canvas, 28, mid_top, w -| 56, canvas4.SILVER, false);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = 28, .y = mid_top +| 14, .w = (w -| 56) * 2 / 3, .h = 24 },
                "MPU SANDBOX APPS",
                .left,
                canvas4.DARK_GRAY,
                canvas4.WHITE,
                STYLE_EYEBROW,
            );
            if (w > 320) {
                var cbuf: [24]u8 = undefined;
                const ctxt = std.fmt.bufPrint(&cbuf, "{d} .FWAPP", .{fwapp_total}) catch ".FWAPP";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 28, .y = mid_top +| 14, .w = w -| 56, .h = 24 },
                    ctxt,
                    .right,
                    canvas4.SLATE,
                    canvas4.WHITE,
                    STYLE_CAPTION,
                );
            }

            // Exact interaction.zig .fwapp strip geometry: tile_y = mid_top + 52 (592), h = 148
            const tile_w: u16 = (w -| 112) / 3;
            const tile_y: u16 = mid_top +| 52;
            var drawn: usize = 0;
            for (app.reg.entries[0..app.reg.count], 0..) |*entry, idx| {
                if (entry.kind != .third_party_fwapp) continue;
                if (drawn >= 3) break;
                const tx: u16 = 28 +| @as(u16, @intCast(drawn)) *| (tile_w +| 28);
                const sel = (idx == app.reg.selected_index);
                const bg: u4 = if (sel) canvas4.PAPER_WARM else canvas4.WHITE;
                canvas4.drawCardElevated(canvas, tx, tile_y, tile_w, 148, 16, bg, if (sel) canvas4.BLACK else canvas4.SLATE, if (sel) 2 else 1);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = tx +| 18, .y = tile_y +| 18, .w = tile_w -| 36, .h = 32 },
                    entry.title(),
                    .left,
                    canvas4.BLACK,
                    bg,
                    STYLE_BODY_BOLD,
                );
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = tx +| 18, .y = tile_y +| 54, .w = tile_w -| 36, .h = 24 },
                    entry.version(),
                    .left,
                    canvas4.SLATE,
                    bg,
                    STYLE_CAPTION,
                );
                const pill_w: u16 = @min(tile_w -| 36, 176);
                const badge = if (entry.signature_verified) "MPU VERIFIED" else "DEV UNSIGNED";
                drawPropPill(canvas, tx +| 18, tile_y +| 96, pill_w, 34, badge, entry.signature_verified, canvas4.BLACK, canvas4.WHITE, STYLE_CAPTION);
                drawn += 1;
            }
            return drawn;
        }

        fn drawCurrentlyReadingHero(
            canvas: *Os.Canvas,
            w: u16,
            top_y: u16,
            latest_book: ?*const recent.RecentItem,
        ) void {
            canvas4.drawRule(canvas, 28, top_y, w -| 56, canvas4.SILVER, false);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = 28, .y = top_y +| 14, .w = (w -| 56) * 2 / 3, .h = 24 },
                "CURRENTLY READING",
                .left,
                canvas4.DARK_GRAY,
                canvas4.WHITE,
                STYLE_EYEBROW,
            );
            if (w > 340) {
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 28, .y = top_y +| 14, .w = w -| 56, .h = 24 },
                    "300 PPI E-PAPER",
                    .right,
                    canvas4.SLATE,
                    canvas4.WHITE,
                    STYLE_CAPTION,
                );
            }

            const card_y: u16 = top_y +| 50;
            const card_h: u16 = 286;
            const card_w: u16 = w -| 56;
            canvas4.drawCardElevated(canvas, 28, card_y, card_w, card_h, 20, canvas4.WHITE, canvas4.DARK_GRAY, 2);

            const book_title = if (latest_book) |b| b.label() else "Alice's Adventures in Wonderland";
            const book_sub = if (latest_book) |b|
                (if (b.subtitle().len > 0) b.subtitle() else "EPUB Library  \xC2\xB7  Continue Reading")
            else
                "Lewis Carroll  \xC2\xB7  Ch. I: Down the Rabbit-Hole";
            const progress_pct: u8 = if (latest_book) |b| (parsePercent(b.subtitle()) orelse 34) else 34;

            // Sculpted monochrome hardcover book thumbnail (2:3 proportion)
            const cov_x: u16 = 54;
            const cov_y: u16 = card_y +| 24;
            const cov_w: u16 = 166;
            const cov_h: u16 = 238;
            if (card_w > cov_w + 120) {
                drawSculptedBookCover(canvas, cov_x, cov_y, cov_w, cov_h, book_title);
            }

            // Editorial typography, crisp progress bar + tabular %, and Resume CTA pill
            const tx: u16 = if (card_w > cov_w + 120) cov_x +| cov_w +| 32 else 48;
            const tw: u16 = w -| (tx +| 52);
            if (tw < 40) return;

            canvas4.drawTextAligned(
                canvas,
                .{ .x = tx, .y = card_y +| 30, .w = tw, .h = 20 },
                "EPUB  \xC2\xB7  IN PROGRESS",
                .left,
                canvas4.SLATE,
                canvas4.WHITE,
                STYLE_CAPTION,
            );
            canvas4.drawTextAligned(
                canvas,
                .{ .x = tx, .y = card_y +| 54, .w = tw, .h = 46 },
                book_title,
                .left,
                canvas4.BLACK,
                canvas4.WHITE,
                STYLE_TITLE,
            );
            canvas4.drawTextAligned(
                canvas,
                .{ .x = tx, .y = card_y +| 106, .w = tw, .h = 32 },
                book_sub,
                .left,
                canvas4.SLATE,
                canvas4.WHITE,
                STYLE_SUB,
            );

            // Crisp progress bar with Bayer track + AA progress indicator dot + tabular %
            const bar_y: u16 = card_y +| 158;
            const bar_h: u16 = 12;
            const bar_w: u16 = @min(tw -| 96, 580);
            if (bar_w >= 24) {
                canvas4.fillRoundedRectDither(canvas, tx, bar_y, bar_w, bar_h, 6, 228);
                canvas4.strokeRoundedRect(canvas, tx, bar_y, bar_w, bar_h, 6, 1, canvas4.MID_GRAY);
                const permille: u16 = @as(u16, progress_pct) * 10;
                const fill_w: u16 = @intCast((@as(u32, bar_w -| 2) * permille) / 1000);
                if (fill_w > 0) {
                    canvas4.fillRoundedRect(canvas, tx +| 1, bar_y +| 1, fill_w, bar_h -| 2, 5, canvas4.BLACK);
                    canvas4.fillCircleAA(
                        canvas,
                        @as(i32, @intCast(tx +| 1 +| fill_w)),
                        @as(i32, @intCast(bar_y +| (bar_h / 2))),
                        6,
                        canvas4.BLACK,
                        canvas4.WHITE,
                    );
                }
                var pbuf: [8]u8 = undefined;
                const ptxt = std.fmt.bufPrint(&pbuf, "{d}%", .{progress_pct}) catch "0%";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = tx +| bar_w +| 18, .y = bar_y -| 10, .w = 76, .h = 32 },
                    ptxt,
                    .left,
                    canvas4.BLACK,
                    canvas4.WHITE,
                    STYLE_BODY_BOLD,
                );
            }

            // Action strip: solid Resume pill + subtle format pill
            const btn_y: u16 = card_y +| 204;
            const resume_w: u16 = @min(tw, 260);
            drawPropPill(canvas, tx, btn_y, resume_w, 48, "Resume Reading", true, canvas4.BLACK, canvas4.WHITE, STYLE_BODY_BOLD);
            if (tw > 454) {
                drawPropPill(canvas, tx +| 276, btn_y, 174, 48, "GC16 Crisp", false, canvas4.DARK_GRAY, canvas4.PAPER_WARM, STYLE_SUB);
            }
        }

        fn drawSculptedBookCover(canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, title: []const u8) void {
            // Layered Bayer drop shadow
            canvas4.fillRoundedRectDither(canvas, x +| 6, y +| 8, w, h, 8, 196);
            // Subtle page-block thickness on right edge
            canvas4.fillRoundedRect(canvas, x +| 4, y +| 3, w, h -| 4, 6, canvas4.PAPER_WARM);
            canvas4.strokeRoundedRect(canvas, x +| 4, y +| 3, w, h -| 4, 6, 1, canvas4.SILVER);
            // Main cover gradient & crisp hardcover outline
            canvas4.drawGradientBand(canvas, .{ .x = x, .y = y, .w = w -| 4, .h = h }, 248, 218, true);
            canvas4.strokeRoundedRect(canvas, x, y, w -| 4, h, 6, 2, canvas4.BLACK);

            // Cloth spine + hinge crease + highlight
            const spine_w: u16 = 18;
            canvas4.fillRoundedRect(canvas, x, y, spine_w, h, 4, canvas4.BLACK);
            canvas.fillRect(.{ .x = x +| spine_w -| 4, .y = y, .w = 4, .h = h }, canvas4.BLACK);
            canvas.drawVLine(x +| spine_w, y +| 2, h -| 4, canvas4.SLATE);
            canvas.drawVLine(x +| spine_w +| 1, y +| 2, h -| 4, canvas4.WHITE);

            // Ornamental bookmark ribbon at top-right of cover
            canvas4.drawIcon(canvas, .bookmark, x +| w -| 34, y +| 6, 22, canvas4.BLACK, canvas4.PAPER_WARM);

            // Interior editorial frame + miniature typography (auto-fits longest word cleanly)
            const ix: u16 = x +| spine_w +| 10;
            const iw: u16 = w -| (spine_w +| 22);
            canvas4.drawRule(canvas, ix, y +| 34, iw, canvas4.BLACK, true);
            const cover_style = pickCoverTitleStyle(title, iw);
            _ = canvas4.drawTextWrapped(
                canvas,
                .{ .x = ix, .y = y +| 52, .w = iw, .h = 94 },
                title,
                .center,
                canvas4.BLACK,
                canvas4.PAPER_WARM,
                cover_style,
            );
            // Minimalist geometric medallion motif
            const mx: i32 = @as(i32, @intCast(ix +| iw / 2));
            const my: i32 = @as(i32, @intCast(y +| 166));
            canvas4.strokeCircleAA(canvas, mx, my, 12, 1, canvas4.DARK_GRAY, canvas4.PAPER_WARM);
            canvas4.fillCircleAA(canvas, mx, my, 3, canvas4.BLACK, canvas4.PAPER_WARM);

            canvas4.drawRule(canvas, ix, y +| h -| 40, iw, canvas4.MID_GRAY, false);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = ix, .y = y +| h -| 30, .w = iw, .h = 18 },
                "CLASSIC",
                .center,
                canvas4.SLATE,
                canvas4.PAPER_WARM,
                STYLE_CAPTION,
            );
        }

        fn drawRecentActivity(
            app: *const launcher_app.LauncherApp,
            canvas: *Os.Canvas,
            w: u16,
            recent_y: u16,
            mini_bar_y: u16,
        ) void {
            canvas4.drawRule(canvas, 28, recent_y, w -| 56, canvas4.BLACK, true);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = 28, .y = recent_y +| 16, .w = (w -| 56) * 2 / 3, .h = 24 },
                "RECENT ACTIVITY",
                .left,
                canvas4.BLACK,
                canvas4.WHITE,
                STYLE_EYEBROW,
            );
            const items = app.recent_feed.slice();
            if (w > 320) {
                var rbuf: [24]u8 = undefined;
                const rtxt = if (items.len > 0)
                    (std.fmt.bufPrint(&rbuf, "{d} RECENT", .{items.len}) catch "RECENT")
                else
                    "HISTORY";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 28, .y = recent_y +| 16, .w = w -| 56, .h = 24 },
                    rtxt,
                    .right,
                    canvas4.SLATE,
                    canvas4.WHITE,
                    STYLE_CAPTION,
                );
            }

            for (items, 0..) |*item, i| {
                if (i >= 4) break;
                const ry_u32: u32 = @as(u32, recent_y) + 56 + @as(u32, @intCast(i)) * 72;
                if (ry_u32 + 62 > mini_bar_y -| 12) break;
                const ry: u16 = @intCast(ry_u32);
                canvas4.drawCardElevated(canvas, 28, ry, w -| 56, 62, 14, canvas4.WHITE, canvas4.SILVER, 1);
                const r_icon: canvas4.IconKind = switch (item.kind) {
                    .book_read => .book,
                    .audio_play => .vinyl,
                    .photo_capture => .camera,
                    .app_launch => .settings,
                };
                if (w > 120) {
                    canvas4.fillRoundedRect(canvas, 40, ry +| 11, 40, 40, 10, canvas4.PAPER_WARM);
                    canvas4.drawIcon(canvas, r_icon, 48, ry +| 19, 24, canvas4.BLACK, canvas4.PAPER_WARM);
                }
                const avail_w: u16 = w -| 164;
                if (w >= 540 and item.subtitle().len > 0) {
                    const left_w: u16 = avail_w * 55 / 100;
                    const right_w: u16 = avail_w -| left_w -| 16;
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = 94, .y = ry +| 15, .w = left_w, .h = 32 },
                        item.label(),
                        .left,
                        canvas4.BLACK,
                        canvas4.WHITE,
                        STYLE_BODY_BOLD,
                    );
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = 94 +| left_w +| 16, .y = ry +| 15, .w = right_w, .h = 32 },
                        item.subtitle(),
                        .right,
                        canvas4.SLATE,
                        canvas4.WHITE,
                        STYLE_SUB,
                    );
                } else {
                    canvas4.drawTextAligned(
                        canvas,
                        .{ .x = 94, .y = ry +| 15, .w = avail_w, .h = 32 },
                        item.label(),
                        .left,
                        canvas4.BLACK,
                        canvas4.WHITE,
                        STYLE_BODY_BOLD,
                    );
                }
                if (w > 100) {
                    canvas4.drawChevron(canvas, w -| 58, ry +| 24, 14, .right, canvas4.MID_GRAY);
                }
            }

            if (items.len == 0 and recent_y +| 132 <= mini_bar_y) {
                canvas4.fillRoundedRect(canvas, 28, recent_y +| 56, w -| 56, 72, 14, canvas4.PAPER_WARM);
                canvas4.strokeRoundedRect(canvas, 28, recent_y +| 56, w -| 56, 72, 14, 1, canvas4.SILVER);
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 48, .y = recent_y +| 76, .w = w -| 96, .h = 32 },
                    "Open a book, track, or camera capture to populate history",
                    .center,
                    canvas4.SLATE,
                    canvas4.PAPER_WARM,
                    STYLE_SUB,
                );
            }
        }

        fn drawNowPlayingMiniBar(
            app: *const launcher_app.LauncherApp,
            canvas: *Os.Canvas,
            w: u16,
            y: u16,
            latest_audio: ?*const recent.RecentItem,
        ) void {
            const dap_active = app.shade.desktop_amp_active or (latest_audio != null);
            const route_lbl = app.shade.audio_route.label();

            if (dap_active) {
                const bar_h: u16 = 64;
                canvas4.drawCardElevated(canvas, 28, y, w -| 56, bar_h, 18, canvas4.PAPER_WARM, canvas4.BLACK, 2);

                // AA sculpted vinyl disc
                const cy: i32 = @as(i32, @intCast(y)) + 32;
                if (w > 120) {
                    canvas4.fillCircleAA(canvas, 64, cy, 20, canvas4.BLACK, canvas4.PAPER_WARM);
                    canvas4.strokeCircleAA(canvas, 64, cy, 13, 1, canvas4.SILVER, canvas4.BLACK);
                    canvas4.fillCircleAA(canvas, 64, cy, 5, canvas4.WHITE, canvas4.BLACK);
                }

                const track_title = if (latest_audio) |a| a.label() else "Now Playing";
                var sbuf: [72]u8 = undefined;
                const sub = if (latest_audio) |a|
                    (if (a.subtitle().len > 0)
                        (std.fmt.bufPrint(&sbuf, "{s}  \xC2\xB7  {s}", .{ a.subtitle(), route_lbl }) catch route_lbl)
                    else
                        (std.fmt.bufPrint(&sbuf, "ES9039Q2M  \xC2\xB7  {s}", .{route_lbl}) catch route_lbl))
                else
                    (std.fmt.bufPrint(&sbuf, "Desktop +/-12V  \xC2\xB7  {s}", .{route_lbl}) catch route_lbl);

                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 98, .y = y +| 8, .w = w -| 212, .h = 26 },
                    track_title,
                    .left,
                    canvas4.BLACK,
                    canvas4.PAPER_WARM,
                    STYLE_BODY_BOLD,
                );
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 98, .y = y +| 36, .w = w -| 212, .h = 20 },
                    sub,
                    .left,
                    canvas4.SLATE,
                    canvas4.PAPER_WARM,
                    STYLE_CAPTION,
                );

                // AA circular play/pause control on right
                if (w > 160) {
                    const bx: i32 = @as(i32, @intCast(w -| 66));
                    canvas4.fillCircleAA(canvas, bx, cy, 20, canvas4.BLACK, canvas4.PAPER_WARM);
                    canvas4.drawIcon(canvas, .pause, w -| 78, y +| 20, 24, canvas4.WHITE, canvas4.BLACK);
                }
            } else {
                // Whisper-quiet standby audio dock (lightweight so it stays sleek beneath any shell chrome)
                const sy: u16 = y +| 6;
                const sh: u16 = 52;
                canvas4.fillRoundedRect(canvas, 28, sy, w -| 56, sh, 16, canvas4.PAPER_WARM);
                canvas4.strokeRoundedRect(canvas, 28, sy, w -| 56, sh, 16, 1, canvas4.SILVER);
                if (w > 120) {
                    canvas4.drawIcon(canvas, .vinyl, 44, sy +| 12, 28, canvas4.DARK_GRAY, canvas4.PAPER_WARM);
                }
                var sbuf: [64]u8 = undefined;
                const sub = std.fmt.bufPrint(&sbuf, "Audio Ready  \xC2\xB7  ES9039Q2M  \xC2\xB7  {s}", .{route_lbl}) catch "Audio Ready";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 84, .y = sy +| 10, .w = w -| 168, .h = 32 },
                    sub,
                    .left,
                    canvas4.DARK_GRAY,
                    canvas4.PAPER_WARM,
                    STYLE_SUB,
                );
                if (w > 140) {
                    canvas4.drawChevron(canvas, w -| 58, sy +| 19, 14, .right, canvas4.MID_GRAY);
                }
            }
        }

        fn drawQuickShade(app: *const launcher_app.LauncherApp, canvas: *Os.Canvas, w: u16, h: u16) void {
            const shade_h: u16 = @min(h, 480);

            // Soft Bayer gradient shadow beneath the shade edge
            if (h > shade_h) {
                canvas4.drawGradientBand(canvas, .{ .x = 0, .y = shade_h, .w = w, .h = @min(h - shade_h, 18) }, 176, 255, true);
            }

            // Clean paper sheet with subtle top Bayer header band
            canvas4.fillRoundedRect(canvas, 0, 0, w, shade_h, 24, canvas4.WHITE);
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = 28 }, canvas4.WHITE);
            canvas4.fillRectDither(canvas, .{ .x = 0, .y = 0, .w = w, .h = @min(shade_h, 76) }, 242);
            canvas.fillRect(.{ .x = 0, .y = shade_h -| 3, .w = w, .h = 3 }, canvas4.BLACK);
            // Centered drag handle pill at bottom of shade
            canvas4.fillRoundedRect(canvas, (w -| 88) / 2, shade_h -| 18, 88, 6, 3, canvas4.MID_GRAY);

            // Header bar
            canvas4.drawTextAligned(
                canvas,
                .{ .x = 28, .y = 18, .w = (w -| 56) * 2 / 3, .h = 40 },
                "Quick Controls",
                .left,
                canvas4.BLACK,
                canvas4.PAPER_WARM,
                STYLE_TITLE,
            );
            if (w > 380) {
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 28, .y = 28, .w = w -| 56, .h = 22 },
                    "SWIPE UP TO CLOSE",
                    .right,
                    canvas4.SLATE,
                    canvas4.PAPER_WARM,
                    STYLE_CAPTION,
                );
            }
            canvas4.drawRule(canvas, 28, 76, w -| 56, canvas4.SILVER, false);

            // Frontlight section eyebrow
            canvas4.drawTextAligned(
                canvas,
                .{ .x = 28, .y = 94, .w = (w -| 56) / 2, .h = 20 },
                "FRONTLIGHT",
                .left,
                canvas4.SLATE,
                canvas4.WHITE,
                STYLE_EYEBROW,
            );
            if (w > 360) {
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = 28, .y = 94, .w = w -| 56, .h = 20 },
                    "DUAL-TONE LED",
                    .right,
                    canvas4.MID_GRAY,
                    canvas4.WHITE,
                    STYLE_CAPTION,
                );
            }

            // Warm & Cool Frontlight Sliders (exact interaction.zig hitboxes: x=148, y=148 & y=220, w=w-268)
            const sw: u16 = w -| 268;
            drawShadeSliderRow(canvas, w, 148, sw, .sun, "Warm", app.shade.frontlight_warm_pct);
            drawShadeSliderRow(canvas, w, 220, sw, .moon, "Cool", app.shade.frontlight_cool_pct);

            canvas4.drawRule(canvas, 28, 284, w -| 56, canvas4.SILVER, false);

            // 4 Tactile Pill-Styled Quick Toggle Cards (exact interaction.zig hitboxes: y=316..420)
            const tile_w: u16 = (w -| 100) / 4;
            const ty: u16 = 316;
            const route_icon: canvas4.IconKind = switch (app.shade.audio_route) {
                .bal_4_4mm => .jack_44,
                .se_3_5mm => .jack_35,
                .bluetooth => .bluetooth,
                .usb_dac => .music,
            };
            const tiles = [_]struct {
                title: []const u8,
                sub: []const u8,
                icon: canvas4.IconKind,
                active: bool,
                is_wifi: bool,
            }{
                .{
                    .title = "Wi-Fi",
                    .sub = if (app.shade.wifi_enabled) "CONNECTED" else "OFF",
                    .icon = .wifi,
                    .active = app.shade.wifi_enabled,
                    .is_wifi = true,
                },
                .{
                    .title = "Bluetooth",
                    .sub = if (app.shade.bt_enabled) "ACTIVE" else "OFF",
                    .icon = .bluetooth,
                    .active = app.shade.bt_enabled,
                    .is_wifi = false,
                },
                .{
                    .title = app.shade.audio_route.label(),
                    .sub = if (app.shade.desktop_amp_active) "+/-12V AMP" else "AUDIO OUT",
                    .icon = route_icon,
                    .active = app.shade.desktop_amp_active,
                    .is_wifi = false,
                },
                .{
                    .title = app.shade.refresh_mode.label(),
                    .sub = "E-INK MODE",
                    .icon = .display,
                    .active = false,
                    .is_wifi = false,
                },
            };
            for (tiles, 0..) |t, i| {
                const tx: u16 = 20 +| @as(u16, @intCast(i)) *| (tile_w +| 20);
                const bg: u4 = if (t.active) canvas4.BLACK else canvas4.WHITE;
                const fg: u4 = if (t.active) canvas4.WHITE else canvas4.BLACK;
                const sub_fg: u4 = if (t.active) canvas4.SILVER else canvas4.SLATE;
                canvas4.drawCardElevated(canvas, tx, ty, tile_w, 104, 18, bg, if (t.active) canvas4.BLACK else canvas4.DARK_GRAY, if (t.active) 2 else 1);
                if (tile_w >= 40) {
                    const ix = tx +| (tile_w -| 32) / 2;
                    if (t.is_wifi) {
                        canvas4.drawWifiIcon(canvas, ix, ty +| 14, 32, if (t.active) 3 else 1, fg, bg);
                    } else {
                        canvas4.drawIcon(canvas, t.icon, ix, ty +| 14, 32, fg, bg);
                    }
                }
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = tx +| 10, .y = ty +| 50, .w = tile_w -| 20, .h = 26 },
                    t.title,
                    .center,
                    fg,
                    bg,
                    STYLE_BODY_BOLD,
                );
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = tx +| 10, .y = ty +| 78, .w = tile_w -| 20, .h = 18 },
                    t.sub,
                    .center,
                    sub_fg,
                    bg,
                    STYLE_CAPTION,
                );
            }
        }

        fn drawShadeSliderRow(
            canvas: *Os.Canvas,
            w: u16,
            y: u16,
            sw: u16,
            icon: canvas4.IconKind,
            label: []const u8,
            pct: u8,
        ) void {
            const clamped: u8 = @min(pct, 100);
            canvas4.drawIcon(canvas, icon, 28, y +| 2, 28, canvas4.BLACK, canvas4.WHITE);
            canvas4.drawTextAligned(
                canvas,
                .{ .x = 64, .y = y +| 2, .w = 76, .h = 28 },
                label,
                .left,
                canvas4.BLACK,
                canvas4.WHITE,
                STYLE_BODY_BOLD,
            );
            if (sw >= 24) {
                canvas4.drawSlider(canvas, 148, y, sw, 32, clamped, canvas4.BLACK, canvas4.WHITE, canvas4.PAPER_WARM);
                // Precision midpoint & endpoint micro-ticks
                canvas.drawVLine(148, y +| 36, 4, canvas4.SILVER);
                canvas.drawVLine(148 +| sw / 2, y +| 36, 5, canvas4.MID_GRAY);
                canvas.drawVLine(148 +| sw -| 1, y +| 36, 4, canvas4.SILVER);
            }
            if (w > 116) {
                var buf: [8]u8 = undefined;
                const txt = std.fmt.bufPrint(&buf, "{d}%", .{clamped}) catch "0%";
                canvas4.drawTextAligned(
                    canvas,
                    .{ .x = w -| 108, .y = y +| 2, .w = 80, .h = 28 },
                    txt,
                    .right,
                    canvas4.BLACK,
                    canvas4.WHITE,
                    STYLE_BODY_BOLD,
                );
            }
        }
    };
}

fn drawPropPill(
    canvas: anytype,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    text: []const u8,
    filled: bool,
    fg: u4,
    bg: u4,
    style: canvas4.FontStyle,
) void {
    if (w == 0 or h == 0) return;
    const fill_c: u4 = if (filled) fg else bg;
    const text_c: u4 = if (filled) bg else fg;
    canvas4.fillRoundedRect(canvas, x, y, w, h, h / 2, fill_c);
    if (!filled) {
        canvas4.strokeRoundedRect(canvas, x, y, w, h, h / 2, 1, fg);
    }
    canvas4.drawTextAligned(
        canvas,
        .{ .x = x +| 12, .y = y, .w = w -| 24, .h = h },
        text,
        .center,
        text_c,
        fill_c,
        style,
    );
}

fn findLatestActivity(app: *const launcher_app.LauncherApp, kind: recent.ActivityKind) ?*const recent.RecentItem {
    for (app.recent_feed.slice()) |*item| {
        if (item.kind == kind) return item;
    }
    return null;
}

fn formatCoreSubtitle(
    app: *const launcher_app.LauncherApp,
    icon: registry.TileIcon,
    latest_book: ?*const recent.RecentItem,
    latest_photo: ?*const recent.RecentItem,
    buf: *[64]u8,
) []const u8 {
    return switch (icon) {
        .reader => if (latest_book) |b|
            (std.fmt.bufPrint(buf, "Continue: {s}", .{b.label()}) catch "4 EPUBs  \xC2\xB7  300 PPI Reflow")
        else
            "4 EPUBs  \xC2\xB7  300 PPI Reflow",
        .music => blk: {
            const r = app.shade.audio_route.label();
            break :blk if (app.shade.desktop_amp_active)
                (std.fmt.bufPrint(buf, "ES9039Q2M  \xC2\xB7  {s} HV", .{r}) catch "ES9039Q2M Hi-Res")
            else
                (std.fmt.bufPrint(buf, "ES9039Q2M  \xC2\xB7  {s}", .{r}) catch "ES9039Q2M Hi-Res");
        },
        .camera => if (latest_photo) |p|
            (std.fmt.bufPrint(buf, "Last: {s}", .{p.label()}) catch "IMX708  \xC2\xB7  Monochrom Live")
        else
            "IMX708  \xC2\xB7  Monochrom Live",
        .settings => std.fmt.bufPrint(
            buf,
            "{s}  \xC2\xB7  Light {d}%/{d}%",
            .{
                app.shade.refresh_mode.label(),
                @min(app.shade.frontlight_warm_pct, 100),
                @min(app.shade.frontlight_cool_pct, 100),
            },
        ) catch "Display, 2S Power & OTA",
        else => "MPU Sandbox Module",
    };
}

fn pickCoverTitleStyle(title: []const u8, max_w: u16) canvas4.FontStyle {
    const candidates = [_]canvas4.FontStyle{
        .{ .scale = 2, .bold = true, .aa = true, .line_height = 30 },
        .{ .scale = 2, .bold = false, .aa = true, .tracking = -1, .line_height = 28 },
        .{ .scale = 1, .bold = true, .aa = false, .tracking = 1, .line_height = 20 },
    };
    for (candidates) |st| {
        if (maxWordWidthPx(title, st) <= max_w) return st;
    }
    return .{ .scale = 1, .bold = true, .aa = false, .line_height = 18 };
}

fn maxWordWidthPx(text: []const u8, style: canvas4.FontStyle) u16 {
    var best: u16 = 0;
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |word| {
        best = @max(best, canvas4.measureTextPx(word, style));
    }
    return best;
}

fn parsePercent(s: []const u8) ?u8 {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] >= '0' and s[i] <= '9') {
            var val: u16 = 0;
            var j = i;
            while (j < s.len and s[j] >= '0' and s[j] <= '9') : (j += 1) {
                val = @min(val *| 10 +| (s[j] - '0'), 100);
            }
            if (j < s.len and s[j] == '%') {
                return @intCast(val);
            }
            i = j;
        }
    }
    return null;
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

test "launcher renderer updates hero book card and active now-playing bar from live activity with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var home = launcher_app.LauncherApp.init();
    _ = R.draw(&home, &canvas);
    const crc_idle = canvas.crc32();

    home.handleAction(.{ .record_activity = .{
        .kind = .book_read,
        .app_id = "reader",
        .label = "Frankenstein",
        .subtitle = "68% - Letter IV",
        .timestamp_s = 600,
    } });
    home.handleAction(.{ .record_activity = .{
        .kind = .audio_play,
        .app_id = "dap",
        .label = "Blue in Green",
        .subtitle = "FLAC 96kHz/24-bit",
        .timestamp_s = 610,
    } });
    home.shade.audio_route = .bal_4_4mm;
    home.shade.desktop_amp_active = true;
    _ = R.draw(&home, &canvas);
    const crc_active = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_idle != crc_active);
    try std.testing.expectEqual(@as(?u8, 68), parsePercent("68% - Letter IV"));
    try std.testing.expectEqual(@as(?u8, 100), parsePercent("140%"));
    try std.testing.expectEqual(@as(?u8, null), parsePercent("No percent"));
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
