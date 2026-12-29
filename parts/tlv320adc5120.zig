//! TI TLV320ADC5120IRTER virtual 2-ch 120 dB audio capture ADC (`I2C_SENS`
//! @ 0x4E, isolated via U404 TCA9617BDCUR gated by `AUDIO_DIG_EN`).
//!
//! EMULATOR-BRIDGE SCOPE (`U450` on `SSIE1 RX` vs Rev 1.1 `XU316` Wiring):
//! On Rev 1.1 silicon (`audio_hp_guard_jacks_adc.kicad_sch`,
//! `audio_digital.kicad_sch`), `U450` `SDOUT`/`BCLK`/`FSYNC` wire exclusively
//! to `XU316` (`U400.9` `X1D00`, `XU_I2S_BCK`/`XU_I2S_LRCK`), NOT directly to
//! RA8P1 `SSIE1_B` (`P700..702`, which is half-duplex TX to DAC mux `U408`/
//! `U409`). RA8P1 configures `U450` over `I2C_SENS` (`RIIC0 @ 0x4E` behind
//! `U404`), while silicon mic capture must traverse `XU316`. The `ssieRxThunk`
//! `SSIE1 RX` hook below is an emulator-only PCM capture bridge.
//!
//! Models CTIA 3.5 mm headset mic (CH1) + onboard IM73A135 MEMS mic (CH2),
//! sleep/wake, ASI format/rate, PGA gain/MICBIAS, active-low `AUDIO_ADC_INT_N`
//! (`PC13` / `IRQ1`) headset button IRQ, and an emulator-bridge RX PCM generator/buffer
//! (`nextPcmWord`).
const std = @import("std");
const pca9306 = @import("pca9306.zig");

pub const I2cError = error{
    Nack,
    BusIsolated,
    InvalidLength,
    UnsupportedCommand,
};

pub const address: u7 = 0x4E;
pub const broadcast_address: u7 = 0x4C;
pub const max_pcm_samples: usize = 1024;

pub const reg = struct {
    pub const page_cfg: u8 = 0x00;
    pub const sw_reset: u8 = 0x01;
    pub const sleep_cfg: u8 = 0x02;
    pub const shdn_cfg: u8 = 0x05;
    pub const asi_cfg0: u8 = 0x07;
    pub const mst_cfg0: u8 = 0x13;
    pub const bias_cfg: u8 = 0x3B;
    pub const ch1_cfg0: u8 = 0x3C;
    pub const ch1_cfg1: u8 = 0x3D;
    pub const ch2_cfg0: u8 = 0x41;
    pub const ch2_cfg1: u8 = 0x42;
    pub const in_ch_en: u8 = 0x73;
    pub const asi_out_ch_en: u8 = 0x74;
    pub const pwr_cfg: u8 = 0x75;
    pub const dev_sts0: u8 = 0x76;
    pub const dev_sts1: u8 = 0x77;
};

pub const InputSource = enum(u8) {
    noise_floor = 0,
    tone = 1,
    pcm_buffer = 2,

    pub fn label(self: InputSource) []const u8 {
        return @tagName(self);
    }
};

pub const Telemetry = struct {
    powered: bool,
    awake: bool,
    micbias_enabled: bool,
    ch1_ctia_enabled: bool,
    ch2_mems_enabled: bool,
    ch1_gain_db: u8,
    ch2_gain_db: u8,
    sample_rate_hz: u32,
    headset_button_irq: bool,
    input_source: InputSource,
    frames_tx: u64,
    words_tx: u64,
};

pub const Tlv320adc5120 = struct {
    audio_dig_en: bool = true,
    isolator: ?*pca9306.Pca9306 = null,
    page: u8 = 0,
    reg_sleep_cfg: u8 = 0x00,
    reg_shdn_cfg: u8 = 0x05,
    reg_asi_cfg0: u8 = 0x30,
    reg_mst_cfg0: u8 = 0x02,
    reg_bias_cfg: u8 = 0x00,
    reg_ch1_cfg0: u8 = 0x00,
    reg_ch1_cfg1: u8 = 0x00,
    reg_ch2_cfg0: u8 = 0x00,
    reg_ch2_cfg1: u8 = 0x00,
    reg_in_ch_en: u8 = 0x00,
    reg_asi_out_en: u8 = 0x00,
    reg_pwr_cfg: u8 = 0x00,
    reg_ptr: u8 = 0,
    headset_button_irq: bool = false,

    // Real RX PCM sample generator / host injection buffer
    input_source: InputSource = .noise_floor,
    tone_freq_hz: u32 = 1000,
    tone_level_dbfs_dc: i16 = -60,
    tone_phase: f64 = 0.0,
    pcm_buf: [max_pcm_samples]i32 = @splat(0),
    pcm_len: usize = 0,
    pcm_cursor: usize = 0,
    pcm_loop: bool = true,
    rx_word_phase: u1 = 0,
    noise_prng: u32 = 0x5120_CAFE,
    frames_tx: u64 = 0,
    words_tx: u64 = 0,

    pub fn setPower(self: *Tlv320adc5120, audio_dig_en: bool) void {
        self.audio_dig_en = audio_dig_en;
    }

    pub fn attachIsolator(self: *Tlv320adc5120, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn i2cAck(self: *const Tlv320adc5120) bool {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return false;
        }
        return self.audio_dig_en;
    }

    pub fn triggerHeadsetButtonIrq(self: *Tlv320adc5120, asserted: bool) void {
        self.headset_button_irq = asserted;
    }

    /// Active-low `AUDIO_ADC_INT_N` (`PC13` / `IRQ1`).
    pub fn intNPin(self: *const Tlv320adc5120) bool {
        return !self.headset_button_irq;
    }

    pub fn isAwake(self: *const Tlv320adc5120) bool {
        return self.audio_dig_en and ((self.reg_sleep_cfg & 0x01) != 0);
    }

    pub fn sampleRateHz(self: *const Tlv320adc5120) u32 {
        return switch (self.reg_mst_cfg0 & 0x07) {
            0x00 => 8_000,
            0x01 => 16_000,
            0x02 => 48_000,
            0x03 => 96_000,
            0x04 => 192_000,
            0x05 => 384_000,
            0x06 => 768_000,
            else => 48_000,
        };
    }

    /// Injects a continuous sinusoidal microphone test tone (`level_dbfs_dc` in 0.1 dBFS, e.g. -60 = -6.0 dBFS).
    pub fn setInputTone(self: *Tlv320adc5120, freq_hz: u32, level_dbfs_dc: i16) void {
        self.input_source = .tone;
        self.tone_freq_hz = freq_hz;
        self.tone_level_dbfs_dc = std.math.clamp(level_dbfs_dc, -1200, 0);
        self.tone_phase = 0.0;
    }

    /// Copies host PCM samples (interleaved L/R or mono repeating) into the ADC RX playback buffer.
    pub fn setInputPcm(self: *Tlv320adc5120, samples: []const i32) void {
        const count = @min(samples.len, max_pcm_samples);
        if (count == 0) {
            self.clearInput();
            return;
        }
        @memcpy(self.pcm_buf[0..count], samples[0..count]);
        self.pcm_len = count;
        self.pcm_cursor = 0;
        self.input_source = .pcm_buffer;
    }

    pub fn setInputPcmLoop(self: *Tlv320adc5120, loop: bool) void {
        self.pcm_loop = loop;
    }

    /// Clears injected tone/PCM and returns the ADC to its silent thermal noise floor.
    pub fn clearInput(self: *Tlv320adc5120) void {
        self.input_source = .noise_floor;
        self.pcm_len = 0;
        self.pcm_cursor = 0;
        self.tone_phase = 0.0;
    }

    /// Hookable directly into `MountHost.attachAudioRx(1, ...)` for `SSIE1` RX.
    pub fn ssieRxThunk(ctx: *anyopaque) u32 {
        const self: *Tlv320adc5120 = @ptrCast(@alignCast(ctx));
        return self.nextPcmWord();
    }

    /// Produces the next 32-bit signed I2S RX word (alternating CH1 Left and CH2 Right).
    /// Returns 0 when powered off, asleep, or channel disabled; silent ~-108 dBFS
    /// thermal noise floor when awake with no injected source.
    pub fn nextPcmWord(self: *Tlv320adc5120) u32 {
        if (!self.isAwake()) return 0;
        const active_mask: u8 = if (self.reg_asi_out_en != 0)
            (self.reg_in_ch_en & self.reg_asi_out_en)
        else
            self.reg_in_ch_en;
        if ((active_mask & 0xC0) == 0) return 0;

        const is_ch1 = (self.rx_word_phase == 0);
        const ch_enabled = if (is_ch1) ((active_mask & 0x80) != 0) else ((active_mask & 0x40) != 0);
        const gain_db: u8 = if (is_ch1)
            ((self.reg_ch1_cfg1 >> 2) & 0x3F)
        else
            ((self.reg_ch2_cfg1 >> 2) & 0x3F);

        var raw_sample: i32 = 0;
        if (ch_enabled) {
            raw_sample = switch (self.input_source) {
                .noise_floor => self.nextNoiseSample(),
                .tone => self.sampleTone(),
                .pcm_buffer => self.nextBufferSample(),
            };
            raw_sample = applyGainDb(raw_sample, gain_db);
        } else if (self.input_source == .pcm_buffer and self.pcm_len > 0) {
            _ = self.nextBufferSample();
        }

        self.words_tx +|= 1;
        if (is_ch1) {
            self.rx_word_phase = 1;
        } else {
            self.rx_word_phase = 0;
            self.frames_tx +|= 1;
            if (self.input_source == .tone) {
                const sr: f64 = @floatFromInt(@max(self.sampleRateHz(), 1));
                self.tone_phase += @as(f64, @floatFromInt(self.tone_freq_hz)) / sr;
                if (self.tone_phase >= 1.0) {
                    self.tone_phase -= @floor(self.tone_phase);
                }
            }
        }
        return @bitCast(raw_sample);
    }

    pub fn i2cWrite(self: *Tlv320adc5120, data: []const u8) I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.audio_dig_en) return error.BusIsolated;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |byte, idx| {
            const target: u8 = base_reg +% @as(u8, @truncate(idx));
            self.writeReg(target, byte);
        }
    }

    pub fn i2cRead(self: *Tlv320adc5120, out: []u8) I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.audio_dig_en) return error.BusIsolated;
        for (out, 0..) |*slot, idx| {
            const target: u8 = self.reg_ptr +% @as(u8, @truncate(idx));
            slot.* = self.readReg(target);
        }
        return out.len;
    }

    fn nextNoiseSample(self: *Tlv320adc5120) i32 {
        // Xorshift32 thermal noise bounded to +/-8192 (~-108 dBFS in 32-bit PCM).
        var x = self.noise_prng;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        self.noise_prng = x;
        const signed14: i32 = @as(i32, @intCast(x & 0x3FFF)) - 8192;
        return signed14;
    }

    fn sampleTone(self: *const Tlv320adc5120) i32 {
        const db: f64 = @as(f64, @floatFromInt(self.tone_level_dbfs_dc)) / 10.0;
        const amp: f64 = std.math.pow(f64, 10.0, db / 20.0) * 2_147_483_000.0;
        const val = @sin(2.0 * std.math.pi * self.tone_phase) * amp;
        return clampToI32(val);
    }

    fn nextBufferSample(self: *Tlv320adc5120) i32 {
        if (self.pcm_len == 0) return self.nextNoiseSample();
        if (self.pcm_cursor >= self.pcm_len) {
            if (!self.pcm_loop) return self.nextNoiseSample();
            self.pcm_cursor = 0;
        }
        const s = self.pcm_buf[self.pcm_cursor];
        self.pcm_cursor += 1;
        return s;
    }

    fn applyGainDb(sample: i32, gain_db: u8) i32 {
        if (gain_db == 0 or sample == 0) return sample;
        const clamped_db: f64 = @floatFromInt(@min(gain_db, 42));
        const mult = std.math.pow(f64, 10.0, clamped_db / 20.0);
        return clampToI32(@as(f64, @floatFromInt(sample)) * mult);
    }

    fn clampToI32(val: f64) i32 {
        const max_f: f64 = 2_147_483_647.0;
        const min_f: f64 = -2_147_483_648.0;
        if (val >= max_f) return std.math.maxInt(i32);
        if (val <= min_f) return std.math.minInt(i32);
        return @intFromFloat(@round(val));
    }

    fn writeReg(self: *Tlv320adc5120, addr: u8, val: u8) void {
        if (addr == reg.page_cfg) {
            self.page = val;
            return;
        }
        if (self.page != 0) return;
        switch (addr) {
            reg.sw_reset => {
                if ((val & 0x01) != 0) {
                    const pwr = self.audio_dig_en;
                    const iso = self.isolator;
                    self.* = .{ .audio_dig_en = pwr, .isolator = iso };
                }
            },
            reg.sleep_cfg => self.reg_sleep_cfg = val,
            reg.shdn_cfg => self.reg_shdn_cfg = val,
            reg.asi_cfg0 => self.reg_asi_cfg0 = val,
            reg.mst_cfg0 => self.reg_mst_cfg0 = val,
            reg.bias_cfg => self.reg_bias_cfg = val,
            reg.ch1_cfg0 => self.reg_ch1_cfg0 = val,
            reg.ch1_cfg1 => self.reg_ch1_cfg1 = val,
            reg.ch2_cfg0 => self.reg_ch2_cfg0 = val,
            reg.ch2_cfg1 => self.reg_ch2_cfg1 = val,
            reg.in_ch_en => self.reg_in_ch_en = val,
            reg.asi_out_ch_en => self.reg_asi_out_en = val,
            reg.pwr_cfg => self.reg_pwr_cfg = val,
            else => {},
        }
    }

    fn readReg(self: *const Tlv320adc5120, addr: u8) u8 {
        if (addr == reg.page_cfg) return self.page;
        if (self.page != 0) return 0x00;
        return switch (addr) {
            reg.sleep_cfg => self.reg_sleep_cfg,
            reg.shdn_cfg => self.reg_shdn_cfg,
            reg.asi_cfg0 => self.reg_asi_cfg0,
            reg.mst_cfg0 => self.reg_mst_cfg0,
            reg.bias_cfg => self.reg_bias_cfg,
            reg.ch1_cfg0 => self.reg_ch1_cfg0,
            reg.ch1_cfg1 => self.reg_ch1_cfg1,
            reg.ch2_cfg0 => self.reg_ch2_cfg0,
            reg.ch2_cfg1 => self.reg_ch2_cfg1,
            reg.in_ch_en => self.reg_in_ch_en,
            reg.asi_out_ch_en => self.reg_asi_out_en,
            reg.pwr_cfg => self.reg_pwr_cfg,
            reg.dev_sts0 => if (self.isAwake()) (self.reg_in_ch_en & 0xC0) else 0x00,
            reg.dev_sts1 => if (self.isAwake()) 0xC0 else 0x00,
            else => 0x00,
        };
    }

    pub fn telemetry(self: *const Tlv320adc5120) Telemetry {
        const awake = self.isAwake();
        return .{
            .powered = self.audio_dig_en,
            .awake = awake,
            .micbias_enabled = awake and ((self.reg_pwr_cfg & 0x80) != 0),
            .ch1_ctia_enabled = awake and ((self.reg_in_ch_en & 0x80) != 0),
            .ch2_mems_enabled = awake and ((self.reg_in_ch_en & 0x40) != 0),
            .ch1_gain_db = (self.reg_ch1_cfg1 >> 2) & 0x3F,
            .ch2_gain_db = (self.reg_ch2_cfg1 >> 2) & 0x3F,
            .sample_rate_hz = self.sampleRateHz(),
            .headset_button_irq = self.headset_button_irq,
            .input_source = self.input_source,
            .frames_tx = self.frames_tx,
            .words_tx = self.words_tx,
        };
    }
};

test "TLV320ADC5120 configures CTIA/MEMS capture and headset button IRQ" {
    var adc = Tlv320adc5120{};
    try adc.i2cWrite(&.{ reg.sleep_cfg, 0x81 });
    try adc.i2cWrite(&.{ reg.in_ch_en, 0xC0 });
    try adc.i2cWrite(&.{ reg.pwr_cfg, 0xE0 });
    try adc.i2cWrite(&.{ reg.ch1_cfg1, 18 << 2 });
    try adc.i2cWrite(&.{ reg.mst_cfg0, 0x03 });
    adc.triggerHeadsetButtonIrq(true);

    const t = adc.telemetry();
    try std.testing.expect(t.awake);
    try std.testing.expect(t.micbias_enabled);
    try std.testing.expect(t.ch1_ctia_enabled and t.ch2_mems_enabled);
    try std.testing.expectEqual(@as(u8, 18), t.ch1_gain_db);
    try std.testing.expectEqual(@as(u32, 96_000), t.sample_rate_hz);
    try std.testing.expect(!adc.intNPin());
}

test "TLV320ADC5120 RX PCM generator supports noise floor, tone, injected PCM, and sleep gating" {
    var adc = Tlv320adc5120{};
    // Asleep by default -> returns digital silence 0.
    try std.testing.expectEqual(@as(u32, 0), adc.nextPcmWord());

    // Wake up with both CH1 + CH2 enabled, 48 kHz, 0 dB gain.
    try adc.i2cWrite(&.{ reg.sleep_cfg, 0x81 });
    try adc.i2cWrite(&.{ reg.in_ch_en, 0xC0 });
    try adc.i2cWrite(&.{ reg.mst_cfg0, 0x02 });

    // Default silent noise floor is tiny (|sample| <= 8192).
    var max_noise: u32 = 0;
    for (0..32) |_| {
        const s: i32 = @bitCast(adc.nextPcmWord());
        max_noise = @max(max_noise, @abs(s));
    }
    try std.testing.expect(max_noise > 0 and max_noise <= 8192);

    // Tone injection at 1 kHz, -6.0 dBFS (~0.5 FS = ~1.07e9).
    adc.setInputTone(1000, -60);
    var peak_tone: u32 = 0;
    for (0..96) |_| {
        const s: i32 = @bitCast(Tlv320adc5120.ssieRxThunk(@ptrCast(&adc)));
        peak_tone = @max(peak_tone, @abs(s));
    }
    try std.testing.expect(peak_tone > 900_000_000 and peak_tone < 1_200_000_000);

    // Custom host PCM buffer injection (non-looping falls back to noise floor after end).
    const pattern = [_]i32{ 100_000, -200_000, 300_000, -400_000 };
    adc.setInputPcm(&pattern);
    adc.setInputPcmLoop(false);
    try std.testing.expectEqual(@as(i32, 100_000), @as(i32, @bitCast(adc.nextPcmWord())));
    try std.testing.expectEqual(@as(i32, -200_000), @as(i32, @bitCast(adc.nextPcmWord())));
    try std.testing.expectEqual(@as(i32, 300_000), @as(i32, @bitCast(adc.nextPcmWord())));
    try std.testing.expectEqual(@as(i32, -400_000), @as(i32, @bitCast(adc.nextPcmWord())));
    const tail: i32 = @bitCast(adc.nextPcmWord());
    try std.testing.expect(@abs(tail) <= 8192);
}

test "TLV320ADC5120 preserves burst address across SW_RESET and enforces page/power isolation" {
    var adc = Tlv320adc5120{};
    adc.setPower(false);
    try std.testing.expect(!adc.i2cAck());
    try std.testing.expectError(error.BusIsolated, adc.i2cWrite(&.{ reg.sleep_cfg, 0x81 }));
    var dummy: [1]u8 = undefined;
    try std.testing.expectError(error.BusIsolated, adc.i2cRead(&dummy));

    adc.setPower(true);
    try std.testing.expectError(error.InvalidLength, adc.i2cWrite(&.{}));

    try adc.i2cWrite(&.{ reg.sw_reset, 0x01, 0x81 });
    try std.testing.expect(adc.isAwake());
    try std.testing.expectEqual(@as(u8, 0x81), adc.reg_sleep_cfg);

    try adc.i2cWrite(&.{ reg.page_cfg, 0x02 });
    try adc.i2cWrite(&.{ reg.sleep_cfg, 0x00 });
    try adc.i2cWrite(&.{reg.sleep_cfg});
    _ = try adc.i2cRead(&dummy);
    try std.testing.expectEqual(@as(u8, 0x00), dummy[0]);
    try adc.i2cWrite(&.{ reg.page_cfg, 0x00 });
    try std.testing.expectEqual(@as(u8, 0x81), adc.reg_sleep_cfg);
}
