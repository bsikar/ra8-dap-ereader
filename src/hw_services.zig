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
const board = @import("board/root.zig");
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
pub const button_debounce_ms: u64 = 25;
pub const relay_mute_settle_ms: u64 = 10; // >= 10 ms mute settle before K400..405 switching

// Rev 1.1 dual TPS61165 frontlight parameters (R326/327 = 10 Ohm -> 20 mA max/string).
pub const fl_cool_vf_mv: u32 = 21_000; // 7 white LEDs in series
pub const fl_warm_vf_mv: u32 = 18_000; // 6 warm LEDs in series
pub const fl_max_string_ma: u32 = 20;
pub const fl_power_cap_mw: u32 = 650;

// Rev 1.1 TPS61052 @ 0x33 rear camera flash/torch caps.
pub const flash_max_ma: u16 = 300;
pub const torch_max_ma: u16 = 200;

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

/// In-place `FAV1` decoder writing directly into caller-owned `out` (zero 1 KiB
/// by-value `FavoritesStore` stack copy on CPU0's 32 KiB DTCM stack). Leaves `out`
/// unmodified on any validation error.
pub noinline fn decodeFavoritesInto(data: []const u8, out: *board.dap_extras.FavoritesStore) board.dap_extras.FavError!void {
    const dx = board.dap_extras;
    if (data.len < dx.favs_header_bytes + dx.favs_crc_bytes) return error.Truncated;
    if (!std.mem.eql(u8, data[0..4], &dx.favs_magic)) return error.BadMagic;
    if (std.mem.readInt(u16, data[4..6], .little) != dx.favs_version) return error.UnsupportedVersion;
    const cnt = std.mem.readInt(u16, data[6..8], .little);
    if (cnt > dx.max_favorites) return error.TooManyEntries;

    const payload_bytes = @as(usize, cnt) * 8;
    const expected_len = dx.favs_header_bytes + payload_bytes + dx.favs_crc_bytes;
    if (data.len < expected_len) return error.Truncated;
    if (data.len > expected_len) return error.TrailingGarbage;

    const crc_off = dx.favs_header_bytes + payload_bytes;
    if (std.hash.Crc32.hash(data[0..crc_off]) != std.mem.readInt(u32, data[crc_off..][0..4], .little)) {
        return error.CrcMismatch;
    }

    // Validate all IDs before mutating `out` so failures preserve prior state atomically.
    for (0..cnt) |i| {
        const id = std.mem.readInt(u64, data[dx.favs_header_bytes + i * 8 ..][0..8], .little);
        if (id == 0) return error.InvalidId;
        for (0..i) |j| {
            const prev = std.mem.readInt(u64, data[dx.favs_header_bytes + j * 8 ..][0..8], .little);
            if (prev == id) return error.DuplicateEntry;
        }
    }

    out.clear();
    for (0..cnt) |i| {
        out.ids[i] = std.mem.readInt(u64, data[dx.favs_header_bytes + i * 8 ..][0..8], .little);
    }
    out.len = cnt;
    out.dirty = false;
}

pub const FrontlightCapped = struct { cool_permille: u16, warm_permille: u16, total_power_mw: u32, capped: bool };

/// Enforce the Rev 1.1 `650 mW` combined cool+warm frontlight power cap against
/// `R326/327 = 10 Ohm` (`20 mA` max/string -> `420 mW` cool + `360 mW` warm = `780 mW` raw),
/// scaling both channels proportionally to preserve correlated color temperature.
pub fn capFrontlightPower(cool_pct: u8, warm_pct: u8) FrontlightCapped {
    const cool_max_mw: u32 = (fl_cool_vf_mv * fl_max_string_ma) / 1000;
    const warm_max_mw: u32 = (fl_warm_vf_mv * fl_max_string_ma) / 1000;
    var cool_pm: u32 = @as(u32, @min(cool_pct, 100)) * 10;
    var warm_pm: u32 = @as(u32, @min(warm_pct, 100)) * 10;
    const raw_uw: u32 = cool_max_mw * cool_pm + warm_max_mw * warm_pm;
    const cap_uw: u32 = fl_power_cap_mw * 1000;
    const capped = raw_uw > cap_uw and raw_uw > 0;
    if (capped) {
        cool_pm = (cool_pm * cap_uw) / raw_uw;
        warm_pm = (warm_pm * cap_uw) / raw_uw;
    }
    return .{
        .cool_permille = @intCast(cool_pm),
        .warm_permille = @intCast(warm_pm),
        .total_power_mw = (cool_max_mw * cool_pm + warm_max_mw * warm_pm) / 1000,
        .capped = capped,
    };
}

/// Mechanical switch debouncer: fires on clean leading edge and suppresses bounce
/// until the switch has been released continuously for `debounce_ms`.
pub const DebouncedButton = struct {
    debounce_ms: u64 = button_debounce_ms,
    armed: bool = true,
    is_pressed: bool = false,
    last_trigger_ms: u64 = 0,
    release_start_ms: ?u64 = null,

    pub fn update(self: *DebouncedButton, pressed: bool, uptime_ms: u64) bool {
        self.is_pressed = pressed;
        if (pressed) {
            self.release_start_ms = null;
            if (!self.armed) return false;
            self.armed = false;
            self.last_trigger_ms = uptime_ms;
            return true;
        }
        if (!self.armed) {
            const rel = self.release_start_ms orelse blk: {
                self.release_start_ms = uptime_ms;
                break :blk uptime_ms;
            };
            if (uptime_ms -| rel >= self.debounce_ms and uptime_ms -| self.last_trigger_ms >= self.debounce_ms) {
                self.armed = true;
                self.release_start_ms = null;
            }
        }
        return false;
    }
};

pub const FlashMode = enum(u2) { shutdown = 0, torch = 1, flash = 2 };
pub const FlashCurrentCode = struct { code: u3, actual_ma: u16 };

/// Encode TPS61052 `CTRL1[2:0]` flash current code strictly capped `<= 300 mA` (max `0b010`).
pub fn encodeTps61052FlashCurrent(requested_ma: u16) FlashCurrentCode {
    const clamped = @min(requested_ma, flash_max_ma);
    if (clamped >= 300) return .{ .code = 0b010, .actual_ma = 300 };
    if (clamped >= 200) return .{ .code = 0b001, .actual_ma = 200 };
    return .{ .code = 0b000, .actual_ma = 150 };
}

/// Encode TPS61052 `CTRL0[2:0]` torch current code (`<= 200 mA`).
pub fn encodeTps61052TorchCurrent(requested_ma: u16) FlashCurrentCode {
    const clamped = @min(requested_ma, torch_max_ma);
    const steps = [_]u16{ 0, 50, 75, 100, 125, 150, 175, 200 };
    for (steps, 0..) |ma, idx| {
        if (clamped <= ma) return .{ .code = @intCast(idx), .actual_ma = ma };
    }
    return .{ .code = 7, .actual_ma = 200 };
}

/// Control `TPS61052 @ 0x33` (`I2C_PWR`) + `FLASH_STROBE` (`P206`), enforcing `<= 300 mA` flash cap.
pub fn setCameraFlash(mmio: board.hal_mmio.MmioBus, mode: FlashMode, requested_ma: u16, strobe_high: bool) bool {
    var strobe_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.camera.flash_strobe);
    if (mode == .shutdown or !strobe_high) strobe_pin.writeHigh(false);
    var pwr_bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return false;
    const fc = encodeTps61052FlashCurrent(requested_ma);
    const tc = encodeTps61052TorchCurrent(requested_ma);
    const ctrl0: u8 = (@as(u8, @backingInt(mode)) << 6) | @as(u8, tc.code);
    pwr_bus.write(board.i2c.addr.tps61052, &.{ 0x01, @as(u8, fc.code) }) catch {
        strobe_pin.writeHigh(false);
        return false;
    };
    pwr_bus.write(board.i2c.addr.tps61052, &.{ 0x00, ctrl0 }) catch {
        strobe_pin.writeHigh(false);
        return false;
    };
    strobe_pin.writeHigh(mode != .shutdown and strobe_high);
    mmio.barrier();
    return true;
}

pub const computeOpt4001Crc = board.frontlight_auto.computeOpt4001Crc;
pub fn decodeOpt4001MilliLux(hi: u16, lo: u16) ?u32 {
    return if (board.frontlight_auto.decodeOpt4001Raw(hi, lo)) |r| r.milli_lux else null;
}
pub fn pollOpt4001MilliLux(mmio: board.hal_mmio.MmioBus) ?u32 {
    return if (board.frontlight_auto.pollOpt4001(mmio)) |r| r.milli_lux else null;
}
pub const AccelSample = board.orientation_mgr.AccelSample;
fn decodeLis2dtw12AxisMg(lo: u8, hi: u8, fs_code: u2) i32 {
    return board.orientation_mgr.decodeLis2dtw12AxisMg(lo, hi, @fromBackingInt(@intCast(fs_code)));
}
pub const pollLis2dtw12Accel = board.orientation_mgr.pollLis2dtw12;

pub const PhysicalInputs = struct {
    cover_closed: bool = false,
    page_prev: bool = false,
    page_next: bool = false,
    vol_up: bool = false,
    vol_down: bool = false,
};

/// Read live active-LOW state of `COVER_INT_N`, `PAGE_PREV_N`, `PAGE_NEXT_N`, `VOL_UP_N`, `VOL_DOWN_N`.
pub fn readPhysicalInputsRaw(mmio: board.hal_mmio.MmioBus) PhysicalInputs {
    const b = board.gpio.buttons;
    return .{
        .cover_closed = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.cover_int_n).readHigh(),
        .page_prev = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.page_prev_n).readHigh(),
        .page_next = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.page_next_n).readHigh(),
        .vol_up = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.vol_up_n).readHigh(),
        .vol_down = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.vol_down_n).readHigh(),
    };
}

/// Enforces `>= 10 ms` mute settle (`AUDIO_MUTE_RELAY_N = 0`, `AUDIO_DESK_EN = 0`)
/// before toggling `AUDIO_OUT_SEL` (`PC15`) for Omron `K400..405` relay switching.
pub const AudioRelaySequencer = struct {
    pending: bool = false,
    target_bal_44: bool = false,
    mute_asserted_ms: u64 = 0,
    switches_completed: u32 = 0,

    pub fn requestRouteSwitch(self: *AudioRelaySequencer, mmio: board.hal_mmio.MmioBus, target_bal_44: bool, uptime_ms: u64) void {
        var mute_n = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.mute_relay_n);
        var desk_en = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.desk_en);
        mute_n.writeHigh(false);
        desk_en.writeHigh(false);
        mmio.barrier();
        self.pending = true;
        self.target_bal_44 = target_bal_44;
        self.mute_asserted_ms = uptime_ms;
    }

    pub fn step(self: *AudioRelaySequencer, mmio: board.hal_mmio.MmioBus, uptime_ms: u64) bool {
        if (!self.pending or uptime_ms -| self.mute_asserted_ms < relay_mute_settle_ms) return false;
        var out_sel = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.out_sel);
        out_sel.writeHigh(self.target_bal_44);
        mmio.barrier();
        self.pending = false;
        self.switches_completed +|= 1;
        return true;
    }
};

fn driveSignalsLow(mmio: board.hal_mmio.MmioBus, signals: []const board.gpio.Signal) void {
    for (signals) |sig| {
        var pin = board.bsp_bindings.HardwareGpioPin.init(mmio, sig);
        pin.writeHigh(false);
    }
    mmio.barrier();
}

/// Anti-back-powering pre-drop guard: force `XU_CLK_SEL=0`, `AUDIO_SRC_SEL0/1=0`,
/// `AUDIO_MUTE_RELAY_N=0`, `AUDIO_DESK_EN=0`, `XU_RESET_N=0` before dropping audio rails.
pub fn prepareAudioRailDrop(mmio: board.hal_mmio.MmioBus) void {
    const a = board.gpio.audio;
    driveSignalsLow(mmio, &.{ a.mute_relay_n, a.desk_en, a.xu_clk_sel, a.src_sel0, a.src_sel1, a.xu_reset_n });
}

pub fn safePowerDownAudioRails(mmio: board.hal_mmio.MmioBus) void {
    prepareAudioRailDrop(mmio);
    const a = board.gpio.audio;
    driveSignalsLow(mmio, &.{ a.aux_en, a.dig_en, a.xu_core_en });
}

/// Anti-back-powering pre-drop guard: force `EPD_VCOM_CTRL=EPD_PWRUP=EPD_WAKEUP=0` + Port 9 pins LOW.
pub fn prepareEpdRailDrop(mmio: board.hal_mmio.MmioBus) void {
    board.epd_port9_driver.preparePowerDown(mmio);
}

pub fn safePowerDownEpdRails(mmio: board.hal_mmio.MmioBus, drop_periph_5v: bool) void {
    prepareEpdRailDrop(mmio);
    if (drop_periph_5v) driveSignalsLow(mmio, &.{board.gpio.power.periph_5v_en});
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

        // Resident .bss directory/library scan and favorites IO scratch (zero KiB DTCM stack arrays).
        dir_entries_scratch: [board.sd_storage.MAX_DIR_LIST]board.sd_storage.MediaEntry = undefined,
        books_scratch: [board.sd_storage.MAX_DIR_LIST]ReaderMod.SdBookEntry = undefined,
        tracks_scratch: [board.sd_storage.MAX_DIR_LIST]DapMod.library.TrackSpec = undefined,
        favs_io_scratch: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined,

        // DAP /MUSIC WAV/FLAC streaming state (SDRAM_APP_ASSETS_CACHE 0x69E0_0000 -> PcmStagingRing)
        music_files: [board.sd_storage.MAX_DIR_LIST]media_hooks_mod.MusicFileRef = @splat(.{}),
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
        adc_woken: bool = false,
        relay_seq: AudioRelaySequencer = .{},
        shuffle_queue: board.dap_extras.ShuffleQueue = .{},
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
        bt_sys_ctrl_pending: bool = false,
        bt_pwr_on_ms: u64 = 0,
        last_bt: board.bt_fsc_driver.BtTelemetry = .{},

        // Camera (RIIC1 IMX708 + CEU DMA + TPS61052 @ 0x33)
        cam_riic: board.bsp_bindings.HardwareRiicBus = undefined,
        cam_drv: board.camera_ceu_driver.CameraCeuDriver = undefined,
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

        pub fn controlFlash(self: *Self, mode: FlashMode, requested_ma: u16, strobe_high: bool) bool {
            return setCameraFlash(self.mmio, mode, requested_ma, strobe_high);
        }

        pub fn requestAudioRouteSwitch(self: *Self, target_bal_44: bool, uptime_ms: u64) void {
            self.relay_seq.requestRouteSwitch(self.mmio, target_bal_44, uptime_ms);
        }

        pub fn pollSensors(self: *Self) void {
            if (board.frontlight_auto.pollOpt4001(self.mmio)) |reading| {
                self.last_als_mlux = reading.milli_lux;
                const pwm = self.fl_ctrl.updateAlsMilliLux(reading.milli_lux);
                if (self.fl_ctrl.isAutoActive()) {
                    self.last_fl_power_mw = pwm.total_mw;
                    _ = board.frontlight_auto.applyToGpt10(self.mmio, pwm);
                }
            }
            if (board.orientation_mgr.pollLis2dtw12(self.mmio)) |sample| {
                self.last_accel = sample;
                _ = self.orient_mgr.update(sample, self.last_uptime_ms);
            }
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
            if (self.sd_svc.readFile(board.dap_extras.favs_file_path, &self.favs_io_scratch)) |fn_len| {
                decodeFavoritesInto(self.favs_io_scratch[0..fn_len], &self.favorites) catch {};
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
            self.fl_ctrl.setEnabled(fl.enabled);
            ungateMstpBit(self.mmio, mstpcre_addr, mstp_gpt10_bit);
            const pwm = if (fl.enabled)
                board.frontlight_auto.enforcePowerCap(@as(u16, @min(fl.cool, 100)) * 10, @as(u16, @min(fl.warm, 100)) * 10, fl_power_cap_mw, fl_pwm_period)
            else
                board.frontlight_auto.PwmOutput{ .pwm_period = fl_pwm_period };
            self.last_fl_power_mw = pwm.total_mw;
            _ = board.frontlight_auto.applyToGpt10(self.mmio, pwm);
        }

        fn stopCameraRails(self: *Self, uptime_ms: u64) void {
            _ = setCameraFlash(self.mmio, .shutdown, 0, false);
            self.cam_drv.i2c_bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&self.cam_riic);
            self.cam_drv.setStreaming(false) catch {};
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
                    self.cam_has_raw_bayer = true;
                    media_hooks_mod.bayerRggb8ToPreviewLuma(dma_buf, board.camera_ceu_driver.preview_width, board.camera_ceu_driver.preview_height, &camera_app.preview_luma, CameraMod.CameraApp.preview_w, CameraMod.CameraApp.preview_h);
                    if (!camera_app.has_preview) camera_app.dirty_refresh = .quality_gc16;
                    camera_app.has_preview = true;
                } else |_| {}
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
                        self.wav_streaming = false;
                        ring.stopStream();
                        runtime.services.audio.stop() catch {};
                    }
                }
                self.last_sleep_tick_ms = uptime_ms;
                if (self.wav_streaming) {
                    if (dap_app.playback == .playing) {
                        Media.pumpWavFrames(self, 256);
                    } else {
                        self.wav_streaming = false;
                        self.flac_dec = null;
                        self.aiff_info = null;
                        self.mp3_active = false;
                        ring.stopStream();
                    }
                }
                const want_mic = dap_app.recorder.backend_attached and dap_app.recorder.state == .recording;
                if (want_mic != self.mic_capture_active) {
                    if (want_mic) {
                        self.ensureMicAdcAwake();
                        Media.beginMicRecording(self);
                    } else {
                        Media.finishMicRecording(self) catch |err| {
                            if (err == media_hooks_mod.MicRecordError.NoRxPcmSamples and dap_app.recorder.state == .saved) {
                                dap_app.recorder.saved_clips -|= 1;
                                dap_app.recorder.state = .idle;
                                dap_app.recorder.last_error = .backend_unavailable;
                            }
                        };
                    }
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
                if (self.cam_shutter_btn.update(shutter_low, uptime_ms)) {
                    camera_app.handleAction(.{ .shutter_press = uptime_ms / 1000 });
                    changed = true;
                }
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

test "hw_services enforces 650 mW frontlight cap, 300 mA flash cap, debounce, relays, and anti-back-powering" {
    _ = media_hooks_mod;
    try std.testing.expectEqual(@as(u8, 0), radio_hooks_mod.rssiToBars(null));
    try std.testing.expectEqual(@as(u8, 4), radio_hooks_mod.rssiToBars(-52));

    // 1. Frontlight 650 mW combined power cap (R326/327 = 10 Ohm, 20 mA/string).
    const half = capFrontlightPower(50, 50);
    try std.testing.expect(!half.capped);
    try std.testing.expectEqual(@as(u16, 500), half.cool_permille);
    try std.testing.expectEqual(@as(u16, 500), half.warm_permille);
    try std.testing.expectEqual(@as(u32, 390), half.total_power_mw);

    const full = capFrontlightPower(100, 100);
    try std.testing.expect(full.capped);
    try std.testing.expect(full.total_power_mw <= fl_power_cap_mw);
    try std.testing.expectEqual(full.cool_permille, full.warm_permille);

    // 2. TPS61052 <= 300 mA flash cap + FLASH_STROBE pin control.
    const fc_over = encodeTps61052FlashCurrent(1200);
    try std.testing.expectEqual(@as(u3, 0b010), fc_over.code);
    try std.testing.expectEqual(@as(u16, 300), fc_over.actual_ma);
    var hw: MockHwServicesBus = .{};
    try std.testing.expect(setCameraFlash(hw.bus(), .flash, 900, true));
    try std.testing.expect(hw.pinOutHigh(board.gpio.camera.flash_strobe));
    try std.testing.expectEqual(@as(u8, (@as(u8, board.i2c.addr.tps61052) << 1)), hw.tx_log[0]);
    try std.testing.expectEqual(@as(u8, 0x01), hw.tx_log[1]);
    try std.testing.expectEqual(@as(u8, 0b010), hw.tx_log[2]); // strictly <= 300 mA
    try std.testing.expect(setCameraFlash(hw.bus(), .shutdown, 0, false));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.camera.flash_strobe));

    // 3. DebouncedButton suppresses switch bounce within debounce window and re-arms after clean release.
    var btn = DebouncedButton{ .debounce_ms = cam_shutter_debounce_ms };
    try std.testing.expect(btn.update(true, 100)); // clean leading edge
    try std.testing.expect(!btn.update(true, 110)); // held
    try std.testing.expect(!btn.update(false, 120)); // brief bounce release
    try std.testing.expect(!btn.update(true, 130)); // bounce re-press suppressed
    try std.testing.expect(!btn.update(false, 140)); // release starts
    try std.testing.expect(!btn.update(false, 189)); // 49 ms < 50 ms
    try std.testing.expect(!btn.update(false, 190)); // 50 ms -> re-armed
    try std.testing.expect(btn.update(true, 200)); // second real press triggers

    // 4. >= 10 ms mute settle before K400..405 AUDIO_OUT_SEL relay switch.
    var rseq: AudioRelaySequencer = .{};
    hw.port_out = @splat(0xFFFF);
    rseq.requestRouteSwitch(hw.bus(), true, 1000);
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.mute_relay_n));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.desk_en));
    try std.testing.expect(!rseq.step(hw.bus(), 1009));
    try std.testing.expect(rseq.step(hw.bus(), 1010));
    try std.testing.expect(hw.pinOutHigh(board.gpio.audio.out_sel));
    try std.testing.expectEqual(@as(u32, 1), rseq.switches_completed);

    // 5. Anti-back-powering rail drop clears XU_CLK_SEL, AUDIO_SRC_SEL0/1, and EPD_WAKEUP/PWRUP/VCOM_CTRL.
    hw.port_out = @splat(0xFFFF);
    safePowerDownAudioRails(hw.bus());
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.xu_clk_sel));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.src_sel0));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.src_sel1));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.dig_en));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.aux_en));

    hw.port_out = @splat(0xFFFF);
    safePowerDownEpdRails(hw.bus(), true);
    try std.testing.expect(!hw.pinOutHigh(board.gpio.epd.wakeup));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.epd.pwrup));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.epd.vcom_ctrl));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.power.periph_5v_en));
}

test "OPT4001 CRC decode, physical button polling, and LIS2DTW12 axis decode" {
    // Valid OPT4001 sample with exact CRC vs corrupted CRC.
    const exp: u4 = 3;
    const mant: u20 = 0x12345;
    const cnt: u4 = 5;
    const crc = computeOpt4001Crc(exp, mant, cnt);
    const hi: u16 = (@as(u16, exp) << 12) | @as(u16, @intCast(mant >> 8));
    const lo: u16 = (@as(u16, @intCast(mant & 0xFF)) << 8) | (@as(u16, cnt) << 4) | crc;
    const mlux = decodeOpt4001MilliLux(hi, lo) orelse return error.TestUnexpectedResult;
    try std.testing.expect(mlux > 250_000);
    try std.testing.expectEqual(@as(?u32, null), decodeOpt4001MilliLux(hi, lo ^ 0x0001));

    var hw: MockHwServicesBus = .{};
    hw.rx_seq = &.{ @truncate(hi >> 8), @truncate(hi), @truncate(lo >> 8), @truncate(lo) };
    try std.testing.expectEqual(@as(?u32, mlux), pollOpt4001MilliLux(hw.bus()));

    // Physical active-LOW inputs: COVER_INT_N, PAGE_PREV_N, PAGE_NEXT_N, VOL_UP_N, VOL_DOWN_N.
    hw.setPinIn(board.gpio.buttons.cover_int_n, false);
    hw.setPinIn(board.gpio.buttons.page_next_n, false);
    hw.setPinIn(board.gpio.buttons.vol_up_n, false);
    const e1 = readPhysicalInputsRaw(hw.bus());
    try std.testing.expect(e1.cover_closed and e1.page_next and e1.vol_up);
    try std.testing.expect(!e1.page_prev and !e1.vol_down);

    // LIS2DTW12 axis decode (+/-4g -> 488 ug/LSB -> +1000 mg ~ 2049 counts << 2 = 0x2004).
    try std.testing.expectEqual(@as(i32, 999), decodeLis2dtw12AxisMg(0x04, 0x20, 1));
    try std.testing.expectEqual(@as(i32, -999), decodeLis2dtw12AxisMg(0xFC, 0xDF, 1));
}

const MockHwServicesBus = struct {
    port_in: [16]u32 = @splat(0xFFFF),
    port_out: [16]u32 = @splat(0),
    tx_log: [64]u8 = @splat(0),
    tx_len: usize = 0,
    rx_seq: []const u8 = &.{},
    rx_idx: usize = 0,
    write_addrs: [64]usize = @splat(0),
    write_vals: [64]u32 = @splat(0),
    write_count: usize = 0,

    fn bus(self: *MockHwServicesBus) board.hal_mmio.MmioBus {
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

    fn setPinIn(self: *MockHwServicesBus, sig: board.gpio.Signal, high: bool) void {
        const bit: u32 = @as(u32, 1) << sig.port.pin;
        if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
    }

    fn pinOutHigh(self: *const MockHwServicesBus, sig: board.gpio.Signal) bool {
        return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *MockHwServicesBus = @ptrCast(@alignCast(ptr));
        const off = addr & 0xFF;
        if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6);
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
        const self: *MockHwServicesBus = @ptrCast(@alignCast(ptr));
        if ((addr & 0xFF) == board.hal_mmio.riic.off_icdrt and self.tx_len < self.tx_log.len) {
            self.tx_log[self.tx_len] = val;
            self.tx_len += 1;
        }
        if ((addr & 0xFF) == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_st) != 0) {
            self.rx_idx = 0;
        }
    }

    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *MockHwServicesBus = @ptrCast(@alignCast(ptr));
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
            return if (off == board.hal_mmio.port_io.off_pcntr2) self.port_in[bank] else self.port_out[bank];
        }
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockHwServicesBus = @ptrCast(@alignCast(ptr));
        if (self.write_count < self.write_addrs.len) {
            self.write_addrs[self.write_count] = addr;
            self.write_vals[self.write_count] = val;
            self.write_count += 1;
        }
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
            if (off == board.hal_mmio.port_io.off_pcntr3) {
                self.port_out[bank] |= (val & 0xFFFF);
                self.port_out[bank] &= ~(val >> 16);
            }
        }
    }

    fn bar(_: *anyopaque) void {}
};

test "decodeFavoritesInto decodes FAV1 in-place and preserves prior store on errors" {
    var src = board.dap_extras.FavoritesStore{};
    _ = try src.add(0x1111_2222_3333_4444);
    _ = try src.add(0x5555_6666_7777_8888);
    var enc_buf: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined;
    const encoded = try src.encode(&enc_buf);

    var dst = board.dap_extras.FavoritesStore{};
    try decodeFavoritesInto(encoded, &dst);
    try std.testing.expectEqual(@as(usize, 2), dst.count());
    try std.testing.expect(dst.contains(0x1111_2222_3333_4444));
    try std.testing.expect(dst.contains(0x5555_6666_7777_8888));
    try std.testing.expect(!dst.dirty);

    // Corrupt CRC must fail cleanly and leave `dst` intact.
    var bad: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined;
    @memcpy(bad[0..encoded.len], encoded);
    bad[encoded.len - 1] ^= 0xFF;
    try std.testing.expectError(board.dap_extras.FavError.CrcMismatch, decodeFavoritesInto(bad[0..encoded.len], &dst));
    try std.testing.expectEqual(@as(usize, 2), dst.count());
    try std.testing.expect(dst.contains(0x1111_2222_3333_4444));
}
