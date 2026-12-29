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
pub const sdram_cjk_font_base: usize = sdram_dict_pack_base + sdram_dict_pack_size;
pub const sdram_cjk_font_size: usize = 8 * 1024 * 1024;
pub const sdram_fwapp_scratch_base: usize = sdram_cjk_font_base + sdram_cjk_font_size;
pub const sdram_fwapp_scratch_size: usize = 512 * 1024;
pub const sdram_vocab_store_base: usize = sdram_fwapp_scratch_base + sdram_fwapp_scratch_size;
pub const sdram_vocab_store_size: usize = 128 * 1024;
pub const sdram_vocab_io_base: usize = sdram_vocab_store_base + sdram_vocab_store_size;
pub const sdram_vocab_io_size: usize = 64 * 1024;
pub const sdram_wavec_end: usize = sdram_vocab_io_base + sdram_vocab_io_size;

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

        fallback_font: ui_gfx.FallbackFont = ui_gfx.FallbackFont.init(),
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

            // Optional SD offline dictionary (/DICTS/EN.RDIC) + standard TTF fallback font (/FONTS/CJK.TTF or /FONTS/*.TTF).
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

                const cjk_buf = sdramSlice(sdram_cjk_font_base, sdram_cjk_font_size);
                var font_len: ?usize = sys.hw_services.sd_svc.readFile(ui_gfx.ttf_fallback.default_sd_path, cjk_buf) catch null;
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
                    if (self.fallback_font.mountBytes(cjk_buf[0..cn])) |_| {
                        ReaderMod.ReaderApp.attachFallbackFont(&self.fallback_font);
                        self.cjk_mounted = true;
                    } else |_| {}
                }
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

        /// Step the Hall-cover/power-button sleep FSM and execute real `WFI` + `AGT0` duty metering.
        pub noinline fn stepPowerGovernor(
            self: *Self,
            sys: *Sys,
            mmio: board.hal_mmio.MmioBus,
            dt_ms: u32,
            uptime_ms: u64,
            had_input: bool,
        ) void {
            const wake = board.power_governor.readWakePins(mmio);
            if (wake.power_button_pressed and !self.power_btn_was_pressed) {
                self.power_btn_press_start_ms = uptime_ms;
            }
            self.power_btn_was_pressed = wake.power_button_pressed;
            const hold_ms: u32 = if (wake.power_button_pressed)
                @truncate(uptime_ms -| self.power_btn_press_start_ms)
            else
                0;

            const snap = buildActivitySnapshot(sys, uptime_ms);
            self.power_gov.current_rails = board.power_governor.RailMask.readFromHardware(mmio);
            const sleep_act = self.power_gov.stepSleepFsm(.{
                .cover_closed = wake.cover_closed,
                .power_button_pressed = wake.power_button_pressed,
                .power_button_hold_ms = hold_ms,
                .user_activity = had_input or sys.touch_down,
                .audio_playing = snap.audio_playing,
                .dt_ms = dt_ms,
            });
            if (sleep_act == .enter_standby or sleep_act == .enter_deep_standby) {
                const sleep_actions = self.power_gov.sleepUnusedRails(snap);
                self.power_gov.applyRailActionsAt(mmio, sleep_actions, uptime_ms);
            }
            const desired = self.power_gov.computeDesiredRails(snap);
            const should_wfi = !had_input and !snap.epd_refresh_active and !snap.camera_active and !snap.sd_io_active and
                ((sys.tick_count & 31) == 0) and
                (sleep_act == .enter_wfi or
                    self.power_gov.sleep_state == .standby or
                    self.power_gov.sleep_state == .deep_standby or
                    desired.recommend_wfi);
            if (should_wfi) {
                _ = self.power_gov.sampleAgt0(mmio, false);
                board.power_modes.defaultWfi();
                _ = self.power_gov.sampleAgt0(mmio, true);
            } else {
                _ = self.power_gov.sampleAgt0(mmio, false);
            }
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
    try std.testing.expectEqual(@as(usize, 0), sdram_cjk_font_base % 16);
}
