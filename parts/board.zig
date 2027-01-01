//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Custom `ereader` (`ra8-dap-ereader`) board definition (`ra8.board.CustomPart`)
//! layering the full Rev 1.1 hardware topology onto `ra8p1` via `MountHost` /
//! `TickHost`:
//! - Per-channel `RIIC0` (`I2C_SENS`), `RIIC1` (`IIC1_CAM`), `RIIC2` (`I2C_PWR`)
//! - `SPI1` (`ED060KHE` 1072x1448 Carta 1300 EPD panel + RLE/partial bridge)
//! - `GPT10` live PWM sync -> dual `TPS61165` frontlight -> `epd.frontlight`
//! - `SDHI1` real host-backed FAT32 microSD (`VirtualSdCard` + `bus_card`)
//! - `SCI0` (`ESP32-C6` Wi-Fi 6 AT/control) and `SCI5` (`FSC-BT1058` BT 5.4 AT)
//! - `SSIE1` TX PCM tap (`ES9039Q2M` RMS/peak/SNR/DC-fault) + RX (`TLV320ADC5120`)
//! - `CEU` real `FrameSource` (`IMX708`/`DW9807`/`TPS61052` + optional host PGM)
//! - `ADC_B` (`AN003`/`AN007`) passive jack moisture voltage injection
//! - Full Rev 1.1 GPIO + `setPinInputWithIrq` ICU pin-edge IRQ propagation.
const std = @import("std");
const ra8 = @import("ra8");

pub const ics = @import("root.zig");
pub const epd_ed060khe = ics.epd_ed060khe;
pub const epd_panel = ics.epd_ed060khe;
pub const epd_spi_bridge = ics.epd_spi_bridge;
pub const EpdSpiBridge = ics.epd_spi_bridge.EpdSpiBridge;
const board_controls = @import("board_controls.zig");

const CustomPart = ra8.board.CustomPart;
const BoardRegistry = ra8.board.BoardRegistry;
const cp = ra8.board.custom_part;
const media = cp.hooks.media;
const ceu = ra8.chip.periph.ceu;
const gpio = ra8.chip.periph.gpio;
const pin_irq = ra8.chip.periph.icu.pin_irq;
const riic = ra8.chip.periph.riic;
const sci = ra8.chip.periph.sci;
const sdhi = ra8.chip.periph.sdhi;
const bus_card = ra8.components.sd_card.bus_card;
const bus_line = ra8.components.sd_card.bus_line;

pub const part_name = "ereader";
pub const part_aliases = [_][]const u8{ "ereader-rev1", "ra8-dap-ereader" };

/// Authoritative RA8P1 BGA-289 pin mapping from `src/board/pinmux.zig` (Rev 1.1).
/// Port indices: P0..P9 = 0..9, PA = 10, PB = 11, PC = 12, PD = 13.
pub const Pin = struct {
    port: u8,
    pin: u4,
};

pub const pins = struct {
    pub const epd_oeh: Pin = .{ .port = 10, .pin = 7 }; // PA07 (GTIOC7A)
    pub const epd_leh: Pin = .{ .port = 1, .pin = 10 }; // P110 (GTIOC9B)
    pub const epd_wakeup: Pin = .{ .port = 9, .pin = 5 }; // P905
    pub const epd_pwrup: Pin = .{ .port = 9, .pin = 6 }; // P906
    pub const epd_vcom_ctrl: Pin = .{ .port = 9, .pin = 7 }; // P907
    pub const epd_pwrgood: Pin = .{ .port = 5, .pin = 0 }; // P500
    pub const epd_int_n: Pin = .{ .port = 0, .pin = 1 }; // P001

    pub const tp_pwr_en: Pin = .{ .port = 5, .pin = 2 }; // P502
    pub const tp_xres_n: Pin = .{ .port = 7, .pin = 3 }; // P703
    pub const tp_int_n: Pin = .{ .port = 0, .pin = 0 }; // P000

    pub const audio_dig_en: Pin = .{ .port = 7, .pin = 12 }; // P712
    pub const audio_aux_en: Pin = .{ .port = 1, .pin = 7 }; // P107
    pub const audio_aux_pg: Pin = .{ .port = 12, .pin = 14 }; // PC14
    pub const audio_desk_en: Pin = .{ .port = 8, .pin = 9 }; // P809
    pub const audio_hp_rail_sel: Pin = .{ .port = 8, .pin = 12 }; // P812
    pub const audio_out_sel: Pin = .{ .port = 12, .pin = 15 }; // PC15
    pub const audio_gain_sel: Pin = .{ .port = 6, .pin = 6 }; // P606
    pub const audio_src_sel0: Pin = .{ .port = 3, .pin = 4 }; // P304
    pub const audio_src_sel1: Pin = .{ .port = 3, .pin = 5 }; // P305
    pub const audio_mute_relay_n: Pin = .{ .port = 6, .pin = 0 }; // P600
    pub const audio_therm_alert_n: Pin = .{ .port = 8, .pin = 5 }; // P805 (IRQ30)
    pub const audio_fault_n: Pin = .{ .port = 0, .pin = 8 }; // P008
    pub const audio_adc_int_n: Pin = .{ .port = 12, .pin = 13 }; // PC13 (IRQ1)
    pub const hp_jack_det_35_n: Pin = .{ .port = 0, .pin = 9 }; // P009
    pub const hp_jack_det_44_n: Pin = .{ .port = 0, .pin = 10 }; // P010
    pub const xu_core_en: Pin = .{ .port = 11, .pin = 0 }; // PB00
    pub const xu_reset_n: Pin = .{ .port = 7, .pin = 10 }; // P710
    pub const xu_clk_sel: Pin = .{ .port = 7, .pin = 11 }; // P711
    pub const xu_int_n: Pin = .{ .port = 0, .pin = 12 }; // P012
    pub const usb_hub_reset_n: Pin = .{ .port = 13, .pin = 7 }; // PD07
    pub const usb_portb_hub_en: Pin = .{ .port = 8, .pin = 6 }; // P806
    pub const cover_int_n: Pin = .{ .port = 4, .pin = 12 }; // P412 (IRQ20-DS)
    pub const als_int_n: Pin = .{ .port = 0, .pin = 11 }; // P011 (IRQ16)
    pub const sens_int1: Pin = .{ .port = 3, .pin = 6 }; // P306 (IRQ28-DS)

    pub const bt_pwr_en: Pin = .{ .port = 11, .pin = 7 }; // PB07
    pub const bt_reset_n: Pin = .{ .port = 11, .pin = 4 }; // PB04
    pub const bt_sys_ctrl: Pin = .{ .port = 11, .pin = 1 }; // PB01

    pub const periph_5v_en: Pin = .{ .port = 5, .pin = 1 }; // P501
    pub const pd_pwr_good: Pin = .{ .port = 4, .pin = 11 }; // P411
    pub const pd_b_pwr_good: Pin = .{ .port = 12, .pin = 5 }; // PC05
    pub const pd_int_n: Pin = .{ .port = 0, .pin = 2 }; // P002
    pub const pd_b_int_n: Pin = .{ .port = 3, .pin = 12 }; // P312
    pub const vbus_det: Pin = .{ .port = 4, .pin = 8 }; // P408
    pub const wet_port_fault_n: Pin = .{ .port = 0, .pin = 6 }; // P006
    pub const wet_port_b_fault_n: Pin = .{ .port = 12, .pin = 12 }; // PC12
    pub const usb_otg_a_en: Pin = .{ .port = 12, .pin = 9 }; // PC09
    pub const usb_otg_b_en: Pin = .{ .port = 12, .pin = 8 }; // PC08
    pub const usb_port_sel: Pin = .{ .port = 12, .pin = 10 }; // PC10
    pub const usb_otg_fault_n: Pin = .{ .port = 12, .pin = 11 }; // PC11
    pub const gauge_alert_n: Pin = .{ .port = 0, .pin = 5 }; // P005
    pub const chg_ce_n: Pin = .{ .port = 3, .pin = 8 }; // P308
    pub const chg_int_n: Pin = .{ .port = 0, .pin = 4 }; // P004
    pub const chg_stat: Pin = .{ .port = 4, .pin = 13 }; // P413

    pub const cam_pwr_en: Pin = .{ .port = 4, .pin = 15 }; // P415
    pub const flash_strobe: Pin = .{ .port = 2, .pin = 6 }; // P206
    pub const cam_shutter_n: Pin = .{ .port = 9, .pin = 9 }; // P909
    pub const power_kill_n: Pin = .{ .port = 2, .pin = 7 }; // P207
    pub const power_button_n: Pin = .{ .port = 3, .pin = 3 }; // P303
    pub const page_prev_n: Pin = .{ .port = 3, .pin = 9 }; // P309
    pub const page_next_n: Pin = .{ .port = 3, .pin = 10 }; // P310
    pub const vol_down_n: Pin = .{ .port = 3, .pin = 11 }; // P311
    pub const vol_up_n: Pin = .{ .port = 3, .pin = 7 }; // P307

    pub const sd_pwr_en: Pin = .{ .port = 1, .pin = 6 }; // P106
    pub const sd_io_req: Pin = .{ .port = 4, .pin = 14 }; // P414
    pub const sd_cd_n: Pin = .{ .port = 4, .pin = 6 }; // P406
    pub const sd_ready: Pin = .{ .port = 4, .pin = 7 }; // P407

    pub const wifi_pwr_en: Pin = .{ .port = 7, .pin = 7 }; // P707
    pub const radio_reset_req_n: Pin = .{ .port = 7, .pin = 6 }; // P706
    pub const radio_boot: Pin = .{ .port = 6, .pin = 1 }; // P601
    pub const radio_data_ready: Pin = .{ .port = 7, .pin = 4 }; // P704
    pub const radio_handshake: Pin = .{ .port = 7, .pin = 5 }; // P705
};

pub const ButtonKind = enum(u8) {
    page_prev = 0,
    page_next = 1,
    vol_down = 2,
    vol_up = 3,
    cam_shutter = 4,
};

pub const ButtonState = struct {
    pressed: [5]bool = @splat(false),
    release_at_ns: [5]?u64 = @splat(null),

    pub fn setPressed(self: *ButtonState, kind: ButtonKind, down: bool) void {
        const idx = @backingInt(kind);
        self.pressed[idx] = down;
        self.release_at_ns[idx] = null;
    }

    pub fn pressTimed(self: *ButtonState, kind: ButtonKind, now_ns: u64, duration_ms: u32) void {
        const idx = @backingInt(kind);
        self.pressed[idx] = true;
        self.release_at_ns[idx] = now_ns +| (@as(u64, duration_ms) * 1_000_000);
    }

    pub fn tick(self: *ButtonState, now_ns: u64) void {
        for (0..self.pressed.len) |i| {
            if (self.release_at_ns[i]) |rel| {
                if (now_ns >= rel) {
                    self.pressed[i] = false;
                    self.release_at_ns[i] = null;
                }
            }
        }
    }

    pub fn isPressed(self: *const ButtonState, kind: ButtonKind) bool {
        return self.pressed[@backingInt(kind)];
    }
};

const Bridge = ics.i2c_bus.StreamBridge;

fn epdSpiExchangeThunk(ctx: *anyopaque, byte: u8) u8 {
    const owner: *EreaderState = @ptrCast(@alignCast(ctx));
    const hv_ok = owner.pmic.pwrgoodPin() and owner.pmic.isVcomActive();
    return owner.epd_spi.onByte(&owner.epd, hv_ok, byte);
}

const CeuFrameSourceGlue = struct {
    const vtable: ceu.camera.frame_source.FrameSource.VTable = .{
        .frame = onFrame,
        .fill = onFill,
        .close = onClose,
    };

    fn onFrame(ctx: *anyopaque, _: u64, shape: ceu.camera.frame_source.Shape) void {
        const self: *EreaderState = @ptrCast(@alignCast(ctx));
        const total_bytes: usize = @as(usize, shape.width) * @as(usize, shape.lines);
        if (total_bytes == 0 or total_bytes > 2 * 1024 * 1024) {
            self.ceu_width = 0;
            self.ceu_lines = 0;
            return;
        }
        if (self.ceu_frame_buf == null or self.ceu_frame_buf.?.len < total_bytes) {
            if (self.ceu_frame_buf) |old| self.allocator.free(old);
            self.ceu_frame_buf = self.allocator.alloc(u8, total_bytes) catch {
                self.ceu_frame_buf = null;
                self.ceu_width = 0;
                self.ceu_lines = 0;
                return;
            };
        }
        self.ceu_width = shape.width;
        self.ceu_lines = shape.lines;
        const dst = self.ceu_frame_buf.?[0..total_bytes];
        const w16: u16 = @intCast(@min(shape.width, std.math.maxInt(u16)));
        const h16: u16 = @intCast(@min(shape.lines, std.math.maxInt(u16)));
        if (self.imx708.hasHostPgm()) {
            _ = self.imx708.renderCeuFrame(dst, w16, h16);
        } else {
            _ = self.imx708.captureBayerRggb8(dst, w16, h16);
        }
    }

    fn onFill(ctx: *anyopaque, row: u32, column: u32, out: []u8) void {
        const self: *EreaderState = @ptrCast(@alignCast(ctx));
        @memset(out, 0);
        const buf = self.ceu_frame_buf orelse return;
        if (self.ceu_width == 0 or row >= self.ceu_lines or column >= self.ceu_width) return;
        const row_start = @as(usize, row) * @as(usize, self.ceu_width) + @as(usize, column);
        if (row_start >= buf.len) return;
        const avail = @min(out.len, @as(usize, self.ceu_width) - @as(usize, column));
        const copy_len = @min(avail, buf.len - row_start);
        @memcpy(out[0..copy_len], buf[row_start .. row_start + copy_len]);
    }

    fn onClose(ctx: *anyopaque) void {
        const self: *EreaderState = @ptrCast(@alignCast(ctx));
        if (self.ceu_frame_buf) |buf| {
            self.allocator.free(buf);
            self.ceu_frame_buf = null;
        }
        self.ceu_width = 0;
        self.ceu_lines = 0;
    }
};

pub const EreaderState = struct {
    allocator: std.mem.Allocator,
    epd: epd_ed060khe.EpdPanel,
    fl_drv: ics.tps61165.Tps61165Dual = .{},
    touch: ics.tt21100.Tt21100 = .{},
    pmic: ics.tps651851.Tps651851 = .{},
    dac: ics.es9039q2m.Es9039q2m = .{},
    adc: ics.tlv320adc5120.Tlv320adc5120 = .{},
    charger: ics.bq25798.Bq25798 = .{},
    gauge: ics.max17261.Max17261 = .{},
    pd_a: ics.tps25751s.Tps25751s = .{ .i2c_addr = ics.tps25751s.port_a_address },
    pd_b: ics.tps25751s.Tps25751s = .{ .i2c_addr = ics.tps25751s.port_b_address },
    therm: ics.tmp1075.Tmp1075 = .{},
    als: ics.opt4001.Opt4001 = .{},
    accel: ics.lis2dtw12.Lis2dtw12 = .{},
    xu316: ics.xu316.Xu316 = .{},
    cover_closed: bool = false,
    buttons: ButtonState = .{},
    bt: ics.fsc_bt1058.FscBt1058 = .{},
    amp: ics.amp_relay.AmpRelayMonitor = .{},
    // Power-gated I2C bus isolators: U301/U304/U328/U424 are PCA9306DCUR; U404 is TCA9617BDCUR (with V_OLB errata model).
    u301_epd_iso: ics.pca9306.Pca9306 = ics.pca9306.Pca9306.initNamed("U301_EPD", ics.pca9306.u301_pmic_settle_ns),
    u304_tp_iso: ics.pca9306.Pca9306 = ics.pca9306.Pca9306.initNamed("U304_TP", ics.pca9306.u304_tp_settle_ns),
    u404_audio_iso: ics.pca9306.Pca9306 = ics.pca9306.Pca9306.initTca9617b("U404_AUDIO", ics.pca9306.u404_audio_settle_ns),
    u424_dac_iso: ics.pca9306.Pca9306 = ics.pca9306.Pca9306.initNamed("U424_DAC", ics.pca9306.u424_dac_settle_ns),
    cam_iso: ics.pca9306.Pca9306 = ics.pca9306.Pca9306.initNamed("U328_CAM", ics.pca9306.u328_cam_settle_ns),
    /// Optional Rev 1 errata hook: models U316 output short forcing `AUDIO_FAULT_N` LOW until cleared.
    u316_short_errata: bool = false,
    ov5640: ics.camera.Ov5640 = .{},
    imx708: ics.camera.Imx708 = .{},
    dw9807: ics.camera.Dw9807 = .{},
    flash: ics.camera.Tps61052 = .{},
    wifi: ics.esp32_c6.Esp32C6 = .{},
    pwr_ctl: ics.ltc2954.Ltc2954 = .{},
    sd: ics.sdcard.VirtualSdCard = ics.sdcard.VirtualSdCard.initWithFixtures(),

    /// Hardware reset default: `R283`/`R314` 100k pull-downs keep `PERIPH_5V_EN` LOW.
    periph_5v_en: bool = false,
    /// Raw external `AUDIO_FAULT_N` (`P008`) input independent of `ES9039Q2M` DC-offset fault
    /// so clearing DAC DC faults cleanly deasserts `AUDIO_FAULT_N` instead of self-AND latching.
    ext_audio_fault_n: bool = true,
    sd_gpio_configured: bool = false,
    manual_frontlight_override: bool = false,
    in_gpio_sync: bool = false,
    now_ns: u64 = 0,

    gpio_ref: ?*gpio.Gpio = null,
    adc_ref: ?*ra8.chip.periph.adc.Adc = null,
    pin_edges_ref: ?*pin_irq.Queue = null,
    sdhi_ref: ?*sdhi.Sdhi = null,
    host_card_ref: ?*bus_card.Card = null,

    ceu_frame_buf: ?[]u8 = null,
    ceu_width: u32 = 0,
    ceu_lines: u32 = 0,

    epd_spi: EpdSpiBridge = .{},

    // Stable per-channel RIIC stream bridges for every MCU-visible I2C target.
    br_pmic: Bridge(ics.tps651851.Tps651851) = .{},
    br_dac: Bridge(ics.es9039q2m.Es9039q2m) = .{},
    br_adc: Bridge(ics.tlv320adc5120.Tlv320adc5120) = .{},
    br_gauge: Bridge(ics.max17261.Max17261) = .{},
    br_pd_a: Bridge(ics.tps25751s.Tps25751s) = .{},
    br_pd_b: Bridge(ics.tps25751s.Tps25751s) = .{},
    br_therm: Bridge(ics.tmp1075.Tmp1075) = .{},
    br_als: Bridge(ics.opt4001.Opt4001) = .{},
    br_accel: Bridge(ics.lis2dtw12.Lis2dtw12) = .{},
    br_xu316: Bridge(ics.xu316.Xu316) = .{},
    br_touch: Bridge(ics.tt21100.Tt21100) = .{},
    br_ov5640: Bridge(ics.camera.Ov5640) = .{},
    br_imx708: Bridge(ics.camera.Imx708) = .{},
    br_dw9807: Bridge(ics.camera.Dw9807) = .{},
    br_flash: Bridge(ics.camera.Tps61052) = .{},

    pub fn fromBoard(brd: *ra8.board.board.Board) ?*EreaderState {
        const mounted = brd.custom_part orelse return null;
        const inst = mounted.instance orelse return null;
        return @ptrCast(@alignCast(inst));
    }

    pub fn ceuFrameSource(self: *EreaderState) ceu.camera.frame_source.FrameSource {
        return .{
            .context = self,
            .vtable = &CeuFrameSourceGlue.vtable,
            .label = "IMX708",
            .detail = if (self.imx708.hasHostPgm()) "host-pgm" else "virtual-optics",
        };
    }

    pub fn syncMoistureAdc(self: *const EreaderState) void {
        _ = cp.hooks.injectAdcMillivoltsOn(self.adc_ref, 3, self.amp.moisture35Mv(), 3300, 12) catch {};
        _ = cp.hooks.injectAdcMillivoltsOn(self.adc_ref, 7, self.amp.moisture44Mv(), 3300, 12) catch {};
    }

    pub fn syncSdhiPresence(self: *EreaderState) void {
        const ctrl = self.sdhi_ref orelse return;
        const card = self.host_card_ref orelse return;
        // Gate SDHI1 bus visibility on Rev 1.1 U103/TMUX1511 IO enable (`SD_PWR_EN -> SD_READY`
        // + `SD_IO_REQ`) once firmware drives SD power GPIOs, while preserving host-only attach tests.
        if (self.sd.card_present and (!self.sd_gpio_configured or self.sd.ioEnabled())) {
            ctrl.card = bus_line.line(card);
            self.sd.setMountedOnSdhi(true);
            const cap_blocks = card.capacity();
            if (cap_blocks > 0) {
                self.sd.capacity_bytes = @as(u64, cap_blocks) * 512;
            }
        } else {
            ctrl.card = sdhi.line.absent;
            self.sd.setMountedOnSdhi(false);
        }
    }

    fn makeRiicDevice(comptime DevT: type, bus: ics.i2c_bus.BusId, addr: u7, bridge: *Bridge(DevT), dev: *DevT) riic.bus.Device {
        bridge.bindOnBus(dev, bus);
        return .{
            .address = addr,
            .context = bridge,
            .writeFn = Bridge(DevT).onWriteByte,
            .readFn = Bridge(DevT).onRead,
            .stopFn = Bridge(DevT).onStop,
            .ackFn = Bridge(DevT).onAck,
        };
    }

    fn driveInput(self: *const EreaderState, g: *gpio.Gpio, p: Pin, high: bool, with_irq: bool) void {
        if (with_irq) {
            media.drivePinWithIrq(g, self.pin_edges_ref, p.port, p.pin, high);
        } else {
            g.setInput(p.port, p.pin, high);
        }
    }

    pub fn syncInputsToGpio(self: *EreaderState, g: *gpio.Gpio) void {
        const was_syncing = self.in_gpio_sync;
        self.in_gpio_sync = true;
        defer self.in_gpio_sync = was_syncing;

        self.driveInput(g, pins.epd_pwrgood, self.pmic.pwrgoodPin(), false);
        self.driveInput(g, pins.epd_int_n, self.pmic.intNPin(), true);
        self.driveInput(g, pins.tp_int_n, self.touch.intNPin(), true);
        self.driveInput(g, pins.audio_aux_pg, self.amp.audioAuxPgPin(), false);
        self.driveInput(g, pins.audio_therm_alert_n, self.therm.alertNPin(), true);
        const eff_audio_fault_n = self.ext_audio_fault_n and self.dac.faultNPin() and !self.u316_short_errata;
        self.driveInput(g, pins.audio_fault_n, eff_audio_fault_n, true);
        self.driveInput(g, pins.audio_adc_int_n, self.adc.intNPin(), true);
        self.driveInput(g, pins.hp_jack_det_35_n, self.amp.pins.hp_jack_det_35_n, true);
        self.driveInput(g, pins.hp_jack_det_44_n, self.amp.pins.hp_jack_det_44_n, true);
        self.driveInput(g, pins.pd_pwr_good, self.pd_a.pdPwrGoodPin(), false);
        self.driveInput(g, pins.pd_b_pwr_good, self.pd_b.pdPwrGoodPin(), false);
        self.driveInput(g, pins.pd_int_n, self.pd_a.intNPin(), true);
        self.driveInput(g, pins.pd_b_int_n, self.pd_b.intNPin(), true);
        self.driveInput(g, pins.vbus_det, self.pd_a.vbusDetPin() or self.pd_b.vbusDetPin(), false);
        self.driveInput(g, pins.wet_port_fault_n, self.pd_a.wetPortFaultNPin(), true);
        self.driveInput(g, pins.wet_port_b_fault_n, self.pd_b.wetPortFaultNPin(), true);
        self.driveInput(g, pins.usb_otg_fault_n, self.pd_a.otgFaultNPin() and self.pd_b.otgFaultNPin(), true);
        self.driveInput(g, pins.gauge_alert_n, self.gauge.alertNPin(), true);
        self.driveInput(g, pins.chg_int_n, self.charger.intNPin(), true);
        self.driveInput(g, pins.chg_stat, self.charger.chgStatPin(), false);
        self.driveInput(g, pins.power_button_n, self.pwr_ctl.int_n_pin, true);
        self.driveInput(g, pins.page_prev_n, !self.buttons.isPressed(.page_prev), true);
        self.driveInput(g, pins.page_next_n, !self.buttons.isPressed(.page_next), true);
        self.driveInput(g, pins.vol_down_n, !self.buttons.isPressed(.vol_down), true);
        self.driveInput(g, pins.vol_up_n, !self.buttons.isPressed(.vol_up), true);
        self.driveInput(g, pins.cam_shutter_n, !self.buttons.isPressed(.cam_shutter), true);
        self.driveInput(g, pins.sd_cd_n, self.sd.cdNPin(), true);
        self.driveInput(g, pins.sd_ready, self.sd.readyPin(), false);
        self.driveInput(g, pins.cover_int_n, !self.cover_closed, true);
        self.driveInput(g, pins.als_int_n, self.als.intNPin(), true);
        self.driveInput(g, pins.sens_int1, self.accel.int1Pin(), true);
        self.driveInput(g, pins.xu_int_n, self.xu316.intNPin(), true);
        self.driveInput(g, pins.radio_data_ready, self.wifi.dataReadyPin(), true);
    }

    fn readPin(g: *const gpio.Gpio, p: Pin) bool {
        return g.pinLevel(p.port, p.pin);
    }

    fn isPinOutput(g: *const gpio.Gpio, p: Pin) bool {
        const bit: u32 = @as(u32, 1) << p.pin;
        return (g.readReg(gpio.regAddress(p.port, gpio.pcntr1), 4) & bit) != 0;
    }

    pub fn refreshAmpPowerInterlock(self: *EreaderState) void {
        var next_amp = self.amp.pins;
        next_amp.battery_overcurrent = !self.pd_a.pdPwrGoodPin() and self.gauge.exceedsJ201DischargeLimit();
        next_amp.audio_fault_n = self.ext_audio_fault_n and self.dac.faultNPin() and !self.u316_short_errata;
        self.amp.applyPins(next_amp, self.now_ns);
    }

    fn syncFromGpio(self: *EreaderState, g: *gpio.Gpio) void {
        self.pwr_ctl.setKillPin(readPin(g, pins.power_kill_n));
        if (isPinOutput(g, pins.periph_5v_en)) {
            self.periph_5v_en = readPin(g, pins.periph_5v_en);
        }
        self.u301_epd_iso.setGate(self.periph_5v_en, self.periph_5v_en, self.now_ns);
        self.pd_a.setPeriph5vEn(self.periph_5v_en);
        self.pd_b.setPeriph5vEn(self.periph_5v_en);
        self.pmic.setPinsAt(
            self.periph_5v_en,
            readPin(g, pins.epd_wakeup),
            readPin(g, pins.epd_pwrup),
            readPin(g, pins.epd_vcom_ctrl),
            self.now_ns,
        );

        const tp_en = readPin(g, pins.tp_pwr_en);
        self.u304_tp_iso.setGate(tp_en, tp_en, self.now_ns);
        self.touch.setPowerPins(tp_en, readPin(g, pins.tp_xres_n));

        const cam_en = readPin(g, pins.cam_pwr_en);
        self.cam_iso.setGate(cam_en, cam_en and self.periph_5v_en, self.now_ns);
        self.ov5640.setPower(cam_en);
        self.imx708.setPower(cam_en);
        self.dw9807.setPower(cam_en);
        if (isPinOutput(g, pins.flash_strobe)) {
            self.flash.setFlashStrobe(readPin(g, pins.flash_strobe));
        }

        if (isPinOutput(g, pins.sd_pwr_en) or isPinOutput(g, pins.sd_io_req)) {
            self.sd_gpio_configured = true;
        }
        self.sd.setControlPinsAt(readPin(g, pins.sd_pwr_en), readPin(g, pins.sd_io_req), self.now_ns);
        self.syncSdhiPresence();

        const radio_boot = if (isPinOutput(g, pins.radio_boot)) readPin(g, pins.radio_boot) else true;
        const radio_hs = if (isPinOutput(g, pins.radio_handshake)) readPin(g, pins.radio_handshake) else false;
        self.wifi.setControlPins(readPin(g, pins.wifi_pwr_en), readPin(g, pins.radio_reset_req_n), radio_boot, radio_hs);

        if (isPinOutput(g, pins.chg_ce_n)) {
            self.charger.setChargeEnableNPin(readPin(g, pins.chg_ce_n));
        }
        if (isPinOutput(g, pins.usb_otg_a_en)) {
            self.pd_a.setOtgEnable(readPin(g, pins.usb_otg_a_en));
        }
        if (isPinOutput(g, pins.usb_otg_b_en)) {
            self.pd_b.setOtgEnable(readPin(g, pins.usb_otg_b_en));
        }

        const dig_en = readPin(g, pins.audio_dig_en);
        const aux_en = readPin(g, pins.audio_aux_en);
        const main_pwr = self.pwr_ctl.mainPwrEn();
        self.u404_audio_iso.setGate(dig_en, dig_en, self.now_ns);
        self.u424_dac_iso.setGate(aux_en and main_pwr, dig_en and aux_en and main_pwr, self.now_ns);
        self.dac.setPowerRails(dig_en, aux_en);
        self.dac.setMclkFamily(if (readPin(g, pins.xu_clk_sel)) .family_48k else .family_44k1);
        self.adc.setPower(dig_en);
        if (isPinOutput(g, pins.xu_core_en)) {
            self.xu316.setPowerPins(
                readPin(g, pins.xu_core_en),
                readPin(g, pins.xu_reset_n),
                readPin(g, pins.xu_clk_sel),
                readPin(g, pins.usb_hub_reset_n),
            );
        }

        self.bt.setControlPins(
            readPin(g, pins.bt_pwr_en),
            readPin(g, pins.bt_reset_n),
            readPin(g, pins.bt_sys_ctrl),
            self.now_ns,
        );

        var next_amp = self.amp.pins;
        next_amp.main_pwr_en = self.pwr_ctl.mainPwrEn();
        next_amp.audio_aux_en = aux_en;
        next_amp.audio_desk_en = readPin(g, pins.audio_desk_en);
        next_amp.audio_hp_rail_sel = if (readPin(g, pins.audio_hp_rail_sel)) .high_z_12v else .low_z_8v5;
        next_amp.audio_out_sel = if (readPin(g, pins.audio_out_sel)) .bal_4_4mm else .se_3_5mm;
        if (isPinOutput(g, pins.audio_gain_sel)) {
            next_amp.audio_gain_sel = if (readPin(g, pins.audio_gain_sel)) .high_gain else .low_gain;
        }
        if (isPinOutput(g, pins.audio_src_sel0)) {
            next_amp.audio_src_sel0 = readPin(g, pins.audio_src_sel0);
        }
        if (isPinOutput(g, pins.audio_src_sel1)) {
            next_amp.audio_src_sel1 = readPin(g, pins.audio_src_sel1);
        }
        next_amp.audio_mute_relay_n = readPin(g, pins.audio_mute_relay_n);
        next_amp.audio_therm_alert_n = self.therm.alertNPin();
        next_amp.audio_fault_n = self.ext_audio_fault_n and self.dac.faultNPin() and !self.u316_short_errata;
        next_amp.battery_overcurrent = !self.pd_a.pdPwrGoodPin() and self.gauge.exceedsJ201DischargeLimit();
        self.amp.applyPins(next_amp, self.now_ns);

        self.syncInputsToGpio(g);
    }

    fn onGpioChanged(ctx: *anyopaque, g: *gpio.Gpio, _: u8) void {
        const self: *EreaderState = @ptrCast(@alignCast(ctx));
        if (self.in_gpio_sync) return;
        self.in_gpio_sync = true;
        defer self.in_gpio_sync = false;
        self.syncFromGpio(g);
    }

    fn mount(_: ?*anyopaque, allocator: std.mem.Allocator, host: *cp.MountHost) anyerror!*anyopaque {
        const self = try allocator.create(EreaderState);
        errdefer allocator.destroy(self);

        const panel = try epd_ed060khe.EpdPanel.init(allocator);
        errdefer {
            var p = panel;
            p.deinit(allocator);
        }

        self.* = .{
            .allocator = allocator,
            .epd = panel,
            .gpio_ref = host.pins,
            .adc_ref = host.adc,
            .pin_edges_ref = host.pin_edges,
            .sdhi_ref = host.sdhi,
            .host_card_ref = host.host_card,
        };
        self.pd_a.attachLocalCharger(&self.charger);
        self.pd_a.setPeriph5vEn(false);
        self.pd_b.setPeriph5vEn(false);

        // Rev 1.1 hardware reset: gated rails and I2C isolators (U301/U304/U328/U424 PCA9306, U404 TCA9617B) start OFF
        // (R283/R314 PERIPH_5V_EN PD, R315 TP_PWR_EN PD, R425/R427 AUDIO PD, R364 CAM PD).
        self.u301_epd_iso.setGate(false, false, 0);
        self.pmic.attachIsolator(ics.i2c_bus.IsolatorHook.fromWithClock(ics.pca9306.Pca9306, &self.u301_epd_iso, &self.now_ns));
        self.u304_tp_iso.setGate(false, false, 0);
        self.touch.attachIsolator(ics.i2c_bus.IsolatorHook.fromWithClock(ics.pca9306.Pca9306, &self.u304_tp_iso, &self.now_ns));
        self.u404_audio_iso.setGate(false, false, 0);
        self.u424_dac_iso.setGate(false, false, 0);
        self.dac.attachCascadedIsolators(&self.u404_audio_iso, &self.u424_dac_iso);
        self.dac.setPowerRails(false, false);
        self.adc.attachIsolator(&self.u404_audio_iso);
        self.adc.setPower(false);
        self.xu316.attachIsolator(&self.u404_audio_iso);

        self.ov5640.attachIsolator(&self.cam_iso);
        self.imx708.attachIsolator(&self.cam_iso);
        self.imx708.attachVcm(&self.dw9807);
        self.imx708.attachFlash(&self.flash);
        self.dw9807.attachIsolator(&self.cam_iso);

        // Camera starts isolated (CAM_PWR_EN=0) matching Rev 1.1 hardware reset.
        self.cam_iso.setGate(false, false, 0);
        self.ov5640.setPower(false);
        self.imx708.setPower(false);
        self.dw9807.setPower(false);

        // Per-channel RIIC0 (`I2C_SENS`, ch 0): LIS2DTW12, TT21100, XU316, OPT4001, ES9039Q2M, TLV320ADC5120.
        try host.attachI2cChannel(0, makeRiicDevice(ics.lis2dtw12.Lis2dtw12, .i2c_sens, ics.lis2dtw12.address, &self.br_accel, &self.accel));
        try host.attachI2cChannel(0, makeRiicDevice(ics.tt21100.Tt21100, .i2c_sens, ics.tt21100.address, &self.br_touch, &self.touch));
        try host.attachI2cChannel(0, makeRiicDevice(ics.xu316.Xu316, .i2c_sens, ics.xu316.address, &self.br_xu316, &self.xu316));
        try host.attachI2cChannel(0, makeRiicDevice(ics.opt4001.Opt4001, .i2c_sens, ics.opt4001.address, &self.br_als, &self.als));
        try host.attachI2cChannel(0, makeRiicDevice(ics.es9039q2m.Es9039q2m, .i2c_sens, ics.es9039q2m.address, &self.br_dac, &self.dac));
        try host.attachI2cChannel(0, makeRiicDevice(ics.tlv320adc5120.Tlv320adc5120, .i2c_sens, ics.tlv320adc5120.address, &self.br_adc, &self.adc));

        // Attach clock-backed settle-time checks on audio/DAC/camera stream bridges.
        const iso_u404 = ics.i2c_bus.IsolatorHook.fromWithClock(ics.pca9306.Pca9306, &self.u404_audio_iso, &self.now_ns);
        const iso_u424 = ics.i2c_bus.IsolatorHook.fromWithClock(ics.pca9306.Pca9306, &self.u424_dac_iso, &self.now_ns);
        const iso_cam = ics.i2c_bus.IsolatorHook.fromWithClock(ics.pca9306.Pca9306, &self.cam_iso, &self.now_ns);
        self.br_dac.attachSettleChecks(ics.es9039q2m.address, iso_u404, iso_u424);
        self.br_adc.attachSettleChecks(ics.tlv320adc5120.address, iso_u404, null);
        self.br_xu316.attachSettleChecks(ics.xu316.address, iso_u404, null);
        self.dac.ext_clock_status_ptr = &self.xu316.status;
        self.dac.ext_clock_status_mask = ics.xu316.reg.status_clock_locked_bit;

        // Per-channel RIIC1 (`IIC1_CAM`, ch 1): DW9807, IMX708, legacy OV5640 (unpopulated by default).
        try host.attachI2cChannel(1, makeRiicDevice(ics.camera.Dw9807, .iic1_cam, ics.camera.dw9807_address, &self.br_dw9807, &self.dw9807));
        try host.attachI2cChannel(1, makeRiicDevice(ics.camera.Imx708, .iic1_cam, ics.camera.imx708_address, &self.br_imx708, &self.imx708));
        try host.attachI2cChannel(1, makeRiicDevice(ics.camera.Ov5640, .iic1_cam, ics.camera.ov5640_address, &self.br_ov5640, &self.ov5640));
        self.br_dw9807.attachSettleChecks(ics.camera.dw9807_address, iso_cam, null);
        self.br_imx708.attachSettleChecks(ics.camera.imx708_address, iso_cam, null);
        self.br_ov5640.attachSettleChecks(ics.camera.ov5640_address, iso_cam, null);

        // Per-channel RIIC2 (`I2C_PWR`, ch 2): TPS25751S A/B, TPS61052, MAX17261, TMP1075, TPS651851.
        try host.attachI2cChannel(2, makeRiicDevice(ics.tps25751s.Tps25751s, .i2c_pwr, ics.tps25751s.port_a_address, &self.br_pd_a, &self.pd_a));
        try host.attachI2cChannel(2, makeRiicDevice(ics.tps25751s.Tps25751s, .i2c_pwr, ics.tps25751s.port_b_address, &self.br_pd_b, &self.pd_b));
        try host.attachI2cChannel(2, makeRiicDevice(ics.camera.Tps61052, .i2c_pwr, ics.camera.tps61052_address, &self.br_flash, &self.flash));
        try host.attachI2cChannel(2, makeRiicDevice(ics.max17261.Max17261, .i2c_pwr, ics.max17261.address, &self.br_gauge, &self.gauge));
        try host.attachI2cChannel(2, makeRiicDevice(ics.tmp1075.Tmp1075, .i2c_pwr, ics.tmp1075.address, &self.br_therm, &self.therm));
        try host.attachI2cChannel(2, makeRiicDevice(ics.tps651851.Tps651851, .i2c_pwr, ics.tps651851.address, &self.br_pmic, &self.pmic));

        // SCI0 (ESP32-C6 Wi-Fi AT) + SCI5 (FSC-BT1058 BT AT) + SPI1 (EPD bridge).
        try host.attachUart(ics.esp32_c6.sci_channel, .{
            .context = &self.wifi,
            .feedFn = ics.esp32_c6.Esp32C6.sciFeedThunk,
            .spi_only = false,
        });
        try host.attachUart(ics.fsc_bt1058.sci_channel, .{
            .context = &self.bt,
            .feedFn = ics.fsc_bt1058.FscBt1058.sciFeedThunk,
            .spi_only = false,
        });
        try host.attachSpi(1, .{
            .context = self,
            .exchangeFn = epdSpiExchangeThunk,
        });

        // Attach real SDHI1 host card, CEU optical FrameSource, SSIE1 TX/RX audio, and ADC_B moisture.
        self.syncSdhiPresence();
        host.attachCameraSource(self.ceuFrameSource()) catch {};
        host.attachAudioTap(1, .{
            .context = &self.dac,
            .sample = ics.es9039q2m.Es9039q2m.ssieTapThunk,
        }) catch {};
        host.attachAudioRx(1, .{
            .context = &self.adc,
            .nextFn = ics.tlv320adc5120.Tlv320adc5120.ssieRxThunk,
        }) catch {};
        self.syncMoistureAdc();

        host.observeGpio(self, onGpioChanged);
        self.syncInputsToGpio(host.pins);
        return self;
    }

    fn unmount(instance: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        if (self.ceu_frame_buf) |buf| {
            self.allocator.free(buf);
            self.ceu_frame_buf = null;
        }
        self.epd.deinit(allocator);
        allocator.destroy(self);
    }

    fn tick(instance: *anyopaque, host: *cp.TickHost) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        self.now_ns = host.now_ns;
        self.gpio_ref = host.pins;
        if (host.adc != null) self.adc_ref = host.adc;
        self.pin_edges_ref = host.pin_edges;
        if (host.sdhi != null) self.sdhi_ref = host.sdhi;
        if (host.host_card != null) self.host_card_ref = host.host_card;

        self.pwr_ctl.tick(host.now_ns);
        self.pmic.tick(host.now_ns);
        self.gauge.tick(host.delta_ns);
        self.als.tick(host.now_ns);
        self.buttons.tick(host.now_ns);
        self.sd.tick(host.now_ns);
        self.syncSdhiPresence();
        self.pd_a.tick(host.now_ns);
        self.pd_b.tick(host.now_ns);

        // Live GPT10 PWM -> TPS61165 dual boost -> ED060KHE frontlight sync.
        if (host.readPwm(10)) |pwm| {
            if (pwm.running and pwm.period > 0) {
                self.manual_frontlight_override = false;
                self.fl_drv.syncFromPwm(
                    true,
                    pwm.period,
                    pwm.duty_a_permille,
                    pwm.duty_b_permille,
                    ics.tps61165.default_gpt_pclk_hz,
                );
                self.epd.frontlight.set(self.fl_drv.cool_permille, self.fl_drv.warm_permille);
            } else if (!self.manual_frontlight_override and self.fl_drv.pwm_running) {
                self.fl_drv.syncFromPwm(false, pwm.period, 0, 0, ics.tps61165.default_gpt_pclk_hz);
                self.epd.frontlight.set(0, 0);
            }
        } else |_| {}

        // Re-evaluate SDHI1 presence after U103 SD_READY ramp ticks complete.
        self.syncSdhiPresence();

        // Live SDHI1 block counters -> VirtualSdCard telemetry & dirty tracking.
        if (host.sdhiStats()) |st| {
            self.sd.syncFromSdhiTotals(st.reads, st.writes);
        } else |_| {}

        // Live SSIE1 TX drop counter -> ES9039Q2M underrun counter.
        if (host.ssieStats(1)) |ss| {
            if (ss.dropped > self.dac.underrun_count) {
                self.dac.setUnderrunCount(ss.dropped);
            }
        } else |_| {}

        // Live passive jack moisture voltages -> ADC_B AN003 (3.5mm) & AN007 (4.4mm).
        self.syncMoistureAdc();

        self.syncInputsToGpio(host.pins);
    }

    fn displaySnapshot(instance: *anyopaque) cp.DisplaySnapshot {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        return .{
            .width = epd_ed060khe.width,
            .height = epd_ed060khe.height,
            .gray_levels = epd_ed060khe.gray_levels,
            .refreshes = self.epd.refresh_count,
            .dirty = .{
                .x = self.epd.last_dirty.x,
                .y = self.epd.last_dirty.y,
                .width = self.epd.last_dirty.w,
                .height = self.epd.last_dirty.h,
            },
            .frontlight = .{
                .cool_level = self.epd.frontlight.cool_permille,
                .warm_level = self.epd.frontlight.warm_permille,
                .max_level = 1000,
                .enabled = self.epd.frontlight.enabled(),
            },
        };
    }

    fn copyFrame(instance: *anyopaque, dst: []u8) usize {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        return self.epd.copyVisibleFrame(dst);
    }

    fn injectTouch(instance: *anyopaque, point: cp.TouchPoint) bool {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        if (point.x >= epd_ed060khe.width or point.y >= epd_ed060khe.height) return false;
        const active = switch (point.action) {
            .down, .move => true,
            .up, .cancel => false,
        };
        const ok = self.touch.injectTouch(point.id, point.x, point.y, point.pressure, active);
        if (self.gpio_ref) |g| self.syncInputsToGpio(g);
        return ok;
    }

    fn audioSnapshot(instance: *anyopaque) cp.AudioSnapshot {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        const dac_t = self.dac.telemetry();
        const mode = self.amp.effectiveAmpMode();
        return .{
            .sample_rate_hz = dac_t.sample_rate_hz,
            .bit_depth = dac_t.bit_depth,
            .volume_half_db = dac_t.volume_ch1_half_db,
            .muted = dac_t.all_muted or !self.amp.pins.audio_mute_relay_n,
            .route = self.amp.pins.audio_out_sel.label(),
            .amp_mode = mode.label(),
            .filter = dac_t.filter.label(),
            .relays_safe = self.amp.isSafe(),
        };
    }

    fn collectTelemetry(instance: *anyopaque, sink: *cp.TelemetrySink) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        board_controls.collectTelemetry(self, sink);
    }

    fn collectFaults(instance: *anyopaque, sink: *cp.FaultSink) void {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        board_controls.collectFaults(self, sink);
    }

    fn control(instance: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *EreaderState = @ptrCast(@alignCast(instance));
        return board_controls.control(self, cmd, arg, out_buf);
    }

    pub fn parseBoolArg(arg: []const u8) error{InvalidArg}!bool {
        return board_controls.parseBoolArg(arg);
    }
};

pub const vtable: cp.VTable = .{
    .mountFn = EreaderState.mount,
    .unmountFn = EreaderState.unmount,
    .tickFn = EreaderState.tick,
    .display = .{
        .snapshotFn = EreaderState.displaySnapshot,
        .copyFrameFn = EreaderState.copyFrame,
        .injectTouchFn = EreaderState.injectTouch,
    },
    .audio = .{
        .snapshotFn = EreaderState.audioSnapshot,
    },
    .telemetryFn = EreaderState.collectTelemetry,
    .faultReportFn = EreaderState.collectFaults,
    .controlFn = EreaderState.control,
};

pub const part_spec: CustomPart = .{
    .name = part_name,
    .aliases = &part_aliases,
    .label = "RA8P1 E-Reader & DAP (Rev 1.1)",
    .description = "Custom RA8P1 1072x1448 Carta 1300 EPD, ES9039Q2M/K404-K405 hybrid amp, SDHI1 FAT32, IMX708 CEU, and 2S USB-PD board",
    .base_mcu = "ra8p1",
    .panel_dims = .{
        .width = epd_ed060khe.width,
        .height = epd_ed060khe.height,
        .ppi = epd_ed060khe.ppi,
        .gray_levels = epd_ed060khe.gray_levels,
        .kind = .epd_gray4,
        .name = "ED060KHE Carta 1300",
    },
    .vtable = &vtable,
};

pub fn customPart() *const CustomPart {
    return &part_spec;
}

pub fn register(reg: *BoardRegistry) !void {
    try reg.register(&part_spec);
}

/// Find an I2C virtual IC on a specific RIIC channel (`0=I2C_SENS`, `1=IIC1_CAM`, `2=I2C_PWR`).
pub fn findI2cOnChannel(brd: *ra8.board.board.Board, channel: usize, addr: u7) ?*const riic.bus.Device {
    return brd.wire.controller.registryFor(channel).find(addr);
}

/// Find an I2C virtual IC across all three per-channel RIIC buses (`0..2`) or shared registry.
pub fn findI2cDevice(brd: *ra8.board.board.Board, addr: u7) ?*const riic.bus.Device {
    for (0..3) |ch| {
        if (brd.wire.controller.channel_devices[ch].find(addr)) |dev| return dev;
    }
    return brd.wire.controller.devices.find(addr);
}

pub fn driveGpioOutput(g: *gpio.Gpio, p: Pin, high: bool) void {
    const bit: u32 = @as(u32, 1) << p.pin;
    const addr = gpio.regAddress(p.port, gpio.pcntr1);
    const cur = g.readReg(addr, 4);
    var next = cur | bit;
    if (high) {
        next |= (bit << 16);
    } else {
        next &= ~(bit << 16);
    }
    g.applyWrite(addr, 4, next);
}

test "ereader part spec registers cleanly under canonical name and aliases" {
    var reg = BoardRegistry.init();
    try register(&reg);
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.contains("ereader"));
    try std.testing.expect(reg.contains("ereader-rev1"));
    try std.testing.expect(reg.contains("ra8-dap-ereader"));
    const spec = reg.find("ereader") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ra8p1", spec.base_mcu);
}

test "EreaderState.parseBoolArg strictly accepts 0/1/true/false and rejects garbage" {
    try std.testing.expect(try EreaderState.parseBoolArg("1"));
    try std.testing.expect(try EreaderState.parseBoolArg("true"));
    try std.testing.expect(!try EreaderState.parseBoolArg("0"));
    try std.testing.expect(!try EreaderState.parseBoolArg("false"));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg(""));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg("yes"));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg("2"));
    try std.testing.expectError(error.InvalidArg, EreaderState.parseBoolArg("TRUE"));
}

test "ereader virtual board pin table matches Rev 1.1 ECO relocations" {
    try std.testing.expectEqual(Pin{ .port = 10, .pin = 7 }, pins.epd_oeh);
    try std.testing.expectEqual(Pin{ .port = 1, .pin = 10 }, pins.epd_leh);
    try std.testing.expectEqual(Pin{ .port = 8, .pin = 5 }, pins.audio_therm_alert_n);
    try std.testing.expectEqual(Pin{ .port = 12, .pin = 13 }, pins.audio_adc_int_n);
    try std.testing.expectEqual(Pin{ .port = 8, .pin = 6 }, pins.usb_portb_hub_en);
}
