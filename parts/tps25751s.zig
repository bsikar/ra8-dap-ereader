//! TI TPS25751SRSMR virtual USB-C PD + Wet-Port Controller (`I2C_PWR` @ 0x20
//! Port A, 0x21 Port B; always-on `+3V3_AON`).
//!
//! Provides an ergonomic PD contract knob (portable vs desktop power mode),
//! wet-port SBU liquid-detection fault latch (`WET_PORT_FAULT_N` /
//! `WET_PORT_B_FAULT_N`), USB PD 3.0 Active Contract PDO/RDO register encoding,
//! `PD_INT_N` (`P002`) / `PD_B_INT_N` (`P312`), `VBUS_DET` (`P408`),
//! `USB_OTG_A_EN` (`PC09`) / `USB_OTG_B_EN` (`PC08`) & `USB_OTG_FAULT_N`
//! (`PC11`), and live `I2Cr`/`I2Cw` 4CC proxy forwarding to the private
//! `BQ25798` (`0x6B`) on `I2C_PD_LOCAL`.
const std = @import("std");
const i2c = @import("i2c_bus.zig");
const bq25798 = @import("bq25798.zig");

pub const port_a_address: u7 = 0x20;
pub const port_b_address: u7 = 0x21;
/// Default async 4CC `I2Cr`/`I2Cw` busy window: 1 busy `CMD1` poll (or 200 us
/// elapsed in `tick(now_ns)` for a 400 kHz `I2Cc` proxy transfer per TI SLVUCR8).
pub const default_cmd1_busy_polls: u8 = 1;
pub const default_cmd1_latency_ns: u64 = 200_000;

pub const reg = struct {
    pub const mode: u8 = 0x03;
    pub const dev_type: u8 = 0x04;
    pub const cmd1: u8 = 0x08;
    pub const data1: u8 = 0x09;
    pub const version: u8 = 0x0F;
    pub const int_event1: u8 = 0x14;
    pub const int_mask1: u8 = 0x16;
    pub const int_clear1: u8 = 0x18;
    pub const status: u8 = 0x1A;
    pub const power_path_status: u8 = 0x26;
    pub const active_contract_pdo: u8 = 0x34;
    pub const active_contract_rdo: u8 = 0x35;
};

pub const PowerMode = enum {
    battery_only,
    usb_5v_portable,
    pd_desktop_ready,
    otg_source_5v,
    wet_port_locked,

    pub fn label(self: PowerMode) []const u8 {
        return switch (self) {
            .battery_only => "battery_only",
            .usb_5v_portable => "usb_5v_portable",
            .pd_desktop_ready => "pd_desktop_ready",
            .otg_source_5v => "otg_source_5v",
            .wet_port_locked => "wet_port_locked",
        };
    }
};

pub const Telemetry = struct {
    port_address: u7,
    connected: bool,
    voltage_mv: u16,
    current_ma: u16,
    power_mw: u32,
    pd_pwr_good: bool,
    vbus_det: bool,
    int_n_pin: bool,
    wet_port_fault: bool,
    otg_en: bool,
    otg_sourcing: bool,
    otg_fault: bool,
    power_mode: PowerMode,
    proxy_ops: u32,
};

pub const Tps25751s = struct {
    i2c_addr: u7 = port_a_address,
    connected: bool = false,
    contract_mv: u16 = 0,
    contract_ma: u16 = 0,
    wet_port_fault: bool = false,

    /// Firmware-driven `PERIPH_5V_EN` (`P501`) gating `+5V0_PERIPH` feed into `U209A`/`U209B`.
    periph_5v_en: bool = false,
    /// Firmware-driven `USB_OTG_A_EN` (`PC09`) / `USB_OTG_B_EN` (`PC08`).
    otg_en_pin: bool = false,
    /// Latched OTG VBUS overcurrent / back-drive fault (`USB_OTG_FAULT_N` `PC11`).
    otg_overcurrent_fault: bool = false,

    /// Optional private `I2C_PD_LOCAL` charger behind Port A `I2Cr`/`I2Cw` proxy.
    local_charger: ?*bq25798.Bq25798 = null,

    cmd1: [4]u8 = .{ 0, 0, 0, 0 },
    cmd1_busy_polls_cfg: u8 = default_cmd1_busy_polls,
    cmd1_latency_ns: u64 = default_cmd1_latency_ns,
    cmd1_busy: bool = false,
    cmd1_polls_remaining: u8 = 0,
    cmd1_complete_at_ns: u64 = 0,
    last_tick_ns: u64 = 0,
    premature_data1_reads: u32 = 0,
    data1: [64]u8 = @splat(0),
    data1_len: usize = 0,
    int_event1: u32 = 0,
    int_mask1: u32 = 0xFFFF_FFFF,
    reg_ptr: u8 = 0,
    proxy_ops: u32 = 0,

    pub fn i2cAck(_: *const Tps25751s) bool {
        return true;
    }

    pub fn attachLocalCharger(self: *Tps25751s, chg: *bq25798.Bq25798) void {
        self.local_charger = chg;
    }

    /// Emulator knob: establish a USB-C PD sink contract (e.g., 5000mV/1500mA
    /// portable USB-C, 15000mV/3000mA or 20000mV/3000mA desktop mode).
    pub fn setPdContract(self: *Tps25751s, voltage_mv: u16, current_ma: u16) void {
        self.connected = voltage_mv >= 4500 and current_ma > 0 and !self.wet_port_fault;
        self.contract_mv = if (self.connected) voltage_mv else 0;
        self.contract_ma = if (self.connected) current_ma else 0;
        self.int_event1 |= 0x0000_0008; // PlugInsertOrRemoval / NewContract
        if (self.local_charger) |chg| {
            chg.setInputSupply(self.contract_mv, self.contract_ma);
        }
    }

    pub fn disconnect(self: *Tps25751s) void {
        self.connected = false;
        self.contract_mv = 0;
        self.contract_ma = 0;
        self.int_event1 |= 0x0000_0008;
        if (self.local_charger) |chg| {
            chg.setInputSupply(0, 0);
        }
    }

    pub fn setWetPortFault(self: *Tps25751s, wet: bool) void {
        self.wet_port_fault = wet;
        if (wet) {
            self.disconnect();
            self.int_event1 |= 0x0001_0000;
        }
    }

    /// Update `PERIPH_5V_EN` (`P501`) powering `U209A`/`U209B` (`TPS2553DDBVR` OTG 5V input).
    pub fn setPeriph5vEn(self: *Tps25751s, en: bool) void {
        self.periph_5v_en = en;
    }

    /// Configure async `CMD1` busy window (`polls = 0, latency_ns = 0` executes synchronously).
    pub fn setCmd1Latency(self: *Tps25751s, busy_polls: u8, latency_ns: u64) void {
        self.cmd1_busy_polls_cfg = busy_polls;
        self.cmd1_latency_ns = latency_ns;
    }

    /// Advance virtual clock to complete in-flight `CMD1` `I2Cr`/`I2Cw` proxy transfers.
    pub fn tick(self: *Tps25751s, now_ns: u64) void {
        self.last_tick_ns = now_ns;
        if (self.cmd1_busy and now_ns >= self.cmd1_complete_at_ns) {
            self.execute4cc();
        }
    }

    /// Firmware GPIO input `USB_OTG_A_EN` (`PC09`) or `USB_OTG_B_EN` (`PC08`).
    pub fn setOtgEnable(self: *Tps25751s, enabled: bool) void {
        if (enabled and self.wet_port_fault) {
            self.otg_en_pin = false;
            self.otg_overcurrent_fault = true;
            self.int_event1 |= 0x0002_0000;
            return;
        }
        self.otg_en_pin = enabled;
    }

    pub fn setOtgFault(self: *Tps25751s, fault: bool) void {
        self.otg_overcurrent_fault = fault;
        if (fault) self.int_event1 |= 0x0002_0000;
    }

    /// OTG 5V source active only when `+5V0_PERIPH` (`PERIPH_5V_EN`) feeds `U209A`/`U209B`.
    pub fn otgSourcing(self: *const Tps25751s) bool {
        return self.periph_5v_en and self.otg_en_pin and !self.wet_port_fault and !self.otg_overcurrent_fault and !self.connected;
    }

    /// Hardware `PD_PWR_GOOD` / `PD_B_PWR_GOOD`: asserted when valid >= 9V PD contract.
    pub fn pdPwrGoodPin(self: *const Tps25751s) bool {
        return self.connected and !self.wet_port_fault and self.contract_mv >= 9000;
    }

    /// Active-high `VBUS_DET` (`P408`): asserted when >= 4.5 V sink VBUS or active 5 V OTG source.
    pub fn vbusDetPin(self: *const Tps25751s) bool {
        return (self.connected and !self.wet_port_fault and self.contract_mv >= 4500) or self.otgSourcing();
    }

    /// Active-low `WET_PORT_FAULT_N` (`P006`) / `WET_PORT_B_FAULT_N` (`PC12`).
    pub fn wetPortFaultNPin(self: *const Tps25751s) bool {
        return !self.wet_port_fault;
    }

    /// Active-low `USB_OTG_FAULT_N` (`PC11`).
    pub fn otgFaultNPin(self: *const Tps25751s) bool {
        return !self.otg_overcurrent_fault;
    }

    /// Active-low `PD_INT_N` (`P002` Port A) / `PD_B_INT_N` (`P312` Port B).
    pub fn intNPin(self: *const Tps25751s) bool {
        return (self.int_event1 & self.int_mask1) == 0;
    }

    pub fn powerMode(self: *const Tps25751s) PowerMode {
        if (self.wet_port_fault) return .wet_port_locked;
        if (self.otgSourcing()) return .otg_source_5v;
        if (!self.connected) return .battery_only;
        if (self.contract_mv >= 9000 and self.powerMilliWatts() >= 20_000) return .pd_desktop_ready;
        return .usb_5v_portable;
    }

    pub fn powerMilliWatts(self: *const Tps25751s) u32 {
        return (@as(u32, self.contract_mv) * @as(u32, self.contract_ma)) / 1000;
    }

    pub fn activeContractPdo(self: *const Tps25751s) u32 {
        if (!self.connected) return 0;
        const v_units: u32 = @min(self.contract_mv / 50, 0x3FF);
        const i_units: u32 = @min(self.contract_ma / 10, 0x3FF);
        return (v_units << 10) | i_units;
    }

    /// Direct helper for host/firmware testing of the `I2Cr` / `I2Cw` 4CC proxy.
    pub fn proxyWriteReg(self: *Tps25751s, target_addr: u7, reg_addr: u8, payload: []const u8) i2c.I2cError!void {
        if (target_addr != bq25798.address) return error.Nack;
        const chg = self.local_charger orelse return error.Nack;
        var buf: [32]u8 = undefined;
        if (payload.len > buf.len - 1) return error.InvalidLength;
        buf[0] = reg_addr;
        @memcpy(buf[1 .. 1 + payload.len], payload);
        try chg.i2cWrite(buf[0 .. 1 + payload.len]);
        self.proxy_ops +|= 1;
    }

    pub fn proxyReadReg(self: *Tps25751s, target_addr: u7, reg_addr: u8, out: []u8) i2c.I2cError!usize {
        if (target_addr != bq25798.address) return error.Nack;
        const chg = self.local_charger orelse return error.Nack;
        try chg.i2cWrite(&.{reg_addr});
        const n = try chg.i2cRead(out);
        self.proxy_ops +|= 1;
        return n;
    }

    pub fn proxyReadCurrent(self: *Tps25751s, target_addr: u7, out: []u8) i2c.I2cError!usize {
        if (target_addr != bq25798.address) return error.Nack;
        const chg = self.local_charger orelse return error.Nack;
        const n = try chg.i2cRead(out);
        self.proxy_ops +|= 1;
        return n;
    }

    pub fn i2cWrite(self: *Tps25751s, data: []const u8) i2c.I2cError!void {
        if (data.len == 0) return error.InvalidLength;
        self.reg_ptr = data[0];
        if (data.len == 1) return;
        // TI TPS25751 SMBus block-write format: [reg, byte_count, payload...]
        const body = if (data.len >= 2 and data[1] <= data.len - 2) data[2 .. 2 + data[1]] else data[1..];
        switch (self.reg_ptr) {
            reg.data1 => {
                const n = @min(body.len, self.data1.len);
                @memcpy(self.data1[0..n], body[0..n]);
                self.data1_len = n;
            },
            reg.cmd1 => {
                if (body.len >= 4) {
                    @memcpy(&self.cmd1, body[0..4]);
                    const is_proxy = std.mem.eql(u8, &self.cmd1, "I2Cr") or
                        std.mem.eql(u8, &self.cmd1, "I2Cw");
                    if (is_proxy and (self.cmd1_busy_polls_cfg > 0 or self.cmd1_latency_ns > 0)) {
                        self.cmd1_busy = true;
                        self.cmd1_polls_remaining = self.cmd1_busy_polls_cfg;
                        self.cmd1_complete_at_ns = self.last_tick_ns +| self.cmd1_latency_ns;
                    } else {
                        self.execute4cc();
                    }
                }
            },
            reg.int_mask1 => {
                if (body.len >= 4) {
                    self.int_mask1 = std.mem.readInt(u32, body[0..4], .little);
                }
            },
            reg.int_clear1 => {
                if (body.len >= 4) {
                    const clr = std.mem.readInt(u32, body[0..4], .little);
                    self.int_event1 &= ~clr;
                }
            },
            else => {},
        }
    }

    pub fn i2cRead(self: *Tps25751s, out: []u8) i2c.I2cError!usize {
        if (out.len == 0) return 0;
        var tmp: [65]u8 = @splat(0);
        const total: usize = switch (self.reg_ptr) {
            reg.mode => blk: {
                tmp[0] = 4;
                @memcpy(tmp[1..5], "APP ");
                break :blk 5;
            },
            reg.dev_type => blk: {
                tmp[0] = 4;
                @memcpy(tmp[1..5], "TPS2");
                break :blk 5;
            },
            reg.cmd1 => blk: {
                tmp[0] = 4;
                @memcpy(tmp[1..5], &self.cmd1);
                if (self.cmd1_busy) {
                    if (self.cmd1_polls_remaining > 0) {
                        self.cmd1_polls_remaining -= 1;
                    }
                    if (self.cmd1_polls_remaining == 0) {
                        self.execute4cc();
                    }
                }
                break :blk 5;
            },
            reg.data1 => blk: {
                if (self.cmd1_busy) {
                    self.premature_data1_reads +|= 1;
                }
                const n = @min(self.data1_len, 64);
                tmp[0] = @intCast(n);
                @memcpy(tmp[1 .. 1 + n], self.data1[0..n]);
                break :blk 1 + n;
            },
            reg.version => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], 0xF707_1008, .little);
                break :blk 5;
            },
            reg.int_event1 => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], self.int_event1, .little);
                break :blk 5;
            },
            reg.int_mask1 => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], self.int_mask1, .little);
                break :blk 5;
            },
            reg.status => blk: {
                // TI SLVUCR8 Table 3-11: STATUS[10] is Reserved (0h); wet-port
                // liquid detect is signaled via INT_EVENT1 and WET_PORT*_FAULT_N.
                var st: u32 = 0;
                if (self.connected) {
                    st |= 0x0000_0001 | 0x0000_0020; // PlugPresent | PortRole=Sink
                } else if (self.otgSourcing()) {
                    st |= 0x0000_0001; // PlugPresent | PortRole=Source
                }
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], st, .little);
                break :blk 5;
            },
            reg.power_path_status => blk: {
                const pp: u32 = if (self.connected)
                    0x0000_000C
                else if (self.otgSourcing())
                    0x0000_0003
                else
                    0x0000_0000;
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], pp, .little);
                break :blk 5;
            },
            reg.active_contract_pdo => blk: {
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], self.activeContractPdo(), .little);
                break :blk 5;
            },
            reg.active_contract_rdo => blk: {
                const i_units: u32 = @min(self.contract_ma / 10, 0x3FF);
                const rdo: u32 = if (self.connected) ((1 << 28) | (i_units << 10) | i_units) else 0;
                tmp[0] = 4;
                std.mem.writeInt(u32, tmp[1..5], rdo, .little);
                break :blk 5;
            },
            else => 1,
        };
        const copy_len = @min(out.len, total);
        @memcpy(out[0..copy_len], tmp[0..copy_len]);
        return copy_len;
    }

    fn execute4cc(self: *Tps25751s) void {
        self.cmd1_busy = false;
        self.cmd1_polls_remaining = 0;
        if (std.mem.eql(u8, &self.cmd1, "I2Cr")) {
            var resp: [60]u8 = @splat(0);
            if (self.data1_len == 2) {
                // Pointer-retained read (`Tps25751ProxyI2cBus.read`): [target_7bit, read_len]
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const read_len: usize = @min(self.data1[1], 60);
                if (read_len > 0) {
                    if (self.proxyReadCurrent(target, resp[0..read_len])) |n| {
                        self.data1[0] = 0x00;
                        @memcpy(self.data1[1 .. 1 + n], resp[0..n]);
                        self.data1_len = 1 + n;
                    } else |_| {
                        self.data1[0] = 0x01;
                        self.data1_len = 1;
                    }
                } else {
                    self.data1[0] = 0x01;
                    self.data1_len = 1;
                }
            } else if (self.data1_len == 3) {
                // Legacy 3-byte emulator test shim ([target_7bit, reg_addr, read_len]);
                // real TPS25751S silicon requires the 4-byte TI SLVUCR8 format below.
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const reg_addr = self.data1[1];
                const read_len: usize = @min(self.data1[2], 60);
                if (read_len > 0) {
                    if (self.proxyReadReg(target, reg_addr, resp[0..read_len])) |n| {
                        self.data1[0] = 0x00;
                        @memcpy(self.data1[1 .. 1 + n], resp[0..n]);
                        self.data1_len = 1 + n;
                    } else |_| {
                        self.data1[0] = 0x01;
                        self.data1_len = 1;
                    }
                } else {
                    self.data1[0] = 0x01;
                    self.data1_len = 1;
                }
            } else if (self.data1_len >= 4) {
                // TI TPS25751 SLVUCR8 canonical I2Cr: [target_7bit, read_len, offset_len, offset_bytes...]
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const read_len: usize = @min(self.data1[1], 60);
                const offset_len: usize = self.data1[2];
                if (read_len > 0 and offset_len == 0) {
                    if (self.proxyReadCurrent(target, resp[0..read_len])) |n| {
                        self.data1[0] = 0x00;
                        @memcpy(self.data1[1 .. 1 + n], resp[0..n]);
                        self.data1_len = 1 + n;
                    } else |_| {
                        self.data1[0] = 0x01;
                        self.data1_len = 1;
                    }
                } else if (read_len > 0 and offset_len == 1 and self.data1_len >= 4) {
                    const reg_addr = self.data1[3];
                    if (self.proxyReadReg(target, reg_addr, resp[0..read_len])) |n| {
                        self.data1[0] = 0x00;
                        @memcpy(self.data1[1 .. 1 + n], resp[0..n]);
                        self.data1_len = 1 + n;
                    } else |_| {
                        self.data1[0] = 0x01;
                        self.data1_len = 1;
                    }
                } else if (read_len > 0 and offset_len > 1 and offset_len <= self.data1_len - 3) {
                    const reg_addr = self.data1[3];
                    const extra = self.data1[4 .. 3 + offset_len];
                    if (self.proxyWriteReg(target, reg_addr, extra)) |_| {
                        if (self.proxyReadCurrent(target, resp[0..read_len])) |n| {
                            self.data1[0] = 0x00;
                            @memcpy(self.data1[1 .. 1 + n], resp[0..n]);
                            self.data1_len = 1 + n;
                        } else |_| {
                            self.data1[0] = 0x01;
                            self.data1_len = 1;
                        }
                    } else |_| {
                        self.data1[0] = 0x01;
                        self.data1_len = 1;
                    }
                } else {
                    self.data1[0] = 0x01;
                    self.data1_len = 1;
                }
            } else {
                self.data1[0] = 0x01;
                self.data1_len = 1;
            }
            self.cmd1 = .{ 0, 0, 0, 0 };
        } else if (std.mem.eql(u8, &self.cmd1, "I2Cw")) {
            if (self.data1_len == 2) {
                // 1-byte register pointer select (`Tps25751ProxyI2cBus.writeRead`): [target_7bit, reg_addr]
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const reg_addr = self.data1[1];
                if (self.proxyWriteReg(target, reg_addr, &.{})) |_| {
                    self.data1[0] = 0x00;
                } else |_| {
                    self.data1[0] = 0x01;
                }
                self.data1_len = 1;
            } else if (self.data1_len >= 3) {
                // TI TPS25751 TRM I2Cw: [target_7bit, write_len, reg_addr, payload...]
                const target: u7 = @truncate(self.data1[0] & 0x7F);
                const declared_wlen: usize = self.data1[1];
                if (declared_wlen >= 1 and declared_wlen <= self.data1_len - 2) {
                    const reg_addr = self.data1[2];
                    const payload = self.data1[3 .. 2 + declared_wlen];
                    if (self.proxyWriteReg(target, reg_addr, payload)) |_| {
                        self.data1[0] = 0x00;
                    } else |_| {
                        self.data1[0] = 0x01;
                    }
                    self.data1_len = 1;
                } else {
                    self.data1[0] = 0x01;
                    self.data1_len = 1;
                }
            } else {
                self.data1[0] = 0x01;
                self.data1_len = 1;
            }
            self.cmd1 = .{ 0, 0, 0, 0 };
        } else {
            self.cmd1 = .{ 0, 0, 0, 0 };
        }
    }

    pub fn telemetry(self: *const Tps25751s) Telemetry {
        return .{
            .port_address = self.i2c_addr,
            .connected = self.connected,
            .voltage_mv = self.contract_mv,
            .current_ma = self.contract_ma,
            .power_mw = self.powerMilliWatts(),
            .pd_pwr_good = self.pdPwrGoodPin(),
            .vbus_det = self.vbusDetPin(),
            .int_n_pin = self.intNPin(),
            .wet_port_fault = self.wet_port_fault,
            .otg_en = self.otg_en_pin,
            .otg_sourcing = self.otgSourcing(),
            .otg_fault = self.otg_overcurrent_fault,
            .power_mode = self.powerMode(),
            .proxy_ops = self.proxy_ops,
        };
    }
};

fn pollCmd1Ready(pd: *Tps25751s) !u32 {
    var polls: u32 = 0;
    var cmd_buf: [5]u8 = @splat(0xFF);
    while (polls < 8) : (polls += 1) {
        try pd.i2cWrite(&.{reg.cmd1});
        _ = try pd.i2cRead(&cmd_buf);
        if (std.mem.eql(u8, cmd_buf[1..5], &.{ 0, 0, 0, 0 })) return polls;
    }
    return error.Timeout;
}

test "TPS25751S toggles portable/desktop/OTG modes, VBUS_DET, PD_B_INT_N, and proxies BQ25798" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);

    try std.testing.expect(!pd.vbusDetPin());
    pd.setPdContract(5000, 1500);
    try std.testing.expectEqual(PowerMode.usb_5v_portable, pd.powerMode());
    try std.testing.expect(!pd.pdPwrGoodPin());
    try std.testing.expect(pd.vbusDetPin());

    pd.setPdContract(15000, 3000);
    try std.testing.expectEqual(PowerMode.pd_desktop_ready, pd.powerMode());
    try std.testing.expect(pd.pdPwrGoodPin());
    try std.testing.expect(pd.vbusDetPin());
    try std.testing.expectEqual(@as(u16, 15000), chg.vbus_mv);

    // 1. Read BQ25798 PART_INFO (0x48) via async 3-byte I2Cr [target, reg, len].
    //    Immediate DATA1 read before CMD1 clears sees stale input bytes and flags premature read.
    try pd.i2cWrite(&.{ reg.data1, 3, bq25798.address, bq25798.reg.part_info, 1 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    try pd.i2cWrite(&.{reg.data1});
    var buf: [4]u8 = undefined;
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u32, 1), pd.premature_data1_reads);
    try std.testing.expectEqual(bq25798.address, buf[1]); // stale input byte, not status 0x00!
    // Poll CMD1 until busy "I2Cr" clears to 0x0000_0000, then read DATA1 response.
    try std.testing.expect((try pollCmd1Ready(&pd)) >= 1);
    try pd.i2cWrite(&.{reg.data1});
    buf = @splat(0);
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 2), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    try std.testing.expectEqual(bq25798.default_part_info, buf[2]);

    // 2. Read BQ25798 PART_INFO via split I2Cw [target, reg] + I2Cr [target, len] with tick() completion.
    try pd.i2cWrite(&.{ reg.data1, 2, bq25798.address, bq25798.reg.part_info });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'w' });
    try std.testing.expect(pd.cmd1_busy);
    pd.tick(default_cmd1_latency_ns);
    try std.testing.expect(!pd.cmd1_busy);
    try pd.i2cWrite(&.{ reg.data1, 2, bq25798.address, 1 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    buf = @splat(0);
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 2), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    try std.testing.expectEqual(bq25798.default_part_info, buf[2]);

    // 3. TI TRM 4-byte extended I2Cr [target, read_len, offset_len=1, reg]
    try pd.i2cWrite(&.{ reg.data1, 4, bq25798.address, 1, 1, bq25798.reg.part_info });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    buf = @splat(0);
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    try std.testing.expectEqual(bq25798.default_part_info, buf[2]);

    // 4. OTG 5V source mode requires PERIPH_5V_EN=1 (+5V0_PERIPH feed to U209A/B) and locks out on wet-port.
    pd.disconnect();
    try std.testing.expect(!pd.vbusDetPin());
    pd.setOtgEnable(true);
    try std.testing.expect(!pd.otgSourcing()); // PERIPH_5V_EN is LOW at reset!
    pd.setPeriph5vEn(true);
    try std.testing.expect(pd.otgSourcing());
    try std.testing.expect(pd.vbusDetPin());
    try std.testing.expect(pd.otgFaultNPin());
    try std.testing.expectEqual(PowerMode.otg_source_5v, pd.powerMode());

    // Wet-port lockout clears OTG and asserts WET_PORT_FAULT_N without fabricating reserved STATUS[10].
    pd.setWetPortFault(true);
    try std.testing.expect(!pd.wetPortFaultNPin());
    try std.testing.expect(!pd.otgSourcing());
    try std.testing.expectEqual(PowerMode.wet_port_locked, pd.powerMode());
    try pd.i2cWrite(&.{reg.status});
    var st_buf: [5]u8 = @splat(0);
    _ = try pd.i2cRead(&st_buf);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, st_buf[1..5], .little) & 0x0000_0400);
    pd.setOtgEnable(true);
    try std.testing.expect(!pd.otgFaultNPin());

    // 5. Port B (0x21) independent PD_B_INT_N signaling
    var pd_b = Tps25751s{ .i2c_addr = port_b_address };
    try std.testing.expect(pd_b.intNPin());
    pd_b.setPdContract(9000, 2000);
    try std.testing.expect(!pd_b.intNPin());
    try std.testing.expect(pd_b.pdPwrGoodPin());
}

test "TPS25751S INT_MASK1 readback, INT_CLEAR1, malformed 4CC errors, and wet-port lockout" {
    var pd = Tps25751s{};

    try pd.i2cWrite(&.{ reg.int_mask1, 4, 0x08, 0x00, 0x00, 0x00 });
    try pd.i2cWrite(&.{reg.int_mask1});
    var mask_buf: [5]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 5), try pd.i2cRead(&mask_buf));
    try std.testing.expectEqual(@as(u8, 4), mask_buf[0]);
    try std.testing.expectEqual(@as(u32, 0x0000_0008), std.mem.readInt(u32, mask_buf[1..5], .little));

    pd.setPdContract(15_000, 3_000);
    try std.testing.expect(!pd.intNPin());
    try pd.i2cWrite(&.{ reg.int_clear1, 4, 0x08, 0x00, 0x00, 0x00 });
    try std.testing.expect(pd.intNPin());

    // Malformed short 4CC I2Cr and zero-length I2Cw report status 0x01 in DATA1 after CMD1 completes.
    try pd.i2cWrite(&.{ reg.data1, 1, 0x6B });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    var d1: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try pd.i2cRead(&d1));
    try std.testing.expectEqual(@as(u8, 0x01), d1[1]);

    try pd.i2cWrite(&.{ reg.data1, 3, 0x6B, 0x00, 0x01 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'w' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    try std.testing.expectEqual(@as(usize, 2), try pd.i2cRead(&d1));
    try std.testing.expectEqual(@as(u8, 0x01), d1[1]);

    pd.setWetPortFault(true);
    try std.testing.expect(!pd.connected);
    try std.testing.expect(!pd.pdPwrGoodPin());
    try pd.i2cWrite(&.{0x7E});
    var inv: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try pd.i2cRead(&inv));
    try std.testing.expectEqual(@as(u8, 0x00), inv[0]);
    try std.testing.expectError(error.InvalidLength, pd.i2cWrite(&.{}));
}

test "TPS25751S fails closed on truncated I2Cw, enforces IRQ mask/clear latching, and saturates proxy_ops" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);

    const before_ops = pd.proxy_ops;
    try pd.i2cWrite(&.{ reg.data1, 4, bq25798.address, 5, bq25798.reg.vreg_hi, 0x20 });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'w' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    var resp: [8]u8 = @splat(0xFF);
    _ = try pd.i2cRead(&resp);
    try std.testing.expectEqual(@as(u8, 1), resp[0]);
    try std.testing.expectEqual(@as(u8, 0x01), resp[1]);
    try std.testing.expectEqual(before_ops, pd.proxy_ops);

    try std.testing.expect(pd.intNPin());
    pd.setPdContract(15000, 3000);
    try std.testing.expect(!pd.intNPin());

    try pd.i2cWrite(&.{ reg.int_mask1, 4, 0x00, 0x00, 0x00, 0x00 });
    try std.testing.expect(pd.intNPin());
    try pd.i2cWrite(&.{ reg.int_mask1, 4, 0x08, 0x00, 0x00, 0x00 });
    try std.testing.expect(!pd.intNPin());

    try pd.i2cWrite(&.{ reg.int_clear1, 4, 0x08, 0x00, 0x00, 0x00 });
    try std.testing.expect(pd.intNPin());

    var rx: [2]u8 = undefined;
    try std.testing.expectError(error.Nack, pd.proxyReadReg(0x55, 0x00, &rx));
    pd.proxy_ops = std.math.maxInt(u32);
    _ = try pd.proxyReadReg(bq25798.address, bq25798.reg.part_info, &rx);
    try std.testing.expectEqual(std.math.maxInt(u32), pd.proxy_ops);
}

test "TPS25751S proxyWriteReg rejects payloads exceeding 31-byte local buffer" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);
    const oversized: [32]u8 = @splat(0x55);
    try std.testing.expectError(error.InvalidLength, pd.proxyWriteReg(bq25798.address, 0x00, &oversized));
    try std.testing.expectEqual(@as(u64, 0), pd.proxy_ops);
}

test "TPS25751S canonical 4-byte TI SLVUCR8 I2Cr [addr, len, 1, reg] handles single/multi-byte reads and rejects bad offset_len" {
    var chg = bq25798.Bq25798{};
    var pd = Tps25751s{};
    pd.attachLocalCharger(&chg);

    // 1. Canonical 4-byte I2Cr reading BQ25798 PART_INFO (1 byte) increments proxy_ops once.
    const ops_before = pd.proxy_ops;
    try pd.i2cWrite(&.{ reg.data1, 4, bq25798.address, 1, 1, bq25798.reg.part_info });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    var buf: [6]u8 = @splat(0);
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 2), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    try std.testing.expectEqual(bq25798.default_part_info, buf[2]);
    try std.testing.expectEqual(ops_before + 1, pd.proxy_ops);

    // 2. Canonical 4-byte I2Cr reading 2 consecutive bytes (VREG_HI..VREG_LO).
    try pd.i2cWrite(&.{ reg.data1, 4, bq25798.address, 2, 1, bq25798.reg.vreg_hi });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    buf = @splat(0);
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 3), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x00), buf[1]);
    try std.testing.expectEqual(ops_before + 2, pd.proxy_ops);

    // 3. Truncated offset_len (> data1_len - 3) fails closed with status 0x01.
    try pd.i2cWrite(&.{ reg.data1, 4, bq25798.address, 1, 3, bq25798.reg.part_info });
    try pd.i2cWrite(&.{ reg.cmd1, 4, 'I', '2', 'C', 'r' });
    _ = try pollCmd1Ready(&pd);
    try pd.i2cWrite(&.{reg.data1});
    buf = @splat(0xFF);
    _ = try pd.i2cRead(&buf);
    try std.testing.expectEqual(@as(u8, 1), buf[0]);
    try std.testing.expectEqual(@as(u8, 0x01), buf[1]);
    try std.testing.expectEqual(ops_before + 2, pd.proxy_ops);
}
