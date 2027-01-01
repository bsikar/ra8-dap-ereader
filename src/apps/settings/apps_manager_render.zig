//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Layout and `ui_gfx` rendering routines for Settings -> Apps Manager
//! (extracted from `apps_manager.zig`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fmt = @import("text.zig");
const apps_manager = @import("apps_manager.zig");

const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;
const AppsManager = apps_manager.AppsManager;
const PackageReview = apps_manager.PackageReview;
const builtin_apps = apps_manager.builtin_apps;
const max_user_apps = apps_manager.max_user_apps;

pub const Layout = struct {
    viewport: Rect = .{},
    pad: u16 = 28,
    compact: bool = false,
    header: Rect = .{},
    header_back: Rect = .{},
    header_title: Rect = .{},
    tab_installed: Rect = .{},
    tab_install_sd: Rect = .{},
    status_bar: Rect = .{},
    list_area: Rect = .{},
    rows_per_page: usize = 6,
    pager_bar: Rect = .{},
    pager_prev: Rect = .{},
    pager_next: Rect = .{},
    dev_card: Rect = .{},
    dev_toggle: Rect = .{},
    rescan_btn: Rect = .{},
    sd_list_area: Rect = .{},
    modal_card: Rect = .{},
    modal_cancel_btn: Rect = .{},
    modal_confirm_btn: Rect = .{},

    pub fn compute(w: u16, h: u16) Layout {
        var lo = Layout{};
        if (w == 0 or h == 0) return lo;
        const compact = (w < 640 or h < 1000);
        const pad: u16 = if (w >= 640) 28 else 16;
        const card_w: u16 = w -| (pad *| 2);
        lo.viewport = Rect.init(0, 0, w, h);
        lo.pad = pad;
        lo.compact = compact;
        lo.header = Rect.init(0, 0, w, 68).clamp(w, h);
        if (w >= 180 and h >= 68) lo.header_back = Rect.init(pad, 14, 136, 40).clamp(w, h);
        const title_x: u16 = lo.header_back.right() +| 16;
        lo.header_title = Rect.init(title_x, 12, (w -| pad) -| title_x, 44).clamp(w, h);
        const tab_band = Rect.init(pad, 80, card_w, 48).clamp(w, h);
        lo.tab_installed = tab_band.gridCell(2, 1, 0, 0, 12, 0);
        lo.tab_install_sd = tab_band.gridCell(2, 1, 1, 0, 12, 0);
        const pager_h: u16 = if (compact) 62 else 72;
        const list_top: u16 = 144;
        const list_bot: u16 = h -| (pager_h +| 12);
        if (list_bot > list_top) {
            lo.list_area = Rect.init(pad, list_top, card_w, list_bot -| list_top);
            lo.rows_per_page = @max(@as(usize, lo.list_area.h / @as(u16, if (compact) 74 else 88)), 1);
        }
        if (h > pager_h +| 144) {
            lo.pager_bar = Rect.init(0, h -| pager_h, w, pager_h).clamp(w, h);
            const bw: u16 = if (compact) 108 else 144;
            const py: u16 = lo.pager_bar.y +| (lo.pager_bar.h -| 44) / 2;
            lo.pager_prev = Rect.init(pad, py, bw, 44);
            lo.pager_next = Rect.init(w -| (pad +| bw), py, bw, 44);
        }
        lo.dev_card = Rect.init(pad, 144, card_w, 72).clamp(w, h);
        if (lo.dev_card.w >= 200) {
            lo.dev_toggle = Rect.init(lo.dev_card.right() -| 112, lo.dev_card.y +| 14, 96, 44).clamp(w, h);
        }
        const rescan_w: u16 = if (compact) 92 else 124;
        if (lo.dev_toggle.x > lo.dev_card.x +| rescan_w +| 180) {
            lo.rescan_btn = Rect.init(lo.dev_toggle.x -| (rescan_w +| 14), lo.dev_card.y +| 16, rescan_w, 40);
        }
        lo.status_bar = Rect.init(pad, 228, card_w, 60).clamp(w, h);
        const sd_bot: u16 = if (!lo.pager_bar.isEmpty()) lo.pager_bar.y -| 10 else h -| 16;
        if (sd_bot > 300) lo.sd_list_area = Rect.init(pad, 300, card_w, sd_bot -| 300);
        const mw: u16 = @min(if (compact) w -| 32 else 760, w -| 32);
        const mh: u16 = @min(@as(u16, if (compact) 560 else 640), h -| 96);
        lo.modal_card = Rect.init((w -| mw) / 2, (h -| mh) / 2, mw, mh).clamp(w, h);
        const btn_band = Rect.init(lo.modal_card.x +| 24, lo.modal_card.bottom() -| 76, lo.modal_card.w -| 48, 52);
        lo.modal_cancel_btn = btn_band.gridCell(2, 1, 0, 0, 16, 0);
        lo.modal_confirm_btn = btn_band.gridCell(2, 1, 1, 0, 16, 0);
        return lo;
    }

    pub fn installedRow(self: *const Layout, slot: usize) Rect {
        if (self.list_area.isEmpty() or slot >= self.rows_per_page) return .{};
        const pitch: u16 = if (self.compact) 74 else 88;
        const rh: u16 = pitch -| 10;
        const y: u16 = self.list_area.y +| @as(u16, @intCast(slot)) *| pitch;
        if (y +| rh > self.list_area.bottom()) return .{};
        return Rect.init(self.list_area.x, y, self.list_area.w, rh);
    }

    pub fn rowLaunchBtn(self: *const Layout, row: Rect, has_uninstall: bool) Rect {
        if (row.isEmpty() or row.w < 260) return .{};
        const bw: u16 = if (self.compact) 84 else 112;
        const by: u16 = row.y +| (row.h -| 38) / 2;
        if (has_uninstall) {
            const un_w: u16 = if (self.compact) 104 else 132;
            return Rect.init(row.right() -| (bw +| un_w +| 24), by, bw, 38);
        }
        return Rect.init(row.right() -| (bw +| 14), by, bw, 38);
    }

    pub fn rowUninstallBtn(self: *const Layout, row: Rect) Rect {
        if (row.isEmpty() or row.w < 320) return .{};
        const bw: u16 = if (self.compact) 104 else 132;
        return Rect.init(row.right() -| (bw +| 14), row.y +| (row.h -| 38) / 2, bw, 38);
    }

    pub fn sdRowsPerPage(self: *const Layout) usize {
        if (self.sd_list_area.isEmpty()) return 1;
        const pitch: u16 = if (self.compact) 74 else 86;
        return @max(@as(usize, self.sd_list_area.h / pitch), 1);
    }

    pub fn modalPermissionChipRect(self: *const Layout, idx: usize) Rect {
        if (self.modal_card.isEmpty() or idx >= 8) return .{};
        const inner = self.modal_card.insetXY(24, 20);
        const grid_top = inner.y +| 252;
        const grid_bot = self.modal_cancel_btn.y -| 62;
        if (grid_bot <= grid_top + 36) return .{};
        const grid = Rect.init(inner.x, grid_top, inner.w, grid_bot -| grid_top);
        const cols: u16 = if (self.compact) 2 else 4;
        const rows: u16 = if (self.compact) 4 else 2;
        return grid.gridCell(cols, rows, @intCast(idx % cols), @intCast(idx / cols), 8, 8);
    }

    pub fn packageRow(self: *const Layout, idx: usize) Rect {
        if (self.sd_list_area.isEmpty()) return .{};
        const pitch: u16 = if (self.compact) 74 else 86;
        const rh: u16 = pitch -| 10;
        const y: u16 = self.sd_list_area.y +| @as(u16, @intCast(@min(idx, 32))) *| pitch;
        if (y +| rh > self.sd_list_area.bottom()) return .{};
        return Rect.init(self.sd_list_area.x, y, self.sd_list_area.w, rh);
    }
};

pub fn draw(mgr: *const AppsManager, ctx: RenderCtx) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const th = ctx.theme;
    ctx.surf.clear(th.bg);
    if (w == 0 or h == 0) return;

    const lo = Layout.compute(w, h);
    ctx.surf.fillRect(lo.header, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.header.bottom() -| 1, lo.header.w, th.border_strong, false);
    if (!lo.header_back.isEmpty()) {
        ui_gfx.chrome.drawBackPill(ctx, lo.header_back, "Back");
    }
    txt(ctx, lo.header_title, if (lo.compact) .body else .heading, "Apps Manager", .left, th.ink, th.surface);

    drawPillBtn(ctx, lo.tab_installed, .body, "Installed", mgr.tab == .installed, th.bg);
    drawPillBtn(ctx, lo.tab_install_sd, .body, "Install from SD", mgr.tab == .install_from_sd, th.bg);

    switch (mgr.tab) {
        .installed => drawInstalledTab(mgr, ctx, &lo),
        .install_from_sd => drawInstallSdTab(mgr, ctx, &lo),
    }
    switch (mgr.modal) {
        .none => {},
        .install_review => |*rev| drawInstallReviewModal(mgr, rev, ctx, &lo),
        .app_details => |u_idx| if (u_idx < mgr.user_app_count) drawAppDetailsModal(&mgr.user_apps[u_idx], ctx, &lo),
        .confirm_uninstall => |*c| drawUninstallModal(c.name(), c.appId(), ctx, &lo),
    }
}

fn drawInstalledTab(mgr: *const AppsManager, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const total = mgr.totalInstalledCount();
    const per_page = lo.rows_per_page;
    const max_page = if (total == 0) 0 else (total - 1) / per_page;
    const page = @min(mgr.installed_page, max_page);
    const start = page * per_page;
    const end = @min(start + per_page, total);

    var idx = start;
    while (idx < end) : (idx += 1) {
        const row = lo.installedRow(idx - start);
        if (row.isEmpty()) break;
        const is_builtin = idx < builtin_apps.len;
        const row_bg = if (is_builtin) th.bg else th.surface;
        ui_gfx.drawCardElevated(ctx.surf, row, th.radius_card, row_bg, th.border, 1);
        if (is_builtin) {
            ui_gfx.drawIcon(ctx.surf, builtin_apps[idx].icon, row.x +| 14, row.y +| (row.h -| 28) / 2, 28, th.ink, row_bg);
        } else {
            const u = &mgr.user_apps[idx - builtin_apps.len];
            if (u.has_icon) {
                blitIcon2bpp16(ctx, &u.icon_2bpp, row.x +| 12, row.y +| (row.h -| 32) / 2, row_bg);
            } else {
                ui_gfx.drawIcon(ctx.surf, .storage, row.x +| 14, row.y +| (row.h -| 28) / 2, 28, th.ink, row_bg);
            }
        }

        const launch_r = lo.rowLaunchBtn(row, !is_builtin);
        const text_x: u16 = row.x +| 54;
        const text_w: u16 = (if (!launch_r.isEmpty()) launch_r.x -| 12 else row.right() -| 12) -| text_x;
        var sbuf: [64]u8 = undefined;
        if (is_builtin) {
            const b = builtin_apps[idx];
            const is_current = std.mem.eql(u8, b.id, "settings");
            txt(ctx, Rect.init(text_x, row.y +| 8, text_w, 30), .body, b.name, .left, th.ink, row_bg);
            const sub = fmt.print(&sbuf, "Built-in \xC2\xB7 v{s}", .{b.version});
            txt(ctx, Rect.init(text_x, row.y +| 40, text_w, 22), .caption, sub, .left, th.muted, row_bg);
            if (is_current) {
                const rad = @min(th.radius_pill, launch_r.h / 2);
                ui_gfx.fillRoundedRect(ctx.surf, launch_r, rad, th.surface);
                ui_gfx.strokeRoundedRect(ctx.surf, launch_r, rad, 1, th.border);
                txt(ctx, launch_r.insetXY(6, 0), .caption, "Current", .center, th.muted, th.surface);
            } else {
                drawPillBtn(ctx, launch_r, .caption, "Launch", false, row_bg);
            }
        } else {
            const u = &mgr.user_apps[idx - builtin_apps.len];
            txt(ctx, Rect.init(text_x, row.y +| 8, text_w, 30), .body, u.name(), .left, th.ink, row_bg);
            const sub = fmt.print(&sbuf, "{s} \xC2\xB7 v{s}", .{ u.signature_status.badge(), u.version() });
            txt(ctx, Rect.init(text_x, row.y +| 40, text_w, 22), .caption, sub, .left, th.muted, row_bg);
            drawPillBtn(ctx, launch_r, .caption, "Launch", true, row_bg);
            drawPillBtn(ctx, lo.rowUninstallBtn(row), .caption, "Uninstall", false, row_bg);
        }
    }

    if (!lo.pager_bar.isEmpty()) {
        ctx.surf.fillRect(lo.pager_bar, th.surface);
        ui_gfx.drawRule(ctx.surf, 0, lo.pager_bar.y, lo.pager_bar.w, th.border_strong, false);
        if (page > 0) drawPillBtn(ctx, lo.pager_prev, .caption, "Prev", false, th.bg);
        if (page < max_page) drawPillBtn(ctx, lo.pager_next, .caption, "Next", false, th.bg);
        var pbuf: [64]u8 = undefined;
        const info = if (mgr.status != .none)
            mgr.status.title()
        else if (max_page > 0)
            fmt.print(&pbuf, "{d} Built-in \xC2\xB7 {d}/{d} User Apps \xC2\xB7 Page {d}/{d}", .{
                builtin_apps.len, mgr.user_app_count, max_user_apps, page + 1, max_page + 1,
            })
        else
            fmt.print(&pbuf, "{d} Built-in \xC2\xB7 {d}/{d} User Apps", .{
                builtin_apps.len, mgr.user_app_count, max_user_apps,
            });
        txt(ctx, lo.pager_bar.insetXY(164, 0), .caption, info, .center, th.ink, th.surface);
    }
}

fn drawInstallSdTab(mgr: *const AppsManager, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const dc = lo.dev_card;
    ui_gfx.drawCardElevated(ctx.surf, dc, th.radius_card, th.surface, th.border, 1);
    const lbl_end: u16 = if (!lo.rescan_btn.isEmpty()) lo.rescan_btn.x -| 10 else lo.dev_toggle.x -| 10;
    txt(ctx, Rect.init(dc.x +| 18, dc.y +| 8, lbl_end -| (dc.x +| 18), 30), .body, "Allow Dev Packages", .left, th.ink, th.surface);
    txt(ctx, Rect.init(dc.x +| 18, dc.y +| 38, lbl_end -| (dc.x +| 18), 22), .caption, "Permit DEV UNSIGNED .fwapp installs", .left, th.muted, th.surface);
    if (!lo.rescan_btn.isEmpty()) drawPillBtn(ctx, lo.rescan_btn, .caption, "Rescan", false, th.surface);
    if (!lo.dev_toggle.isEmpty()) ui_gfx.drawToggle(ctx.surf, lo.dev_toggle.x, lo.dev_toggle.y, mgr.allow_dev_packages, th.accent, th.surface);

    const sb = lo.status_bar;
    if (!sb.isEmpty()) {
        const is_alert = mgr.status == .signature_required or mgr.status == .install_failed or mgr.status == .no_sd_card;
        ui_gfx.drawCardElevated(ctx.surf, sb, th.radius_card, th.bg, if (is_alert) th.border_strong else th.border, 0);
        if (mgr.status != .none) {
            txt(ctx, Rect.init(sb.x +| 16, sb.y +| 6, sb.w -| 32, 26), .body, mgr.status.title(), .left, th.ink, th.bg);
            txt(ctx, Rect.init(sb.x +| 16, sb.y +| 34, sb.w -| 32, 20), .caption, mgr.statusDetail(), .left, th.muted, th.bg);
        } else {
            var cbuf: [64]u8 = undefined;
            const summary = fmt.print(&cbuf, "{d} package(s) in /APPS/ - tap any package to review", .{mgr.candidate_count});
            txt(ctx, sb.insetXY(16, 0), .body, summary, .left, th.muted, th.bg);
        }
    }

    if (mgr.candidate_count == 0) {
        const er = lo.packageRow(0);
        if (!er.isEmpty()) {
            ui_gfx.drawCardElevated(ctx.surf, er, th.radius_card, th.bg, th.border, 0);
            txt(ctx, er.insetXY(16, 0), .body, if (!mgr.sd_present) "No SD card" else "No .fwapp packages found in /APPS/", .center, th.muted, th.bg);
        }
        return;
    }

    const per_page = lo.sdRowsPerPage();
    const max_page = if (mgr.candidate_count == 0 or per_page == 0) 0 else (mgr.candidate_count - 1) / per_page;
    const page = @min(mgr.sd_page, max_page);
    const start = page * per_page;
    const end = @min(start + per_page, mgr.candidate_count);

    var idx = start;
    while (idx < end) : (idx += 1) {
        const pr = lo.packageRow(idx - start);
        if (pr.isEmpty()) break;
        const cand = &mgr.candidates[idx];
        ui_gfx.drawCardElevated(ctx.surf, pr, th.radius_card, th.surface, th.border, 1);
        ui_gfx.drawIcon(ctx.surf, .storage, pr.x +| 14, pr.y +| (pr.h -| 28) / 2, 28, th.ink, th.surface);
        const pill_w: u16 = if (lo.compact) 96 else 120;
        const tw = pr.w -| (pill_w +| 84);
        txt(ctx, Rect.init(pr.x +| 54, pr.y +| 8, tw, 30), .body, cand.filename(), .left, th.ink, th.surface);
        var fbuf: [64]u8 = undefined;
        const sub = fmt.print(&fbuf, "{s}  ({d} B)", .{ cand.path(), cand.size_bytes });
        txt(ctx, Rect.init(pr.x +| 54, pr.y +| 40, tw, 22), .caption, sub, .left, th.muted, th.surface);
        drawPillBtn(ctx, Rect.init(pr.right() -| (pill_w +| 14), pr.y +| (pr.h -| 38) / 2, pill_w, 38), .caption, "Review", false, th.surface);
    }

    if (!lo.pager_bar.isEmpty() and max_page > 0) {
        ctx.surf.fillRect(lo.pager_bar, th.surface);
        ui_gfx.drawRule(ctx.surf, 0, lo.pager_bar.y, lo.pager_bar.w, th.border_strong, false);
        if (page > 0) drawPillBtn(ctx, lo.pager_prev, .caption, "Prev", false, th.bg);
        if (page < max_page) drawPillBtn(ctx, lo.pager_next, .caption, "Next", false, th.bg);
        var pbuf: [48]u8 = undefined;
        const info = fmt.print(&pbuf, "{d} packages \xC2\xB7 Page {d}/{d}", .{ mgr.candidate_count, page + 1, max_page + 1 });
        txt(ctx, lo.pager_bar.insetXY(164, 0), .caption, info, .center, th.ink, th.surface);
    }
}

fn blitIcon2bpp16(ctx: RenderCtx, icon: *const [64]u8, dst_x: u16, dst_y: u16, bg: Color) void {
    const th = ctx.theme;
    const palette = [4]Color{ bg, Color.blend4(th.ink, bg, 5), Color.blend4(th.ink, bg, 10), th.ink };
    for (0..16) |sy| {
        for (0..16) |sx| {
            const bit_idx = sy * 16 + sx;
            const b = icon[bit_idx >> 2];
            const shift: u3 = @intCast((3 - (bit_idx & 3)) * 2);
            const px_val: u2 = @truncate(b >> shift);
            const col = palette[px_val];
            ctx.surf.fillRect(Rect.init(dst_x +| @as(u16, @intCast(sx * 2)), dst_y +| @as(u16, @intCast(sy * 2)), 2, 2), col);
        }
    }
}

fn drawInstallReviewModal(mgr: *const AppsManager, rev: *const PackageReview, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const mr = lo.modal_card;
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, ctx.surf.width(), ctx.surf.height()));
    ui_gfx.drawCardElevated(ctx.surf, mr, th.radius_card +| 4, th.surface, th.border_strong, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, mr, th.radius_card +| 4, 3, th.border_strong);

    const inner = mr.insetXY(24, 20);
    txt(ctx, Rect.init(inner.x, inner.y, inner.w -| 168, 36), if (lo.compact) .body else .heading, rev.name(), .left, th.ink, th.surface);
    drawPillBtn(ctx, Rect.init(inner.right() -| 160, inner.y +| 2, 160, 34), .caption, rev.signature_status.badge(), rev.signature_status == .verified, th.surface);
    ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 46, inner.w, th.border, false);

    var sz_buf: [24]u8 = undefined;
    const sz_str = fmt.print(&sz_buf, "{d} B", .{rev.size_bytes});
    var ver_buf: [48]u8 = undefined;
    const ver_str = if (rev.is_upgrade and rev.prevVersion().len > 0)
        fmt.print(&ver_buf, "v{s} -> v{s} (Upgrade)", .{ rev.prevVersion(), rev.version() })
    else
        rev.version();
    const rows = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "App ID", .v = rev.appId() },
        .{ .k = "Version", .v = ver_str },
        .{ .k = "Size", .v = sz_str },
        .{ .k = "Author", .v = if (rev.author().len > 0) rev.author() else "Unknown" },
    };
    const hw = inner.w / 2;
    for (rows, 0..) |row, idx| {
        const ry = inner.y +| 58 +| @as(u16, @intCast(idx)) *| 38;
        txt(ctx, Rect.init(inner.x, ry, hw, 30), .body, row.k, .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x +| hw, ry, hw, 30), .body, row.v, .right, th.ink, th.surface);
    }

    const perm_y = inner.y +| 220;
    ui_gfx.drawRule(ctx.surf, inner.x, perm_y -| 8, inner.w, th.border, false);
    txt(ctx, Rect.init(inner.x, perm_y, inner.w, 24), .caption, "PERMISSIONS (TAP TO GRANT / REVOKE)", .left, th.muted, th.surface);
    var chip_idx: usize = 0;
    for (apps_manager.PermissionsMask.all) |perm| {
        if (!rev.permissions.has(perm)) continue;
        if (chip_idx >= 8) break;
        const cr = lo.modalPermissionChipRect(chip_idx);
        const granted = rev.granted_permissions.has(perm);
        drawPillBtn(ctx, cr, .caption, perm.label(), granted, th.surface);
        chip_idx += 1;
    }
    if (chip_idx == 0) {
        txt(ctx, Rect.init(inner.x, perm_y +| 32, inner.w, 32), .body, "None (Sandboxed)", .left, th.ink, th.surface);
    }

    const warn_y = lo.modal_cancel_btn.y -| 56;
    if (rev.signature_status == .dev_unsigned and !mgr.allow_dev_packages) {
        txt(ctx, Rect.init(inner.x, warn_y, inner.w, 42), .caption, "SIGNATURE REQUIRED - enable Allow Dev Packages first", .center, th.ink, th.surface);
    } else if (rev.signature_status == .invalid) {
        txt(ctx, Rect.init(inner.x, warn_y, inner.w, 42), .caption, "INSTALL FAILED - invalid Ed25519 signature", .center, th.ink, th.surface);
    } else if (mgr.status == .install_failed or mgr.status == .signature_required) {
        txt(ctx, Rect.init(inner.x, warn_y, inner.w, 42), .caption, mgr.status.title(), .center, th.ink, th.surface);
    }

    const can_install = rev.signature_status == .verified or (rev.signature_status == .dev_unsigned and mgr.allow_dev_packages);
    drawPillBtn(ctx, lo.modal_cancel_btn, .body, "Cancel", false, th.surface);
    drawPillBtn(ctx, lo.modal_confirm_btn, .body, if (rev.is_upgrade) "Upgrade" else "Install", can_install, th.surface);
}

fn drawAppDetailsModal(u: *const apps_manager.InstalledUserApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const mr = lo.modal_card;
    if (!th.no_dither) ui_gfx.fillRectSoftTint(ctx.surf, Rect.init(0, 0, ctx.surf.width(), ctx.surf.height()), th.isDark());
    ui_gfx.drawCardElevated(ctx.surf, mr, th.radius_card +| 4, th.surface, th.border_strong, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, mr, th.radius_card +| 4, 2, th.border_strong);

    const inner = mr.insetXY(24, 20);
    txt(ctx, Rect.init(inner.x, inner.y, inner.w -| 160, 36), if (lo.compact) .body else .heading, u.name(), .left, th.ink, th.surface);
    drawPillBtn(ctx, Rect.init(inner.right() -| 152, inner.y +| 2, 152, 34), .caption, u.signature_status.badge(), u.signature_status == .verified, th.surface);
    ui_gfx.drawRule(ctx.surf, inner.x, inner.y +| 46, inner.w, th.border, false);

    var sz_buf: [24]u8 = undefined;
    const sz_str = fmt.print(&sz_buf, "{d} B", .{u.size_bytes});
    const hw = inner.w / 2;
    txt(ctx, Rect.init(inner.x, inner.y +| 60, hw, 30), .body, "App ID", .left, th.muted, th.surface);
    txt(ctx, Rect.init(inner.x +| hw, inner.y +| 60, hw, 30), .body, u.appId(), .right, th.ink, th.surface);
    txt(ctx, Rect.init(inner.x, inner.y +| 98, hw, 30), .body, "Version", .left, th.muted, th.surface);
    txt(ctx, Rect.init(inner.x +| hw, inner.y +| 98, hw, 30), .body, u.version(), .right, th.ink, th.surface);
    txt(ctx, Rect.init(inner.x, inner.y +| 136, hw, 30), .body, "Size", .left, th.muted, th.surface);
    txt(ctx, Rect.init(inner.x +| hw, inner.y +| 136, hw, 30), .body, sz_str, .right, th.ink, th.surface);

    const perm_y = inner.y +| 220;
    ui_gfx.drawRule(ctx.surf, inner.x, perm_y -| 8, inner.w, th.border, false);
    txt(ctx, Rect.init(inner.x, perm_y, inner.w, 24), .caption, "APP PERMISSIONS (TAP TO TOGGLE)", .left, th.muted, th.surface);
    for (0..8) |idx| {
        const perm = apps_manager.PermissionsMask.all[idx];
        const cr = lo.modalPermissionChipRect(idx);
        drawPillBtn(ctx, cr, .caption, perm.label(), u.permissions.has(perm), th.surface);
    }

    drawPillBtn(ctx, lo.modal_cancel_btn, .body, "Close", false, th.surface);
    drawPillBtn(ctx, lo.modal_confirm_btn, .body, "Done", true, th.surface);
}

fn drawUninstallModal(app_name: []const u8, app_id: []const u8, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const mr = lo.modal_card;
    ui_gfx.chrome.drawDangerModalFrame(ctx, mr, "UNINSTALL APP?", "This removes the app from your device.");
    const inner = mr.insetXY(24, 96);
    txt(ctx, Rect.init(inner.x, inner.y +| 24, inner.w, 36), .body, app_name, .center, th.ink, th.bg);
    var ibuf: [64]u8 = undefined;
    const sub = fmt.print(&ibuf, "Remove {s} from installed .fwapp registry?", .{app_id});
    txt(ctx, Rect.init(inner.x, inner.y +| 68, inner.w, 34), .caption, sub, .center, th.muted, th.bg);
    drawPillBtn(ctx, lo.modal_cancel_btn, .body, "Cancel", false, th.bg);
    drawPillBtn(ctx, lo.modal_confirm_btn, .body, "Uninstall", true, th.bg);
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
    txt(ctx, r.insetXY(8, 0), role, text, .center, fg_c, fill_c);
}
