//! XMOS XU316-1024-QF60B-C24 virtual UAC2 USB-DAC bridge (`I2C_SENS` @ 0x42,
//! isolated via U404 PCA9306DCUR gated by `AUDIO_DIG_EN`).
//!
//! Register map and UAC2 state machine byte-identical with
//! `libs/drivers/fw_drv_audio/src/{xu316_usb,usb_uac2,self_test}.zig`: magic `0x31`,
//! protocol version `0x01`, ready/enum/stream/clock_lock/mute/fault status
//! bits, `cmd_standby`/`cmd_usb_dac_active`/`cmd_apply_clock`/`cmd_soft_reset`,
//! active-low `XU_INT_N` (`P012`), and live host stream/volume/mute knobs.
const std = @import("std");
const pca9306 = @import("pca9306.zig");

pub const I2cError = error{
    Nack,
    BusIsolated,
    InvalidLength,
    UnsupportedCommand,
};

pub const address: u7 = 0x42;
pub const expected_magic: u8 = 0x31;
pub const expected_protocol_ver: u8 = 0x01;

pub const reg = struct {
    pub const magic: u8 = 0x00;
    pub const protocol_ver: u8 = 0x01;
    pub const status: u8 = 0x02;
    pub const command: u8 = 0x03;
    pub const audio_format: u8 = 0x04;
    pub const sample_rate: u8 = 0x05;
    pub const clock_cfg: u8 = 0x06;
    pub const host_vol_atten: u8 = 0x07;
    pub const error_code: u8 = 0x08;
    pub const sidetone_en: u8 = 0x09;
    pub const sidetone_gain_db: u8 = 0x0A;
    pub const uac2_profile: u8 = 0x0B;
    pub const fb_ppm_lo: u8 = 0x0C;
    pub const fb_ppm_hi: u8 = 0x0D;
    pub const capture_rate: u8 = 0x0E;

    pub const status_ready_bit: u8 = 0x01;
    pub const status_usb_enum_bit: u8 = 0x02;
    pub const status_stream_active_bit: u8 = 0x04;
    pub const status_clock_locked_bit: u8 = 0x08;
    pub const status_host_muted_bit: u8 = 0x10;
    pub const status_fault_bit: u8 = 0x80;

    pub const cmd_standby: u8 = 0x00;
    pub const cmd_usb_dac_active: u8 = 0x01;
    pub const cmd_apply_clock: u8 = 0x02;
    pub const cmd_soft_reset: u8 = 0x80;
};

pub const Uac2Format = enum(u8) {
    none = 0,
    pcm_16 = 1,
    pcm_24 = 2,
    pcm_32 = 3,
    dop = 4,
    dsd_native = 5,

    pub fn label(self: Uac2Format) []const u8 {
        return @tagName(self);
    }
};

pub const Uac2Rate = enum(u8) {
    none = 0,
    pcm_44k1 = 1,
    pcm_48k = 2,
    pcm_88k2 = 3,
    pcm_96k = 4,
    pcm_176k4 = 5,
    pcm_192k = 6,
    pcm_352k8 = 7,
    pcm_384k = 8,
    pcm_705k6 = 9,
    pcm_768k = 10,
    dsd64 = 11,
    dsd128 = 12,
    dsd256 = 13,
    dsd512 = 14,

    pub fn hz(self: Uac2Rate) u32 {
        return switch (self) {
            .none => 0,
            .pcm_44k1 => 44_100,
            .pcm_48k => 48_000,
            .pcm_88k2 => 88_200,
            .pcm_96k => 96_000,
            .pcm_176k4 => 176_400,
            .pcm_192k => 192_000,
            .pcm_352k8 => 352_800,
            .pcm_384k => 384_000,
            .pcm_705k6 => 705_600,
            .pcm_768k => 768_000,
            .dsd64 => 2_822_400,
            .dsd128 => 5_644_800,
            .dsd256 => 11_289_600,
            .dsd512 => 22_579_200,
        };
    }

    pub fn isFamily48k(self: Uac2Rate) bool {
        return switch (self) {
            .pcm_44k1,
            .pcm_88k2,
            .pcm_176k4,
            .pcm_352k8,
            .pcm_705k6,
            .dsd64,
            .dsd128,
            .dsd256,
            .dsd512,
            => false,
            else => true,
        };
    }
};

pub const Telemetry = struct {
    powered: bool,
    ready: bool,
    usb_enumerated: bool,
    stream_active: bool,
    clock_locked: bool,
    host_muted: bool,
    fault: bool,
    format: Uac2Format,
    rate: Uac2Rate,
    sample_rate_hz: u32,
    host_vol_half_db: u8,
    error_code: u8,
    sidetone_enabled: bool = false,
    sidetone_gain_db: i8 = -18,
    uac2_profile: u8 = 0,
    fb_ppm: i16 = 0,
    capture_rate: Uac2Rate = .pcm_48k,
};

pub const Xu316 = struct {
    /// Powered and ready at standby by default so non-destructive audio POST
    /// (`self_test.runPost`) can verify `0x42` heartbeat before USB-DAC bringup.
    powered: bool = true,
    core_en_pin: bool = true,
    reset_n_pin: bool = true,
    clk_sel_48k: bool = true,
    hub_reset_n_pin: bool = true,
    isolator: ?*pca9306.Pca9306 = null,

    status: u8 = reg.status_ready_bit,
    last_command: u8 = reg.cmd_standby,
    format: Uac2Format = .none,
    rate: Uac2Rate = .none,
    clock_cfg: u8 = 0x03, // 49.152 MHz + usb_async_sof
    host_vol_atten: u8 = 0,
    error_code: u8 = 0,
    sidetone_cfg: u8 = 0x06, // HPF 120 Hz + auto-mute when mic muted, sidetone off
    sidetone_gain_db: i8 = -18,
    uac2_profile: u8 = 0, // 0 = call_gaming_48k_duplex, 1 = audiophile_exclusive
    fb_ppm: i16 = 0,
    capture_rate: Uac2Rate = .pcm_48k,
    mic_muted: bool = false,
    sidetone_hpf_prev_in: i32 = 0,
    sidetone_hpf_prev_out: i32 = 0,

    int_pending: bool = false,
    fault_lock_timeout: bool = false,
    reg_ptr: u8 = 0,

    pub fn attachIsolator(self: *Xu316, iso: *pca9306.Pca9306) void {
        self.isolator = iso;
    }

    pub fn i2cAck(self: *const Xu316) bool {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return false;
        }
        return self.powered and self.core_en_pin and self.reset_n_pin;
    }

    pub fn isCorePowered(self: *const Xu316) bool {
        return self.powered and self.core_en_pin and self.reset_n_pin;
    }

    /// Updates power/reset/clock GPIO pins when firmware actively drives `XU_CORE_EN`.
    pub fn setPowerPins(self: *Xu316, core_en: bool, reset_n: bool, clk_sel_48k: bool, hub_reset_n: bool) void {
        const was_up = self.isCorePowered();
        self.core_en_pin = core_en;
        self.reset_n_pin = reset_n;
        self.clk_sel_48k = clk_sel_48k;
        self.hub_reset_n_pin = hub_reset_n;
        self.powered = core_en;

        if (!self.isCorePowered()) {
            self.status &= ~(reg.status_usb_enum_bit | reg.status_stream_active_bit | reg.status_clock_locked_bit);
            self.int_pending = false;
        } else if (!was_up) {
            self.status |= reg.status_ready_bit;
        }
    }

    /// Emulator knob (`xu316.stream`): simulates USB host negotiating UAC2 format & sample rate.
    pub fn setHostStream(self: *Xu316, format: Uac2Format, rate: Uac2Rate) void {
        self.format = format;
        self.rate = rate;
        if (format != .none and rate != .none) {
            self.status |= reg.status_usb_enum_bit | reg.status_stream_active_bit;
            self.status &= ~reg.status_clock_locked_bit;
            self.int_pending = true;
        } else {
            self.status &= ~(reg.status_stream_active_bit | reg.status_clock_locked_bit);
            self.int_pending = false;
        }
    }

    /// Emulator knob (`xu316.volume`): sets host UAC2 volume attenuation (0.5 dB/LSB) and mute flag.
    pub fn setHostVolume(self: *Xu316, half_db: u8, muted: bool) void {
        self.host_vol_atten = half_db;
        if (muted) {
            self.status |= reg.status_host_muted_bit;
        } else {
            self.status &= ~reg.status_host_muted_bit;
        }
        self.int_pending = true;
    }

    pub fn setFault(self: *Xu316, code: u8) void {
        self.error_code = code;
        self.status |= reg.status_fault_bit;
        self.int_pending = true;
    }

    pub fn clearFault(self: *Xu316) void {
        self.error_code = 0;
        self.fault_lock_timeout = false;
        self.status &= ~reg.status_fault_bit;
        self.status |= reg.status_ready_bit;
    }

    /// `XU_INT_N` (`P012`): active-low interrupt asserted on host stream/volume change.
    pub fn intNPin(self: *const Xu316) bool {
        return !self.int_pending;
    }

    fn applyCommand(self: *Xu316, cmd: u8) void {
        self.last_command = cmd;
        switch (cmd) {
            reg.cmd_standby => {
                self.status &= ~(reg.status_usb_enum_bit | reg.status_stream_active_bit | reg.status_clock_locked_bit);
                self.int_pending = false;
            },
            reg.cmd_usb_dac_active => {
                self.status |= reg.status_ready_bit | reg.status_usb_enum_bit;
                if (self.format != .none and self.rate != .none) {
                    self.status |= reg.status_stream_active_bit;
                }
            },
            reg.cmd_apply_clock => {
                if (!self.fault_lock_timeout and (self.status & reg.status_fault_bit) == 0) {
                    self.status |= reg.status_clock_locked_bit;
                    self.int_pending = false;
                }
            },
            reg.cmd_soft_reset => {
                self.format = .none;
                self.rate = .none;
                self.error_code = 0;
                self.status = reg.status_ready_bit;
                self.int_pending = false;
            },
            else => {},
        }
    }

    fn readRegByte(self: *const Xu316, r: u8) u8 {
        return switch (r) {
            reg.magic => expected_magic,
            reg.protocol_ver => expected_protocol_ver,
            reg.status => self.status,
            reg.command => self.last_command,
            reg.audio_format => @backingInt(self.format),
            reg.sample_rate => @backingInt(self.rate),
            reg.clock_cfg => self.clock_cfg,
            reg.host_vol_atten => self.host_vol_atten,
            reg.error_code => self.error_code,
            reg.sidetone_en => self.sidetone_cfg,
            reg.sidetone_gain_db => @bitCast(self.sidetone_gain_db),
            reg.uac2_profile => self.uac2_profile,
            reg.fb_ppm_lo => @truncate(@as(u16, @bitCast(self.fb_ppm))),
            reg.fb_ppm_hi => @truncate(@as(u16, @bitCast(self.fb_ppm)) >> 8),
            reg.capture_rate => @backingInt(self.capture_rate),
            else => 0x00,
        };
    }

    pub fn i2cWrite(self: *Xu316, data: []const u8) I2cError!void {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.isCorePowered()) return error.Nack;
        if (data.len == 0) return error.InvalidLength;
        const base_reg = data[0];
        self.reg_ptr = base_reg;
        for (data[1..], 0..) |val, idx| {
            const target: u8 = base_reg +% @as(u8, @truncate(idx));
            switch (target) {
                reg.command => self.applyCommand(val),
                reg.clock_cfg => self.clock_cfg = val,
                reg.host_vol_atten => self.host_vol_atten = val,
                reg.sidetone_en => self.sidetone_cfg = val,
                reg.sidetone_gain_db => self.sidetone_gain_db = std.math.clamp(@as(i8, @bitCast(val)), -30, 0),
                reg.uac2_profile => {
                    self.uac2_profile = val & 0x01;
                    self.capture_rate = if (self.uac2_profile == 1) .none else .pcm_48k;
                },
                else => {},
            }
        }
    }

    pub fn i2cRead(self: *Xu316, dst: []u8) I2cError!usize {
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return error.BusIsolated;
        }
        if (!self.isCorePowered()) return error.Nack;
        for (dst) |*slot| {
            slot.* = self.readRegByte(self.reg_ptr);
            self.reg_ptr +%= 1;
        }
        return dst.len;
    }

    /// Low-latency (~1.0-1.5 ms) digital sidetone mixer inside XU316:
    /// optional 120 Hz 1-pole HPF + -30..0 dB gain + auto-mute when mic muted, summed into I2S playback.
    pub fn mixSidetoneSample(self: *Xu316, playback_sample: i32, adc_sample: i32) i32 {
        const enabled = (self.sidetone_cfg & 0x01) != 0;
        const hpf_en = (self.sidetone_cfg & 0x02) != 0;
        const auto_mute = (self.sidetone_cfg & 0x04) != 0;
        if (!enabled or (auto_mute and self.mic_muted)) return playback_sample;
        var s: i32 = adc_sample;
        if (hpf_en) {
            const diff: i64 = @as(i64, s) - @as(i64, self.sidetone_hpf_prev_in) + @as(i64, self.sidetone_hpf_prev_out);
            const y: i32 = @intCast(std.math.clamp(@divTrunc(diff * 252, 256), std.math.minInt(i32), std.math.maxInt(i32)));
            self.sidetone_hpf_prev_in = s;
            self.sidetone_hpf_prev_out = y;
            s = y;
        }
        const atten_db: u8 = @intCast(std.math.clamp(-@as(i16, self.sidetone_gain_db), 0, 30));
        const shifts: u5 = @intCast(@min(atten_db / 6, 15));
        var scaled: i64 = s >> shifts;
        if ((atten_db % 6) >= 3) scaled = @divTrunc(scaled * 724, 1024);
        const sum: i64 = @as(i64, playback_sample) + scaled;
        return @intCast(std.math.clamp(sum, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    pub fn telemetry(self: *const Xu316) Telemetry {
        const iso_ok = if (self.isolator) |iso| iso.isPassThrough() else true;
        return .{
            .powered = self.isCorePowered() and iso_ok,
            .ready = (self.status & reg.status_ready_bit) != 0,
            .usb_enumerated = (self.status & reg.status_usb_enum_bit) != 0,
            .stream_active = (self.status & reg.status_stream_active_bit) != 0,
            .clock_locked = (self.status & reg.status_clock_locked_bit) != 0,
            .host_muted = (self.status & reg.status_host_muted_bit) != 0,
            .fault = (self.status & reg.status_fault_bit) != 0,
            .format = self.format,
            .rate = self.rate,
            .sample_rate_hz = self.rate.hz(),
            .host_vol_half_db = self.host_vol_atten,
            .error_code = self.error_code,
            .sidetone_enabled = (self.sidetone_cfg & 0x01) != 0,
            .sidetone_gain_db = self.sidetone_gain_db,
            .uac2_profile = self.uac2_profile,
            .fb_ppm = self.fb_ppm,
            .capture_rate = self.capture_rate,
        };
    }
};

test "XU316 serves 0x31 magic, 0x01 protocol version, ready heartbeat, and UAC2 commands" {
    var xu = Xu316{};
    var b: [1]u8 = undefined;

    try xu.i2cWrite(&.{reg.magic});
    try std.testing.expectEqual(@as(usize, 1), try xu.i2cRead(&b));
    try std.testing.expectEqual(expected_magic, b[0]);

    try xu.i2cWrite(&.{reg.protocol_ver});
    try std.testing.expectEqual(@as(usize, 1), try xu.i2cRead(&b));
    try std.testing.expectEqual(expected_protocol_ver, b[0]);

    try xu.i2cWrite(&.{reg.status});
    try std.testing.expectEqual(@as(usize, 1), try xu.i2cRead(&b));
    try std.testing.expect((b[0] & reg.status_ready_bit) != 0);
    try std.testing.expect((b[0] & reg.status_fault_bit) == 0);

    // Host configures DSD512 stream + -12.0 dB volume -> XU_INT_N asserts LOW.
    xu.setHostStream(.dsd_native, .dsd512);
    xu.setHostVolume(24, true);
    try std.testing.expect(!xu.intNPin());

    // Firmware activates USB-DAC + applies 45.1584 MHz clock -> clock locks & releases INT_N.
    try xu.i2cWrite(&.{ reg.command, reg.cmd_usb_dac_active });
    try xu.i2cWrite(&.{ reg.clock_cfg, 0x02 });
    try xu.i2cWrite(&.{ reg.command, reg.cmd_apply_clock });
    try std.testing.expect(xu.intNPin());

    const t = xu.telemetry();
    try std.testing.expect(t.usb_enumerated and t.stream_active and t.clock_locked and t.host_muted);
    try std.testing.expectEqual(@as(u32, 22_579_200), t.sample_rate_hz);
    try std.testing.expectEqual(@as(u8, 24), t.host_vol_half_db);
    try std.testing.expect(!Uac2Rate.dsd512.isFamily48k());
    try std.testing.expect(Uac2Rate.pcm_96k.isFamily48k());
}

test "XU316 NACKs while held in core power-off or reset and recovers cleanly" {
    var xu = Xu316{};
    xu.setPowerPins(false, false, true, true);
    try std.testing.expect(!xu.i2cAck());
    try std.testing.expectError(error.Nack, xu.i2cWrite(&.{reg.magic}));

    xu.setPowerPins(true, true, false, true);
    try std.testing.expect(xu.i2cAck());
    var b: [1]u8 = undefined;
    try xu.i2cWrite(&.{reg.magic});
    try std.testing.expectEqual(@as(usize, 1), try xu.i2cRead(&b));
    try std.testing.expectEqual(expected_magic, b[0]);
}

test "XU316 multi-byte burst write, lock-timeout fault, soft-reset, and standby" {
    var xu = Xu316{};

    try xu.i2cWrite(&.{ reg.clock_cfg, 0x03, 0x18 });
    try std.testing.expectEqual(@as(u8, 0x03), xu.clock_cfg);
    try std.testing.expectEqual(@as(u8, 0x18), xu.host_vol_atten);

    xu.fault_lock_timeout = true;
    try xu.i2cWrite(&.{ reg.command, reg.cmd_apply_clock });
    try std.testing.expect((xu.status & reg.status_clock_locked_bit) == 0);
    xu.setFault(0x03);
    try std.testing.expect((xu.status & reg.status_fault_bit) != 0);
    try std.testing.expectEqual(@as(u8, 0x03), xu.error_code);

    xu.clearFault();
    try std.testing.expectEqual(@as(u8, 0), xu.error_code);
    try std.testing.expect((xu.status & reg.status_fault_bit) == 0);

    xu.setHostStream(.pcm_32, .pcm_192k);
    try xu.i2cWrite(&.{ reg.command, reg.cmd_standby });
    try std.testing.expect(!xu.telemetry().stream_active);
    try std.testing.expect(xu.intNPin());

    try xu.i2cWrite(&.{ reg.command, reg.cmd_soft_reset });
    try std.testing.expectEqual(Uac2Format.none, xu.format);
    try std.testing.expectEqual(Uac2Rate.none, xu.rate);

    try xu.i2cWrite(&.{0x7F});
    var inv: [1]u8 = undefined;
    _ = try xu.i2cRead(&inv);
    try std.testing.expectEqual(@as(u8, 0x00), inv[0]);
    try std.testing.expectError(error.InvalidLength, xu.i2cWrite(&.{}));

    xu.setPowerPins(true, false, true, true);
    try std.testing.expect(!xu.i2cAck());
    try std.testing.expectError(error.Nack, xu.i2cWrite(&.{reg.magic}));
    try std.testing.expectError(error.Nack, xu.i2cRead(&inv));
}
