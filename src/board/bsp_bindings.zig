//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Comptime hardware-trait adapters mapping `hal_mmio.MmioBus` + `pinmux` +
//! `gpio` + `i2c` + `dma_channels` directly to the exact `I2cBus`, `GpioPin`,
//! `Clock`, `PwmOut`, `UartBus`, and `RegBus` contracts of
//! `fw_drv_{power,display,audio,camera,sensors,comms,rtc}` with zero production mocks.
//!
//! Hardware safety guards enforced directly at the bus binding layer:
//! - Power-gated I2C isolators (`PCA9306DCUR` on `IIC1_CAM` via `CAM_PWR_EN`,
//!   `U301` `TPS651851` via `PERIPH_5V_EN`, `U304` `TT21100` via `TP_PWR_EN`,
//!   `U404` audio ICs via `AUDIO_DIG_EN`, and cascaded `U404 + U424` on
//!   `ES9039Q2M @ 0x48` via BOTH `AUDIO_DIG_EN` and `AUDIO_AUX_EN`) block
//!   transfers while any required enable GPIO is LOW.
//! - Direct MCU access to `BQ25798` (`0x6B`) on `I2C_PWR` is rejected; callers
//!   MUST route through `Tps25751ProxyI2cBus` (`I2Cr`/`I2Cw` 4CC proxy on `0x20`).

const std = @import("std");
const clock_tree_hw = @import("clock_tree_hw.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");
const mcu = @import("mcu.zig");
const pinmux = @import("pinmux.zig");

pub const TransferError = error{
    Nack,
    BusBusy,
    ArbitrationLost,
    Timeout,
    IoError,
    InvalidLength,
    IsolatorDisabled,
    ProxyRequired,
};

fn readPortPinHigh(mmio: hal_mmio.MmioBus, p: mcu.PortId) bool {
    const pcntr2_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr2;
    const pcntr2 = mmio.read32(pcntr2_addr);
    return ((pcntr2 >> p.pin) & 1) != 0;
}

fn writePortPinHigh(mmio: hal_mmio.MmioBus, p: mcu.PortId, high: bool) void {
    const bit: u32 = @as(u32, 1) << p.pin;
    // 1. Always program desired output latch via atomic PCNTR3 (POSR/PORR) FIRST so
    //    active-low pins never glitch LOW when switching from input to output, and
    //    steady-state cross-core toggles never perform a 32-bit PCNTR1 RMW.
    const val: u32 = if (high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(p.bank), val);

    // 2. Enable output direction (PDR) only if not already configured as output.
    const pcntr1_addr = hal_mmio.port_io.port0_base +
        @as(usize, p.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr1;
    const cur = mmio.read32(pcntr1_addr);
    if ((cur & bit) == 0) {
        const podr_bit: u32 = bit << 16;
        const next = if (high) (cur | bit | podr_bit) else ((cur | bit) & ~podr_bit);
        mmio.write32(pcntr1_addr, next);
    }
}

/// Freestanding RA8P1 GPIO pin backed by `hal_mmio.MmioBus` (`PCNTR2`/`PCNTR3`).
pub const HardwareGpioPin = struct {
    mmio: hal_mmio.MmioBus,
    signal: gpio.Signal,

    pub fn init(mmio: hal_mmio.MmioBus, signal: gpio.Signal) HardwareGpioPin {
        return .{ .mmio = mmio, .signal = signal };
    }

    pub fn readHigh(self: *const HardwareGpioPin) bool {
        return readPortPinHigh(self.mmio, self.signal.port);
    }

    pub fn writeHigh(self: *HardwareGpioPin, high: bool) void {
        writePortPinHigh(self.mmio, self.signal.port, high);
    }

    /// Comptime binder producing any `fw_drv_*` `GpioPin` trait struct.
    pub fn bind(self: *HardwareGpioPin, comptime TargetGpio: type) TargetGpio {
        if (@hasField(TargetGpio, "setHigh") and @hasField(TargetGpio, "readHigh")) {
            // `fw_drv_comms.GpioPin` inline fn-ptr layout.
            const Glue = struct {
                fn setHigh(raw: *anyopaque, high: bool) void {
                    const p: *HardwareGpioPin = @ptrCast(@alignCast(raw));
                    p.writeHigh(high);
                }
                fn readHighFn(raw: *anyopaque) bool {
                    const p: *const HardwareGpioPin = @ptrCast(@alignCast(raw));
                    return p.readHigh();
                }
            };
            return .{ .ptr = self, .setHigh = Glue.setHigh, .readHigh = Glue.readHighFn };
        }

        const VTable = @typeInfo(@FieldType(TargetGpio, "vtable")).pointer.child;
        const ReadFn = @typeInfo(@FieldType(VTable, "read")).pointer.child;
        const ReadRet = @typeInfo(ReadFn).@"fn".return_type orelse @compileError("missing read return type");
        const ReadPayload = @typeInfo(ReadRet).error_union.payload;

        const Glue = struct {
            fn read(raw: *anyopaque) ReadRet {
                const p: *const HardwareGpioPin = @ptrCast(@alignCast(raw));
                const high = p.readHigh();
                if (ReadPayload == bool) return high;
                return if (high) .high else .low;
            }
            const WriteRet = @typeInfo(@typeInfo(@FieldType(VTable, "write")).pointer.child).@"fn".return_type orelse @compileError("missing write return type");
            fn write(raw: *anyopaque, level: ReadPayload) WriteRet {
                const p: *HardwareGpioPin = @ptrCast(@alignCast(raw));
                const high = if (ReadPayload == bool) level else (level == .high);
                p.writeHigh(high);
            }
            const vt: VTable = .{ .read = read, .write = write };
        };

        if (@hasField(TargetGpio, "ctx")) {
            return .{ .ctx = self, .vtable = &Glue.vt };
        }
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding monotonic millisecond clock backed by hardware counter / AGT0 ticks.
pub const HardwareClock = struct {
    now_ms_fn: *const fn (*anyopaque) u64,
    delay_ms_fn: *const fn (*anyopaque, u32) void,
    ctx: *anyopaque,

    pub fn init(
        ctx: *anyopaque,
        now_ms_fn: *const fn (*anyopaque) u64,
        delay_ms_fn: *const fn (*anyopaque, u32) void,
    ) HardwareClock {
        return .{ .now_ms_fn = now_ms_fn, .delay_ms_fn = delay_ms_fn, .ctx = ctx };
    }

    pub fn nowMs(self: *const HardwareClock) u64 {
        return self.now_ms_fn(self.ctx);
    }

    pub fn delayMs(self: *HardwareClock, ms: u32) void {
        self.delay_ms_fn(self.ctx, ms);
    }

    /// Comptime binder producing any `fw_drv_*` `Clock` trait struct.
    pub fn bind(self: *HardwareClock, comptime TargetClock: type) TargetClock {
        if (@hasField(TargetClock, "sleepMs")) {
            const Glue = struct {
                fn now(raw: *anyopaque) u64 {
                    const c: *const HardwareClock = @ptrCast(@alignCast(raw));
                    return c.nowMs();
                }
                fn sleep(raw: *anyopaque, ms: u32) void {
                    const c: *HardwareClock = @ptrCast(@alignCast(raw));
                    c.delayMs(ms);
                }
            };
            return .{ .ptr = self, .nowMs = Glue.now, .sleepMs = Glue.sleep };
        }
        const VTable = @typeInfo(@FieldType(TargetClock, "vtable")).pointer.child;
        const Glue = struct {
            fn now(raw: *anyopaque) u64 {
                const c: *const HardwareClock = @ptrCast(@alignCast(raw));
                return c.nowMs();
            }
            fn delay(raw: *anyopaque, ms: u32) void {
                const c: *HardwareClock = @ptrCast(@alignCast(raw));
                c.delayMs(ms);
            }
            const vt: VTable = .{ .nowMs = now, .delayMs = delay };
        };
        if (@hasField(TargetClock, "ctx")) {
            return .{ .ctx = self, .vtable = &Glue.vt };
        }
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding RA8P1 RIIC0/1/2 controller enforcing Rev 1.1 `PCA9306` isolator
/// enable checks and blocking direct MCU access to private `BQ25798` (`0x6B`).
pub const HardwareRiicBus = struct {
    mmio: hal_mmio.MmioBus,
    bus_id: i2c.BusId,
    channel: u8,
    poll_limit: u32 = 32_768,

    pub fn init(mmio: hal_mmio.MmioBus, bus_id: i2c.BusId) ?HardwareRiicBus {
        const ch = hal_mmio.riic.channelForBus(bus_id) orelse return null;
        return .{ .mmio = mmio, .bus_id = bus_id, .channel = ch };
    }

    const riic_off_icmr3: usize = 0x04;
    const riic_icmr3_ackbt: u8 = 1 << 3;
    const riic_icmr3_ackwp: u8 = 1 << 4;
    const riic_icmr3_wait: u8 = 1 << 6;
    const riic_icsr2_rdrf: u8 = 1 << 5;
    const riic_icsr2_tend: u8 = 1 << 6;
    const riic_icsr2_err_stop_mask: u8 =
        hal_mmio.riic.icsr2_start | hal_mmio.riic.icsr2_stop | hal_mmio.riic.icsr2_nackf | hal_mmio.riic.icsr2_al;

    const PowerGatedTarget = struct {
        bus_id: i2c.BusId,
        addr: u7,
        enable_port: ?mcu.PortId,
        secondary_enable_port: ?mcu.PortId,
    };

    const power_gated_targets = blk: {
        @setEvalBranchQuota(200_000);
        var count: usize = 0;
        for (i2c.devices) |dev| {
            if (dev.power_gated) count += 1;
        }
        var out: [count]PowerGatedTarget = undefined;
        var idx: usize = 0;
        for (i2c.devices) |dev| {
            if (!dev.power_gated) continue;
            const en_port: ?mcu.PortId = if (dev.enable_signal) |en_name|
                if (pinmux.findBySignal(en_name)) |entry| entry.port else null
            else
                null;
            const sec_port: ?mcu.PortId = if (dev.secondary_enable_signal) |sec_name|
                if (pinmux.findBySignal(sec_name)) |entry| entry.port else null
            else
                null;
            out[idx] = .{
                .bus_id = dev.bus,
                .addr = dev.address_7bit,
                .enable_port = en_port,
                .secondary_enable_port = sec_port,
            };
            idx += 1;
        }
        break :blk out;
    };

    /// Enforce Rev 1.1 hardware safety rules before issuing START on the physical bus.
    pub fn checkAccessPolicy(self: *const HardwareRiicBus, addr: u7) TransferError!void {
        if (!i2c.isValid7BitAddress(addr)) return error.Nack;
        if (self.bus_id == .i2c_pwr and addr == i2c.addr.bq25798) {
            return error.ProxyRequired;
        }
        for (power_gated_targets) |tgt| {
            if (tgt.bus_id == self.bus_id and tgt.addr == addr) {
                const port = tgt.enable_port orelse return error.IsolatorDisabled;
                if (!readPortPinHigh(self.mmio, port)) {
                    return error.IsolatorDisabled;
                }
                if (tgt.secondary_enable_port) |sec_port| {
                    if (!readPortPinHigh(self.mmio, sec_port)) {
                        return error.IsolatorDisabled;
                    }
                }
                break;
            }
        }
    }

    fn waitIcsr2(self: *const HardwareRiicBus, base: usize, mask: u8) TransferError!void {
        for (0..self.poll_limit) |_| {
            const sr = self.mmio.read8(base + hal_mmio.riic.off_icsr2);
            if ((sr & hal_mmio.riic.icsr2_nackf) != 0) return error.Nack;
            if ((sr & hal_mmio.riic.icsr2_al) != 0) return error.ArbitrationLost;
            if ((sr & mask) != 0) return;
        }
        return error.Timeout;
    }

    fn clearIcsr2Flags(self: *const HardwareRiicBus, base: usize) void {
        const sr = self.mmio.read8(base + hal_mmio.riic.off_icsr2);
        self.mmio.write8(base + hal_mmio.riic.off_icsr2, sr & ~riic_icsr2_err_stop_mask);
    }

    /// HUM Ch 39.3.3 / 39.3.4: poll until `ICSR2.STOP` asserts (or bus returns idle
    /// with `BBSY=0, SP=0` on arbitration loss / stateless mocks), then clear
    /// `ICSR2.STOP | NACKF | AL` so the next `START` never hits `error.BusBusy`.
    fn waitStopAndClear(self: *const HardwareRiicBus, base: usize) TransferError!void {
        for (0..self.poll_limit) |_| {
            const cr2 = self.mmio.read8(base + hal_mmio.riic.off_iccr2);
            const sr = self.mmio.read8(base + hal_mmio.riic.off_icsr2);
            if ((sr & hal_mmio.riic.icsr2_stop) != 0) {
                self.clearIcsr2Flags(base);
                return;
            }
            if ((cr2 & (hal_mmio.riic.iccr2_bbsy | hal_mmio.riic.iccr2_sp)) == 0) {
                return;
            }
        }
        return error.Timeout;
    }

    fn setIcmr3Wait(self: *const HardwareRiicBus, base: usize) void {
        const mr3 = self.mmio.read8(base + riic_off_icmr3);
        self.mmio.write8(base + riic_off_icmr3, mr3 | riic_icmr3_wait);
    }

    fn setIcmr3Nack(self: *const HardwareRiicBus, base: usize) void {
        const mr3 = self.mmio.read8(base + riic_off_icmr3);
        self.mmio.write8(base + riic_off_icmr3, mr3 | riic_icmr3_ackwp);
        self.mmio.write8(base + riic_off_icmr3, mr3 | riic_icmr3_ackwp | riic_icmr3_ackbt);
    }

    fn clearIcmr3WaitAndNack(self: *const HardwareRiicBus, base: usize) void {
        const mr3 = self.mmio.read8(base + riic_off_icmr3);
        const cleared = mr3 & ~(riic_icmr3_wait | riic_icmr3_ackbt);
        self.mmio.write8(base + riic_off_icmr3, mr3 | riic_icmr3_ackwp);
        self.mmio.write8(base + riic_off_icmr3, cleared | riic_icmr3_ackwp);
        self.mmio.write8(base + riic_off_icmr3, cleared & ~riic_icmr3_ackwp);
    }

    pub fn write(self: *HardwareRiicBus, addr: u7, data: []const u8) TransferError!void {
        try self.checkAccessPolicy(addr);
        const base = hal_mmio.riic.base(self.channel) orelse return error.IoError;
        if ((self.mmio.read8(base + hal_mmio.riic.off_iccr2) & hal_mmio.riic.iccr2_bbsy) != 0) {
            return error.BusBusy;
        }
        self.clearIcsr2Flags(base);
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_st);
        var stop_sent = false;
        errdefer if (!stop_sent) {
            self.clearIcsr2Flags(base);
            self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
            self.waitStopAndClear(base) catch {};
        };
        try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
        self.mmio.write8(base + hal_mmio.riic.off_icdrt, (@as(u8, addr) << 1) | 0);
        for (data) |byte| {
            try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
            self.mmio.write8(base + hal_mmio.riic.off_icdrt, byte);
        }
        // HUM Ch 39.3.3: wait for TEND, clear ICSR2.STOP, issue STOP, wait for STOP & clear.
        try self.waitIcsr2(base, riic_icsr2_tend);
        self.clearIcsr2Flags(base);
        stop_sent = true;
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
        try self.waitStopAndClear(base);
    }

    /// HUM Ch 39.11 (Issuing a Restart Condition): wait for hardware to auto-clear
    /// `ICCR2.RS` before writing the read address to `ICDRT` (a write while `RS = 1`
    /// is silently dropped on RA8P1 silicon and `ra8-emulator`).
    fn waitRestartClear(self: *const HardwareRiicBus, base: usize) TransferError!void {
        for (0..self.poll_limit) |_| {
            const sr = self.mmio.read8(base + hal_mmio.riic.off_icsr2);
            if ((sr & hal_mmio.riic.icsr2_nackf) != 0) return error.Nack;
            if ((sr & hal_mmio.riic.icsr2_al) != 0) return error.ArbitrationLost;
            if ((self.mmio.read8(base + hal_mmio.riic.off_iccr2) & hal_mmio.riic.iccr2_rs) == 0) {
                return;
            }
        }
        return error.Timeout;
    }

    fn readAfterStart(
        self: *HardwareRiicBus,
        base: usize,
        addr: u7,
        out: []u8,
        stop_sent: *bool,
    ) TransferError!void {
        try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
        self.mmio.write8(base + hal_mmio.riic.off_icdrt, (@as(u8, addr) << 1) | 1);
        // HUM Ch 39.3.4: wait for RDRF after read-address phase (also detects NACKF/AL).
        try self.waitIcsr2(base, riic_icsr2_rdrf);
        if (out.len == 0) {
            self.clearIcsr2Flags(base);
            stop_sent.* = true;
            self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
            _ = self.mmio.read8(base + hal_mmio.riic.off_icdrr);
            try self.waitStopAndClear(base);
            return;
        }
        if (out.len <= 2) self.setIcmr3Wait(base);
        if (out.len == 1) self.setIcmr3Nack(base);
        // HUM Ch 39.3.4: mandatory dummy ICDRR read to prime the receive shift clock.
        _ = self.mmio.read8(base + hal_mmio.riic.off_icdrr);
        for (out, 0..) |*slot, idx| {
            try self.waitIcsr2(base, riic_icsr2_rdrf);
            const remain = out.len - idx;
            switch (remain) {
                3 => self.setIcmr3Wait(base),
                2 => self.setIcmr3Nack(base),
                1 => {
                    self.clearIcsr2Flags(base);
                    stop_sent.* = true;
                    self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
                },
                else => {},
            }
            slot.* = self.mmio.read8(base + hal_mmio.riic.off_icdrr);
        }
        // HUM Ch 39.3.4: clear WAIT and ACKBT immediately after the final ICDRR read so the
        // deferred STOP condition fires cleanly on RA8P1 silicon and ra8-emulator RIIC, then
        // wait for ICSR2.STOP and clear STOP/NACKF/AL before the next START.
        self.clearIcmr3WaitAndNack(base);
        try self.waitStopAndClear(base);
    }

    pub fn read(self: *HardwareRiicBus, addr: u7, out: []u8) TransferError!void {
        try self.checkAccessPolicy(addr);
        const base = hal_mmio.riic.base(self.channel) orelse return error.IoError;
        if ((self.mmio.read8(base + hal_mmio.riic.off_iccr2) & hal_mmio.riic.iccr2_bbsy) != 0) {
            return error.BusBusy;
        }
        self.clearIcsr2Flags(base);
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_st);
        var stop_sent = false;
        errdefer if (!stop_sent) {
            self.clearIcmr3WaitAndNack(base);
            self.clearIcsr2Flags(base);
            self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
            // HUM Ch 39.3.4: dummy ICDRR read releases SCL if receive held it LOW on NACK/abort.
            _ = self.mmio.read8(base + hal_mmio.riic.off_icdrr);
            self.waitStopAndClear(base) catch {};
        };
        try self.readAfterStart(base, addr, out, &stop_sent);
    }

    /// Combined write-then-read transaction using a Repeated START (`ICCR2.RS`,
    /// HUM Ch 39.11) without releasing the bus between register pointer write and read.
    pub fn writeRead(self: *HardwareRiicBus, addr: u7, tx: []const u8, rx: []u8) TransferError!void {
        if (tx.len == 0) return self.read(addr, rx);
        try self.checkAccessPolicy(addr);
        const base = hal_mmio.riic.base(self.channel) orelse return error.IoError;
        if ((self.mmio.read8(base + hal_mmio.riic.off_iccr2) & hal_mmio.riic.iccr2_bbsy) != 0) {
            return error.BusBusy;
        }
        self.clearIcsr2Flags(base);
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_st);
        var stop_sent = false;
        var in_read_phase = false;
        errdefer if (!stop_sent) {
            if (in_read_phase) self.clearIcmr3WaitAndNack(base);
            self.clearIcsr2Flags(base);
            self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_sp);
            if (in_read_phase) _ = self.mmio.read8(base + hal_mmio.riic.off_icdrr);
            self.waitStopAndClear(base) catch {};
        };
        try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
        self.mmio.write8(base + hal_mmio.riic.off_icdrt, (@as(u8, addr) << 1) | 0);
        for (tx) |byte| {
            try self.waitIcsr2(base, hal_mmio.riic.icsr2_tdre);
            self.mmio.write8(base + hal_mmio.riic.off_icdrt, byte);
        }
        // HUM Ch 39.3.3 / 39.11: wait for TEND, then emit Repeated START (ICCR2.RS)
        // and wait for RS to auto-clear before issuing the SLA+R address byte.
        try self.waitIcsr2(base, riic_icsr2_tend);
        self.clearIcsr2Flags(base);
        self.mmio.write8(base + hal_mmio.riic.off_iccr2, hal_mmio.riic.iccr2_rs);
        try self.waitRestartClear(base);
        in_read_phase = true;
        try self.readAfterStart(base, addr, rx, &stop_sent);
    }

    pub fn bind(self: *HardwareRiicBus, comptime TargetI2c: type) TargetI2c {
        return bindGenericI2c(HardwareRiicBus, self, TargetI2c);
    }
};

/// `TPS25751S` (`0x20` on `I2C_PWR`) `I2Cr`/`I2Cw` 4CC proxy adapter providing
/// safe MCU access to `BQ25798` (`0x6B`) on private `I2C_PD_LOCAL`.
pub const Tps25751ProxyI2cBus = struct {
    pub const reg_cmd1: u8 = 0x08;
    pub const reg_data1: u8 = 0x09;
    pub const pd_port_a_addr: u7 = i2c.addr.tps25751_port_a;

    upstream: *HardwareRiicBus,
    max_payload: usize = 16,
    cmd_poll_limit: u32 = 64,

    pub fn init(i2c_pwr_bus: *HardwareRiicBus) Tps25751ProxyI2cBus {
        return .{ .upstream = i2c_pwr_bus };
    }

    fn verifyTargetAllowed(addr: u7) TransferError!void {
        if (addr != i2c.addr.bq25798 and addr != i2c.addr.cat24c512_port_a) {
            return error.Nack;
        }
    }

    /// TI SLVUCR8: poll `CMD1 (0x08)` until all 4 command bytes clear to `0`
    /// before reading `DATA1 (0x09)` (rejecting `"!CMD"` immediately).
    fn waitCmd1Complete(self: *Tps25751ProxyI2cBus) TransferError!void {
        var cmd_buf: [5]u8 = @splat(0);
        for (0..self.cmd_poll_limit) |_| {
            try self.upstream.writeRead(pd_port_a_addr, &.{reg_cmd1}, &cmd_buf);
            if (cmd_buf[0] < 4) return error.Nack;
            if (std.mem.eql(u8, cmd_buf[1..5], "!CMD")) return error.Nack;
            if ((cmd_buf[1] | cmd_buf[2] | cmd_buf[3] | cmd_buf[4]) == 0) return;
        }
        return error.Timeout;
    }

    pub fn write(self: *Tps25751ProxyI2cBus, addr: u7, data: []const u8) TransferError!void {
        try verifyTargetAllowed(addr);
        var frame: [22]u8 = undefined;
        const cap = @min(self.max_payload, frame.len - 4);
        if (data.len == 0 or data.len > cap) return error.InvalidLength;
        // TI TPS25751S 4CC I2Cw DATA1 payload: [reg_data1, smb_len, target_7bit, write_len, reg_addr, payload...]
        frame[0] = reg_data1;
        frame[1] = @intCast(data.len + 2);
        frame[2] = addr;
        frame[3] = @intCast(data.len);
        @memcpy(frame[4 .. 4 + data.len], data);
        try self.upstream.write(pd_port_a_addr, frame[0 .. 4 + data.len]);
        try self.upstream.write(pd_port_a_addr, &.{ reg_cmd1, 4, 'I', '2', 'C', 'w' });
        try self.waitCmd1Complete();
        var st_buf: [2]u8 = @splat(0);
        try self.upstream.writeRead(pd_port_a_addr, &.{reg_data1}, &st_buf);
        if (st_buf[0] < 1 or st_buf[1] != 0x00) return error.Nack;
    }

    fn readViaReg(self: *Tps25751ProxyI2cBus, addr: u7, reg_addr: u8, out: []u8) TransferError!void {
        try verifyTargetAllowed(addr);
        var raw: [20]u8 = @splat(0);
        const cap = @min(self.max_payload, raw.len - 2);
        if (out.len == 0 or out.len > cap) return error.InvalidLength;
        // TI TPS25751S SLVUCR8 4CC I2Cr DATA1 payload:
        // [reg_data1, 4, target_7bit, read_len, offset_len=1, reg_addr]
        try self.upstream.write(pd_port_a_addr, &.{ reg_data1, 4, addr, @intCast(out.len), 1, reg_addr });
        try self.upstream.write(pd_port_a_addr, &.{ reg_cmd1, 4, 'I', '2', 'C', 'r' });
        try self.waitCmd1Complete();
        // SMBus DATA1 readback format: [byte_count, status(0=ok), rx_bytes...]
        try self.upstream.writeRead(pd_port_a_addr, &.{reg_data1}, raw[0 .. 2 + out.len]);
        if (raw[0] < 1 + out.len or raw[1] != 0x00) return error.Nack;
        @memcpy(out, raw[2 .. 2 + out.len]);
    }

    pub fn read(self: *Tps25751ProxyI2cBus, addr: u7, out: []u8) TransferError!void {
        try self.readViaReg(addr, 0x00, out);
    }

    pub fn writeRead(self: *Tps25751ProxyI2cBus, addr: u7, tx: []const u8, rx: []u8) TransferError!void {
        if (tx.len == 0) return error.InvalidLength;
        if (tx.len > 1) {
            try self.write(addr, tx);
        }
        try self.readViaReg(addr, tx[0], rx);
    }

    pub fn bind(self: *Tps25751ProxyI2cBus, comptime TargetI2c: type) TargetI2c {
        return bindGenericI2c(Tps25751ProxyI2cBus, self, TargetI2c);
    }
};

fn hasError(comptime ErrSet: type, comptime name: []const u8) bool {
    if (@typeInfo(ErrSet).error_set.error_names) |names| {
        inline for (names) |en| {
            if (std.mem.eql(u8, en, name)) return true;
        }
    }
    return false;
}

fn errOrFallback(comptime ErrSet: type, comptime name: []const u8, comptime fallback: []const u8) ErrSet {
    if (comptime hasError(ErrSet, name)) return @field(ErrSet, name);
    return @field(ErrSet, fallback);
}

fn mapI2cErr(comptime ErrSet: type, err: TransferError) ErrSet {
    return switch (err) {
        error.Nack, error.IsolatorDisabled, error.ProxyRequired => errOrFallback(ErrSet, "Nack", "Timeout"),
        error.BusBusy => errOrFallback(ErrSet, "BusBusy", "Timeout"),
        error.ArbitrationLost => errOrFallback(ErrSet, "ArbitrationLost", "Timeout"),
        error.Timeout => errOrFallback(ErrSet, "Timeout", "Nack"),
        error.InvalidLength => errOrFallback(ErrSet, "InvalidLength", "Timeout"),
        error.IoError => errOrFallback(ErrSet, "IoError", "Timeout"),
    };
}

fn bindGenericI2c(comptime Impl: type, self: *Impl, comptime TargetI2c: type) TargetI2c {
    const VTable = @typeInfo(@FieldType(TargetI2c, "vtable")).pointer.child;
    const WriteFn = @typeInfo(@FieldType(VTable, "write")).pointer.child;
    const WriteRet = @typeInfo(WriteFn).@"fn".return_type orelse @compileError("missing write return type");
    const ErrSet = @typeInfo(WriteRet).error_union.error_set;

    const Glue = struct {
        fn w(raw: *anyopaque, addr: u7, data: []const u8) ErrSet!void {
            const p: *Impl = @ptrCast(@alignCast(raw));
            p.write(addr, data) catch |e| return mapI2cErr(ErrSet, e);
        }
        fn r(raw: *anyopaque, addr: u7, buf: []u8) ErrSet!void {
            const p: *Impl = @ptrCast(@alignCast(raw));
            p.read(addr, buf) catch |e| return mapI2cErr(ErrSet, e);
        }
        fn wr(raw: *anyopaque, addr: u7, tx: []const u8, rx: []u8) ErrSet!void {
            const p: *Impl = @ptrCast(@alignCast(raw));
            p.writeRead(addr, tx, rx) catch |e| return mapI2cErr(ErrSet, e);
        }
        const vt: VTable = .{ .write = w, .read = r, .writeRead = wr };
    };

    if (@hasField(TargetI2c, "ctx")) {
        return .{ .ctx = self, .vtable = &Glue.vt };
    }
    return .{ .ptr = self, .vtable = &Glue.vt };
}

/// Freestanding `fw_drv_rtc.RegBus` adapter backed by `hal_mmio.MmioBus` + base offset.
pub const HardwareRegBus = struct {
    mmio: hal_mmio.MmioBus,
    base_addr: usize,

    pub fn init(mmio: hal_mmio.MmioBus, base_addr: usize) HardwareRegBus {
        return .{ .mmio = mmio, .base_addr = base_addr };
    }

    pub fn bind(self: *HardwareRegBus, comptime TargetRegBus: type) TargetRegBus {
        const VTable = @typeInfo(@FieldType(TargetRegBus, "vtable")).pointer.child;
        const R8Ret = @typeInfo(@typeInfo(@FieldType(VTable, "read8")).pointer.child).@"fn".return_type orelse @compileError("missing read8 return type");
        const ErrSet = @typeInfo(R8Ret).error_union.error_set;
        const Glue = struct {
            fn checkedAlignedAddr(base_addr: usize, off: usize, comptime align_bytes: usize) ErrSet!usize {
                const addr = std.math.add(usize, base_addr, off) catch return errOrFallback(ErrSet, "IoError", "BusError");
                if (addr == 0 or (addr & (align_bytes - 1)) != 0) {
                    return errOrFallback(ErrSet, "IoError", "BusError");
                }
                return addr;
            }
            fn r8(raw: *anyopaque, off: usize) ErrSet!u8 {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                return p.mmio.read8(try checkedAlignedAddr(p.base_addr, off, 1));
            }
            fn w8(raw: *anyopaque, off: usize, v: u8) ErrSet!void {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                p.mmio.write8(try checkedAlignedAddr(p.base_addr, off, 1), v);
            }
            fn r16(raw: *anyopaque, off: usize) ErrSet!u16 {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                return p.mmio.read16(try checkedAlignedAddr(p.base_addr, off, 2));
            }
            fn w16(raw: *anyopaque, off: usize, v: u16) ErrSet!void {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                p.mmio.write16(try checkedAlignedAddr(p.base_addr, off, 2), v);
            }
            fn r32(raw: *anyopaque, off: usize) ErrSet!u32 {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                return p.mmio.read32(try checkedAlignedAddr(p.base_addr, off, 4));
            }
            fn w32(raw: *anyopaque, off: usize, v: u32) ErrSet!void {
                const p: *const HardwareRegBus = @ptrCast(@alignCast(raw));
                p.mmio.write32(try checkedAlignedAddr(p.base_addr, off, 4), v);
            }
            const vt: VTable = .{
                .read8 = r8,
                .write8 = w8,
                .read16 = r16,
                .write16 = w16,
                .read32 = r32,
                .write32 = w32,
            };
        };
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding `fw_drv_display.PwmOut` adapter backed by GPT10 Cool/Warm frontlight channels.
pub const HardwareFrontlightPwm = struct {
    pub const Channel = enum(u1) { cool = 0, warm = 1 };

    pub const gpt_clock_hz: u32 = clock_tree_hw.default_pclkd_hz;
    pub const min_period_counts: u32 = 100;
    pub const max_freq_hz: u32 = gpt_clock_hz / min_period_counts;

    mmio: hal_mmio.MmioBus,
    channel: Channel,
    period_counts: u32 = gpt_clock_hz / 25_000,
    duty_counts: u32 = 0,
    last_duty_bps: u16 = 0,

    pub fn init(mmio: hal_mmio.MmioBus, channel: Channel) HardwareFrontlightPwm {
        return .{ .mmio = mmio, .channel = channel };
    }

    pub fn setDutyBps(self: *HardwareFrontlightPwm, duty_bps: u16) bool {
        if (duty_bps > 10_000) return false;
        self.last_duty_bps = duty_bps;
        self.duty_counts = @intCast((@as(u64, self.period_counts) * duty_bps) / 10_000);
        return hal_mmio.timers.setFrontlightChannelPwm(
            self.mmio,
            self.channel == .warm,
            self.period_counts,
            self.duty_counts,
        );
    }

    pub fn bind(self: *HardwareFrontlightPwm, comptime TargetPwm: type) TargetPwm {
        const VTable = @typeInfo(@FieldType(TargetPwm, "vtable")).pointer.child;
        const DutyRet = @typeInfo(@typeInfo(@FieldType(VTable, "setDutyBps")).pointer.child).@"fn".return_type orelse @compileError("missing setDutyBps return type");
        const ErrSet = @typeInfo(DutyRet).error_union.error_set;
        const Glue = struct {
            fn setFreq(raw: *anyopaque, freq_hz: u32) ErrSet!void {
                if (freq_hz == 0 or freq_hz > max_freq_hz) return error.InvalidFrequency;
                const p: *HardwareFrontlightPwm = @ptrCast(@alignCast(raw));
                p.period_counts = gpt_clock_hz / freq_hz;
                _ = p.setDutyBps(p.last_duty_bps);
            }
            fn setDuty(raw: *anyopaque, duty_bps: u16) ErrSet!void {
                const p: *HardwareFrontlightPwm = @ptrCast(@alignCast(raw));
                if (!p.setDutyBps(duty_bps)) return error.InvalidDuty;
            }
            const vt: VTable = .{ .setFrequencyHz = setFreq, .setDutyBps = setDuty };
        };
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

/// Freestanding `fw_drv_audio.UartBus` adapter backed by RA8P1 `SCI5` (`FSC-BT1058`) or `SCI0`.
pub const HardwareSciUart = struct {
    mmio: hal_mmio.MmioBus,
    channel: u8,
    poll_limit: u32 = 4096,

    pub fn init(mmio: hal_mmio.MmioBus, channel: u8) ?HardwareSciUart {
        if (hal_mmio.sci.base(channel) == null) return null;
        return .{ .mmio = mmio, .channel = channel };
    }

    pub fn bind(self: *HardwareSciUart, comptime TargetUart: type) TargetUart {
        const VTable = @typeInfo(@FieldType(TargetUart, "vtable")).pointer.child;
        const WRet = @typeInfo(@typeInfo(@FieldType(VTable, "write")).pointer.child).@"fn".return_type orelse @compileError("missing write return type");
        const ErrSet = @typeInfo(WRet).error_union.error_set;
        const Glue = struct {
            fn w(raw: *anyopaque, data: []const u8) ErrSet!usize {
                const u: *HardwareSciUart = @ptrCast(@alignCast(raw));
                var written: usize = 0;
                for (data) |byte| {
                    if (!hal_mmio.sci.writeByteBlocking(u.mmio, u.channel, byte, u.poll_limit)) {
                        return if (written > 0) written else error.Timeout;
                    }
                    written += 1;
                }
                return written;
            }
            fn r(raw: *anyopaque, out: []u8) ErrSet!usize {
                const u: *HardwareSciUart = @ptrCast(@alignCast(raw));
                const base = hal_mmio.sci.base(u.channel) orelse return errOrFallback(ErrSet, "IoError", "Timeout");
                var n: usize = 0;
                while (n < out.len and (u.mmio.read32(base + hal_mmio.sci.off_csr) & hal_mmio.sci.csr_rdrf) != 0) : (n += 1) {
                    out[n] = @truncate(u.mmio.read32(base + hal_mmio.sci.off_rdr));
                }
                return n;
            }
            const vt: VTable = .{ .write = w, .read = r };
        };
        return .{ .ptr = self, .vtable = &Glue.vt };
    }
};

const TestMmio = struct {
    port_in: [16]u32 = @splat(0),
    last_tx_addr: u8 = 0,
    tx_log: [64]u8 = @splat(0),
    tx_len: usize = 0,
    rx_byte: u8 = 0x5A,
    rx_seq: []const u8 = &.{},
    rx_seq_idx: usize = 0,
    cmd1_busy_polls: u8 = 0,
    last_reg_ptr: u8 = 0,
    tx_in_xfer: usize = 0,
    rx_in_xfer: usize = 0,
    iccr2_val: u8 = 0,
    icsr2_sticky: u8 = 0,
    stop_delay_polls: u8 = 0,
    default_stop_delay: u8 = 4,
    stop_pending: bool = false,
    require_icdrr_release: bool = false,
    icdrr_released_after_sp: bool = false,
    inject_nack_after_addr: bool = false,
    inject_nack_on_read_addr: bool = false,
    stall_stop_forever: bool = false,
    stall_rs_forever: bool = false,
    rs_pending: bool = false,
    rs_count: usize = 0,
    rs_while_idle: usize = 0,
    rs_dropped_writes: usize = 0,
    st_count: usize = 0,
    stop_observed_count: usize = 0,
    stop_cleared_count: usize = 0,
    icmr3_val: u8 = 0,
    saw_wait_set: bool = false,
    saw_ackbt_set: bool = false,
    now_val: u64 = 1234,

    fn bus(self: *TestMmio) hal_mmio.MmioBus {
        return .{
            .ptr = self,
            .read8Fn = r8,
            .write8Fn = w8,
            .read16Fn = r16,
            .write16Fn = w16,
            .read32Fn = r32,
            .write32Fn = w32,
            .barrierFn = onBarrier,
        };
    }

    fn setPin(self: *TestMmio, p: mcu.PortId, high: bool) void {
        const bit: u32 = @as(u32, 1) << p.pin;
        if (high) self.port_in[p.bank] |= bit else self.port_in[p.bank] &= ~bit;
    }

    fn r8(ptr: *anyopaque, addr: usize) u8 {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        const off = addr & 0xFF;
        if (off == hal_mmio.riic.off_icsr2) {
            if (self.stop_pending and !self.stall_stop_forever and !self.require_icdrr_release and (self.icmr3_val & HardwareRiicBus.riic_icmr3_wait) == 0) {
                if (self.stop_delay_polls > 0) {
                    self.stop_delay_polls -= 1;
                }
                if (self.stop_delay_polls == 0) {
                    self.stop_pending = false;
                    self.iccr2_val &= ~(hal_mmio.riic.iccr2_bbsy | hal_mmio.riic.iccr2_sp);
                    self.icsr2_sticky |= hal_mmio.riic.icsr2_stop;
                    self.stop_observed_count += 1;
                }
            }
            return hal_mmio.riic.icsr2_tdre | HardwareRiicBus.riic_icsr2_tend | HardwareRiicBus.riic_icsr2_rdrf | self.icsr2_sticky;
        }
        if (off == hal_mmio.riic.off_iccr2) {
            const ans = self.iccr2_val;
            if (self.rs_pending and !self.stall_rs_forever) {
                self.rs_pending = false;
                self.iccr2_val &= ~hal_mmio.riic.iccr2_rs;
            }
            return ans;
        }
        if (off == HardwareRiicBus.riic_off_icmr3) return self.icmr3_val;
        if (off == hal_mmio.riic.off_icdrr) {
            if (self.stop_pending and self.require_icdrr_release) {
                self.require_icdrr_release = false;
                self.icdrr_released_after_sp = true;
            }
            const idx = self.rx_in_xfer;
            self.rx_in_xfer += 1;
            if (idx == 0) return 0x00; // dummy read
            const pos = idx - 1;
            if (self.last_reg_ptr == Tps25751ProxyI2cBus.reg_cmd1) {
                if (pos == 0) return 4;
                if (self.cmd1_busy_polls > 0) {
                    const busy_tag = "I2Cr";
                    if (pos == 4) self.cmd1_busy_polls -= 1;
                    return busy_tag[pos - 1];
                }
                return 0x00;
            }
            if (self.rx_seq.len > 0) {
                const s_pos = self.rx_seq_idx;
                self.rx_seq_idx += 1;
                return if (s_pos < self.rx_seq.len) self.rx_seq[s_pos] else self.rx_byte;
            }
            return self.rx_byte;
        }
        return 0;
    }
    fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        const off = addr & 0xFF;
        if (off == hal_mmio.riic.off_iccr2) {
            if ((val & hal_mmio.riic.iccr2_st) != 0) {
                self.st_count += 1;
                self.tx_in_xfer = 0;
                self.rx_in_xfer = 0;
                self.rs_pending = false;
                self.iccr2_val = (self.iccr2_val & ~hal_mmio.riic.iccr2_rs) | hal_mmio.riic.iccr2_bbsy;
                self.icsr2_sticky &= ~hal_mmio.riic.icsr2_stop;
                self.stop_pending = false;
            }
            if ((val & hal_mmio.riic.iccr2_rs) != 0) {
                if ((self.iccr2_val & hal_mmio.riic.iccr2_bbsy) == 0) {
                    self.rs_while_idle += 1;
                }
                self.rs_count += 1;
                self.tx_in_xfer = 0;
                self.rx_in_xfer = 0;
                self.rs_pending = true;
                self.iccr2_val |= hal_mmio.riic.iccr2_rs;
                self.icsr2_sticky |= hal_mmio.riic.icsr2_start;
            }
            if ((val & hal_mmio.riic.iccr2_sp) != 0) {
                self.rs_pending = false;
                self.iccr2_val = (self.iccr2_val & ~hal_mmio.riic.iccr2_rs) | hal_mmio.riic.iccr2_sp;
                self.stop_pending = true;
                self.stop_delay_polls = self.default_stop_delay;
            }
        } else if (off == hal_mmio.riic.off_icsr2) {
            if ((self.icsr2_sticky & hal_mmio.riic.icsr2_stop) != 0 and (val & hal_mmio.riic.icsr2_stop) == 0) {
                self.stop_cleared_count += 1;
            }
            self.icsr2_sticky &= val;
        } else if (off == HardwareRiicBus.riic_off_icmr3) {
            self.icmr3_val = val;
            if ((val & HardwareRiicBus.riic_icmr3_wait) != 0) self.saw_wait_set = true;
            if ((val & HardwareRiicBus.riic_icmr3_ackbt) != 0) self.saw_ackbt_set = true;
        } else if (off == hal_mmio.riic.off_icdrt) {
            if (self.rs_pending) {
                self.rs_dropped_writes += 1;
                return;
            }
            if (self.tx_in_xfer == 0 and (self.inject_nack_after_addr or (self.inject_nack_on_read_addr and (val & 1) != 0))) {
                self.icsr2_sticky |= hal_mmio.riic.icsr2_nackf;
                self.inject_nack_after_addr = false;
                self.inject_nack_on_read_addr = false;
                if ((val & 1) != 0) self.require_icdrr_release = true;
            }
            if (self.tx_in_xfer == 1) self.last_reg_ptr = val;
            self.tx_in_xfer += 1;
            if (self.tx_len < self.tx_log.len) {
                self.tx_log[self.tx_len] = val;
                self.tx_len += 1;
            }
        }
    }
    fn r16(_: *anyopaque, _: usize) u16 {
        return 0;
    }
    fn w16(_: *anyopaque, _: usize, _: u16) void {}
    fn r32(ptr: *anyopaque, addr: usize) u32 {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            return self.port_in[bank];
        }
        return 0;
    }
    fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        if (addr >= hal_mmio.port_io.port0_base and addr < hal_mmio.port_io.port0_base + 16 * 0x20) {
            const bank = (addr - hal_mmio.port_io.port0_base) / 0x20;
            self.port_in[bank] |= (val & 0xFFFF);
            self.port_in[bank] &= ~(val >> 16);
        }
    }
    fn onBarrier(_: *anyopaque) void {}
    fn nowMs(ptr: *anyopaque) u64 {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        return self.now_val;
    }
    fn delayMs(ptr: *anyopaque, ms: u32) void {
        const self: *TestMmio = @ptrCast(@alignCast(ptr));
        self.now_val += ms;
    }
};

test "PCA9306 camera isolation blocks IMX708 while CAM_PWR_EN=0 and allows when CAM_PWR_EN=1" {
    var hw: TestMmio = .{};
    var cam_i2c = HardwareRiicBus.init(hw.bus(), .iic1_cam) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?HardwareRiicBus, null), HardwareRiicBus.init(hw.bus(), .i2c_pd_local));

    // CAM_PWR_EN is LOW -> transfer to IMX708 (0x1A) must fail closed with IsolatorDisabled.
    try std.testing.expectError(error.IsolatorDisabled, cam_i2c.write(i2c.addr.imx708, &.{ 0x00, 0x16 }));

    // Assert CAM_PWR_EN via HardwareGpioPin -> transfer succeeds cleanly.
    var cam_en = HardwareGpioPin.init(hw.bus(), gpio.camera.pwr_en);
    cam_en.writeHigh(true);
    try std.testing.expect(cam_en.readHigh());
    try cam_i2c.write(i2c.addr.imx708, &.{ 0x00, 0x16 });
    try std.testing.expectEqual(@as(u8, (@as(u8, i2c.addr.imx708) << 1)), hw.tx_log[0]);
}

test "BQ25798 direct I2C_PWR access is rejected and routed through TPS25751S 4CC proxy" {
    var hw: TestMmio = .{};
    var pwr_i2c = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ProxyRequired, pwr_i2c.write(i2c.addr.bq25798, &.{ 0x00, 0x10 }));

    var proxy = Tps25751ProxyI2cBus.init(&pwr_i2c);
    var rx: [1]u8 = .{0};
    hw.cmd1_busy_polls = 2; // Verify proxy polls CMD1 until 0 before reading DATA1
    hw.rx_seq = &.{ 2, 0x00, 0x5A };
    try proxy.writeRead(i2c.addr.bq25798, &.{0x10}, &rx);
    try std.testing.expectEqual(@as(u8, 0x5A), rx[0]);
    try std.testing.expectEqual(@as(u8, 0), hw.cmd1_busy_polls);
    try std.testing.expect(hw.saw_wait_set);
    try std.testing.expect(hw.saw_ackbt_set);
    try std.testing.expectEqual(@as(u8, 0), hw.icmr3_val & (HardwareRiicBus.riic_icmr3_wait | HardwareRiicBus.riic_icmr3_ackbt));
    // Verify TI SLVUCR8 4CC I2Cr 4-byte framing on wire:
    // [addr_w, reg_data1=0x09, len=4, bq=0x6B, read_len=1, offset_len=1, reg=0x10].
    try std.testing.expectEqual(@as(u8, 0x09), hw.tx_log[1]);
    try std.testing.expectEqual(@as(u8, 4), hw.tx_log[2]);
    try std.testing.expectEqual(@as(u8, i2c.addr.bq25798), hw.tx_log[3]);
    try std.testing.expectEqual(@as(u8, 1), hw.tx_log[4]);
    try std.testing.expectEqual(@as(u8, 1), hw.tx_log[5]);
    try std.testing.expectEqual(@as(u8, 0x10), hw.tx_log[6]);
    // First address byte on wire must target TPS25751 Port A (0x20), never BQ25798 directly.
    try std.testing.expectEqual(@as(u8, (@as(u8, i2c.addr.tps25751_port_a) << 1)), hw.tx_log[0]);

    // Verify multi-byte I2Cr read framing: [addr_w, 0x09, 4, 0x6B, read_len=2, offset_len=1, reg=0x1C].
    hw.tx_len = 0;
    hw.rx_seq = &.{ 3, 0x00, 0x6B, 0x22 };
    hw.rx_seq_idx = 0;
    var rx2: [2]u8 = .{ 0, 0 };
    try proxy.writeRead(i2c.addr.bq25798, &.{0x1C}, &rx2);
    try std.testing.expectEqualSlices(u8, &.{ 0x6B, 0x22 }, &rx2);
    try std.testing.expectEqualSlices(
        u8,
        &.{ (@as(u8, i2c.addr.tps25751_port_a) << 1), 0x09, 4, i2c.addr.bq25798, 2, 1, 0x1C },
        hw.tx_log[0..7],
    );

    // Verify I2Cw also polls CMD1 and rejects non-zero DATA1[1] status.
    hw.rx_seq = &.{ 1, 0x00 };
    hw.rx_seq_idx = 0;
    try proxy.write(i2c.addr.bq25798, &.{ 0x10, 0x42 });
    hw.rx_seq = &.{ 1, 0x01 };
    hw.rx_seq_idx = 0;
    try std.testing.expectError(error.Nack, proxy.write(i2c.addr.bq25798, &.{ 0x10, 0x42 }));
}

test "ES9039Q2M @ 0x48 enforces BOTH AUDIO_DIG_EN (U404) AND AUDIO_AUX_EN (U424)" {
    var hw: TestMmio = .{};
    var sens_bus = HardwareRiicBus.init(hw.bus(), .i2c_sens) orelse return error.TestUnexpectedResult;

    // Both LOW -> blocked.
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.es9039q2m, &.{0x00}));

    // AUDIO_DIG_EN=1 alone opens U404 (XU316/ADC allowed) but U424 blocks ES9039Q2M.
    hw.setPin(gpio.audio.dig_en.port, true);
    try sens_bus.write(i2c.addr.xu316_ctrl, &.{0x00});
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.es9039q2m, &.{0x00}));

    // AUDIO_AUX_EN=1 alone without AUDIO_DIG_EN still blocks ES9039Q2M.
    hw.setPin(gpio.audio.dig_en.port, false);
    hw.setPin(gpio.audio.aux_en.port, true);
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.es9039q2m, &.{0x00}));

    // Both AUDIO_DIG_EN=1 and AUDIO_AUX_EN=1 -> ES9039Q2M allowed.
    hw.setPin(gpio.audio.dig_en.port, true);
    try sens_bus.write(i2c.addr.es9039q2m, &.{0x00});
}

test "comptime trait binders adapt cleanly to all fw_drv_* GpioPin, Clock, I2cBus, and RegBus shapes" {
    const PowerErr = error{ Nack, BusBusy, ArbitrationLost, Timeout, IoError, InvalidLength };
    const PowerGpioErr = error{ IoError, UnsupportedMode };
    const PowerLevel = enum(u1) { low = 0, high = 1 };
    const PowerI2c = struct {
        ctx: *anyopaque,
        vtable: *const struct {
            write: *const fn (*anyopaque, u7, []const u8) PowerErr!void,
            read: *const fn (*anyopaque, u7, []u8) PowerErr!void,
            writeRead: *const fn (*anyopaque, u7, []const u8, []u8) PowerErr!void,
        },
    };
    const PowerGpio = struct {
        ctx: *anyopaque,
        vtable: *const struct {
            read: *const fn (*anyopaque) PowerGpioErr!PowerLevel,
            write: *const fn (*anyopaque, PowerLevel) PowerGpioErr!void,
        },
    };
    const CommsGpio = struct {
        ptr: *anyopaque,
        setHigh: *const fn (*anyopaque, bool) void,
        readHigh: *const fn (*anyopaque) bool,
    };
    const CommsClock = struct {
        ptr: *anyopaque,
        nowMs: *const fn (*anyopaque) u64,
        sleepMs: *const fn (*anyopaque, u32) void,
    };

    var hw: TestMmio = .{};
    var pwr_bus = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    const bound_i2c = pwr_bus.bind(PowerI2c);
    try bound_i2c.vtable.write(bound_i2c.ctx, i2c.addr.tmp1075, &.{0x00});

    var pin = HardwareGpioPin.init(hw.bus(), gpio.power.periph_5v_en);
    const bound_pg = pin.bind(PowerGpio);
    try bound_pg.vtable.write(bound_pg.ctx, .high);
    try std.testing.expectEqual(PowerLevel.high, try bound_pg.vtable.read(bound_pg.ctx));

    const bound_cg = pin.bind(CommsGpio);
    try std.testing.expect(bound_cg.readHigh(bound_cg.ptr));

    var clk = HardwareClock.init(&hw, TestMmio.nowMs, TestMmio.delayMs);
    const bound_clk = clk.bind(CommsClock);
    try std.testing.expectEqual(@as(u64, 1234), bound_clk.nowMs(bound_clk.ptr));
    bound_clk.sleepMs(bound_clk.ptr, 50);
    try std.testing.expectEqual(@as(u64, 1284), bound_clk.nowMs(bound_clk.ptr));
}

test "bsp_bindings fault injection: invalid I2C/SCI IDs, isolator gates, bus errors with STOP, and proxy bounds" {
    var hw: TestMmio = .{};
    // Private PD local buses and invalid SCI channels return null cleanly.
    try std.testing.expectEqual(@as(?HardwareRiicBus, null), HardwareRiicBus.init(hw.bus(), .i2c_pdb_local));
    try std.testing.expectEqual(@as(?HardwareSciUart, null), HardwareSciUart.init(hw.bus(), hal_mmio.sci.channel_count));

    // Reserved 7-bit I2C addresses rejected before touching hardware; direct BQ25798 blocked with ProxyRequired.
    var pwr_bus = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.Nack, pwr_bus.write(0x00, &.{0x01}));
    try std.testing.expectError(error.Nack, pwr_bus.write(0x78, &.{0x01}));
    try std.testing.expectError(error.ProxyRequired, pwr_bus.write(i2c.addr.bq25798, &.{0x00}));
    try std.testing.expectError(error.IsolatorDisabled, pwr_bus.write(i2c.addr.tps651851, &.{0x01}));

    // Sensor bus power-gated ICs fail closed while TP_PWR_EN / AUDIO_DIG_EN are LOW.
    var sens_bus = HardwareRiicBus.init(hw.bus(), .i2c_sens) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.tt21100, &.{0x00}));
    try std.testing.expectError(error.IsolatorDisabled, sens_bus.write(i2c.addr.es9039q2m, &.{0x00}));

    // Proxy rejects disallowed targets, empty slices, and payloads past stack frame cap even if max_payload is raised.
    var proxy = Tps25751ProxyI2cBus.init(&pwr_bus);
    proxy.max_payload = 64;
    var big: [24]u8 = @splat(0xAA);
    try std.testing.expectError(error.Nack, proxy.write(i2c.addr.tmp1075, &.{0x00}));
    try std.testing.expectError(error.InvalidLength, proxy.write(i2c.addr.bq25798, &.{}));
    try std.testing.expectError(error.InvalidLength, proxy.write(i2c.addr.bq25798, &big));
    try std.testing.expectError(error.InvalidLength, proxy.read(i2c.addr.bq25798, &big));

    // NACK/AL/Timeout mid-transfer issues STOP via errdefer so RIIC never hangs in BBSY=1.
    const FaultRiicHw = struct {
        iccr2_val: u8 = 0,
        icsr2_val: u8 = 0,
        stop_issued: bool = false,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2) return s.iccr2_val;
            if ((addr & 0xFF) == hal_mmio.riic.off_icsr2) return s.icsr2_val;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2 and (val & hal_mmio.riic.iccr2_sp) != 0) s.stop_issued = true;
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var busy_hw: FaultRiicHw = .{ .iccr2_val = hal_mmio.riic.iccr2_bbsy };
    var busy_bus = HardwareRiicBus.init(busy_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.BusBusy, busy_bus.write(i2c.addr.tmp1075, &.{0x00}));

    var nack_hw: FaultRiicHw = .{ .icsr2_val = hal_mmio.riic.icsr2_nackf };
    var nack_bus = HardwareRiicBus.init(nack_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.Nack, nack_bus.write(i2c.addr.tmp1075, &.{0x00}));
    try std.testing.expect(nack_hw.stop_issued);

    var al_hw: FaultRiicHw = .{ .icsr2_val = hal_mmio.riic.icsr2_al };
    var al_bus = HardwareRiicBus.init(al_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ArbitrationLost, al_bus.read(i2c.addr.tmp1075, big[0..1]));
    try std.testing.expect(al_hw.stop_issued);

    var to_hw: FaultRiicHw = .{ .icsr2_val = 0 };
    var to_bus = HardwareRiicBus.init(to_hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    to_bus.poll_limit = 4;
    try std.testing.expectError(error.Timeout, to_bus.write(i2c.addr.tmp1075, &.{0x00}));
    try std.testing.expect(to_hw.stop_issued);

    // Frontlight PWM rejects duty > 10_000 bps and zero period_counts.
    var pwm = HardwareFrontlightPwm.init(hw.bus(), .cool);
    try std.testing.expect(!pwm.setDutyBps(10_001));
    pwm.period_counts = 0;
    try std.testing.expect(!pwm.setDutyBps(5_000));
}

test "HardwareRegBus rejects null, overflow, and misaligned 16/32-bit offsets cleanly" {
    const TestErr = error{IoError};
    const TestRegBus = struct {
        ptr: *anyopaque,
        vtable: *const VTable,
        pub const VTable = struct {
            read8: *const fn (*anyopaque, usize) TestErr!u8,
            write8: *const fn (*anyopaque, usize, u8) TestErr!void,
            read16: *const fn (*anyopaque, usize) TestErr!u16,
            write16: *const fn (*anyopaque, usize, u16) TestErr!void,
            read32: *const fn (*anyopaque, usize) TestErr!u32,
            write32: *const fn (*anyopaque, usize, u32) TestErr!void,
        };
    };
    const CountingMmio = struct {
        reads: usize = 0,
        writes: usize = 0,
        last_addr: usize = 0,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = noop };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reads += 1;
            s.last_addr = addr;
            return 0xAA;
        }
        fn w8(ptr: *anyopaque, addr: usize, _: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.writes += 1;
            s.last_addr = addr;
        }
        fn r16(ptr: *anyopaque, addr: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reads += 1;
            s.last_addr = addr;
            return 0xBEEF;
        }
        fn w16(ptr: *anyopaque, addr: usize, _: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.writes += 1;
            s.last_addr = addr;
        }
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.reads += 1;
            s.last_addr = addr;
            return 0x1234_5678;
        }
        fn w32(ptr: *anyopaque, addr: usize, _: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.writes += 1;
            s.last_addr = addr;
        }
        fn noop(_: *anyopaque) void {}
    };

    var hw: CountingMmio = .{};
    var reg_bus = HardwareRegBus.init(hw.bus(), 0x4008_0000);
    const bound = reg_bus.bind(TestRegBus);
    try std.testing.expectError(error.IoError, bound.vtable.read16(bound.ptr, 1));
    try std.testing.expectError(error.IoError, bound.vtable.write16(bound.ptr, 3, 0x1234));
    try std.testing.expectError(error.IoError, bound.vtable.read32(bound.ptr, 2));
    try std.testing.expectError(error.IoError, bound.vtable.write32(bound.ptr, 1, 0xCAFE_BABE));
    try std.testing.expectError(error.IoError, bound.vtable.read32(bound.ptr, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(usize, 0), hw.reads);
    try std.testing.expectEqual(@as(usize, 0), hw.writes);

    var zero_bus = HardwareRegBus.init(hw.bus(), 0);
    const zbound = zero_bus.bind(TestRegBus);
    try std.testing.expectError(error.IoError, zbound.vtable.read8(zbound.ptr, 0));
    try std.testing.expectError(error.IoError, zbound.vtable.write8(zbound.ptr, 0, 1));
    try std.testing.expectEqual(@as(usize, 0), hw.reads);
    try std.testing.expectEqual(@as(usize, 0), hw.writes);

    try bound.vtable.write32(bound.ptr, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(usize, 1), hw.writes);
    try std.testing.expectEqual(@as(usize, 0x4008_0004), hw.last_addr);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try bound.vtable.read32(bound.ptr, 8));
    try std.testing.expectEqual(@as(usize, 1), hw.reads);
}

test "HardwareRiicBus writeRead uses Repeated START (ICCR2.RS), waits for RS/STOP clear, and recovers NACK/timeout" {
    var hw: TestMmio = .{ .default_stop_delay = 8, .rx_seq = &.{ 0x12, 0x34 } };
    var pwr_bus = HardwareRiicBus.init(hw.bus(), .i2c_pwr) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pwr_bus.poll_limit >= 32_768);

    // writeRead() must emit ST -> tx -> Repeated START (RS, while BBSY=1) -> rx -> single STOP.
    var rx: [2]u8 = .{ 0, 0 };
    try pwr_bus.writeRead(i2c.addr.tmp1075, &.{0x00}, &rx);
    try std.testing.expectEqualSlices(u8, &.{ 0x12, 0x34 }, &rx);
    try std.testing.expectEqual(@as(usize, 1), hw.st_count);
    try std.testing.expectEqual(@as(usize, 1), hw.rs_count);
    try std.testing.expectEqual(@as(usize, 0), hw.rs_while_idle);
    try std.testing.expectEqual(@as(usize, 0), hw.rs_dropped_writes);
    try std.testing.expectEqual(@as(usize, 1), hw.stop_observed_count);
    try std.testing.expectEqual(@as(usize, 1), hw.stop_cleared_count);
    try std.testing.expectEqual(@as(u8, 0), hw.iccr2_val & hal_mmio.riic.iccr2_bbsy);
    try std.testing.expectEqual(@as(u8, 0), hw.icsr2_sticky & hal_mmio.riic.icsr2_stop);

    // Empty tx slice falls back cleanly to plain START+read without emitting RS.
    hw.rx_seq = &.{ 0x55, 0x66 };
    hw.rx_seq_idx = 0;
    try pwr_bus.writeRead(i2c.addr.tmp1075, &.{}, &rx);
    try std.testing.expectEqualSlices(u8, &.{ 0x55, 0x66 }, &rx);
    try std.testing.expectEqual(@as(usize, 2), hw.st_count);
    try std.testing.expectEqual(@as(usize, 1), hw.rs_count);
    try std.testing.expectEqual(@as(usize, 2), hw.stop_observed_count);

    // Second immediate write() must also succeed without BusBusy.
    try pwr_bus.write(i2c.addr.tmp1075, &.{ 0x01, 0x60 });
    try std.testing.expectEqual(@as(usize, 3), hw.stop_observed_count);
    try std.testing.expectEqual(@as(usize, 3), hw.stop_cleared_count);

    // Read address NACK after Repeated START must issue SP, dummy-read ICDRR to release SCL,
    // wait STOP, and clear flags so a subsequent writeRead() succeeds immediately.
    hw.inject_nack_on_read_addr = true;
    hw.icdrr_released_after_sp = false;
    try std.testing.expectError(error.Nack, pwr_bus.writeRead(i2c.addr.tmp1075, &.{0x00}, &rx));
    try std.testing.expect(hw.icdrr_released_after_sp);
    try std.testing.expectEqual(@as(u8, 0), hw.iccr2_val & hal_mmio.riic.iccr2_bbsy);
    try std.testing.expectEqual(@as(u8, 0), hw.icsr2_sticky & (hal_mmio.riic.icsr2_stop | hal_mmio.riic.icsr2_nackf));

    hw.rx_seq = &.{ 0xAB, 0xCD };
    hw.rx_seq_idx = 0;
    try pwr_bus.writeRead(i2c.addr.tmp1075, &.{0x02}, &rx);
    try std.testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD }, &rx);
    try std.testing.expectEqual(@as(usize, 0), hw.rs_dropped_writes);

    // If ICCR2.RS remains stuck HIGH, writeRead() times out cleanly and issues STOP via errdefer.
    hw.stall_rs_forever = true;
    pwr_bus.poll_limit = 8;
    const stops_before_rs_to = hw.stop_observed_count;
    try std.testing.expectError(error.Timeout, pwr_bus.writeRead(i2c.addr.tmp1075, &.{0x00}, &rx));
    try std.testing.expectEqual(stops_before_rs_to + 1, hw.stop_observed_count);
    hw.stall_rs_forever = false;

    // If BBSY remains stuck HIGH after STOP, write() times out cleanly instead of hanging.
    hw.stall_stop_forever = true;
    try std.testing.expectError(error.Timeout, pwr_bus.write(i2c.addr.tmp1075, &.{0x00}));
}
