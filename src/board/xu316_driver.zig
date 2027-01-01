//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! XMOS XU316-1024-QF60B-C24 UAC2 USB-DAC I2C control driver (`I2C_SENS` @ 0x42,
//! behind U404 isolator gated by `AUDIO_DIG_EN`), Rev 1.1 power-on sequencing
//! (`AUDIO_DIG_EN -> XU_CORE_EN -> XU_RESET_N -> USB_HUB_RESET_N`), and
//! `U408`/`U409` (`AUDIO_SRC_SEL0/1`) 4:1 digital I2S source-mux controller.

const std = @import("std");
const bsp_bindings = @import("bsp_bindings.zig");
const es9039 = @import("es9039_controller.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const ipc_layout = @import("ipc_layout.zig");

pub const default_i2c_addr: u7 = i2c.addr.xu316_ctrl; // 0x42
pub const expected_magic: u8 = 0x31;
pub const expected_protocol_ver: u8 = 0x01;

pub const dig_rail_settle_ms: u32 = 2;
pub const core_rail_settle_ms: u32 = 5;
pub const reset_release_settle_ms: u32 = 2;
pub const mux_mute_settle_ms: u32 = 10;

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

pub const Xu316Error = error{
    IsolatorRailsOff,
    I2cBusError,
    I2cNack,
    UnexpectedMagic,
    DeviceFault,
};

pub const Uac2Format = enum(u8) {
    none = 0,
    pcm_16 = 1,
    pcm_24 = 2,
    pcm_32 = 3,
    dop = 4,
    dsd_native = 5,

    pub fn fromByte(raw: u8) Uac2Format {
        return std.enums.fromInt(Uac2Format, raw) orelse .none;
    }

    pub fn toDacInputMode(self: Uac2Format) es9039.DacInputMode {
        return switch (self) {
            .dop => .dop,
            .dsd_native => .dsd_native,
            else => .i2s_pcm,
        };
    }

    pub fn toDacBitDepth(self: Uac2Format) es9039.DacBitDepth {
        return switch (self) {
            .pcm_16 => .bits_16,
            .pcm_24, .dop => .bits_24,
            else => .bits_32,
        };
    }

    pub fn label(self: Uac2Format) []const u8 {
        return switch (self) {
            .none => "None",
            .pcm_16 => "PCM 16-bit",
            .pcm_24 => "PCM 24-bit",
            .pcm_32 => "PCM 32-bit",
            .dop => "DoP",
            .dsd_native => "DSD Native",
        };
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

    pub fn fromByte(raw: u8) Uac2Rate {
        return std.enums.fromInt(Uac2Rate, raw) orelse .none;
    }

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
            .pcm_44k1, .pcm_88k2, .pcm_176k4, .pcm_352k8, .pcm_705k6, .dsd64, .dsd128, .dsd256, .dsd512 => false,
            else => true,
        };
    }

    pub fn toDacSampleRate(self: Uac2Rate) es9039.DacSampleRate {
        return switch (self) {
            .pcm_44k1 => .pcm_44k1,
            .pcm_48k, .none => .pcm_48k,
            .pcm_88k2 => .pcm_88k2,
            .pcm_96k => .pcm_96k,
            .pcm_176k4 => .pcm_176k4,
            .pcm_192k => .pcm_192k,
            .pcm_352k8 => .pcm_352k8,
            .pcm_384k => .pcm_384k,
            .pcm_705k6 => .pcm_705k6,
            .pcm_768k => .pcm_768k,
            .dsd64 => .dsd64,
            .dsd128 => .dsd128,
            .dsd256 => .dsd256,
            .dsd512 => .dsd512,
        };
    }
};

/// Rev 1.1 `U408`/`U409` (`SN74CB3Q3253`) 4:1 digital I2S input mux truth table
/// controlled by `AUDIO_SRC_SEL1` (`P305`) and `AUDIO_SRC_SEL0` (`P304`):
/// - `00` = XMOS XU316 USB-DAC
/// - `01` = FSC-BT1058 Bluetooth I2S RX
/// - `10` = RA8P1 SSIE1 local microSD playback
/// - `11` = MUTE / GND (hardware default pull-up state via R426)
pub const AudioInputMux = enum(u2) {
    xu316_usb_dac = 0b00,
    bt_rx_sink = 0b01,
    ra8p1_ssie1 = 0b10,
    mute_gnd = 0b11,

    pub fn sel0High(self: AudioInputMux) bool {
        return (@as(u2, @backingInt(self)) & 0b01) != 0;
    }

    pub fn sel1High(self: AudioInputMux) bool {
        return (@as(u2, @backingInt(self)) & 0b10) != 0;
    }
};

pub const DelayMsFn = *const fn (ctx: ?*anyopaque, ms: u32) void;
pub const I2cWriteFn = *const fn (ctx: ?*anyopaque, addr: u7, reg_addr: u8, value: u8) Xu316Error!void;
pub const I2cReadFn = *const fn (ctx: ?*anyopaque, addr: u7, reg_addr: u8) Xu316Error!u8;

/// Directly sets `AUDIO_SRC_SEL1:0` (`P305:P304`) to select the active I2S source.
pub fn setAudioSourceMux(mmio: hal_mmio.MmioBus, mux: AudioInputMux) void {
    var s0 = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.src_sel0);
    var s1 = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.src_sel1);
    s0.writeHigh(mux.sel0High());
    s1.writeHigh(mux.sel1High());
    mmio.barrier();
}

/// Break-before-make guarded mux switch:
/// 1. Assert `AUDIO_MUTE_RELAY_N = 0` (output muted).
/// 2. Park `AUDIO_SRC_SEL[1:0] = 11` (MUTE/GND).
/// 3. Wait `mux_mute_settle_ms` if a delay hook is provided.
/// 4. Drive target `AUDIO_SRC_SEL[1:0]` (`00=XU316`, `01=BT`, `10=SSIE1`, `11=MUTE`).
pub fn setAudioSourceMuxGuarded(
    mmio: hal_mmio.MmioBus,
    mux: AudioInputMux,
    delay_ctx: ?*anyopaque,
    delay_ms_fn: ?DelayMsFn,
) void {
    var mute_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.mute_relay_n);
    mute_n.writeHigh(false);
    mmio.barrier();
    setAudioSourceMux(mmio, .mute_gnd);
    if (delay_ms_fn) |dfn| dfn(delay_ctx, mux_mute_settle_ms);
    if (mux != .mute_gnd) {
        setAudioSourceMux(mmio, mux);
    }
}

/// Rev 1.1 XMOS XU316 & USB2513B hub power-on sequence:
/// `AUDIO_SRC_SEL=11` (mute), `XU_RESET_N=0`, `USB_HUB_RESET_N=0` ->
/// `AUDIO_DIG_EN=1` -> wait >= 2 ms -> `XU_CORE_EN=1` -> wait >= 5 ms ->
/// `XU_RESET_N=1` -> wait >= 2 ms -> `USB_HUB_RESET_N=1`.
pub fn powerOnSequence(
    mmio: hal_mmio.MmioBus,
    delay_ctx: ?*anyopaque,
    delay_ms_fn: ?DelayMsFn,
) void {
    var dig = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.dig_en);
    var core = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_core_en);
    var xu_rst = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_reset_n);
    var hub_rst = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.hub_reset_n);

    setAudioSourceMux(mmio, .mute_gnd);
    xu_rst.writeHigh(false);
    hub_rst.writeHigh(false);
    mmio.barrier();

    dig.writeHigh(true);
    mmio.barrier();
    if (delay_ms_fn) |dfn| dfn(delay_ctx, dig_rail_settle_ms);

    core.writeHigh(true);
    mmio.barrier();
    if (delay_ms_fn) |dfn| dfn(delay_ctx, core_rail_settle_ms);

    xu_rst.writeHigh(true);
    mmio.barrier();
    if (delay_ms_fn) |dfn| dfn(delay_ctx, reset_release_settle_ms);

    hub_rst.writeHigh(true);
    mmio.barrier();
}

/// Safe Rev 1.1 XU316 & USB hub power-off sequence (leaves `AUDIO_DIG_EN` intact
/// for local playback / BT unless caller drops all audio rails).
pub fn powerOffSequence(mmio: hal_mmio.MmioBus) void {
    var hub_rst = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.hub_reset_n);
    var xu_rst = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_reset_n);
    var core = bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_core_en);

    setAudioSourceMux(mmio, .mute_gnd);
    hub_rst.writeHigh(false);
    xu_rst.writeHigh(false);
    mmio.barrier();
    core.writeHigh(false);
    mmio.barrier();
}

/// Route Rev 1.1 USB HS crossbar (`USB_PORT_SEL` `PC10` / `USB_PORTB_HUB_EN` `P806`).
pub fn selectUsbCrossbarPort(mmio: hal_mmio.MmioBus, use_port_b: bool) void {
    var port_sel = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.port_sel);
    var portb_en = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.portb_hub_en);
    port_sel.writeHigh(use_port_b);
    portb_en.writeHigh(use_port_b);
    mmio.barrier();
}

/// Returns true when active-LOW `XU_INT_N` (`P012`, `IRQ15`) is asserted.
pub fn isInterruptAsserted(mmio: hal_mmio.MmioBus) bool {
    return !bsp_bindings.HardwareGpioPin.init(mmio, gpio.audio.xu_int_n).readHigh();
}

pub const SidetoneLevel = enum(u8) {
    off = 0,
    low = 1,
    med = 2,
    high = 3,

    pub fn label(self: SidetoneLevel) []const u8 {
        return switch (self) {
            .off => "OFF",
            .low => "LOW (-18 dB)",
            .med => "MED (-10 dB)",
            .high => "HIGH (-3 dB)",
        };
    }

    pub fn shortLabel(self: SidetoneLevel) []const u8 {
        return switch (self) {
            .off => "OFF",
            .low => "LOW",
            .med => "MED",
            .high => "HIGH",
        };
    }

    pub fn gainDb(self: SidetoneLevel) i8 {
        return switch (self) {
            .off => -30,
            .low => -18,
            .med => -10,
            .high => -3,
        };
    }

    pub fn next(self: SidetoneLevel) SidetoneLevel {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const Uac2Profile = enum(u8) {
    call_gaming_duplex = 0,
    audiophile_exclusive = 1,

    pub fn label(self: Uac2Profile) []const u8 {
        return switch (self) {
            .call_gaming_duplex => "Call/Gaming 48k Duplex",
            .audiophile_exclusive => "Audiophile Exclusive",
        };
    }

    pub fn shortLabel(self: Uac2Profile) []const u8 {
        return switch (self) {
            .call_gaming_duplex => "Call 48k",
            .audiophile_exclusive => "Exclusive",
        };
    }

    pub fn toggle(self: Uac2Profile) Uac2Profile {
        return if (self == .call_gaming_duplex) .audiophile_exclusive else .call_gaming_duplex;
    }
};

pub const Xu316State = struct {
    present: bool = false,
    fw_ver: u8 = 0,
    ready: bool = false,
    usb_enumerated: bool = false,
    stream_active: bool = false,
    clock_locked: bool = false,
    host_muted: bool = false,
    fault: bool = false,
    format: Uac2Format = .none,
    rate: Uac2Rate = .none,
    sample_rate_hz: u32 = 0,
    host_vol_atten: u8 = 0,
    error_code: u8 = 0,
    sidetone_level: SidetoneLevel = .off,
    uac2_profile: Uac2Profile = .call_gaming_duplex,
    fb_ppm: i16 = 0,
    capture_rate: Uac2Rate = .pcm_48k,

    pub fn formatFwVersion(self: *const Xu316State, out: []u8) ?[]const u8 {
        if (!self.present or self.fw_ver == 0) return null;
        return std.fmt.bufPrint(out, "v{d}.0", .{self.fw_ver}) catch null;
    }
};

pub const Xu316Driver = struct {
    i2c_addr: u7 = default_i2c_addr,
    ctx: ?*anyopaque = null,
    i2c_write: I2cWriteFn,
    i2c_read: I2cReadFn,
    rails_ready_fn: ?*const fn (ctx: ?*anyopaque) bool = null,
    state: Xu316State = .{},

    fn ensureRails(self: *const Xu316Driver) Xu316Error!void {
        if (self.rails_ready_fn) |f| {
            if (!f(self.ctx)) return error.IsolatorRailsOff;
        }
    }

    pub fn probe(self: *Xu316Driver) Xu316Error!u8 {
        try self.ensureRails();
        const magic = try self.i2c_read(self.ctx, self.i2c_addr, reg.magic);
        if (magic != expected_magic) return error.UnexpectedMagic;
        const ver = try self.i2c_read(self.ctx, self.i2c_addr, reg.protocol_ver);
        self.state.present = true;
        self.state.fw_ver = ver;
        return ver;
    }

    pub fn pollStatus(self: *Xu316Driver) Xu316Error!Xu316State {
        try self.ensureRails();
        if (!self.state.present) {
            _ = try self.probe();
        }
        const st = try self.i2c_read(self.ctx, self.i2c_addr, reg.status);
        const fmt = Uac2Format.fromByte(try self.i2c_read(self.ctx, self.i2c_addr, reg.audio_format));
        const rate = Uac2Rate.fromByte(try self.i2c_read(self.ctx, self.i2c_addr, reg.sample_rate));
        const vol = try self.i2c_read(self.ctx, self.i2c_addr, reg.host_vol_atten);
        const err_code = try self.i2c_read(self.ctx, self.i2c_addr, reg.error_code);

        self.state.ready = (st & reg.status_ready_bit) != 0;
        self.state.usb_enumerated = (st & reg.status_usb_enum_bit) != 0;
        self.state.stream_active = (st & reg.status_stream_active_bit) != 0;
        self.state.clock_locked = (st & reg.status_clock_locked_bit) != 0;
        self.state.host_muted = (st & reg.status_host_muted_bit) != 0;
        self.state.fault = (st & reg.status_fault_bit) != 0;
        self.state.format = fmt;
        self.state.rate = rate;
        self.state.sample_rate_hz = rate.hz();
        self.state.host_vol_atten = vol;
        self.state.error_code = err_code;
        const fb_lo = self.i2c_read(self.ctx, self.i2c_addr, reg.fb_ppm_lo) catch 0;
        const fb_hi = self.i2c_read(self.ctx, self.i2c_addr, reg.fb_ppm_hi) catch 0;
        self.state.fb_ppm = @bitCast(@as(u16, fb_lo) | (@as(u16, fb_hi) << 8));
        const cap_r = self.i2c_read(self.ctx, self.i2c_addr, reg.capture_rate) catch 0;
        self.state.capture_rate = Uac2Rate.fromByte(cap_r);
        return self.state;
    }

    pub fn setSidetone(self: *Xu316Driver, level: SidetoneLevel, hpf_120hz: bool, auto_mute: bool) Xu316Error!void {
        try self.ensureRails();
        const cfg: u8 = (if (level != .off) @as(u8, 0x01) else 0) |
            (if (hpf_120hz) @as(u8, 0x02) else 0) |
            (if (auto_mute) @as(u8, 0x04) else 0);
        try self.i2c_write(self.ctx, self.i2c_addr, reg.sidetone_en, cfg);
        try self.i2c_write(self.ctx, self.i2c_addr, reg.sidetone_gain_db, @bitCast(level.gainDb()));
        self.state.sidetone_level = level;
    }

    pub fn setUac2Profile(self: *Xu316Driver, profile: Uac2Profile) Xu316Error!void {
        try self.ensureRails();
        try self.i2c_write(self.ctx, self.i2c_addr, reg.uac2_profile, @backingInt(profile));
        self.state.uac2_profile = profile;
        if (profile == .audiophile_exclusive) self.state.capture_rate = .none;
    }

    pub fn setUsbDacActive(self: *Xu316Driver) Xu316Error!void {
        try self.ensureRails();
        try self.i2c_write(self.ctx, self.i2c_addr, reg.command, reg.cmd_usb_dac_active);
    }

    pub fn setStandby(self: *Xu316Driver) Xu316Error!void {
        try self.ensureRails();
        try self.i2c_write(self.ctx, self.i2c_addr, reg.command, reg.cmd_standby);
        self.state.stream_active = false;
    }

    pub fn applyClock(self: *Xu316Driver, is_48k_family: bool) Xu316Error!void {
        try self.ensureRails();
        try self.i2c_write(self.ctx, self.i2c_addr, reg.clock_cfg, if (is_48k_family) 0x01 else 0x00);
        try self.i2c_write(self.ctx, self.i2c_addr, reg.command, reg.cmd_apply_clock);
    }

    pub fn softReset(self: *Xu316Driver) Xu316Error!void {
        try self.ensureRails();
        try self.i2c_write(self.ctx, self.i2c_addr, reg.command, reg.cmd_soft_reset);
        self.state.stream_active = false;
        self.state.clock_locked = false;
    }

    /// Build a live hardware `Xu316Driver` on `I2C_SENS` (`RIIC0`) using `Riic0BusLock`.
    pub fn fromMmio(mmio_ptr: *const hal_mmio.MmioBus, comptime is_cpu1: bool) Xu316Driver {
        const H = struct {
            fn railsReady(ctx: ?*anyopaque) bool {
                const m: *const hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return false));
                return bsp_bindings.HardwareGpioPin.init(m.*, gpio.audio.dig_en).readHigh() and
                    bsp_bindings.HardwareGpioPin.init(m.*, gpio.audio.xu_core_en).readHigh() and
                    bsp_bindings.HardwareGpioPin.init(m.*, gpio.audio.xu_reset_n).readHigh();
            }
            fn i2cWrite(ctx: ?*anyopaque, addr: u7, reg_addr: u8, val: u8) Xu316Error!void {
                const m: *const hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return error.I2cNack));
                const lock = ipc_layout.riic0LockPtr();
                const got = if (is_cpu1) lock.tryAcquireCpu1(m.*, 32) else lock.tryAcquireCpu0(m.*, 32);
                if (!got) return error.I2cBusError;
                defer if (is_cpu1) lock.releaseCpu1(m.*) else lock.releaseCpu0(m.*);
                var bus = bsp_bindings.HardwareRiicBus.init(m.*, .i2c_sens) orelse return error.I2cNack;
                bus.write(addr, &.{ reg_addr, val }) catch return error.I2cNack;
            }
            fn i2cRead(ctx: ?*anyopaque, addr: u7, reg_addr: u8) Xu316Error!u8 {
                const m: *const hal_mmio.MmioBus = @ptrCast(@alignCast(ctx orelse return error.I2cNack));
                const lock = ipc_layout.riic0LockPtr();
                const got = if (is_cpu1) lock.tryAcquireCpu1(m.*, 32) else lock.tryAcquireCpu0(m.*, 32);
                if (!got) return error.I2cBusError;
                defer if (is_cpu1) lock.releaseCpu1(m.*) else lock.releaseCpu0(m.*);
                var bus = bsp_bindings.HardwareRiicBus.init(m.*, .i2c_sens) orelse return error.I2cNack;
                var rx: [1]u8 = .{0};
                bus.writeRead(addr, &.{reg_addr}, &rx) catch return error.I2cNack;
                return rx[0];
            }
        };
        const c: *anyopaque = @ptrCast(@constCast(mmio_ptr));
        return .{
            .ctx = c,
            .i2c_write = H.i2cWrite,
            .i2c_read = H.i2cRead,
            .rails_ready_fn = H.railsReady,
        };
    }
};

test "XU316 powerOnSequence enforces AUDIO_DIG_EN -> XU_CORE_EN -> XU_RESET_N -> USB_HUB_RESET_N and mux truth table" {
    const Trace = struct {
        port_out: [16]u32 = @splat(0),
        port_in: [16]u32 = @splat(0xFFFF),
        now_ms: u32 = 0,
        dig_ms: ?u32 = null,
        core_ms: ?u32 = null,
        xu_rst_ms: ?u32 = null,
        hub_rst_ms: ?u32 = null,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn delayMs(ctx: ?*anyopaque, ms: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            s.now_ms += ms;
        }
        fn pinHigh(self: *const @This(), sig: gpio.Signal) bool {
            return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
                const bank = (addr - hal_mmio.port_io.port0_base) / hal_mmio.port_io.port_stride;
                const off = (addr - hal_mmio.port_io.port0_base) % hal_mmio.port_io.port_stride;
                return if (off == hal_mmio.port_io.off_pcntr2) s.port_in[bank] else s.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
                const bank = (addr - hal_mmio.port_io.port0_base) / hal_mmio.port_io.port_stride;
                const off = (addr - hal_mmio.port_io.port0_base) % hal_mmio.port_io.port_stride;
                if (off == hal_mmio.port_io.off_pcntr3) {
                    const prev_dig = s.pinHigh(gpio.audio.dig_en);
                    const prev_core = s.pinHigh(gpio.audio.xu_core_en);
                    const prev_xr = s.pinHigh(gpio.audio.xu_reset_n);
                    const prev_hr = s.pinHigh(gpio.usb.hub_reset_n);
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                    if (!prev_dig and s.pinHigh(gpio.audio.dig_en)) s.dig_ms = s.now_ms;
                    if (!prev_core and s.pinHigh(gpio.audio.xu_core_en)) s.core_ms = s.now_ms;
                    if (!prev_xr and s.pinHigh(gpio.audio.xu_reset_n)) s.xu_rst_ms = s.now_ms;
                    if (!prev_hr and s.pinHigh(gpio.usb.hub_reset_n)) s.hub_rst_ms = s.now_ms;
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var tr: Trace = .{};
    powerOnSequence(tr.bus(), &tr, Trace.delayMs);
    try std.testing.expect(tr.pinHigh(gpio.audio.dig_en));
    try std.testing.expect(tr.pinHigh(gpio.audio.xu_core_en));
    try std.testing.expect(tr.pinHigh(gpio.audio.xu_reset_n));
    try std.testing.expect(tr.pinHigh(gpio.usb.hub_reset_n));
    try std.testing.expect(tr.pinHigh(gpio.audio.src_sel0));
    try std.testing.expect(tr.pinHigh(gpio.audio.src_sel1));
    try std.testing.expect(tr.core_ms.? >= tr.dig_ms.? + dig_rail_settle_ms);
    try std.testing.expect(tr.xu_rst_ms.? >= tr.core_ms.? + core_rail_settle_ms);
    try std.testing.expect(tr.hub_rst_ms.? >= tr.xu_rst_ms.? + reset_release_settle_ms);

    // Verify all 4 U408/U409 mux encodings: 00=XU316, 01=BT, 10=SSIE1, 11=MUTE.
    setAudioSourceMuxGuarded(tr.bus(), .xu316_usb_dac, &tr, Trace.delayMs);
    try std.testing.expect(!tr.pinHigh(gpio.audio.mute_relay_n));
    try std.testing.expect(!tr.pinHigh(gpio.audio.src_sel1) and !tr.pinHigh(gpio.audio.src_sel0));

    setAudioSourceMux(tr.bus(), .bt_rx_sink);
    try std.testing.expect(!tr.pinHigh(gpio.audio.src_sel1) and tr.pinHigh(gpio.audio.src_sel0));

    setAudioSourceMux(tr.bus(), .ra8p1_ssie1);
    try std.testing.expect(tr.pinHigh(gpio.audio.src_sel1) and !tr.pinHigh(gpio.audio.src_sel0));

    setAudioSourceMux(tr.bus(), .mute_gnd);
    try std.testing.expect(tr.pinHigh(gpio.audio.src_sel1) and tr.pinHigh(gpio.audio.src_sel0));

    selectUsbCrossbarPort(tr.bus(), true);
    try std.testing.expect(tr.pinHigh(gpio.usb.port_sel));
    try std.testing.expect(tr.pinHigh(gpio.usb.portb_hub_en));

    powerOffSequence(tr.bus());
    try std.testing.expect(!tr.pinHigh(gpio.usb.hub_reset_n));
    try std.testing.expect(!tr.pinHigh(gpio.audio.xu_reset_n));
    try std.testing.expect(!tr.pinHigh(gpio.audio.xu_core_en));
}

test "Xu316Driver probes 0x42 magic, polls UAC2 format/rate/volume, and issues active/standby commands" {
    const MockXu = struct {
        rails_ok: bool = false,
        regs: [16]u8 = blk: {
            var r: [16]u8 = @splat(0);
            r[reg.magic] = expected_magic;
            r[reg.protocol_ver] = expected_protocol_ver;
            r[reg.status] = reg.status_ready_bit | reg.status_usb_enum_bit | reg.status_stream_active_bit | reg.status_clock_locked_bit;
            r[reg.audio_format] = @backingInt(Uac2Format.dsd_native);
            r[reg.sample_rate] = @backingInt(Uac2Rate.dsd256);
            r[reg.host_vol_atten] = 18;
            break :blk r;
        },
        last_cmd: u8 = 0xFF,

        fn railsReady(ctx: ?*anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(ctx.?))).rails_ok;
        }
        fn i2cWrite(ctx: ?*anyopaque, addr: u7, r: u8, val: u8) Xu316Error!void {
            if (addr != default_i2c_addr) return error.I2cNack;
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            if (r < s.regs.len) s.regs[r] = val;
            if (r == reg.command) s.last_cmd = val;
        }
        fn i2cRead(ctx: ?*anyopaque, addr: u7, r: u8) Xu316Error!u8 {
            if (addr != default_i2c_addr) return error.I2cNack;
            const s: *@This() = @ptrCast(@alignCast(ctx.?));
            return if (r < s.regs.len) s.regs[r] else 0;
        }
    };

    var mx: MockXu = .{};
    var drv = Xu316Driver{
        .ctx = &mx,
        .i2c_write = MockXu.i2cWrite,
        .i2c_read = MockXu.i2cRead,
        .rails_ready_fn = MockXu.railsReady,
    };

    try std.testing.expectError(Xu316Error.IsolatorRailsOff, drv.probe());
    mx.rails_ok = true;
    try std.testing.expectEqual(@as(u8, expected_protocol_ver), try drv.probe());
    const st = try drv.pollStatus();
    try std.testing.expect(st.ready and st.usb_enumerated and st.stream_active and st.clock_locked);
    try std.testing.expect(!st.host_muted and !st.fault);
    try std.testing.expectEqual(Uac2Format.dsd_native, st.format);
    try std.testing.expectEqual(Uac2Rate.dsd256, st.rate);
    try std.testing.expectEqual(@as(u32, 11_289_600), st.sample_rate_hz);
    try std.testing.expectEqual(@as(u8, 18), st.host_vol_atten);
    try std.testing.expectEqual(es9039.DacInputMode.dsd_native, st.format.toDacInputMode());
    try std.testing.expectEqual(es9039.DacSampleRate.dsd256, st.rate.toDacSampleRate());

    var vbuf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("v1.0", st.formatFwVersion(&vbuf).?);

    try drv.setUsbDacActive();
    try std.testing.expectEqual(reg.cmd_usb_dac_active, mx.last_cmd);
    try drv.applyClock(false);
    try std.testing.expectEqual(@as(u8, 0x00), mx.regs[reg.clock_cfg]);
    try std.testing.expectEqual(reg.cmd_apply_clock, mx.last_cmd);
    try drv.setStandby();
    try std.testing.expectEqual(reg.cmd_standby, mx.last_cmd);
    try std.testing.expect(!drv.state.stream_active);
}
