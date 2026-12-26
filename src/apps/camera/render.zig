//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! 1072x1448 16-gray E-Paper rangefinder renderer for the first-party rear
//! Camera app (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 VCM AF + TPS61052 flash).
//! Draws Bayer-dithered 4-bit live viewfinder preview, rangefinder corner ticks,
//! rule-of-thirds overlay, AF ROI brackets with lock pill, EV scale, Leica-style
//! circular shutter deck, and Gallery view with two-step delete dialog.

const std = @import("std");
const canvas4 = @import("canvas4");
const cam_app = @import("app.zig");
const cam_sensor = @import("sensor.zig");

pub const RenderStats = struct {
    screen: cam_app.Screen,
    af_box_drawn: bool = false,
    modal_drawn: bool = false,
};

const bayer4x4 = [4][4]i16{
    .{ -8, 0, -6, 2 },
    .{ 4, -4, 6, -2 },
    .{ -5, 3, -7, 1 },
    .{ 7, -1, 5, -3 },
};

pub fn Renderer(comptime Os: type) type {
    return struct {
        pub fn draw(app: *const cam_app.CameraApp, canvas: *Os.Canvas) RenderStats {
            const w = canvas.width();
            const h = canvas.height();
            canvas.clear(canvas4.WHITE);

            switch (app.screen) {
                .viewfinder => return drawViewfinder(app, canvas, w, h),
                .gallery => return drawGallery(app, canvas, w, h),
            }
        }

        fn drawViewfinder(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) RenderStats {
            // Top monochrome rangefinder exposure HUD strip (y = 0..72)
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = @min(h, 72) }, canvas4.BLACK);
            if (w >= 140 and h >= 72) {
                canvas4.drawTextBold(canvas, 24, 24, "IMX708", canvas4.WHITE, 2);
            }
            if (w >= 380 and h >= 72) {
                canvas4.drawPill(canvas, 132, 16, 210, 40, app.sensor_ctrl.preview_mode.label(), false, canvas4.WHITE, canvas4.BLACK, 2);
            }
            if (w > 660 and h >= 72) {
                canvas4.drawText(canvas, 368, 26, "ISO 400  1/125s  F/1.8", canvas4.SILVER, 2);
            }
            var ev_buf: [16]u8 = undefined;
            const ev_str = app.sensor_ctrl.formatEv(&ev_buf);
            if (w > 220 and h >= 72) {
                canvas4.drawPill(canvas, w - 208, 16, 184, 40, ev_str, true, canvas4.WHITE, canvas4.BLACK, 2);
            }

            // Viewfinder framing box (exact interaction.zig hitbox: 24, 88, w-48, h-244)
            const vf_x: u16 = 24;
            const vf_y: u16 = 88;
            const vf_w: u16 = w -| 48;
            const vf_h: u16 = h -| 244;
            if (vf_w >= 32 and vf_h >= 32) {
                if (app.has_preview) {
                    drawPreviewFrame(app, canvas, vf_x, vf_y, vf_w, vf_h);
                } else {
                    canvas.fillRect(.{ .x = vf_x, .y = vf_y, .w = vf_w, .h = vf_h }, canvas4.PAPER_TINT);
                }
                canvas.strokeRect(.{ .x = vf_x, .y = vf_y, .w = vf_w, .h = vf_h }, 3, canvas4.BLACK);

                if (vf_w >= 96 and vf_h >= 96) {
                    const third_x = vf_w / 3;
                    const third_y = vf_h / 3;
                    canvas.drawVLine(vf_x + third_x, vf_y + 12, vf_h -| 24, canvas4.MID_GRAY);
                    canvas.drawVLine(vf_x + third_x * 2, vf_y + 12, vf_h -| 24, canvas4.MID_GRAY);
                    canvas.drawHLine(vf_x + 12, vf_y + third_y, vf_w -| 24, canvas4.MID_GRAY);
                    canvas.drawHLine(vf_x + 12, vf_y + third_y * 2, vf_w -| 24, canvas4.MID_GRAY);
                    drawCornerTicks(canvas, vf_x +| 18, vf_y +| 18, vf_w -| 36, vf_h -| 36, 28, 3, canvas4.WHITE);
                }

                // Precision Autofocus ROI corner brackets + white-backed rounded AF status pill
                const box_s: u16 = @min(@as(u16, 132), @min(vf_w, vf_h));
                const af_x_pct: u32 = @min(app.sensor_ctrl.af_roi.x_pct, 100);
                const af_y_pct: u32 = @min(app.sensor_ctrl.af_roi.y_pct, 100);
                const cx: u16 = vf_x +| @as(u16, @intCast((af_x_pct * vf_w) / 100));
                const cy: u16 = vf_y +| @as(u16, @intCast((af_y_pct * vf_h) / 100));
                const rx: u16 = std.math.clamp(cx -| (box_s / 2), vf_x, vf_x +| (vf_w -| box_s));
                const ry: u16 = std.math.clamp(cy -| (box_s / 2), vf_y, vf_y +| (vf_h -| box_s));
                const af_thick: u16 = switch (app.sensor_ctrl.af_state) {
                    .locked => 4,
                    .scanning => 3,
                    else => 2,
                };
                drawCornerTicks(canvas, rx, ry, box_s, box_s, 26, af_thick + 2, canvas4.WHITE);
                drawCornerTicks(canvas, rx +| 1, ry +| 1, box_s -| 2, box_s -| 2, 24, af_thick, canvas4.BLACK);
                if (box_s >= 24) {
                    canvas.fillRect(.{ .x = rx +| box_s / 2 -| 8, .y = ry +| box_s / 2 -| 1, .w = 16, .h = 2 }, canvas4.WHITE);
                    canvas.fillRect(.{ .x = rx +| box_s / 2 -| 1, .y = ry +| box_s / 2 -| 8, .w = 2, .h = 16 }, canvas4.WHITE);
                }

                const af_lbl = switch (app.sensor_ctrl.af_state) {
                    .idle => "AF READY",
                    .scanning => "AF...",
                    .locked => "AF LOCK",
                    .failed => "AF FAIL",
                };
                const af_pill_w: u16 = @intCast(@min(af_lbl.len * 12 + 32, 168));
                if (ry +| box_s +| 44 <= vf_y +| vf_h and rx +| af_pill_w <= vf_x +| vf_w) {
                    canvas4.drawPill(canvas, rx, ry +| box_s +| 10, af_pill_w, 34, af_lbl, false, canvas4.BLACK, canvas4.WHITE, 2);
                }

                // EV bias horizontal gauge overlay inside bottom of viewfinder
                if (vf_w >= 260 and vf_h >= 120) {
                    const gauge_w: u16 = @min(@as(u16, 360), vf_w -| 120);
                    const gauge_x: u16 = vf_x +| (vf_w -| gauge_w) / 2;
                    const gauge_y: u16 = vf_y +| vf_h -| 56;
                    canvas4.fillRoundedRect(canvas, gauge_x -| 44, gauge_y -| 14, gauge_w +| 88, 44, 14, canvas4.WHITE);
                    canvas4.strokeRoundedRect(canvas, gauge_x -| 44, gauge_y -| 14, gauge_w +| 88, 44, 14, 2, canvas4.BLACK);
                    canvas.drawHLine(gauge_x, gauge_y +| 8, gauge_w, canvas4.BLACK);
                    canvas4.drawTextBold(canvas, gauge_x -| 34, gauge_y, "-2", canvas4.BLACK, 2);
                    canvas4.drawTextBold(canvas, gauge_x +| gauge_w +| 10, gauge_y, "+2", canvas4.BLACK, 2);
                    const clamped_ev: i32 = std.math.clamp(
                        @as(i32, app.sensor_ctrl.ev_thirds),
                        cam_sensor.ev_min_thirds,
                        cam_sensor.ev_max_thirds,
                    );
                    const ev_norm: u32 = @intCast(clamped_ev - cam_sensor.ev_min_thirds);
                    const ev_span: u32 = @intCast(@as(i32, cam_sensor.ev_max_thirds) - cam_sensor.ev_min_thirds);
                    const ev_pos: u16 = @intCast((ev_norm * gauge_w) / ev_span);
                    canvas4.drawCircle(canvas, @as(i32, @intCast(gauge_x +| ev_pos)), @as(i32, @intCast(gauge_y +| 8)), 8, canvas4.BLACK, true);
                }

                // Thermal or SD notice banner
                if (app.notice != .none and vf_w >= 120) {
                    const msg = switch (app.notice) {
                        .none => "",
                        .saved_ok => "PHOTO SAVED TO SD",
                        .sd_not_mounted => "SD CARD NOT MOUNTED",
                        .storage_full => "SD STORAGE FULL",
                        .gallery_full => "GALLERY INDEX FULL",
                        .flash_thermal_locked => "FLASH THERMAL LOCKOUT",
                        .camera_thermal_shutdown => "CAMERA THERMAL SHUTDOWN",
                        .photo_deleted => "PHOTO DELETED",
                    };
                    canvas4.drawCard(canvas, vf_x +| 16, vf_y +| 16, vf_w -| 32, 48, 12, canvas4.BLACK, canvas4.WHITE, 2, false);
                    canvas4.drawTextCentered(canvas, .{ .x = vf_x +| 16, .y = vf_y +| 16, .w = vf_w -| 32, .h = 48 }, msg, canvas4.WHITE, 2, true);
                }
            }

            // Bottom rangefinder control deck (exact interaction.zig hitbox: y >= h - 136)
            if (h >= 140) {
                const bar_y: u16 = h -| 136;
                canvas.fillRect(.{ .x = 0, .y = bar_y, .w = w, .h = 136 }, canvas4.PAPER_WARM);
                canvas4.drawRule(canvas, 0, bar_y, w, canvas4.BLACK, false);

                if (w >= 240) {
                    var gbuf: [24]u8 = undefined;
                    const g_lbl = std.fmt.bufPrint(&gbuf, "GALLERY ({d})", .{app.gal.count}) catch "GALLERY";
                    canvas4.drawCard(canvas, 24, bar_y +| 30, 188, 76, 14, canvas4.WHITE, canvas4.BLACK, 2, false);
                    canvas4.drawTextCentered(canvas, .{ .x = 24, .y = bar_y +| 30, .w = 188, .h = 76 }, g_lbl, canvas4.BLACK, 2, true);
                }

                // Iconic Leica circular double-ring shutter button
                const sh_cx: i32 = @intCast(w / 2);
                const sh_cy: i32 = @as(i32, @intCast(bar_y)) + 68;
                if (w >= 110) {
                    canvas4.drawCircle(canvas, sh_cx, sh_cy, 48, canvas4.WHITE, true);
                    canvas4.drawRing(canvas, sh_cx, sh_cy, 48, 4, canvas4.BLACK);
                    canvas4.drawCircle(canvas, sh_cx, sh_cy, 36, canvas4.BLACK, true);
                    canvas4.drawRing(canvas, sh_cx, sh_cy, 22, 2, canvas4.WHITE);
                }

                if (w > 460) {
                    canvas4.drawCard(canvas, w - 212, bar_y +| 30, 188, 76, 14, canvas4.WHITE, canvas4.BLACK, 2, false);
                    canvas4.drawTextCentered(canvas, .{ .x = w - 212, .y = bar_y +| 30, .w = 188, .h = 76 }, app.sensor_ctrl.flash.mode.label(), canvas4.BLACK, 2, true);
                }
            }

            return .{ .screen = .viewfinder, .af_box_drawn = true };
        }

        fn drawCornerTicks(canvas: *Os.Canvas, x: u16, y: u16, w: u16, h: u16, len: u16, thick: u16, color: u4) void {
            if (w < 6 or h < 6) return;
            const l = @min(len, @min(w / 3, h / 3));
            const t = @max(@min(thick, l), 1);
            canvas.fillRect(.{ .x = x, .y = y, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = x, .y = y, .w = t, .h = l }, color);
            canvas.fillRect(.{ .x = (x +| w) -| l, .y = y, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = (x +| w) -| t, .y = y, .w = t, .h = l }, color);
            canvas.fillRect(.{ .x = x, .y = (y +| h) -| t, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = x, .y = (y +| h) -| l, .w = t, .h = l }, color);
            canvas.fillRect(.{ .x = (x +| w) -| l, .y = (y +| h) -| t, .w = l, .h = t }, color);
            canvas.fillRect(.{ .x = (x +| w) -| t, .y = (y +| h) -| l, .w = t, .h = l }, color);
        }

        fn drawPreviewFrame(app: *const cam_app.CameraApp, canvas: *Os.Canvas, vf_x: u16, vf_y: u16, vf_w: u16, vf_h: u16) void {
            const pw: u32 = cam_app.CameraApp.preview_w;
            const ph: u32 = cam_app.CameraApp.preview_h;
            if (@hasDecl(Os.Canvas, "blitGray8")) {
                var row_buf: [1088]u8 = undefined;
                const draw_w: u16 = @min(vf_w, @as(u16, @intCast(row_buf.len)));
                var dy: u16 = 0;
                while (dy < vf_h) : (dy += 1) {
                    const sy: usize = (@as(u32, dy) * ph) / vf_h;
                    const row_off = sy * pw;
                    const by: usize = dy & 3;
                    var dx: u16 = 0;
                    while (dx < draw_w) : (dx += 1) {
                        const sx: usize = (@as(u32, dx) * pw) / draw_w;
                        const raw: i16 = app.preview_luma[row_off + sx];
                        const dithered: i16 = std.math.clamp(raw + bayer4x4[by][dx & 3], 0, 255);
                        row_buf[dx] = @intCast(dithered);
                    }
                    canvas.blitGray8(.{ .x = vf_x, .y = vf_y +| dy, .w = draw_w, .h = 1 }, row_buf[0..draw_w], draw_w);
                }
            } else {
                const tile: u16 = 16;
                var dy: u16 = 0;
                while (dy < vf_h) : (dy += tile) {
                    const sy: usize = (@as(u32, dy) * ph) / vf_h;
                    const row_off = sy * pw;
                    var dx: u16 = 0;
                    while (dx < vf_w) : (dx += tile) {
                        const sx: usize = (@as(u32, dx) * pw) / vf_w;
                        const g4: u4 = @truncate(app.preview_luma[row_off + sx] >> 4);
                        canvas.fillRect(.{ .x = vf_x +| dx, .y = vf_y +| dy, .w = @min(tile, vf_w -| dx), .h = @min(tile, vf_h -| dy) }, g4);
                    }
                }
            }
        }

        fn drawGallery(app: *const cam_app.CameraApp, canvas: *Os.Canvas, w: u16, h: u16) RenderStats {
            canvas.fillRect(.{ .x = 0, .y = 0, .w = w, .h = @min(h, 68) }, canvas4.PAPER_WARM);
            if (h > 68) canvas4.drawRule(canvas, 0, 68, w, canvas4.BLACK, false);
            if (w >= 200 and h >= 68) canvas4.drawTextBold(canvas, 24, 24, "PHOTO GALLERY", canvas4.BLACK, 2);

            var cbuf: [24]u8 = undefined;
            const cnt = std.fmt.bufPrint(&cbuf, "{d} PHOTOS", .{app.gal.count}) catch "0";
            if (w > 220 and h >= 68) {
                canvas4.drawPill(canvas, w - 196, 14, 172, 40, cnt, false, canvas4.BLACK, canvas4.WHITE, 2);
            }

            if (app.gal.current()) |p| {
                const frame_w: u16 = w -| 64;
                const frame_h: u16 = @min(@as(u16, 820), h -| 280);
                if (frame_w >= 48 and frame_h >= 80) {
                    canvas4.drawCard(canvas, 32, 92, frame_w, frame_h, 16, canvas4.PAPER_TINT, canvas4.BLACK, 3, true);
                    canvas4.drawTextCentered(canvas, .{ .x = 48, .y = 120, .w = frame_w -| 32, .h = 44 }, p.path(), canvas4.BLACK, 2, true);
                    var mbuf: [64]u8 = undefined;
                    const meta = std.fmt.bufPrint(&mbuf, "{d}x{d}  -  {d} KB", .{
                        p.width,
                        p.height,
                        p.size_kb,
                    }) catch "";
                    canvas4.drawTextCentered(canvas, .{ .x = 48, .y = 176, .w = frame_w -| 32, .h = 36 }, meta, canvas4.SLATE, 2, false);
                }
            } else if (w >= 120 and h >= 200) {
                canvas4.drawTextCentered(canvas, .{ .x = 32, .y = 220, .w = w -| 64, .h = 44 }, "No captures stored on microSD", canvas4.MID_GRAY, 2, false);
            }

            if (app.gal.delete_confirm_pending) {
                if (w >= 160 and h >= 160) {
                    const mw: u16 = @min(@as(u16, 620), w -| 80);
                    const mh: u16 = @min(@as(u16, 220), h -| 40);
                    const mx: u16 = (w -| mw) / 2;
                    const my: u16 = (h -| mh) / 2;
                    canvas4.drawCard(canvas, mx, my, mw, mh, 18, canvas4.WHITE, canvas4.BLACK, 4, true);
                    canvas4.drawTextCentered(canvas, .{ .x = mx +| 24, .y = my +| 36, .w = mw -| 48, .h = 40 }, "DELETE THIS PHOTO?", canvas4.BLACK, 2, true);
                    if (mw >= 480 and mh >= 190) {
                        canvas4.drawPill(canvas, mx +| 40, my +| 128, 200, 56, "CANCEL", false, canvas4.BLACK, canvas4.WHITE, 2);
                        canvas4.drawPill(canvas, mx +| mw -| 240, my +| 128, 200, 56, "DELETE", true, canvas4.BLACK, canvas4.WHITE, 2);
                    }
                }
                return .{ .screen = .gallery, .modal_drawn = true };
            }

            return .{ .screen = .gallery };
        }
    };
}

test "camera renderer produces distinct framebuffers for viewfinder, af-lock, gallery, and delete modal" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    const s1 = R.draw(&cam, &canvas);
    try std.testing.expect(s1.af_box_drawn);
    const crc_vf = canvas.crc32();

    cam.handleAction(.{ .tap_focus = .{ .x_pct = 30, .y_pct = 40 } });
    cam.handleAction(.{ .af_complete = .{ .locked = true, .score = 880, .dac_code = 610 } });
    _ = R.draw(&cam, &canvas);
    const crc_af = canvas.crc32();

    cam.handleAction(.{ .shutter_press = 100 });
    cam.handleAction(.open_gallery);
    const s3 = R.draw(&cam, &canvas);
    try std.testing.expect(!s3.modal_drawn);
    const crc_gal = canvas.crc32();

    cam.handleAction(.gallery_request_delete);
    const s4 = R.draw(&cam, &canvas);
    try std.testing.expect(s4.modal_drawn);
    const crc_del = canvas.crc32();

    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    try std.testing.expect(crc_vf != crc_af);
    try std.testing.expect(crc_af != crc_gal);
    try std.testing.expect(crc_gal != crc_del);
}

test "camera renderer handles narrow canvases and out-of-range EV/AF ROI without panicking" {
    const R = Renderer(canvas4);
    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    cam.notice = .flash_thermal_locked;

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

        cam.screen = .viewfinder;
        cam.sensor_ctrl.ev_thirds = std.math.minInt(i8);
        cam.sensor_ctrl.af_roi = .{ .x_pct = 255, .y_pct = 255 };
        _ = R.draw(&cam, &canvas);

        cam.sensor_ctrl.ev_thirds = std.math.maxInt(i8);
        _ = R.draw(&cam, &canvas);

        cam.sensor_ctrl.ev_thirds = 0;
        cam.handleAction(.{ .shutter_press = 100 });
        cam.handleAction(.open_gallery);
        _ = R.draw(&cam, &canvas);
        cam.handleAction(.gallery_request_delete);
        _ = R.draw(&cam, &canvas);
        cam.handleAction(.gallery_cancel_delete);
        cam.handleAction(.open_viewfinder);
        try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);
    }
}

test "camera viewfinder blits non-flat synthesized IMX708 preview with multiple gray shades" {
    const buf = try std.testing.allocator.alloc(u8, (1072 * 1408) / 2);
    defer std.testing.allocator.free(buf);
    var canvas = canvas4.Canvas{ .w = 1072, .h = 1408, .pixels = buf };
    const R = Renderer(canvas4);

    var cam = cam_app.CameraApp.init();
    cam.onEnter();
    try std.testing.expect(cam.has_preview);
    _ = R.draw(&cam, &canvas);
    try std.testing.expectEqual(@as(u32, 0), canvas.oob_writes);

    // Sample interior viewfinder rows and confirm > 4 distinct 4-bit gray levels (not flat LIGHT_GRAY).
    var seen: [16]bool = @splat(false);
    var y: usize = 120;
    while (y < 1100) : (y += 32) {
        var x: usize = 60;
        while (x < 1000) : (x += 32) {
            const byte = buf[(y * 1072 + x) / 2];
            const g: u4 = if ((x & 1) == 0) @truncate(byte >> 4) else @truncate(byte & 0x0F);
            seen[g] = true;
        }
    }
    var distinct: usize = 0;
    for (seen) |v| {
        if (v) distinct += 1;
    }
    try std.testing.expect(distinct >= 5);
}
