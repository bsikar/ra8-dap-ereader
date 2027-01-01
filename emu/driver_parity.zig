//! Live `ra8p1` RIIC & GPIO board parity tests for Phase 4 virtual ICs:
//! `OPT4001` (`0x44`), `LIS2DTW12` (`0x18`), `XU316` (`0x42`), and `DRV5032`
//! Hall cover (`COVER_INT_N` `P412`), exercised through `Mounted.control`,
//! RIIC bus devices, GPIO pin levels, and `TelemetrySink` (`dropped == 0`).
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const e2e = @import("e2e_boot.zig");
const mcp_main = @import("mcp_main.zig");
const ics = board.ics;
const pins = board.pins;

fn riicWriteRead(
    brd: *ra8.board.board.Board,
    addr: u7,
    tx: []const u8,
    rx: []u8,
) !void {
    const dev = board.findI2cDevice(brd, addr) orelse return error.DeviceNotFound;
    if (!dev.acks()) return error.Nack;
    for (tx) |b| dev.write(b);
    if (rx.len > 0) {
        const n = dev.read(rx);
        if (n != rx.len) return error.ShortRead;
    }
    dev.stop();
}

test "Phase 4 virtual ICs (OPT4001, LIS2DTW12, XU316, Hall cover) mount on ra8p1 RIIC/GPIO with zero dropped telemetry" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    var out_buf: [128]u8 = undefined;

    // 1. OPT4001 (0x44): device ID + als.lux knob + 4-bit CRC over RIIC.
    var word_be: [2]u8 = undefined;
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.device_id}, &word_be);
    try std.testing.expectEqual(ics.opt4001.default_device_id_word, std.mem.readInt(u16, &word_be, .big));

    _ = try mounted.control("als.lux", "240", &out_buf);
    var res_hi: [2]u8 = undefined;
    var res_lo: [2]u8 = undefined;
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_h}, &res_hi);
    try riicWriteRead(brd, ics.opt4001.address, &.{ics.opt4001.reg.result_l}, &res_lo);
    const hi = std.mem.readInt(u16, &res_hi, .big);
    const lo = std.mem.readInt(u16, &res_lo, .big);
    const exp: u4 = @truncate(hi >> 12);
    const mant: u20 = (@as(u20, hi & 0x0FFF) << 8) | ((lo >> 8) & 0xFF);
    const cnt: u4 = @truncate((lo >> 4) & 0x0F);
    const crc: u4 = @truncate(lo & 0x0F);
    try std.testing.expectEqual(ics.opt4001.computeSampleCrc(exp, mant, cnt), crc);
    try std.testing.expectEqual(@as(u32, 240), ics.opt4001.decodeMilliLux(hi, lo) / 1000);

    // 2. LIS2DTW12 (0x18): 0x44 WHO_AM_I + accel.orientation & accel.drop over RIIC.
    var id1: [1]u8 = undefined;
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.who_am_i}, &id1);
    try std.testing.expectEqual(ics.lis2dtw12.expected_who_am_i, id1[0]);

    _ = try mounted.control("accel.orientation", "landscape_cw", &out_buf);
    var axes_raw: [6]u8 = undefined;
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &axes_raw);
    const x_mg = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, axes_raw[0..2], .little), .g4);
    try std.testing.expect(x_mg >= 990 and x_mg <= 1010);

    _ = try mounted.control("accel.drop", "freefall", &out_buf);
    try riicWriteRead(brd, ics.lis2dtw12.address, &.{ics.lis2dtw12.reg.out_x_l}, &axes_raw);
    const ff_x = ics.lis2dtw12.decodeAxisMg(std.mem.readInt(u16, axes_raw[0..2], .little), .g4);
    try std.testing.expect(ff_x < 100);
    _ = try mounted.control("accel.drop", "clear", &out_buf);

    // 3. DRV5032 Hall cover -> active-low COVER_INT_N (P412).
    try std.testing.expect(brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));
    _ = try mounted.control("cover.set", "closed", &out_buf);
    try std.testing.expect(!brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));
    _ = try mounted.control("cover.set", "open", &out_buf);
    try std.testing.expect(brd.pins.pinLevel(pins.cover_int_n.port, pins.cover_int_n.pin));

    // 4. XU316 (0x42): enable AUDIO_DIG_EN (U404 isolator), then verify heartbeat + UAC2 knobs + XU_INT_N.
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    var xu_id: [3]u8 = undefined;
    try riicWriteRead(brd, ics.xu316.address, &.{ics.xu316.reg.magic}, &xu_id);
    try std.testing.expectEqual(ics.xu316.expected_magic, xu_id[0]);
    try std.testing.expectEqual(ics.xu316.expected_protocol_ver, xu_id[1]);
    try std.testing.expect((xu_id[2] & ics.xu316.reg.status_ready_bit) != 0);

    _ = try mounted.control("xu316.stream", "dsd_native,dsd512", &out_buf);
    _ = try mounted.control("xu316.volume", "20,1", &out_buf);
    try std.testing.expect(!brd.pins.pinLevel(pins.xu_int_n.port, pins.xu_int_n.pin));

    try riicWriteRead(brd, ics.xu316.address, &.{ ics.xu316.reg.command, ics.xu316.reg.cmd_apply_clock }, &.{});
    (board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult).syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.xu_int_n.port, pins.xu_int_n.pin));

    // 5. Structured telemetry has all Phase 4 keys and ZERO dropped entries.
    const sinfo = ra8.session.custom_part.sessionInfo(brd);
    try std.testing.expectEqual(@as(u32, 0), sinfo.telemetry.dropped);
    try std.testing.expectEqual(@as(u64, 240), (sinfo.telemetry.find("als", "lux") orelse return error.TestUnexpectedResult).value.uint);
    try std.testing.expectEqualStrings("landscape_cw", (sinfo.telemetry.find("accel", "orientation") orelse return error.TestUnexpectedResult).value.text);
    try std.testing.expectEqual(false, (sinfo.telemetry.find("cover", "closed") orelse return error.TestUnexpectedResult).value.boolean);
    try std.testing.expectEqual(@as(u64, 22_579_200), (sinfo.telemetry.find("xu316", "sample_rate_hz") orelse return error.TestUnexpectedResult).value.uint);
    try std.testing.expectEqual(true, (sinfo.telemetry.find("xu316", "host_muted") orelse return error.TestUnexpectedResult).value.boolean);
}

test "Board RIIC/GPIO parity: TPS651851 PWRUP standby, TPS25751S INT_MASK1/4CC/BQ25798 clamp, and U328 isolation" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;

    // 1. TPS651851 (0x68): drive PERIPH_5V_EN (U301 isolator) + EPD_WAKEUP + EPD_PWRUP,
    //    verify PWRGOOD=high, then drop EPD_PWRUP=low -> HV drops cleanly while I2C stays awake.
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    st.pmic.setPins(true, true, true, true);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));

    st.pmic.setPins(true, true, false, false);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(!brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    var rev: [1]u8 = undefined;
    try riicWriteRead(brd, ics.tps651851.address, &.{ics.tps651851.reg.revid}, &rev);
    try std.testing.expectEqual(ics.tps651851.default_rev_id, rev[0]);

    // 2. TPS25751S (0x20): INT_MASK1 readback + async 4CC I2Cw proxy clamping BQ25798 ICHG (2560 -> 2000 mA).
    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ ics.tps25751s.reg.int_mask1, 4, 0x05, 0x00, 0x00, 0x00 }, &.{});
    var mask_rx: [5]u8 = undefined;
    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ics.tps25751s.reg.int_mask1}, &mask_rx);
    try std.testing.expectEqual(@as(u32, 0x0000_0005), std.mem.readInt(u32, mask_rx[1..5], .little));

    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{
        ics.tps25751s.reg.data1, 5, ics.bq25798.address, 3, ics.bq25798.reg.ichg_hi, 0x01, 0x00,
    }, &.{});
    try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ ics.tps25751s.reg.cmd1, 4, 'I', '2', 'C', 'w' }, &.{});
    var cmd_rx: [5]u8 = @splat(0xFF);
    for (0..8) |_| {
        try riicWriteRead(brd, ics.tps25751s.port_a_address, &.{ics.tps25751s.reg.cmd1}, &cmd_rx);
        if (std.mem.eql(u8, cmd_rx[1..5], &.{ 0, 0, 0, 0 })) break;
    }
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, cmd_rx[1..5]);
    try std.testing.expectEqual(@as(u16, 2000), st.charger.ichg_limit_ma);

    // 3. Camera U328 PCA9306 isolation: accessing IMX708 (0x1A) while CAM_PWR_EN=low must NACK & flag violation.
    var imx_id: [2]u8 = undefined;
    try std.testing.expectError(error.Nack, riicWriteRead(brd, ics.camera.imx708_address, &.{ 0x00, 0x16 }, &imx_id));
    try std.testing.expect(st.cam_iso.hasViolation());
}

test "Full 25-part Rev 1.1 parity: all RIIC/UART/SPI/PWM/SDHI/GPIO parts, 15 ms TPS651851 ramp, U404 TCA9617B and U316 errata" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e.cpu0_elf_path,
        e2e.cpu0_vector_vaddr,
        e2e.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const brd = opened.board();
    const mounted = if (brd.custom_part) |*p| p else return error.TestUnexpectedResult;
    const st = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    var ctl: [128]u8 = undefined;

    // 1. RIIC2 (I2C_PWR): MAX17261 (0x36), TMP1075 (0x49), TPS25751S A/B (0x20/0x21), TPS61052 (0x33), TPS651851 (0x68).
    var gauge_id: [2]u8 = undefined;
    try riicWriteRead(brd, ics.max17261.address, &.{ics.max17261.reg.dev_name}, &gauge_id);
    try std.testing.expectEqual(@as(u16, 0x4033), std.mem.readInt(u16, &gauge_id, .little));

    var tmp_id: [2]u8 = undefined;
    try riicWriteRead(brd, ics.tmp1075.address, &.{ics.tmp1075.reg.die_id}, &tmp_id);
    try std.testing.expectEqual(ics.tmp1075.default_die_id, std.mem.readInt(u16, &tmp_id, .big));

    var pd_b_mode: [5]u8 = undefined;
    try riicWriteRead(brd, ics.tps25751s.port_b_address, &.{ics.tps25751s.reg.mode}, &pd_b_mode);
    try std.testing.expectEqualStrings("APP ", pd_b_mode[1..5]);

    var flash_cfg: [1]u8 = undefined;
    try riicWriteRead(brd, ics.camera.tps61052_address, &.{0x01}, &flash_cfg);

    // 2. TPS651851 15 ms silicon HV ramp latency + U301 isolator gate.
    st.pmic.setHvRampDelayNs(ics.tps651851.default_hv_ramp_ns);
    board.driveGpioOutput(&brd.pins, pins.periph_5v_en, true);
    st.pmic.setPinsAt(true, true, true, true, 10_000_000);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(!brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    st.pmic.tick(10_000_000 + ics.tps651851.default_hv_ramp_ns - 1);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(!brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    st.pmic.tick(10_000_000 + ics.tps651851.default_hv_ramp_ns);
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.epd_pwrgood.port, pins.epd_pwrgood.pin));
    st.pmic.setHvRampDelayNs(0);

    // 3. RIIC0 (I2C_SENS): TT21100 (0x24 behind U304), ES9039Q2M (0x48 behind U404+U424), TLV320ADC5120 (0x4E behind U404).
    board.driveGpioOutput(&brd.pins, pins.tp_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.tp_xres_n, true);
    var tp_desc: [30]u8 = undefined;
    try riicWriteRead(brd, ics.tt21100.address, &.{ 0x01, 0x00 }, &tp_desc);
    try std.testing.expectEqual(@as(u16, 30), std.mem.readInt(u16, tp_desc[0..2], .little));

    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    try std.testing.expectEqual(ics.pca9306.IsolatorKind.tca9617b, st.u404_audio_iso.kind);
    var dac_id: [1]u8 = undefined;
    try riicWriteRead(brd, ics.es9039q2m.address, &.{ics.es9039q2m.reg.chip_id}, &dac_id);
    try std.testing.expectEqual(ics.es9039q2m.default_chip_id, dac_id[0]);
    var adc_cfg: [1]u8 = undefined;
    try riicWriteRead(brd, ics.tlv320adc5120.address, &.{0x00}, &adc_cfg);

    // 4. Rev 1 errata injection: U404 TCA9617B V_OLB conflict NACKs audio I2C; U316 short asserts AUDIO_FAULT_N LOW.
    st.u404_audio_iso.inject_volb_conflict = true;
    try std.testing.expectError(error.Nack, riicWriteRead(brd, ics.es9039q2m.address, &.{ics.es9039q2m.reg.chip_id}, &dac_id));
    try std.testing.expect(st.u404_audio_iso.volb_errata_fault_count >= 1);
    st.u404_audio_iso.inject_volb_conflict = false;
    st.u404_audio_iso.clearFaults();

    st.u316_short_errata = true;
    st.refreshAmpPowerInterlock();
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(!brd.pins.pinLevel(pins.audio_fault_n.port, pins.audio_fault_n.pin));
    st.u316_short_errata = false;
    st.refreshAmpPowerInterlock();
    st.syncInputsToGpio(&brd.pins);
    try std.testing.expect(brd.pins.pinLevel(pins.audio_fault_n.port, pins.audio_fault_n.pin));

    // 5. RIIC1 (IIC1_CAM behind U328): IMX708 (0x1A) + DW9807 (0x0C) + optional OV5640 (0x3C).
    board.driveGpioOutput(&brd.pins, pins.cam_pwr_en, true);
    st.now_ns = ics.pca9306.u328_cam_settle_ns + 1_000_000;
    var imx_id: [2]u8 = undefined;
    try riicWriteRead(brd, ics.camera.imx708_address, &.{ 0x00, 0x16 }, &imx_id);
    try std.testing.expectEqual(@as(u16, 0x0708), std.mem.readInt(u16, &imx_id, .big));
    var vcm_rx: [2]u8 = undefined;
    try riicWriteRead(brd, ics.camera.dw9807_address, &.{0x03}, &vcm_rx);

    // 6. Non-I2C parts: ED060KHE/SPI1, TPS61165/GPT10, microSD/U103 20 ms ramp, ESP32-C6, FSC-BT1058, AmpRelay, LTC2954.
    board.driveGpioOutput(&brd.pins, pins.epd_wakeup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_pwrup, true);
    board.driveGpioOutput(&brd.pins, pins.epd_vcom_ctrl, true);
    _ = try mounted.control("epd.fill", "7", &ctl);
    try std.testing.expectEqualStrings("ok=true,refreshes=1", try mounted.control("epd.refresh", "gc16", &ctl));
    _ = try mounted.control("frontlight.set", "400,300,25000", &ctl);
    try std.testing.expectEqual(@as(u32, 25_000), st.fl_drv.pwm_freq_hz);

    const t_sd = st.now_ns;
    st.sd.setControlPinsAt(true, true, t_sd);
    try std.testing.expect(!st.sd.readyPin());
    st.sd.tick(t_sd + ics.sdcard.default_ready_delay_ns);
    try std.testing.expect(st.sd.readyPin());

    _ = try mounted.control("wifi.telemetry", "-58,-94,6,143", &ctl);
    _ = try mounted.control("bt.link", "-64,4,26,92,LDAC,990,85", &ctl);
    _ = try mounted.control("amp.jack", "0,1", &ctl);
    try std.testing.expect(!brd.pins.pinLevel(pins.hp_jack_det_44_n.port, pins.hp_jack_det_44_n.pin));
    try std.testing.expect(st.pwr_ctl.mainPwrEn());
}
