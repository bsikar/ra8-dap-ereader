// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Modular Wave C runtime wiring for `src/main.zig` (zero heap, zero `std.fmt`):
//! - Files Explorer (`SdFileOpsBackend` + `OpenFileHook` routing books/audio/images/.fwapp)
//! - `.fwapp` v3 Ed25519 App Installer/Manager (`board.app_installer` + `/STATE/APPS.BIN` + Launcher)
//! - Task Manager & Power Governor (`board.power_governor` + `BQ25798` 8200 mV `I2Cw` + rails + AGT0)
//! - Reader SD Dictionary (`SdDict`), paged CJK glyph atlas (`ui_gfx.CjkAtlas`), CBZ manga decoder
//!   SDRAM scratch (`cbz_decoder`), and `TranslateBridge` (`ModelProbeHook` + `wifi_http_client`)
//! - Launcher QuickShade long-press `OpenSettingsSectionHook` -> Settings/DAP deep-linking.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const in_place_init = @import("in_place_init.zig");
const media = @import("hw_media_hooks.zig");
const rbook_opt = @import("hw_rbook_opt.zig");

const assets_cache = board.linker_contract.sdram_app_assets_cache;

/// Non-aliasing SDRAM windows in `SDRAM_APP_ASSETS_CACHE` (after `hw_media_hooks` scratch).
pub const sdram_cbz_io_base: usize = media.sdram_media_scratch_end;
pub const sdram_cbz_io_size: usize = 512 * 1024;
pub const sdram_cbz_gray8_base: usize = sdram_cbz_io_base + sdram_cbz_io_size;
pub const sdram_cbz_gray8_size: usize = 2 * 1024 * 1024;
pub const sdram_cbz_decode_base: usize = sdram_cbz_gray8_base + sdram_cbz_gray8_size;
pub const sdram_cbz_decode_size: usize = 1024 * 1024;
pub const sdram_dict_pack_base: usize = sdram_cbz_decode_base + sdram_cbz_decode_size;
pub const sdram_dict_pack_size: usize = 512 * 1024;
pub const sdram_cjk_pack_base: usize = sdram_dict_pack_base + sdram_dict_pack_size;
pub const sdram_cjk_pack_size: usize = 512 * 1024;
pub const sdram_cjk_atlas_base: usize = sdram_cjk_pack_base + sdram_cjk_pack_size;
pub const sdram_cjk_atlas_size: usize = 64 * 1024;
pub const sdram_fwapp_scratch_base: usize = sdram_cjk_atlas_base + sdram_cjk_atlas_size;
pub const sdram_fwapp_scratch_size: usize = 512 * 1024;
pub const sdram_vocab_store_base: usize = sdram_fwapp_scratch_base + sdram_fwapp_scratch_size;
pub const sdram_vocab_store_size: usize = 128 * 1024;
pub const sdram_vocab_io_base: usize = sdram_vocab_store_base + sdram_vocab_store_size;
pub const sdram_vocab_io_size: usize = 64 * 1024;
pub const sdram_wavec_end: usize = sdram_vocab_io_base + sdram_vocab_io_size;

comptime {
    if (sdram_wavec_end > assets_cache.base + assets_cache.size)
        @compileError("Wave C SDRAM scratch overflows SDRAM_APP_ASSETS_CACHE");
    if (@sizeOf(ui_gfx.CjkAtlas) > sdram_cjk_atlas_size)
        @compileError("CjkAtlas exceeds SDRAM_CJK_ATLAS window");
}

fn sdramSlice(base: usize, size: usize) []u8 {
    if (builtin.os.tag == .freestanding) {
        const ptr: [*]u8 = @ptrFromInt(base);
        return ptr[0..size];
    }
    return &.{};
}

fn mapInstallErr(err: board.app_installer.InstallError, comptime HookErr: type) HookErr {
    return switch (err) {
        error.SignatureRequired => HookErr.SignatureRequired,
        error.InvalidSignature => HookErr.InvalidSignature,
        error.AbiMismatch => HookErr.AbiMismatch,
        error.RegistryFull => HookErr.RegistryFull,
        error.CoreAppProtected => HookErr.CoreAppProtected,
        error.NotFound => HookErr.NotFound,
        error.TruncatedHeader,
        error.TruncatedPayload,
        error.InvalidMagic,
        error.UnsupportedFormat,
        error.HeaderCrcMismatch,
        error.PayloadCrcMismatch,
        error.CodeTooLarge,
        error.DataTooLarge,
        error.EmptyCode,
        error.InvalidEntryOffset,
        error.UnknownPermissions,
        error.InvalidMetadata,
        error.TrailingData,
        error.BuiltinIdReserved,
        error.CorruptState,
        error.StateCrcMismatch,
        => HookErr.CorruptPackage,
        else => HookErr.InstallFailed,
    };
}

fn mapSigStatus(st: board.app_installer.SignatureStatus, comptime Dst: type) Dst {
    return switch (st) {
        .verified => .verified,
        .dev_unsigned => .dev_unsigned,
        .invalid => .invalid,
    };
}

fn mapGovProfile(p: board.power_governor.PowerProfile, comptime Dst: type) Dst {
    return switch (p) {
        .performance => .performance,
        .balanced => .balanced,
        .ultra_battery => .ultra_battery,
    };
}

const standby_sdram_poll_limit: u32 = 64;

/// Real-time CPU0 main-loop pacer: accumulates hardware elapsed milliseconds across
/// pre-tick, post-tick, and WFI/Standby sleep intervals without ever fabricating
/// synthetic `dt_ms = 1` on sub-millisecond idle spins.
pub const Cpu0LoopPacer = struct {
    pub const telemetry_period_ms: u32 = 16;

    pending_dt_ms: u32 = 0,
    telemetry_accum_ms: u32 = 0,

    pub fn accumulate(self: *Cpu0LoopPacer, dt_ms: u32) void {
        self.pending_dt_ms +|= dt_ms;
    }

    /// Return real elapsed ms to pass to `FullSystem.tick(dt)`, `0` when immediate
    /// input/render work arrived mid-ms, or `null` to skip timer-only ticks while idle.
    pub fn takeStepDt(self: *Cpu0LoopPacer, has_immediate_work: bool) ?u32 {
        if (self.pending_dt_ms > 0) {
            const dt = self.pending_dt_ms;
            self.pending_dt_ms = 0;
            return dt;
        }
        return if (has_immediate_work) 0 else null;
    }

    pub fn pollTelemetryDue(
        self: *Cpu0LoopPacer,
        elapsed_ms: u32,
        tick_count: u32,
        did_tick: bool,
        therm_changed: bool,
    ) bool {
        self.telemetry_accum_ms +|= elapsed_ms;
        const due = therm_changed or
            self.telemetry_accum_ms >= telemetry_period_ms or
            (did_tick and (tick_count & 15) == 0);
        if (due) self.telemetry_accum_ms = 0;
        return due;
    }
};

pub const PowerStepResult = struct {
    slept_ms: u32 = 0,
    entered_standby: bool = false,
    entered_wfi: bool = false,
    sleep_action: board.power_governor.SleepAction = .none,
};

/// Execute one CPU0 power-governor pass: step the Hall-cover/power-button sleep FSM,
/// gate unused rails on Standby entry, enter RA8P1 `LPSCR` Software Standby when safe
/// (audio inactive, CPU1 quiesced, SDRAM self-refresh supported), and otherwise enter
/// Armv8-M Sleep `WFI` on every quiescent idle pass with `AGT0` duty metering.
pub fn runPowerGovernorStep(
    gov: *board.power_governor.PowerGovernor,
    mmio: board.hal_mmio.MmioBus,
    snap: board.power_governor.ActivitySnapshot,
    dt_ms: u32,
    uptime_ms: u64,
    had_input: bool,
    touch_down: bool,
    btn_press_start_ms: *u64,
    btn_was_pressed: *bool,
    wait_fn: board.power_modes.WaitFn,
) PowerStepResult {
    const wake = board.power_governor.readWakePins(mmio);
    if (wake.power_button_pressed and !btn_was_pressed.*) {
        btn_press_start_ms.* = uptime_ms;
    }
    btn_was_pressed.* = wake.power_button_pressed;
    const hold_ms: u32 = if (wake.power_button_pressed)
        @truncate(uptime_ms -| btn_press_start_ms.*)
    else
        0;

    gov.current_rails = board.power_governor.RailMask.readFromHardware(mmio);
    const sleep_act = gov.stepSleepFsm(.{
        .cover_closed = wake.cover_closed,
        .power_button_pressed = wake.power_button_pressed,
        .power_button_hold_ms = hold_ms,
        .user_activity = had_input or touch_down,
        .audio_playing = snap.audio_playing,
        .dt_ms = dt_ms,
    });
    if (sleep_act == .enter_standby or sleep_act == .enter_deep_standby) {
        const sleep_actions = gov.sleepUnusedRails(snap);
        gov.applyRailActionsAt(mmio, sleep_actions, uptime_ms);
    }

    const desired = gov.computeDesiredRails(snap);
    const quiescent = !had_input and
        sleep_act != .wake and
        !snap.epd_refresh_active and
        !snap.camera_active and
        !snap.sd_io_active;
    const want_standby = quiescent and !snap.audio_playing and
        (sleep_act == .enter_standby or
            sleep_act == .enter_deep_standby or
            gov.sleep_state == .standby or
            gov.sleep_state == .deep_standby);
    const want_wfi = quiescent and
        (sleep_act == .enter_wfi or
            gov.sleep_state == .wfi_idle or
            gov.sleep_state == .standby or
            gov.sleep_state == .deep_standby or
            desired.recommend_wfi);

    if (want_standby) {
        _ = gov.sampleAgt0(mmio, false);
        const wake_mask = board.power_governor.wakeMaskForAction(.enter_standby);
        var keep_mstp: [board.power_modes.mstp_reg_count]u32 = @splat(0);
        keep_mstp[3] = board.hal_mmio.mstp.mstpcrd_agt0;
        if (board.power_modes.enterLowPower(mmio, .software_standby, wake_mask, .{
            .poll_limit = standby_sdram_poll_limit,
            .standby_mstp_keep = keep_mstp,
            .wait_fn = wait_fn,
        })) |_| {
            return .{
                .slept_ms = gov.sampleAgt0(mmio, true),
                .entered_standby = true,
                .sleep_action = sleep_act,
            };
        } else |err| {
            if (err == error.SdramSelfRefreshExitTimeout) {
                return .{
                    .slept_ms = gov.sampleAgt0(mmio, true),
                    .entered_standby = true,
                    .sleep_action = sleep_act,
                };
            }
            if (err == error.SdramSelfRefreshEnterTimeout) {
                const sd_base = board.sdram_ospi_init.sdramc.base;
                mmio.write8(sd_base + board.sdram_ospi_init.sdramc.off_sdself, 0x00);
                mmio.write8(sd_base + board.sdram_ospi_init.sdramc.off_sdrfen, board.sdram_ospi_init.sdramc.kick);
                mmio.barrier();
            }
            _ = board.power_modes.enterLowPower(mmio, .sleep, wake_mask, .{ .wait_fn = wait_fn }) catch {
                wait_fn();
            };
            return .{
                .slept_ms = gov.sampleAgt0(mmio, true),
                .entered_wfi = true,
                .sleep_action = sleep_act,
            };
        }
    }

    if (want_wfi) {
        _ = gov.sampleAgt0(mmio, false);
        _ = board.power_modes.enterLowPower(mmio, .sleep, board.power_modes.PolicyWakeMask.sleep_default, .{
            .wait_fn = wait_fn,
        }) catch {
            wait_fn();
        };
        return .{
            .slept_ms = gov.sampleAgt0(mmio, true),
            .entered_wfi = true,
            .sleep_action = sleep_act,
        };
    }

    _ = gov.sampleAgt0(mmio, false);
    return .{ .sleep_action = sleep_act };
}

fn unmapGovProfile(p: anytype) board.power_governor.PowerProfile {
    return switch (p) {
        .performance => .performance,
        .balanced => .balanced,
        .ultra_battery => .ultra_battery,
    };
}

pub fn WaveCHooks(
    comptime Sys: type,
    comptime FwOs: type,
    comptime FwDrvComms: type,
    comptime FilesMod: type,
    comptime SettingsMod: type,
    comptime LauncherMod: type,
    comptime ReaderMod: type,
) type {
    const FileOps = board.sd_fileops.SdFileOps(FwDrvComms);
    const FilesBackend = FilesMod.SdFileOpsBackend(FileOps);
    const WifiByteAdapter = board.wifi_http_client.ByteTransportAdapter(board.wifi_c6_driver.ByteTransport);
    const TranslateHttpAdapter = board.wifi_http_client.TranslateHookAdapter(ReaderMod.TranslateHttpHook);
    const AppErr = SettingsMod.AppHookError;

    return struct {
        const Self = @This();

        sys_ptr: ?*Sys = null,
        files_backend: FilesBackend = .{},
        rbook_host: rbook_opt.RbookAndStreamHost(Sys, FilesMod, ReaderMod) = .{},
        app_registry: board.app_installer.InstalledAppRegistry = board.app_installer.InstalledAppRegistry.init(),
        power_gov: board.power_governor.PowerGovernor = board.power_governor.PowerGovernor.init(),

        dict: ReaderMod.SdDict = ReaderMod.SdDict.init(),
        dict_slice_src: ReaderMod.sd_dict.SliceChunkSource = .{ .data = &.{} },
        dict_mounted: bool = false,

        cjk_slice_src: ui_gfx.AtlasSliceReader = .{ .data = &.{} },
        cjk_mounted: bool = false,

        wifi_adapter: WifiByteAdapter = .{ .inner = .{ .ptr = undefined, .writeFn = dummyWrite, .readFn = dummyRead } },
        http_client: board.wifi_http_client.HttpClient = board.wifi_http_client.HttpClient.init(null, .{}),
        translate_bridge: ReaderMod.TranslateBridge = ReaderMod.TranslateBridge.init(
            .{ .ctx = null, .probe_file = noopProbeModel },
            .{ .ctx = null, .is_online = noopIsOnline, .post_json = noopPostJson },
        ),

        apps_state_buf: [board.app_installer.STATE_WIRE_SIZE]u8 = @splat(0),
        sd_was_mounted: bool = false,
        bq_vreg_writes: u32 = 0,
        apps_state_loaded: bool = false,
        power_state_loaded: bool = false,
        power_btn_press_start_ms: u64 = 0,
        power_btn_was_pressed: bool = false,
        standby_entries: u32 = 0,
        wfi_entries: u32 = 0,

        fn dummyWrite(_: *anyopaque, _: []const u8) board.wifi_c6_driver.Error!usize {
            return error.NotAttached;
        }
        fn dummyRead(_: *anyopaque, _: []u8) board.wifi_c6_driver.Error!usize {
            return error.NotAttached;
        }
        fn noopProbeModel(_: ?*anyopaque, _: []const u8) ReaderMod.translate_bridge.ModelFileStatus {
            return .{};
        }
        fn noopIsOnline(_: ?*anyopaque) bool {
            return false;
        }
        fn noopPostJson(
            _: ?*anyopaque,
            _: ReaderMod.translate_bridge.HttpPostRequest,
            _: []u8,
        ) ReaderMod.translate_bridge.HttpPostResponse {
            return .{ .outcome = .offline };
        }

        pub fn attachAll(self: *Self, sys: *Sys) void {
            self.sys_ptr = sys;
            self.app_registry.resetInPlace();
            self.power_gov.resetInPlace();
            self.sd_was_mounted = false;

            sys.launcher_app.inner.attachOpenSettingsSectionHook(.{
                .ctx = @ptrCast(self),
                .open_section_fn = onQuickShadeOpenSection,
            });
            sys.files_app.inner.attachOpenFileHook(.{
                .ctx = @ptrCast(self),
                .open_fn = onFilesOpenTarget,
            });
            self.rbook_host.attach(sys);
            sys.settings_app.inner.attachAppInstallerHook(.{
                .ctx = @ptrCast(self),
                .list_installed = appListInstalled,
                .scan_packages = appScanPackages,
                .inspect_package = appInspectPackage,
                .install_package = appInstallPackage,
                .uninstall_app = appUninstallApp,
                .launch_app = appLaunchApp,
            });
            sys.settings_app.inner.attachTaskControlHook(.{
                .ctx = @ptrCast(self),
                .switch_app = taskSwitchApp,
                .suspend_app = taskSuspendApp,
                .stop_app = taskStopApp,
                .set_profile = taskSetProfile,
                .set_charge_limit = taskSetChargeLimit,
                .sleep_unused_rails = taskSleepUnusedRails,
            });

            // Wire CBZ manga decoder to non-aliasing SDRAM scratch windows when freestanding.
            if (builtin.os.tag == .freestanding) {
                sys.reader_app.attachCbzPageLoader(null, .{
                    .io_scratch = sdramSlice(sdram_cbz_io_base, sdram_cbz_io_size),
                    .gray8_scratch = sdramSlice(sdram_cbz_gray8_base, sdram_cbz_gray8_size),
                    .decode_scratch = sdramSlice(sdram_cbz_decode_base, sdram_cbz_decode_size),
                });
            }

            // Wire TranslateBridge (SD Vela model probe + Wi-Fi HTTP/1.1 client over ESP32-C6).
            self.wifi_adapter = .{
                .inner = sys.hw_services.wifi_sci.transport(),
                .online_ctx = @ptrCast(self),
                .online_fn = wifiIsOnline,
                .now_ctx = @ptrCast(self),
                .now_fn = wifiNowMs,
            };
            self.http_client.initInPlace(self.wifi_adapter.transport(), .{});
            in_place_init.initDefaultsInPlace(ReaderMod.TranslateBridge, &self.translate_bridge, &.{});
            self.translate_bridge.setModelProbe(.{ .ctx = @ptrCast(self), .probe_file = probeVelaModelOnSd });
            self.translate_bridge.setHttpHook(TranslateHttpAdapter.hook(&self.http_client));
            sys.reader_app.attachTranslateBackend(self.translate_bridge.asNpuBackend());
            if (vocabStorePtr()) |vs| {
                vs.count = 0;
                vs.dirty = false;
            }
            sys.reader_app.vocab_ctx = @ptrCast(self);
            sys.reader_app.on_vocab_save = onReaderVocabSave;

            self.syncSdState(sys);
            self.syncTaskManager(sys, sys.hw_services.last_uptime_ms);
        }

        pub fn poll(self: *Self, sys: *Sys, uptime_ms: u64) void {
            self.sys_ptr = sys;
            self.syncSdState(sys);
            self.syncTaskManager(sys, uptime_ms);
        }

        fn syncSdState(self: *Self, sys: *Sys) void {
            const mounted = sys.hw_services.attached and sys.hw_services.sd_svc.isMounted();
            if (mounted and !self.sd_was_mounted) {
                self.onSdMounted(sys);
            } else if (!mounted and self.sd_was_mounted) {
                self.onSdUnmounted(sys);
            }
            self.sd_was_mounted = mounted;
        }

        fn onSdMounted(self: *Self, sys: *Sys) void {
            sys.hw_services.rebindIoPtrs();
            self.files_backend.bind(&sys.hw_services.sd_svc.vol, sys.hw_services.sd_hw.bind(FwDrvComms.BlockIo));
            sys.files_app.inner.attachFsBackend(self.files_backend.hook());

            if (vocabStorePtr()) |vs| {
                const vbuf = sdramSlice(sdram_vocab_io_base, sdram_vocab_io_size);
                if (vbuf.len > 0) {
                    if (sys.hw_services.sd_svc.readFile(ReaderMod.vocab_builder.default_state_path, vbuf)) |vn| {
                        _ = vs.parseText(vbuf[0..vn], null);
                    } else |_| {}
                }
            }
            // Restore /STATE/APPS.BIN in-place (zero multi-KiB stack copy) and register tiles into Launcher.
            if (sys.hw_services.sd_svc.readFile(board.app_installer.state_file_path, &self.apps_state_buf)) |n| {
                if (self.app_registry.decodeStateInto(self.apps_state_buf[0..n])) |_| {
                    self.apps_state_loaded = true;
                    for (self.app_registry.installedSlice()) |*inst| {
                        registerInLauncher(sys, inst);
                    }
                } else |_| {}
            } else |_| {}

            // Restore /STATE/POWER.BIN into PowerGovernor.
            var pwr_raw: [board.power_governor.encoded_state_size]u8 = undefined;
            if (sys.hw_services.sd_svc.readFile(board.power_governor.state_file_path, &pwr_raw)) |n| {
                if (board.power_governor.PowerGovernor.decodeState(pwr_raw[0..n])) |st| {
                    self.power_gov.applyPersistedState(st);
                    self.power_state_loaded = true;
                } else |_| {}
            } else |_| {}

            // Optional SD offline dictionary (/DICTS/EN.RDIC) + paged CJK glyph atlas (/FONTS/CJK_24.UIGC).
            if (builtin.os.tag == .freestanding) {
                const dict_buf = sdramSlice(sdram_dict_pack_base, sdram_dict_pack_size);
                if (sys.hw_services.sd_svc.readFile(ReaderMod.sd_dict.default_dict_path, dict_buf)) |dn| {
                    self.dict_slice_src = .{ .data = dict_buf[0..dn] };
                    self.dict.close();
                    if (self.dict.open(self.dict_slice_src.hook())) |_| {
                        sys.reader_app.attachDictBackend(self.dict.asDictBackend());
                        self.dict_mounted = true;
                    } else |_| {}
                } else |_| {}

                const cjk_buf = sdramSlice(sdram_cjk_pack_base, sdram_cjk_pack_size);
                if (sys.hw_services.sd_svc.readFile(ui_gfx.cjk_atlas.default_sd_path, cjk_buf)) |cn| {
                    self.cjk_slice_src = .{ .data = cjk_buf[0..cn] };
                    const atlas: *ui_gfx.CjkAtlas = @ptrFromInt(sdram_cjk_atlas_base);
                    in_place_init.initDefaultsInPlace(ui_gfx.CjkAtlas, atlas, &.{});
                    if (atlas.mount(self.cjk_slice_src.hook())) |_| {
                        ReaderMod.ReaderApp.attachCjkAtlas(atlas);
                        self.cjk_mounted = true;
                    } else |_| {}
                } else |_| {}
            }
        }

        fn onSdUnmounted(self: *Self, sys: *Sys) void {
            self.files_backend.unbind();
            if (self.dict_mounted) {
                self.dict.close();
                sys.reader_app.attachDictBackend(null);
                self.dict_mounted = false;
            }
            if (self.cjk_mounted) {
                ui_gfx.detachCjkAtlas();
                self.cjk_mounted = false;
            }
        }

        fn registerInLauncher(sys: *Sys, inst: *const board.app_installer.InstalledApp) void {
            sys.launcher_app.inner.handleAction(.{ .register_fwapp = .{
                .id = inst.appId(),
                .title = inst.name(),
                .version = inst.version(),
                .icon = .third_party,
            } });
        }

        fn saveAppsState(self: *Self, sys: *Sys) void {
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return;
            sys.hw_services.rebindIoPtrs();
            self.app_registry.encodeState(&self.apps_state_buf);
            _ = sys.hw_services.sd_svc.writeFileAtomic(board.sd_storage.dir_state, "APPS.BIN", &self.apps_state_buf) catch {};
        }

        fn savePowerState(self: *Self, sys: *Sys) void {
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return;
            sys.hw_services.rebindIoPtrs();
            var buf: [board.power_governor.encoded_state_size]u8 = undefined;
            const raw = self.power_gov.encodeState(&buf) catch return;
            _ = sys.hw_services.sd_svc.writeFileAtomic(board.sd_storage.dir_state, board.power_governor.state_file_name, raw) catch {};
        }

        fn onQuickShadeOpenSection(raw: ?*anyopaque, section: LauncherMod.SettingsSection) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            const sys = self.sys_ptr orelse return;
            switch (section) {
                .wifi => {
                    sys.settings_app.inner.openSection(.wifi);
                    sys.runtime.launchApp("settings") catch {};
                },
                .bluetooth => {
                    sys.settings_app.inner.openSection(.bluetooth);
                    sys.runtime.launchApp("settings") catch {};
                },
                .frontlight => {
                    sys.settings_app.inner.openSection(.display);
                    sys.runtime.launchApp("settings") catch {};
                },
                .audio_route => {
                    sys.dap_app.inner.handleAction(.{ .open_screen = .output_amp });
                    sys.runtime.launchApp("dap") catch {};
                },
            }
        }

        fn onFilesOpenTarget(raw: ?*anyopaque, kind: FilesMod.FileKind, path: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            switch (kind) {
                .book => {
                    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
                    const base = if (slash) |idx| path[idx + 1 ..] else path;
                    var opened_bk = false;
                    for (sys.reader_app.ctrl.shelf.books[0..sys.reader_app.ctrl.shelf.book_count]) |*bk| {
                        if (std.ascii.eqlIgnoreCase(bk.path(), path) or std.ascii.eqlIgnoreCase(bk.path(), base)) {
                            _ = sys.reader_app.openBookFromLibrary(bk.id);
                            opened_bk = true;
                            break;
                        }
                    }
                    if (!opened_bk and sys.hw_services.attached and sys.hw_services.sd_svc.isMounted()) {
                        sys.hw_services.rebindIoPtrs();
                        sys.hw_services.reloadBooksLibrary(&sys.reader_app);
                        for (sys.reader_app.ctrl.shelf.books[0..sys.reader_app.ctrl.shelf.book_count]) |*bk| {
                            if (std.ascii.eqlIgnoreCase(bk.path(), path) or std.ascii.eqlIgnoreCase(bk.path(), base)) {
                                _ = sys.reader_app.openBookFromLibrary(bk.id);
                                break;
                            }
                        }
                    }
                    sys.runtime.launchApp("reader") catch return false;
                    return true;
                },
                .audio => {
                    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
                    const base = if (slash) |idx| path[idx + 1 ..] else path;
                    const tid = media.deterministicTrackId(base);
                    sys.dap_app.inner.handleAction(.{ .play_track_id = tid });
                    sys.runtime.launchApp("dap") catch return false;
                    return true;
                },
                .image => {
                    sys.camera_app.inner.handleAction(.open_gallery);
                    for (sys.camera_app.inner.gal.entries[0..sys.camera_app.inner.gal.count], 0..) |*pe, idx| {
                        if (std.ascii.eqlIgnoreCase(pe.path(), path)) {
                            sys.camera_app.inner.handleAction(.{ .gallery_select = idx });
                            break;
                        }
                    }
                    sys.runtime.launchApp("camera") catch return false;
                    return true;
                },
                .other => {
                    if (media.endsWithIgnoreCase(path, ".FWAPP")) {
                        sys.settings_app.inner.openSection(.apps);
                        sys.runtime.launchApp("settings") catch return false;
                        return true;
                    }
                    return false;
                },
            }
        }

        fn appListInstalled(raw: ?*anyopaque, out: []SettingsMod.InstalledUserApp) AppErr!usize {
            const self: *Self = @ptrCast(@alignCast(raw orelse return 0));
            const slice = self.app_registry.installedSlice();
            const n = @min(slice.len, out.len);
            for (slice[0..n], 0..) |*inst, i| {
                out[i] = SettingsMod.InstalledUserApp.init(
                    inst.appId(),
                    inst.name(),
                    inst.version(),
                    inst.author(),
                    inst.code_size + inst.data_size,
                    inst.permissions.bits,
                    mapSigStatus(inst.signature_status, SettingsMod.apps_manager.SignatureStatus),
                );
            }
            return n;
        }

        fn appScanPackages(raw: ?*anyopaque, out: []SettingsMod.PackageCandidate) AppErr!usize {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NoSdCard));
            const sys = self.sys_ptr orelse return AppErr.NoSdCard;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return AppErr.NoSdCard;
            sys.hw_services.rebindIoPtrs();
            const items = sys.hw_services.sd_svc.listDir(board.app_installer.packages_dir, &sys.hw_services.dir_entries_scratch) catch return 0;
            var count: usize = 0;
            for (items) |*it| {
                if (it.is_dir or count >= out.len) continue;
                const nm = it.name();
                if (!media.endsWithIgnoreCase(nm, ".FWAPP")) continue;
                var pbuf: [64]u8 = undefined;
                const full = media.joinDirAndFile(&pbuf, board.app_installer.packages_dir, nm) orelse continue;
                out[count] = SettingsMod.PackageCandidate.init(full, nm, it.file_size);
                count += 1;
            }
            return count;
        }

        fn readPackageBytes(sys: *Sys, path: []const u8, host_fallback: []u8) AppErr![]const u8 {
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return AppErr.NoSdCard;
            sys.hw_services.rebindIoPtrs();
            const dst = if (builtin.os.tag == .freestanding)
                sdramSlice(sdram_fwapp_scratch_base, sdram_fwapp_scratch_size)
            else
                host_fallback;
            const n = sys.hw_services.sd_svc.readFile(path, dst) catch |err| switch (err) {
                error.NotFound => return AppErr.NotFound,
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return AppErr.NoSdCard,
                else => return AppErr.CorruptPackage,
            };
            return dst[0..n];
        }

        fn appInspectPackage(
            raw: ?*anyopaque,
            path: []const u8,
            allow_dev: bool,
            out: *SettingsMod.PackageReview,
        ) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NoSdCard));
            const sys = self.sys_ptr orelse return AppErr.NoSdCard;
            var host_buf: [if (builtin.os.tag == .freestanding) 0 else 4096]u8 = undefined;
            const bytes = try readPackageBytes(sys, path, &host_buf);
            const info = board.app_installer.parseAndValidate(bytes, .{ .allow_dev_packages = allow_dev }) catch |err|
                return mapInstallErr(err, AppErr);
            out.* = SettingsMod.PackageReview.init(
                path,
                info.appId(),
                info.name(),
                info.version(),
                info.author(),
                info.code_size + info.data_size,
                info.permissions.bits,
                mapSigStatus(info.signature_status, SettingsMod.apps_manager.SignatureStatus),
            );
        }

        fn appInstallPackage(
            raw: ?*anyopaque,
            path: []const u8,
            allow_dev: bool,
            out: *SettingsMod.InstalledUserApp,
        ) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NoSdCard));
            const sys = self.sys_ptr orelse return AppErr.NoSdCard;
            var host_buf: [if (builtin.os.tag == .freestanding) 0 else 4096]u8 = undefined;
            const bytes = try readPackageBytes(sys, path, &host_buf);
            const inst = self.app_registry.installPackageFromPath(bytes, .{ .allow_dev_packages = allow_dev }, path) catch |err|
                return mapInstallErr(err, AppErr);
            registerInLauncher(sys, inst);
            self.saveAppsState(sys);
            out.* = SettingsMod.InstalledUserApp.init(
                inst.appId(),
                inst.name(),
                inst.version(),
                inst.author(),
                inst.code_size + inst.data_size,
                inst.permissions.bits,
                mapSigStatus(inst.signature_status, SettingsMod.apps_manager.SignatureStatus),
            );
        }

        fn appUninstallApp(raw: ?*anyopaque, app_id: []const u8) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.UninstallFailed));
            const sys = self.sys_ptr orelse return AppErr.UninstallFailed;
            self.app_registry.uninstallById(app_id) catch |err| return mapInstallErr(err, AppErr);
            sys.launcher_app.inner.handleAction(.{ .unregister_fwapp = app_id });
            self.saveAppsState(sys);
        }

        fn appLaunchApp(raw: ?*anyopaque, app_id: []const u8) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NotFound));
            const sys = self.sys_ptr orelse return AppErr.NotFound;
            sys.runtime.launchApp(app_id) catch return AppErr.NotFound;
        }

        fn taskSwitchApp(raw: *anyopaque, app_id: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            sys.runtime.launchApp(app_id) catch return false;
            return true;
        }

        fn taskSuspendApp(raw: *anyopaque, _: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            sys.runtime.goHome() catch return false;
            return true;
        }

        fn taskStopApp(raw: *anyopaque, app_id: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            if (std.mem.eql(u8, app_id, "dap")) {
                sys.runtime.services.audio.stop() catch {};
                return true;
            }
            if (std.mem.eql(u8, app_id, "camera")) {
                sys.camera_app.inner.handleAction(.exit_camera);
                return true;
            }
            return false;
        }

        fn taskSetProfile(raw: *anyopaque, profile: SettingsMod.TaskPowerProfile) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            self.power_gov.setProfile(unmapGovProfile(profile));
            self.savePowerState(sys);
            return true;
        }

        fn taskSetChargeLimit(raw: *anyopaque, limit_80_pct: bool) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            self.power_gov.setChargeLimit80(limit_80_pct);
            sys.runtime.services.power.setChargeLimitPct(if (limit_80_pct) 80 else 100) catch {};
            if (sys.board_handles) |*h| {
                // Real BQ25798 VREG (8200 mV vs 8400 mV) write via TPS25751S Port A I2Cw proxy.
                const payload = self.power_gov.formatBq25798I2cwPayload();
                var proxy = board.bsp_bindings.Tps25751ProxyI2cBus.init(&h.i2c_pwr);
                if (proxy.write(board.power_governor.bq25798_addr, &payload)) |_| {
                    self.bq_vreg_writes +|= 1;
                } else |_| {}
            }
            self.savePowerState(sys);
            return true;
        }

        fn buildActivitySnapshot(sys: *Sys, uptime_ms: u64) board.power_governor.ActivitySnapshot {
            const active_id = if (sys.runtime.apps.activeApp()) |a| a.id else "launcher";
            const fl = sys.runtime.compositor.frontlight;
            const sd_mounted = sys.hw_services.attached and sys.hw_services.sd_svc.isMounted();
            const playing = sys.dap_app.inner.playback == .playing;
            return .{
                .epd_refresh_active = sys.runtime.compositor.dirty.isDirty(),
                .frontlight_cool_permille = if (fl.enabled) @as(u16, fl.cool) * 10 else 0,
                .frontlight_warm_permille = if (fl.enabled) @as(u16, fl.warm) * 10 else 0,
                .camera_active = std.mem.eql(u8, active_id, "camera"),
                .audio_playing = playing,
                .dap_idle = !playing,
                .wifi_enabled = sys.hw_services.last_wifi.connected,
                .bt_enabled = sys.hw_services.last_bt.connected,
                .sd_present = sys.hw_services.attached and sys.hw_services.sd_hw.isCardInserted(),
                .sd_mounted = sd_mounted,
                .sd_io_active = sys.hw_services.wav_streaming,
                .user_idle_ms = @truncate(uptime_ms -| sys.touch_last_active_ms),
            };
        }

        /// Step the Hall-cover/power-button sleep FSM and execute real `LPSCR` Standby / `WFI` + `AGT0` duty metering.
        pub noinline fn stepPowerGovernor(
            self: *Self,
            sys: *Sys,
            mmio: board.hal_mmio.MmioBus,
            dt_ms: u32,
            uptime_ms: u64,
            had_input: bool,
        ) u32 {
            const snap = buildActivitySnapshot(sys, uptime_ms);
            const res = runPowerGovernorStep(
                &self.power_gov,
                mmio,
                snap,
                dt_ms,
                uptime_ms,
                had_input,
                sys.touch_down,
                &self.power_btn_press_start_ms,
                &self.power_btn_was_pressed,
                board.power_modes.defaultWfi,
            );
            if (res.sleep_action == .wake) sys.touch_last_active_ms = uptime_ms;
            if (res.entered_standby) self.standby_entries +|= 1;
            if (res.entered_wfi) self.wfi_entries +|= 1;
            return res.slept_ms;
        }

        fn taskSleepUnusedRails(raw: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            const uptime_ms = sys.hw_services.last_uptime_ms;
            const snap = buildActivitySnapshot(sys, uptime_ms);
            if (sys.board_handles) |h| {
                self.power_gov.current_rails = board.power_governor.RailMask.readFromHardware(h.mmio);
            }
            const actions = self.power_gov.sleepUnusedRails(snap);
            if (sys.board_handles) |h| {
                self.power_gov.applyRailActionsAt(h.mmio, actions, uptime_ms);
            }
            return true;
        }

        fn vocabStorePtr() ?*ReaderMod.VocabStore {
            comptime {
                if (@sizeOf(ReaderMod.VocabStore) > sdram_vocab_store_size)
                    @compileError("VocabStore exceeds SDRAM_VOCAB_STORE window");
            }
            if (builtin.os.tag == .freestanding) return @ptrFromInt(sdram_vocab_store_base);
            return null;
        }

        fn onReaderVocabSave(raw: ?*anyopaque, popup: *const ReaderMod.dict_popup.DictPopup, book_title: []const u8, ts: u64) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            const sys = self.sys_ptr orelse return;
            const vs = vocabStorePtr() orelse return;
            _ = vs.addOrUpdate(.{
                .word = popup.queryWord(),
                .pos = @fromBackingInt(@intCast(@backingInt(popup.entry.pos))),
                .definition = popup.entry.definition(),
                .book_title = book_title,
                .timestamp_s = ts,
            }) catch return;
            if (!sys.hw_services.sd_svc.isMounted()) return;
            const vbuf = sdramSlice(sdram_vocab_io_base, sdram_vocab_io_size);
            if (vbuf.len == 0) return;
            const txt = vs.formatAll(.tab, true, vbuf) catch return;
            sys.hw_services.rebindIoPtrs();
            _ = sys.hw_services.sd_svc.writeFileAtomic(board.sd_storage.dir_state, "VOCAB.TXT", txt) catch return;
            vs.dirty = false;
        }

        fn wifiIsOnline(raw: ?*anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            return sys.hw_services.last_wifi.connected;
        }

        fn wifiNowMs(raw: ?*anyopaque) u64 {
            const self: *Self = @ptrCast(@alignCast(raw orelse return 0));
            const sys = self.sys_ptr orelse return 0;
            return sys.hw_services.last_uptime_ms;
        }

        fn probeVelaModelOnSd(raw: ?*anyopaque, path: []const u8) ReaderMod.translate_bridge.ModelFileStatus {
            const self: *Self = @ptrCast(@alignCast(raw orelse return .{}));
            const sys = self.sys_ptr orelse return .{};
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return .{};
            sys.hw_services.rebindIoPtrs();
            var head: [64]u8 = undefined;
            const res = sys.hw_services.sd_svc.readFileHead(path, &head) catch return .{};
            return .{
                .exists = true,
                .size_bytes = res.size,
                .valid_vela_header = ReaderMod.translate_bridge.isValidVelaHeader(head[0..res.read]),
            };
        }

        fn syncTaskManager(self: *Self, sys: *Sys, uptime_ms: u64) void {
            const mmio = if (sys.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
            if (sys.board_handles != null) {
                _ = self.power_gov.sampleAgt0(mmio, false);
            }
            const active_id = if (sys.runtime.apps.activeApp()) |a| a.id else "launcher";
            const uptime_s: u32 = @truncate(uptime_ms / 1000);
            const dap_playing = sys.dap_app.inner.playback == .playing;

            const builtin_rows = [_]struct { id: []const u8, title: []const u8, ram_kib: u16, can_stop: bool }{
                .{ .id = "launcher", .title = "Home Launcher", .ram_kib = 44, .can_stop = false },
                .{ .id = "reader", .title = "E-Reader", .ram_kib = 148, .can_stop = true },
                .{ .id = "dap", .title = "Hi-Res DAP", .ram_kib = 96, .can_stop = true },
                .{ .id = "camera", .title = "Monochrome Camera", .ram_kib = 72, .can_stop = true },
                .{ .id = "settings", .title = "Settings", .ram_kib = 64, .can_stop = false },
                .{ .id = "files", .title = "File Explorer", .ram_kib = 48, .can_stop = true },
            };
            var tasks: [SettingsMod.task_manager.max_tasks]SettingsMod.TaskEntry = undefined;
            var count: usize = 0;
            for (builtin_rows) |row| {
                const st: SettingsMod.TaskAppState = if (std.mem.eql(u8, active_id, row.id))
                    .active
                else if (std.mem.eql(u8, row.id, "dap") and dap_playing)
                    .active
                else
                    .suspended;
                tasks[count] = SettingsMod.TaskEntry.init(row.id, row.title, .built_in, st, row.ram_kib, uptime_s, row.can_stop);
                count += 1;
            }
            for (self.app_registry.installedSlice()) |*inst| {
                if (count >= tasks.len) break;
                const st: SettingsMod.TaskAppState = if (std.mem.eql(u8, active_id, inst.appId())) .active else .stopped;
                const kib: u16 = @intCast(@min(512, (inst.code_size + inst.data_size + 1023) / 1024));
                tasks[count] = SettingsMod.TaskEntry.init(inst.appId(), inst.name(), .fwapp, st, kib, uptime_s, true);
                count += 1;
            }

            const rails_hw = if (sys.board_handles != null)
                board.power_governor.RailMask.readFromHardware(mmio)
            else
                board.power_governor.RailMask{};
            const rails_ui: SettingsMod.TaskRailMask = @bitCast(rails_hw.toU16());
            const hw = sys.last_telemetry;
            const audio_st: SettingsMod.TaskAudioDaemonState = if (!sys.audio_ipc_attached)
                .offline
            else if (dap_playing)
                .playing
            else if (sys.dap_app.inner.playback == .paused)
                .paused
            else
                .idle;

            const sd_mounted = sys.hw_services.attached and sys.hw_services.sd_svc.isMounted();
            const stats = if (sys.hw_services.attached) sys.hw_services.sd_svc.stats else board.sd_storage.StorageStats{};
            const sd_total_mib: ?u32 = if (sd_mounted and stats.stats_valid) stats.sd_total_mib else null;
            const sd_used_mib: ?u32 = if (sd_mounted and stats.stats_valid) stats.sd_total_mib -| stats.sd_free_mib else null;

            sys.settings_app.inner.updateTaskData(.{
                .tasks = tasks[0..count],
                .cpu0_active_pct = self.power_gov.cpu0ActivePct(),
                .cpu0_wfi_pct = self.power_gov.cpu0WfiPct(),
                .audio_state = audio_st,
                .power = .{
                    .soc_pct = hw.soc_pct,
                    .pack_mv = hw.pack_mv,
                    .current_ma = hw.current_ma,
                    .tte_min = hw.tte_min,
                    .charging = hw.isCharging(),
                    .profile = mapGovProfile(self.power_gov.profile, SettingsMod.TaskPowerProfile),
                    .charge_limit_80_pct = self.power_gov.charge_limit_80_pct,
                    .rails = rails_ui,
                },
                .memory = .{
                    .mram_app_a_total_bytes = board.linker_contract.mram_app_slot_a.size,
                    .sram_cpu0_total_bytes = board.linker_contract.sram_cpu0_os.size,
                    .dtcm_stack_total_bytes = board.linker_contract.cpu0_default_stack_size,
                    .sram_cpu1_total_bytes = board.linker_contract.sram_cpu1_audio.size,
                    .sdram_total_kib = board.memory_map.sdram.size_bytes / 1024,
                    .sd_present = sys.hw_services.attached and sys.hw_services.sd_hw.isCardInserted(),
                    .sd_mounted = sd_mounted,
                    .sd_used_mib = sd_used_mib,
                    .sd_total_mib = sd_total_mib,
                },
            });
            _ = FwOs;
        }
    };
}

test "hw_wavec_hooks SDRAM scratch map fits SDRAM_APP_ASSETS_CACHE without aliasing camera capture" {
    _ = rbook_opt;
    const cam = board.linker_contract.sdram_camera_capture;
    const assets = board.linker_contract.sdram_app_assets_cache;
    try std.testing.expect(sdram_cbz_io_base >= cam.base + cam.size);
    try std.testing.expect(sdram_cbz_io_base >= assets.base);
    try std.testing.expect(sdram_wavec_end <= assets.base + assets.size);
    try std.testing.expectEqual(@as(usize, 0), sdram_cjk_atlas_base % 16);
}

test "Cpu0LoopPacer skips sub-ms idle ticks, accumulates real ms, and serves immediate work with dt=0" {
    var pacer: Cpu0LoopPacer = .{};

    // Sub-ms idle spins must never fabricate synthetic dt=1.
    for (0..32) |_| {
        pacer.accumulate(0);
        try std.testing.expectEqual(@as(?u32, null), pacer.takeStepDt(false));
    }

    // Immediate input/render work mid-ms runs immediately with dt=0 (zero latency, zero time skew).
    try std.testing.expectEqual(@as(?u32, 0), pacer.takeStepDt(true));

    // Real elapsed ms accumulates cleanly across pre/post/sleep samples.
    pacer.accumulate(3);
    pacer.accumulate(7);
    try std.testing.expectEqual(@as(?u32, 10), pacer.takeStepDt(false));
    try std.testing.expectEqual(@as(?u32, null), pacer.takeStepDt(false));

    // Telemetry triggers on elapsed period, 16-tick boundary, or thermal change.
    try std.testing.expect(!pacer.pollTelemetryDue(10, 1, true, false));
    try std.testing.expect(pacer.pollTelemetryDue(6, 2, true, false));
    try std.testing.expect(!pacer.pollTelemetryDue(1, 3, true, false));
    try std.testing.expect(pacer.pollTelemetryDue(0, 3, false, true));
}

test "runPowerGovernorStep sleeps every quiescent idle pass (no 31/32 busy-spin) and enters LPSCR Standby safely" {
    const MockPowerHw = struct {
        port_in: [16]u32 = @splat(0xFFFF),
        port_out: [16]u32 = @splat(0),
        scr: u32 = 0,
        sbycr: u8 = 0,
        dpsbycr: u8 = board.power_modes.dpsbycr_reset_val,
        lpscr: u8 = 0,
        prcr: u16 = board.power_modes.prcr_lock_all,
        wupen0: u32 = 0,
        wupen1: u32 = 0,
        dslpwupirqen: [3]u32 = @splat(0),
        mstp: [board.power_modes.mstp_reg_count]u32 = .{ 0xFFFF_FF00, 0, 0, 0, 0 },
        sdrfen: u8 = board.sdram_ospi_init.sdramc.kick,
        sdself: u8 = 0,
        sdsr: u8 = 0,
        sdram_ack_self_refresh: bool = true,
        cpu1_magic_ack: u32 = 0,
        cpu1_ready: u16 = 0,
        agt_cnt: u16 = 32_767,
        wfi_agt_step: u16 = 328, // ~10 ms @ 32.768 kHz LOCO

        wait_calls: u32 = 0,
        seen_lpscr_at_wait: u8 = 0,
        seen_scr_at_wait: u32 = 0,
        seen_sdself_at_wait: u8 = 0,
        seen_mstpd_at_wait: u32 = 0,
        seen_wupen1_at_wait: u32 = 0,

        var active_inst: ?*@This() = null;

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{
                .ptr = self,
                .read8Fn = r8,
                .write8Fn = w8,
                .read16Fn = r16,
                .write16Fn = w16,
                .read32Fn = r32,
                .write32Fn = w32,
                .barrierFn = bar,
            };
        }

        fn setPinHigh(self: *@This(), sig: board.gpio.Signal, high: bool) void {
            const bit = @as(u32, 1) << sig.port.pin;
            if (high) {
                self.port_in[sig.port.bank] |= bit;
            } else {
                self.port_in[sig.port.bank] &= ~bit;
            }
        }

        fn waitHook() void {
            const s = active_inst orelse return;
            s.wait_calls += 1;
            s.seen_lpscr_at_wait = s.lpscr;
            s.seen_scr_at_wait = s.scr;
            s.seen_sdself_at_wait = s.sdself;
            s.seen_mstpd_at_wait = s.mstp[3];
            s.seen_wupen1_at_wait = s.wupen1;
            // Advance AGT0 down-counter to simulate real sleep time while CPU0 is halted.
            if (s.agt_cnt >= s.wfi_agt_step) {
                s.agt_cnt -= s.wfi_agt_step;
            } else {
                s.agt_cnt = @intCast(32_768 - (s.wfi_agt_step - s.agt_cnt));
            }
        }

        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const sysc = board.power_modes.sysc_base;
            const sd = board.sdram_ospi_init.sdramc.base;
            if (addr == sysc + board.power_modes.off_sbycr) return s.sbycr;
            if (addr == sysc + board.power_modes.off_dpsbycr) return s.dpsbycr;
            if (addr == sysc + board.power_modes.off_lpscr) return s.lpscr;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdrfen) return s.sdrfen;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdself) return s.sdself;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdsr) return s.sdsr;
            return 0;
        }

        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const sysc = board.power_modes.sysc_base;
            const sd = board.sdram_ospi_init.sdramc.base;
            const unlocked = (s.prcr == board.power_modes.prcr_unlock_lpm);
            if (addr == sysc + board.power_modes.off_sbycr and unlocked) s.sbycr = val;
            if (addr == sysc + board.power_modes.off_dpsbycr and unlocked) s.dpsbycr = val;
            if (addr == sysc + board.power_modes.off_lpscr and unlocked) s.lpscr = val;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdrfen) s.sdrfen = val;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdself) {
                s.sdself = val;
                if (s.sdram_ack_self_refresh) {
                    s.sdsr = if ((val & 1) != 0) 0x10 else 0x00;
                }
            }
        }

        fn r16(ptr: *anyopaque, addr: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (board.hal_mmio.timers.agtBase(0)) |agt_base| {
                if (addr == agt_base + board.hal_mmio.timers.off_agt) return s.agt_cnt;
            }
            if (addr == board.power_modes.sysc_base + board.power_modes.off_prcr) return s.prcr;
            return 0;
        }

        fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == board.power_modes.sysc_base + board.power_modes.off_prcr) s.prcr = val;
        }

        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == board.power_modes.scb_scr_addr) return s.scr;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen0) return s.wupen0;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen1) return s.wupen1;
            const mb = board.ipc_layout.mailbox_header.base;
            if (addr == mb + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_magic_ack")) return s.cpu1_magic_ack;
            if (addr == mb + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_ready")) return s.cpu1_ready;
            if (addr >= board.power_modes.mstp_base and addr < board.power_modes.mstp_base + board.power_modes.mstp_reg_count * 4) {
                return s.mstp[(addr - board.power_modes.mstp_base) / 4];
            }
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                return if (off == board.hal_mmio.port_io.off_pcntr2) s.port_in[bank] else s.port_out[bank];
            }
            return 0;
        }

        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == board.power_modes.scb_scr_addr) s.scr = val;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen0) s.wupen0 = val;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen1) s.wupen1 = val;
            for (board.power_modes.off_dslpwupirqen, 0..) |off, i| {
                if (addr == board.power_modes.icu_base + off) s.dslpwupirqen[i] = val;
            }
            if (addr >= board.power_modes.mstp_base and addr < board.power_modes.mstp_base + board.power_modes.mstp_reg_count * 4) {
                s.mstp[(addr - board.power_modes.mstp_base) / 4] = val;
            }
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                }
            }
        }

        fn bar(_: *anyopaque) void {}
    };

    var hw: MockPowerHw = .{};
    MockPowerHw.active_inst = &hw;
    defer MockPowerHw.active_inst = null;

    var gov = board.power_governor.PowerGovernor.init();
    var btn_start: u64 = 0;
    var btn_was: bool = false;

    // 1. Prime idle_ms past balanced wfi_idle_threshold_ms (50 ms), then verify ALL 32/32
    //    quiescent idle passes enter WFI (proving the old 31/32 busy-spin throttle is gone).
    const idle_snap: board.power_governor.ActivitySnapshot = .{ .user_idle_ms = 100 };
    var uptime: u64 = 1000;
    for (0..32) |_| {
        const res = runPowerGovernorStep(
            &gov,
            hw.bus(),
            idle_snap,
            10,
            uptime,
            false,
            false,
            &btn_start,
            &btn_was,
            MockPowerHw.waitHook,
        );
        try std.testing.expect(res.entered_wfi);
        try std.testing.expect(!res.entered_standby);
        try std.testing.expect(res.slept_ms >= 9);
        try std.testing.expectEqual(@as(u8, 0), hw.seen_lpscr_at_wait);
        try std.testing.expectEqual(@as(u32, 0), hw.seen_scr_at_wait & board.power_modes.scr_sleepdeep);
        uptime += 10;
    }
    try std.testing.expectEqual(@as(u32, 32), hw.wait_calls);

    // Input or active EPD refresh suppresses WFI immediately.
    const busy_res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        .{ .user_idle_ms = 100, .epd_refresh_active = true },
        10,
        uptime,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(!busy_res.entered_wfi and !busy_res.entered_standby);
    try std.testing.expectEqual(@as(u32, 32), hw.wait_calls);

    // 2. Closing Hall cover with audio inactive + CPU1 quiesced enters real RA8P1 LPSCR Software Standby
    //    keeping AGT0 running, and cleanly restores LPSCR/SCR/SDRAM/MSTPCR on wake.
    hw.setPinHigh(board.gpio.buttons.cover_int_n, false); // active-LOW cover closed
    const sby_res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(sby_res.entered_standby);
    try std.testing.expectEqual(board.power_governor.SleepAction.enter_standby, sby_res.sleep_action);
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_sw_standby, hw.seen_lpscr_at_wait);
    try std.testing.expect((hw.seen_scr_at_wait & board.power_modes.scr_sleepdeep) != 0);
    try std.testing.expectEqual(@as(u8, 1), hw.seen_sdself_at_wait);
    try std.testing.expectEqual(@as(u32, 0), hw.seen_mstpd_at_wait & board.hal_mmio.mstp.mstpcrd_agt0);
    try std.testing.expect(hw.seen_wupen1_at_wait != 0);
    // Verify post-wake hardware restore.
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_normal, hw.lpscr);
    try std.testing.expectEqual(@as(u32, 0), hw.scr & board.power_modes.scr_sleepdeep);
    try std.testing.expectEqual(@as(u8, 0), hw.sdself);
    try std.testing.expectEqual(board.sdram_ospi_init.sdramc.kick, hw.sdrfen);

    // 3. Opening Hall cover wakes cleanly without immediately re-entering WFI/Standby.
    hw.setPinHigh(board.gpio.buttons.cover_int_n, true);
    const calls_before_wake = hw.wait_calls;
    const wake_res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime + 10,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expectEqual(board.power_governor.SleepAction.wake, wake_res.sleep_action);
    try std.testing.expect(!wake_res.entered_wfi and !wake_res.entered_standby);
    try std.testing.expectEqual(calls_before_wake, hw.wait_calls);

    // 4. Standby safety fallback: when CPU1 is active (not quiesced), fall back to Sleep WFI without touching LPSCR.
    hw.cpu1_magic_ack = board.ipc_layout.mailbox_magic;
    hw.cpu1_ready = 1;
    hw.setPinHigh(board.gpio.buttons.cover_int_n, false);
    const cpu1_fb = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime + 20,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(cpu1_fb.entered_wfi and !cpu1_fb.entered_standby);
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_normal, hw.seen_lpscr_at_wait);

    // 5. Standby safety fallback: when SDRAM self-refresh is unimplemented (SDSR stays 0),
    //    restore SDSELF=0/SDRFEN=kick cleanly and fall back to Sleep WFI.
    hw.cpu1_ready = 0;
    hw.sdram_ack_self_refresh = false;
    const sd_fb = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime + 30,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(sd_fb.entered_wfi and !sd_fb.entered_standby);
    try std.testing.expectEqual(@as(u8, 0), hw.sdself);
    try std.testing.expectEqual(board.sdram_ospi_init.sdramc.kick, hw.sdrfen);
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_normal, hw.lpscr);
}
