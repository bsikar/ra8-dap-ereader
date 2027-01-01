//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig board support package (`src/board/`) for the Renesas RA8P1
//! (`R7KA8P1KFLCAC#UC0`, BGA289 12x12 mm) ereader & DAP hardware.
//! Derived 100% read-only from `bsikar/ra8-hardware` (`specs/*.json`).

pub const ra8_target_model = @import("ra8_target_model");
pub const mcu = @import("mcu.zig");
pub const dedicated = @import("dedicated.zig");
pub const pinmux = @import("pinmux.zig");
pub const clocks = @import("clocks.zig");
pub const memory_map = @import("memory_map.zig");
pub const i2c = @import("i2c.zig");
pub const gpio = @import("gpio.zig");
pub const power = @import("power.zig");
pub const tbds = @import("tbds.zig");
pub const telemetry = @import("telemetry.zig");
pub const validate = @import("validate.zig");
pub const ipc_layout = @import("ipc_layout.zig");
pub const ipc_transport = @import("ipc_transport.zig");
pub const linker_contract = @import("linker_contract.zig");
pub const linker_scripts = @import("linker_scripts.zig");
pub const hal_mmio = @import("hal_mmio.zig");
pub const startup = @import("startup.zig");
pub const clock_tree_hw = @import("clock_tree_hw.zig");
pub const sdram_ospi_init = @import("sdram_ospi_init.zig");
pub const power_modes = @import("power_modes.zig");
pub const dma_channels = @import("dma_channels.zig");
pub const bsp_bindings = @import("bsp_bindings.zig");
pub const board_selftest = @import("board_selftest.zig");
pub const bringup = @import("bringup.zig");
pub const board_init = @import("board_init.zig");
pub const deep_hardening = @import("deep_hardening.zig");
pub const sdhi_mmio = @import("sdhi_mmio.zig");
pub const device_state = @import("device_state.zig");
pub const sd_storage = @import("sd_storage.zig");
pub const wav_parser = @import("wav_parser.zig");
pub const wifi_c6_driver = @import("wifi_c6_driver.zig");
pub const bt_fsc_driver = @import("bt_fsc_driver.zig");
pub const camera_ceu_driver = @import("camera_ceu_driver.zig");
pub const camera_mipi_vin = @import("camera_mipi_vin.zig");
pub const cam_color_jpeg = @import("cam_color_jpeg.zig");
pub const epd_port9_driver = @import("epd_port9_driver.zig");
pub const touch_gestures = @import("touch_gestures.zig");
pub const button_ergonomics = @import("button_ergonomics.zig");
pub const sd_fileops = @import("sd_fileops.zig");
pub const app_installer = @import("app_installer.zig");
pub const power_governor = @import("power_governor.zig");
pub const flac_decoder = @import("flac_decoder.zig");
pub const wifi_http_client = @import("wifi_http_client.zig");
pub const frontlight_auto = @import("frontlight_auto.zig");
pub const orientation_mgr = @import("orientation_mgr.zig");
pub const audio_dsp_pro = @import("audio_dsp_pro.zig");
pub const dap_extras = @import("dap_extras.zig");
pub const aiff_cue_parser = @import("aiff_cue_parser.zig");
pub const mp3_tables = @import("mp3_tables.zig");
pub const mp3_synth = @import("mp3_synth.zig");
pub const mp3_decoder = @import("mp3_decoder.zig");
pub const rbook_format = @import("rbook_format.zig");
pub const sd_stream_io = @import("sd_stream_io.zig");
pub const xu316_driver = @import("xu316_driver.zig");
pub const usb_crossbar = @import("usb_crossbar.zig");
pub const audio_fault_recovery = @import("audio_fault_recovery.zig");
pub const autoeq_parser = @import("autoeq_parser.zig");
pub const dsd_decoder = @import("dsd_decoder.zig");
pub const m4a_decoder = @import("m4a_decoder.zig");
pub const ogg_opus_decoder = @import("ogg_opus_decoder.zig");
pub const m3u_parser = @import("m3u_parser.zig");
pub const cover_art_decoder = @import("cover_art_decoder.zig");
pub const audio_bookmarks = @import("audio_bookmarks.zig");
pub const rtc_clock = @import("rtc_clock.zig");
pub const usbhs_device = @import("usbhs_device.zig");
pub const ota_updater = @import("ota_updater.zig");

// Compile-time guarantee that every BSP table, IPC layout, partition contract,
// generated linker script, and DMA channel assignment is consistent on import.
comptime {
    @setEvalBranchQuota(250_000);
    validate.validateAll() catch |err| @compileError("ra8-dap-ereader BSP invariant failed: " ++ @errorName(err));
    ipc_layout.validateAll() catch |err| @compileError("ra8-dap-ereader IPC layout invariant failed: " ++ @errorName(err));
    linker_contract.validateAll() catch |err| @compileError("ra8-dap-ereader linker contract invariant failed: " ++ @errorName(err));
    linker_scripts.validateAll() catch |err| @compileError("ra8-dap-ereader linker script invariant failed: " ++ @errorName(err));
    dma_channels.validateAll() catch |err| @compileError("ra8-dap-ereader DMA channel invariant failed: " ++ @errorName(err));
}

test {
    _ = mcu;
    _ = dedicated;
    _ = pinmux;
    _ = clocks;
    _ = memory_map;
    _ = i2c;
    _ = gpio;
    _ = power;
    _ = tbds;
    _ = telemetry;
    _ = validate;
    _ = ipc_layout;
    _ = ipc_transport;
    _ = linker_contract;
    _ = linker_scripts;
    _ = hal_mmio;
    _ = startup;
    _ = clock_tree_hw;
    _ = sdram_ospi_init;
    _ = power_modes;
    _ = dma_channels;
    _ = bsp_bindings;
    _ = board_selftest;
    _ = bringup;
    _ = board_init;
    _ = deep_hardening;
    _ = sdhi_mmio;
    _ = device_state;
    _ = sd_storage;
    _ = wav_parser;
    _ = wifi_c6_driver;
    _ = bt_fsc_driver;
    _ = camera_ceu_driver;
    _ = camera_mipi_vin;
    _ = cam_color_jpeg;
    _ = epd_port9_driver;
    _ = touch_gestures;
    _ = button_ergonomics;
    _ = sd_fileops;
    _ = app_installer;
    _ = power_governor;
    _ = flac_decoder;
    _ = wifi_http_client;
    _ = frontlight_auto;
    _ = orientation_mgr;
    _ = audio_dsp_pro;
    _ = dap_extras;
    _ = aiff_cue_parser;
    _ = mp3_tables;
    _ = mp3_synth;
    _ = mp3_decoder;
    _ = rbook_format;
    _ = sd_stream_io;
    _ = xu316_driver;
    _ = usb_crossbar;
    _ = audio_fault_recovery;
    _ = autoeq_parser;
    _ = rtc_clock;
    _ = usbhs_device;
    _ = ota_updater;
}
