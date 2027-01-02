//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Power tree, 2S battery safety envelopes, thermal thresholds, and display/audio
//! hardware constants for the RA8P1 ereader board.
//! Derived 100% read-only from `bsikar/ra8-hardware` `specs/power_budget.json` (v1.0.0)
//! and `specs/specialty_modules.json` (v1.1.0).

const std = @import("std");

/// 2S1P LiPo / Li-Ion battery pack electrical and safety envelope.
pub const battery = struct {
    pub const topology: []const u8 = "2S1P";
    pub const nominal_mv: u16 = 7400;
    pub const min_cutoff_mv: u16 = 6000;
    pub const max_charge_mv: u16 = 8400;
    pub const longevity_charge_mv: u16 = 8200;
    pub const nominal_capacity_mah: u16 = 3500;
    pub const nominal_energy_mwh: u32 = 25_900;
    pub const usable_energy_mwh: u32 = 20_720;
    /// Firmware MUST enforce <= 3000 mA continuous discharge to stay within J201
    /// (`JST B4B-XH-A`) 3.0 A/contact rating (cells rated 3.5 A).
    pub const max_continuous_discharge_ma: u16 = 3000;
    pub const protector_ocp_ma: u16 = 5000;
    pub const max_charge_current_ma: u16 = 2000;
    pub const charge_min_temp_c: i16 = 0;
    pub const charge_max_temp_c: i16 = 45;
    pub const discharge_min_temp_c: i16 = -20;
    pub const discharge_max_temp_c: i16 = 60;
    pub const fuel_gauge_mpn: []const u8 = "MAX17261METD+T";
    pub const fuel_gauge_sense_mohm: u16 = 10;
    pub const primary_protector_mpn: []const u8 = "S-8252AAG-M6T1U";
    pub const secondary_balancer_mpn: []const u8 = "BQ29209DRBR";
    pub const charger_mpn: []const u8 = "BQ25798RQMR";
    pub const vsys_min_mv: u16 = 6000;
    pub const vsys_max_mv: u16 = 8800;
};

/// Enclosure, hot-zone board (`TMP1075` 0x49), and silicon thermal policy
/// (`specs/power_budget.json` `thermal_model` + `docs/safety_invariants.md` Section 4).
/// Board hot-zone tiers (45/50/60 C) are distinct from continuous enclosure skin ceiling (55 C)
/// and RA8P1/regulator silicon die junction limit (125 C).
pub const thermal = struct {
    pub const ambient_nominal_c: i16 = 25;
    pub const ambient_max_c: i16 = 35;
    /// Board/pack temperature entering `.warm_throttle` (45 C; matches `max_battery_charge_temp_c`).
    pub const warm_throttle_board_c: i16 = 45;
    pub const warm_throttle_board_dc: i16 = warm_throttle_board_c * 10;
    /// Board temperature where Desktop +/-8.5V/+/-12V amp folds back to +/-5.0V portable rails (50 C).
    pub const foldback_board_temp_c: i16 = 50;
    pub const foldback_board_temp_dc: i16 = foldback_board_temp_c * 10;
    /// Maximum continuous enclosure case temperature ceiling (55 C; latched critical exit hysteresis).
    pub const max_continuous_case_temp_c: i16 = 55;
    /// Board/pack temperature entering `.critical_shutdown` (60 C; matches `battery.discharge_max_temp_c`).
    pub const critical_shutdown_board_c: i16 = 60;
    pub const critical_shutdown_board_dc: i16 = critical_shutdown_board_c * 10;
    pub const max_battery_charge_temp_c: i16 = 45;
    pub const max_silicon_junction_temp_c: i16 = 125;
};

/// Classification of hardware BOM components so parity checks distinguish
/// PCBA SMT components (`exports/ra8-dap-ereader_rev1_bom.csv`) from off-board
/// FPC/module assemblies (`specs/specialty_modules.json`).
pub const BomClass = enum(u8) {
    pcba_smt,
    off_board_fpc_module,
};

pub const ModulePartSpec = struct {
    name: []const u8,
    mpn: []const u8,
    bom_class: BomClass,
    spec_source: []const u8,
};

/// E-Ink Carta 1300 panel & frontlight hardware constants (`specs/specialty_modules.json`).
pub const display = struct {
    pub const panel_mpn: []const u8 = "VD1405-FOH (ED060KHE)";
    pub const retail_assembly_mpn: []const u8 = "X-N365-NTX-EPD-0";
    pub const width_px: u16 = 1072;
    pub const height_px: u16 = 1448;
    pub const grayscale_levels: u8 = 16;
    pub const ppi: u16 = 300;
    pub const pmic_mpn: []const u8 = "TPS651851RSLR";
    pub const touch_mpn: []const u8 = "TT21100-56LQI44";
    pub const frontlight_driver_mpn: []const u8 = "TPS61165DBVR";
    pub const cool_led_count: u8 = 7;
    pub const warm_led_count: u8 = 6;
    /// 4-bit packed grayscale framebuffer size in bytes (`1072 * 1448 / 2`).
    pub const gray4_framebuffer_bytes: u32 = (@as(u32, width_px) * @as(u32, height_px)) / 2;

    /// Explicit BOM classification separating PCBA SMT parts from off-board FPC modules.
    pub const bom_parts = [_]ModulePartSpec{
        .{ .name = "epd_panel", .mpn = panel_mpn, .bom_class = .off_board_fpc_module, .spec_source = "specs/specialty_modules.json" },
        .{ .name = "epd_retail_assembly", .mpn = retail_assembly_mpn, .bom_class = .off_board_fpc_module, .spec_source = "specs/specialty_modules.json" },
        .{ .name = "touch_controller", .mpn = touch_mpn, .bom_class = .off_board_fpc_module, .spec_source = "specs/specialty_modules.json" },
        .{ .name = "epd_pmic", .mpn = pmic_mpn, .bom_class = .pcba_smt, .spec_source = "exports/ra8-dap-ereader_rev1_bom.csv" },
        .{ .name = "frontlight_driver", .mpn = frontlight_driver_mpn, .bom_class = .pcba_smt, .spec_source = "exports/ra8-dap-ereader_rev1_bom.csv" },
    };
};

/// Distinguishes MCU-driven GPIO enables from board-level power supervisor nets
/// (`MAIN_PWR_EN` from always-on `LTC2954ITS8-1`, latched by RA8P1 `POWER_KILL_N`)
/// and always-on / passive ferrite-filtered rails.
pub const EnableKind = enum(u8) {
    always_on_or_passive,
    mcu_gpio,
    board_supervisor_net,
};

/// Tracks whether a rail is one of the 25 primary rails in `specs/power_budget.json`
/// or one of the 6 derived/sub-rails enumerated from the KiCad schematic netlist.
pub const BudgetOrigin = enum(u8) {
    power_budget_json,
    schematic_subrail,
};

pub const supervisor_enable_nets = [_][]const u8{
    "MAIN_PWR_EN",
};

pub fn isBoardSupervisorEnable(name: []const u8) bool {
    for (supervisor_enable_nets) |net| {
        if (std.mem.eql(u8, net, name)) return true;
    }
    return false;
}

pub const RailSpec = struct {
    name: []const u8,
    regulator: []const u8,
    /// Primary enable signal name (RA8P1 GPIO signal or board-level supervisor net such as
    /// `MAIN_PWR_EN`), or null if always-on / passive ferrite-filtered.
    enable_gpio: ?[]const u8,
    /// Optional secondary enable/PWM signal name (e.g. `FL_WARM_PWM` on `FL_LED_STRINGS`).
    secondary_enable_gpio: ?[]const u8 = null,
    enable_kind: EnableKind = .mcu_gpio,
    budget_origin: BudgetOrigin = .power_budget_json,
};

/// All 31 power rails matching `bsikar/ra8-hardware` schematics:
/// 25 primary rails from `specs/power_budget.json` + 6 derived schematic sub-rails
/// (`+3V3_EPD_LOGIC`, `VDD_TOUCH_1V8`, `+3V3_DAC_AVCC`, `+2V5_MIC`, `PP5V_A`, `PP5V_B`).
pub const rails: [31]RailSpec = .{
    .{ .name = "VSYS", .regulator = "BQ25798RQMR", .enable_gpio = null, .enable_kind = .always_on_or_passive },
    .{ .name = "+3V3_AON", .regulator = "TPS7A1633DGNR", .enable_gpio = null, .enable_kind = .always_on_or_passive },
    .{ .name = "+3V3_SYS", .regulator = "TPS62933DRLR", .enable_gpio = "MAIN_PWR_EN", .enable_kind = .board_supervisor_net },
    .{ .name = "+3V3_MCU", .regulator = "Direct / Ferrite", .enable_gpio = null, .enable_kind = .always_on_or_passive },
    .{ .name = "+3V3_USB", .regulator = "Direct / Ferrite", .enable_gpio = null, .enable_kind = .always_on_or_passive },
    .{ .name = "+3V3_SD", .regulator = "TPS22950CDDCR", .enable_gpio = "SD_PWR_EN" },
    .{ .name = "+3V3_RADIO", .regulator = "TPS22964CYZPT", .enable_gpio = "WIFI_PWR_EN" },
    .{ .name = "+3V3_EPD", .regulator = "TPS651851RSLR", .enable_gpio = "EPD_PWRUP" },
    .{ .name = "+3V3_EPD_LOGIC", .regulator = "TPS22950CDDCR", .enable_gpio = "PERIPH_5V_EN", .budget_origin = .schematic_subrail },
    .{ .name = "+3V3_TP", .regulator = "TPS22950CDDCR", .enable_gpio = "TP_PWR_EN" },
    .{ .name = "VDD_TOUCH_1V8", .regulator = "TPS22950CDDCR", .enable_gpio = "TP_PWR_EN", .budget_origin = .schematic_subrail },
    .{ .name = "+3V3_AUDIO_DIG", .regulator = "TPS22950CDDCR", .enable_gpio = "AUDIO_DIG_EN" },
    .{ .name = "+3V3_DAC_AVCC", .regulator = "LT3042IMSE#PBF", .enable_gpio = "AUDIO_AUX_EN", .budget_origin = .schematic_subrail },
    .{ .name = "+2V5_MIC", .regulator = "TPS7A2025PDBVR", .enable_gpio = "AUDIO_DIG_EN", .budget_origin = .schematic_subrail },
    .{ .name = "+3V3_FLASH", .regulator = "TPS61052DRCT", .enable_gpio = "FLASH_STROBE" },
    .{ .name = "+1V8_SYS", .regulator = "TPS629210DRLR", .enable_gpio = "MAIN_PWR_EN", .enable_kind = .board_supervisor_net },
    .{ .name = "+1V8_MIPI_HOST", .regulator = "LT3042IMSE#PBF", .enable_gpio = "CAM_PWR_EN" },
    .{ .name = "+0V9_XU316", .regulator = "TPS62825DMQR", .enable_gpio = "XU_CORE_EN" },
    .{ .name = "+5V0_PERIPH", .regulator = "TPS629210DRLR", .enable_gpio = "PERIPH_5V_EN" },
    .{ .name = "PP5V_A", .regulator = "TPS2553DDBVR", .enable_gpio = "USB_OTG_A_EN", .budget_origin = .schematic_subrail },
    .{ .name = "PP5V_B", .regulator = "TPS2553DDBVR", .enable_gpio = "USB_OTG_B_EN", .budget_origin = .schematic_subrail },
    .{ .name = "CAM_3V3", .regulator = "TPS7A2033PDBVR", .enable_gpio = "CAM_PWR_EN" },
    .{ .name = "BT_VBAT_IN", .regulator = "TPS7A2033PDBVR", .enable_gpio = "BT_PWR_EN" },
    .{ .name = "EPD_HV_RAILS", .regulator = "TPS651851RSLR", .enable_gpio = "EPD_PWRUP" },
    .{ .name = "FL_LED_STRINGS", .regulator = "2x TPS61165DBVR", .enable_gpio = "FL_COOL_PWM", .secondary_enable_gpio = "FL_WARM_PWM" },
    .{ .name = "+5V5_AUDIO_PRE", .regulator = "TPS629210DRLR", .enable_gpio = "AUDIO_AUX_EN" },
    .{ .name = "-5V5_AUDIO_PRE", .regulator = "TPS63700DRCR", .enable_gpio = "AUDIO_AUX_EN" },
    .{ .name = "+5V0_AUDIO", .regulator = "LT3045IMSE#PBF", .enable_gpio = "AUDIO_AUX_EN" },
    .{ .name = "-5V0_AUDIO", .regulator = "LT3094EMSE#TRPBF", .enable_gpio = "AUDIO_AUX_EN" },
    .{ .name = "+12V0_HP", .regulator = "LT8582EDKD#TRPBF", .enable_gpio = "AUDIO_DESK_EN" },
    .{ .name = "-12V0_HP", .regulator = "LT8582EDKD#TRPBF", .enable_gpio = "AUDIO_DESK_EN" },
};

pub const RailDependency = struct {
    parent: []const u8,
    child: []const u8,
};

/// Canonical parent-before-child power-on ordering rules.
pub const rail_dependencies = [_]RailDependency{
    .{ .parent = "VSYS", .child = "+3V3_AON" },
    .{ .parent = "VSYS", .child = "+3V3_SYS" },
    .{ .parent = "VSYS", .child = "+1V8_SYS" },
    .{ .parent = "VSYS", .child = "+5V0_PERIPH" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_MCU" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_USB" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_SD" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_RADIO" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_TP" },
    .{ .parent = "+1V8_SYS", .child = "VDD_TOUCH_1V8" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_AUDIO_DIG" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_EPD_LOGIC" },
    .{ .parent = "+3V3_SYS", .child = "+3V3_FLASH" },
    .{ .parent = "+3V3_SYS", .child = "+0V9_XU316" },
    .{ .parent = "+3V3_MCU", .child = "+1V8_MIPI_HOST" },
    .{ .parent = "+5V0_PERIPH", .child = "+3V3_EPD" },
    .{ .parent = "+5V0_PERIPH", .child = "CAM_3V3" },
    .{ .parent = "+5V0_PERIPH", .child = "BT_VBAT_IN" },
    .{ .parent = "+5V0_PERIPH", .child = "PP5V_A" },
    .{ .parent = "+5V0_PERIPH", .child = "PP5V_B" },
    .{ .parent = "+3V3_EPD", .child = "EPD_HV_RAILS" },
    .{ .parent = "+3V3_AUDIO_DIG", .child = "+2V5_MIC" },
    .{ .parent = "+3V3_AUDIO_DIG", .child = "+5V5_AUDIO_PRE" },
    .{ .parent = "+5V5_AUDIO_PRE", .child = "-5V5_AUDIO_PRE" },
    .{ .parent = "+5V5_AUDIO_PRE", .child = "+5V0_AUDIO" },
    .{ .parent = "+5V5_AUDIO_PRE", .child = "+3V3_DAC_AVCC" },
    .{ .parent = "-5V5_AUDIO_PRE", .child = "-5V0_AUDIO" },
    .{ .parent = "+5V0_AUDIO", .child = "+12V0_HP" },
    .{ .parent = "-5V0_AUDIO", .child = "-12V0_HP" },
};

comptime {
    @setEvalBranchQuota(20_000);
    for (rail_dependencies) |dep| {
        if (findRail(dep.parent) == null) @compileError("unknown parent rail in rail_dependencies");
        if (findRail(dep.child) == null) @compileError("unknown child rail in rail_dependencies");
    }
}

pub const RailSequenceError = error{
    UnknownRail,
    DuplicateRail,
    ParentRailNotEnabled,
    ChildRailStillEnabled,
};

pub fn findRail(name: []const u8) ?RailSpec {
    for (rails) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

pub fn countRailsByOrigin(origin: BudgetOrigin) usize {
    var n: usize = 0;
    for (rails) |r| {
        if (r.budget_origin == origin) n += 1;
    }
    return n;
}

fn railIndex(name: []const u8) ?usize {
    for (rails, 0..) |r, idx| {
        if (std.mem.eql(u8, r.name, name)) return idx;
    }
    return null;
}

/// Verify that a rail power-on sequence satisfies every parent-before-child edge.
pub fn validateRailPowerOnOrder(sequence: []const []const u8) RailSequenceError!void {
    var enabled: [rails.len]bool = @splat(false);
    for (sequence) |name| {
        const idx = railIndex(name) orelse return error.UnknownRail;
        if (enabled[idx]) return error.DuplicateRail;
        for (rail_dependencies) |dep| {
            if (std.mem.eql(u8, dep.child, name)) {
                const p_idx = railIndex(dep.parent) orelse return error.UnknownRail;
                if (!enabled[p_idx]) return error.ParentRailNotEnabled;
            }
        }
        enabled[idx] = true;
    }
}

/// Verify that a rail power-off sequence disables every child before its parent.
pub fn validateRailPowerOffOrder(initial_enabled: []const []const u8, off_sequence: []const []const u8) RailSequenceError!void {
    var enabled: [rails.len]bool = @splat(false);
    for (initial_enabled) |name| {
        const idx = railIndex(name) orelse return error.UnknownRail;
        enabled[idx] = true;
    }
    for (off_sequence) |name| {
        const idx = railIndex(name) orelse return error.UnknownRail;
        for (rail_dependencies) |dep| {
            if (std.mem.eql(u8, dep.parent, name)) {
                const c_idx = railIndex(dep.child) orelse return error.UnknownRail;
                if (enabled[c_idx]) return error.ChildRailStillEnabled;
            }
        }
        enabled[idx] = false;
    }
}

test "battery, thermal, and display safety bounds are consistent" {
    try std.testing.expect(battery.min_cutoff_mv < battery.nominal_mv);
    try std.testing.expect(battery.nominal_mv < battery.longevity_charge_mv);
    try std.testing.expect(battery.longevity_charge_mv < battery.max_charge_mv);
    try std.testing.expect(battery.max_continuous_discharge_ma <= 3000);
    try std.testing.expect(thermal.max_battery_charge_temp_c < thermal.foldback_board_temp_c);
    try std.testing.expect(thermal.foldback_board_temp_c < thermal.max_continuous_case_temp_c);
    try std.testing.expectEqual(@as(u32, 776_128), display.gray4_framebuffer_bytes);
    try std.testing.expectEqual(@as(usize, 31), rails.len);
    const v5_audio = findRail("+5V0_AUDIO") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("LT3045IMSE#PBF", v5_audio.regulator);
    const v3_flash = findRail("+3V3_FLASH") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("FLASH_STROBE", v3_flash.enable_gpio.?);
    try std.testing.expectEqual(EnableKind.mcu_gpio, v3_flash.enable_kind);
    for ([_][]const u8{ "+3V3_DAC_AVCC", "+3V3_EPD_LOGIC", "VDD_TOUCH_1V8", "+2V5_MIC", "PP5V_A", "PP5V_B" }) |name| {
        try std.testing.expect(findRail(name) != null);
    }
    // Verify schematic parent-child edges.
    const vdd_touch = findRail("VDD_TOUCH_1V8") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("TPS22950CDDCR", vdd_touch.regulator);
    try std.testing.expectEqualStrings("TP_PWR_EN", vdd_touch.enable_gpio.?);
    try validateRailPowerOnOrder(&.{ "VSYS", "+1V8_SYS", "VDD_TOUCH_1V8" });
    try std.testing.expectError(error.ParentRailNotEnabled, validateRailPowerOnOrder(&.{ "VSYS", "+3V3_SYS", "VDD_TOUCH_1V8" }));
    try std.testing.expectError(error.ChildRailStillEnabled, validateRailPowerOffOrder(&.{ "VSYS", "+1V8_SYS", "VDD_TOUCH_1V8" }, &.{"+1V8_SYS"}));
    try validateRailPowerOnOrder(&.{ "VSYS", "+3V3_SYS", "+3V3_MCU", "+1V8_MIPI_HOST" });
    try validateRailPowerOnOrder(&.{ "VSYS", "+5V0_PERIPH", "CAM_3V3", "PP5V_A", "PP5V_B" });
    try std.testing.expectError(error.ParentRailNotEnabled, validateRailPowerOnOrder(&.{ "VSYS", "+3V3_SYS", "+3V3_AUDIO_DIG", "-5V5_AUDIO_PRE" }));
    try validateRailPowerOnOrder(&.{ "VSYS", "+3V3_SYS", "+3V3_AUDIO_DIG", "+5V5_AUDIO_PRE", "-5V5_AUDIO_PRE", "+3V3_DAC_AVCC" });
}

test "Rev 1 BOM MPNs, rail enables, budget inventory split, and off-board FPC classification match hardware" {
    // U209A/U209B USB OTG switches use TPS2553DDBVR (-D latch-off variant).
    const pp5v_a = findRail("PP5V_A") orelse return error.TestUnexpectedResult;
    const pp5v_b = findRail("PP5V_B") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("TPS2553DDBVR", pp5v_a.regulator);
    try std.testing.expectEqualStrings("TPS2553DDBVR", pp5v_b.regulator);
    try std.testing.expectEqualStrings("USB_OTG_A_EN", pp5v_a.enable_gpio.?);
    try std.testing.expectEqualStrings("USB_OTG_B_EN", pp5v_b.enable_gpio.?);

    // +3V3_SYS and +1V8_SYS are gated by LTC2954 supervisor net MAIN_PWR_EN.
    for ([_][]const u8{ "+3V3_SYS", "+1V8_SYS" }) |name| {
        const rail = findRail(name) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("MAIN_PWR_EN", rail.enable_gpio.?);
        try std.testing.expectEqual(EnableKind.board_supervisor_net, rail.enable_kind);
        try std.testing.expect(isBoardSupervisorEnable(rail.enable_gpio.?));
    }

    // Frontlight rail records both cool (U307) and warm (U308) PWM enable pins.
    const fl = findRail("FL_LED_STRINGS") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("2x TPS61165DBVR", fl.regulator);
    try std.testing.expectEqualStrings("FL_COOL_PWM", fl.enable_gpio.?);
    try std.testing.expectEqualStrings("FL_WARM_PWM", fl.secondary_enable_gpio.?);

    // Exact reconciliation: 25 power_budget.json rails + 6 schematic sub-rails = 31 total.
    try std.testing.expectEqual(@as(usize, 25), countRailsByOrigin(.power_budget_json));
    try std.testing.expectEqual(@as(usize, 6), countRailsByOrigin(.schematic_subrail));
    try std.testing.expectEqual(rails.len, countRailsByOrigin(.power_budget_json) + countRailsByOrigin(.schematic_subrail));

    // Off-board FPC modules vs SMT PCBA parts in display constants.
    var off_board: usize = 0;
    var smt: usize = 0;
    for (display.bom_parts) |part| {
        switch (part.bom_class) {
            .off_board_fpc_module => {
                off_board += 1;
                try std.testing.expectEqualStrings("specs/specialty_modules.json", part.spec_source);
            },
            .pcba_smt => {
                smt += 1;
                try std.testing.expectEqualStrings("exports/ra8-dap-ereader_rev1_bom.csv", part.spec_source);
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 3), off_board);
    try std.testing.expectEqual(@as(usize, 2), smt);
}
