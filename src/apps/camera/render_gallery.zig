//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Gallery screen renderer extracted from `src/apps/camera/render.zig` to keep
//! both files compact (< 1000 production lines) and cleanly modular.
//! Supports aspect-fit letterboxing, 1x-4x digital zoom/pan, 90-degree rotation,
//! adaptive whiteboard thresholding, complete EXIF + OCR summary plates,
//! sliding filmstrip with `<` / `>` arrows, explicit Prev/Next & Retry buttons,
//! rename keyboard modal, and sparse Bayer scrim delete modal.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cam_app = @import("app.zig");
const cam_gallery = @import("gallery.zig");
const cam_tools = @import("gallery_tools.zig");
const cam_layout = @import("layout.zig");

const Rect = ui_gfx.Rect;
const Surface = ui_gfx.Surface;
const RenderCtx = ui_gfx.RenderCtx;
const Layout = cam_layout.Layout;

pub const GalleryRenderStats = struct {
    modal_drawn: bool = false,
};

pub fn writeUintZeroPad(w: *ui_gfx.fmt.SliceWriter, val: u64, min_width: usize) void {
    var tmp: [20]u8 = undefined;
    var v = val;
    var i: usize = tmp.len;
    if (v == 0) {
        i -= 1;
        tmp[i] = '0';
    } else {
        while (v > 0) : (v /= 10) {
            i -= 1;
            tmp[i] = @intCast('0' + (v % 10));
        }
    }
    const digits = tmp.len - i;
    var pad: usize = digits;
    while (pad < min_width) : (pad += 1) w.writeByte('0');
    w.writeSlice(tmp[i..]);
}

pub fn drawBackPillCompat(ctx: RenderCtx, rect: Rect, label: []const u8) void {
    if (@hasDecl(ui_gfx.chrome, "drawBackPill")) {
        ui_gfx.chrome.drawBackPill(ctx, rect, label);
        return;
    }
    const br = rect.clamp(ctx.surf.width(), ctx.surf.height());
    if (br.w < 24 or br.h < 20) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, br.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, br, rad, th.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, br, rad, 2, th.border_strong);
    const icon_sz: u16 = @min(@max(br.h -| 20, 14), 22);
    const iy: u16 = br.y +| (br.h -| icon_sz) / 2;
    if (br.w >= 76 and label.len > 0) {
        const ix: u16 = br.x +| 12;
        ui_gfx.drawIcon(ctx.surf, .back, ix, iy, icon_sz, th.ink, th.bg);
        const lbl_x = ix +| icon_sz +| 4;
        const lbl_r = Rect.init(lbl_x, br.y, br.right() -| (lbl_x +| 8), br.h);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lbl_r, label, .center, th.ink, th.bg);
    } else {
        const ix: u16 = br.x +| (br.w -| icon_sz) / 2;
        ui_gfx.drawIcon(ctx.surf, .back, ix, iy, icon_sz, th.ink, th.bg);
    }
}

pub fn noticeMessage(app: *const cam_app.CameraApp, out: []u8) []const u8 {
    if (app.notice == .saved_ok and app.lastSavedName().len > 0) {
        var sw = ui_gfx.fmt.SliceWriter.init(out);
        sw.writeSlice("SAVED ");
        sw.writeSlice(app.lastSavedName());
        return sw.written();
    }
    return switch (app.notice) {
        .none => "",
        .saved_ok => "PHOTO SAVED TO SD",
        .sensor_unavailable => "NO CAMERA SENSOR",
        .capture_unavailable => "CAPTURE UNAVAILABLE",
        .sd_not_mounted => "NO SD CARD",
        .storage_full => "SD STORAGE FULL",
        .gallery_full => "GALLERY INDEX FULL",
        .flash_thermal_locked => "FLASH HOT - COOLDOWN",
        .camera_thermal_shutdown => "CAMERA THERMAL SHUTDOWN",
        .photo_deleted => "PHOTO DELETED",
        .delete_failed => "DELETE FAILED",
        .photo_load_failed => "PHOTO LOAD FAILED",
        .burst_cooldown => "CAMERA COOLDOWN (30s limit) - TAP TO RESUME",
        .photo_renamed => "PHOTO RENAMED",
        .rename_failed => "RENAME FAILED",
        .photo_rotated => "ROTATED 90 DEG",
        .whiteboard_on => "WHITEBOARD ENHANCE ON",
        .whiteboard_off => "WHITEBOARD ENHANCE OFF",
        .ocr_done => "OCR SCAN COMPLETE",
        .note_attached => "ATTACHED TO BOOK NOTES",
        .note_failed => "NOTE ATTACH FAILED",
    };
}

pub noinline fn drawNoticeBanner(app: *const cam_app.CameraApp, ctx: RenderCtx, rect: Rect) void {
    var mbuf: [64]u8 = undefined;
    const msg = noticeMessage(app, &mbuf);
    if (msg.len == 0) return;
    const th = ctx.theme;
    const fill = th.accent;
    const fg = th.accent_fg;
    const rad = @min(th.radius_pill, rect.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, fill);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 2, fg);
    const body_fits = rect.w >= ui_gfx.measureText(ctx.font(.body), msg) +| 32 and rect.h >= 44;
    const banner_font = if (body_fits) ctx.font(.body) else ctx.font(.caption);
    ui_gfx.drawTextAligned(ctx.surf, banner_font, rect.insetXY(12, 0), msg, .center, fg, fill);
}

/// Aspect-ratio preserving grayscale blit with optional digital zoom/pan,
/// 90-degree rotation (`0, 90, 180, 270`), and adaptive whiteboard thresholding.
pub fn drawGray8Transformed(
    surf: *Surface,
    outer_dst: Rect,
    bg_matte: ui_gfx.Color,
    src: []const u8,
    src_w: u16,
    src_h: u16,
    zoom_permille: u16,
    pan_x: i16,
    pan_y: i16,
    rotation_deg: u16,
    whiteboard: bool,
) void {
    if (outer_dst.isEmpty() or src_w == 0 or src_h == 0) return;
    if (src.len < @as(usize, src_w) * src_h) return;
    surf.fillRect(outer_dst, bg_matte);
    if (surf.pixels == null) {
        surf.markDirtyLocal(outer_dst);
        return;
    }

    const rot = rotation_deg % 360;
    const swapped = (rot == 90 or rot == 270);
    const eff_w: u16 = if (swapped) src_h else src_w;
    const eff_h: u16 = if (swapped) src_w else src_h;
    const crop = cam_tools.zoomCropRect(eff_w, eff_h, zoom_permille, pan_x, pan_y);
    if (crop.w == 0 or crop.h == 0) return;

    const fit = cam_tools.fitAspectRect(outer_dst, crop.w, crop.h);
    const wb_grid = if (whiteboard) cam_tools.WhiteboardGrid.compute(src, src_w, src_h) else cam_tools.WhiteboardGrid{};

    var row_buf: [1088]u8 = undefined;
    const draw_w: u16 = @min(fit.w, @as(u16, @intCast(row_buf.len)));
    for (0..fit.h) |dy_idx| {
        const dy: u16 = @intCast(dy_idx);
        const ry: usize = crop.y + (@as(u32, dy) * crop.h) / fit.h;
        for (0..draw_w) |dx_idx| {
            const dx: u16 = @intCast(dx_idx);
            const rx: usize = crop.x + (@as(u32, dx) * crop.w) / draw_w;
            const Coord = struct { sx: usize, sy: usize };
            const mapped: Coord = switch (rot) {
                90 => .{ .sx = ry, .sy = (@as(usize, src_h) - 1) -| rx },
                180 => .{ .sx = (@as(usize, src_w) - 1) -| rx, .sy = (@as(usize, src_h) - 1) -| ry },
                270 => .{ .sx = (@as(usize, src_w) - 1) -| ry, .sy = rx },
                else => .{ .sx = rx, .sy = ry },
            };
            const sx = @min(mapped.sx, @as(usize, src_w) - 1);
            const sy = @min(mapped.sy, @as(usize, src_h) - 1);
            const raw = src[sy * src_w + sx];
            row_buf[dx] = if (whiteboard) wb_grid.mapPixel(sx, sy, raw) else raw;
        }
        surf.blitGray8Dither(Rect.init(fit.x, fit.y +| dy, draw_w, 1), row_buf[0..draw_w], draw_w);
    }
}

pub fn drawGray8AspectFit(surf: *Surface, dst: Rect, bg_matte: ui_gfx.Color, src: []const u8, src_w: u16, src_h: u16) void {
    drawGray8Transformed(surf, dst, bg_matte, src, src_w, src_h, 1000, 0, 0, 0, false);
}

pub noinline fn drawGallery(app: *const cam_app.CameraApp, ctx: RenderCtx, lo: *const Layout) GalleryRenderStats {
    const surf = ctx.surf;
    const th = ctx.theme;
    const total_cnt = app.gal.totalCount();

    // 1. Top editorial header
    if (!lo.gal_header.isEmpty()) {
        surf.fillRect(lo.gal_header, th.surface);
        if (lo.gal_header.bottom() < surf.height()) {
            ui_gfx.drawRule(surf, lo.gal_header.x, lo.gal_header.bottom(), lo.gal_header.w, th.border_strong, false);
        }
        if (!lo.gal_back_pill.isEmpty()) {
            drawBackPillCompat(ctx, lo.gal_back_pill, "Camera");
        }
        if (!lo.gal_title.isEmpty()) {
            const title_font = if (lo.gal_title.w >= 240) ctx.font(.body) else ctx.font(.caption);
            var tbuf: [48]u8 = undefined;
            var tw = ui_gfx.fmt.SliceWriter.init(&tbuf);
            if (total_cnt > 0) {
                if (lo.gal_title.w >= 300) {
                    tw.writeSlice("PHOTO GALLERY - ");
                }
                tw.writeUint(app.gal.globalSelectedIndex() + 1);
                tw.writeByte('/');
                tw.writeUint(total_cnt);
            } else {
                tw.writeSlice("PHOTO GALLERY");
            }
            ui_gfx.drawTextAligned(surf, title_font, lo.gal_title, tw.written(), .center, th.ink, th.surface);
        }
        if (!lo.gal_delete_pill.isEmpty()) {
            const dp = lo.gal_delete_pill;
            const r = @min(th.radius_pill, dp.h / 2);
            const cnt: []const u8 = if (app.gal.count > 0) "DELETE" else "0 PHOTOS";
            ui_gfx.fillRoundedRect(surf, dp, r, th.bg);
            ui_gfx.strokeRoundedRect(surf, dp, r, 2, th.border_strong);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), dp.insetXY(8, 0), cnt, .center, th.ink, th.bg);
        }
    }

    // 2. Main framed photograph + complete EXIF plate + Prev/Next + Retry
    var notice_rect: Rect = .{};
    if (app.gal.current()) |p| {
        const pc = lo.gal_photo_card;
        if (!pc.isEmpty()) {
            ui_gfx.drawCardElevated(surf, pc, th.radius_card, th.bg, th.border_strong, th.card_elevation);
            const inner = pc.inset(18);
            const meta_h: u16 = @min(@as(u16, if (app.ocrSummary().len > 0) 96 else 80), inner.h / 3);
            const split = inner.splitBottom(meta_h);
            const img_r = split.rest.splitBottom(@min(@as(u16, 10), split.rest.h)).rest;
            if (img_r.w >= 48 and img_r.h >= 48) {
                if (app.gal.viewerPixels()) |vp| {
                    drawGray8Transformed(
                        surf,
                        img_r,
                        th.surface_alt,
                        vp.pixels,
                        vp.width,
                        vp.height,
                        app.gal_zoom_permille,
                        app.gal_pan_x,
                        app.gal_pan_y,
                        app.gal_rotation_deg,
                        app.gal_whiteboard_mode,
                    );
                } else if (app.gal.thumbnailForId(p.id)) |thp| {
                    drawGray8Transformed(
                        surf,
                        img_r,
                        th.surface_alt,
                        thp.pixels,
                        thp.width,
                        thp.height,
                        app.gal_zoom_permille,
                        app.gal_pan_x,
                        app.gal_pan_y,
                        app.gal_rotation_deg,
                        app.gal_whiteboard_mode,
                    );
                } else {
                    surf.fillRect(img_r, th.surface_alt);
                    const empty_lbl = if (app.gal.viewer_load_failed)
                        "Photo load failed"
                    else
                        "Preview unavailable";
                    const lbl_r = Rect.init(img_r.x +| 16, img_r.y +| (img_r.h / 2) -| 28, img_r.w -| 32, 32);
                    ui_gfx.drawTextAligned(surf, ctx.font(.body), lbl_r, empty_lbl, .center, th.muted, th.surface_alt);

                    // Explicit [ Retry ] button on load failure (RA8FW-2598)
                    if (app.gal.viewer_load_failed and !lo.gal_retry_btn.isEmpty()) {
                        const rb = lo.gal_retry_btn;
                        const rr = @min(th.radius_pill, rb.h / 2);
                        ui_gfx.fillRoundedRect(surf, rb, rr, th.accent);
                        ui_gfx.strokeRoundedRect(surf, rb, rr, 2, th.border_strong);
                        ui_gfx.drawTextAligned(surf, ctx.font(.body), rb.insetXY(8, 0), "Retry", .center, th.accent_fg, th.accent);
                    }
                }
                surf.strokeRect(img_r, 2, th.border_strong);

                // On-screen < Prev / Next > navigation pills when >1 photo
                if (total_cnt > 1) {
                    if (!lo.gal_prev_btn.isEmpty()) {
                        const pr = lo.gal_prev_btn;
                        ui_gfx.fillRoundedRect(surf, pr, 10, th.bg);
                        ui_gfx.strokeRoundedRect(surf, pr, 10, 2, th.border_strong);
                        ui_gfx.drawTextAligned(surf, ctx.font(.heading), pr, "<", .center, th.ink, th.bg);
                    }
                    if (!lo.gal_next_btn.isEmpty()) {
                        const nr = lo.gal_next_btn;
                        ui_gfx.fillRoundedRect(surf, nr, 10, th.bg);
                        ui_gfx.strokeRoundedRect(surf, nr, 10, 2, th.border_strong);
                        ui_gfx.drawTextAligned(surf, ctx.font(.heading), nr, ">", .center, th.ink, th.bg);
                    }
                }

                if (img_r.w >= 140 and img_r.h >= 80) {
                    const bw: u16 = @min(@as(u16, 360), img_r.w -| 24);
                    notice_rect = Rect.init(img_r.x +| (img_r.w -| bw) / 2, img_r.y +| 12, bw, 44);
                }
            }

            // Complete EXIF plate: filename, dims, KB, EV, filter, flash, timestamp (+ OCR summary)
            const has_ocr = app.ocrSummary().len > 0;
            const row_h: u16 = split.bottom.h / @as(u16, if (has_ocr) 3 else 2);
            const r_name = Rect.init(split.bottom.x, split.bottom.y, split.bottom.w, row_h);
            const r_exif = Rect.init(split.bottom.x, split.bottom.y +| row_h, split.bottom.w, row_h);
            ui_gfx.drawTextAligned(surf, ctx.font(.body), r_name, p.displayName(), .center, th.ink, th.bg);

            var mbuf: [112]u8 = undefined;
            var mw = ui_gfx.fmt.SliceWriter.init(&mbuf);
            mw.writeUint(p.width);
            mw.writeByte('x');
            mw.writeUint(p.height);
            mw.writeSlice(" - ");
            mw.writeUint(p.size_kb);
            mw.writeSlice(" KB - ");
            var ev_tmp: [16]u8 = undefined;
            var tmp_sc = app.sensor_ctrl;
            tmp_sc.ev_thirds = p.ev_thirds;
            mw.writeSlice(tmp_sc.formatEv(&ev_tmp));
            mw.writeSlice(" - ");
            mw.writeSlice(p.mono_filter.label());
            mw.writeSlice(" - ");
            mw.writeSlice(if (p.flash_fired) "Flash" else "No Flash");
            var ts_tmp: [16]u8 = undefined;
            mw.writeSlice(" - ");
            mw.writeSlice(cam_tools.formatTimestampCompact(p.timestamp_s, &ts_tmp));
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), r_exif, mw.written(), .center, th.muted, th.bg);

            if (has_ocr) {
                const r_ocr = Rect.init(split.bottom.x, split.bottom.y +| row_h * 2, split.bottom.w, split.bottom.h -| row_h * 2);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), r_ocr, app.ocrSummary(), .center, th.ink, th.bg);
            }
        }
    } else if (surf.width() >= 120 and surf.height() >= 200) {
        if (surf.width() >= 160 and lo.gal_header.bottom() +| 72 < 220) {
            const bw: u16 = @min(@as(u16, 340), surf.width() -| 48);
            notice_rect = Rect.init((surf.width() -| bw) / 2, lo.gal_header.bottom() +| 24, bw, 44);
        }
        ui_gfx.drawTextAligned(
            surf,
            ctx.font(.body),
            Rect.init(32, 220, surf.width() -| 64, 44),
            "No captures stored on microSD",
            .center,
            th.muted,
            th.bg,
        );
    }

    // 3. Review tools bar (Zoom, Rotate, WB, OCR, Rename, Note)
    if (!lo.gal_toolbar.isEmpty() and app.gal.count > 0) {
        var zbuf: [12]u8 = undefined;
        const zlbl = cam_tools.formatZoom(app.gal_zoom_permille, &zbuf);
        const labels = [cam_layout.gal_tool_count][]const u8{
            zlbl,
            if (app.gal_rotation_deg == 0) "Rot" else "Rot+",
            "WB",
            "OCR",
            "Ren",
            "Note",
        };
        const actives = [cam_layout.gal_tool_count]bool{
            app.gal_zoom_permille > 1000,
            app.gal_rotation_deg != 0,
            app.gal_whiteboard_mode,
            app.ocrSummary().len > 0,
            app.gal_rename_open,
            app.notice == .note_attached,
        };
        for (lo.gal_tool_pills, 0..) |pr, idx| {
            if (pr.isEmpty()) continue;
            const r = @min(th.radius_pill, pr.h / 2);
            if (actives[idx]) {
                ui_gfx.fillRoundedRect(surf, pr, r, th.accent);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), pr.insetXY(4, 0), labels[idx], .center, th.accent_fg, th.accent);
            } else {
                ui_gfx.fillRoundedRect(surf, pr, r, th.bg);
                ui_gfx.strokeRoundedRect(surf, pr, r, 2, th.border_strong);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), pr.insetXY(4, 0), labels[idx], .center, th.ink, th.bg);
            }
        }
    }

    // 4. Sliding bottom filmstrip rail with `<` / `>` arrows
    if (!lo.gal_strip_rail.isEmpty() and app.gal.count > 0) {
        surf.fillRect(lo.gal_strip_rail, th.surface);
        ui_gfx.drawRule(surf, lo.gal_strip_rail.x, lo.gal_strip_rail.y, lo.gal_strip_rail.w, th.border_strong, false);

        const can_prev = app.gal.filmstrip_offset > 0 or app.gal.page_offset > 0;
        const can_next = (app.gal.filmstrip_offset + lo.gal_thumb_count < app.gal.count) or
            (app.gal.page_offset + app.gal.count < total_cnt);

        if (!lo.gal_strip_prev.isEmpty()) {
            const sp = lo.gal_strip_prev;
            ui_gfx.fillRoundedRect(surf, sp, 8, th.bg);
            ui_gfx.strokeRoundedRect(surf, sp, 8, 2, if (can_prev) th.border_strong else th.border);
            ui_gfx.drawTextAligned(surf, ctx.font(.body), sp, "<", .center, if (can_prev) th.ink else th.muted, th.bg);
        }
        if (!lo.gal_strip_next.isEmpty()) {
            const sn = lo.gal_strip_next;
            ui_gfx.fillRoundedRect(surf, sn, 8, th.bg);
            ui_gfx.strokeRoundedRect(surf, sn, 8, 2, if (can_next) th.border_strong else th.border);
            ui_gfx.drawTextAligned(surf, ctx.font(.body), sn, ">", .center, if (can_next) th.ink else th.muted, th.bg);
        }
    }
    if (!lo.gal_strip.isEmpty() and app.gal.count > 0) {
        const start = @min(app.gal.filmstrip_offset, app.gal.count);
        const vis = @min(app.gal.count - start, lo.gal_thumb_count);
        for (0..vis) |slot_idx| {
            const tr = lo.gal_thumbs[slot_idx];
            if (tr.isEmpty()) continue;
            const entry_idx = start + slot_idx;
            const selected = entry_idx == app.gal.selected_index;
            const bg = if (selected) th.accent else th.bg;
            const fg = if (selected) th.accent_fg else th.ink;
            ui_gfx.drawCardElevated(surf, tr, @min(th.radius_card, 10), bg, th.border_strong, if (selected) th.card_elevation else 1);
            const mini = Rect.init(tr.x +| 10, tr.y +| 10, tr.w -| 20, tr.h -| 40);
            const entry = &app.gal.entries[entry_idx];
            if (app.gal.thumbnailForId(entry.id)) |thp| {
                drawGray8AspectFit(surf, mini, th.surface_alt, thp.pixels, thp.width, thp.height);
            } else {
                surf.fillRect(mini, th.surface_alt);
                ui_gfx.drawTextAligned(surf, ctx.font(.caption), mini, "--", .center, th.muted, th.surface_alt);
            }
            surf.strokeRect(mini, 1, if (selected) th.accent_fg else th.border_strong);
            var idbuf: [16]u8 = undefined;
            var idw = ui_gfx.fmt.SliceWriter.init(&idbuf);
            idw.writeByte('#');
            writeUintZeroPad(&idw, entry.id, 3);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), Rect.init(tr.x +| 8, tr.bottom() -| 26, tr.w -| 16, 22), idw.written(), .center, fg, bg);
        }
        if (lo.gal_strip_rail.bottom() > lo.gal_strip.bottom() +| 30) {
            const hint_r = Rect.init(32, lo.gal_strip.bottom() +| 12, surf.width() -| 64, 24);
            ui_gfx.drawTextAligned(surf, ctx.font(.caption), hint_r, "Swipe, tap arrows or double-tap to zoom - Stored on microSD", .center, th.muted, th.surface);
        }
    }

    // 5. Gallery status/error banner (suppressed while modals are open)
    if (app.notice != .none and !app.gal.delete_confirm_pending and !app.gal_rename_open and !notice_rect.isEmpty()) {
        drawNoticeBanner(app, ctx, notice_rect);
    }

    // 6. Interactive Rename keyboard modal
    if (app.gal_rename_open) {
        ui_gfx.fillRectScrim(surf, Rect.init(0, 0, surf.width(), surf.height()));
        const kbd_bounds = ui_gfx.keyboard.KeyboardState.defaultBoundsFor(surf.width(), surf.height());
        app.gal_rename_kbd.draw(ctx, kbd_bounds);
        return .{ .modal_drawn = true };
    }

    // 7. Two-step delete confirmation modal with sparse 31.25% Bayer scrim
    if (app.gal.delete_confirm_pending) {
        if (!lo.gal_modal.isEmpty()) {
            const m = lo.gal_modal;
            ui_gfx.fillRectScrim(surf, Rect.init(0, 0, surf.width(), surf.height()));
            ui_gfx.drawCardElevated(surf, m, th.radius_card, th.bg, th.border_strong, 3);
            ui_gfx.strokeRoundedRect(surf, m, th.radius_card, 3, th.border_strong);
            ui_gfx.drawTextAligned(surf, ctx.font(.heading), Rect.init(m.x +| 20, m.y +| 28, m.w -| 40, 40), "DELETE THIS PHOTO?", .center, th.ink, th.bg);
            if (m.h >= 200) {
                if (app.gal.current()) |cur| {
                    ui_gfx.drawTextAligned(surf, ctx.font(.caption), Rect.init(m.x +| 20, m.y +| 74, m.w -| 40, 26), cur.displayName(), .center, th.muted, th.bg);
                }
            }
            if (!lo.gal_modal_cancel.isEmpty() and !lo.gal_modal_confirm.isEmpty()) {
                const cr = @min(th.radius_pill, lo.gal_modal_cancel.h / 2);
                ui_gfx.fillRoundedRect(surf, lo.gal_modal_cancel, cr, th.bg);
                ui_gfx.strokeRoundedRect(surf, lo.gal_modal_cancel, cr, 2, th.border_strong);
                ui_gfx.drawTextAligned(surf, ctx.font(.body), lo.gal_modal_cancel, "CANCEL", .center, th.ink, th.bg);

                const del_bg = th.accent;
                ui_gfx.fillRoundedRect(surf, lo.gal_modal_confirm, cr, del_bg);
                ui_gfx.drawTextAligned(surf, ctx.font(.body), lo.gal_modal_confirm, "DELETE", .center, th.accent_fg, del_bg);
            }
        }
        return .{ .modal_drawn = true };
    }

    return .{ .modal_drawn = false };
}
