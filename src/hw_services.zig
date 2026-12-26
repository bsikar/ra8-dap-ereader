//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap hardware services coordinator for `bsikar/ra8-dap-ereader` CPU0:
//! - Real `SDHI1` + FAT32 microSD storage (`sdhi_mmio` + `sd_storage` + `fw_drv_comms`)
//! - Live `Settings -> Storage` telemetry & clean `Safe Eject` rail power-down
//! - Real `Camera` `Gallery.CaptureSink` writing P5 PGM captures to `/DCIM/RA8CAM`
//!   and reloading persisted photos + thumbnails on mount
//! - CRC-32 verified `/STATE/{READER,DAP,RECENT}.BIN` persistence across cold reboots
//! - Bounded `ESP32-C6` (`SCI0`) Wi-Fi + `FSC-BT1058` (`SCI5`) BT AT telemetry polling
//! - Live `IMX708` (`RIIC1`) + `CEU` DMA preview capture into `SDRAM_CAMERA_CAPTURE`
//! - Live `GPT10` PWM frontlight sync (`MSTPCRE` bit 21 -> `TPS61165` -> `ED060KHE`)
//! - ABI-stable 64-byte `HwServicesIpcMirror` at `0x2218_00C0`.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board/root.zig");

const mstpcrb_addr: usize = 0x4020_3004;
const mstpcrc_addr: usize = 0x4020_3008;
const mstpcre_addr: usize = 0x4020_3010;

const mstp_sci0_bit: u32 = @as(u32, 1) << 31;
const mstp_sci5_bit: u32 = @as(u32, 1) << 26;
const mstp_ceu_bit: u32 = @as(u32, 1) << 16;
const mstp_gpt10_bit: u32 = @as(u32, 1) << 21;

const fl_pwm_period: u32 = 5000; // 125 MHz / 5000 = 25 kHz (TPS61165 optimal band)
const sdram_cam_dma_base: usize = board.linker_contract.sdram_camera_capture.base;
const sdram_cam_thumb_base: usize = sdram_cam_dma_base + 0x1_0000;
const cam_thumb_slot_bytes: usize = 32 * 1024;
const max_reload_thumbs: usize = 8;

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

        attached: bool = false,
        mmio: board.hal_mmio.MmioBus = board.hal_mmio.HardwareMmio.bus(),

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
        cam_app_ptr: ?*CameraMod.CameraApp = null,
        launcher_app_ptr: ?*LauncherMod.LauncherApp = null,
        settings_app_ptr: ?*SettingsMod.SettingsApp = null,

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
            self.cam_app_ptr = camera_app;
            self.launcher_app_ptr = launcher_app;
            self.settings_app_ptr = settings_app;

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

            self.cam_riic = board.bsp_bindings.HardwareRiicBus.init(mmio, .iic1_cam).?;
            self.cam_drv = board.camera_ceu_driver.CameraCeuDriver.init(mmio, null);
            self.cam_drv.capture_poll_limit = 2048;

            camera_app.gal.attachCaptureSink(.{
                .ctx = @ptrCast(self),
                .write_fn = cameraCaptureSinkWrite,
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

        fn cameraCaptureSinkWrite(raw: ?*anyopaque, req: CameraMod.gallery.CaptureRequest) CameraMod.gallery.CaptureError!u32 {
            const self: *Self = @ptrCast(@alignCast(raw orelse return error.CaptureUnavailable));
            if (!self.sd_svc.isMounted()) return error.SdNotMounted;
            const cam = self.cam_app_ptr orelse return error.CaptureUnavailable;
            if (!cam.has_preview) return error.CaptureUnavailable;

            self.rebindIoPtrs();
            const kb = self.sd_svc.saveCameraPgm(
                req.path,
                CameraMod.CameraApp.preview_w,
                CameraMod.CameraApp.preview_h,
                &cam.preview_luma,
            ) catch |err| switch (err) {
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return error.SdNotMounted,
                error.DiskFull, error.DirectoryFull => return error.StorageFull,
                else => return error.CaptureUnavailable,
            };

            self.cam_captures_saved +|= 1;
            self.sd_photos_count +|= 1;
            self.sd_saves_count +|= 1;

            if (self.launcher_app_ptr) |lapp| {
                var nbuf: [12]u8 = undefined;
                const fname = board.sd_storage.normalizeCameraPgmName(req.path, &nbuf);
                lapp.recent_feed.record(.photo_capture, "camera", fname, "Saved to SD", req.timestamp_s);
                self.persistRecentState(lapp);
            }
            if (self.settings_app_ptr) |sapp| {
                self.applySettingsStorage(sapp);
            }
            return kb;
        }

        fn rebindIoPtrs(self: *Self) void {
            const bio = self.sd_hw.bind(FwDrvComms.BlockIo);
            self.sd_svc.raw_io = bio;
            self.sd_svc.blk.io = bio;
        }

        fn mountAndRestore(
            self: *Self,
            runtime: *FwOs.Os,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
            dap_app: *DapMod.DapApp,
            launcher_app: *LauncherMod.LauncherApp,
            _: *ReaderMod.ReaderApp,
        ) void {
            self.rebindIoPtrs();
            self.sd_state_loaded_mask = 0;
            self.sd_safe_ejected = false;
            self.sd_svc.mount(self.sd_mount_opts) catch {
                self.pushStorageToApps(runtime, settings_app, camera_app);
                return;
            };

            self.countMediaDirs();
            self.reloadCameraGallery(camera_app);

            if (self.sd_svc.loadReaderState()) |_| {
                self.sd_state_loaded_mask |= 0x01;
            } else |_| {}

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

        fn countMediaDirs(self: *Self) void {
            var buf: [board.sd_storage.MAX_DIR_LIST]board.sd_storage.MediaEntry = undefined;
            self.sd_books_count = if (self.sd_svc.listDir(board.sd_storage.dir_books, &buf)) |items| @intCast(items.len) else |_| 0;
            self.sd_music_count = if (self.sd_svc.listDir(board.sd_storage.dir_music, &buf)) |items| @intCast(items.len) else |_| 0;
        }

        fn reloadCameraGallery(self: *Self, camera_app: *CameraMod.CameraApp) void {
            var entries: [board.sd_storage.MAX_DIR_LIST]board.sd_storage.MediaEntry = undefined;
            const items = self.sd_svc.listDir(board.sd_storage.dir_camera, &entries) catch {
                self.sd_photos_count = 0;
                return;
            };
            camera_app.gal.count = 0;
            var max_id: u32 = 0;
            var loaded: usize = 0;
            for (items) |it| {
                if (it.is_dir) continue;
                const nm = it.name();
                if (!endsWithIgnoreCase(nm, ".PGM") and !endsWithIgnoreCase(nm, ".JPG")) continue;
                if (loaded >= CameraMod.gallery.max_photos) break;

                var path_buf: [CameraMod.gallery.max_path_len]u8 = @splat(0);
                const full_path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ board.sd_storage.dir_camera, nm }) catch continue;
                const parsed_id = parseImgId(nm) orelse @as(u32, @intCast(loaded + 1));
                if (parsed_id > max_id) max_id = parsed_id;

                var entry = CameraMod.PhotoEntry{
                    .id = parsed_id,
                    .path_len = @intCast(full_path.len),
                    .size_kb = @max(@as(u32, 1), (it.file_size + 1023) / 1024),
                };
                @memcpy(entry.path_buf[0..full_path.len], full_path);

                // On freestanding Cortex-M85, load real PGM thumbnail pixels into SDRAM slot.
                if (builtin.os.tag == .freestanding and loaded < max_reload_thumbs and endsWithIgnoreCase(nm, ".PGM")) {
                    const slot_ptr: [*]u8 = @ptrFromInt(sdram_cam_thumb_base + loaded * cam_thumb_slot_bytes);
                    const slot = slot_ptr[0..cam_thumb_slot_bytes];
                    if (self.sd_svc.readCameraPgm(full_path, slot)) |pgm| {
                        entry.width = pgm.header.width;
                        entry.height = pgm.header.height;
                        entry.thumb_w = pgm.header.width;
                        entry.thumb_h = pgm.header.height;
                        const px_len: usize = @as(usize, pgm.header.width) * @as(usize, pgm.header.height);
                        if (pgm.header.data_offset + px_len <= pgm.total_bytes) {
                            entry.thumbnail = slot[pgm.header.data_offset .. pgm.header.data_offset + px_len];
                        }
                    } else |_| {}
                }
                camera_app.gal.entries[loaded] = entry;
                loaded += 1;
            }
            camera_app.gal.count = loaded;
            camera_app.gal.next_photo_id = max_id + 1;
            self.sd_photos_count = @intCast(loaded);
        }

        fn applySettingsStorage(self: *const Self, settings_app: *SettingsMod.SettingsApp) void {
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

        fn pushStorageToApps(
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

        fn persistRecentState(self: *Self, launcher_app: *const LauncherMod.LauncherApp) void {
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
            if (fl.cool == self.last_fl_cool and fl.warm == self.last_fl_warm and fl.enabled == self.last_fl_enabled) {
                return;
            }
            self.last_fl_cool = fl.cool;
            self.last_fl_warm = fl.warm;
            self.last_fl_enabled = fl.enabled;
            ungateMstpBit(self.mmio, mstpcre_addr, mstp_gpt10_bit);
            const cool_duty: u32 = if (fl.enabled) @as(u32, @min(fl.cool, 100)) * (fl_pwm_period / 100) else 0;
            const warm_duty: u32 = if (fl.enabled) @as(u32, @min(fl.warm, 100)) * (fl_pwm_period / 100) else 0;
            _ = board.hal_mmio.timers.setFrontlightPwm(self.mmio, fl_pwm_period, cool_duty, warm_duty);
        }

        fn pollRadios(
            self: *Self,
            runtime: *FwOs.Os,
            settings_app: *SettingsMod.SettingsApp,
            dap_app: *DapMod.DapApp,
        ) void {
            const wifi_pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.radio.wifi_pwr_en).readHigh();
            const wifi_rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.radio.reset_req_n).readHigh();
            if (wifi_pwr and wifi_rst) {
                if (!self.wifi_configured) {
                    ungateMstpBit(self.mmio, mstpcrb_addr, mstp_sci0_bit);
                    _ = self.wifi_sci.configure(0x19, false);
                    self.wifi_configured = true;
                }
                self.wifi_drv.attach(self.wifi_sci.transport());
                if (!self.wifi_ver_polled) {
                    if (self.wifi_drv.queryVersion()) |ver| {
                        settings_app.about.c6_fw_ver = ver;
                        self.wifi_ver_polled = true;
                    } else |_| {}
                }
                self.last_wifi = self.wifi_drv.pollTelemetry();
                settings_app.handleAction(.{ .update_wifi_radio = .{
                    .rssi_dbm = self.last_wifi.rssi_dbm,
                    .noise_floor_dbm = self.last_wifi.noise_floor_dbm,
                    .snr_db = self.last_wifi.computedSnrDb(),
                    .channel = self.last_wifi.channel,
                    .link_rate_mbps = self.last_wifi.link_rate_mbps,
                } });
            } else {
                self.last_wifi.clearLinkState();
            }

            const bt_pwr = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_pwr_en).readHigh();
            const bt_rst = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_reset_n).readHigh();
            const bt_sys = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.audio.bt_sys_ctrl).readHigh();
            if (bt_pwr and bt_rst and bt_sys) {
                if (!self.bt_configured) {
                    ungateMstpBit(self.mmio, mstpcrb_addr, mstp_sci5_bit);
                    _ = self.bt_sci.configure(0x19, false);
                    self.bt_configured = true;
                }
                self.bt_drv.attach(self.bt_sci.transport());
                if (!self.bt_ver_polled) {
                    if (self.bt_drv.queryVersion()) |ver| {
                        settings_app.about.bt_fw_ver = ver;
                        self.bt_ver_polled = true;
                    } else |_| {}
                }
                self.last_bt = self.bt_drv.pollTelemetry();
                settings_app.handleAction(.{ .update_bt_radio = .{
                    .device_id = null,
                    .telemetry = .{
                        .rssi_dbm = self.last_bt.rssi_dbm,
                        .tx_power_dbm = self.last_bt.tx_power_dbm,
                        .snr_db = self.last_bt.snr_db,
                        .link_quality_pct = self.last_bt.link_quality_pct,
                        .bitrate_kbps = self.last_bt.bitrate_kbps,
                        .battery_pct = self.last_bt.peer_battery_pct,
                    },
                } });
                var sig = dap_app.out_ctrl.signal;
                sig.bt_rssi_dbm = self.last_bt.rssi_dbm;
                sig.bt_snr_db = self.last_bt.snr_db;
                sig.bt_bitrate_kbps = self.last_bt.bitrate_kbps;
                dap_app.updateSignalTelemetry(sig);
            } else {
                self.last_bt.clearLinkState();
            }

            const wifi_bars: u8 = if (self.last_wifi.connected) rssiToBars(self.last_wifi.rssi_dbm) else 0;
            runtime.setConnectivityStatus(self.last_wifi.connected, wifi_bars, self.last_bt.connected, self.last_bt.connected);
        }

        fn pollCamera(
            self: *Self,
            runtime: *const FwOs.Os,
            uptime_ms: u64,
            camera_app: *CameraMod.CameraApp,
        ) void {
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
                if (camera_app.sensor_ctrl.state == .off) {
                    camera_app.onEnter();
                }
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

            // Capture real 224x224 CEU DMA luma frame into SDRAM_CAMERA_CAPTURE and resample to 160x120.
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

        /// Fast per-tick hardware service hook (zero overhead when idle):
        /// syncs GPT10 frontlight PWM, honors Settings -> Safe Eject immediately,
        /// and samples hardware `CAM_SHUTTER_N` (`P909`) falling edges.
        pub fn pollFast(
            self: *Self,
            runtime: *FwOs.Os,
            uptime_ms: u64,
            settings_app: *SettingsMod.SettingsApp,
            camera_app: *CameraMod.CameraApp,
            launcher_app: *const LauncherMod.LauncherApp,
        ) void {
            if (!self.attached) return;
            var changed = false;

            const fl = runtime.compositor.frontlight;
            if (fl.cool != self.last_fl_cool or fl.warm != self.last_fl_warm or fl.enabled != self.last_fl_enabled) {
                self.syncFrontlightGpt10(runtime);
                changed = true;
            }

            if (self.sd_svc.isMounted() and !settings_app.storage.sd_mounted) {
                self.rebindIoPtrs();
                self.sd_svc.safeEject();
                self.sd_hw.powerDownRails();
                self.sd_safe_ejected = true;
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

            if (changed) {
                self.publishMirror(camera_app, launcher_app);
            }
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
            self.pollFast(runtime, uptime_ms, settings_app, camera_app, launcher_app);

            // 1. Poll SDHI1 card-detect for hot-insert / hot-eject transitions.
            if (!self.sd_safe_ejected or !self.sd_hw.isCardInserted()) {
                self.rebindIoPtrs();
                switch (self.sd_svc.pollCardDetect(self.sd_mount_opts)) {
                    .mounted => self.mountAndRestore(runtime, settings_app, camera_app, dap_app, launcher_app, reader_app),
                    .hot_ejected => {
                        self.sd_hw.card_initialized = false;
                        self.sd_safe_ejected = false;
                        self.sd_photos_count = 0;
                        self.pushStorageToApps(runtime, settings_app, camera_app);
                    },
                    .mount_failed => self.pushStorageToApps(runtime, settings_app, camera_app),
                    .unchanged => {},
                }
            }

            // 2. Persist Launcher recent activity to /STATE/RECENT.BIN when changed.
            if (self.sd_svc.isMounted()) {
                const sig = computeRecentSig(launcher_app);
                if (sig != self.last_recent_sig and launcher_app.recent_feed.count > 0) {
                    self.persistRecentState(launcher_app);
                    self.pushStorageToApps(runtime, settings_app, camera_app);
                }
            }

            // 3. Poll ESP32-C6 Wi-Fi, FSC-BT1058 BT, and IMX708+CEU Camera.
            self.pollRadios(runtime, settings_app, dap_app);
            self.pollCamera(runtime, uptime_ms, camera_app);

            // 4. Publish 64-byte HwServicesIpcMirror at 0x2218_00C0.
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
            for (words, 0..) |w, i| {
                self.mmio.write32(base + i * 4, w);
            }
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

fn rssiToBars(rssi: ?i8) u8 {
    const r = rssi orelse return 0;
    if (r >= -55) return 4;
    if (r >= -67) return 3;
    if (r >= -78) return 2;
    return 1;
}

fn endsWithIgnoreCase(hay: []const u8, suffix: []const u8) bool {
    if (hay.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(hay[hay.len - suffix.len ..], suffix);
}

fn parseImgId(name: []const u8) ?u32 {
    if (name.len < 8) return null;
    if (!std.ascii.eqlIgnoreCase(name[0..4], "IMG_")) return null;
    var val: u32 = 0;
    var digits: usize = 0;
    for (name[4..]) |ch| {
        if (ch < '0' or ch > '9') break;
        val = val * 10 + (ch - '0');
        digits += 1;
    }
    return if (digits > 0) val else null;
}

test "hw_services helpers parse IMG ids, extensions, and RSSI bars cleanly" {
    try std.testing.expectEqual(@as(?u32, 1), parseImgId("IMG_0001.PGM"));
    try std.testing.expectEqual(@as(?u32, 42), parseImgId("img_0042.jpg"));
    try std.testing.expectEqual(@as(?u32, null), parseImgId("README.TXT"));
    try std.testing.expect(endsWithIgnoreCase("IMG_0001.pgm", ".PGM"));
    try std.testing.expectEqual(@as(u8, 0), rssiToBars(null));
    try std.testing.expectEqual(@as(u8, 4), rssiToBars(-52));
    try std.testing.expectEqual(@as(u8, 3), rssiToBars(-62));
}
