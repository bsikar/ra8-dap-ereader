// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Modular Wave C runtime wiring for `src/main.zig` (zero heap, zero `std.fmt`):
//! - Files Explorer (`SdFileOpsBackend` + `OpenFileHook` routing books/audio/images/.fwapp)
//! - `.fwapp` v3 Ed25519 App Installer/Manager (`board.app_installer` + `/STATE/APPS.BIN` + Launcher)
//! - Task Manager & Power Governor (`board.power_governor` + `BQ25798` 8200 mV `I2Cw` + rails + AGT0)
//! - Reader SD Dictionary (`SdDict`), standard `.TTF` CJK fallback font (`ui_gfx.FallbackFont`), CBZ manga decoder
//!   SDRAM scratch (`cbz_decoder`), and `TranslateBridge` (`ModelProbeHook` + `wifi_http_client`)
//! - Launcher QuickShade long-press `OpenSettingsSectionHook` -> Settings/DAP deep-linking.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const in_place_init = @import("in_place_init.zig");
const media = @import("hw_media_hooks.zig");
const power_tasks = @import("hw_power_tasks.zig");
const sys_hooks = @import("hw_sys_hooks.zig");
const rbook_opt = @import("hw_rbook_opt.zig");
const camera_hw_capture = @import("apps/camera/hw_capture.zig");

pub const Cpu0LoopPacer = power_tasks.Cpu0LoopPacer;
pub const PowerStepResult = power_tasks.PowerStepResult;
pub const buildActivitySnapshot = power_tasks.buildActivitySnapshot;
pub const runPowerGovernorStep = power_tasks.runPowerGovernorStep;
pub const syncTaskManager = power_tasks.syncTaskManager;

const assets_cache = board.linker_contract.sdram_app_assets_cache;

/// Non-aliasing SDRAM windows in `SDRAM_APP_ASSETS_CACHE` (after `hw_media_hooks` scratch).
pub const sdram_cbz_io_base: usize = media.sdram_media_scratch_end;
pub const sdram_cbz_io_size: usize = 512 * 1024;
pub const sdram_cbz_gray8_base: usize = sdram_cbz_io_base + sdram_cbz_io_size;
pub const sdram_cbz_gray8_size: usize = 2 * 1024 * 1024;
pub const sdram_cbz_decode_base: usize = sdram_cbz_gray8_base + sdram_cbz_gray8_size;
pub const sdram_cbz_decode_size: usize = 1024 * 1024;
pub const sdram_dict_pack_base: usize = sdram_cbz_decode_base + sdram_cbz_decode_size;
pub const sdram_dict_pack_size: usize = 128 * 1024;
pub const sdram_cjk_font_base: usize = sdram_dict_pack_base + sdram_dict_pack_size;
pub const sdram_cjk_font_size: usize = 9 * 1024 * 1024;
pub const sdram_glyph_cache_base: usize = sdram_cjk_font_base + sdram_cjk_font_size;
pub const sdram_glyph_cache_size: usize = ui_gfx.sdram_glyph_cache_recommended_bytes;
pub const sdram_fwapp_scratch_base: usize = sdram_glyph_cache_base + sdram_glyph_cache_size;
pub const sdram_fwapp_scratch_size: usize = 512 * 1024;
pub const sdram_vocab_store_base: usize = sdram_fwapp_scratch_base + sdram_fwapp_scratch_size;
pub const sdram_vocab_store_size: usize = 128 * 1024;
pub const sdram_vocab_io_base: usize = sdram_vocab_store_base + sdram_vocab_store_size;
pub const sdram_vocab_io_size: usize = 64 * 1024;
pub const sdram_translate_asset_base: usize = sdram_vocab_io_base + sdram_vocab_io_size;
pub const sdram_translate_asset_size: usize = 4 * 1024 * 1024;
pub const sdram_translate_work_base: usize = sdram_translate_asset_base + sdram_translate_asset_size;
pub const sdram_translate_work_size: usize = 2 * 1024 * 1024;
pub const sdram_wavec_end: usize = sdram_translate_work_base + sdram_translate_work_size;

comptime {
    if (sdram_wavec_end > assets_cache.base + assets_cache.size)
        @compileError("Wave C SDRAM scratch overflows SDRAM_APP_ASSETS_CACHE");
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
        error.PayloadDigestMismatch => HookErr.PayloadDigestMismatch,
        error.BudgetExceeded => HookErr.BudgetExceeded,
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
        trusted_keystore: board.app_installer.TrustedKeystore = board.app_installer.TrustedKeystore.initWithReleaseKey(),
        fwapp_slot: board.app_installer.runner.Adapter(FwOs) = .{},
        power_gov: board.power_governor.PowerGovernor = board.power_governor.PowerGovernor.init(),
        ota_updater: board.ota_updater.OtaUpdater = .{},

        dict: ReaderMod.SdDict = ReaderMod.SdDict.init(),
        stream_dict_path_buf: [64]u8 = @splat(0),
        stream_dict_path_len: u8 = 0,
        dict_slice_src: ReaderMod.sd_dict.SliceChunkSource = .{ .data = &.{} },
        dict_mounted: bool = false,

        fallback_font: ui_gfx.FallbackFont = ui_gfx.FallbackFont.init(),
        cjk_mounted: bool = false,

        wifi_adapter: WifiByteAdapter = .{ .inner = .{ .ptr = undefined, .writeFn = dummyWrite, .readFn = dummyRead } },
        http_client: board.wifi_http_client.HttpClient = board.wifi_http_client.HttpClient.init(null, .{}),
        translate_bridge: ReaderMod.TranslateBridge = ReaderMod.TranslateBridge.init(
            .{ .ctx = null, .probe_file = noopProbeModel },
            .{ .ctx = null, .is_online = noopIsOnline, .post_json = noopPostJson },
        ),
        local_translate_runner: ReaderMod.LocalTranslateRunner = .{},

        apps_state_buf: [board.app_installer.STATE_WIRE_SIZE]u8 = @splat(0),
        sd_was_mounted: bool = false,
        bq_vreg_writes: u32 = 0,
        apps_state_loaded: bool = false,
        power_state_loaded: bool = false,
        power_btn_press_start_ms: u64 = 0,
        power_btn_was_pressed: bool = false,
        standby_entries: u32 = 0,
        wfi_entries: u32 = 0,
        wifi_monotonic_ms: u64 = 0,
        last_pressure_dispatch_ms: u64 = 0,
        pressure_dispatches: u32 = 0,
        files_mutations: u32 = 0,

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
            self.trusted_keystore.resetToReleaseKey();
            self.fwapp_slot.runtime.reset();
            self.power_gov.resetInPlace();
            self.sd_was_mounted = false;

            sys.launcher_app.inner.attachOpenSettingsSectionHook(.{
                .ctx = @ptrCast(self),
                .open_section_fn = onQuickShadeOpenSection,
            });
            sys.launcher_app.inner.attachAudioPlayPauseHook(.{
                .ctx = @ptrCast(self),
                .toggle_play_pause_fn = onLauncherPlayPause,
            });
            sys.launcher_app.inner.attachAudioRouteHook(.{
                .ctx = @ptrCast(self),
                .on_route_changed_fn = onQuickShadeAudioRoute,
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
                .set_allow_dev = appSetAllowDev,
                .set_permissions = appSetPermissions,
            });
            sys.settings_app.inner.attachOtaControlHook(sys_hooks.OtaBridge(Self, SettingsMod).hook(self));
            sys.settings_app.inner.attachTaskControlHook(.{
                .ctx = @ptrCast(self),
                .switch_app = taskSwitchApp,
                .suspend_app = taskSuspendApp,
                .stop_app = taskStopApp,
                .set_profile = taskSetProfile,
                .set_charge_limit = taskSetChargeLimit,
                .sleep_unused_rails = taskSleepUnusedRails,
            });

            sys.reader_app.ctrl.delete_file_hook = .{ .ctx = @ptrCast(self), .delete_fn = onReaderDeleteFile };
            sys.reader_app.ctrl.vocab_store_ptr = vocabStorePtr();
            if (builtin.os.tag == .freestanding) {
                _ = ui_gfx.bindGlyphCacheSdram(sdramSlice(sdram_glyph_cache_base, sdram_glyph_cache_size));
            }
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
            self.local_translate_runner = .{};
            self.local_translate_runner.setFileHook(.{ .ctx = @ptrCast(self), .read_file = readTranslateAssetOnSd });
            if (builtin.os.tag == .freestanding) {
                self.local_translate_runner.setBuffers(.{
                    .asset_scratch = sdramSlice(sdram_translate_asset_base, sdram_translate_asset_size),
                    .work_scratch = sdramSlice(sdram_translate_work_base, sdram_translate_work_size),
                });
            }
            self.translate_bridge.setModelProbe(.{ .ctx = @ptrCast(self), .probe_file = probeVelaModelOnSd });
            self.translate_bridge.setLocalRunner(self.local_translate_runner.asNpuBackend());
            self.translate_bridge.setHttpHook(TranslateHttpAdapter.hook(&self.http_client));
            sys.reader_app.attachTranslateBackend(self.translate_bridge.asNpuBackend());
            if (vocabStorePtr()) |vs| {
                vs.count = 0;
                vs.dirty = false;
            }
            sys.reader_app.vocab_ctx = @ptrCast(self);
            sys.reader_app.on_vocab_save = onReaderVocabSave;

            camera_hw_capture.CameraHwBridge(Sys).attach(sys);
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

        fn onFilesMutated(raw: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            const sys = self.sys_ptr orelse return;
            if (!sys.hw_services.attached) return;
            sys.hw_services.rebindIoPtrs();
            sys.hw_services.sd_svc.onExternalMutation();
            sys.hw_services.refreshLowStorageWarning();
            sys.hw_services.pushStorageToApps(&sys.runtime, &sys.settings_app.inner, &sys.camera_app.inner);
            self.files_mutations +|= 1;
        }

        fn onSdMounted(self: *Self, sys: *Sys) void {
            sys.hw_services.rebindIoPtrs();
            // CRITICAL (SF-01): bind Files Explorer through SdStorageService's write-back cache,
            // NEVER raw `sd_hw`, and refresh stats/free-space caches on every Files mutation.
            self.files_backend.bind(&sys.hw_services.sd_svc.vol, sys.hw_services.sd_svc.cachedBlockIo());
            self.files_backend.setMutationCallback(@ptrCast(self), onFilesMutated);
            sys.files_app.inner.attachFsBackend(self.files_backend.hook());

            if (vocabStorePtr()) |vs| {
                const vbuf = sdramSlice(sdram_vocab_io_base, sdram_vocab_io_size);
                if (vbuf.len > 0) {
                    if (sys.hw_services.sd_svc.readFile(ReaderMod.vocab_builder.default_state_path, vbuf)) |vn| {
                        _ = vs.parseText(vbuf[0..vn], null);
                    } else |_| {}
                }
            }
            self.reloadTrustedKeystore(sys);
            // Restore /STATE/APPS.BIN in-place (zero multi-KiB stack copy) and register tiles into Launcher.
            if (sys.hw_services.sd_svc.readFile(board.app_installer.state_file_path, &self.apps_state_buf)) |n| {
                if (self.app_registry.decodeStateInto(self.apps_state_buf[0..n])) |_| {
                    self.apps_state_loaded = true;
                    sys.settings_app.inner.apps.allow_dev_packages = self.app_registry.allow_dev_packages;
                    for (self.app_registry.installedSlice()) |*inst| {
                        registerInLauncher(sys, inst);
                    }
                    if (self.app_registry.installedSlice().len > 0) {
                        _ = self.mountFwappInOs(sys, &self.app_registry.installedSlice()[0], null);
                    }
                } else |_| {}
            } else |_| {}

            // Restore power section from unified /STATE/DEVICE.JSN into PowerGovernor.
            if (sys.hw_services.device_state.has_power) {
                if (board.power_governor.PowerGovernor.fromDeviceStateRecord(sys.hw_services.device_state.power)) |st| {
                    self.power_gov.applyPersistedState(st);
                    self.power_state_loaded = true;
                } else |_| {}
            }

            // Streaming SD offline dictionary (/DICTS/*.RDIC, no 512 KiB cap) + 19 MiB Pan-CJK .TTC/.TTF font mount.
            if (builtin.os.tag == .freestanding) {
                const dict_candidates = [_][]const u8{ ReaderMod.sd_dict.default_dict_path, "/DICTS/JA.RDIC" };
                for (dict_candidates) |dp| {
                    if (sys.hw_services.sd_svc.statFileSize(dp)) |dsz| {
                        if (dsz > 0) {
                            const pl = @min(dp.len, self.stream_dict_path_buf.len);
                            @memcpy(self.stream_dict_path_buf[0..pl], dp[0..pl]);
                            self.stream_dict_path_len = @intCast(pl);
                            if (streamDictSlotPtr()) |slot| {
                                slot.* = ReaderMod.sd_dict.StreamingRdicSlot.init();
                                const rhook = ReaderMod.sd_dict.ReadRangeHook{ .ctx = @ptrCast(self), .read_range = readStreamDictRange };
                                if (slot.openStreaming(rhook, dsz, dp)) |_| {
                                    sys.reader_app.attachDictBackend(slot.dict.asDictBackend());
                                    self.dict_mounted = true;
                                    break;
                                } else |_| {}
                            }
                        }
                    } else |_| {}
                }
                const cjk_buf = sdramSlice(sdram_cjk_font_base, sdram_cjk_font_size);
                const font_paths = [_][]const u8{
                    ui_gfx.ttf_fallback.default_cjk_mincho_path,
                    ui_gfx.ttf_fallback.default_cjk_gothic_path,
                    ui_gfx.ttf_fallback.default_sd_path,
                };
                var font_len: ?usize = null;
                for (font_paths) |fp| {
                    font_len = sys.hw_services.sd_svc.readFile(fp, cjk_buf) catch null;
                    if (font_len != null) break;
                }
                if (font_len == null) {
                    const items = sys.hw_services.sd_svc.listDir(ui_gfx.ttf_fallback.default_sd_dir, &sys.hw_services.dir_entries_scratch) catch &.{};
                    for (items) |*it| {
                        if (it.is_dir) continue;
                        const nm = it.name();
                        if (!ui_gfx.ttf_fallback.isSupportedFontFilename(nm)) continue;
                        var pbuf: [64]u8 = undefined;
                        const full = media.joinDirAndFile(&pbuf, ui_gfx.ttf_fallback.default_sd_dir, nm) orelse continue;
                        font_len = sys.hw_services.sd_svc.readFile(full, cjk_buf) catch null;
                        if (font_len != null) break;
                    }
                }
                if (font_len) |cn| {
                    if (self.fallback_font.mountPreferredCjk(cjk_buf[0..cn], .jp)) |_| {
                        ReaderMod.ReaderApp.attachFallbackFont(&self.fallback_font);
                        ui_gfx.attachCjkMinchoFont(&self.fallback_font);
                        self.cjk_mounted = true;
                    } else |_| {}
                }
            }
        }

        fn onSdUnmounted(self: *Self, sys: *Sys) void {
            self.files_backend.setMutationCallback(null, null);
            self.files_backend.unbind();
            self.rbook_host.invalidatePageCache();
            if (self.dict_mounted) {
                self.dict.close();
                sys.reader_app.attachDictBackend(null);
                self.dict_mounted = false;
            }
            if (self.cjk_mounted) {
                ui_gfx.detachFallbackFont();
                self.fallback_font.unmount();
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

        fn saveAppsState(self: *Self, sys: *Sys) bool {
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return false;
            sys.hw_services.rebindIoPtrs();
            self.app_registry.encodeState(&self.apps_state_buf);
            _ = sys.hw_services.sd_svc.writeFileAtomic(board.sd_storage.dir_state, "APPS.BIN", &self.apps_state_buf) catch |err| {
                sys.hw_services.recordStorageWriteFailure(err);
                return false;
            };
            sys.hw_services.refreshLowStorageWarning();
            return true;
        }

        fn savePowerState(self: *Self, sys: *Sys) void {
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return;
            sys.hw_services.device_state.power = self.power_gov.toDeviceStateRecord();
            sys.hw_services.device_state.has_power = true;
            _ = sys.hw_services.persistDeviceState();
        }

        fn onLauncherPlayPause(raw: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            const sys = self.sys_ptr orelse return;
            sys.dap_app.inner.handleAction(.toggle_play_pause);
        }

        fn onQuickShadeAudioRoute(raw: ?*anyopaque, route: LauncherMod.quick_shade.AudioRoute) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            const sys = self.sys_ptr orelse return;
            const RouteT = @TypeOf(sys.dap_app.inner.out_ctrl.route);
            const mapped: RouteT = switch (route) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bluetooth => .bluetooth,
                .usb_dac => .usb_dac,
            };
            sys.dap_app.inner.handleAction(.{ .select_output_route = mapped });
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
                    if (sys.dap_app.inner.file_path_open_fn != null) {
                        sys.dap_app.inner.handleAction(.{ .play_file_path = path });
                    } else {
                        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
                        const base = if (slash) |idx| path[idx + 1 ..] else path;
                        const tid = media.deterministicTrackId(base);
                        sys.dap_app.inner.handleAction(.{ .play_track_id = tid });
                    }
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
                        sys.settings_app.inner.apps.openPackageReviewByPath(path, 0);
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

        noinline fn reloadTrustedKeystore(self: *Self, sys: *Sys) void {
            self.trusted_keystore.resetToReleaseKey();
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return;
            sys.hw_services.rebindIoPtrs();
            var key_buf: [512]u8 = undefined;
            if (sys.hw_services.sd_svc.readFile(board.app_installer.trusted_keys_path, &key_buf)) |kn| {
                _ = self.trusted_keystore.loadFromBytes(key_buf[0..kn]);
            } else |_| {}
        }

        fn currentTrustMode(self: *const Self, allow_dev: bool) board.app_installer.TrustMode {
            return .{
                .allow_dev_packages = allow_dev,
                .trusted_pubkey = self.trusted_keystore.primaryKey(),
                .extra_pubkeys = self.trusted_keystore.keysSlice(),
            };
        }

        fn mountFwappInOs(self: *Self, sys: *Sys, inst: *const board.app_installer.InstalledApp, pkg_bytes_opt: ?[]const u8) bool {
            const mmio_opt: ?board.hal_mmio.MmioBus = if (sys.hw_services.attached) sys.hw_services.mmio else null;
            if (pkg_bytes_opt) |bytes| {
                const tm = self.currentTrustMode(inst.signature_status == .dev_unsigned or self.app_registry.allow_dev_packages);
                self.fwapp_slot.runtime.loadVerifiedPackage(inst, bytes, tm, mmio_opt) catch return false;
            } else {
                self.fwapp_slot.runtime.stageFromInstalled(inst) catch return false;
            }
            sys.runtime.unmountFwapp();
            _ = sys.runtime.mountFwapp(self.fwapp_slot.asApp(), self.fwapp_slot.slotInfo()) catch return false;
            return true;
        }

        /// Prepare an installed `.fwapp` for execution before `sys.runtime.launchApp(app_id)`.
        pub fn prepareFwappLaunch(self: *Self, sys: *Sys, app_id: []const u8) bool {
            const inst = self.app_registry.findById(app_id) orelse return false;
            var host_buf: [if (builtin.os.tag == .freestanding) 0 else 4096]u8 = undefined;
            const src_path = inst.sourcePath();
            const pkg_bytes: ?[]const u8 = if (src_path.len > 0)
                (readPackageBytes(sys, src_path, &host_buf) catch null)
            else
                null;
            return self.mountFwappInOs(sys, inst, pkg_bytes);
        }

        fn appInspectPackage(
            raw: ?*anyopaque,
            path: []const u8,
            allow_dev: bool,
            out: *SettingsMod.PackageReview,
        ) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NoSdCard));
            const sys = self.sys_ptr orelse return AppErr.NoSdCard;
            self.reloadTrustedKeystore(sys);
            var host_buf: [if (builtin.os.tag == .freestanding) 0 else 4096]u8 = undefined;
            const bytes = try readPackageBytes(sys, path, &host_buf);
            const info = board.app_installer.parseAndValidate(bytes, self.currentTrustMode(allow_dev)) catch |err|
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
            if (info.has_icon and info.icon_length >= 64 and info.icon_offset + 64 <= bytes.len) {
                out.has_icon = true;
                @memcpy(&out.icon_2bpp, bytes[info.icon_offset .. info.icon_offset + 64]);
            }
        }

        fn appSetAllowDev(raw: ?*anyopaque, allow: bool) void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return));
            const sys = self.sys_ptr orelse return;
            self.app_registry.allow_dev_packages = allow;
            _ = self.saveAppsState(sys);
        }

        fn appSetPermissions(raw: ?*anyopaque, app_id: []const u8, perms: u64) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NotFound));
            const sys = self.sys_ptr orelse return AppErr.NotFound;
            self.app_registry.setPermissions(app_id, perms) catch |err| return mapInstallErr(err, AppErr);
            _ = self.saveAppsState(sys);
        }

        fn appInstallPackage(
            raw: ?*anyopaque,
            path: []const u8,
            allow_dev: bool,
            out: *SettingsMod.InstalledUserApp,
        ) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NoSdCard));
            const sys = self.sys_ptr orelse return AppErr.NoSdCard;
            self.reloadTrustedKeystore(sys);
            var host_buf: [if (builtin.os.tag == .freestanding) 0 else 4096]u8 = undefined;
            const bytes = try readPackageBytes(sys, path, &host_buf);
            const inst = self.app_registry.installPackageFromPath(bytes, self.currentTrustMode(allow_dev), path) catch |err|
                return mapInstallErr(err, AppErr);
            if (!self.saveAppsState(sys)) {
                self.app_registry.uninstallById(inst.appId()) catch {};
                return AppErr.InstallFailed;
            }
            registerInLauncher(sys, inst);
            _ = self.mountFwappInOs(sys, inst, bytes);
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
            var pkg_path_buf: [128]u8 = @splat(0);
            var pkg_path_len: usize = 0;
            for (self.app_registry.installedSlice()) |*inst| {
                if (std.mem.eql(u8, inst.appId(), app_id)) {
                    const pth = inst.sourcePath();
                    const n = @min(pth.len, pkg_path_buf.len);
                    @memcpy(pkg_path_buf[0..n], pth[0..n]);
                    pkg_path_len = n;
                    break;
                }
            }
            self.app_registry.uninstallById(app_id) catch |err| return mapInstallErr(err, AppErr);
            if (std.mem.eql(u8, self.fwapp_slot.runtime.appId(), app_id)) {
                sys.runtime.unmountFwapp();
                self.fwapp_slot.runtime.reset();
            }
            if (pkg_path_len > 0 and sys.hw_services.attached and sys.hw_services.sd_svc.isMounted()) {
                sys.hw_services.rebindIoPtrs();
                _ = sys.hw_services.sd_svc.deleteFile(pkg_path_buf[0..pkg_path_len]) catch {};
            }
            sys.launcher_app.inner.handleAction(.{ .unregister_fwapp = app_id });
            if (!self.saveAppsState(sys)) {
                return AppErr.UninstallFailed;
            }
            sys.hw_services.pushStorageToApps(&sys.runtime, &sys.settings_app.inner, &sys.camera_app.inner);
        }

        fn appLaunchApp(raw: ?*anyopaque, app_id: []const u8) AppErr!void {
            const self: *Self = @ptrCast(@alignCast(raw orelse return AppErr.NotFound));
            const sys = self.sys_ptr orelse return AppErr.NotFound;
            if (self.app_registry.findById(app_id) != null) {
                if (!self.prepareFwappLaunch(sys, app_id)) return AppErr.LaunchFailed;
            }
            sys.runtime.launchApp(app_id) catch return AppErr.NotFound;
        }

        fn taskSwitchApp(raw: *anyopaque, app_id: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            sys.runtime.launchApp(app_id) catch return false;
            return true;
        }

        fn taskSuspendApp(raw: *anyopaque, app_id: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            if (std.mem.eql(u8, app_id, "reader")) {
                _ = sys.hw_services.flushDeviceStateIfDirty(true);
                self.rbook_host.invalidatePageCache();
            }
            const was_active = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, app_id) else false;
            var ctx = sys.runtime.makeContext();
            sys.runtime.apps.suspendApp(app_id, &ctx, &sys.runtime.bus) catch {
                if (was_active) {
                    sys.runtime.goHome() catch return false;
                    return true;
                }
                return false;
            };
            if (was_active) {
                sys.runtime.goHome() catch {};
            }
            return true;
        }

        fn taskStopApp(raw: *anyopaque, app_id: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            const was_active = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, app_id) else false;
            if (std.mem.eql(u8, app_id, "dap")) {
                if (sys.dap_app.inner.playback == .playing) sys.dap_app.inner.handleAction(.toggle_play_pause);
                sys.dap_app.inner.playback = .stopped;
                sys.runtime.services.audio.stop() catch {};
                var ctx = sys.runtime.makeContext();
                sys.runtime.apps.suspendApp("dap", &ctx, &sys.runtime.bus) catch {};
                if (was_active) sys.runtime.goHome() catch {};
                return true;
            }
            if (std.mem.eql(u8, app_id, "camera")) {
                sys.camera_app.inner.handleAction(.exit_camera);
                var ctx = sys.runtime.makeContext();
                sys.runtime.apps.suspendApp("camera", &ctx, &sys.runtime.bus) catch {};
                if (was_active) sys.runtime.goHome() catch {};
                return true;
            }
            if (std.mem.eql(u8, app_id, "reader")) {
                _ = sys.hw_services.flushDeviceStateIfDirty(true);
                sys.reader_app.pdf_pages.close();
                sys.reader_app.cbz_pages.bumpGeneration();
                self.rbook_host.invalidatePageCache();
                if (self.cjk_mounted) {
                    ui_gfx.detachFallbackFont();
                    self.fallback_font.unmount();
                    self.cjk_mounted = false;
                }
                if (self.dict_mounted) {
                    self.dict.close();
                    sys.reader_app.attachDictBackend(null);
                    self.dict_mounted = false;
                }
                var ctx = sys.runtime.makeContext();
                sys.runtime.apps.suspendApp("reader", &ctx, &sys.runtime.bus) catch {};
                if (was_active) sys.runtime.goHome() catch {};
                return true;
            }
            if (std.mem.eql(u8, app_id, "files")) {
                sys.files_app.inner.exitBulkMode();
                sys.files_app.inner.modal = .none;
                var ctx = sys.runtime.makeContext();
                sys.runtime.apps.suspendApp("files", &ctx, &sys.runtime.bus) catch {};
                if (was_active) sys.runtime.goHome() catch {};
                return true;
            }
            // Third-party .fwapp sandbox stop
            for (self.app_registry.installedSlice()) |*inst| {
                if (std.mem.eql(u8, inst.appId(), app_id)) {
                    sys.runtime.unmountFwapp();
                    if (was_active) sys.runtime.goHome() catch {};
                    return true;
                }
            }
            return false;
        }

        fn taskSetProfile(raw: *anyopaque, profile: SettingsMod.TaskPowerProfile) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const sys = self.sys_ptr orelse return false;
            self.power_gov.setProfile(power_tasks.unmapGovProfile(profile));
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

        /// Step the Hall-cover/power-button sleep FSM and execute real `LPSCR` Standby / `WFI` + `AGT0` duty metering.
        pub noinline fn stepPowerGovernor(
            self: *Self,
            sys: *Sys,
            mmio: board.hal_mmio.MmioBus,
            dt_ms: u32,
            uptime_ms: u64,
            had_input: bool,
        ) u32 {
            const snap = power_tasks.buildActivitySnapshot(sys, uptime_ms);
            if (self.power_gov.sleep_state == .standby or self.power_gov.sleep_state == .deep_standby) {
                _ = sys.hw_services.flushDeviceStateIfDirty(true);
            }
            const res = power_tasks.runPowerGovernorStep(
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
            const snap = power_tasks.buildActivitySnapshot(sys, uptime_ms);
            if (sys.board_handles) |h| {
                self.power_gov.current_rails = board.power_governor.RailMask.readFromHardware(h.mmio);
            }
            const actions = self.power_gov.sleepUnusedRails(snap);
            if (sys.board_handles) |h| {
                self.power_gov.applyRailActionsAt(h.mmio, actions, uptime_ms);
            }
            return true;
        }

        fn streamDictSlotPtr() ?*ReaderMod.sd_dict.StreamingRdicSlot {
            comptime {
                if (@sizeOf(ReaderMod.sd_dict.StreamingRdicSlot) > sdram_dict_pack_size)
                    @compileError("StreamingRdicSlot exceeds SDRAM_DICT_PACK window");
            }
            if (builtin.os.tag == .freestanding) return @ptrFromInt(sdram_dict_pack_base);
            return null;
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
                .context_snippet = popup.contextSnippet(),
            }) catch |err| {
                if (err != error.StoreFull) return;
            };
            if (!sys.hw_services.sd_svc.isMounted()) return;
            const vbuf = sdramSlice(sdram_vocab_io_base, sdram_vocab_io_size);
            if (vbuf.len == 0) return;
            const txt = vs.formatAll(.tab, true, vbuf) catch return;
            sys.hw_services.rebindIoPtrs();
            _ = sys.hw_services.sd_svc.writeFileAtomic(board.sd_storage.dir_state, "VOCAB.TXT", txt) catch |err| {
                sys.hw_services.recordStorageWriteFailure(err);
                return;
            };
            if (vs.exportAnkiTsv(vbuf)) |anki_tsv| {
                _ = sys.hw_services.sd_svc.writeFileAtomic("/VOCAB", "ANKI.TSV", anki_tsv) catch {};
            } else |_| {}
            sys.hw_services.refreshLowStorageWarning();
            vs.dirty = false;
        }

        fn readStreamDictRange(raw: ?*anyopaque, offset: u64, dst: []u8) usize {
            const self: *Self = @ptrCast(@alignCast(raw orelse return 0));
            const sys = self.sys_ptr orelse return 0;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted() or self.stream_dict_path_len == 0) return 0;
            sys.hw_services.rebindIoPtrs();
            return sys.hw_services.sd_svc.readFileRange(self.stream_dict_path_buf[0..self.stream_dict_path_len], offset, dst) catch 0;
        }

        fn onReaderDeleteFile(raw: ?*anyopaque, path: []const u8) bool {
            const self: *Self = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return false;
            sys.hw_services.rebindIoPtrs();
            _ = sys.hw_services.sd_svc.deleteFile(path) catch return false;
            return true;
        }

        fn wifiIsOnline(raw: ?*anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(raw orelse return false));
            const sys = self.sys_ptr orelse return false;
            return sys.hw_services.last_wifi.connected;
        }

        /// Monotonic clock for blocking Wi-Fi HTTP/AT loops (RA8FW-2154):
        /// samples live hardware AGT0 when available and strictly advances so blocking HTTP
        /// deadlines NEVER freeze on a stale cached `last_uptime_ms`.
        fn wifiNowMs(raw: ?*anyopaque) u64 {
            const self: *Self = @ptrCast(@alignCast(raw orelse return 0));
            const sys = self.sys_ptr orelse return 0;
            const base = @max(self.wifi_monotonic_ms, sys.hw_services.last_uptime_ms);
            if (sys.board_handles) |h| {
                const delta = self.power_gov.sampleAgt0(h.mmio, false);
                self.wifi_monotonic_ms = if (delta > 0) base + delta else base + 1;
            } else {
                self.wifi_monotonic_ms = base + 1;
            }
            return self.wifi_monotonic_ms;
        }

        fn probeVelaModelOnSd(raw: ?*anyopaque, path: []const u8) ReaderMod.translate_bridge.ModelFileStatus {
            const self: *Self = @ptrCast(@alignCast(raw orelse return .{}));
            const sys = self.sys_ptr orelse return .{};
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return .{};
            sys.hw_services.rebindIoPtrs();
            var head: [96]u8 = undefined;
            const res = sys.hw_services.sd_svc.readFileHead(path, &head) catch return .{};
            return ReaderMod.translate_bridge.ModelFileStatus.fromHeaderPrefix(head[0..res.read], res.size);
        }

        fn readTranslateAssetOnSd(raw: ?*anyopaque, path: []const u8, dst: []u8) ?usize {
            const self: *Self = @ptrCast(@alignCast(raw orelse return null));
            const sys = self.sys_ptr orelse return null;
            if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted() or dst.len == 0) return null;
            sys.hw_services.rebindIoPtrs();
            return sys.hw_services.sd_svc.readFile(path, dst) catch null;
        }

        fn syncTaskManager(self: *Self, sys: *Sys, uptime_ms: u64) void {
            power_tasks.syncTaskManager(SettingsMod, &self.power_gov, &self.app_registry, sys, uptime_ms);
            const mem = sys.settings_app.inner.tasks.memory;
            if (mem.sdram_used_kib) |used_kib| {
                if (power_tasks.evaluateMemoryPressure(FwOs, used_kib, mem.sdram_total_kib)) |level| {
                    if (uptime_ms == 0 or uptime_ms -| self.last_pressure_dispatch_ms >= 2_000) {
                        self.last_pressure_dispatch_ms = uptime_ms;
                        self.pressure_dispatches +|= 1;
                        if (level == .critical) {
                            self.rbook_host.invalidatePageCache();
                        }
                        var ctx = sys.runtime.makeContext();
                        _ = sys.runtime.apps.handleMemoryPressure(level, &ctx, &sys.runtime.bus);
                    }
                }
            }
        }
    };
}

test "hw_wavec_hooks SDRAM scratch map fits SDRAM_APP_ASSETS_CACHE without aliasing camera capture" {
    _ = power_tasks;
    _ = rbook_opt;
    _ = camera_hw_capture;
    const cam = board.linker_contract.sdram_camera_capture;
    const assets = board.linker_contract.sdram_app_assets_cache;
    try std.testing.expect(sdram_cbz_io_base >= cam.base + cam.size);
    try std.testing.expect(sdram_cbz_io_base >= assets.base);
    try std.testing.expect(sdram_wavec_end <= assets.base + assets.size);
    try std.testing.expect(sdram_translate_work_base >= sdram_translate_asset_base + sdram_translate_asset_size);
    try std.testing.expectEqual(@as(usize, 0), sdram_cjk_font_base % 16);
    try std.testing.expectEqual(@as(usize, 0), sdram_translate_asset_base % 16);
}
