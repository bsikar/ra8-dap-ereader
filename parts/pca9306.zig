//! TI PCA9306DCUR virtual I2C bus isolator and power-sequencing guard.
//!
//! Reusable across all Rev 1.1 I2C isolation switches:
//! - `U328` on `IIC1_CAM` gated by `CAM_PWR_EN` + `PERIPH_5V_EN` (`215 ms`:
//!   `R374=220k`/`C367=1uF` holds `CAM_PWUP` LOW 119..163 ms + 50 ms SCCB settle)
//! - `U301` on `I2C_PWR` gated by `PERIPH_5V_EN` (5 ms rail settle)
//! - `U304` on `I2C_SENS` gated by `TP_PWR_EN` (10 ms rail settle)
//! - `U404`/`U424` on `I2C_SENS` gated by `AUDIO_DIG_EN`/`AUDIO_AUX_EN` (10 ms)
//!
//! Flags back-power / isolated-access violations whenever firmware addresses a
//! gated IC while the isolator enable or downstream rail is off, and flags
//! premature-settle violations when accessed before `min_settle_ns`.
const std = @import("std");

pub const u328_cam_settle_ns: u64 = 215_000_000;
pub const u301_pmic_settle_ns: u64 = 5_000_000;
pub const u304_tp_settle_ns: u64 = 10_000_000;
pub const u404_audio_settle_ns: u64 = 10_000_000;
pub const u424_dac_settle_ns: u64 = 10_000_000;

pub const IsolatorKind = enum(u8) {
    /// Passive bidirectional FET switch (`TI PCA9306DCUR`: U301, U304, U328, U424).
    pca9306 = 0,
    /// Active level-translating buffer (`TI TCA9617BDCUR`: U404, static B-side V_OLB ~0.52 V).
    tca9617b = 1,
};

pub const Telemetry = struct {
    name: []const u8,
    kind: IsolatorKind,
    enabled: bool,
    rail_powered: bool,
    pass_through: bool,
    isolated_access_count: u32,
    last_violating_addr: u7,
    settle_violation_count: u32,
    volb_errata_fault_count: u32,
};

pub const Pca9306 = struct {
    name: []const u8 = "U328_CAM",
    kind: IsolatorKind = .pca9306,
    enable_pin: bool = false,
    rail_powered: bool = false,
    enabled_since_ns: u64 = 0,
    min_settle_ns: u64 = u328_cam_settle_ns,
    /// Optional Rev 1 errata injection: models `TCA9617B` B-side `V_OLB` (~0.52 V) incompatibility
    /// when paired with another static-offset buffer on the same segment.
    inject_volb_conflict: bool = false,

    isolated_access_count: u32 = 0,
    last_violating_addr: u7 = 0,
    settle_violation_count: u32 = 0,
    volb_errata_fault_count: u32 = 0,

    pub fn initNamed(name: []const u8, min_settle_ns: u64) Pca9306 {
        return .{
            .name = name,
            .kind = .pca9306,
            .min_settle_ns = min_settle_ns,
        };
    }

    pub fn initTca9617b(name: []const u8, min_settle_ns: u64) Pca9306 {
        return .{
            .name = name,
            .kind = .tca9617b,
            .min_settle_ns = min_settle_ns,
        };
    }

    pub fn setGate(self: *Pca9306, enable_pin: bool, rail_powered: bool, now_ns: u64) void {
        const was_pass = self.isPassThrough();
        self.enable_pin = enable_pin;
        self.rail_powered = rail_powered;
        if (!was_pass and self.isPassThrough()) {
            self.enabled_since_ns = now_ns;
        }
    }

    pub fn isPassThrough(self: *const Pca9306) bool {
        return self.enable_pin and self.rail_powered;
    }

    pub fn isSettled(self: *const Pca9306, now_ns: u64) bool {
        if (!self.isPassThrough()) return false;
        return (now_ns -| self.enabled_since_ns) >= self.min_settle_ns;
    }

    pub fn hasViolation(self: *const Pca9306) bool {
        return self.isolated_access_count > 0;
    }

    /// Called by downstream ICs on every I2C address/read/write attempt.
    /// Returns true if the isolator is closed; otherwise latches an isolation
    /// violation with `addr` and returns false.
    pub fn checkAccess(self: *Pca9306, addr: u7) bool {
        if (!self.isPassThrough()) {
            self.isolated_access_count +|= 1;
            self.last_violating_addr = addr;
            return false;
        }
        if (self.kind == .tca9617b and self.inject_volb_conflict) {
            self.volb_errata_fault_count +|= 1;
            self.last_violating_addr = addr;
            return false;
        }
        return true;
    }

    pub fn checkSettledAccess(self: *Pca9306, addr: u7, now_ns: u64) bool {
        if (!self.checkAccess(addr)) return false;
        if ((now_ns -| self.enabled_since_ns) < self.min_settle_ns) {
            self.settle_violation_count +|= 1;
        }
        return true;
    }

    pub fn clearFaults(self: *Pca9306) void {
        self.isolated_access_count = 0;
        self.last_violating_addr = 0;
        self.settle_violation_count = 0;
        self.volb_errata_fault_count = 0;
    }

    pub fn telemetry(self: *const Pca9306) Telemetry {
        return .{
            .name = self.name,
            .kind = self.kind,
            .enabled = self.enable_pin,
            .rail_powered = self.rail_powered,
            .pass_through = self.isPassThrough(),
            .isolated_access_count = self.isolated_access_count,
            .last_violating_addr = self.last_violating_addr,
            .settle_violation_count = self.settle_violation_count,
            .volb_errata_fault_count = self.volb_errata_fault_count,
        };
    }
};

test "PCA9306 flags isolated I2C access violations and passes once powered" {
    var iso = Pca9306{};
    try std.testing.expect(!iso.isPassThrough());
    try std.testing.expect(!iso.isSettled(100_000_000));
    try std.testing.expect(!iso.checkAccess(0x1A));
    try std.testing.expectEqual(@as(u32, 1), iso.isolated_access_count);
    try std.testing.expectEqual(@as(u7, 0x1A), iso.last_violating_addr);

    iso.setGate(true, true, 10_000_000);
    try std.testing.expect(iso.isPassThrough());
    try std.testing.expect(!iso.isSettled(100_000_000));
    try std.testing.expect(!iso.isSettled(224_999_999));
    try std.testing.expect(iso.isSettled(225_000_000));
    try std.testing.expect(iso.checkSettledAccess(0x1A, 230_000_000));
    try std.testing.expectEqual(@as(u32, 0), iso.settle_violation_count);
}

test "PCA9306 supports named Rev 1.1 isolator domains and saturates fault counters" {
    var pmic_iso = Pca9306.initNamed("U301_PMIC", u301_pmic_settle_ns);
    var tp_iso = Pca9306.initNamed("U304_TP", u304_tp_settle_ns);
    var audio_iso = Pca9306.initNamed("U404_AUDIO", u404_audio_settle_ns);

    pmic_iso.setGate(true, true, 0);
    tp_iso.setGate(true, false, 0);
    audio_iso.setGate(true, true, 1_000_000);

    try std.testing.expect(pmic_iso.isSettled(u301_pmic_settle_ns));
    try std.testing.expect(!tp_iso.checkAccess(0x24));
    try std.testing.expectEqualStrings("U304_TP", tp_iso.telemetry().name);
    try std.testing.expect(audio_iso.checkSettledAccess(0x48, 2_000_000));
    try std.testing.expectEqual(@as(u32, 1), audio_iso.settle_violation_count);

    var iso = Pca9306{};
    iso.isolated_access_count = std.math.maxInt(u32);
    try std.testing.expect(!iso.checkAccess(0x0C));
    try std.testing.expectEqual(std.math.maxInt(u32), iso.isolated_access_count);

    iso.setGate(true, true, 100_000_000);
    iso.settle_violation_count = std.math.maxInt(u32);
    try std.testing.expect(iso.checkSettledAccess(0x1A, 110_000_000));
    try std.testing.expectEqual(std.math.maxInt(u32), iso.settle_violation_count);

    iso.clearFaults();
    try std.testing.expectEqual(@as(u32, 0), iso.isolated_access_count);
    try std.testing.expectEqual(@as(u32, 0), iso.settle_violation_count);
    try std.testing.expect(!iso.hasViolation());
}

test "TCA9617B isolator models static V_OLB errata injection independently from passive PCA9306" {
    var iso_u404 = Pca9306.initTca9617b("U404_AUDIO", u404_audio_settle_ns);
    iso_u404.setGate(true, true, 0);
    try std.testing.expectEqual(IsolatorKind.tca9617b, iso_u404.telemetry().kind);
    try std.testing.expect(iso_u404.checkAccess(0x48));

    iso_u404.inject_volb_conflict = true;
    try std.testing.expect(!iso_u404.checkAccess(0x48));
    try std.testing.expectEqual(@as(u32, 1), iso_u404.volb_errata_fault_count);
    try std.testing.expectEqual(@as(u7, 0x48), iso_u404.last_violating_addr);

    iso_u404.inject_volb_conflict = false;
    iso_u404.clearFaults();
    try std.testing.expect(iso_u404.checkAccess(0x48));
    try std.testing.expectEqual(@as(u32, 0), iso_u404.volb_errata_fault_count);
}
