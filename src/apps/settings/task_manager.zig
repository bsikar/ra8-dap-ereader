//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap 3-tab Task Manager & System Monitor (`Tasks | Power & Rails | Memory`)
//! accessible from `Settings -> System Monitor` and `QuickShade -> Tasks`.
//!
//! Uses `ui_gfx` (`RenderCtx`, `Theme.epaper_light`, baked AA fonts,
//! single-source `Layout` geometry) with strictly honest telemetry (`?T = null` -> `"--"`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fmt_text = @import("text.zig");

const Rect = ui_gfx.Rect;
const Color = ui_gfx.Color;
const RenderCtx = ui_gfx.RenderCtx;

pub const max_tasks: usize = 12;
pub const max_visible_rows: usize = 6;
pub const rail_count: usize = 9;
pub const memory_bar_count: usize = 6;

pub const Tab = enum(u8) {
    tasks = 0,
    power_rails = 1,
    memory = 2,
    pub fn label(self: Tab) []const u8 {
        return switch (self) {
            .tasks => "Tasks",
            .power_rails => "Power & Rails",
            .memory => "Memory",
        };
    }
};

pub const EntrySource = enum(u8) { settings_system_monitor = 0, quick_shade_tasks = 1 };

pub const AppState = enum(u8) {
    active = 0,
    paused = 1,
    suspended = 2,
    stopped = 3,
    pub fn label(self: AppState) []const u8 {
        return switch (self) {
            .active => "ACTIVE",
            .paused => "PAUSED",
            .suspended => "SUSPENDED",
            .stopped => "STOPPED",
        };
    }
};

pub const TaskKind = enum(u8) {
    built_in = 0,
    fwapp = 1,
    pub fn label(self: TaskKind) []const u8 {
        return switch (self) {
            .built_in => "SYS",
            .fwapp => ".fwapp",
        };
    }
};

pub const AudioDaemonState = enum(u8) {
    offline = 0,
    idle = 1,
    playing = 2,
    paused = 3,
    fault = 4,
    pub fn label(self: AudioDaemonState) []const u8 {
        return switch (self) {
            .offline => "OFFLINE",
            .idle => "IDLE",
            .playing => "PLAYING",
            .paused => "PAUSED",
            .fault => "FAULT",
        };
    }
};

/// Power profile selector values aligned bit-for-bit with `board.power_governor.PowerProfile`.
pub const PowerProfile = enum(u8) {
    performance = 0,
    balanced = 1,
    ultra_battery = 2,
    pub fn shortLabel(self: PowerProfile) []const u8 {
        return switch (self) {
            .performance => "Perf",
            .balanced => "Balanced",
            .ultra_battery => "Ultra",
        };
    }
    pub fn fullLabel(self: PowerProfile) []const u8 {
        return switch (self) {
            .performance => "Performance (10m sleep)",
            .balanced => "Balanced (WFI + auto-gate, 3m sleep)",
            .ultra_battery => "Ultra (40% FL cap, 60s sleep, 80% chg)",
        };
    }
};

/// Bit-for-bit aligned with `board.power_governor.RailMask` for all 9 switchable Rev 1.1 rails.
pub const RailMask = packed struct(u16) {
    epd_hv: bool = false,
    frontlight: bool = false,
    wifi_c6: bool = false,
    bt_1058: bool = false,
    audio_dig: bool = false,
    audio_amp: bool = false,
    camera: bool = false,
    sd_card: bool = false,
    xu316: bool = false,
    _reserved: u7 = 0,

    pub const labels: [rail_count][]const u8 = .{
        "EPD HV",
        "Frontlight",
        "Wi-Fi C6",
        "BT 1058",
        "Audio Dig",
        "Audio Amp",
        "Camera",
        "microSD",
        "XMOS XU316",
    };

    pub fn toU16(self: RailMask) u16 {
        return @as(u16, @bitCast(self)) & 0x01FF;
    }

    pub fn fromU16(bits: u16) RailMask {
        return @bitCast(bits & 0x01FF);
    }

    pub fn isOn(self: RailMask, idx: usize) bool {
        if (idx >= rail_count) return false;
        return ((self.toU16() >> @intCast(idx)) & 1) != 0;
    }

    pub fn activeCount(self: RailMask) u8 {
        return @popCount(self.toU16());
    }
};

/// Registered built-in or `.fwapp` task entry.
pub const TaskEntry = struct {
    id_buf: [24]u8 = @splat(0),
    id_len: u8 = 0,
    title_buf: [32]u8 = @splat(0),
    title_len: u8 = 0,
    kind: TaskKind = .built_in,
    state: AppState = .stopped,
    static_ram_kib: u16 = 0,
    last_active_uptime_s: ?u32 = null,
    can_stop: bool = true,

    pub fn init(app_id: []const u8, app_title: []const u8, kind: TaskKind, state: AppState, static_ram_kib: u16, last_active_uptime_s: ?u32, can_stop: bool) TaskEntry {
        var entry: TaskEntry = .{ .kind = kind, .state = state, .static_ram_kib = static_ram_kib, .last_active_uptime_s = last_active_uptime_s, .can_stop = can_stop };
        entry.id_len = copyTrunc(&entry.id_buf, app_id);
        entry.title_len = copyTrunc(&entry.title_buf, app_title);
        return entry;
    }

    pub fn id(self: *const TaskEntry) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn title(self: *const TaskEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn displayTitle(self: *const TaskEntry) []const u8 {
        const aid = self.id();
        if (std.mem.eql(u8, aid, "launcher")) return "Home Launcher";
        if (std.mem.eql(u8, aid, "reader")) return "E-Reader";
        if (std.mem.eql(u8, aid, "dap")) return "Music";
        if (std.mem.eql(u8, aid, "camera")) return "Camera";
        if (std.mem.eql(u8, aid, "files")) return "Files";
        if (std.mem.eql(u8, aid, "settings")) return "Settings";
        return self.title();
    }

    pub fn isProtectedSystem(self: *const TaskEntry) bool {
        if (!self.can_stop) return true;
        const aid = self.id();
        return std.mem.eql(u8, aid, "launcher") or std.mem.eql(u8, aid, "settings");
    }
};

/// Live `MAX17261` + power-governor telemetry snapshot (strictly honest `?T = null`).
pub const PowerTelemetry = struct {
    soc_pct: ?u8 = null,
    pack_mv: ?u16 = null,
    current_ma: ?i16 = null,
    tte_min: ?u16 = null,
    charging: bool = false,
    profile: PowerProfile = .balanced,
    charge_limit_80_pct: bool = false,
    rails: RailMask = .{},

    /// Honest derived pack power in milliwatts (`null` until both `pack_mv` and `current_ma` are sampled).
    pub fn packPowerMw(self: *const PowerTelemetry) ?i32 {
        const mv = self.pack_mv orelse return null;
        const ma = self.current_ma orelse return null;
        return @divTrunc(@as(i32, mv) * @as(i32, ma), 1000);
    }

    pub fn chargeVoltageMv(self: *const PowerTelemetry) u16 {
        return if (self.charge_limit_80_pct) 8200 else 8400;
    }
};

/// Live memory and storage telemetry across RA8P1 MRAM, SRAM, DTCM, SDRAM, and microSD.
/// Every `used` counter starts `null` (`"--"`) until genuinely sampled.
pub const MemoryTelemetry = struct {
    mram_app_a_used_bytes: ?u32 = null,
    mram_app_a_total_bytes: u32 = 896 * 1024,
    sram_cpu0_bss_used_bytes: ?u32 = null,
    sram_cpu0_total_bytes: u32 = (1024 * 1024) - 256,
    dtcm_stack_used_bytes: ?u32 = null,
    dtcm_stack_total_bytes: u32 = 32 * 1024,
    sram_cpu1_used_bytes: ?u32 = null,
    sram_cpu1_total_bytes: u32 = 64 * 1024,
    sdram_used_kib: ?u32 = null,
    sdram_total_kib: u32 = 64 * 1024,
    sd_present: bool = false,
    sd_mounted: bool = false,
    sd_used_mib: ?u32 = null,
    sd_total_mib: ?u32 = null,

    /// Derive live DTCM stack depth from Cortex-M85 `MSP` and stack top address.
    pub fn dtcmStackUsedFromMsp(stack_top: u32, current_msp: u32, stack_size: u32) ?u32 {
        if (current_msp == 0 or current_msp > stack_top or stack_size == 0) return null;
        return @min(stack_top - current_msp, stack_size);
    }
};

/// Zero-heap OS & hardware control hook invoked by Task Manager actions.
pub const TaskControlHook = struct {
    ctx: *anyopaque,
    switch_app: ?*const fn (*anyopaque, app_id: []const u8) bool = null,
    suspend_app: ?*const fn (*anyopaque, app_id: []const u8) bool = null,
    stop_app: ?*const fn (*anyopaque, app_id: []const u8) bool = null,
    set_profile: ?*const fn (*anyopaque, profile: PowerProfile) bool = null,
    set_charge_limit: ?*const fn (*anyopaque, limit_80_pct: bool) bool = null,
    sleep_unused_rails: ?*const fn (*anyopaque) bool = null,
    flush_caches: ?*const fn (*anyopaque) bool = null,
};

pub const TouchKind = enum(u8) { tap, drag };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const HitResult = enum(u8) {
    none,
    header_back,
    tab_selected,
    task_row_selected,
    task_switch,
    task_suspend,
    task_stop,
    task_page_prev,
    task_page_next,
    profile_selected,
    charge_limit_toggle,
    sleep_unused_rails,
    flush_caches,
};

/// Single-source visibility and hitbox predicate for the row Suspend button.
pub fn canSuspendTask(task: *const TaskEntry) bool {
    return task.state == .paused and !task.isProtectedSystem();
}

/// Single-source visibility and hitbox predicate for the row Stop button.
pub fn canStopTask(task: *const TaskEntry) bool {
    return !task.isProtectedSystem() and task.state != .stopped;
}

/// Stateful Task Manager & System Monitor controller (zero heap).
pub const TaskManagerApp = struct {
    pub const app_id: []const u8 = "task_manager";
    pub const app_title: []const u8 = "System Monitor";

    active_tab: Tab = .tasks,
    entry_source: EntrySource = .settings_system_monitor,
    back_requested: bool = false,

    tasks: [max_tasks]TaskEntry = @splat(.{}),
    task_count: usize = 0,
    selected_task: usize = 0,
    scroll_offset: usize = 0,

    cpu0_active_pct: ?u8 = null,
    cpu0_wfi_pct: ?u8 = null,
    audio_daemon_state: AudioDaemonState = .offline,

    power: PowerTelemetry = .{},
    memory: MemoryTelemetry = .{},
    hook: ?TaskControlHook = null,

    status_buf: [48]u8 = @splat(0),
    status_len: u8 = 0,

    pub fn init() TaskManagerApp {
        return .{};
    }
    pub fn openFrom(self: *TaskManagerApp, source: EntrySource, initial_tab: Tab) void {
        self.entry_source = source;
        self.active_tab = initial_tab;
        self.back_requested = false;
    }
    pub fn attachHook(self: *TaskManagerApp, hook: TaskControlHook) void {
        self.hook = hook;
    }
    pub fn clearTasks(self: *TaskManagerApp) void {
        self.task_count = 0;
        self.selected_task = 0;
        self.scroll_offset = 0;
    }
    pub fn registerTask(self: *TaskManagerApp, entry: TaskEntry) bool {
        if (entry.id_len == 0) return false;
        for (self.tasks[0..self.task_count]) |*existing| {
            if (std.mem.eql(u8, existing.id(), entry.id())) {
                existing.* = entry;
                return true;
            }
        }
        if (self.task_count >= max_tasks) return false;
        self.tasks[self.task_count] = entry;
        self.task_count += 1;
        return true;
    }
    pub fn updateCpuTelemetry(self: *TaskManagerApp, active_pct: ?u8, wfi_pct: ?u8, audio_state: AudioDaemonState) void {
        self.cpu0_active_pct = if (active_pct) |v| @min(v, 100) else null;
        self.cpu0_wfi_pct = if (wfi_pct) |v| @min(v, 100) else if (self.cpu0_active_pct) |a| (100 - a) else null;
        self.audio_daemon_state = audio_state;
    }
    pub fn updatePowerTelemetry(self: *TaskManagerApp, pwr: PowerTelemetry) void {
        self.power = pwr;
        if (self.power.soc_pct) |s| self.power.soc_pct = @min(s, 100);
    }
    pub fn updateMemoryTelemetry(self: *TaskManagerApp, mem: MemoryTelemetry) void {
        self.memory = mem;
    }
    pub fn selectTab(self: *TaskManagerApp, tab: Tab) void {
        self.active_tab = tab;
    }
    pub fn runningTaskCount(self: *const TaskManagerApp) usize {
        var n: usize = 0;
        for (self.tasks[0..self.task_count]) |t| {
            if (t.state == .active or t.state == .paused) n += 1;
        }
        return n;
    }
    pub fn statusMessage(self: *const TaskManagerApp) []const u8 {
        return self.status_buf[0..self.status_len];
    }
    fn setStatus(self: *TaskManagerApp, msg: []const u8) void {
        self.status_len = copyTrunc(&self.status_buf, msg);
    }

    pub fn switchTask(self: *TaskManagerApp, idx: usize) bool {
        if (idx >= self.task_count or self.tasks[idx].state == .active) return false;
        const target_id = self.tasks[idx].id();
        const ok = if (self.hook) |h| (if (h.switch_app) |f| f(h.ctx, target_id) else true) else true;
        if (!ok) {
            self.setStatus("Switch rejected");
            return false;
        }
        for (self.tasks[0..self.task_count], 0..) |*t, i| {
            if (i == idx) t.state = .active else if (t.state == .active) t.state = .paused;
        }
        self.selected_task = idx;
        self.setStatus("Switched task");
        return true;
    }

    pub fn clampScrollOffset(self: *TaskManagerApp, visible_rows: usize) void {
        if (visible_rows == 0 or self.task_count <= visible_rows) {
            self.scroll_offset = 0;
            return;
        }
        const max_off = self.task_count - visible_rows;
        if (self.scroll_offset > max_off) self.scroll_offset = max_off;
    }

    pub fn pagePrev(self: *TaskManagerApp, visible_rows: usize) bool {
        self.clampScrollOffset(visible_rows);
        if (visible_rows == 0 or self.scroll_offset == 0) return false;
        self.scroll_offset = self.scroll_offset -| visible_rows;
        return true;
    }

    pub fn pageNext(self: *TaskManagerApp, visible_rows: usize) bool {
        self.clampScrollOffset(visible_rows);
        if (visible_rows == 0 or self.task_count <= visible_rows) return false;
        const max_off = self.task_count - visible_rows;
        if (self.scroll_offset >= max_off) return false;
        self.scroll_offset = @min(self.scroll_offset + visible_rows, max_off);
        return true;
    }

    pub fn suspendTask(self: *TaskManagerApp, idx: usize) bool {
        if (idx >= self.task_count) return false;
        const t = &self.tasks[idx];
        if (!canSuspendTask(t)) return false;
        const ok = if (self.hook) |h| (if (h.suspend_app) |f| f(h.ctx, t.id()) else true) else true;
        if (!ok) {
            self.setStatus("Suspend rejected");
            return false;
        }
        t.state = .suspended;
        self.selected_task = idx;
        self.setStatus("Task suspended");
        return true;
    }

    pub fn stopTask(self: *TaskManagerApp, idx: usize) bool {
        if (idx >= self.task_count) return false;
        if (self.tasks[idx].isProtectedSystem()) {
            self.setStatus("Protected system task");
            return false;
        }
        const target_id = self.tasks[idx].id();
        const ok = if (self.hook) |h| (if (h.stop_app) |f| f(h.ctx, target_id) else true) else true;
        if (!ok) {
            self.setStatus("Stop rejected");
            return false;
        }
        self.tasks[idx].state = .stopped;
        self.selected_task = idx;
        self.setStatus("Task stopped");
        return true;
    }

    pub fn selectPowerProfile(self: *TaskManagerApp, profile: PowerProfile) bool {
        const ok = if (self.hook) |h| (if (h.set_profile) |f| f(h.ctx, profile) else true) else true;
        if (!ok) return false;
        self.power.profile = profile;
        if (profile == .ultra_battery) {
            self.power.charge_limit_80_pct = true;
        }
        self.setStatus("Power profile updated");
        return true;
    }

    pub fn toggleChargeLimit80(self: *TaskManagerApp) bool {
        const next_val = !self.power.charge_limit_80_pct;
        const ok = if (self.hook) |h| (if (h.set_charge_limit) |f| f(h.ctx, next_val) else true) else true;
        if (!ok) return false;
        self.power.charge_limit_80_pct = next_val;
        self.setStatus(if (next_val) "80% limit enabled (8200 mV)" else "100% charge enabled (8400 mV)");
        return true;
    }

    pub fn triggerSleepUnusedRails(self: *TaskManagerApp) bool {
        const ok = if (self.hook) |h| (if (h.sleep_unused_rails) |f| f(h.ctx) else true) else true;
        if (!ok) return false;
        self.setStatus("Unused rails gated");
        return true;
    }

    pub fn triggerFlushCaches(self: *TaskManagerApp) bool {
        const ok = if (self.hook) |h| (if (h.flush_caches) |f| f(h.ctx) else true) else true;
        if (!ok) {
            self.setStatus("Cache flush failed");
            return false;
        }
        self.setStatus("System caches flushed");
        return true;
    }
};

/// Single-source responsive layout shared by `draw` and `handleTouch` across
/// `1072x1408` E-Ink and compact (`480x800`) viewports.
pub const Layout = struct {
    viewport: Rect = .{},
    pad: u16 = 24,
    compact: bool = false,

    header: Rect = .{},
    header_back: Rect = .{},
    header_title: Rect = .{},

    tab_bar: Rect = .{},
    tab_rects: [3]Rect = @splat(.{}),

    // Tasks tab
    cpu_summary_card: Rect = .{},
    task_rows: [max_visible_rows]Rect = @splat(.{}),
    visible_rows: usize = 0,
    task_scrollbar: Rect = .{},
    task_prev_btn: Rect = .{},
    task_page_label: Rect = .{},
    task_next_btn: Rect = .{},

    // Power & Rails tab
    power_hero_card: Rect = .{},
    profile_card: Rect = .{},
    profile_pills: [3]Rect = @splat(.{}),
    charge_limit_card: Rect = .{},
    charge_limit_toggle: Rect = .{},
    rails_card: Rect = .{},
    rail_chips: [rail_count]Rect = @splat(.{}),
    sleep_rails_btn: Rect = .{},

    // Memory tab
    mem_cards: [memory_bar_count]Rect = @splat(.{}),
    flush_caches_btn: Rect = .{},

    pub fn compute(w: u16, h: u16) Layout {
        var lo = Layout{};
        if (w == 0 or h == 0) return lo;
        const root = Rect.init(0, 0, w, h);
        const compact = (w < 640 or h < 1000);
        const pad: u16 = if (w >= 640) 28 else 14;
        const card_w: u16 = w -| (pad * 2);

        lo.viewport = root;
        lo.pad = pad;
        lo.compact = compact;

        // Global header (`y=0..68`, standardized back pill `x=pad, y=14, h=40`)
        const hdr_split = root.splitTop(68);
        lo.header = hdr_split.top;
        if (w >= 180 and h >= 68) {
            lo.header_back = Rect.init(pad, 14, 136, 40).clamp(w, h);
        }
        const title_x: u16 = lo.header_back.right() +| 16;
        lo.header_title = Rect.init(title_x, 12, (w -| pad) -| title_x, 44).clamp(w, h);

        // 3-tab segmented bar (`Tasks | Power & Rails | Memory`)
        const tab_y: u16 = lo.header.bottom() +| 12;
        const tab_h: u16 = if (compact) 46 else 52;
        lo.tab_bar = Rect.init(pad, tab_y, card_w, tab_h).clamp(w, h);
        for (&lo.tab_rects, 0..) |*slot, i| {
            slot.* = lo.tab_bar.gridCell(3, 1, @intCast(i), 0, 10, 0);
        }

        const body_y: u16 = lo.tab_bar.bottom() +| (if (compact) @as(u16, 12) else 18);
        const body_h: u16 = h -| (body_y +| pad);
        const body = Rect.init(pad, body_y, card_w, body_h).clamp(w, h);

        // Tasks tab geometry (with bottom < Prev / Next > pagination footer and right vertical scrollbar)
        const sum_h: u16 = if (compact) 92 else 128;
        lo.cpu_summary_card = Rect.init(body.x, body.y, body.w, @min(sum_h, body.h)).clamp(w, h);
        const list_y: u16 = lo.cpu_summary_card.bottom() +| (if (compact) @as(u16, 10) else 16);
        const pager_h: u16 = if (compact) 40 else 48;
        const pager_gap: u16 = if (compact) 8 else 12;
        const pager_y: u16 = if (h > pad +| pager_h) h -| (pad +| pager_h) else list_y;
        const list_bottom_limit: u16 = if (pager_y > list_y +| pager_gap) pager_y -| pager_gap else h -| pad;
        const sb_w: u16 = if (body.w >= 260) 8 else 0;
        const sb_gap: u16 = if (sb_w > 0) 8 else 0;
        const list_w: u16 = body.w -| (sb_w +| sb_gap);
        const row_h: u16 = if (compact) 96 else 144;
        const row_gap: u16 = if (compact) 8 else 14;
        for (0..max_visible_rows) |ri| {
            const ry: u16 = list_y +| @as(u16, @intCast(ri)) *| (row_h +| row_gap);
            if (ry +| row_h > list_bottom_limit) break;
            lo.task_rows[ri] = Rect.init(body.x, ry, list_w, row_h).clamp(w, h);
            lo.visible_rows = ri + 1;
        }
        if (sb_w > 0 and lo.visible_rows > 0) {
            const sb_h: u16 = lo.task_rows[lo.visible_rows - 1].bottom() -| lo.task_rows[0].y;
            if (sb_h >= 24) {
                lo.task_scrollbar = Rect.init(body.right() -| sb_w, lo.task_rows[0].y, sb_w, sb_h).clamp(w, h);
            }
        }
        const pbtn_w: u16 = @min(@max(body.w / 4, 108), 180);
        if (lo.visible_rows > 0 and pager_y +| pager_h <= h and body.w >= pbtn_w *| 2 +| 56) {
            lo.task_prev_btn = Rect.init(body.x, pager_y, pbtn_w, pager_h).clamp(w, h);
            lo.task_next_btn = Rect.init(body.right() -| pbtn_w, pager_y, pbtn_w, pager_h).clamp(w, h);
            lo.task_page_label = Rect.init(
                lo.task_prev_btn.right() +| 8,
                pager_y,
                lo.task_next_btn.x -| (lo.task_prev_btn.right() +| 16),
                pager_h,
            ).clamp(w, h);
        }

        // Power & Rails tab geometry
        const gap: u16 = if (compact) 10 else 16;
        const hero_h: u16 = if (compact) 136 else 196;
        lo.power_hero_card = Rect.init(body.x, body.y, body.w, @min(hero_h, body.h)).clamp(w, h);
        const prof_y: u16 = lo.power_hero_card.bottom() +| gap;
        const prof_h: u16 = if (compact) 104 else 146;
        if (prof_y +| 40 <= h) {
            lo.profile_card = Rect.init(body.x, prof_y, body.w, @min(prof_h, h -| prof_y)).clamp(w, h);
            const pill_row = Rect.init(lo.profile_card.x +| 16, lo.profile_card.y +| (if (compact) @as(u16, 44) else 54), lo.profile_card.w -| 32, if (compact) 44 else 52).clamp(w, h);
            for (&lo.profile_pills, 0..) |*pr, idx| pr.* = pill_row.gridCell(3, 1, @intCast(idx), 0, 12, 0);
        }
        const lim_y: u16 = lo.profile_card.bottom() +| gap;
        const lim_h: u16 = if (compact) 68 else 82;
        if (lim_y +| 48 <= h) {
            lo.charge_limit_card = Rect.init(body.x, lim_y, body.w, @min(lim_h, h -| lim_y)).clamp(w, h);
            if (lo.charge_limit_card.w >= 160 and lo.charge_limit_card.h >= 48) {
                lo.charge_limit_toggle = Rect.init(lo.charge_limit_card.right() -| 114, lo.charge_limit_card.y +| (lo.charge_limit_card.h -| 44) / 2, 96, 44).clamp(w, h);
            }
        }
        const btn_h: u16 = if (compact) 52 else 64;
        const rails_y: u16 = lo.charge_limit_card.bottom() +| gap;
        const btn_y: u16 = if (h > pad +| btn_h) h -| (pad +| btn_h) else rails_y;
        const rails_avail: u16 = if (btn_y > rails_y +| gap) btn_y -| (rails_y +| gap) else 0;
        const rails_h: u16 = @min(rails_avail, if (compact) @as(u16, 224) else 348);
        if (rails_h >= 96) {
            lo.rails_card = Rect.init(body.x, rails_y, body.w, rails_h).clamp(w, h);
            const grid_top: u16 = lo.rails_card.y +| (if (compact) @as(u16, 36) else 52);
            const grid_r = Rect.init(lo.rails_card.x +| 16, grid_top, lo.rails_card.w -| 32, lo.rails_card.bottom() -| (grid_top +| 14)).clamp(w, h);
            for (&lo.rail_chips, 0..) |*chip, idx| chip.* = grid_r.gridCell(3, 3, @intCast(idx % 3), @intCast(idx / 3), 10, 10);
        }
        const sleep_y: u16 = lo.rails_card.bottom() +| gap;
        if (sleep_y +| btn_h <= h and !lo.rails_card.isEmpty()) {
            lo.sleep_rails_btn = Rect.init(body.x, sleep_y, body.w, btn_h).clamp(w, h);
        }

        // Memory tab geometry (6 stacked progress-bar cards + bottom Flush Caches button)
        if (!body.isEmpty()) {
            const m_gap: u16 = if (compact) 8 else 14;
            const flush_h: u16 = if (compact) 48 else 64;
            const flush_reserve: u16 = if (body.h > flush_h +| m_gap +| 280) flush_h +| m_gap else 0;
            const cards_avail: u16 = body.h -| flush_reserve;
            const total_gap: u16 = m_gap * @as(u16, memory_bar_count - 1);
            const card_h: u16 = @min((cards_avail -| total_gap) / memory_bar_count, if (compact) @as(u16, 100) else 156);
            if (card_h >= 44) {
                for (&lo.mem_cards, 0..) |*mc, idx| {
                    const my: u16 = body.y +| @as(u16, @intCast(idx)) *| (card_h +| m_gap);
                    mc.* = Rect.init(body.x, my, body.w, card_h).clamp(w, h);
                }
                const last_bot = lo.mem_cards[memory_bar_count - 1].bottom();
                const fy: u16 = last_bot +| m_gap;
                if (flush_reserve > 0 and fy +| flush_h <= h) {
                    lo.flush_caches_btn = Rect.init(body.x, fy, body.w, flush_h).clamp(w, h);
                }
            }
        }

        return lo;
    }

    pub fn taskRowButtons(self: *const Layout, row_idx: usize) struct { switch_btn: Rect, suspend_btn: Rect, stop_btn: Rect } {
        if (row_idx >= self.visible_rows) return .{ .switch_btn = .{}, .suspend_btn = .{}, .stop_btn = .{} };
        const rr = self.task_rows[row_idx];
        if (rr.isEmpty()) return .{ .switch_btn = .{}, .suspend_btn = .{}, .stop_btn = .{} };
        const bar: Rect = if (self.compact)
            Rect.init(rr.x +| 12, rr.bottom() -| 42, rr.w -| 24, 34)
        else
            Rect.init(rr.right() -| 420, rr.y +| (rr.h -| 48) / 2, 404, 48);
        return .{
            .switch_btn = bar.gridCell(3, 1, 0, 0, 10, 0),
            .suspend_btn = bar.gridCell(3, 1, 1, 0, 10, 0),
            .stop_btn = bar.gridCell(3, 1, 2, 0, 10, 0),
        };
    }
};

/// Single-source touch hit-testing shared with `draw`.
pub fn handleTouch(app: *TaskManagerApp, vw: u16, vh: u16, input: TouchInput) HitResult {
    if (vw == 0 or vh == 0 or input.kind != .tap) return .none;
    const lo = Layout.compute(vw, vh);

    if (lo.header_back.contains(input.x, input.y)) {
        app.back_requested = true;
        return .header_back;
    }

    const tabs = [_]Tab{ .tasks, .power_rails, .memory };
    for (lo.tab_rects, 0..) |tr, idx| {
        if (tr.contains(input.x, input.y)) {
            app.selectTab(tabs[idx]);
            return .tab_selected;
        }
    }

    switch (app.active_tab) {
        .tasks => {
            app.clampScrollOffset(lo.visible_rows);
            if (lo.visible_rows > 0 and app.task_count > lo.visible_rows) {
                if (!lo.task_prev_btn.isEmpty() and lo.task_prev_btn.contains(input.x, input.y)) {
                    if (app.pagePrev(lo.visible_rows)) return .task_page_prev;
                    return .none;
                }
                if (!lo.task_next_btn.isEmpty() and lo.task_next_btn.contains(input.x, input.y)) {
                    if (app.pageNext(lo.visible_rows)) return .task_page_next;
                    return .none;
                }
                if (!lo.task_scrollbar.isEmpty() and lo.task_scrollbar.contains(input.x, input.y)) {
                    const max_off = app.task_count - lo.visible_rows;
                    const rel: u32 = input.y -| lo.task_scrollbar.y;
                    const h: u32 = @max(lo.task_scrollbar.h, 1);
                    const step: u32 = (rel * @as(u32, @intCast(max_off + 1))) / h;
                    const next_off: usize = @min(@as(usize, step), max_off);
                    const prev_off = app.scroll_offset;
                    app.scroll_offset = next_off;
                    if (next_off != prev_off) {
                        return if (next_off > prev_off) .task_page_next else .task_page_prev;
                    }
                    return .none;
                }
            }
            var vis: usize = 0;
            while (vis < lo.visible_rows and app.scroll_offset + vis < app.task_count) : (vis += 1) {
                const task_idx = app.scroll_offset + vis;
                const task = &app.tasks[task_idx];
                const btns = lo.taskRowButtons(vis);
                if (task.state != .active and btns.switch_btn.contains(input.x, input.y)) {
                    _ = app.switchTask(task_idx);
                    return .task_switch;
                }
                if (canSuspendTask(task) and btns.suspend_btn.contains(input.x, input.y)) {
                    _ = app.suspendTask(task_idx);
                    return .task_suspend;
                }
                if (canStopTask(task) and btns.stop_btn.contains(input.x, input.y)) {
                    _ = app.stopTask(task_idx);
                    return .task_stop;
                }
                if (lo.task_rows[vis].contains(input.x, input.y)) {
                    app.selected_task = task_idx;
                    return .task_row_selected;
                }
            }
        },
        .power_rails => {
            const profiles = [_]PowerProfile{ .performance, .balanced, .ultra_battery };
            for (lo.profile_pills, 0..) |pr, idx| {
                if (pr.contains(input.x, input.y)) {
                    _ = app.selectPowerProfile(profiles[idx]);
                    return .profile_selected;
                }
            }
            if (lo.charge_limit_toggle.contains(input.x, input.y)) {
                _ = app.toggleChargeLimit80();
                return .charge_limit_toggle;
            }
            if (lo.sleep_rails_btn.contains(input.x, input.y)) {
                _ = app.triggerSleepUnusedRails();
                return .sleep_unused_rails;
            }
        },
        .memory => {
            if (!lo.flush_caches_btn.isEmpty() and lo.flush_caches_btn.contains(input.x, input.y)) {
                _ = app.triggerFlushCaches();
                return .flush_caches;
            }
        },
    }
    return .none;
}

/// Render the 3-tab Task Manager & System Monitor into `ctx` (`Theme.epaper_light`).
pub fn draw(app: *const TaskManagerApp, ctx: RenderCtx) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    ctx.surf.clear(ctx.theme.bg);
    if (w == 0 or h == 0) return;
    const lo = Layout.compute(w, h);

    drawHeader(app, ctx, &lo);
    drawTabs(app, ctx, &lo);
    switch (app.active_tab) {
        .tasks => drawTasksTab(app, ctx, &lo),
        .power_rails => drawPowerRailsTab(app, ctx, &lo),
        .memory => drawMemoryTab(app, ctx, &lo),
    }
}

fn drawHeader(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    ctx.surf.fillRect(lo.header, th.surface);
    ui_gfx.drawRule(ctx.surf, 0, lo.header.bottom() -| 1, lo.header.w, th.border_strong, false);
    if (!lo.header_back.isEmpty()) {
        ui_gfx.chrome.drawBackPill(ctx, lo.header_back, "Back");
    }
    const role: ui_gfx.FontRole = if (lo.compact) .body else .heading;
    const has_status = app.statusMessage().len > 0;
    const status_w: u16 = if (lo.compact) 160 else 320;
    const title_r = if (has_status and lo.header_title.w > status_w +| 80)
        Rect.init(lo.header_title.x, lo.header_title.y, lo.header_title.w -| (status_w +| 8), lo.header_title.h)
    else
        lo.header_title;
    txt(ctx, title_r, role, TaskManagerApp.app_title, .left, th.ink, th.surface);
    if (has_status and lo.header.w >= 360) {
        const sr = Rect.init(lo.header.right() -| (lo.pad +| status_w), 16, status_w, 36);
        const rad = @min(th.radius_pill, sr.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, sr, rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, sr, rad, 1, th.border_strong);
        txt(ctx, sr.insetXY(10, 0), .caption, app.statusMessage(), .center, th.ink, th.bg);
    }
}

fn drawTabs(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const tabs = [_]Tab{ .tasks, .power_rails, .memory };
    for (tabs, 0..) |tab, idx| {
        const r = lo.tab_rects[idx];
        const active = (app.active_tab == tab);
        drawPillBtn(ctx, r, if (lo.compact) .caption else .body, tab.label(), active, th.bg);
    }
}

const BtnStyle = enum(u8) { primary, secondary, disabled };

fn drawRowActionBtn(ctx: RenderCtx, r: Rect, label: []const u8, style: BtnStyle, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill_c = switch (style) {
        .primary => th.accent,
        .secondary => bg_surface,
        .disabled => th.surface,
    };
    const fg_c = switch (style) {
        .primary => th.accent_fg,
        .secondary => th.ink,
        .disabled => th.muted,
    };
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (style == .secondary) {
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    } else if (style == .disabled) {
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 1, th.border);
    }
    txt(ctx, r.insetXY(6, 0), .caption, label, .center, fg_c, fill_c);
}

fn drawVerticalScrollbar(ctx: RenderCtx, track: Rect, offset: usize, visible: usize, total: usize) void {
    if (track.isEmpty() or track.w < 4 or track.h < 24 or total <= visible or visible == 0) return;
    const th = ctx.theme;
    const rad = track.w / 2;
    ui_gfx.fillRoundedRect(ctx.surf, track, rad, th.track);
    const thumb_h: u16 = @max(@as(u16, @intCast((@as(u32, track.h) * @as(u32, @intCast(visible))) / @as(u32, @intCast(total)))), 24);
    const travel: u16 = track.h -| thumb_h;
    const max_off = total - visible;
    const clamped_off = @min(offset, max_off);
    const thumb_y: u16 = track.y +| @as(u16, @intCast((@as(u32, travel) * @as(u32, @intCast(clamped_off))) / @as(u32, @intCast(max_off))));
    ui_gfx.fillRoundedRect(ctx.surf, Rect.init(track.x, thumb_y, track.w, thumb_h), rad, th.accent);
}

fn drawTasksTab(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const sc = lo.cpu_summary_card;
    ui_gfx.drawCardElevated(ctx.surf, sc, th.radius_card, th.surface, th.border_strong, th.card_elevation);

    const inner = sc.insetXY(18, 12);
    var cnt_b: [24]u8 = undefined;
    const cnt_s = fmtBuf(&cnt_b, "{d}/{d} Active", .{ app.runningTaskCount(), app.task_count });
    txt(ctx, Rect.init(inner.right() -| 176, inner.y, 176, 30), .caption, cnt_s, .right, th.muted, th.surface);

    var c1_b: [36]u8 = undefined;
    const c1_s = fmtBuf(&c1_b, "CPU1 AudioDaemon: {s}", .{app.audio_daemon_state.label()});

    if (app.cpu0_active_pct) |act| {
        var cpu_b: [48]u8 = undefined;
        const wfi = app.cpu0_wfi_pct orelse (100 -| act);
        const cpu_s = fmtBuf(&cpu_b, "CPU0 Active: {d}% \xC2\xB7 WFI: {d}%", .{ act, wfi });
        txt(ctx, Rect.init(inner.x, inner.y, inner.w -| 180, 30), if (lo.compact) .caption else .body, cpu_s, .left, th.ink, th.surface);
        const bar_y: u16 = inner.y +| (if (lo.compact) @as(u16, 32) else 42);
        ui_gfx.drawProgressBar(ctx.surf, Rect.init(inner.x, bar_y, inner.w, if (lo.compact) 14 else 18), @as(u16, @min(act, 100)) * 10, th.accent, th.track, th.border_strong, false);
        txt(ctx, Rect.init(inner.x, bar_y +| (if (lo.compact) @as(u16, 20) else 30), inner.w, 26), .caption, c1_s, .left, th.muted, th.surface);
    } else {
        txt(ctx, Rect.init(inner.x, inner.y, inner.w -| 180, 30), if (lo.compact) .caption else .body, "CPU0: Sampling...", .left, th.muted, th.surface);
        txt(ctx, Rect.init(inner.x, inner.y +| (if (lo.compact) @as(u16, 36) else 48), inner.w, 26), .caption, c1_s, .left, th.muted, th.surface);
    }

    if (app.task_count == 0) {
        if (lo.visible_rows > 0) {
            const er = lo.task_rows[0];
            ui_gfx.drawCardElevated(ctx.surf, er, th.radius_card, th.bg, th.border, 0);
            txt(ctx, er.insetXY(16, 0), .body, "No registered tasks", .center, th.muted, th.bg);
        }
        return;
    }

    const max_off: usize = if (lo.visible_rows > 0 and app.task_count > lo.visible_rows) app.task_count - lo.visible_rows else 0;
    const start: usize = @min(app.scroll_offset, max_off);

    var vis: usize = 0;
    while (vis < lo.visible_rows and start + vis < app.task_count) : (vis += 1) {
        const idx = start + vis;
        const task = &app.tasks[idx];
        const rr = lo.task_rows[vis];
        const is_active = (task.state == .active);
        const sel = (idx == app.selected_task);
        const row_bg = if (is_active) th.surface else th.bg;
        const row_border = if (is_active or sel) th.border_strong else th.border;
        ui_gfx.drawCardElevated(ctx.surf, rr, th.radius_card, row_bg, row_border, if (is_active) th.card_elevation else 1);
        if (is_active and rr.h > 28) {
            ui_gfx.fillRoundedRect(ctx.surf, Rect.init(rr.x +| 6, rr.y +| 16, 4, rr.h -| 32), 2, th.accent);
        }

        const info_x: u16 = rr.x +| (if (is_active) @as(u16, 20) else 16);
        const info_w: u16 = if (lo.compact) rr.w -| 32 else rr.w -| 456;
        const title_role: ui_gfx.FontRole = if (lo.compact) .caption else .body;
        const disp_title = task.displayTitle();
        const st_lbl = task.state.label();
        const pill_w: u16 = @min(@max(ui_gfx.measureText(ctx.font(.caption), st_lbl) +| 28, 104), info_w / 2);
        const title_w: u16 = @min(ui_gfx.measureText(ctx.font(title_role), disp_title) +| 6, info_w -| (pill_w +| 12));
        const stack_y: u16 = if (lo.compact) rr.y +| 8 else rr.y +| (rr.h -| 64) / 2;
        const title_r = Rect.init(info_x, stack_y, title_w, 30);
        txt(ctx, title_r, title_role, disp_title, .left, th.ink, row_bg);

        const st_r = Rect.init(title_r.right() +| 10, stack_y +| 1, pill_w, 28);
        const st_rad = @min(th.radius_pill, st_r.h / 2);
        if (is_active) {
            ui_gfx.fillRoundedRect(ctx.surf, st_r, st_rad, th.accent);
            txt(ctx, st_r.insetXY(8, 0), .caption, st_lbl, .center, th.accent_fg, th.accent);
        } else {
            ui_gfx.fillRoundedRect(ctx.surf, st_r, st_rad, th.surface);
            ui_gfx.strokeRoundedRect(ctx.surf, st_r, st_rad, 1, th.border);
            txt(ctx, st_r.insetXY(8, 0), .caption, st_lbl, .center, th.muted, th.surface);
        }

        var up_b: [16]u8 = undefined;
        var meta_b: [56]u8 = undefined;
        const up_val = task.last_active_uptime_s orelse 0;
        const meta_s = if (up_val > 0)
            fmtBuf(&meta_b, "{s} \xC2\xB7 {d} KiB \xC2\xB7 Up {s}", .{ task.kind.label(), task.static_ram_kib, formatOptUptime(up_val, &up_b) })
        else
            fmtBuf(&meta_b, "{s} \xC2\xB7 {d} KiB", .{ task.kind.label(), task.static_ram_kib });
        txt(ctx, Rect.init(info_x, title_r.bottom() +| (if (lo.compact) @as(u16, 4) else 10), info_w, 24), .caption, meta_s, .left, th.muted, row_bg);

        const btns = lo.taskRowButtons(vis);
        const sw_lbl: []const u8 = if (is_active) "Current" else if (task.state == .stopped) "Launch" else "Resume";
        const sw_st: BtnStyle = if (is_active) .disabled else .primary;
        drawRowActionBtn(ctx, btns.switch_btn, sw_lbl, sw_st, row_bg);
        if (canSuspendTask(task)) drawRowActionBtn(ctx, btns.suspend_btn, "Suspend", .secondary, row_bg);
        if (canStopTask(task)) drawRowActionBtn(ctx, btns.stop_btn, "Stop", .secondary, row_bg);
    }

    if (lo.visible_rows > 0 and app.task_count > lo.visible_rows) {
        drawVerticalScrollbar(ctx, lo.task_scrollbar, start, lo.visible_rows, app.task_count);
        if (!lo.task_prev_btn.isEmpty() and !lo.task_next_btn.isEmpty()) {
            const can_prev = start > 0;
            const can_next = start + lo.visible_rows < app.task_count;
            drawPillBtn(ctx, lo.task_prev_btn, .caption, "< Prev", can_prev, th.bg);
            drawPillBtn(ctx, lo.task_next_btn, .caption, "Next >", can_next, th.bg);
            if (!lo.task_page_label.isEmpty()) {
                const total_pages = (app.task_count + lo.visible_rows - 1) / lo.visible_rows;
                const cur_page = @min((start / lo.visible_rows) + 1, total_pages);
                var pb: [24]u8 = undefined;
                const ps = fmtBuf(&pb, "Page {d} / {d}", .{ cur_page, total_pages });
                txt(ctx, lo.task_page_label, .caption, ps, .center, th.muted, th.bg);
            }
        }
    }
}

fn drawPowerRailsTab(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const hc = lo.power_hero_card;
    ui_gfx.drawCardElevated(ctx.surf, hc, th.radius_card, th.surface, th.border_strong, th.card_elevation);

    const inner = hc.insetXY(18, 14);
    ui_gfx.drawBatteryIcon(ctx.surf, inner.x, inner.y +| 4, if (lo.compact) 32 else 44, @min(app.power.soc_pct orelse 0, 100), app.power.charging, th.ink, th.surface);

    var mw_b: [20]u8 = undefined;
    const mw_s = if (app.power.packPowerMw()) |mw| fmtBuf(&mw_b, "{d} mW", .{mw}) else "-- mW";
    const val_x = inner.x +| (if (lo.compact) @as(u16, 42) else 56);
    txt(ctx, Rect.init(val_x, inner.y, inner.w -| (val_x -| inner.x +| 110), 44), if (lo.compact) .body else .display, mw_s, .left, th.ink, th.surface);

    var soc_b: [12]u8 = undefined;
    const soc_s = if (app.power.soc_pct) |s| fmtBuf(&soc_b, "{d}%", .{@min(s, 100)}) else "--%";
    txt(ctx, Rect.init(inner.right() -| 108, inner.y +| 4, 108, 36), if (lo.compact) .body else .heading, soc_s, .right, th.ink, th.surface);

    var mv_b: [16]u8 = undefined;
    var ma_b: [16]u8 = undefined;
    var tte_b: [16]u8 = undefined;
    var det_b: [64]u8 = undefined;
    const mv_s = if (app.power.pack_mv) |mv| fmtBuf(&mv_b, "{d} mV", .{mv}) else "-- mV";
    const ma_s = if (app.power.current_ma) |ma| fmtBuf(&ma_b, "{d} mA", .{ma}) else "-- mA";
    const det_s = fmtBuf(&det_b, "{s} \xC2\xB7 {s} \xC2\xB7 TTE {s}", .{ mv_s, ma_s, formatOptMinutes(app.power.tte_min, &tte_b) });
    txt(ctx, Rect.init(inner.x, inner.y +| (if (lo.compact) @as(u16, 48) else 66), inner.w, 28), if (lo.compact) .caption else .body, det_s, .left, th.muted, th.surface);

    const soc_pm: u16 = if (app.power.soc_pct) |s| @as(u16, @min(s, 100)) * 10 else 0;
    const bar_y: u16 = inner.bottom() -| (if (lo.compact) @as(u16, 20) else 28);
    ui_gfx.drawProgressBar(ctx.surf, Rect.init(inner.x, bar_y, inner.w, if (lo.compact) 16 else 22), soc_pm, th.accent, th.track, th.border_strong, false);

    if (!lo.profile_card.isEmpty()) {
        const pc = lo.profile_card;
        ui_gfx.drawCardElevated(ctx.surf, pc, th.radius_card, th.bg, th.border, 1);
        txt(ctx, Rect.init(pc.x +| 16, pc.y +| 12, pc.w -| 32, 24), .caption, "POWER PROFILE", .left, th.muted, th.bg);
        for ([_]PowerProfile{ .performance, .balanced, .ultra_battery }, 0..) |prof, idx| {
            drawPillBtn(ctx, lo.profile_pills[idx], if (lo.compact) .caption else .body, prof.shortLabel(), app.power.profile == prof, th.bg);
        }
        if (!lo.compact and pc.h >= 136) {
            txt(ctx, Rect.init(pc.x +| 16, pc.bottom() -| 30, pc.w -| 32, 22), .caption, app.power.profile.fullLabel(), .left, th.muted, th.bg);
        }
    }

    if (!lo.charge_limit_card.isEmpty()) {
        const lc = lo.charge_limit_card;
        ui_gfx.drawCardElevated(ctx.surf, lc, th.radius_card, th.surface, th.border, 1);
        txt(ctx, Rect.init(lc.x +| 16, lc.y +| 12, lc.w -| 144, 28), if (lo.compact) .caption else .body, "80% Charge Limit", .left, th.ink, th.surface);
        var vb: [32]u8 = undefined;
        txt(ctx, Rect.init(lc.x +| 16, lc.y +| 40, lc.w -| 144, 24), .caption, fmtBuf(&vb, "BQ25798 VREG: {d} mV", .{app.power.chargeVoltageMv()}), .left, th.muted, th.surface);
        if (!lo.charge_limit_toggle.isEmpty()) {
            ui_gfx.drawToggle(ctx.surf, lo.charge_limit_toggle.x, lo.charge_limit_toggle.y, app.power.charge_limit_80_pct, th.accent, th.surface);
        }
    }

    if (!lo.rails_card.isEmpty()) {
        const rc = lo.rails_card;
        ui_gfx.drawCardElevated(ctx.surf, rc, th.radius_card, th.bg, th.border, 1);
        var hb: [36]u8 = undefined;
        txt(ctx, Rect.init(rc.x +| 16, rc.y +| 12, rc.w -| 32, 24), .caption, fmtBuf(&hb, "REV 1.1 HARDWARE RAILS ({d}/9 ON)", .{app.power.rails.activeCount()}), .left, th.muted, th.bg);

        for (RailMask.labels, 0..) |lbl, idx| {
            const chip = lo.rail_chips[idx];
            if (chip.isEmpty()) continue;
            const on = app.power.rails.isOn(idx);
            const fill = if (on) th.accent else th.surface;
            const fg = if (on) th.accent_fg else th.muted;
            const rad = @min(th.radius_card, chip.h / 2);
            ui_gfx.fillRoundedRect(ctx.surf, chip, rad, fill);
            if (!on) ui_gfx.strokeRoundedRect(ctx.surf, chip, rad, 1, th.border_strong);
            var cb: [24]u8 = undefined;
            txt(ctx, chip.insetXY(6, 0), .caption, fmtBuf(&cb, "{s} {s}", .{ lbl, if (on) "ON" else "OFF" }), .center, fg, fill);
        }
    }

    if (!lo.sleep_rails_btn.isEmpty()) {
        drawPillBtn(ctx, lo.sleep_rails_btn, if (lo.compact) .caption else .body, "Sleep Unused Rails", true, th.bg);
    }
}

fn drawMemoryTab(app: *const TaskManagerApp, ctx: RenderCtx, lo: *const Layout) void {
    const th = ctx.theme;
    const m = &app.memory;
    const Unit = enum { bytes_as_kib, kib_as_mib, mib };
    const specs = [memory_bar_count]struct { name: []const u8, sub: []const u8, used: ?u32, total: ?u32, unit: Unit, sd: bool }{
        .{ .name = "MRAM_APP_A (CPU0)", .sub = "Internal Execute-in-Place Slot A", .used = m.mram_app_a_used_bytes, .total = m.mram_app_a_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "SRAM_CPU0 .bss", .sub = "Cortex-M85 OS Static RAM", .used = m.sram_cpu0_bss_used_bytes, .total = m.sram_cpu0_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "DTCM Stack (MSP)", .sub = "Live Cortex-M85 Stack Depth / 32 KiB", .used = m.dtcm_stack_used_bytes, .total = m.dtcm_stack_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "SRAM_CPU1", .sub = "Cortex-M33 Audio DSP RAM / 64 KiB", .used = m.sram_cpu1_used_bytes, .total = m.sram_cpu1_total_bytes, .unit = .bytes_as_kib, .sd = false },
        .{ .name = "SDRAM (IS42S16320F)", .sub = "External 64 MiB Framebuffer & Cache", .used = m.sdram_used_kib, .total = m.sdram_total_kib, .unit = .kib_as_mib, .sd = false },
        .{ .name = "microSD FAT32", .sub = "Removable Media & /STATE Storage", .used = m.sd_used_mib, .total = m.sd_total_mib, .unit = .mib, .sd = true },
    };

    for (specs, 0..) |sp, idx| {
        const cr = lo.mem_cards[idx];
        if (cr.isEmpty()) continue;
        ui_gfx.drawCardElevated(ctx.surf, cr, th.radius_card, th.surface, th.border, 1);
        const inner = cr.insetXY(18, 12);
        var vb: [36]u8 = undefined;
        var pm: u16 = 0;
        const val_s: []const u8 = if (sp.sd and !m.sd_present)
            "No SD card"
        else if (sp.sd and !m.sd_mounted)
            "SD ejected"
        else if (sp.used != null and sp.total != null and sp.total.? > 0) blk: {
            const u_val = @min(sp.used.?, sp.total.?);
            const t_val = sp.total.?;
            pm = @intCast((@as(u64, u_val) * 1000) / t_val);
            break :blk switch (sp.unit) {
                .bytes_as_kib => fmtBuf(&vb, "{d} / {d} KiB", .{ (u_val + 512) / 1024, (t_val + 512) / 1024 }),
                .kib_as_mib => fmtBuf(&vb, "{d} / {d} MiB", .{ (u_val + 512) / 1024, (t_val + 512) / 1024 }),
                .mib => fmtBuf(&vb, "{d} / {d} MiB", .{ u_val, t_val }),
            };
        } else "--";

        const hw = inner.w / 2;
        txt(ctx, Rect.init(inner.x, inner.y, hw +| 40, 28), if (lo.compact) .caption else .body, sp.name, .left, th.ink, th.surface);
        txt(ctx, Rect.init(inner.x +| hw +| 40, inner.y, inner.w -| (hw +| 40), 28), if (lo.compact) .caption else .body, val_s, .right, if (sp.used != null and (!sp.sd or m.sd_mounted)) th.ink else th.muted, th.surface);
        if (!lo.compact and cr.h >= 110) {
            txt(ctx, Rect.init(inner.x, inner.y +| 32, inner.w, 22), .caption, sp.sub, .left, th.muted, th.surface);
        }
        const bar_h: u16 = if (lo.compact) 14 else 20;
        ui_gfx.drawProgressBar(ctx.surf, Rect.init(inner.x, inner.bottom() -| bar_h, inner.w, bar_h), pm, th.accent, th.track, th.border_strong, false);
    }

    if (!lo.flush_caches_btn.isEmpty()) {
        drawPillBtn(ctx, lo.flush_caches_btn, if (lo.compact) .caption else .body, "Flush Caches", true, th.bg);
    }
}

fn txt(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, s: []const u8, al: ui_gfx.TextAlign, fg: Color, bg: Color) void {
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(role), r, s, al, fg, bg);
}

fn drawPillBtn(ctx: RenderCtx, r: Rect, role: ui_gfx.FontRole, text: []const u8, filled: bool, bg_surface: Color) void {
    if (r.w < 8 or r.h < 8) return;
    const rad = @min(ctx.theme.radius_pill, r.h / 2);
    const fill_c = if (filled) ctx.theme.accent else bg_surface;
    const fg_c = if (filled) ctx.theme.accent_fg else ctx.theme.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill_c);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, ctx.theme.border_strong);
    txt(ctx, r.insetXY(6, 0), role, text, .center, fg_c, fill_c);
}

const copyTrunc = ui_gfx.copyTrunc;

fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return fmt_text.print(buf, fmt, args);
}

fn formatOptUptime(opt_s: ?u32, buf: []u8) []const u8 {
    const s = opt_s orelse return "--";
    if (s >= 3600) return fmtBuf(buf, "{d}h {d}m", .{ s / 3600, (s % 3600) / 60 });
    if (s >= 60) return fmtBuf(buf, "{d}m {d}s", .{ s / 60, s % 60 });
    return fmtBuf(buf, "{d}s", .{s});
}

fn formatOptMinutes(opt_min: ?u16, buf: []u8) []const u8 {
    const m = opt_min orelse return "--";
    if (m >= 60) return fmtBuf(buf, "{d}h {d}m", .{ m / 60, m % 60 });
    return fmtBuf(buf, "{d}m", .{m});
}

test "TaskManager Layout is disjoint and in-bounds across 1072x1408 and 480x800 viewports" {
    const viewports = [_]struct { w: u16, h: u16 }{
        .{ .w = 1072, .h = 1408 },
        .{ .w = 480, .h = 800 },
    };
    for (viewports) |vp| {
        const lo = Layout.compute(vp.w, vp.h);
        const bounds = Rect.init(0, 0, vp.w, vp.h);

        try expectInside(bounds, lo.header);
        try expectInside(lo.header, lo.header_back);
        try expectInside(bounds, lo.tab_bar);
        try expectDisjoint(&lo.tab_rects);
        try std.testing.expect(lo.header.intersect(lo.tab_bar).isEmpty());

        // Tasks tab
        try expectInside(bounds, lo.cpu_summary_card);
        try std.testing.expect(lo.visible_rows >= 4);
        try expectDisjoint(lo.task_rows[0..lo.visible_rows]);
        try expectDisjoint(&.{
            lo.header,
            lo.tab_bar,
            lo.cpu_summary_card,
            lo.task_scrollbar,
            lo.task_prev_btn,
            lo.task_page_label,
            lo.task_next_btn,
        });
        for (0..lo.visible_rows) |i| {
            try expectInside(bounds, lo.task_rows[i]);
            try std.testing.expect(lo.cpu_summary_card.intersect(lo.task_rows[i]).isEmpty());
            try std.testing.expect(lo.task_rows[i].intersect(lo.task_scrollbar).isEmpty());
            try std.testing.expect(lo.task_rows[i].intersect(lo.task_prev_btn).isEmpty());
            try std.testing.expect(lo.task_rows[i].intersect(lo.task_next_btn).isEmpty());
            const btns = lo.taskRowButtons(i);
            try expectInside(lo.task_rows[i], btns.switch_btn);
            try expectInside(lo.task_rows[i], btns.suspend_btn);
            try expectInside(lo.task_rows[i], btns.stop_btn);
            try expectDisjoint(&.{ btns.switch_btn, btns.suspend_btn, btns.stop_btn });
        }

        // Power & Rails tab
        try expectDisjoint(&.{
            lo.header,
            lo.tab_bar,
            lo.power_hero_card,
            lo.profile_card,
            lo.charge_limit_card,
            lo.rails_card,
            lo.sleep_rails_btn,
        });
        try expectDisjoint(&lo.profile_pills);
        try expectInside(lo.charge_limit_card, lo.charge_limit_toggle);
        try expectDisjoint(&lo.rail_chips);
        for (lo.rail_chips) |chip| {
            try std.testing.expect(!chip.isEmpty());
            try expectInside(lo.rails_card, chip);
        }

        // Memory tab
        try expectDisjoint(&lo.mem_cards);
        try std.testing.expect(!lo.flush_caches_btn.isEmpty());
        try expectInside(bounds, lo.flush_caches_btn);
        for (lo.mem_cards) |mc| {
            try std.testing.expect(!mc.isEmpty());
            try expectInside(bounds, mc);
            try std.testing.expect(lo.tab_bar.intersect(mc).isEmpty());
            try std.testing.expect(lo.flush_caches_btn.intersect(mc).isEmpty());
        }
    }
}

test "TaskManager honest defaults, TaskControlHook dispatch, and interactive touch flow" {
    const MockHook = struct {
        switched: u32 = 0,
        suspended: u32 = 0,
        stopped: u32 = 0,
        last_profile: ?PowerProfile = null,
        last_limit_80: ?bool = null,
        slept_rails: u32 = 0,
        flushed_caches: u32 = 0,

        fn hook(self: *@This()) TaskControlHook {
            return .{
                .ctx = self,
                .switch_app = onSwitch,
                .suspend_app = onSuspend,
                .stop_app = onStop,
                .set_profile = onProfile,
                .set_charge_limit = onLimit,
                .sleep_unused_rails = onSleepRails,
                .flush_caches = onFlushCaches,
            };
        }

        fn onSwitch(raw: *anyopaque, _: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.switched += 1;
            return true;
        }
        fn onSuspend(raw: *anyopaque, _: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.suspended += 1;
            return true;
        }
        fn onStop(raw: *anyopaque, _: []const u8) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.stopped += 1;
            return true;
        }
        fn onProfile(raw: *anyopaque, p: PowerProfile) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.last_profile = p;
            return true;
        }
        fn onLimit(raw: *anyopaque, en: bool) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.last_limit_80 = en;
            return true;
        }
        fn onSleepRails(raw: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.slept_rails += 1;
            return true;
        }
        fn onFlushCaches(raw: *anyopaque) bool {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.flushed_caches += 1;
            return true;
        }
    };

    var app = TaskManagerApp.init();
    // Honest null defaults until polled.
    try std.testing.expectEqual(@as(?i32, null), app.power.packPowerMw());
    try std.testing.expectEqual(@as(?u8, null), app.cpu0_active_pct);
    try std.testing.expectEqual(@as(?u32, null), app.memory.dtcm_stack_used_bytes);
    try std.testing.expectEqual(@as(?u32, 4096), MemoryTelemetry.dtcmStackUsedFromMsp(0x2000_8000, 0x2000_7000, 32 * 1024));
    try std.testing.expectEqual(@as(?u32, null), MemoryTelemetry.dtcmStackUsedFromMsp(0x2000_8000, 0, 32 * 1024));

    var mh: MockHook = .{};
    app.attachHook(mh.hook());
    app.openFrom(.quick_shade_tasks, .tasks);
    try std.testing.expect(app.registerTask(TaskEntry.init("reader", "E-Book Reader", .built_in, .active, 96, 312, true)));
    try std.testing.expect(app.registerTask(TaskEntry.init("notes_fw", "Notes.fwapp", .fwapp, .paused, 48, 85, true)));
    try std.testing.expect(app.registerTask(TaskEntry.init("launcher", "Launcher Shell", .built_in, .paused, 64, 900, false)));

    const lo = Layout.compute(1072, 1408);

    // Tap SWITCH on row 1 (`Notes.fwapp`) -> row 1 becomes active and row 0 becomes paused.
    const r1_btns = lo.taskRowButtons(1);
    try std.testing.expectEqual(HitResult.task_switch, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r1_btns.switch_btn.x + 10,
        .y = r1_btns.switch_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(u32, 1), mh.switched);
    try std.testing.expectEqual(AppState.active, app.tasks[1].state);
    try std.testing.expectEqual(AppState.paused, app.tasks[0].state);

    // Invisible Suspend hitbox on active row 1 must NOT trigger suspend (falls through to row select).
    try std.testing.expectEqual(HitResult.task_row_selected, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r1_btns.suspend_btn.x + 10,
        .y = r1_btns.suspend_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(u32, 0), mh.suspended);
    try std.testing.expectEqual(AppState.active, app.tasks[1].state);

    // Visible Suspend hitbox on paused row 0 (`reader`) succeeds, then visible Stop stops it.
    const r0_btns = lo.taskRowButtons(0);
    try std.testing.expectEqual(HitResult.task_suspend, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r0_btns.suspend_btn.x + 10,
        .y = r0_btns.suspend_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(u32, 1), mh.suspended);
    try std.testing.expectEqual(AppState.suspended, app.tasks[0].state);

    try std.testing.expectEqual(HitResult.task_stop, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r0_btns.stop_btn.x + 10,
        .y = r0_btns.stop_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(u32, 1), mh.stopped);
    try std.testing.expectEqual(AppState.stopped, app.tasks[0].state);

    // Protected task (`launcher`, can_stop = false): invisible Suspend & Stop hitboxes must NOT fire.
    const r2_btns = lo.taskRowButtons(2);
    try std.testing.expectEqual(HitResult.task_row_selected, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r2_btns.suspend_btn.x + 10,
        .y = r2_btns.suspend_btn.y + 10,
    }));
    try std.testing.expectEqual(HitResult.task_row_selected, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r2_btns.stop_btn.x + 10,
        .y = r2_btns.stop_btn.y + 10,
    }));
    try std.testing.expect(!app.stopTask(2));
    try std.testing.expectEqual(@as(u32, 1), mh.suspended);
    try std.testing.expectEqual(@as(u32, 1), mh.stopped);

    // Switch to Memory tab and tap Flush Caches -> invokes hook and sets status banner.
    try std.testing.expectEqual(HitResult.tab_selected, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.tab_rects[2].x + 20,
        .y = lo.tab_rects[2].y + 10,
    }));
    try std.testing.expectEqual(Tab.memory, app.active_tab);
    try std.testing.expectEqual(HitResult.flush_caches, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.flush_caches_btn.x + 20,
        .y = lo.flush_caches_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(u32, 1), mh.flushed_caches);
    try std.testing.expectEqualStrings("System caches flushed", app.statusMessage());

    // Pagination reaches tasks #7..#12 on touch via Next > / < Prev.
    app.selectTab(.tasks);
    for (3..max_tasks) |i| {
        var idb: [16]u8 = undefined;
        var tb: [24]u8 = undefined;
        try std.testing.expect(app.registerTask(TaskEntry.init(
            fmtBuf(&idb, "task_{d}", .{i}),
            fmtBuf(&tb, "App #{d}", .{i + 1}),
            .fwapp,
            .paused,
            32,
            20,
            true,
        )));
    }
    try std.testing.expectEqual(max_tasks, app.task_count);
    try std.testing.expectEqual(HitResult.task_page_next, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.task_next_btn.x + 20,
        .y = lo.task_next_btn.y + 12,
    }));
    try std.testing.expectEqual(@as(usize, 6), app.scroll_offset);
    // Tap Stop on visible row 5 while scrolled to offset 6 -> stops task #12 (index 11)!
    const r5_btns = lo.taskRowButtons(5);
    try std.testing.expectEqual(HitResult.task_stop, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = r5_btns.stop_btn.x + 10,
        .y = r5_btns.stop_btn.y + 10,
    }));
    try std.testing.expectEqual(AppState.stopped, app.tasks[11].state);
    try std.testing.expectEqual(HitResult.task_page_prev, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.task_prev_btn.x + 20,
        .y = lo.task_prev_btn.y + 12,
    }));
    try std.testing.expectEqual(@as(usize, 0), app.scroll_offset);

    // Switch to Power & Rails tab -> select Ultra profile -> toggle 80% limit -> tap Sleep Unused Rails.
    try std.testing.expectEqual(HitResult.tab_selected, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.tab_rects[1].x + 20,
        .y = lo.tab_rects[1].y + 10,
    }));
    try std.testing.expectEqual(Tab.power_rails, app.active_tab);

    try std.testing.expectEqual(HitResult.profile_selected, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.profile_pills[2].x + 20,
        .y = lo.profile_pills[2].y + 10,
    }));
    try std.testing.expectEqual(@as(?PowerProfile, .ultra_battery), mh.last_profile);
    try std.testing.expect(app.power.charge_limit_80_pct);

    try std.testing.expectEqual(HitResult.charge_limit_toggle, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.charge_limit_toggle.x + 12,
        .y = lo.charge_limit_toggle.y + 12,
    }));
    try std.testing.expectEqual(@as(?bool, false), mh.last_limit_80);

    try std.testing.expectEqual(HitResult.sleep_unused_rails, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.sleep_rails_btn.x + 20,
        .y = lo.sleep_rails_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(u32, 1), mh.slept_rails);

    // Back button sets back_requested cleanly.
    try std.testing.expectEqual(HitResult.header_back, handleTouch(&app, 1072, 1408, .{
        .kind = .tap,
        .x = lo.header_back.x + 10,
        .y = lo.header_back.y + 10,
    }));
    try std.testing.expect(app.back_requested);
}

test "TaskManager renders all 3 tabs across epaper_light with verified contrast and zero OOB" {
    var app = TaskManagerApp.init();
    _ = app.registerTask(TaskEntry.init("reader", "E-Book Reader", .built_in, .active, 96, 420, true));
    _ = app.registerTask(TaskEntry.init("dap", "Audiophile DAP", .built_in, .paused, 128, 125, true));
    _ = app.registerTask(TaskEntry.init("calc_fw", "Calc.fwapp", .fwapp, .suspended, 32, 18, true));
    app.updateCpuTelemetry(22, 78, .playing);
    app.updatePowerTelemetry(.{
        .soc_pct = 74,
        .pack_mv = 7720,
        .current_ma = -240,
        .tte_min = 745,
        .charging = false,
        .profile = .balanced,
        .charge_limit_80_pct = true,
        .rails = .{ .frontlight = true, .audio_dig = true, .audio_amp = true, .sd_card = true },
    });
    app.updateMemoryTelemetry(.{
        .mram_app_a_used_bytes = 210 * 1024,
        .sram_cpu0_bss_used_bytes = 384 * 1024,
        .dtcm_stack_used_bytes = 6 * 1024,
        .sram_cpu1_used_bytes = 38 * 1024,
        .sdram_used_kib = 18 * 1024,
        .sd_present = true,
        .sd_mounted = true,
        .sd_used_mib = 12_400,
        .sd_total_mib = 61_440,
    });

    // Verify derived pack power math (`7720 mV * -240 mA / 1000 = -1852 mW`).
    try std.testing.expectEqual(@as(?i32, -1852), app.power.packPowerMw());

    const w: u16 = 480;
    const h: u16 = 800;
    var fb: [(480 * 800) / 2]u8 = undefined;
    const tabs = [_]Tab{ .tasks, .power_rails, .memory };

    for (tabs) |tab| {
        app.selectTab(tab);

        // Render epaper_light
        var surf_l = ui_gfx.Surface.init(w, h, &fb, .gray4);
        draw(&app, .{ .surf = &surf_l, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), surf_l.oob_writes);
        try std.testing.expect(surf_l.has_dirty);
        const crc_light = surf_l.crc32();

        var light_dark_px: u32 = 0;
        var light_bright_px: u32 = 0;
        var y: u16 = 0;
        while (y < h) : (y += 4) {
            var x: u16 = 0;
            while (x < w) : (x += 4) {
                const g = surf_l.getPixel(x, y).toGray4();
                if (g <= 3) light_dark_px += 1;
                if (g >= 12) light_bright_px += 1;
            }
        }
        try std.testing.expect(light_dark_px > 200);
        try std.testing.expect(light_bright_px > 1000);
        _ = crc_light;
    }

    // Verify paginated 12-task view + Flush Caches status banner render with distinct CRCs and 0 OOB.
    for (3..max_tasks) |i| {
        var idb: [16]u8 = undefined;
        var tb: [24]u8 = undefined;
        _ = app.registerTask(TaskEntry.init(fmtBuf(&idb, "extra_{d}", .{i}), fmtBuf(&tb, "Extra {d}", .{i}), .fwapp, .paused, 32, 10, true));
    }
    _ = app.triggerFlushCaches();
    app.selectTab(.tasks);
    app.scroll_offset = 0;
    var surf_p1 = ui_gfx.Surface.init(w, h, &fb, .gray4);
    draw(&app, .{ .surf = &surf_p1, .theme = &ui_gfx.Theme.epaper_light });
    const crc_p1 = surf_p1.crc32();
    try std.testing.expectEqual(@as(u32, 0), surf_p1.oob_writes);

    app.scroll_offset = 4;
    var surf_p2 = ui_gfx.Surface.init(w, h, &fb, .gray4);
    draw(&app, .{ .surf = &surf_p2, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), surf_p2.oob_writes);
    try std.testing.expect(crc_p1 != surf_p2.crc32());

    // Verify unpolled / no-SD-card state renders cleanly with zero OOB as well.
    var empty_app = TaskManagerApp.init();
    for (tabs) |tab| {
        empty_app.selectTab(tab);
        var surf = ui_gfx.Surface.init(w, h, &fb, .gray4);
        draw(&empty_app, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    }
}

fn expectInside(outer: Rect, inner: Rect) !void {
    if (inner.isEmpty()) return;
    try std.testing.expect(inner.x >= outer.x);
    try std.testing.expect(inner.y >= outer.y);
    try std.testing.expect(inner.right() <= outer.right());
    try std.testing.expect(inner.bottom() <= outer.bottom());
}

fn expectDisjoint(rects: []const Rect) !void {
    for (rects, 0..) |a, i| {
        if (a.isEmpty()) continue;
        for (rects[i + 1 ..]) |b| {
            if (b.isEmpty()) continue;
            try std.testing.expect(a.intersect(b).isEmpty());
        }
    }
}
