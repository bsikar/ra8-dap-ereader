//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Camera lifecycle/capture helpers, IPC mirror publishing, and recent-activity
//! hashing extracted from `src/hw_services.zig`.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const board = @import("board");

const board_controls_mod = @import("hw_board_controls.zig");
const media_hooks_mod = @import("hw_media_hooks.zig");

const use_emu_camera_bridge: bool = build_options.emu_bridges;
const setCameraFlash = board_controls_mod.setCameraFlash;
const ungateMstpBit = board_controls_mod.ungateMstpBit;

pub const cam_pwup_settle_ms: u64 = 215; // R374=220k / C367=1uF (119-163 ms) + 50 ms SCCB settle
pub const cam_max_burst_ms: u64 = 30_000; // U317 CAM_3V3 SOT-23-5 thermal burst cap (<= 30 s)
pub const cam_c367_discharge_off_ms: u64 = 500; // >= 500 ms off-time for C367 discharge
pub const cam_shutter_debounce_ms: u64 = 50;

pub const mstpcrc_addr: usize = 0x4020_3008;
pub const mstp_ceu_bit: u32 = @as(u32, 1) << 16;
pub const sdram_cam_dma_base: usize = board.linker_contract.sdram_camera_capture.base;

pub fn CameraOps(comptime Self: type, comptime FwOs: type, comptime CameraMod: type) type {
    return struct {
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

        pub fn captureMipiVinFrame(self: *Self, poll_limit: u32) bool {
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

        pub fn pollCamera(self: *Self, runtime: *const FwOs.Os, uptime_ms: u64, camera_app: *CameraMod.CameraApp) void {
            const on_camera = if (runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "camera") else false;
            const want_camera = on_camera and camera_app.screen == .viewfinder;
            var cam_pwr_pin = board.bsp_bindings.HardwareGpioPin.init(self.mmio, board.gpio.camera.pwr_en);
            const ext_powered = cam_pwr_pin.readHigh() and !self.cam_self_powered;

            if (!want_camera and !ext_powered) {
                self.cam_thermal_throttled = false;
                if (self.cam_powered) stopCameraRails(self, uptime_ms);
                return;
            }
            if (self.cam_thermal_throttled) {
                // Auto-resume after 10 s cooldown window and clear thermal banner.
                if (uptime_ms -| self.cam_last_pwr_off_ms >= 10_000) {
                    self.cam_thermal_throttled = false;
                    if (@hasField(@TypeOf(camera_app.*), "notice")) {
                        if (camera_app.notice == .camera_thermal_shutdown) {
                            camera_app.notice = .none;
                            camera_app.dirty_refresh = .fast_du;
                        }
                    }
                } else {
                    return;
                }
            }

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
                stopCameraRails(self, uptime_ms);
                self.cam_thermal_throttled = true;
                if (@hasField(@TypeOf(camera_app.*), "notice")) {
                    camera_app.notice = .camera_thermal_shutdown;
                    camera_app.dirty_refresh = .fast_du;
                }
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
                if (want_camera and camera_app.sensor_ctrl.state == .off) camera_app.onEnter();
            }

            self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
            const next_ae = if (comptime use_emu_camera_bridge) self.cam_drv.pollAeTelemetry() else pollMipiImx708Ae(self);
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
                    captureMipiVinFrame(self, 2_000_000);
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
    };
}

pub fn publishMirror(self: anytype, camera_app: anytype, launcher_app: anytype) void {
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

pub fn computeRecentSig(launcher_app: anytype) u64 {
    var h = std.hash.Wyhash.init(0x5241_3852);
    h.update(&.{@intCast(@min(launcher_app.recent_feed.count, 255))});
    for (launcher_app.recent_feed.items[0..launcher_app.recent_feed.count]) |it| {
        h.update(&.{@backingInt(it.kind)});
        h.update(it.appId());
        h.update(it.label());
    }
    return h.final();
}
