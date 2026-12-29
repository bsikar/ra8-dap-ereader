//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Extracted board control primitives for `src/hw_services.zig`:
//! - `AudioRelaySequencer` (`>= 10 ms` mute settle before `K400..405` relay switching)
//! - `DebouncedButton` mechanical switch debouncer
//! - `TPS61052 @ 0x33` / `FLASH_STROBE` (`P206`) flash/torch controller (`<= 300 mA` cap)
//! - `capFrontlightPower` (`<= 650 mW` Rev 1.1 dual TPS61165 combined cap)
//! - `decodeFavoritesInto` in-place `FAV1` decoder (zero DTCM stack copy)
//! - `OPT4001`, `LIS2DTW12`, and physical active-LOW input helpers
//! - Anti-back-powering audio & EPD rail-drop guards.

const std = @import("std");
const board = @import("board");

pub const button_debounce_ms: u64 = 25;
pub const relay_mute_settle_ms: u64 = 10; // >= 10 ms mute settle before K400..405 switching

// Rev 1.1 dual TPS61165 frontlight parameters (R326/327 = 10 Ohm -> 20 mA max/string).
pub const fl_cool_vf_mv: u32 = 21_000; // 7 white LEDs in series
pub const fl_warm_vf_mv: u32 = 18_000; // 6 warm LEDs in series
pub const fl_max_string_ma: u32 = 20;
pub const fl_power_cap_mw: u32 = 650;

// Rev 1.1 TPS61052 @ 0x33 rear camera flash/torch caps.
pub const flash_max_ma: u16 = 300;
pub const torch_max_ma: u16 = 200;

pub fn ungateMstpBit(mmio: board.hal_mmio.MmioBus, reg_addr: usize, bit: u32) void {
    mmio.write32(reg_addr, mmio.read32(reg_addr) & ~bit);
    _ = mmio.read32(reg_addr);
    mmio.barrier();
}

/// In-place `FAV1` decoder writing directly into caller-owned `out` (zero 1 KiB
/// by-value `FavoritesStore` stack copy on CPU0's 32 KiB DTCM stack). Leaves `out`
/// unmodified on any validation error.
pub noinline fn decodeFavoritesInto(data: []const u8, out: *board.dap_extras.FavoritesStore) board.dap_extras.FavError!void {
    const dx = board.dap_extras;
    if (data.len < dx.favs_header_bytes + dx.favs_crc_bytes) return error.Truncated;
    if (!std.mem.eql(u8, data[0..4], &dx.favs_magic)) return error.BadMagic;
    if (std.mem.readInt(u16, data[4..6], .little) != dx.favs_version) return error.UnsupportedVersion;
    const cnt = std.mem.readInt(u16, data[6..8], .little);
    if (cnt > dx.max_favorites) return error.TooManyEntries;

    const payload_bytes = @as(usize, cnt) * 8;
    const expected_len = dx.favs_header_bytes + payload_bytes + dx.favs_crc_bytes;
    if (data.len < expected_len) return error.Truncated;
    if (data.len > expected_len) return error.TrailingGarbage;

    const crc_off = dx.favs_header_bytes + payload_bytes;
    if (std.hash.Crc32.hash(data[0..crc_off]) != std.mem.readInt(u32, data[crc_off..][0..4], .little)) {
        return error.CrcMismatch;
    }

    // Validate all IDs before mutating `out` so failures preserve prior state atomically.
    for (0..cnt) |i| {
        const id = std.mem.readInt(u64, data[dx.favs_header_bytes + i * 8 ..][0..8], .little);
        if (id == 0) return error.InvalidId;
        for (0..i) |j| {
            const prev = std.mem.readInt(u64, data[dx.favs_header_bytes + j * 8 ..][0..8], .little);
            if (prev == id) return error.DuplicateEntry;
        }
    }

    out.clear();
    for (0..cnt) |i| {
        out.ids[i] = std.mem.readInt(u64, data[dx.favs_header_bytes + i * 8 ..][0..8], .little);
    }
    out.len = cnt;
    out.dirty = false;
}

pub const FrontlightCapped = struct { cool_permille: u16, warm_permille: u16, total_power_mw: u32, capped: bool };

/// Enforce the Rev 1.1 `650 mW` combined cool+warm frontlight power cap against
/// `R326/327 = 10 Ohm` (`20 mA` max/string -> `420 mW` cool + `360 mW` warm = `780 mW` raw),
/// scaling both channels proportionally to preserve correlated color temperature.
pub fn capFrontlightPower(cool_pct: u8, warm_pct: u8) FrontlightCapped {
    const cool_max_mw: u32 = (fl_cool_vf_mv * fl_max_string_ma) / 1000;
    const warm_max_mw: u32 = (fl_warm_vf_mv * fl_max_string_ma) / 1000;
    var cool_pm: u32 = @as(u32, @min(cool_pct, 100)) * 10;
    var warm_pm: u32 = @as(u32, @min(warm_pct, 100)) * 10;
    const raw_uw: u32 = cool_max_mw * cool_pm + warm_max_mw * warm_pm;
    const cap_uw: u32 = fl_power_cap_mw * 1000;
    const capped = raw_uw > cap_uw and raw_uw > 0;
    if (capped) {
        cool_pm = (cool_pm * cap_uw) / raw_uw;
        warm_pm = (warm_pm * cap_uw) / raw_uw;
    }
    return .{
        .cool_permille = @intCast(cool_pm),
        .warm_permille = @intCast(warm_pm),
        .total_power_mw = (cool_max_mw * cool_pm + warm_max_mw * warm_pm) / 1000,
        .capped = capped,
    };
}

/// Mechanical switch debouncer: fires on clean leading edge and suppresses bounce
/// until the switch has been released continuously for `debounce_ms`.
pub const DebouncedButton = struct {
    debounce_ms: u64 = button_debounce_ms,
    armed: bool = true,
    is_pressed: bool = false,
    last_trigger_ms: u64 = 0,
    release_start_ms: ?u64 = null,

    pub fn update(self: *DebouncedButton, pressed: bool, uptime_ms: u64) bool {
        self.is_pressed = pressed;
        if (pressed) {
            self.release_start_ms = null;
            if (!self.armed) return false;
            self.armed = false;
            self.last_trigger_ms = uptime_ms;
            return true;
        }
        if (!self.armed) {
            const rel = self.release_start_ms orelse blk: {
                self.release_start_ms = uptime_ms;
                break :blk uptime_ms;
            };
            if (uptime_ms -| rel >= self.debounce_ms and uptime_ms -| self.last_trigger_ms >= self.debounce_ms) {
                self.armed = true;
                self.release_start_ms = null;
            }
        }
        return false;
    }
};

pub const FlashMode = enum(u2) { shutdown = 0, torch = 1, flash = 2 };
pub const FlashCurrentCode = struct { code: u3, actual_ma: u16 };

/// Encode TPS61052 `CTRL1[2:0]` flash current code strictly capped `<= 300 mA` (max `0b010`).
pub fn encodeTps61052FlashCurrent(requested_ma: u16) FlashCurrentCode {
    const clamped = @min(requested_ma, flash_max_ma);
    if (clamped >= 300) return .{ .code = 0b010, .actual_ma = 300 };
    if (clamped >= 200) return .{ .code = 0b001, .actual_ma = 200 };
    return .{ .code = 0b000, .actual_ma = 150 };
}

/// Encode TPS61052 `CTRL0[2:0]` torch current code (`<= 200 mA`).
pub fn encodeTps61052TorchCurrent(requested_ma: u16) FlashCurrentCode {
    const clamped = @min(requested_ma, torch_max_ma);
    const steps = [_]u16{ 0, 50, 75, 100, 125, 150, 175, 200 };
    for (steps, 0..) |ma, idx| {
        if (clamped <= ma) return .{ .code = @intCast(idx), .actual_ma = ma };
    }
    return .{ .code = 7, .actual_ma = 200 };
}

/// Control `TPS61052 @ 0x33` (`I2C_PWR`) + `FLASH_STROBE` (`P206`), enforcing `<= 300 mA` flash cap.
pub fn setCameraFlash(mmio: board.hal_mmio.MmioBus, mode: FlashMode, requested_ma: u16, strobe_high: bool) bool {
    var strobe_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.camera.flash_strobe);
    if (mode == .shutdown or !strobe_high) strobe_pin.writeHigh(false);
    var pwr_bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr) orelse return false;
    const fc = encodeTps61052FlashCurrent(requested_ma);
    const tc = encodeTps61052TorchCurrent(requested_ma);
    const ctrl0: u8 = (@as(u8, @backingInt(mode)) << 6) | @as(u8, tc.code);
    pwr_bus.write(board.i2c.addr.tps61052, &.{ 0x01, @as(u8, fc.code) }) catch {
        strobe_pin.writeHigh(false);
        return false;
    };
    pwr_bus.write(board.i2c.addr.tps61052, &.{ 0x00, ctrl0 }) catch {
        strobe_pin.writeHigh(false);
        return false;
    };
    strobe_pin.writeHigh(mode != .shutdown and strobe_high);
    mmio.barrier();
    return true;
}

pub const computeOpt4001Crc = board.frontlight_auto.computeOpt4001Crc;
pub fn decodeOpt4001MilliLux(hi: u16, lo: u16) ?u32 {
    return if (board.frontlight_auto.decodeOpt4001Raw(hi, lo)) |r| r.milli_lux else null;
}
pub fn pollOpt4001MilliLux(mmio: board.hal_mmio.MmioBus) ?u32 {
    return if (board.frontlight_auto.pollOpt4001(mmio)) |r| r.milli_lux else null;
}
pub const AccelSample = board.orientation_mgr.AccelSample;
pub const pollLis2dtw12Accel = board.orientation_mgr.pollLis2dtw12;

pub const PhysicalInputs = struct {
    cover_closed: bool = false,
    page_prev: bool = false,
    page_next: bool = false,
    vol_up: bool = false,
    vol_down: bool = false,
};

/// Read live active-LOW state of `COVER_INT_N`, `PAGE_PREV_N`, `PAGE_NEXT_N`, `VOL_UP_N`, `VOL_DOWN_N`.
pub fn readPhysicalInputsRaw(mmio: board.hal_mmio.MmioBus) PhysicalInputs {
    const b = board.gpio.buttons;
    return .{
        .cover_closed = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.cover_int_n).readHigh(),
        .page_prev = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.page_prev_n).readHigh(),
        .page_next = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.page_next_n).readHigh(),
        .vol_up = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.vol_up_n).readHigh(),
        .vol_down = !board.bsp_bindings.HardwareGpioPin.init(mmio, b.vol_down_n).readHigh(),
    };
}

/// Enforces `>= 10 ms` mute settle (`AUDIO_MUTE_RELAY_N = 0`, `AUDIO_DESK_EN = 0`)
/// before toggling `AUDIO_OUT_SEL` (`PC15`) for Omron `K400..405` relay switching.
pub const AudioRelaySequencer = struct {
    pending: bool = false,
    target_bal_44: bool = false,
    mute_asserted_ms: u64 = 0,
    switches_completed: u32 = 0,

    pub fn requestRouteSwitch(self: *AudioRelaySequencer, mmio: board.hal_mmio.MmioBus, target_bal_44: bool, uptime_ms: u64) void {
        var mute_n = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.mute_relay_n);
        var desk_en = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.desk_en);
        mute_n.writeHigh(false);
        desk_en.writeHigh(false);
        mmio.barrier();
        self.pending = true;
        self.target_bal_44 = target_bal_44;
        self.mute_asserted_ms = uptime_ms;
    }

    pub fn step(self: *AudioRelaySequencer, mmio: board.hal_mmio.MmioBus, uptime_ms: u64) bool {
        if (!self.pending or uptime_ms -| self.mute_asserted_ms < relay_mute_settle_ms) return false;
        var out_sel = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.out_sel);
        out_sel.writeHigh(self.target_bal_44);
        mmio.barrier();
        self.pending = false;
        self.switches_completed +|= 1;
        return true;
    }
};

fn driveSignalsLow(mmio: board.hal_mmio.MmioBus, signals: []const board.gpio.Signal) void {
    for (signals) |sig| {
        var pin = board.bsp_bindings.HardwareGpioPin.init(mmio, sig);
        pin.writeHigh(false);
    }
    mmio.barrier();
}

/// Anti-back-powering pre-drop guard: force `XU_CLK_SEL=0`, `AUDIO_SRC_SEL0/1=0`,
/// `AUDIO_MUTE_RELAY_N=0`, `AUDIO_DESK_EN=0`, `XU_RESET_N=0` before dropping audio rails.
pub fn prepareAudioRailDrop(mmio: board.hal_mmio.MmioBus) void {
    const a = board.gpio.audio;
    driveSignalsLow(mmio, &.{ a.mute_relay_n, a.desk_en, a.xu_clk_sel, a.src_sel0, a.src_sel1, a.xu_reset_n });
}

pub fn safePowerDownAudioRails(mmio: board.hal_mmio.MmioBus) void {
    prepareAudioRailDrop(mmio);
    const a = board.gpio.audio;
    driveSignalsLow(mmio, &.{ a.aux_en, a.dig_en, a.xu_core_en });
}

/// Anti-back-powering pre-drop guard: force `EPD_VCOM_CTRL=EPD_PWRUP=EPD_WAKEUP=0` + Port 9 pins LOW.
pub fn prepareEpdRailDrop(mmio: board.hal_mmio.MmioBus) void {
    board.epd_port9_driver.preparePowerDown(mmio);
}

pub fn safePowerDownEpdRails(mmio: board.hal_mmio.MmioBus, drop_periph_5v: bool) void {
    prepareEpdRailDrop(mmio);
    if (drop_periph_5v) driveSignalsLow(mmio, &.{board.gpio.power.periph_5v_en});
}

test "hw_board_controls enforces 650 mW frontlight cap, 300 mA flash cap, debounce, relays, and anti-back-powering" {
    // 1. Frontlight 650 mW combined power cap (R326/327 = 10 Ohm, 20 mA/string).
    const half = capFrontlightPower(50, 50);
    try std.testing.expect(!half.capped);
    try std.testing.expectEqual(@as(u16, 500), half.cool_permille);
    try std.testing.expectEqual(@as(u16, 500), half.warm_permille);
    try std.testing.expectEqual(@as(u32, 390), half.total_power_mw);

    const full = capFrontlightPower(100, 100);
    try std.testing.expect(full.capped);
    try std.testing.expect(full.total_power_mw <= fl_power_cap_mw);
    try std.testing.expectEqual(full.cool_permille, full.warm_permille);

    // 2. TPS61052 <= 300 mA flash cap + FLASH_STROBE pin control.
    const fc_over = encodeTps61052FlashCurrent(1200);
    try std.testing.expectEqual(@as(u3, 0b010), fc_over.code);
    try std.testing.expectEqual(@as(u16, 300), fc_over.actual_ma);
    var hw: MockBoardControlsBus = .{};
    try std.testing.expect(setCameraFlash(hw.bus(), .flash, 900, true));
    try std.testing.expect(hw.pinOutHigh(board.gpio.camera.flash_strobe));
    try std.testing.expectEqual(@as(u8, (@as(u8, board.i2c.addr.tps61052) << 1)), hw.tx_log[0]);
    try std.testing.expectEqual(@as(u8, 0x01), hw.tx_log[1]);
    try std.testing.expectEqual(@as(u8, 0b010), hw.tx_log[2]); // strictly <= 300 mA
    try std.testing.expect(setCameraFlash(hw.bus(), .shutdown, 0, false));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.camera.flash_strobe));

    // 3. DebouncedButton suppresses switch bounce within debounce window and re-arms after clean release.
    var btn = DebouncedButton{ .debounce_ms = 50 };
    try std.testing.expect(btn.update(true, 100)); // clean leading edge
    try std.testing.expect(!btn.update(true, 110)); // held
    try std.testing.expect(!btn.update(false, 120)); // brief bounce release
    try std.testing.expect(!btn.update(true, 130)); // bounce re-press suppressed
    try std.testing.expect(!btn.update(false, 140)); // release starts
    try std.testing.expect(!btn.update(false, 189)); // 49 ms < 50 ms
    try std.testing.expect(!btn.update(false, 190)); // 50 ms -> re-armed
    try std.testing.expect(btn.update(true, 200)); // second real press triggers

    // 4. >= 10 ms mute settle before K400..405 AUDIO_OUT_SEL relay switch.
    var rseq: AudioRelaySequencer = .{};
    hw.port_out = @splat(0xFFFF);
    rseq.requestRouteSwitch(hw.bus(), true, 1000);
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.mute_relay_n));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.desk_en));
    try std.testing.expect(!rseq.step(hw.bus(), 1009));
    try std.testing.expect(rseq.step(hw.bus(), 1010));
    try std.testing.expect(hw.pinOutHigh(board.gpio.audio.out_sel));
    try std.testing.expectEqual(@as(u32, 1), rseq.switches_completed);

    // 5. Anti-back-powering rail drop clears XU_CLK_SEL, AUDIO_SRC_SEL0/1, and EPD_WAKEUP/PWRUP/VCOM_CTRL.
    hw.port_out = @splat(0xFFFF);
    safePowerDownAudioRails(hw.bus());
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.xu_clk_sel));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.src_sel0));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.src_sel1));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.dig_en));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.audio.aux_en));

    hw.port_out = @splat(0xFFFF);
    safePowerDownEpdRails(hw.bus(), true);
    try std.testing.expect(!hw.pinOutHigh(board.gpio.epd.wakeup));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.epd.pwrup));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.epd.vcom_ctrl));
    try std.testing.expect(!hw.pinOutHigh(board.gpio.power.periph_5v_en));
}

test "OPT4001 CRC decode, physical button polling, and LIS2DTW12 axis decode" {
    const exp: u4 = 3;
    const mant: u20 = 0x12345;
    const cnt: u4 = 5;
    const crc = computeOpt4001Crc(exp, mant, cnt);
    const hi: u16 = (@as(u16, exp) << 12) | @as(u16, @intCast(mant >> 8));
    const lo: u16 = (@as(u16, @intCast(mant & 0xFF)) << 8) | (@as(u16, cnt) << 4) | crc;
    const mlux = decodeOpt4001MilliLux(hi, lo) orelse return error.TestUnexpectedResult;
    try std.testing.expect(mlux > 250_000);
    try std.testing.expectEqual(@as(?u32, null), decodeOpt4001MilliLux(hi, lo ^ 0x0001));

    var hw: MockBoardControlsBus = .{};
    hw.rx_seq = &.{ @truncate(hi >> 8), @truncate(hi), @truncate(lo >> 8), @truncate(lo) };
    try std.testing.expectEqual(@as(?u32, mlux), pollOpt4001MilliLux(hw.bus()));

    hw.setPinIn(board.gpio.buttons.cover_int_n, false);
    hw.setPinIn(board.gpio.buttons.page_next_n, false);
    hw.setPinIn(board.gpio.buttons.vol_up_n, false);
    const e1 = readPhysicalInputsRaw(hw.bus());
    try std.testing.expect(e1.cover_closed and e1.page_next and e1.vol_up);
    try std.testing.expect(!e1.page_prev and !e1.vol_down);

    try std.testing.expectEqual(@as(i32, 999), board.orientation_mgr.decodeLis2dtw12AxisMg(0x04, 0x20, .g4));
    try std.testing.expectEqual(@as(i32, -999), board.orientation_mgr.decodeLis2dtw12AxisMg(0xFC, 0xDF, .g4));
}

test "decodeFavoritesInto decodes FAV1 in-place and preserves prior store on errors" {
    var src = board.dap_extras.FavoritesStore{};
    _ = try src.add(0x1111_2222_3333_4444);
    _ = try src.add(0x5555_6666_7777_8888);
    var enc_buf: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined;
    const encoded = try src.encode(&enc_buf);

    var dst = board.dap_extras.FavoritesStore{};
    try decodeFavoritesInto(encoded, &dst);
    try std.testing.expectEqual(@as(usize, 2), dst.count());
    try std.testing.expect(dst.contains(0x1111_2222_3333_4444));
    try std.testing.expect(dst.contains(0x5555_6666_7777_8888));
    try std.testing.expect(!dst.dirty);

    var bad: [board.dap_extras.max_favs_serialized_bytes]u8 = undefined;
    @memcpy(bad[0..encoded.len], encoded);
    bad[encoded.len - 1] ^= 0xFF;
    try std.testing.expectError(board.dap_extras.FavError.CrcMismatch, decodeFavoritesInto(bad[0..encoded.len], &dst));
    try std.testing.expectEqual(@as(usize, 2), dst.count());
    try std.testing.expect(dst.contains(0x1111_2222_3333_4444));
}

const MockBoardControlsBus = struct {
    port_in: [16]u32 = @splat(0xFFFF),
    port_out: [16]u32 = @splat(0),
    tx_log: [64]u8 = @splat(0),
    tx_len: usize = 0,
    rx_seq: []const u8 = &.{},
    rx_idx: usize = 0,

    fn bus(self: *MockBoardControlsBus) board.hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = bar,
        };
    }

    fn setPinIn(self: *MockBoardControlsBus, sig: board.gpio.Signal, high: bool) void {
        const bit: u32 = @as(u32, 1) << sig.port.pin;
        if (high) self.port_in[sig.port.bank] |= bit else self.port_in[sig.port.bank] &= ~bit;
    }

    fn pinOutHigh(self: *const MockBoardControlsBus, sig: board.gpio.Signal) bool {
        return ((self.port_out[sig.port.bank] >> sig.port.pin) & 1) != 0;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
        const off = addr & 0xFF;
        if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) | board.hal_mmio.riic.icsr2_stop;
        if (off == board.hal_mmio.riic.off_iccr2) return 0;
        if (off == board.hal_mmio.riic.off_icdrr) {
            if (self.rx_idx == 0) {
                self.rx_idx = 1;
                return 0x00;
            }
            const pos = self.rx_idx - 1;
            self.rx_idx += 1;
            return if (pos < self.rx_seq.len) self.rx_seq[pos] else 0x00;
        }
        return 0;
    }

    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
        if ((addr & 0xFF) == board.hal_mmio.riic.off_icdrt and self.tx_len < self.tx_log.len) {
            self.tx_log[self.tx_len] = val;
            self.tx_len += 1;
        }
        if ((addr & 0xFF) == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_st) != 0) {
            self.rx_idx = 0;
        }
    }

    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}

    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
            return if (off == board.hal_mmio.port_io.off_pcntr2) self.port_in[bank] else self.port_out[bank];
        }
        return 0;
    }

    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *MockBoardControlsBus = @ptrCast(@alignCast(ptr));
        if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
            const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
            if (off == board.hal_mmio.port_io.off_pcntr3) {
                self.port_out[bank] |= (val & 0xFFFF);
                self.port_out[bank] &= ~(val >> 16);
            }
        }
    }

    fn bar(_: *anyopaque) void {}
};
