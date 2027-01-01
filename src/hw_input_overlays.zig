//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Global App Switcher modal overlay & E-Ink sleep screen rendering helpers
//! split out of `src/hw_input_wiring.zig` (`RA8FW-2529`, `RA8FW-2559`, `RA8FW-2572`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const launcher_status_bar = @import("apps/launcher/status_bar.zig");

/// Route a touch tap while the interactive App Switcher modal is open (`RA8FW-2529`).
pub fn handleAppSwitcherTap(sys: anytype, x: u16, y: u16) bool {
    const ids = [_][]const u8{ "launcher", "reader", "dap", "camera", "settings", "files" };
    const lo = launcher_status_bar.computeSwitcherLayout(
        board.epd_port9_driver.panel_width,
        board.epd_port9_driver.panel_height,
        ids.len,
    );
    if (lo.close_btn.contains(x, y) or !lo.modal.contains(x, y)) {
        if (@hasDecl(@TypeOf(sys.runtime.apps), "closeSwitcher")) {
            sys.runtime.apps.closeSwitcher();
        } else {
            sys.runtime.apps.switcher_open = false;
        }
        sys.runtime.compositor.dirty.markAll(.gc16);
        return true;
    }
    if (lo.home_btn.contains(x, y)) {
        sys.runtime.apps.switcher_open = false;
        if (@hasDecl(@TypeOf(sys.runtime), "goHome")) sys.runtime.goHome() catch {};
        sys.runtime.compositor.dirty.markAll(.gc16);
        return true;
    }
    for (0..lo.item_count) |i| {
        if (lo.item_rects[i].contains(x, y)) {
            sys.runtime.apps.switcher_open = false;
            sys.runtime.launchApp(ids[i]) catch {};
            sys.runtime.compositor.dirty.markAll(.gc16);
            return true;
        }
    }
    return true;
}

/// Draw the interactive App Switcher modal overlay when `switcher_open` is active (`RA8FW-2529`).
pub noinline fn drawSwitcherOverlayIfOpen(sys: anytype, fb: []u8) void {
    if (comptime !@hasField(@TypeOf(sys.runtime.apps), "switcher_open")) return;
    if (!sys.runtime.apps.switcher_open) return;
    const w = board.epd_port9_driver.panel_width;
    const h = board.epd_port9_driver.panel_height;
    if (fb.len < ui_gfx.Surface.bytesPerRow(w, .gray4) * h) return;
    const active_id = if (sys.runtime.apps.activeApp()) |a| a.id else "launcher";
    const items = [_]launcher_status_bar.SwitcherItem{
        .{ .id = "launcher", .title = "Home", .active = std.mem.eql(u8, active_id, "launcher") },
        .{ .id = "reader", .title = "Reader", .active = std.mem.eql(u8, active_id, "reader") },
        .{ .id = "dap", .title = "Music", .active = std.mem.eql(u8, active_id, "dap") },
        .{ .id = "camera", .title = "Camera", .active = std.mem.eql(u8, active_id, "camera") },
        .{ .id = "settings", .title = "Settings", .active = std.mem.eql(u8, active_id, "settings") },
        .{ .id = "files", .title = "Files", .active = std.mem.eql(u8, active_id, "files") },
    };
    var sel: usize = 0;
    for (items, 0..) |it, i| {
        if (it.active) sel = i;
    }
    var surf = ui_gfx.Surface.init(w, h, fb, .gray4);
    const ctx = ui_gfx.RenderCtx{ .surf = &surf, .theme = ui_gfx.theme.activeTheme() };
    _ = launcher_status_bar.drawAppSwitcherOverlay(&items, sel, ctx);
}

/// Render the editorial E-Ink sleep screen directly into the active framebuffer via `ui_gfx.sleep_screen`.
pub fn renderSleepScreen(sys: anytype) bool {
    if (!@hasField(@TypeOf(sys.runtime.compositor), "framebuffer")) return false;
    const fb = sys.runtime.compositor.framebuffer orelse return false;
    const w = board.epd_port9_driver.panel_width;
    const h = board.epd_port9_driver.panel_height;
    if (fb.len < ui_gfx.Surface.bytesPerRow(w, .gray4) * h) return false;
    const CanvasWrap = struct {
        const Format = enum(u8) { gray4_packed = 0, gray8 = 1 };
        const CRect = struct { x: u16, y: u16, w: u16, h: u16 };
        pixels: ?[]u8,
        fb_width: u16,
        fb_height: u16,
        format: Format = .gray4_packed,
        viewport: CRect,
        pub fn markDirty(_: *@This(), _: CRect) void {}
    };
    var model = ui_gfx.sleep_screen.SleepScreenModel{ .mode = .book_cover };
    var time_buf: [12]u8 = undefined;
    var date_buf: [16]u8 = undefined;
    if (@hasField(@TypeOf(sys.*), "settings_app")) {
        model.mode = sys.settings_app.inner.display.sleep_mode;
        const note = sys.settings_app.inner.display.ownerNote();
        if (note.len > 0) model.status_line = note;
        model.pin_locked = sys.settings_app.inner.clock.pin_enabled;
    }
    if (@hasField(@TypeOf(sys.*), "rtc_clock")) {
        const up_ms: u64 = if (@hasField(@TypeOf(sys.*), "hw_services")) sys.hw_services.last_uptime_ms else 0;
        if (sys.rtc_clock.nowDateTime(up_ms)) |dt| {
            model.clock_time = dt.formatTime(sys.rtc_clock.use_24h, &time_buf);
            model.clock_date = dt.formatDate(&date_buf);
        }
    }
    if (@hasField(@TypeOf(sys.*), "reader_app")) {
        if (sys.reader_app.ctrl.engine.book_open) {
            if (sys.reader_app.ctrl.shelf.findBook(sys.reader_app.ctrl.engine.book_id)) |b| {
                model.book_title = b.title();
                model.book_author = b.author();
            }
            model.current_page = sys.reader_app.ctrl.engine.current_page + 1;
            model.total_pages = sys.reader_app.ctrl.engine.total_pages;
        }
    }
    var np_status_buf: [64]u8 = undefined;
    if (@hasField(@TypeOf(sys.*), "dap_app")) {
        const dap_playing = sys.dap_app.inner.playback == .playing;
        model.audio_playing = dap_playing;
        if (sys.dap_app.inner.currentTrack()) |tr| {
            model.audio_title = tr.title();
            model.audio_artist = tr.artist();
            const dap_active = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "dap") else false;
            if (dap_playing or (dap_active and model.book_title.len == 0)) {
                model.book_title = tr.title();
                model.book_author = tr.artist();
                var sw = ui_gfx.fmt.SliceWriter.init(&np_status_buf);
                sw.writeSlice("NOW PLAYING | ");
                sw.writeSlice(tr.codec.label());
                sw.writeSlice(" | ");
                sw.writeSlice(sys.dap_app.inner.out_ctrl.route.label());
                model.status_line = sw.written();
            }
        }
    }
    if (@hasField(@TypeOf(sys.*), "last_telemetry")) {
        if (sys.last_telemetry.soc_pct) |soc| model.battery_pct = soc else model.show_battery = false;
        model.battery_charging = sys.last_telemetry.isCharging();
    }
    var canvas = CanvasWrap{
        .pixels = fb,
        .fb_width = w,
        .fb_height = h,
        .viewport = .{ .x = 0, .y = 0, .w = w, .h = h },
    };
    _ = ui_gfx.sleep_screen.renderToCanvas(&canvas, &model);
    return true;
}
