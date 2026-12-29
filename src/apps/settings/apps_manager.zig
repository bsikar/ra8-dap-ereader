//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Settings -> Apps Manager view (`Installed` + `Install from /APPS/`),
//! Install Review Sheet, Uninstall Confirmation Modal, and `AppInstallerHook`
//! interface powered by `ui_gfx` (`Theme.epaper_light`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fmt = @import("text.zig");

const Surface = ui_gfx.Surface;
const Color = ui_gfx.Color;
const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub const max_user_apps: usize = 8;
pub const max_scan_packages: usize = 12;
pub const max_app_id_len: usize = 31;
pub const max_name_len: usize = 32;
pub const max_version_len: usize = 16;
pub const max_author_len: usize = 24;
pub const max_path_len: usize = 48;
pub const max_detail_len: usize = 64;

pub const Tab = enum(u8) { installed, install_from_sd };

pub const SignatureStatus = enum(u8) {
    verified = 0,
    dev_unsigned = 1,
    invalid = 2,

    pub fn badge(self: SignatureStatus) []const u8 {
        return switch (self) {
            .verified => "VERIFIED",
            .dev_unsigned => "DEV UNSIGNED",
            .invalid => "INVALID",
        };
    }
};

/// Canonical 64-bit capability flags aligned with `ra8-firmware` `fw_app` `CapMask`.
pub const Permission = enum(u6) {
    display = 0,
    storage = 1,
    network = 2,
    led = 3,
    audio = 4,
    camera = 5,
    ipc = 6,
    crypto = 7,
    sensors = 8,
    bluetooth = 9,
    usb = 10,
    timer_hr = 11,
    rtc = 12,
    power = 13,
    clipboard = 14,
    notifications = 15,

    pub fn bit(self: Permission) u64 {
        return @as(u64, 1) << @backingInt(self);
    }

    pub fn label(self: Permission) []const u8 {
        return switch (self) {
            .display => "Display",
            .storage => "Storage",
            .network => "Network",
            .led => "Frontlight",
            .audio => "Audio",
            .camera => "Camera",
            .ipc => "IPC",
            .crypto => "Crypto",
            .sensors => "Sensors",
            .bluetooth => "Bluetooth",
            .usb => "USB",
            .timer_hr => "Timer",
            .rtc => "RTC",
            .power => "Power",
            .clipboard => "Clipboard",
            .notifications => "Alerts",
        };
    }
};

pub const PermissionsMask = struct {
    bits: u64 = 0,
    pub const display: u64 = Permission.display.bit();
    pub const storage: u64 = Permission.storage.bit();
    pub const network: u64 = Permission.network.bit();
    pub const led: u64 = Permission.led.bit();
    pub const audio: u64 = Permission.audio.bit();
    pub const camera: u64 = Permission.camera.bit();
    pub const bluetooth: u64 = Permission.bluetooth.bit();
    pub const known_mask: u64 = 0x0000_0000_0000_FFFF;
    pub const all = [_]Permission{
        .display, .storage,   .network, .led,      .audio, .camera, .ipc,       .crypto,
        .sensors, .bluetooth, .usb,     .timer_hr, .rtc,   .power,  .clipboard, .notifications,
    };

    pub fn has(self: PermissionsMask, perm: Permission) bool {
        return (self.bits & perm.bit()) != 0;
    }

    pub fn formatLabels(self: PermissionsMask, out: []u8) []const u8 {
        var pos: usize = 0;
        var count: usize = 0;
        for (all) |perm| {
            if (!self.has(perm)) continue;
            const lbl = perm.label();
            if (count > 0) {
                if (pos + 2 > out.len) break;
                @memcpy(out[pos .. pos + 2], ", ");
                pos += 2;
            }
            const n = @min(lbl.len, out.len - pos);
            @memcpy(out[pos .. pos + n], lbl[0..n]);
            pos += n;
            count += 1;
        }
        if (count == 0) {
            const none_lbl = "None (Sandboxed)";
            const n = @min(none_lbl.len, out.len);
            @memcpy(out[0..n], none_lbl[0..n]);
            return out[0..n];
        }
        return out[0..pos];
    }
};

pub const BuiltinApp = struct {
    id: []const u8,
    name: []const u8,
    version: []const u8,
    icon: ui_gfx.IconKind,
};

pub const builtin_apps = [_]BuiltinApp{
    .{ .id = "launcher", .name = "Home Launcher", .version = "0.1.0", .icon = .home },
    .{ .id = "reader", .name = "E-Reader", .version = "0.1.0", .icon = .book },
    .{ .id = "dap", .name = "Music", .version = "0.1.0", .icon = .music },
    .{ .id = "camera", .name = "Camera", .version = "0.1.0", .icon = .camera },
    .{ .id = "files", .name = "Files", .version = "0.1.0", .icon = .folder },
    .{ .id = "settings", .name = "Settings", .version = "0.1.0", .icon = .settings },
};

pub const HookError = error{
    NoSdCard,
    NotFound,
    SignatureRequired,
    InvalidSignature,
    CorruptPackage,
    AbiMismatch,
    RegistryFull,
    CoreAppProtected,
    InstallFailed,
    UninstallFailed,
    LaunchFailed,
    Unavailable,
};

pub const PackageCandidate = struct {
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    filename_buf: [max_name_len]u8 = @splat(0),
    filename_len: u8 = 0,
    size_bytes: u32 = 0,

    pub fn init(path_str: []const u8, filename_str: []const u8, size_bytes: u32) PackageCandidate {
        var c = PackageCandidate{ .size_bytes = size_bytes };
        c.path_len = copyTrunc(&c.path_buf, path_str);
        c.filename_len = copyTrunc(&c.filename_buf, filename_str);
        return c;
    }
    pub fn path(self: *const PackageCandidate) []const u8 {
        return self.path_buf[0..self.path_len];
    }
    pub fn filename(self: *const PackageCandidate) []const u8 {
        return self.filename_buf[0..self.filename_len];
    }
};

pub const PackageReview = struct {
    path_buf: [max_path_len]u8 = @splat(0),
    path_len: u8 = 0,
    app_id_buf: [max_app_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    version_buf: [max_version_len]u8 = @splat(0),
    version_len: u8 = 0,
    author_buf: [max_author_len]u8 = @splat(0),
    author_len: u8 = 0,
    size_bytes: u32 = 0,
    permissions: PermissionsMask = .{},
    signature_status: SignatureStatus = .dev_unsigned,

    pub fn init(
        path_str: []const u8,
        app_id_str: []const u8,
        name_str: []const u8,
        version_str: []const u8,
        author_str: []const u8,
        size_bytes: u32,
        perms_bits: u64,
        sig_status: SignatureStatus,
    ) PackageReview {
        var r = PackageReview{
            .size_bytes = size_bytes,
            .permissions = .{ .bits = perms_bits },
            .signature_status = sig_status,
        };
        r.path_len = copyTrunc(&r.path_buf, path_str);
        r.app_id_len = copyTrunc(&r.app_id_buf, app_id_str);
        r.name_len = copyTrunc(&r.name_buf, name_str);
        r.version_len = copyTrunc(&r.version_buf, version_str);
        r.author_len = copyTrunc(&r.author_buf, author_str);
        return r;
    }
    pub fn path(self: *const PackageReview) []const u8 {
        return self.path_buf[0..self.path_len];
    }
    pub fn appId(self: *const PackageReview) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }
    pub fn name(self: *const PackageReview) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn version(self: *const PackageReview) []const u8 {
        return self.version_buf[0..self.version_len];
    }
    pub fn author(self: *const PackageReview) []const u8 {
        return self.author_buf[0..self.author_len];
    }
};

pub const InstalledUserApp = struct {
    app_id_buf: [max_app_id_len]u8 = @splat(0),
    app_id_len: u8 = 0,
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    version_buf: [max_version_len]u8 = @splat(0),
    version_len: u8 = 0,
    author_buf: [max_author_len]u8 = @splat(0),
    author_len: u8 = 0,
    size_bytes: u32 = 0,
    permissions: PermissionsMask = .{},
    signature_status: SignatureStatus = .dev_unsigned,

    pub fn init(
        app_id_str: []const u8,
        name_str: []const u8,
        version_str: []const u8,
        author_str: []const u8,
        size_bytes: u32,
        perms_bits: u64,
        sig_status: SignatureStatus,
    ) InstalledUserApp {
        var a = InstalledUserApp{
            .size_bytes = size_bytes,
            .permissions = .{ .bits = perms_bits },
            .signature_status = sig_status,
        };
        a.app_id_len = copyTrunc(&a.app_id_buf, app_id_str);
        a.name_len = copyTrunc(&a.name_buf, name_str);
        a.version_len = copyTrunc(&a.version_buf, version_str);
        a.author_len = copyTrunc(&a.author_buf, author_str);
        return a;
    }
    pub fn appId(self: *const InstalledUserApp) []const u8 {
        return self.app_id_buf[0..self.app_id_len];
    }
    pub fn name(self: *const InstalledUserApp) []const u8 {
        return self.name_buf[0..self.name_len];
    }
    pub fn version(self: *const InstalledUserApp) []const u8 {
        return self.version_buf[0..self.version_len];
    }
    pub fn author(self: *const InstalledUserApp) []const u8 {
        return self.author_buf[0..self.author_len];
    }
};

/// Zero-heap platform hook bridging `Settings -> Apps` to SDHI `/APPS/` storage
/// and `src/board/app_installer.zig`.
pub const AppInstallerHook = struct {
    ctx: ?*anyopaque = null,
    list_installed: ?*const fn (ctx: ?*anyopaque, out: []InstalledUserApp) HookError!usize = null,
    scan_packages: ?*const fn (ctx: ?*anyopaque, out: []PackageCandidate) HookError!usize = null,
    inspect_package: ?*const fn (ctx: ?*anyopaque, path: []const u8, allow_dev: bool, out: *PackageReview) HookError!void = null,
    install_package: ?*const fn (ctx: ?*anyopaque, path: []const u8, allow_dev: bool, out: *InstalledUserApp) HookError!void = null,
    uninstall_app: ?*const fn (ctx: ?*anyopaque, app_id: []const u8) HookError!void = null,
    launch_app: ?*const fn (ctx: ?*anyopaque, app_id: []const u8) HookError!void = null,
};

pub const StatusBanner = enum(u8) {
    none,
    no_sd_card,
    no_packages,
    signature_required,
    install_failed,
    installed_ok,
    uninstalled_ok,
    uninstall_failed,
    launch_ok,
    launch_failed,

    pub fn title(self: StatusBanner) []const u8 {
        return switch (self) {
            .none => "",
            .no_sd_card => "No SD card",
            .no_packages => "No .fwapp packages found in /APPS/",
            .signature_required => "SIGNATURE REQUIRED",
            .install_failed => "INSTALL FAILED",
            .installed_ok => "APP INSTALLED",
            .uninstalled_ok => "APP UNINSTALLED",
            .uninstall_failed => "UNINSTALL FAILED",
            .launch_ok => "LAUNCHING APP",
            .launch_failed => "LAUNCH FAILED",
        };
    }
};

pub const Modal = union(enum) {
    none,
    install_review: PackageReview,
    confirm_uninstall: struct {
        app_id_buf: [max_app_id_len]u8 = @splat(0),
        app_id_len: u8 = 0,
        name_buf: [max_name_len]u8 = @splat(0),
        name_len: u8 = 0,
        pub fn appId(self: *const @This()) []const u8 {
            return self.app_id_buf[0..self.app_id_len];
        }
        pub fn name(self: *const @This()) []const u8 {
            return self.name_buf[0..self.name_len];
        }
    },
};

pub const HitResult = enum(u8) {
    none,
    header_back,
    tab_installed,
    tab_install_sd,
    installed_launch,
    installed_uninstall,
    installed_prev_page,
    installed_next_page,
    dev_mode_toggle,
    rescan_packages,
    package_row,
    modal_confirm,
    modal_cancel,
};

pub const AppsManager = struct {
    tab: Tab = .installed,
    allow_dev_packages: bool = false,
    sd_present: bool = false,
    user_apps: [max_user_apps]InstalledUserApp = @splat(.{}),
    user_app_count: usize = 0,
    installed_page: usize = 0,
    candidates: [max_scan_packages]PackageCandidate = @splat(.{}),
    candidate_count: usize = 0,
    modal: Modal = .none,
    status: StatusBanner = .none,
    detail_buf: [max_detail_len]u8 = @splat(0),
    detail_len: u8 = 0,
    hook: ?AppInstallerHook = null,
    needs_gc16: bool = true,

    pub fn init() AppsManager {
        return .{};
    }
    pub fn attachHook(self: *AppsManager, hook: AppInstallerHook) void {
        self.hook = hook;
    }
    pub fn detachHook(self: *AppsManager) void {
        self.hook = null;
    }
    pub fn statusDetail(self: *const AppsManager) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
    pub fn setStatus(self: *AppsManager, banner: StatusBanner, detail: []const u8) void {
        self.status = banner;
        self.detail_len = copyTrunc(&self.detail_buf, detail);
    }
    pub fn clearStatus(self: *AppsManager) void {
        self.status = .none;
        self.detail_len = 0;
    }
    pub fn totalInstalledCount(self: *const AppsManager) usize {
        return builtin_apps.len + self.user_app_count;
    }
    pub fn syncUserApps(self: *AppsManager, apps: []const InstalledUserApp) void {
        const n = @min(apps.len, max_user_apps);
        @memcpy(self.user_apps[0..n], apps[0..n]);
        self.user_app_count = n;
        self.needs_gc16 = true;
    }
    /// Pulls the installed `.fwapp` registry through `hook.list_installed` (keeps the local list on error).
    pub fn refreshInstalled(self: *AppsManager) void {
        const hook = self.hook orelse return;
        const list_fn = hook.list_installed orelse return;
        var buf: [max_user_apps]InstalledUserApp = @splat(.{});
        const n = list_fn(hook.ctx, &buf) catch return;
        self.syncUserApps(buf[0..@min(n, max_user_apps)]);
    }
    pub fn upsertUserApp(self: *AppsManager, app: InstalledUserApp) bool {
        for (self.user_apps[0..self.user_app_count]) |*existing| {
            if (std.mem.eql(u8, existing.appId(), app.appId())) {
                existing.* = app;
                return true;
            }
        }
        if (self.user_app_count >= max_user_apps) return false;
        self.user_apps[self.user_app_count] = app;
        self.user_app_count += 1;
        return true;
    }
    pub fn removeUserAppLocal(self: *AppsManager, app_id: []const u8) bool {
        var found: ?usize = null;
        for (self.user_apps[0..self.user_app_count], 0..) |*a, i| {
            if (std.mem.eql(u8, a.appId(), app_id)) {
                found = i;
                break;
            }
        }
        const idx = found orelse return false;
        var i = idx;
        while (i + 1 < self.user_app_count) : (i += 1) self.user_apps[i] = self.user_apps[i + 1];
        self.user_app_count -= 1;
        self.user_apps[self.user_app_count] = .{};
        return true;
    }
    pub fn selectTab(self: *AppsManager, tab: Tab) void {
        self.tab = tab;
        self.modal = .none;
        self.needs_gc16 = true;
        if (tab == .install_from_sd) self.scanPackages() else {
            self.clearStatus();
            self.refreshInstalled();
        }
    }
    pub fn toggleAllowDevPackages(self: *AppsManager) void {
        self.allow_dev_packages = !self.allow_dev_packages;
        if (self.status == .signature_required and self.allow_dev_packages) self.clearStatus();
        self.needs_gc16 = false;
    }
    pub fn scanPackages(self: *AppsManager) void {
        self.candidate_count = 0;
        const hook = self.hook orelse {
            self.sd_present = false;
            return self.setStatus(.no_sd_card, "Insert a FAT32 microSD card with /APPS/*.FWAPP");
        };
        const scan_fn = hook.scan_packages orelse {
            self.sd_present = false;
            return self.setStatus(.no_sd_card, "SD package scanner unavailable");
        };
        const n = scan_fn(hook.ctx, &self.candidates) catch |err| {
            self.sd_present = (err != error.NoSdCard);
            return self.setStatus(
                if (err == error.NoSdCard) .no_sd_card else .install_failed,
                if (err == error.NoSdCard) "Insert a FAT32 microSD card with /APPS/*.FWAPP" else "Unable to read /APPS/ directory",
            );
        };
        self.sd_present = true;
        self.candidate_count = @min(n, max_scan_packages);
        if (self.candidate_count == 0) self.setStatus(.no_packages, "Drop .fwapp files into /APPS/ and tap RESCAN") else self.clearStatus();
    }
    pub fn openPackageReview(self: *AppsManager, candidate_idx: usize) void {
        if (candidate_idx >= self.candidate_count) return;
        const cand = &self.candidates[candidate_idx];
        const hook = self.hook orelse return self.setStatus(.no_sd_card, "Installer service unavailable");
        const inspect_fn = hook.inspect_package orelse return self.setStatus(.install_failed, "Package inspector unavailable");
        var review = PackageReview{};
        inspect_fn(hook.ctx, cand.path(), self.allow_dev_packages, &review) catch |err| return self.mapPackageError(err);
        if (review.path_len == 0) review.path_len = copyTrunc(&review.path_buf, cand.path());
        if (review.size_bytes == 0) review.size_bytes = cand.size_bytes;
        self.clearStatus();
        self.modal = .{ .install_review = review };
        self.needs_gc16 = true;
    }
    pub fn confirmInstallModal(self: *AppsManager) bool {
        const rev = switch (self.modal) {
            .install_review => |r| r,
            else => return false,
        };
        if (rev.signature_status == .invalid) return self.failStatus(.install_failed, "Invalid Ed25519 signature");
        if (rev.signature_status == .dev_unsigned and !self.allow_dev_packages) {
            return self.failStatus(.signature_required, "Enable Allow Dev Packages to install unsigned builds");
        }
        const hook = self.hook orelse return self.failStatus(.install_failed, "Installer service unavailable");
        const install_fn = hook.install_package orelse return self.failStatus(.install_failed, "Install backend unavailable");
        var installed = InstalledUserApp{};
        install_fn(hook.ctx, rev.path(), self.allow_dev_packages, &installed) catch |err| {
            self.mapPackageError(err);
            return false;
        };
        _ = self.upsertUserApp(installed);
        self.modal = .none;
        self.setStatus(.installed_ok, installed.name());
        self.needs_gc16 = true;
        return true;
    }
    fn failStatus(self: *AppsManager, banner: StatusBanner, detail: []const u8) bool {
        self.setStatus(banner, detail);
        return false;
    }
    fn mapPackageError(self: *AppsManager, err: HookError) void {
        switch (err) {
            error.NoSdCard => self.setStatus(.no_sd_card, "SD card unavailable"),
            error.SignatureRequired => self.setStatus(.signature_required, "Enable Allow Dev Packages for unsigned builds"),
            error.InvalidSignature => self.setStatus(.install_failed, "Ed25519 signature verification failed"),
            error.RegistryFull => self.setStatus(.install_failed, "Maximum 8 user apps already installed"),
            error.CoreAppProtected => self.setStatus(.install_failed, "Package ID conflicts with a built-in app"),
            error.AbiMismatch => self.setStatus(.install_failed, "Package ABI incompatible with firmware"),
            error.CorruptPackage => self.setStatus(.install_failed, "Corrupt .fwapp header or payload CRC-32"),
            else => self.setStatus(.install_failed, "Failed to install .fwapp package"),
        }
    }
    pub fn requestUninstall(self: *AppsManager, user_idx: usize) void {
        if (user_idx >= self.user_app_count) return;
        const app = &self.user_apps[user_idx];
        var m: @FieldType(Modal, "confirm_uninstall") = .{};
        m.app_id_len = copyTrunc(&m.app_id_buf, app.appId());
        m.name_len = copyTrunc(&m.name_buf, app.name());
        self.modal = .{ .confirm_uninstall = m };
        self.needs_gc16 = true;
    }
    pub fn confirmUninstallModal(self: *AppsManager) bool {
        const target = switch (self.modal) {
            .confirm_uninstall => |c| c,
            else => return false,
        };
        self.modal = .none;
        const hook = self.hook orelse return self.failStatus(.uninstall_failed, "Uninstall service unavailable");
        const uninstall_fn = hook.uninstall_app orelse return self.failStatus(.uninstall_failed, "Uninstall backend unavailable");
        uninstall_fn(hook.ctx, target.appId()) catch |err| {
            return self.failStatus(.uninstall_failed, switch (err) {
                error.CoreAppProtected => "Built-in apps cannot be uninstalled",
                error.NotFound => "App is no longer installed",
                else => "Could not remove app",
            });
        };
        _ = self.removeUserAppLocal(target.appId());
        self.setStatus(.uninstalled_ok, target.name());
        self.needs_gc16 = true;
        return true;
    }
    pub fn launchById(self: *AppsManager, app_id: []const u8) bool {
        const hook = self.hook orelse return self.failStatus(.launch_failed, "App launcher hook unavailable");
        const launch_fn = hook.launch_app orelse return self.failStatus(.launch_failed, "App launcher hook unavailable");
        launch_fn(hook.ctx, app_id) catch return self.failStatus(.launch_failed, app_id);
        self.setStatus(.launch_ok, app_id);
        return true;
    }
    pub fn dismissModal(self: *AppsManager) void {
        self.modal = .none;
        self.needs_gc16 = true;
    }
};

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
        if (h > 316) lo.sd_list_area = Rect.init(pad, 300, card_w, h -| 316);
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

    pub fn packageRow(self: *const Layout, idx: usize) Rect {
        if (self.sd_list_area.isEmpty()) return .{};
        const pitch: u16 = if (self.compact) 74 else 86;
        const rh: u16 = pitch -| 10;
        const y: u16 = self.sd_list_area.y +| @as(u16, @intCast(@min(idx, 32))) *| pitch;
        if (y +| rh > self.sd_list_area.bottom()) return .{};
        return Rect.init(self.sd_list_area.x, y, self.sd_list_area.w, rh);
    }
};

pub fn handleTouch(mgr: *AppsManager, vw: u16, vh: u16, x: u16, y: u16) HitResult {
    if (vw == 0 or vh == 0) return .none;
    const lo = Layout.compute(vw, vh);

    if (mgr.modal != .none) {
        if (lo.modal_cancel_btn.contains(x, y)) {
            mgr.dismissModal();
            return .modal_cancel;
        }
        if (lo.modal_confirm_btn.contains(x, y)) {
            switch (mgr.modal) {
                .install_review => _ = mgr.confirmInstallModal(),
                .confirm_uninstall => _ = mgr.confirmUninstallModal(),
                .none => {},
            }
            return .modal_confirm;
        }
        return .none;
    }

    if (lo.header_back.contains(x, y)) return .header_back;
    if (lo.tab_installed.contains(x, y)) {
        mgr.selectTab(.installed);
        return .tab_installed;
    }
    if (lo.tab_install_sd.contains(x, y)) {
        mgr.selectTab(.install_from_sd);
        return .tab_install_sd;
    }

    switch (mgr.tab) {
        .installed => {
            const total = mgr.totalInstalledCount();
            const per_page = lo.rows_per_page;
            const max_page = if (total == 0) 0 else (total - 1) / per_page;
            if (mgr.installed_page > max_page) mgr.installed_page = max_page;
            if (mgr.installed_page > 0 and lo.pager_prev.contains(x, y)) {
                mgr.installed_page -= 1;
                return .installed_prev_page;
            }
            if (mgr.installed_page < max_page and lo.pager_next.contains(x, y)) {
                mgr.installed_page += 1;
                return .installed_next_page;
            }
            const start = mgr.installed_page * per_page;
            const end = @min(start + per_page, total);
            var idx = start;
            while (idx < end) : (idx += 1) {
                const row_r = lo.installedRow(idx - start);
                if (!row_r.contains(x, y)) continue;
                if (idx < builtin_apps.len) {
                    if (std.mem.eql(u8, builtin_apps[idx].id, "settings")) return .none;
                    _ = mgr.launchById(builtin_apps[idx].id);
                    return .installed_launch;
                }
                const u_idx = idx - builtin_apps.len;
                if (lo.rowUninstallBtn(row_r).contains(x, y)) {
                    mgr.requestUninstall(u_idx);
                    return .installed_uninstall;
                }
                _ = mgr.launchById(mgr.user_apps[u_idx].appId());
                return .installed_launch;
            }
            return .none;
        },
        .install_from_sd => {
            if (lo.dev_toggle.contains(x, y)) {
                mgr.toggleAllowDevPackages();
                return .dev_mode_toggle;
            }
            if (lo.rescan_btn.contains(x, y)) {
                mgr.scanPackages();
                return .rescan_packages;
            }
            for (0..mgr.candidate_count) |idx| {
                const pr = lo.packageRow(idx);
                if (pr.isEmpty()) break;
                if (pr.contains(x, y)) {
                    mgr.openPackageReview(idx);
                    return .package_row;
                }
            }
            return .none;
        },
    }
}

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
        ui_gfx.drawIcon(ctx.surf, if (is_builtin) builtin_apps[idx].icon else .storage, row.x +| 14, row.y +| (row.h -| 28) / 2, 28, th.ink, row_bg);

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

    for (0..mgr.candidate_count) |idx| {
        const pr = lo.packageRow(idx);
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
    const rows = [_]struct { k: []const u8, v: []const u8 }{
        .{ .k = "App ID", .v = rev.appId() },
        .{ .k = "Version", .v = rev.version() },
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
    txt(ctx, Rect.init(inner.x, perm_y, inner.w, 24), .caption, "REQUESTED PERMISSIONS", .left, th.muted, th.surface);
    var pbuf: [160]u8 = undefined;
    _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), Rect.init(inner.x, perm_y +| 30, inner.w, 120), rev.permissions.formatLabels(&pbuf), .left, th.ink, th.surface, 4);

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
    drawPillBtn(ctx, lo.modal_confirm_btn, .body, "Install", can_install, th.surface);
}

fn drawUninstallModal(app_name: []const u8, app_id: []const u8, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const mr = lo.modal_card;
    ui_gfx.fillRectScrim(ctx.surf, Rect.init(0, 0, ctx.surf.width(), ctx.surf.height()));
    ui_gfx.drawCardElevated(ctx.surf, mr, th.radius_card +| 4, th.surface, th.danger, 3);
    ui_gfx.strokeRoundedRect(ctx.surf, mr, th.radius_card +| 4, 3, th.danger);

    const inner = mr.insetXY(24, 28);
    ui_gfx.drawIcon(ctx.surf, .reset, inner.x +| (inner.w / 2) -| 18, inner.y, 36, th.danger, th.surface);
    txt(ctx, Rect.init(inner.x, inner.y +| 54, inner.w, 40), if (lo.compact) .body else .heading, "UNINSTALL APP?", .center, th.ink, th.surface);
    txt(ctx, Rect.init(inner.x, inner.y +| 110, inner.w, 36), .body, app_name, .center, th.ink, th.surface);
    var ibuf: [64]u8 = undefined;
    const sub = fmt.print(&ibuf, "Remove {s} from installed .fwapp registry?", .{app_id});
    txt(ctx, Rect.init(inner.x, inner.y +| 154, inner.w, 34), .caption, sub, .center, th.muted, th.surface);
    drawPillBtn(ctx, lo.modal_cancel_btn, .body, "Cancel", false, th.surface);
    drawPillBtn(ctx, lo.modal_confirm_btn, .body, "Uninstall", true, th.surface);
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

const copyTrunc = ui_gfx.copyTruncZero;

test "apps_manager honors No SD card, empty /APPS/, signature required, review sheet, install, launch, and uninstall modal" {
    const MockBackend = struct {
        sd_present: bool = false,
        empty_dir: bool = false,
        fail_install: bool = false,
        review_sig: SignatureStatus = .dev_unsigned,
        launches: u32 = 0,
        uninstalls: u32 = 0,
        last_launched: [max_app_id_len]u8 = @splat(0),
        last_launched_len: usize = 0,

        fn scan(raw: ?*anyopaque, out: []PackageCandidate) HookError!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!self.sd_present) return error.NoSdCard;
            if (self.empty_dir) return 0;
            out[0] = PackageCandidate.init("/APPS/HELLO.FWAPP", "HELLO.FWAPP", 1024);
            return 1;
        }
        fn inspect(raw: ?*anyopaque, path_str: []const u8, _: bool, out: *PackageReview) HookError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!self.sd_present) return error.NoSdCard;
            out.* = PackageReview.init(path_str, "hello.fwapp", "Hello E-Reader", "0.1.0", "RA8 Developer", 1024, PermissionsMask.display | PermissionsMask.storage | PermissionsMask.led, self.review_sig);
        }
        fn install(raw: ?*anyopaque, _: []const u8, allow_dev: bool, out: *InstalledUserApp) HookError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (!self.sd_present) return error.NoSdCard;
            if (self.fail_install) return error.InstallFailed;
            if (self.review_sig == .dev_unsigned and !allow_dev) return error.SignatureRequired;
            out.* = InstalledUserApp.init("hello.fwapp", "Hello E-Reader", "0.1.0", "RA8 Developer", 1024, PermissionsMask.display | PermissionsMask.storage | PermissionsMask.led, self.review_sig);
        }
        fn uninstall(raw: ?*anyopaque, _: []const u8) HookError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.uninstalls += 1;
        }
        fn launch(raw: ?*anyopaque, app_id: []const u8) HookError!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.launches += 1;
            const n = @min(app_id.len, self.last_launched.len);
            @memcpy(self.last_launched[0..n], app_id[0..n]);
            self.last_launched_len = n;
        }
    };

    var backend = MockBackend{};
    var mgr = AppsManager.init();
    mgr.attachHook(.{
        .ctx = &backend,
        .scan_packages = MockBackend.scan,
        .inspect_package = MockBackend.inspect,
        .install_package = MockBackend.install,
        .uninstall_app = MockBackend.uninstall,
        .launch_app = MockBackend.launch,
    });
    const lo = Layout.compute(1072, 1408);

    // 1. No SD card honest state
    try std.testing.expectEqual(HitResult.tab_install_sd, handleTouch(&mgr, 1072, 1408, lo.tab_install_sd.x + 20, lo.tab_install_sd.y + 12));
    try std.testing.expectEqual(StatusBanner.no_sd_card, mgr.status);
    try std.testing.expectEqualStrings("No SD card", mgr.status.title());

    // 2. Empty /APPS/ honest state
    backend.sd_present = true;
    backend.empty_dir = true;
    try std.testing.expectEqual(HitResult.rescan_packages, handleTouch(&mgr, 1072, 1408, lo.rescan_btn.x + 12, lo.rescan_btn.y + 12));
    try std.testing.expectEqual(StatusBanner.no_packages, mgr.status);
    try std.testing.expectEqualStrings("No .fwapp packages found in /APPS/", mgr.status.title());

    // 3. Scan finds HELLO.FWAPP -> tap opens Install Review Sheet
    backend.empty_dir = false;
    mgr.scanPackages();
    try std.testing.expectEqual(@as(usize, 1), mgr.candidate_count);
    const pr0 = lo.packageRow(0);
    try std.testing.expectEqual(HitResult.package_row, handleTouch(&mgr, 1072, 1408, pr0.x + 20, pr0.y + 20));
    try std.testing.expect(mgr.modal == .install_review);

    // 4. Attempting install while DEV UNSIGNED & allow_dev_packages == false reports SIGNATURE REQUIRED
    try std.testing.expectEqual(HitResult.modal_confirm, handleTouch(&mgr, 1072, 1408, lo.modal_confirm_btn.x + 20, lo.modal_confirm_btn.y + 12));
    try std.testing.expectEqual(StatusBanner.signature_required, mgr.status);
    try std.testing.expectEqualStrings("SIGNATURE REQUIRED", mgr.status.title());
    try std.testing.expectEqual(@as(usize, 0), mgr.user_app_count);

    // Cancel modal, toggle Allow Dev Packages ON, reopen review sheet, test INSTALL FAILED honesty
    try std.testing.expectEqual(HitResult.modal_cancel, handleTouch(&mgr, 1072, 1408, lo.modal_cancel_btn.x + 20, lo.modal_cancel_btn.y + 12));
    try std.testing.expectEqual(HitResult.dev_mode_toggle, handleTouch(&mgr, 1072, 1408, lo.dev_toggle.x + 10, lo.dev_toggle.y + 10));
    try std.testing.expect(mgr.allow_dev_packages);
    mgr.openPackageReview(0);
    backend.fail_install = true;
    try std.testing.expect(!mgr.confirmInstallModal());
    try std.testing.expectEqual(StatusBanner.install_failed, mgr.status);
    try std.testing.expectEqualStrings("INSTALL FAILED", mgr.status.title());

    // 5. Real install succeeds -> user app appears in Installed tab alongside 6 built-in apps
    backend.fail_install = false;
    try std.testing.expect(mgr.confirmInstallModal());
    try std.testing.expectEqual(@as(usize, 1), mgr.user_app_count);
    try std.testing.expectEqual(@as(usize, 7), mgr.totalInstalledCount());
    try std.testing.expect(mgr.modal == .none);

    // Switch back to Installed tab, launch built-in app 1 (reader), verify active Settings row is non-launchable, and uninstall user app via modal
    try std.testing.expectEqual(HitResult.tab_installed, handleTouch(&mgr, 1072, 1408, lo.tab_installed.x + 20, lo.tab_installed.y + 12));
    const r1 = lo.installedRow(1);
    const l1 = lo.rowLaunchBtn(r1, false);
    try std.testing.expectEqual(HitResult.installed_launch, handleTouch(&mgr, 1072, 1408, l1.x + 10, l1.y + 10));
    try std.testing.expectEqualStrings("reader", backend.last_launched[0..backend.last_launched_len]);

    const r_set = lo.installedRow(5);
    const l_set = lo.rowLaunchBtn(r_set, false);
    try std.testing.expectEqual(HitResult.none, handleTouch(&mgr, 1072, 1408, l_set.x + 10, l_set.y + 10));

    const u0_row = lo.installedRow(6);
    const un_btn = lo.rowUninstallBtn(u0_row);
    try std.testing.expectEqual(HitResult.installed_uninstall, handleTouch(&mgr, 1072, 1408, un_btn.x + 10, un_btn.y + 10));
    try std.testing.expect(mgr.modal == .confirm_uninstall);
    try std.testing.expectEqual(HitResult.modal_confirm, handleTouch(&mgr, 1072, 1408, lo.modal_confirm_btn.x + 20, lo.modal_confirm_btn.y + 12));
    try std.testing.expectEqual(@as(usize, 0), mgr.user_app_count);
    try std.testing.expectEqual(@as(u32, 1), backend.uninstalls);
}

test "apps_manager renders cleanly across epaper_light, 1072x1408, and 480x800 with zero OOB" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 480, .h = 800 },
        .{ .w = 1072, .h = 1408 },
    };
    const themes = [_]ui_gfx.Theme{ui_gfx.Theme.epaper_light};
    var mgr = AppsManager.init();
    _ = mgr.upsertUserApp(InstalledUserApp.init("hello.fwapp", "Hello E-Reader", "0.1.0", "RA8 Developer", 2048, PermissionsMask.storage | PermissionsMask.audio, .verified));
    mgr.candidates[0] = PackageCandidate.init("/APPS/HELLO.FWAPP", "HELLO.FWAPP", 2048);
    mgr.candidate_count = 1;
    mgr.sd_present = true;

    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h);
        try std.testing.expect(lo.tab_installed.intersect(lo.tab_install_sd).isEmpty());
        try std.testing.expect(lo.modal_cancel_btn.intersect(lo.modal_confirm_btn).isEmpty());
        if (!lo.rescan_btn.isEmpty()) try std.testing.expect(lo.rescan_btn.intersect(lo.dev_toggle).isEmpty());

        for (themes) |th| {
            var surf = Surface.headless(vp.w, vp.h, .gray4);
            const ctx = RenderCtx{ .surf = &surf, .theme = &th };
            mgr.tab = .installed;
            mgr.modal = .none;
            draw(&mgr, ctx);
            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
            try std.testing.expect(surf.has_dirty);

            mgr.tab = .install_from_sd;
            mgr.modal = .{ .install_review = PackageReview.init("/APPS/HELLO.FWAPP", "hello.fwapp", "Hello E-Reader", "0.1.0", "RA8 Developer", 2048, PermissionsMask.display | PermissionsMask.storage | PermissionsMask.led, .dev_unsigned) };
            draw(&mgr, ctx);
            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

            mgr.requestUninstall(0);
            draw(&mgr, ctx);
            try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
        }
    }

    // Verify real pixel framebuffer rendering produces a non-empty, view-dependent CRC.
    var fb: [(480 * 800) / 2]u8 = undefined;
    var light_surf = Surface.init(480, 800, &fb, .gray4);
    mgr.tab = .install_from_sd;
    mgr.modal = .{ .install_review = PackageReview.init("/APPS/HELLO.FWAPP", "hello.fwapp", "Hello E-Reader", "0.1.0", "RA8 Developer", 2048, PermissionsMask.display | PermissionsMask.storage | PermissionsMask.led, .dev_unsigned) };
    draw(&mgr, .{ .surf = &light_surf, .theme = &ui_gfx.Theme.epaper_light });
    const crc_review = light_surf.crc32();
    try std.testing.expectEqual(@as(u32, 0), light_surf.oob_writes);

    mgr.modal = .none;
    mgr.tab = .installed;
    draw(&mgr, .{ .surf = &light_surf, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), light_surf.oob_writes);
    try std.testing.expect(crc_review != light_surf.crc32());
}
