//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! System About/Versions, fw_ota update state machine (with battery guard),
//! and multi-step Factory Reset confirmation state machine.

const std = @import("std");
const device = @import("device.zig");
const fmt_text = @import("text.zig");

pub const max_ver_len: usize = 32;

pub const AboutInfo = struct {
    firmware_ver: []const u8 = "0.1.0",
    board_name: []const u8 = "RA8P1 ereader",
    active_slot: enum(u8) { bank_a, bank_b } = .bank_a,
    c6_fw_ver: ?[]const u8 = null,
    bt_fw_ver: ?[]const u8 = null,
    xu316_fw_ver: ?[]const u8 = null,
    sdram_mib: u16 = 64,
    nor_mib: u16 = 64,
    uptime_s: ?u64 = null,
    show_hw_specs: bool = false,

    pub fn formatUptime(uptime_s: ?u64, out: []u8) []const u8 {
        const s = uptime_s orelse return "--";
        if (s >= 86_400) {
            const days = s / 86_400;
            const hrs = (s % 86_400) / 3600;
            const mins = (s % 3600) / 60;
            return fmt_text.print(out, "{d}d {d}h {d}m", .{ days, hrs, mins });
        }
        if (s >= 3600) {
            return fmt_text.print(out, "{d}h {d}m", .{ s / 3600, (s % 3600) / 60 });
        }
        if (s >= 60) {
            return fmt_text.print(out, "{d}m {d}s", .{ s / 60, s % 60 });
        }
        return fmt_text.print(out, "{d}s", .{s});
    }
};

pub const OtaState = enum(u8) {
    idle,
    checking,
    up_to_date,
    update_available,
    downloading,
    verifying_signature,
    ready_to_reboot,
    rebooting,
    failed,
};

pub const OtaErrorReason = enum(u8) {
    none,
    no_network,
    low_battery_guard,
    download_error,
    signature_invalid,
    flash_write_error,
    check_timeout,
    server_unavailable,
    timeout,

    pub fn label(self: OtaErrorReason) []const u8 {
        return switch (self) {
            .none => "",
            .no_network => "Connect to Wi-Fi to check for updates",
            .low_battery_guard => "Charge battery to >= 20% or connect USB-C power",
            .download_error => "Download interrupted; tap Check to retry",
            .signature_invalid => "Firmware signature verification failed",
            .flash_write_error => "MRAM Slot B write failed; active bank preserved",
            .check_timeout => "Update server unreachable - try again later",
            .server_unavailable => "Update service unreachable or unconfigured",
            .timeout => "Update check timed out; verify Wi-Fi connection",
        };
    }
};

pub const OtaControlHook = struct {
    ctx: ?*anyopaque = null,
    checkForUpdate: ?*const fn (ctx: ?*anyopaque, ota: *OtaController) bool = null,
    startDownload: ?*const fn (ctx: ?*anyopaque, ota: *OtaController) bool = null,
    commitAndReboot: ?*const fn (ctx: ?*anyopaque) bool = null,
};

pub const OtaController = struct {
    pub const check_timeout_ms: u32 = 10_000;

    state: OtaState = .idle,
    last_error: OtaErrorReason = .none,
    available_ver_buf: [max_ver_len]u8 = @splat(0),
    available_ver_len: u8 = 0,
    image_size_kb: u32 = 0,
    download_pct: u8 = 0,
    check_elapsed_ms: u32 = 0,
    reboot_requested: bool = false,
    hook: ?OtaControlHook = null,

    pub fn init() OtaController {
        return .{};
    }

    pub fn attachHook(self: *OtaController, hook: OtaControlHook) void {
        self.hook = hook;
    }

    pub fn tick(self: *OtaController, dt_ms: u32) bool {
        if (self.state != .checking) {
            self.check_elapsed_ms = 0;
            return false;
        }
        self.check_elapsed_ms +|= dt_ms;
        if (self.check_elapsed_ms >= check_timeout_ms) {
            self.state = .failed;
            self.last_error = .timeout;
            self.check_elapsed_ms = 0;
            return true;
        }
        return false;
    }

    pub fn checkForUpdate(self: *OtaController, wifi_connected: bool) bool {
        if (self.state == .downloading or self.state == .verifying_signature or self.state == .rebooting) {
            return false;
        }
        if (!wifi_connected) {
            self.state = .failed;
            self.last_error = .no_network;
            return false;
        }
        self.last_error = .none;
        self.state = .checking;
        self.check_elapsed_ms = 0;
        self.download_pct = 0;
        if (self.hook) |h| {
            if (h.checkForUpdate) |check_fn| {
                if (!check_fn(h.ctx, self)) {
                    if (self.state == .checking) {
                        self.state = .failed;
                        self.last_error = .server_unavailable;
                    }
                    return false;
                }
            }
        }
        return true;
    }

    /// Bounded OTA check timeout (`10 s`) so `.checking` never spins forever (`RA8FW-2540`).
    pub fn tickCheckTimeout(self: *OtaController, dt_ms: u32) bool {
        if (self.state != .checking) return false;
        self.check_elapsed_ms +|= dt_ms;
        if (self.check_elapsed_ms >= 10_000) {
            self.state = .failed;
            self.last_error = .check_timeout;
            return true;
        }
        return false;
    }

    pub fn onCheckComplete(self: *OtaController, update_found: bool, new_ver: []const u8, size_kb: u32) void {
        if (self.state != .checking) return;
        if (!update_found) {
            self.state = .up_to_date;
            self.available_ver_len = 0;
            self.image_size_kb = 0;
            return;
        }
        const n = @min(new_ver.len, max_ver_len);
        @memcpy(self.available_ver_buf[0..n], new_ver[0..n]);
        self.available_ver_len = @intCast(n);
        self.image_size_kb = size_kb;
        self.state = .update_available;
    }

    pub fn startDownloadAndApply(self: *OtaController, power: *const device.PowerStatus, wifi_connected: bool) bool {
        if (self.state != .update_available) return false;
        if (!wifi_connected) {
            self.state = .failed;
            self.last_error = .no_network;
            return false;
        }
        if (!power.allowsOtaUpdate()) {
            self.state = .failed;
            self.last_error = .low_battery_guard;
            return false;
        }
        self.last_error = .none;
        self.download_pct = 0;
        self.state = .downloading;
        if (self.hook) |h| {
            if (h.startDownload) |dl_fn| {
                if (!dl_fn(h.ctx, self)) {
                    if (self.state == .downloading) {
                        self.state = .failed;
                        self.last_error = .download_error;
                    }
                    return false;
                }
            }
        }
        return true;
    }

    pub fn onDownloadProgress(self: *OtaController, pct: u8) void {
        if (self.state != .downloading) return;
        self.download_pct = @min(pct, 100);
        if (self.download_pct == 100) {
            self.state = .verifying_signature;
        }
    }

    pub fn onSignatureVerified(self: *OtaController, valid: bool) void {
        if (self.state != .verifying_signature) return;
        if (!valid) {
            self.state = .failed;
            self.last_error = .signature_invalid;
            return;
        }
        self.state = .ready_to_reboot;
    }

    pub fn onTransferFailed(self: *OtaController, reason: OtaErrorReason) void {
        if (self.state != .downloading and self.state != .verifying_signature) return;
        self.state = .failed;
        self.last_error = reason;
    }

    pub fn commitAndReboot(self: *OtaController, power: *const device.PowerStatus) bool {
        if (self.state != .ready_to_reboot) return false;
        if (!power.allowsOtaUpdate()) {
            self.state = .failed;
            self.last_error = .low_battery_guard;
            return false;
        }
        self.state = .rebooting;
        self.reboot_requested = true;
        if (self.hook) |h| {
            if (h.commitAndReboot) |rb_fn| {
                _ = rb_fn(h.ctx);
            }
        }
        return true;
    }

    pub fn availableVersion(self: *const OtaController) []const u8 {
        return self.available_ver_buf[0..self.available_ver_len];
    }
};

pub const FactoryResetStage = enum(u8) {
    idle,
    warning_prompt,
    final_confirmation,
    erasing,
    reboot_pending,
    unavailable,
};

pub const WipeHook = struct {
    ctx: *anyopaque,
    eraseAndReboot: *const fn (ctx: *anyopaque, keep_sd_media: bool) bool,
};

pub const FactoryResetController = struct {
    stage: FactoryResetStage = .idle,
    keep_sd_media: bool = true,
    wipe_executed: bool = false,
    wipe_hook: ?WipeHook = null,
    last_error: ?[]const u8 = null,

    pub fn init() FactoryResetController {
        return .{};
    }

    pub fn attachWipeHook(self: *FactoryResetController, hook: WipeHook) void {
        self.wipe_hook = hook;
        if (self.stage == .unavailable) self.stage = .idle;
        self.last_error = null;
    }

    pub fn begin(self: *FactoryResetController) void {
        if (self.stage == .idle or self.stage == .unavailable) {
            self.last_error = null;
            self.stage = .warning_prompt;
        }
    }

    pub fn toggleKeepSdMedia(self: *FactoryResetController) void {
        if (self.stage == .warning_prompt or self.stage == .idle) {
            self.keep_sd_media = !self.keep_sd_media;
        }
    }

    pub fn advanceToFinalConfirm(self: *FactoryResetController) bool {
        if (self.stage != .warning_prompt) return false;
        self.stage = .final_confirmation;
        return true;
    }

    pub fn confirmErase(self: *FactoryResetController) bool {
        if (self.stage != .final_confirmation) return false;
        const hook = self.wipe_hook orelse {
            self.stage = .unavailable;
            self.wipe_executed = false;
            self.last_error = "Hardware reset hook unavailable";
            return false;
        };
        self.stage = .erasing;
        if (!hook.eraseAndReboot(hook.ctx, self.keep_sd_media)) {
            self.stage = .unavailable;
            self.wipe_executed = false;
            self.last_error = "Hardware reset failed";
            return false;
        }
        self.wipe_executed = true;
        self.last_error = null;
        self.stage = .reboot_pending;
        return true;
    }

    pub fn cancel(self: *FactoryResetController) void {
        if (self.stage == .warning_prompt or self.stage == .final_confirmation or self.stage == .unavailable) {
            self.stage = .idle;
            self.last_error = null;
        }
    }
};

const TestWipeSink = struct {
    called: bool = false,
    keep_sd_seen: bool = true,
    succeed: bool = true,

    fn eraseAndReboot(raw: *anyopaque, keep_sd_media: bool) bool {
        const self: *TestWipeSink = @ptrCast(@alignCast(raw));
        self.called = true;
        self.keep_sd_seen = keep_sd_media;
        return self.succeed;
    }

    fn hook(self: *TestWipeSink) WipeHook {
        return .{ .ctx = self, .eraseAndReboot = eraseAndReboot };
    }
};

test "about defaults use real 0.1.0 firmware version and null unqueried coprocessors" {
    const about = AboutInfo{};
    try std.testing.expectEqualStrings("0.1.0", about.firmware_ver);
    try std.testing.expectEqual(@as(?[]const u8, null), about.c6_fw_ver);
    try std.testing.expectEqual(@as(?[]const u8, null), about.bt_fw_ver);
    try std.testing.expectEqual(@as(?[]const u8, null), about.xu316_fw_ver);
    try std.testing.expectEqual(@as(?u64, null), about.uptime_s);

    var ubuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("--", AboutInfo.formatUptime(null, &ubuf));
    try std.testing.expectEqualStrings("45s", AboutInfo.formatUptime(45, &ubuf));
    try std.testing.expectEqualStrings("12m 5s", AboutInfo.formatUptime(725, &ubuf));
    try std.testing.expectEqualStrings("3h 24m", AboutInfo.formatUptime(3 * 3600 + 24 * 60 + 9, &ubuf));
    try std.testing.expectEqualStrings("2d 4h 15m", AboutInfo.formatUptime(2 * 86_400 + 4 * 3600 + 15 * 60, &ubuf));
}

test "ota update flow enforces network, battery guard, and signature verification" {
    var ota = OtaController.init();
    var low_pwr = device.PowerStatus{ .soc_pct = 10, .charge_state = .discharging };
    var ok_pwr = device.PowerStatus{ .soc_pct = 75, .charge_state = .discharging };

    try std.testing.expect(!ota.checkForUpdate(false));
    try std.testing.expectEqual(OtaErrorReason.no_network, ota.last_error);

    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.1.0", 2048);
    try std.testing.expectEqual(OtaState.update_available, ota.state);
    try std.testing.expectEqualStrings("1.1.0", ota.availableVersion());

    // Refuses download on low battery when not charging.
    try std.testing.expect(!ota.startDownloadAndApply(&low_pwr, true));
    try std.testing.expectEqual(OtaErrorReason.low_battery_guard, ota.last_error);

    // Re-check and complete full verified apply.
    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.1.0", 2048);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(50);
    try std.testing.expectEqual(OtaState.downloading, ota.state);
    ota.onDownloadProgress(100);
    try std.testing.expectEqual(OtaState.verifying_signature, ota.state);
    ota.onSignatureVerified(false);
    try std.testing.expectEqual(OtaErrorReason.signature_invalid, ota.last_error);

    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.1.0", 2048);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(100);
    ota.onSignatureVerified(true);
    try std.testing.expect(ota.commitAndReboot(&ok_pwr));
    try std.testing.expect(ota.reboot_requested);
}

test "factory reset fails honestly without wipe hook and succeeds with platform hook" {
    var reset = FactoryResetController.init();
    try std.testing.expect(!reset.confirmErase());
    reset.begin();
    try std.testing.expectEqual(FactoryResetStage.warning_prompt, reset.stage);
    reset.toggleKeepSdMedia();
    try std.testing.expect(!reset.keep_sd_media);
    try std.testing.expect(reset.advanceToFinalConfirm());

    // Without a hardware wipe hook attached, confirmErase must fail honestly.
    try std.testing.expect(!reset.confirmErase());
    try std.testing.expect(!reset.wipe_executed);
    try std.testing.expectEqual(FactoryResetStage.unavailable, reset.stage);
    try std.testing.expectEqualStrings("Hardware reset hook unavailable", reset.last_error.?);

    reset.cancel();
    try std.testing.expectEqual(FactoryResetStage.idle, reset.stage);

    // With a platform hook attached, multi-step erase succeeds honestly.
    var sink = TestWipeSink{};
    reset.attachWipeHook(sink.hook());
    reset.begin();
    try std.testing.expect(reset.advanceToFinalConfirm());
    try std.testing.expect(reset.confirmErase());
    try std.testing.expect(sink.called);
    try std.testing.expect(!sink.keep_sd_seen);
    try std.testing.expect(reset.wipe_executed);
    try std.testing.expectEqual(FactoryResetStage.reboot_pending, reset.stage);
}

test "system ota and factory reset fault injection: out-of-order transitions and in-flight check guard" {
    var ota = OtaController.init();
    const ok_pwr = device.PowerStatus{ .soc_pct = 80, .charge_state = .discharging };
    const low_pwr = device.PowerStatus{ .soc_pct = 5, .charge_state = .discharging };

    // Out-of-order callbacks while idle do not corrupt state.
    ota.onCheckComplete(true, "9.9.9", 100);
    try std.testing.expectEqual(OtaState.idle, ota.state);
    try std.testing.expect(!ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(100);
    ota.onSignatureVerified(true);
    try std.testing.expect(!ota.commitAndReboot(&ok_pwr));

    // Oversized version string truncates cleanly; checkForUpdate is blocked mid-download/verify/reboot.
    try std.testing.expect(ota.checkForUpdate(true));
    const long_ver = ("2.").* ++ @as([40]u8, @splat('0'));
    ota.onCheckComplete(true, &long_ver, 4096);
    try std.testing.expectEqual(@as(usize, max_ver_len), ota.availableVersion().len);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    try std.testing.expect(!ota.checkForUpdate(true));
    ota.onDownloadProgress(250);
    try std.testing.expectEqual(@as(u8, 100), ota.download_pct);
    try std.testing.expectEqual(OtaState.verifying_signature, ota.state);
    try std.testing.expect(!ota.checkForUpdate(true));
    ota.onSignatureVerified(true);

    // Low battery right before commit blocks reboot safely.
    try std.testing.expect(!ota.commitAndReboot(&low_pwr));
    try std.testing.expectEqual(OtaErrorReason.low_battery_guard, ota.last_error);
    try std.testing.expect(!ota.reboot_requested);

    // Factory reset rejects skipped stages and freezes keep_sd_media/cancel after erase.
    var sink = TestWipeSink{};
    var fr = FactoryResetController.init();
    fr.attachWipeHook(sink.hook());
    try std.testing.expect(!fr.advanceToFinalConfirm());
    try std.testing.expect(!fr.confirmErase());
    fr.begin();
    try std.testing.expect(!fr.confirmErase());
    try std.testing.expect(fr.advanceToFinalConfirm());
    const keep_before = fr.keep_sd_media;
    fr.toggleKeepSdMedia();
    try std.testing.expectEqual(keep_before, fr.keep_sd_media);
    try std.testing.expect(fr.confirmErase());
    fr.cancel();
    try std.testing.expectEqual(FactoryResetStage.reboot_pending, fr.stage);
}

test "ota onTransferFailed unwedges active downloads and allows clean retry" {
    var ota = OtaController.init();
    const ok_pwr = device.PowerStatus{ .soc_pct = 85, .charge_state = .discharging };

    // Ignored when idle.
    ota.onTransferFailed(.download_error);
    try std.testing.expectEqual(OtaState.idle, ota.state);

    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.3.0", 1024);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(35);
    ota.onTransferFailed(.download_error);
    try std.testing.expectEqual(OtaState.failed, ota.state);
    try std.testing.expectEqual(OtaErrorReason.download_error, ota.last_error);

    // Retry must succeed after transfer failure (not wedged in .downloading).
    try std.testing.expect(ota.checkForUpdate(true));
    ota.onCheckComplete(true, "1.3.0", 1024);
    try std.testing.expect(ota.startDownloadAndApply(&ok_pwr, true));
    ota.onDownloadProgress(100);
    ota.onTransferFailed(.flash_write_error);
    try std.testing.expectEqual(OtaState.failed, ota.state);
    try std.testing.expectEqual(OtaErrorReason.flash_write_error, ota.last_error);
}
