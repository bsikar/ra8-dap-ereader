//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap hardware services coordinator for `bsikar/ra8-dap-ereader` CPU0:
//! - Real `SDHI1` + FAT32 microSD storage (`sdhi_mmio` + `sd_storage` + `fw_drv_comms`)
//! - Delegates Reader/DAP/Camera SD hooks to `src/hw_media_hooks.zig`
//! - Delegates interactive Wi-Fi/BT AT hooks & Factory Reset WipeHook to `src/hw_radio_hooks.zig`
//! - Live `IMX708` (`RIIC1`) + `CEU` DMA preview capture into `SDRAM_CAMERA_CAPTURE`
//! - Live `GPT10` PWM frontlight sync and 64-byte `HwServicesIpcMirror` at `0x2218_00C0`.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board/root.zig");
const media_hooks_mod = @import("hw_media_hooks.zig");
const radio_hooks_mod = @import("hw_radio_hooks.zig");

pub const sdram_epub_scratch_base = media_hooks_mod.sdram_epub_scratch_base;
pub const sdram_epub_scratch_size = media_hooks_mod.sdram_epub_scratch_size;
pub const sdram_wav_scratch_base = media_hooks_mod.sdram_wav_scratch_base;
pub const sdram_wav_scratch_size = media_hooks_mod.sdram_wav_scratch_size;
pub const sdram_cam_viewer_scratch_base = media_hooks_mod.sdram_cam_viewer_scratch_base;
pub const sdram_cam_viewer_scratch_size = media_hooks_mod.sdram_cam_viewer_scratch_size;

const mstpcrc_addr: usize = 0x4020_3008;
const mstpcre_addr: usize = 0x4020_3010;
const mstp_ceu_bit: u32 = @as(u32, 1) << 16;
const mstp_gpt10_bit: u32 = @as(u32, 1) << 21;

const fl_pwm_period: u32 = 5000; // 125 MHz / 5000 = 25 kHz (TPS61165 optimal band)
const sdram_cam_dma_base: usize = board.linker_contract.sdram_camera_capture.base;
const tlv320_i2c_addr: u7 = 0x4E;

fn ungateMstpBit(mmio: board.hal_mmio.MmioBus, reg_addr: usize, bit: u32) void {
    mmio.write32(reg_addr, mmio.read32(reg_addr) & ~bit);
    _ = mmio.read32(reg_addr);
    mmio.barrier();
}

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
        sd_photos_count: u16 = 0,
        sd_books_count: u16 = 0,
        sd_music_count: u16 = 0,
        last_recent_sig: u64 = 0,

        // DAP /MUSIC WAV streaming state (SDRAM 0x6880_0000 -> PcmStagingRing)
        music_files: [board.sd_storage.MAX_DIR_LIST]media_hooks_mod.MusicFileRef = @splat(.{}),
        music_file_count: usize = 0,
        wav_track_id: u32 = 0,
        wav_loaded_len: usize = 0,
        wav_info: ?board.wav_parser.WavInfo = null,
        wav_frame_cursor: usize = 0,
        wav_streaming: bool = false,
        mic_capture_active: bool = false,
        adc_woken: bool = false,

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
        bt_sys_ctrl_pending: bool = false,
        bt_pwr_on_ms: u64 = 0,
        last_bt: board.bt_fsc_driver.BtTelemetry = .{},

        // Camera (RIIC1 IMX708 + CEU DMA)
        cam_riic: board.bsp_bindings.HardwareRiicBus = undefined,
        cam_drv: board.camera_ceu_driver.CameraCeuDriver = undefined,
        cam_powered: bool = false,
        cam_pwr_on_ms: u64 = 0,
        cam_ready: bool = false,
        cam_shutter_prev_low: bool = false,
        cam_captures_saved: u8 = 0,
        last_ae: board.camera_ceu_driver.AeTelemetry = .{},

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
            self.bt_sys_ctrl_pending = false;

            self.cam_riic = board.bsp_bindings.HardwareRiicBus.init(mmio, .iic1_cam).?;
            self.cam_drv = board.camera_ceu_driver.CameraCeuDriver.init(mmio, null);
            self.cam_drv.capture_poll_limit = 2048;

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

        fn ensureMicAdcAwake(self: *Self) void {
            if (builtin.os.tag != .freestanding or self.adc_woken) return;
            var dig = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.dig_en);
            dig.writeHigh(true);
            self.mmio.barrier();
            var bus = board.bsp_bindings.HardwareRiicBus.init(self.mmio, .i2c_sens) orelse return;
            _ = bus.write(tlv320_i2c_addr, &.{ 0x02, 0x81 }) catch {};
            _ = bus.write(tlv320_i2c_addr, &.{ 0x73, 0xC0 }) catch {};
            _ = bus.write(tlv320_i2c_addr, &.{ 0x74, 0xC0 }) catch {};
            _ = bus.write(tlv320_i2c_addr, &.{ 0x75, 0xE0 }) catch {};
            self.adc_woken = true;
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

            if (self.sd_svc.loadReaderState()) |rrec| {
                self.sd_state_loaded_mask |= 0x01;
                if (rrec.book_id_64 != 0) {
                    reader_app.restoreSavedPosition(
                        @truncate(rrec.book_id_64),
                        rrec.chapter_index,
                        rrec.page_index,
                        0,
                    );
                }
            } else |_| {}

            Media.reloadBooksLibrary(self, reader_app);
            Media.reloadMusicLibrary(self, dap_app);
            Media.reloadCameraGallery(self, camera_app);

            if (self.sd_svc.loadDapState()) |drec| {
                self.sd_state_loaded_mask |= 0x02;
                const clamped: i16 = std.math.clamp(drec.volume_half_db, -199, 0);
                dap_app.dsp_state.volume.step = @intCast(199 + clamped);
            } else |_| {}

            if (self.sd_svc.loadRecentState()) |rrec| {
                self.sd_state_loaded_mask |= 0x04;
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
            } else |_| {}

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
                .nor_free_kb = 0,
            });
        }

        pub fn persistRecentState(self: *Self, launcher_app: *const LauncherMod.LauncherApp) void {
            if (!self.sd_svc.isMounted()) return;
            self.rebindIoPtrs();
            var rec = board.sd_storage.RecentStateRecord{
                .count = @intCast(@min(launcher_app.recent_feed.count, board.sd_storage.MAX_RECENT)),
            };
            var i: usize = 0;
            while (i < rec.count) : (i += 1) {
                const it = launcher_app.recent_feed.items[i];
                rec.entries[i] = board.sd_storage.RecentEntryWire.init(
                    @backingInt(it.kind),
                    it.appId(),
                    it.label(),
                    it.timestamp_s,
                );
            }
            self.sd_svc.saveRecentState(&rec) catch return;
            self.sd_saves_count +|= 1;
            self.last_recent_sig = computeRecentSig(launcher_app);
        }

        fn syncFrontlightGpt10(self: *Self, runtime: *const FwOs.Os) void {
            const fl = runtime.compositor.frontlight;
            if (fl.cool == self.last_fl_cool and fl.warm == self.last_fl_warm and fl.enabled == self.last_fl_enabled) return;
            self.last_fl_cool = fl.cool;
            self.last_fl_warm = fl.warm;
            self.last_fl_enabled = fl.enabled;
            ungateMstpBit(self.mmio, mstpcre_addr, mstp_gpt10_bit);
            const cool_duty: u32 = if (fl.enabled) @as(u32, @min(fl.cool, 100)) * (fl_pwm_period / 100) else 0;
            const warm_duty: u32 = if (fl.enabled) @as(u32, @min(fl.warm, 100)) * (fl_pwm_period / 100) else 0;
            _ = board.hal_mmio.timers.setFrontlightPwm(self.mmio, fl_pwm_period, cool_duty, warm_duty);
        }

        fn pollCamera(self: *Self, runtime: *const FwOs.Os, uptime_ms: u64, camera_app: *CameraMod.CameraApp) void {
            const on_camera = if (runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "camera") else false;
            var cam_pwr_pin = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.camera.pwr_en);
            const ext_powered = cam_pwr_pin.readHigh();

            if (!on_camera and !ext_powered) {
                if (self.cam_powered) {
                    self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
                    self.cam_drv.setStreaming(false) catch {};
                    cam_pwr_pin.writeHigh(false);
                    self.cam_powered = false;
                    self.cam_ready = false;
                }
                return;
            }
            if (!self.cam_powered) {
                if (!ext_powered) {
                    cam_pwr_pin.writeHigh(true);
                    self.mmio.barrier();
                }
                self.cam_powered = true;
                self.cam_pwr_on_ms = uptime_ms;
                self.cam_ready = false;
                if (!ext_powered) return;
            }
            if (!self.cam_ready) {
                if (!ext_powered and uptime_ms -| self.cam_pwr_on_ms < 50) return;
                ungateMstpBit(self.mmio, mstpcrc_addr, mstp_ceu_bit);
                self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
                self.cam_drv.probeImx708() catch return;
                self.cam_drv.setStreaming(true) catch return;
                self.cam_ready = true;
                camera_app.sensor_ctrl.attachBackend(true);
                if (camera_app.sensor_ctrl.state == .off) camera_app.onEnter();
            }

            self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
            const next_ae = self.cam_drv.pollAeTelemetry();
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
                if (self.cam_drv.capturePreview224(dma_buf, @intCast(sdram_cam_dma_base))) |_| {
                    if (board.camera_ceu_driver.resampleLuma(
                        dma_buf,
                        board.camera_ceu_driver.preview_width,
                        board.camera_ceu_driver.preview_height,
                        board.camera_ceu_driver.preview_width,
                        &camera_app.preview_luma,
                        CameraMod.CameraApp.preview_w,
                        CameraMod.CameraApp.preview_h,
                    )) |_| {
                        camera_app.has_preview = true;
                    } else |_| {}
                } else |_| {}
            }
        }

        fn clearMountedMedia(self: *Self, reader_app: *ReaderMod.ReaderApp, dap_app: *DapMod.DapApp) void {
            self.sd_photos_count = 0;
            self.sd_books_count = 0;
            self.sd_music_count = 0;
            self.music_file_count = 0;
            self.wav_streaming = false;
            if (builtin.os.tag == .freestanding) DapMod.PcmStagingRing.hardware().stopStream();
            _ = reader_app.syncLibraryFromSd(&.{});
            _ = dap_app.syncLibraryFromSd(&.{});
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

            const fl = runtime.compositor.frontlight;
            if (fl.cool != self.last_fl_cool or fl.warm != self.last_fl_warm or fl.enabled != self.last_fl_enabled) {
                self.syncFrontlightGpt10(runtime);
                changed = true;
            }

            if (builtin.os.tag == .freestanding) {
                const ring = DapMod.PcmStagingRing.hardware();
                if (self.wav_streaming) {
                    if (dap_app.playback == .playing) {
                        Media.pumpWavFrames(self, 256);
                    } else {
                        self.wav_streaming = false;
                        ring.stopStream();
                    }
                }
                const want_mic = dap_app.recorder.backend_attached and dap_app.recorder.state == .recording;
                if (want_mic != self.mic_capture_active) {
                    if (want_mic) self.ensureMicAdcAwake();
                    ring.setMicCapture(want_mic);
                    self.mic_capture_active = want_mic;
                }
            }

            if (self.sd_svc.isMounted() and !settings_app.storage.sd_mounted) {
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

            if (self.cam_ready) {
                const shutter_low = !board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.camera.shutter_n).readHigh();
                if (shutter_low and !self.cam_shutter_prev_low) {
                    camera_app.handleAction(.{ .shutter_press = uptime_ms / 1000 });
                    changed = true;
                }
                self.cam_shutter_prev_low = shutter_low;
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
            self.publishMirror(camera_app, launcher_app);
        }

        fn publishMirror(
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

test "hw_services references media and radio hook helpers" {
    _ = media_hooks_mod;
    try std.testing.expectEqual(@as(u8, 0), radio_hooks_mod.rssiToBars(null));
    try std.testing.expectEqual(@as(u8, 4), radio_hooks_mod.rssiToBars(-52));
    try std.testing.expectEqual(@as(u8, 3), radio_hooks_mod.rssiToBars(-62));
}
