// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) primary OS and application entrypoint for `ra8-dap-ereader`.
//! Wires `board.board_init.initCpu0Board()`, all 12 reusable `ra8-firmware`
//! libraries (`fw_os`, `fw_os_audio`, `fw_os_security`, `fw_os_sync`,
//! `fw_os_diagnostics`, `fw_drv_{audio,display,power,camera,sensors,comms,rtc}`),
//! all 5 first-party apps (`launcher`, `reader`, `dap`, `camera`, `settings`),
//! RA8P1 SDRAM `1072x1448` gray4 framebuffer + SPI0 EPD flush bridge,
//! `TT21100` RIIC0 touch polling, and shared-SRAM `AudioClient` IPC.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board/root.zig");
const in_place_init = @import("in_place_init.zig");
pub const hw_services_mod = @import("hw_services.zig");

pub const firmware_name = "ra8-dap-ereader";
pub const firmware_version = build_options.firmware_version;
pub const full_stack_enabled = build_options.has_fw_libs;

pub const System = if (full_stack_enabled) FullSystem else MinimalSystem;

/// Emulator-only SPI1 RLE EPD transport bridge (`0x4035_C100`, `MSTPCRB[18]`),
/// paired with `parts/epd_spi_bridge.zig` so `zig build test-emu` stays 100% green.
/// Real Rev 1.1 silicon (`ED060KHE`) uses 8-bit parallel direct-drive via
/// `board.epd_port9_driver` (`PORT9.PCNTR3` `0x4040_0128` + `GPT13A` + `DMAC0 Ch 0`
/// + `GPIO_OUT` `P814`/`P514` `PMR=0`).
pub const use_emu_spi_display_bridge: bool = true;
pub const tp_pwr_settle_ms: u32 = 10;
pub const touch_release_timeout_ms: u64 = 400;
/// Rev 1.1 PCB uses non-inverting `U459` (`SN74LVC1G17DBVR`) on NC `J402` (`NBA1-24-001`),
/// making `HP_JACK_DET_44_N` (`P010`) active-HIGH (LOW empty, HIGH plugged).
/// Swapping `U459` to pin-compatible `SN74LVC1G14DBVR` (Rev 1.2) restores active-LOW parity.
pub const hp_jack_44_rev11_u459_active_high: bool = true;

const emu_spi1_base_addr: usize = 0x4035_C100;
const emu_spi1_off_spdr: usize = 0x00;
const emu_spi1_off_spcr: usize = 0x08;
const emu_spi1_spcr_spe: u32 = 0x0000_0001;

const epd_spi_cmd_begin: u8 = 0xF1;
const epd_spi_cmd_rle: u8 = 0xF2;
const epd_spi_cmd_lit: u8 = 0xF3;
const epd_spi_cmd_commit: u8 = 0xF4;

const riic_off_icmr3: usize = 0x04;
const riic_icmr3_ackbt: u8 = 1 << 3;
const riic_icmr3_ackwp: u8 = 1 << 4;
const riic_icmr3_wait: u8 = 1 << 6;
const riic_icsr2_rdrf: u8 = 1 << 5;
const riic_icsr2_err_stop_mask: u8 =
    board.hal_mmio.riic.icsr2_stop | board.hal_mmio.riic.icsr2_nackf | board.hal_mmio.riic.icsr2_al;

/// Decode 4.4mm balanced headphone jack insertion (`HP_JACK_DET_44_N`, `P010`),
/// accounting for Rev 1.1 `U459` (`SN74LVC1G17` non-inverting buffer -> active-HIGH)
/// vs Rev 1.2 (`SN74LVC1G14` inverting Schmitt -> active-LOW).
pub fn isHpJack44Inserted(pin_high: bool, rev11_u459_non_inverting: bool) bool {
    return if (rev11_u459_non_inverting) pin_high else !pin_high;
}

pub fn readHpJack44Inserted(mmio: board.hal_mmio.MmioBus, rev11_u459_non_inverting: bool) bool {
    const high = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.hp_jack_det_44_n).readHigh();
    return isHpJack44Inserted(high, rev11_u459_non_inverting);
}

/// Decode 3.5mm SE headphone jack insertion (`HP_JACK_DET_35_N`, `P009`, `U444` active-LOW).
pub fn isHpJack35Inserted(pin_high: bool) bool {
    return !pin_high;
}

/// Clamp raw touch coordinates to `ED060KHE` `1072x1448` bounds (`0..1071`, `0..1447`).
pub fn clampTouchCoord(x: u16, y: u16) struct { x: u16, y: u16 } {
    return .{
        .x = @min(x, board.epd_port9_driver.panel_width - 1),
        .y = @min(y, board.epd_port9_driver.panel_height - 1),
    };
}

const MinimalSystem = struct {
    pub fn init(self: *MinimalSystem) !void {
        _ = self;
    }

    pub fn deinit(_: *MinimalSystem) void {}
};

fn emuSpi1SendByte(mmio: board.hal_mmio.MmioBus, byte: u8) void {
    mmio.write32(emu_spi1_base_addr + emu_spi1_off_spdr, byte);
    _ = mmio.read32(emu_spi1_base_addr + emu_spi1_off_spdr);
}

/// Emulator-only SPI1 RLE transport bridge (`parts/epd_spi_bridge.zig`).
/// Real silicon uses `board.epd_port9_driver.EpdPort9Driver`.
fn streamGray4FrameOverEmuSpi1(mmio: board.hal_mmio.MmioBus, fb: []const u8, mode: u8) void {
    // Cancel RA8P1 module-stop for SPI1 (MSTPCRB bit 18) and read back to settle.
    const mstpcrb_addr: usize = 0x4020_3004;
    const spi1_mstp_bit: u32 = @as(u32, 1) << 18;
    mmio.write32(mstpcrb_addr, mmio.read32(mstpcrb_addr) & ~spi1_mstp_bit);
    _ = mmio.read32(mstpcrb_addr);
    mmio.barrier();
    mmio.write32(emu_spi1_base_addr + emu_spi1_off_spcr, emu_spi1_spcr_spe);
    emuSpi1SendByte(mmio, epd_spi_cmd_begin);

    var i: usize = 0;
    while (i < fb.len) {
        const first = fb[i];
        var run_len: usize = 1;
        while (i + run_len < fb.len and run_len < 256 and fb[i + run_len] == first) : (run_len += 1) {}
        if (run_len >= 3) {
            emuSpi1SendByte(mmio, epd_spi_cmd_rle);
            emuSpi1SendByte(mmio, @intCast(run_len - 1));
            emuSpi1SendByte(mmio, first);
            i += run_len;
            continue;
        }
        const lit_start = i;
        var lit_len: usize = 0;
        while (i + lit_len < fb.len and lit_len < 256) {
            if (i + lit_len + 2 < fb.len and fb[i + lit_len] == fb[i + lit_len + 1] and fb[i + lit_len] == fb[i + lit_len + 2]) break;
            lit_len += 1;
        }
        if (lit_len == 0) lit_len = 1;
        emuSpi1SendByte(mmio, epd_spi_cmd_lit);
        emuSpi1SendByte(mmio, @intCast(lit_len - 1));
        for (fb[lit_start .. lit_start + lit_len]) |b| emuSpi1SendByte(mmio, b);
        i += lit_len;
    }

    emuSpi1SendByte(mmio, epd_spi_cmd_commit);
    emuSpi1SendByte(mmio, mode);
    mmio.barrier();
}

fn riicWaitFlag(mmio: board.hal_mmio.MmioBus, base: usize, mask: u8, poll_limit: u32) bool {
    const riic = board.hal_mmio.riic;
    var i: u32 = 0;
    while (i < poll_limit) : (i += 1) {
        const sr = mmio.read8(base + riic.off_icsr2);
        if ((sr & (riic.icsr2_nackf | riic.icsr2_al)) != 0) return false;
        if ((sr & mask) != 0) return true;
    }
    return false;
}

fn riicSetIcmr3(mmio: board.hal_mmio.MmioBus, base: usize, set_mask: u8, clr_mask: u8) void {
    const next = (mmio.read8(base + riic_off_icmr3) & ~clr_mask) | set_mask;
    mmio.write8(base + riic_off_icmr3, next | riic_icmr3_ackwp);
    mmio.write8(base + riic_off_icmr3, next & ~riic_icmr3_ackwp);
}

fn riicAbortStop(mmio: board.hal_mmio.MmioBus, base: usize) usize {
    const riic = board.hal_mmio.riic;
    riicSetIcmr3(mmio, base, 0, riic_icmr3_wait | riic_icmr3_ackbt);
    mmio.write8(base + riic.off_icsr2, mmio.read8(base + riic.off_icsr2) & ~riic_icsr2_err_stop_mask);
    mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
    return 0;
}

/// Read a TT21100 HID touch report packet over RIIC0 (`0x24`) enforcing the
/// `HardwareRiicBus` `U304` `PCA9306` isolator guard (`TP_PWR_EN`) and the
/// Renesas HUM Ch 39.3.4 `ICSR2.RDRF` + `ICMR3.WAIT` / `ACKWP` / `ACKBT` NACK sequence.
pub fn readTt21100PacketRiic0(mmio: board.hal_mmio.MmioBus, out: []u8) usize {
    if (out.len < 7) return 0;
    const sens_bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return 0;
    sens_bus.checkAccessPolicy(board.i2c.addr.tt21100) catch return 0;
    const base = board.hal_mmio.riic.base(0) orelse return 0;
    const riic = board.hal_mmio.riic;
    if ((mmio.read8(base + riic.off_iccr2) & riic.iccr2_bbsy) != 0) return 0;

    mmio.write8(base + riic.off_icsr2, mmio.read8(base + riic.off_icsr2) & ~riic_icsr2_err_stop_mask);
    mmio.write8(base + riic.off_iccr2, riic.iccr2_st);
    if (!riicWaitFlag(mmio, base, riic.icsr2_tdre, 256)) return riicAbortStop(mmio, base);

    mmio.write8(base + riic.off_icdrt, (@as(u8, board.i2c.addr.tt21100) << 1) | 1);
    if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, 256)) return riicAbortStop(mmio, base);
    _ = mmio.read8(base + riic.off_icdrr); // HUM Ch 39.3.4 mandatory dummy read

    if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, 256)) return riicAbortStop(mmio, base);
    out[0] = mmio.read8(base + riic.off_icdrr);
    if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, 256)) return riicAbortStop(mmio, base);
    out[1] = mmio.read8(base + riic.off_icdrr);
    const pkt_len: usize = @as(usize, out[0]) | (@as(usize, out[1]) << 8);
    if (pkt_len < 7) {
        riicSetIcmr3(mmio, base, riic_icmr3_wait | riic_icmr3_ackbt, 0);
        _ = riicAbortStop(mmio, base);
        return 2;
    }

    const want: usize = @min(pkt_len, out.len);
    for (2..want) |idx| {
        if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, 256)) return riicAbortStop(mmio, base);
        switch (want - idx) {
            3 => riicSetIcmr3(mmio, base, riic_icmr3_wait, 0),
            2 => riicSetIcmr3(mmio, base, riic_icmr3_ackbt, 0),
            1 => {
                mmio.write8(base + riic.off_icsr2, mmio.read8(base + riic.off_icsr2) & ~riic_icsr2_err_stop_mask);
                mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
            },
            else => {},
        }
        out[idx] = mmio.read8(base + riic.off_icdrr);
    }
    riicSetIcmr3(mmio, base, 0, riic_icmr3_wait | riic_icmr3_ackbt);
    return want;
}

const FullSystem = struct {
    pub const fw_os = @import("fw_os");
    pub const fw_rpc = @import("fw_rpc");
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_os_security = @import("fw_os_security");
    pub const fw_os_sync = @import("fw_os_sync");
    pub const fw_os_diagnostics = @import("fw_os_diagnostics");
    pub const fw_drv_audio = @import("fw_drv_audio");
    pub const fw_drv_display = @import("fw_drv_display");
    pub const fw_drv_power = @import("fw_drv_power");
    pub const fw_drv_camera = @import("fw_drv_camera");
    pub const fw_drv_sensors = @import("fw_drv_sensors");
    pub const fw_drv_comms = @import("fw_drv_comms");
    pub const fw_drv_rtc = @import("fw_drv_rtc");

    pub const reader_mod = @import("apps/reader/root.zig");
    pub const dap_mod = @import("apps/dap/root.zig");
    pub const camera_mod = @import("apps/camera/root.zig");
    pub const settings_mod = @import("apps/settings/root.zig");
    pub const launcher_mod = @import("apps/launcher/root.zig");

    pub const linked_library_count: usize = 12;
    pub const fb_gray4_bytes: usize = (@as(usize, fw_os.DISPLAY_WIDTH) * @as(usize, fw_os.DISPLAY_HEIGHT)) / 2;

    comptime {
        // Cross-check BSP geometry, I2C addresses, IPC layout, and all 12 reusable libs.
        if (fw_os.DISPLAY_WIDTH != 1072 or fw_os.DISPLAY_HEIGHT != 1448)
            @compileError("fw_os display geometry mismatch with ED060KHE Carta 1300");
        if (fb_gray4_bytes > board.linker_contract.sdram_epd_fb_front.size)
            @compileError("1072x1448 gray4 framebuffer exceeds SDRAM_EPD_FB_FRONT");
        for (.{
            .{ fw_drv_display.tps651851.default_addr, 0x68 },
            .{ fw_drv_display.tt21100.default_addr, 0x24 },
            .{ fw_drv_display.tps61052.default_addr, 0x33 },
            .{ fw_drv_camera.imx708.i2c_addr, 0x1A },
            .{ fw_drv_camera.dw9807.i2c_addr, 0x0C },
            .{ fw_drv_power.bq25798.default_addr, 0x6B },
            .{ fw_drv_power.max17261.default_addr, 0x36 },
            .{ fw_drv_power.tmp1075.default_addr, 0x49 },
            .{ fw_drv_audio.es9039q2m.default_i2c_addr, 0x48 },
            .{ fw_drv_audio.tlv320adc5120.default_i2c_addr, 0x4E },
            .{ fw_drv_sensors.als.default_addr, 0x44 },
            .{ fw_drv_sensors.accel.default_addr, 0x18 },
            .{ fw_drv_sensors.tt21100.default_addr, 0x24 },
        }) |pair| {
            if (pair[0] != pair[1]) @compileError("BSP I2C address mismatch");
        }
        if (board.ipc_layout.seqlock_audio_snapshot.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("IPC seqlock_audio_snapshot window too small for SharedSnapshot");
        _ = .{
            fw_os_security.keystore.KeyStore,            fw_os_security.tls_pinning.TlsPinTable,
            fw_os_security.ota_verify.OtaStreamVerifier, fw_os_sync.sync_queue.SyncQueue(16),
            fw_os_sync.sync_journal.SyncJournal,         fw_os_diagnostics.flight_recorder.DefaultFlightRecorder,
            fw_os_diagnostics.suite.SuiteRunner,         fw_drv_comms.esp32_c6.Esp32C6,
            fw_drv_comms.http_client.HttpClient,         fw_drv_comms.fat32.Fat32Volume,
            fw_drv_rtc.rtc.Ra8Rtc,                       fw_drv_rtc.dst_engine.DstProfile,
            board.epd_port9_driver.EpdPort9Driver,
        };
    }

    const RpcTransportGlue = struct {
        fn ch(ctx: *anyopaque) *board.ipc_transport.SharedRpcChannel {
            return @ptrCast(@alignCast(ctx));
        }
        fn send(ctx: *anyopaque, bytes: []const u8) fw_rpc.Transport.Error!void {
            if (!ch(ctx).send(bytes)) return error.LinkFull;
        }
        fn receive(ctx: *anyopaque, into: []u8) fw_rpc.Transport.Error!usize {
            return ch(ctx).receive(into);
        }
        fn poll(ctx: *anyopaque) usize {
            return ch(ctx).poll();
        }
        const vtable: fw_rpc.Transport.VTable = .{ .send = send, .receive = receive, .poll = poll };
    };

    const AudioBackendGlue = struct {
        fn cl(ctx: *anyopaque) *fw_os_audio.AudioClient {
            return @ptrCast(@alignCast(ctx));
        }
        fn play(ctx: *anyopaque) fw_os.Error!void {
            _ = cl(ctx).play() catch return error.BackendFailed;
        }
        fn pause(ctx: *anyopaque) fw_os.Error!void {
            _ = cl(ctx).pause() catch return error.BackendFailed;
        }
        fn stop(ctx: *anyopaque) fw_os.Error!void {
            _ = cl(ctx).stop() catch return error.BackendFailed;
        }
        fn setVolumeHalfDb(ctx: *anyopaque, half_db: i16) fw_os.Error!void {
            _ = cl(ctx).setVolumeHalfDb(half_db) catch return error.BackendFailed;
        }
        fn setOutputRoute(ctx: *anyopaque, route: fw_os.OutputRoute) fw_os.Error!void {
            _ = cl(ctx).setOutputRoute(@fromBackingInt(@intCast(@backingInt(route)))) catch return error.BackendFailed;
        }
        fn setAmpMode(ctx: *anyopaque, mode: fw_os.AmpMode) fw_os.Error!void {
            _ = cl(ctx).setAmpMode(@fromBackingInt(@intCast(@backingInt(mode)))) catch return error.BackendFailed;
        }
        fn setEq(ctx: *anyopaque, preset: fw_os.EqPreset, bands: [10]i8) fw_os.Error!void {
            const p: fw_os_audio.EqPreset = @fromBackingInt(@intCast(@backingInt(preset)));
            _ = cl(ctx).setEq(p != .flat, p, bands) catch return error.BackendFailed;
        }
        fn pollStatus(ctx: *anyopaque, out: *fw_os.AudioStatus) bool {
            const c: *fw_os_audio.AudioClient = @ptrCast(@alignCast(ctx));
            var src: fw_os_audio.AudioStatus = undefined;
            if (!c.pollStatus(&src)) return false;
            out.state = @fromBackingInt(@intCast(@backingInt(src.state)));
            out.volume_half_db = src.volume_half_db;
            out.muted = src.muted;
            out.route = @fromBackingInt(@intCast(@backingInt(src.route)));
            out.amp_mode = @fromBackingInt(@intCast(@backingInt(src.amp_mode)));
            out.desktop_lockout_reason = @fromBackingInt(@intCast(@backingInt(src.desktop_lockout_reason)));
            out.eq_preset = @fromBackingInt(@intCast(@backingInt(src.eq_preset)));
            out.eq_bands_db = src.eq_bands_db;
            out.crossfeed_enabled = src.crossfeed_enabled;
            out.loudness_norm_enabled = src.loudness_norm_enabled;
            out.gapless_ready = src.gapless_ready;
            out.shuffle = src.shuffle;
            out.repeat = @fromBackingInt(@intCast(@backingInt(src.repeat)));
            out.position_ms = src.position_ms;
            out.duration_ms = src.duration_ms;
            out.sample_rate_hz = src.sample_rate_hz;
            out.bit_depth = src.bit_depth;
            out.setCodec(src.codec());
            out.setTitle(src.title());
            out.setArtist(src.artist());
            out.queue_index = src.queue_index;
            out.queue_len = src.queue_len;
            out.underrun_count = src.underrun_count;
            return true;
        }
        fn bind(client: *fw_os_audio.AudioClient) fw_os.AudioBackend {
            return .{ .ptr = @ptrCast(client), .play = play, .pause = pause, .stop = stop, .setVolumeHalfDb = setVolumeHalfDb, .setOutputRoute = setOutputRoute, .setAmpMode = setAmpMode, .setEq = setEq, .pollStatus = pollStatus };
        }
    };

    /// Emulator EPD transport bridge (`SPI1` -> `parts/epd_spi_bridge.zig`), gated by
    /// `use_emu_spi_display_bridge`. Real Rev 1.1 silicon (`ED060KHE`) drives Port 9 directly
    /// via `board.epd_port9_driver.EpdPort9Driver`.
    const SpiDisplaySinkGlue = struct {
        fn flush(ptr: *anyopaque, f: fw_os.FrameFlush) void {
            const self: *FullSystem = @ptrCast(@alignCast(ptr));
            const fb = self.runtime.compositor.framebuffer orelse return;
            const mmio = if (self.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
            if (comptime use_emu_spi_display_bridge) {
                streamGray4FrameOverEmuSpi1(mmio, fb, @backingInt(f.mode));
            }
            self.epd_flushes +|= 1;
        }
    };

    runtime: fw_os.Os,
    launcher_app: launcher_mod.os_adapter.Adapter(fw_os) = .{},
    reader_app: reader_mod.ReaderApp = reader_mod.ReaderApp.create(),
    dap_app: dap_mod.os_adapter.Adapter(fw_os) = .{},
    camera_app: camera_mod.os_adapter.Adapter(fw_os) = .{},
    settings_app: settings_mod.os_adapter.Adapter(fw_os) = .{},
    flight_recorder: fw_os_diagnostics.flight_recorder.DefaultFlightRecorder = .{},
    last_telemetry: board.telemetry.HardwareTelemetry = .{},
    hw_services: hw_services_mod.HwServices(
        fw_os,
        fw_drv_comms,
        settings_mod,
        camera_mod,
        dap_mod,
        launcher_mod,
        reader_mod,
    ) = .{},
    telemetry_seq: u32 = 0,
    board_handles: ?board.board_init.Cpu0BoardHandles = null,

    audio_rpc_channel: board.ipc_transport.SharedRpcChannel = undefined,
    audio_rpc_rx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    audio_rpc_tx_buf: [fw_os_audio.protocol.Env.max_frame]u8 = @splat(0),
    audio_client: fw_os_audio.AudioClient = undefined,
    audio_ipc_attached: bool = false,
    audio_ipc_greeted: bool = false,

    touch_down: bool = false,
    touch_last_active_ms: u64 = 0,
    touch_events_seen: u32 = 0,
    epd_flushes: u32 = 0,
    tick_count: u32 = 0,

    noinline fn initOsApps(dst: *fw_os.AppManager) void {
        dst.* = fw_os.AppManager.init(.{});
    }

    noinline fn initOsCompositor(dst: *fw_os.Compositor) void {
        dst.* = fw_os.Compositor.init(.{});
    }

    noinline fn initOsServices(dst: *fw_os.Services) void {
        dst.* = fw_os.Services.init(.{});
    }

    noinline fn initOsBus(dst: *fw_os.ServiceBus) void {
        dst.* = fw_os.ServiceBus.init();
    }

    fn onGlobalThemeChanged(raw: ?*anyopaque, dark_mode: bool) void {
        const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
        self.setGlobalDarkMode(dark_mode);
    }

    pub fn setGlobalDarkMode(self: *FullSystem, dark_mode: bool) void {
        self.runtime.compositor.setDarkMode(dark_mode);
        self.launcher_app.inner.setDarkMode(dark_mode);
        self.reader_app.setDarkMode(dark_mode);
        self.dap_app.inner.setDarkMode(dark_mode);
        self.camera_app.inner.setDarkMode(dark_mode);
        self.settings_app.inner.setDarkMode(dark_mode);
        self.runtime.compositor.force_full_refresh = true;
        self.runtime.compositor.dirty.markAll(.gc16);
    }

    pub noinline fn init(self: *FullSystem) !void {
        in_place_init.initDefaultsInPlace(FullSystem, self, &.{"runtime"});
        // Restore the 4 first-party Launcher app tiles and fw_os.Os strictly in-place
        // to stay well clear of CPU0's 32 KiB DTCM stack limit (MSPLIM).
        self.launcher_app.inner.reg.initWithFirstPartyInPlace();
        self.settings_app.inner.attachThemeHook(.{
            .ctx = @ptrCast(self),
            .set_dark_mode_fn = onGlobalThemeChanged,
        });
        self.launcher_app.inner.attachThemeHook(.{
            .ctx = @ptrCast(self),
            .set_dark_mode_fn = onGlobalThemeChanged,
        });
        initOsApps(&self.runtime.apps);
        initOsCompositor(&self.runtime.compositor);
        initOsServices(&self.runtime.services);
        initOsBus(&self.runtime.bus);
        _ = try self.runtime.registerApp(self.launcher_app.asApp());
        _ = try self.runtime.registerApp(self.reader_app.asApp());
        _ = try self.runtime.registerApp(self.dap_app.asApp());
        _ = try self.runtime.registerApp(self.camera_app.asApp());
        _ = try self.runtime.registerApp(self.settings_app.asApp());
        try self.runtime.launchApp("launcher");
        self.runtime.compositor.setMiniPlayerSuppressed(true);
        _ = self.flight_recorder.record(0, .system, .info, 0x0001, @intCast(linked_library_count), "cpu0_init");
    }

    pub noinline fn initHardware(self: *FullSystem, mmio: board.hal_mmio.MmioBus, cfg: board.board_init.Cpu0InitConfig) !void {
        self.board_handles = null;
        const handles = board.board_init.initCpu0Board(mmio, cfg) catch |err| {
            _ = self.flight_recorder.record(1, .system, .fault, 0x00F0, 0, "cpu0_hw_fail");
            return err;
        };
        self.board_handles = handles;
        const sev: fw_os_diagnostics.flight_recorder.Severity = if (handles.isReady() and !handles.isSafeMode())
            .info
        else
            .warn;
        _ = self.flight_recorder.record(1, .system, sev, 0x0002, @intCast(@backingInt(handles.boot_mode)), "cpu0_hw");
    }

    /// Attach an `fw_os_audio.AudioClient` over a shared-SRAM or loopback `SharedRpcChannel`.
    pub noinline fn attachAudioIpc(
        self: *FullSystem,
        channel: board.ipc_transport.SharedRpcChannel,
        snapshot_ro: ?*const fw_os_audio.SharedSnapshot,
    ) void {
        self.audio_rpc_channel = channel;
        const wire: fw_rpc.Transport = .{
            .ctx = @ptrCast(&self.audio_rpc_channel),
            .vtable = &RpcTransportGlue.vtable,
        };
        self.audio_client = fw_os_audio.AudioClient.init(
            wire,
            &self.audio_rpc_rx_buf,
            &self.audio_rpc_tx_buf,
            snapshot_ro,
        );
        self.audio_ipc_attached = true;
        self.audio_ipc_greeted = false;
        self.runtime.services.audio.backend = AudioBackendGlue.bind(&self.audio_client);
    }

    /// Attach freestanding SDRAM framebuffer (`0x6800_0000`) and SPI0 EPD flush sink.
    pub fn attachFreestandingDisplay(self: *FullSystem) void {
        const fb_ptr: [*]u8 = @ptrFromInt(board.linker_contract.sdram_epd_fb_front.base);
        const fb = fb_ptr[0..fb_gray4_bytes];
        @memset(fb, 0xFF);
        self.runtime.compositor.framebuffer = fb;
        self.runtime.compositor.pixel_format = .gray4_packed;
        self.runtime.compositor.display_sink = .{
            .ptr = @ptrCast(self),
            .flush = SpiDisplaySinkGlue.flush,
        };
        self.runtime.compositor.force_full_refresh = true;
        self.runtime.compositor.dirty.markAll(.gc16);
    }

    /// Power up `TT21100` (`TP_PWR_EN` `P502` -> `>= 10 ms` settle -> release `TP_XRES_N` `P703`).
    pub fn enableTouchHardwareWithDelay(
        self: *FullSystem,
        delay_ctx: ?*anyopaque,
        delay_ms_fn: ?*const fn (*anyopaque, u32) void,
    ) void {
        const mmio = if (self.board_handles) |h| h.mmio else return;
        var pwr = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.pwr_en);
        var xres = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.xres_n);
        xres.writeHigh(false); // Hold TT21100 in reset while VDD_TOUCH_1V8 ramps
        pwr.writeHigh(true);
        mmio.barrier();
        if (delay_ms_fn) |df| {
            df(delay_ctx orelse @ptrCast(self), tp_pwr_settle_ms);
        }
        xres.writeHigh(true);
        mmio.barrier();
    }

    pub fn enableTouchHardware(self: *FullSystem) void {
        self.enableTouchHardwareWithDelay(@ptrCast(&cpu0_clock), FreestandingClock.delayMs);
    }

    pub fn pollTouchHardwareAt(self: *FullSystem, uptime_ms: u64) bool {
        const mmio = if (self.board_handles) |h| h.mmio else return false;
        const int_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.int_n);
        if (int_pin.readHigh()) {
            // Auto-release sticky touch_down if an up/release report was missed.
            if (self.touch_down and uptime_ms -| self.touch_last_active_ms >= touch_release_timeout_ms) {
                self.touch_down = false;
            }
            return false;
        }

        var pkt: [27]u8 = @splat(0);
        const n = readTt21100PacketRiic0(mmio, &pkt);
        if (n == 2 and pkt[0] == 0 and pkt[1] == 0) {
            self.touch_down = false;
            return false;
        }
        if (n < 7 or pkt[2] != 0x01) return false;

        const count = pkt[6];
        if (count == 0) {
            self.touch_down = false;
            return false;
        }
        if (n < 17) return false;
        self.touch_last_active_ms = uptime_ms;
        const pt = clampTouchCoord(
            @as(u16, pkt[9]) | (@as(u16, pkt[10]) << 8),
            @as(u16, pkt[11]) | (@as(u16, pkt[12]) << 8),
        );
        if (!self.touch_down) {
            self.touch_down = true;
            self.touch_events_seen +|= 1;
            return self.runtime.pushTouch(.{ .action = .tap, .x = pt.x, .y = pt.y });
        }
        return false;
    }

    pub fn pollTouchHardware(self: *FullSystem) bool {
        return self.pollTouchHardwareAt(self.hw_services.last_uptime_ms);
    }

    /// Service `AudioClient` RPC handshake, user-driven DAP commands, and lock-free `SharedSnapshot` polling.
    pub fn serviceAudioIpc(self: *FullSystem, cpu1_ready: bool) void {
        if (!self.audio_ipc_attached or !cpu1_ready) return;

        if (!self.dap_app.inner.recorder.backend_attached) {
            self.dap_app.inner.recorder.attachBackend(true);
        }
        if (!self.audio_ipc_greeted) {
            self.audio_client.greet() catch return;
            self.audio_ipc_greeted = true;
        }

        _ = self.audio_client.poll() catch {};
        var st: fw_os_audio.AudioStatus = undefined;
        if (self.audio_client.pollStatus(&st)) {
            const Bridge = dap_mod.drivers.AudioBridge(fw_os_audio);
            const sd_streaming = self.hw_services.wav_streaming;
            const prev_play = self.dap_app.inner.playback;
            const prev_pos = self.dap_app.inner.position_ms;
            const prev_dur = self.dap_app.inner.duration_ms;
            Bridge.syncFromStatus(&self.dap_app.inner, st);
            if (sd_streaming and prev_play == .playing) {
                self.dap_app.inner.playback = .playing;
                self.dap_app.inner.position_ms = prev_pos;
                self.dap_app.inner.duration_ms = prev_dur;
            }
            const cur_track = self.dap_app.inner.currentTrack();
            self.launcher_app.inner.syncAudioStatus(.{
                .playing = (st.state == .playing) or (sd_streaming and prev_play == .playing),
                .title = if (cur_track) |tr| tr.title() else "",
                .artist = if (cur_track) |tr| tr.artist() else "",
                .route = switch (st.route) {
                    .se_3_5mm => .se_3_5mm,
                    .bal_4_4mm => .bal_4_4mm,
                    .bluetooth => .bluetooth,
                    .usb_dac => .usb_dac,
                },
                .desktop_amp_active = (st.amp_mode == .desktop),
            });
            _ = self.runtime.services.audio.poll();
        }

        if (builtin.os.tag == .freestanding) {
            const sig_mirror = dap_mod.AudioSignalMirrorBridge.readHardware(dap_mod.drivers.audio_signal_mirror_addr);
            _ = dap_mod.AudioSignalMirrorBridge.syncFromMirror(&self.dap_app.inner, sig_mirror, 16);
        }

        if (self.audio_client.isReady() and self.dap_app.inner.last_command.kind != .none) {
            const Bridge = dap_mod.drivers.AudioBridge(fw_os_audio);
            Bridge.flushCommand(&self.dap_app.inner, &self.audio_client) catch return;
            self.dap_app.inner.last_command.kind = .none;
        }
    }

    /// Poll live RIIC2/RIIC1 hardware sensors (`TMP1075`, `MAX17261`, `TPS25751S`,
    /// `BQ25798` via `I2Cr` proxy, `TPS651851`) and push real readings into CPU1's
    /// `TelemetryIpcBridge`, `fw_os` services/status bar, `SettingsApp`, and `DapApp`.
    pub fn pollHardwareTelemetry(self: *FullSystem, mmio: board.hal_mmio.MmioBus, uptime_ms: u64) void {
        const hw = board.telemetry.pollHardware(mmio);
        self.last_telemetry = hw;
        self.telemetry_seq +|= 1;
        hw.writeToIpcBridge(mmio, self.telemetry_seq);

        // 1. Update fw_os status bar clock from real elapsed uptime (honest 00:00+, never hardcoded 12:00).
        const total_min = uptime_ms / 60_000;
        const next_hour: u8 = @intCast((total_min / 60) % 24);
        const next_min: u8 = @intCast(total_min % 60);
        if (next_hour != self.runtime.clock_hour or next_min != self.runtime.clock_minute) {
            self.runtime.setClock(next_hour, next_min);
        }

        // 2. Push live power telemetry into fw_os PowerService (drives top status bar battery %).
        if (hw.soc_pct != null or hw.pack_mv != null or hw.pd_polled) {
            const pack_mv = hw.pack_mv orelse 0;
            _ = self.runtime.services.power.updateStatus(.{
                .battery_pct = hw.soc_pct orelse 0,
                .voltage_mv = pack_mv,
                .current_ma = hw.current_ma orelse 0,
                .charging = hw.isCharging(),
                .usb_connected = hw.pd_connected,
                .pd_negotiated_mv = hw.pd_mv orelse 0,
                .pd_negotiated_ma = hw.pd_ma orelse 0,
                .pd_desktop_ready = hw.pd_desktop_ready,
                .cell1_mv = pack_mv / 2,
                .cell2_mv = pack_mv - (pack_mv / 2),
            });
        }

        // 3. Push live thermal telemetry into fw_os ThermalService.
        if (hw.amp_temp_dc != null or hw.battery_temp_dc != null or hw.therm_alert_active) {
            const amp_dc = hw.amp_temp_dc orelse 0;
            const bat_dc = hw.battery_temp_dc orelse 0;
            var th = fw_os.ThermalStatus.classify(amp_dc, bat_dc, amp_dc);
            if (hw.therm_alert_active) {
                th.state = .hot;
                th.desktop_amp_locked_out = true;
            }
            _ = self.runtime.services.thermal.updateStatus(th);
        }

        // 4. Push live telemetry into SettingsApp (power + thermal + uptime) and Launcher clock.
        const uptime_s = uptime_ms / 1000;
        self.settings_app.inner.about.uptime_s = uptime_s;
        self.launcher_app.inner.setNowSeconds(uptime_s);

        var pwr = self.settings_app.inner.power;
        pwr.soc_pct = hw.soc_pct;
        pwr.pack_mv = hw.pack_mv;
        pwr.current_ma = hw.current_ma;
        pwr.health_pct = hw.health_pct;
        pwr.time_to_empty_min = hw.tte_min;
        pwr.charge_state = if (hw.charge_phase) |ph| switch (ph) {
            .not_charging => .discharging,
            .trickle, .precharge => .trickle,
            .fast_charge => .fast_charge,
            .taper, .topoff => .taper,
            .charge_done => .full,
            .fault => .fault,
        } else null;
        if (hw.pd_polled) {
            pwr.pd_mv = if (hw.pd_connected) hw.pd_mv else 0;
            pwr.pd_voltage = if (!hw.pd_connected)
                .none
            else
                settings_mod.PdVoltage.fromMv(hw.pd_mv orelse 0);
            pwr.pd_watts = if (hw.pd_connected) (hw.pd_watts orelse 0) else 0;
            pwr.desktop_amp_capable = hw.pd_desktop_ready and !hw.therm_alert_active;
        } else {
            pwr.pd_mv = null;
            pwr.pd_voltage = .none;
            pwr.pd_watts = null;
            pwr.desktop_amp_capable = false;
        }
        self.settings_app.inner.handleAction(.{ .update_power = pwr });

        var therm = self.settings_app.inner.thermal;
        therm.amp_temp_dc = hw.amp_temp_dc;
        therm.battery_temp_dc = hw.battery_temp_dc;
        therm.epd_pmic_temp_dc = hw.epd_pmic_temp_dc;
        const peak_opt = hw.peakTempDc();
        const peak = peak_opt orelse 0;
        const tier_idx: u8 = if (peak >= 850) 3 else if (hw.therm_alert_active or peak >= 650) 2 else if (peak >= 500) 1 else 0;
        therm.tier = if (peak_opt != null or hw.therm_alert_active)
            ([_]@TypeOf(therm.tier.?){ .normal, .warm_throttle, .hot_disable_desktop_amp, .critical_shutdown })[tier_idx]
        else
            null;
        self.settings_app.inner.handleAction(.{ .update_thermal = therm });

        // 5. Push live PD + thermal state into DapApp output controller.
        var env = self.dap_app.inner.out_ctrl.env;
        env.board_temp_dc = hw.amp_temp_dc;
        env.pd_desktop_capable = hw.pd_polled and hw.pd_desktop_ready and !hw.therm_alert_active;
        env.pd_watts = if (!hw.pd_polled) null else if (hw.pd_connected) (hw.pd_watts orelse 0) else 0;
        env.thermal_tier = ([_]@TypeOf(env.thermal_tier){ .normal, .warm_throttle, .hot_disable_desktop_amp, .critical_shutdown })[tier_idx];
        _ = self.dap_app.inner.out_ctrl.updateEnvironment(env);
    }

    pub fn attachHardwareServices(self: *FullSystem, mmio: board.hal_mmio.MmioBus) void {
        self.hw_services.attach(mmio, &self.runtime, &self.settings_app.inner, &self.camera_app.inner, &self.dap_app.inner, &self.launcher_app.inner, &self.reader_app);
    }

    pub fn pollFastHardwareServices(self: *FullSystem, uptime_ms: u64) void {
        self.hw_services.pollFast(&self.runtime, uptime_ms, &self.settings_app.inner, &self.camera_app.inner, &self.dap_app.inner, &self.launcher_app.inner, &self.reader_app);
    }

    pub fn pollHardwareServices(self: *FullSystem, uptime_ms: u64) void {
        self.hw_services.poll(&self.runtime, uptime_ms, &self.settings_app.inner, &self.camera_app.inner, &self.dap_app.inner, &self.launcher_app.inner, &self.reader_app);
    }

    pub fn deinit(self: *FullSystem) void {
        self.runtime.deinit();
    }

    pub fn tick(self: *FullSystem, dt_ms: u32) fw_os.TickResult {
        self.tick_count +|= 1;
        var on_launcher = if (self.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "launcher") else false;
        if (self.runtime.quick_shade_requested) {
            self.runtime.quick_shade_requested = false;
            if (on_launcher) {
                self.launcher_app.inner.handleAction(.shade_toggle);
            } else {
                self.runtime.goHome() catch {};
                on_launcher = true;
            }
        }
        self.runtime.compositor.setMiniPlayerSuppressed(on_launcher);
        return self.runtime.runTick(dt_ms);
    }

    pub fn launchApp(self: *FullSystem, id: []const u8) !void {
        try self.runtime.launchApp(id);
    }
};

var cpu0_system_storage: System = undefined;
/// Non-zero `.data` sentinel verified after `board.startup.initDataAndBss` at reset.
var cpu0_data_init_sentinel: u32 = 0x5241_3830;

const FreestandingClock = struct {
    now_ms: u64 = 1,
    last_agt: u16 = 32_767,
    sub_ticks: u32 = 0,
    mmio_valid: bool = false,

    fn start(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus) void {
        _ = board.hal_mmio.timers.startAgtPeriodic(mmio, 0, 32_767, 0x40, 0x00);
        if (board.hal_mmio.timers.agtBase(0)) |base| {
            self.last_agt = mmio.read16(base + board.hal_mmio.timers.off_agt);
            self.mmio_valid = true;
        }
        if (self.now_ms == 0) self.now_ms = 1;
    }

    /// Read real elapsed time from AGT0 (32.768 kHz LOCO down-counter); falls back
    /// cleanly to `fallback_dt_ms` only when AGT0 is halted on minimal mock harnesses.
    fn sampleDtMs(self: *FreestandingClock, mmio: board.hal_mmio.MmioBus, fallback_dt_ms: u32) u32 {
        if (self.mmio_valid) {
            if (board.hal_mmio.timers.agtBase(0)) |base| {
                const cur = mmio.read16(base + board.hal_mmio.timers.off_agt);
                if (cur != self.last_agt) {
                    const delta: u32 = if (self.last_agt >= cur)
                        @as(u32, self.last_agt - cur)
                    else
                        (32_768 - @as(u32, cur)) + @as(u32, self.last_agt);
                    self.last_agt = cur;
                    self.sub_ticks +|= delta;
                    const ms: u32 = (self.sub_ticks * 1000) / 32_768;
                    if (ms > 0) {
                        self.sub_ticks -|= (ms * 32_768) / 1000;
                        self.now_ms +|= ms;
                        return ms;
                    }
                    return 0;
                }
            }
        }
        self.now_ms +|= fallback_dt_ms;
        return fallback_dt_ms;
    }

    fn nowMs(ptr: *anyopaque) u64 {
        const self: *FreestandingClock = @ptrCast(@alignCast(ptr));
        if (self.mmio_valid) {
            _ = self.sampleDtMs(board.hal_mmio.HardwareMmio.bus(), 0);
        }
        return self.now_ms;
    }

    fn delayMs(ptr: *anyopaque, ms: u32) void {
        const self: *FreestandingClock = @ptrCast(@alignCast(ptr));
        const target = self.now_ms +| ms;
        var spins: u32 = 0;
        while (self.now_ms < target and spins < 4096) : (spins += 1) {
            _ = self.sampleDtMs(board.hal_mmio.HardwareMmio.bus(), 1);
        }
        if (self.now_ms < target) self.now_ms = target;
    }
};

var cpu0_clock: FreestandingClock = .{};

fn initCpu0RuntimeMemory() void {
    if (builtin.os.tag != .freestanding) return;
    const syms = struct {
        extern var g_ra8_cpu0_data_start: u8;
        extern var g_ra8_cpu0_data_end: u8;
        extern const g_ra8_cpu0_data_load: u8;
        extern var g_ra8_cpu0_bss_start: u8;
        extern var g_ra8_cpu0_bss_end: u8;
    };
    const data_start: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_data_start);
    const data_end: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_data_end);
    const data_load: [*]const u8 = @ptrCast(&syms.g_ra8_cpu0_data_load);
    const bss_start: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_bss_start);
    const bss_end: [*]u8 = @ptrCast(&syms.g_ra8_cpu0_bss_end);
    const data_len = @intFromPtr(data_end) - @intFromPtr(data_start);
    const bss_len = @intFromPtr(bss_end) - @intFromPtr(bss_start);
    board.startup.initDataAndBss(
        data_start[0..data_len],
        data_load[0..data_len],
        bss_start[0..bss_len],
    ) catch faultSpin();
}

fn currentSp() u32 {
    if (builtin.cpu.arch == .thumb) {
        return asm ("mov %[out], sp"
            : [out] "=r" (-> u32),
        );
    }
    return 0;
}

fn trapCpu0Fault(kind: board.startup.FaultKind) noreturn {
    const mmio = board.hal_mmio.HardwareMmio.bus();
    const boot_count: u32 = if (cpu0_system_storage.board_handles) |h| h.boot_control.total_boots else 0;
    const pc: u32 = @truncate(@intFromPtr(&trapCpu0Fault));
    const lr: u32 = @truncate(@returnAddress());
    _ = board.startup.faultTrap(mmio, .cpu0_m85, kind, boot_count, pc, lr, currentSp());
    faultSpin();
}

fn makeFaultHandler(comptime kind: board.startup.FaultKind) fn () callconv(.c) noreturn {
    return struct {
        fn handler() callconv(.c) noreturn {
            trapCpu0Fault(kind);
        }
    }.handler;
}

pub fn bootCpu0() callconv(.c) noreturn {
    initCpu0RuntimeMemory();
    if (cpu0_data_init_sentinel != 0x5241_3830) {
        trapCpu0Fault(.hard_fault);
    }
    if (full_stack_enabled) {
        // Enable Armv8-M FPU (CP10/CP11) before any VFP/f64 init runs.
        const cpacr_mmio = board.hal_mmio.HardwareMmio.bus();
        cpacr_mmio.write32(
            board.startup.scb_cpacr_addr,
            cpacr_mmio.read32(board.startup.scb_cpacr_addr) | board.startup.cpacr_fpu_full_access,
        );
        cpacr_mmio.barrier();
        cpu0_clock.start(cpacr_mmio);
        cpu0_system_storage.init() catch faultSpin();

        // Ensure shared-SRAM RPC rings are initialized before releasing CPU1.
        const hw_chan = board.ipc_transport.SharedRpcChannel.cpu0Hardware();
        if (hw_chan.tx.ctrl.capacity != board.ipc_transport.ring_capacity or
            hw_chan.rx.ctrl.capacity != board.ipc_transport.ring_capacity)
        {
            hw_chan.resetBoth();
        }

        cpu0_system_storage.initHardware(board.hal_mmio.HardwareMmio.bus(), .{
            .run_selftest = false,
            .ospi_require_jedec = false,
            .sdram_poll_limit = 64,
            .cpu1_release_poll_limit = 64,
            .probes = board.board_init.hardwareProbes(),
            .clock_ctx = @ptrCast(&cpu0_clock),
            .clock_now_ms = FreestandingClock.nowMs,
            .clock_delay_ms = FreestandingClock.delayMs,
        }) catch faultSpin();
        if (cpu0_system_storage.board_handles) |h| {
            if (!h.isReady()) faultSpin();
        } else {
            faultSpin();
        }

        const mmio = board.hal_mmio.HardwareMmio.bus();
        cpu0_system_storage.attachFreestandingDisplay();
        cpu0_system_storage.enableTouchHardware();
        const snap_ro: *const FullSystem.fw_os_audio.SharedSnapshot = @ptrFromInt(board.ipc_layout.seqlock_audio_snapshot.base);
        cpu0_system_storage.attachAudioIpc(hw_chan, snap_ro);
        // Poll real RIIC2/RIIC1 hardware telemetry BEFORE Frame 1 renders so status bar & apps are live at boot.
        cpu0_system_storage.pollHardwareTelemetry(mmio, cpu0_clock.now_ms);
        cpu0_system_storage.attachHardwareServices(mmio);

        const mb_base = board.ipc_layout.mailbox_header.base;
        const cpu1_ready_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_ready");
        const cpu0_hb_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu0_heartbeat_ms");

        while (true) {
            _ = cpu0_system_storage.pollTouchHardwareAt(cpu0_clock.now_ms);
            cpu0_system_storage.pollFastHardwareServices(cpu0_clock.now_ms);
            const cpu1_ready = (mmio.read32(cpu1_ready_addr) & 0xFFFF) != 0;
            cpu0_system_storage.serviceAudioIpc(cpu1_ready);
            const dt_ms = cpu0_clock.sampleDtMs(mmio, 16);
            _ = cpu0_system_storage.tick(if (dt_ms > 0) dt_ms else 1);
            cpu0_system_storage.pollFastHardwareServices(cpu0_clock.now_ms);
            const therm_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.therm_alert_n);
            const therm_alert_now = !therm_pin.readHigh();
            if ((cpu0_system_storage.tick_count & 15) == 0 or
                therm_alert_now != cpu0_system_storage.last_telemetry.therm_alert_active)
            {
                cpu0_system_storage.pollHardwareTelemetry(mmio, cpu0_clock.now_ms);
                cpu0_system_storage.pollHardwareServices(cpu0_clock.now_ms);
            }
            mmio.write32(cpu0_hb_addr, @truncate(cpu0_clock.now_ms));
        }
    }
    while (true) {}
}

fn faultSpin() callconv(.c) noreturn {
    while (true) {}
}

const cpu0_initial_sp: usize = board.linker_contract.dtcm_stack_hot.base + board.linker_contract.dtcm_stack_hot.size;

const cpu0_vector_table = [8]*const anyopaque{
    @ptrFromInt(cpu0_initial_sp),
    @ptrCast(&bootCpu0),
    @ptrCast(&makeFaultHandler(.nmi)),
    @ptrCast(&makeFaultHandler(.hard_fault)),
    @ptrCast(&makeFaultHandler(.mem_manage)),
    @ptrCast(&makeFaultHandler(.bus_fault)),
    @ptrCast(&makeFaultHandler(.usage_fault)),
    @ptrCast(&makeFaultHandler(.secure_fault)),
} ++ @as([8]*const anyopaque, @splat(@ptrCast(&faultSpin)));

comptime {
    if (builtin.os.tag == .freestanding) {
        @export(&bootCpu0, .{ .name = "_start" });
        @export(&cpu0_vector_table, .{ .name = "g_cpu0_vectors", .section = ".vectors" });
    }
}

pub fn main() void {}

test {
    _ = in_place_init;
    _ = hw_services_mod;
}

test "Rev 1.1 HP_JACK_DET_44_N U459 polarity, touch clamping, RIIC0 RDRF/isolator guard, and sticky-touch timeout" {
    // Rev 1.1 U459 (SN74LVC1G17 non-inverting) -> active-HIGH; Rev 1.2 (SN74LVC1G14) -> active-LOW.
    try std.testing.expect(!isHpJack44Inserted(false, hp_jack_44_rev11_u459_active_high));
    try std.testing.expect(isHpJack44Inserted(true, hp_jack_44_rev11_u459_active_high));
    try std.testing.expect(isHpJack44Inserted(false, false));
    try std.testing.expect(!isHpJack44Inserted(true, false));
    try std.testing.expect(isHpJack35Inserted(false));
    try std.testing.expect(!isHpJack35Inserted(true));

    // Touch coordinates clamp cleanly to 1072x1448 (0..1071, 0..1447).
    const clamped = clampTouchCoord(4095, 9999);
    try std.testing.expectEqual(@as(u16, 1071), clamped.x);
    try std.testing.expectEqual(@as(u16, 1447), clamped.y);
    const inside = clampTouchCoord(520, 910);
    try std.testing.expectEqual(@as(u16, 520), inside.x);
    try std.testing.expectEqual(@as(u16, 910), inside.y);

    // RIIC0 TT21100 reader rejects access while TP_PWR_EN=0 (U304 isolator guard) and sets ICMR3.WAIT/ACKBT when enabled.
    const MockTpRiic = struct {
        port_in: [16]u32 = @splat(0),
        port_out: [16]u32 = @splat(0),
        rx: [17]u8 = .{ 17, 0, 0x01, 0, 0, 1, 1, 0, 0, 0xFF, 0x0F, 0xFF, 0x0F, 200, 8, 8, 0 },
        rx_idx: usize = 0,
        saw_wait: bool = false,
        saw_nack: bool = false,
        saw_stop: bool = false,
        delay_ms_seen: u32 = 0,
        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | riic_icsr2_rdrf;
            if (off == board.hal_mmio.riic.off_icdrr) {
                if (s.rx_idx == 0) {
                    s.rx_idx = 1;
                    return 0;
                }
                const pos = s.rx_idx - 1;
                s.rx_idx += 1;
                return if (pos < s.rx.len) s.rx[pos] else 0;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == riic_off_icmr3) {
                if ((val & riic_icmr3_wait) != 0) s.saw_wait = true;
                if ((val & riic_icmr3_ackbt) != 0) s.saw_nack = true;
            }
            if (off == board.hal_mmio.riic.off_iccr2 and (val & board.hal_mmio.riic.iccr2_sp) != 0) s.saw_stop = true;
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                return if (off == board.hal_mmio.port_io.off_pcntr2) s.port_in[bank] else s.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                    s.port_in[bank] = s.port_out[bank];
                }
            }
        }
        fn bar(_: *anyopaque) void {}
        fn delay(ptr: *anyopaque, ms: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.delay_ms_seen += ms;
        }
    };

    var tp_hw: MockTpRiic = .{};
    var pkt: [27]u8 = @splat(0);
    // TP_PWR_EN is LOW -> U304 isolator guard rejects read cleanly (0 bytes).
    try std.testing.expectEqual(@as(usize, 0), readTt21100PacketRiic0(tp_hw.bus(), &pkt));

    // Enable TP_PWR_EN -> full 17-byte packet read succeeds with WAIT + NACK + STOP.
    var pwr_pin = board.bsp_bindings.HardwareGpioPin.init(tp_hw.bus(), board.gpio.touch.pwr_en);
    pwr_pin.writeHigh(true);
    try std.testing.expectEqual(@as(usize, 17), readTt21100PacketRiic0(tp_hw.bus(), &pkt));
    try std.testing.expect(tp_hw.saw_wait and tp_hw.saw_nack and tp_hw.saw_stop);

    // FullSystem enableTouchHardwareWithDelay enforces >= 10 ms settle and pollTouchHardwareAt clears sticky touch_down.
    if (full_stack_enabled) {
        var sys: FullSystem = undefined;
        try sys.init();
        defer sys.deinit();
        var handles: board.board_init.Cpu0BoardHandles = undefined;
        handles.mmio = tp_hw.bus();
        sys.board_handles = handles;
        sys.enableTouchHardwareWithDelay(@ptrCast(&tp_hw), MockTpRiic.delay);
        try std.testing.expect(tp_hw.delay_ms_seen >= tp_pwr_settle_ms);

        // Simulate active touch with out-of-bounds coords (0x0FFF) then missed release (TP_INT_N stays HIGH >= 400 ms).
        tp_hw.rx_idx = 0;
        tp_hw.port_in[board.gpio.touch.int_n.port.bank] &= ~(@as(u32, 1) << board.gpio.touch.int_n.port.pin);
        _ = sys.pollTouchHardwareAt(1000);
        try std.testing.expect(sys.touch_down);
        tp_hw.port_in[board.gpio.touch.int_n.port.bank] |= (@as(u32, 1) << board.gpio.touch.int_n.port.pin);
        _ = sys.pollTouchHardwareAt(1200);
        try std.testing.expect(sys.touch_down); // still within timeout
        _ = sys.pollTouchHardwareAt(1400);
        try std.testing.expect(!sys.touch_down); // sticky touch cleared on missed release
    }
}

test "firmware identity and board BSP invariants" {
    try std.testing.expectEqualStrings("ra8-dap-ereader", firmware_name);
    try std.testing.expectEqualStrings("0.1.0", firmware_version);
    try std.testing.expectEqual(@as(usize, 199), board.pinmux.entries.len);
    try std.testing.expectEqual(@as(usize, 90), board.dedicated.balls.len);
    try std.testing.expectEqual(@as(usize, 26), board.linker_contract.all_partitions.len);
}

test "full cpu0 system wires all 12 reusable libs, registers 5 apps, preserves 4 launcher tiles, and runs ticks" {
    if (!full_stack_enabled) return;

    try std.testing.expectEqual(@as(usize, 12), FullSystem.linked_library_count);

    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Verify all 4 first-party Launcher tiles survived initDefaultsInPlace.
    try std.testing.expectEqual(@as(usize, 4), sys.launcher_app.inner.reg.count);

    // Verify global ThemeHook propagates epaper_dark/epaper_light across compositor + all 5 apps.
    sys.settings_app.inner.handleAction(.display_toggle_dark_mode);
    try std.testing.expect(sys.runtime.compositor.dark_mode);
    try std.testing.expect(sys.launcher_app.inner.shade.dark_mode);
    try std.testing.expectEqual(FullSystem.reader_mod.ThemeMode.dark, sys.reader_app.theme);
    try std.testing.expect(sys.dap_app.inner.dark_mode);
    try std.testing.expect(sys.camera_app.inner.dark_mode);
    try std.testing.expect(sys.settings_app.inner.display.dark_mode);

    sys.launcher_app.inner.handleAction(.shade_toggle_dark_mode);
    try std.testing.expect(!sys.runtime.compositor.dark_mode);
    try std.testing.expect(!sys.launcher_app.inner.shade.dark_mode);
    try std.testing.expectEqual(FullSystem.reader_mod.ThemeMode.light, sys.reader_app.theme);
    try std.testing.expect(!sys.dap_app.inner.dark_mode);
    try std.testing.expect(!sys.camera_app.inner.dark_mode);
    try std.testing.expect(!sys.settings_app.inner.display.dark_mode);

    const app_ids = [_][]const u8{ "launcher", "reader", "dap", "camera", "settings", "launcher" };
    for (app_ids) |id| {
        try sys.launchApp(id);
        const res = sys.tick(16);
        try std.testing.expectEqualStrings(id, res.active_app_id);
        try std.testing.expect(res.flushed);
    }

    try std.testing.expectEqual(@as(usize, 1), sys.flight_recorder.count);
}

test "cpu0 system fault injection: unknown app launch, initHardware failure/rollback, and re-init idempotency" {
    if (!full_stack_enabled) return;

    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Launching an unregistered app ID fails cleanly without disturbing the active launcher.
    try std.testing.expectError(error.AppNotFound, sys.launchApp("nonexistent.fwapp"));
    const after_bad = sys.tick(16);
    try std.testing.expectEqualStrings("launcher", after_bad.active_app_id);

    // Zero-MMIO stub bus for testing initHardware error and degraded rollback paths.
    const StubBus = struct {
        fn bus(self: *@This()) board.hal_mmio.MmioBus {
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
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };
    var stub: StubBus = .{};

    // Misaligned VTOR fails with StartupFailed, leaves board_handles null, and logs fault event.
    var bad_cfg: board.board_init.Cpu0InitConfig = .{};
    bad_cfg.core_config.vtor_addr += 4;
    try std.testing.expectError(error.StartupFailed, sys.initHardware(stub.bus(), bad_cfg));
    try std.testing.expectEqual(@as(?board.board_init.Cpu0BoardHandles, null), sys.board_handles);
    try std.testing.expectEqual(@as(usize, 2), sys.flight_recorder.count);

    // Degraded bringup (clocks fail to lock on stub bus) lands cleanly in safe_halted (!isReady).
    var degraded_cfg: board.board_init.Cpu0InitConfig = .{
        .run_selftest = false,
        .sdram_poll_limit = 4,
        .cpu1_release_poll_limit = 4,
    };
    degraded_cfg.clock_config.poll_limit = 4;
    try sys.initHardware(stub.bus(), degraded_cfg);
    try std.testing.expect(!sys.board_handles.?.isReady());
    try std.testing.expectEqual(board.bringup.Phase.safe_halted, sys.board_handles.?.bringup_phase);
    try std.testing.expectEqual(@as(usize, 3), sys.flight_recorder.count);

    // Re-init after degraded state restores clean launcher state idempotently.
    sys.deinit();
    try sys.init();
    try std.testing.expectEqual(@as(?board.board_init.Cpu0BoardHandles, null), sys.board_handles);
    try std.testing.expectEqual(@as(usize, 1), sys.flight_recorder.count);
}
