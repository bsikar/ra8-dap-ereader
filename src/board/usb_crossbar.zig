//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Dual-port USB-C desk crossbar manager (`USB_PORT_SEL` PC10, `USB_PORTB_HUB_EN` P806,
//! `USB_HUB_RESET_N` PD07, `USB_OTG_A_EN` PC09, `USB_OTG_B_EN` PC08, `USB_OTG_FAULT_N` PC11)
//! plus freestanding USBHS Host UAC1/UAC2 Isochronous-IN microphone stack & descriptor parser.
//!
//! Hardware note: `U209A` (`PP5V_A`) and `U209B` (`PP5V_B`) are `TI TPS2553DDBVR` switches
//! (active-HIGH `EN` via `USB_OTG_A_EN`/`USB_OTG_B_EN`, latch-off on overcurrent with wired-OR
//! open-drain `USB_OTG_FAULT_N`). Clearing a hardware latch requires driving `EN` LOW before
//! re-enabling after the fault condition is removed.

const std = @import("std");
const bsp_bindings = @import("bsp_bindings.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");
const i2c = @import("i2c.zig");

pub const tps25751_reg_status: u8 = 0x1A;
pub const tps25751_status_plug_present: u8 = 1 << 0;
pub const tps25751_status_port_role_src: u8 = 1 << 5;
pub const tps25751_status_data_role_dfp: u8 = 1 << 6;

pub const DataPortPref = enum(u8) {
    auto = 0,
    port_a = 1,
    port_b = 2,

    pub fn label(self: DataPortPref) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .port_a => "Port A",
            .port_b => "Port B",
        };
    }

    pub fn next(self: DataPortPref) DataPortPref {
        return switch (self) {
            .auto => .port_a,
            .port_a => .port_b,
            .port_b => .auto,
        };
    }
};

pub const CrossbarMode = enum(u8) {
    idle = 0,
    pc_dac_port_a = 1,
    pc_dac_port_b = 2,
    port_b_mic_passthrough = 3,
    standalone_otg_host_a = 4,
    standalone_otg_host_b = 5,

    pub fn label(self: CrossbarMode) []const u8 {
        return switch (self) {
            .idle => "Idle",
            .pc_dac_port_a => "Port A -> USB-DAC",
            .pc_dac_port_b => "Port B -> USB-DAC",
            .port_b_mic_passthrough => "Port B Hub Passthrough",
            .standalone_otg_host_a => "Port A OTG Host Mic",
            .standalone_otg_host_b => "Port B OTG Host Mic",
        };
    }
};

pub const PortRoleInfo = struct {
    plug_present: bool = false,
    is_source: bool = false,
    is_dfp_host: bool = false,
    pd_watts: u16 = 0,
    vbus_mv: u16 = 0,

    pub fn isUfpData(self: PortRoleInfo) bool {
        return self.plug_present and !self.is_dfp_host;
    }

    pub fn decodeTpsStatusByte(status_b0: u8, pd_watts: u16, vbus_mv: u16) PortRoleInfo {
        return .{
            .plug_present = (status_b0 & tps25751_status_plug_present) != 0,
            .is_source = (status_b0 & tps25751_status_port_role_src) != 0,
            .is_dfp_host = (status_b0 & tps25751_status_data_role_dfp) != 0,
            .pd_watts = pd_watts,
            .vbus_mv = vbus_mv,
        };
    }
};

pub const CrossbarPinState = struct {
    port_sel_b: bool = false,
    portb_hub_en: bool = false,
    hub_reset_n_high: bool = false,
    otg_a_en: bool = false,
    otg_b_en: bool = false,
};

pub const UsbCrossbarManager = struct {
    pref: DataPortPref = .auto,
    mode: CrossbarMode = .idle,
    pins: CrossbarPinState = .{},
    port_a: PortRoleInfo = .{},
    port_b: PortRoleInfo = .{},
    otg_host_requested: bool = false,
    port_b_mic_passthrough_requested: bool = false,
    otg_overcurrent_fault: bool = false,
    overcurrent_count: u32 = 0,
    switch_count: u32 = 0,

    pub const overcurrent_toast: []const u8 = "USB Mic overcurrent >500 mA - use external power";

    pub fn init() UsbCrossbarManager {
        return .{};
    }

    pub fn setDataPortPref(self: *UsbCrossbarManager, pref: DataPortPref) void {
        self.pref = pref;
    }

    pub fn setOtgHostRequested(self: *UsbCrossbarManager, enable: bool) void {
        self.otg_host_requested = enable;
        if (!enable) self.otg_overcurrent_fault = false;
    }

    pub fn clearOvercurrentFault(self: *UsbCrossbarManager) void {
        self.otg_overcurrent_fault = false;
    }

    pub fn resolveMode(self: *const UsbCrossbarManager, a: PortRoleInfo, b: PortRoleInfo) CrossbarMode {
        if (self.otg_overcurrent_fault) return .idle;
        if (self.otg_host_requested) {
            return switch (self.pref) {
                .port_b => .standalone_otg_host_b,
                .port_a => .standalone_otg_host_a,
                .auto => if (b.plug_present and !a.plug_present) .standalone_otg_host_b else if (a.pd_watts >= 20 and b.plug_present) .standalone_otg_host_b else .standalone_otg_host_a,
            };
        }
        if (self.port_b_mic_passthrough_requested and a.plug_present and b.plug_present) {
            return .port_b_mic_passthrough;
        }
        return switch (self.pref) {
            .port_a => if (a.plug_present) .pc_dac_port_a else .idle,
            .port_b => if (b.plug_present) .pc_dac_port_b else .idle,
            .auto => blk: {
                // Classic desktop rig: Port A = GaN PD brick (>=20 W), Port B = PC data cable.
                if (a.plug_present and b.plug_present) {
                    if (a.pd_watts >= 20 and b.pd_watts < 20) break :blk .pc_dac_port_b;
                    if (b.pd_watts >= 20 and a.pd_watts < 20) break :blk .pc_dac_port_a;
                    if (b.isUfpData() and !a.isUfpData()) break :blk .pc_dac_port_b;
                    break :blk .pc_dac_port_a;
                }
                if (b.plug_present) break :blk .pc_dac_port_b;
                if (a.plug_present) break :blk .pc_dac_port_a;
                break :blk .idle;
            },
        };
    }

    pub fn pinsForMode(mode: CrossbarMode) CrossbarPinState {
        return switch (mode) {
            .idle => .{
                .port_sel_b = false,
                .portb_hub_en = false,
                .hub_reset_n_high = false,
                .otg_a_en = false,
                .otg_b_en = false,
            },
            .pc_dac_port_a => .{
                .port_sel_b = false,
                .portb_hub_en = false,
                .hub_reset_n_high = true,
                .otg_a_en = false,
                .otg_b_en = false,
            },
            .pc_dac_port_b => .{
                .port_sel_b = true,
                .portb_hub_en = false,
                .hub_reset_n_high = true,
                .otg_a_en = false,
                .otg_b_en = false,
            },
            .port_b_mic_passthrough => .{
                .port_sel_b = false,
                .portb_hub_en = true,
                .hub_reset_n_high = true,
                .otg_a_en = false,
                .otg_b_en = true,
            },
            .standalone_otg_host_a => .{
                .port_sel_b = false,
                .portb_hub_en = false,
                .hub_reset_n_high = true,
                .otg_a_en = true,
                .otg_b_en = false,
            },
            .standalone_otg_host_b => .{
                .port_sel_b = true,
                .portb_hub_en = true,
                .hub_reset_n_high = true,
                .otg_a_en = false,
                .otg_b_en = true,
            },
        };
    }

    pub fn updateAndApply(
        self: *UsbCrossbarManager,
        mmio: hal_mmio.MmioBus,
        port_a: PortRoleInfo,
        port_b: PortRoleInfo,
    ) bool {
        self.port_a = port_a;
        self.port_b = port_b;

        const fault_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.otg_fault_n);
        const hs_ovr_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.hs_ovrcura);
        const otg_active = self.pins.otg_a_en or self.pins.otg_b_en or self.otg_host_requested or
            (self.port_b_mic_passthrough_requested and port_a.plug_present and port_b.plug_present);
        if (otg_active and (!fault_n.readHigh() or !hs_ovr_n.readHigh())) {
            self.otg_overcurrent_fault = true;
            self.otg_host_requested = false;
            self.overcurrent_count +|= 1;
            // TPS2553DDBVR latch-off recovery requires driving EN LOW on both U209A and U209B.
            self.applyPins(mmio, pinsForMode(.idle));
            self.mode = .idle;
            return true;
        }

        const next_mode = self.resolveMode(port_a, port_b);
        const next_pins = pinsForMode(next_mode);
        const changed = (next_mode != self.mode) or !std.meta.eql(next_pins, self.pins);
        if (changed) {
            self.applyPins(mmio, next_pins);
            self.mode = next_mode;
            self.switch_count +|= 1;
        }
        return changed;
    }

    pub fn pollTps25751Ports(
        self: *UsbCrossbarManager,
        mmio: hal_mmio.MmioBus,
        pd_a_watts: u16,
        pd_a_mv: u16,
        pd_b_watts: u16,
        pd_b_mv: u16,
    ) bool {
        var a: PortRoleInfo = .{ .plug_present = pd_a_mv >= 4000, .pd_watts = pd_a_watts, .vbus_mv = pd_a_mv };
        var b: PortRoleInfo = .{ .plug_present = pd_b_mv >= 4000, .pd_watts = pd_b_watts, .vbus_mv = pd_b_mv };
        if (bsp_bindings.HardwareRiicBus.init(mmio, .i2c_pwr)) |pwr_init| {
            var pwr = pwr_init;
            var st_a: [5]u8 = @splat(0);
            if (pwr.writeRead(i2c.addr.tps25751_port_a, &.{tps25751_reg_status}, &st_a)) |_| {
                a = PortRoleInfo.decodeTpsStatusByte(st_a[1], pd_a_watts, pd_a_mv);
            } else |_| {}
            var st_b: [5]u8 = @splat(0);
            if (pwr.writeRead(i2c.addr.tps25751_port_b, &.{tps25751_reg_status}, &st_b)) |_| {
                b = PortRoleInfo.decodeTpsStatusByte(st_b[1], pd_b_watts, pd_b_mv);
            } else |_| {}
        }
        return self.updateAndApply(mmio, a, b);
    }

    fn applyPins(self: *UsbCrossbarManager, mmio: hal_mmio.MmioBus, next: CrossbarPinState) void {
        // Safe sequence: disable OTG VBUS enables first, hold hub in reset during port switch,
        // update mux/hub enables, then release USB_HUB_RESET_N.
        if (!next.otg_a_en) gpio.writePinAtomic(mmio, gpio.usb.otg_a_en, false);
        if (!next.otg_b_en) gpio.writePinAtomic(mmio, gpio.usb.otg_b_en, false);
        if (next.port_sel_b != self.pins.port_sel_b) {
            gpio.writePinAtomic(mmio, gpio.usb.hub_reset_n, false);
            mmio.barrier();
        }
        gpio.writePinAtomic(mmio, gpio.usb.port_sel, next.port_sel_b);
        gpio.writePinAtomic(mmio, gpio.usb.portb_hub_en, next.portb_hub_en);
        mmio.barrier();
        gpio.writePinAtomic(mmio, gpio.usb.hub_reset_n, next.hub_reset_n_high);
        if (next.otg_a_en) gpio.writePinAtomic(mmio, gpio.usb.otg_a_en, true);
        if (next.otg_b_en) gpio.writePinAtomic(mmio, gpio.usb.otg_b_en, true);
        mmio.barrier();
        self.pins = next;
    }
};

/// Lightweight zero-heap USBHS Host UAC1/UAC2 Isochronous-IN + HID control state machine
/// for standalone portable USB-C microphone recording.
pub const UacHostState = enum(u8) {
    detached = 0,
    enumerating = 1,
    ready = 2,
    streaming = 3,
    overcurrent_fault = 4,
};

pub const UacMicDescriptor = struct {
    uac_version: u8 = 0, // 1 or 2
    interface_num: u8 = 0,
    alt_setting: u8 = 1,
    iso_in_ep: u8 = 0,
    max_packet_size: u16 = 0,
    channels: u8 = 1,
    bit_depth: u8 = 16,
    sample_rate_hz: u32 = 48_000,
    has_hid_ctrl: bool = false,
    hid_in_ep: u8 = 0,
};

pub const UsbHostUacMic = struct {
    state: UacHostState = .detached,
    desc: UacMicDescriptor = .{},
    hid_muted: bool = false,
    frames_captured: u64 = 0,
    packets_rx: u32 = 0,
    overcurrent_trips: u32 = 0,

    pub fn init() UsbHostUacMic {
        return .{};
    }

    pub fn pollOvercurrent(self: *UsbHostUacMic, mmio: hal_mmio.MmioBus) bool {
        const fault_n = bsp_bindings.HardwareGpioPin.init(mmio, gpio.usb.otg_fault_n);
        if (!fault_n.readHigh()) {
            self.state = .overcurrent_fault;
            self.overcurrent_trips +|= 1;
            gpio.writePinAtomic(mmio, gpio.usb.otg_a_en, false);
            gpio.writePinAtomic(mmio, gpio.usb.otg_b_en, false);
            return true;
        }
        return false;
    }

    /// Parse standard USB Configuration Descriptor for UAC1/UAC2 AudioStreaming Isochronous-IN
    /// endpoint and optional HID mute/gain interface.
    pub fn parseConfigDescriptor(self: *UsbHostUacMic, raw: []const u8) bool {
        var desc: UacMicDescriptor = .{};
        var pos: usize = 0;
        var cur_iface_class: u8 = 0;
        var cur_iface_sub: u8 = 0;
        var cur_iface_proto: u8 = 0;
        var cur_iface_num: u8 = 0;
        var cur_alt: u8 = 0;

        while (pos + 2 <= raw.len) {
            const b_len = raw[pos];
            const b_type = raw[pos + 1];
            if (b_len < 2 or pos + b_len > raw.len) break;
            const blk = raw[pos .. pos + b_len];
            pos += b_len;

            if (b_type == 0x04 and blk.len >= 9) {
                cur_iface_num = blk[2];
                cur_alt = blk[3];
                cur_iface_class = blk[5];
                cur_iface_sub = blk[6];
                cur_iface_proto = blk[7];
                if (cur_iface_class == 0x01 and cur_iface_sub == 0x02) {
                    desc.uac_version = if (cur_iface_proto == 0x20) 2 else 1;
                }
            } else if (b_type == 0x24 and cur_iface_class == 0x01 and cur_iface_sub == 0x02 and blk.len >= 7) {
                if (blk[2] == 0x02) {
                    if (desc.uac_version == 1 and blk.len >= 11) {
                        desc.channels = @max(blk[4], 1);
                        desc.bit_depth = if (blk[6] >= 24) 24 else 16;
                        desc.sample_rate_hz = @as(u32, blk[8]) | (@as(u32, blk[9]) << 8) | (@as(u32, blk[10]) << 16);
                    } else if (desc.uac_version == 2 and blk.len >= 6) {
                        desc.bit_depth = if (blk[5] >= 24) 24 else 16;
                        desc.sample_rate_hz = 48_000;
                    }
                }
            } else if (b_type == 0x05 and blk.len >= 7) {
                const ep_addr = blk[2];
                const attrs = blk[3];
                const max_pkt = std.mem.readInt(u16, blk[4..6], .little) & 0x07FF;
                const is_in = (ep_addr & 0x80) != 0;
                if (cur_iface_class == 0x01 and cur_iface_sub == 0x02 and is_in and (attrs & 0x03) == 0x01) {
                    desc.interface_num = cur_iface_num;
                    desc.alt_setting = cur_alt;
                    desc.iso_in_ep = ep_addr;
                    desc.max_packet_size = max_pkt;
                } else if (cur_iface_class == 0x03 and is_in and (attrs & 0x03) == 0x03) {
                    desc.has_hid_ctrl = true;
                    desc.hid_in_ep = ep_addr;
                }
            }
        }

        if (desc.iso_in_ep == 0 or desc.max_packet_size == 0) return false;
        self.desc = desc;
        self.state = .ready;
        return true;
    }

    pub fn startStream(self: *UsbHostUacMic) bool {
        if (self.state != .ready and self.state != .streaming) return false;
        self.state = .streaming;
        return true;
    }

    pub fn stopStream(self: *UsbHostUacMic) void {
        if (self.state == .streaming) self.state = .ready;
    }

    /// Decode an incoming UAC1/UAC2 Isochronous-IN packet (16-bit or 24-bit LE PCM,
    /// mono or stereo) into Q31 stereo `[2]i32` frames.
    pub fn decodeIsoPacket(self: *UsbHostUacMic, payload: []const u8, dst: [][2]i32) usize {
        if (self.state != .streaming or dst.len == 0) return 0;
        const ch: usize = if (self.desc.channels >= 2) 2 else 1;
        const bps: usize = if (self.desc.bit_depth >= 24) 3 else 2;
        const stride = ch * bps;
        if (stride == 0) return 0;

        var out_n: usize = 0;
        var pos: usize = 0;
        while (pos + stride <= payload.len and out_n < dst.len) : (pos += stride) {
            const l = if (self.hid_muted) 0 else decodeSampleQ31(payload[pos .. pos + bps]);
            const r = if (self.hid_muted) 0 else if (ch == 2) decodeSampleQ31(payload[pos + bps .. pos + stride]) else l;
            dst[out_n] = .{ l, r };
            out_n += 1;
        }
        self.packets_rx +|= 1;
        self.frames_captured +|= out_n;
        return out_n;
    }

    fn decodeSampleQ31(bytes: []const u8) i32 {
        if (bytes.len >= 3) {
            const u24_val: u32 = @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8) | (@as(u32, bytes[2]) << 16);
            return @bitCast(u24_val << 8);
        }
        const s16 = std.mem.readInt(i16, bytes[0..2], .little);
        return @as(i32, s16) << 16;
    }
};

const TestMmio = struct {
    addrs: [64]usize = @splat(0),
    vals: [64]u32 = @splat(0),
    count: usize = 0,
    fn r32(ctx: *anyopaque, addr: usize) u32 {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        for (self.addrs[0..self.count], 0..) |a, i| if (a == addr) return self.vals[i];
        return 0;
    }
    fn w32(ctx: *anyopaque, addr: usize, val: u32) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        for (self.addrs[0..self.count], 0..) |a, i| {
            if (a == addr) {
                self.vals[i] = val;
                return;
            }
        }
        if (self.count < self.addrs.len) {
            self.addrs[self.count] = addr;
            self.vals[self.count] = val;
            self.count += 1;
        }
    }
    fn r16(ctx: *anyopaque, addr: usize) u16 {
        return @truncate(r32(ctx, addr));
    }
    fn w16(ctx: *anyopaque, addr: usize, val: u16) void {
        w32(ctx, addr, val);
    }
    fn r8(ctx: *anyopaque, addr: usize) u8 {
        return @truncate(r32(ctx, addr));
    }
    fn w8(ctx: *anyopaque, addr: usize, val: u8) void {
        w32(ctx, addr, val);
    }
    fn bar(_: *anyopaque) void {}
    fn bus(self: *@This()) hal_mmio.MmioBus {
        return .{ .ptr = @ptrCast(self), .read32Fn = r32, .write32Fn = w32, .read16Fn = r16, .write16Fn = w16, .read8Fn = r8, .write8Fn = w8, .barrierFn = bar };
    }
};

test "UsbCrossbarManager routes Port B PC data when Port A is 65W PD brick and trips OTG overcurrent" {
    var regs = TestMmio{};
    const mmio = regs.bus();
    const portc_pcntr2 = hal_mmio.port_io.port0_base + 0xC * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
    const portd_pcntr2 = hal_mmio.port_io.port0_base + 0xD * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
    mmio.write32(portc_pcntr2, @as(u32, 1) << gpio.usb.otg_fault_n.port.pin);
    mmio.write32(portd_pcntr2, @as(u32, 1) << gpio.usb.hs_ovrcura.port.pin);

    var mgr = UsbCrossbarManager.init();
    const port_a: PortRoleInfo = .{ .plug_present = true, .pd_watts = 65, .vbus_mv = 20_000 };
    const port_b: PortRoleInfo = .{ .plug_present = true, .pd_watts = 0, .vbus_mv = 5_000 };
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expectEqual(CrossbarMode.pc_dac_port_b, mgr.mode);
    try std.testing.expect(mgr.pins.port_sel_b);
    try std.testing.expect(mgr.pins.hub_reset_n_high);

    mgr.setDataPortPref(.port_a);
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expectEqual(CrossbarMode.pc_dac_port_a, mgr.mode);
    try std.testing.expect(!mgr.pins.port_sel_b);

    mgr.setDataPortPref(.auto);
    mgr.setOtgHostRequested(true);
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expectEqual(CrossbarMode.standalone_otg_host_b, mgr.mode);
    try std.testing.expect(mgr.pins.otg_b_en);

    mmio.write32(portc_pcntr2, 0);
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expect(mgr.otg_overcurrent_fault);
    try std.testing.expectEqual(CrossbarMode.idle, mgr.mode);
    try std.testing.expect(!mgr.pins.otg_b_en);

    // TPS2553DDBVR latch-off recovery: while USB_OTG_FAULT_N remains LOW, clearing software fault
    // and re-requesting OTG (or Port B mic passthrough) must keep EN LOW and re-latch fault.
    mgr.clearOvercurrentFault();
    mgr.setOtgHostRequested(true);
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expect(mgr.otg_overcurrent_fault);
    try std.testing.expectEqual(CrossbarMode.idle, mgr.mode);
    try std.testing.expect(!mgr.pins.otg_a_en and !mgr.pins.otg_b_en);

    // Once EN LOW has reset the TPS2553DDBVR latch and USB_OTG_FAULT_N returns HIGH, OTG recovers.
    mmio.write32(portc_pcntr2, @as(u32, 1) << gpio.usb.otg_fault_n.port.pin);
    mgr.clearOvercurrentFault();
    mgr.setOtgHostRequested(true);
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expect(!mgr.otg_overcurrent_fault);
    try std.testing.expectEqual(CrossbarMode.standalone_otg_host_b, mgr.mode);
    try std.testing.expect(mgr.pins.otg_b_en);

    // Port B mic passthrough also enforces USB_OTG_FAULT_N gating before asserting USB_OTG_B_EN.
    mgr.setOtgHostRequested(false);
    mgr.port_b_mic_passthrough_requested = true;
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expectEqual(CrossbarMode.port_b_mic_passthrough, mgr.mode);
    mmio.write32(portc_pcntr2, 0);
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expect(mgr.otg_overcurrent_fault);
    try std.testing.expectEqual(CrossbarMode.idle, mgr.mode);
    try std.testing.expect(!mgr.pins.otg_b_en);
    mgr.clearOvercurrentFault();
    try std.testing.expect(mgr.updateAndApply(mmio, port_a, port_b));
    try std.testing.expect(mgr.otg_overcurrent_fault);
    try std.testing.expect(!mgr.pins.otg_b_en);
}

test "UsbHostUacMic parses UAC1 descriptor and decodes 16-bit mono PCM into Q31 stereo" {
    var host = UsbHostUacMic.init();
    const cfg_desc = [_]u8{
        9,    0x04, 1,    1,    1,    0x01, 0x02, 0x00, 0,
        11,   0x24, 0x02, 0x01, 1,    2,    16,   1,    0x80,
        0xBB, 0x00, 7,    0x05, 0x81, 0x05, 0xC0, 0x00, 1,
        9,    0x04, 2,    0,    1,    0x03, 0x00, 0x00, 0,
        7,    0x05, 0x82, 0x03, 0x08, 0x00, 10,
    };
    try std.testing.expect(host.parseConfigDescriptor(&cfg_desc));
    try std.testing.expectEqual(@as(u8, 1), host.desc.uac_version);
    try std.testing.expectEqual(@as(u32, 48_000), host.desc.sample_rate_hz);
    try std.testing.expect(host.desc.has_hid_ctrl);
    try std.testing.expect(host.startStream());

    const pkt = [_]u8{ 0x00, 0x40, 0x00, 0xC0 };
    var out: [4][2]i32 = undefined;
    const n = host.decodeIsoPacket(&pkt, &out);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqual(@as(i32, 0x4000_0000), out[0][0]);
    try std.testing.expectEqual(out[0][0], out[0][1]);
    try std.testing.expectEqual(@as(i32, -0x4000_0000), out[1][0]);
}
