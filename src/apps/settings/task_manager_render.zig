//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Concrete `ui_gfx.RenderCtx` renderer for the 3-tab Task Manager & System
//! Monitor extracted from `task_manager.zig`.

const ui_gfx = @import("ui_gfx");
const tm = @import("task_manager.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;
const TaskManagerApp = tm.TaskManagerApp;
const Layout = tm.Layout;
const Tab = tm.Tab;
const PowerProfile = tm.PowerProfile;
const RailMask = tm.RailMask;
const memory_bar_count = tm.memory_bar_count;
const canSuspendTask = tm.canSuspendTask;
const canStopTask = tm.canStopTask;
const fmtBuf = tm.fmtBuf;

/// Render the 3-tab Task Manager & System Monitor into `ctx` (`Theme.epaper_light`).
pub fn draw(app: *const TaskManagerApp, ctx: RenderCtx) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ctx.surf.clear(ctx.theme.bg);
    if (w == 0 or h == 0) return;
    const lo = Layout.compute(w, h);

    drawHeader(app, ctx, &lo);
    drawTabs(app, ctx, &lo);
    switch (app.active_tab) {
        .tasks => drawTasksTab(app, ctx, &lo),
        .power_rails => drawPowerRailsTab(app, ctx, &lo),
        .memory => drawMemoryTab(app, ctx, &lo),
    }
}

fn drawHeader(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    ctx.surf.fillRect(lo.header, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.header.bottom() -| 1, lo.header.w, th.border_strong, false);
    if (!lo.header_back.isEmpty()) {
        ui_gfx.chrome.drawBackPill(ctx, lo.header_back, "Back");
    }
    const role: ui_gfx.FontRole = if (lo.compact) .body else .heading;
    const has_status = app.statusMessage().len > 0;
    const status_w: u16 = if (lo.compact) 160 else 320;
    const title_r = if (has_status and lo.header_title.w > status_w +| 80)
        Rect.init(lo.header_title.x, lo.header_title.y, lo.header_title.w -| (status_w +| 8), lo.header_title.h)
    else
        lo.header_title;
    txt(ctx, title_r, role, TaskManagerApp.app_title, .left, th.ink, th.surface);
    if (has_status and lo.header.w >= 360) {
        const sr = Rect.init(lo.header.right() -| (lo.pad +| status_w), 16, status_w, 36);
        const rad = @min(th.radius_pill, sr.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, sr, rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, sr, rad, 1, th.border_strong);
        txt(ctx, sr.insetXY(10, 0), .caption, app.statusMessage(), .center, th.ink, th.bg);
    }
}

fn drawTabs(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tabs = [_]Tab{ .tasks, .power_rails, .memory };
    for (tabs, 0..) |tab, idx| {
        const r = lo.tab_rects[idx];
        const active = (app.active_tab == tab);
        drawPillBtn(ctx, r, if (lo.compact) .caption else .body, tab.label(), active, th.bg);
    }
}

const BtnStyle = enum(u8) { primary, secondary, disabled };

fn drawRowActionBtn(ctx: RenderCtx, r: Rect, label: []const u8, style: BtnStyle, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill_c = switch (style) {
        .primary => th.accent,
        .secondary => bg_surface,
        .disabled => th.surface,
    };
    const fg_c = switch (style) {
        .primary => th.accent_fg,
        .secondary => th.ink,
        .disabled => th.muted,
    };
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (style == .secondary) {
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    } else if (style == .disabled) {
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border);
    }
    txt(ctx, r.insetXY(6, 0), .caption, label, .center, fg_c, fill_c);
}

fn drawVerticalScrollbar(ctx: RenderCtx, track: Rect, offset: usize, visible: usize, total: usize) void {
    if (track.isEmpty() or track.w < 4 or track.h < 24 or total <= visible or visible == 0) return;
    const th = ctx.theme;
    const rad = track.w / 2;
    ui_gfx.fillRoundedRect(ctx.surf, track, rad, th.track);
    const thumb_h: u16 = @max(@as(u16, @intCast((@as(u32, track.h) * @as(u32, @intCast(visible))) / @as(u32, @intCast(total)))), 24);
    const travel: u16 = track.h -| thumb_h;
    const max_off = total - visible;
    const clamped_off = @min(offset, max_off);
    const thumb_y: u16 = track.y +| @as(u16, @intCast((@as(u32, travel) * @as(u32, @intCast(clamped_off))) / @as(u32, @intCast(max_off))));
    ui_gfx.fillRoundedRect(ctx.surf, Rect.init(track.x, thumb_y, track.w, thumb_h), rad, th.accent);
}

fn drawTasksTab(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const sc = lo.cpu_summary_card;
    ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.surface, th.border_strong, th.card_elevation);

    const inner = sc.insetXY(18, 12);
    var cnt_b: [24]u8 = undefined;
    const cnt_s = fmtBuf(&cnt_b, "{d}/{d} Active", .{ app.runningTaskCount(), app.task_count });
    txt(ctx, Rect.init(inner.right() -| 176, inner.y, 176, 30), .caption, cnt_s, .right, th.muted, th.surface);

    var c1_b: [80]u8 = undefined;
    var pw_b: [24]u8 = undefined;
    const pw_s = app.power.formatPackPowerDirectional(&pw_b);
    const c1_s = if (app.memory.sdram_used_kib) |sd_kib|
        fmtBuf(&c1_b, "CPU1 Audio: {s} \xC2\xB7 SDRAM {d} MiB \xC2\xB7 {s}", .{ app.audio_daemon_state.label(), (sd_kib + 512) / 1024, pw_s })
    else
        fmtBuf(&c1_b, "CPU1 Audio: {s} \xC2\xB7 {s}", .{ app.audio_daemon_state.label(), pw_s });

    if (app.cpu0_active_pct) |act| {
        var cpu_b: [48]u8 = undefined;
        const wfi = app.cpu0_wfi_pct orelse (100 -| act);
        const cpu_s = fmtBuf(&cpu_b, "CPU0 Active: {d}% \xC2\xB7 WFI: {d}%", .{ act, wfi });
        txt(ctx, Rect.init(inner.x, inner.y, inner.w -| 180, 30), if (lo.compact) .caption else .body, cpu_s, .left, th.ink, th.surface);
        const bar_y: u16 = inner.y +| (if (lo.compact) @as(u16, 32) else 42);
        ui_gfx.drawProgressBar(ctx.surf, Rect.init(inner.x, bar_y, inner.w, if (lo.compact) 14 else 18), @as(u16, @min(act, 100)) * 10, th.accent, th.track, th.border_strong, false);
        txt(ctx, Rect.init(inner.x, bar_y +| (if (lo.compact) @as(u16, 20) else 30), inner.w, 26), .caption, c1_s, .left, th.muted, th.surface);
    } else {
        txt(ctx, Rect.init(inner.x, inner.y, inner.w -| 180, 30), if (lo.compact) .caption else .body, "CPU0: Sampling...", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x, inner.y +| (if (lo.compact) @as(u16, 36) else 48), inner.w, 26), .caption, c1_s, .left, th.muted, th.surface);
    }

    if (app.task_count == 0) {
        if (lo.visible_rows > 0) {
            const er = lo.task_rows[0];
            ui_gfx.drawCardElevated(ctx.surf, er, th.radius_card, th.bg, th.border, 0);
            txt(ctx, er.insetXY(16, 0), .body, "No registered tasks", .center, th.muted, th.bg);
        }
        return;
    }

    const max_off: usize = if (lo.visible_rows > 0 and app.task_count > lo.visible_rows) app.task_count - lo.visible_rows else 0;
    const start: usize = @min(app.scroll_offset, max_off);

    var vis: usize = 0;
    while (vis < lo.visible_rows and start + vis < app.task_count) : (vis += 1) {
        const idx = start + vis;
        const task = &app.tasks[idx];
        const rr = lo.task_rows[vis];
        const is_active = (task.state == .active);
        const sel = (idx == app.selected_task);
        const row_bg = if (is_active) th.surface else th.bg;
        const row_border = if (is_active or sel) th.border_strong else th.border;
        ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, row_border, if (is_active) th.card_elevation else 1);
        if (is_active and rr.h > 28) {
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(rr.x +| 6, rr.y +| 16, 4, rr.h -| 32), 2, th.accent);
        }

        const info_x: u16 = rr.x +| (if (is_active) @as(u16, 20) else 16);
        const info_w: u16 = if (lo.compact) rr.w -| 32 else rr.w -| 456;
        const title_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        const disp_title = task.displayTitle();
        const st_lbl = task.state.label();
        const pill_w: u16 = @min(@max(ui_gfx.measureText(ctx.font(.caption), st_lbl) +| 28, 104), info_w / 2);
        const title_w: u16 = @min(ui_gfx.measureText(ctx.font(title_role), disp_title) +| 6, info_w -| (pill_w +| 12));
        const stack_y: u16 = if (lo.compact) rr.y +| 8 else rr.y +| (rr.h -| 64) / 2;
        const title_r = Rect.init(info_x, stack_y, title_w, 30);
        txt(ctx, title_r, title_role, disp_title, .left, th.ink, row_bg);

        const st_r = Rect.init(title_r.right() +| 10, stack_y +| 1, pill_w, 28);
        const st_rad = @min(th.radius_pill, st_r.h / 2);
        if (is_active) {
            ui_gfx.fillRoundedRect(ctx.surf, st_r, st_rad, th.accent);
            txt(ctx, st_r.insetXY(8, 0), .caption, st_lbl, .center, th.accent_fg, th.accent);
        } else {
            ui_gfx.fillRoundedRect(ctx.surf, st_r, st_rad, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, st_r, st_rad, 1, th.border);
            txt(ctx, st_r.insetXY(8, 0), .caption, st_lbl, .center, th.muted, th.surface);
        }

        var up_b: [16]u8 = undefined;
        var meta_b: [64]u8 = undefined;
        const up_val = task.last_active_uptime_s orelse 0;
        const role_lbl: []const u8 = if (task.kind == .fwapp) ".fwapp Sandbox" else "Built-in Subsystem";
        const meta_s = if (up_val > 0)
            fmtBuf(&meta_b, "{s} \xC2\xB7 {d} KiB \xC2\xB7 Up {s}", .{ role_lbl, task.static_ram_kib, formatOptUptime(up_val, &up_b) })
        else
            fmtBuf(&meta_b, "{s} \xC2\xB7 {d} KiB", .{ role_lbl, task.static_ram_kib });
        txt(ctx, Rect.init(info_x, title_r.bottom() +| (if (lo.compact) @as(u16, 4) else 10), info_w, 24), .caption, meta_s, .left, th.muted, row_bg);

        const btns = lo.taskRowButtons(vis);
        const sw_lbl: []const u8 = if (is_active) "Current" else if (task.state == .stopped) "Launch" else "Resume";
        const sw_st: BtnStyle = if (is_active) .disabled else .primary;
        drawRowActionBtn(ctx, btns.switch_btn, sw_lbl, sw_st, row_bg);
        if (canSuspendTask(task)) drawRowActionBtn(ctx, btns.suspend_btn, "Suspend", .secondary, row_bg);
        if (canStopTask(task)) drawRowActionBtn(ctx, btns.stop_btn, "Stop", .secondary, row_bg);
    }

    if (lo.visible_rows > 0 and app.task_count > lo.visible_rows) {
        drawVerticalScrollbar(ctx, lo.task_scrollbar, start, lo.visible_rows, app.task_count);
        if (!lo.task_prev_btn.isEmpty() and !lo.task_next_btn.isEmpty()) {
            const can_prev = start > 0;
            const can_next = start + lo.visible_rows < app.task_count;
            drawPillBtn(ctx, lo.task_prev_btn, .caption, "< Prev", can_prev, th.bg);
            drawPillBtn(ctx, lo.task_next_btn, .caption, "Next >", can_next, th.bg);
            if (!lo.task_page_label.isEmpty()) {
                const total_pages = (app.task_count + lo.visible_rows - 1) / lo.visible_rows;
                const cur_page = @min((start / lo.visible_rows) + 1, total_pages);
                var pb: [24]u8 = undefined;
                const ps = fmtBuf(&pb, "Page {d} / {d}", .{ cur_page, total_pages });
                txt(ctx, lo.task_page_label, .caption, ps, .center, th.muted, th.bg);
            }
        }
    }
}

fn drawPowerRailsTab(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const hc = lo.power_hero_card;
    ui_gfx.drawCardElevated(ctx.surf, hc, th.radius_card, th.surface, th.border_strong, th.card_elevation);

    const inner = hc.insetXY(18, 14);
    ui_gfx.drawBatteryIcon(ctx.surf, inner.x, inner.y +| 4, if (lo.compact) 32 else 44, @min(app.power.soc_pct orelse 0, 100), app.power.charging, th.ink, th.surface);

    var mw_b: [24]u8 = undefined;
    const mw_s = app.power.formatPackPowerDirectional(&mw_b);
    const val_x = inner.x +| (if (lo.compact) @as(u16, 42) else 56);
    txt(ctx, Rect.init(val_x, inner.y, inner.w -| (val_x -| inner.x +| 110), 44), if (lo.compact) .body else .display, mw_s, .left, th.ink, th.surface);

    var soc_b: [12]u8 = undefined;
    const soc_s = if (app.power.soc_pct) |s| fmtBuf(&soc_b, "{d}%", .{@min(s, 100)}) else "--%";
    txt(ctx, Rect.init(inner.right() -| 108, inner.y +| 4, 108, 36), if (lo.compact) .body else .heading, soc_s, .right, th.ink, th.surface);

    var mv_b: [16]u8 = undefined;
    var ma_b: [16]u8 = undefined;
    var tte_b: [16]u8 = undefined;
    var det_b: [64]u8 = undefined;
    const mv_s = if (app.power.pack_mv) |mv| fmtBuf(&mv_b, "{d} mV", .{mv}) else "-- mV";
    const ma_s = if (app.power.current_ma) |ma| fmtBuf(&ma_b, "{d} mA", .{ma}) else "-- mA";
    const time_tag: []const u8 = if (app.power.charging) "TTF" else "TTE";
    const det_s = fmtBuf(&det_b, "{s} \xC2\xB7 {s} \xC2\xB7 {s} {s}", .{ mv_s, ma_s, time_tag, formatOptMinutes(app.power.tte_min, &tte_b) });
    txt(ctx, Rect.init(inner.x, inner.y +| (if (lo.compact) @as(u16, 48) else 66), inner.w, 28), if (lo.compact) .caption else .body, det_s, .left, th.muted, th.surface);

    const soc_pm: u16 = if (app.power.soc_pct) |s| @as(u16, @min(s, 100)) * 10 else 0;
    const bar_y: u16 = inner.bottom() -| (if (lo.compact) @as(u16, 20) else 28);
    ui_gfx.drawProgressBar(ctx.surf, Rect.init(inner.x, bar_y, inner.w, if (lo.compact) 16 else 22), soc_pm, th.accent, th.track, th.border_strong, false);

    if (!lo.profile_card.isEmpty()) {
        const pc = lo.profile_card;
        ui_gfx.drawCardElevated(ctx.surf, pc, th.radius_card, th.bg, th.border, 1);
        txt(ctx, Rect.init(pc.x +| 16, pc.y +| 12, pc.w -| 32, 24), .caption, "POWER PROFILE", .left, th.muted, th.bg);
        for ([_]PowerProfile{ .performance, .balanced, .ultra_battery }, 0..) |prof, idx| {
            drawPillBtn(ctx, lo.profile_pills[idx], if (lo.compact) .caption else .body, prof.shortLabel(), app.power.profile == prof, th.bg);
        }
        if (!lo.compact and pc.h >= 136) {
            txt(ctx, Rect.init(pc.x +| 16, pc.bottom() -| 30, pc.w -| 32, 22), .caption, app.power.profile.fullLabel(), .left, th.muted, th.bg);
        }
    }

    if (!lo.charge_limit_card.isEmpty()) {
        const lc = lo.charge_limit_card;
        ui_gfx.drawCardElevated(ctx.surf, lc, th.radius_card, th.surface, th.border, 1);
        txt(ctx, Rect.init(lc.x +| 16, lc.y +| 12, lc.w -| 144, 28), if (lo.compact) .caption else .body, "80% Charge Limit", .left, th.ink, th.surface);
        var vb: [32]u8 = undefined;
        txt(ctx, Rect.init(lc.x +| 16, lc.y +| 40, lc.w -| 144, 24), .caption, fmtBuf(&vb, "BQ25798 VREG: {d} mV", .{app.power.chargeVoltageMv()}), .left, th.muted, th.surface);
        if (!lo.charge_limit_toggle.isEmpty()) {
            ui_gfx.drawToggle(ctx.surf, lo.charge_limit_toggle.x, lo.charge_limit_toggle.y, app.power.charge_limit_80_pct, th.accent, th.surface);
        }
    }

    if (!lo.rails_card.isEmpty()) {
        const rc = lo.rails_card;
        ui_gfx.drawCardElevated(ctx.surf, rc, th.radius_card, th.bg, th.border, 1);
        var hb: [36]u8 = undefined;
        txt(ctx, Rect.init(rc.x +| 16, rc.y +| 12, rc.w -| 32, 24), .caption, fmtBuf(&hb, "REV 1.1 HARDWARE RAILS ({d}/9 ON)", .{app.power.rails.activeCount()}), .left, th.muted, th.bg);

        for (RailMask.labels, 0..) |lbl, idx| {
            const chip = lo.rail_chips[idx];
            if (chip.isEmpty()) continue;
            const on = app.power.rails.isOn(idx);
            const fill = if (on) th.accent else th.surface;
            const fg = if (on) th.accent_fg else th.muted;
            const rad = @min(th.radius_card, chip.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, chip, rad, fill);
            if (!on) ui_gfx.strokeRoundedRect(ctx.surf, chip, rad, 1, th.border_strong);
            var cb: [24]u8 = undefined;
            txt(ctx, chip.insetXY(6, 0), .caption, fmtBuf(&cb, "{s} {s}", .{ lbl, if (on) "ON" else "OFF" }), .center, fg, fill);
        }
    }

    if (!lo.sleep_rails_btn.isEmpty()) {
        drawPillBtn(ctx, lo.sleep_rails_btn, if (lo.compact) .caption else .body, "Sleep Unused Rails", true, th.bg);
    }
}

fn drawMemoryTab(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const m = &app.memory;
    const Unit = enum { bytes_as_kib, kib_as_mib, mib };
    const specs = [memory_bar_count]struct { name: []const u8, sub: []const u8, used: ?u32, total: ?u32, unit: Unit, sd: bool }{
        .{ .name = "MRAM_APP_A (CPU0)", .sub = "Internal Execute-in-Place Slot A", .used = m.mram_app_a_used_bytes, .total = m.mram_app_a_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "SRAM_CPU0 .bss", .sub = "Cortex-M85 OS Static RAM", .used = m.sram_cpu0_bss_used_bytes, .total = m.sram_cpu0_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "DTCM Stack (MSP)", .sub = "Live Cortex-M85 Stack Depth / 32 KiB", .used = m.dtcm_stack_used_bytes, .total = m.dtcm_stack_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "SRAM_CPU1", .sub = "Cortex-M33 Audio DSP RAM / 64 KiB", .used = m.sram_cpu1_used_bytes, .total = m.sram_cpu1_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "SDRAM (IS42S16320F)", .sub = "External 64 MiB Framebuffer & Cache", .used = m.sdram_used_kib, .total = m.sdram_total_kib, .unit = .kib_as_mib, .sd = false },
        .{ .name = "microSD FAT32", .sub = "Removable Media & /STATE Storage", .used = m.sd_used_mib, .total = m.sd_total_mib, .unit = .mib, .sd = true },
    };

    for (specs, 0..) |sp, idx| {
        const cr = lo.mem_cards[idx];
        if (cr.isEmpty()) continue;
        ui_gfx.drawCardElevated(ctx.surf, cr, th.radius_card, th.surface, th.border, 1);
        const inner = cr.insetXY(18, 12);
        var vb: [36]u8 = undefined;
        var pm: u16 = 0;
        const val_s: []const u8 = if (sp.sd and !m.sd_present)
            "No SD card"
        else if (sp.sd and !m.sd_mounted)
            "SD ejected"
        else if (sp.used != null and sp.total != null and sp.total.? > 0) blk: {
            const u_val = @min(sp.used.?, sp.total.?);
            const t_val = sp.total.?;
            pm = @intCast((@as(u64, u_val) * 1000) / t_val);
            break :blk switch (sp.unit) {
                .bytes_as_kib => fmtBuf(&vb, "{d} / {d} KiB", .{ (u_val + 512) / 1024, (t_val + 512) / 1024 }),
                .kib_as_mib => fmtBuf(&vb, "{d} / {d} MiB", .{ (u_val + 512) / 1024, (t_val + 512) / 1024 }),
                .mib => fmtBuf(&vb, "{d} / {d} MiB", .{ u_val, t_val }),
            };
        } else "--";

        const hw = inner.w / 2;
        txt(ctx, Rect.init(inner.x, inner.y, hw +| 40, 28), if (lo.compact) .caption else .body, sp.name, .left, th.ink, th.surface);
        txt(ctx, Rect.init(inner.x +| hw +| 40, inner.y, inner.w -| (hw +| 40), 28), if (lo.compact) .caption else .body, val_s, .right, if (sp.used != null and (!sp.sd or m.sd_mounted)) th.ink else th.muted, th.surface);
        if (!lo.compact and cr.h >= 110) {
            txt(ctx, Rect.init(inner.x, inner.y +| 32, inner.w, 22), .caption, sp.sub, .left, th.muted, th.surface);
        }
        const bar_h: u16 = if (lo.compact) 14 else 20;
        ui_gfx.drawProgressBar(ctx.surf, Rect.init(inner.x, inner.bottom() -| bar_h, inner.w, bar_h), pm, th.accent, th.track, th.border_strong, false);
    }

    if (!lo.flush_caches_btn.isEmpty()) {
        drawPillBtn(ctx, lo.flush_caches_btn, if (lo.compact) .caption else .body, "Flush Caches", true, th.bg);
    }
}

fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

fn drawPillBtn(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, text: []const u8, filled: bool, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    const fill_c = if (filled) ctx.theme.accent else bg_surface;
    const fg_c = if (filled) ctx.theme.accent_fg else ctx.theme.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, ctx.theme.border_strong);
    txt(ctx, r.insetXY(6, 0), role, text, .center, fg_c, fill_c);
}

fn formatOptUptime(opt_s: ?u32, buf: []u8) []const u8 {
    const s = opt_s orelse return "--";
    if (s >= 3600) return fmtBuf(buf, "{d}h {d}m", .{ s / 3600, (s % 3600) / 60 });
    if (s >= 60) return fmtBuf(buf, "{d}m {d}s", .{ s / 60, s % 60 });
    return fmtBuf(buf, "{d}s", .{s});
}

fn formatOptMinutes(opt_min: ?u16, buf: []u8) []const u8 {
    const m = opt_min orelse return "--";
    if (m >= 60) return fmtBuf(buf, "{d}h {d}m", .{ m / 60, m % 60 });
    return fmtBuf(buf, "{d}m", .{m});
}
