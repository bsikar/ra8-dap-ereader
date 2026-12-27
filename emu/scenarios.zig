//! Automated Rev 1.1 end-to-end safety-invariant and recovery scenario suite
//! running live through `ra8.session.openWithRegistry` on `ra8p1` + `ereader`.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const ics = board.ics;
const pins = board.pins;

pub fn buildMinimalArmElf() [256]u8 {
    var buf: [256]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 2, .little);
    std.mem.writeInt(u16, buf[18..20], 40, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 0x0200_0041, .little);
    std.mem.writeInt(u32, buf[28..32], 52, .little);
    std.mem.writeInt(u16, buf[40..42], 52, .little);
    std.mem.writeInt(u16, buf[42..44], 32, .little);
    std.mem.writeInt(u16, buf[44..46], 1, .little);
    std.mem.writeInt(u32, buf[52..56], 1, .little);
    std.mem.writeInt(u32, buf[56..60], 0x80, .little);
    std.mem.writeInt(u32, buf[60..64], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[64..68], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[68..72], 0x80, .little);
    std.mem.writeInt(u32, buf[72..76], 0x80, .little);
    std.mem.writeInt(u32, buf[76..80], 5, .little);
    std.mem.writeInt(u32, buf[0x80..0x84], 0x2201_0000, .little);
    std.mem.writeInt(u32, buf[0x84..0x88], 0x0200_0041, .little);
    std.mem.writeInt(u16, buf[0xC0..0xC2], 0xE7FE, .little);
    return buf;
}

fn hasFaultCode(frep: *const ra8.session.custom_part.FaultReport, code: []const u8) bool {
    for (frep.faults.items()) |f| {
        if (std.mem.eql(u8, f.code, code)) return true;
    }
    return false;
}

test "scenario 1: RIIC I2C discovery, TPS25751->BQ25798 4CC proxy, and SCI5 BT AT commands" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

    // TPS651851 (0x68) isolated until PERIPH_5V_EN=1 (U301) and sleeps until EPD_WAKEUP=1
    const pmic_dev = board.findI2cDevice(brd, ics.tps651851.address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!pmic_dev.acks());
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    try std.testing.expect(!pmic_dev.acks());
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    try std.testing.expect(pmic_dev.acks());
    pmic_dev.write(ics.tps651851.reg.revid);
    var rx: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), pmic_dev.read(rx[0..1]));
    try std.testing.expectEqual(ics.tps651851.default_rev_id, rx[0]);
    pmic_dev.stop();

    // ES9039Q2M (0x48) isolated until AUDIO_DIG_EN & AUDIO_AUX_EN high
    const dac_dev = board.findI2cDevice(brd, ics.es9039q2m.address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!dac_dev.acks());
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    try std.testing.expect(dac_dev.acks());
    dac_dev.write(ics.es9039q2m.reg.chip_id);
    try std.testing.expectEqual(@as(usize, 1), dac_dev.read(rx[0..1]));
    try std.testing.expectEqual(ics.es9039q2m.default_chip_id, rx[0]);
    dac_dev.stop();

    // MAX17261 (0x36) always-on
    const fg_dev = board.findI2cDevice(brd, ics.max17261.address) orelse return error.TestUnexpectedResult;
    fg_dev.write(ics.max17261.reg.dev_name);
    try std.testing.expectEqual(@as(usize, 2), fg_dev.read(rx[0..2]));
    try std.testing.expectEqual(ics.max17261.default_dev_name, std.mem.readInt(u16, rx[0..2], .little));
    fg_dev.stop();

    // TPS25751S Port A (0x20) proxies BQ25798 (0x6B) PART_INFO via async I2Cr 4CC
    const pd_dev = board.findI2cDevice(brd, ics.tps25751s.port_a_address) orelse return error.TestUnexpectedResult;
    for ([_]u8{ ics.tps25751s.reg.data1, 3, ics.bq25798.address, ics.bq25798.reg.part_info, 1 }) |b| pd_dev.write(b);
    pd_dev.stop();
    for ([_]u8{ ics.tps25751s.reg.cmd1, 4, 'I', '2', 'C', 'r' }) |b| pd_dev.write(b);
    pd_dev.stop();
    var cmd_rx: [5]u8 = @splat(0xFF);
    for (0..8) |_| {
        pd_dev.write(ics.tps25751s.reg.cmd1);
        _ = pd_dev.read(&cmd_rx);
        pd_dev.stop();
        if (std.mem.eql(u8, cmd_rx[1..5], &.{ 0, 0, 0, 0 })) break;
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, cmd_rx[1..5]);
    pd_dev.write(ics.tps25751s.reg.data1);
    _ = pd_dev.read(&rx);
    pd_dev.stop();
    try std.testing.expectEqual(@as(u8, 0x00), rx[1]);
    try std.testing.expectEqual(ics.bq25798.default_part_info, rx[2]);

    // FSC-BT1058 UART AT stub on SCI5
    board.driveGpioOutput(&brd.pins, pins.bt_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.bt_reset_n, true);
    board.driveGpioOutput(&brd.pins, pins.bt_sys_ctrl, true);
    const bt_uart = brd.serial.channels[ics.fsc_bt1058.sci_channel].device orelse return error.TestUnexpectedResult;
    _ = bt_uart.feed('A');
    _ = bt_uart.feed('T');
    try std.testing.expect(std.mem.indexOf(u8, bt_uart.feed('\r'), "OK") != null);
}

test "scenario 2: 1072x1448 EPD refresh, HV readiness guard, TPS61165 frontlight cap, and TT21100 touch" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var ctl: [64]u8 = undefined;

    // Refresh before HV power-up fails and flags EPD_HV_NOT_READY
    try std.testing.expectEqualStrings("ok=false,refreshes=0", try mounted.control("epd.refresh", "gc16", &ctl));
    try std.testing.expect(hasFaultCode(&ra8.session.custom_part.faultReport(brd), "EPD_HV_NOT_READY"));

    // Power up PERIPH_5V_EN + TPS651851 HV rails + VCOM, clear fault, stage gray=6 and commit GC16
    _ = try mounted.control("faults.clear", "", &ctl);
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));

    _ = try mounted.control("epd.fill", "6", &ctl);
    try std.testing.expectEqualStrings("ok=true,refreshes=1", try mounted.control("epd.refresh", "gc16", &ctl));

    var frame_head: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 16), mounted.copyDisplayFrame(&frame_head));
    try std.testing.expectEqual(@as(u8, 0x66), frame_head[0]);

    // Frontlight cap violation (1000/1000 @ 25kHz -> >650mW) & flicker violation (1kHz), then recovery
    _ = try mounted.control("frontlight.set", "1000,1000,1000", &ctl);
    const fl_frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(hasFaultCode(&fl_frep, "FL_POWER_CAP_EXCEEDED"));
    try std.testing.expect(hasFaultCode(&fl_frep, "FL_PWM_FLICKER_FREQ"));

    _ = try mounted.control("faults.clear", "", &ctl);
    _ = try mounted.control("frontlight.set", "600,400,25000", &ctl);
    const snap = mounted.displaySnapshot() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u16, 1072), snap.width);
    try std.testing.expectEqual(@as(u16, 1448), snap.height);
    try std.testing.expect(snap.frontlight.enabled);
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasAny());

    // Multi-touch injection asserts active-low TP_INT_N
    board.driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.tp_xres_n, true);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = 400, .y = 800, .pressure = 220 }));
    try std.testing.expect(!brd.pins.pinLevel(pins.tp_int_n.port, pins.tp_int_n.pin));
}

test "scenario 3: K404/K405 safe relay switching vs hot-switch, HV-on-SE, rail, wet-jack, battery-cap & recovery" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var ctl: [64]u8 = undefined;

    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, false);
    board.driveGpioOutput(&brd.pins, pins.audio_out_sel, true);
    board.driveGpioOutput(&brd.pins, pins.audio_hp_rail_sel, true);
    board.driveGpioOutput(&brd.pins, pins.audio_desk_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, true);

    const safe_info = ra8.session.custom_part.sessionInfo(brd);
    const safe_audio = safe_info.audio orelse return error.TestUnexpectedResult;
    try std.testing.expect(safe_audio.relays_safe);
    try std.testing.expectEqualStrings("desktop_12v", safe_audio.amp_mode);

    // Unsafe hot-switch back to 3.5mm SE while unmuted + HV active
    board.driveGpioOutput(&brd.pins, pins.audio_out_sel, false);
    const frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(frep.hasCritical());
    try std.testing.expect(hasFaultCode(&frep, "RELAY_HOT_SWITCH"));
    try std.testing.expect(hasFaultCode(&frep, "HV_ON_SE_VIOLATION"));

    var json_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_buf.deinit();
    try ra8.session.custom_part.writeFaultReportJson(&frep, &json_buf.writer);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "RELAY_HOT_SWITCH") != null);

    // Safe mute + disable desk + wet 4.4mm jack + battery overcurrent + thermal lockout + rail hot-switch
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, false);
    board.driveGpioOutput(&brd.pins, pins.audio_desk_en, false);
    _ = try mounted.control("faults.clear", "", &ctl);
    _ = try mounted.control("battery.set", "50,7400,-3500", &ctl);
    _ = try mounted.control("thermal.temp_mc", "85000", &ctl);
    _ = try mounted.control("amp.moisture", "3300,1500", &ctl);

    board.driveGpioOutput(&brd.pins, pins.audio_out_sel, true);
    board.driveGpioOutput(&brd.pins, pins.audio_desk_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_hp_rail_sel, false);
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, true);

    const multi = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(hasFaultCode(&multi, "THERMAL_LOCKOUT_VIOLATION"));
    try std.testing.expect(hasFaultCode(&multi, "RAIL_HOT_SWITCH"));
    try std.testing.expect(hasFaultCode(&multi, "WET_JACK_ENERGIZE"));
    try std.testing.expect(hasFaultCode(&multi, "BATT_OVERCURRENT_CAP"));

    // Recovery: mute, cool below LLIM (75C), dry jack, restore normal current
    board.driveGpioOutput(&brd.pins, pins.audio_mute_relay_n, false);
    board.driveGpioOutput(&brd.pins, pins.audio_desk_en, false);
    _ = try mounted.control("thermal.temp_mc", "40000", &ctl);
    _ = try mounted.control("amp.moisture", "3300,3300", &ctl);
    _ = try mounted.control("battery.set", "80,7800,-400", &ctl);
    _ = try mounted.control("faults.clear", "", &ctl);
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasAny());
}

test "scenario 4: U328 PCA9306 camera isolation violation, power-up recovery, and DW9807 AF convergence" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    var ctl: [64]u8 = undefined;

    // Accessing IMX708 (0x1A) while CAM_PWR_EN is LOW violates U328 PCA9306 isolation
    const imx_dev = board.findI2cDevice(brd, ics.camera.imx708_address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!imx_dev.acks());
    try std.testing.expect(hasFaultCode(&ra8.session.custom_part.faultReport(brd), "CAM_I2C_ISOLATION_VIOLATION"));

    // Power up PERIPH_5V_EN + CAM_PWR_EN -> clear fault -> verify IMX708 & OV5640 IDs over RIIC
    _ = try mounted.control("faults.clear", "", &ctl);
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    board.driveGpioOutput(&brd.pins, pins.cam_pwr_en, true);
    try std.testing.expect(imx_dev.acks());
    var id: [2]u8 = undefined;
    imx_dev.write(0x00);
    imx_dev.write(0x16);
    try std.testing.expectEqual(@as(usize, 2), imx_dev.read(&id));
    try std.testing.expectEqual(@as(u8, 0x07), id[0]);
    try std.testing.expectEqual(@as(u8, 0x08), id[1]);
    imx_dev.stop();

    // Configure AF target = 640 and sweep DW9807 via RIIC to converge onto peak sharpness
    _ = try mounted.control("cam.af_target", "640", &ctl);
    const vcm_dev = board.findI2cDevice(brd, ics.camera.dw9807_address) orelse return error.TestUnexpectedResult;
    vcm_dev.write(0x02);
    vcm_dev.write(0x00);
    vcm_dev.stop();

    var best_code: u10 = 0;
    var best_score: u32 = 0;
    var step: u32 = 0;
    while (step < 1024) : (step += 16) {
        const code: u10 = @intCast(step);
        vcm_dev.write(0x03);
        vcm_dev.write(@truncate(code >> 8));
        vcm_dev.write(@truncate(code & 0xFF));
        vcm_dev.stop();
        const score = st.imx708.afSharpnessScore(st.dw9807.vcm_position);
        if (score > best_score) {
            best_score = score;
            best_code = code;
        }
    }
    try std.testing.expectEqual(@as(u10, 640), best_code);

    var frame: [32 * 16]u8 = undefined;
    try std.testing.expectEqual(frame.len, st.imx708.captureGray8Frame(&frame, 32, 16, best_code));
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasAny());
}

test "scenario 5: LTC2954 power button, virtual SD fixtures & hot-eject, ESP32-C6 Wi-Fi, and full telemetry" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    var ctl: [64]u8 = undefined;

    // 1. LTC2954 hold KILL#, test short press, long press soft-shutdown, and power-cycle recovery
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    try std.testing.expectEqualStrings("short_press:running", try mounted.control("power.button_ms", "150", &ctl));
    try std.testing.expect(!brd.pins.pinLevel(pins.power_button_n.port, pins.power_button_n.pin));
    try std.testing.expectEqualStrings("long_press:soft_shutdown_pending", try mounted.control("power.button_ms", "2000", &ctl));
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, false);
    try std.testing.expectEqual(ics.ltc2954.PowerState.powered_off_clean, st.pwr_ctl.state);
    _ = try mounted.control("power.cycle", "", &ctl);
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

    // 2. Virtual SD fixtures + U103 20 ms SD_READY delay + sector R/W + unsafe hot-eject fault + recovery
    board.driveGpioOutput(&brd.pins, pins.sd_pwr_en, true);
    try std.testing.expect(!brd.pins.pinLevel(pins.sd_ready.port, pins.sd_ready.pin));
    st.sd.tick(ics.sdcard.default_ready_delay_ns);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.sd_ready.port, pins.sd_ready.pin));
    board.driveGpioOutput(&brd.pins, pins.sd_io_req, true);
    const epub = st.sd.findFixture("/books/alice.epub") orelse return error.TestUnexpectedResult;
    var sec: [ics.sdcard.sector_size]u8 = @splat(0);
    try st.sd.readSector(epub.start_lba, &sec);
    try std.testing.expect(std.mem.startsWith(u8, &sec, "PK"));
    _ = try mounted.control("sd.present", "0", &ctl);
    try std.testing.expect(hasFaultCode(&ra8.session.custom_part.faultReport(brd), "SD_UNSAFE_HOT_EJECT"));
    board.driveGpioOutput(&brd.pins, pins.sd_io_req, false);
    board.driveGpioOutput(&brd.pins, pins.sd_pwr_en, false);
    _ = try mounted.control("sd.present", "1", &ctl);

    // 3. ESP32-C6 2.4 GHz Wi-Fi scan/connect/TLS + disconnect fault + recovery
    board.driveGpioOutput(&brd.pins, pins.wifi_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.radio_reset_req_n, true);
    _ = try st.wifi.scan();
    try st.wifi.connect("RA8-Lab-2G", "securepass123");
    try st.wifi.openTlsSession("opds.example.org");
    _ = try mounted.control("wifi.fault", "drop", &ctl);
    try std.testing.expect(hasFaultCode(&ra8.session.custom_part.faultReport(brd), "WIFI_UNEXPECTED_DISCONNECT"));
    _ = try mounted.control("wifi.fault", "clear", &ctl);
    try st.wifi.connect("RA8-Lab-2G", "securepass123");

    // 4. PD desktop + battery + thermal + DAC telemetry with zero dropped entries
    _ = try mounted.control("faults.clear", "", &ctl);
    _ = try mounted.control("pd.contract", "15000,3000", &ctl);
    _ = try mounted.control("battery.set", "88,7950,1400", &ctl);
    _ = try mounted.control("thermal.temp_mc", "41500", &ctl);

    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expectEqualStrings("pd_desktop_ready", (sinfo.telemetry.find("pd", "mode") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expectEqualStrings("connected", (sinfo.telemetry.find("wifi", "state") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expectEqualStrings("running", (sinfo.telemetry.find("power_ctl", "state") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expectEqual(@as(u64, 3), (sinfo.telemetry.find("sdcard", "fixtures") orelse return error.TestUnexpectedResult).value.uint);

    var json_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_buf.deinit();
    try ra8.session.custom_part.writeSessionInfoJson(&sinfo, &json_buf.writer);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "\"pd_desktop_ready\"") != null);
}

test "scenario 6: control validates strict schemas, refreshes GPIO/amp interlocks, and bounds telemetry/touch" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out: [128]u8 = undefined;

    // 1. Malformed boolean and trailing CSV arguments fail closed with InvalidArg.
    try std.testing.expectError(error.InvalidArg, mounted.control("pd.wet", "bogus", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("pd.wet", "", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("thermal.stuck_low", "yes", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("pmic.nack", "2", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("als.crc_fault", "maybe", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("sd.present", "nope", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("xu316.volume", "10,bogus", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("pd.contract", "15000,3000,extra", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("battery.set", "80,7800,-500,extra", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("frontlight.set", "200,200,25000,extra", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("amp.moisture", "100,100,extra", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("xu316.stream", "pcm32,r96k,extra", &out));
    try std.testing.expectError(error.InvalidArg, mounted.control("xu316.volume", "10,1,extra", &out));
    try std.testing.expectError(error.UnknownCommand, mounted.control("no.such.cmd", "1", &out));

    // Tiny response buffer returns NoSpaceLeft cleanly without corrupting state.
    var tiny: [2]u8 = undefined;
    try std.testing.expectError(error.NoSpaceLeft, mounted.control("pd.wet", "0", &tiny));

    // 2. faults.clear restores EPD_PWRGOOD and AUDIO_THERM_ALERT_N on GPIO and amp pins.
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    try std.testing.expect(brd.pins.pinLevel(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin));

    _ = try mounted.control("pmic.nack", "1", &out);
    _ = try mounted.control("thermal.stuck_low", "1", &out);
    try std.testing.expect(!brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    try std.testing.expect(!brd.pins.pinLevel(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin));

    _ = try mounted.control("faults.clear", "", &out);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    try std.testing.expect(brd.pins.pinLevel(pins.audio_therm_alert_n.port, pins.audio_therm_alert_n.pin));

    // 3. battery.set + pd.contract + pd.wet propagate battery_overcurrent immediately to amp monitor.
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_out_sel, true); // 4.4mm BAL
    board.driveGpioOutput(&brd.pins, pins.audio_hp_rail_sel, true);
    board.driveGpioOutput(&brd.pins, pins.audio_desk_en, true);
    _ = try mounted.control("pd.contract", "15000,3000", &out);
    _ = try mounted.control("battery.set", "70,7600,-3500", &out);
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasAny());

    // Wet-port fault disconnects PD while battery discharge > 3.0A -> immediate J201 cap fault.
    _ = try mounted.control("pd.wet", "1", &out);
    const wet_frep = ra8.session.custom_part.faultReport(brd);
    try std.testing.expect(hasFaultCode(&wet_frep, "BATT_OVERCURRENT_CAP"));
    try std.testing.expect(hasFaultCode(&wet_frep, "USB_WET_PORT_FAULT"));

    // 4. Telemetry stays within TelemetrySink bounds with zero drops and non-empty labels.
    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expect(sinfo.is_custom);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expect(sinfo.telemetry.items().len > 0);
    for (sinfo.telemetry.items()) |entry| {
        try std.testing.expect(entry.subsystem.len > 0);
        try std.testing.expect(entry.key.len > 0);
    }

    // 5. Out-of-bounds touch points fail closed without asserting TP_INT_N.
    try std.testing.expect(!mounted.injectTouch(.{
        .id = 0,
        .x = board.epd_panel.width,
        .y = 10,
        .pressure = 128,
        .action = .down,
    }));
    try std.testing.expect(!mounted.injectTouch(.{
        .id = 0,
        .x = 10,
        .y = board.epd_panel.height,
        .pressure = 128,
        .action = .down,
    }));
    try std.testing.expect(brd.pins.pinLevel(pins.tp_int_n.port, pins.tp_int_n.pin));
}

test "scenario 7: real MCU bus wiring (RIIC0/1/2 isolation, SCI0 Wi-Fi AT, SDHI1, CEU, SSIE1, ADC_B)" {
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    const elf = buildMinimalArmElf();
    var opened = try ra8.session.openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf }, &reg, "ereader");
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    var out: [128]u8 = undefined;

    // 1. Per-channel RIIC0/1/2 bus isolation (no flat cross-bus leakage).
    try std.testing.expect(board.findI2cOnChannel(brd, 0, ics.es9039q2m.address) != null);
    try std.testing.expect(board.findI2cOnChannel(brd, 1, ics.es9039q2m.address) == null);
    try std.testing.expect(board.findI2cOnChannel(brd, 2, ics.es9039q2m.address) == null);
    try std.testing.expect(board.findI2cOnChannel(brd, 1, ics.camera.imx708_address) != null);
    try std.testing.expect(board.findI2cOnChannel(brd, 0, ics.camera.imx708_address) == null);
    try std.testing.expect(board.findI2cOnChannel(brd, 2, ics.max17261.address) != null);
    try std.testing.expect(board.findI2cOnChannel(brd, 0, ics.max17261.address) == null);

    // 2. ESP32-C6 wired onto real SCI0 UART with live AT engine + telemetry.
    board.driveGpioOutput(&brd.pins, pins.wifi_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.radio_reset_req_n, true);
    const wifi_uart = brd.serial.channels[ics.esp32_c6.sci_channel].device orelse return error.TestUnexpectedResult;
    _ = wifi_uart.feed('A');
    _ = wifi_uart.feed('T');
    try std.testing.expect(std.mem.indexOf(u8, wifi_uart.feed('\r'), "OK") != null);
    _ = try mounted.control("wifi.telemetry", "-58,-96,6,143", &out);
    try std.testing.expectEqual(@as(i8, -58), st.wifi.rssi_dbm);

    // 3. CEU FrameSource attached to IMX708 virtual sensor:
    //    dark in standby, live optical frame once MODE_SELECT (0x0100=1) is written over RIIC1.
    try std.testing.expectEqualStrings("IMX708", brd.capture.source.label);
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    board.driveGpioOutput(&brd.pins, pins.cam_pwr_en, true);
    var ceu_line: [64]u8 = @splat(0xAA);
    brd.capture.source.frame(1000, .{ .width = 64, .lines = 32 });
    brd.capture.source.fill(0, 0, &ceu_line);
    for (ceu_line) |px| try std.testing.expectEqual(@as(u8, 0), px);

    const imx_dev = board.findI2cOnChannel(brd, 1, ics.camera.imx708_address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(imx_dev.acks());
    imx_dev.write(0x01);
    imx_dev.write(0x00);
    imx_dev.write(0x01);
    imx_dev.stop();

    brd.capture.source.frame(2000, .{ .width = 64, .lines = 32 });
    brd.capture.source.fill(0, 0, &ceu_line);
    var non_zero: usize = 0;
    for (ceu_line) |px| {
        if (px != 0) non_zero += 1;
    }
    try std.testing.expect(non_zero > 0);

    // 4. SSIE1 TX tap -> ES9039Q2M PCM meter + RX source -> TLV320ADC5120.
    try std.testing.expect(brd.audio.channels[1].listener != null);
    try std.testing.expect(brd.audio.channels[1].rx_source != null);
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    const tx_tap = brd.audio.channels[1].listener.?;
    tx_tap.call(0x2000_0000);
    tx_tap.call(0xE000_0000);
    try std.testing.expect(st.dac.words_rx >= 2);
    const rx_src = brd.audio.channels[1].rx_source.?;
    try std.testing.expectEqual(@as(u32, 0), rx_src.next()); // asleep until SLEEP_CFG=0x81 over RIIC0
    const adc_dev = board.findI2cOnChannel(brd, 0, ics.tlv320adc5120.address) orelse return error.TestUnexpectedResult;
    try std.testing.expect(adc_dev.acks());
    adc_dev.write(ics.tlv320adc5120.reg.sleep_cfg);
    adc_dev.write(0x81);
    adc_dev.stop();
    adc_dev.write(ics.tlv320adc5120.reg.in_ch_en);
    adc_dev.write(0xC0);
    adc_dev.stop();
    _ = rx_src.next();
    try std.testing.expect(st.adc.words_tx >= 1);

    // 5. ADC_B ch 3 & 7 moisture channels reflect amp_relay divider voltages.
    _ = try mounted.control("amp.moisture", "3300,1650", &out);
    const sess = opened.session();
    try sess.setRunBudget(.cpu0, 16);
    _ = try sess.run(.cpu0, .run);
    const adc3 = try ra8.board.custom_part.hooks.readAdcCodeOn(&brd.adc, 3);
    const adc7 = try ra8.board.custom_part.hooks.readAdcCodeOn(&brd.adc, 7);
    try std.testing.expect(adc3 > 3500);
    try std.testing.expect(adc7 > 1800 and adc7 < 2300);

    // 6. SDHI1 card mounted & SD_CD_N active-low presence tracks sd.present.
    try std.testing.expect(st.sd.mounted_on_sdhi);
    try std.testing.expect(!brd.pins.pinLevel(pins.sd_cd_n.port, pins.sd_cd_n.pin));
    _ = try mounted.control("sd.present", "0", &out);
    try std.testing.expect(brd.pins.pinLevel(pins.sd_cd_n.port, pins.sd_cd_n.pin));
    _ = try mounted.control("sd.present", "1", &out);
    try std.testing.expect(!brd.pins.pinLevel(pins.sd_cd_n.port, pins.sd_cd_n.pin));
}
