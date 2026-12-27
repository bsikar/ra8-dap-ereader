//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Standalone virtual microSD / SDHI1 card model (`SD_PWR_EN` P106,
//! `SD_IO_REQ` P414, `SD_CD_N` P406 active-low, `SD_READY` P407).
//!
//! Zero external dependency on `ra8` so `zig test parts/sdcard.zig` runs
//! standalone without `-Dwith-emu=true`. `parts/board.zig` binds this model
//! directly to `MountHost.sdhi` / `MountHost.host_card` (`ra8.components.sd_card`
//! + `ra8.host.disk_file`) while enforcing Rev 1.1 rail/isolator power
//! sequencing and `SD_UNSAFE_HOT_EJECT` fault latching.

const std = @import("std");

pub const sector_size: usize = 512;
pub const sector_count: usize = 128; // 64 KiB bounded standalone backing
pub const max_fixtures: usize = 8;
pub const max_backing_path: usize = 256;
/// `U103` (`TPS3808G30`, `CT=Open`) `+3V3_SD` supervisor reset delay (12..28 ms, 20 ms typ).
pub const default_ready_delay_ns: u64 = 20_000_000;

/// Rev 1.1 RA8P1 microSD control and detect pin identifiers.
pub const hardware_pins = struct {
    pub const sd_pwr_en = "P106";
    pub const sd_io_req = "P414";
    pub const sd_cd_n = "P406";
    pub const sd_ready = "P407";
};

pub const Error = error{
    CardAbsent,
    NotReady,
    ReadOnly,
    OutOfRange,
    InvalidBufferSize,
    FixtureTableFull,
};

pub const FixtureEntry = struct {
    path_buf: [64]u8 = @splat(0),
    path_len: usize = 0,
    data: []const u8 = &.{},
    start_lba: u32 = 0,

    pub fn path(self: *const FixtureEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }
};

pub const Telemetry = struct {
    card_present: bool,
    sd_pwr_en: bool,
    sd_io_req: bool,
    sd_ready: bool,
    writable: bool,
    mounted_on_sdhi: bool,
    dirty_sync_pending: bool,
    capacity_bytes: u64,
    sectors_read: u64,
    sectors_written: u64,
    fixture_count: usize,
    unsafe_hot_eject_count: u32,
    unsafe_hot_eject_latched: bool,
};

const sample_epub_header = "PK\x03\x04\x14\x00\x00\x00\x00\x00mimetypeapplication/epub+zip";
const sample_flac_header = "fLaC\x00\x00\x00\x22\x10\x00\x10\x00\x00\x00\x00\x00\x00\x00\x17\x70\x00\x00";
const sample_dcim_note = "RA8-EReader DCIM fixture directory\n";

pub const VirtualSdCard = struct {
    /// Physical card presence (`SD_CD_N` P406 is active-low: `!card_present`).
    card_present: bool = true,
    /// `+3V3_SD` load switch enable (`SD_PWR_EN` P106).
    sd_pwr_en: bool = false,
    /// `TMUX1511` SDIO bus isolation request (`SD_IO_REQ` P414).
    sd_io_req: bool = false,
    /// `U103` (`TPS3808G30`) supervisor delay before `SD_READY` (`P407`) rises.
    ready_delay_ns: u64 = default_ready_delay_ns,
    pwr_en_since_ns: u64 = 0,
    last_tick_ns: u64 = 0,
    rail_ready: bool = false,
    write_in_progress: bool = false,

    /// Standard 16-byte SD CID & CSD v2.0 registers.
    cid: [16]u8 = .{ 0x03, 'S', 'D', 'R', 'A', '8', 'E', 'R', 0x10, 0x00, 0x01, 0x23, 0x45, 0x01, 0xAC, 0x55 },
    csd: [16]u8 = .{ 0x40, 0x0E, 0x00, 0x32, 0x5B, 0x59, 0x00, 0x00, 0x1E, 0x5B, 0x7F, 0x80, 0x0A, 0x40, 0x00, 0x01 },

    /// Host backing image metadata (bound by `parts/board.zig` to `MountHost.sdhi`).
    backing_path_buf: [max_backing_path]u8 = @splat(0),
    backing_path_len: usize = 0,
    writable: bool = true,
    capacity_bytes: u64 = sector_count * sector_size,
    mounted_on_sdhi: bool = false,
    dirty_sync_pending: bool = false,

    /// Bounded 64 KiB standalone backing store (128 x 512-byte sectors).
    sectors: [sector_count][sector_size]u8 = @splat(@splat(0)),
    sectors_read: u64 = 0,
    sectors_written: u64 = 0,

    fixtures: [max_fixtures]FixtureEntry = @splat(.{}),
    fixture_count: usize = 0,

    /// Latched when ejected while `SD_PWR_EN`, `SD_IO_REQ`, or a write is active.
    unsafe_hot_eject_count: u32 = 0,
    unsafe_hot_eject_latched: bool = false,

    pub fn initWithFixtures() VirtualSdCard {
        var sd = VirtualSdCard{};
        sd.mountDefaultFixtures();
        return sd;
    }

    pub fn mountDefaultFixtures(self: *VirtualSdCard) void {
        self.fixture_count = 0;
        self.addFixture("/books/alice.epub", sample_epub_header, 16) catch {};
        self.addFixture("/music/test_96k.flac", sample_flac_header, 32) catch {};
        self.addFixture("/DCIM/RA8CAM/README.txt", sample_dcim_note, 48) catch {};
    }

    pub fn addFixture(self: *VirtualSdCard, fixture_path: []const u8, data: []const u8, start_lba: u32) Error!void {
        if (self.fixture_count >= self.fixtures.len) return Error.FixtureTableFull;
        if (start_lba >= sector_count) return Error.OutOfRange;
        var entry = FixtureEntry{ .data = data, .start_lba = start_lba };
        const n = @min(fixture_path.len, entry.path_buf.len);
        @memcpy(entry.path_buf[0..n], fixture_path[0..n]);
        entry.path_len = n;
        self.fixtures[self.fixture_count] = entry;
        self.fixture_count += 1;

        const copy_len = @min(data.len, sector_size);
        @memcpy(self.sectors[start_lba][0..copy_len], data[0..copy_len]);
    }

    pub fn findFixture(self: *const VirtualSdCard, fixture_path: []const u8) ?*const FixtureEntry {
        for (self.fixtures[0..self.fixture_count]) |*entry| {
            if (std.mem.eql(u8, entry.path(), fixture_path)) return entry;
        }
        return null;
    }

    /// Configure host backing image metadata (`--sd-image`, `--sd-writable`).
    pub fn setBackingInfo(self: *VirtualSdCard, path: []const u8, writable: bool, capacity_bytes: u64) void {
        @memset(&self.backing_path_buf, 0);
        const n = @min(path.len, self.backing_path_buf.len);
        @memcpy(self.backing_path_buf[0..n], path[0..n]);
        self.backing_path_len = n;
        self.writable = writable;
        self.capacity_bytes = capacity_bytes;
        self.dirty_sync_pending = false;
    }

    pub fn backingPath(self: *const VirtualSdCard) []const u8 {
        return self.backing_path_buf[0..self.backing_path_len];
    }

    pub fn setMountedOnSdhi(self: *VirtualSdCard, mounted: bool) void {
        self.mounted_on_sdhi = mounted;
    }

    pub fn setControlPinsAt(self: *VirtualSdCard, pwr_en: bool, io_req: bool, now_ns: u64) void {
        if (pwr_en and !self.sd_pwr_en) {
            self.pwr_en_since_ns = now_ns;
            self.rail_ready = (self.ready_delay_ns == 0);
        } else if (!pwr_en) {
            self.rail_ready = false;
        }
        self.sd_pwr_en = pwr_en;
        self.sd_io_req = io_req;
        self.last_tick_ns = @max(self.last_tick_ns, now_ns);
        if (self.sd_pwr_en and (self.last_tick_ns -| self.pwr_en_since_ns) >= self.ready_delay_ns) {
            self.rail_ready = true;
        }
        if (!pwr_en or !io_req) {
            self.write_in_progress = false;
        }
    }

    pub fn setControlPins(self: *VirtualSdCard, pwr_en: bool, io_req: bool) void {
        self.setControlPinsAt(pwr_en, io_req, self.last_tick_ns);
    }

    /// Advance virtual clock to settle `U103` (`TPS3808G30`, 20 ms typ) `SD_READY`.
    pub fn tick(self: *VirtualSdCard, now_ns: u64) void {
        self.last_tick_ns = now_ns;
        if (self.sd_pwr_en) {
            if ((now_ns -| self.pwr_en_since_ns) >= self.ready_delay_ns) {
                self.rail_ready = true;
            }
        } else {
            self.rail_ready = false;
        }
    }

    /// Insert or hot-eject the microSD card.
    /// Ejecting while `+3V3_SD` (`SD_PWR_EN` P106), `TMUX1511` (`SD_IO_REQ` P414),
    /// or an active write is asserted latches `SD_UNSAFE_HOT_EJECT` and returns `true`.
    pub fn markPresent(self: *VirtualSdCard, present: bool) bool {
        const unsafe = !present and self.card_present and (self.sd_pwr_en or self.sd_io_req or self.write_in_progress);
        if (unsafe) {
            self.unsafe_hot_eject_count +|= 1;
            self.unsafe_hot_eject_latched = true;
        }
        self.card_present = present;
        if (!present) {
            self.write_in_progress = false;
        }
        return unsafe;
    }

    /// Convenience alias preserved for existing board/scenario callers.
    pub fn setCardPresent(self: *VirtualSdCard, present: bool) void {
        _ = self.markPresent(present);
    }

    /// Record host `SDHI1` block reads into telemetry counters.
    pub fn recordRead(self: *VirtualSdCard, blocks: u64) void {
        self.sectors_read +|= blocks;
    }

    /// Record host `SDHI1` block writes and flag dirty sync when writable.
    pub fn recordWrite(self: *VirtualSdCard, blocks: u64) void {
        self.sectors_written +|= blocks;
        if (blocks > 0 and self.writable) {
            self.dirty_sync_pending = true;
        }
    }

    /// Reconcile monotonic `TickHost.sdhiStats()` block totals into deltas.
    pub fn syncFromSdhiTotals(self: *VirtualSdCard, total_reads: u64, total_writes: u64) void {
        if (total_reads > self.sectors_read) {
            self.recordRead(total_reads - self.sectors_read);
        }
        if (total_writes > self.sectors_written) {
            self.recordWrite(total_writes - self.sectors_written);
        }
    }

    /// Clear dirty sync flag after host backing image flush (`disk_file.replace`).
    pub fn markSynced(self: *VirtualSdCard) void {
        self.dirty_sync_pending = false;
    }

    pub fn clearFaults(self: *VirtualSdCard) void {
        self.unsafe_hot_eject_latched = false;
    }

    /// Active-low mechanical card detect `SD_CD_N` (P406): `false` when inserted.
    pub fn cdNPin(self: *const VirtualSdCard) bool {
        return !self.card_present;
    }

    /// `SD_READY` (P407, `U103` `TPS3808G30`): depends ONLY on `+3V3_SD` (`sd_pwr_en`)
    /// being asserted for >= 20 ms (`ready_delay_ns`), NOT on `sd_io_req` or `card_present`.
    pub fn readyPin(self: *const VirtualSdCard) bool {
        return self.sd_pwr_en and self.rail_ready;
    }

    /// `U105` AND gate (`SD_IO_EN = SD_READY & SD_IO_REQ`) closing `TMUX1511` `U106`/`U107`.
    pub fn ioEnabled(self: *const VirtualSdCard) bool {
        return self.readyPin() and self.sd_io_req;
    }

    pub fn readSector(self: *VirtualSdCard, lba: u32, dst: []u8) Error!void {
        if (!self.card_present) return Error.CardAbsent;
        if (!self.ioEnabled()) return Error.NotReady;
        if (lba >= sector_count) return Error.OutOfRange;
        if (dst.len != sector_size) return Error.InvalidBufferSize;
        @memcpy(dst, &self.sectors[lba]);
        self.recordRead(1);
    }

    pub fn writeSector(self: *VirtualSdCard, lba: u32, src: []const u8) Error!void {
        if (!self.card_present) return Error.CardAbsent;
        if (!self.ioEnabled()) return Error.NotReady;
        if (!self.writable) return Error.ReadOnly;
        if (lba >= sector_count) return Error.OutOfRange;
        if (src.len != sector_size) return Error.InvalidBufferSize;
        self.write_in_progress = true;
        @memcpy(&self.sectors[lba], src);
        self.recordWrite(1);
        self.write_in_progress = false;
    }

    pub fn telemetry(self: *const VirtualSdCard) Telemetry {
        return .{
            .card_present = self.card_present,
            .sd_pwr_en = self.sd_pwr_en,
            .sd_io_req = self.sd_io_req,
            .sd_ready = self.readyPin(),
            .writable = self.writable,
            .mounted_on_sdhi = self.mounted_on_sdhi,
            .dirty_sync_pending = self.dirty_sync_pending,
            .capacity_bytes = self.capacity_bytes,
            .sectors_read = self.sectors_read,
            .sectors_written = self.sectors_written,
            .fixture_count = self.fixture_count,
            .unsafe_hot_eject_count = self.unsafe_hot_eject_count,
            .unsafe_hot_eject_latched = self.unsafe_hot_eject_latched,
        };
    }
};

test "VirtualSdCard serves fixtures, tracks pins, and distinguishes safe vs unsafe eject" {
    var sd = VirtualSdCard.initWithFixtures();
    try std.testing.expect(!sd.cdNPin());
    try std.testing.expect(!sd.readyPin());

    // Safe eject while SD_PWR_EN=0 and SD_IO_REQ=0 does not trip safety latch.
    try std.testing.expect(!sd.markPresent(false));
    try std.testing.expect(sd.cdNPin());
    try std.testing.expect(!sd.unsafe_hot_eject_latched);
    try std.testing.expectEqual(@as(u32, 0), sd.unsafe_hot_eject_count);

    // Re-insert, power up +3V3_SD without SD_IO_REQ: SD_READY stays low until 20 ms U103 delay.
    try std.testing.expect(!sd.markPresent(true));
    sd.setControlPinsAt(true, false, 1_000_000);
    try std.testing.expect(!sd.readyPin());
    sd.tick(20_999_999);
    try std.testing.expect(!sd.readyPin());
    sd.tick(21_000_000);
    // SD_READY rises independently of SD_IO_REQ and card_present; IO still needs SD_IO_REQ.
    try std.testing.expect(sd.readyPin());
    try std.testing.expect(!sd.ioEnabled());
    sd.setControlPinsAt(true, true, 21_000_000);
    try std.testing.expect(sd.ioEnabled());

    const epub = sd.findFixture("/books/alice.epub") orelse return error.TestUnexpectedResult;
    const flac = sd.findFixture("/music/test_96k.flac") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.startsWith(u8, epub.data, "PK"));
    try std.testing.expect(std.mem.startsWith(u8, flac.data, "fLaC"));

    var buf: [sector_size]u8 = @splat(0);
    try sd.readSector(epub.start_lba, &buf);
    try std.testing.expect(std.mem.startsWith(u8, &buf, "PK"));

    buf[0] = 0xDE;
    buf[1] = 0xAD;
    try sd.writeSector(4, &buf);
    try std.testing.expect(sd.dirty_sync_pending);

    var check: [sector_size]u8 = @splat(0);
    try sd.readSector(4, &check);
    try std.testing.expectEqual(@as(u8, 0xDE), check[0]);
    try std.testing.expectEqual(@as(u8, 0xAD), check[1]);

    // Unsafe hot-eject while powered and IO active latches SD_UNSAFE_HOT_EJECT.
    // SD_READY remains high while SD_PWR_EN stays high (independent of card_present).
    try std.testing.expect(sd.markPresent(false));
    try std.testing.expect(sd.cdNPin());
    try std.testing.expect(sd.readyPin());
    try std.testing.expect(sd.unsafe_hot_eject_latched);
    try std.testing.expectEqual(@as(u32, 1), sd.unsafe_hot_eject_count);
    try std.testing.expectError(Error.CardAbsent, sd.readSector(4, &check));

    // Repeated eject while already absent does not double-count.
    try std.testing.expect(!sd.markPresent(false));
    try std.testing.expectEqual(@as(u32, 1), sd.unsafe_hot_eject_count);

    sd.clearFaults();
    try std.testing.expect(!sd.unsafe_hot_eject_latched);
}

test "VirtualSdCard tracks host backing metadata, SDHI counters, read-only guard, and telemetry" {
    var sd = VirtualSdCard{};
    sd.setBackingInfo("parts/sdcard.img", true, 32 * 1024 * 1024);
    sd.setMountedOnSdhi(true);
    sd.setControlPinsAt(true, true, 0);
    sd.tick(default_ready_delay_ns);

    try std.testing.expectEqualStrings("parts/sdcard.img", sd.backingPath());
    try std.testing.expect(!sd.dirty_sync_pending);

    sd.recordRead(16);
    sd.recordWrite(4);
    try std.testing.expect(sd.dirty_sync_pending);

    var t = sd.telemetry();
    try std.testing.expect(t.card_present);
    try std.testing.expect(t.sd_pwr_en);
    try std.testing.expect(t.sd_io_req);
    try std.testing.expect(t.sd_ready);
    try std.testing.expect(t.writable);
    try std.testing.expect(t.mounted_on_sdhi);
    try std.testing.expect(t.dirty_sync_pending);
    try std.testing.expectEqual(@as(u64, 32 * 1024 * 1024), t.capacity_bytes);
    try std.testing.expectEqual(@as(u64, 16), t.sectors_read);
    try std.testing.expectEqual(@as(u64, 4), t.sectors_written);

    sd.markSynced();
    try std.testing.expect(!sd.dirty_sync_pending);

    sd.syncFromSdhiTotals(24, 10);
    try std.testing.expectEqual(@as(u64, 24), sd.sectors_read);
    try std.testing.expectEqual(@as(u64, 10), sd.sectors_written);
    try std.testing.expect(sd.dirty_sync_pending);

    // Read-only backing rejects sector writes and does not mark dirty on recordWrite.
    sd.setBackingInfo("readonly.img", false, 16 * 1024 * 1024);
    var sector: [sector_size]u8 = @splat(0xAA);
    try std.testing.expectError(Error.ReadOnly, sd.writeSector(0, &sector));
    sd.recordWrite(2);
    try std.testing.expect(!sd.dirty_sync_pending);
    try std.testing.expectEqual(@as(u64, 12), sd.sectors_written);

    // Overlong backing path truncates cleanly to max_backing_path.
    const long_path: [max_backing_path + 32]u8 = @splat('a');
    sd.setBackingInfo(&long_path, true, 64 * 1024);
    try std.testing.expectEqual(max_backing_path, sd.backingPath().len);
    t = sd.telemetry();
    try std.testing.expectEqual(@as(u64, 64 * 1024), t.capacity_bytes);
}

test "VirtualSdCard rejects OOB sectors, bad buffer sizes, unready states, and saturates counters" {
    var sd = VirtualSdCard{};
    var sector: [sector_size]u8 = @splat(0x55);
    var bad_buf: [64]u8 = @splat(0);

    try std.testing.expectError(Error.NotReady, sd.readSector(0, &sector));
    try std.testing.expectError(Error.NotReady, sd.writeSector(0, &sector));

    sd.setControlPinsAt(true, true, 0);
    sd.tick(default_ready_delay_ns);
    try std.testing.expectError(Error.OutOfRange, sd.readSector(sector_count, &sector));
    try std.testing.expectError(Error.OutOfRange, sd.writeSector(sector_count, &sector));
    try std.testing.expectError(Error.InvalidBufferSize, sd.readSector(0, &bad_buf));
    try std.testing.expectError(Error.InvalidBufferSize, sd.writeSector(0, &bad_buf));

    sd.sectors_read = std.math.maxInt(u64);
    sd.sectors_written = std.math.maxInt(u64);
    try sd.writeSector(0, &sector);
    try sd.readSector(0, &sector);
    try std.testing.expectEqual(std.math.maxInt(u64), sd.sectors_written);
    try std.testing.expectEqual(std.math.maxInt(u64), sd.sectors_read);

    // Unsafe hot-eject saturates counter and makes subsequent I/O return CardAbsent.
    sd.unsafe_hot_eject_count = std.math.maxInt(u32);
    try std.testing.expect(sd.markPresent(false));
    try std.testing.expectEqual(std.math.maxInt(u32), sd.unsafe_hot_eject_count);
    try std.testing.expectError(Error.CardAbsent, sd.readSector(0, &sector));
}
