//! Shared I2C/I3C bus primitives, Rev 1.1 bus IDs, isolator hooks, and stream
//! bridges for `bsikar/ra8-dap-ereader`.
const std = @import("std");

pub const BusId = enum(u8) {
    /// IIC2_A (P709 SCL / P708 SDA): TPS25751A (0x20), TPS25751B (0x21),
    /// TPS61052 (0x33), MAX17261 (0x36), TMP1075 (0x49), TPS651851 (0x68).
    i2c_pwr = 0,
    /// IIC0_A (P410 SCL / P409 SDA): LIS2DTW12 (0x18), TT21100 (0x24),
    /// XU316 (0x42), OPT4001 (0x44), ES9039Q2M (0x48), TLV320ADC5120 (0x4E).
    i2c_sens = 1,
    /// IIC1_A (P512 SCL / P511 SDA): IMX708 (0x1A), DW9807 (0x0C), OV5640 (0x3C).
    iic1_cam = 2,
    /// Private TPS25751 Port A local controller bus: CAT24C512 (0x50) + BQ25798 (0x6B).
    i2c_pd_local = 3,
    /// Private TPS25751 Port B local controller bus: CAT24C512 (0x50).
    i2c_pdb_local = 4,
    /// RA8P1 I3C0 bus (shared target interface when operating in I2C/I3C mode).
    i3c = 5,

    /// Maps MCU-attached hardware I2C buses to RA8P1 RIIC channel index (0..2).
    /// Returns null for private PD local buses and I3C.
    pub fn riicChannel(self: BusId) ?u8 {
        return switch (self) {
            .i2c_sens => 0,
            .iic1_cam => 1,
            .i2c_pwr => 2,
            .i2c_pd_local, .i2c_pdb_local, .i3c => null,
        };
    }

    pub fn isI3c(self: BusId) bool {
        return self == .i3c;
    }

    pub fn isPrivateLocal(self: BusId) bool {
        return self == .i2c_pd_local or self == .i2c_pdb_local;
    }

    pub fn label(self: BusId) []const u8 {
        return switch (self) {
            .i2c_pwr => "I2C_PWR",
            .i2c_sens => "I2C_SENS",
            .iic1_cam => "IIC1_CAM",
            .i2c_pd_local => "I2C_PD_LOCAL",
            .i2c_pdb_local => "I2C_PDB_LOCAL",
            .i3c => "I3C0",
        };
    }
};

pub const I2cError = error{
    Nack,
    BusIsolated,
    InvalidLength,
    UnsupportedCommand,
};

/// Optional bus isolator callback hook (e.g. `Pca9306.checkAccess`) allowing
/// power-gated ICs (`Tps651851` U301, `Tt21100` U304, etc.) to report isolated
/// bus accesses without introducing cross-module import dependencies.
pub const IsolatorHook = struct {
    ctx: *anyopaque,
    checkAccessFn: *const fn (*anyopaque, u7) bool,
    checkSettledAccessFn: ?*const fn (*anyopaque, u7, u64) bool = null,
    now_ns_ptr: ?*const u64 = null,

    pub fn checkAccess(self: IsolatorHook, addr: u7) bool {
        if (self.now_ns_ptr) |clock_ptr| {
            if (clock_ptr.* > 0) {
                if (self.checkSettledAccessFn) |settled_fn| {
                    return settled_fn(self.ctx, addr, clock_ptr.*);
                }
            }
        }
        return self.checkAccessFn(self.ctx, addr);
    }

    pub fn checkSettledAccess(self: IsolatorHook, addr: u7, now_ns: u64) bool {
        if (self.checkSettledAccessFn) |settled_fn| {
            return settled_fn(self.ctx, addr, now_ns);
        }
        return self.checkAccessFn(self.ctx, addr);
    }

    pub fn from(comptime IsoT: type, iso: *IsoT) IsolatorHook {
        const Glue = struct {
            fn check(raw: *anyopaque, addr: u7) bool {
                const p: *IsoT = @ptrCast(@alignCast(raw));
                return p.checkAccess(addr);
            }
            fn checkSettled(raw: *anyopaque, addr: u7, now_ns: u64) bool {
                const p: *IsoT = @ptrCast(@alignCast(raw));
                if (@hasDecl(IsoT, "checkSettledAccess")) {
                    return p.checkSettledAccess(addr, now_ns);
                }
                return p.checkAccess(addr);
            }
        };
        return .{
            .ctx = iso,
            .checkAccessFn = Glue.check,
            .checkSettledAccessFn = Glue.checkSettled,
        };
    }

    pub fn fromWithClock(comptime IsoT: type, iso: *IsoT, now_ns_ptr: *const u64) IsolatorHook {
        var hook = from(IsoT, iso);
        hook.now_ns_ptr = now_ns_ptr;
        return hook;
    }
};

/// Generic byte-stream transaction framing buffer bridging single-byte RIIC/I3C
/// callbacks (`write(byte)` / `read(dst)` / `stop()` / `acks()`) to any
/// slice-oriented virtual IC implementing `i2cAck`, `i2cWrite`, and `i2cRead`.
/// If the target device also declares `i2cBusAck(*Self) bool`, `onAck` calls it
/// so isolated ICs can record address-probe violations.
pub fn StreamBridge(comptime DeviceType: type) type {
    return struct {
        const Self = @This();

        device: *DeviceType = undefined,
        bus: BusId = .i2c_pwr,
        dev_addr: u7 = 0,
        settle_hook_primary: ?IsolatorHook = null,
        settle_hook_secondary: ?IsolatorHook = null,
        tx_buf: [80]u8 = @splat(0),
        tx_len: usize = 0,
        tx_overflow: bool = false,
        attached: bool = false,

        pub fn bind(self: *Self, dev: *DeviceType) void {
            self.device = dev;
            self.tx_len = 0;
            self.tx_overflow = false;
            self.attached = true;
        }

        pub fn bindOnBus(self: *Self, dev: *DeviceType, bus: BusId) void {
            self.bus = bus;
            self.bind(dev);
        }

        pub fn attachSettleChecks(self: *Self, addr: u7, primary: ?IsolatorHook, secondary: ?IsolatorHook) void {
            self.dev_addr = addr;
            self.settle_hook_primary = primary;
            self.settle_hook_secondary = secondary;
        }

        fn checkSettleOnAck(self: *const Self, acked: bool) void {
            if (!acked) return;
            if (self.settle_hook_primary) |h| _ = h.checkAccess(self.dev_addr);
            if (self.settle_hook_secondary) |h| _ = h.checkAccess(self.dev_addr);
        }

        /// Clear buffered TX bytes and overflow state after a bus abort or arbitration loss.
        pub fn reset(self: *Self) void {
            self.tx_len = 0;
            self.tx_overflow = false;
        }

        pub fn onWriteByte(ctx: *anyopaque, byte: u8) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return;
            if (self.tx_len < self.tx_buf.len) {
                self.tx_buf[self.tx_len] = byte;
                self.tx_len += 1;
            } else {
                self.tx_overflow = true;
            }
        }

        pub fn onRead(ctx: *anyopaque, dst: []u8) usize {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return 0;
            if (self.tx_overflow) {
                self.tx_len = 0;
                self.tx_overflow = false;
                return 0;
            }
            if (self.tx_len > 0) {
                self.device.i2cWrite(self.tx_buf[0..self.tx_len]) catch {
                    self.tx_len = 0;
                    return 0;
                };
                self.tx_len = 0;
            }
            return self.device.i2cRead(dst) catch 0;
        }

        pub fn onStop(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return;
            if (self.tx_overflow) {
                self.tx_len = 0;
                self.tx_overflow = false;
                return;
            }
            if (self.tx_len > 0) {
                self.device.i2cWrite(self.tx_buf[0..self.tx_len]) catch {};
                self.tx_len = 0;
            }
        }

        pub fn onAck(ctx: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.attached) return false;
            const ok = if (comptime @hasDecl(DeviceType, "i2cBusAck"))
                self.device.i2cBusAck()
            else
                self.device.i2cAck();
            self.checkSettleOnAck(ok);
            return ok;
        }
    };
}

test "BusId maps RIIC0/1/2, private local PD buses, and I3C cleanly" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(BusId.i2c_pwr));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(BusId.i2c_sens));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(BusId.iic1_cam));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(BusId.i2c_pd_local));
    try std.testing.expectEqual(@as(u8, 4), @backingInt(BusId.i2c_pdb_local));
    try std.testing.expectEqual(@as(u8, 5), @backingInt(BusId.i3c));

    try std.testing.expectEqual(@as(?u8, 0), BusId.i2c_sens.riicChannel());
    try std.testing.expectEqual(@as(?u8, 1), BusId.iic1_cam.riicChannel());
    try std.testing.expectEqual(@as(?u8, 2), BusId.i2c_pwr.riicChannel());
    try std.testing.expectEqual(@as(?u8, null), BusId.i2c_pd_local.riicChannel());
    try std.testing.expectEqual(@as(?u8, null), BusId.i2c_pdb_local.riicChannel());
    try std.testing.expectEqual(@as(?u8, null), BusId.i3c.riicChannel());
    try std.testing.expect(BusId.i3c.isI3c());
    try std.testing.expect(BusId.i2c_pd_local.isPrivateLocal());
    try std.testing.expectEqualStrings("I3C0", BusId.i3c.label());
}

test "IsolatorHook forwards access checks cleanly" {
    const MockIso = struct {
        pass: bool = false,
        violations: u32 = 0,
        last_addr: u7 = 0,
        pub fn checkAccess(self: *@This(), addr: u7) bool {
            if (!self.pass) {
                self.violations +|= 1;
                self.last_addr = addr;
                return false;
            }
            return true;
        }
    };
    var iso = MockIso{};
    const hook = IsolatorHook.from(MockIso, &iso);
    try std.testing.expect(!hook.checkAccess(0x24));
    try std.testing.expectEqual(@as(u32, 1), iso.violations);
    try std.testing.expectEqual(@as(u7, 0x24), iso.last_addr);

    iso.pass = true;
    try std.testing.expect(hook.checkAccess(0x24));
    try std.testing.expectEqual(@as(u32, 1), iso.violations);
}

test "StreamBridge drops oversized write payloads cleanly and invokes i2cBusAck when present" {
    const Dummy = struct {
        writes: u32 = 0,
        last_len: usize = 0,
        bus_ack_probes: u32 = 0,
        pub fn i2cAck(_: *const @This()) bool {
            return true;
        }
        pub fn i2cBusAck(self: *@This()) bool {
            self.bus_ack_probes += 1;
            return true;
        }
        pub fn i2cWrite(self: *@This(), data: []const u8) I2cError!void {
            self.writes += 1;
            self.last_len = data.len;
        }
        pub fn i2cRead(_: *@This(), dst: []u8) I2cError!usize {
            @memset(dst, 0x5A);
            return dst.len;
        }
    };

    var dev = Dummy{};
    var br = StreamBridge(Dummy){};
    br.bindOnBus(&dev, .i2c_sens);
    try std.testing.expectEqual(BusId.i2c_sens, br.bus);
    try std.testing.expect(StreamBridge(Dummy).onAck(@ptrCast(&br)));
    try std.testing.expectEqual(@as(u32, 1), dev.bus_ack_probes);

    // Feed 85 bytes (> 80 byte buffer): onStop must drop truncated write.
    for (0..85) |i| {
        StreamBridge(Dummy).onWriteByte(@ptrCast(&br), @truncate(i));
    }
    StreamBridge(Dummy).onStop(@ptrCast(&br));
    try std.testing.expectEqual(@as(u32, 0), dev.writes);

    // Next normal repeated-start write+read succeeds.
    StreamBridge(Dummy).onWriteByte(@ptrCast(&br), 0x10);
    StreamBridge(Dummy).onWriteByte(@ptrCast(&br), 0x22);
    var dst: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), StreamBridge(Dummy).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(u32, 1), dev.writes);
    try std.testing.expectEqual(@as(usize, 2), dev.last_len);
    try std.testing.expectEqualSlices(u8, &.{ 0x5A, 0x5A }, &dst);
}

test "StreamBridge handles unattached, NACK/error recovery, read-overflow, and explicit bus reset" {
    const FaultyDev = struct {
        fail_write: bool = false,
        fail_read: bool = false,
        ack: bool = true,
        writes: u32 = 0,
        last_first_byte: u8 = 0,

        pub fn i2cAck(self: *const @This()) bool {
            return self.ack;
        }
        pub fn i2cWrite(self: *@This(), data: []const u8) I2cError!void {
            if (self.fail_write) return error.Nack;
            self.writes += 1;
            self.last_first_byte = data[0];
        }
        pub fn i2cRead(self: *@This(), dst: []u8) I2cError!usize {
            if (self.fail_read) return error.BusIsolated;
            @memset(dst, 0xA5);
            return dst.len;
        }
    };

    var br = StreamBridge(FaultyDev){};
    var dst: [4]u8 = @splat(0);
    try std.testing.expect(!StreamBridge(FaultyDev).onAck(@ptrCast(&br)));
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x12);
    try std.testing.expectEqual(@as(usize, 0), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    StreamBridge(FaultyDev).onStop(@ptrCast(&br));

    var dev = FaultyDev{ .fail_write = true };
    br.bind(&dev);
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0xEE);
    try std.testing.expectEqual(@as(usize, 0), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(usize, 0), br.tx_len);

    dev.fail_write = false;
    dev.fail_read = true;
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x42);
    try std.testing.expectEqual(@as(usize, 0), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(u32, 1), dev.writes);
    try std.testing.expectEqual(@as(u8, 0x42), dev.last_first_byte);

    dev.fail_read = false;
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x99);
    br.reset();
    try std.testing.expectEqual(@as(usize, 0), br.tx_len);
    StreamBridge(FaultyDev).onWriteByte(@ptrCast(&br), 0x77);
    try std.testing.expectEqual(@as(usize, 4), StreamBridge(FaultyDev).onRead(@ptrCast(&br), &dst));
    try std.testing.expectEqual(@as(u8, 0x77), dev.last_first_byte);
    try std.testing.expectEqualSlices(u8, &.{ 0xA5, 0xA5, 0xA5, 0xA5 }, &dst);
}

test "IsolatorHook.fromWithClock enforces checkSettledAccess using live clock" {
    const FakeIso = struct {
        enabled_ns: u64 = 10_000_000,
        min_settle_ns: u64 = 5_000_000,
        settle_violations: u32 = 0,
        pub fn checkAccess(_: *@This(), _: u7) bool {
            return true;
        }
        pub fn checkSettledAccess(self: *@This(), _: u7, now_ns: u64) bool {
            if ((now_ns -| self.enabled_ns) < self.min_settle_ns) {
                self.settle_violations +|= 1;
            }
            return true;
        }
    };
    var iso: FakeIso = .{};
    var now_ns: u64 = 11_000_000;
    const hook = IsolatorHook.fromWithClock(FakeIso, &iso, &now_ns);
    try std.testing.expect(hook.checkAccess(0x68));
    try std.testing.expectEqual(@as(u32, 1), iso.settle_violations);
    now_ns = 16_000_000;
    try std.testing.expect(hook.checkAccess(0x68));
    try std.testing.expectEqual(@as(u32, 1), iso.settle_violations);
}
