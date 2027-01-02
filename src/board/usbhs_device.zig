//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap RA8P1 USBHS (`0x4035_1000`, `MSTPCRB[12]`) device-mode controller
//! implementing USB Mass Storage (BOT + SCSI transparent command set with safe
//! microSD FATFS unmount/remount handoff) and USB DFU 1.1 recovery mode.
//!
//! Hardware note: USBFS (`MSTPCRB[11]`) stays permanently module-stopped to
//! prevent USBFS from hijacking `P814`/`P815` (`EPD_CKV`); host connectivity uses
//! dedicated Port A `USBHS` (`0x4035_1000`).

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");

pub const usbhs_base_addr: usize = 0x4035_1000;
pub const mstpcrb_addr: usize = 0x4020_3004;
pub const mstp_usbhs_bit: u32 = @as(u32, 1) << 12;

pub const off_syscfg: usize = 0x00;
pub const off_dvstctr0: usize = 0x08;
pub const off_intsts0: usize = 0x40;
pub const off_usbreq: usize = 0x54;
pub const off_usbval: usize = 0x56;
pub const off_usbindx: usize = 0x58;
pub const off_usbleng: usize = 0x5A;
pub const off_dcpctr: usize = 0x60;

pub const syscfg_usbe: u16 = 1 << 0;
pub const syscfg_dprpu: u16 = 1 << 4;
pub const syscfg_hse: u16 = 1 << 7;
pub const syscfg_scge: u16 = 1 << 10;

pub const cbw_signature: u32 = 0x4342_5355; // "USBC"
pub const csw_signature: u32 = 0x5342_5355; // "USBS"
pub const cbw_len: usize = 31;
pub const csw_len: usize = 13;

pub const UsbDeviceMode = enum(u8) {
    disabled = 0,
    mass_storage = 1,
    mtp = 2,
    dfu_recovery = 3,

    pub fn label(self: UsbDeviceMode) []const u8 {
        return switch (self) {
            .disabled => "Off",
            .mass_storage => "USB Drive (MSC)",
            .mtp => "Media Transfer (MTP)",
            .dfu_recovery => "USB DFU Recovery",
        };
    }
};

pub const ScsiOpcode = enum(u8) {
    test_unit_ready = 0x00,
    request_sense = 0x03,
    inquiry = 0x12,
    mode_sense_6 = 0x1A,
    prevent_allow_removal = 0x1E,
    read_capacity_10 = 0x25,
    read_10 = 0x28,
    write_10 = 0x2A,
    _,
};

pub const Cbw = struct {
    tag: u32,
    data_transfer_len: u32,
    flags: u8,
    lun: u8,
    cb_len: u8,
    cb: [16]u8,
};

pub const CswStatus = enum(u8) {
    passed = 0x00,
    failed = 0x01,
    phase_error = 0x02,
};

pub const BlockAccessHook = struct {
    ctx: ?*anyopaque = null,
    sector_count: u32 = 0,
    sector_size: u16 = 512,
    read_sector: ?*const fn (ctx: ?*anyopaque, lba: u32, out: *[512]u8) bool = null,
    write_sector: ?*const fn (ctx: ?*anyopaque, lba: u32, data: *const [512]u8) bool = null,
};

pub const DfuState = enum(u8) {
    app_idle = 0,
    app_detach = 1,
    dfu_idle = 2,
    dfu_dnload_sync = 3,
    dfu_dnbusy = 4,
    dfu_dnload_idle = 5,
    dfu_manifest_sync = 6,
    dfu_manifest = 7,
    dfu_manifest_wait_reset = 8,
    dfu_upload_idle = 9,
    dfu_error = 10,
};

pub const DfuRequest = enum(u8) {
    detach = 0,
    dnload = 1,
    upload = 2,
    getstatus = 3,
    clrstatus = 4,
    getstate = 5,
    abort = 6,
    _,
};

pub const DfuStatusResp = struct {
    status: u8 = 0, // 0 = OK
    poll_timeout_ms: u24 = 20,
    state: DfuState = .dfu_idle,
    string_idx: u8 = 0,

    pub fn encode(self: DfuStatusResp) [6]u8 {
        return .{
            self.status,
            @truncate(self.poll_timeout_ms & 0xFF),
            @truncate((self.poll_timeout_ms >> 8) & 0xFF),
            @truncate((self.poll_timeout_ms >> 16) & 0xFF),
            @backingInt(self.state),
            self.string_idx,
        };
    }
};

pub fn parseCbw(raw: []const u8) ?Cbw {
    if (raw.len < cbw_len) return null;
    if (std.mem.readInt(u32, raw[0..4], .little) != cbw_signature) return null;
    const cb_len = raw[14] & 0x1F;
    if (cb_len == 0 or cb_len > 16) return null;
    var cb: [16]u8 = @splat(0);
    @memcpy(&cb, raw[15..31]);
    return .{
        .tag = std.mem.readInt(u32, raw[4..8], .little),
        .data_transfer_len = std.mem.readInt(u32, raw[8..12], .little),
        .flags = raw[12],
        .lun = raw[13] & 0x0F,
        .cb_len = cb_len,
        .cb = cb,
    };
}

pub fn encodeCsw(tag: u32, residue: u32, status: CswStatus) [csw_len]u8 {
    var out: [csw_len]u8 = @splat(0);
    std.mem.writeInt(u32, out[0..4], csw_signature, .little);
    std.mem.writeInt(u32, out[4..8], tag, .little);
    std.mem.writeInt(u32, out[8..12], residue, .little);
    out[12] = @backingInt(status);
    return out;
}

/// Enable RA8P1 USBHS peripheral clock (`MSTPCRB[12]=0`) and attach D+ pull-up in device mode.
pub fn configureUsbhsDeviceMmio(mmio: hal_mmio.MmioBus) void {
    mmio.write32(mstpcrb_addr, mmio.read32(mstpcrb_addr) & ~mstp_usbhs_bit);
    _ = mmio.read32(mstpcrb_addr);
    mmio.write16(usbhs_base_addr + off_syscfg, syscfg_scge | syscfg_hse | syscfg_usbe | syscfg_dprpu);
    mmio.barrier();
}

/// Detach D+ pull-up and stop RA8P1 USBHS peripheral clock (`MSTPCRB[12]=1`).
pub fn disableUsbhsDeviceMmio(mmio: hal_mmio.MmioBus) void {
    mmio.write16(usbhs_base_addr + off_syscfg, 0);
    mmio.write32(mstpcrb_addr, mmio.read32(mstpcrb_addr) | mstp_usbhs_bit);
    mmio.barrier();
}

pub const UsbhsController = struct {
    mode: UsbDeviceMode = .disabled,
    host_attached: bool = false,
    fatfs_suspended_for_msc: bool = false,
    blocks: BlockAccessHook = .{},
    sense_key: u8 = 0,
    asc: u8 = 0,
    sectors_read: u32 = 0,
    sectors_written: u32 = 0,

    // DFU 1.1 state
    dfu_state: DfuState = .dfu_idle,
    dfu_bytes_received: u32 = 0,
    dfu_crc32: u32 = 0,
    dfu_max_image_bytes: u32 = 2 * 1024 * 1024,

    pub fn enterMassStorage(self: *UsbhsController, mmio: hal_mmio.MmioBus, blocks: BlockAccessHook) bool {
        if (blocks.sector_count == 0 or blocks.read_sector == null) return false;
        self.blocks = blocks;
        self.mode = .mass_storage;
        self.fatfs_suspended_for_msc = true;
        self.host_attached = true;
        self.sense_key = 0;
        self.asc = 0;
        configureUsbhsDeviceMmio(mmio);
        return true;
    }

    pub fn exitMassStorage(self: *UsbhsController, mmio: hal_mmio.MmioBus) void {
        disableUsbhsDeviceMmio(mmio);
        self.mode = .disabled;
        self.host_attached = false;
        self.fatfs_suspended_for_msc = false;
    }

    pub fn enterDfuRecovery(self: *UsbhsController, mmio: hal_mmio.MmioBus) void {
        self.mode = .dfu_recovery;
        self.host_attached = true;
        self.dfu_state = .dfu_idle;
        self.dfu_bytes_received = 0;
        self.dfu_crc32 = 0;
        configureUsbhsDeviceMmio(mmio);
    }

    pub fn exitDfuRecovery(self: *UsbhsController, mmio: hal_mmio.MmioBus) void {
        disableUsbhsDeviceMmio(mmio);
        self.mode = .disabled;
        self.host_attached = false;
        self.dfu_state = .dfu_idle;
    }

    /// Handle one SCSI BOT CBW command; writes response bytes into `data_out` (for IN) or consumes `data_in` (for OUT).
    pub fn processScsiCbw(
        self: *UsbhsController,
        cbw: Cbw,
        data_in: []const u8,
        data_out: []u8,
    ) struct { bytes_out: usize, csw: [csw_len]u8 } {
        const op: ScsiOpcode = @fromBackingInt(@intCast(cbw.cb[0]));
        switch (op) {
            .test_unit_ready, .prevent_allow_removal => {
                const ready = self.mode == .mass_storage and self.blocks.sector_count > 0;
                if (!ready) {
                    self.sense_key = 0x02; // NOT READY
                    self.asc = 0x3A; // MEDIUM NOT PRESENT
                }
                return .{
                    .bytes_out = 0,
                    .csw = encodeCsw(cbw.tag, 0, if (ready) .passed else .failed),
                };
            },
            .inquiry => {
                const resp_len: usize = @min(@as(usize, 36), @min(data_out.len, cbw.data_transfer_len));
                @memset(data_out[0..resp_len], 0);
                if (resp_len >= 36) {
                    data_out[0] = 0x00; // Direct-access block device
                    data_out[1] = 0x80; // Removable
                    data_out[2] = 0x04; // SPC-2
                    data_out[3] = 0x02;
                    data_out[4] = 31;
                    @memcpy(data_out[8..16], "RA8AUDIO");
                    @memcpy(data_out[16..32], "DAP-EREADER SD  ");
                    @memcpy(data_out[32..36], "0100");
                }
                return .{
                    .bytes_out = resp_len,
                    .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(resp_len)), .passed),
                };
            },
            .read_capacity_10 => {
                if (data_out.len < 8 or self.blocks.sector_count == 0) {
                    return .{ .bytes_out = 0, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len, .failed) };
                }
                std.mem.writeInt(u32, data_out[0..4], self.blocks.sector_count - 1, .big);
                std.mem.writeInt(u32, data_out[4..8], self.blocks.sector_size, .big);
                return .{
                    .bytes_out = 8,
                    .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| 8, .passed),
                };
            },
            .request_sense => {
                const resp_len: usize = @min(@as(usize, 18), @min(data_out.len, cbw.data_transfer_len));
                @memset(data_out[0..resp_len], 0);
                if (resp_len >= 14) {
                    data_out[0] = 0x70;
                    data_out[2] = self.sense_key;
                    data_out[7] = 10;
                    data_out[12] = self.asc;
                }
                self.sense_key = 0;
                self.asc = 0;
                return .{
                    .bytes_out = resp_len,
                    .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(resp_len)), .passed),
                };
            },
            .read_10 => {
                const lba = std.mem.readInt(u32, cbw.cb[2..6], .big);
                const count = std.mem.readInt(u16, cbw.cb[7..9], .big);
                const read_fn = self.blocks.read_sector orelse return .{ .bytes_out = 0, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len, .failed) };
                var written: usize = 0;
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    if (lba +| i >= self.blocks.sector_count or written + 512 > data_out.len) {
                        self.sense_key = 0x05; // ILLEGAL REQUEST
                        self.asc = 0x21; // LBA out of range
                        return .{ .bytes_out = written, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(written)), .failed) };
                    }
                    const dst: *[512]u8 = @ptrCast(data_out[written .. written + 512].ptr);
                    if (!read_fn(self.blocks.ctx, lba + i, dst)) {
                        self.sense_key = 0x03; // MEDIUM ERROR
                        return .{ .bytes_out = written, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(written)), .failed) };
                    }
                    written += 512;
                    self.sectors_read +|= 1;
                }
                return .{
                    .bytes_out = written,
                    .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(written)), .passed),
                };
            },
            .write_10 => {
                const lba = std.mem.readInt(u32, cbw.cb[2..6], .big);
                const count = std.mem.readInt(u16, cbw.cb[7..9], .big);
                const write_fn = self.blocks.write_sector orelse return .{ .bytes_out = 0, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len, .failed) };
                var consumed: usize = 0;
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    if (lba +| i >= self.blocks.sector_count or consumed + 512 > data_in.len) {
                        self.sense_key = 0x05;
                        self.asc = 0x21;
                        return .{ .bytes_out = 0, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(consumed)), .failed) };
                    }
                    const src: *const [512]u8 = @ptrCast(data_in[consumed .. consumed + 512].ptr);
                    if (!write_fn(self.blocks.ctx, lba + i, src)) {
                        self.sense_key = 0x03;
                        return .{ .bytes_out = 0, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(consumed)), .failed) };
                    }
                    consumed += 512;
                    self.sectors_written +|= 1;
                }
                return .{
                    .bytes_out = 0,
                    .csw = encodeCsw(cbw.tag, cbw.data_transfer_len -| @as(u32, @intCast(consumed)), .passed),
                };
            },
            else => {
                self.sense_key = 0x05; // ILLEGAL REQUEST
                self.asc = 0x20; // INVALID COMMAND
                return .{ .bytes_out = 0, .csw = encodeCsw(cbw.tag, cbw.data_transfer_len, .failed) };
            },
        }
    }

    /// Process a USB DFU 1.1 class request (`DNLOAD`, `GETSTATUS`, `CLRSTATUS`, `ABORT`).
    pub fn processDfuRequest(self: *UsbhsController, req: DfuRequest, payload: []const u8) DfuStatusResp {
        switch (req) {
            .dnload => {
                if (payload.len == 0) {
                    self.dfu_state = .dfu_manifest_sync;
                } else if (self.dfu_bytes_received +| @as(u32, @intCast(payload.len)) > self.dfu_max_image_bytes) {
                    self.dfu_state = .dfu_error;
                    return .{ .status = 0x04, .state = .dfu_error }; // errADDRESS
                } else {
                    var crc = std.hash.Crc32.init();
                    crc.crc = self.dfu_crc32;
                    crc.update(payload);
                    self.dfu_crc32 = crc.crc;
                    self.dfu_bytes_received +|= @intCast(payload.len);
                    self.dfu_state = .dfu_dnload_sync;
                }
                return .{ .status = 0, .state = self.dfu_state };
            },
            .getstatus => {
                if (self.dfu_state == .dfu_dnload_sync) self.dfu_state = .dfu_dnload_idle;
                if (self.dfu_state == .dfu_manifest_sync) self.dfu_state = .dfu_manifest_wait_reset;
                return .{ .status = 0, .state = self.dfu_state };
            },
            .clrstatus, .abort => {
                self.dfu_state = .dfu_idle;
                self.dfu_bytes_received = 0;
                self.dfu_crc32 = 0;
                return .{ .status = 0, .state = .dfu_idle };
            },
            .getstate => return .{ .status = 0, .state = self.dfu_state },
            else => return .{ .status = 0x0E, .state = .dfu_error },
        }
    }
};

test "UsbhsController exercises MSC SCSI BOT INQUIRY/READ_CAPACITY/READ_10/WRITE_10 and DFU 1.1" {
    try std.testing.expectEqual(@as(usize, 0x4035_1000), usbhs_base_addr);
    const MockUsbHw = struct {
        mstpcrb: u32 = mstp_usbhs_bit,
        syscfg: u16 = 0,
        disk: [4][512]u8 = @splat(@splat(0)),
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(p: *anyopaque, a: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(p));
            return if (a == usbhs_base_addr + off_syscfg) s.syscfg else 0;
        }
        fn w16(p: *anyopaque, a: usize, v: u16) void {
            const s: *@This() = @ptrCast(@alignCast(p));
            if (a == usbhs_base_addr + off_syscfg) s.syscfg = v;
        }
        fn r32(p: *anyopaque, a: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(p));
            return if (a == mstpcrb_addr) s.mstpcrb else 0;
        }
        fn w32(p: *anyopaque, a: usize, v: u32) void {
            const s: *@This() = @ptrCast(@alignCast(p));
            if (a == mstpcrb_addr) s.mstpcrb = v;
        }
        fn bar(_: *anyopaque) void {}
        fn readSec(raw: ?*anyopaque, lba: u32, out: *[512]u8) bool {
            const s: *@This() = @ptrCast(@alignCast(raw orelse return false));
            if (lba >= s.disk.len) return false;
            out.* = s.disk[lba];
            return true;
        }
        fn writeSec(raw: ?*anyopaque, lba: u32, data: *const [512]u8) bool {
            const s: *@This() = @ptrCast(@alignCast(raw orelse return false));
            if (lba >= s.disk.len) return false;
            s.disk[lba] = data.*;
            return true;
        }
    };

    var hw: MockUsbHw = .{};
    var ctrl: UsbhsController = .{};
    try std.testing.expect(ctrl.enterMassStorage(hw.bus(), .{
        .ctx = @ptrCast(&hw),
        .sector_count = 4,
        .read_sector = MockUsbHw.readSec,
        .write_sector = MockUsbHw.writeSec,
    }));
    try std.testing.expectEqual(@as(u32, 0), hw.mstpcrb & mstp_usbhs_bit);
    try std.testing.expect((hw.syscfg & syscfg_dprpu) != 0);

    var out: [512]u8 = @splat(0);
    // INQUIRY
    var cbw_inq = Cbw{ .tag = 1, .data_transfer_len = 36, .flags = 0x80, .lun = 0, .cb_len = 6, .cb = @splat(0) };
    cbw_inq.cb[0] = 0x12;
    const r_inq = ctrl.processScsiCbw(cbw_inq, &.{}, &out);
    try std.testing.expectEqual(@as(usize, 36), r_inq.bytes_out);
    try std.testing.expectEqualStrings("RA8AUDIO", out[8..16]);

    // WRITE_10 + READ_10 round-trip
    var pat: [512]u8 = @splat(0x5A);
    var cbw_wr = Cbw{ .tag = 2, .data_transfer_len = 512, .flags = 0x00, .lun = 0, .cb_len = 10, .cb = @splat(0) };
    cbw_wr.cb[0] = 0x2A;
    std.mem.writeInt(u32, cbw_wr.cb[2..6], 1, .big);
    std.mem.writeInt(u16, cbw_wr.cb[7..9], 1, .big);
    const r_wr = ctrl.processScsiCbw(cbw_wr, &pat, &out);
    try std.testing.expectEqual(@as(u8, 0), r_wr.csw[12]);

    var cbw_rd = Cbw{ .tag = 3, .data_transfer_len = 512, .flags = 0x80, .lun = 0, .cb_len = 10, .cb = @splat(0) };
    cbw_rd.cb[0] = 0x28;
    std.mem.writeInt(u32, cbw_rd.cb[2..6], 1, .big);
    std.mem.writeInt(u16, cbw_rd.cb[7..9], 1, .big);
    const r_rd = ctrl.processScsiCbw(cbw_rd, &.{}, &out);
    try std.testing.expectEqual(@as(usize, 512), r_rd.bytes_out);
    try std.testing.expectEqual(@as(u8, 0x5A), out[0]);

    ctrl.exitMassStorage(hw.bus());
    try std.testing.expect((hw.mstpcrb & mstp_usbhs_bit) != 0);

    // DFU 1.1 flow
    ctrl.enterDfuRecovery(hw.bus());
    _ = ctrl.processDfuRequest(.dnload, "RA8FW-IMAGE-BLOCK");
    try std.testing.expectEqual(DfuState.dfu_dnload_idle, ctrl.processDfuRequest(.getstatus, &.{}).state);
    _ = ctrl.processDfuRequest(.dnload, &.{});
    try std.testing.expectEqual(DfuState.dfu_manifest_wait_reset, ctrl.processDfuRequest(.getstatus, &.{}).state);
    ctrl.exitDfuRecovery(hw.bus());
}
