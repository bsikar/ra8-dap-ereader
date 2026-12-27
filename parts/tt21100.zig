//! Parade TT21100-56LQI44 virtual capacitive multi-touch controller (`I2C_SENS`
//! @ 0x24, isolated via U304 PCA9306DCUR gated by `TP_PWR_EN` P502).
//!
//! Clamps coordinates to the 1072x1448 Carta 1300 display, supports up to 10
//! simultaneous touch slots, asserts active-low `TP_INT_N` (`P000` / IRQ6-DS)
//! whenever a touch report or HID reset sentinel is pending, handles real
//! HID-over-I2C `i2cWrite` commands (`RESET`, `SET_POWER` on/sleep, HID
//! descriptor select), and tracks `U304` PCA9306 isolator violations.
const std = @import("std");
const i2c = @import("i2c_bus.zig");

pub const address: u7 = 0x24;
pub const max_contacts: usize = 10;
pub const panel_width: u16 = 1072;
pub const panel_height: u16 = 1448;

pub const hid_reg = struct {
    pub const desc: u16 = 0x0001;
    pub const input: u16 = 0x0003;
    pub const output: u16 = 0x0004;
    pub const cmd: u16 = 0x0005;
    pub const data: u16 = 0x0006;
};

pub const hid_opcode = struct {
    pub const reset: u4 = 0x01;
    pub const get_report: u4 = 0x02;
    pub const set_report: u4 = 0x03;
    pub const set_power: u4 = 0x08;
};

pub const PowerState = enum(u2) {
    on = 0x00,
    sleep = 0x01,

    pub fn label(self: PowerState) []const u8 {
        return switch (self) {
            .on => "on",
            .sleep => "sleep",
        };
    }
};

pub const TouchSlot = struct {
    active: bool = false,
    id: u8 = 0,
    x: u16 = 0,
    y: u16 = 0,
    pressure: u8 = 0,
};

pub const Telemetry = struct {
    powered: bool,
    reset_released: bool,
    power_state: PowerState,
    active_contacts: usize,
    report_pending: bool,
    reset_ack_pending: bool,
    int_n_pin: bool,
    total_events: u32,
    reset_count: u32,
    cmd_count: u32,
    isolated_access_count: u32,
};

pub const Tt21100 = struct {
    /// Hardware reset default: `R315` 100k pull-down keeps `TP_PWR_EN` LOW.
    tp_pwr_en: bool = false,
    tp_xres_n: bool = true,
    power_state: PowerState = .on,
    isolator: ?i2c.IsolatorHook = null,
    isolated_access_count: u32 = 0,

    slots: [max_contacts]TouchSlot = @splat(.{}),
    report_pending: bool = false,
    reset_ack_pending: bool = false,
    desc_read_pending: bool = false,
    timestamp: u16 = 0,
    total_events: u32 = 0,
    reset_count: u32 = 0,
    cmd_count: u32 = 0,
    last_opcode: u4 = 0,

    pub fn attachIsolator(self: *Tt21100, hook: i2c.IsolatorHook) void {
        self.isolator = hook;
    }

    pub fn attachIsolatorPtr(self: *Tt21100, iso: anytype) void {
        const IsoT = @TypeOf(iso.*);
        self.isolator = i2c.IsolatorHook.from(IsoT, iso);
    }

    pub fn hasIsolationViolation(self: *const Tt21100) bool {
        return self.isolated_access_count > 0;
    }

    pub fn clearIsolationFaults(self: *Tt21100) void {
        self.isolated_access_count = 0;
    }

    pub fn setPowerPins(self: *Tt21100, pwr_en: bool, xres_n: bool) void {
        self.tp_pwr_en = pwr_en;
        self.tp_xres_n = xres_n;
        if (!pwr_en or !xres_n) {
            self.slots = @splat(.{});
            self.report_pending = false;
            self.reset_ack_pending = false;
            self.desc_read_pending = false;
            self.power_state = .on;
        }
    }

    pub fn isPoweredAndAwake(self: *const Tt21100) bool {
        return self.tp_pwr_en and self.tp_xres_n;
    }

    pub fn isSleeping(self: *const Tt21100) bool {
        return self.power_state == .sleep;
    }

    pub fn i2cAck(self: *const Tt21100) bool {
        if (!self.tp_pwr_en) {
            if (self.isolator) |iso| _ = iso.checkAccess(address);
            return false;
        }
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) return false;
        }
        return self.tp_xres_n;
    }

    /// Bus-level ACK probe invoked by `StreamBridge.onAck`; records U304
    /// isolation violations whenever the MCU addresses 0x24 with `TP_PWR_EN` low.
    pub fn i2cBusAck(self: *Tt21100) bool {
        if (!self.tp_pwr_en) {
            self.isolated_access_count +|= 1;
            if (self.isolator) |iso| _ = iso.checkAccess(address);
            return false;
        }
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) {
                self.isolated_access_count +|= 1;
                return false;
            }
        }
        return self.tp_xres_n;
    }

    /// Active-low `TP_INT_N` (P000 / IRQ6-DS). Pure read-only check so periodic
    /// GPIO sync never falsely trips U304 isolation tracking.
    pub fn intNPin(self: *const Tt21100) bool {
        if (!self.isPoweredAndAwake()) return true;
        const irq_pending = (self.power_state == .on and self.report_pending) or self.reset_ack_pending;
        return !irq_pending;
    }

    pub fn activeCount(self: *const Tt21100) usize {
        var count: usize = 0;
        for (self.slots) |slot| {
            if (slot.active) count += 1;
        }
        return count;
    }

    pub fn injectTouch(self: *Tt21100, id: u8, x: u16, y: u16, pressure: u8, active: bool) bool {
        if (!self.isPoweredAndAwake() or self.power_state == .sleep) return false;
        const idx: usize = @min(id, max_contacts - 1);
        self.slots[idx] = .{
            .active = active,
            .id = id,
            .x = @min(x, panel_width - 1),
            .y = @min(y, panel_height - 1),
            .pressure = if (active) pressure else 0,
        };
        self.timestamp +%= 1;
        self.total_events +|= 1;
        self.report_pending = true;
        return true;
    }

    pub fn clearAll(self: *Tt21100) void {
        self.slots = @splat(.{});
        self.report_pending = true;
    }

    fn checkU304Gate(self: *Tt21100) i2c.I2cError!void {
        if (!self.tp_pwr_en) {
            self.isolated_access_count +|= 1;
            if (self.isolator) |iso| _ = iso.checkAccess(address);
            return error.BusIsolated;
        }
        if (self.isolator) |iso| {
            if (!iso.checkAccess(address)) {
                self.isolated_access_count +|= 1;
                return error.BusIsolated;
            }
        }
    }

    fn executeHidCommand(self: *Tt21100, op_lo: u8, op_hi: u8) void {
        const opcode: u4 = @truncate(op_hi & 0x0F);
        self.cmd_count +|= 1;
        self.last_opcode = opcode;
        switch (opcode) {
            hid_opcode.reset => {
                self.slots = @splat(.{});
                self.power_state = .on;
                self.report_pending = false;
                self.desc_read_pending = false;
                self.reset_ack_pending = true;
                self.reset_count +|= 1;
            },
            hid_opcode.set_power => {
                const pwr_bits: u2 = @truncate(op_lo & 0x03);
                if (pwr_bits == 0) {
                    self.power_state = .on;
                } else {
                    self.power_state = .sleep;
                    self.slots = @splat(.{});
                    self.report_pending = false;
                }
            },
            hid_opcode.get_report, hid_opcode.set_report => {},
            else => {},
        }
    }

    /// Processes HID-over-I2C commands:
    /// - 4+ bytes `[cmd_reg_lo, cmd_reg_hi, op_lo, op_hi]` for `wCommandRegister`
    ///   (`0x0005` or Parade alias `0x0004`): `RESET` (`0x01`), `SET_POWER` (`0x08`,
    ///   `op_lo & 0x03`: `0=ON`, `1=SLEEP`), `GET_REPORT` (`0x02`), `SET_REPORT` (`0x03`).
    /// - 2 bytes `[0x01, 0x00]`: selects the 30-byte HID descriptor for next `i2cRead`.
    /// - 2 bytes `[op_lo, op_hi]`: compact HID `RESET` / `SET_POWER` command.
    pub fn i2cWrite(self: *Tt21100, data: []const u8) i2c.I2cError!void {
        try self.checkU304Gate();
        if (!self.tp_xres_n) return error.Nack;
        if (data.len == 0) return error.InvalidLength;

        if (data.len >= 4) {
            const reg_addr = std.mem.readInt(u16, data[0..2], .little);
            if (reg_addr == hid_reg.cmd or reg_addr == hid_reg.output) {
                self.executeHidCommand(data[2], data[3]);
                return;
            }
        }
        if (data.len == 2) {
            const word = std.mem.readInt(u16, data[0..2], .little);
            if (word == hid_reg.desc) {
                self.desc_read_pending = true;
                return;
            }
            const op: u4 = @truncate(data[1] & 0x0F);
            if (op == hid_opcode.reset or op == hid_opcode.set_power) {
                self.executeHidCommand(data[0], data[1]);
                return;
            }
        }
    }

    fn writeHidDescriptor(out: []u8) usize {
        @memset(out[0..30], 0);
        std.mem.writeInt(u16, out[0..2], 30, .little); // wHIDDescLength
        std.mem.writeInt(u16, out[2..4], 0x0100, .little); // bcdVersion 1.00
        std.mem.writeInt(u16, out[4..6], 0x0040, .little); // wReportDescLength
        std.mem.writeInt(u16, out[6..8], 0x0002, .little); // wReportDescRegister
        std.mem.writeInt(u16, out[8..10], hid_reg.input, .little); // wInputRegister
        std.mem.writeInt(u16, out[10..12], 107, .little); // wMaxInputLength (7 + 10*10)
        std.mem.writeInt(u16, out[12..14], hid_reg.output, .little); // wOutputRegister
        std.mem.writeInt(u16, out[14..16], 32, .little); // wMaxOutputLength
        std.mem.writeInt(u16, out[16..18], hid_reg.cmd, .little); // wCommandRegister
        std.mem.writeInt(u16, out[18..20], hid_reg.data, .little); // wDataRegister
        std.mem.writeInt(u16, out[20..22], 0x04B4, .little); // wVendorID (Parade/Cypress)
        std.mem.writeInt(u16, out[22..24], 0xC100, .little); // wProductID (TT21100)
        std.mem.writeInt(u16, out[24..26], 0x0100, .little); // wVersionID
        return 30;
    }

    /// Serializes HID descriptor (if selected), HID reset sentinel `[0x00, 0x00]`
    /// (after RESET command), or a TT21100 touch report packet:
    /// [len_lo, len_hi, report_id=0x01, ts_lo, ts_hi, lo_record_hdr, record_count,
    ///  10-byte records: (0, id, x_lo, x_hi, y_lo, y_hi, pressure, major, minor, orient)]
    pub fn i2cRead(self: *Tt21100, out: []u8) i2c.I2cError!usize {
        try self.checkU304Gate();
        if (!self.tp_xres_n) return error.Nack;

        if (self.desc_read_pending) {
            if (out.len < 30) return error.InvalidLength;
            self.desc_read_pending = false;
            return writeHidDescriptor(out);
        }

        if (self.reset_ack_pending) {
            if (out.len < 2) return error.InvalidLength;
            out[0] = 0x00;
            out[1] = 0x00;
            self.reset_ack_pending = false;
            return 2;
        }

        if (out.len < 7) return error.InvalidLength;

        if (!self.report_pending or self.power_state == .sleep) {
            out[0] = 0;
            out[1] = 0;
            return 2;
        }

        var count: u8 = 0;
        var pos: usize = 7;
        for (self.slots) |slot| {
            if (!slot.active) continue;
            if (out.len - pos < 10) break;
            out[pos + 0] = 0x00;
            out[pos + 1] = slot.id & 0x1F;
            out[pos + 2] = @truncate(slot.x & 0xFF);
            out[pos + 3] = @truncate(slot.x >> 8);
            out[pos + 4] = @truncate(slot.y & 0xFF);
            out[pos + 5] = @truncate(slot.y >> 8);
            out[pos + 6] = slot.pressure;
            out[pos + 7] = 8;
            out[pos + 8] = 8;
            out[pos + 9] = 0;
            pos += 10;
            count += 1;
        }

        const total_len: u16 = @intCast(@min(pos, std.math.maxInt(u16)));
        out[0] = @truncate(total_len & 0xFF);
        out[1] = @truncate(total_len >> 8);
        out[2] = 0x01; // TT21100 touch report ID
        out[3] = @truncate(self.timestamp & 0xFF);
        out[4] = @truncate(self.timestamp >> 8);
        out[5] = count & 0x1F;
        out[6] = count;
        self.report_pending = false;
        return pos;
    }

    pub fn telemetry(self: *const Tt21100) Telemetry {
        return .{
            .powered = self.tp_pwr_en,
            .reset_released = self.tp_xres_n,
            .power_state = self.power_state,
            .active_contacts = self.activeCount(),
            .report_pending = self.report_pending,
            .reset_ack_pending = self.reset_ack_pending,
            .int_n_pin = self.intNPin(),
            .total_events = self.total_events,
            .reset_count = self.reset_count,
            .cmd_count = self.cmd_count,
            .isolated_access_count = self.isolated_access_count,
        };
    }
};

test "TT21100 clamps 1072x1448 multi-touch, drives TP_INT_N, and serializes I2C reports" {
    var tp = Tt21100{};
    try std.testing.expect(!tp.tp_pwr_en);
    try std.testing.expect(!tp.isPoweredAndAwake());
    tp.setPowerPins(true, true);
    try std.testing.expect(tp.intNPin());
    try std.testing.expect(tp.injectTouch(0, 520, 910, 200, true));
    try std.testing.expect(tp.injectTouch(1, 2000, 2000, 180, true));
    try std.testing.expect(!tp.intNPin());
    try std.testing.expectEqual(@as(usize, 2), tp.activeCount());

    var pkt: [64]u8 = @splat(0);
    const n = try tp.i2cRead(&pkt);
    try std.testing.expectEqual(@as(usize, 27), n);
    try std.testing.expectEqual(@as(u8, 0x01), pkt[2]);
    try std.testing.expectEqual(@as(u8, 2), pkt[6]);
    const x0: u16 = @as(u16, pkt[9]) | (@as(u16, pkt[10]) << 8);
    const y0: u16 = @as(u16, pkt[11]) | (@as(u16, pkt[12]) << 8);
    const x1: u16 = @as(u16, pkt[19]) | (@as(u16, pkt[20]) << 8);
    const y1: u16 = @as(u16, pkt[21]) | (@as(u16, pkt[22]) << 8);
    try std.testing.expectEqual(@as(u16, 520), x0);
    try std.testing.expectEqual(@as(u16, 910), y0);
    try std.testing.expectEqual(@as(u16, panel_width - 1), x1);
    try std.testing.expectEqual(@as(u16, panel_height - 1), y1);
    try std.testing.expect(tp.intNPin());
}

test "TT21100 executes HID RESET, SET_POWER sleep/on, and HID descriptor readback" {
    var tp = Tt21100{};
    tp.setPowerPins(true, true);

    // Read 30-byte HID descriptor via [0x01, 0x00].
    try tp.i2cWrite(&.{ 0x01, 0x00 });
    var desc: [30]u8 = @splat(0);
    try std.testing.expectEqual(@as(usize, 30), try tp.i2cRead(&desc));
    try std.testing.expectEqual(@as(u16, 30), std.mem.readInt(u16, desc[0..2], .little));
    try std.testing.expectEqual(@as(u16, 0x04B4), std.mem.readInt(u16, desc[20..22], .little));

    // Inject active touch, then issue HID SET_POWER SLEEP via cmd register 0x0005.
    try std.testing.expect(tp.injectTouch(0, 120, 240, 180, true));
    try std.testing.expect(!tp.intNPin());
    try tp.i2cWrite(&.{ 0x05, 0x00, 0x01, hid_opcode.set_power });
    try std.testing.expect(tp.isSleeping());
    try std.testing.expectEqual(@as(usize, 0), tp.activeCount());
    try std.testing.expect(tp.intNPin());
    // Touches ignored while asleep.
    try std.testing.expect(!tp.injectTouch(0, 120, 240, 180, true));

    // Wake via HID SET_POWER ON.
    try tp.i2cWrite(&.{ 0x05, 0x00, 0x00, hid_opcode.set_power });
    try std.testing.expect(!tp.isSleeping());
    try std.testing.expect(tp.injectTouch(0, 120, 240, 180, true));

    // Issue HID RESET via cmd register 0x0005: clears contacts, asserts TP_INT_N,
    // and returns 2-byte reset sentinel [0x00, 0x00] on next read.
    try tp.i2cWrite(&.{ 0x05, 0x00, 0x00, hid_opcode.reset });
    try std.testing.expectEqual(@as(u32, 1), tp.reset_count);
    try std.testing.expectEqual(@as(usize, 0), tp.activeCount());
    try std.testing.expect(!tp.intNPin());
    var rst_ack: [2]u8 = .{ 0xFF, 0xFF };
    try std.testing.expectEqual(@as(usize, 2), try tp.i2cRead(&rst_ack));
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00 }, &rst_ack);
    try std.testing.expect(tp.intNPin());
}

test "TT21100 tracks U304 isolator violations without false trips on intNPin polling" {
    const MockU304 = struct {
        pass: bool = false,
        violations: u32 = 0,
        pub fn checkAccess(self: *@This(), addr: u7) bool {
            if (!self.pass and addr == address) {
                self.violations +|= 1;
                return false;
            }
            return self.pass;
        }
    };

    var iso_u304 = MockU304{};
    var tp = Tt21100{};
    try std.testing.expect(!tp.tp_pwr_en);
    tp.attachIsolatorPtr(&iso_u304);

    // Polling intNPin and injectTouch must NOT falsely increment isolation violations.
    try std.testing.expect(tp.intNPin());
    try std.testing.expect(!tp.injectTouch(0, 50, 50, 50, true));
    try std.testing.expectEqual(@as(u32, 0), tp.isolated_access_count);
    try std.testing.expectEqual(@as(u32, 0), iso_u304.violations);

    // Bus-level ACK probe, write, and read while TP_PWR_EN=0 record U304 violations.
    try std.testing.expect(!tp.i2cBusAck());
    var pkt: [16]u8 = @splat(0);
    try std.testing.expectError(error.BusIsolated, tp.i2cWrite(&.{0x00}));
    try std.testing.expectError(error.BusIsolated, tp.i2cRead(&pkt));
    try std.testing.expect(tp.hasIsolationViolation());
    try std.testing.expectEqual(@as(u32, 3), tp.isolated_access_count);
    try std.testing.expectEqual(@as(u32, 3), iso_u304.violations);

    iso_u304.pass = true;
    tp.clearIsolationFaults();
    tp.setPowerPins(true, true);
    try std.testing.expect(!tp.hasIsolationViolation());
    try std.testing.expect(tp.i2cBusAck());
}

test "TT21100 enforces power/reset I2C faults, empty reads, IRQ clear, and tight buffer truncation" {
    var tp = Tt21100{};
    tp.setPowerPins(true, true);
    var short_buf: [4]u8 = undefined;
    try std.testing.expectError(error.InvalidLength, tp.i2cRead(&short_buf));

    var pkt: [16]u8 = @splat(0xAA);
    try std.testing.expectEqual(@as(usize, 2), try tp.i2cRead(&pkt));
    try std.testing.expectEqual(@as(u8, 0), pkt[0]);
    try std.testing.expectEqual(@as(u8, 0), pkt[1]);

    tp.total_events = std.math.maxInt(u32);
    try std.testing.expect(tp.injectTouch(0, 100, 100, 90, true));
    try std.testing.expectEqual(std.math.maxInt(u32), tp.total_events);
    try std.testing.expect(!tp.intNPin());

    tp.setPowerPins(true, false);
    try std.testing.expect(tp.intNPin());
    try std.testing.expectEqual(@as(usize, 0), tp.activeCount());
    try std.testing.expectError(error.Nack, tp.i2cWrite(&.{0x00}));
    try std.testing.expectError(error.Nack, tp.i2cRead(&pkt));

    tp.setPowerPins(true, true);
    try std.testing.expect(tp.injectTouch(0, 100, 200, 150, true));
    try std.testing.expect(tp.injectTouch(1, 300, 400, 160, true));
    var hdr_only: [7]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 7), try tp.i2cRead(&hdr_only));
    try std.testing.expectEqual(@as(u8, 0), hdr_only[6]);

    tp.report_pending = true;
    var one_slot: [17]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 17), try tp.i2cRead(&one_slot));
    try std.testing.expectEqual(@as(u8, 1), one_slot[6]);
}
