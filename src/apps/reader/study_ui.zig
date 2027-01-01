//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Study Stats dashboard, Pomodoro focus timer (25/5 & 50/10 with E-Ink toast
//! and optional headphone chime trigger), and Sleep Timer selector modal.
//! Pure freestanding zero-heap Zig.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const stats_mod = @import("stats.zig");

pub const Rect = ui_gfx.Rect;
pub const RenderCtx = ui_gfx.RenderCtx;

pub const default_stats_state_path: []const u8 = "/STATE/STATS.JSN";

pub const PomodoroPreset = enum(u8) {
    focus_25_5 = 0,
    deep_50_10 = 1,

    pub fn workSeconds(self: PomodoroPreset) u32 {
        return switch (self) {
            .focus_25_5 => 25 * 60,
            .deep_50_10 => 50 * 60,
        };
    }

    pub fn breakSeconds(self: PomodoroPreset) u32 {
        return switch (self) {
            .focus_25_5 => 5 * 60,
            .deep_50_10 => 10 * 60,
        };
    }

    pub fn label(self: PomodoroPreset) []const u8 {
        return switch (self) {
            .focus_25_5 => "25 / 5 min",
            .deep_50_10 => "50 / 10 min",
        };
    }
};

pub const PomodoroPhase = enum(u8) {
    idle = 0,
    work = 1,
    short_break = 2,
};

pub const SleepTimerOption = enum(u8) {
    off = 0,
    min_15 = 1,
    min_30 = 2,
    min_45 = 3,
    min_60 = 4,
    end_of_track = 5,

    pub fn label(self: SleepTimerOption) []const u8 {
        return switch (self) {
            .off => "Off",
            .min_15 => "15m",
            .min_30 => "30m",
            .min_45 => "45m",
            .min_60 => "60m",
            .end_of_track => "Track",
        };
    }

    pub fn durationSeconds(self: SleepTimerOption) u32 {
        return switch (self) {
            .off, .end_of_track => 0,
            .min_15 => 15 * 60,
            .min_30 => 30 * 60,
            .min_45 => 45 * 60,
            .min_60 => 60 * 60,
        };
    }
};

pub const PomodoroEvent = enum(u8) {
    none = 0,
    work_complete = 1,
    break_complete = 2,
};

pub const PomodoroTimer = struct {
    preset: PomodoroPreset = .focus_25_5,
    phase: PomodoroPhase = .idle,
    running: bool = false,
    chime_enabled: bool = true,
    remaining_ms: u32 = 25 * 60 * 1000,
    completed_blocks: u16 = 0,
    pending_chime: bool = false,

    pub fn setPreset(self: *PomodoroTimer, preset: PomodoroPreset) void {
        self.preset = preset;
        if (!self.running) {
            self.phase = .idle;
            self.remaining_ms = preset.workSeconds() * 1000;
        }
    }

    pub fn toggleStartPause(self: *PomodoroTimer) void {
        if (self.phase == .idle) {
            self.phase = .work;
            self.remaining_ms = self.preset.workSeconds() * 1000;
            self.running = true;
            return;
        }
        self.running = !self.running;
    }

    pub fn reset(self: *PomodoroTimer) void {
        self.running = false;
        self.phase = .idle;
        self.remaining_ms = self.preset.workSeconds() * 1000;
    }

    pub fn tick(self: *PomodoroTimer, dt_ms: u32) PomodoroEvent {
        if (!self.running or self.phase == .idle or dt_ms == 0) return .none;
        if (dt_ms < self.remaining_ms) {
            self.remaining_ms -= dt_ms;
            return .none;
        }
        if (self.phase == .work) {
            self.completed_blocks +|= 1;
            self.phase = .short_break;
            self.remaining_ms = self.preset.breakSeconds() * 1000;
            if (self.chime_enabled) self.pending_chime = true;
            return .work_complete;
        }
        self.phase = .work;
        self.remaining_ms = self.preset.workSeconds() * 1000;
        if (self.chime_enabled) self.pending_chime = true;
        return .break_complete;
    }

    pub fn remainingSeconds(self: *const PomodoroTimer) u32 {
        return (self.remaining_ms + 999) / 1000;
    }

    pub fn formatCountdown(self: *const PomodoroTimer, out: *[16]u8) []const u8 {
        const secs = self.remainingSeconds();
        const mins = secs / 60;
        const rem = secs % 60;
        var sw = ui_gfx.fmt.SliceWriter.init(out);
        if (mins < 10) sw.writeByte('0');
        sw.writeUint(mins);
        sw.writeByte(':');
        if (rem < 10) sw.writeByte('0');
        sw.writeUint(rem);
        return sw.written();
    }
};

pub const StudyUiAction = enum(u8) {
    none = 0,
    closed = 1,
    pomodoro_changed = 2,
    sleep_timer_changed = 3,
    open_vocab_review = 4,
    goal_changed = 5,
};

pub const StudyModalLayout = struct {
    modal: Rect,
    header: Rect,
    close_btn: Rect,
    stats_card: Rect,
    goal_dec: Rect,
    goal_inc: Rect,
    pomo_card: Rect,
    pomo_preset_pills: [2]Rect,
    pomo_start_btn: Rect,
    pomo_reset_btn: Rect,
    pomo_chime_pill: Rect,
    sleep_card: Rect,
    sleep_pills: [6]Rect,
    vocab_btn: Rect,

    pub fn compute(w: u16, h: u16) StudyModalLayout {
        const mw: u16 = @min(w -| 48, 860);
        const mh: u16 = @min(h -| 100, 920);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const modal = Rect.init(mx, my, mw, mh);
        const header = Rect.init(modal.x +| 2, modal.y +| 2, modal.w -| 4, 58);
        const close_btn = Rect.init(header.right() -| 56, header.y +| 9, 44, 40);
        const pad_x: u16 = modal.x +| 22;
        const row_w: u16 = modal.w -| 44;

        const stats_card = Rect.init(pad_x, header.bottom() +| 14, row_w, 200);
        const goal_inc = Rect.init(stats_card.right() -| 58, stats_card.bottom() -| 52, 44, 38);
        const goal_dec = Rect.init(goal_inc.x -| 52, stats_card.bottom() -| 52, 44, 38);

        const pomo_card = Rect.init(pad_x, stats_card.bottom() +| 14, row_w, 224);
        const pp_band = Rect.init(pomo_card.x +| 16, pomo_card.y +| 40, pomo_card.w -| 32, 38);
        var pomo_preset_pills: [2]Rect = @splat(.{});
        for (0..2) |i| pomo_preset_pills[i] = pp_band.gridCell(2, 1, @intCast(i), 0, 10, 0);
        const pa_band = Rect.init(pomo_card.x +| 16, pomo_card.bottom() -| 56, pomo_card.w -| 32, 42);
        const pomo_start_btn = pa_band.gridCell(3, 1, 0, 0, 10, 0);
        const pomo_reset_btn = pa_band.gridCell(3, 1, 1, 0, 10, 0);
        const pomo_chime_pill = pa_band.gridCell(3, 1, 2, 0, 10, 0);

        const sleep_card = Rect.init(pad_x, pomo_card.bottom() +| 14, row_w, 120);
        const sp_band = Rect.init(sleep_card.x +| 14, sleep_card.y +| 46, sleep_card.w -| 28, 44);
        var sleep_pills: [6]Rect = @splat(.{});
        for (0..6) |i| sleep_pills[i] = sp_band.gridCell(6, 1, @intCast(i), 0, 6, 0);

        const vocab_btn = Rect.init(pad_x, modal.bottom() -| 64, row_w, 46);
        return .{
            .modal = modal,
            .header = header,
            .close_btn = close_btn,
            .stats_card = stats_card,
            .goal_dec = goal_dec,
            .goal_inc = goal_inc,
            .pomo_card = pomo_card,
            .pomo_preset_pills = pomo_preset_pills,
            .pomo_start_btn = pomo_start_btn,
            .pomo_reset_btn = pomo_reset_btn,
            .pomo_chime_pill = pomo_chime_pill,
            .sleep_card = sleep_card,
            .sleep_pills = sleep_pills,
            .vocab_btn = vocab_btn,
        };
    }
};

pub const StudyUiState = struct {
    pomodoro: PomodoroTimer = .{},
    sleep_option: SleepTimerOption = .off,
    sleep_remaining_ms: u32 = 0,
    sleep_dirty: bool = false,
    stats_dirty: bool = false,

    pub fn setSleepOption(self: *StudyUiState, opt: SleepTimerOption) void {
        self.sleep_option = opt;
        self.sleep_remaining_ms = opt.durationSeconds() * 1000;
        self.sleep_dirty = true;
    }

    pub fn tick(self: *StudyUiState, dt_ms: u32) PomodoroEvent {
        if (self.sleep_option != .off and self.sleep_option != .end_of_track and self.sleep_remaining_ms > 0) {
            self.sleep_remaining_ms -|= dt_ms;
        }
        return self.pomodoro.tick(dt_ms);
    }

    pub fn handleTap(self: *StudyUiState, stats: ?*stats_mod.ReadingStats, w: u16, h: u16, x: u16, y: u16) StudyUiAction {
        const lo = StudyModalLayout.compute(w, h);
        if (!lo.modal.contains(x, y) or lo.close_btn.contains(x, y)) return .closed;
        if (lo.vocab_btn.contains(x, y)) return .open_vocab_review;

        if (lo.goal_dec.contains(x, y)) {
            if (stats) |st| {
                st.setDailyGoalMinutes(st.daily_goal_minutes -| 5);
                self.stats_dirty = true;
            }
            return .goal_changed;
        }
        if (lo.goal_inc.contains(x, y)) {
            if (stats) |st| {
                st.setDailyGoalMinutes(st.daily_goal_minutes +| 5);
                self.stats_dirty = true;
            }
            return .goal_changed;
        }

        const presets = [_]PomodoroPreset{ .focus_25_5, .deep_50_10 };
        for (lo.pomo_preset_pills, 0..) |r, i| {
            if (r.contains(x, y)) {
                self.pomodoro.setPreset(presets[i]);
                return .pomodoro_changed;
            }
        }
        if (lo.pomo_start_btn.contains(x, y)) {
            self.pomodoro.toggleStartPause();
            return .pomodoro_changed;
        }
        if (lo.pomo_reset_btn.contains(x, y)) {
            self.pomodoro.reset();
            return .pomodoro_changed;
        }
        if (lo.pomo_chime_pill.contains(x, y)) {
            self.pomodoro.chime_enabled = !self.pomodoro.chime_enabled;
            return .pomodoro_changed;
        }

        const opts = [_]SleepTimerOption{ .off, .min_15, .min_30, .min_45, .min_60, .end_of_track };
        for (lo.sleep_pills, 0..) |r, i| {
            if (r.contains(x, y)) {
                self.setSleepOption(opts[i]);
                return .sleep_timer_changed;
            }
        }
        return .none;
    }

    pub fn render(
        self: *const StudyUiState,
        stats: ?*const stats_mod.ReadingStats,
        chapter_eta_min: ?u32,
        book_eta_min: ?u32,
        now_ts: u64,
        ctx: RenderCtx,
    ) u32 {
        var ops: u32 = 0;
        const lo = StudyModalLayout.compute(ctx.surf.width(), ctx.surf.height());
        if (lo.modal.w < 180 or lo.modal.h < 240) return ops;

        ui_gfx.drawCardElevated(ctx.surf, lo.modal, @min(ctx.theme.radius_card, 14), ctx.theme.bg, ctx.theme.border_strong, 2);
        ctx.surf.fillRect(lo.header, ctx.theme.surface);
        ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.header.x +| 18, lo.header.y +| 12, lo.header.w -| 90, 34), "Reading Stats & Focus Timer", .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawPill(ctx.surf, lo.close_btn, ctx.font(.caption), "X", false, ctx.theme.border_strong, ctx.theme.bg);
        ops += 4;

        // Reading Stats Card
        ui_gfx.drawCardElevated(ctx.surf, lo.stats_card, 10, ctx.theme.surface, ctx.theme.border_strong, 1);
        const wpm: u16 = if (stats) |st| (st.rollingWpm() orelse 240) else 240;
        const day_idx: u32 = @intCast(@min(now_ts / 86400, std.math.maxInt(u32)));
        const streak: u16 = if (stats) |st| st.currentStreakDays(day_idx) else 0;
        const today_min: u32 = if (stats) |st| (st.secondsReadOnDay(day_idx) / 60) else 0;
        const total_pages: u64 = if (stats) |st| st.total_pages_read else 0;
        const goal_min: u16 = if (stats) |st| st.daily_goal_minutes else stats_mod.default_goal_minutes;
        var l1: [64]u8 = undefined;
        var w1 = ui_gfx.fmt.SliceWriter.init(&l1);
        w1.writeSlice("Speed: ");
        w1.writeUint(wpm);
        w1.writeSlice(" WPM   Streak: ");
        w1.writeUint(streak);
        w1.writeSlice(" d   Pages: ");
        w1.writeUint(@intCast(@min(total_pages, std.math.maxInt(u32))));
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.stats_card.x +| 16, lo.stats_card.y +| 16, lo.stats_card.w -| 32, 32), w1.written(), .left, ctx.theme.ink, ctx.theme.surface);

        var l2: [64]u8 = undefined;
        var w2 = ui_gfx.fmt.SliceWriter.init(&l2);
        w2.writeSlice("Chapter ETA: ");
        if (chapter_eta_min) |cm| {
            w2.writeUint(cm);
            w2.writeSlice("m");
        } else w2.writeSlice("--");
        w2.writeSlice("   Book ETA: ");
        if (book_eta_min) |bm| {
            w2.writeUint(bm);
            w2.writeSlice("m");
        } else w2.writeSlice("--");
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.stats_card.x +| 16, lo.stats_card.y +| 58, lo.stats_card.w -| 32, 26), w2.written(), .left, ctx.theme.muted, ctx.theme.surface);

        var l3: [48]u8 = undefined;
        var w3 = ui_gfx.fmt.SliceWriter.init(&l3);
        w3.writeSlice("Daily Goal: ");
        w3.writeUint(today_min);
        w3.writeSlice(" / ");
        w3.writeUint(goal_min);
        w3.writeSlice(" min");
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.stats_card.x +| 16, lo.stats_card.bottom() -| 48, lo.stats_card.w -| 140, 32), w3.written(), .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawPill(ctx.surf, lo.goal_dec, ctx.font(.body), "-", false, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, lo.goal_inc, ctx.font(.body), "+", false, ctx.theme.border_strong, ctx.theme.bg);
        const goal_pm: u16 = @intCast(@min((today_min * 1000) / @max(@as(u32, goal_min), 1), 1000));
        ui_gfx.drawProgressBar(ctx.surf, Rect.init(lo.stats_card.x +| 16, lo.stats_card.y +| 104, lo.stats_card.w -| 32, 12), goal_pm, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
        ops += 7;

        // Pomodoro Focus Timer Card
        ui_gfx.drawCardElevated(ctx.surf, lo.pomo_card, 10, ctx.theme.surface, ctx.theme.border_strong, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.pomo_card.x +| 16, lo.pomo_card.y +| 12, lo.pomo_card.w -| 32, 22), "POMODORO FOCUS TIMER", .left, ctx.theme.muted, ctx.theme.surface);
        const presets = [_]PomodoroPreset{ .focus_25_5, .deep_50_10 };
        for (lo.pomo_preset_pills, 0..) |r, i| {
            const act = self.pomodoro.preset == presets[i];
            ui_gfx.drawPill(ctx.surf, r, ctx.font(.caption), presets[i].label(), act, if (act) ctx.theme.accent else ctx.theme.border_strong, if (act) ctx.theme.accent_fg else ctx.theme.bg);
        }
        var tbuf: [16]u8 = undefined;
        var pbuf: [48]u8 = undefined;
        var pw = ui_gfx.fmt.SliceWriter.init(&pbuf);
        pw.writeSlice(switch (self.pomodoro.phase) {
            .idle => "Ready  ",
            .work => "Focus  ",
            .short_break => "Break  ",
        });
        pw.writeSlice(self.pomodoro.formatCountdown(&tbuf));
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.heading), Rect.init(lo.pomo_card.x +| 16, lo.pomo_card.y +| 94, lo.pomo_card.w -| 32, 52), pw.written(), .center, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawPill(ctx.surf, lo.pomo_start_btn, ctx.font(.caption), if (self.pomodoro.running) "Pause" else "Start", self.pomodoro.running, if (self.pomodoro.running) ctx.theme.accent else ctx.theme.border_strong, if (self.pomodoro.running) ctx.theme.accent_fg else ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, lo.pomo_reset_btn, ctx.font(.caption), "Reset", false, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, lo.pomo_chime_pill, ctx.font(.caption), if (self.pomodoro.chime_enabled) "Chime: On" else "Chime: Off", self.pomodoro.chime_enabled, if (self.pomodoro.chime_enabled) ctx.theme.accent else ctx.theme.border_strong, if (self.pomodoro.chime_enabled) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 7;

        // Sleep Timer Card
        ui_gfx.drawCardElevated(ctx.surf, lo.sleep_card, 10, ctx.theme.surface, ctx.theme.border_strong, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(lo.sleep_card.x +| 16, lo.sleep_card.y +| 12, lo.sleep_card.w -| 32, 22), "SLEEP TIMER", .left, ctx.theme.muted, ctx.theme.surface);
        const opts = [_]SleepTimerOption{ .off, .min_15, .min_30, .min_45, .min_60, .end_of_track };
        for (lo.sleep_pills, 0..) |r, i| {
            const act = self.sleep_option == opts[i];
            ui_gfx.drawPill(ctx.surf, r, ctx.font(.caption), opts[i].label(), act, if (act) ctx.theme.accent else ctx.theme.border_strong, if (act) ctx.theme.accent_fg else ctx.theme.bg);
        }
        ops += 8;

        ui_gfx.drawPill(ctx.surf, lo.vocab_btn, ctx.font(.body), "Vocabulary Flashcards & Anki Export", false, ctx.theme.border_strong, ctx.theme.surface);
        ops += 1;
        return ops;
    }
};

test "PomodoroTimer transitions work -> break -> work with chime and StudyUiState handles taps" {
    var st = StudyUiState{};
    var stats = stats_mod.ReadingStats.init();
    st.pomodoro.setPreset(.focus_25_5);
    st.pomodoro.toggleStartPause();
    try std.testing.expectEqual(PomodoroPhase.work, st.pomodoro.phase);
    try std.testing.expectEqual(PomodoroEvent.none, st.tick(60_000));
    try std.testing.expectEqual(PomodoroEvent.work_complete, st.tick(24 * 60 * 1000));
    try std.testing.expectEqual(PomodoroPhase.short_break, st.pomodoro.phase);
    try std.testing.expect(st.pomodoro.pending_chime);
    try std.testing.expectEqual(@as(u16, 1), st.pomodoro.completed_blocks);

    const lo = StudyModalLayout.compute(1072, 1448);
    try std.testing.expectEqual(StudyUiAction.sleep_timer_changed, st.handleTap(&stats, 1072, 1448, lo.sleep_pills[2].x + 8, lo.sleep_pills[2].y + 8));
    try std.testing.expectEqual(SleepTimerOption.min_30, st.sleep_option);
    try std.testing.expectEqual(@as(u32, 30 * 60 * 1000), st.sleep_remaining_ms);

    var fb: [(600 * 960) / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(600, 960, &fb, .gray4);
    const ops = st.render(&stats, 8, 95, 1_700_000_000, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(ops >= 15);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
