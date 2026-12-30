//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding RA8P1 battery-life power governor (`src/board/power_governor.zig`):
//! - Three power profiles (`.performance`, `.balanced`, `.ultra_battery`)
//! - Live `RailMask` (`packed struct(u16)`) for all 9 switchable Rev 1.1 hardware rails
//! - Real `AGT0` active vs `WFI` sleep duty-cycle metering (`cpu0ActivePct() ?u8`, honest `null`)
//! - Automatic unused-rail & `MSTPCR` (`CEU`, `GPT10`, `SCI0`, `SCI5`) clock-gating planner
//! - Real `BQ25798` `80%` longevity charge-limit helper (`8200 mV` vs `8400 mV`, `I2Cw` reg `0x01`)
//! - Hall cover (`COVER_INT_N` `P412`) & power-button (`POWER_BUTTON_N` `P303`) sleep/wake FSM
//! - Unified `/STATE/DEVICE.JSN` JSON persistence via `device_state.PowerStateRecord`.

const std = @import("std");
const device_state = @import("device_state.zig");
const epd_port9_driver = @import("epd_port9_driver.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const power = @import("power.zig");
const power_modes = @import("power_modes.zig");

/// Canonical unified persistence location on microSD FAT32 (`/STATE/DEVICE.JSN`).
pub const state_file_path: []const u8 = device_state.state_file_path;
pub const state_file_name: []const u8 = device_state.state_file_name;
pub const encoded_state_size: usize = 256;

/// BQ25798 I2C address (via TPS25751 Port A `I2Cw` proxy) and `VREG` register base.
pub const bq25798_addr: u7 = 0x6B;
pub const bq25798_reg_vreg: u8 = 0x01;
pub const vreg_longevity_80_mv: u16 = power.battery.longevity_charge_mv; // 8200 mV
pub const vreg_full_100_mv: u16 = power.battery.max_charge_mv; // 8400 mV

/// RA8P1 MSTPCR register addresses and peripheral module-stop bits (1 = stopped/gated).
pub const mstp_regs = struct {
    pub const mstpcrb_addr: usize = power_modes.mstp_base + 0x04;
    pub const mstpcrc_addr: usize = power_modes.mstp_base + 0x08;
    pub const mstpcre_addr: usize = power_modes.mstp_base + 0x10;

    pub const sci0_bit: u32 = @as(u32, 1) << 31; // ESP32-C6 service UART
    pub const sci5_bit: u32 = @as(u32, 1) << 26; // FSC-BT1058 BT UART
    pub const ceu_bit: u32 = @as(u32, 1) << 16; // Camera Capture Engine Unit
    pub const gpt10_bit: u32 = @as(u32, 1) << 21; // Frontlight Cool/Warm PWM
};

/// Long-press threshold on `POWER_BUTTON_N` (`P303`) to request Deep Software Standby directly.
pub const power_button_deep_sleep_hold_ms: u32 = 1500;

/// Rolling duty-cycle window ceiling (ms) before halving keeps recent duty responsive.
const duty_window_halve_threshold_ms: u32 = 120_000;

/// Power governor operating profile.
pub const PowerProfile = enum(u8) {
    performance = 0,
    balanced = 1,
    ultra_battery = 2,

    pub fn label(self: PowerProfile) []const u8 {
        return switch (self) {
            .performance => "Performance",
            .balanced => "Balanced",
            .ultra_battery => "Ultra Battery",
        };
    }

    pub fn shortLabel(self: PowerProfile) []const u8 {
        return switch (self) {
            .performance => "Perf",
            .balanced => "Balanced",
            .ultra_battery => "Ultra",
        };
    }

    pub fn next(self: PowerProfile) PowerProfile {
        return switch (self) {
            .performance => .balanced,
            .balanced => .ultra_battery,
            .ultra_battery => .performance,
        };
    }

    pub fn policy(self: PowerProfile) ProfilePolicy {
        return switch (self) {
            .performance => .{
                .idle_wfi = false,
                .auto_gate_unused = false,
                .frontlight_cap_permille = 1000,
                .radio_idle_sleep_s = null,
                .sleep_timeout_s = 600, // 10 minutes
                .deep_standby_timeout_s = 3600, // 60 minutes
                .enables_longevity_80_pct = false,
                .wfi_idle_threshold_ms = 500,
            },
            .balanced => .{
                .idle_wfi = true,
                .auto_gate_unused = true,
                .frontlight_cap_permille = 1000,
                .radio_idle_sleep_s = null,
                .sleep_timeout_s = 180, // 3 minutes
                .deep_standby_timeout_s = 1200, // 20 minutes
                .enables_longevity_80_pct = false,
                .wfi_idle_threshold_ms = 50,
            },
            .ultra_battery => .{
                .idle_wfi = true,
                .auto_gate_unused = true,
                .frontlight_cap_permille = 400, // 400 / 1000 cap
                .radio_idle_sleep_s = 60, // auto-sleep idle Wi-Fi/BT > 60s
                .sleep_timeout_s = 60, // 60 seconds
                .deep_standby_timeout_s = 600, // 10 minutes
                .enables_longevity_80_pct = true,
                .wfi_idle_threshold_ms = 10,
            },
        };
    }

    pub fn clampFrontlightPermille(self: PowerProfile, requested: u16) u16 {
        return @min(requested, self.policy().frontlight_cap_permille);
    }
};

pub const ProfilePolicy = struct {
    idle_wfi: bool,
    auto_gate_unused: bool,
    frontlight_cap_permille: u16,
    radio_idle_sleep_s: ?u16,
    sleep_timeout_s: u16,
    deep_standby_timeout_s: u16,
    enables_longevity_80_pct: bool,
    wfi_idle_threshold_ms: u32,
};

/// Enumeration of all 9 switchable Rev 1.1 hardware power rails.
pub const SwitchableRail = enum(u4) {
    epd_hv = 0,
    frontlight = 1,
    wifi_c6 = 2,
    bt_1058 = 3,
    audio_dig = 4,
    audio_amp = 5,
    camera = 6,
    sd_card = 7,
    xu316 = 8,

    pub const count: usize = 9;

    pub fn label(self: SwitchableRail) []const u8 {
        return switch (self) {
            .epd_hv => "EPD HV",
            .frontlight => "Frontlight",
            .wifi_c6 => "Wi-Fi C6",
            .bt_1058 => "BT 1058",
            .audio_dig => "Audio Dig",
            .audio_amp => "Audio Amp",
            .camera => "Camera",
            .sd_card => "microSD",
            .xu316 => "XMOS XU316",
        };
    }

    pub fn gpioSignal(self: SwitchableRail) ?gpio.Signal {
        return switch (self) {
            .epd_hv => gpio.epd.pwrup,
            .frontlight => null, // GPT10 PWM channels
            .wifi_c6 => gpio.radio.wifi_pwr_en,
            .bt_1058 => gpio.audio.bt_pwr_en,
            .audio_dig => gpio.audio.dig_en,
            .audio_amp => gpio.audio.aux_en,
            .camera => gpio.camera.pwr_en,
            .sd_card => gpio.microsd.pwr_en,
            .xu316 => gpio.audio.xu_core_en,
        };
    }
};

/// Packed 16-bit live ON/OFF bitmask of all 9 switchable Rev 1.1 hardware rails.
pub const RailMask = packed struct(u16) {
    epd_hv: bool = false,
    frontlight: bool = false,
    wifi_c6: bool = false,
    bt_1058: bool = false,
    audio_dig: bool = false,
    audio_amp: bool = false,
    camera: bool = false,
    sd_card: bool = false,
    xu316: bool = false,
    _reserved: u7 = 0,

    pub const none: RailMask = .{};
    pub const all: RailMask = .{
        .epd_hv = true,
        .frontlight = true,
        .wifi_c6 = true,
        .bt_1058 = true,
        .audio_dig = true,
        .audio_amp = true,
        .camera = true,
        .sd_card = true,
        .xu316 = true,
    };

    pub fn toU16(self: RailMask) u16 {
        return @as(u16, @bitCast(self)) & 0x01FF;
    }

    pub fn fromU16(bits: u16) RailMask {
        return @bitCast(bits & 0x01FF);
    }

    pub fn activeCount(self: RailMask) u8 {
        return @popCount(self.toU16());
    }

    pub fn isEnabled(self: RailMask, rail: SwitchableRail) bool {
        return ((self.toU16() >> @backingInt(rail)) & 1) != 0;
    }

    pub fn set(self: *RailMask, rail: SwitchableRail, on: bool) void {
        const bit: u16 = @as(u16, 1) << @backingInt(rail);
        var raw = self.toU16();
        if (on) {
            raw |= bit;
        } else {
            raw &= ~bit;
        }
        self.* = fromU16(raw);
    }

    /// Read live GPIO `PCNTR2` enable pins & `GPT10` PWM state from RA8P1 MMIO.
    pub fn readFromHardware(mmio: hal_mmio.MmioBus) RailMask {
        const fl_on = blk: {
            const base = hal_mmio.timers.gptBase(hal_mmio.timers.gpt_frontlight_channel) orelse break :blk false;
            const mstp_e = mmio.read32(mstp_regs.mstpcre_addr);
            if ((mstp_e & mstp_regs.gpt10_bit) != 0) break :blk false;
            const cool = mmio.read32(base + hal_mmio.timers.off_gtccra);
            const warm = mmio.read32(base + hal_mmio.timers.off_gtccrb);
            break :blk (cool > 0 or warm > 0);
        };
        return .{
            .epd_hv = readPortPin(mmio, gpio.epd.pwrup.port),
            .frontlight = fl_on,
            .wifi_c6 = readPortPin(mmio, gpio.radio.wifi_pwr_en.port),
            .bt_1058 = readPortPin(mmio, gpio.audio.bt_pwr_en.port),
            .audio_dig = readPortPin(mmio, gpio.audio.dig_en.port),
            .audio_amp = readPortPin(mmio, gpio.audio.aux_en.port) or readPortPin(mmio, gpio.audio.desk_en.port),
            .camera = readPortPin(mmio, gpio.camera.pwr_en.port),
            .sd_card = readPortPin(mmio, gpio.microsd.pwr_en.port),
            .xu316 = readPortPin(mmio, gpio.audio.xu_core_en.port),
        };
    }
};

/// Peripheral clock-gating decisions for RA8P1 `MSTPCRB`, `MSTPCRC`, and `MSTPCRE`.
/// `true` indicates the peripheral module-stop bit should be asserted (clock gated OFF).
pub const MstpGateMask = struct {
    stop_sci0: bool = false,
    stop_sci5: bool = false,
    stop_ceu: bool = false,
    stop_gpt10: bool = false,

    /// Apply peripheral stop/run bits over `hal_mmio.MmioBus` without disturbing `MSTPCRA` SRAM0..3.
    pub fn applyToMmio(self: MstpGateMask, mmio: hal_mmio.MmioBus) void {
        updateMstpBit(mmio, mstp_regs.mstpcrb_addr, mstp_regs.sci0_bit, self.stop_sci0);
        updateMstpBit(mmio, mstp_regs.mstpcrb_addr, mstp_regs.sci5_bit, self.stop_sci5);
        updateMstpBit(mmio, mstp_regs.mstpcrc_addr, mstp_regs.ceu_bit, self.stop_ceu);
        updateMstpBit(mmio, mstp_regs.mstpcre_addr, mstp_regs.gpt10_bit, self.stop_gpt10);
        mmio.barrier();
    }
};

/// Live subsystem activity snapshot fed into `PowerGovernor.computeDesiredRails`.
pub const ActivitySnapshot = struct {
    epd_refresh_active: bool = false,
    frontlight_cool_permille: u16 = 0,
    frontlight_warm_permille: u16 = 0,
    camera_active: bool = false,
    audio_playing: bool = false,
    dap_idle: bool = true,
    audio_desktop_hv_requested: bool = false,
    usb_dac_active: bool = false,
    wifi_enabled: bool = false,
    wifi_idle_s: u32 = 0,
    bt_enabled: bool = false,
    bt_idle_s: u32 = 0,
    sd_present: bool = false,
    sd_mounted: bool = false,
    sd_io_active: bool = false,
    user_idle_ms: u32 = 0,
};

/// Deterministic output of `computeDesiredRails` / `sleepUnusedRails`.
pub const RailActions = struct {
    desired_rails: RailMask = .{},
    rails_to_enable: RailMask = .{},
    rails_to_disable: RailMask = .{},
    mstp: MstpGateMask = .{},
    effective_cool_permille: u16 = 0,
    effective_warm_permille: u16 = 0,
    disable_audio_desk_hv: bool = false,
    sleep_wifi_radio: bool = false,
    sleep_bt_radio: bool = false,
    recommend_wfi: bool = false,
};

/// Sleep/wake FSM state and emitted target action.
pub const SleepState = enum(u8) {
    awake = 0,
    wfi_idle = 1,
    standby = 2,
    deep_standby = 3,
};

pub const SleepAction = enum(u8) {
    none = 0,
    enter_wfi = 1,
    enter_standby = 2,
    enter_deep_standby = 3,
    wake = 4,
};

/// Hardware Hall cover (`COVER_INT_N` `P412`), power button (`POWER_BUTTON_N` `P303`),
/// and idle tick inputs for `PowerGovernor.stepSleepFsm`.
pub const WakeEvent = struct {
    cover_closed: bool = false,
    power_button_pressed: bool = false,
    power_button_hold_ms: u32 = 0,
    user_activity: bool = false,
    audio_playing: bool = false,
    usb_dac_active: bool = false,
    dt_ms: u32 = 0,
};

pub const WakePinLevels = struct {
    cover_closed: bool,
    power_button_pressed: bool,
};

pub const PersistError = error{
    BufferTooSmall,
    InvalidJson,
    UnsupportedVersion,
    InvalidProfile,
};

/// Decoded power section of `/STATE/DEVICE.JSN`.
pub const PersistedPowerState = struct {
    profile: PowerProfile = .balanced,
    charge_limit_80_pct: bool = false,
    hall_cover_enabled: bool = true,
    custom_sleep_timeout_s: u16 = 0,
    custom_deep_standby_s: u16 = 0,
    frontlight_cap_override_permille: u16 = 0,
    lifetime_wfi_ms: u64 = 0,
    sleep_entry_count: u32 = 0,
};

/// Encode a 2S target charge voltage (`6000..8400 mV`, 10 mV/LSB) into the 2 big-endian
/// bytes for BQ25798 `VREG` registers `0x01` (`vreg_hi`) and `0x02` (`vreg_lo`),
/// matching `parts/bq25798.zig` (`vreg_mv = clamp(raw_vreg_code * 10, 6000, 8400)`).
pub fn encodeBq25798Vreg(mv: u16) [2]u8 {
    const clamped: u16 = std.math.clamp(mv, power.battery.min_cutoff_mv, power.battery.max_charge_mv);
    const code: u16 = clamped / 10;
    return .{
        @truncate((code >> 8) & 0x07),
        @truncate(code & 0xFF),
    };
}

/// Decode BQ25798 `VREG` register bytes (`0x01..0x02`) back into millivolts (`6000..8400 mV`).
pub fn decodeBq25798Vreg(bytes: [2]u8) u16 {
    const code: u16 = (@as(u16, bytes[0] & 0x07) << 8) | @as(u16, bytes[1]);
    return std.math.clamp(code * 10, power.battery.min_cutoff_mv, power.battery.max_charge_mv);
}

/// Compute elapsed milliseconds between two 16-bit `AGT0` (32.768 kHz LOCO) down-counter reads.
pub fn elapsedMsFromAgt0(prev_cnt: u16, cur_cnt: u16, sub_ticks: *u32) u32 {
    const delta: u32 = if (prev_cnt >= cur_cnt)
        @as(u32, prev_cnt - cur_cnt)
    else
        (32_768 - @as(u32, cur_cnt)) + @as(u32, prev_cnt);
    sub_ticks.* +|= delta;
    const ms: u32 = (sub_ticks.* * 1000) / 32_768;
    if (ms > 0) {
        sub_ticks.* -|= (ms * 32_768) / 1000;
    }
    return ms;
}

/// Read live active-low `COVER_INT_N` (`P412`) and `POWER_BUTTON_N` (`P303`) from MMIO.
pub fn readWakePins(mmio: hal_mmio.MmioBus) WakePinLevels {
    return .{
        .cover_closed = !readPortPin(mmio, gpio.buttons.cover_int_n.port),
        .power_button_pressed = !readPortPin(mmio, gpio.buttons.power_button_n.port),
    };
}

/// Map a governor `SleepAction` to the canonical `power_modes.PolicyWakeMask`.
pub fn wakeMaskForAction(action: SleepAction) power_modes.PolicyWakeMask {
    return switch (action) {
        .enter_deep_standby => power_modes.PolicyWakeMask.deep_sleep_default,
        else => power_modes.PolicyWakeMask.sleep_default,
    };
}

/// Zero-heap battery-life power governor coordinating profiles, AGT0 duty metering,
/// Rev 1.1 rail/MSTPCR gating, BQ25798 80% longevity limit, sleep/wake FSM, and persistence.
pub const PowerGovernor = struct {
    profile: PowerProfile = .balanced,
    charge_limit_80_pct: bool = false,
    hall_cover_enabled: bool = true,
    custom_sleep_timeout_s: u16 = 0,
    custom_deep_standby_s: u16 = 0,
    frontlight_cap_override_permille: u16 = 0,

    // Live hardware rail shadow & Rev 1.1 timing interlocks (500 ms C367 discharge, 215 ms CAM_PWUP)
    current_rails: RailMask = .{},
    cam_pwr_on_ms: u64 = 0,
    cam_last_pwr_off_ms: u64 = 0,
    cam_has_powered_off: bool = false,
    last_rail_ms: u64 = 0,

    // AGT0 active vs WFI duty-cycle metering (lifetime + responsive rolling window)
    active_ms_total: u64 = 0,
    wfi_sleep_ms_total: u64 = 0,
    window_active_ms: u32 = 0,
    window_wfi_ms: u32 = 0,
    agt_last_cnt: u16 = 32_767,
    agt_sub_ticks: u32 = 0,
    agt_primed: bool = false,

    // Sleep/wake FSM state
    sleep_state: SleepState = .awake,
    idle_ms: u32 = 0,
    standby_elapsed_ms: u32 = 0,
    sleep_entry_count: u32 = 0,
    prev_cover_closed: bool = false,
    prev_power_pressed: bool = false,
    power_press_consumed: bool = false,
    /// Silicon-safe EPD_PWRGOOD poll budget at 960 MHz (plus optional delay callback).
    epd_pwrgood_poll_limit: u32 = 200_000,
    epd_pwrgood_timeout_ms: u32 = 30,
    delay_ctx: ?*anyopaque = null,
    delay_ms_fn: ?*const fn (ptr: *anyopaque, ms: u32) void = null,

    pub const cam_c367_discharge_off_ms: u64 = 500;
    pub const cam_pwup_settle_ms: u64 = 215;

    pub fn init() PowerGovernor {
        return .{};
    }

    pub fn resetInPlace(self: *PowerGovernor) void {
        self.* = .{};
    }

    pub fn isCameraSettled(self: *const PowerGovernor, now_ms: u64) bool {
        return self.current_rails.camera and (now_ms -| self.cam_pwr_on_ms >= cam_pwup_settle_ms);
    }

    /// Switch operating power profile. Entering `.ultra_battery` enables the 80% longevity
    /// charge limit automatically.
    pub fn setProfile(self: *PowerGovernor, profile: PowerProfile) void {
        self.profile = profile;
        if (profile.policy().enables_longevity_80_pct) {
            self.charge_limit_80_pct = true;
        }
    }

    pub fn setChargeLimit80(self: *PowerGovernor, enable: bool) void {
        self.charge_limit_80_pct = enable;
    }

    /// Effective 2S BQ25798 target regulation voltage (`8200 mV` when 80% limit active, else `8400 mV`).
    pub fn chargeVoltageMv(self: *const PowerGovernor) u16 {
        return if (self.charge_limit_80_pct) vreg_longevity_80_mv else vreg_full_100_mv;
    }

    /// Build `[reg_vreg_hi, vreg_hi_val, vreg_lo_val]` payload for TPS25751 `I2Cw` proxy -> BQ25798 `0x6B`.
    pub fn formatBq25798I2cwPayload(self: *const PowerGovernor) [3]u8 {
        const enc = encodeBq25798Vreg(self.chargeVoltageMv());
        return .{ bq25798_reg_vreg, enc[0], enc[1] };
    }

    pub fn effectiveSleepTimeoutS(self: *const PowerGovernor) u16 {
        if (self.custom_sleep_timeout_s > 0) return self.custom_sleep_timeout_s;
        return self.profile.policy().sleep_timeout_s;
    }

    pub fn effectiveDeepStandbyTimeoutS(self: *const PowerGovernor) u16 {
        if (self.custom_deep_standby_s > 0) return self.custom_deep_standby_s;
        return self.profile.policy().deep_standby_timeout_s;
    }

    pub fn effectiveFrontlightCapPermille(self: *const PowerGovernor) u16 {
        const prof_cap = self.profile.policy().frontlight_cap_permille;
        if (self.frontlight_cap_override_permille > 0) {
            return @min(prof_cap, self.frontlight_cap_override_permille);
        }
        return prof_cap;
    }

    /// Record real CPU0 active execution time in milliseconds.
    pub fn recordActiveMs(self: *PowerGovernor, ms: u32) void {
        if (ms == 0) return;
        self.active_ms_total +|= ms;
        self.window_active_ms +|= ms;
        self.maybeDecayDutyWindow();
    }

    /// Record real CPU0 `WFI` sleep time in milliseconds.
    pub fn recordWfiSleepMs(self: *PowerGovernor, ms: u32) void {
        if (ms == 0) return;
        self.wfi_sleep_ms_total +|= ms;
        self.window_wfi_ms +|= ms;
        self.maybeDecayDutyWindow();
    }

    /// Sample elapsed milliseconds directly from RA8P1 `AGT0` (`0x4022_1000`) and attribute
    /// them to active or `WFI` sleep duty accounting.
    pub fn sampleAgt0(self: *PowerGovernor, mmio: hal_mmio.MmioBus, was_wfi_sleep: bool) u32 {
        const base = hal_mmio.timers.agtBase(0) orelse return 0;
        const cur = mmio.read16(base + hal_mmio.timers.off_agt);
        if (!self.agt_primed) {
            self.agt_last_cnt = cur;
            self.agt_primed = true;
            return 0;
        }
        const dt = elapsedMsFromAgt0(self.agt_last_cnt, cur, &self.agt_sub_ticks);
        self.agt_last_cnt = cur;
        if (was_wfi_sleep) {
            self.recordWfiSleepMs(dt);
        } else {
            self.recordActiveMs(dt);
        }
        return dt;
    }

    pub fn resetDutyWindow(self: *PowerGovernor) void {
        self.window_active_ms = 0;
        self.window_wfi_ms = 0;
    }

    /// Honest CPU0 active duty percentage (`0..100`), returning `null` until sampled.
    pub fn cpu0ActivePct(self: *const PowerGovernor) ?u8 {
        const total: u64 = @as(u64, self.window_active_ms) + @as(u64, self.window_wfi_ms);
        if (total == 0) return null;
        const pct: u64 = (@as(u64, self.window_active_ms) * 100 + (total / 2)) / total;
        return @intCast(@min(pct, 100));
    }

    /// Honest CPU0 `WFI` sleep duty percentage (`0..100`), returning `null` until sampled.
    pub fn cpu0WfiPct(self: *const PowerGovernor) ?u8 {
        const act = self.cpu0ActivePct() orelse return null;
        return 100 - act;
    }

    pub fn totalSampledMs(self: *const PowerGovernor) u64 {
        return self.active_ms_total +| self.wfi_sleep_ms_total;
    }

    fn maybeDecayDutyWindow(self: *PowerGovernor) void {
        if (self.window_active_ms +| self.window_wfi_ms >= duty_window_halve_threshold_ms) {
            self.window_active_ms >>= 1;
            self.window_wfi_ms >>= 1;
        }
    }

    /// Compute desired Rev 1.1 hardware rails & `MSTPCR` clock-gating decisions from live activity.
    pub fn computeDesiredRails(self: *const PowerGovernor, activity: ActivitySnapshot) RailActions {
        return self.planRails(activity, false);
    }

    /// One-tap aggressive rail sleep (used by Task Manager's `Sleep Unused Rails` button):
    /// forces unused rails and peripheral clocks off immediately regardless of profile.
    pub fn sleepUnusedRails(self: *PowerGovernor, activity: ActivitySnapshot) RailActions {
        const actions = self.planRails(activity, true);
        self.current_rails = actions.desired_rails;
        return actions;
    }

    fn planRails(self: *const PowerGovernor, activity: ActivitySnapshot, force_gate: bool) RailActions {
        const pol = self.profile.policy();
        const gate = pol.auto_gate_unused or force_gate;
        const cap = self.effectiveFrontlightCapPermille();

        const eff_cool: u16 = @min(activity.frontlight_cool_permille, cap);
        const eff_warm: u16 = @min(activity.frontlight_warm_permille, cap);
        const fl_needed = (eff_cool > 0 or eff_warm > 0);

        const audio_needed = activity.audio_playing or !activity.dap_idle;
        const audio_amp_needed = activity.audio_playing or (!activity.dap_idle and activity.audio_desktop_hv_requested);
        const xu316_needed = activity.usb_dac_active or activity.audio_playing;

        const radio_sleep_thr: ?u32 = if (force_gate) 0 else if (pol.radio_idle_sleep_s) |s| @as(u32, s) else null;
        const sleep_wifi = activity.wifi_enabled and (if (radio_sleep_thr) |thr| activity.wifi_idle_s > thr else false);
        const sleep_bt = activity.bt_enabled and (if (radio_sleep_thr) |thr| activity.bt_idle_s > thr else false);

        const desired: RailMask = .{
            .epd_hv = if (gate) activity.epd_refresh_active else (activity.epd_refresh_active or self.current_rails.epd_hv),
            .frontlight = fl_needed,
            .wifi_c6 = activity.wifi_enabled and !sleep_wifi,
            .bt_1058 = activity.bt_enabled and !sleep_bt,
            .audio_dig = if (gate) audio_needed else (audio_needed or self.current_rails.audio_dig),
            .audio_amp = if (gate) audio_amp_needed else (audio_amp_needed or self.current_rails.audio_amp),
            .camera = if (gate) activity.camera_active else (activity.camera_active or self.current_rails.camera),
            .sd_card = activity.sd_present and (activity.sd_mounted or activity.sd_io_active),
            .xu316 = if (gate) xu316_needed else (xu316_needed or self.current_rails.xu316),
        };

        const cur_u = self.current_rails.toU16();
        const des_u = desired.toU16();
        const to_en = RailMask.fromU16(des_u & ~cur_u);
        const to_dis = RailMask.fromU16(cur_u & ~des_u);

        const mstp: MstpGateMask = .{
            .stop_sci0 = !desired.wifi_c6,
            .stop_sci5 = !desired.bt_1058,
            .stop_ceu = !desired.camera,
            .stop_gpt10 = !fl_needed,
        };

        const recommend_wfi = (pol.idle_wfi or force_gate) and
            !activity.epd_refresh_active and
            !activity.camera_active and
            activity.user_idle_ms >= pol.wfi_idle_threshold_ms;

        return .{
            .desired_rails = desired,
            .rails_to_enable = to_en,
            .rails_to_disable = to_dis,
            .mstp = mstp,
            .effective_cool_permille = eff_cool,
            .effective_warm_permille = eff_warm,
            .disable_audio_desk_hv = !audio_needed or !activity.audio_desktop_hv_requested,
            .sleep_wifi_radio = sleep_wifi,
            .sleep_bt_radio = sleep_bt,
            .recommend_wfi = recommend_wfi,
        };
    }

    /// Apply computed rail GPIO enables/disables in Rev 1.1 anti-back-powering & child-before-parent order
    /// and program `MSTPCR` peripheral clock gates.
    pub fn applyRailActions(self: *PowerGovernor, mmio: hal_mmio.MmioBus, actions: RailActions) void {
        self.applyRailActionsAt(mmio, actions, self.last_rail_ms);
    }

    /// Timestamped Rev 1.1 hardware-sequenced rail application enforcing:
    /// - Audio pre-drop anti-back-powering (`AUDIO_MUTE_RELAY_N=0`, `AUDIO_DESK_EN=0`, `XU_CLK_SEL=0`,
    ///   `AUDIO_SRC_SEL0/1=0`, `XU_RESET_N=0`) before dropping `aux_en`/`dig_en`/`xu_core_en`
    /// - Pop-free `AUDIO_MUTE_RELAY_N=0` when Desktop HV (`AUDIO_DESK_EN`/`AUDIO_HP_RAIL_SEL`)
    ///   transitions HIGH -> LOW, while leaving active Portable playback unmuted when Desktop HV is already LOW
    /// - EPD anti-back-powering (`EPD_VCOM_CTRL=0`, `EPD_PWRUP=0`, `EPD_WAKEUP=0`, Port 9 LOW)
    /// - `PERIPH_5V_EN` (`P501`) asserted BEFORE `EPD_WAKEUP -> EPD_PWRUP -> EPD_PWRGOOD -> EPD_VCOM_CTRL`
    ///   and BEFORE `CAM_PWR_EN` (`P415`, gated by `>= 500 ms` `C367` discharge holdoff).
    pub fn applyRailActionsAt(self: *PowerGovernor, mmio: hal_mmio.MmioBus, actions: RailActions, now_ms: u64) void {
        self.last_rail_ms = now_ms;
        var applied_rails = actions.desired_rails;

        // 1. Disable unused child rails before parent rails with Rev 1.1 anti-back-powering guards.
        const dropping_audio_bus = actions.rails_to_disable.audio_amp or
            actions.rails_to_disable.audio_dig or
            actions.rails_to_disable.xu316;
        const desk_hv_active = readPortPin(mmio, gpio.audio.desk_en.port) or
            readPortPin(mmio, gpio.audio.hp_rail_sel.port);
        const dropping_desk_hv = actions.disable_audio_desk_hv and desk_hv_active;
        const audio_amp_shutdown = !actions.desired_rails.audio_amp;
        if (dropping_desk_hv or dropping_audio_bus or audio_amp_shutdown) {
            writePortPin(mmio, gpio.audio.mute_relay_n.port, false);
            writePortPin(mmio, gpio.audio.desk_en.port, false);
            writePortPin(mmio, gpio.audio.hp_rail_sel.port, false);
            if (dropping_audio_bus) {
                writePortPin(mmio, gpio.audio.xu_clk_sel.port, false);
                writePortPin(mmio, gpio.audio.src_sel0.port, false);
                writePortPin(mmio, gpio.audio.src_sel1.port, false);
                writePortPin(mmio, gpio.audio.xu_reset_n.port, false);
            }
            mmio.barrier();
        } else if (actions.disable_audio_desk_hv) {
            // Steady-state Portable playback: keep Desktop HV pins LOW without muting active audio.
            writePortPin(mmio, gpio.audio.desk_en.port, false);
            writePortPin(mmio, gpio.audio.hp_rail_sel.port, false);
            mmio.barrier();
        }
        if (actions.rails_to_disable.audio_amp) writePortPin(mmio, gpio.audio.aux_en.port, false);
        if (actions.rails_to_disable.audio_dig) writePortPin(mmio, gpio.audio.dig_en.port, false);
        if (actions.rails_to_disable.xu316) writePortPin(mmio, gpio.audio.xu_core_en.port, false);
        if (actions.rails_to_disable.camera) {
            writePortPin(mmio, gpio.camera.pwr_en.port, false);
            self.cam_last_pwr_off_ms = now_ms;
            self.cam_has_powered_off = true;
        }
        if (actions.rails_to_disable.epd_hv) {
            epd_port9_driver.preparePowerDown(mmio);
        }
        if (actions.rails_to_disable.wifi_c6) {
            writePortPin(mmio, gpio.radio.wifi_pwr_en.port, false);
        }
        if (actions.rails_to_disable.bt_1058) {
            writePortPin(mmio, gpio.audio.bt_reset_n.port, false);
            writePortPin(mmio, gpio.audio.bt_sys_ctrl.port, false);
            mmio.barrier();
            writePortPin(mmio, gpio.audio.bt_pwr_en.port, false);
        }
        if (actions.rails_to_disable.sd_card) {
            writePortPin(mmio, gpio.microsd.pwr_en.port, false);
        }

        // 2. Enable newly needed rails in Rev 1.1 parent-before-child order.
        if (actions.rails_to_enable.sd_card) writePortPin(mmio, gpio.microsd.pwr_en.port, true);
        if (actions.rails_to_enable.wifi_c6) writePortPin(mmio, gpio.radio.wifi_pwr_en.port, true);
        if (actions.rails_to_enable.bt_1058) writePortPin(mmio, gpio.audio.bt_pwr_en.port, true);

        if (actions.rails_to_enable.epd_hv) {
            writePortPin(mmio, gpio.power.periph_5v_en.port, true);
            mmio.barrier();
            if (self.delay_ms_fn) |df| {
                if (self.delay_ctx) |ctx| df(ctx, 1);
            }
            writePortPin(mmio, gpio.epd.wakeup.port, true);
            mmio.barrier();
            writePortPin(mmio, gpio.epd.pwrup.port, true);
            mmio.barrier();
            var pg_ok = false;
            for (0..@max(self.epd_pwrgood_poll_limit, 1)) |_| {
                if (readPortPin(mmio, gpio.epd.pwrgood.port)) {
                    pg_ok = true;
                    break;
                }
            }
            if (!pg_ok) {
                if (self.delay_ms_fn) |df| {
                    if (self.delay_ctx) |ctx| {
                        for (0..self.epd_pwrgood_timeout_ms) |_| {
                            df(ctx, 1);
                            if (readPortPin(mmio, gpio.epd.pwrgood.port)) {
                                pg_ok = true;
                                break;
                            }
                        }
                    }
                }
            }
            if (pg_ok) {
                writePortPin(mmio, gpio.epd.vcom_ctrl.port, true);
                mmio.barrier();
            } else {
                // Cleanly drop PWRUP/WAKEUP/VCOM_CTRL on PWRGOOD timeout instead of leaving HV half-enabled.
                epd_port9_driver.preparePowerDown(mmio);
                applied_rails.epd_hv = false;
            }
        }
        if (actions.rails_to_enable.camera) {
            const c367_ready = !self.cam_has_powered_off or (now_ms -| self.cam_last_pwr_off_ms >= cam_c367_discharge_off_ms);
            if (c367_ready) {
                writePortPin(mmio, gpio.power.periph_5v_en.port, true);
                mmio.barrier();
                writePortPin(mmio, gpio.camera.pwr_en.port, true);
                mmio.barrier();
                self.cam_pwr_on_ms = now_ms;
            } else {
                applied_rails.camera = false;
            }
        }
        if (actions.rails_to_enable.xu316) writePortPin(mmio, gpio.audio.xu_core_en.port, true);
        if (actions.rails_to_enable.audio_dig) writePortPin(mmio, gpio.audio.dig_en.port, true);
        if (actions.rails_to_enable.audio_amp) writePortPin(mmio, gpio.audio.aux_en.port, true);

        // 3. Apply MSTPCR clock-gating bits.
        var eff_mstp = actions.mstp;
        if (!applied_rails.camera) eff_mstp.stop_ceu = true;
        eff_mstp.applyToMmio(mmio);
        self.current_rails = applied_rails;
    }

    /// Advance the Hall cover (`COVER_INT_N` `P412`) & power-button (`POWER_BUTTON_N` `P303`)
    /// sleep/wake finite state machine and return the target `SleepAction`.
    pub fn stepSleepFsm(self: *PowerGovernor, ev: WakeEvent) SleepAction {
        const cover_closed_edge = self.hall_cover_enabled and ev.cover_closed and !self.prev_cover_closed;
        const cover_opened_edge = self.hall_cover_enabled and !ev.cover_closed and self.prev_cover_closed;
        const pwr_press_edge = ev.power_button_pressed and !self.prev_power_pressed;
        const pwr_release_edge = !ev.power_button_pressed and self.prev_power_pressed;
        self.prev_cover_closed = ev.cover_closed;
        self.prev_power_pressed = ev.power_button_pressed;

        const block_deep_sleep = ev.audio_playing or ev.usb_dac_active;

        // 1. Explicit wake events (Hall cover opened or power button pressed while sleeping).
        if (self.sleep_state == .standby or self.sleep_state == .deep_standby) {
            if (cover_opened_edge or pwr_press_edge) {
                self.sleep_state = .awake;
                self.idle_ms = 0;
                self.standby_elapsed_ms = 0;
                if (pwr_press_edge) self.power_press_consumed = true;
                return .wake;
            }
            if (pwr_release_edge) {
                self.power_press_consumed = false;
            }
            if (self.sleep_state == .standby) {
                self.standby_elapsed_ms +|= ev.dt_ms;
                const deep_ms: u32 = @as(u32, self.effectiveDeepStandbyTimeoutS()) *| 1000;
                if (!block_deep_sleep and self.standby_elapsed_ms >= deep_ms) {
                    self.sleep_state = .deep_standby;
                    self.sleep_entry_count +|= 1;
                    return .enter_deep_standby;
                }
            }
            return .none;
        }

        // Fresh power-button press while awake: arm release/long-press discrimination.
        if (pwr_press_edge) {
            self.power_press_consumed = false;
        }

        // 2. Long-press power button (>= 1500 ms) while awake -> Deep Software Standby
        //    (unless audio playback or USB-DAC mode is active).
        if (ev.power_button_pressed and !self.power_press_consumed and
            ev.power_button_hold_ms >= power_button_deep_sleep_hold_ms and !block_deep_sleep)
        {
            self.power_press_consumed = true;
            self.sleep_state = .deep_standby;
            self.idle_ms = 0;
            self.standby_elapsed_ms = 0;
            self.sleep_entry_count +|= 1;
            return .enter_deep_standby;
        }

        // 3. Hall cover close edge OR short power-button release while awake/WFI -> Standby
        //    (or WFI if audio playback or USB-DAC is active). Waiting until release for short
        //    power presses ensures holding >= 1500 ms reliably reaches Deep Software Standby.
        const short_pwr_release = pwr_release_edge and !self.power_press_consumed;
        if (pwr_release_edge) self.power_press_consumed = false;
        if (cover_closed_edge or short_pwr_release) {
            if (block_deep_sleep) {
                self.sleep_state = .wfi_idle;
                return .enter_wfi;
            }
            self.sleep_state = .standby;
            self.standby_elapsed_ms = 0;
            self.sleep_entry_count +|= 1;
            return .enter_standby;
        }

        // 4. User interaction wakes from WFI and resets idle timer.
        if (ev.user_activity) {
            const was_wfi = (self.sleep_state == .wfi_idle);
            self.sleep_state = .awake;
            self.idle_ms = 0;
            return if (was_wfi) .wake else .none;
        }

        // 5. Idle progression: awake -> WFI -> Software Standby.
        self.idle_ms +|= ev.dt_ms;
        const pol = self.profile.policy();
        const sleep_ms: u32 = @as(u32, self.effectiveSleepTimeoutS()) *| 1000;
        if (!block_deep_sleep and self.idle_ms >= sleep_ms) {
            self.sleep_state = .standby;
            self.standby_elapsed_ms = 0;
            self.sleep_entry_count +|= 1;
            return .enter_standby;
        }
        if (pol.idle_wfi and self.idle_ms >= pol.wfi_idle_threshold_ms) {
            self.sleep_state = .wfi_idle;
            return .enter_wfi;
        }
        return .none;
    }

    /// Snapshot governor configuration & counters into a `device_state.PowerStateRecord`.
    pub fn toDeviceStateRecord(self: *const PowerGovernor) device_state.PowerStateRecord {
        return .{
            .profile = @backingInt(self.profile),
            .charge_limit_80_pct = self.charge_limit_80_pct,
            .hall_cover_enabled = self.hall_cover_enabled,
            .custom_sleep_timeout_s = self.custom_sleep_timeout_s,
            .custom_deep_standby_s = self.custom_deep_standby_s,
            .frontlight_cap_override_permille = self.frontlight_cap_override_permille,
            .lifetime_wfi_ms = self.wfi_sleep_ms_total,
            .sleep_entry_count = self.sleep_entry_count,
        };
    }

    /// Convert a `device_state.PowerStateRecord` into a validated `PersistedPowerState`.
    pub fn fromDeviceStateRecord(rec: device_state.PowerStateRecord) PersistError!PersistedPowerState {
        const profile: PowerProfile = switch (rec.profile) {
            0 => .performance,
            1 => .balanced,
            2 => .ultra_battery,
            else => return error.InvalidProfile,
        };
        return .{
            .profile = profile,
            .charge_limit_80_pct = rec.charge_limit_80_pct,
            .hall_cover_enabled = rec.hall_cover_enabled,
            .custom_sleep_timeout_s = rec.custom_sleep_timeout_s,
            .custom_deep_standby_s = rec.custom_deep_standby_s,
            .frontlight_cap_override_permille = rec.frontlight_cap_override_permille,
            .lifetime_wfi_ms = rec.lifetime_wfi_ms,
            .sleep_entry_count = rec.sleep_entry_count,
        };
    }

    /// Encode persistent governor configuration & counters via unified `DeviceState` JSON.
    pub fn encodeState(self: *const PowerGovernor, out: []u8) PersistError![]const u8 {
        const ds = device_state.DeviceState{
            .has_power = true,
            .power = self.toDeviceStateRecord(),
        };
        return ds.encode(out) catch |err| switch (err) {
            error.BufferTooSmall => error.BufferTooSmall,
            else => error.InvalidJson,
        };
    }

    /// Decode power state from unified `/STATE/DEVICE.JSN` JSON.
    pub fn decodeState(data: []const u8) PersistError!PersistedPowerState {
        const ds = device_state.DeviceState.decode(data) catch |err| switch (err) {
            error.UnsupportedVersion => return error.UnsupportedVersion,
            error.CorruptState => return error.InvalidProfile,
            else => return error.InvalidJson,
        };
        if (!ds.has_power) return error.InvalidJson;
        return fromDeviceStateRecord(ds.power);
    }

    /// Apply a decoded `/STATE/DEVICE.JSN` power snapshot onto this governor instance.
    pub fn applyPersistedState(self: *PowerGovernor, st: PersistedPowerState) void {
        self.profile = st.profile;
        self.charge_limit_80_pct = st.charge_limit_80_pct or st.profile.policy().enables_longevity_80_pct;
        self.hall_cover_enabled = st.hall_cover_enabled;
        self.custom_sleep_timeout_s = st.custom_sleep_timeout_s;
        self.custom_deep_standby_s = st.custom_deep_standby_s;
        self.frontlight_cap_override_permille = st.frontlight_cap_override_permille;
        self.wfi_sleep_ms_total = st.lifetime_wfi_ms;
        self.sleep_entry_count = st.sleep_entry_count;
    }
};

fn readPortPin(mmio: hal_mmio.MmioBus, port: gpio.PortId) bool {
    const addr = hal_mmio.port_io.port0_base +
        @as(usize, port.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr2;
    return ((mmio.read32(addr) >> port.pin) & 1) != 0;
}

fn writePortPin(mmio: hal_mmio.MmioBus, port: gpio.PortId, high: bool) void {
    const bit: u32 = @as(u32, 1) << port.pin;
    const val: u32 = if (high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(port.bank), val);
    const pcntr1 = hal_mmio.port_io.port0_base +
        @as(usize, port.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr1;
    const cur = mmio.read32(pcntr1);
    if ((cur & bit) == 0) {
        const podr_bit: u32 = bit << 16;
        const next = if (high) (cur | bit | podr_bit) else ((cur | bit) & ~podr_bit);
        mmio.write32(pcntr1, next);
    }
}

fn updateMstpBit(mmio: hal_mmio.MmioBus, reg_addr: usize, bit: u32, stop: bool) void {
    const cur = mmio.read32(reg_addr);
    const next = if (stop) (cur | bit) else (cur & ~bit);
    if (next != cur) {
        mmio.write32(reg_addr, next);
        _ = mmio.read32(reg_addr);
    }
}

test "PowerProfile policies enforce timeouts, frontlight cap, radio sleep, and 80% longevity limit" {
    const perf = PowerProfile.performance.policy();
    try std.testing.expectEqual(@as(u16, 600), perf.sleep_timeout_s);
    try std.testing.expectEqual(@as(?u16, null), perf.radio_idle_sleep_s);
    try std.testing.expect(!perf.idle_wfi);
    try std.testing.expect(!perf.auto_gate_unused);

    const bal = PowerProfile.balanced.policy();
    try std.testing.expect(bal.idle_wfi);
    try std.testing.expect(bal.auto_gate_unused);
    try std.testing.expectEqual(@as(u16, 180), bal.sleep_timeout_s);
    try std.testing.expectEqual(@as(u16, 1200), bal.deep_standby_timeout_s);

    const ultra = PowerProfile.ultra_battery.policy();
    try std.testing.expect(ultra.idle_wfi);
    try std.testing.expectEqual(@as(u16, 400), ultra.frontlight_cap_permille);
    try std.testing.expectEqual(@as(?u16, 60), ultra.radio_idle_sleep_s);
    try std.testing.expectEqual(@as(u16, 60), ultra.sleep_timeout_s);
    try std.testing.expectEqual(@as(u16, 600), ultra.deep_standby_timeout_s);
    try std.testing.expect(ultra.enables_longevity_80_pct);
    try std.testing.expectEqual(@as(u16, 400), PowerProfile.ultra_battery.clampFrontlightPermille(950));
    try std.testing.expectEqual(@as(u16, 250), PowerProfile.ultra_battery.clampFrontlightPermille(250));
}

test "PowerGovernor AGT0 active vs WFI duty metering starts honestly null and tracks real ticks" {
    var gov = PowerGovernor.init();
    try std.testing.expectEqual(@as(?u8, null), gov.cpu0ActivePct());
    try std.testing.expectEqual(@as(?u8, null), gov.cpu0WfiPct());

    gov.recordActiveMs(250);
    gov.recordWfiSleepMs(750);
    try std.testing.expectEqual(@as(?u8, 25), gov.cpu0ActivePct());
    try std.testing.expectEqual(@as(?u8, 75), gov.cpu0WfiPct());
    try std.testing.expectEqual(@as(u64, 1000), gov.totalSampledMs());

    // Direct AGT0 down-counter sampling with wrap-around across 32,768 ticks.
    var hw: FakeGovernorMmio = .{ .agt0 = 500 };
    _ = gov.sampleAgt0(hw.bus(), false); // prime
    hw.agt0 = 32_768 - 500; // wrapped 1000 ticks (~30 ms)
    const dt1 = gov.sampleAgt0(hw.bus(), true);
    try std.testing.expect(dt1 >= 29 and dt1 <= 31);

    gov.resetDutyWindow();
    try std.testing.expectEqual(@as(?u8, null), gov.cpu0ActivePct());
}

test "sleepUnusedRails force-gates idle rails even under performance profile" {
    var gov = PowerGovernor.init();
    gov.setProfile(.performance);
    gov.current_rails = RailMask.all;

    const act: ActivitySnapshot = .{
        .epd_refresh_active = false,
        .camera_active = false,
        .audio_playing = false,
        .dap_idle = true,
        .wifi_enabled = true,
        .wifi_idle_s = 10,
        .bt_enabled = true,
        .bt_idle_s = 10,
        .sd_present = true,
        .sd_mounted = true,
    };
    const perf_normal = gov.computeDesiredRails(act);
    try std.testing.expect(perf_normal.desired_rails.camera);
    try std.testing.expect(perf_normal.desired_rails.wifi_c6);

    const forced = gov.sleepUnusedRails(act);
    try std.testing.expect(!forced.desired_rails.camera);
    try std.testing.expect(!forced.desired_rails.epd_hv);
    try std.testing.expect(!forced.desired_rails.audio_dig);
    try std.testing.expect(!forced.desired_rails.audio_amp);
    try std.testing.expect(!forced.desired_rails.wifi_c6);
    try std.testing.expect(!forced.desired_rails.bt_1058);
    try std.testing.expect(forced.desired_rails.sd_card);
    try std.testing.expectEqual(forced.desired_rails.toU16(), gov.current_rails.toU16());
}

test "BQ25798 80% longevity charge voltage encoding matches parts/bq25798.zig register 0x01..0x02" {
    var gov = PowerGovernor.init();
    try std.testing.expectEqual(@as(u16, 8400), gov.chargeVoltageMv());
    try std.testing.expectEqualSlices(u8, &.{ 0x03, 0x48 }, &encodeBq25798Vreg(8400));
    try std.testing.expectEqual(@as(u16, 8400), decodeBq25798Vreg(.{ 0x03, 0x48 }));

    gov.setProfile(.ultra_battery);
    try std.testing.expect(gov.charge_limit_80_pct);
    try std.testing.expectEqual(@as(u16, 8200), gov.chargeVoltageMv());
    try std.testing.expectEqualSlices(u8, &.{ 0x03, 0x34 }, &encodeBq25798Vreg(8200));
    try std.testing.expectEqual(@as(u16, 8200), decodeBq25798Vreg(.{ 0x03, 0x34 }));

    const i2cw = gov.formatBq25798I2cwPayload();
    try std.testing.expectEqualSlices(u8, &.{ bq25798_reg_vreg, 0x03, 0x34 }, &i2cw);

    // Out-of-range voltages clamp safely to 2S pack bounds (6000..8400 mV).
    try std.testing.expectEqual(@as(u16, 6000), decodeBq25798Vreg(encodeBq25798Vreg(4200)));
    try std.testing.expectEqual(@as(u16, 8400), decodeBq25798Vreg(encodeBq25798Vreg(9000)));
}

test "computeDesiredRails and applyRailActions gate CEU, EPD HV, audio, GPT10, and idle ultra radios" {
    var gov = PowerGovernor.init();
    gov.current_rails = RailMask.all;

    // Balanced idle reading: EPD refresh done, frontlight off, camera off, audio stopped & DAP idle.
    const idle_act: ActivitySnapshot = .{
        .epd_refresh_active = false,
        .frontlight_cool_permille = 0,
        .frontlight_warm_permille = 0,
        .camera_active = false,
        .audio_playing = false,
        .dap_idle = true,
        .wifi_enabled = true,
        .wifi_idle_s = 90,
        .bt_enabled = true,
        .bt_idle_s = 90,
        .sd_present = true,
        .sd_mounted = true,
        .user_idle_ms = 100,
    };
    const bal_actions = gov.computeDesiredRails(idle_act);
    try std.testing.expect(!bal_actions.desired_rails.epd_hv);
    try std.testing.expect(!bal_actions.desired_rails.camera);
    try std.testing.expect(!bal_actions.desired_rails.audio_dig);
    try std.testing.expect(!bal_actions.desired_rails.audio_amp);
    try std.testing.expect(!bal_actions.desired_rails.xu316);
    try std.testing.expect(!bal_actions.desired_rails.frontlight);
    try std.testing.expect(bal_actions.desired_rails.wifi_c6); // balanced does not auto-sleep radios
    try std.testing.expect(bal_actions.desired_rails.bt_1058);
    try std.testing.expect(bal_actions.desired_rails.sd_card);
    try std.testing.expect(bal_actions.mstp.stop_ceu);
    try std.testing.expect(bal_actions.mstp.stop_gpt10);
    try std.testing.expect(!bal_actions.mstp.stop_sci0);
    try std.testing.expect(bal_actions.recommend_wfi);

    // Ultra battery caps frontlight to 400/1000 and sleeps idle Wi-Fi & BT > 60s.
    gov.setProfile(.ultra_battery);
    var ultra_act = idle_act;
    ultra_act.frontlight_cool_permille = 800;
    ultra_act.frontlight_warm_permille = 600;
    const ultra_actions = gov.computeDesiredRails(ultra_act);
    try std.testing.expectEqual(@as(u16, 400), ultra_actions.effective_cool_permille);
    try std.testing.expectEqual(@as(u16, 400), ultra_actions.effective_warm_permille);
    try std.testing.expect(ultra_actions.desired_rails.frontlight);
    try std.testing.expect(!ultra_actions.mstp.stop_gpt10);
    try std.testing.expect(ultra_actions.sleep_wifi_radio);
    try std.testing.expect(ultra_actions.sleep_bt_radio);
    try std.testing.expect(!ultra_actions.desired_rails.wifi_c6);
    try std.testing.expect(!ultra_actions.desired_rails.bt_1058);
    try std.testing.expect(ultra_actions.mstp.stop_sci0);
    try std.testing.expect(ultra_actions.mstp.stop_sci5);

    // Apply actions to MMIO and verify MSTPCRB/C/E bits and RailMask.readFromHardware.
    var hw: FakeGovernorMmio = .{ .gpt10_ccra = 400 };
    gov.applyRailActions(hw.bus(), ultra_actions);
    try std.testing.expect((hw.mstp[1] & mstp_regs.sci0_bit) != 0);
    try std.testing.expect((hw.mstp[1] & mstp_regs.sci5_bit) != 0);
    try std.testing.expect((hw.mstp[2] & mstp_regs.ceu_bit) != 0);
    try std.testing.expect((hw.mstp[4] & mstp_regs.gpt10_bit) == 0);
    const live_mask = RailMask.readFromHardware(hw.bus());
    try std.testing.expect(live_mask.frontlight);
    try std.testing.expect(!live_mask.camera);
    try std.testing.expect(!live_mask.wifi_c6);
}

test "Hall cover (P412) and power button (P303) sleep/wake FSM handles standby, deep standby, and audio guard" {
    var gov = PowerGovernor.init();

    // Verify active-low hardware wake pin reading from MMIO.
    var hw: FakeGovernorMmio = .{};
    hw.setInputPin(gpio.buttons.cover_int_n, true); // open (active-low high)
    hw.setInputPin(gpio.buttons.power_button_n, true); // released
    try std.testing.expect(!readWakePins(hw.bus()).cover_closed);
    try std.testing.expect(!readWakePins(hw.bus()).power_button_pressed);
    hw.setInputPin(gpio.buttons.cover_int_n, false); // closed
    try std.testing.expect(readWakePins(hw.bus()).cover_closed);

    // 1. Cover close -> enter_standby, then 20m -> enter_deep_standby, then cover open -> wake.
    try std.testing.expectEqual(SleepAction.enter_standby, gov.stepSleepFsm(.{ .cover_closed = true }));
    try std.testing.expectEqual(SleepState.standby, gov.sleep_state);
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .cover_closed = true, .dt_ms = 600_000 }));
    try std.testing.expectEqual(SleepAction.enter_deep_standby, gov.stepSleepFsm(.{ .cover_closed = true, .dt_ms = 600_000 }));
    try std.testing.expectEqual(SleepState.deep_standby, gov.sleep_state);
    try std.testing.expect(!wakeMaskForAction(.enter_deep_standby).touch);
    try std.testing.expectEqual(SleepAction.wake, gov.stepSleepFsm(.{ .cover_closed = false }));
    try std.testing.expectEqual(SleepState.awake, gov.sleep_state);

    // 2. While audio is playing, closing cover enters WFI instead of cutting audio in standby.
    try std.testing.expectEqual(SleepAction.enter_wfi, gov.stepSleepFsm(.{ .cover_closed = true, .audio_playing = true }));
    try std.testing.expectEqual(SleepState.wfi_idle, gov.sleep_state);
    try std.testing.expectEqual(SleepAction.wake, gov.stepSleepFsm(.{ .cover_closed = false, .user_activity = true }));

    // 3. Long power button press while awake enters deep standby directly; short press wakes.
    try std.testing.expectEqual(
        SleepAction.enter_deep_standby,
        gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 1600 }),
    );
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = false }));
    try std.testing.expectEqual(SleepAction.wake, gov.stepSleepFsm(.{ .power_button_pressed = true }));
    try std.testing.expectEqual(SleepState.awake, gov.sleep_state);
}

test "PowerGovernor.applyRailActionsAt enforces Rev 1.1 anti-back-powering, PERIPH_5V_EN, C367 500ms, and EPD_PWRGOOD" {
    var gov = PowerGovernor.init();
    var hw: FakeGovernorMmio = .{};

    // Enable camera at t=1000 -> asserts PERIPH_5V_EN then CAM_PWR_EN; settled after 215 ms.
    gov.current_rails = .{};
    const cam_en = gov.computeDesiredRails(.{ .camera_active = true });
    gov.applyRailActionsAt(hw.bus(), cam_en, 1000);
    try std.testing.expect(gov.current_rails.camera);
    try std.testing.expect(!gov.isCameraSettled(1200));
    try std.testing.expect(gov.isCameraSettled(1215));
    try std.testing.expect((hw.ports_out[gpio.power.periph_5v_en.port.bank] & (@as(u16, 1) << gpio.power.periph_5v_en.port.pin)) != 0);
    try std.testing.expect((hw.ports_out[gpio.camera.pwr_en.port.bank] & (@as(u16, 1) << gpio.camera.pwr_en.port.pin)) != 0);

    // Disable camera at t=1300, then re-enable at t=1500 (< 500 ms C367 holdoff) -> blocked until t=1800.
    const cam_dis = gov.computeDesiredRails(.{ .camera_active = false });
    gov.applyRailActionsAt(hw.bus(), cam_dis, 1300);
    try std.testing.expect(!gov.current_rails.camera);
    const cam_re_early = gov.computeDesiredRails(.{ .camera_active = true });
    gov.applyRailActionsAt(hw.bus(), cam_re_early, 1500);
    try std.testing.expect(!gov.current_rails.camera);
    gov.applyRailActionsAt(hw.bus(), cam_re_early, 1800);
    try std.testing.expect(gov.current_rails.camera);

    // EPD enable without EPD_PWRGOOD keeps EPD_VCOM_CTRL LOW; with EPD_PWRGOOD HIGH enables VCOM_CTRL.
    const epd_en = gov.computeDesiredRails(.{ .epd_refresh_active = true });
    gov.applyRailActionsAt(hw.bus(), epd_en, 2000);
    try std.testing.expect((hw.ports_out[gpio.epd.vcom_ctrl.port.bank] & (@as(u16, 1) << gpio.epd.vcom_ctrl.port.pin)) == 0);
    hw.setInputPin(gpio.epd.pwrgood, true);
    gov.current_rails.epd_hv = false;
    gov.applyRailActionsAt(hw.bus(), gov.computeDesiredRails(.{ .epd_refresh_active = true }), 2010);
    try std.testing.expect((hw.ports_out[gpio.epd.vcom_ctrl.port.bank] & (@as(u16, 1) << gpio.epd.vcom_ctrl.port.pin)) != 0);

    // Dropping EPD clears VCOM_CTRL, PWRUP, WAKEUP; dropping audio clears MUTE_RELAY_N & XU_CLK_SEL.
    hw.ports_out[gpio.audio.mute_relay_n.port.bank] |= (@as(u16, 1) << gpio.audio.mute_relay_n.port.pin);
    hw.ports_out[gpio.audio.xu_clk_sel.port.bank] |= (@as(u16, 1) << gpio.audio.xu_clk_sel.port.pin);
    gov.current_rails.epd_hv = true;
    gov.current_rails.audio_amp = true;
    gov.current_rails.audio_dig = true;
    gov.current_rails.xu316 = true;
    const drop_all = gov.sleepUnusedRails(.{ .dap_idle = true });
    gov.applyRailActionsAt(hw.bus(), drop_all, 2100);
    try std.testing.expect((hw.ports_out[gpio.epd.vcom_ctrl.port.bank] & (@as(u16, 1) << gpio.epd.vcom_ctrl.port.pin)) == 0);
    try std.testing.expect((hw.ports_out[gpio.epd.wakeup.port.bank] & (@as(u16, 1) << gpio.epd.wakeup.port.pin)) == 0);
    try std.testing.expect((hw.ports_out[gpio.audio.mute_relay_n.port.bank] & (@as(u16, 1) << gpio.audio.mute_relay_n.port.pin)) == 0);
    try std.testing.expect((hw.ports_out[gpio.audio.xu_clk_sel.port.bank] & (@as(u16, 1) << gpio.audio.xu_clk_sel.port.pin)) == 0);
}

test "applyRailActionsAt keeps Portable playback unmuted under disable_audio_desk_hv while preserving Desktop HV pop-free mute" {
    const pinHigh = struct {
        fn check(hw: *const FakeGovernorMmio, sig: gpio.Signal) bool {
            return (hw.ports_out[sig.port.bank] & (@as(u16, 1) << sig.port.pin)) != 0;
        }
        fn set(hw: *FakeGovernorMmio, sig: gpio.Signal, high: bool) void {
            const bit: u16 = @as(u16, 1) << sig.port.pin;
            if (high) {
                hw.ports_out[sig.port.bank] |= bit;
            } else {
                hw.ports_out[sig.port.bank] &= ~bit;
            }
        }
    };

    var gov = PowerGovernor.init();
    var hw: FakeGovernorMmio = .{};

    // 1. Steady-state Portable playback: audio rails & MUTE_RELAY_N HIGH, DESK_EN & HP_RAIL_SEL LOW.
    pinHigh.set(&hw, gpio.audio.mute_relay_n, true);
    pinHigh.set(&hw, gpio.audio.aux_en, true);
    pinHigh.set(&hw, gpio.audio.dig_en, true);
    pinHigh.set(&hw, gpio.audio.xu_core_en, true);
    pinHigh.set(&hw, gpio.audio.xu_clk_sel, true);
    pinHigh.set(&hw, gpio.camera.pwr_en, true);
    gov.current_rails = RailMask.readFromHardware(hw.bus());

    const portable_act: ActivitySnapshot = .{
        .audio_playing = true,
        .dap_idle = false,
        .audio_desktop_hv_requested = false,
    };
    const port_actions = gov.sleepUnusedRails(portable_act);
    try std.testing.expect(port_actions.disable_audio_desk_hv);
    try std.testing.expect(port_actions.desired_rails.audio_amp);
    try std.testing.expect(port_actions.desired_rails.audio_dig);
    try std.testing.expect(port_actions.desired_rails.xu316);
    gov.applyRailActionsAt(hw.bus(), port_actions, 100);

    try std.testing.expect(pinHigh.check(&hw, gpio.audio.mute_relay_n));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.desk_en));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.hp_rail_sel));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.aux_en));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.dig_en));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.xu_core_en));
    try std.testing.expect(!pinHigh.check(&hw, gpio.camera.pwr_en));

    // 2. Active Desktop HV playback: DESK_EN, HP_RAIL_SEL, and MUTE_RELAY_N all stay HIGH.
    pinHigh.set(&hw, gpio.audio.desk_en, true);
    pinHigh.set(&hw, gpio.audio.hp_rail_sel, true);
    gov.current_rails = RailMask.readFromHardware(hw.bus());
    const desk_actions = gov.sleepUnusedRails(.{
        .audio_playing = true,
        .dap_idle = false,
        .audio_desktop_hv_requested = true,
    });
    try std.testing.expect(!desk_actions.disable_audio_desk_hv);
    gov.applyRailActionsAt(hw.bus(), desk_actions, 200);
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.mute_relay_n));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.desk_en));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.hp_rail_sel));

    // 3. Desktop HV -> Portable transition (thermal foldback / mode switch):
    //    must assert MUTE_RELAY_N=0 BEFORE dropping DESK_EN/HP_RAIL_SEL, without tearing down Portable rails.
    hw.write_count = 0;
    gov.current_rails = RailMask.readFromHardware(hw.bus());
    const foldback_actions = gov.computeDesiredRails(portable_act);
    try std.testing.expect(foldback_actions.disable_audio_desk_hv);
    gov.applyRailActionsAt(hw.bus(), foldback_actions, 300);
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.mute_relay_n));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.desk_en));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.hp_rail_sel));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.aux_en));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.dig_en));
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.xu_clk_sel));

    // Verify MUTE_RELAY_N PORR write preceded DESK_EN PORR write for pop-free transition.
    const mute_pcntr3 = hal_mmio.port_io.pcntr3Addr(gpio.audio.mute_relay_n.port.bank);
    const desk_pcntr3 = hal_mmio.port_io.pcntr3Addr(gpio.audio.desk_en.port.bank);
    const mute_porr: u32 = @as(u32, 1) << (@as(u5, gpio.audio.mute_relay_n.port.pin) + 16);
    const desk_porr: u32 = @as(u32, 1) << (@as(u5, gpio.audio.desk_en.port.pin) + 16);
    var mute_idx: ?usize = null;
    var desk_idx: ?usize = null;
    for (0..hw.write_count) |i| {
        if (mute_idx == null and hw.write_order[i] == mute_pcntr3 and hw.write_vals[i] == mute_porr) mute_idx = i;
        if (desk_idx == null and hw.write_order[i] == desk_pcntr3 and hw.write_vals[i] == desk_porr) desk_idx = i;
    }
    try std.testing.expect(mute_idx != null and desk_idx != null and mute_idx.? < desk_idx.?);

    // Once DAP unmutes on Portable, subsequent governor passes keep MUTE_RELAY_N HIGH.
    pinHigh.set(&hw, gpio.audio.mute_relay_n, true);
    gov.current_rails = RailMask.readFromHardware(hw.bus());
    gov.applyRailActionsAt(hw.bus(), gov.computeDesiredRails(portable_act), 350);
    try std.testing.expect(pinHigh.check(&hw, gpio.audio.mute_relay_n));

    // 4. Full playback stop / shutdown from Portable still asserts MUTE_RELAY_N=0 and clears audio bus pins.
    gov.current_rails = RailMask.readFromHardware(hw.bus());
    const stop_actions = gov.sleepUnusedRails(.{ .audio_playing = false, .dap_idle = true });
    gov.applyRailActionsAt(hw.bus(), stop_actions, 400);
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.mute_relay_n));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.xu_clk_sel));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.aux_en));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.dig_en));
    try std.testing.expect(!pinHigh.check(&hw, gpio.audio.xu_core_en));
}

test "DEVICE.JSN power encodeState/decodeState round-trips cleanly and rejects invalid JSON" {
    var gov = PowerGovernor.init();
    gov.setProfile(.ultra_battery);
    gov.custom_sleep_timeout_s = 90;
    gov.recordWfiSleepMs(45_678);
    gov.sleep_entry_count = 7;

    var buf: [encoded_state_size]u8 = undefined;
    const enc = try gov.encodeState(&buf);
    try std.testing.expectEqual(@as(u8, '{'), enc[0]);

    const decoded = try PowerGovernor.decodeState(enc);
    try std.testing.expectEqual(PowerProfile.ultra_battery, decoded.profile);
    try std.testing.expect(decoded.charge_limit_80_pct);
    try std.testing.expectEqual(@as(u16, 90), decoded.custom_sleep_timeout_s);
    try std.testing.expectEqual(@as(u64, 45_678), decoded.lifetime_wfi_ms);
    try std.testing.expectEqual(@as(u32, 7), decoded.sleep_entry_count);

    var restored = PowerGovernor.init();
    restored.applyPersistedState(decoded);
    try std.testing.expectEqual(PowerProfile.ultra_battery, restored.profile);
    try std.testing.expectEqual(@as(u16, 8200), restored.chargeVoltageMv());

    try std.testing.expectError(error.InvalidJson, PowerGovernor.decodeState(enc[0 .. enc.len - 1]));
    try std.testing.expectError(error.InvalidJson, PowerGovernor.decodeState("{\"version\":1}"));
    try std.testing.expectError(error.UnsupportedVersion, PowerGovernor.decodeState("{\"version\":9}"));
    try std.testing.expectError(error.InvalidProfile, PowerGovernor.decodeState("{\"version\":1,\"power\":{\"profile\":7,\"limit_80\":false,\"hall\":true,\"sleep_s\":0,\"deep_s\":0,\"fl_cap\":0,\"wfi_ms\":0,\"sleeps\":0}}"));
    try std.testing.expectError(error.BufferTooSmall, gov.encodeState(buf[0..16]));
}

const FakeGovernorMmio = struct {
    ports_out: [16]u16 = @splat(0),
    ports_in: [16]u16 = @splat(0),
    mstp: [5]u32 = .{ 0, 0, 0, 0, 0 },
    agt0: u16 = 32_767,
    gpt10_ccra: u32 = 0,
    gpt10_ccrb: u32 = 0,
    write_order: [32]usize = @splat(0),
    write_vals: [32]u32 = @splat(0),
    write_count: usize = 0,

    fn bus(self: *FakeGovernorMmio) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = noop,
        };
    }

    fn setInputPin(self: *FakeGovernorMmio, sig: gpio.Signal, high: bool) void {
        const bit: u16 = @as(u16, 1) << sig.port.pin;
        if (high) {
            self.ports_in[sig.port.bank] |= bit;
        } else {
            self.ports_in[sig.port.bank] &= ~bit;
        }
    }

    fn r8(_: *anyopaque, _: usize) u8 {
        return 0;
    }
    fn w8(_: *anyopaque, _: usize, _: u8) void {}
    fn r16(ptr: *anyopaque, addr: usize) u16 {
        const self: *FakeGovernorMmio = @ptrCast(@alignCast(ptr));
        if (addr == hal_mmio.timers.agt_base_addr + hal_mmio.timers.off_agt) return self.agt0;
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn noop(_: *anyopaque) void {}

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *FakeGovernorMmio = @ptrCast(@alignCast(ptr));
        if (addr >= power_modes.mstp_base and addr < power_modes.mstp_base + 20) {
            return self.mstp[(addr - power_modes.mstp_base) / 4];
        }
        const gpt10 = hal_mmio.timers.gpt_base_addr + 10 * hal_mmio.timers.gpt_stride;
        if (addr == gpt10 + hal_mmio.timers.off_gtccra) return self.gpt10_ccra;
        if (addr == gpt10 + hal_mmio.timers.off_gtccrb) return self.gpt10_ccrb;
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            const bank = rel / hal_mmio.port_io.port_stride;
            const off = rel % hal_mmio.port_io.port_stride;
            if (off == hal_mmio.port_io.off_pcntr2) return self.ports_in[bank] | self.ports_out[bank];
        }
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *FakeGovernorMmio = @ptrCast(@alignCast(ptr));
        if (self.write_count < self.write_order.len) {
            self.write_order[self.write_count] = addr;
            self.write_vals[self.write_count] = val;
            self.write_count += 1;
        }
        if (addr >= power_modes.mstp_base and addr < power_modes.mstp_base + 20) {
            self.mstp[(addr - power_modes.mstp_base) / 4] = val;
            return;
        }
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * hal_mmio.port_io.port_stride) {
            const rel = addr - hal_mmio.port_io.port0_base;
            const bank = rel / hal_mmio.port_io.port_stride;
            const off = rel % hal_mmio.port_io.port_stride;
            if (off == hal_mmio.port_io.off_pcntr3) {
                const posr: u16 = @truncate(val & 0xFFFF);
                const porr: u16 = @truncate(val >> 16);
                self.ports_out[bank] = (self.ports_out[bank] | posr) & ~porr;
            }
        }
    }
};

test "power button multi-tick 1500ms long-press reaches Deep Standby, short release enters Standby, and USB-DAC blocks sleep" {
    var gov = PowerGovernor.init();

    // Multi-tick hold: press at hold_ms=0 must NOT immediately enter standby.
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 0 }));
    try std.testing.expectEqual(SleepState.awake, gov.sleep_state);
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 800 }));
    try std.testing.expectEqual(SleepAction.enter_deep_standby, gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 1500 }));
    try std.testing.expectEqual(SleepState.deep_standby, gov.sleep_state);

    // Releasing after deep standby entry does not wake; next press wakes; releasing after wake does not re-sleep.
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = false }));
    try std.testing.expectEqual(SleepAction.wake, gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 0 }));
    try std.testing.expectEqual(SleepState.awake, gov.sleep_state);
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = false }));
    try std.testing.expectEqual(SleepState.awake, gov.sleep_state);

    // Short press -> release while awake enters Software Standby.
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 0 }));
    try std.testing.expectEqual(SleepAction.enter_standby, gov.stepSleepFsm(.{ .power_button_pressed = false }));
    try std.testing.expectEqual(SleepState.standby, gov.sleep_state);
    try std.testing.expectEqual(SleepAction.wake, gov.stepSleepFsm(.{ .power_button_pressed = true }));
    _ = gov.stepSleepFsm(.{ .power_button_pressed = false });

    // USB-DAC active prevents standby & deep standby (falls back to WFI on cover close / short press).
    try std.testing.expectEqual(SleepAction.none, gov.stepSleepFsm(.{ .power_button_pressed = true, .power_button_hold_ms = 1600, .usb_dac_active = true }));
    try std.testing.expectEqual(SleepAction.enter_wfi, gov.stepSleepFsm(.{ .power_button_pressed = false, .usb_dac_active = true }));
    try std.testing.expectEqual(SleepState.wfi_idle, gov.sleep_state);
}
