//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Typed GPIO, PWM, IRQ, and relay/power-enable signal definitions for the RA8P1
//! ereader board. Every entry references an exact pin in `pinmux.zig` (verified
//! at compile time by `validate.zig`).

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");
const mcu = @import("mcu.zig");
const pinmux = @import("pinmux.zig");

/// Toggle an already-configured output pin atomically via `PCNTR3` (`POSR`/`PORR`)
/// without touching `PCNTR1` (cross-core safe on shared RA8P1 ports 1/6/7/8).
pub fn writePinAtomic(mmio: hal_mmio.MmioBus, sig: Signal, high: bool) void {
    const bit: u32 = @as(u32, 1) << sig.port.pin;
    const val: u32 = if (high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(sig.port.bank), val);
}

/// Configure a pin as output with `PODR` programmed BEFORE `PDR=1` so active-low
/// outputs (`POWER_KILL_N`, `AUDIO_MUTE_RELAY_N`, `TP_XRES_N`, `BT_RESET_N`) never glitch LOW.
pub fn configureOutputSafe(mmio: hal_mmio.MmioBus, sig: Signal, initial_high: bool) void {
    const bit: u32 = @as(u32, 1) << sig.port.pin;
    const pcntr3_val: u32 = if (initial_high) bit else (bit << 16);
    mmio.write32(hal_mmio.port_io.pcntr3Addr(sig.port.bank), pcntr3_val);
    const pcntr1_addr = hal_mmio.port_io.port0_base +
        @as(usize, sig.port.bank) * hal_mmio.port_io.port_stride +
        hal_mmio.port_io.off_pcntr1;
    const cur = mmio.read32(pcntr1_addr);
    if ((cur & bit) == 0) {
        const podr_bit: u32 = bit << 16;
        const next = if (initial_high) (cur | bit | podr_bit) else ((cur | bit) & ~podr_bit);
        mmio.write32(pcntr1_addr, next);
    }
}

pub const Ball = mcu.Ball;
pub const PortId = mcu.PortId;

pub const ActiveLevel = enum(u1) {
    active_low = 0,
    active_high = 1,
};

pub const Signal = struct {
    name: []const u8,
    port: PortId,
    ball: Ball,
    active: ActiveLevel,
    irq_channel: ?u8 = null,

    pub fn tryPinmuxEntry(self: Signal) ?pinmux.PinMuxEntry {
        return pinmux.findBySignal(self.name);
    }

    pub fn pinmuxEntry(self: Signal) pinmux.PinMuxEntry {
        return pinmux.findBySignal(self.name) orelse .{
            .ball = self.ball,
            .port = self.port,
            .signal = self.name,
            .subsystem = .spare,
            .function = "GPIO",
            .direction = .input,
            .pull = .none,
            .drive = .low,
            .irq = if (self.irq_channel) |ch| .{ .channel = ch, .deep_standby_wake = false } else null,
            .io_domain = .v3v3_mcu,
            .external_domain = .v3v3,
        };
    }
};

pub const epd = struct {
    pub const d0: Signal = .{ .name = "EPD_D0", .port = PortId.init(0x9, 14), .ball = Ball.init('E', 5), .active = .active_high };
    pub const d1: Signal = .{ .name = "EPD_D1", .port = PortId.init(0x9, 15), .ball = Ball.init('A', 6), .active = .active_high };
    pub const d2: Signal = .{ .name = "EPD_D2", .port = PortId.init(0x9, 3), .ball = Ball.init('D', 9), .active = .active_high };
    pub const d3: Signal = .{ .name = "EPD_D3", .port = PortId.init(0x9, 2), .ball = Ball.init('E', 9), .active = .active_high };
    pub const d4: Signal = .{ .name = "EPD_D4", .port = PortId.init(0x9, 10), .ball = Ball.init('E', 11), .active = .active_high };
    pub const d5: Signal = .{ .name = "EPD_D5", .port = PortId.init(0x9, 11), .ball = Ball.init('C', 12), .active = .active_high };
    pub const d6: Signal = .{ .name = "EPD_D6", .port = PortId.init(0x9, 12), .ball = Ball.init('D', 12), .active = .active_high };
    pub const d7: Signal = .{ .name = "EPD_D7", .port = PortId.init(0x9, 13), .ball = Ball.init('E', 12), .active = .active_high };
    pub const sph: Signal = .{ .name = "EPD_SPH", .port = PortId.init(0x9, 4), .ball = Ball.init('A', 16), .active = .active_low };
    pub const ckh: Signal = .{ .name = "EPD_CKH", .port = PortId.init(0x5, 15), .ball = Ball.init('P', 15), .active = .active_high };
    pub const spv: Signal = .{ .name = "EPD_SPV", .port = PortId.init(0x5, 13), .ball = Ball.init('R', 13), .active = .active_low };
    pub const oeh: Signal = .{ .name = "EPD_OEH", .port = PortId.init(0xA, 7), .ball = Ball.init('G', 4), .active = .active_high };
    pub const oev: Signal = .{ .name = "EPD_OEV", .port = PortId.init(0x7, 15), .ball = Ball.init('T', 15), .active = .active_high };
    pub const xon: Signal = .{ .name = "EPD_XON", .port = PortId.init(0x7, 14), .ball = Ball.init('N', 14), .active = .active_low };
    pub const border: Signal = .{ .name = "EPD_BORDER", .port = PortId.init(0x7, 13), .ball = Ball.init('N', 16), .active = .active_high };
    pub const leh: Signal = .{ .name = "EPD_LEH", .port = PortId.init(0x1, 10), .ball = Ball.init('C', 8), .active = .active_high };
    pub const ckv: Signal = .{ .name = "EPD_CKV", .port = PortId.init(0x8, 15), .ball = Ball.init('T', 16), .active = .active_high };
    pub const wakeup: Signal = .{ .name = "EPD_WAKEUP", .port = PortId.init(0x9, 5), .ball = Ball.init('A', 14), .active = .active_high };
    pub const pwrup: Signal = .{ .name = "EPD_PWRUP", .port = PortId.init(0x9, 6), .ball = Ball.init('A', 13), .active = .active_high };
    pub const vcom_ctrl: Signal = .{ .name = "EPD_VCOM_CTRL", .port = PortId.init(0x9, 7), .ball = Ball.init('A', 15), .active = .active_high };
    pub const pwrgood: Signal = .{ .name = "EPD_PWRGOOD", .port = PortId.init(0x5, 0), .ball = Ball.init('U', 7), .active = .active_high };
    pub const int_n: Signal = .{ .name = "EPD_INT_N", .port = PortId.init(0x0, 1), .ball = Ball.init('T', 13), .active = .active_low, .irq_channel = 7 };

    pub const port9_data_and_sph_mask: u16 =
        (@as(u16, 1) << d0.port.pin) | (@as(u16, 1) << d1.port.pin) |
        (@as(u16, 1) << d2.port.pin) | (@as(u16, 1) << d3.port.pin) |
        (@as(u16, 1) << d4.port.pin) | (@as(u16, 1) << d5.port.pin) |
        (@as(u16, 1) << d6.port.pin) | (@as(u16, 1) << d7.port.pin) |
        (@as(u16, 1) << sph.port.pin);
};

pub const touch = struct {
    pub const pwr_en: Signal = .{ .name = "TP_PWR_EN", .port = PortId.init(0x5, 2), .ball = Ball.init('T', 7), .active = .active_high };
    pub const xres_n: Signal = .{ .name = "TP_XRES_N", .port = PortId.init(0x7, 3), .ball = Ball.init('G', 14), .active = .active_low };
    pub const int_n: Signal = .{ .name = "TP_INT_N", .port = PortId.init(0x0, 0), .ball = Ball.init('U', 13), .active = .active_low, .irq_channel = 6 };
};

pub const frontlight = struct {
    pub const cool_pwm: Signal = .{ .name = "FL_COOL_PWM", .port = PortId.init(0x8, 10), .ball = Ball.init('M', 9), .active = .active_high };
    pub const warm_pwm: Signal = .{ .name = "FL_WARM_PWM", .port = PortId.init(0x8, 11), .ball = Ball.init('N', 8), .active = .active_high };
};

pub const camera = struct {
    pub const pwr_en: Signal = .{ .name = "CAM_PWR_EN", .port = PortId.init(0x4, 15), .ball = Ball.init('R', 15), .active = .active_high };
    pub const flash_strobe: Signal = .{ .name = "FLASH_STROBE", .port = PortId.init(0x2, 6), .ball = Ball.init('B', 15), .active = .active_high };
    pub const shutter_n: Signal = .{ .name = "CAM_SHUTTER_N", .port = PortId.init(0x9, 9), .ball = Ball.init('B', 14), .active = .active_low, .irq_channel = 21 };
};

pub const audio = struct {
    pub const out_sel: Signal = .{ .name = "AUDIO_OUT_SEL", .port = PortId.init(0xC, 15), .ball = Ball.init('K', 1), .active = .active_high };
    pub const mute_relay_n: Signal = .{ .name = "AUDIO_MUTE_RELAY_N", .port = PortId.init(0x6, 0), .ball = Ball.init('P', 3), .active = .active_low };
    pub const dig_en: Signal = .{ .name = "AUDIO_DIG_EN", .port = PortId.init(0x7, 12), .ball = Ball.init('N', 13), .active = .active_high };
    pub const aux_en: Signal = .{ .name = "AUDIO_AUX_EN", .port = PortId.init(0x1, 7), .ball = Ball.init('N', 5), .active = .active_high };
    pub const aux_pg: Signal = .{ .name = "AUDIO_AUX_PG", .port = PortId.init(0xC, 14), .ball = Ball.init('F', 5), .active = .active_high };
    pub const desk_en: Signal = .{ .name = "AUDIO_DESK_EN", .port = PortId.init(0x8, 9), .ball = Ball.init('T', 5), .active = .active_high };
    pub const hp_rail_sel: Signal = .{ .name = "AUDIO_HP_RAIL_SEL", .port = PortId.init(0x8, 12), .ball = Ball.init('P', 8), .active = .active_high };
    pub const gain_sel: Signal = .{ .name = "AUDIO_GAIN_SEL", .port = PortId.init(0x6, 6), .ball = Ball.init('N', 3), .active = .active_high };
    pub const src_sel0: Signal = .{ .name = "AUDIO_SRC_SEL0", .port = PortId.init(0x3, 4), .ball = Ball.init('D', 10), .active = .active_high };
    pub const src_sel1: Signal = .{ .name = "AUDIO_SRC_SEL1", .port = PortId.init(0x3, 5), .ball = Ball.init('C', 10), .active = .active_high };
    pub const hp_jack_det_35_n: Signal = .{ .name = "HP_JACK_DET_35_N", .port = PortId.init(0x0, 9), .ball = Ball.init('P', 11), .active = .active_low, .irq_channel = 13 };
    pub const hp_jack_det_44_n: Signal = .{ .name = "HP_JACK_DET_44_N", .port = PortId.init(0x0, 10), .ball = Ball.init('P', 10), .active = .active_low, .irq_channel = 14 };
    pub const fault_n: Signal = .{ .name = "AUDIO_FAULT_N", .port = PortId.init(0x0, 8), .ball = Ball.init('U', 11), .active = .active_low, .irq_channel = 12 };
    pub const therm_alert_n: Signal = .{ .name = "AUDIO_THERM_ALERT_N", .port = PortId.init(0x8, 5), .ball = Ball.init('P', 12), .active = .active_low, .irq_channel = 30 };
    pub const adc_int_n: Signal = .{ .name = "AUDIO_ADC_INT_N", .port = PortId.init(0xC, 13), .ball = Ball.init('J', 5), .active = .active_low, .irq_channel = 1 };
    pub const jack35_moist_adc: Signal = .{ .name = "JACK35_MOIST_ADC", .port = PortId.init(0x0, 3), .ball = Ball.init('R', 12), .active = .active_high };
    pub const jack44_moist_adc: Signal = .{ .name = "JACK44_MOIST_ADC", .port = PortId.init(0x0, 7), .ball = Ball.init('T', 12), .active = .active_high };
    pub const xu_core_en: Signal = .{ .name = "XU_CORE_EN", .port = PortId.init(0xB, 0), .ball = Ball.init('E', 16), .active = .active_high };
    pub const xu_reset_n: Signal = .{ .name = "XU_RESET_N", .port = PortId.init(0x7, 10), .ball = Ball.init('M', 13), .active = .active_low };
    pub const xu_clk_sel: Signal = .{ .name = "XU_CLK_SEL", .port = PortId.init(0x7, 11), .ball = Ball.init('N', 15), .active = .active_high };
    pub const xu_int_n: Signal = .{ .name = "XU_INT_N", .port = PortId.init(0x0, 12), .ball = Ball.init('P', 9), .active = .active_low, .irq_channel = 15 };
    pub const bt_pwr_en: Signal = .{ .name = "BT_PWR_EN", .port = PortId.init(0xB, 7), .ball = Ball.init('D', 14), .active = .active_high };
    pub const bt_reset_n: Signal = .{ .name = "BT_RESET_N", .port = PortId.init(0xB, 4), .ball = Ball.init('D', 13), .active = .active_low };
    pub const bt_sys_ctrl: Signal = .{ .name = "BT_SYS_CTRL", .port = PortId.init(0xB, 1), .ball = Ball.init('D', 17), .active = .active_high };
};

pub const usb = struct {
    pub const hub_reset_n: Signal = .{ .name = "USB_HUB_RESET_N", .port = PortId.init(0xD, 7), .ball = Ball.init('E', 15), .active = .active_low };
    pub const hs_ovrcura: Signal = .{ .name = "USBHS_OVRCURA", .port = PortId.init(0xD, 6), .ball = Ball.init('C', 17), .active = .active_low };
    pub const vbus_det: Signal = .{ .name = "VBUS_DET", .port = PortId.init(0x4, 8), .ball = Ball.init('M', 15), .active = .active_high };
    pub const port_sel: Signal = .{ .name = "USB_PORT_SEL", .port = PortId.init(0xC, 10), .ball = Ball.init('M', 5), .active = .active_high };
    pub const otg_a_en: Signal = .{ .name = "USB_OTG_A_EN", .port = PortId.init(0xC, 9), .ball = Ball.init('L', 4), .active = .active_high };
    pub const otg_b_en: Signal = .{ .name = "USB_OTG_B_EN", .port = PortId.init(0xC, 8), .ball = Ball.init('M', 4), .active = .active_high };
    pub const otg_fault_n: Signal = .{ .name = "USB_OTG_FAULT_N", .port = PortId.init(0xC, 11), .ball = Ball.init('H', 5), .active = .active_low, .irq_channel = 3 };
    pub const portb_hub_en: Signal = .{ .name = "USB_PORTB_HUB_EN", .port = PortId.init(0x8, 6), .ball = Ball.init('T', 14), .active = .active_high };
};

pub const power = struct {
    pub const kill_n: Signal = .{ .name = "POWER_KILL_N", .port = PortId.init(0x2, 7), .ball = Ball.init('A', 17), .active = .active_low };
    pub const periph_5v_en: Signal = .{ .name = "PERIPH_5V_EN", .port = PortId.init(0x5, 1), .ball = Ball.init('R', 8), .active = .active_high };
    pub const pd_int_n: Signal = .{ .name = "PD_INT_N", .port = PortId.init(0x0, 2), .ball = Ball.init('U', 14), .active = .active_low, .irq_channel = 8 };
    pub const pd_b_int_n: Signal = .{ .name = "PD_B_INT_N", .port = PortId.init(0x3, 12), .ball = Ball.init('C', 13), .active = .active_low, .irq_channel = 22 };
    pub const pd_pwr_good: Signal = .{ .name = "PD_PWR_GOOD", .port = PortId.init(0x4, 11), .ball = Ball.init('M', 14), .active = .active_high };
    pub const pd_b_pwr_good: Signal = .{ .name = "PD_B_PWR_GOOD", .port = PortId.init(0xC, 5), .ball = Ball.init('L', 5), .active = .active_high };
    pub const wet_port_fault_n: Signal = .{ .name = "WET_PORT_FAULT_N", .port = PortId.init(0x0, 6), .ball = Ball.init('U', 12), .active = .active_low, .irq_channel = 11 };
    pub const wet_port_b_fault_n: Signal = .{ .name = "WET_PORT_B_FAULT_N", .port = PortId.init(0xC, 12), .ball = Ball.init('G', 5), .active = .active_low, .irq_channel = 2 };
    pub const chg_ce_n: Signal = .{ .name = "CHG_CE_N", .port = PortId.init(0x3, 8), .ball = Ball.init('C', 9), .active = .active_low };
    pub const chg_int_n: Signal = .{ .name = "CHG_INT_N", .port = PortId.init(0x0, 4), .ball = Ball.init('T', 11), .active = .active_low, .irq_channel = 9 };
    pub const chg_stat: Signal = .{ .name = "CHG_STAT", .port = PortId.init(0x4, 13), .ball = Ball.init('P', 14), .active = .active_low };
    pub const gauge_alert_n: Signal = .{ .name = "GAUGE_ALERT_N", .port = PortId.init(0x0, 5), .ball = Ball.init('R', 11), .active = .active_low, .irq_channel = 10 };
};

pub const microsd = struct {
    pub const cd_n: Signal = .{ .name = "SD_CD_N", .port = PortId.init(0x4, 6), .ball = Ball.init('F', 14), .active = .active_low, .irq_channel = 31 };
    pub const pwr_en: Signal = .{ .name = "SD_PWR_EN", .port = PortId.init(0x1, 6), .ball = Ball.init('N', 6), .active = .active_high };
    pub const io_req: Signal = .{ .name = "SD_IO_REQ", .port = PortId.init(0x4, 14), .ball = Ball.init('L', 13), .active = .active_high };
    pub const ready: Signal = .{ .name = "SD_READY", .port = PortId.init(0x4, 7), .ball = Ball.init('R', 17), .active = .active_high };
};

pub const radio = struct {
    pub const wifi_pwr_en: Signal = .{ .name = "WIFI_PWR_EN", .port = PortId.init(0x7, 7), .ball = Ball.init('F', 16), .active = .active_high };
    pub const reset_req_n: Signal = .{ .name = "RADIO_RESET_REQ_N", .port = PortId.init(0x7, 6), .ball = Ball.init('E', 17), .active = .active_low };
    pub const boot: Signal = .{ .name = "RADIO_BOOT", .port = PortId.init(0x6, 1), .ball = Ball.init('P', 4), .active = .active_low };
    pub const data_ready: Signal = .{ .name = "RADIO_DATA_READY", .port = PortId.init(0x7, 4), .ball = Ball.init('G', 13), .active = .active_high, .irq_channel = 26 };
    pub const handshake: Signal = .{ .name = "RADIO_HANDSHAKE", .port = PortId.init(0x7, 5), .ball = Ball.init('F', 17), .active = .active_high };
};

pub const buttons = struct {
    pub const power_button_n: Signal = .{ .name = "POWER_BUTTON_N", .port = PortId.init(0x3, 3), .ball = Ball.init('B', 6), .active = .active_low, .irq_channel = 29 };
    pub const page_prev_n: Signal = .{ .name = "PAGE_PREV_N", .port = PortId.init(0x3, 9), .ball = Ball.init('A', 12), .active = .active_low, .irq_channel = 25 };
    pub const page_next_n: Signal = .{ .name = "PAGE_NEXT_N", .port = PortId.init(0x3, 10), .ball = Ball.init('E', 10), .active = .active_low, .irq_channel = 24 };
    pub const vol_down_n: Signal = .{ .name = "VOL_DOWN_N", .port = PortId.init(0x3, 11), .ball = Ball.init('B', 12), .active = .active_low, .irq_channel = 23 };
    pub const vol_up_n: Signal = .{ .name = "VOL_UP_N", .port = PortId.init(0x3, 7), .ball = Ball.init('C', 11), .active = .active_low, .irq_channel = 27 };
    pub const cover_int_n: Signal = .{ .name = "COVER_INT_N", .port = PortId.init(0x4, 12), .ball = Ball.init('M', 12), .active = .active_low, .irq_channel = 20 };
    pub const sens_int1: Signal = .{ .name = "SENS_INT1", .port = PortId.init(0x3, 6), .ball = Ball.init('D', 11), .active = .active_high, .irq_channel = 28 };
    pub const als_int_n: Signal = .{ .name = "ALS_INT_N", .port = PortId.init(0x0, 11), .ball = Ball.init('N', 10), .active = .active_low, .irq_channel = 16 };
};

pub const nor = struct {
    pub const int_n: Signal = .{ .name = "NOR_INT_N", .port = PortId.init(0x1, 5), .ball = Ball.init('N', 7), .active = .active_low, .irq_channel = 0 };
};

/// Internal SD NAND (`U108`, `SCI7_C`).
/// KiCad schematic/netlist aliases: `PC03` (`L1`) = `INT_SD_MOSI` (`MOSI7_C`),
/// `PC04` (`L3`) = `INT_SD_MISO` (`MISO7_C`).
pub const internal_sd_nand = struct {
    pub const cs_n: Signal = .{ .name = "INT_SD_CS_N", .port = PortId.init(0xC, 0), .ball = Ball.init('M', 1), .active = .active_low };
    pub const sck: Signal = .{ .name = "INT_SD_SCK", .port = PortId.init(0xC, 2), .ball = Ball.init('L', 2), .active = .active_high };
    pub const copi: Signal = .{ .name = "INT_SD_COPI", .port = PortId.init(0xC, 3), .ball = Ball.init('L', 1), .active = .active_high };
    pub const cipo: Signal = .{ .name = "INT_SD_CIPO", .port = PortId.init(0xC, 4), .ball = Ball.init('L', 3), .active = .active_high };
};

pub const all_named_signals = [_]Signal{
    epd.d0,                 epd.d1,                 epd.d2,                 epd.d3,                 epd.d4,                   epd.d5,                 epd.d6,                 epd.d7,
    epd.sph,                epd.ckh,                epd.spv,                epd.oeh,                epd.oev,                  epd.xon,                epd.border,             epd.leh,
    epd.ckv,                epd.wakeup,             epd.pwrup,              epd.vcom_ctrl,          epd.pwrgood,              epd.int_n,              touch.pwr_en,           touch.xres_n,
    touch.int_n,            frontlight.cool_pwm,    frontlight.warm_pwm,    camera.pwr_en,          camera.flash_strobe,      camera.shutter_n,       audio.out_sel,          audio.mute_relay_n,
    audio.dig_en,           audio.aux_en,           audio.aux_pg,           audio.desk_en,          audio.hp_rail_sel,        audio.gain_sel,         audio.src_sel0,         audio.src_sel1,
    audio.hp_jack_det_35_n, audio.hp_jack_det_44_n, audio.fault_n,          audio.therm_alert_n,    audio.adc_int_n,          audio.jack35_moist_adc, audio.jack44_moist_adc, audio.xu_core_en,
    audio.xu_reset_n,       audio.xu_clk_sel,       audio.xu_int_n,         audio.bt_pwr_en,        audio.bt_reset_n,         audio.bt_sys_ctrl,      usb.hub_reset_n,        usb.hs_ovrcura,
    usb.vbus_det,           usb.port_sel,           usb.otg_a_en,           usb.otg_b_en,           usb.otg_fault_n,          power.kill_n,           power.periph_5v_en,     power.pd_int_n,
    power.pd_b_int_n,       power.pd_pwr_good,      power.pd_b_pwr_good,    power.wet_port_fault_n, power.wet_port_b_fault_n, power.chg_ce_n,         power.chg_int_n,        power.chg_stat,
    power.gauge_alert_n,    microsd.cd_n,           microsd.pwr_en,         microsd.io_req,         microsd.ready,            radio.wifi_pwr_en,      radio.reset_req_n,      radio.boot,
    radio.data_ready,       radio.handshake,        buttons.power_button_n, buttons.page_prev_n,    buttons.page_next_n,      buttons.vol_down_n,     buttons.vol_up_n,       buttons.cover_int_n,
    usb.portb_hub_en,       buttons.sens_int1,      buttons.als_int_n,      nor.int_n,              internal_sd_nand.cs_n,    internal_sd_nand.sck,   internal_sd_nand.copi,  internal_sd_nand.cipo,
};

test "EPD D0..D7 and SPH share Port 9 for atomic DMAC PCNTR3 updates" {
    const port9_signals = [_]Signal{
        epd.d0, epd.d1, epd.d2, epd.d3, epd.d4, epd.d5, epd.d6, epd.d7, epd.sph,
    };
    for (port9_signals) |sig| {
        try std.testing.expectEqual(@as(u4, 0x9), sig.port.bank);
    }
    try std.testing.expectEqual(@as(u5, 9), @popCount(epd.port9_data_and_sph_mask));
}

test "Signal.pinmuxEntry resolves canonical signals and falls back safely for synthetic signals" {
    const pwr = buttons.power_button_n.pinmuxEntry();
    try std.testing.expectEqualStrings("POWER_BUTTON_N", pwr.signal);
    try std.testing.expect(buttons.power_button_n.tryPinmuxEntry() != null);

    const synth: Signal = .{
        .name = "SYNTH_UNMAPPED_PIN",
        .port = PortId.init(0x2, 4),
        .ball = Ball.init('B', 4),
        .active = .active_high,
        .irq_channel = 7,
    };
    try std.testing.expectEqual(@as(?pinmux.PinMuxEntry, null), synth.tryPinmuxEntry());
    const fb = synth.pinmuxEntry();
    try std.testing.expectEqualStrings("SYNTH_UNMAPPED_PIN", fb.signal);
    try std.testing.expect(fb.port.eql(synth.port));
    try std.testing.expect(fb.ball.eql(synth.ball));
    const fb_irq = fb.irq orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u8, 7), fb_irq.channel);
}

test "GPIO signals match pinmux ports, balls, and IRQ channels" {
    try std.testing.expect(epd.oeh.port.eql(PortId.init(0xA, 7)));
    try std.testing.expect(epd.leh.port.eql(PortId.init(0x1, 10)));
    try std.testing.expect(audio.therm_alert_n.port.eql(PortId.init(0x8, 5)));
    try std.testing.expectEqual(@as(?u8, 30), audio.therm_alert_n.irq_channel);
    try std.testing.expect(audio.adc_int_n.port.eql(PortId.init(0xC, 13)));
    try std.testing.expectEqual(@as(?u8, 1), audio.adc_int_n.irq_channel);
    try std.testing.expect(usb.portb_hub_en.port.eql(PortId.init(0x8, 6)));
    try std.testing.expect(internal_sd_nand.cs_n.port.eql(PortId.init(0xC, 0)));
    try std.testing.expect(internal_sd_nand.sck.port.eql(PortId.init(0xC, 2)));
    try std.testing.expect(internal_sd_nand.copi.port.eql(PortId.init(0xC, 3)));
    try std.testing.expect(internal_sd_nand.cipo.port.eql(PortId.init(0xC, 4)));

    // Cross-core GPIO safety: configureOutputSafe sets PODR via PCNTR3 before PDR,
    // and writePinAtomic never touches PCNTR1.
    const MockGpioMmio = struct {
        pcntr1: u32 = 0,
        pcntr1_writes: usize = 0,
        pcntr3_writes: usize = 0,
        saw_podr_before_pdr: bool = false,
        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, _: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            return s.pcntr1;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = (addr - hal_mmio.port_io.port0_base) % hal_mmio.port_io.port_stride;
            if (off == hal_mmio.port_io.off_pcntr3) {
                s.pcntr3_writes += 1;
                s.pcntr1 |= (val & 0xFFFF) << 16;
                s.pcntr1 &= ~((val >> 16) << 16);
            } else if (off == hal_mmio.port_io.off_pcntr1) {
                s.pcntr1_writes += 1;
                const bit: u32 = @as(u32, 1) << power.kill_n.port.pin;
                if ((val & (bit << 16)) != 0 and s.pcntr3_writes > 0) s.saw_podr_before_pdr = true;
                s.pcntr1 = val;
            }
        }
        fn bar(_: *anyopaque) void {}
    };
    var gm: MockGpioMmio = .{};
    configureOutputSafe(gm.bus(), power.kill_n, true);
    try std.testing.expect(gm.saw_podr_before_pdr);
    try std.testing.expectEqual(@as(usize, 1), gm.pcntr1_writes);
    writePinAtomic(gm.bus(), power.kill_n, false);
    try std.testing.expectEqual(@as(usize, 1), gm.pcntr1_writes);
    try std.testing.expectEqual(@as(usize, 2), gm.pcntr3_writes);

    for ([_]Signal{
        epd.oeh,
        epd.leh,
        audio.therm_alert_n,
        audio.adc_int_n,
        usb.portb_hub_en,
        internal_sd_nand.cs_n,
        internal_sd_nand.sck,
        internal_sd_nand.copi,
        internal_sd_nand.cipo,
    }) |sig| {
        const entry = sig.tryPinmuxEntry() orelse return error.TestUnexpectedResult;
        try std.testing.expect(entry.port.eql(sig.port));
        try std.testing.expect(entry.ball.eql(sig.ball));
        if (sig.irq_channel) |ch| {
            try std.testing.expectEqual(ch, entry.irq.?.channel);
        }
    }
}
