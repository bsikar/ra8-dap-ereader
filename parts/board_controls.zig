//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Telemetry, safety-fault reporting, and runtime `Mounted.control` dispatch
//! for `parts/board.zig` (`EreaderState`). Kept in its own file so every
//! `.zig` source stays well under the 1000-line hygiene limit.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("board.zig");
const ics = @import("root.zig");
const cp = ra8.board.custom_part;
const EreaderState = board.EreaderState;
const ButtonKind = board.ButtonKind;

pub fn parseBoolArg(arg: []const u8) error{InvalidArg}!bool {
    if (std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true")) return true;
    if (std.mem.eql(u8, arg, "0") or std.mem.eql(u8, arg, "false")) return false;
    return error.InvalidArg;
}

/// Emits <= 64 structured telemetry items (`max_telemetry_entries = 64`) so
/// `sessionInfo().telemetry.dropped` stays strictly zero.
pub fn collectTelemetry(self: *const EreaderState, sink: *cp.TelemetrySink) void {
    const pmic_t = self.pmic.telemetry();
    const dac_t = self.dac.telemetry();
    const pd_t = self.pd_a.telemetry();
    const chg_t = self.charger.telemetry();
    const fg_t = self.gauge.telemetry();
    const th_t = self.therm.telemetry();
    const bt_t = self.bt.telemetry();
    const fl_t = self.fl_drv.telemetry();
    const wifi_t = self.wifi.telemetry();
    const pwr_t = self.pwr_ctl.telemetry();
    const sd_t = self.sd.telemetry();
    const als_t = self.als.telemetry();
    const acc_t = self.accel.telemetry();
    const xu_t = self.xu316.telemetry();
    const amp_mode = self.amp.effectiveAmpMode();

    // EPD & frontlight (9)
    sink.emit(.{ .subsystem = "epd", .key = "refreshes", .value = .{ .uint = self.epd.refresh_count } });
    sink.emit(.{ .subsystem = "epd", .key = "vpos_mv", .value = .{ .milli = pmic_t.vpos_mv }, .unit = "mV" });
    sink.emit(.{ .subsystem = "epd", .key = "vcom_mv", .value = .{ .milli = pmic_t.vcom_mv }, .unit = "mV" });
    sink.emit(.{ .subsystem = "epd", .key = "pwrgood", .value = .{ .boolean = pmic_t.pwrgood } });
    sink.emit(.{ .subsystem = "frontlight", .key = "cool_permille", .value = .{ .uint = fl_t.cool_permille } });
    sink.emit(.{ .subsystem = "frontlight", .key = "warm_permille", .value = .{ .uint = fl_t.warm_permille } });
    sink.emit(.{ .subsystem = "frontlight", .key = "power_mw", .value = .{ .uint = fl_t.total_power_mw }, .unit = "mW" });
    sink.emit(.{ .subsystem = "frontlight", .key = "cct_k", .value = .{ .uint = fl_t.cct_kelvin }, .unit = "K" });
    sink.emit(.{ .subsystem = "touch", .key = "active_contacts", .value = .{ .uint = self.touch.activeCount() } });

    // DAC & Amp (10)
    sink.emit(.{ .subsystem = "dac", .key = "sample_rate_hz", .value = .{ .uint = dac_t.sample_rate_hz }, .unit = "Hz" });
    sink.emit(.{ .subsystem = "dac", .key = "volume_ch1_half_db", .value = .{ .int = dac_t.volume_ch1_half_db }, .unit = "0.5dB" });
    sink.emit(.{ .subsystem = "dac", .key = "muted", .value = .{ .boolean = dac_t.all_muted } });
    sink.emit(.{ .subsystem = "dac", .key = "filter", .value = .{ .text = dac_t.filter.label() } });
    sink.emit(.{ .subsystem = "dac", .key = "frames_rx", .value = .{ .uint = dac_t.frames_rx } });
    sink.emit(.{ .subsystem = "dac", .key = "clock_locked", .value = .{ .boolean = dac_t.clock_locked } });
    sink.emit(.{ .subsystem = "amp", .key = "mode", .value = .{ .text = amp_mode.label() } });
    sink.emit(.{ .subsystem = "amp", .key = "route", .value = .{ .text = self.amp.pins.audio_out_sel.label() } });
    sink.emit(.{ .subsystem = "amp", .key = "rail_mv", .value = .{ .milli = amp_mode.railMilliVolts() }, .unit = "mV" });
    sink.emit(.{ .subsystem = "amp", .key = "relays_safe", .value = .{ .boolean = self.amp.isSafe() } });

    // PD, Charger, Battery, Thermal (13)
    sink.emit(.{ .subsystem = "pd", .key = "mode", .value = .{ .text = pd_t.power_mode.label() } });
    sink.emit(.{ .subsystem = "pd", .key = "contract_mv", .value = .{ .milli = pd_t.voltage_mv }, .unit = "mV" });
    sink.emit(.{ .subsystem = "pd", .key = "contract_ma", .value = .{ .milli = pd_t.current_ma }, .unit = "mA" });
    sink.emit(.{ .subsystem = "pd", .key = "pd_pwr_good", .value = .{ .boolean = pd_t.pd_pwr_good } });
    sink.emit(.{ .subsystem = "pd", .key = "proxy_ops", .value = .{ .uint = pd_t.proxy_ops } });
    sink.emit(.{ .subsystem = "charger", .key = "phase", .value = .{ .text = chg_t.phase.label() } });
    sink.emit(.{ .subsystem = "charger", .key = "vbus_mv", .value = .{ .milli = chg_t.vbus_mv }, .unit = "mV" });
    sink.emit(.{ .subsystem = "charger", .key = "ibat_ma", .value = .{ .milli = chg_t.ibat_ma }, .unit = "mA" });
    sink.emit(.{ .subsystem = "battery", .key = "soc_pct", .value = .{ .uint = fg_t.soc_pct }, .unit = "%" });
    sink.emit(.{ .subsystem = "battery", .key = "pack_mv", .value = .{ .milli = fg_t.pack_mv }, .unit = "mV" });
    sink.emit(.{ .subsystem = "battery", .key = "current_ma", .value = .{ .milli = fg_t.current_ma }, .unit = "mA" });
    sink.emit(.{ .subsystem = "thermal", .key = "audio_temp_mc", .value = .{ .milli = th_t.temp_mc }, .unit = "mC" });
    sink.emit(.{ .subsystem = "thermal", .key = "alert_active", .value = .{ .boolean = th_t.alert_active } });

    // Radios & Camera (9)
    sink.emit(.{ .subsystem = "bt", .key = "ready", .value = .{ .boolean = bt_t.ready } });
    sink.emit(.{ .subsystem = "bt", .key = "connected", .value = .{ .boolean = bt_t.connected } });
    sink.emit(.{ .subsystem = "camera", .key = "u328_pass", .value = .{ .boolean = self.cam_iso.isPassThrough() } });
    sink.emit(.{ .subsystem = "camera", .key = "dw9807_pos", .value = .{ .uint = self.dw9807.vcm_position } });
    sink.emit(.{ .subsystem = "camera", .key = "af_sharpness", .value = .{ .uint = self.imx708.afSharpnessScore(self.dw9807.vcm_position) } });
    sink.emit(.{ .subsystem = "wifi", .key = "state", .value = .{ .text = wifi_t.state.label() } });
    sink.emit(.{ .subsystem = "wifi", .key = "rssi_dbm", .value = .{ .int = wifi_t.rssi_dbm }, .unit = "dBm" });
    sink.emit(.{ .subsystem = "wifi", .key = "snr_db", .value = .{ .uint = wifi_t.snr_db }, .unit = "dB" });
    sink.emit(.{ .subsystem = "wifi", .key = "tls_active", .value = .{ .boolean = wifi_t.tls_active } });

    // Power ctl, SDHI, Sensors, XU316 (14 -> total 55 <= 64)
    sink.emit(.{ .subsystem = "power_ctl", .key = "state", .value = .{ .text = pwr_t.state.label() } });
    sink.emit(.{ .subsystem = "power_ctl", .key = "main_pwr_en", .value = .{ .boolean = pwr_t.main_pwr_en } });
    sink.emit(.{ .subsystem = "sdcard", .key = "present", .value = .{ .boolean = sd_t.card_present } });
    sink.emit(.{ .subsystem = "sdcard", .key = "ready", .value = .{ .boolean = sd_t.sd_ready } });
    sink.emit(.{ .subsystem = "sdcard", .key = "mounted_sdhi", .value = .{ .boolean = sd_t.mounted_on_sdhi } });
    sink.emit(.{ .subsystem = "sdcard", .key = "fixtures", .value = .{ .uint = sd_t.fixture_count } });
    sink.emit(.{ .subsystem = "als", .key = "lux", .value = .{ .uint = als_t.lux }, .unit = "lux" });
    sink.emit(.{ .subsystem = "accel", .key = "orientation", .value = .{ .text = acc_t.orientation.label() } });
    sink.emit(.{ .subsystem = "accel", .key = "z_mg", .value = .{ .int = acc_t.z_mg }, .unit = "mg" });
    sink.emit(.{ .subsystem = "cover", .key = "closed", .value = .{ .boolean = self.cover_closed } });
    sink.emit(.{ .subsystem = "xu316", .key = "ready", .value = .{ .boolean = xu_t.ready } });
    sink.emit(.{ .subsystem = "xu316", .key = "sample_rate_hz", .value = .{ .uint = xu_t.sample_rate_hz }, .unit = "Hz" });
    sink.emit(.{ .subsystem = "xu316", .key = "host_muted", .value = .{ .boolean = xu_t.host_muted } });
    sink.emit(.{ .subsystem = "xu316", .key = "host_vol_half_db", .value = .{ .uint = xu_t.host_vol_half_db }, .unit = "0.5dB" });
}

pub fn collectFaults(self: *const EreaderState, sink: *cp.FaultSink) void {
    for (self.amp.faultSlice()) |f| {
        sink.report(.{
            .code = f.kind.code(),
            .subsystem = "audio_relays",
            .severity = .critical,
            .message = f.kind.message(),
            .timestamp_ns = f.timestamp_ns,
            .latched = true,
        });
    }
    if (self.dac.dcFaultActive()) {
        sink.report(.{
            .code = "DAC_DC_OFFSET_FAULT",
            .subsystem = "dac",
            .severity = .critical,
            .message = "ES9039Q2M SSIE1 PCM stream exceeded sustained DC-offset threshold (AUDIO_FAULT_N asserted)",
            .timestamp_ns = self.now_ns,
            .latched = true,
        });
    }
    if (self.epd.hv_not_ready_faults > 0) {
        sink.report(.{
            .code = "EPD_HV_NOT_READY",
            .subsystem = "epd",
            .severity = .warning,
            .message = "EPD refresh attempted while TPS651851 HV rails or VCOM were inactive",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.pmic.seq_fault_count > 0) {
        sink.report(.{
            .code = "PMIC_SEQ_FAULT",
            .subsystem = "epd",
            .severity = .critical,
            .message = "TPS651851 WAKEUP/PWRUP asserted out of sequence or with PERIPH_5V_EN low",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.u301_epd_iso.hasViolation() or self.pmic.hasIsolationViolation()) {
        sink.report(.{
            .code = "PMIC_I2C_ISOLATION_VIOLATION",
            .subsystem = "epd",
            .severity = .critical,
            .message = "TPS651851 accessed while U301 PCA9306 isolator / PERIPH_5V_EN was off",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.u304_tp_iso.hasViolation() or self.touch.hasIsolationViolation()) {
        sink.report(.{
            .code = "TP_I2C_ISOLATION_VIOLATION",
            .subsystem = "touch",
            .severity = .critical,
            .message = "TT21100 accessed while U304 PCA9306 isolator / TP_PWR_EN was off",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.u404_audio_iso.hasViolation()) {
        sink.report(.{
            .code = "AUDIO_I2C_ISOLATION_VIOLATION",
            .subsystem = "audio",
            .severity = .critical,
            .message = "Audio I2C target accessed while U404 TCA9617B isolator / AUDIO_DIG_EN was off",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.u424_dac_iso.hasViolation()) {
        sink.report(.{
            .code = "DAC_I2C_ISOLATION_VIOLATION",
            .subsystem = "dac",
            .severity = .critical,
            .message = "ES9039Q2M accessed while U424 PCA9306 isolator / AUDIO_AUX_EN was off",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.fl_drv.power_cap_fault) {
        sink.report(.{
            .code = "FL_POWER_CAP_EXCEEDED",
            .subsystem = "frontlight",
            .severity = .warning,
            .message = "TPS61165 dual frontlight exceeded combined 650 mW power cap",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.fl_drv.flicker_freq_fault) {
        sink.report(.{
            .code = "FL_PWM_FLICKER_FREQ",
            .subsystem = "frontlight",
            .severity = .warning,
            .message = "TPS61165 frontlight PWM frequency outside 6.5..100 kHz safe window",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.cam_iso.hasViolation()) {
        sink.report(.{
            .code = "CAM_I2C_ISOLATION_VIOLATION",
            .subsystem = "camera",
            .severity = .critical,
            .message = "Camera I2C target accessed while U328 PCA9306 isolator / CAM_PWR_EN was off",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.u301_epd_iso.settle_violation_count > 0 or
        self.u304_tp_iso.settle_violation_count > 0 or
        self.u404_audio_iso.settle_violation_count > 0 or
        self.u424_dac_iso.settle_violation_count > 0 or
        self.cam_iso.settle_violation_count > 0)
    {
        sink.report(.{
            .code = "I2C_ISOLATOR_SETTLE_VIOLATION",
            .subsystem = "i2c",
            .severity = .warning,
            .message = "Power-gated I2C target accessed before PCA9306/TCA9617B rail settle window elapsed",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.bt.seq_violation_count > 0) {
        sink.report(.{
            .code = "BT_SYS_CTRL_SEQ_FAULT",
            .subsystem = "bt",
            .severity = .warning,
            .message = "FSC-BT1058 boot sequence violated (need PWR_EN=1, RESET_N=0 >=100ms, SYS_CTRL=1 >20ms, then RESET_N=1)",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.pd_a.wet_port_fault or self.pd_b.wet_port_fault) {
        sink.report(.{
            .code = "USB_WET_PORT_FAULT",
            .subsystem = "pd",
            .severity = .critical,
            .message = "TPS25751S SBU liquid detection triggered wet-port lockout",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.pmic.fault_nack) {
        sink.report(.{
            .code = "PMIC_I2C_NACK",
            .subsystem = "epd",
            .severity = .critical,
            .message = "TPS651851 I2C NACK fault injected (HV rails locked out)",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.therm.fault_stuck_low) {
        sink.report(.{
            .code = "TMP1075_STUCK_LOW",
            .subsystem = "thermal",
            .severity = .critical,
            .message = "TMP1075 audio thermal bus stuck low (AUDIO_THERM_ALERT_N asserted)",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.charger.isBrownout()) {
        sink.report(.{
            .code = "CHARGER_BROWNOUT_WARNING",
            .subsystem = "charger",
            .severity = .warning,
            .message = "BQ25798 2S pack dropped below 6.5V brownout threshold without VBUS",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.therm.alert_active or self.therm.fault_stuck_low) {
        sink.report(.{
            .code = "AUDIO_THERM_ALERT",
            .subsystem = "thermal",
            .severity = .warning,
            .message = "TMP1075 audio hot-zone exceeded HLIM threshold (desktop amp locked out)",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.pwr_ctl.isEmergencyLatched()) {
        sink.report(.{
            .code = "LTC2954_KILL_LATCHED",
            .subsystem = "power_ctl",
            .severity = .critical,
            .message = "LTC2954 emergency KILL# shutdown latched (requires power cycle)",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.sd.unsafe_hot_eject_latched) {
        sink.report(.{
            .code = "SD_UNSAFE_HOT_EJECT",
            .subsystem = "sdcard",
            .severity = .critical,
            .message = "microSD card ejected while SD_PWR_EN or SD_IO_REQ was active",
            .timestamp_ns = self.now_ns,
        });
    }
    if (self.wifi.last_fault != .none) {
        sink.report(.{
            .code = self.wifi.last_fault.code(),
            .subsystem = "wifi",
            .severity = .warning,
            .message = "ESP32-C6 Wi-Fi fault injected or unexpected disconnect occurred",
            .timestamp_ns = self.now_ns,
        });
    }
    if ((self.xu316.status & ics.xu316.reg.status_fault_bit) != 0) {
        sink.report(.{
            .code = "XU316_BRIDGE_FAULT",
            .subsystem = "xu316",
            .severity = .warning,
            .message = "XU316 UAC2 bridge fault flag asserted",
            .timestamp_ns = self.now_ns,
        });
    }
}

fn parseButtonKind(name: []const u8) error{InvalidArg}!ButtonKind {
    if (std.mem.eql(u8, name, "page_prev")) return .page_prev;
    if (std.mem.eql(u8, name, "page_next")) return .page_next;
    if (std.mem.eql(u8, name, "vol_down")) return .vol_down;
    if (std.mem.eql(u8, name, "vol_up")) return .vol_up;
    if (std.mem.eql(u8, name, "cam_shutter") or std.mem.eql(u8, name, "shutter")) return .cam_shutter;
    return error.InvalidArg;
}

pub fn control(self: *EreaderState, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
    if (std.mem.eql(u8, cmd, "pd.contract")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const mv = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        const ma = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        if (it.next() != null) return error.InvalidArg;
        if (mv == 0 or ma == 0) self.pd_a.disconnect() else self.pd_a.setPdContract(mv, ma);
        self.refreshAmpPowerInterlock();
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}:{d}mV/{d}mA", .{
            self.pd_a.powerMode().label(),
            self.pd_a.contract_mv,
            self.pd_a.contract_ma,
        });
    }
    if (std.mem.eql(u8, cmd, "pd.wet")) {
        const wet = try parseBoolArg(arg);
        self.pd_a.setWetPortFault(wet);
        self.refreshAmpPowerInterlock();
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "wet={}", .{wet});
    }
    if (std.mem.eql(u8, cmd, "thermal.temp_mc")) {
        const mc = try std.fmt.parseInt(i32, arg, 10);
        self.therm.setTempMilliC(mc);
        var next_amp = self.amp.pins;
        next_amp.audio_therm_alert_n = self.therm.alertNPin();
        self.amp.applyPins(next_amp, self.now_ns);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{d}mC,alert={}", .{ self.therm.temp_mc, self.therm.telemetry().alert_active });
    }
    if (std.mem.eql(u8, cmd, "thermal.stuck_low")) {
        const stuck = try parseBoolArg(arg);
        self.therm.setStuckLowFault(stuck);
        var next_amp = self.amp.pins;
        next_amp.audio_therm_alert_n = self.therm.alertNPin();
        self.amp.applyPins(next_amp, self.now_ns);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "stuck_low={},alert={}", .{ stuck, self.therm.telemetry().alert_active });
    }
    if (std.mem.eql(u8, cmd, "pmic.nack")) {
        const nack = try parseBoolArg(arg);
        self.pmic.setNackFault(nack);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "nack={},pwrgood={}", .{ nack, self.pmic.pwrgoodPin() });
    }
    if (std.mem.eql(u8, cmd, "als.crc_fault")) {
        const bad = try parseBoolArg(arg);
        self.als.injectCrcFault(bad);
        return std.fmt.bufPrint(out_buf, "crc_fault={}", .{bad});
    }
    if (std.mem.eql(u8, cmd, "battery.set")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const soc = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
        const mv = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        const ma = try std.fmt.parseInt(i16, it.next() orelse return error.InvalidArg, 10);
        if (it.next() != null) return error.InvalidArg;
        self.gauge.setBattery(soc, mv, ma, self.gauge.temp_mc);
        self.charger.setBatteryState(mv, @intCast(@divTrunc(self.gauge.temp_mc, 1000)));
        self.refreshAmpPowerInterlock();
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{d}%,{d}mV,{d}mA", .{ self.gauge.soc_pct, self.gauge.pack_mv, self.gauge.current_ma });
    }
    if (std.mem.eql(u8, cmd, "frontlight.set")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const cool = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        const warm = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        const freq = if (it.next()) |fs| try std.fmt.parseInt(u32, fs, 10) else self.fl_drv.pwm_freq_hz;
        if (it.next() != null) return error.InvalidArg;
        self.manual_frontlight_override = true;
        self.epd.frontlight.set(cool, warm);
        self.fl_drv.setPwm(cool, warm, freq);
        return std.fmt.bufPrint(out_buf, "cool={d},warm={d},mw={d},cct={d}K", .{
            self.fl_drv.cool_permille,
            self.fl_drv.warm_permille,
            self.fl_drv.totalPowerMw(),
            self.fl_drv.cctKelvin(),
        });
    }
    if (std.mem.eql(u8, cmd, "epd.fill")) {
        const gray = try std.fmt.parseInt(u4, arg, 10);
        self.epd.clear(gray);
        return std.fmt.bufPrint(out_buf, "staged={d}", .{gray});
    }
    if (std.mem.eql(u8, cmd, "epd.refresh")) {
        const mode = std.meta.stringToEnum(ics.epd_ed060khe.RefreshMode, arg) orelse return error.InvalidArg;
        const hv_ready = self.pmic.pwrgoodPin() and self.pmic.isVcomActive();
        const ok = self.epd.commitRefresh(mode, hv_ready);
        return std.fmt.bufPrint(out_buf, "ok={},refreshes={d}", .{ ok, self.epd.refresh_count });
    }
    if (std.mem.eql(u8, cmd, "amp.moisture")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const m35 = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        const m44 = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        if (it.next() != null) return error.InvalidArg;
        self.amp.setMoistureMv(m35, m44);
        self.amp.applyPins(self.amp.pins, self.now_ns);
        self.syncMoistureAdc();
        return std.fmt.bufPrint(out_buf, "j35={d}mV,j44={d}mV", .{ m35, m44 });
    }
    if (std.mem.eql(u8, cmd, "amp.jack")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const se_35 = try parseBoolArg(it.next() orelse return error.InvalidArg);
        const bal_44 = try parseBoolArg(it.next() orelse return error.InvalidArg);
        if (it.next() != null) return error.InvalidArg;
        self.amp.setJacks(se_35, bal_44);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "se35={},bal44={}", .{ se_35, bal_44 });
    }
    if (std.mem.eql(u8, cmd, "cam.af_target")) {
        const code = try std.fmt.parseInt(u10, arg, 10);
        self.imx708.setAfTargetCode(code);
        return std.fmt.bufPrint(out_buf, "af_target={d}", .{code});
    }
    if (std.mem.eql(u8, cmd, "cam.shutter")) {
        const pressed = try parseBoolArg(arg);
        self.buttons.setPressed(.cam_shutter, pressed);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "shutter={}", .{pressed});
    }
    if (std.mem.eql(u8, cmd, "cam.ov5640_populated")) {
        const pop = try parseBoolArg(arg);
        self.ov5640.setPopulated(pop);
        return std.fmt.bufPrint(out_buf, "ov5640={}", .{pop});
    }
    if (std.mem.eql(u8, cmd, "button.press")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const kind = try parseButtonKind(it.next() orelse return error.InvalidArg);
        const dur_ms = if (it.next()) |ms_s| try std.fmt.parseInt(u32, ms_s, 10) else 80;
        if (it.next() != null) return error.InvalidArg;
        self.buttons.pressTimed(kind, self.now_ns, dur_ms);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}:{d}ms", .{ @tagName(kind), dur_ms });
    }
    if (std.mem.eql(u8, cmd, "button.set")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const kind = try parseButtonKind(it.next() orelse return error.InvalidArg);
        const down = try parseBoolArg(it.next() orelse return error.InvalidArg);
        if (it.next() != null) return error.InvalidArg;
        self.buttons.setPressed(kind, down);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}={}", .{ @tagName(kind), down });
    }
    if (std.mem.eql(u8, cmd, "power.button_ms")) {
        const dur_ms = try std.fmt.parseInt(u32, arg, 10);
        const kind = self.pwr_ctl.injectPress(dur_ms);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}:{s}", .{ @tagName(kind), self.pwr_ctl.state.label() });
    }
    if (std.mem.eql(u8, cmd, "power.cycle")) {
        self.pwr_ctl.powerCycle(self.now_ns);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}", .{self.pwr_ctl.state.label()});
    }
    if (std.mem.eql(u8, cmd, "sd.present")) {
        const present = try parseBoolArg(arg);
        _ = self.sd.markPresent(present);
        self.syncSdhiPresence();
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "present={},unsafe={d}", .{ present, self.sd.unsafe_hot_eject_count });
    }
    if (std.mem.eql(u8, cmd, "wifi.fault")) {
        if (std.mem.eql(u8, arg, "timeout")) {
            self.wifi.setFaultKnobs(true, false);
        } else if (std.mem.eql(u8, arg, "drop")) {
            self.wifi.triggerUnexpectedDisconnect();
        } else if (std.mem.eql(u8, arg, "clear")) {
            self.wifi.clearFault();
        } else return error.InvalidArg;
        return std.fmt.bufPrint(out_buf, "wifi={s}", .{self.wifi.state.label()});
    }
    if (std.mem.eql(u8, cmd, "wifi.telemetry")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const rssi = try std.fmt.parseInt(i8, it.next() orelse return error.InvalidArg, 10);
        const nf = try std.fmt.parseInt(i8, it.next() orelse return error.InvalidArg, 10);
        const ch = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
        const rate = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        if (it.next() != null) return error.InvalidArg;
        self.wifi.setLinkTelemetry(rssi, nf, ch, rate);
        return std.fmt.bufPrint(out_buf, "rssi={d},snr={d},ch={d}", .{ rssi, self.wifi.telemetry().snr_db, ch });
    }
    if (std.mem.eql(u8, cmd, "bt.link")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const rssi = try std.fmt.parseInt(i8, it.next() orelse return error.InvalidArg, 10);
        const txp = try std.fmt.parseInt(i8, it.next() orelse return error.InvalidArg, 10);
        const snr = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
        const lq = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
        const codec_s = it.next() orelse return error.InvalidArg;
        const kbps = try std.fmt.parseInt(u16, it.next() orelse return error.InvalidArg, 10);
        const batt: ?u8 = if (it.next()) |bs| try std.fmt.parseInt(u8, bs, 10) else null;
        if (it.next() != null) return error.InvalidArg;
        const codec = ics.fsc_bt1058.BtCodec.parse(codec_s) orelse return error.InvalidArg;
        self.bt.setLinkTelemetry(rssi, txp, snr, lq, codec, kbps, batt);
        return std.fmt.bufPrint(out_buf, "rssi={d},codec={s},kbps={d}", .{ rssi, codec.label(), kbps });
    }
    if (std.mem.eql(u8, cmd, "bt.connect")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const addr = it.next() orelse return error.InvalidArg;
        const name = it.next() orelse return error.InvalidArg;
        const codec_s = it.next() orelse "LDAC";
        const batt: ?u8 = if (it.next()) |bs| try std.fmt.parseInt(u8, bs, 10) else null;
        if (it.next() != null) return error.InvalidArg;
        const codec = ics.fsc_bt1058.BtCodec.parse(codec_s) orelse return error.InvalidArg;
        self.bt.setConnectedPeer(addr, name, codec, batt);
        return std.fmt.bufPrint(out_buf, "connected={s}", .{codec.label()});
    }
    if (std.mem.eql(u8, cmd, "als.lux")) {
        const lux = try std.fmt.parseInt(u32, arg, 10);
        self.als.setLux(lux);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "lux={d}", .{self.als.milli_lux / 1000});
    }
    if (std.mem.eql(u8, cmd, "accel.orientation")) {
        const preset = std.meta.stringToEnum(ics.lis2dtw12.OrientationPreset, arg) orelse return error.InvalidArg;
        self.accel.setOrientation(preset);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}:x={d},y={d},z={d}", .{
            preset.label(),
            self.accel.x_mg,
            self.accel.y_mg,
            self.accel.z_mg,
        });
    }
    if (std.mem.eql(u8, cmd, "accel.drop")) {
        const phase: ics.lis2dtw12.DropPhase = if (std.mem.eql(u8, arg, "freefall"))
            .freefall
        else if (std.mem.eql(u8, arg, "impact"))
            .impact
        else if (std.mem.eql(u8, arg, "clear") or std.mem.eql(u8, arg, "none"))
            .none
        else
            return error.InvalidArg;
        self.accel.injectDrop(phase);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "drop={s}", .{phase.label()});
    }
    if (std.mem.eql(u8, cmd, "cover.set")) {
        const closed = if (std.mem.eql(u8, arg, "closed") or std.mem.eql(u8, arg, "1") or std.mem.eql(u8, arg, "true"))
            true
        else if (std.mem.eql(u8, arg, "open") or std.mem.eql(u8, arg, "0") or std.mem.eql(u8, arg, "false"))
            false
        else
            return error.InvalidArg;
        self.cover_closed = closed;
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "cover={s}", .{if (closed) "closed" else "open"});
    }
    if (std.mem.eql(u8, cmd, "xu316.stream")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const fmt_s = it.next() orelse return error.InvalidArg;
        const rate_s = it.next() orelse return error.InvalidArg;
        if (it.next() != null) return error.InvalidArg;
        const fmt = std.meta.stringToEnum(ics.xu316.Uac2Format, fmt_s) orelse return error.InvalidArg;
        const rate = std.meta.stringToEnum(ics.xu316.Uac2Rate, rate_s) orelse return error.InvalidArg;
        self.xu316.setHostStream(fmt, rate);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "{s}:{d}Hz", .{ fmt.label(), rate.hz() });
    }
    if (std.mem.eql(u8, cmd, "xu316.volume")) {
        var it = std.mem.splitScalar(u8, arg, ',');
        const vol = try std.fmt.parseInt(u8, it.next() orelse return error.InvalidArg, 10);
        const muted = if (it.next()) |muted_s| try parseBoolArg(muted_s) else false;
        if (it.next() != null) return error.InvalidArg;
        self.xu316.setHostVolume(vol, muted);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "vol={d},muted={}", .{ vol, muted });
    }
    if (std.mem.eql(u8, cmd, "faults.clear")) {
        self.amp.clearFaults();
        self.dac.clearDcFault();
        self.ext_audio_fault_n = true;
        self.amp.pins.audio_fault_n = true;
        self.u301_epd_iso.settle_violation_count = 0;
        self.u304_tp_iso.settle_violation_count = 0;
        self.u404_audio_iso.settle_violation_count = 0;
        self.u424_dac_iso.settle_violation_count = 0;
        self.cam_iso.settle_violation_count = 0;
        self.epd.hv_not_ready_faults = 0;
        self.pmic.seq_fault_count = 0;
        self.pmic.clearIsolationFaults();
        self.pmic.setNackFault(false);
        self.u301_epd_iso.clearFaults();
        self.u304_tp_iso.clearFaults();
        self.u404_audio_iso.clearFaults();
        self.u424_dac_iso.clearFaults();
        self.touch.clearIsolationFaults();
        self.therm.setStuckLowFault(false);
        self.amp.pins.audio_therm_alert_n = self.therm.alertNPin();
        self.bt.seq_violation_count = 0;
        self.fl_drv.clearFaults();
        self.cam_iso.clearFaults();
        self.sd.clearFaults();
        self.wifi.clearFault();
        self.als.injectCrcFault(false);
        self.accel.clearDrop();
        self.xu316.clearFault();
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return std.fmt.bufPrint(out_buf, "cleared", .{});
    }
    return error.UnknownCommand;
}
