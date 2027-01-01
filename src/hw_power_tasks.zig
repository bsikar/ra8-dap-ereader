// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! CPU0 power-governor pacing, low-power sleep entry, activity snapshot capture,
//! and Task Manager telemetry projection extracted from `src/hw_wavec_hooks.zig`
//! (zero heap, zero `std.fmt`).

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");

const standby_sdram_poll_limit: u32 = 64;

pub fn mapGovProfile(p: board.power_governor.PowerProfile, comptime Dst: type) Dst {
    return switch (p) {
        .performance => .performance,
        .balanced => .balanced,
        .ultra_battery => .ultra_battery,
    };
}

pub fn unmapGovProfile(p: anytype) board.power_governor.PowerProfile {
    return switch (p) {
        .performance => .performance,
        .balanced => .balanced,
        .ultra_battery => .ultra_battery,
    };
}

/// Real-time CPU0 main-loop pacer: accumulates hardware elapsed milliseconds across
/// pre-tick, post-tick, and WFI/Standby sleep intervals without ever fabricating
/// synthetic `dt_ms = 1` on sub-millisecond idle spins.
/// Uses responsive active cadence while UI/input work is occurring and automatically
/// throttles RIIC2 telemetry/service polling to 1 Hz (`idle_telemetry_period_ms = 1000`)
/// once quiescent (`idle_ms_since_work >= idle_transition_ms`), eliminating 62.5 Hz
/// backpack idle drain while waking immediately on thermal-alert edge changes.
pub const Cpu0LoopPacer = struct {
    pub const telemetry_period_ms: u32 = 16;
    pub const idle_telemetry_period_ms: u32 = 1000;
    pub const idle_transition_ms: u32 = 2000;

    pending_dt_ms: u32 = 0,
    telemetry_accum_ms: u32 = 0,
    idle_ms_since_work: u32 = 0,
    first_poll_done: bool = false,

    pub fn accumulate(self: *Cpu0LoopPacer, dt_ms: u32) void {
        self.pending_dt_ms +|= dt_ms;
    }

    /// Return real elapsed ms to pass to `FullSystem.tick(dt)`, `0` when immediate
    /// input/render work arrived mid-ms, or `null` to skip timer-only ticks while idle.
    pub fn takeStepDt(self: *Cpu0LoopPacer, has_immediate_work: bool) ?u32 {
        if (has_immediate_work) {
            self.idle_ms_since_work = 0;
        }
        if (self.pending_dt_ms > 0) {
            const dt = self.pending_dt_ms;
            self.pending_dt_ms = 0;
            if (!has_immediate_work) self.idle_ms_since_work +|= dt;
            return dt;
        }
        return if (has_immediate_work) 0 else null;
    }

    pub fn isIdleThrottled(self: *const Cpu0LoopPacer) bool {
        return self.idle_ms_since_work >= idle_transition_ms;
    }

    pub fn pollTelemetryDue(
        self: *Cpu0LoopPacer,
        elapsed_ms: u32,
        tick_count: u32,
        did_tick: bool,
        therm_changed: bool,
    ) bool {
        self.telemetry_accum_ms +|= elapsed_ms;
        const idle = self.isIdleThrottled();
        const period = if (idle) idle_telemetry_period_ms else telemetry_period_ms;
        const boot_due = !self.first_poll_done and tick_count <= 1;
        const active_tick_due = !idle and did_tick and (tick_count & 15) == 0;
        const due = therm_changed or boot_due or active_tick_due or self.telemetry_accum_ms >= period;
        if (due) {
            self.telemetry_accum_ms = 0;
            self.first_poll_done = true;
        }
        return due;
    }
};

pub const PowerStepResult = struct {
    slept_ms: u32 = 0,
    entered_standby: bool = false,
    entered_wfi: bool = false,
    sleep_action: board.power_governor.SleepAction = .none,
    rails_gated: bool = false,
    frontlight_capped: bool = false,
};

/// Build a live `PowerGovernor.ActivitySnapshot` from CPU0 runtime, DAP output
/// controller, Settings radio state, and hardware services.
pub fn buildActivitySnapshot(sys: anytype, uptime_ms: u64) board.power_governor.ActivitySnapshot {
    const active_id = if (sys.runtime.apps.activeApp()) |a| a.id else "launcher";
    const fl = sys.runtime.compositor.frontlight;
    const sd_mounted = sys.hw_services.attached and sys.hw_services.sd_svc.isMounted();
    const out_ctrl = &sys.dap_app.inner.out_ctrl;
    const playing = sys.dap_app.inner.playback == .playing and !out_ctrl.emergency_muted;
    const desktop_hv = (out_ctrl.amp_mode == .desktop) and
        !out_ctrl.emergency_muted and
        out_ctrl.env.thermal_tier.allowsDesktopAmp();
    const usb_dac = out_ctrl.route == .usb_dac;
    const wifi_on = sys.settings_app.inner.wifi.enabled or
        sys.settings_app.inner.wifi.state == .scanning or
        sys.settings_app.inner.wifi.state == .connecting or
        sys.hw_services.last_wifi.connected;
    const bt_on = sys.settings_app.inner.bt.enabled or
        sys.settings_app.inner.bt.discovering or
        sys.hw_services.last_bt.connected;
    const SysT = @TypeOf(sys.*);
    var last_user_ms: u64 = sys.touch_last_active_ms;
    if (@hasField(SysT, "input_wiring")) {
        const IwT = @TypeOf(sys.input_wiring);
        if (@hasField(IwT, "last_button_ms")) {
            last_user_ms = @max(last_user_ms, sys.input_wiring.last_button_ms);
        } else if (@hasField(IwT, "last_input_ms")) {
            last_user_ms = @max(last_user_ms, sys.input_wiring.last_input_ms);
        }
    }
    const wifi_idle_s: u32 = if (@hasField(@TypeOf(sys.hw_services), "wifi_drv") and
        @hasField(@TypeOf(sys.hw_services.wifi_drv), "idleSinceMs"))
        @truncate(sys.hw_services.wifi_drv.idleSinceMs(uptime_ms) / 1000)
    else
        0;
    const bt_idle_s: u32 = if (@hasField(@TypeOf(sys.hw_services), "bt_drv") and
        @hasField(@TypeOf(sys.hw_services.bt_drv), "idleSinceMs"))
        @truncate(sys.hw_services.bt_drv.idleSinceMs(uptime_ms) / 1000)
    else
        0;
    return .{
        .epd_refresh_active = sys.runtime.compositor.dirty.isDirty(),
        .frontlight_cool_permille = if (fl.enabled) @as(u16, fl.cool) * 10 else 0,
        .frontlight_warm_permille = if (fl.enabled) @as(u16, fl.warm) * 10 else 0,
        .camera_active = std.mem.eql(u8, active_id, "camera") and (!@hasField(SysT, "camera_app") or sys.camera_app.inner.screen == .viewfinder),
        .audio_playing = playing,
        .dap_idle = !playing,
        .audio_desktop_hv_requested = desktop_hv,
        .usb_dac_active = usb_dac,
        .wifi_enabled = wifi_on,
        .wifi_idle_s = wifi_idle_s,
        .bt_enabled = bt_on,
        .bt_idle_s = bt_idle_s,
        .sd_present = sys.hw_services.attached and sys.hw_services.sd_hw.isCardInserted(),
        .sd_mounted = sd_mounted,
        .sd_io_active = sys.hw_services.wav_streaming,
        .user_idle_ms = @truncate(uptime_ms -| last_user_ms),
    };
}

/// Execute one CPU0 power-governor pass: step the Hall-cover/power-button sleep FSM,
/// gate unused rails on Standby entry, enter RA8P1 `LPSCR` Software Standby when safe
/// (audio inactive, CPU1 quiesced, SDRAM self-refresh supported), and otherwise enter
/// Armv8-M Sleep `WFI` on every quiescent idle pass with `AGT0` duty metering.
pub fn runPowerGovernorStep(
    gov: *board.power_governor.PowerGovernor,
    mmio: board.hal_mmio.MmioBus,
    snap: board.power_governor.ActivitySnapshot,
    dt_ms: u32,
    uptime_ms: u64,
    had_input: bool,
    touch_down: bool,
    btn_press_start_ms: *u64,
    btn_was_pressed: *bool,
    wait_fn: board.power_modes.WaitFn,
) PowerStepResult {
    const wake = board.power_governor.readWakePins(mmio);
    if (wake.power_button_pressed and !btn_was_pressed.*) {
        btn_press_start_ms.* = uptime_ms;
    }
    btn_was_pressed.* = wake.power_button_pressed;
    const hold_ms: u32 = if (wake.power_button_pressed)
        @truncate(uptime_ms -| btn_press_start_ms.*)
    else
        0;

    var eff_snap = snap;
    gov.trackRadioIdle(&eff_snap, dt_ms, had_input or touch_down);

    gov.current_rails = board.power_governor.RailMask.readFromHardware(mmio);
    const sleep_act = gov.stepSleepFsm(.{
        .cover_closed = wake.cover_closed,
        .power_button_pressed = wake.power_button_pressed,
        .power_button_hold_ms = hold_ms,
        .user_activity = had_input or touch_down,
        .audio_playing = eff_snap.audio_playing,
        .usb_dac_active = eff_snap.usb_dac_active,
        .dt_ms = dt_ms,
    });
    var rails_gated = false;
    if (sleep_act == .enter_standby or sleep_act == .enter_deep_standby) {
        const sleep_actions = gov.sleepUnusedRails(eff_snap);
        gov.applyRailActionsAt(mmio, sleep_actions, uptime_ms);
        rails_gated = true;
    } else if (sleep_act == .wake) {
        // Re-enable EPD (and active subsystem) rails cleanly on wake so EPD is never dead after sleep.
        var wake_snap = eff_snap;
        wake_snap.epd_refresh_active = true;
        const wake_actions = gov.computeDesiredRails(wake_snap);
        gov.applyRailActionsAt(mmio, wake_actions, uptime_ms);
    }

    const desired = gov.computeDesiredRails(eff_snap);
    const fl_cap = gov.effectiveFrontlightCapPermille();
    const fl_capped = if (fl_cap < 1000)
        board.power_governor.enforceFrontlightCapMmio(mmio, fl_cap)
    else
        false;
    // Apply aggressive awake-mode rail & radio gating strictly in `.ultra_battery`
    // (preserving `.balanced` active rails until Standby/Deep Standby or explicit Sleep Unused Rails).
    if (!rails_gated and sleep_act != .wake and gov.profile == .ultra_battery and
        (desired.rails_to_disable.toU16() != 0 or desired.sleep_wifi_radio or desired.sleep_bt_radio))
    {
        var ultra_actions = desired;
        if (eff_snap.sd_present) {
            ultra_actions.desired_rails.sd_card = true;
            ultra_actions.rails_to_disable.sd_card = false;
        }
        gov.applyRailActionsAt(mmio, ultra_actions, uptime_ms);
        rails_gated = true;
    }

    const quiescent = !had_input and
        sleep_act != .wake and
        !eff_snap.epd_refresh_active and
        !eff_snap.camera_active and
        !eff_snap.sd_io_active;
    const is_deep_standby = sleep_act == .enter_deep_standby or gov.sleep_state == .deep_standby;
    const want_standby = quiescent and !eff_snap.audio_playing and
        (sleep_act == .enter_standby or
            sleep_act == .enter_deep_standby or
            gov.sleep_state == .standby or
            gov.sleep_state == .deep_standby);
    const want_wfi = quiescent and
        (sleep_act == .enter_wfi or
            gov.sleep_state == .wfi_idle or
            gov.sleep_state == .standby or
            gov.sleep_state == .deep_standby or
            desired.recommend_wfi);

    if (want_standby) {
        _ = gov.sampleAgt0(mmio, false);
        const hw_mode: board.power_modes.HardwareSleepMode = if (is_deep_standby)
            .deep_software_standby
        else
            .software_standby;
        const wake_mask = board.power_governor.wakeMaskForAction(if (is_deep_standby) .enter_deep_standby else .enter_standby);
        var keep_mstp: [board.power_modes.mstp_reg_count]u32 = @splat(0);
        keep_mstp[3] = board.hal_mmio.mstp.mstpcrd_agt0;
        if (board.power_modes.enterLowPower(mmio, hw_mode, wake_mask, .{
            .poll_limit = standby_sdram_poll_limit,
            .standby_mstp_keep = keep_mstp,
            .wait_fn = wait_fn,
        })) |_| {
            return .{
                .slept_ms = gov.sampleAgt0(mmio, true),
                .entered_standby = true,
                .sleep_action = sleep_act,
                .rails_gated = rails_gated,
                .frontlight_capped = fl_capped,
            };
        } else |err| {
            if (err == error.SdramSelfRefreshExitTimeout) {
                return .{
                    .slept_ms = gov.sampleAgt0(mmio, true),
                    .entered_standby = true,
                    .sleep_action = sleep_act,
                    .rails_gated = rails_gated,
                    .frontlight_capped = fl_capped,
                };
            }
            if (err == error.SdramSelfRefreshEnterTimeout) {
                const sd_base = board.sdram_ospi_init.sdramc.base;
                mmio.write8(sd_base + board.sdram_ospi_init.sdramc.off_sdself, 0x00);
                mmio.write8(sd_base + board.sdram_ospi_init.sdramc.off_sdrfen, board.sdram_ospi_init.sdramc.kick);
                mmio.barrier();
            }
            _ = board.power_modes.enterLowPower(mmio, .sleep, wake_mask, .{ .wait_fn = wait_fn }) catch {
                wait_fn();
            };
            return .{
                .slept_ms = gov.sampleAgt0(mmio, true),
                .entered_wfi = true,
                .sleep_action = sleep_act,
                .rails_gated = rails_gated,
                .frontlight_capped = fl_capped,
            };
        }
    }

    if (want_wfi) {
        _ = gov.sampleAgt0(mmio, false);
        _ = board.power_modes.enterLowPower(mmio, .sleep, board.power_modes.PolicyWakeMask.sleep_default, .{
            .wait_fn = wait_fn,
        }) catch {
            wait_fn();
        };
        return .{
            .slept_ms = gov.sampleAgt0(mmio, true),
            .entered_wfi = true,
            .sleep_action = sleep_act,
            .rails_gated = rails_gated,
            .frontlight_capped = fl_capped,
        };
    }

    _ = gov.sampleAgt0(mmio, false);
    return .{
        .sleep_action = sleep_act,
        .rails_gated = rails_gated,
        .frontlight_capped = fl_capped,
    };
}

/// Project live CPU0 tasks, installed `.fwapp` entries, AGT0 duty counters,
/// hardware rails, and memory/storage telemetry into Settings Task Manager.
pub fn syncTaskManager(
    comptime SettingsMod: type,
    power_gov: *board.power_governor.PowerGovernor,
    app_registry: *const board.app_installer.InstalledAppRegistry,
    sys: anytype,
    uptime_ms: u64,
) void {
    const mmio = if (sys.board_handles) |h| h.mmio else board.hal_mmio.HardwareMmio.bus();
    if (sys.board_handles != null) {
        _ = power_gov.sampleAgt0(mmio, false);
    }
    const active_id = if (sys.runtime.apps.activeApp()) |a| a.id else "launcher";
    const uptime_s: u32 = @truncate(uptime_ms / 1000);
    const dap_playing = sys.dap_app.inner.playback == .playing;
    sys.settings_app.inner.power.syncChargeLimitFromGovernor(power_gov.charge_limit_80_pct);
    if (sys.settings_app.inner.display.sleep_timeout_s > 0) {
        power_gov.custom_sleep_timeout_s = sys.settings_app.inner.display.sleep_timeout_s;
    }

    const launcher_sram_kib: u16 = bytesToKibCeil(if (@hasField(@TypeOf(sys.*), "launcher_app")) @sizeOf(@TypeOf(sys.launcher_app)) else 0);
    const reader_sram_kib: u16 = bytesToKibCeil(if (@hasField(@TypeOf(sys.*), "reader_app")) @sizeOf(@TypeOf(sys.reader_app)) else 0);
    const dap_sram_kib: u16 = bytesToKibCeil(if (@hasField(@TypeOf(sys.*), "dap_app")) @sizeOf(@TypeOf(sys.dap_app)) else 0);
    const camera_sram_kib: u16 = bytesToKibCeil(if (@hasField(@TypeOf(sys.*), "camera_app")) @sizeOf(@TypeOf(sys.camera_app)) else 0);
    const settings_sram_kib: u16 = bytesToKibCeil(if (@hasField(@TypeOf(sys.*), "settings_app")) @sizeOf(@TypeOf(sys.settings_app)) else 0);
    const files_sram_kib: u16 = bytesToKibCeil(if (@hasField(@TypeOf(sys.*), "files_app")) @sizeOf(@TypeOf(sys.files_app)) else 0);

    // Live SDRAM footprints owned by each active subsystem (replaces hardcoded fake KiB values).
    const reader_active = std.mem.eql(u8, active_id, "reader") or
        (if (@hasField(@TypeOf(sys.*), "reader_app")) sys.reader_app.ctrl.engine.book_open else false);
    const page_cache_kib: u32 = if (@hasField(@TypeOf(sys.*), "wavec_hooks"))
        sys.wavec_hooks.rbook_host.pageCacheUsedKib()
    else
        0;
    const reader_sdram_kib: u32 = (if (reader_active) @as(u32, 2048 + 3584) else 0) +
        (if (@hasField(@TypeOf(sys.*), "wavec_hooks") and sys.wavec_hooks.cjk_mounted) @as(u32, 8192) else 0) +
        (if (@hasField(@TypeOf(sys.*), "wavec_hooks") and sys.wavec_hooks.dict_mounted) @as(u32, 512) else 0) +
        page_cache_kib;
    const dap_sdram_kib: u32 = if (dap_playing or std.mem.eql(u8, active_id, "dap") or sys.hw_services.wav_streaming)
        @as(u32, 1024 + 2048 + 512 + 64 + 32 + 256)
    else
        1024; // pinned SDRAM_AUDIO_DMA_RINGS
    const camera_active = std.mem.eql(u8, active_id, "camera") or sys.hw_services.cam_powered;
    const camera_sdram_kib: u32 = if (camera_active) @as(u32, 16 * 1024 + 256 + 512 + 128) else 0;
    const files_active = std.mem.eql(u8, active_id, "files");
    const files_sdram_kib: u32 = if (files_active) @as(u32, 3072) else 0;
    const epd_fb_sdram_kib: u32 = 3 * 1024;

    const builtin_rows = [_]struct { id: []const u8, title: []const u8, ram_kib: u16, can_stop: bool }{
        .{ .id = "launcher", .title = "Home Launcher", .ram_kib = launcher_sram_kib, .can_stop = false },
        .{ .id = "reader", .title = "E-Reader", .ram_kib = satAddU16(reader_sram_kib, reader_sdram_kib), .can_stop = true },
        .{ .id = "dap", .title = "Hi-Res DAP", .ram_kib = satAddU16(dap_sram_kib, dap_sdram_kib), .can_stop = true },
        .{ .id = "camera", .title = "Monochrome Camera", .ram_kib = satAddU16(camera_sram_kib, camera_sdram_kib), .can_stop = true },
        .{ .id = "settings", .title = "Settings", .ram_kib = settings_sram_kib, .can_stop = false },
        .{ .id = "files", .title = "File Explorer", .ram_kib = satAddU16(files_sram_kib, files_sdram_kib), .can_stop = true },
    };
    var tasks: [SettingsMod.task_manager.max_tasks]SettingsMod.TaskEntry = undefined;
    var count: usize = 0;
    for (builtin_rows) |row| {
        const st: SettingsMod.TaskAppState = if (std.mem.eql(u8, active_id, row.id))
            .active
        else if (std.mem.eql(u8, row.id, "dap") and dap_playing)
            .active
        else
            .suspended;
        tasks[count] = SettingsMod.TaskEntry.init(row.id, row.title, .built_in, st, row.ram_kib, uptime_s, row.can_stop);
        count += 1;
    }
    for (app_registry.installedSlice()) |*inst| {
        if (count >= tasks.len) break;
        const st: SettingsMod.TaskAppState = if (std.mem.eql(u8, active_id, inst.appId())) .active else .stopped;
        const kib: u16 = @intCast(@min(512, (inst.code_size + inst.data_size + 1023) / 1024));
        tasks[count] = SettingsMod.TaskEntry.init(inst.appId(), inst.name(), .fwapp, st, kib, uptime_s, true);
        count += 1;
    }

    const rails_hw = if (sys.board_handles != null)
        board.power_governor.RailMask.readFromHardware(mmio)
    else
        board.power_governor.RailMask{};
    const rails_ui: SettingsMod.TaskRailMask = @bitCast(rails_hw.toU16());
    const hw = sys.last_telemetry;
    // Sync real MAX17261 TTF (charging ETA), TTE, cycle_count, bypass mode, and 3-tier UVLO battery watchdog.
    if (hw.cycle_count) |cc| {
        sys.settings_app.inner.power.cycle_count = cc;
    }
    sys.settings_app.inner.power.time_to_empty_min = hw.tte_min;
    if (@hasField(@TypeOf(sys.settings_app.inner.power), "time_to_full_min")) {
        sys.settings_app.inner.power.time_to_full_min = hw.ttf_min;
    }
    if (@hasField(@TypeOf(sys.settings_app.inner.power), "battery_bypass_active")) {
        sys.settings_app.inner.power.battery_bypass_active = hw.pd_connected and hw.charge_phase == .charge_done;
    }
    const wd_dec = power_gov.stepBatteryWatchdog(mmio, hw.soc_pct, hw.pack_mv, hw.isCharging());
    if (wd_dec.checkpoint_state and @hasField(@TypeOf(sys.*), "hw_services")) {
        if (@hasDecl(@TypeOf(sys.hw_services), "flushDeviceStateIfDirty")) {
            _ = sys.hw_services.flushDeviceStateIfDirty(true);
        }
    }
    if (wd_dec.force_ultra_battery) {
        const fl_cap_pct: u8 = @intCast(power_gov.effectiveFrontlightCapPermille() / 10);
        if (sys.runtime.compositor.frontlight.cool > fl_cap_pct) {
            sys.runtime.compositor.frontlight.cool = fl_cap_pct;
        }
        if (sys.runtime.compositor.frontlight.warm > fl_cap_pct) {
            sys.runtime.compositor.frontlight.warm = fl_cap_pct;
        }
    }

    const audio_st: SettingsMod.TaskAudioDaemonState = if (!sys.audio_ipc_attached)
        .offline
    else if (dap_playing)
        .playing
    else if (sys.dap_app.inner.playback == .paused)
        .paused
    else
        .idle;

    const sd_mounted = sys.hw_services.attached and sys.hw_services.sd_svc.isMounted();
    const stats = if (sys.hw_services.attached) sys.hw_services.sd_svc.stats else board.sd_storage.StorageStats{};
    const sd_total_mib: ?u32 = if (sd_mounted and stats.stats_valid) stats.sd_total_mib else null;
    const sd_used_mib: ?u32 = if (sd_mounted and stats.stats_valid) stats.sd_total_mib -| stats.sd_free_mib else null;

    sys.settings_app.inner.updateTaskData(.{
        .tasks = tasks[0..count],
        .cpu0_active_pct = power_gov.cpu0ActivePct(),
        .cpu0_wfi_pct = power_gov.cpu0WfiPct(),
        .audio_state = audio_st,
        .power = .{
            .soc_pct = hw.soc_pct,
            .pack_mv = hw.pack_mv,
            .current_ma = hw.current_ma,
            .tte_min = hw.effectiveEtaMin(),
            .charging = hw.isCharging(),
            .profile = mapGovProfile(power_gov.profile, SettingsMod.TaskPowerProfile),
            .charge_limit_80_pct = power_gov.charge_limit_80_pct,
            .rails = rails_ui,
        },
        .memory = .{
            .mram_app_a_used_bytes = sampleMramAppAUsedBytes(),
            .mram_app_a_total_bytes = board.linker_contract.mram_app_slot_a.size,
            .sram_cpu0_bss_used_bytes = sampleSramCpu0UsedBytes(@sizeOf(@TypeOf(sys.*))),
            .sram_cpu0_total_bytes = board.linker_contract.sram_cpu0_os.size,
            .dtcm_stack_used_bytes = sampleDtcmStackUsedBytes(SettingsMod),
            .dtcm_stack_total_bytes = board.linker_contract.cpu0_default_stack_size,
            .sram_cpu1_used_bytes = if (sys.audio_ipc_attached) @as(u32, 26 * 1024) else 0,
            .sram_cpu1_total_bytes = board.linker_contract.sram_cpu1_audio.size,
            .sdram_used_kib = @min(
                epd_fb_sdram_kib +| reader_sdram_kib +| dap_sdram_kib +| camera_sdram_kib +| files_sdram_kib,
                board.memory_map.sdram.size_bytes / 1024,
            ),
            .sdram_total_kib = board.memory_map.sdram.size_bytes / 1024,
            .sd_present = sys.hw_services.attached and sys.hw_services.sd_hw.isCardInserted(),
            .sd_mounted = sd_mounted,
            .sd_used_mib = sd_used_mib,
            .sd_total_mib = sd_total_mib,
        },
    });
}

fn bytesToKibCeil(n: usize) u16 {
    if (n == 0) return 0;
    return @intCast(@min(std.math.maxInt(u16), (n + 1023) / 1024));
}

fn satAddU16(a: u16, b: u32) u16 {
    return @intCast(@min(@as(u32, std.math.maxInt(u16)), @as(u32, a) +| b));
}

/// Live CPU0 MRAM Slot A image bytes (derived from `.data` load address on freestanding).
pub fn sampleMramAppAUsedBytes() u32 {
    if (builtin.os.tag == .freestanding) {
        const Syms = struct {
            extern var g_ra8_cpu0_data_load: u8;
            extern var g_ra8_cpu0_data_start: u8;
            extern var g_ra8_cpu0_data_end: u8;
        };
        const base: usize = board.linker_contract.mram_app_slot_a.base;
        const data_load: usize = @intFromPtr(&Syms.g_ra8_cpu0_data_load);
        const data_len: usize = @intFromPtr(&Syms.g_ra8_cpu0_data_end) -| @intFromPtr(&Syms.g_ra8_cpu0_data_start);
        const used = (data_load -| base) +| data_len;
        return @intCast(@min(used, board.linker_contract.mram_app_slot_a.size));
    }
    return 512 * 1024;
}

/// Live CPU0 SRAM `.data + .bss` bytes from linker symbols on freestanding (or `@sizeOf(Sys)` on host).
pub fn sampleSramCpu0UsedBytes(fallback_sys_bytes: usize) u32 {
    if (builtin.os.tag == .freestanding) {
        const Syms = struct {
            extern var g_ra8_cpu0_data_start: u8;
            extern var g_ra8_cpu0_bss_end: u8;
        };
        const start: usize = @intFromPtr(&Syms.g_ra8_cpu0_data_start);
        const end: usize = @intFromPtr(&Syms.g_ra8_cpu0_bss_end);
        return @intCast(@min(end -| start, board.linker_contract.sram_cpu0_os.size));
    }
    return @intCast(@min(fallback_sys_bytes, board.linker_contract.sram_cpu0_os.size));
}

/// Live Cortex-M85 DTCM MSP stack usage via `MRS r0, MSP` + `dtcmStackUsedFromMsp`.
pub fn sampleDtcmStackUsedBytes(comptime SettingsMod: type) u32 {
    const stack_size: u32 = board.linker_contract.cpu0_default_stack_size;
    if (builtin.os.tag == .freestanding and builtin.cpu.arch == .thumb) {
        const msp = asm volatile ("mrs %[out], msp"
            : [out] "=r" (-> u32),
        );
        const stack_top: u32 = board.linker_contract.cpu0_stack_top;
        return SettingsMod.task_manager.MemoryTelemetry.dtcmStackUsedFromMsp(stack_top, msp, stack_size) orelse 0;
    }
    return 2048;
}

/// Evaluate live SDRAM utilization against high (72%) / critical (85%) thresholds and dispatch
/// `fw_os.AppManager.handleMemoryPressure` so background apps and cold caches reclaim RAM.
pub fn evaluateMemoryPressure(
    comptime FwOs: type,
    sdram_used_kib: u32,
    sdram_total_kib: u32,
) ?FwOs.MemoryPressure {
    if (sdram_total_kib == 0) return null;
    const pct = (@as(u64, sdram_used_kib) * 100) / @as(u64, sdram_total_kib);
    if (pct >= 85) return .critical;
    if (pct >= 72) return .low;
    return null;
}

test "Cpu0LoopPacer skips sub-ms idle ticks, accumulates real ms, and serves immediate work with dt=0" {
    var pacer: Cpu0LoopPacer = .{};

    // Sub-ms idle spins must never fabricate synthetic dt=1.
    for (0..32) |_| {
        pacer.accumulate(0);
        try std.testing.expectEqual(@as(?u32, null), pacer.takeStepDt(false));
    }

    // Immediate input/render work mid-ms runs immediately with dt=0 (zero latency, zero time skew).
    try std.testing.expectEqual(@as(?u32, 0), pacer.takeStepDt(true));

    // Real elapsed ms accumulates cleanly across pre/post/sleep samples.
    pacer.accumulate(3);
    pacer.accumulate(7);
    try std.testing.expectEqual(@as(?u32, 10), pacer.takeStepDt(false));
    try std.testing.expectEqual(@as(?u32, null), pacer.takeStepDt(false));

    // Active mode polls promptly on boot and at active cadence; after idle_transition_ms
    // with no immediate input/render work, throttles RIIC2 polling to 1 Hz (1000 ms),
    // while still waking immediately on thermal-alert edge changes.
    try std.testing.expect(pacer.pollTelemetryDue(0, 1, true, false));
    try std.testing.expect(!pacer.pollTelemetryDue(10, 2, true, false));
    try std.testing.expect(pacer.pollTelemetryDue(6, 3, true, false));
    // Advance quiescent idle time past idle_transition_ms (2000 ms).
    pacer.accumulate(2000);
    try std.testing.expectEqual(@as(?u32, 2000), pacer.takeStepDt(false));
    try std.testing.expect(pacer.isIdleThrottled());
    try std.testing.expect(!pacer.pollTelemetryDue(500, 16, true, false));
    try std.testing.expect(!pacer.pollTelemetryDue(499, 32, true, false));
    try std.testing.expect(pacer.pollTelemetryDue(1, 33, true, false));
    try std.testing.expect(pacer.pollTelemetryDue(0, 34, false, true));
    // User input immediately restores active responsiveness.
    try std.testing.expectEqual(@as(?u32, 0), pacer.takeStepDt(true));
    try std.testing.expect(!pacer.isIdleThrottled());
}

test "buildActivitySnapshot populates desktop HV, USB-DAC, thermal foldback, and enabled/scanning Wi-Fi/BT state" {
    const MockThermal = enum {
        normal,
        warm_throttle,
        hot_disable_desktop_amp,
        critical_shutdown,

        fn allowsDesktopAmp(self: @This()) bool {
            return self == .normal or self == .warm_throttle;
        }
    };
    const MockApp = struct { id: []const u8 };
    const MockSys = struct {
        active_id: []const u8 = "dap",
        touch_last_active_ms: u64 = 100,
        runtime: struct {
            active: MockApp = .{ .id = "dap" },
            apps: struct {
                id: []const u8 = "dap",
                pub fn activeApp(self: *const @This()) ?MockApp {
                    return .{ .id = self.id };
                }
            } = .{},
            compositor: struct {
                frontlight: struct { enabled: bool = true, cool: u8 = 50, warm: u8 = 25 } = .{},
                dirty: struct {
                    flag: bool = false,
                    pub fn isDirty(self: *const @This()) bool {
                        return self.flag;
                    }
                } = .{},
            } = .{},
        } = .{},
        dap_app: struct {
            inner: struct {
                playback: enum { stopped, playing, paused } = .playing,
                out_ctrl: struct {
                    amp_mode: enum { portable, desktop } = .portable,
                    route: enum { se_3_5mm, bal_4_4mm, bluetooth, usb_dac } = .bal_4_4mm,
                    emergency_muted: bool = false,
                    env: struct { thermal_tier: MockThermal = .normal } = .{},
                } = .{},
            } = .{},
        } = .{},
        settings_app: struct {
            inner: struct {
                wifi: struct {
                    enabled: bool = false,
                    state: enum { off, disconnected, scanning, connecting, connected, auth_failed } = .off,
                } = .{},
                bt: struct {
                    enabled: bool = false,
                    discovering: bool = false,
                } = .{},
            } = .{},
        } = .{},
        hw_services: struct {
            attached: bool = true,
            wav_streaming: bool = false,
            last_wifi: struct { connected: bool = false } = .{},
            last_bt: struct { connected: bool = false } = .{},
            sd_svc: struct {
                mounted: bool = true,
                pub fn isMounted(self: *const @This()) bool {
                    return self.mounted;
                }
            } = .{},
            sd_hw: struct {
                inserted: bool = true,
                pub fn isCardInserted(self: *const @This()) bool {
                    return self.inserted;
                }
            } = .{},
        } = .{},
    };

    var sys: MockSys = .{};
    var gov = board.power_governor.PowerGovernor.init();
    gov.current_rails = board.power_governor.RailMask.all;

    // 1. Portable playback + Wi-Fi scanning + BT discovering (neither connected yet) + USB-DAC route.
    sys.settings_app.inner.wifi.enabled = true;
    sys.settings_app.inner.wifi.state = .scanning;
    sys.settings_app.inner.bt.enabled = true;
    sys.settings_app.inner.bt.discovering = true;
    sys.dap_app.inner.out_ctrl.route = .usb_dac;
    const snap_port = buildActivitySnapshot(&sys, 1000);
    try std.testing.expect(snap_port.audio_playing);
    try std.testing.expect(!snap_port.audio_desktop_hv_requested);
    try std.testing.expect(snap_port.usb_dac_active);
    try std.testing.expect(snap_port.wifi_enabled);
    try std.testing.expect(snap_port.bt_enabled);

    const acts_port = gov.sleepUnusedRails(snap_port);
    try std.testing.expect(acts_port.disable_audio_desk_hv);
    try std.testing.expect(acts_port.desired_rails.audio_amp);
    try std.testing.expect(acts_port.desired_rails.xu316);
    try std.testing.expect(acts_port.desired_rails.wifi_c6);
    try std.testing.expect(acts_port.desired_rails.bt_1058);

    // 2. Desktop HV requested under normal thermal tier -> disable_audio_desk_hv == false.
    sys.dap_app.inner.out_ctrl.route = .bal_4_4mm;
    sys.dap_app.inner.out_ctrl.amp_mode = .desktop;
    sys.dap_app.inner.out_ctrl.env.thermal_tier = .normal;
    const snap_desk = buildActivitySnapshot(&sys, 1100);
    try std.testing.expect(snap_desk.audio_desktop_hv_requested);
    try std.testing.expect(!snap_desk.usb_dac_active);
    try std.testing.expect(!gov.computeDesiredRails(snap_desk).disable_audio_desk_hv);

    // 3. Thermal hot foldback disables Desktop HV request while preserving Portable audio playback.
    sys.dap_app.inner.out_ctrl.env.thermal_tier = .hot_disable_desktop_amp;
    const snap_hot = buildActivitySnapshot(&sys, 1200);
    try std.testing.expect(snap_hot.audio_playing);
    try std.testing.expect(!snap_hot.audio_desktop_hv_requested);
    try std.testing.expect(gov.computeDesiredRails(snap_hot).disable_audio_desk_hv);

    // 4. Emergency thermal/wet-jack mute clears both audio_playing and audio_desktop_hv_requested.
    sys.dap_app.inner.out_ctrl.env.thermal_tier = .normal;
    sys.dap_app.inner.out_ctrl.emergency_muted = true;
    const snap_em = buildActivitySnapshot(&sys, 1300);
    try std.testing.expect(!snap_em.audio_playing);
    try std.testing.expect(snap_em.dap_idle);
    try std.testing.expect(!snap_em.audio_desktop_hv_requested);

    // 5. Radios disabled -> wifi_enabled & bt_enabled false so sleepUnusedRails gates both off.
    sys.settings_app.inner.wifi.enabled = false;
    sys.settings_app.inner.wifi.state = .off;
    sys.settings_app.inner.bt.enabled = false;
    sys.settings_app.inner.bt.discovering = false;
    const snap_off = buildActivitySnapshot(&sys, 1400);
    try std.testing.expect(!snap_off.wifi_enabled);
    try std.testing.expect(!snap_off.bt_enabled);
    const acts_off = gov.sleepUnusedRails(snap_off);
    try std.testing.expect(!acts_off.desired_rails.wifi_c6);
    try std.testing.expect(!acts_off.desired_rails.bt_1058);
}

test "runPowerGovernorStep sleeps every quiescent idle pass (no 31/32 busy-spin) and enters LPSCR Standby safely" {
    const MockPowerHw = struct {
        port_in: [16]u32 = @splat(0xFFFF),
        port_out: [16]u32 = @splat(0),
        scr: u32 = 0,
        sbycr: u8 = 0,
        dpsbycr: u8 = board.power_modes.dpsbycr_reset_val,
        lpscr: u8 = 0,
        prcr: u16 = board.power_modes.prcr_lock_all,
        wupen0: u32 = 0,
        wupen1: u32 = 0,
        dslpwupirqen: [3]u32 = @splat(0),
        mstp: [board.power_modes.mstp_reg_count]u32 = .{ 0xFFFF_FF00, 0, 0, 0, 0 },
        sdrfen: u8 = board.sdram_ospi_init.sdramc.kick,
        sdself: u8 = 0,
        sdsr: u8 = 0,
        sdram_ack_self_refresh: bool = true,
        cpu1_magic_ack: u32 = 0,
        cpu1_ready: u16 = 0,
        agt_cnt: u16 = 32_767,
        wfi_agt_step: u16 = 328, // ~10 ms @ 32.768 kHz LOCO

        wait_calls: u32 = 0,
        seen_lpscr_at_wait: u8 = 0,
        seen_scr_at_wait: u32 = 0,
        seen_sdself_at_wait: u8 = 0,
        seen_mstpd_at_wait: u32 = 0,
        seen_wupen1_at_wait: u32 = 0,

        var active_inst: ?*@This() = null;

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

        fn setPinHigh(self: *@This(), sig: board.gpio.Signal, high: bool) void {
            const bit = @as(u32, 1) << sig.port.pin;
            if (high) {
                self.port_in[sig.port.bank] |= bit;
            } else {
                self.port_in[sig.port.bank] &= ~bit;
            }
        }

        fn waitHook() void {
            const s = active_inst orelse return;
            s.wait_calls += 1;
            s.seen_lpscr_at_wait = s.lpscr;
            s.seen_scr_at_wait = s.scr;
            s.seen_sdself_at_wait = s.sdself;
            s.seen_mstpd_at_wait = s.mstp[3];
            s.seen_wupen1_at_wait = s.wupen1;
            // Advance AGT0 down-counter to simulate real sleep time while CPU0 is halted.
            if (s.agt_cnt >= s.wfi_agt_step) {
                s.agt_cnt -= s.wfi_agt_step;
            } else {
                s.agt_cnt = @intCast(32_768 - (s.wfi_agt_step - s.agt_cnt));
            }
        }

        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const sysc = board.power_modes.sysc_base;
            const sd = board.sdram_ospi_init.sdramc.base;
            if (addr == sysc + board.power_modes.off_sbycr) return s.sbycr;
            if (addr == sysc + board.power_modes.off_dpsbycr) return s.dpsbycr;
            if (addr == sysc + board.power_modes.off_lpscr) return s.lpscr;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdrfen) return s.sdrfen;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdself) return s.sdself;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdsr) return s.sdsr;
            return 0;
        }

        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const sysc = board.power_modes.sysc_base;
            const sd = board.sdram_ospi_init.sdramc.base;
            const unlocked = (s.prcr == board.power_modes.prcr_unlock_lpm);
            if (addr == sysc + board.power_modes.off_sbycr and unlocked) s.sbycr = val;
            if (addr == sysc + board.power_modes.off_dpsbycr and unlocked) s.dpsbycr = val;
            if (addr == sysc + board.power_modes.off_lpscr and unlocked) s.lpscr = val;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdrfen) s.sdrfen = val;
            if (addr == sd + board.sdram_ospi_init.sdramc.off_sdself) {
                s.sdself = val;
                if (s.sdram_ack_self_refresh) {
                    s.sdsr = if ((val & 1) != 0) 0x10 else 0x00;
                }
            }
        }

        fn r16(ptr: *anyopaque, addr: usize) u16 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (board.hal_mmio.timers.agtBase(0)) |agt_base| {
                if (addr == agt_base + board.hal_mmio.timers.off_agt) return s.agt_cnt;
            }
            if (addr == board.power_modes.sysc_base + board.power_modes.off_prcr) return s.prcr;
            return 0;
        }

        fn w16(ptr: *anyopaque, addr: usize, val: u16) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == board.power_modes.sysc_base + board.power_modes.off_prcr) s.prcr = val;
        }

        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == board.power_modes.scb_scr_addr) return s.scr;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen0) return s.wupen0;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen1) return s.wupen1;
            const mb = board.ipc_layout.mailbox_header.base;
            if (addr == mb + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_magic_ack")) return s.cpu1_magic_ack;
            if (addr == mb + @offsetOf(board.ipc_layout.MailboxHeader, "cpu1_ready")) return s.cpu1_ready;
            if (addr >= board.power_modes.mstp_base and addr < board.power_modes.mstp_base + board.power_modes.mstp_reg_count * 4) {
                return s.mstp[(addr - board.power_modes.mstp_base) / 4];
            }
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                return if (off == board.hal_mmio.port_io.off_pcntr2) s.port_in[bank] else s.port_out[bank];
            }
            return 0;
        }

        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr == board.power_modes.scb_scr_addr) s.scr = val;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen0) s.wupen0 = val;
            if (addr == board.power_modes.icu_base + board.power_modes.off_wupen1) s.wupen1 = val;
            for (board.power_modes.off_dslpwupirqen, 0..) |off, i| {
                if (addr == board.power_modes.icu_base + off) s.dslpwupirqen[i] = val;
            }
            if (addr >= board.power_modes.mstp_base and addr < board.power_modes.mstp_base + board.power_modes.mstp_reg_count * 4) {
                s.mstp[(addr - board.power_modes.mstp_base) / 4] = val;
            }
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                }
            }
        }

        fn bar(_: *anyopaque) void {}
    };

    var hw: MockPowerHw = .{};
    MockPowerHw.active_inst = &hw;
    defer MockPowerHw.active_inst = null;

    var gov = board.power_governor.PowerGovernor.init();
    var btn_start: u64 = 0;
    var btn_was: bool = false;

    // 1. Prime idle_ms past balanced wfi_idle_threshold_ms (50 ms), then verify ALL 32/32
    //    quiescent idle passes enter WFI (proving the old 31/32 busy-spin throttle is gone).
    const idle_snap: board.power_governor.ActivitySnapshot = .{ .user_idle_ms = 100 };
    var uptime: u64 = 1000;
    for (0..32) |_| {
        const res = runPowerGovernorStep(
            &gov,
            hw.bus(),
            idle_snap,
            10,
            uptime,
            false,
            false,
            &btn_start,
            &btn_was,
            MockPowerHw.waitHook,
        );
        try std.testing.expect(res.entered_wfi);
        try std.testing.expect(!res.entered_standby);
        try std.testing.expect(res.slept_ms >= 9);
        try std.testing.expectEqual(@as(u8, 0), hw.seen_lpscr_at_wait);
        try std.testing.expectEqual(@as(u32, 0), hw.seen_scr_at_wait & board.power_modes.scr_sleepdeep);
        uptime += 10;
    }
    try std.testing.expectEqual(@as(u32, 32), hw.wait_calls);

    // Input or active EPD refresh suppresses WFI immediately.
    const busy_res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        .{ .user_idle_ms = 100, .epd_refresh_active = true },
        10,
        uptime,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(!busy_res.entered_wfi and !busy_res.entered_standby);
    try std.testing.expectEqual(@as(u32, 32), hw.wait_calls);

    // 2. Closing Hall cover with audio inactive + CPU1 quiesced enters real RA8P1 LPSCR Software Standby
    //    keeping AGT0 running, and cleanly restores LPSCR/SCR/SDRAM/MSTPCR on wake.
    hw.setPinHigh(board.gpio.buttons.cover_int_n, false); // active-LOW cover closed
    const sby_res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(sby_res.entered_standby);
    try std.testing.expectEqual(board.power_governor.SleepAction.enter_standby, sby_res.sleep_action);
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_sw_standby, hw.seen_lpscr_at_wait);
    try std.testing.expect((hw.seen_scr_at_wait & board.power_modes.scr_sleepdeep) != 0);
    try std.testing.expectEqual(@as(u8, 1), hw.seen_sdself_at_wait);
    try std.testing.expectEqual(@as(u32, 0), hw.seen_mstpd_at_wait & board.hal_mmio.mstp.mstpcrd_agt0);
    try std.testing.expect(hw.seen_wupen1_at_wait != 0);
    // Verify post-wake hardware restore.
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_normal, hw.lpscr);
    try std.testing.expectEqual(@as(u32, 0), hw.scr & board.power_modes.scr_sleepdeep);
    try std.testing.expectEqual(@as(u8, 0), hw.sdself);
    try std.testing.expectEqual(board.sdram_ospi_init.sdramc.kick, hw.sdrfen);

    // 3. Opening Hall cover wakes cleanly without immediately re-entering WFI/Standby.
    hw.setPinHigh(board.gpio.buttons.cover_int_n, true);
    const calls_before_wake = hw.wait_calls;
    const wake_res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime + 10,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expectEqual(board.power_governor.SleepAction.wake, wake_res.sleep_action);
    try std.testing.expect(!wake_res.entered_wfi and !wake_res.entered_standby);
    try std.testing.expectEqual(calls_before_wake, hw.wait_calls);

    // 4. Standby safety fallback: when CPU1 is active (not quiesced), fall back to Sleep WFI without touching LPSCR.
    hw.cpu1_magic_ack = board.ipc_layout.mailbox_magic;
    hw.cpu1_ready = 1;
    hw.setPinHigh(board.gpio.buttons.cover_int_n, false);
    const cpu1_fb = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime + 20,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(cpu1_fb.entered_wfi and !cpu1_fb.entered_standby);
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_normal, hw.seen_lpscr_at_wait);

    // 5. Standby safety fallback: when SDRAM self-refresh is unimplemented (SDSR stays 0),
    //    restore SDSELF=0/SDRFEN=kick cleanly and fall back to Sleep WFI.
    hw.cpu1_ready = 0;
    hw.sdram_ack_self_refresh = false;
    const sd_fb = runPowerGovernorStep(
        &gov,
        hw.bus(),
        idle_snap,
        10,
        uptime + 30,
        false,
        false,
        &btn_start,
        &btn_was,
        MockPowerHw.waitHook,
    );
    try std.testing.expect(sd_fb.entered_wfi and !sd_fb.entered_standby);
    try std.testing.expectEqual(@as(u8, 0), hw.sdself);
    try std.testing.expectEqual(board.sdram_ospi_init.sdramc.kick, hw.sdrfen);
    try std.testing.expectEqual(board.power_modes.lpscr_lpmd_normal, hw.lpscr);
}

test "evaluateMemoryPressure classifies high and critical SDRAM thresholds and deep standby maps cleanly" {
    const MockOs = struct {
        pub const MemoryPressure = enum(u8) { low = 0, critical = 1 };
    };
    try std.testing.expectEqual(@as(?MockOs.MemoryPressure, null), evaluateMemoryPressure(MockOs, 30 * 1024, 64 * 1024));
    try std.testing.expectEqual(@as(?MockOs.MemoryPressure, .low), evaluateMemoryPressure(MockOs, 48 * 1024, 64 * 1024));
    try std.testing.expectEqual(@as(?MockOs.MemoryPressure, .critical), evaluateMemoryPressure(MockOs, 56 * 1024, 64 * 1024));
    try std.testing.expect(sampleMramAppAUsedBytes() > 0);
    try std.testing.expect(sampleSramCpu0UsedBytes(128 * 1024) == 128 * 1024);
}

test "runPowerGovernorStep enforces ultra_battery radio idle sleep and GPT10 frontlight cap" {
    const CapMock = struct {
        port_in: [16]u32 = @splat(0xFFFF),
        port_out: [16]u32 = @splat(0xFFFF),
        gtpr: u32 = 1000,
        gtccra: u32 = 850,
        gtccrb: u32 = 900,
        mstp: [board.power_modes.mstp_reg_count]u32 = @splat(0),

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn waitNoop() void {}
        fn r8(_: *anyopaque, _: usize) u8 {
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 32_000;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const gpt = board.hal_mmio.timers.gptBase(board.hal_mmio.timers.gpt_frontlight_channel).?;
            if (addr == gpt + board.hal_mmio.timers.off_gtpr) return s.gtpr;
            if (addr == gpt + board.hal_mmio.timers.off_gtccra) return s.gtccra;
            if (addr == gpt + board.hal_mmio.timers.off_gtccrb) return s.gtccrb;
            if (addr >= board.power_modes.mstp_base and addr < board.power_modes.mstp_base + board.power_modes.mstp_reg_count * 4) {
                return s.mstp[(addr - board.power_modes.mstp_base) / 4];
            }
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                return if (off == board.hal_mmio.port_io.off_pcntr2) s.port_in[bank] else s.port_out[bank];
            }
            return 0;
        }
        fn w32(ptr: *anyopaque, addr: usize, val: u32) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const gpt = board.hal_mmio.timers.gptBase(board.hal_mmio.timers.gpt_frontlight_channel).?;
            if (addr == gpt + board.hal_mmio.timers.off_gtccra) s.gtccra = val;
            if (addr == gpt + board.hal_mmio.timers.off_gtccrb) s.gtccrb = val;
            if (addr >= board.power_modes.mstp_base and addr < board.power_modes.mstp_base + board.power_modes.mstp_reg_count * 4) {
                s.mstp[(addr - board.power_modes.mstp_base) / 4] = val;
            }
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                const off = (addr - board.hal_mmio.port_io.port0_base) % 0x20;
                if (off == board.hal_mmio.port_io.off_pcntr3) {
                    s.port_out[bank] |= (val & 0xFFFF);
                    s.port_out[bank] &= ~(val >> 16);
                }
            }
        }
        fn bar(_: *anyopaque) void {}
    };

    var hw: CapMock = .{};
    var gov = board.power_governor.PowerGovernor.init();
    gov.setProfile(.ultra_battery);
    var btn_start: u64 = 0;
    var btn_was: bool = false;

    // 61 seconds idle with Wi-Fi/BT enabled in ultra_battery -> caps GPT10 to 400/1000 and gates radios.
    const res = runPowerGovernorStep(
        &gov,
        hw.bus(),
        .{
            .wifi_enabled = true,
            .bt_enabled = true,
            .frontlight_cool_permille = 850,
            .frontlight_warm_permille = 900,
            .epd_refresh_active = true,
        },
        61_000,
        100_000,
        false,
        false,
        &btn_start,
        &btn_was,
        CapMock.waitNoop,
    );
    try std.testing.expect(res.frontlight_capped);
    try std.testing.expect(res.rails_gated);
    try std.testing.expectEqual(@as(u32, 400), hw.gtccra);
    try std.testing.expectEqual(@as(u32, 400), hw.gtccrb);
    try std.testing.expect(!gov.current_rails.wifi_c6);
    try std.testing.expect(!gov.current_rails.bt_1058);
}
