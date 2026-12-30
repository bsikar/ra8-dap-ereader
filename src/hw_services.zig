//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap hardware services coordinator for `bsikar/ra8-dap-ereader` CPU0:
//! - Real `SDHI1` + FAT32 microSD storage (`sdhi_mmio` + `sd_storage` + `fw_drv_comms`)
//! - Delegates Reader/DAP/Camera SD hooks to `src/hw_media_hooks.zig`
//! - Delegates interactive Wi-Fi/BT AT hooks & Factory Reset WipeHook to `src/hw_radio_hooks.zig`
//! - Live `IMX708` (`RIIC1`) + `CEU` DMA preview capture with Rev 1.1 sequencing
//!   (`PERIPH_5V_EN` -> `CAM_PWR_EN`, `>= 215 ms` `CAM_PWUP`, `<= 30 s` burst cap, `>= 500 ms` `C367` discharge)
//! - Live `GPT10` PWM frontlight sync enforcing `<= 650 mW` combined cap (`R326/327 = 10 Ohm`, `20 mA`/string)
//! - `TPS61052 @ 0x33` / `FLASH_STROBE` (`P206`) control enforcing `<= 300 mA` flash cap
//! - Runtime polling for `OPT4001 @ 0x44`, `LIS2DTW12 @ 0x18`, `COVER_INT_N`, and physical nav/volume buttons
//! - `>= 10 ms` mute settle sequencer before `K400..405` relay switching & anti-back-powering rail drops
//! - 64-byte `HwServicesIpcMirror` at `0x2218_00C0`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const board = @import("board");

/// Select emulator CEU camera bridge (`parts/camera.zig`) when `-Demu-bridges=true`.
/// Rev 1.1 silicon (`-Demu-bridges=false`, default) has zero camera on CEU and binds
/// `IMX708` to 2-lane `MIPI_CSI2` (`0x4034_7000`) + `VIN0` (`0x4034_7400`).
pub const use_emu_camera_bridge: bool = build_options.emu_bridges;
const board_controls_mod = @import("hw_board_controls.zig");
const media_hooks_mod = @import("hw_media_hooks.zig");
const radio_hooks_mod = @import("hw_radio_hooks.zig");

pub const sdram_epub_scratch_base = media_hooks_mod.sdram_epub_scratch_base;
pub const sdram_epub_scratch_size = media_hooks_mod.sdram_epub_scratch_size;
pub const sdram_wav_scratch_base = media_hooks_mod.sdram_wav_scratch_base;
pub const sdram_wav_scratch_size = media_hooks_mod.sdram_wav_scratch_size;
pub const sdram_cam_viewer_scratch_base = media_hooks_mod.sdram_cam_viewer_scratch_base;
pub const sdram_cam_viewer_scratch_size = media_hooks_mod.sdram_cam_viewer_scratch_size;

pub const cam_pwup_settle_ms: u64 = 215; // R374=220k / C367=1uF (119-163 ms) + 50 ms SCCB settle
pub const cam_max_burst_ms: u64 = 30_000; // U317 CAM_3V3 SOT-23-5 thermal burst cap (<= 30 s)
pub const cam_c367_discharge_off_ms: u64 = 500; // >= 500 ms off-time for C367 discharge
pub const cam_shutter_debounce_ms: u64 = 50;

// Re-export board control primitives split into `src/hw_board_controls.zig`.
pub const button_debounce_ms = board_controls_mod.button_debounce_ms;
pub const relay_mute_settle_ms = board_controls_mod.relay_mute_settle_ms;
pub const fl_cool_vf_mv = board_controls_mod.fl_cool_vf_mv;
pub const fl_warm_vf_mv = board_controls_mod.fl_warm_vf_mv;
pub const fl_max_string_ma = board_controls_mod.fl_max_string_ma;
pub const fl_power_cap_mw = board_controls_mod.fl_power_cap_mw;
pub const flash_max_ma = board_controls_mod.flash_max_ma;
pub const torch_max_ma = board_controls_mod.torch_max_ma;
pub const decodeFavoritesInto = board_controls_mod.decodeFavoritesInto;
pub const FrontlightCapped = board_controls_mod.FrontlightCapped;
pub const capFrontlightPower = board_controls_mod.capFrontlightPower;
pub const DebouncedButton = board_controls_mod.DebouncedButton;
pub const FlashMode = board_controls_mod.FlashMode;
pub const FlashCurrentCode = board_controls_mod.FlashCurrentCode;
pub const encodeTps61052FlashCurrent = board_controls_mod.encodeTps61052FlashCurrent;
pub const encodeTps61052TorchCurrent = board_controls_mod.encodeTps61052TorchCurrent;
pub const setCameraFlash = board_controls_mod.setCameraFlash;
pub const computeOpt4001Crc = board_controls_mod.computeOpt4001Crc;
pub const decodeOpt4001MilliLux = board_controls_mod.decodeOpt4001MilliLux;
pub const pollOpt4001MilliLux = board_controls_mod.pollOpt4001MilliLux;
pub const AccelSample = board_controls_mod.AccelSample;
pub const pollLis2dtw12Accel = board_controls_mod.pollLis2dtw12Accel;
pub const PhysicalInputs = board_controls_mod.PhysicalInputs;
pub const readPhysicalInputsRaw = board_controls_mod.readPhysicalInputsRaw;
pub const AudioRelaySequencer = board_controls_mod.AudioRelaySequencer;
pub const prepareAudioRailDrop = board_controls_mod.prepareAudioRailDrop;
pub const safePowerDownAudioRails = board_controls_mod.safePowerDownAudioRails;
pub const prepareEpdRailDrop = board_controls_mod.prepareEpdRailDrop;
pub const safePowerDownEpdRails = board_controls_mod.safePowerDownEpdRails;

const mstpcrc_addr: usize = 0x4020_3008;
const mstpcre_addr: usize = 0x4020_3010;
const mstp_ceu_bit: u32 = @as(u32, 1) << 16;
const mstp_gpt10_bit: u32 = @as(u32, 1) << 21;

const fl_pwm_period: u32 = 5000; // 125 MHz / 5000 = 25 kHz (TPS61165 optimal band)
const sdram_cam_dma_base: usize = board.linker_contract.sdram_camera_capture.base;
const tlv320_i2c_addr: u7 = 0x4E;
const ungateMstpBit = board_controls_mod.ungateMstpBit;

pub fn HwServices(
    comptime FwOs: type,
    comptime FwDrvComms: type,
    comptime SettingsMod: type,
    comptime CameraMod: type,
    comptime DapMod: type,
    comptime LauncherMod: type,
    comptime ReaderMod: type,
) type {
    return struct {
        const Self = @This();
        const SdSvc = board.sd_storage.SdStorageService(FwDrvComms);
        const Media = media_hooks_mod.MediaHooks(Self, CameraMod, DapMod, ReaderMod);
        const Radios = radio_hooks_mod.RadioHooks(Self, FwOs, SettingsMod, DapMod, LauncherMod);

        attached: bool = false,
        mmio: board.hal_mmio.MmioBus = board.hal_mmio.HardwareMmio.bus(),
        last_uptime_ms: u64 = 0,

        // SDHI1 + FAT32
        sd_hw: board.sdhi_mmio.HardwareSdhiBlockIo = undefined,
        sd_svc: SdSvc = undefined,
        sd_mount_opts: FwDrvComms.MountOptions = .{ .enforce_min_fat32_clusters = false },
        sd_safe_ejected: bool = false,
        sd_state_loaded_mask: u16 = 0,
        sd_saves_count: u16 = 0,
        last_storage_error: ?board.sd_storage.StorageError = null,
        disk_full_latched: bool = false,
        low_storage_warning: bool = false,
        storage_write_failures: u32 = 0,
        device_state_dirty: bool = false,
        device_state_dirty_since_ms: u64 = 0,
        device_state_debounce_ms: u64 = 2_000,
        device_state_flushes: u32 = 0,
        device_state_coalesced: u32 = 0,
        sd_photos_count: u16 = 0,
        sd_books_count: u16 = 0,
        sd_music_count: u16 = 0,
        last_recent_sig: u64 = 0,

        // Resident .bss directory/library scan and favorites IO scratch (zero KiB DTCM stack arrays).
        dir_entries_scratch: [board.sd_storage.max_dir_list]board.sd_storage.MediaEntry = undefined,
        books_scratch: [board.sd_storage.max_dir_list]ReaderMod.SdBookEntry = undefined,
        tracks_scratch: [board.sd_storage.max_dir_list]DapMod.library.TrackSpec = undefined,
        favs_io_scratch: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined,
        state_io_scratch: [board.device_state.max_json_bytes]u8 = undefined,
        device_state: board.device_state.DeviceState = .{},

        // DAP /MUSIC WAV/FLAC streaming state (SDRAM_APP_ASSETS_CACHE 0x69E0_0000 -> PcmStagingRing)
        music_files: [board.sd_storage.max_dir_list]media_hooks_mod.MusicFileRef = @splat(.{}),
        music_file_count: usize = 0,
        wav_track_id: u32 = 0,
        wav_loaded_len: usize = 0,
        wav_info: ?board.wav_parser.WavInfo = null,
        aiff_info: ?board.aiff_cue_parser.AiffInfo = null,
        flac_dec: ?board.flac_decoder.Decoder = null,
        mp3_active: bool = false,
        wav_frame_cursor: u64 = 0,
        wav_streaming: bool = false,
        mic_capture_active: bool = false,
        mic_rx_pcm_attached: bool = false,
        adc_woken: bool = false,
        relay_seq: AudioRelaySequencer = .{},
        favorites: board.dap_extras.FavoritesStore = .{},
        sleep_timer: board.dap_extras.SleepTimer = .{},
        last_sleep_tick_ms: u64 = 0,
        rec_writer: ?board.dap_extras.WavClipWriter = null,
        rec_written_bytes: usize = 0,
        rec_clip_index: u16 = 0,

        // Radios (SCI0 ESP32-C6 & SCI5 FSC-BT1058)
        wifi_sci: board.wifi_c6_driver.Sci0Transport = undefined,
        wifi_drv: board.wifi_c6_driver.WifiC6Driver = .{},
        wifi_configured: bool = false,
        wifi_ver_polled: bool = false,
        last_wifi: board.wifi_c6_driver.WifiTelemetry = .{},

        bt_sci: board.bt_fsc_driver.Sci5Transport = undefined,
        bt_drv: board.bt_fsc_driver.BtFscDriver = .{},
        bt_configured: bool = false,
        bt_ver_polled: bool = false,
        bt_por_stage: radio_hooks_mod.BtPorStage = .idle,
        bt_pwr_on_ms: u64 = 0,
        bt_sys_ctrl_on_ms: u64 = 0,
        last_bt: board.bt_fsc_driver.BtTelemetry = .{},

        // Camera (RIIC1 IMX708 + Rev 1.1 MIPI CSI-2/VIN0 silicon driver or emulator CEU bridge)
        cam_riic: board.bsp_bindings.HardwareRiicBus = undefined,
        cam_drv: if (use_emu_camera_bridge)
            board.camera_ceu_driver.CameraCeuDriver
        else
            board.camera_mipi_vin.MipiVinDriver = undefined,
        cam_powered: bool = false,
        cam_self_powered: bool = false,
        cam_pwr_on_ms: u64 = 0,
        cam_has_powered_off: bool = false,
        cam_last_pwr_off_ms: u64 = 0,
        cam_thermal_throttled: bool = false,
        cam_ready: bool = false,
        cam_has_raw_bayer: bool = false,
        cam_shutter_btn: DebouncedButton = .{ .debounce_ms = cam_shutter_debounce_ms },
        cam_captures_saved: u8 = 0,
        last_ae: board.camera_ceu_driver.AeTelemetry = .{},

        // Ambient light (OPT4001 @ 0x44), accelerometer (LIS2DTW12 @ 0x18), and Stage 10 UX controllers
        fl_ctrl: board.frontlight_auto.FrontlightController = board.frontlight_auto.FrontlightController.init(40, 35),
        orient_mgr: board.orientation_mgr.OrientationManager = board.orientation_mgr.OrientationManager.init(.{}),
        last_als_mlux: ?u32 = null,
        last_accel: ?AccelSample = null,

        runtime_ptr: ?*FwOs.Os = null,
        cam_app_ptr: ?*CameraMod.CameraApp = null,
        dap_app_ptr: ?*DapMod.DapApp = null,
        launcher_app_ptr: ?*LauncherMod.LauncherApp = null,
        settings_app_ptr: ?*SettingsMod.SettingsApp = null,
        reader_app_ptr: ?*ReaderMod.ReaderApp = null,

        // Frontlight GPT10 mirror
        last_fl_cool: u8 = 0xFF,
        last_fl_warm: u8 = 0xFF,
        last_fl_enabled: bool = false,
        last_fl_power_mw: u32 = 0,
        mirror_seq: u32 = 0,

        pub fn attach(
            self: *Self,
            mmio: board.hal_mmio.MmioBus,
            runtime: *FwOs.Os,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
            dap_app: *DapMod.DapApp,
            launcher_app: *LauncherMod.LauncherApp,
            reader_app: *ReaderMod.ReaderApp,
        ) void {
            self.mmio = mmio;
            self.runtime_ptr = runtime;
            self.cam_app_ptr = camera_app;
            self.dap_app_ptr = dap_app;
            self.launcher_app_ptr = launcher_app;
            self.settings_app_ptr = settings_app;
            self.reader_app_ptr = reader_app;

            self.sd_hw = board.sdhi_mmio.HardwareSdhiBlockIo.init(mmio);
            self.sd_hw.poll_budget = 4096;
            self.sd_svc = SdSvc.init(self.sd_hw.bind(FwDrvComms.BlockIo));

            self.wifi_sci = board.wifi_c6_driver.Sci0Transport.init(mmio);
            self.wifi_sci.poll_limit = 256;
            self.wifi_drv = board.wifi_c6_driver.WifiC6Driver.init(null);
            self.wifi_configured = false;
            self.wifi_ver_polled = false;

            self.bt_sci = board.bt_fsc_driver.Sci5Transport.init(mmio);
            self.bt_sci.poll_limit = 256;
            self.bt_drv = board.bt_fsc_driver.BtFscDriver.init(null);
            self.bt_configured = false;
            self.bt_ver_polled = false;
            self.bt_por_stage = .idle;
            self.bt_pwr_on_ms = 0;
            self.bt_sys_ctrl_on_ms = 0;

            self.cam_riic = board.bsp_bindings.HardwareRiicBus.init(mmio, .iic1_cam).?;
            if (comptime use_emu_camera_bridge) {
                self.cam_drv = board.camera_ceu_driver.CameraCeuDriver.init(mmio, null);
                self.cam_drv.capture_poll_limit = 2048;
            } else {
                self.cam_drv = board.camera_mipi_vin.MipiVinDriver.init(mmio, null);
            }

            reader_app.attachBookLoader(.{
                .ctx = @ptrCast(self),
                .load_book_fn = Media.readerLoadBook,
                .scratch_buf = media_hooks_mod.epubScratchBuf(),
            });
            reader_app.attachStateChangedHook(.{
                .ctx = @ptrCast(self),
                .on_state_changed_fn = Media.readerStateChanged,
            });

            if (builtin.os.tag == .freestanding) {
                DapMod.PcmStagingRing.hardware().resetProducer();
            }
            dap_app.attachTrackLoader(.{
                .ctx = @ptrCast(self),
                .load_track_fn = Media.dapLoadTrack,
                .stream_chunk_fn = Media.dapStreamTrackChunk,
                .on_seek_fn = Media.dapSeekTrack,
            });
            dap_app.setOnStateChanged(@ptrCast(self), Media.dapStateChanged);

            camera_app.gal.attachCaptureSink(.{
                .ctx = @ptrCast(self),
                .write_fn = Media.cameraCaptureSinkWrite,
            });
            camera_app.attachViewerScratch(media_hooks_mod.camViewerScratchBuf());
            camera_app.attachPhotoLoader(.{
                .ctx = @ptrCast(self),
                .load_photo_fn = Media.cameraLoadPhoto,
            });
            camera_app.attachPhotoDelete(.{
                .ctx = @ptrCast(self),
                .delete_photo_fn = Media.cameraDeletePhoto,
            });

            settings_app.attachRadioControlHook(Radios.settingsHook(self));
            launcher_app.attachRadioControlHook(Radios.launcherHook(self));
            settings_app.reset.attachWipeHook(.{
                .ctx = @ptrCast(self),
                .eraseAndReboot = Radios.factoryResetWipe,
            });

            self.attached = true;
            if (self.sd_hw.isCardInserted()) {
                self.mountAndRestore(runtime, settings_app, camera_app, dap_app, launcher_app, reader_app);
            } else {
                self.pushStorageToApps(runtime, settings_app, camera_app);
            }
            self.syncFrontlightGpt10(runtime);
            self.publishMirror(camera_app, launcher_app);
        }

        pub fn findMusicFile(self: *const Self, track_id: u32) ?[]const u8 {
            for (self.music_files[0..self.music_file_count]) |*mf| {
                if (mf.track_id == track_id) return mf.name();
            }
            return null;
        }

        pub fn rebindIoPtrs(self: *Self) void {
            const bio = self.sd_hw.bind(FwDrvComms.BlockIo);
            self.sd_svc.raw_io = bio;
            self.sd_svc.blk.io = bio;
        }

        pub fn controlFlash(self: *Self, mode: FlashMode, requested_ma: u16, strobe_high: bool) bool {
            return setCameraFlash(self.mmio, mode, requested_ma, strobe_high);
        }

        pub fn requestAudioRouteSwitch(self: *Self, target_bal_44: bool, uptime_ms: u64) void {
            self.relay_seq.requestRouteSwitch(self.mmio, target_bal_44, uptime_ms);
        }

        pub fn setFrontlightAuto(self: *Self, enabled: bool) void {
            self.fl_ctrl.setAutoEnabled(enabled);
        }

        pub fn feedMicRxFramesI32(self: *Self, frames: []const [2]i32) media_hooks_mod.MicRecordError!usize {
            self.mic_rx_pcm_attached = true;
            return Media.appendMicFramesI32(self, frames);
        }

        pub fn pollSensors(self: *Self) void {
            if (board.frontlight_auto.pollOpt4001(self.mmio)) |reading| {
                self.last_als_mlux = reading.milli_lux;
                const pwm = self.fl_ctrl.updateAlsMilliLux(reading.milli_lux);
                if (self.fl_ctrl.isAutoActive()) {
                    self.last_fl_power_mw = pwm.total_mw;
                    ungateMstpBit(self.mmio, mstpcre_addr, mstp_gpt10_bit);
                    _ = board.frontlight_auto.applyToGpt10(self.mmio, pwm);
                }
            }
            if (board.orientation_mgr.pollLis2dtw12(self.mmio)) |sample| {
                self.last_accel = sample;
                _ = self.orient_mgr.update(sample, self.last_uptime_ms);
            }
        }

        pub fn wakeMicAdcHardware(self: *Self) bool {
            if (self.adc_woken) return true;
            var dig = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.dig_en);
            dig.writeHigh(true);
            self.mmio.barrier();
            var bus = board.bsp_bindings.HardwareRiicBus.init(self.mmio, .i2c_sens) orelse return false;
            const lock = board.ipc_layout.riic0LockPtr();
            if (!lock.tryAcquireCpu0(self.mmio, 32)) return false;
            defer lock.releaseCpu0(self.mmio);
            const init_regs = [_][2]u8{
                .{ 0x02, 0x81 },
                .{ 0x73, 0xC0 },
                .{ 0x74, 0xC0 },
                .{ 0x75, 0xE0 },
            };
            for (init_regs) |reg_pair| {
                bus.write(tlv320_i2c_addr, &reg_pair) catch return false;
            }
            self.adc_woken = true;
            return true;
        }

        fn ensureMicAdcAwake(self: *Self) void {
            if (builtin.os.tag != .freestanding or self.adc_woken) return;
            _ = self.wakeMicAdcHardware();
        }

        pub fn restoreDapStateRecord(dap_app: *DapMod.DapApp, drec: board.sd_storage.DapStateRecord) void {
            if (std.enums.fromInt(DapMod.output.OutputRoute, drec.route)) |saved_route| {
                _ = dap_app.out_ctrl.setRoute(saved_route);
            }
            const vol_cap: u8 = if (dap_app.out_ctrl.route == .se_3_5mm)
                DapMod.dsp.VolumeControl.se_route_cap_step
            else
                DapMod.dsp.VolumeControl.max_step;
            dap_app.dsp_state.volume.setLimit(vol_cap);
            const max_step_i16: i16 = @intCast(DapMod.dsp.VolumeControl.max_step);
            const clamped_half_db: i16 = std.math.clamp(drec.volume_half_db, -max_step_i16, 0);
            const raw_step: u8 = @intCast(max_step_i16 + clamped_half_db);
            dap_app.dsp_state.volume.setStep(raw_step);

            if (std.enums.fromInt(DapMod.dsp.EqPreset, drec.eq_preset)) |preset| {
                dap_app.dsp_state.applyPreset(preset);
            }
            if (std.enums.fromInt(DapMod.dsp.DacFilterPreset, drec.dac_filter)) |flt| {
                dap_app.dsp_state.dac_filter = flt;
            }
        }

        fn mountAndRestore(
            self: *Self,
            runtime: *FwOs.Os,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
            dap_app: *DapMod.DapApp,
            launcher_app: *LauncherMod.LauncherApp,
            reader_app: *ReaderMod.ReaderApp,
        ) void {
            self.rebindIoPtrs();
            self.sd_state_loaded_mask = 0;
            self.sd_safe_ejected = false;
            self.sd_svc.mount(self.sd_mount_opts) catch {
                self.pushStorageToApps(runtime, settings_app, camera_app);
                return;
            };

            self.device_state = .{};
            const have_state = if (self.sd_svc.loadDeviceStateInto(&self.device_state, &self.state_io_scratch)) |_|
                true
            else |_|
                false;

            if (have_state and self.device_state.has_reader) {
                self.sd_state_loaded_mask |= 0x01;
                const rrec = &self.device_state.reader;
                if (rrec.book_id_64 != 0) {
                    reader_app.restoreSavedPosition(
                        @truncate(rrec.book_id_64),
                        rrec.chapter_index,
                        rrec.page_index,
                        0,
                    );
                }
            }

            Media.reloadBooksLibrary(self, reader_app);
            Media.reloadMusicLibrary(self, dap_app);
            Media.reloadCameraGallery(self, camera_app);

            if (have_state and self.device_state.has_dap) {
                self.sd_state_loaded_mask |= 0x02;
                restoreDapStateRecord(dap_app, self.device_state.dap);
            }
            if (self.sd_svc.readFile(board.dap_extras.favs_file_path, &self.favs_io_scratch)) |fn_len| {
                decodeFavoritesInto(self.favs_io_scratch[0..fn_len], &self.favorites) catch {};
            } else |_| {}

            if (have_state and self.device_state.has_recent) {
                self.sd_state_loaded_mask |= 0x04;
                const rrec = &self.device_state.recent;
                launcher_app.recent_feed.count = 0;
                var idx: usize = rrec.count;
                while (idx > 0) {
                    idx -= 1;
                    const e = rrec.entries[idx];
                    const kind: LauncherMod.recent.ActivityKind = switch (e.kind) {
                        1 => .book_read,
                        2 => .audio_play,
                        3 => .photo_capture,
                        else => .app_launch,
                    };
                    launcher_app.recent_feed.record(kind, e.appId(), e.label(), "Restored", e.timestamp_s);
                }
                self.last_recent_sig = computeRecentSig(launcher_app);
            }

            if (self.sd_photos_count > 0) self.sd_state_loaded_mask |= 0x08;
            self.pushStorageToApps(runtime, settings_app, camera_app);
        }

        pub fn applySettingsStorage(self: *const Self, settings_app: *SettingsMod.SettingsApp) void {
            const st = self.sd_svc.stats;
            var info = settings_app.storage;
            info.sd_present = st.sd_present;
            info.sd_mounted = st.sd_mounted;
            info.stats_valid = st.stats_valid;
            info.sd_total_mib = st.sd_total_mib;
            info.sd_books_mib = st.sd_books_mib;
            info.sd_audio_mib = st.sd_audio_mib;
            info.sd_photos_mib = st.sd_photos_mib;
            info.sd_apps_mib = st.sd_apps_mib;
            info.sd_other_mib = st.sd_other_mib;
            settings_app.handleAction(.{ .update_storage = info });
        }

        pub fn pushStorageToApps(
            self: *const Self,
            runtime: *FwOs.Os,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
        ) void {
            const st = self.sd_svc.stats;
            self.applySettingsStorage(settings_app);
            camera_app.handleAction(.{ .update_storage = .{
                .sd_mounted = st.sd_mounted,
                .free_kb = st.sd_free_kb,
            } });
            _ = runtime.services.storage.updateStatus(.{
                .sd_mounted = st.sd_mounted,
                .sd_total_mb = st.sd_total_mib,
                .sd_free_mb = st.sd_free_mib,
                .nor_total_kb = 64 * 1024,
                .nor_free_kb = board.linker_contract.nor_state_store.size / 1024,
            });
        }

        /// Record an explicit SD storage write failure (e.g. DiskFull / DirectoryFull) so UI &
        /// diagnostics surface low-storage state instead of silently swallowing errors.
        pub fn recordStorageWriteFailure(self: *Self, err: board.sd_storage.StorageError) void {
            self.last_storage_error = err;
            self.storage_write_failures +|= 1;
            if (err == error.DiskFull or err == error.DirectoryFull) {
                self.disk_full_latched = true;
                self.low_storage_warning = true;
            }
        }

        /// Update low-storage warning flag from current mounted stats (< 100 MiB or < 5% free).
        pub fn refreshLowStorageWarning(self: *Self) void {
            const st = self.sd_svc.stats;
            if (!st.sd_mounted or !st.stats_valid) {
                self.low_storage_warning = false;
                return;
            }
            const low_pct = st.sd_total_mib > 0 and (st.sd_free_mib * 20) < st.sd_total_mib;
            self.low_storage_warning = self.disk_full_latched or st.sd_free_mib < 100 or low_pct;
            if (st.sd_free_mib >= 2) {
                self.disk_full_latched = false;
            }
        }

        /// Mark `device_state` dirty for coalesced debounced persistence instead of writing
        /// ~74 FAT32 sectors synchronously on every page turn or volume step.
        pub fn markDeviceStateDirty(self: *Self) void {
            if (self.device_state_dirty) {
                self.device_state_coalesced +|= 1;
            }
            self.device_state_dirty = true;
            self.device_state_dirty_since_ms = self.last_uptime_ms;
        }

        /// Immediately flush `DEVICE.JSN` to SD, surfacing `DiskFull`/`DirectoryFull` errors.
        pub fn persistDeviceStateImmediate(self: *Self) bool {
            if (!self.sd_svc.isMounted()) return false;
            self.rebindIoPtrs();
            self.sd_svc.saveDeviceState(&self.device_state, &self.state_io_scratch) catch |err| {
                self.recordStorageWriteFailure(err);
                return false;
            };
            self.device_state_dirty = false;
            self.last_storage_error = null;
            self.disk_full_latched = false;
            self.sd_saves_count +|= 1;
            self.device_state_flushes +|= 1;
            self.refreshLowStorageWarning();
            return true;
        }

        /// Flush dirty `DEVICE.JSN` when `force == true` (suspend/sleep/eject/book-close) or once
        /// the idle debounce window (`device_state_debounce_ms`) has elapsed.
        pub fn flushDeviceStateIfDirty(self: *Self, force: bool) bool {
            if (!self.device_state_dirty) return false;
            if (!force and self.last_uptime_ms -| self.device_state_dirty_since_ms < self.device_state_debounce_ms) {
                return false;
            }
            return self.persistDeviceStateImmediate();
        }

        /// Coalesces rapid runtime page-turn / volume state updates when debounce is active,
        /// while remaining immediate when `device_state_debounce_ms == 0` or `last_uptime_ms == 0`.
        pub fn persistDeviceState(self: *Self) bool {
            if (!self.sd_svc.isMounted()) return false;
            if (self.device_state_debounce_ms > 0 and self.last_uptime_ms > 0) {
                self.markDeviceStateDirty();
                return true;
            }
            return self.persistDeviceStateImmediate();
        }

        pub fn persistRecentState(self: *Self, launcher_app: *const LauncherMod.LauncherApp) void {
            if (!self.sd_svc.isMounted()) return;
            var rec = board.sd_storage.RecentStateRecord{
                .count = @intCast(@min(launcher_app.recent_feed.count, board.sd_storage.max_recent)),
            };
            for (0..rec.count) |i| {
                const it = launcher_app.recent_feed.items[i];
                rec.entries[i] = board.sd_storage.RecentEntryWire.init(
                    @backingInt(it.kind),
                    it.appId(),
                    it.label(),
                    it.timestamp_s,
                );
            }
            self.device_state.recent = rec;
            self.device_state.has_recent = true;
            if (!self.persistDeviceState()) return;
            self.last_recent_sig = computeRecentSig(launcher_app);
        }

        pub fn syncFrontlightGpt10(self: *Self, runtime: *const FwOs.Os) void {
            const fl = runtime.compositor.frontlight;
            if (fl.cool == self.last_fl_cool and fl.warm == self.last_fl_warm and fl.enabled == self.last_fl_enabled) return;
            const is_initial = self.last_fl_cool == 0xFF and self.last_fl_warm == 0xFF;
            const level_changed = !is_initial and (fl.cool != self.last_fl_cool or fl.warm != self.last_fl_warm);
            self.last_fl_cool = fl.cool;
            self.last_fl_warm = fl.warm;
            self.last_fl_enabled = fl.enabled;
            self.fl_ctrl.setEnabled(fl.enabled);
            if (level_changed) {
                const cool_c: u8 = @min(fl.cool, 100);
                const warm_c: u8 = @min(fl.warm, 100);
                self.fl_ctrl.setBrightness(@max(cool_c, warm_c));
                const sum: u32 = @as(u32, cool_c) + @as(u32, warm_c);
                if (sum > 0) {
                    self.fl_ctrl.setWarmth(@intCast((@as(u32, warm_c) * 100) / sum));
                }
            }
            ungateMstpBit(self.mmio, mstpcre_addr, mstp_gpt10_bit);
            const pwm = if (fl.enabled)
                board.frontlight_auto.enforcePowerCap(@as(u16, @min(fl.cool, 100)) * 10, @as(u16, @min(fl.warm, 100)) * 10, fl_power_cap_mw, fl_pwm_period)
            else
                board.frontlight_auto.PwmOutput{ .pwm_period = fl_pwm_period };
            self.last_fl_power_mw = pwm.total_mw;
            _ = board.frontlight_auto.applyToGpt10(self.mmio, pwm);
        }

        fn pollMipiImx708Ae(self: *const Self) board.camera_ceu_driver.AeTelemetry {
            if (!self.cam_drv.isCameraPowered()) return .{};
            const bus = self.cam_drv.i2c_bus orelse return .{};
            const imx = board.camera_mipi_vin.imx708;
            const exp_tx = [2]u8{ @truncate(imx.reg_coarse_exp_hi >> 8), @truncate(imx.reg_coarse_exp_hi & 0xFF) };
            var exp_rx: [2]u8 = .{ 0, 0 };
            bus.writeRead(imx.address, &exp_tx, &exp_rx) catch return .{};
            const gain_tx = [2]u8{ @truncate(imx.reg_ana_gain_hi >> 8), @truncate(imx.reg_ana_gain_hi & 0xFF) };
            var gain_rx: [2]u8 = .{ 0, 0 };
            bus.writeRead(imx.address, &gain_tx, &gain_rx) catch return .{};
            const coarse: u16 = (@as(u16, exp_rx[0]) << 8) | exp_rx[1];
            const gain_code: u16 = ((@as(u16, gain_rx[0]) << 8) | gain_rx[1]) & 0x03FF;
            return .{
                .exposure_us = board.camera_ceu_driver.exposureUsFromCoarseLines(coarse, board.camera_ceu_driver.default_line_time_ns),
                .iso = board.camera_ceu_driver.isoFromAnalogGainCode(gain_code),
                .aperture_tenths = board.camera_ceu_driver.rpi_cam3_aperture_tenths,
            };
        }

        fn captureMipiVinFrame(self: *Self, poll_limit: u32) bool {
            const v = board.camera_mipi_vin.vin0;
            self.mmio.write32(v.base_addr + v.off_ints, v.int_w1c_mask);
            self.cam_drv.startCapture(true) catch return false;
            defer self.cam_drv.stopCapture(65_536) catch {};
            for (0..poll_limit) |_| {
                const ints = self.mmio.read32(v.base_addr + v.off_ints);
                if ((ints & v.int_axi_err) != 0) return false;
                if ((ints & (v.int_fme | v.int_eof)) != 0) return true;
            }
            return false;
        }

        fn stopCameraRails(self: *Self, uptime_ms: u64) void {
            _ = setCameraFlash(self.mmio, .shutdown, 0, false);
            const cam_i2c = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
            self.cam_drv.i2c_bus = cam_i2c;
            if (comptime use_emu_camera_bridge) {
                self.cam_drv.setStreaming(false) catch {};
            } else {
                self.cam_drv.stopCapture(65_536) catch {};
                const imx = board.camera_mipi_vin.imx708;
                const standby_tx = [3]u8{ @truncate(imx.reg_mode_select >> 8), @truncate(imx.reg_mode_select & 0xFF), 0x00 };
                cam_i2c.write(imx.address, &standby_tx) catch {};
            }
            var cam_pwr_pin = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.camera.pwr_en);
            cam_pwr_pin.writeHigh(false);
            self.mmio.barrier();
            self.cam_powered = false;
            self.cam_self_powered = false;
            self.cam_ready = false;
            self.cam_has_raw_bayer = false;
            self.cam_has_powered_off = true;
            self.cam_last_pwr_off_ms = uptime_ms;
        }

        fn pollCamera(self: *Self, runtime: *const FwOs.Os, uptime_ms: u64, camera_app: *CameraMod.CameraApp) void {
            const on_camera = if (runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "camera") else false;
            const want_camera = on_camera and camera_app.screen == .viewfinder;
            var cam_pwr_pin = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.camera.pwr_en);
            const ext_powered = cam_pwr_pin.readHigh() and !self.cam_self_powered;

            if (!want_camera and !ext_powered) {
                self.cam_thermal_throttled = false;
                if (self.cam_powered) self.stopCameraRails(uptime_ms);
                return;
            }
            if (self.cam_thermal_throttled) return;

            if (!self.cam_powered) {
                if (!ext_powered) {
                    // Enforce >= 500 ms off-time for C367 discharge before re-enabling CAM_PWR_EN.
                    if (self.cam_has_powered_off and uptime_ms -| self.cam_last_pwr_off_ms < cam_c367_discharge_off_ms) {
                        return;
                    }
                    // Assert PERIPH_5V_EN (P501) BEFORE CAM_PWR_EN (P415) so U317 input rail is live.
                    var periph_5v = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.power.periph_5v_en);
                    periph_5v.writeHigh(true);
                    self.mmio.barrier();
                    cam_pwr_pin.writeHigh(true);
                    self.mmio.barrier();
                    self.cam_self_powered = true;
                }
                self.cam_powered = true;
                self.cam_pwr_on_ms = uptime_ms;
                self.cam_ready = false;
                self.cam_has_raw_bayer = false;
                if (!ext_powered) return;
            }

            // Enforce <= 30 s U317 CAM_3V3 thermal burst cap unconditionally (even if externally powered).
            if (uptime_ms -| self.cam_pwr_on_ms >= cam_max_burst_ms) {
                self.stopCameraRails(uptime_ms);
                self.cam_thermal_throttled = true;
                return;
            }

            if (!self.cam_ready) {
                // Wait >= 215 ms for CAM_PWUP (R374=220k/C367=1uF + 50 ms SCCB settle).
                if (!ext_powered and uptime_ms -| self.cam_pwr_on_ms < cam_pwup_settle_ms) return;
                self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
                if (comptime use_emu_camera_bridge) {
                    ungateMstpBit(self.mmio, mstpcrc_addr, mstp_ceu_bit);
                    self.cam_drv.probeImx708() catch return;
                    self.cam_drv.setStreaming(true) catch return;
                } else {
                    self.cam_drv.configurePipeline(.{
                        .lanes = 2,
                        .csi_data_type = board.camera_mipi_vin.vin0.csi_dt_raw8,
                        .width = board.camera_ceu_driver.preview_width,
                        .height = board.camera_ceu_driver.preview_height,
                        .stride_px = board.camera_ceu_driver.preview_width,
                        .mb1_addr = @intCast(sdram_cam_dma_base),
                        .bypass_csc = true,
                        .continuous = false,
                        .poll_limit = 2_000_000,
                    }) catch return;
                    self.cam_drv.initImx708Sccb(
                        board.camera_ceu_driver.preview_width,
                        board.camera_ceu_driver.preview_height,
                        true,
                    ) catch return;
                }
                self.cam_ready = true;
                camera_app.sensor_ctrl.attachBackend(true);
                if (camera_app.sensor_ctrl.state == .off) camera_app.onEnter();
            }

            self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
            const next_ae = if (comptime use_emu_camera_bridge) self.cam_drv.pollAeTelemetry() else self.pollMipiImx708Ae();
            if (next_ae.exposure_us != self.last_ae.exposure_us or
                next_ae.iso != self.last_ae.iso or
                next_ae.aperture_tenths != self.last_ae.aperture_tenths)
            {
                self.last_ae = next_ae;
                camera_app.handleAction(.{ .update_ae = .{
                    .exposure_us = next_ae.exposure_us,
                    .iso = next_ae.iso,
                    .aperture_tenths = next_ae.aperture_tenths,
                } });
            }
            if (builtin.os.tag == .freestanding) {
                const dma_buf: *[board.camera_ceu_driver.preview_bytes]u8 = @ptrFromInt(sdram_cam_dma_base);
                const captured = if (comptime use_emu_camera_bridge)
                    if (self.cam_drv.capturePreview224(dma_buf, @intCast(sdram_cam_dma_base))) |_| true else |_| false
                else
                    self.captureMipiVinFrame(2_000_000);
                if (captured) {
                    self.cam_has_raw_bayer = true;
                    media_hooks_mod.bayerRggb8ToPreviewLuma(dma_buf, board.camera_ceu_driver.preview_width, board.camera_ceu_driver.preview_height, &camera_app.preview_luma, CameraMod.CameraApp.preview_w, CameraMod.CameraApp.preview_h);
                    if (!camera_app.has_preview) camera_app.dirty_refresh = .quality_gc16;
                    camera_app.has_preview = true;
                } else if (comptime !use_emu_camera_bridge) {
                    // Reset cam_ready on MIPI/VIN0 capture error so Frame 2+ cleanly re-arms CSI-2/VIN0.
                    self.cam_ready = false;
                }
            }
        }

        pub fn reloadBooksLibrary(self: *Self, reader_app: *ReaderMod.ReaderApp) void {
            Media.reloadBooksLibrary(self, reader_app);
        }

        fn clearMountedMedia(self: *Self, reader_app: *ReaderMod.ReaderApp, dap_app: *DapMod.DapApp) void {
            self.sd_photos_count = 0;
            self.sd_books_count = 0;
            self.sd_music_count = 0;
            self.music_file_count = 0;
            self.wav_streaming = false;
            self.wav_info = null;
            self.aiff_info = null;
            self.flac_dec = null;
            self.mp3_active = false;
            if (builtin.os.tag == .freestanding) DapMod.PcmStagingRing.hardware().stopStream();
            _ = reader_app.syncLibraryFromSd(&.{});
            _ = dap_app.syncLibraryFromSd(&.{});
        }

        /// Services active PCM decoder pumping against `DapApp.playback`:
        /// - `.playing`: pumps frames into `ring`, re-arming `stream_active = 1` on resume from `.paused`.
        /// - `.paused`: pauses pumping and clears `stream_active = 0` while preserving active decoders & cursor.
        /// - `.stopped`: tears down all decoders and stops the ring stream.
        pub fn servicePlaybackStream(
            self: *Self,
            playback: @FieldType(DapMod.DapApp, "playback"),
            ring: DapMod.PcmStagingRing,
            file_bytes: []const u8,
        ) void {
            if (!self.wav_streaming) return;
            switch (playback) {
                .playing => {
                    const was_paused = ring.ctrl.stream_active == 0;
                    Media.pumpWavFramesInto(self, ring, file_bytes, 256);
                    if (was_paused and self.wav_streaming) {
                        ring.ctrl.stream_active = 1;
                        self.mmio.barrier();
                    }
                },
                .paused => {
                    if (ring.ctrl.stream_active != 0) ring.stopStream();
                },
                .stopped => {
                    self.wav_streaming = false;
                    self.wav_info = null;
                    self.flac_dec = null;
                    self.aiff_info = null;
                    self.mp3_active = false;
                    ring.stopStream();
                },
            }
        }

        /// Coordinates live TLV320ADC5120 wake + CPU1 SSIE1 RX Mic VU metering
        /// (`ring.setMicCapture`) with honest WAV clip persistence: if no RX PCM
        /// frames arrived via `feedMicRxFramesI32`, stopping rolls back `.saved`
        /// cleanly to `.idle` with `.backend_unavailable` instead of saving an empty file.
        pub fn serviceMicRecorder(
            self: *Self,
            dap_app: *DapMod.DapApp,
            ring: DapMod.PcmStagingRing,
        ) void {
            if (!dap_app.recorder.backend_attached) {
                if (self.mic_capture_active) {
                    self.rec_writer = null;
                    self.rec_written_bytes = 0;
                    ring.setMicCapture(false);
                    self.mic_capture_active = false;
                }
                if (dap_app.recorder.state == .recording or dap_app.recorder.state == .paused) {
                    dap_app.recorder.state = .idle;
                    dap_app.recorder.elapsed_ms = 0;
                    dap_app.recorder.peak_dbfs_tenths = null;
                    dap_app.recorder.last_error = .backend_unavailable;
                    dap_app.dirty_refresh = .fast_du;
                }
                return;
            }
            const want_mic = dap_app.recorder.state == .recording;
            if (want_mic != self.mic_capture_active) {
                if (want_mic) {
                    self.ensureMicAdcAwake();
                    Media.beginMicRecording(self);
                } else {
                    Media.finishMicRecording(self) catch |err| {
                        if (err == media_hooks_mod.MicRecordError.WriteFailed) {
                            self.recordStorageWriteFailure(error.DiskFull);
                        }
                        if (dap_app.recorder.state == .saved) {
                            dap_app.recorder.saved_clips -|= 1;
                            dap_app.recorder.state = .idle;
                            dap_app.recorder.elapsed_ms = 0;
                            dap_app.recorder.peak_dbfs_tenths = null;
                            dap_app.recorder.last_error = .backend_unavailable;
                            dap_app.dirty_refresh = .fast_du;
                        }
                    };
                }
                ring.setMicCapture(want_mic);
                self.mic_capture_active = want_mic;
            }
        }

        pub fn pollFast(
            self: *Self,
            runtime: *FwOs.Os,
            uptime_ms: u64,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
            dap_app: *DapMod.DapApp,
            launcher_app: *const LauncherMod.LauncherApp,
            reader_app: *ReaderMod.ReaderApp,
        ) void {
            if (!self.attached) return;
            self.last_uptime_ms = uptime_ms;
            var changed = false;

            _ = self.relay_seq.step(self.mmio, uptime_ms);

            const fl = runtime.compositor.frontlight;
            if (fl.cool != self.last_fl_cool or fl.warm != self.last_fl_warm or fl.enabled != self.last_fl_enabled) {
                self.syncFrontlightGpt10(runtime);
                changed = true;
            }

            if (builtin.os.tag == .freestanding) {
                const ring = DapMod.PcmStagingRing.hardware();
                if (self.sleep_timer.isActive()) {
                    const dt: u32 = @intCast(@min(uptime_ms -| self.last_sleep_tick_ms, 1000));
                    const act = self.sleep_timer.tick(dt);
                    ring.setFadeGainQ30(self.sleep_timer.fadeGainQ30());
                    if (act == .pause_now) {
                        if (dap_app.playback == .playing) {
                            dap_app.handleAction(.toggle_play_pause);
                        }
                        ring.stopStream();
                        runtime.services.audio.stop() catch {};
                    }
                }
                self.last_sleep_tick_ms = uptime_ms;
                self.servicePlaybackStream(dap_app.playback, ring, media_hooks_mod.wavScratchBuf());
                self.serviceMicRecorder(dap_app, ring);
            }

            if (self.sd_svc.isMounted() and !settings_app.storage.sd_mounted) {
                _ = self.flushDeviceStateIfDirty(true);
                self.rebindIoPtrs();
                self.sd_svc.safeEject();
                self.sd_hw.powerDownRails();
                self.sd_safe_ejected = true;
                self.clearMountedMedia(reader_app, dap_app);
                self.pushStorageToApps(runtime, settings_app, camera_app);
                changed = true;
            } else if (self.sd_safe_ejected and !self.sd_hw.isCardInserted()) {
                self.rebindIoPtrs();
                _ = self.sd_svc.pollCardDetect(self.sd_mount_opts);
                self.sd_safe_ejected = false;
                self.pushStorageToApps(runtime, settings_app, camera_app);
                changed = true;
            }

            if (self.sd_svc.isMounted() and self.flushDeviceStateIfDirty(false)) {
                self.pushStorageToApps(runtime, settings_app, camera_app);
                changed = true;
            }

            if (changed) self.publishMirror(camera_app, launcher_app);
        }

        pub fn poll(
            self: *Self,
            runtime: *FwOs.Os,
            uptime_ms: u64,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
            dap_app: *DapMod.DapApp,
            launcher_app: *LauncherMod.LauncherApp,
            reader_app: *ReaderMod.ReaderApp,
        ) void {
            if (!self.attached) return;
            self.pollFast(runtime, uptime_ms, settings_app, camera_app, dap_app, launcher_app, reader_app);

            if (!self.sd_safe_ejected or !self.sd_hw.isCardInserted()) {
                self.rebindIoPtrs();
                switch (self.sd_svc.pollCardDetect(self.sd_mount_opts)) {
                    .mounted => self.mountAndRestore(runtime, settings_app, camera_app, dap_app, launcher_app, reader_app),
                    .hot_ejected => {
                        self.sd_hw.powerDownRails();
                        self.sd_hw.card_initialized = false;
                        self.sd_safe_ejected = false;
                        self.clearMountedMedia(reader_app, dap_app);
                        self.pushStorageToApps(runtime, settings_app, camera_app);
                    },
                    .mount_failed => self.pushStorageToApps(runtime, settings_app, camera_app),
                    .unchanged => {},
                }
            }

            if (self.sd_svc.isMounted()) {
                const sig = computeRecentSig(launcher_app);
                if (sig != self.last_recent_sig and launcher_app.recent_feed.count > 0) {
                    self.persistRecentState(launcher_app);
                    self.pushStorageToApps(runtime, settings_app, camera_app);
                }
            }

            Radios.pollRadios(self, runtime, uptime_ms, settings_app, dap_app);
            self.pollCamera(runtime, uptime_ms, camera_app);
            self.pollSensors();
            self.publishMirror(camera_app, launcher_app);
        }

        pub fn publishMirror(
            self: *Self,
            camera_app: *const CameraMod.CameraApp,
            launcher_app: *const LauncherMod.LauncherApp,
        ) void {
            if (builtin.os.tag != .freestanding) return;
            self.mirror_seq +%= 1;
            const st = self.sd_svc.stats;
            const mirror: board.ipc_layout.HwServicesIpcMirror = .{
                .magic = board.ipc_layout.hw_services_mirror_magic,
                .seq = self.mirror_seq,
                .sd_present = @intFromBool(st.sd_present),
                .sd_mounted = @intFromBool(st.sd_mounted),
                .sd_stats_valid = @intFromBool(st.stats_valid),
                .sd_safe_ejected = @intFromBool(self.sd_safe_ejected),
                .sd_total_mib = st.sd_total_mib,
                .sd_free_mib = st.sd_free_mib,
                .sd_free_kb = st.sd_free_kb,
                .sd_photos_count = self.sd_photos_count,
                .sd_books_count = self.sd_books_count,
                .sd_music_count = self.sd_music_count,
                .sd_state_loaded_mask = self.sd_state_loaded_mask,
                .wifi_connected = @intFromBool(self.last_wifi.connected),
                .wifi_rssi_dbm = self.last_wifi.rssi_dbm orelse 0,
                .wifi_noise_dbm = self.last_wifi.noise_floor_dbm orelse 0,
                .wifi_snr_db = self.last_wifi.computedSnrDb() orelse 0,
                .wifi_channel = self.last_wifi.channel orelse 0,
                .wifi_valid = @intFromBool(self.last_wifi.rssi_dbm != null),
                .wifi_rate_mbps = self.last_wifi.link_rate_mbps orelse 0,
                .bt_connected = @intFromBool(self.last_bt.connected),
                .bt_rssi_dbm = self.last_bt.rssi_dbm orelse 0,
                .bt_tx_power_dbm = self.last_bt.tx_power_dbm orelse 0,
                .bt_snr_db = self.last_bt.snr_db orelse 0,
                .bt_lq_pct = self.last_bt.link_quality_pct orelse 0,
                .bt_peer_batt_pct = self.last_bt.peer_battery_pct orelse 0xFF,
                .bt_bitrate_kbps = self.last_bt.bitrate_kbps orelse 0,
                .bt_valid = @intFromBool(self.last_bt.rssi_dbm != null),
                .cam_backend_ready = @intFromBool(self.cam_ready),
                .cam_has_preview = @intFromBool(camera_app.has_preview),
                .cam_captures_saved = self.cam_captures_saved,
                .cam_exposure_us = self.last_ae.exposure_us orelse 0,
                .cam_iso = self.last_ae.iso orelse 0,
                .fl_cool_lvl = if (self.last_fl_cool == 0xFF) 0 else self.last_fl_cool,
                .fl_warm_lvl = if (self.last_fl_warm == 0xFF) 0 else self.last_fl_warm,
                .recent_count = @intCast(@min(launcher_app.recent_feed.count, 255)),
                .cam_aperture_tenths = self.last_ae.aperture_tenths orelse 0,
                .sd_saves_count = self.sd_saves_count,
            };
            const base: usize = board.ipc_layout.mailbox_header.base + board.ipc_layout.hw_services_mirror_offset;
            const words: *const [16]u32 = @ptrCast(@alignCast(&mirror));
            for (words, 0..) |w, i| self.mmio.write32(base + i * 4, w);
            self.mmio.barrier();
        }

        fn computeRecentSig(launcher_app: *const LauncherMod.LauncherApp) u64 {
            var h = std.hash.Wyhash.init(0x5241_3852);
            h.update(&.{@intCast(@min(launcher_app.recent_feed.count, 255))});
            for (launcher_app.recent_feed.items[0..launcher_app.recent_feed.count]) |it| {
                h.update(&.{@backingInt(it.kind)});
                h.update(it.appId());
                h.update(it.label());
            }
            return h.final();
        }
    };
}

test {
    _ = board_controls_mod;
    _ = media_hooks_mod;
    _ = radio_hooks_mod;
}

const TestMockMmio = struct {
    mstpcre: u32 = mstp_gpt10_bit, // GPT10 starts clock-gated
    gpt10_writes: u32 = 0,
    gpt10_written_while_gated: bool = false,
    rx_seq: []const u8 = &.{},
    rx_idx: usize = 0,

    fn bus(self: *TestMockMmio) board.hal_mmio.MmioBus {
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

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *TestMockMmio = @ptrCast(@alignCast(ptr));
        const off = addr & 0xFF;
        if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) | board.hal_mmio.riic.icsr2_stop;
        if (off == board.hal_mmio.riic.off_iccr2) return 0;
        if (off == board.hal_mmio.riic.off_icdrr) {
            if (self.rx_idx == 0) {
                self.rx_idx = 1;
                return 0x00;
            }
            const pos = self.rx_idx - 1;
            self.rx_idx += 1;
            return if (pos < self.rx_seq.len) self.rx_seq[pos] else 0x00;
        }
        return 0;
    }

    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *TestMockMmio = @ptrCast(@alignCast(ptr));
        if ((addr & 0xFF) == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_st) != 0) {
            self.rx_idx = 0;
        }
    }

    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *TestMockMmio = @ptrCast(@alignCast(ptr));
        if (addr == mstpcre_addr) return self.mstpcre;
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *TestMockMmio = @ptrCast(@alignCast(ptr));
        if (addr == mstpcre_addr) {
            self.mstpcre = val;
            return;
        }
        const gpt10_base = board.hal_mmio.timers.gptBase(10).?;
        if (addr >= gpt10_base and addr < gpt10_base + 0x100) {
            if ((self.mstpcre & mstp_gpt10_bit) != 0) self.gpt10_written_while_gated = true;
            self.gpt10_writes += 1;
        }
    }

    fn bar(_: *anyopaque) void {}
};

const TestStubOs = struct {
    pub const Os = struct {
        compositor: struct {
            frontlight: struct { cool: u8 = 40, warm: u8 = 35, enabled: bool = true } = .{},
        } = .{},
    };
};

const TestStubComms = @import("fw_drv_comms");

const TestStubSettings = struct {
    pub const connectivity = struct {
        pub const max_wifi_aps: usize = 4;
        pub const max_bt_devices: usize = 4;
        pub const WifiSecurity = enum(u8) { open, wpa2, wpa3 };
        pub const BtCodec = enum(u8) { sbc, aac, aptx, aptx_hd, ldac };
    };
    pub const RadioControlHook = struct {};
    pub const SettingsApp = struct {};
};

const TestStubCamera = struct {
    pub const gallery = struct {
        pub const max_photos: usize = 4;
        pub const max_path_len: usize = 64;
        pub const CaptureRequest = struct { path: []const u8 = "", timestamp_s: u32 = 0 };
        pub const CaptureError = error{ CaptureUnavailable, SdNotMounted, StorageFull };
    };
    pub const PhotoEntry = struct {};
    pub const PhotoPixels = struct { pixels: []const u8 = &.{}, width: u16 = 0, height: u16 = 0 };
    pub const CameraApp = struct {
        pub const preview_w: u16 = 8;
        pub const preview_h: u16 = 8;
        has_preview: bool = false,
        preview_luma: [64]u8 = @splat(0),
    };
};

const TestStubLauncher = struct {
    pub const RadioControlHook = struct {};
    pub const LauncherApp = struct {};
};

const TestStubReader = struct {
    pub const SdBookEntry = struct { name: []const u8 = "", file_size_bytes: u32 = 0, is_dir: bool = false };
    pub const ReaderApp = struct {};
};

const TestStubDap = struct {
    pub const PlaybackState = enum(u8) { stopped, playing, paused };
    pub const RepeatMode = enum(u8) { off, all, one };
    pub const TrackLoadError = error{ LoaderUnavailable, SdNotMounted, TrackNotFound, BufferTooSmall, UnsupportedFormat, IoFailed };
    pub const LoadedTrackInfo = struct {
        track_id: u32 = 0,
        codec: ?enum { wav, flac, mp3, aiff } = null,
        sample_rate_hz: u32 = 0,
        channels: u8 = 0,
        bits_per_sample: u8 = 0,
        duration_ms: u32 = 0,
        total_bytes: usize = 0,
        pcm_data_offset: usize = 0,
        pcm_data_len: usize = 0,
    };
    pub const library = struct {
        pub const Codec = enum { wav, flac, mp3, aiff };
        pub const TrackMeta = struct { id: u32 = 0 };
        pub const TrackSpec = struct {
            id: u32 = 0,
            title: []const u8 = "",
            artist: []const u8 = "",
            album: []const u8 = "",
            folder: []const u8 = "",
            codec: Codec = .wav,
            sample_rate_hz: u32 = 0,
            bit_depth: u8 = 0,
            duration_ms: u32 = 0,
            track_no: u16 = 0,
        };
    };
    pub const output = struct {
        pub const OutputRoute = enum(u8) { se_3_5mm, bal_4_4mm, bluetooth, usb_dac };
        pub const AmpMode = enum(u8) { portable, desktop };
    };
    pub const dsp = struct {
        pub const EqPreset = enum(u8) { flat, reference, bass_boost, vocal, classical, jazz, rock, electronic, warm_tube, custom };
        pub const DacFilterPreset = enum(u3) {
            minimum_phase = 0,
            linear_phase_fast_apodizing = 1,
            linear_phase_fast = 2,
            linear_phase_fast_low_ripple = 3,
            linear_phase_slow = 4,
            minimum_phase_fast = 5,
            minimum_phase_slow = 6,
            minimum_phase_slow_low_dispersion = 7,
        };
        pub const VolumeControl = struct {
            pub const max_step: u8 = 199;
            pub const se_route_cap_step: u8 = 155;
            step: u8 = 120,
            limit_step: u8 = max_step,
            pub fn setLimit(self: *@This(), cap: u8) void {
                self.limit_step = @min(cap, max_step);
                if (self.step > self.limit_step) self.step = self.limit_step;
            }
            pub fn setStep(self: *@This(), target: u8) void {
                self.step = @min(target, self.limit_step);
            }
        };
    };
    pub const PcmStagingRing = struct {
        ctrl: *volatile board.ipc_layout.PcmStagingCtrl,
        words: [*]volatile u32,
        cap_words: u32,

        pub fn fromSlice(ctrl: *board.ipc_layout.PcmStagingCtrl, buf: []u32) @This() {
            return .{ .ctrl = ctrl, .words = buf.ptr, .cap_words = @intCast(buf.len) };
        }
        pub fn stopStream(self: *const @This()) void {
            self.ctrl.stream_active = 0;
        }
        pub fn setMicCapture(self: *const @This(), enabled: bool) void {
            self.ctrl.mic_capture_en = @intFromBool(enabled);
        }
        pub fn availableWords(self: *const @This()) u32 {
            const used = self.ctrl.head_words -% self.ctrl.tail_words;
            return if (used > self.cap_words) 0 else used;
        }
        pub fn freeWords(self: *const @This()) u32 {
            return self.cap_words -| self.availableWords();
        }
        pub fn writeStereoFrame(self: *const @This(), left: i32, right: i32) bool {
            if (self.freeWords() < 2) return false;
            const mask = self.cap_words - 1;
            const h = self.ctrl.head_words;
            self.words[@intCast(h & mask)] = @bitCast(left);
            self.words[@intCast((h +% 1) & mask)] = @bitCast(right);
            self.ctrl.head_words = h +% 2;
            return true;
        }
    };
    pub const DapApp = struct {
        playback: PlaybackState = .stopped,
        repeat: RepeatMode = .off,
        dirty_refresh: enum(u8) { none, fast_du } = .none,
        out_ctrl: struct {
            route: output.OutputRoute = .se_3_5mm,
            amp_mode: output.AmpMode = .portable,
            pub fn setRoute(self: *@This(), r: output.OutputRoute) void {
                self.route = r;
            }
        } = .{},
        dsp_state: struct {
            preset: dsp.EqPreset = .flat,
            dac_filter: dsp.DacFilterPreset = .linear_phase_fast_apodizing,
            volume: dsp.VolumeControl = .{},
            applied_preset_count: u32 = 0,
            pub fn applyPreset(self: *@This(), p: dsp.EqPreset) void {
                self.preset = p;
                self.applied_preset_count += 1;
            }
        } = .{},
        recorder: struct {
            backend_attached: bool = true,
            state: enum(u8) { idle, recording, paused, saved } = .idle,
            elapsed_ms: u32 = 0,
            peak_dbfs_tenths: ?i16 = null,
            last_error: enum(u8) { none, backend_unavailable } = .none,
            saved_clips: u32 = 0,
        } = .{},
    };
};

test "servicePlaybackStream preserves decoders across Pause -> Resume and tears down on Stopped" {
    const Svc = HwServices(
        TestStubOs,
        TestStubComms,
        TestStubSettings,
        TestStubCamera,
        TestStubDap,
        TestStubLauncher,
        TestStubReader,
    );

    // Build an 8-frame 16-bit stereo 48 kHz WAV (44 + 32 = 76 bytes).
    var wav_bytes: [76]u8 = @splat(0);
    @memcpy(wav_bytes[0..4], "RIFF");
    std.mem.writeInt(u32, wav_bytes[4..8], 68, .little);
    @memcpy(wav_bytes[8..12], "WAVE");
    @memcpy(wav_bytes[12..16], "fmt ");
    std.mem.writeInt(u32, wav_bytes[16..20], 16, .little);
    std.mem.writeInt(u16, wav_bytes[20..22], 1, .little);
    std.mem.writeInt(u16, wav_bytes[22..24], 2, .little);
    std.mem.writeInt(u32, wav_bytes[24..28], 48_000, .little);
    std.mem.writeInt(u32, wav_bytes[28..32], 192_000, .little);
    std.mem.writeInt(u16, wav_bytes[32..34], 4, .little);
    std.mem.writeInt(u16, wav_bytes[34..36], 16, .little);
    @memcpy(wav_bytes[36..40], "data");
    std.mem.writeInt(u32, wav_bytes[40..44], 32, .little);
    for (0..8) |i| {
        const s: i16 = @intCast((i + 1) * 512);
        std.mem.writeInt(i16, wav_bytes[44 + i * 4 ..][0..2], s, .little);
        std.mem.writeInt(i16, wav_bytes[44 + i * 4 + 2 ..][0..2], -s, .little);
    }

    var mmio_mock = TestMockMmio{};
    var dapp = TestStubDap.DapApp{ .playback = .playing, .repeat = .off };
    var svc = Svc{
        .mmio = mmio_mock.bus(),
        .wav_streaming = true,
        .wav_loaded_len = wav_bytes.len,
        .wav_info = try board.wav_parser.parseWavHeader(&wav_bytes),
        .dap_app_ptr = &dapp,
    };

    // Ring holds 4 stereo frames (8 u32 words) so first pump stops at frame 4.
    var ctrl = board.ipc_layout.PcmStagingCtrl{ .stream_active = 1 };
    var ring_words: [8]u32 = @splat(0);
    const ring = TestStubDap.PcmStagingRing.fromSlice(&ctrl, &ring_words);

    svc.servicePlaybackStream(.playing, ring, &wav_bytes);
    try std.testing.expectEqual(@as(u64, 4), svc.wav_frame_cursor);
    try std.testing.expectEqual(@as(u32, 8), ctrl.head_words);
    try std.testing.expectEqual(@as(u8, 1), ctrl.stream_active);

    // Pause: clears stream_active but preserves wav_streaming, wav_info, and exact cursor.
    svc.servicePlaybackStream(.paused, ring, &wav_bytes);
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);
    try std.testing.expect(svc.wav_streaming);
    try std.testing.expect(svc.wav_info != null);
    try std.testing.expectEqual(@as(u64, 4), svc.wav_frame_cursor);

    // Consumer drains buffered words while paused; paused poll must not pump new frames.
    ctrl.tail_words = ctrl.head_words;
    svc.servicePlaybackStream(.paused, ring, &wav_bytes);
    try std.testing.expectEqual(@as(u64, 4), svc.wav_frame_cursor);
    try std.testing.expectEqual(@as(u32, 8), ctrl.head_words);

    // Resume: seamlessly pumps remaining frames 4..8 and re-arms stream_active = 1.
    svc.servicePlaybackStream(.playing, ring, &wav_bytes);
    try std.testing.expectEqual(@as(u64, 8), svc.wav_frame_cursor);
    try std.testing.expectEqual(@as(u32, 16), ctrl.head_words);
    try std.testing.expectEqual(@as(u8, 1), ctrl.stream_active);
    try std.testing.expect(svc.wav_streaming);

    // Stop: tears down decoder state and clears stream_active.
    svc.mp3_active = true;
    svc.servicePlaybackStream(.stopped, ring, &wav_bytes);
    try std.testing.expect(!svc.wav_streaming);
    try std.testing.expect(svc.wav_info == null);
    try std.testing.expect(!svc.mp3_active);
    try std.testing.expectEqual(@as(u8, 0), ctrl.stream_active);
}

test "frontlight manual slider engages manual_override and pollSensors ungates GPT10" {
    const Svc = HwServices(
        TestStubOs,
        TestStubComms,
        TestStubSettings,
        TestStubCamera,
        TestStubDap,
        TestStubLauncher,
        TestStubReader,
    );

    const exp: u4 = 3;
    const mant: u20 = 0x12345;
    const cnt: u4 = 5;
    const crc = computeOpt4001Crc(exp, mant, cnt);
    const hi: u16 = (@as(u16, exp) << 12) | @as(u16, @intCast(mant >> 8));
    const lo: u16 = (@as(u16, @intCast(mant & 0xFF)) << 8) | (@as(u16, cnt) << 4) | crc;

    var mmio_mock = TestMockMmio{
        .mstpcre = mstp_gpt10_bit,
        .rx_seq = &.{ @truncate(hi >> 8), @truncate(hi), @truncate(lo >> 8), @truncate(lo) },
    };
    var svc = Svc{ .mmio = mmio_mock.bus() };
    var os = TestStubOs.Os{};

    // Initial boot sync keeps auto-brightness active.
    svc.syncFrontlightGpt10(&os);
    try std.testing.expect(svc.fl_ctrl.isAutoActive());
    try std.testing.expect(!mmio_mock.gpt10_written_while_gated);

    // Re-gate GPT10 (simulating PowerGovernor); pollSensors must ungate before writing GPT10.
    mmio_mock.mstpcre = mstp_gpt10_bit;
    const writes_before_auto = mmio_mock.gpt10_writes;
    svc.pollSensors();
    try std.testing.expect(svc.last_als_mlux != null);
    try std.testing.expectEqual(@as(u32, 0), mmio_mock.mstpcre & mstp_gpt10_bit);
    try std.testing.expect(!mmio_mock.gpt10_written_while_gated);
    try std.testing.expect(mmio_mock.gpt10_writes > writes_before_auto);

    // Manual slider adjustment engages manual_override so OPT4001 no longer clobbers GPT10.
    os.compositor.frontlight.cool = 80;
    os.compositor.frontlight.warm = 20;
    svc.syncFrontlightGpt10(&os);
    try std.testing.expect(svc.fl_ctrl.manual_override);
    try std.testing.expect(!svc.fl_ctrl.isAutoActive());

    const writes_after_manual = mmio_mock.gpt10_writes;
    const manual_mw = svc.last_fl_power_mw;
    svc.pollSensors();
    try std.testing.expectEqual(writes_after_manual, mmio_mock.gpt10_writes);
    try std.testing.expectEqual(manual_mw, svc.last_fl_power_mw);

    // Explicit auto-mode re-enable clears manual_override.
    svc.setFrontlightAuto(true);
    try std.testing.expect(svc.fl_ctrl.isAutoActive());
}

test "restoreDapStateRecord restores eq_preset, dac_filter, route, and SE-clamped volume" {
    const Svc = HwServices(
        TestStubOs,
        TestStubComms,
        TestStubSettings,
        TestStubCamera,
        TestStubDap,
        TestStubLauncher,
        TestStubReader,
    );

    // 3.5mm SE route must clamp restored volume at se_route_cap_step (155) even if DEVICE.JSN had 0 dB.
    var dapp = TestStubDap.DapApp{};
    Svc.restoreDapStateRecord(&dapp, .{
        .volume_half_db = 0,
        .route = @backingInt(TestStubDap.output.OutputRoute.se_3_5mm),
        .eq_preset = @backingInt(TestStubDap.dsp.EqPreset.vocal),
        .dac_filter = @backingInt(TestStubDap.dsp.DacFilterPreset.minimum_phase_slow),
    });
    try std.testing.expectEqual(TestStubDap.output.OutputRoute.se_3_5mm, dapp.out_ctrl.route);
    try std.testing.expectEqual(TestStubDap.dsp.VolumeControl.se_route_cap_step, dapp.dsp_state.volume.step);
    try std.testing.expectEqual(TestStubDap.dsp.EqPreset.vocal, dapp.dsp_state.preset);
    try std.testing.expectEqual(TestStubDap.dsp.DacFilterPreset.minimum_phase_slow, dapp.dsp_state.dac_filter);

    // 4.4mm BAL route allows full range up to 199; invalid enum bytes are ignored safely.
    var dapp_bal = TestStubDap.DapApp{};
    Svc.restoreDapStateRecord(&dapp_bal, .{
        .volume_half_db = -10,
        .route = @backingInt(TestStubDap.output.OutputRoute.bal_4_4mm),
        .eq_preset = 0xFE,
        .dac_filter = 0xFF,
    });
    try std.testing.expectEqual(TestStubDap.output.OutputRoute.bal_4_4mm, dapp_bal.out_ctrl.route);
    try std.testing.expectEqual(@as(u8, 189), dapp_bal.dsp_state.volume.step);
    try std.testing.expectEqual(TestStubDap.dsp.EqPreset.flat, dapp_bal.dsp_state.preset);
    try std.testing.expectEqual(TestStubDap.dsp.DacFilterPreset.linear_phase_fast_apodizing, dapp_bal.dsp_state.dac_filter);
}

test "serviceMicRecorder activates live SSIE1 mic capture and rolls back empty clips honestly on stop" {
    const Svc = HwServices(
        TestStubOs,
        TestStubComms,
        TestStubSettings,
        TestStubCamera,
        TestStubDap,
        TestStubLauncher,
        TestStubReader,
    );

    var mmio_mock = TestMockMmio{};
    var svc = Svc{ .mmio = mmio_mock.bus() };
    var dapp = TestStubDap.DapApp{};
    var ctrl = board.ipc_layout.PcmStagingCtrl{};
    var ring_words: [8]u32 = @splat(0);
    const ring = TestStubDap.PcmStagingRing.fromSlice(&ctrl, &ring_words);

    // 1. Without CPU1 audio backend attached, recording is rejected immediately.
    dapp.recorder.backend_attached = false;
    dapp.recorder.state = .recording;
    dapp.recorder.elapsed_ms = 250;
    svc.serviceMicRecorder(&dapp, ring);
    try std.testing.expectEqual(@as(u8, 0), ctrl.mic_capture_en);
    try std.testing.expect(!svc.mic_capture_active);
    try std.testing.expectEqual(.idle, dapp.recorder.state);
    try std.testing.expectEqual(@as(u32, 0), dapp.recorder.elapsed_ms);
    try std.testing.expectEqual(.backend_unavailable, dapp.recorder.last_error);

    // 2. With CPU1 audio backend attached, recording activates SSIE1 RX capture for live Mic VU.
    dapp.recorder.backend_attached = true;
    dapp.recorder.last_error = .none;
    dapp.recorder.state = .recording;
    svc.serviceMicRecorder(&dapp, ring);
    try std.testing.expectEqual(@as(u8, 1), ctrl.mic_capture_en);
    try std.testing.expect(svc.mic_capture_active);

    // 3. Stopping without any RX PCM frames fed honestly rolls back saved_clips and sets backend_unavailable.
    dapp.recorder.saved_clips = 1;
    dapp.recorder.state = .saved;
    svc.serviceMicRecorder(&dapp, ring);
    try std.testing.expectEqual(@as(u8, 0), ctrl.mic_capture_en);
    try std.testing.expect(!svc.mic_capture_active);
    try std.testing.expectEqual(@as(u16, 0), dapp.recorder.saved_clips);
    try std.testing.expectEqual(.idle, dapp.recorder.state);
    try std.testing.expectEqual(.backend_unavailable, dapp.recorder.last_error);
}

test "wakeMicAdcHardware enforces Riic0BusLock and only latches adc_woken when all 4 I2C writes succeed" {
    const Svc = HwServices(
        TestStubOs,
        TestStubComms,
        TestStubSettings,
        TestStubCamera,
        TestStubDap,
        TestStubLauncher,
        TestStubReader,
    );

    const MicAdcMockBus = struct {
        port_in: [16]u32 = @splat(0),
        port_out: [16]u32 = @splat(0),
        iccr2: u8 = 0,
        tx_starts: u32 = 0,
        nack_on_start: u32 = 0,
        tx_bytes: [16]u8 = @splat(0),
        tx_len: usize = 0,

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_iccr2) return s.iccr2;
            if (off == board.hal_mmio.riic.off_icsr2) {
                if (s.nack_on_start != 0 and s.tx_starts == s.nack_on_start) {
                    return board.hal_mmio.riic.icsr2_nackf | board.hal_mmio.riic.icsr2_stop;
                }
                return board.hal_mmio.riic.icsr2_tdre | (1 << 6) | board.hal_mmio.riic.icsr2_stop;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_st) != 0) {
                s.tx_starts += 1;
            } else if (off == board.hal_mmio.riic.off_icdrt and s.tx_len < s.tx_bytes.len) {
                s.tx_bytes[s.tx_len] = val;
                s.tx_len += 1;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                return if (off == board.hal_mmio.port_io.off_pcntr2) s.port_in[bank] else s.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                    s.port_in[bank] = s.port_out[bank];
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var hw: MicAdcMockBus = .{};
    var svc = Svc{ .mmio = hw.bus() };

    // 1. CPU1 holds Riic0BusLock -> wake backs off without latching adc_woken.
    const lock = board.ipc_layout.riic0LockPtr();
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expect(!svc.wakeMicAdcHardware());
    try std.testing.expect(!svc.adc_woken);
    try std.testing.expectEqual(@as(u32, 0), hw.tx_starts);
    lock.releaseCpu1(hw.bus());

    // 2. Transient hardware BusBusy -> fails cleanly without latching adc_woken.
    hw.iccr2 = board.hal_mmio.riic.iccr2_bbsy;
    try std.testing.expect(!svc.wakeMicAdcHardware());
    try std.testing.expect(!svc.adc_woken);
    try std.testing.expectEqual(@as(u32, 0), hw.tx_starts);
    hw.iccr2 = 0;

    // 3. Partial failure (NACK on 3rd register write) -> MUST NOT latch adc_woken.
    hw.nack_on_start = 3;
    try std.testing.expect(!svc.wakeMicAdcHardware());
    try std.testing.expect(!svc.adc_woken);
    try std.testing.expectEqual(@as(u32, 3), hw.tx_starts);

    // 4. Retry once bus is healthy -> all 4 writes succeed and adc_woken latches true.
    hw.nack_on_start = 0;
    hw.tx_starts = 0;
    hw.tx_len = 0;
    try std.testing.expect(svc.wakeMicAdcHardware());
    try std.testing.expect(svc.adc_woken);
    try std.testing.expectEqual(@as(u32, 4), hw.tx_starts);
    try std.testing.expectEqual(@as(usize, 12), hw.tx_len);
    const addr_wr: u8 = @as(u8, tlv320_i2c_addr) << 1;
    try std.testing.expectEqualSlices(u8, &.{
        addr_wr, 0x02, 0x81,
        addr_wr, 0x73, 0xC0,
        addr_wr, 0x74, 0xC0,
        addr_wr, 0x75, 0xE0,
    }, hw.tx_bytes[0..12]);

    // 5. Subsequent call is an idempotent no-op once woken.
    try std.testing.expect(svc.wakeMicAdcHardware());
    try std.testing.expectEqual(@as(u32, 4), hw.tx_starts);
}

test "Rev 1.1 silicon default wires camera_mipi_vin instead of CEU and drains VIN0 on rail stop" {
    try std.testing.expectEqual(build_options.emu_bridges, use_emu_camera_bridge);
    if (comptime use_emu_camera_bridge) return;

    const StubOs = struct {
        pub const Os = struct {
            apps: struct {
                pub fn activeApp(_: *const @This()) ?struct { id: []const u8 } {
                    return .{ .id = "camera" };
                }
            } = .{},
        };
    };
    const StubCamera = struct {
        pub const CameraApp = struct {
            pub const preview_w: usize = 8;
            pub const preview_h: usize = 8;
            screen: enum { viewfinder, gallery } = .viewfinder,
            sensor_ctrl: struct {
                state: enum { off, active } = .off,
                attached: bool = false,
                pub fn attachBackend(self: *@This(), ok: bool) void {
                    self.attached = ok;
                }
            } = .{},
            preview_luma: [preview_w * preview_h]u8 = @splat(0),
            has_preview: bool = false,
            dirty_refresh: enum { none, quality_gc16 } = .none,
            ae_updates: u32 = 0,
            last_iso: ?u16 = null,
            pub fn onEnter(self: *@This()) void {
                self.sensor_ctrl.state = .active;
            }
            pub fn handleAction(self: *@This(), act: anytype) void {
                self.ae_updates += 1;
                self.last_iso = act.update_ae.iso;
            }
        };
        pub const gallery = TestStubCamera.gallery;
        pub const PhotoEntry = TestStubCamera.PhotoEntry;
        pub const PhotoPixels = TestStubCamera.PhotoPixels;
    };

    const Svc = HwServices(StubOs, TestStubComms, TestStubSettings, StubCamera, TestStubDap, TestStubLauncher, TestStubReader);
    try std.testing.expect(@FieldType(Svc, "cam_drv") == board.camera_mipi_vin.MipiVinDriver);

    const MockMipiCamHw = struct {
        mstpcrc: u32 = 0xFFFF_FFFF,
        port_out: [16]u32 = @splat(0),
        csi_mct0: u32 = 0,
        csi_mct3: u32 = 0,
        vin_mb1: u32 = 0,
        vin_ints: u32 = board.camera_mipi_vin.vin0.int_fme,
        vin_mtcstop_writes: u32 = 0,
        ceu_touched: bool = false,
        riic_rx_mode: enum { none, model_id, exp, gain } = .none,
        riic_rx_pos: usize = 0,
        riic_tx_stage: usize = 0,
        riic_last_reg_hi: u8 = 0,
        riic_last_reg_lo: u8 = 0,
        saw_standby_write: bool = false,

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const riic1 = board.hal_mmio.riic.base(1).?;
            if (addr >= riic1 and addr < riic1 + 0x40) {
                const off = addr - riic1;
                if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) | board.hal_mmio.riic.icsr2_stop;
                if (off == board.hal_mmio.riic.off_icdrr) {
                    const pos = s.riic_rx_pos;
                    s.riic_rx_pos += 1;
                    if (pos == 0) return 0;
                    return switch (s.riic_rx_mode) {
                        .model_id => if (pos == 1) 0x07 else 0x08,
                        .exp => if (pos == 1) 0x01 else 0x00,
                        .gain => if (pos == 1) 0x00 else 0x00,
                        .none => 0,
                    };
                }
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const riic1 = board.hal_mmio.riic.base(1).?;
            if (addr >= riic1 and addr < riic1 + 0x40) {
                const off = addr - riic1;
                if (off == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_st) != 0) {
                    s.riic_tx_stage = 0;
                    s.riic_rx_pos = 0;
                } else if (off == board.hal_mmio.riic.off_icdrt) {
                    if (s.riic_tx_stage == 1) s.riic_last_reg_hi = val;
                    if (s.riic_tx_stage == 2) {
                        s.riic_last_reg_lo = val;
                        const reg: u16 = (@as(u16, s.riic_last_reg_hi) << 8) | val;
                        if (reg == board.camera_mipi_vin.imx708.reg_model_id_hi) {
                            s.riic_rx_mode = .model_id;
                        } else if (reg == board.camera_mipi_vin.imx708.reg_coarse_exp_hi) {
                            s.riic_rx_mode = .exp;
                        } else if (reg == board.camera_mipi_vin.imx708.reg_ana_gain_hi) {
                            s.riic_rx_mode = .gain;
                        }
                    }
                    if (s.riic_tx_stage == 3) {
                        const reg: u16 = (@as(u16, s.riic_last_reg_hi) << 8) | s.riic_last_reg_lo;
                        if (reg == board.camera_mipi_vin.imx708.reg_mode_select and val == 0x00) {
                            s.saw_standby_write = true;
                        }
                    }
                    s.riic_tx_stage += 1;
                }
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == mstpcrc_addr) return s.mstpcrc;
            if (addr == board.camera_mipi_vin.vin0.base_addr + board.camera_mipi_vin.vin0.off_ints) return s.vin_ints;
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr2) return s.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == mstpcrc_addr) {
                s.mstpcrc = val;
            } else if (addr >= board.camera_ceu_driver.ceu_regs.base_addr and addr < board.camera_ceu_driver.ceu_regs.base_addr + 0x100) {
                s.ceu_touched = true;
            } else if (addr == board.camera_mipi_vin.mipi_csi2.base_addr + board.camera_mipi_vin.mipi_csi2.off_mct0) {
                s.csi_mct0 = val;
            } else if (addr == board.camera_mipi_vin.mipi_csi2.base_addr + board.camera_mipi_vin.mipi_csi2.off_mct3) {
                s.csi_mct3 = val;
            } else if (addr == board.camera_mipi_vin.vin0.base_addr + board.camera_mipi_vin.vin0.off_mb1) {
                s.vin_mb1 = val;
            } else if (addr == board.camera_mipi_vin.vin0.base_addr + board.camera_mipi_vin.vin0.off_mtcstop) {
                s.vin_mtcstop_writes += 1;
            } else if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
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

    var hw: MockMipiCamHw = .{};
    var rt: StubOs.Os = .{};
    var cam_app: StubCamera.CameraApp = .{};
    var svc = Svc{
        .mmio = hw.bus(),
        .cam_riic = board.bsp_bindings.HardwareRiicBus.init(hw.bus(), .iic1_cam).?,
        .cam_drv = board.camera_mipi_vin.MipiVinDriver.init(hw.bus(), null),
    };

    svc.pollCamera(&rt, 100, &cam_app);
    try std.testing.expect(svc.cam_powered);
    try std.testing.expect(!svc.cam_ready);

    svc.pollCamera(&rt, 320, &cam_app);
    try std.testing.expect(svc.cam_ready);
    try std.testing.expect(!hw.ceu_touched);
    try std.testing.expectEqual(mstp_ceu_bit, hw.mstpcrc & mstp_ceu_bit);
    try std.testing.expectEqual(@as(u32, 0), hw.mstpcrc & (@as(u32, 1) << 17));
    try std.testing.expectEqual(
        board.camera_mipi_vin.mipi_csi2.mct0_vdln_2lanes | board.camera_mipi_vin.mipi_csi2.mct0_eccv13,
        hw.csi_mct0,
    );
    try std.testing.expectEqual(@as(u32, @intCast(sdram_cam_dma_base)), hw.vin_mb1);
    try std.testing.expect(cam_app.ae_updates >= 1);
    try std.testing.expectEqual(@as(?u16, 100), cam_app.last_iso);
    try std.testing.expect(svc.captureMipiVinFrame(16));

    hw.saw_standby_write = false;
    cam_app.screen = .gallery;
    svc.pollCamera(&rt, 400, &cam_app);
    try std.testing.expect(!svc.cam_powered);
    try std.testing.expect(hw.vin_mtcstop_writes >= 1);
    try std.testing.expect(hw.saw_standby_write);
}

test "HwServices coalesces dirty DEVICE.JSN saves and latches DiskFull explicitly" {
    const Svc = HwServices(
        TestStubOs,
        TestStubComms,
        TestStubSettings,
        TestStubCamera,
        TestStubDap,
        TestStubLauncher,
        TestStubReader,
    );
    var svc: Svc = undefined;
    @memset(std.mem.asBytes(&svc), 0);
    svc.device_state_debounce_ms = 2_000;
    svc.last_uptime_ms = 1_000;

    svc.markDeviceStateDirty();
    svc.last_uptime_ms = 1_200;
    svc.markDeviceStateDirty();
    try std.testing.expect(svc.device_state_dirty);
    try std.testing.expectEqual(@as(u32, 1), svc.device_state_coalesced);
    // Before 2000 ms debounce window expires, non-forced flush does not fire.
    try std.testing.expect(!svc.flushDeviceStateIfDirty(false));

    // DiskFull explicitly latches low-storage and disk_full flags instead of silent drop.
    svc.recordStorageWriteFailure(error.DiskFull);
    try std.testing.expect(svc.disk_full_latched);
    try std.testing.expect(svc.low_storage_warning);
    try std.testing.expectEqual(@as(u32, 1), svc.storage_write_failures);
    try std.testing.expectEqual(@as(?board.sd_storage.StorageError, error.DiskFull), svc.last_storage_error);
}
