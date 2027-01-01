//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Settings -> Apps Manager view (`Installed` + `Install from /APPS/`),
//! Install Review Sheet, Uninstall Confirmation Modal, and `AppInstallerHook`
//! interface powered by `ui_gfx` (`Theme.epaper_light`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const render = @import("apps_manager_render.zig");

const Surface = ui_gfx.Surface;
const RenderCtx = ui_gfx.RenderCtx;

pub const Layout = render.Layout;
pub const draw = render.draw;

pub const max_user_apps: usize = 8;
pub const max_scan_packages: usize = 32;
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
    PayloadDigestMismatch,
    BudgetExceeded,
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
    granted_permissions: PermissionsMask = .{},
    signature_status: SignatureStatus = .dev_unsigned,
    has_icon: bool = false,
    icon_2bpp: [64]u8 = @splat(0),
    is_upgrade: bool = false,
    prev_version_buf: [max_version_len]u8 = @splat(0),
    prev_version_len: u8 = 0,
    prev_permissions: PermissionsMask = .{},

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
            .granted_permissions = .{ .bits = perms_bits },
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
    pub fn prevVersion(self: *const PackageReview) []const u8 {
        return self.prev_version_buf[0..self.prev_version_len];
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
    has_icon: bool = false,
    icon_2bpp: [64]u8 = @splat(0),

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
    set_allow_dev: ?*const fn (ctx: ?*anyopaque, allow: bool) void = null,
    set_permissions: ?*const fn (ctx: ?*anyopaque, app_id: []const u8, perms: u64) HookError!void = null,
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
    app_details: usize,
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
    sd_prev_page,
    sd_next_page,
    package_row,
    app_details_open,
    permission_toggle,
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
    sd_page: usize = 0,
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
        if (self.hook) |hook| {
            if (hook.set_allow_dev) |set_fn| set_fn(hook.ctx, self.allow_dev_packages);
        }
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
        self.sd_page = 0;
        if (self.candidate_count == 0) self.setStatus(.no_packages, "Drop .fwapp files into /APPS/ and tap RESCAN") else self.clearStatus();
    }
    pub fn openPackageReview(self: *AppsManager, candidate_idx: usize) void {
        if (candidate_idx >= self.candidate_count) return;
        const cand = &self.candidates[candidate_idx];
        self.openPackageReviewByPath(cand.path(), cand.size_bytes);
    }

    pub fn openPackageReviewByPath(self: *AppsManager, pkg_path: []const u8, fallback_size: u32) void {
        const hook = self.hook orelse return self.setStatus(.no_sd_card, "Installer service unavailable");
        const inspect_fn = hook.inspect_package orelse return self.setStatus(.install_failed, "Package inspector unavailable");
        var review = PackageReview{};
        inspect_fn(hook.ctx, pkg_path, true, &review) catch |err| return self.mapPackageError(err);
        if (review.path_len == 0) review.path_len = copyTrunc(&review.path_buf, pkg_path);
        if (review.size_bytes == 0) review.size_bytes = fallback_size;
        if (review.granted_permissions.bits == 0 and review.permissions.bits != 0) {
            review.granted_permissions = review.permissions;
        }
        for (self.user_apps[0..self.user_app_count]) |*existing| {
            if (std.mem.eql(u8, existing.appId(), review.appId())) {
                review.is_upgrade = true;
                review.prev_version_len = copyTrunc(&review.prev_version_buf, existing.version());
                review.prev_permissions = existing.permissions;
                break;
            }
        }
        self.tab = .install_from_sd;
        self.clearStatus();
        self.modal = .{ .install_review = review };
        self.needs_gc16 = true;
    }

    pub fn toggleReviewPermission(self: *AppsManager, perm: Permission) bool {
        switch (self.modal) {
            .install_review => |*rev| {
                if (!rev.permissions.has(perm)) return false;
                rev.granted_permissions.bits ^= perm.bit();
                self.needs_gc16 = false;
                return true;
            },
            else => return false,
        }
    }

    pub fn openAppDetails(self: *AppsManager, user_idx: usize) void {
        if (user_idx >= self.user_app_count) return;
        self.modal = .{ .app_details = user_idx };
        self.needs_gc16 = true;
    }

    pub fn toggleInstalledPermission(self: *AppsManager, user_idx: usize, perm: Permission) bool {
        if (user_idx >= self.user_app_count) return false;
        const app = &self.user_apps[user_idx];
        const next_bits = app.permissions.bits ^ perm.bit();
        if (self.hook) |hook| {
            if (hook.set_permissions) |set_fn| {
                set_fn(hook.ctx, app.appId(), next_bits) catch return false;
            }
        }
        app.permissions.bits = next_bits;
        self.needs_gc16 = false;
        return true;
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
        if (rev.granted_permissions.bits != installed.permissions.bits) {
            if (hook.set_permissions) |set_fn| {
                set_fn(hook.ctx, installed.appId(), rev.granted_permissions.bits) catch {};
            }
            installed.permissions = rev.granted_permissions;
        }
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
            error.PayloadDigestMismatch => self.setStatus(.install_failed, "Payload SHA-256 digest mismatch"),
            error.BudgetExceeded => self.setStatus(.install_failed, "Package exceeds sandbox RAM or flash budget"),
            error.CorruptPackage => self.setStatus(.install_failed, "Corrupt .fwapp v3 header or payload SHA-256 digest"),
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
                .app_details => mgr.dismissModal(),
                .none => {},
            }
            return .modal_confirm;
        }
        if (mgr.modal == .install_review or mgr.modal == .app_details) {
            const p_mask = switch (mgr.modal) {
                .install_review => |r| r.permissions,
                .app_details => PermissionsMask{ .bits = PermissionsMask.known_mask },
                else => PermissionsMask{},
            };
            var chip_idx: usize = 0;
            for (PermissionsMask.all) |perm| {
                if (!p_mask.has(perm)) continue;
                if (chip_idx >= 8) break;
                const cr = lo.modalPermissionChipRect(chip_idx);
                if (!cr.isEmpty() and cr.contains(x, y)) {
                    switch (mgr.modal) {
                        .install_review => _ = mgr.toggleReviewPermission(perm),
                        .app_details => |u_idx| _ = mgr.toggleInstalledPermission(u_idx, perm),
                        else => {},
                    }
                    return .permission_toggle;
                }
                chip_idx += 1;
            }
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
                if (lo.rowLaunchBtn(row_r, true).contains(x, y)) {
                    _ = mgr.launchById(mgr.user_apps[u_idx].appId());
                    return .installed_launch;
                }
                mgr.openAppDetails(u_idx);
                return .app_details_open;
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
            const per_page = lo.sdRowsPerPage();
            const max_page = if (mgr.candidate_count == 0 or per_page == 0) 0 else (mgr.candidate_count - 1) / per_page;
            if (mgr.sd_page > max_page) mgr.sd_page = max_page;
            if (mgr.sd_page > 0 and lo.pager_prev.contains(x, y)) {
                mgr.sd_page -= 1;
                return .sd_prev_page;
            }
            if (mgr.sd_page < max_page and lo.pager_next.contains(x, y)) {
                mgr.sd_page += 1;
                return .sd_next_page;
            }
            const start = mgr.sd_page * per_page;
            const end = @min(start + per_page, mgr.candidate_count);
            var idx = start;
            while (idx < end) : (idx += 1) {
                const pr = lo.packageRow(idx - start);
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
