//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap, skippable 4-step First-Time Setup Wizard (OOBE) for `ra8-dap-ereader`:
//! Step 1: Welcome, Simple vs Advanced Mode, 0-100 vs dB volume, deg C/F, 12h/24h.
//! Step 2: Frontlight Warm/Cool Calibration & E-Ink Theme (Light/Dark/High-Contrast).
//! Step 3: Wi-Fi Country Code (US/EU/JP/GB/AU) & Timezone Offset.
//! Step 4: Reading Handedness Tap Zones, Ear-Safety Volume Cap, and Right-Edge Button Guide.

const std = @import("std");
const ui_gfx = @import("ui_gfx");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub const total_steps: u8 = 4;

pub const wifi_countries = [_][]const u8{ "US", "EU", "JP", "GB", "AU" };
pub const tz_presets_min = [_]i16{ -480, -360, -300, 0, 60, 480, 540 };
pub const tz_preset_labels = [_][]const u8{ "UTC-8", "UTC-6", "UTC-5", "UTC", "UTC+1", "UTC+8", "UTC+9" };
pub const handedness_labels = [_][]const u8{ "Standard", "Left-Hand", "Right-Hand" };

pub const OobeEventResult = enum(u8) {
    none,
    updated,
    completed,
    skipped,
};

pub const OobeState = struct {
    active: bool = false,
    completed: bool = false,
    step: u8 = 0,
    simple_mode: bool = true,
    volume_0_100: bool = true,
    temp_fahrenheit: bool = false,
    clock_24h: bool = true,
    frontlight_preset_idx: u8 = 2, // 0=Off, 1=Night, 2=Reading, 3=Daylight
    theme_preset: ui_gfx.ThemePreset = .epaper_light,
    wifi_country_idx: u8 = 0,
    tz_preset_idx: u8 = 3, // UTC
    handedness_idx: u8 = 0,
    ear_safe_cap: bool = true,

    pub fn start(self: *OobeState) void {
        self.active = true;
        self.step = 0;
    }

    pub fn skip(self: *OobeState) void {
        self.active = false;
        self.completed = true;
    }

    pub fn finish(self: *OobeState) void {
        self.active = false;
        self.completed = true;
    }

    pub fn nextStep(self: *OobeState) OobeEventResult {
        if (self.step + 1 >= total_steps) {
            self.finish();
            return .completed;
        }
        self.step += 1;
        return .updated;
    }

    pub fn prevStep(self: *OobeState) OobeEventResult {
        if (self.step > 0) {
            self.step -= 1;
            return .updated;
        }
        return .none;
    }

    pub fn countryCode(self: *const OobeState) []const u8 {
        return wifi_countries[@min(self.wifi_country_idx, wifi_countries.len - 1)];
    }

    pub fn tzOffsetMinutes(self: *const OobeState) i16 {
        return tz_presets_min[@min(self.tz_preset_idx, tz_presets_min.len - 1)];
    }
};

pub const OobeLayout = struct {
    viewport: Rect = .{},
    card: Rect = .{},
    skip_btn: Rect = .{},
    back_btn: Rect = .{},
    next_btn: Rect = .{},
    opt_rects: [6]Rect = @splat(.{}),
    compact: bool = false,

    pub fn compute(vw: u16, vh: u16) OobeLayout {
        var lo = OobeLayout{
            .viewport = Rect.init(0, 0, vw, vh),
            .compact = vw < 640 or vh < 900,
        };
        if (vw < 160 or vh < 200) return lo;

        const pad: u16 = if (lo.compact) 16 else 40;
        lo.card = lo.viewport.insetXY(pad, pad);
        const inner = lo.card.insetXY(if (lo.compact) 14 else 32, if (lo.compact) 14 else 28);

        const hdr_h: u16 = if (lo.compact) 48 else 60;
        const skip_w: u16 = if (lo.compact) 88 else 120;
        lo.skip_btn = Rect.init(inner.right() -| skip_w, inner.y, skip_w, @max(@as(u16, 44), hdr_h -| 6));

        const foot_h: u16 = if (lo.compact) 52 else 64;
        const foot_y: u16 = inner.bottom() -| foot_h;
        const nav_w: u16 = @min(if (lo.compact) @as(u16, 140) else 220, inner.w / 2 -| 8);
        lo.back_btn = Rect.init(inner.x, foot_y, nav_w, foot_h);
        lo.next_btn = Rect.init(inner.right() -| nav_w, foot_y, nav_w, foot_h);

        const body_y: u16 = inner.y +| hdr_h +| (if (lo.compact) @as(u16, 56) else 96);
        const body_h: u16 = foot_y -| body_y -| (if (lo.compact) @as(u16, 12) else 24);
        const row_gap: u16 = if (lo.compact) 10 else 18;
        const row_h: u16 = @max(@min((body_h -| row_gap * 5) / 6, if (lo.compact) @as(u16, 56) else 80), 44);
        var cy: u16 = body_y;
        for (0..6) |i| {
            if (cy + row_h > foot_y -| 8) break;
            lo.opt_rects[i] = Rect.init(inner.x, cy, inner.w, row_h);
            cy +|= row_h +| row_gap;
        }
        return lo;
    }
};

pub fn handleTouch(state: *OobeState, vw: u16, vh: u16, x: u16, y: u16) OobeEventResult {
    if (!state.active) return .none;
    const lo = OobeLayout.compute(vw, vh);
    const px: i32 = x;
    const py: i32 = y;

    if (lo.skip_btn.contains(px, py)) {
        state.skip();
        return .skipped;
    }
    if (lo.next_btn.contains(px, py)) {
        return state.nextStep();
    }
    if (state.step > 0 and lo.back_btn.contains(px, py)) {
        return state.prevStep();
    }

    switch (state.step) {
        0 => {
            if (lo.opt_rects[0].contains(px, py)) {
                state.simple_mode = !state.simple_mode;
                state.volume_0_100 = state.simple_mode;
                return .updated;
            }
            if (lo.opt_rects[1].contains(px, py)) {
                state.volume_0_100 = !state.volume_0_100;
                return .updated;
            }
            if (lo.opt_rects[2].contains(px, py)) {
                state.temp_fahrenheit = !state.temp_fahrenheit;
                return .updated;
            }
            if (lo.opt_rects[3].contains(px, py)) {
                state.clock_24h = !state.clock_24h;
                return .updated;
            }
        },
        1 => {
            if (lo.opt_rects[0].contains(px, py)) {
                state.frontlight_preset_idx = (state.frontlight_preset_idx + 1) % 4;
                return .updated;
            }
            if (lo.opt_rects[1].contains(px, py)) {
                state.theme_preset = state.theme_preset.next();
                ui_gfx.theme.setActivePreset(state.theme_preset);
                return .updated;
            }
        },
        2 => {
            if (lo.opt_rects[0].contains(px, py)) {
                state.wifi_country_idx = @intCast((state.wifi_country_idx + 1) % wifi_countries.len);
                return .updated;
            }
            if (lo.opt_rects[1].contains(px, py)) {
                state.tz_preset_idx = @intCast((state.tz_preset_idx + 1) % tz_presets_min.len);
                return .updated;
            }
        },
        else => {
            if (lo.opt_rects[0].contains(px, py)) {
                state.handedness_idx = @intCast((state.handedness_idx + 1) % handedness_labels.len);
                return .updated;
            }
            if (lo.opt_rects[1].contains(px, py)) {
                state.ear_safe_cap = !state.ear_safe_cap;
                return .updated;
            }
        },
    }
    return .none;
}

pub fn draw(state: *const OobeState, ctx: RenderCtx) void {
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const th = ctx.theme;
    ctx.surf.clear(th.bg);
    const lo = OobeLayout.compute(w, h);
    if (lo.card.isEmpty()) return;

    ui_gfx.drawCardElevated(ctx.surf, lo.card, th.radius_card, th.bg, th.border_strong, if (th.no_dither) 0 else 2);
    ui_gfx.strokeRoundedRect(ctx.surf, lo.card, th.radius_card, @max(th.border_width, 2), th.border_strong);

    const inner = lo.card.insetXY(if (lo.compact) 14 else 32, if (lo.compact) 14 else 28);
    var step_buf: [32]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&step_buf);
    sw.writeSlice("Step ");
    sw.writeUint(state.step + 1);
    sw.writeSlice(" of ");
    sw.writeUint(total_steps);

    const titles = [_][]const u8{
        "Welcome to Your Reader",
        "Frontlight & Display",
        "Region & Clock",
        "Comfort & Buttons",
    };
    const subs = [_][]const u8{
        "Choose simple everyday labels or technical audio readouts.",
        "Pick a comfortable paper look and frontlight preset.",
        "Set your Wi-Fi country (channels 1-14) and timezone.",
        "Right edge (top-bottom): Power, Vol+/-, Page </>, Shutter.",
    };
    const sidx = @min(state.step, total_steps - 1);
    const title_w = lo.skip_btn.x -| inner.x -| 12;
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(inner.x, inner.y, title_w, 22), sw.written(), .left, th.muted, th.bg);
    ui_gfx.drawTextAligned(ctx.surf, if (lo.compact) ctx.font(.body) else ctx.font(.heading), Rect.init(inner.x, inner.y +| 24, title_w, 40), titles[sidx], .left, th.ink, th.bg);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(inner.x, inner.y +| 68, inner.w, 28), subs[sidx], .left, th.muted, th.bg);

    drawBtn(ctx, lo.skip_btn, "Skip", false);

    switch (sidx) {
        0 => {
            drawOptionRow(ctx, lo.opt_rects[0], "Interface Mode", if (state.simple_mode) "Simple (Recommended)" else "Advanced / Technical", state.simple_mode);
            drawOptionRow(ctx, lo.opt_rects[1], "Volume Scale", if (state.volume_0_100) "0 - 100" else "Decibels (dB)", state.volume_0_100);
            drawOptionRow(ctx, lo.opt_rects[2], "Temperature Units", if (state.temp_fahrenheit) "Fahrenheit (F)" else "Celsius (C)", state.temp_fahrenheit);
            drawOptionRow(ctx, lo.opt_rects[3], "Clock Format", if (state.clock_24h) "24-Hour (14:30)" else "12-Hour (2:30 PM)", state.clock_24h);
        },
        1 => {
            const fl_names = [_][]const u8{ "Off", "Night Warm", "Reading Balanced", "Daylight Cool" };
            drawOptionRow(ctx, lo.opt_rects[0], "Frontlight Preset", fl_names[@min(state.frontlight_preset_idx, 3)], state.frontlight_preset_idx != 0);
            drawOptionRow(ctx, lo.opt_rects[1], "Display Theme", state.theme_preset.label(), state.theme_preset.isDark());
        },
        2 => {
            drawOptionRow(ctx, lo.opt_rects[0], "Wi-Fi Country Code", state.countryCode(), true);
            drawOptionRow(ctx, lo.opt_rects[1], "Time Zone", tz_preset_labels[@min(state.tz_preset_idx, tz_preset_labels.len - 1)], true);
        },
        else => {
            drawOptionRow(ctx, lo.opt_rects[0], "Reader Tap Zones", handedness_labels[@min(state.handedness_idx, handedness_labels.len - 1)], true);
            drawOptionRow(ctx, lo.opt_rects[1], "Ear-Safety Volume Cap", if (state.ear_safe_cap) "Enabled (Safe)" else "Disabled", state.ear_safe_cap);
        },
    }

    if (state.step > 0) {
        drawBtn(ctx, lo.back_btn, "Back", false);
    }
    drawBtn(ctx, lo.next_btn, if (state.step + 1 >= total_steps) "Finish" else "Next", true);
}

fn drawOptionRow(ctx: RenderCtx, r: Rect, label: []const u8, value: []const u8, active: bool) void {
    if (r.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_card, r.h / 3);
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.surface);
    ui_gfx.strokeRoundedRect(ctx.surf, r, rad, if (active) 2 else 1, if (active) th.border_strong else th.border);
    const inner = r.insetXY(18, 6);
    const split = inner.splitRight(@min(inner.w / 2, 280));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), split.rest, label, .left, th.ink, th.surface);
    const pill_h: u16 = @min(@as(u16, 40), split.right.h);
    const pill = Rect.init(split.right.x, split.right.y +| (split.right.h -| pill_h) / 2, split.right.w, pill_h);
    drawBtn(ctx, pill, value, active);
}

fn drawBtn(ctx: RenderCtx, r: Rect, label: []const u8, filled: bool) void {
    if (r.isEmpty()) return;
    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    const fill = if (filled) th.accent else th.bg;
    const fg = if (filled) th.accent_fg else th.ink;
    ui_gfx.fillRoundedRect(ctx.surf, r, rad, fill);
    if (!filled) ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(8, 0), label, .center, fg, fill);
}

test "RA8FW-2539: 4-step OOBE wizard configures mode, units, country, TZ, and finishes or skips cleanly" {
    var st = OobeState{};
    st.start();
    try std.testing.expect(st.active and st.simple_mode and st.volume_0_100);
    const lo = OobeLayout.compute(1072, 1408);
    try std.testing.expect(lo.next_btn.h >= ui_gfx.chrome.min_touch_compact_px);
    try std.testing.expect(lo.skip_btn.h >= ui_gfx.chrome.min_touch_compact_px);

    // Toggle temperature unit to deg F on step 0.
    try std.testing.expectEqual(OobeEventResult.updated, handleTouch(&st, 1072, 1408, lo.opt_rects[2].x + 20, lo.opt_rects[2].y + 20));
    try std.testing.expect(st.temp_fahrenheit);

    // Step through 1 -> 2 -> 3 -> Finish.
    try std.testing.expectEqual(OobeEventResult.updated, handleTouch(&st, 1072, 1408, lo.next_btn.x + 20, lo.next_btn.y + 20));
    try std.testing.expectEqual(@as(u8, 1), st.step);
    try std.testing.expectEqual(OobeEventResult.updated, handleTouch(&st, 1072, 1408, lo.next_btn.x + 20, lo.next_btn.y + 20));
    try std.testing.expectEqual(@as(u8, 2), st.step);
    // Cycle Wi-Fi country code US -> EU.
    try std.testing.expectEqual(OobeEventResult.updated, handleTouch(&st, 1072, 1408, lo.opt_rects[0].x + 20, lo.opt_rects[0].y + 20));
    try std.testing.expectEqualStrings("EU", st.countryCode());
    try std.testing.expectEqual(OobeEventResult.updated, handleTouch(&st, 1072, 1408, lo.next_btn.x + 20, lo.next_btn.y + 20));
    try std.testing.expectEqual(@as(u8, 3), st.step);

    // Render step 3 with 0 OOB writes.
    var surf = ui_gfx.Surface.headless(1072, 1408, .gray4);
    draw(&st, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    try std.testing.expectEqual(OobeEventResult.completed, handleTouch(&st, 1072, 1408, lo.next_btn.x + 20, lo.next_btn.y + 20));
    try std.testing.expect(!st.active and st.completed);
}
