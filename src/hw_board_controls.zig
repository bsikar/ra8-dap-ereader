//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Extracted board control primitives for `src/hw_services.zig`:
//! - `AudioRelaySequencer` (`>= 10 ms` mute settle before `K400..405` relay switching)
//! - `DebouncedButton` mechanical switch debouncer
//! - `TPS61052 @ 0x33` / `FLASH_STROBE` (`P206`) flash/torch controller (`<= 300 mA` cap)
//! - `capFrontlightPower` (`<= 650 mW` Rev 1.1 dual TPS61165 combined cap)
//! - `decodeFavoritesInto` in-place Extended M3U (`FAVS.M3U`) decoder
//! - `OPT4001`, `LIS2DTW12`, and physical active-LOW input helpers
//! - Anti-back-powering audio & EPD rail-drop guards.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");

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

pub fn ungateMstpBit(mmio: board.hal_mmio.MmioBus, reg_addr: usize, bit: u32) void {
    mmio.write32(reg_addr, mmio.read32(reg_addr) & ~bit);
    _ = mmio.read32(reg_addr);
    mmio.barrier();
}

/// Single-sourced in-place Extended M3U favorites decoder (delegates to `board.dap_extras`).
pub const decodeFavoritesInto = board.dap_extras.FavoritesStore.decodeInto;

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

pub const bq25798_reg = board.telemetry.bq25798_reg;
pub const ChargeCareMode = board.telemetry.ChargeCareMode;
pub const Bq25798BootConfig = board.telemetry.Bq25798BootConfig;
pub const initBq25798 = board.telemetry.initBq25798;
pub const Bq25798CareController = board.telemetry.Bq25798CareController;

/// Sliding-window metadata for chunked SD audio streaming (eliminates the 2 MiB whole-file ceiling).
pub const AudioStreamWin = struct {
    pub const flac_refill_low_water: usize = 128 * 1024;
    pub const mp3_refill_low_water: usize = 64 * 1024;

    active: bool = false,
    track_id: u32 = 0,
    file_size: u64 = 0,
    win_file_off: u64 = 0,
    win_len: usize = 0,
    path_buf: [96]u8 = @splat(0),
    path_len: u8 = 0,

    pub fn reset(self: *AudioStreamWin) void {
        self.active = false;
        self.track_id = 0;
        self.file_size = 0;
        self.win_file_off = 0;
        self.win_len = 0;
        self.path_len = 0;
    }

    pub fn setPath(self: *AudioStreamWin, p: []const u8) void {
        const n = @min(p.len, self.path_buf.len);
        @memcpy(self.path_buf[0..n], p[0..n]);
        self.path_len = @intCast(n);
    }

    pub fn path(self: *const AudioStreamWin) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

/// Debounces/coalesces synchronous `/STATE/DEVICE.JSN` SD writes across rapid page
/// turns and 150 ms volume repeats while flushing immediately on book/track change or suspend.
pub const PersistCoalescer = struct {
    pub const default_debounce_ms: u64 = 2_000;

    dirty: bool = false,
    flushed_once: bool = false,
    last_flush_ms: u64 = 0,
    last_book_id: u64 = 0,
    last_track_id: u32 = 0,
    debounce_ms: u64 = default_debounce_ms,

    pub fn reset(self: *PersistCoalescer) void {
        self.* = .{};
    }

    pub fn shouldFlush(self: *PersistCoalescer, now_ms: u64, force: bool) bool {
        if (!self.flushed_once or force or (now_ms -| self.last_flush_ms >= self.debounce_ms)) {
            self.dirty = false;
            self.flushed_once = true;
            self.last_flush_ms = now_ms;
            return true;
        }
        self.dirty = true;
        return false;
    }
};

pub const mic_flush_chunk_bytes: usize = 64 * 1024;
pub const mic_stream_max_pcm_bytes: u32 = 256 * 1024 * 1024;

/// Powers BOTH `AUDIO_DIG_EN` (IOVDD/MEMS) and `AUDIO_AUX_EN` (TLV320ADC5120 AVDD),
/// polls `AUDIO_AUX_PG`, and initializes TLV320ADC5120 (0x4E) bias, gain, HPF, and channels.
pub fn powerAndInitMicAdc(mmio: board.hal_mmio.MmioBus, gain_db: u8, hpf_enabled: bool) bool {
    var dig = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.dig_en);
    var aux = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_en);
    dig.writeHigh(true);
    aux.writeHigh(true);
    mmio.barrier();
    const pg = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.aux_pg);
    var tries: u32 = 0;
    while (tries < 4096 and !pg.readHigh()) : (tries += 1) mmio.barrier();
    if (!pg.readHigh()) return false;
    var bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return false;
    const lock = board.ipc_layout.riic0LockPtr();
    if (!lock.tryAcquireCpu0(mmio, 32)) return false;
    defer lock.releaseCpu0(mmio);
    const gain_reg: u8 = @as(u8, @min(gain_db, 42)) << 2;
    const hpf_reg: u8 = if (hpf_enabled) 0x01 else 0x00;
    const regs = [_][2]u8{
        .{ 0x02, 0x81 }, .{ 0x3B, 0x70 },     .{ 0x3C, 0x20 },    .{ 0x3D, gain_reg },
        .{ 0x41, 0x00 }, .{ 0x42, gain_reg }, .{ 0x6B, hpf_reg }, .{ 0x73, 0xC0 },
        .{ 0x74, 0xC0 }, .{ 0x75, 0xE0 },
    };
    for (regs) |pair| bus.write(0x4E, &pair) catch return false;
    return true;
}

pub const MicRecordError = error{
    NotRecording,
    NoRxPcmSamples,
    BufferTooSmall,
    SdNotMounted,
    WriteFailed,
};

/// Finalizes a `WavClipWriter` into `buf` only when live RX PCM frames were appended.
/// Refuses to emit a header-only 44-byte `0`-sample WAV (`error.NoRxPcmSamples`).
pub fn finalizeMicWavSlice(
    writer: *board.dap_extras.WavClipWriter,
    buf: []u8,
    written_bytes: usize,
) MicRecordError![]const u8 {
    if (writer.data_bytes_written == 0) return error.NoRxPcmSamples;
    if (buf.len <= board.dap_extras.wav_header_size) return error.BufferTooSmall;
    var sink = board.dap_extras.SliceSink{
        .buf = buf,
        .high_water = @min(written_bytes, buf.len),
    };
    const stats = writer.finalize(sink.sink()) catch return error.WriteFailed;
    if (stats.data_bytes == 0 or stats.frames_written == 0) return error.NoRxPcmSamples;
    return sink.written();
}

/// Convert an RGGB Bayer RAW8 sensor frame (or grayscale host PGM) into a
/// smooth BT.601 grayscale E-Ink viewfinder preview without Bayer mosaic aliasing.
pub fn bayerRggb8ToPreviewLuma(
    raw: []const u8,
    src_w: u16,
    src_h: u16,
    dst: []u8,
    dst_w: u16,
    dst_h: u16,
) void {
    const sw: usize = src_w;
    const sh: usize = src_h;
    const dw: usize = dst_w;
    const dh: usize = dst_h;
    if (sw < 2 or sh < 2 or dw == 0 or dh == 0) return;
    if (raw.len < sw * sh or dst.len < dw * dh) return;
    const qw: usize = sw / 2;
    const qh: usize = sh / 2;
    for (0..dh) |dy| {
        const sy0: usize = ((dy * qh) / dh) * 2;
        const row0 = sy0 * sw;
        const row1 = (sy0 + 1) * sw;
        const dst_row = dy * dw;
        for (0..dw) |dx| {
            const sx0: usize = ((dx * qw) / dw) * 2;
            const r: u32 = raw[row0 + sx0];
            const gr: u32 = raw[row0 + sx0 + 1];
            const gb: u32 = raw[row1 + sx0];
            const b: u32 = raw[row1 + sx0 + 1];
            const g: u32 = (gr + gb + 1) >> 1;
            dst[dst_row + dx] = @intCast((77 * r + 150 * g + 29 * b) >> 8);
        }
    }
}

pub fn deterministicTrackId(name: []const u8) u32 {
    var h: u32 = 0x811c_9dc5;
    for (name) |b| {
        h ^= std.ascii.toLower(b);
        h *%= 0x0100_0193;
    }
    return if (h == 0) 1 else h;
}

pub fn endsWithIgnoreCase(hay: []const u8, suffix: []const u8) bool {
    if (hay.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(hay[hay.len - suffix.len ..], suffix);
}

pub fn parseImgId(name: []const u8) ?u32 {
    if (name.len < 8) return null;
    if (!std.ascii.eqlIgnoreCase(name[0..4], "IMG_")) return null;
    var val: u32 = 0;
    var digits: usize = 0;
    for (name[4..]) |ch| {
        if (ch < '0' or ch > '9') break;
        const prod = std.math.mul(u32, val, 10) catch return null;
        val = std.math.add(u32, prod, ch - '0') catch return null;
        digits += 1;
    }
    return if (digits > 0) val else null;
}

/// Overflow-safe byte-to-KiB ceiling conversion (`>= 1 KiB`, safe up to `maxInt(u32)`).
pub fn bytesToKbCeil(bytes: u32) u32 {
    const kb: u32 = @intCast((@as(u64, bytes) + 1023) / 1024);
    return @max(@as(u32, 1), kb);
}

/// Direct buffer path join (`"<dir>/<file>"`) avoiding `std.fmt.bufPrint` MRAM bloat.
pub fn joinDirAndFile(out: []u8, dir: []const u8, file: []const u8) ?[]const u8 {
    const total = std.math.add(usize, dir.len, 1 + file.len) catch return null;
    if (total > out.len) return null;
    @memcpy(out[0..dir.len], dir);
    out[dir.len] = '/';
    @memcpy(out[dir.len + 1 .. total], file);
    return out[0..total];
}

const assets_cache = board.linker_contract.sdram_app_assets_cache;
pub const sdram_epub_scratch_base: usize = assets_cache.base;
pub const sdram_epub_scratch_size: usize = 2 * 1024 * 1024;
pub const sdram_wav_scratch_base: usize = sdram_epub_scratch_base + sdram_epub_scratch_size;
pub const sdram_wav_scratch_size: usize = 2 * 1024 * 1024;
pub const sdram_cam_viewer_scratch_base: usize = sdram_wav_scratch_base + sdram_wav_scratch_size;
pub const sdram_cam_viewer_scratch_size: usize = 256 * 1024;
pub const sdram_flac_planar_base: usize = sdram_cam_viewer_scratch_base + sdram_cam_viewer_scratch_size;
pub const sdram_flac_planar_size: usize = 512 * 1024;
pub const cam_thumb_slot_bytes: usize = 64 * 1024;
pub const max_reload_thumbs: usize = 8;
pub const sdram_cam_thumb_base: usize = sdram_flac_planar_base + sdram_flac_planar_size;
pub const sdram_cam_thumb_size: usize = max_reload_thumbs * cam_thumb_slot_bytes;
pub const sdram_mp3_dec_base: usize = sdram_cam_thumb_base + sdram_cam_thumb_size;
pub const sdram_mp3_dec_size: usize = 64 * 1024;
pub const sdram_cue_sheet_base: usize = sdram_mp3_dec_base + sdram_mp3_dec_size;
pub const sdram_cue_sheet_size: usize = 32 * 1024;
pub const sdram_rec_wav_base: usize = sdram_cue_sheet_base + sdram_cue_sheet_size;
pub const sdram_rec_wav_size: usize = 256 * 1024;
pub const sdram_cam_jpeg_scratch_base: usize = sdram_rec_wav_base + sdram_rec_wav_size;
pub const sdram_cam_jpeg_scratch_size: usize = 128 * 1024;
pub const sdram_cover_art_base: usize = sdram_cam_jpeg_scratch_base + sdram_cam_jpeg_scratch_size;
pub const sdram_cover_art_size: usize = 128 * 1024;
pub const sdram_cover_decode_base: usize = sdram_cover_art_base + sdram_cover_art_size;
pub const sdram_cover_decode_size: usize = 512 * 1024;
pub const sdram_dsd_dec_base: usize = sdram_cover_decode_base + sdram_cover_decode_size;
pub const sdram_dsd_dec_size: usize = 16 * 1024;
pub const sdram_m4a_dec_base: usize = sdram_dsd_dec_base + sdram_dsd_dec_size;
pub const sdram_m4a_dec_size: usize = 64 * 1024;
pub const sdram_ogg_dec_base: usize = sdram_m4a_dec_base + sdram_m4a_dec_size;
pub const sdram_ogg_dec_size: usize = 64 * 1024;
pub const sdram_scan_scratch_base: usize = sdram_ogg_dec_base + sdram_ogg_dec_size;
pub const sdram_scan_scratch_size: usize = 128 * 1024;
pub const sdram_media_scratch_end: usize = sdram_scan_scratch_base + sdram_scan_scratch_size;

comptime {
    const cam = board.linker_contract.sdram_camera_capture;
    if (sdram_media_scratch_end > assets_cache.base + assets_cache.size)
        @compileError("media scratch overflows SDRAM_APP_ASSETS_CACHE");
    if (sdram_epub_scratch_base < cam.base + cam.size or sdram_cam_thumb_base < cam.base + cam.size)
        @compileError("media scratch must not alias SDRAM_CAMERA_CAPTURE");
    if (@sizeOf(board.mp3_decoder.Decoder) > sdram_mp3_dec_size)
        @compileError("mp3_decoder.Decoder exceeds SDRAM window");
    if (@sizeOf(board.aiff_cue_parser.CueSheet) > sdram_cue_sheet_size)
        @compileError("aiff_cue_parser.CueSheet exceeds SDRAM window");
    if (@sizeOf(board.dsd_decoder.Decoder) > sdram_dsd_dec_size)
        @compileError("dsd_decoder.Decoder exceeds SDRAM window");
    if (@sizeOf(board.m4a_decoder.Decoder) > sdram_m4a_dec_size)
        @compileError("m4a_decoder.Decoder exceeds SDRAM window");
    if (@sizeOf(board.ogg_opus_decoder.Decoder) > sdram_ogg_dec_size)
        @compileError("ogg_opus_decoder.Decoder exceeds SDRAM window");
}

pub const MusicFileRef = struct {
    track_id: u32 = 0,
    name_buf: [96]u8 = @splat(0),
    name_len: u8 = 0,
    cue_offset_ms: u32 = 0,
    cue_end_ms: u32 = 0,
    file_size: u32 = 0,

    pub fn name(self: *const MusicFileRef) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

fn sdramSlice(comptime base: usize, comptime size: usize) []u8 {
    return if (builtin.os.tag == .freestanding) @as([*]u8, @ptrFromInt(base))[0..size] else &.{};
}

pub fn epubScratchBuf() []u8 {
    return sdramSlice(sdram_epub_scratch_base, sdram_epub_scratch_size);
}
pub fn wavScratchBuf() []u8 {
    return sdramSlice(sdram_wav_scratch_base, sdram_wav_scratch_size);
}
pub fn camViewerScratchBuf() ?[]u8 {
    return if (builtin.os.tag == .freestanding) sdramSlice(sdram_cam_viewer_scratch_base, sdram_cam_viewer_scratch_size) else null;
}
pub fn flacPlanarBuf() []i32 {
    return if (builtin.os.tag == .freestanding) @as([*]i32, @ptrFromInt(sdram_flac_planar_base))[0 .. sdram_flac_planar_size / @sizeOf(i32)] else &.{};
}
pub fn cueSheetPtr() ?*board.aiff_cue_parser.CueSheet {
    return if (builtin.os.tag == .freestanding) @ptrFromInt(sdram_cue_sheet_base) else null;
}
pub fn recWavBuf() []u8 {
    return sdramSlice(sdram_rec_wav_base, sdram_rec_wav_size);
}
pub fn camJpegScratchBuf() []u8 {
    return sdramSlice(sdram_cam_jpeg_scratch_base, sdram_cam_jpeg_scratch_size);
}
pub fn coverArtBuf() []u8 {
    return sdramSlice(sdram_cover_art_base, sdram_cover_art_size);
}
pub fn coverDecodeBuf() []u8 {
    return sdramSlice(sdram_cover_decode_base, sdram_cover_decode_size);
}
pub fn scanScratchBuf() []u8 {
    return sdramSlice(sdram_scan_scratch_base, sdram_scan_scratch_size);
}

test "hw_board_controls enforces 650 mW frontlight cap, 300 mA flash cap, debounce, relays, and anti-back-powering" {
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
    var hw: MockBoardControlsBus = .{};
    try std.testing.expect(setCameraFlash(hw.bus(), .flash, 900, true));
    try std.testing.expect(hw.pinOutHigh(board.gpio.camera.flash_strobe));
    try std.testing.expectEqual(@as(u8, (@as(u8, board.i2c.addr.tps61052) << 1)), hw.tx_log[0]);
    try std.testing.expectEqual(@as(u8, 0x01), hw.tx_log[1]);
    try std.testing.expectEqual(@as(u8, 0b010), hw.tx_log[2]); // strictly <= 300 mA
    try std.testing.expect(setCameraFlash(hw.bus(), .shutdown, 0, false));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.camera.flash_strobe));

    // 3. DebouncedButton suppresses switch bounce within debounce window and re-arms after clean release.
    var btn = DebouncedButton{ .debounce_ms = 50 };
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
    const exp: u4 = 3;
    const mant: u20 = 0x12345;
    const cnt: u4 = 5;
    const crc = computeOpt4001Crc(exp, mant, cnt);
    const hi: u16 = (@as(u16, exp) << 12) | @as(u16, @intCast(mant >> 8));
    const lo: u16 = (@as(u16, @intCast(mant & 0xFF)) << 8) | (@as(u16, cnt) << 4) | crc;
    const mlux = decodeOpt4001MilliLux(hi, lo) orelse return error.TestUnexpectedResult;
    try std.testing.expect(mlux > 250_000);
    try std.testing.expectEqual(@as(?u32, null), decodeOpt4001MilliLux(hi, lo ^ 0x0001));

    var hw: MockBoardControlsBus = .{};
    hw.rx_seq = &.{ @truncate(hi >> 8), @truncate(hi), @truncate(lo >> 8), @truncate(lo) };
    try std.testing.expectEqual(@as(?u32, mlux), pollOpt4001MilliLux(hw.bus()));

    hw.setPinIn(board.gpio.buttons.cover_int_n, false);
    hw.setPinIn(board.gpio.buttons.page_next_n, false);
    hw.setPinIn(board.gpio.buttons.vol_up_n, false);
    const e1 = readPhysicalInputsRaw(hw.bus());
    try std.testing.expect(e1.cover_closed and e1.page_next and e1.vol_up);
    try std.testing.expect(!e1.page_prev and !e1.vol_down);

    try std.testing.expectEqual(@as(i32, 999), board.orientation_mgr.decodeLis2dtw12AxisMg(0x04, 0x20, .g4));
    try std.testing.expectEqual(@as(i32, -999), board.orientation_mgr.decodeLis2dtw12AxisMg(0xFC, 0xDF, .g4));
}

test "decodeFavoritesInto decodes FAVS.M3U in-place and preserves prior store on errors" {
    var src = board.dap_extras.FavoritesStore{};
    _ = try src.add("/MUSIC/01_Bach.FLAC");
    _ = try src.add("/MUSIC/02_Miles.WAV");
    var enc_buf: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined;
    const encoded = try src.encode(&enc_buf);

    var dst = board.dap_extras.FavoritesStore{};
    try decodeFavoritesInto(encoded, &dst);
    try std.testing.expectEqual(@as(usize, 2), dst.count());
    try std.testing.expect(dst.contains("/MUSIC/01_Bach.FLAC"));
    try std.testing.expect(dst.contains("/MUSIC/02_Miles.WAV"));
    try std.testing.expect(!dst.dirty);

    // Malformed M3U must fail cleanly and leave `dst` intact.
    try std.testing.expectError(board.dap_extras.FavError.InvalidFormat, decodeFavoritesInto("NOT_M3U\n", &dst));
    try std.testing.expectEqual(@as(usize, 2), dst.count());
    try std.testing.expect(dst.contains("/MUSIC/01_Bach.FLAC"));
}

const MockBoardControlsBus = struct {
    port_in: [16]u32 = @splat(0xFFFF),
    port_out: [16]u32 = @splat(0),
    tx_log: [64]u8 = @splat(0),
    tx_len: usize = 0,
    rx_seq: []const u8 = &.{},
    rx_idx: usize = 0,

    fn bus(self: *MockBoardControlsBus) board.hal_mmio.MmioBus {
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

    fn setPinIn(self: *MockBoardControlsBus, sig: board.gpio.Signal, high: bool) void {
        const bit: u32 = @as(u32, 1) << sig.port.pin;
        if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
    }

    fn pinOutHigh(self: *const MockBoardControlsBus, sig: board.gpio.Signal) bool {
        return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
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
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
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
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
            return if (off == board.hal_mmio.port_io.off_pcntr2) self.port_in[bank] else self.port_out[bank];
        }
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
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
