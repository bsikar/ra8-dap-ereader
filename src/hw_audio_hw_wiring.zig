//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! CPU0 audio hardware controller coordinator wiring:
//! - TLV320ADC5120 mic preamp gain (`0x3D`/`0x42`), 80 Hz HPF (`0x6B`), strict TRRS `MICBIAS` gating (`0x75`),
//!   and `PC13` (`IRQ1`) CTIA inline button dispatch (`RA8FW-2337`, `RA8FW-2341`)
//! - `UsbCrossbarManager` + `UsbHostUacMic` OTG overcurrent (`RA8FW-2327`, `RA8FW-2342`)
//! - `WetJackMonitor` (`AN003`/`AN007`) + `AudioFaultRecovery` (`RA8FW-2317`, `RA8FW-2333`)
//! - `Bq25798ThermalThrottle` (`ICHG` thermal + Quiet Mic / Call Mode, `RA8FW-2320`)
//! - `XU316` digital sidetone + UAC2 profile I2C `0x42` (`RA8FW-2339`, `RA8FW-2340`)
//! - `SleepTimer` (including `end_of_track` + 30 s fade) and `AbLoopState` (`RA8FW-2372`).

const std = @import("std");
const board = @import("board");

pub const tlv320_i2c_addr: u7 = 0x4E;
pub const tlv320_reg_sleep_cfg: u8 = 0x02;
pub const tlv320_reg_ch1_cfg1: u8 = 0x3D; // CH1 gain (bits 7:2 = 0..42 dB, 1 dB/step)
pub const tlv320_reg_ch2_cfg1: u8 = 0x42; // CH2 gain (bits 7:2 = 0..42 dB, 1 dB/step)
pub const tlv320_reg_dsp_cfg0: u8 = 0x6B; // bits 1:0 = HPF_SEL (00=custom/off, 01=0.00025*fs, 10=0.002*fs ~80Hz@48k)
pub const tlv320_reg_in_ch_en: u8 = 0x73;
pub const tlv320_reg_asi_out_ch_en: u8 = 0x74;
pub const tlv320_reg_pwr_cfg: u8 = 0x75; // bit 7=MICBIAS_PDZ, bit 6=ADC_PDZ, bit 5=PLL_PDZ

pub const MicConfigWriteSummary = struct {
    gain_reg_val: u8 = 0,
    dsp_cfg0_val: u8 = 0,
    pwr_cfg_val: u8 = 0,
    micbias_enabled: bool = false,
    writes_ok: bool = false,
};

/// Encode TLV320ADC5120 `CH1_CFG1`/`CH2_CFG1` gain register (`0..42 dB` in bits 7:2).
pub fn encodeTlv320GainReg(gain_db: u8) u8 {
    const clamped: u8 = @min(gain_db, 42);
    return clamped << 2;
}

/// Encode TLV320ADC5120 `DSP_CFG0` (`0x6B`): sets `HPF_SEL = 0b10` (~80 Hz at 48 kHz) when enabled.
pub fn encodeTlv320DspCfg0(hpf_80hz: bool) u8 {
    return if (hpf_80hz) 0x02 else 0x00;
}

/// Encode TLV320ADC5120 `PWR_CFG` (`0x75`): gates `MICBIAS_PDZ` (bit 7) strictly when
/// TRRS inline mic is selected so 3-pole TRS plugs never short `MICBIAS` (`RA8FW-2341`).
pub fn encodeTlv320PwrCfg(trrs_inline_selected: bool) u8 {
    return if (trrs_inline_selected) 0xE0 else 0x60;
}

/// Write live mic preamp gain, 80 Hz HPF, channel mute, and gated `MICBIAS` to
/// `TLV320ADC5120` @ I2C `0x4E` (`RA8FW-2337`, `RA8FW-2341`).
pub fn applyMicConfig(
    mmio: board.hal_mmio.MmioBus,
    trrs_inline_selected: bool,
    gain_db: u8,
    hpf_80hz: bool,
    muted: bool,
) MicConfigWriteSummary {
    const gain_val = encodeTlv320GainReg(gain_db);
    const dsp_val = encodeTlv320DspCfg0(hpf_80hz);
    const pwr_val = encodeTlv320PwrCfg(trrs_inline_selected);
    const ch_en: u8 = if (muted) 0x00 else if (trrs_inline_selected) 0x40 else 0x80;

    var out: MicConfigWriteSummary = .{
        .gain_reg_val = gain_val,
        .dsp_cfg0_val = dsp_val,
        .pwr_cfg_val = pwr_val,
        .micbias_enabled = trrs_inline_selected,
        .writes_ok = false,
    };

    var bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return out;
    const lock = board.ipc_layout.riic0LockPtr();
    if (!lock.tryAcquireCpu0(mmio, 32)) return out;
    defer lock.releaseCpu0(mmio);

    const regs = [_][2]u8{
        .{ tlv320_reg_sleep_cfg, 0x81 },
        .{ tlv320_reg_ch1_cfg1, gain_val },
        .{ tlv320_reg_ch2_cfg1, gain_val },
        .{ tlv320_reg_dsp_cfg0, dsp_val },
        .{ tlv320_reg_in_ch_en, ch_en },
        .{ tlv320_reg_asi_out_ch_en, ch_en },
        .{ tlv320_reg_pwr_cfg, pwr_val },
    };
    for (regs) |pair| {
        bus.write(tlv320_i2c_addr, &pair) catch return out;
    }
    out.writes_ok = true;
    return out;
}

/// Write `XU316` digital sidetone and UAC2 profile over I2C `0x42` (`RA8FW-2339`, `RA8FW-2340`).
pub fn applyXu316Controls(
    mmio: board.hal_mmio.MmioBus,
    sidetone: board.xu316_driver.SidetoneLevel,
    uac2_profile: board.xu316_driver.Uac2Profile,
) bool {
    var drv = board.xu316_driver.Xu316Driver.fromMmio(&mmio, false);
    drv.setSidetone(sidetone, true, true) catch return false;
    drv.setUac2Profile(uac2_profile) catch return false;
    return true;
}

pub const CtiaIrqPoller = struct {
    prev_asserted: bool = false,
    press_start_ms: u64 = 0,
    press_events: u32 = 0,

    pub const CtiaEvent = enum(u8) { none, short_press, long_press };

    /// Poll `PC13` (`AUDIO_ADC_INT_N`, `IRQ1`) active-low inline CTIA button line.
    pub fn poll(self: *CtiaIrqPoller, mmio: board.hal_mmio.MmioBus, now_ms: u64) CtiaEvent {
        const asserted = !board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.adc_int_n).readHigh();
        return self.step(asserted, now_ms);
    }

    pub fn step(self: *CtiaIrqPoller, asserted: bool, now_ms: u64) CtiaEvent {
        if (asserted and !self.prev_asserted) {
            self.prev_asserted = true;
            self.press_start_ms = now_ms;
            return .none;
        }
        if (!asserted and self.prev_asserted) {
            self.prev_asserted = false;
            self.press_events +|= 1;
            const held = now_ms -| self.press_start_ms;
            return if (held >= 600) .long_press else .short_press;
        }
        return .none;
    }
};

pub const AudioHwController = struct {
    crossbar: board.usb_crossbar.UsbCrossbarManager = .{},
    usb_host_mic: board.usb_crossbar.UsbHostUacMic = .{},
    wet_jack: board.audio_fault_recovery.WetJackMonitor = .{},
    fault_recovery: board.audio_fault_recovery.AudioFaultRecovery = .{},
    charger_throttle: board.audio_fault_recovery.Bq25798ThermalThrottle = .{},
    ctia_irq: CtiaIrqPoller = .{},
    quiet_mic_mode: bool = true,
    last_mic_gain_db: u8 = 0xFF,
    last_mic_hpf: bool = true,
    last_mic_trrs: bool = false,
    last_mic_muted: bool = false,
    last_sidetone: board.xu316_driver.SidetoneLevel = .off,
    last_uac2_profile: board.xu316_driver.Uac2Profile = .call_gaming_duplex,
    xu316_synced: bool = false,

    pub fn init() AudioHwController {
        return .{};
    }

    pub fn syncMicIfChanged(
        self: *AudioHwController,
        mmio: board.hal_mmio.MmioBus,
        trrs_inline_selected: bool,
        gain_db: u8,
        hpf_80hz: bool,
        muted: bool,
    ) bool {
        if (self.last_mic_gain_db == gain_db and
            self.last_mic_hpf == hpf_80hz and
            self.last_mic_trrs == trrs_inline_selected and
            self.last_mic_muted == muted)
        {
            return false;
        }
        _ = applyMicConfig(mmio, trrs_inline_selected, gain_db, hpf_80hz, muted);
        self.last_mic_gain_db = gain_db;
        self.last_mic_hpf = hpf_80hz;
        self.last_mic_trrs = trrs_inline_selected;
        self.last_mic_muted = muted;
        return true;
    }

    pub fn syncXu316IfChanged(
        self: *AudioHwController,
        mmio: board.hal_mmio.MmioBus,
        sidetone: board.xu316_driver.SidetoneLevel,
        uac2_profile: board.xu316_driver.Uac2Profile,
    ) bool {
        if (self.xu316_synced and self.last_sidetone == sidetone and self.last_uac2_profile == uac2_profile) {
            return false;
        }
        _ = applyXu316Controls(mmio, sidetone, uac2_profile);
        self.last_sidetone = sidetone;
        self.last_uac2_profile = uac2_profile;
        self.xu316_synced = true;
        return true;
    }

    pub fn serviceChargerThermal(
        self: *AudioHwController,
        mmio: board.hal_mmio.MmioBus,
        desktop_hv_active: bool,
        board_temp_dc: i16,
        battery_temp_dc: i16,
        soc_pct: u8,
        mic_or_call_active: bool,
    ) board.audio_fault_recovery.Bq25798ThermalThrottle.PolicyDecision {
        return self.charger_throttle.apply(mmio, .{
            .desktop_hv_active = desktop_hv_active,
            .board_temp_dc = board_temp_dc,
            .battery_temp_dc = battery_temp_dc,
            .soc_pct = soc_pct,
            .mic_or_call_active = mic_or_call_active,
            .quiet_mic_mode = self.quiet_mic_mode,
        });
    }
};

test "TLV320ADC5120 encoding gates MICBIAS strictly on TRRS and sets 80 Hz HPF + gain" {
    try std.testing.expectEqual(@as(u8, 0x60), encodeTlv320PwrCfg(false)); // TRS/MEMS: MICBIAS off
    try std.testing.expectEqual(@as(u8, 0xE0), encodeTlv320PwrCfg(true)); // TRRS inline: MICBIAS on
    try std.testing.expectEqual(@as(u8, 0x02), encodeTlv320DspCfg0(true)); // 80 Hz HPF
    try std.testing.expectEqual(@as(u8, 0x00), encodeTlv320DspCfg0(false));
    try std.testing.expectEqual(@as(u8, 18 << 2), encodeTlv320GainReg(18));
    try std.testing.expectEqual(@as(u8, 42 << 2), encodeTlv320GainReg(99));
}

test "CtiaIrqPoller classifies short and long presses on PC13 IRQ1" {
    var p: CtiaIrqPoller = .{};
    try std.testing.expectEqual(CtiaIrqPoller.CtiaEvent.none, p.step(true, 100));
    try std.testing.expectEqual(CtiaIrqPoller.CtiaEvent.short_press, p.step(false, 250));
    try std.testing.expectEqual(CtiaIrqPoller.CtiaEvent.none, p.step(true, 500));
    try std.testing.expectEqual(CtiaIrqPoller.CtiaEvent.long_press, p.step(false, 1200));
    try std.testing.expectEqual(@as(u32, 2), p.press_events);
}
