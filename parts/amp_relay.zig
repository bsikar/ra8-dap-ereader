//! 6x Omron `G6K-2F-Y` (`K400..K405`) + Hybrid Headphone Amplifier Safety Monitor.
//!
//! Models the Rev 1.1 audio output relay matrix (`K400`/`K401` anti-pop mute,
//! `K402`/`K403` desktop/IEM stage select, `K404`/`K405` 3.5mm/4.4mm jack route),
//! rail interlock, gain/source mux, jack detect, and passive moisture ADC matrix:
//! - Portable/IEM stage: `OPA1622` on +/-5V0_AUDIO (`AUDIO_AUX_EN`, PG on `AUDIO_AUX_PG` PC14).
//! - Desktop Balanced stage: `2x OPA1656 + 8x BUF634A` on `LT8582` (+/-8.5 V
//!   low-Z or +/-12.0 V high-Z via `AUDIO_HP_RAIL_SEL`), enabled by
//!   `AUDIO_DESK_EN` and hardware-interlocked by `AUDIO_OUT_SEL = 4.4mm`,
//!   `AUDIO_FAULT_N` (`P008`), `TMP1075` `AUDIO_THERM_ALERT_N` (`P805`/IRQ30), and `MAIN_PWR_EN`.
//! - Relays `K404`/`K405` controlled by `AUDIO_OUT_SEL` (`PC15`) | `AUDIO_DESK_ACTIVE`,
//!   anti-pop mute relays `K400`/`K401` controlled by `AUDIO_MUTE_RELAY_N` (`P600`) & `AUDIO_FAULT_N`,
//!   stage relays `K402`/`K403` controlled by `AUDIO_DESK_ACTIVE`,
//!   gain stage controlled by `AUDIO_GAIN_SEL` (`P606`), and
//!   digital I2S source mux (`U408`/`U409` `SN74CB3Q3253PWR`) controlled by
//!   `AUDIO_SRC_SEL0/1` (`P304`/`P305`): `00=XU316`, `01=FSC-BT1058`, `10=RA8P1 SSIE1`, `11=MUTE/GND`.
//! - Passive jack moisture ADC millivolt outputs (`AN003` / `AN007`: dry-empty
//!   `0..300 mV` via NC jack shunt to GND, dry-plugged `3300 mV`, wet `500..2800 mV`)
//!   and jack detect inputs (`HP_JACK_DET_35_N` P009, `HP_JACK_DET_44_N` P010).
const std = @import("std");

pub const max_faults: usize = 16;
pub const adc_vref_mv: u16 = 3300;
/// Rev 1.1 dry-empty passive moisture sense voltage:
/// J401 (3.5mm NC tip switch via R537=10k / muted R504=100R) reads 0..300 mV;
/// J402 (4.4mm NC break switch B-TC to GND) reads 0 mV.
pub const dry_empty_mv: u16 = 0;
pub const dry_empty_35_mv: u16 = 300;
pub const dry_empty_44_mv: u16 = 0;
pub const dry_empty_max_mv: u16 = 300;
/// Rev 1.1 dry-plugged passive moisture sense voltage (NC switch opens, 100k PU to +3V3_MCU).
pub const dry_plug_mv: u16 = 3300;
pub const wet_min_mv: u16 = 500;
pub const wet_max_mv: u16 = 2800;

pub const OutputRoute = enum(u8) {
    se_3_5mm = 0,
    bal_4_4mm = 1,

    pub fn label(self: OutputRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm_se",
            .bal_4_4mm => "4.4mm_bal",
        };
    }
};

pub const HpRailLevel = enum(u8) {
    low_z_8v5 = 0,
    high_z_12v = 1,
};

pub const GainStage = enum(u1) {
    low_gain = 0,
    high_gain = 1,

    pub fn label(self: GainStage) []const u8 {
        return switch (self) {
            .low_gain => "low",
            .high_gain => "high",
        };
    }
};

/// `U408`/`U409` (`SN74CB3Q3253PWR`, `S1=P305`, `S0=P304`) digital I2S mux truth table:
/// `00=XU316`, `01=FSC-BT1058`, `10=RA8P1 SSIE1`, `11=MUTE/GND` (default via `R426.5/.6` PU).
pub const AudioSource = enum(u2) {
    xu316_usb = 0,
    bt_fsc = 1,
    mcu_ssie = 2,
    mute_gnd = 3,

    pub fn fromPins(src_sel0: bool, src_sel1: bool) AudioSource {
        const bits: u2 = (@as(u2, @intFromBool(src_sel1)) << 1) | @as(u2, @intFromBool(src_sel0));
        return @fromBackingInt(@intCast(bits));
    }

    pub fn label(self: AudioSource) []const u8 {
        return switch (self) {
            .xu316_usb => "xu316_usb",
            .bt_fsc => "bt_fsc",
            .mcu_ssie => "mcu_ssie",
            .mute_gnd => "mute_gnd",
        };
    }
};

pub const AmpMode = enum(u8) {
    off = 0,
    portable_5v = 1,
    desktop_8v5 = 2,
    desktop_12v = 3,

    pub fn label(self: AmpMode) []const u8 {
        return switch (self) {
            .off => "off",
            .portable_5v => "portable_5v",
            .desktop_8v5 => "desktop_8v5",
            .desktop_12v => "desktop_12v",
        };
    }

    pub fn railMilliVolts(self: AmpMode) u16 {
        return switch (self) {
            .off => 0,
            .portable_5v => 5000,
            .desktop_8v5 => 8500,
            .desktop_12v => 12000,
        };
    }
};

pub const FaultKind = enum {
    relay_hot_switch,
    hv_on_se_violation,
    rail_hot_switch,
    thermal_lockout_violation,
    audio_fault_lockout,
    wet_jack_energize,
    battery_discharge_cap_exceeded,

    pub fn code(self: FaultKind) []const u8 {
        return switch (self) {
            .relay_hot_switch => "RELAY_HOT_SWITCH",
            .hv_on_se_violation => "HV_ON_SE_VIOLATION",
            .rail_hot_switch => "RAIL_HOT_SWITCH",
            .thermal_lockout_violation => "THERMAL_LOCKOUT_VIOLATION",
            .audio_fault_lockout => "AUDIO_FAULT_LOCKOUT",
            .wet_jack_energize => "WET_JACK_ENERGIZE",
            .battery_discharge_cap_exceeded => "BATT_OVERCURRENT_CAP",
        };
    }

    pub fn message(self: FaultKind) []const u8 {
        return switch (self) {
            .relay_hot_switch => "Omron K404/K405 switched while output unmuted or HV rail energized",
            .hv_on_se_violation => "Desktop HV (+/-8.5V/+/-12V) requested while 3.5mm SE jack selected (blocked by U458)",
            .rail_hot_switch => "LT8582 +/-8.5V/+/-12V rail selector toggled while AUDIO_DESK_EN energized",
            .thermal_lockout_violation => "AUDIO_DESK_EN asserted while TMP1075 AUDIO_THERM_ALERT_N is active (Safety #4)",
            .audio_fault_lockout => "Amp rail requested while AUDIO_FAULT_N DC/OCP latch is active",
            .wet_jack_energize => "Headphone output unmuted while moisture ADC detected wet jack",
            .battery_discharge_cap_exceeded => "Desktop balanced battery discharge exceeded 3.0 A J201 continuous limit",
        };
    }
};

pub const SafetyFault = struct {
    kind: FaultKind,
    timestamp_ns: u64 = 0,
};

pub const PinState = struct {
    main_pwr_en: bool = true,
    audio_aux_en: bool = false,
    audio_desk_en: bool = false,
    audio_hp_rail_sel: HpRailLevel = .low_z_8v5,
    audio_out_sel: OutputRoute = .se_3_5mm,
    /// `AUDIO_GAIN_SEL` (`P606`): low_gain (IEM) vs high_gain.
    audio_gain_sel: GainStage = .low_gain,
    /// `AUDIO_SRC_SEL0` (`P304`) and `AUDIO_SRC_SEL1` (`P305`) digital source mux.
    /// Hardware `R426.5/.6` 100k pull-ups default to `11` (`mute_gnd`).
    audio_src_sel0: bool = true,
    audio_src_sel1: bool = true,
    /// Optional fault injection flag simulating +/-5V0 audio LDO PG drop.
    audio_aux_pg_fault: bool = false,
    /// `AUDIO_MUTE_RELAY_N`: false = muted/safe, true = unmuted/live.
    audio_mute_relay_n: bool = false,
    /// Active-low `AUDIO_THERM_ALERT_N`: false = thermal alert active.
    audio_therm_alert_n: bool = true,
    /// Active-low `AUDIO_FAULT_N`: false = DC/OCP fault active.
    audio_fault_n: bool = true,
    /// Passive jack moisture ADC readings (0..300 mV dry empty, 500..2800 mV wet, 3300 mV dry plug).
    jack35_moist_mv: u16 = dry_empty_35_mv,
    jack44_moist_mv: u16 = dry_empty_44_mv,
    /// Active-low jack detect pins (false = plug inserted).
    hp_jack_det_35_n: bool = true,
    hp_jack_det_44_n: bool = true,
    /// True when battery discharge exceeds J201 3.0 A continuous limit without PD.
    battery_overcurrent: bool = false,
};

pub const Telemetry = struct {
    mode: AmpMode,
    route: OutputRoute,
    gain: GainStage,
    source: AudioSource,
    aux_pg: bool,
    unmuted: bool,
    se_35_inserted: bool,
    bal_44_inserted: bool,
    moisture_35_mv: u32,
    moisture_44_mv: u32,
    jack35_wet: bool,
    jack44_wet: bool,
    relays_safe: bool,
    relay_switch_count: u32,
    fault_count: usize,
};

pub const AmpRelayMonitor = struct {
    pins: PinState = .{},
    relay_switch_count: u32 = 0,
    faults: [max_faults]SafetyFault = undefined,
    fault_count: usize = 0,

    pub fn isJackWet(moist_mv: u16) bool {
        return moist_mv >= wet_min_mv and moist_mv <= wet_max_mv;
    }

    /// `AUDIO_AUX_PG` (`PC14`): wired-OR open-drain PG from `U420.5` (+5V0_AUDIO)
    /// and `U421.10` (-5V0_AUDIO). High when `MAIN_PWR_EN` and `AUDIO_AUX_EN` are
    /// active with no LDO PG fault; independent of `AUDIO_FAULT_N` (`P008`).
    pub fn audioAuxPgPin(self: *const AmpRelayMonitor) bool {
        return self.pins.main_pwr_en and
            self.pins.audio_aux_en and
            !self.pins.audio_aux_pg_fault;
    }

    pub fn gainStage(self: *const AmpRelayMonitor) GainStage {
        return self.pins.audio_gain_sel;
    }

    pub fn activeSource(self: *const AmpRelayMonitor) AudioSource {
        return AudioSource.fromPins(self.pins.audio_src_sel0, self.pins.audio_src_sel1);
    }

    pub fn setGainAndSource(self: *AmpRelayMonitor, high_gain: bool, src_sel0: bool, src_sel1: bool) void {
        self.pins.audio_gain_sel = if (high_gain) .high_gain else .low_gain;
        self.pins.audio_src_sel0 = src_sel0;
        self.pins.audio_src_sel1 = src_sel1;
    }

    /// Updates active-low `HP_JACK_DET_35_N` (`P009`) and `HP_JACK_DET_44_N` (`P010`).
    /// For dry jacks, an empty jack shunts `DET*_RAW` to GND (`0..300 mV`), and
    /// inserting a plug opens the NC switch so the 100k pull-up raises the line
    /// to `3300 mV` (`dry_plug_mv`). Active wet moisture readings (`500..2800 mV`)
    /// are preserved so moisture protection cannot be masked by plug insertion.
    pub fn setJacks(self: *AmpRelayMonitor, se_35: bool, bal_44: bool) void {
        self.pins.hp_jack_det_35_n = !se_35;
        self.pins.hp_jack_det_44_n = !bal_44;
        if (!isJackWet(self.pins.jack35_moist_mv)) {
            self.pins.jack35_moist_mv = if (se_35) dry_plug_mv else dry_empty_35_mv;
        }
        if (!isJackWet(self.pins.jack44_moist_mv)) {
            self.pins.jack44_moist_mv = if (bal_44) dry_plug_mv else dry_empty_44_mv;
        }
    }

    pub fn setMoistureMv(self: *AmpRelayMonitor, m35: u16, m44: u16) void {
        self.pins.jack35_moist_mv = @min(m35, adc_vref_mv);
        self.pins.jack44_moist_mv = @min(m44, adc_vref_mv);
    }

    pub fn jack35Inserted(self: *const AmpRelayMonitor) bool {
        return !self.pins.hp_jack_det_35_n;
    }

    pub fn jack44Inserted(self: *const AmpRelayMonitor) bool {
        return !self.pins.hp_jack_det_44_n;
    }

    pub fn jack35DetNPin(self: *const AmpRelayMonitor) bool {
        return self.pins.hp_jack_det_35_n;
    }

    pub fn jack44DetNPin(self: *const AmpRelayMonitor) bool {
        return self.pins.hp_jack_det_44_n;
    }

    /// Millivolt reading for `JACK35_MOIST_ADC` (`AN003`) fed to `TickHost.injectAdcMillivolts`.
    pub fn moisture35Mv(self: *const AmpRelayMonitor) u32 {
        return @min(@as(u32, self.pins.jack35_moist_mv), @as(u32, adc_vref_mv));
    }

    /// Millivolt reading for `JACK44_MOIST_ADC` (`AN007`) fed to `TickHost.injectAdcMillivolts`.
    pub fn moisture44Mv(self: *const AmpRelayMonitor) u32 {
        return @min(@as(u32, self.pins.jack44_moist_mv), @as(u32, adc_vref_mv));
    }

    pub fn effectiveAmpMode(self: *const AmpRelayMonitor) AmpMode {
        if (!self.pins.main_pwr_en or !self.pins.audio_fault_n) return .off;
        if (self.pins.audio_desk_en and
            self.pins.audio_out_sel == .bal_4_4mm and
            self.pins.audio_therm_alert_n)
        {
            return switch (self.pins.audio_hp_rail_sel) {
                .low_z_8v5 => .desktop_8v5,
                .high_z_12v => .desktop_12v,
            };
        }
        if (self.pins.audio_aux_en and !self.pins.audio_aux_pg_fault) return .portable_5v;
        return .off;
    }

    pub fn isSafe(self: *const AmpRelayMonitor) bool {
        return self.fault_count == 0;
    }

    pub fn faultSlice(self: *const AmpRelayMonitor) []const SafetyFault {
        return self.faults[0..self.fault_count];
    }

    pub fn hasFault(self: *const AmpRelayMonitor, kind: FaultKind) bool {
        for (self.faultSlice()) |f| {
            if (f.kind == kind) return true;
        }
        return false;
    }

    pub fn clearFaults(self: *AmpRelayMonitor) void {
        self.fault_count = 0;
    }

    pub fn applyPins(self: *AmpRelayMonitor, next: PinState, timestamp_ns: u64) void {
        const prev = self.pins;
        const prev_hv_live = prev.main_pwr_en and prev.audio_desk_en and
            prev.audio_out_sel == .bal_4_4mm and prev.audio_therm_alert_n and prev.audio_fault_n;

        if (next.audio_out_sel != prev.audio_out_sel) {
            self.relay_switch_count +|= 1;
            if (prev.audio_mute_relay_n or next.audio_mute_relay_n or prev_hv_live or next.audio_desk_en) {
                self.recordFault(.relay_hot_switch, timestamp_ns);
            }
        }

        if (next.audio_desk_en and next.audio_out_sel == .se_3_5mm) {
            self.recordFault(.hv_on_se_violation, timestamp_ns);
        }

        if (next.audio_hp_rail_sel != prev.audio_hp_rail_sel and (prev.audio_desk_en or next.audio_desk_en or prev.audio_mute_relay_n)) {
            self.recordFault(.rail_hot_switch, timestamp_ns);
        }

        if (next.audio_desk_en and !next.audio_therm_alert_n) {
            self.recordFault(.thermal_lockout_violation, timestamp_ns);
        }

        if ((next.audio_aux_en or next.audio_desk_en) and !next.audio_fault_n) {
            self.recordFault(.audio_fault_lockout, timestamp_ns);
        }

        if (next.audio_mute_relay_n) {
            const active_wet = switch (next.audio_out_sel) {
                .se_3_5mm => isJackWet(next.jack35_moist_mv),
                .bal_4_4mm => isJackWet(next.jack44_moist_mv),
            };
            if (active_wet) {
                self.recordFault(.wet_jack_energize, timestamp_ns);
            }
        }

        if (next.audio_desk_en and next.audio_out_sel == .bal_4_4mm and next.battery_overcurrent) {
            self.recordFault(.battery_discharge_cap_exceeded, timestamp_ns);
        }

        self.pins = next;
    }

    pub fn telemetry(self: *const AmpRelayMonitor) Telemetry {
        return .{
            .mode = self.effectiveAmpMode(),
            .route = self.pins.audio_out_sel,
            .gain = self.pins.audio_gain_sel,
            .source = self.activeSource(),
            .aux_pg = self.audioAuxPgPin(),
            .unmuted = self.pins.audio_mute_relay_n,
            .se_35_inserted = self.jack35Inserted(),
            .bal_44_inserted = self.jack44Inserted(),
            .moisture_35_mv = self.moisture35Mv(),
            .moisture_44_mv = self.moisture44Mv(),
            .jack35_wet = isJackWet(self.pins.jack35_moist_mv),
            .jack44_wet = isJackWet(self.pins.jack44_moist_mv),
            .relays_safe = self.isSafe(),
            .relay_switch_count = self.relay_switch_count,
            .fault_count = self.fault_count,
        };
    }

    fn recordFault(self: *AmpRelayMonitor, kind: FaultKind, timestamp_ns: u64) void {
        if (self.hasFault(kind)) return;
        if (self.fault_count < self.faults.len) {
            self.faults[self.fault_count] = .{ .kind = kind, .timestamp_ns = timestamp_ns };
            self.fault_count += 1;
        }
    }
};

test "AmpRelayMonitor permits safe mute-switch-enable sequence and blocks hot-switch and HV-on-SE" {
    var mon = AmpRelayMonitor{};
    var p = mon.pins;

    // 1. Safe startup on 3.5 mm SE portable
    p.audio_aux_en = true;
    p.audio_out_sel = .se_3_5mm;
    p.audio_mute_relay_n = true;
    mon.applyPins(p, 100);
    try std.testing.expect(mon.isSafe());
    try std.testing.expect(mon.audioAuxPgPin());
    try std.testing.expectEqual(AmpMode.portable_5v, mon.effectiveAmpMode());

    // 2. Safe sequence to 4.4 mm balanced desktop (+/-12V): mute -> switch -> set rail -> desk_en -> unmute
    p.audio_mute_relay_n = false;
    mon.applyPins(p, 200);
    p.audio_out_sel = .bal_4_4mm;
    mon.applyPins(p, 300);
    p.audio_hp_rail_sel = .high_z_12v;
    mon.applyPins(p, 400);
    p.audio_desk_en = true;
    mon.applyPins(p, 500);
    p.audio_mute_relay_n = true;
    mon.applyPins(p, 600);
    try std.testing.expect(mon.isSafe());
    try std.testing.expectEqual(AmpMode.desktop_12v, mon.effectiveAmpMode());

    // 3. Unsafe hot-switch back to 3.5 mm SE while unmuted + HV energized -> flags BOTH hot-switch and HV-on-SE
    p.audio_out_sel = .se_3_5mm;
    mon.applyPins(p, 700);
    try std.testing.expect(!mon.isSafe());
    try std.testing.expect(mon.hasFault(.relay_hot_switch));
    try std.testing.expect(mon.hasFault(.hv_on_se_violation));
    try std.testing.expectEqual(AmpMode.portable_5v, mon.effectiveAmpMode());
}

test "AmpRelayMonitor tracks AUDIO_AUX_PG, GAIN_SEL, SRC_SEL0/1, jacks, and moisture ADC millivolts" {
    var mon = AmpRelayMonitor{};
    try std.testing.expect(!mon.audioAuxPgPin());
    // Hardware default: R426 pull-ups select 11=mute_gnd; empty dry jacks shunt to 0..300 mV.
    try std.testing.expectEqual(AudioSource.mute_gnd, mon.activeSource());
    try std.testing.expect(mon.moisture35Mv() <= dry_empty_max_mv);
    try std.testing.expect(mon.moisture44Mv() <= dry_empty_max_mv);
    try std.testing.expect(!mon.jack35Inserted());
    try std.testing.expect(!mon.jack44Inserted());

    // Insert 3.5mm dry plug -> active-low det goes LOW, dry moisture reads 3300 mV.
    mon.setJacks(true, false);
    try std.testing.expect(mon.jack35Inserted());
    try std.testing.expect(!mon.jack35DetNPin());
    try std.testing.expectEqual(@as(u32, 3300), mon.moisture35Mv());
    try std.testing.expectEqual(@as(u32, 0), mon.moisture44Mv());

    // Inject moisture on 4.4mm jack -> preserved even when plug inserted.
    mon.setMoistureMv(3300, 1450);
    mon.setJacks(true, true);
    try std.testing.expectEqual(@as(u32, 1450), mon.moisture44Mv());
    try std.testing.expect(mon.telemetry().jack44_wet);

    // Gain and U408/U409 source mux truth table: 00=XU316, 01=BT, 10=RA8P1 SSIE1, 11=MUTE/GND.
    mon.setGainAndSource(false, false, false);
    try std.testing.expectEqual(GainStage.low_gain, mon.gainStage());
    try std.testing.expectEqual(AudioSource.xu316_usb, mon.activeSource());
    mon.setGainAndSource(true, true, false);
    try std.testing.expectEqual(GainStage.high_gain, mon.gainStage());
    try std.testing.expectEqual(AudioSource.bt_fsc, mon.activeSource());
    mon.setGainAndSource(false, false, true);
    try std.testing.expectEqual(AudioSource.mcu_ssie, mon.activeSource());
    mon.setGainAndSource(false, true, true);
    try std.testing.expectEqual(AudioSource.mute_gnd, mon.activeSource());

    // AUDIO_AUX_PG depends on MAIN_PWR_EN, AUDIO_AUX_EN, and LDO PG only (decoupled from AUDIO_FAULT_N).
    var p = mon.pins;
    p.audio_aux_en = true;
    mon.applyPins(p, 100);
    try std.testing.expect(mon.audioAuxPgPin());
    p.audio_fault_n = false;
    mon.applyPins(p, 150);
    try std.testing.expect(mon.audioAuxPgPin());
    try std.testing.expectEqual(AmpMode.off, mon.effectiveAmpMode());
    p.audio_fault_n = true;
    p.audio_aux_pg_fault = true;
    mon.applyPins(p, 200);
    try std.testing.expect(!mon.audioAuxPgPin());
    try std.testing.expectEqual(AmpMode.off, mon.effectiveAmpMode());
}

test "AmpRelayMonitor deduplicates repeated fault storms and saturates relay_switch_count" {
    var mon = AmpRelayMonitor{};
    var p = mon.pins;
    p.audio_aux_en = true;
    p.audio_out_sel = .se_3_5mm;
    p.audio_desk_en = true;

    for (0..20) |i| {
        mon.applyPins(p, @intCast(100 + i));
    }
    try std.testing.expectEqual(@as(usize, 1), mon.faultSlice().len);
    try std.testing.expect(mon.hasFault(.hv_on_se_violation));

    p.audio_mute_relay_n = true;
    p.jack35_moist_mv = 1500;
    p.audio_therm_alert_n = false;
    p.audio_fault_n = false;
    p.audio_hp_rail_sel = .high_z_12v;
    p.audio_out_sel = .bal_4_4mm;
    p.jack44_moist_mv = 1500;
    p.battery_overcurrent = true;
    mon.applyPins(p, 500);

    try std.testing.expect(mon.hasFault(.hv_on_se_violation));
    try std.testing.expect(mon.hasFault(.relay_hot_switch));
    try std.testing.expect(mon.hasFault(.rail_hot_switch));
    try std.testing.expect(mon.hasFault(.thermal_lockout_violation));
    try std.testing.expect(mon.hasFault(.audio_fault_lockout));
    try std.testing.expect(mon.hasFault(.wet_jack_energize));
    try std.testing.expect(mon.hasFault(.battery_discharge_cap_exceeded));
    try std.testing.expectEqual(@as(usize, 7), mon.faultSlice().len);

    mon.relay_switch_count = std.math.maxInt(u32);
    p.audio_out_sel = .se_3_5mm;
    mon.applyPins(p, 600);
    try std.testing.expectEqual(std.math.maxInt(u32), mon.relay_switch_count);
}
