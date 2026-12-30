// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Cortex-M85 (cpu0) primary OS and application entrypoint for `ra8-dap-ereader`.
//! Wires `board.board_init.initCpu0Board()`, the runtime-active `ra8-firmware`
//! libraries (`fw_os`, `fw_os_audio`, `fw_os_diagnostics`, `fw_drv_comms`, and
//! `fw_app` via `board.app_installer`, plus `fw_rpc`),
//! all 6 first-party apps (`launcher`, `reader`, `dap`, `camera`, `settings`, `files`),
//! RA8P1 SDRAM `1072x1448` gray4 framebuffer + SPI1 EPD flush bridge,
//! `TT21100` RIIC0 touch polling, and shared-SRAM `AudioClient` IPC.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
pub const board = @import("board");
pub const cpu0_boot_hw = @import("cpu0_boot_hw.zig");
const in_place_init = @import("in_place_init.zig");
pub const hw_services_mod = @import("hw_services.zig");
pub const hw_input_wiring = @import("hw_input_wiring.zig");
pub const hw_wavec_hooks = @import("hw_wavec_hooks.zig");

pub const firmware_name = "ra8-dap-ereader";
pub const firmware_version = build_options.firmware_version;
pub const full_stack_enabled = build_options.has_fw_libs;

pub const System = if (full_stack_enabled) FullSystem else MinimalSystem;

/// Emulator-only SPI1 RLE EPD transport bridge (`0x4035_C100`, `MSTPCRB[18]`),
/// paired with `parts/epd_spi_bridge.zig` when `-Demu-bridges=true` (or `-Dwith-emu=true`).
/// Real Rev 1.1 silicon (`ED060KHE`, default `-Demu-bridges=false`) drives Port 9 directly
/// via `board.epd_port9_driver.EpdPort9Driver` (`PORT9.PCNTR3` `0x4040_0128` + `GPT13A`
/// + `DMAC0 Ch 0` + `GPIO_OUT` `P814`/`P514` `PMR=0`).
pub const use_emu_spi_display_bridge: bool = build_options.emu_bridges;
pub const tp_pwr_settle_ms: u32 = 10;
pub const touch_release_timeout_ms: u64 = board.touch_gestures.default_watchdog_timeout_ms;
/// Rev 1.1 PCB uses inverting `U459` (`SN74LVC1G14DBVR`) on NC `J402` (`NBA1-24-001`),
/// making `HP_JACK_DET_44_N` (`P010`) active-LOW (HIGH empty, LOW plugged), matching
/// `parts/amp_relay.zig` and `board.gpio.audio.hp_jack_det_44_n`.
pub const hp_jack_44_rev11_u459_active_high = cpu0_boot_hw.hp_jack_44_rev11_u459_active_high;
pub const isHpJack44Inserted = cpu0_boot_hw.isHpJack44Inserted;
pub const readHpJack44Inserted = cpu0_boot_hw.readHpJack44Inserted;
pub const isHpJack35Inserted = cpu0_boot_hw.isHpJack35Inserted;
pub const readHpJack35Inserted = cpu0_boot_hw.readHpJack35Inserted;
const FreestandingClock = cpu0_boot_hw.FreestandingClock;
const streamGray4FrameOverEmuSpi1 = cpu0_boot_hw.streamGray4FrameOverEmuSpi1;

/// Re-exported touch coordinate clamp & RIIC0 TT21100 packet reader from `hw_input_wiring.zig`.
pub const clampTouchCoord = hw_input_wiring.clampTouchCoord;
pub const readTt21100PacketRiic0 = hw_input_wiring.readTt21100PacketRiic0;

const MinimalSystem = struct {
    pub fn init(self: *MinimalSystem) !void {
        _ = self;
    }

    pub fn deinit(_: *MinimalSystem) void {}
};

const FullSystem = struct {
    pub const fw_os = @import("fw_os");
    pub const fw_rpc = @import("fw_rpc");
    pub const fw_os_audio = @import("fw_os_audio");
    pub const fw_os_diagnostics = @import("fw_os_diagnostics");
    pub const fw_drv_comms = @import("fw_drv_comms");
    pub const ui_gfx = @import("ui_gfx");

    pub const reader_mod = @import("apps/reader/root.zig");
    pub const dap_mod = @import("apps/dap/root.zig");
    pub const camera_mod = @import("apps/camera/root.zig");
    pub const settings_mod = @import("apps/settings/root.zig");
    pub const launcher_mod = @import("apps/launcher/root.zig");
    pub const files_mod = @import("apps/files/root.zig");

    /// Runtime-active `ra8-firmware` libraries linked into CPU0
    /// (`fw_os`, `fw_os_audio`, `fw_os_diagnostics`, `fw_drv_comms`, `fw_app` via `board.app_installer`).
    pub const linked_library_count: usize = 5;
    pub const fb_gray4_bytes: usize = (@as(usize, fw_os.DISPLAY_WIDTH) * @as(usize, fw_os.DISPLAY_HEIGHT)) / 2;

    comptime {
        // Cross-check BSP display geometry and dual-core IPC window invariants.
        if (fw_os.DISPLAY_WIDTH != 1072 or fw_os.DISPLAY_HEIGHT != 1448)
            @compileError("fw_os display geometry mismatch with ED060KHE Carta 1300");
        if (fb_gray4_bytes > board.linker_contract.sdram_epd_fb_front.size)
            @compileError("1072x1448 gray4 framebuffer exceeds SDRAM_EPD_FB_FRONT");
        if (board.ipc_layout.seqlock_audio_snapshot.size < @sizeOf(fw_os_audio.SharedSnapshot))
            @compileError("IPC seqlock_audio_snapshot window too small for SharedSnapshot");
    }

    const RpcTransportGlue = struct {
        fn ch(ctx: *anyopaque) *board.ipc_transport.SharedRpcChannel {
            return @ptrCast(@alignCast(ctx));
        }
        fn send(ctx: *anyopaque, bytes: []const u8) fw_rpc.Transport.Error!void {
            ch(ctx).send(bytes) catch |err| return switch (err) {
                error.Full => error.LinkFull,
                error.Corrupted => error.BadMessage,
            };
        }
        fn receive(ctx: *anyopaque, into: []u8) fw_rpc.Transport.Error!usize {
            return ch(ctx).receive(into) catch |err| return switch (err) {
                error.Full => error.LinkFull,
                error.Corrupted => error.BadMessage,
            };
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

    /// EPD display flush sink: selects `board.epd_port9_driver.EpdPort9Driver` on Rev 1.1
    /// silicon (`-Demu-bridges=false`, default) or the emulator `SPI1` RLE bridge
    /// (`parts/epd_spi_bridge.zig`) when `-Demu-bridges=true`.
    const SpiDisplaySinkGlue = struct {
        var dma_strobe_buf: [board.epd_port9_driver.strobes_per_line]u32 align(32) = @splat(0);

        fn flush(ptr: *anyopaque, f: fw_os.FrameFlush) void {
            const self: *FullSystem = @ptrCast(@alignCast(ptr));
            const fb = self.runtime.compositor.framebuffer orelse return;
            const on_launcher = if (self.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "launcher") else false;
            if (!on_launcher and self.launcher_app.inner.shade.open) {
                self.renderQuickShadeOverlay(fb);
            }
            self.input_wiring.drawOverlay(fb, self.hw_services.last_uptime_ms);
            const mmio = if (self.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
            if (comptime use_emu_spi_display_bridge) {
                streamGray4FrameOverEmuSpi1(mmio, fb, @backingInt(f.mode));
            } else {
                if (self.epd_drv == null) {
                    self.epd_drv = board.epd_port9_driver.EpdPort9Driver.init(mmio);
                }
                var drv = &(self.epd_drv.?);
                drv.mmio = mmio;
                // Re-enable EPD HV/VCOM rails if powered down during sleep before flushing.
                if (!drv.isPowerGood()) {
                    const power_res = if (builtin.os.tag == .freestanding)
                        drv.ensurePowerUp(200_000, 30, @ptrCast(&cpu0_clock), FreestandingClock.delayMs)
                    else
                        drv.ensurePowerUp(4, 0, null, null);
                    power_res catch {
                        // Do not silently swallow PowerNotGood forever; keep dirty so next tick retries.
                        self.runtime.compositor.dirty.markAll(f.mode);
                        return;
                    };
                }
                const panel_h: usize = board.epd_port9_driver.panel_height;
                const start_row: usize = if (f.rect.h == 0) 0 else @min(@as(usize, f.rect.y), panel_h - 1);
                const row_count: usize = if (f.rect.h == 0) panel_h else @max(@as(usize, 1), @min(@as(usize, f.rect.h), panel_h - start_row));
                if (builtin.os.tag == .freestanding) {
                    const dma_addr: u32 = @intCast(@intFromPtr(&dma_strobe_buf));
                    const back_ptr: [*]u8 = @ptrFromInt(board.linker_contract.sdram_epd_fb_back.base);
                    const back_fb = back_ptr[0..fb_gray4_bytes];
                    const prev_opt: ?[]const u8 = if (self.epd_back_fb_valid) back_fb else null;
                    drv.flushGray4RowRange(fb, prev_opt, start_row, row_count, @backingInt(f.mode), &dma_strobe_buf, dma_addr) catch {
                        self.runtime.compositor.dirty.markAll(f.mode);
                        return;
                    };
                    const row_bytes = board.epd_port9_driver.gray4_bytes_per_line;
                    const off = start_row * row_bytes;
                    const len = row_count * row_bytes;
                    if (off + len <= back_fb.len and off + len <= fb.len) {
                        @memcpy(back_fb[off .. off + len], fb[off .. off + len]);
                        self.epd_back_fb_valid = true;
                    }
                } else {
                    drv.flushGray4RowRange(fb, null, start_row, row_count, @backingInt(f.mode), null, 0) catch {
                        self.runtime.compositor.dirty.markAll(f.mode);
                        return;
                    };
                }
            }
            self.epd_flushes +|= 1;
        }
    };

    runtime: fw_os.Os,
    launcher_app: launcher_mod.os_adapter.Adapter(fw_os) = .{},
    reader_app: reader_mod.ReaderApp = reader_mod.ReaderApp.create(),
    dap_app: dap_mod.os_adapter.Adapter(fw_os) = .{},
    camera_app: FullSystem.camera_mod.os_adapter.Adapter(fw_os) = .{},
    settings_app: settings_mod.os_adapter.Adapter(fw_os) = .{},
    files_app: files_mod.os_adapter.Adapter(fw_os) = .{},
    wavec_hooks: hw_wavec_hooks.WaveCHooks(
        FullSystem,
        fw_os,
        fw_drv_comms,
        files_mod,
        settings_mod,
        launcher_mod,
        reader_mod,
    ) = .{},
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
    input_wiring: hw_input_wiring.InputWiring(fw_os) = .{},
    epd_drv: ?board.epd_port9_driver.EpdPort9Driver = null,
    epd_back_fb_valid: bool = false,
    epd_flushes: u32 = 0,
    tick_count: u32 = 0,
    boot_healthy_confirmed: bool = false,
    rtc_base_epoch_min: ?u64 = null,
    tz_offset_min: i16 = 0,

    pub const healthy_boot_confirm_ms: u64 = 5_000;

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

    fn onQuickShadeCleanRefresh(raw: ?*anyopaque) void {
        const self: *FullSystem = @ptrCast(@alignCast(raw orelse return));
        self.input_wiring.requestCleanRefresh(self);
    }

    pub noinline fn init(self: *FullSystem) !void {
        in_place_init.initDefaultsInPlace(FullSystem, self, &.{"runtime"});
        // Restore the first-party Launcher app tiles and fw_os.Os strictly in-place
        // to stay well clear of CPU0's 32 KiB DTCM stack limit (MSPLIM).
        self.launcher_app.inner.reg.initWithFirstPartyInPlace();
        self.launcher_app.inner.attachCleanRefreshHook(.{
            .ctx = @ptrCast(self),
            .request_clean_refresh_fn = onQuickShadeCleanRefresh,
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
        _ = try self.runtime.registerApp(self.files_app.asApp());
        try self.runtime.launchApp("launcher");
        self.wavec_hooks.attachAll(self);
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

    /// Attach freestanding SDRAM framebuffer (`0x6800_0000`) and SPI1 EPD flush sink.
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

    /// Configure an optional wall-clock RTC anchor (UTC minutes since epoch) and signed
    /// timezone offset in minutes (e.g. `-480` for UTC-8, `+540` for UTC+9).
    pub fn setClockAnchor(self: *FullSystem, epoch_min: ?u64, tz_offset_min: i16) void {
        self.rtc_base_epoch_min = epoch_min;
        self.tz_offset_min = std.math.clamp(tz_offset_min, -720, 840);
    }

    /// Compute status-bar `(hour, minute)` applying configured RTC anchor & timezone offset
    /// when present, or honest `00:00+` elapsed uptime when unconfigured.
    pub fn computeClockHm(self: *const FullSystem, uptime_ms: u64) struct { hour: u8, minute: u8 } {
        const elapsed_min: u64 = uptime_ms / 60_000;
        const base_min: u64 = (self.rtc_base_epoch_min orelse 0) +| elapsed_min;
        const day_min: i64 = @intCast(base_min % 1440);
        const shifted: i64 = @mod(day_min + @as(i64, self.tz_offset_min), 1440);
        const local_min: u64 = @intCast(shifted);
        return .{
            .hour = @intCast((local_min / 60) % 24),
            .minute = @intCast(local_min % 60),
        };
    }

    /// Confirm the current boot healthy in battery-backed `VBTBKR` once the device reaches
    /// a stable uptime milestone so isolated faults never accumulate into permanent lockout.
    pub fn confirmBootHealthyIfReady(self: *FullSystem, uptime_ms: u64) bool {
        if (self.boot_healthy_confirmed) return false;
        if (uptime_ms < healthy_boot_confirm_ms or self.tick_count == 0) return false;
        if (self.board_handles) |*h| {
            if (h.isReady() and !h.isSafeMode()) {
                h.confirmHealthy();
                self.boot_healthy_confirmed = true;
                _ = self.flight_recorder.record(uptime_ms, .system, .info, 0x0003, 0, "boot_healthy");
                return true;
            }
        }
        return false;
    }

    /// Render QuickShade as a true system overlay over any active app (without leaving it).
    pub noinline fn renderQuickShadeOverlay(self: *const FullSystem, fb: []u8) void {
        const app = &self.launcher_app.inner;
        const vp_y: u16 = fw_os.STATUS_BAR_HEIGHT;
        const vp_h: u16 = fw_os.DISPLAY_HEIGHT -| vp_y;
        var root_surf = ui_gfx.Surface.init(fw_os.DISPLAY_WIDTH, fw_os.DISPLAY_HEIGHT, fb, .gray4);
        var surf = root_surf.subSurface(ui_gfx.Rect.init(0, vp_y, fw_os.DISPLAY_WIDTH, vp_h));
        const th = ui_gfx.Theme.epaper_light;
        const ctx: ui_gfx.RenderCtx = .{ .surf = &surf, .theme = &th };
        const lo = launcher_mod.layout.Layout.compute(surf.width(), surf.height(), th.pad_screen);
        const panel = lo.shade_panel;
        if (panel.isEmpty()) return;

        const shade_rad: u16 = @min(@as(u16, 24), panel.h / 4);
        const scrim_y: u16 = panel.bottom() -| shade_rad;
        if (scrim_y < surf.height()) {
            ui_gfx.fillRectScrim(&surf, ui_gfx.Rect.init(0, scrim_y, surf.width(), surf.height() - scrim_y));
        }
        ui_gfx.fillRoundedRect(&surf, panel, shade_rad, th.bg);
        ui_gfx.strokeRoundedRect(&surf, panel, shade_rad, 2, th.border_strong);
        surf.fillRect(ui_gfx.Rect.init(panel.x, panel.y, panel.w, @min(shade_rad +| 4, panel.h)), th.bg);
        if (!lo.shade_header_band.isEmpty()) {
            ui_gfx.fillRectDither(&surf, lo.shade_header_band, th.surface.toGray8());
            ui_gfx.drawRule(&surf, lo.margin_x, lo.shade_header_band.bottom(), panel.w -| (lo.margin_x *| 2), th.border, false);
        }
        if (!lo.shade_handle.isEmpty()) {
            ui_gfx.fillRoundedRect(&surf, lo.shade_handle, lo.shade_handle.h / 2, th.muted);
        }
        ui_gfx.drawTextAligned(&surf, ctx.font(.heading), lo.shade_title, "Quick Controls", .left, th.ink, th.surface);

        const cr_tile = launcher_mod.interaction.cleanRefreshTileRect(&lo);
        if (!cr_tile.isEmpty()) {
            const cr_rad = @min(th.radius_pill, cr_tile.h / 2);
            ui_gfx.fillRoundedRect(&surf, cr_tile, cr_rad, th.bg);
            ui_gfx.strokeRoundedRect(&surf, cr_tile, cr_rad, 2, th.border_strong);
            ui_gfx.drawTextAligned(&surf, ctx.font(.caption), cr_tile, "Clean Refresh", .center, th.ink, th.bg);
        }
        const close_r = launcher_mod.interaction.shadeClosePillRect(&lo);
        if (!close_r.isEmpty()) {
            const c_rad = @min(th.radius_pill, close_r.h / 2);
            ui_gfx.fillRoundedRect(&surf, close_r, c_rad, th.bg);
            ui_gfx.strokeRoundedRect(&surf, close_r, c_rad, 2, th.border_strong);
            ui_gfx.drawIcon(&surf, .close, close_r.x +| (close_r.w -| 18) / 2, close_r.y +| (close_r.h -| 18) / 2, 18, th.ink, th.bg);
        }

        ui_gfx.drawTextAligned(&surf, ctx.font(.caption), lo.shade_eyebrow_left, "FRONTLIGHT", .left, th.muted, th.bg);
        const sliders = [_]struct {
            lbl: []const u8,
            pct: u8,
            lbl_r: ui_gfx.Rect,
            bar_r: ui_gfx.Rect,
            pct_r: ui_gfx.Rect,
        }{
            .{ .lbl = "Warm", .pct = app.shade.frontlight_warm_pct, .lbl_r = lo.shade_warm_label, .bar_r = lo.shade_warm_slider, .pct_r = lo.shade_warm_pct },
            .{ .lbl = "Cool", .pct = app.shade.frontlight_cool_pct, .lbl_r = lo.shade_cool_label, .bar_r = lo.shade_cool_slider, .pct_r = lo.shade_cool_pct },
        };
        for (sliders) |sl| {
            ui_gfx.drawTextAligned(&surf, ctx.font(.body), sl.lbl_r, sl.lbl, .left, th.ink, th.bg);
            if (!sl.bar_r.isEmpty()) {
                const track_h: u16 = @min(@as(u16, 12), sl.bar_r.h);
                const track_y: u16 = sl.bar_r.y +| (sl.bar_r.h -| track_h) / 2;
                const track = ui_gfx.Rect.init(sl.bar_r.x, track_y, sl.bar_r.w, track_h);
                ui_gfx.fillRoundedRect(&surf, track, track_h / 2, th.surface);
                ui_gfx.strokeRoundedRect(&surf, track, track_h / 2, 1, th.border_strong);
                const fill_w: u16 = @intCast((@as(u32, track.w) * sl.pct) / 100);
                if (fill_w >= 4) {
                    ui_gfx.fillRoundedRect(&surf, ui_gfx.Rect.init(track.x, track.y, fill_w, track.h), track_h / 2, th.accent);
                }
            }
            var pct_buf: [8]u8 = undefined;
            const pct_txt = ui_gfx.fmt.fmtPercent(&pct_buf, sl.pct);
            ui_gfx.drawTextAligned(&surf, ctx.font(.caption), sl.pct_r, pct_txt, .right, th.muted, th.bg);
        }

        ui_gfx.drawRule(&surf, lo.margin_x, lo.shade_divider_y, panel.w -| (lo.margin_x *| 2), th.border, false);
        const tiles = [_]struct { title: []const u8, sub: []const u8, active: bool }{
            .{ .title = "Wi-Fi", .sub = if (app.shade.wifi_enabled) "ON" else "OFF", .active = app.shade.wifi_enabled },
            .{ .title = "Bluetooth", .sub = if (app.shade.bt_enabled) "ON" else "OFF", .active = app.shade.bt_enabled },
            .{ .title = app.shade.audio_route.label(), .sub = if (app.shade.desktop_amp_active) "HIGH GAIN" else "OUTPUT", .active = app.shade.desktop_amp_active },
            .{ .title = app.shade.refresh_mode.label(), .sub = "REFRESH", .active = false },
        };
        for (tiles, 0..) |t, i| {
            const r = lo.shade_toggles[i];
            if (r.isEmpty()) continue;
            const bg = if (t.active) th.accent else th.bg;
            const fg = if (t.active) th.accent_fg else th.ink;
            const border = if (t.active) th.accent else th.border_strong;
            ui_gfx.drawCardElevated(&surf, r, th.radius_card, bg, border, if (t.active) th.card_elevation else 1);
            ui_gfx.drawTextAligned(&surf, ctx.font(.body), ui_gfx.Rect.init(r.x +| 8, r.y +| 24, r.w -| 16, 28), t.title, .center, fg, bg);
            ui_gfx.drawTextAligned(&surf, ctx.font(.caption), ui_gfx.Rect.init(r.x +| 8, r.y +| 58, r.w -| 16, 24), t.sub, .center, fg, bg);
        }
    }

    /// Route a viewport touch directly into the QuickShade system overlay when opened over another app.
    pub fn handleQuickShadeOverlayTap(self: *FullSystem, x: u16, y: u16, kind: launcher_mod.interaction.TouchKind) bool {
        if (!self.launcher_app.inner.shade.open) return false;
        const vp_y: u16 = if (y >= fw_os.STATUS_BAR_HEIGHT) y - fw_os.STATUS_BAR_HEIGHT else 0;
        const vp_h: u16 = fw_os.DISPLAY_HEIGHT -| fw_os.STATUS_BAR_HEIGHT;
        const hit = launcher_mod.TouchController.handleTouch(&self.launcher_app.inner, fw_os.DISPLAY_WIDTH, vp_h, .{
            .kind = kind,
            .x = x,
            .y = vp_y,
        });
        if (hit == .none) return false;
        // Sync updated frontlight levels to compositor immediately.
        const sh = &self.launcher_app.inner.shade;
        self.runtime.compositor.frontlight.warm = sh.frontlight_warm_pct;
        self.runtime.compositor.frontlight.cool = sh.frontlight_cool_pct;
        self.runtime.compositor.frontlight.enabled = (sh.frontlight_warm_pct > 0 or sh.frontlight_cool_pct > 0);
        if (self.launcher_app.inner.consumePendingSettingsSection()) |_| {
            self.runtime.launchApp("settings") catch {};
        }
        self.runtime.compositor.dirty.markAll(if (sh.open) .du else .gc16);
        return true;
    }

    pub noinline fn pollTouchHardwareAt(self: *FullSystem, uptime_ms: u64) bool {
        const mmio = if (self.board_handles) |h| h.mmio else return false;
        const int_pin = board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.touch.int_n);
        if (int_pin.readHigh()) {
            const fired = self.input_wiring.feedTouch(self, null, uptime_ms);
            self.touch_down = self.input_wiring.gestures.isDown();
            return fired;
        }

        var pkt: [27]u8 = @splat(0);
        const n = readTt21100PacketRiic0(mmio, &pkt);
        const sample = hw_input_wiring.decodeTt21100(&pkt, n) orelse return false;
        const on_launcher = if (self.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "launcher") else false;
        if (!on_launcher and self.launcher_app.inner.shade.open) {
            if (sample.down) {
                self.touch_last_active_ms = uptime_ms;
                const kind: launcher_mod.interaction.TouchKind = if (self.touch_down) .drag else .tap;
                if (!self.touch_down) self.touch_events_seen +|= 1;
                self.touch_down = true;
                return self.handleQuickShadeOverlayTap(sample.x, sample.y, kind);
            } else {
                self.touch_down = false;
                return false;
            }
        }
        if (sample.down) {
            self.touch_last_active_ms = uptime_ms;
            if (!self.touch_down) self.touch_events_seen +|= 1;
        }
        const fired = self.input_wiring.feedTouch(self, sample, uptime_ms);
        self.touch_down = self.input_wiring.gestures.isDown();
        return fired;
    }

    pub noinline fn pollButtonsHardwareAt(self: *FullSystem, uptime_ms: u64) bool {
        const mmio = if (self.board_handles) |h| h.mmio else return false;
        return self.input_wiring.pollButtons(self, mmio, uptime_ms);
    }

    pub fn pollTouchHardware(self: *FullSystem) bool {
        return self.pollTouchHardwareAt(self.hw_services.last_uptime_ms);
    }

    /// Service `AudioClient` RPC handshake, user-driven DAP commands, and lock-free `SharedSnapshot` polling.
    pub noinline fn serviceAudioIpc(self: *FullSystem, cpu1_ready: bool, dt_ms: u32) void {
        if (!self.audio_ipc_attached or !cpu1_ready) return;

        if (!self.dap_app.inner.recorder.backend_attached) {
            self.dap_app.inner.recorder.attachBackend(true);
        }
        if (!self.audio_ipc_greeted) {
            self.audio_client.greet() catch return;
            self.audio_ipc_greeted = true;
        }

        _ = self.audio_client.poll() catch {};
        const Bridge = dap_mod.drivers.AudioBridge(fw_os_audio);

        // Flush pending user-driven DAP commands BEFORE polling CPU1's SharedSnapshot
        // so stale pre-command CPU1 state never clobbers pending volume/mute/route changes.
        if (self.audio_client.isReady() and self.dap_app.inner.last_command.kind != .none) {
            if (Bridge.flushCommand(&self.dap_app.inner, &self.audio_client)) {
                self.dap_app.inner.last_command.kind = .none;
            } else |_| {}
        }

        var st: fw_os_audio.AudioStatus = undefined;
        if (self.audio_client.pollStatus(&st)) {
            const has_pending_cmd = (self.dap_app.inner.last_command.kind != .none) or
                (self.audio_client.rpc_client.pending.count() > 0);
            const sd_streaming = self.hw_services.wav_streaming;
            const prev_play = self.dap_app.inner.playback;
            const prev_pos = self.dap_app.inner.position_ms;
            const prev_dur = self.dap_app.inner.duration_ms;
            if (!has_pending_cmd) {
                Bridge.syncFromStatus(&self.dap_app.inner, st);
            }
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
                .route = if (has_pending_cmd) switch (self.dap_app.inner.out_ctrl.route) {
                    .se_3_5mm => .se_3_5mm,
                    .bal_4_4mm => .bal_4_4mm,
                    .bluetooth => .bluetooth,
                    .usb_dac => .usb_dac,
                } else switch (st.route) {
                    .se_3_5mm => .se_3_5mm,
                    .bal_4_4mm => .bal_4_4mm,
                    .bluetooth => .bluetooth,
                    .usb_dac => .usb_dac,
                },
                .desktop_amp_active = if (has_pending_cmd)
                    (self.dap_app.inner.out_ctrl.amp_mode == .desktop)
                else
                    (st.amp_mode == .desktop),
            });
            _ = self.runtime.services.audio.poll();
        }

        if (builtin.os.tag == .freestanding) {
            const sig_mirror = dap_mod.AudioSignalMirrorBridge.readHardware(dap_mod.drivers.audio_signal_mirror_addr);
            _ = dap_mod.AudioSignalMirrorBridge.syncFromMirror(&self.dap_app.inner, sig_mirror, dt_ms);
        }
    }

    /// Poll live RIIC2/RIIC1 hardware sensors (`TMP1075`, `MAX17261`, `TPS25751S`,
    /// `BQ25798` via `I2Cr` proxy, `TPS651851`) and push real readings into CPU1's
    /// `TelemetryIpcBridge`, `fw_os` services/status bar, `SettingsApp`, and `DapApp`.
    pub noinline fn pollHardwareTelemetry(self: *FullSystem, mmio: board.hal_mmio.MmioBus, uptime_ms: u64) void {
        const hw = board.telemetry.pollHardware(mmio);
        self.last_telemetry = hw;
        self.telemetry_seq +%= 1;
        if (self.telemetry_seq == 0) self.telemetry_seq = 1;
        hw.writeToIpcBridge(mmio, self.telemetry_seq);

        // 1. Update fw_os status bar clock (configured RTC/TZ offset when available, else honest 00:00+ uptime).
        const hm = self.computeClockHm(uptime_ms);
        if (hm.hour != self.runtime.clock_hour or hm.minute != self.runtime.clock_minute) {
            self.runtime.setClock(hm.hour, hm.minute);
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
        // Sync live MAX17261 SoC into Reader footer (comptime-safe if @s10-reader-manga widens battery_pct to ?u8).
        if (@typeInfo(@TypeOf(self.reader_app.ctrl.battery_pct)) == .optional) {
            self.reader_app.ctrl.battery_pct = hw.soc_pct;
        } else if (hw.soc_pct) |soc| {
            self.reader_app.ctrl.battery_pct = soc;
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
        const tier_idx: u8 = if (peak >= board.power.thermal.critical_shutdown_board_dc) 3 else if (hw.therm_alert_active or peak >= board.power.thermal.foldback_board_temp_dc) 2 else if (peak >= board.power.thermal.warm_throttle_board_dc) 1 else 0;
        therm.tier = if (peak_opt != null or hw.therm_alert_active)
            ([_]@TypeOf(therm.tier.?){ .normal, .warm_throttle, .hot_disable_desktop_amp, .critical_shutdown })[tier_idx]
        else
            null;
        self.settings_app.inner.handleAction(.{ .update_thermal = therm });

        // 5. Push live PD + thermal + headphone jack state into DapApp output controller.
        var env = self.dap_app.inner.out_ctrl.env;
        env.board_temp_dc = hw.amp_temp_dc;
        env.pd_desktop_capable = hw.pd_polled and hw.pd_desktop_ready and !hw.therm_alert_active;
        env.pd_watts = if (!hw.pd_polled) null else if (hw.pd_connected) (hw.pd_watts orelse 0) else 0;
        env.thermal_tier = ([_]@TypeOf(env.thermal_tier){ .normal, .warm_throttle, .hot_disable_desktop_amp, .critical_shutdown })[tier_idx];
        env.se_jack_inserted = readHpJack35Inserted(mmio);
        env.bal_jack_inserted = readHpJack44Inserted(mmio, hp_jack_44_rev11_u459_active_high);
        _ = self.dap_app.inner.out_ctrl.updateEnvironment(env);
    }

    pub noinline fn attachHardwareServices(self: *FullSystem, mmio: board.hal_mmio.MmioBus) void {
        self.hw_services.attach(mmio, &self.runtime, &self.settings_app.inner, &self.camera_app.inner, &self.dap_app.inner, &self.launcher_app.inner, &self.reader_app);
        self.wavec_hooks.attachAll(self);
    }

    pub noinline fn pollFastHardwareServices(self: *FullSystem, uptime_ms: u64) void {
        self.hw_services.pollFast(&self.runtime, uptime_ms, &self.settings_app.inner, &self.camera_app.inner, &self.dap_app.inner, &self.launcher_app.inner, &self.reader_app);
    }

    pub noinline fn pollHardwareServices(self: *FullSystem, uptime_ms: u64) void {
        self.hw_services.poll(&self.runtime, uptime_ms, &self.settings_app.inner, &self.camera_app.inner, &self.dap_app.inner, &self.launcher_app.inner, &self.reader_app);
        self.wavec_hooks.poll(self, uptime_ms);
    }

    pub fn deinit(self: *FullSystem) void {
        self.runtime.deinit();
    }

    pub noinline fn tick(self: *FullSystem, dt_ms: u32) fw_os.TickResult {
        self.tick_count +|= 1;
        var on_launcher = if (self.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "launcher") else false;
        if (self.runtime.quick_shade_requested) {
            self.runtime.quick_shade_requested = false;
            const open_direct = self.input_wiring.open_shade_direct;
            self.input_wiring.open_shade_direct = false;
            if (on_launcher or open_direct) {
                // True system overlay: top-edge pull-down / Power hold opens QuickShade without calling goHome().
                const fl = self.runtime.compositor.frontlight;
                self.launcher_app.inner.shade.frontlight_warm_pct = fl.warm;
                self.launcher_app.inner.shade.frontlight_cool_pct = fl.cool;
                self.launcher_app.inner.handleAction(if (open_direct) .shade_open else .shade_toggle);
                self.runtime.compositor.dirty.markAll(.gc16);
            } else {
                // Status-bar tap outside Launcher exits to Home cleanly.
                self.launcher_app.inner.handleAction(.shade_close);
                self.runtime.goHome() catch {};
                on_launcher = true;
            }
        }
        self.runtime.compositor.setMiniPlayerSuppressed(on_launcher);
        return self.runtime.runTick(dt_ms);
    }

    pub fn launchApp(self: *FullSystem, id: []const u8) !void {
        _ = self.wavec_hooks.prepareFwappLaunch(self, id);
        try self.runtime.launchApp(id);
    }
};

var cpu0_system_storage: System = undefined;
/// Non-zero `.data` sentinel verified after `board.startup.initDataAndBss` at reset.
var cpu0_data_init_sentinel: u32 = 0x5241_3830;

var cpu0_clock: FreestandingClock = .{};

pub const renderDiagnosticBanner = cpu0_boot_hw.renderDiagnosticBanner;
const faultSpin = cpu0_boot_hw.faultSpin;
const makeFaultHandler = cpu0_boot_hw.makeFaultHandler;
const cpu0SysTickHandler = cpu0_boot_hw.cpu0SysTickHandler;

export fn ra8_cpu0_trap_fault_with_frame(kind_u8: u8, frame_sp: u32) callconv(.c) noreturn {
    const mmio = board.hal_mmio.HardwareMmio.bus();
    const kind: board.startup.FaultKind = std.enums.fromInt(board.startup.FaultKind, kind_u8) orelse .hard_fault;
    const boot_count: u32 = if (full_stack_enabled)
        (if (cpu0_system_storage.board_handles) |h| h.boot_control.total_boots else 0)
    else
        0;
    var pc: u32 = @truncate(@intFromPtr(&ra8_cpu0_trap_fault_with_frame));
    var lr: u32 = @truncate(@returnAddress());
    const sp: u32 = if (frame_sp != 0) frame_sp else cpu0_boot_hw.currentSp();
    if (builtin.cpu.arch == .thumb and cpu0_boot_hw.isValidExceptionFrameAddr(frame_sp)) {
        const frame: [*]const u32 = @ptrFromInt(frame_sp);
        lr = frame[5];
        pc = frame[6];
    }
    const rec = board.startup.faultTrap(mmio, .cpu0_m85, kind, boot_count, pc, lr, sp);
    cpu0_boot_hw.renderAndFlushFaultBanner(mmio, &cpu0_clock, @tagName(kind), rec.pc, rec.cfsr);
    faultSpin();
}

fn trapCpu0Fault(kind: board.startup.FaultKind) noreturn {
    ra8_cpu0_trap_fault_with_frame(@backingInt(kind), cpu0_boot_hw.currentSp());
}

pub fn bootCpu0() callconv(.c) noreturn {
    board.startup.writeMspLim(board.linker_contract.cpu0_stack_limit);
    cpu0_boot_hw.initCpu0RuntimeMemory();
    if (cpu0_data_init_sentinel != 0x5241_3830) trapCpu0Fault(.hard_fault);
    if (full_stack_enabled) {
        const cpacr_mmio = board.hal_mmio.HardwareMmio.bus();
        cpacr_mmio.write32(board.startup.scb_cpacr_addr, cpacr_mmio.read32(board.startup.scb_cpacr_addr) | board.startup.cpacr_fpu_full_access);
        cpacr_mmio.barrier();
        cpu0_clock.start(cpacr_mmio);
        cpu0_system_storage.init() catch faultSpin();

        var hw_chan = board.ipc_transport.SharedRpcChannel.cpu0Hardware();
        if (!hw_chan.isInitialized()) hw_chan.resetBoth();

        cpu0_system_storage.initHardware(board.hal_mmio.HardwareMmio.bus(), .{
            .run_selftest = false,
            .ospi_require_jedec = !use_emu_spi_display_bridge,
            .sdram_poll_limit = 1_000_000,
            .cpu1_release_poll_limit = 1_000_000,
            .epd_pwrgood_poll_limit = 200_000,
            .epd_pwrgood_timeout_ms = 30,
            .probes = board.board_init.hardwareProbes(),
            .clock_ctx = @ptrCast(&cpu0_clock),
            .clock_now_ms = FreestandingClock.nowMs,
            .clock_delay_ms = FreestandingClock.delayMs,
        }) catch {
            cpu0_boot_hw.renderAndFlushInitError(cpacr_mmio, &cpu0_clock, "HARDWARE INIT ERROR", "Board bring-up returned an error before entering OS.", "Verify power rails, clocks, and SDRAM.");
            faultSpin();
        };
        const mmio = board.hal_mmio.HardwareMmio.bus();
        cpu0_clock.restartAgt0(mmio);

        if (cpu0_system_storage.board_handles) |*h| {
            if (!h.isReady()) {
                cpu0_boot_hw.renderAndFlushInitError(mmio, &cpu0_clock, "BOARD BRING-UP HALTED", "A critical hardware bring-up check did not complete.", "Rails were rolled back to a safe state.");
                faultSpin();
            }
            if (h.isSafeMode()) {
                cpu0_system_storage.attachFreestandingDisplay();
                cpu0_boot_hw.runSafeModeBannerLoop(mmio, &cpu0_clock, cpu0_system_storage.runtime.compositor.framebuffer.?, h);
            }
        } else {
            faultSpin();
        }

        cpu0_system_storage.attachFreestandingDisplay();
        cpu0_system_storage.enableTouchHardware();
        const snap_ro: *const FullSystem.fw_os_audio.SharedSnapshot = @ptrFromInt(board.ipc_layout.seqlock_audio_snapshot.base);
        cpu0_system_storage.attachAudioIpc(hw_chan, snap_ro);
        cpu0_system_storage.pollHardwareTelemetry(mmio, cpu0_clock.now_ms);
        cpu0_system_storage.attachHardwareServices(mmio);
        cpu0_boot_hw.startCpu0SysTick(mmio);

        const mb_base = board.ipc_layout.mailbox_header.base;
        const cpu1_ready_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_ready");
        const cpu0_hb_addr = mb_base + @offsetOf(board.ipc_layout.MailboxHeader, "cpu0_heartbeat_ms");

        var pacer: hw_wavec_hooks.Cpu0LoopPacer = .{};
        var last_audio_ipc_ms: u64 = cpu0_clock.now_ms;
        while (true) {
            const touch_ev = cpu0_system_storage.pollTouchHardwareAt(cpu0_clock.now_ms);
            const btn_ev = cpu0_system_storage.pollButtonsHardwareAt(cpu0_clock.now_ms);
            cpu0_system_storage.pollFastHardwareServices(cpu0_clock.now_ms);
            pacer.accumulate(cpu0_clock.sampleDtMs(mmio, 16));
            const ipc_dt_ms: u32 = @intCast(@min(cpu0_clock.now_ms -| last_audio_ipc_ms, std.math.maxInt(u32)));
            last_audio_ipc_ms = cpu0_clock.now_ms;
            const dap_active = if (cpu0_system_storage.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, FullSystem.dap_mod.DapApp.app_id) else false;
            cpu0_system_storage.serviceAudioIpc((mmio.read32(cpu1_ready_addr) & 0xFFFF) != 0, if (dap_active) 0 else ipc_dt_ms);
            mmio.write32(cpu0_hb_addr, @truncate(cpu0_clock.now_ms));
            const has_work = touch_ev or btn_ev or cpu0_system_storage.tick_count == 0 or
                cpu0_system_storage.runtime.quick_shade_requested or cpu0_system_storage.runtime.compositor.dirty.isDirty();
            const step_opt = pacer.takeStepDt(has_work);
            const gov_dt_ms: u32 = if (step_opt) |step_dt| blk: {
                _ = cpu0_system_storage.tick(step_dt);
                break :blk step_dt;
            } else 0;
            pacer.accumulate(cpu0_clock.sampleDtMs(mmio, 0));
            mmio.write32(cpu0_hb_addr, @truncate(cpu0_clock.now_ms));
            cpu0_system_storage.pollFastHardwareServices(cpu0_clock.now_ms);
            const therm_alert_now = !board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.therm_alert_n).readHigh();
            if (pacer.pollTelemetryDue(gov_dt_ms, cpu0_system_storage.tick_count, step_opt != null, therm_alert_now != cpu0_system_storage.last_telemetry.therm_alert_active)) {
                cpu0_system_storage.pollHardwareTelemetry(mmio, cpu0_clock.now_ms);
                cpu0_system_storage.pollHardwareServices(cpu0_clock.now_ms);
            }
            mmio.write32(cpu0_hb_addr, @truncate(cpu0_clock.now_ms));
            _ = cpu0_system_storage.confirmBootHealthyIfReady(cpu0_clock.now_ms);
            pacer.accumulate(cpu0_clock.sampleDtMs(mmio, 0));
            const slept_ms = cpu0_system_storage.wavec_hooks.stepPowerGovernor(&cpu0_system_storage, mmio, gov_dt_ms, cpu0_clock.now_ms, touch_ev or btn_ev);
            if (slept_ms > 0) pacer.accumulate(cpu0_clock.noteSleepMs(mmio, slept_ms));
        }
    }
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
} ++ @as([7]*const anyopaque, @splat(@ptrCast(&faultSpin))) ++ [1]*const anyopaque{@ptrCast(&cpu0SysTickHandler)};

comptime {
    if (builtin.os.tag == .freestanding) {
        @export(&bootCpu0, .{ .name = "_start" });
        @export(&cpu0_vector_table, .{ .name = "g_cpu0_vectors", .section = ".vectors" });
    }
}

pub fn main() void {}

test {
    _ = cpu0_boot_hw;
    _ = in_place_init;
    _ = hw_services_mod;
    _ = hw_input_wiring;
    _ = hw_wavec_hooks;
}

test "Rev 1.1 HP_JACK_DET_44_N U459 polarity, touch clamping, RIIC0 RDRF/isolator guard, and sticky-touch timeout" {
    // Rev 1.1 U459 (SN74LVC1G14 inverting) -> active-LOW default; legacy SN74LVC1G17 -> explicit true.
    try std.testing.expect(!hp_jack_44_rev11_u459_active_high);
    try std.testing.expect(isHpJack44Inserted(false, hp_jack_44_rev11_u459_active_high));
    try std.testing.expect(!isHpJack44Inserted(true, hp_jack_44_rev11_u459_active_high));
    try std.testing.expect(!isHpJack44Inserted(false, true));
    try std.testing.expect(isHpJack44Inserted(true, true));
    try std.testing.expect(isHpJack35Inserted(false));
    try std.testing.expect(!isHpJack35Inserted(true));
    try std.testing.expectEqual(build_options.emu_bridges, use_emu_spi_display_bridge);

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
            if (off == board.hal_mmio.riic.off_icsr2) return board.hal_mmio.riic.icsr2_tdre | hw_input_wiring.riic_icsr2_rdrf;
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
            if (off == hw_input_wiring.riic_off_icmr3) {
                if ((val & hw_input_wiring.riic_icmr3_wait) != 0) s.saw_wait = true;
                if ((val & hw_input_wiring.riic_icmr3_ackbt) != 0) s.saw_nack = true;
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

        // Simulate active touch with out-of-bounds coords (0x0FFF) then missed release (TP_INT_N stays HIGH >= watchdog).
        tp_hw.rx_idx = 0;
        tp_hw.port_in[board.gpio.touch.int_n.port.bank] &= ~(@as(u32, 1) << board.gpio.touch.int_n.port.pin);
        _ = sys.pollTouchHardwareAt(1000);
        try std.testing.expect(sys.touch_down);
        tp_hw.port_in[board.gpio.touch.int_n.port.bank] |= (@as(u32, 1) << board.gpio.touch.int_n.port.pin);
        _ = sys.pollTouchHardwareAt(1500);
        try std.testing.expect(sys.touch_down); // still within 1200 ms gesture watchdog
        _ = sys.pollTouchHardwareAt(2300);
        try std.testing.expect(!sys.touch_down); // sticky touch cleared on missed release
    }
}

test "firmware identity and board BSP invariants" {
    try std.testing.expectEqualStrings("ra8-dap-ereader", firmware_name);
    try std.testing.expectEqualStrings("0.1.0", firmware_version);
    try std.testing.expectEqual(@as(usize, 199), board.pinmux.entries.len);
    try std.testing.expectEqual(@as(usize, 90), board.dedicated.balls.len);
    try std.testing.expectEqual(@as(usize, 25), board.linker_contract.all_partitions.len);
}

test "full cpu0 system wires active firmware libs, registers 6 apps, preserves 5 launcher tiles, and runs ticks" {
    if (!full_stack_enabled) return;

    try std.testing.expectEqual(@as(usize, 5), FullSystem.linked_library_count);

    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Verify all 5 first-party Launcher tiles survived initDefaultsInPlace.
    try std.testing.expectEqual(@as(usize, 5), sys.launcher_app.inner.reg.count);

    // QuickShade Clean Refresh and long-press section deep-link hooks route cleanly.
    sys.launcher_app.inner.handleAction(.shade_clean_refresh);
    try std.testing.expectEqual(@as(u32, 1), sys.input_wiring.clean_refreshes);
    sys.launcher_app.inner.handleAction(.{ .open_settings_section = .wifi });
    try std.testing.expectEqual(FullSystem.settings_mod.Section.wifi, sys.settings_app.inner.section);

    const app_ids = [_][]const u8{ "launcher", "reader", "dap", "camera", "settings", "files", "launcher" };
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

test "FreestandingClock.delayMsWithMmio waits full DWT/SysTick/AGT0 duration (>4096 spins) without skewing now_ms" {
    const MockClockHw = struct {
        dwt: u32 = 0,
        dwt_step: u32 = 0,
        syst_rvr: u32 = 0,
        syst_cvr: u32 = 0,
        syst_step: u32 = 0,
        agt_cnt: u16 = 32_767,
        agt_step: u16 = 0,
        reads: u32 = 0,

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{
                .ptr = self,
                .read8Fn = r8,
                .write8Fn = w8,
                .read16Fn = r16,
                .write16Fn = w16,
                .read32Fn = r32,
                .write32Fn = w32,
                .barrierFn = bar,
            };
        }
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(ptr: *anyopaque, addr: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (board.hal_mmio.timers.agtBase(0)) |agt_base| {
                if (addr == agt_base + board.hal_mmio.timers.off_agt) {
                    s.reads += 1;
                    if (s.agt_step > 0) {
                        if (s.agt_cnt >= s.agt_step) {
                            s.agt_cnt -= s.agt_step;
                        } else {
                            s.agt_cnt = @intCast(32_768 - (s.agt_step - s.agt_cnt));
                        }
                    }
                    return s.agt_cnt;
                }
            }
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == FreestandingClock.dwt_cyccnt_addr) {
                s.reads += 1;
                s.dwt +%= s.dwt_step;
                return s.dwt;
            }
            if (addr == FreestandingClock.syst_rvr_addr) return s.syst_rvr;
            if (addr == FreestandingClock.syst_cvr_addr) {
                s.reads += 1;
                if (s.syst_step > 0 and s.syst_rvr > 0) {
                    const period = s.syst_rvr + 1;
                    if (s.syst_cvr >= s.syst_step) {
                        s.syst_cvr -= s.syst_step;
                    } else {
                        s.syst_cvr = period - (s.syst_step - s.syst_cvr);
                    }
                }
                return s.syst_cvr;
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == FreestandingClock.dwt_cyccnt_addr) s.dwt = val;
        }
        fn bar(_: *anyopaque) void {}
    };

    // 1. DWT_CYCCNT active @ 200 cycles/read: 2 ms @ 960 MHz = 1,920,000 cycles = 9,600 reads (> 4096 cap!).
    //    Start near 32-bit wraparound and with sub_cycles = 600,000 to verify wrap + full duration.
    var dwt_hw: MockClockHw = .{ .dwt_step = 200 };
    var clk: FreestandingClock = .{};
    clk.start(dwt_hw.bus());
    dwt_hw.dwt = 0xFFFF_FE00;
    clk.last_cyccnt = dwt_hw.dwt;
    clk.sub_cycles = 600_000;
    clk.now_ms = 50;
    dwt_hw.reads = 0;

    clk.delayMsWithMmio(dwt_hw.bus(), 2);
    // Must NOT exit early at 4096 spins; must wait >= 9,600 reads (~2.0 ms @ 960 MHz).
    try std.testing.expect(dwt_hw.reads >= 9_600);
    try std.testing.expectEqual(@as(u64, 52), clk.now_ms);
    try std.testing.expect(clk.sub_cycles >= 600_000);

    // 2. SysTick down-counter fallback when DWT is stopped (10 ms reload @ 960 MHz, 500 cycles/read).
    var syst_hw: MockClockHw = .{
        .dwt_step = 0,
        .syst_rvr = 9_600_000 - 1,
        .syst_cvr = 500_000,
        .syst_step = 500,
    };
    var syst_clk: FreestandingClock = .{};
    syst_clk.start(syst_hw.bus());
    syst_hw.reads = 0;
    const syst_start_ms = syst_clk.now_ms;
    syst_clk.delayMsWithMmio(syst_hw.bus(), 3); // crosses SysTick 0->9,599,999 reload!
    try std.testing.expect(syst_clk.systick_seen and !syst_clk.dwt_seen);
    try std.testing.expect(syst_hw.reads >= 5_760);
    try std.testing.expectEqual(syst_start_ms + 3, syst_clk.now_ms);

    // 3. AGT0 (32.768 kHz LOCO) fallback when DWT and SysTick are stopped.
    var agt_hw: MockClockHw = .{ .agt_cnt = 100, .agt_step = 8 };
    var agt_clk: FreestandingClock = .{};
    agt_clk.start(agt_hw.bus());
    const agt_start_ms = agt_clk.now_ms;
    agt_clk.delayMsWithMmio(agt_hw.bus(), 5); // ~164 ticks -> wraps across 0->32,767
    try std.testing.expect(agt_clk.agt_seen and !agt_clk.dwt_seen and !agt_clk.systick_seen);
    try std.testing.expectEqual(agt_start_ms + 5, agt_clk.now_ms);

    // 4. Unclocked stub MMIO bus: returns cleanly after bounded probe without skewing now_ms.
    var stub_hw: MockClockHw = .{};
    var stub_clk: FreestandingClock = .{};
    stub_clk.start(stub_hw.bus());
    stub_clk.now_ms = 123;
    stub_clk.delayMsWithMmio(stub_hw.bus(), 50);
    try std.testing.expect(!stub_clk.hasHardwareClock());
    try std.testing.expectEqual(@as(u64, 123), stub_clk.now_ms);

    // 5. noteSleepMs: real silicon (DWT paused during WFI, AGT0 advanced 10 ms) advances now_ms by 10;
    //    emulator (DWT already advanced 10 ms alongside AGT0) never double-counts.
    dwt_hw.dwt_step = 0;
    const before_si = clk.now_ms;
    try std.testing.expectEqual(@as(u32, 10), clk.noteSleepMs(dwt_hw.bus(), 10));
    try std.testing.expectEqual(before_si + 10, clk.now_ms);

    dwt_hw.dwt +%= 9_600_000;
    const before_emu = clk.now_ms;
    try std.testing.expectEqual(@as(u32, 10), clk.noteSleepMs(dwt_hw.bus(), 10));
    try std.testing.expectEqual(before_emu + 10, clk.now_ms);

    // Coarse emulator AGT0 step (e.g. 37 ms reported while DWT measured 10 ms) must not inflate now_ms.
    dwt_hw.dwt +%= 9_600_000;
    const before_coarse = clk.now_ms;
    try std.testing.expectEqual(@as(u32, 10), clk.noteSleepMs(dwt_hw.bus(), 37));
    try std.testing.expectEqual(before_coarse + 10, clk.now_ms);
}

test "FullSystem.tick accepts dt_ms=0 cleanly without fabricating elapsed time" {
    if (!full_stack_enabled) return;
    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();
    const res = sys.tick(0);
    try std.testing.expectEqualStrings("launcher", res.active_app_id);
    try std.testing.expectEqual(@as(u32, 1), sys.tick_count);
}

test "serviceAudioIpc flushes pending volume/mute before stale SharedSnapshot sync" {
    if (!full_stack_enabled) return;
    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Shared loopback RPC channel between CPU0 client and an in-process CPU1 AudioDaemon.
    var pair: board.ipc_transport.LoopbackPair = .{};
    pair.init();
    const cpu0_chan = pair.cpu0Channel();
    var cpu1_chan = pair.cpu1Channel();

    var snapshot: FullSystem.fw_os_audio.SharedSnapshot = .{};
    sys.attachAudioIpc(cpu0_chan, &snapshot);

    const DaemonTransport = struct {
        fn send(ctx: *anyopaque, bytes: []const u8) FullSystem.fw_rpc.Transport.Error!void {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            ch.send(bytes) catch |err| return switch (err) {
                error.Full => error.LinkFull,
                error.Corrupted => error.BadMessage,
            };
        }
        fn receive(ctx: *anyopaque, into: []u8) FullSystem.fw_rpc.Transport.Error!usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.receive(into) catch |err| return switch (err) {
                error.Full => error.LinkFull,
                error.Corrupted => error.BadMessage,
            };
        }
        fn poll(ctx: *anyopaque) usize {
            const ch: *board.ipc_transport.SharedRpcChannel = @ptrCast(@alignCast(ctx));
            return ch.poll();
        }
        const vtable: FullSystem.fw_rpc.Transport.VTable = .{ .send = send, .receive = receive, .poll = poll };
    };

    var daemon_rx: [FullSystem.fw_os_audio.protocol.Env.max_frame]u8 = @splat(0);
    var daemon_tx: [FullSystem.fw_os_audio.protocol.Env.max_frame]u8 = @splat(0);
    var daemon = FullSystem.fw_os_audio.AudioDaemon.init(
        FullSystem.fw_os_audio.AudioPipeline.noop(),
        FullSystem.fw_os_audio.AmpHardware.noop(),
        .{},
        &snapshot,
    );
    daemon.attachRpc(.{ .ctx = @ptrCast(&cpu1_chan), .vtable = &DaemonTransport.vtable }, &daemon_rx);

    // Complete hello handshake and publish an initial baseline CPU1 snapshot (-40 half-dB, unmuted).
    sys.serviceAudioIpc(true, 0);
    daemon.tick(10, &daemon_tx, 0);
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    try std.testing.expect(sys.audio_client.isReady());

    // Simulate user pressing Volume Up (+4 steps) while CPU1 publishes a stale snapshot.
    const step_before = sys.dap_app.inner.dsp_state.volume.step;
    sys.dap_app.inner.handleAction(.{ .volume_up = 4 });
    const expected_step = sys.dap_app.inner.dsp_state.volume.step;
    try std.testing.expectEqual(step_before + 4, expected_step);
    const expected_atten: i16 = -@as(i16, sys.dap_app.inner.dsp_state.volume.attenuationHalfDb());

    // CPU1 republishes stale pre-command snapshot right before CPU0 services IPC.
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    // Pending command must be flushed and UI volume step must NOT be clobbered by stale snapshot.
    try std.testing.expectEqual(FullSystem.dap_mod.app.DaemonCommandKind.none, sys.dap_app.inner.last_command.kind);
    try std.testing.expectEqual(expected_step, sys.dap_app.inner.dsp_state.volume.step);

    // CPU1 processes the flushed command and publishes updated snapshot; CPU0 syncs cleanly.
    daemon.tick(20, &daemon_tx, 0);
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    try std.testing.expectEqual(expected_atten, daemon.buildStatus().volume_half_db);
    try std.testing.expectEqual(expected_step, sys.dap_app.inner.dsp_state.volume.step);

    // Verify Toggle Mute also survives a concurrent stale snapshot and propagates to CPU1.
    sys.dap_app.inner.handleAction(.toggle_mute);
    try std.testing.expect(sys.dap_app.inner.dsp_state.volume.muted);
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    try std.testing.expect(sys.dap_app.inner.dsp_state.volume.muted);
    daemon.tick(30, &daemon_tx, 0);
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    try std.testing.expect(daemon.buildStatus().muted);
    try std.testing.expectEqual(expected_atten, daemon.buildStatus().volume_half_db);
    try std.testing.expect(sys.dap_app.inner.dsp_state.volume.muted);
    try std.testing.expectEqual(expected_step, sys.dap_app.inner.dsp_state.volume.step);

    // Unmuting restores playback at the exact preserved volume step.
    sys.dap_app.inner.handleAction(.toggle_mute);
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    daemon.tick(40, &daemon_tx, 0);
    daemon.publishSnapshot();
    sys.serviceAudioIpc(true, 0);
    try std.testing.expect(!daemon.buildStatus().muted);
    try std.testing.expectEqual(expected_atten, daemon.buildStatus().volume_half_db);
    try std.testing.expect(!sys.dap_app.inner.dsp_state.volume.muted);
    try std.testing.expectEqual(expected_step, sys.dap_app.inner.dsp_state.volume.step);
}

test "pollHardwareTelemetry wraps telemetry_seq past u32 max and samples 3.5mm/4.4mm jack-detect GPIOs" {
    if (!full_stack_enabled) return;
    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    const MockTelHw = struct {
        port_in: [16]u32 = @splat(0),
        ipc_words: [8]u32 = @splat(0),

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
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr2) return s.port_in[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const tel_base = board.ipc_layout.mailbox_header.base + board.ipc_layout.telemetry_bridge_offset;
            if (addr >= tel_base and addr < tel_base + 32) {
                s.ipc_words[(addr - tel_base) / 4] = val;
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var hw: MockTelHw = .{};
    // Both jacks unplugged: 3.5mm SE (U444) and 4.4mm BAL (Rev 1.1 U459 SN74LVC1G14) active-LOW -> HIGH.
    hw.port_in[board.gpio.audio.hp_jack_det_35_n.port.bank] |= (@as(u32, 1) << board.gpio.audio.hp_jack_det_35_n.port.pin);
    hw.port_in[board.gpio.audio.hp_jack_det_44_n.port.bank] |= (@as(u32, 1) << board.gpio.audio.hp_jack_det_44_n.port.pin);

    sys.telemetry_seq = std.math.maxInt(u32);
    sys.pollHardwareTelemetry(hw.bus(), 60_000);
    // Must wrap past u32 max to 1 (skipping 0), never saturating.
    try std.testing.expectEqual(@as(u32, 1), sys.telemetry_seq);
    try std.testing.expectEqual(@as(u32, 2), hw.ipc_words[1]);
    try std.testing.expect(!sys.dap_app.inner.out_ctrl.env.se_jack_inserted);
    try std.testing.expect(!sys.dap_app.inner.out_ctrl.env.bal_jack_inserted);

    // Plug in both jacks: both 3.5mm SE and 4.4mm BAL active-LOW -> LOW.
    hw.port_in[board.gpio.audio.hp_jack_det_35_n.port.bank] &= ~(@as(u32, 1) << board.gpio.audio.hp_jack_det_35_n.port.pin);
    hw.port_in[board.gpio.audio.hp_jack_det_44_n.port.bank] &= ~(@as(u32, 1) << board.gpio.audio.hp_jack_det_44_n.port.pin);

    sys.pollHardwareTelemetry(hw.bus(), 120_000);
    try std.testing.expectEqual(@as(u32, 2), sys.telemetry_seq);
    try std.testing.expectEqual(@as(u32, 4), hw.ipc_words[1]);
    try std.testing.expect(sys.dap_app.inner.out_ctrl.env.se_jack_inserted);
    try std.testing.expect(sys.dap_app.inner.out_ctrl.env.bal_jack_inserted);
}

test "RpcTransportGlue surfaces corrupted ring indices as BadMessage instead of silent hang" {
    if (!full_stack_enabled) return;
    var pair: board.ipc_transport.LoopbackPair = .{};
    pair.init();
    var ch = pair.cpu0Channel();
    const wire: FullSystem.fw_rpc.Transport = .{
        .ctx = @ptrCast(&ch),
        .vtable = &FullSystem.RpcTransportGlue.vtable,
    };

    pair.evt_ctrl.head = board.ipc_transport.ring_capacity + 33;
    pair.evt_ctrl.tail = 0;
    try std.testing.expectEqual(@as(usize, 1), wire.poll());
    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.BadMessage, wire.receive(&buf));
    try std.testing.expectError(error.BadMessage, wire.send("hi"));
}

test "QuickShade acts as true system overlay without calling goHome, and clock anchor applies TZ offset" {
    if (!full_stack_enabled) return;
    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // Launch Reader and trigger QuickShade -> Reader MUST stay the active app!
    try sys.launchApp("reader");
    sys.runtime.quick_shade_requested = true;
    sys.input_wiring.open_shade_direct = true;
    _ = sys.tick(16);
    try std.testing.expectEqualStrings("reader", sys.runtime.apps.activeApp().?.id);
    try std.testing.expect(sys.launcher_app.inner.shade.open);

    // Render QuickShade overlay into a gray4 framebuffer and verify non-blank overlay pixels.
    const fb = try std.testing.allocator.alloc(u8, FullSystem.fb_gray4_bytes);
    defer std.testing.allocator.free(fb);
    @memset(fb, 0xFF);
    sys.renderQuickShadeOverlay(fb);
    var drawn_pixels: usize = 0;
    for (fb) |b| {
        if (b != 0xFF) drawn_pixels += 1;
    }
    try std.testing.expect(drawn_pixels > 500);

    // Diagnostic Safe Mode / Fault banner renders crisp readable non-blank pixels.
    @memset(fb, 0xFF);
    renderDiagnosticBanner(fb, "SAFE MODE - RECOVERY", "Fault: hard_fault PC=0x02001234", "Boots: 4", "Press Page Next to continue");
    var banner_pixels: usize = 0;
    for (fb) |b| {
        if (b != 0xFF) banner_pixels += 1;
    }
    try std.testing.expect(banner_pixels > 1000);

    // Clock anchor + timezone offset (honest 00:00+ when unconfigured; local HH:MM when configured).
    const base_hm = sys.computeClockHm(125 * 60_000);
    try std.testing.expectEqual(@as(u8, 2), base_hm.hour);
    try std.testing.expectEqual(@as(u8, 5), base_hm.minute);
    sys.setClockAnchor(1 * 60 + 30, -480); // 01:30 UTC - 8h -> 17:30 local
    const tz_hm = sys.computeClockHm(15 * 60_000); // +15 min -> 17:45
    try std.testing.expectEqual(@as(u8, 17), tz_hm.hour);
    try std.testing.expectEqual(@as(u8, 45), tz_hm.minute);
}

test "RA8FW-2554 + RA8FW-2441: FullSystem mounts/launches signed .fwapp without NotFound and camera AF/Flash settle cleanly" {
    var sys: FullSystem = undefined;
    try sys.init();
    defer sys.deinit();

    // 1. Sideloaded Ed25519-signed .fwapp verifies with release publisher key, mounts into fw_os, and launches!
    const Ed25519 = std.crypto.sign.Ed25519;
    var rel_seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("ra8-dap-ereader-release-publisher-v1", &rel_seed, .{});
    const rel_kp = try Ed25519.KeyPair.generateDeterministic(rel_seed);

    var pkg_buf: [1024]u8 = undefined;
    const code = [_]u8{ 0x00, 0x20, 0x70, 0x47 };
    const pkg = try board.app_installer.packTestPackage(&pkg_buf, .{
        .app_id = "hello.fwapp",
        .name = "Hello E-Reader",
        .app_version_major = 0,
        .app_version_minor = 1,
        .app_version_patch = 0,
        .permissions_mask = board.app_installer.CapMask.display | board.app_installer.CapMask.led,
        .code = &code,
        .signing_keypair = rel_kp,
    });

    const trust = board.app_installer.TrustMode{
        .allow_dev_packages = false,
        .trusted_pubkey = sys.wavec_hooks.trusted_keystore.primaryKey(),
        .extra_pubkeys = sys.wavec_hooks.trusted_keystore.keysSlice(),
    };
    const inst = try sys.wavec_hooks.app_registry.installPackageFromPath(pkg, trust, "/APPS/HELLO.FWAPP");
    try std.testing.expectEqual(board.app_installer.SignatureStatus.verified, inst.signature_status);
    try sys.launchApp("hello.fwapp");
    const fw_tick = sys.tick(16);
    try std.testing.expectEqualStrings("hello.fwapp", fw_tick.active_app_id);
    try std.testing.expect(sys.wavec_hooks.fwapp_slot.runtime.executed);
    try std.testing.expectEqual(@as(i32, 0), sys.wavec_hooks.fwapp_slot.runtime.last_rc);

    // 2. Camera tap-to-focus completes bounded DW9807 sweep cleanly (never permanently frozen in focusing).
    try sys.launchApp("camera");
    sys.camera_app.inner.sensor_ctrl.attachBackend(true);
    sys.camera_app.inner.onEnter();
    var preview: [FullSystem.camera_mod.CameraApp.preview_w * FullSystem.camera_mod.CameraApp.preview_h]u8 = @splat(96);
    for (0..FullSystem.camera_mod.CameraApp.preview_h) |y| {
        for (0..FullSystem.camera_mod.CameraApp.preview_w) |x| {
            preview[y * FullSystem.camera_mod.CameraApp.preview_w + x] = if (((x / 2) + (y / 2)) % 2 == 0) 220 else 30;
        }
    }
    sys.camera_app.inner.setPreviewFrame(&preview);
    sys.camera_app.inner.handleAction(.{ .tap_focus = .{ .x_pct = 50, .y_pct = 50 } });
    try std.testing.expectEqual(FullSystem.camera_mod.SensorState.focusing, sys.camera_app.inner.sensor_ctrl.state);
    for (0..12) |_| {
        _ = sys.tick(120);
    }
    try std.testing.expectEqual(FullSystem.camera_mod.SensorState.previewing, sys.camera_app.inner.sensor_ctrl.state);
    try std.testing.expectEqual(FullSystem.camera_mod.AfState.locked, sys.camera_app.inner.sensor_ctrl.af_state);
}
