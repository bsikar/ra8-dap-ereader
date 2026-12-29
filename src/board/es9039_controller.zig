//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Live `ES9039Q2M @ 0x48` DAC controller, hearing-protection volume cap,
//! THD compensation configuration, and `U404`/`U424` isolator + mute-relay
//! break-before-make guard for `bsikar/ra8-dap-ereader`.
//!
//! Re-exported from `src/board/audio_dsp_pro.zig` to keep `src/board/root.zig`
//! stable while staying well below the 1,000-line production hygiene cap.

const std = @import("std");

pub const OutputRouteKind = enum(u8) { se_3_5mm = 0, bal_4_4mm = 1 };
pub const CapResult = struct { effective_step: u8, atten_half_db: u8, was_capped: bool };

pub const HearingProtectionCap = struct {
    pub const max_step: u8 = 199;
    pub const default_se_safe_cap: u8 = 155;
    pub const default_bal_safe_cap: u8 = 175;
    safe_cap_enabled: bool = true,
    se_max_step: u8 = default_se_safe_cap,
    bal_max_step: u8 = default_bal_safe_cap,
    user_max_step: u8 = max_step,

    pub fn setUserCap(self: *HearingProtectionCap, step: u8) void {
        self.user_max_step = @min(step, max_step);
    }

    pub fn setRouteCaps(self: *HearingProtectionCap, se_step: u8, bal_step: u8) void {
        self.se_max_step = @min(se_step, max_step);
        self.bal_max_step = @min(bal_step, max_step);
    }

    pub fn activeLimit(self: *const HearingProtectionCap, route: OutputRouteKind) u8 {
        var lim = @min(self.user_max_step, max_step);
        if (self.safe_cap_enabled) lim = @min(lim, if (route == .se_3_5mm) self.se_max_step else self.bal_max_step);
        return lim;
    }

    pub fn enforceStep(self: *const HearingProtectionCap, requested_step: u8, route: OutputRouteKind) CapResult {
        const req = @min(requested_step, max_step);
        const lim = self.activeLimit(route);
        const eff = @min(req, lim);
        return .{ .effective_step = eff, .atten_half_db = max_step - eff, .was_capped = req > lim };
    }
};

/// Datasheet-verified ES9039Q2M registers matching `fw_drv_audio.es9039q2m`.
pub const es9039_reg = struct {
    pub const default_i2c_addr: u7 = 0x48;
    pub const alt_i2c_addr: u7 = 0x49;
    pub const expected_chip_id: u8 = 0x39;
    pub const system_config: u8 = 0x00;
    pub const sys_mode_config: u8 = 0x01;
    pub const clock_config: u8 = 0x04;
    pub const dac_clock_div: u8 = 0x05;
    pub const input_selection: u8 = 0x1D;
    pub const data_path_config: u8 = 0x39;
    pub const volume_ch1: u8 = 0x4A;
    pub const volume_ch2: u8 = 0x4B;
    pub const vol_up_rate: u8 = 0x4E;
    pub const vol_down_rate: u8 = 0x4F;
    pub const dac_mute: u8 = 0x56;
    pub const filter_shape: u8 = 0x58;
    pub const thd_c2_ch1_lsb: u8 = 0x5B;
    pub const thd_c2_ch2_lsb: u8 = 0x5D;
    pub const thd_c3_ch1_lsb: u8 = 0x5F;
    pub const thd_c3_ch2_lsb: u8 = 0x61;
    pub const thd_bypass: u8 = 0x63;
    pub const status_read: u8 = 0xE0;
    pub const chip_id_read: u8 = 0xE1;
    pub const sys_dac_enable_bit: u8 = 0x02;
    pub const sys_auto_clk_gear_bit: u8 = 0x01;
    pub const mode_sync_bit: u8 = 0x01;
    pub const mode_dsd_bit: u8 = 0x02;
    pub const mode_dop_bit: u8 = 0x04;
    pub const mode_mclk_en_bit: u8 = 0x80;
    pub const mute_both_mask: u8 = 0x03;
};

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

pub const DacInputMode = enum(u3) { i2s_pcm = 0, lj_pcm = 1, rj_pcm = 2, dop = 3, dsd_native = 4 };
pub const DacBitDepth = enum(u2) { bits_16 = 0, bits_24 = 1, bits_32 = 2 };

pub const DacSampleRate = enum(u8) {
    pcm_44k1,
    pcm_48k,
    pcm_88k2,
    pcm_96k,
    pcm_176k4,
    pcm_192k,
    pcm_352k8,
    pcm_384k,
    pcm_705k6,
    pcm_768k,
    dsd64,
    dsd128,
    dsd256,
    dsd512,

    pub fn isDsd(self: DacSampleRate) bool {
        return @backingInt(self) >= @backingInt(DacSampleRate.dsd64);
    }

    pub fn is44k1Family(self: DacSampleRate) bool {
        return self.isDsd() or switch (self) {
            .pcm_44k1, .pcm_88k2, .pcm_176k4, .pcm_352k8, .pcm_705k6 => true,
            else => false,
        };
    }
};

pub const ThdCompConfig = struct {
    pub const max_coeff: i16 = 4_096;
    c2_ch1: i16 = 0,
    c2_ch2: i16 = 0,
    c3_ch1: i16 = 0,
    c3_ch2: i16 = 0,
    enabled: bool = false,
};

pub const DacError = error{ I2cNack, I2cBusError, IsolatorRailsOff, InvalidFormat, HighVoltageLockoutOnSe, ThdCoeffOutOfRange, UnexpectedChipId, ReadUnavailable };
pub const I2cWriteFn = *const fn (ctx: ?*anyopaque, addr: u7, reg: u8, value: u8) DacError!void;
pub const I2cReadFn = *const fn (ctx: ?*anyopaque, addr: u7, reg: u8) DacError!u8;

/// Guard callbacks for `U404` (`AUDIO_DIG_EN`) + `U424` (`AUDIO_AUX_EN`) PCA9306
/// isolators and `AUDIO_MUTE_RELAY_N` / `AUDIO_DESK_EN` / `AUDIO_OUT_SEL` relays.
pub const RelayGuardOps = struct {
    ctx: ?*anyopaque = null,
    isolatorRailsReady: *const fn (ctx: ?*anyopaque) bool,
    setMuteRelay: *const fn (ctx: ?*anyopaque, muted: bool) void,
    setDesktopHvEnable: *const fn (ctx: ?*anyopaque, enabled: bool) void,
    setOutputRoutePin: *const fn (ctx: ?*anyopaque, route: OutputRouteKind) void,
    delayMs: *const fn (ctx: ?*anyopaque, ms: u32) void,
};

pub const Es9039Controller = struct {
    i2c_addr: u7 = es9039_reg.default_i2c_addr,
    i2c_ctx: ?*anyopaque = null,
    i2c_write: I2cWriteFn,
    i2c_read: ?I2cReadFn = null,
    guard: RelayGuardOps,
    hearing_cap: HearingProtectionCap = .{},
    mute_settle_ms: u32 = 15,
    post_switch_settle_ms: u32 = 10,
    muted: bool = true,
    route: OutputRouteKind = .se_3_5mm,
    desktop_hv_enabled: bool = false,
    vol_left_step: u8 = 120,
    vol_right_step: u8 = 120,
    filter: DacFilterPreset = .linear_phase_fast_apodizing,
    input_mode: DacInputMode = .i2s_pcm,
    sample_rate: DacSampleRate = .pcm_48k,
    bit_depth: DacBitDepth = .bits_32,
    thd: ThdCompConfig = .{},

    fn ensureIsolatorsReady(self: *const Es9039Controller) DacError!void {
        if (!self.guard.isolatorRailsReady(self.guard.ctx)) return error.IsolatorRailsOff;
    }

    fn writeReg(self: *const Es9039Controller, reg: u8, val: u8) DacError!void {
        try self.ensureIsolatorsReady();
        try self.i2c_write(self.i2c_ctx, self.i2c_addr, reg, val);
    }

    fn writeReg16Le(self: *const Es9039Controller, lsb_reg: u8, val: i16) DacError!void {
        const raw: u16 = @bitCast(val);
        try self.writeReg(lsb_reg, @truncate(raw));
        try self.writeReg(lsb_reg + 1, @truncate(raw >> 8));
    }

    fn beginGuardedSwitch(self: *Es9039Controller) DacError!bool {
        try self.ensureIsolatorsReady();
        const was_muted = self.muted;
        if (!was_muted) {
            self.guard.setMuteRelay(self.guard.ctx, true);
            try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
            self.guard.delayMs(self.guard.ctx, self.mute_settle_ms);
        }
        return was_muted;
    }

    fn endGuardedSwitch(self: *Es9039Controller, was_muted: bool) DacError!void {
        if (!was_muted) {
            self.guard.delayMs(self.guard.ctx, self.post_switch_settle_ms);
            try self.writeReg(es9039_reg.dac_mute, 0x00);
            self.guard.setMuteRelay(self.guard.ctx, false);
        }
    }

    pub fn verifyChipId(self: *const Es9039Controller) DacError!u8 {
        try self.ensureIsolatorsReady();
        const read_fn = self.i2c_read orelse return error.ReadUnavailable;
        const id = try read_fn(self.i2c_ctx, self.i2c_addr, es9039_reg.chip_id_read);
        return if (id == es9039_reg.expected_chip_id) id else error.UnexpectedChipId;
    }

    pub fn initSafeMuted(self: *Es9039Controller) DacError!void {
        self.guard.setMuteRelay(self.guard.ctx, true);
        self.guard.setDesktopHvEnable(self.guard.ctx, false);
        self.desktop_hv_enabled = false;
        try self.ensureIsolatorsReady();
        try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
        self.muted = true;
        _ = try self.setVolumeLR(self.vol_left_step, self.vol_right_step);
        try self.writeReg(es9039_reg.vol_up_rate, 0x04);
        try self.writeReg(es9039_reg.vol_down_rate, 0x04);
        try self.writeReg(es9039_reg.filter_shape, @backingInt(self.filter));
        try self.writeReg(es9039_reg.system_config, es9039_reg.sys_dac_enable_bit | es9039_reg.sys_auto_clk_gear_bit);
    }

    pub fn setVolumeLR(self: *Es9039Controller, left_step: u8, right_step: u8) DacError!struct { left: CapResult, right: CapResult } {
        const cl = self.hearing_cap.enforceStep(left_step, self.route);
        const cr = self.hearing_cap.enforceStep(right_step, self.route);
        try self.writeReg(es9039_reg.volume_ch1, cl.atten_half_db);
        try self.writeReg(es9039_reg.volume_ch2, cr.atten_half_db);
        self.vol_left_step = cl.effective_step;
        self.vol_right_step = cr.effective_step;
        return .{ .left = cl, .right = cr };
    }

    pub fn setMute(self: *Es9039Controller, mute: bool) DacError!void {
        if (mute) {
            self.guard.setMuteRelay(self.guard.ctx, true);
            try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
        } else {
            try self.writeReg(es9039_reg.dac_mute, 0x00);
            self.guard.delayMs(self.guard.ctx, self.post_switch_settle_ms);
            self.guard.setMuteRelay(self.guard.ctx, false);
        }
        self.muted = mute;
    }

    pub fn setFilterGuarded(self: *Es9039Controller, preset: DacFilterPreset) DacError!void {
        const was_muted = try self.beginGuardedSwitch();
        try self.writeReg(es9039_reg.filter_shape, @backingInt(preset));
        self.filter = preset;
        try self.endGuardedSwitch(was_muted);
    }

    pub fn setFormatGuarded(self: *Es9039Controller, mode: DacInputMode, rate: DacSampleRate, depth: DacBitDepth) DacError!void {
        switch (mode) {
            .i2s_pcm, .lj_pcm, .rj_pcm => if (rate.isDsd()) return error.InvalidFormat,
            .dop => if (!rate.isDsd() or rate == .dsd512 or depth == .bits_16) return error.InvalidFormat,
            .dsd_native => if (!rate.isDsd()) return error.InvalidFormat,
        }
        const was_muted = try self.beginGuardedSwitch();
        const gear: u8 = switch (rate) {
            .pcm_44k1, .pcm_48k => 2,
            .pcm_88k2, .pcm_96k, .pcm_176k4, .pcm_192k => 1,
            else => 0,
        };
        const div_val: u8 = switch (rate) {
            .pcm_705k6, .pcm_768k, .dsd512 => 0x00,
            .pcm_352k8, .pcm_384k, .dsd256 => 0x01,
            .pcm_176k4, .pcm_192k, .dsd128 => 0x03,
            else => 0x07,
        };
        const mode_bit: u8 = if (mode == .dsd_native) es9039_reg.mode_dsd_bit else if (mode == .dop) es9039_reg.mode_dop_bit else 0;
        const path_val: u8 = if (mode == .dsd_native) 0x02 else if (mode == .dop) 0x01 else 0x00;
        try self.writeReg(es9039_reg.clock_config, gear << 2);
        try self.writeReg(es9039_reg.dac_clock_div, div_val);
        try self.writeReg(es9039_reg.input_selection, (@as(u8, @backingInt(mode)) << 4) | (@as(u8, @backingInt(depth)) << 2));
        try self.writeReg(es9039_reg.sys_mode_config, es9039_reg.mode_mclk_en_bit | es9039_reg.mode_sync_bit | mode_bit);
        try self.writeReg(es9039_reg.data_path_config, path_val);
        self.input_mode = mode;
        self.sample_rate = rate;
        self.bit_depth = depth;
        try self.endGuardedSwitch(was_muted);
    }

    pub fn setThdCompGuarded(self: *Es9039Controller, cfg: ThdCompConfig) DacError!void {
        for ([_]i16{ cfg.c2_ch1, cfg.c2_ch2, cfg.c3_ch1, cfg.c3_ch2 }) |c| {
            if (c < -ThdCompConfig.max_coeff or c > ThdCompConfig.max_coeff) return error.ThdCoeffOutOfRange;
        }
        const was_muted = try self.beginGuardedSwitch();
        try self.writeReg16Le(es9039_reg.thd_c2_ch1_lsb, cfg.c2_ch1);
        try self.writeReg16Le(es9039_reg.thd_c2_ch2_lsb, cfg.c2_ch2);
        try self.writeReg16Le(es9039_reg.thd_c3_ch1_lsb, cfg.c3_ch1);
        try self.writeReg16Le(es9039_reg.thd_c3_ch2_lsb, cfg.c3_ch2);
        try self.writeReg(es9039_reg.thd_bypass, if (cfg.enabled) 0x00 else 0x01);
        self.thd = cfg;
        try self.endGuardedSwitch(was_muted);
    }

    pub fn switchOutputRouteGuarded(self: *Es9039Controller, target_route: OutputRouteKind, want_desktop_hv: bool) DacError!void {
        if (target_route == .se_3_5mm and want_desktop_hv) return error.HighVoltageLockoutOnSe;
        try self.ensureIsolatorsReady();
        const was_muted = self.muted;
        self.guard.setMuteRelay(self.guard.ctx, true);
        try self.writeReg(es9039_reg.dac_mute, es9039_reg.mute_both_mask);
        self.guard.setDesktopHvEnable(self.guard.ctx, false);
        self.desktop_hv_enabled = false;
        self.guard.delayMs(self.guard.ctx, self.mute_settle_ms);
        self.guard.setOutputRoutePin(self.guard.ctx, target_route);
        self.route = target_route;
        _ = try self.setVolumeLR(self.vol_left_step, self.vol_right_step);
        if (want_desktop_hv) {
            self.guard.setDesktopHvEnable(self.guard.ctx, true);
            self.desktop_hv_enabled = true;
        }
        try self.endGuardedSwitch(was_muted);
    }
};

test "ES9039Q2M controller enforces U404/U424 rail guard, hearing cap, and mute-first relay sequence" {
    const EventKind = enum { mute_relay, desk_hv, out_route, delay, i2c_write };
    const LogEntry = struct { kind: EventKind, a: u32 = 0, b: u32 = 0 };
    const MockHw = struct {
        rails_ready: bool = false,
        log: [64]LogEntry = undefined,
        len: usize = 0,

        fn push(self: *@This(), e: LogEntry) void {
            if (self.len < self.log.len) {
                self.log[self.len] = e;
                self.len += 1;
            }
        }
        fn railsReady(ctx: ?*anyopaque) bool {
            return @as(*@This(), @ptrCast(@alignCast(ctx.?))).rails_ready;
        }
        fn setMuteRelay(ctx: ?*anyopaque, m: bool) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .mute_relay, .a = @intFromBool(m) });
        }
        fn setDesktopHv(ctx: ?*anyopaque, en: bool) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .desk_hv, .a = @intFromBool(en) });
        }
        fn setRoute(ctx: ?*anyopaque, r: OutputRouteKind) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .out_route, .a = @backingInt(r) });
        }
        fn delayMs(ctx: ?*anyopaque, ms: u32) void {
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .delay, .a = ms });
        }
        fn i2cWrite(ctx: ?*anyopaque, addr: u7, reg: u8, val: u8) DacError!void {
            if (addr != es9039_reg.default_i2c_addr) return error.I2cNack;
            @as(*@This(), @ptrCast(@alignCast(ctx.?))).push(.{ .kind = .i2c_write, .a = reg, .b = val });
        }
        fn i2cRead(_: ?*anyopaque, addr: u7, reg: u8) DacError!u8 {
            if (addr != es9039_reg.default_i2c_addr) return error.I2cNack;
            return if (reg == es9039_reg.chip_id_read) es9039_reg.expected_chip_id else 0;
        }
    };

    var hw = MockHw{};
    var dac = Es9039Controller{
        .i2c_ctx = &hw,
        .i2c_write = MockHw.i2cWrite,
        .i2c_read = MockHw.i2cRead,
        .guard = .{
            .ctx = &hw,
            .isolatorRailsReady = MockHw.railsReady,
            .setMuteRelay = MockHw.setMuteRelay,
            .setDesktopHvEnable = MockHw.setDesktopHv,
            .setOutputRoutePin = MockHw.setRoute,
            .delayMs = MockHw.delayMs,
        },
    };

    try std.testing.expectError(DacError.IsolatorRailsOff, dac.verifyChipId());
    try std.testing.expectError(DacError.IsolatorRailsOff, dac.setFilterGuarded(.minimum_phase));

    hw.rails_ready = true;
    var dac_no_read = dac;
    dac_no_read.i2c_read = null;
    try std.testing.expectError(DacError.ReadUnavailable, dac_no_read.verifyChipId());
    try std.testing.expectEqual(es9039_reg.expected_chip_id, try dac.verifyChipId());
    try dac.initSafeMuted();
    try std.testing.expect(dac.muted);

    const cap_res = try dac.setVolumeLR(190, 190);
    try std.testing.expect(cap_res.left.was_capped);
    try std.testing.expectEqual(@as(u8, HearingProtectionCap.default_se_safe_cap), cap_res.left.effective_step);
    try std.testing.expectEqual(@as(u8, 44), cap_res.left.atten_half_db);

    try dac.setMute(false);
    hw.len = 0;
    try dac.setFilterGuarded(.linear_phase_slow);
    try std.testing.expectEqual(@as(usize, 7), hw.len);
    try std.testing.expectEqual(LogEntry{ .kind = .mute_relay, .a = 1 }, hw.log[0]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.dac_mute, .b = 0x03 }, hw.log[1]);
    try std.testing.expectEqual(LogEntry{ .kind = .delay, .a = 15 }, hw.log[2]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.filter_shape, .b = 4 }, hw.log[3]);
    try std.testing.expectEqual(LogEntry{ .kind = .delay, .a = 10 }, hw.log[4]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.dac_mute, .b = 0x00 }, hw.log[5]);
    try std.testing.expectEqual(LogEntry{ .kind = .mute_relay, .a = 0 }, hw.log[6]);

    try std.testing.expectError(DacError.HighVoltageLockoutOnSe, dac.switchOutputRouteGuarded(.se_3_5mm, true));

    hw.len = 0;
    try dac.switchOutputRouteGuarded(.bal_4_4mm, true);
    try std.testing.expectEqual(LogEntry{ .kind = .mute_relay, .a = 1 }, hw.log[0]);
    try std.testing.expectEqual(LogEntry{ .kind = .i2c_write, .a = es9039_reg.dac_mute, .b = 0x03 }, hw.log[1]);
    try std.testing.expectEqual(LogEntry{ .kind = .desk_hv, .a = 0 }, hw.log[2]);
    try std.testing.expectEqual(LogEntry{ .kind = .delay, .a = 15 }, hw.log[3]);
    try std.testing.expectEqual(LogEntry{ .kind = .out_route, .a = 1 }, hw.log[4]);
    try std.testing.expect(dac.desktop_hv_enabled);

    try std.testing.expectError(DacError.InvalidFormat, dac.setFormatGuarded(.i2s_pcm, .dsd64, .bits_24));
    try std.testing.expectError(DacError.InvalidFormat, dac.setFormatGuarded(.dop, .dsd128, .bits_16));
    try dac.setFormatGuarded(.dsd_native, .dsd256, .bits_32);
    try std.testing.expectEqual(DacSampleRate.dsd256, dac.sample_rate);

    try std.testing.expectError(DacError.ThdCoeffOutOfRange, dac.setThdCompGuarded(.{ .c2_ch1 = 5_000, .enabled = true }));
    try dac.setThdCompGuarded(.{ .c2_ch1 = -120, .c2_ch2 = 120, .c3_ch1 = 45, .c3_ch2 = -45, .enabled = true });
    try std.testing.expect(dac.thd.enabled);
}
