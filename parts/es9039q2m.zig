//! ESS ES9039Q2M virtual stereo reference DAC (`I2C_SENS` @ 0x48, isolated
//! via U404 + U424 PCA9306DCUR gated by `AUDIO_DIG_EN` & `AUDIO_AUX_EN`).
//!
//! Exposes full I2C register model (filter, half-dB volume, mute, sample rate,
//! MCLK family, soft-reset, rail/isolator gating) plus a live PCM/I2S stream
//! analyzer hookable directly from MCU `SSIE1` TX tap computing `frames_rx`,
//! `clock_locked`, `underrun_count`, `rms_dbfs_dc`, `peak_dbfs_dc`,
//! `noise_floor_dbfs_dc`, `snr_db_dc`, and DC-offset fault trip driving
//! active-low `AUDIO_FAULT_N` (`P008`).
const std = @import("std");
const pca9306 = @import("pca9306.zig");

pub const I2cError = error{
    Nack,
    BusIsolated,
    InvalidLength,
    UnsupportedCommand,
};

pub const address: u7 = 0x48;
pub const default_chip_id: u8 = 0x39;

/// Number of stereo frames per analysis window for RMS/peak/DC computation.
pub const analysis_window_frames: u32 = 64;
/// Sustained DC offset threshold (permille of full scale) that trips `AUDIO_FAULT_N`.
pub const default_dc_fault_threshold_permille: u16 = 250;

pub const reg = struct {
    pub const sys_config: u8 = 0x00;
    pub const sys_mode_config: u8 = 0x01;
    pub const dac_clock_config: u8 = 0x02;
    pub const master_clock_config: u8 = 0x03;
    pub const input_select: u8 = 0x39;
    pub const tdm_config: u8 = 0x3A;
    pub const volume_ch1: u8 = 0x4A;
    pub const volume_ch2: u8 = 0x4B;
    pub const dac_mute: u8 = 0x56;
    pub const filter_shape: u8 = 0x58;
    pub const automute_enable: u8 = 0x5A;
    pub const status_read: u8 = 0xE0;
    pub const chip_id: u8 = 0xE1;
};

pub const FilterShape = enum(u3) {
    minimum_phase = 0,
    linear_phase_fast_apodizing = 1,
    linear_phase_fast = 2,
    linear_phase_fast_low_ripple = 3,
    linear_phase_slow = 4,
    minimum_phase_fast = 5,
    minimum_phase_slow = 6,
    minimum_phase_slow_low_dispersion = 7,

    pub fn label(self: FilterShape) []const u8 {
        return switch (self) {
            .minimum_phase => "minimum_phase",
            .linear_phase_fast_apodizing => "linear_phase_fast_apodizing",
            .linear_phase_fast => "linear_phase_fast",
            .linear_phase_fast_low_ripple => "linear_phase_fast_low_ripple",
            .linear_phase_slow => "linear_phase_slow",
            .minimum_phase_fast => "minimum_phase_fast",
            .minimum_phase_slow => "minimum_phase_slow",
            .minimum_phase_slow_low_dispersion => "minimum_phase_slow_low_dispersion",
        };
    }
};

pub const InputFormat = enum(u2) {
    i2s = 0,
    left_justified = 1,
    dsd = 2,
    dop = 3,
};

pub const MclkFamily = enum(u1) {
    family_44k1 = 0,
    family_48k = 1,
};

/// Live PCM/I2S stream metrics matching `AudioSignalTelemetry` in DAP UI.
pub const SignalTelemetry = struct {
    frames_rx: u64,
    words_rx: u64,
    clock_locked: bool,
    underrun_count: u32,
    dc_fault_count: u32,
    dc_fault_active: bool,
    dc_offset_permille: i16,
    rms_dbfs_dc: ?i16,
    peak_dbfs_dc: ?i16,
    noise_floor_dbfs_dc: ?i16,
    snr_db_dc: ?u16,
};

pub const Telemetry = struct {
    powered: bool,
    dac_enabled: bool,
    mclk_hz: u32,
    sample_rate_hz: u32,
    bit_depth: u8,
    input_format: InputFormat,
    filter: FilterShape,
    volume_ch1_half_db: i16,
    volume_ch2_half_db: i16,
    ch1_muted: bool,
    ch2_muted: bool,
    all_muted: bool,
    automute_enabled: bool,
    frames_rx: u64,
    clock_locked: bool,
    underrun_count: u32,
    dc_fault_count: u32,
    dc_fault_active: bool,
    rms_dbfs_dc: ?i16,
    peak_dbfs_dc: ?i16,
    noise_floor_dbfs_dc: ?i16,
    snr_db_dc: ?u16,
};

pub const Es9039q2m = struct {
    audio_dig_en: bool = true,
    audio_aux_en: bool = true,
    /// Optional upstream (`U404` `AUDIO_DIG_EN`) and downstream (`U424` `AUDIO_AUX_EN`)
    /// cascaded `PCA9306DCUR` bus isolators.
    upstream_isolator: ?*pca9306.Pca9306 = null,
    isolator: ?*pca9306.Pca9306 = null,
    mclk_family: MclkFamily = .family_48k,

    reg_sys_config: u8 = 0x00,
    reg_sys_mode: u8 = 0x00,
    reg_dac_clock: u8 = 15,
    reg_master_clock: u8 = 0x00,
    reg_input_select: u8 = 0x00,
    reg_tdm_config: u8 = 0x00,
    reg_vol_ch1: u8 = 0x40,
    reg_vol_ch2: u8 = 0x40,
    reg_mute: u8 = 0x03,
    reg_filter_shape: u8 = @backingInt(FilterShape.minimum_phase_fast),
    reg_automute: u8 = 0x01,

    reg_ptr: u8 = 0,
    override_sample_rate_hz: ?u32 = null,
    bit_depth: u8 = 32,

    // Real PCM/I2S stream analyzer state (zero-heap, deterministic)
    words_rx: u64 = 0,
    frames_rx: u64 = 0,
    clock_locked: bool = false,
    /// Optional live external MCLK status register + bit mask (e.g. XU316 clock-locked status).
    ext_clock_status_ptr: ?*const u8 = null,
    ext_clock_status_mask: u8 = 0,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    dc_fault_active: bool = false,
    dc_fault_threshold_permille: u16 = default_dc_fault_threshold_permille,

    word_phase: u1 = 0,
    pending_left: i32 = 0,
    win_frames: u32 = 0,
    win_sum_sq: f64 = 0.0,
    win_sum_dc_l: f64 = 0.0,
    win_sum_dc_r: f64 = 0.0,
    win_peak: f64 = 0.0,

    rms_dbfs_dc: ?i16 = null,
    peak_dbfs_dc: ?i16 = null,
    noise_floor_dbfs_dc: ?i16 = null,
    snr_db_dc: ?u16 = null,
    dc_offset_permille: i16 = 0,
    measured_noise_floor_dc: ?i16 = null,

    pub fn setPowerRails(self: *Es9039q2m, audio_dig_en: bool, audio_aux_en: bool) void {
        self.audio_dig_en = audio_dig_en;
        self.audio_aux_en = audio_aux_en;
        if (self.isIsolated()) {
            self.clock_locked = false;
        }
    }

    pub fn attachIsolator(self: *Es9039q2m, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    /// Attach both cascaded Rev 1.1 audio I2C isolators (`U404` -> `U424`).
    pub fn attachCascadedIsolators(self: *Es9039q2m, upstream_iso: *pca9306.Pca9306, downstream_iso: *pca9306.Pca9306) void {
        self.upstream_isolator = upstream_iso;
        self.isolator = downstream_iso;
    }

    pub fn setMclkFamily(self: *Es9039q2m, family: MclkFamily) void {
        self.mclk_family = family;
    }

    pub fn setStreamSampleRateHz(self: *Es9039q2m, rate_hz: ?u32) void {
        self.override_sample_rate_hz = rate_hz;
    }

    pub fn isIsolated(self: *const Es9039q2m) bool {
        return !(self.audio_dig_en and self.audio_aux_en);
    }

    fn checkIsolators(self: *const Es9039q2m) bool {
        if (self.upstream_isolator) |iso_up| {
            if (!iso_up.checkAccess(address)) return false;
        }
        if (self.isolator) |iso_dn| {
            if (!iso_dn.checkAccess(address)) return false;
        }
        return true;
    }

    pub fn i2cAck(self: *const Es9039q2m) bool {
        if (!self.checkIsolators()) return false;
        return !self.isIsolated();
    }

    pub fn isMuted(self: *const Es9039q2m) bool {
        return (self.reg_mute & 0x03) == 0x03 or self.isIsolated();
    }

    pub fn dcFaultActive(self: *const Es9039q2m) bool {
        return self.dc_fault_active;
    }

    /// Active-low `AUDIO_FAULT_N` (`P008`): LOW when DC-offset protection is tripped.
    pub fn faultNPin(self: *const Es9039q2m) bool {
        return !self.dc_fault_active;
    }

    pub fn clearDcFault(self: *Es9039q2m) void {
        self.dc_fault_active = false;
    }

    pub fn recordUnderrun(self: *Es9039q2m) void {
        self.underrun_count +|= 1;
    }

    pub fn setUnderrunCount(self: *Es9039q2m, count: u32) void {
        self.underrun_count = count;
    }

    pub fn resetStreamStats(self: *Es9039q2m) void {
        self.words_rx = 0;
        self.frames_rx = 0;
        self.clock_locked = false;
        self.underrun_count = 0;
        self.word_phase = 0;
        self.pending_left = 0;
        self.win_frames = 0;
        self.win_sum_sq = 0.0;
        self.win_sum_dc_l = 0.0;
        self.win_sum_dc_r = 0.0;
        self.win_peak = 0.0;
        self.rms_dbfs_dc = null;
        self.peak_dbfs_dc = null;
        self.noise_floor_dbfs_dc = null;
        self.snr_db_dc = null;
        self.dc_offset_permille = 0;
        self.measured_noise_floor_dc = null;
    }

    /// Hookable directly into `MountHost.attachAudioTap(1, ...)` from `SSIE1` TX.
    pub fn ssieTapThunk(ctx: *anyopaque, word: u32) void {
        const self: *Es9039q2m = @ptrCast(@alignCast(ctx));
        self.feedPcmWord(word);
    }

    /// Feeds one 32-bit I2S/PCM slot word (alternating Left then Right).
    pub fn feedPcmWord(self: *Es9039q2m, word: u32) void {
        if (self.isIsolated()) {
            self.clock_locked = false;
            return;
        }
        self.words_rx +|= 1;
        const sample = self.decodeWord(word);
        if (self.word_phase == 0) {
            self.pending_left = sample;
            self.word_phase = 1;
        } else {
            self.word_phase = 0;
            self.feedPcmStereo(self.pending_left, sample);
        }
    }

    /// Feeds one signed stereo PCM frame into the live stream analyzer.
    pub fn feedPcmStereo(self: *Es9039q2m, l: i32, r: i32) void {
        if (self.isIsolated()) {
            self.clock_locked = false;
            return;
        }
        self.frames_rx +|= 1;
        self.clock_locked = true;

        const fs = self.effectiveFullScale(l, r);
        const nl: f64 = @as(f64, @floatFromInt(l)) / fs;
        const nr: f64 = @as(f64, @floatFromInt(r)) / fs;

        self.win_sum_sq += 0.5 * (nl * nl + nr * nr);
        self.win_sum_dc_l += nl;
        self.win_sum_dc_r += nr;
        const frame_peak = @max(@abs(nl), @abs(nr));
        if (frame_peak > self.win_peak) self.win_peak = frame_peak;
        self.win_frames += 1;

        const n_f: f64 = @floatFromInt(self.win_frames);
        const rms = @sqrt(self.win_sum_sq / n_f);
        const floor_dc = self.dacFloorDbfsDc();
        const rms_dc = linearToDbfsDc(rms, floor_dc);
        const peak_dc = linearToDbfsDc(self.win_peak, floor_dc);

        const dc_l = self.win_sum_dc_l / n_f;
        const dc_r = self.win_sum_dc_r / n_f;
        const dominant_dc = if (@abs(dc_l) >= @abs(dc_r)) dc_l else dc_r;
        const dc_pm = floatToPermille(dominant_dc);

        const completed_window = self.win_frames >= analysis_window_frames;
        if (completed_window or self.rms_dbfs_dc == null) {
            self.rms_dbfs_dc = rms_dc;
            self.peak_dbfs_dc = peak_dc;
            self.dc_offset_permille = dc_pm;
        }

        if (completed_window) {
            if (rms_dc <= -600) {
                if (self.measured_noise_floor_dc) |prev| {
                    self.measured_noise_floor_dc = @min(prev, rms_dc);
                } else {
                    self.measured_noise_floor_dc = rms_dc;
                }
            }
            const abs_dc_pm: u16 = @intCast(@abs(dc_pm));
            if (abs_dc_pm >= self.dc_fault_threshold_permille) {
                if (!self.dc_fault_active) {
                    self.dc_fault_count +|= 1;
                }
                self.dc_fault_active = true;
            }
            self.win_frames = 0;
            self.win_sum_sq = 0.0;
            self.win_sum_dc_l = 0.0;
            self.win_sum_dc_r = 0.0;
            self.win_peak = 0.0;
        }

        const effective_floor = self.measured_noise_floor_dc orelse floor_dc;
        self.noise_floor_dbfs_dc = effective_floor;
        const cur_rms = self.rms_dbfs_dc orelse floor_dc;
        self.snr_db_dc = if (cur_rms > effective_floor)
            @intCast(cur_rms - effective_floor)
        else
            0;
    }

    pub fn sampleRateHz(self: *const Es9039q2m) u32 {
        if (self.override_sample_rate_hz) |sr| return sr;
        const base: u32 = switch (self.mclk_family) {
            .family_44k1 => 705_600,
            .family_48k => 768_000,
        };
        const div: u32 = @as(u32, self.reg_dac_clock & 0x3F) + 1;
        return base / div;
    }

    pub fn i2cWrite(self: *Es9039q2m, data: []const u8) I2cError!void {
        if (!self.checkIsolators()) return error.BusIsolated;
        if (self.isIsolated()) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |byte, idx| {
            const target: u8 = base_reg +% @as(u8, @truncate(idx));
            self.writeReg(target, byte);
        }
    }

    pub fn i2cRead(self: *Es9039q2m, out: []u8) I2cError!usize {
        if (!self.checkIsolators()) return error.BusIsolated;
        if (self.isIsolated()) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = self.readReg(target);
        }
        return out.len;
    }

    fn decodeWord(self: *const Es9039q2m, word: u32) i32 {
        const raw: i32 = @bitCast(word);
        if (self.bit_depth == 16) {
            const upper = word & 0xFFFF_0000;
            if (upper == 0x0000_0000 or upper == 0xFFFF_0000) {
                const s16: i16 = @truncate(raw);
                return @as(i32, s16);
            }
        } else if (self.bit_depth == 24) {
            const upper = word & 0xFF00_0000;
            if (upper == 0x0000_0000 or upper == 0xFF00_0000) {
                const s24: i24 = @truncate(raw);
                return @as(i32, s24);
            }
        }
        return raw;
    }

    fn effectiveFullScale(self: *const Es9039q2m, l: i32, r: i32) f64 {
        const max_abs: u32 = @max(@abs(l), @abs(r));
        if (self.bit_depth == 16 and max_abs <= 32_768) return 32_768.0;
        if (self.bit_depth == 24 and max_abs <= 8_388_608) return 8_388_608.0;
        return 2_147_483_648.0;
    }

    fn dacFloorDbfsDc(self: *const Es9039q2m) i16 {
        return switch (self.bit_depth) {
            16 => -980,
            24 => -1260,
            else => -1320,
        };
    }

    fn linearToDbfsDc(val: f64, floor_dc: i16) i16 {
        if (val <= 1e-7) return floor_dc;
        const clamped = @min(val, 1.0);
        const db_dc_f = 200.0 * @log10(clamped);
        const rounded: i32 = @intFromFloat(@round(db_dc_f));
        return @intCast(std.math.clamp(rounded, @as(i32, floor_dc), 0));
    }

    fn floatToPermille(val: f64) i16 {
        const scaled: i32 = @intFromFloat(@round(val * 1000.0));
        return @intCast(std.math.clamp(scaled, -1000, 1000));
    }

    fn writeReg(self: *Es9039q2m, addr: u8, val: u8) void {
        switch (addr) {
            reg.sys_config => {
                if ((val & 0x80) != 0) {
                    const dig = self.audio_dig_en;
                    const aux = self.audio_aux_en;
                    const fam = self.mclk_family;
                    const iso_up = self.upstream_isolator;
                    const iso = self.isolator;
                    self.* = .{
                        .audio_dig_en = dig,
                        .audio_aux_en = aux,
                        .mclk_family = fam,
                        .upstream_isolator = iso_up,
                        .isolator = iso,
                    };
                    return;
                }
                self.reg_sys_config = val;
            },
            reg.sys_mode_config => self.reg_sys_mode = val,
            reg.dac_clock_config => self.reg_dac_clock = val,
            reg.master_clock_config => self.reg_master_clock = val,
            reg.input_select => self.reg_input_select = val,
            reg.tdm_config => self.reg_tdm_config = val,
            reg.volume_ch1 => self.reg_vol_ch1 = val,
            reg.volume_ch2 => self.reg_vol_ch2 = val,
            reg.dac_mute => self.reg_mute = val & 0x03,
            reg.filter_shape => self.reg_filter_shape = val & 0x07,
            reg.automute_enable => self.reg_automute = val & 0x01,
            else => {},
        }
    }

    fn statusByte(self: *const Es9039q2m) u8 {
        if (self.isIsolated() or (self.reg_sys_config & 0x02) == 0) return 0x00;
        var st: u8 = 0x00;
        const ext_locked = if (self.ext_clock_status_ptr) |p| (p.* & self.ext_clock_status_mask) != 0 else false;
        if (self.clock_locked or ext_locked) st |= 0x01; // status_locked_bit (live SSIE1/XU316 clock)
        if ((self.reg_sys_mode & 0x02) != 0) st |= 0x08; // status_dsd_bit
        if ((self.reg_sys_mode & 0x04) != 0) st |= 0x10; // status_dop_bit
        return st;
    }

    fn readReg(self: *const Es9039q2m, addr: u8) u8 {
        return switch (addr) {
            reg.sys_config => self.reg_sys_config,
            reg.sys_mode_config => self.reg_sys_mode,
            reg.dac_clock_config => self.reg_dac_clock,
            reg.master_clock_config => self.reg_master_clock,
            reg.input_select => self.reg_input_select,
            reg.tdm_config => self.reg_tdm_config,
            reg.volume_ch1 => self.reg_vol_ch1,
            reg.volume_ch2 => self.reg_vol_ch2,
            reg.dac_mute => self.reg_mute,
            reg.filter_shape => self.reg_filter_shape,
            reg.automute_enable => self.reg_automute,
            reg.status_read => self.statusByte(),
            reg.chip_id => default_chip_id,
            else => 0x00,
        };
    }

    pub fn signalTelemetry(self: *const Es9039q2m) SignalTelemetry {
        return .{
            .frames_rx = self.frames_rx,
            .words_rx = self.words_rx,
            .clock_locked = self.clock_locked,
            .underrun_count = self.underrun_count,
            .dc_fault_count = self.dc_fault_count,
            .dc_fault_active = self.dc_fault_active,
            .dc_offset_permille = self.dc_offset_permille,
            .rms_dbfs_dc = self.rms_dbfs_dc,
            .peak_dbfs_dc = self.peak_dbfs_dc,
            .noise_floor_dbfs_dc = self.noise_floor_dbfs_dc,
            .snr_db_dc = self.snr_db_dc,
        };
    }

    pub fn telemetry(self: *const Es9039q2m) Telemetry {
        return .{
            .powered = !self.isIsolated(),
            .dac_enabled = !self.isIsolated() and ((self.reg_sys_config & 0x02) != 0),
            .mclk_hz = switch (self.mclk_family) {
                .family_44k1 => 45_158_400,
                .family_48k => 49_152_000,
            },
            .sample_rate_hz = self.sampleRateHz(),
            .bit_depth = self.bit_depth,
            .input_format = @fromBackingInt(@intCast(@as(u2, @truncate(self.reg_input_select & 0x03)))),
            .filter = @fromBackingInt(@intCast(@as(u3, @truncate(self.reg_filter_shape & 0x07)))),
            .volume_ch1_half_db = -@as(i16, self.reg_vol_ch1),
            .volume_ch2_half_db = -@as(i16, self.reg_vol_ch2),
            .ch1_muted = (self.reg_mute & 0x01) != 0,
            .ch2_muted = (self.reg_mute & 0x02) != 0,
            .all_muted = self.isMuted(),
            .automute_enabled = (self.reg_automute & 0x01) != 0,
            .frames_rx = self.frames_rx,
            .clock_locked = self.clock_locked,
            .underrun_count = self.underrun_count,
            .dc_fault_count = self.dc_fault_count,
            .dc_fault_active = self.dc_fault_active,
            .rms_dbfs_dc = self.rms_dbfs_dc,
            .peak_dbfs_dc = self.peak_dbfs_dc,
            .noise_floor_dbfs_dc = self.noise_floor_dbfs_dc,
            .snr_db_dc = self.snr_db_dc,
        };
    }
};

test "ES9039Q2M exposes sample rate, filter, volume, mute and isolator gating" {
    var dac = Es9039q2m{};
    dac.setPowerRails(false, true);
    try std.testing.expect(!dac.i2cAck());
    try std.testing.expectError(error.BusIsolated, dac.i2cWrite(&.{reg.chip_id}));

    dac.setPowerRails(true, true);
    dac.setMclkFamily(.family_44k1);
    try dac.i2cWrite(&.{ reg.sys_config, 0x02 });
    try dac.i2cWrite(&.{ reg.dac_clock_config, 3 });
    try dac.i2cWrite(&.{ reg.filter_shape, @backingInt(FilterShape.linear_phase_fast_apodizing) });
    try dac.i2cWrite(&.{ reg.volume_ch1, 20, 22 });
    try dac.i2cWrite(&.{ reg.dac_mute, 0x00 });

    const t = dac.telemetry();
    try std.testing.expect(t.dac_enabled);
    try std.testing.expectEqual(@as(u32, 45_158_400), t.mclk_hz);
    try std.testing.expectEqual(@as(u32, 176_400), t.sample_rate_hz);
    try std.testing.expectEqual(FilterShape.linear_phase_fast_apodizing, t.filter);
    try std.testing.expectEqual(@as(i16, -20), t.volume_ch1_half_db);
    try std.testing.expectEqual(@as(i16, -22), t.volume_ch2_half_db);
    try std.testing.expect(!t.all_muted);
    // Honest null telemetry before any PCM frames arrive.
    try std.testing.expectEqual(@as(?i16, null), t.rms_dbfs_dc);
    try std.testing.expectEqual(@as(?i16, null), t.peak_dbfs_dc);
    try std.testing.expectEqual(@as(?i16, null), t.noise_floor_dbfs_dc);
    try std.testing.expectEqual(@as(?u16, null), t.snr_db_dc);
    try std.testing.expect(!t.clock_locked);
}

test "ES9039Q2M live PCM/I2S stream analyzer computes RMS, peak, SNR, and DC-offset fault trip" {
    var dac = Es9039q2m{};
    try dac.i2cWrite(&.{ reg.sys_config, 0x02 });

    // 1. Feed 64 frames of a 0 dBFS stereo sine wave via SSIE TX word tap.
    const amp: f64 = 2_147_483_000.0;
    for (0..64) |i| {
        const theta = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / 16.0;
        const s: i32 = @intFromFloat(@round(@sin(theta) * amp));
        const w: u32 = @bitCast(s);
        Es9039q2m.ssieTapThunk(@ptrCast(&dac), w);
        Es9039q2m.ssieTapThunk(@ptrCast(&dac), w);
    }

    const sig = dac.signalTelemetry();
    try std.testing.expectEqual(@as(u64, 64), sig.frames_rx);
    try std.testing.expectEqual(@as(u64, 128), sig.words_rx);
    try std.testing.expect(sig.clock_locked);
    try std.testing.expect(!dac.dcFaultActive());
    try std.testing.expect(dac.faultNPin());

    // 0 dBFS sine has peak ~0.0 dBFS (0 dc) and RMS ~-3.0 dBFS (-30 dc).
    const peak = sig.peak_dbfs_dc orelse return error.TestUnexpectedResult;
    const rms = sig.rms_dbfs_dc orelse return error.TestUnexpectedResult;
    const snr = sig.snr_db_dc orelse return error.TestUnexpectedResult;
    try std.testing.expect(peak >= -2 and peak <= 0);
    try std.testing.expect(rms >= -33 and rms <= -27);
    try std.testing.expect(snr >= 1200);

    // 2. Inject sustained +50% DC offset -> trips AUDIO_FAULT_N (P008 LOW).
    const dc_sample: i32 = 1_100_000_000;
    for (0..64) |_| {
        dac.feedPcmStereo(dc_sample, dc_sample);
    }
    try std.testing.expect(dac.dcFaultActive());
    try std.testing.expect(!dac.faultNPin());
    try std.testing.expectEqual(@as(u32, 1), dac.dc_fault_count);
    try std.testing.expect(dac.dc_offset_permille >= 450);

    // Underrun tracking and DC fault clear.
    dac.recordUnderrun();
    try std.testing.expectEqual(@as(u32, 1), dac.underrun_count);
    dac.clearDcFault();
    try std.testing.expect(!dac.dcFaultActive());
    try std.testing.expect(dac.faultNPin());
}

test "ES9039Q2M burst soft-reset preserves pointer/rails, partial rail isolation, and DSD/DoP lock status" {
    var dac = Es9039q2m{};

    dac.setPowerRails(true, false);
    try std.testing.expect(dac.isIsolated());
    try std.testing.expectError(error.BusIsolated, dac.i2cWrite(&.{ reg.sys_config, 0x02 }));
    var st: [1]u8 = undefined;
    try std.testing.expectError(error.BusIsolated, dac.i2cRead(&st));

    dac.setPowerRails(true, true);
    dac.setMclkFamily(.family_44k1);
    try std.testing.expectError(error.InvalidLength, dac.i2cWrite(&.{}));

    try dac.i2cWrite(&.{ reg.sys_config, 0x80, 0x02 });
    try std.testing.expectEqual(MclkFamily.family_44k1, dac.mclk_family);
    try std.testing.expectEqual(@as(u8, 0x02), dac.reg_sys_mode);

    try dac.i2cWrite(&.{ reg.sys_config, 0x02 });
    try dac.i2cWrite(&.{reg.status_read});
    _ = try dac.i2cRead(&st);
    // Before SSIE1 clock activity, status_locked_bit (0x01) stays clear; DSD mode bit (0x08) is set.
    try std.testing.expectEqual(@as(u8, 0x08), st[0]);
    dac.feedPcmStereo(0, 0);
    try dac.i2cWrite(&.{reg.status_read});
    _ = try dac.i2cRead(&st);
    try std.testing.expectEqual(@as(u8, 0x09), st[0]);

    try dac.i2cWrite(&.{0xDF});
    _ = try dac.i2cRead(&st);
    try std.testing.expectEqual(@as(u8, 0x00), st[0]);
}
