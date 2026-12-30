//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Debounced, zero-heap state machine for all 6 hardware PCB buttons
//! (`page_prev`, `page_next`, `vol_up`, `vol_down`, `cam_shutter`, `power`),
//! the Hall magnetic cover sensor (`COVER_INT_N`), two-key chords, and the
//! transient Volume HUD pill overlay state.
//!
//! Default ergonomic timings:
//! - Contact debounce: 30 ms on all buttons and Hall cover sensor
//! - Short press on release:
//!   - `page_prev` / `page_next`: page turn / prev-next track / scroll
//!   - `vol_up` / `vol_down`: +/- 1 dB (+/- 2 half-dB)
//!   - `cam_shutter`: snap shutter
//!   - `power`: sleep / wake toggle
//! - Long press while held (suppresses short release):
//!   - `page_prev` / `page_next` >= 500 ms: chapter skip / +/- 15 s seek
//!   - `vol_up` / `vol_down` >= 400 ms: auto-repeat every 150 ms
//!   - `cam_shutter` >= 600 ms: global Camera launch
//!   - `power` >= 1500 ms: Power / Quick menu
//! - Two-key chords within 120 ms (suppresses single-button actions):
//!   - `page_prev + page_next`: global GC16 clean refresh
//!   - `vol_up + vol_down`: global pocket Play / Pause
//! - Hall cover transitions:
//!   - `cover_closed`: sleep EPD while keeping active DAP audio playing
//!   - `cover_opened`: wake EPD

const std = @import("std");
const bsp_bindings = @import("bsp_bindings.zig");
const gpio = @import("gpio.zig");
const hal_mmio = @import("hal_mmio.zig");

pub const default_debounce_ms: u64 = 30;
pub const default_page_long_press_ms: u64 = 500;
pub const default_vol_repeat_delay_ms: u64 = 400;
pub const default_vol_repeat_interval_ms: u64 = 150;
pub const default_shutter_long_press_ms: u64 = 600;
pub const default_power_long_press_ms: u64 = 1500;
pub const default_chord_window_ms: u64 = 120;
pub const default_volume_hud_ms: u64 = 2000;

/// +/- 1.0 dB expressed in half-dB units matching `fw_os.AudioStatus.volume_half_db`.
pub const volume_step_half_db: i16 = 2;

pub const max_batch_events: usize = 8;
pub const max_output_label_len: usize = 32;

pub const ButtonId = enum(u8) {
    page_prev = 0,
    page_next = 1,
    vol_up = 2,
    vol_down = 3,
    cam_shutter = 4,
    power = 5,
};

pub const button_count: usize = 6;

pub const default_fast_press_debounce_ms: u64 = 10;
pub const default_fast_release_debounce_ms: u64 = 20;

pub const Config = struct {
    debounce_ms: u64 = default_debounce_ms,
    /// Optional asymmetric fast leading-edge press debounce (overrides `debounce_ms` on press).
    press_debounce_ms: ?u64 = null,
    /// Optional asymmetric release debounce (overrides `debounce_ms` on release).
    release_debounce_ms: ?u64 = null,
    page_long_press_ms: u64 = default_page_long_press_ms,
    vol_repeat_delay_ms: u64 = default_vol_repeat_delay_ms,
    vol_repeat_interval_ms: u64 = default_vol_repeat_interval_ms,
    shutter_long_press_ms: u64 = default_shutter_long_press_ms,
    power_long_press_ms: u64 = default_power_long_press_ms,
    chord_window_ms: u64 = default_chord_window_ms,

    pub const fast_responsive: Config = .{
        .debounce_ms = default_debounce_ms,
        .press_debounce_ms = default_fast_press_debounce_ms,
        .release_debounce_ms = default_fast_release_debounce_ms,
    };

    pub fn effectiveDebounce(self: Config, next_level: bool) u64 {
        return if (next_level)
            (self.press_debounce_ms orelse self.debounce_ms)
        else
            (self.release_debounce_ms orelse self.debounce_ms);
    }
};

pub const RawInputs = struct {
    page_prev: bool = false,
    page_next: bool = false,
    vol_up: bool = false,
    vol_down: bool = false,
    cam_shutter: bool = false,
    power: bool = false,
    cover_closed: bool = false,

    pub fn buttonPressed(self: RawInputs, id: ButtonId) bool {
        return switch (id) {
            .page_prev => self.page_prev,
            .page_next => self.page_next,
            .vol_up => self.vol_up,
            .vol_down => self.vol_down,
            .cam_shutter => self.cam_shutter,
            .power => self.power,
        };
    }

    /// Sample all 6 active-low PCB buttons and `COVER_INT_N` directly from MMIO.
    pub fn sampleMmio(mmio: hal_mmio.MmioBus) RawInputs {
        return .{
            .page_prev = isSignalActive(mmio, gpio.buttons.page_prev_n),
            .page_next = isSignalActive(mmio, gpio.buttons.page_next_n),
            .vol_up = isSignalActive(mmio, gpio.buttons.vol_up_n),
            .vol_down = isSignalActive(mmio, gpio.buttons.vol_down_n),
            .cam_shutter = isSignalActive(mmio, gpio.camera.shutter_n),
            .power = isSignalActive(mmio, gpio.buttons.power_button_n),
            .cover_closed = isSignalActive(mmio, gpio.buttons.cover_int_n),
        };
    }
};

fn isSignalActive(mmio: hal_mmio.MmioBus, sig: gpio.Signal) bool {
    const pin = bsp_bindings.HardwareGpioPin.init(mmio, sig);
    const high = pin.readHigh();
    return switch (sig.active) {
        .active_high => high,
        .active_low => !high,
    };
}

pub const EventKind = enum(u8) {
    page_prev_short,
    page_next_short,
    page_prev_long,
    page_next_long,
    vol_up_step,
    vol_down_step,
    vol_up_repeat,
    vol_down_repeat,
    cam_shutter_snap,
    cam_shutter_long,
    power_sleep_wake,
    power_long_menu,
    chord_clean_refresh,
    chord_play_pause,
    chord_pocket_hold,
    cover_closed,
    cover_opened,
};

pub const ButtonEvent = struct {
    kind: EventKind,
    timestamp_ms: u64 = 0,
    hold_ms: u64 = 0,
    repeat_count: u16 = 0,

    pub fn volumeDeltaHalfDb(self: ButtonEvent) i16 {
        return switch (self.kind) {
            .vol_up_step, .vol_up_repeat => volume_step_half_db,
            .vol_down_step, .vol_down_repeat => -volume_step_half_db,
            else => 0,
        };
    }

    pub fn isLongPress(self: ButtonEvent) bool {
        return switch (self.kind) {
            .page_prev_long,
            .page_next_long,
            .vol_up_repeat,
            .vol_down_repeat,
            .cam_shutter_long,
            .power_long_menu,
            => true,
            else => false,
        };
    }

    pub fn isChord(self: ButtonEvent) bool {
        return self.kind == .chord_clean_refresh or self.kind == .chord_play_pause or self.kind == .chord_pocket_hold;
    }

    pub fn isCoverEvent(self: ButtonEvent) bool {
        return self.kind == .cover_closed or self.kind == .cover_opened;
    }
};

pub const EventBatch = struct {
    items: [max_batch_events]ButtonEvent = undefined,
    len: usize = 0,

    pub fn push(self: *EventBatch, ev: ButtonEvent) void {
        if (self.len < max_batch_events) {
            self.items[self.len] = ev;
            self.len += 1;
        }
    }

    pub fn slice(self: *const EventBatch) []const ButtonEvent {
        return self.items[0..self.len];
    }

    pub fn isEmpty(self: *const EventBatch) bool {
        return self.len == 0;
    }

    pub fn hasKind(self: *const EventBatch, kind: EventKind) bool {
        return self.findKind(kind) != null;
    }

    pub fn findKind(self: *const EventBatch, kind: EventKind) ?ButtonEvent {
        for (self.slice()) |ev| {
            if (ev.kind == kind) return ev;
        }
        return null;
    }
};

/// Zero-heap transient Volume HUD pill state displayed over any active app.
pub const VolumeHud = struct {
    visible_until_ms: u64 = 0,
    volume_half_db: i16 = 0,
    muted: bool = false,
    output_label_buf: [max_output_label_len]u8 = @splat(0),
    output_label_len: u8 = 0,

    pub fn show(
        self: *VolumeHud,
        now_ms: u64,
        volume_half_db: i16,
        muted: bool,
        output_label: []const u8,
    ) void {
        self.showFor(now_ms, default_volume_hud_ms, volume_half_db, muted, output_label);
    }

    pub fn showFor(
        self: *VolumeHud,
        now_ms: u64,
        duration_ms: u64,
        volume_half_db: i16,
        muted: bool,
        output_label: []const u8,
    ) void {
        self.visible_until_ms = now_ms +| duration_ms;
        self.volume_half_db = volume_half_db;
        self.muted = muted;
        const n = @min(output_label.len, max_output_label_len);
        @memset(&self.output_label_buf, 0);
        if (n > 0) @memcpy(self.output_label_buf[0..n], output_label[0..n]);
        self.output_label_len = @intCast(n);
    }

    pub fn hide(self: *VolumeHud) void {
        self.visible_until_ms = 0;
    }

    pub fn isVisible(self: *const VolumeHud, now_ms: u64) bool {
        return self.visible_until_ms > 0 and now_ms < self.visible_until_ms;
    }

    pub fn outputLabel(self: *const VolumeHud) []const u8 {
        return self.output_label_buf[0..self.output_label_len];
    }

    pub fn formatDb(self: *const VolumeHud, buf: []u8) []const u8 {
        if (self.muted) {
            return std.fmt.bufPrint(buf, "MUTE", .{}) catch buf[0..0];
        }
        const neg = self.volume_half_db < 0;
        const abs_half: u16 = if (neg) @intCast(-@as(i32, self.volume_half_db)) else @intCast(self.volume_half_db);
        const whole = abs_half / 2;
        const frac: u8 = if ((abs_half & 1) != 0) 5 else 0;
        const sign: []const u8 = if (neg) "-" else "";
        return std.fmt.bufPrint(buf, "{s}{d}.{d} dB", .{ sign, whole, frac }) catch buf[0..0];
    }
};

const DebouncedInput = struct {
    stable: bool = false,
    candidate: bool = false,
    candidate_since_ms: u64 = 0,
    pending_change: bool = false,

    fn seed(self: *DebouncedInput, initial: bool) void {
        self.stable = initial;
        self.candidate = initial;
        self.candidate_since_ms = 0;
        self.pending_change = false;
    }

    /// Returns `true` when `stable` commits a new debounced level at `now_ms`.
    fn update(self: *DebouncedInput, raw: bool, now_ms: u64, debounce_ms: u64) bool {
        if (raw == self.stable) {
            self.candidate = raw;
            self.pending_change = false;
            return false;
        }
        if (!self.pending_change or self.candidate != raw) {
            self.candidate = raw;
            self.candidate_since_ms = now_ms;
            self.pending_change = true;
            if (debounce_ms == 0) {
                self.stable = raw;
                self.pending_change = false;
                return true;
            }
            return false;
        }
        if (now_ms >= self.candidate_since_ms and (now_ms - self.candidate_since_ms) >= debounce_ms) {
            self.stable = raw;
            self.pending_change = false;
            return true;
        }
        return false;
    }
};

const ButtonState = struct {
    debounced: DebouncedInput = .{},
    pressed_ms: u64 = 0,
    long_fired: bool = false,
    chord_suppressed: bool = false,
    repeat_count: u16 = 0,
    next_repeat_ms: u64 = 0,
};

pub const ButtonErgonomics = struct {
    config: Config = .{},
    buttons: [button_count]ButtonState = @splat(.{}),
    cover: DebouncedInput = .{},
    volume_hud: VolumeHud = .{},

    pub fn init(config: Config) ButtonErgonomics {
        return .{ .config = config };
    }

    /// Seed initial Hall cover state at boot without emitting a spurious transition.
    pub fn seedCoverClosed(self: *ButtonErgonomics, closed: bool) void {
        self.cover.seed(closed);
    }

    pub fn reset(self: *ButtonErgonomics) void {
        self.buttons = @splat(.{});
        self.cover = .{};
        self.volume_hud.hide();
    }

    pub fn isPressed(self: *const ButtonErgonomics, id: ButtonId) bool {
        return self.buttons[@backingInt(id)].debounced.stable;
    }

    pub fn isCoverClosed(self: *const ButtonErgonomics) bool {
        return self.cover.stable;
    }

    /// Poll hardware GPIO pins via `mmio` and step the state machine at `now_ms`.
    pub fn pollMmio(self: *ButtonErgonomics, mmio: hal_mmio.MmioBus, now_ms: u64) EventBatch {
        return self.update(RawInputs.sampleMmio(mmio), now_ms);
    }

    /// Advance the debounced button, chord, repeat, and Hall cover state machine.
    pub fn update(self: *ButtonErgonomics, raw: RawInputs, now_ms: u64) EventBatch {
        var batch: EventBatch = .{};
        var released: [button_count]bool = @splat(false);

        inline for (0..button_count) |idx| {
            const id: ButtonId = @fromBackingInt(@intCast(idx));
            const st = &self.buttons[idx];
            const raw_lvl = raw.buttonPressed(id);
            if (st.debounced.update(raw_lvl, now_ms, self.config.effectiveDebounce(raw_lvl))) {
                if (st.debounced.stable) {
                    st.pressed_ms = now_ms;
                    st.long_fired = false;
                    st.chord_suppressed = false;
                    st.repeat_count = 0;
                    st.next_repeat_ms = 0;
                } else {
                    released[idx] = true;
                }
            }
        }

        // Check two-key chords before single-button release or long-press handling.
        self.checkChord(.page_prev, .page_next, .chord_clean_refresh, now_ms, &batch);
        self.checkChord(.vol_up, .vol_down, .chord_play_pause, now_ms, &batch);
        self.checkChord(.power, .vol_down, .chord_pocket_hold, now_ms, &batch);

        // Emit short-press release events for buttons not consumed by a chord or long press.
        inline for (0..button_count) |idx| {
            if (released[idx]) {
                const id: ButtonId = @fromBackingInt(@intCast(idx));
                const st = &self.buttons[idx];
                if (!st.chord_suppressed and !st.long_fired) {
                    const hold_ms = if (now_ms >= st.pressed_ms) now_ms - st.pressed_ms else 0;
                    batch.push(.{
                        .kind = shortEventFor(id),
                        .timestamp_ms = now_ms,
                        .hold_ms = hold_ms,
                    });
                }
                st.chord_suppressed = false;
                st.long_fired = false;
                st.repeat_count = 0;
                st.next_repeat_ms = 0;
            }
        }

        // Check long-press and volume auto-repeat for currently held buttons.
        inline for (0..button_count) |idx| {
            const id: ButtonId = @fromBackingInt(@intCast(idx));
            const st = &self.buttons[idx];
            if (st.debounced.stable and !st.chord_suppressed) {
                self.checkHeldButton(id, st, now_ms, &batch);
            }
        }

        // Update debounced Hall cover state (`COVER_INT_N`).
        if (self.cover.update(raw.cover_closed, now_ms, self.config.debounce_ms)) {
            batch.push(.{
                .kind = if (self.cover.stable) .cover_closed else .cover_opened,
                .timestamp_ms = now_ms,
            });
        }

        return batch;
    }

    fn checkChord(
        self: *ButtonErgonomics,
        a_id: ButtonId,
        b_id: ButtonId,
        chord_kind: EventKind,
        now_ms: u64,
        batch: *EventBatch,
    ) void {
        const a = &self.buttons[@backingInt(a_id)];
        const b = &self.buttons[@backingInt(b_id)];
        if (!a.debounced.stable or !b.debounced.stable) return;
        if (a.chord_suppressed or b.chord_suppressed) return;
        if (a.long_fired or b.long_fired) return;

        const dt = if (a.pressed_ms >= b.pressed_ms)
            a.pressed_ms - b.pressed_ms
        else
            b.pressed_ms - a.pressed_ms;
        if (dt <= self.config.chord_window_ms) {
            a.chord_suppressed = true;
            b.chord_suppressed = true;
            batch.push(.{
                .kind = chord_kind,
                .timestamp_ms = now_ms,
                .hold_ms = dt,
            });
        }
    }

    fn checkHeldButton(
        self: *const ButtonErgonomics,
        id: ButtonId,
        st: *ButtonState,
        now_ms: u64,
        batch: *EventBatch,
    ) void {
        const held = if (now_ms >= st.pressed_ms) now_ms - st.pressed_ms else 0;
        switch (id) {
            .page_prev, .page_next => {
                if (!st.long_fired and held >= self.config.page_long_press_ms) {
                    st.long_fired = true;
                    batch.push(.{
                        .kind = if (id == .page_prev) .page_prev_long else .page_next_long,
                        .timestamp_ms = now_ms,
                        .hold_ms = held,
                    });
                }
            },
            .vol_up, .vol_down => {
                const ev_kind: EventKind = if (id == .vol_up) .vol_up_repeat else .vol_down_repeat;
                if (!st.long_fired) {
                    if (held >= self.config.vol_repeat_delay_ms) {
                        st.long_fired = true;
                        st.repeat_count = 1;
                        st.next_repeat_ms = now_ms +| self.config.vol_repeat_interval_ms;
                        batch.push(.{
                            .kind = ev_kind,
                            .timestamp_ms = now_ms,
                            .hold_ms = held,
                            .repeat_count = 1,
                        });
                    }
                } else if (now_ms >= st.next_repeat_ms) {
                    st.repeat_count +|= 1;
                    st.next_repeat_ms = now_ms +| self.config.vol_repeat_interval_ms;
                    batch.push(.{
                        .kind = ev_kind,
                        .timestamp_ms = now_ms,
                        .hold_ms = held,
                        .repeat_count = st.repeat_count,
                    });
                }
            },
            .cam_shutter => {
                if (!st.long_fired and held >= self.config.shutter_long_press_ms) {
                    st.long_fired = true;
                    batch.push(.{
                        .kind = .cam_shutter_long,
                        .timestamp_ms = now_ms,
                        .hold_ms = held,
                    });
                }
            },
            .power => {
                if (!st.long_fired and held >= self.config.power_long_press_ms) {
                    st.long_fired = true;
                    batch.push(.{
                        .kind = .power_long_menu,
                        .timestamp_ms = now_ms,
                        .hold_ms = held,
                    });
                }
            },
        }
    }

    fn shortEventFor(id: ButtonId) EventKind {
        return switch (id) {
            .page_prev => .page_prev_short,
            .page_next => .page_next_short,
            .vol_up => .vol_up_step,
            .vol_down => .vol_down_step,
            .cam_shutter => .cam_shutter_snap,
            .power => .power_sleep_wake,
        };
    }
};

test "debounce rejects mechanical bounce under 30 ms on press and release" {
    var ctrl = ButtonErgonomics.init(.{});

    // Glitch for 29 ms then drop -> completely ignored.
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 100).isEmpty());
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 129).isEmpty());
    try std.testing.expect(!ctrl.isPressed(.page_next));
    try std.testing.expect(ctrl.update(.{ .page_next = false }, 130).isEmpty());
    try std.testing.expect(!ctrl.isPressed(.page_next));

    // Press with chatter at +10 ms, then stable from 200..230 ms.
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 185).isEmpty());
    try std.testing.expect(ctrl.update(.{ .page_next = false }, 195).isEmpty());
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 200).isEmpty());
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 229).isEmpty());
    try std.testing.expect(!ctrl.isPressed(.page_next));
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 230).isEmpty());
    try std.testing.expect(ctrl.isPressed(.page_next));

    // Release bounce for 15 ms must not prematurely release.
    try std.testing.expect(ctrl.update(.{ .page_next = false }, 260).isEmpty());
    try std.testing.expect(ctrl.update(.{ .page_next = true }, 275).isEmpty());
    try std.testing.expect(ctrl.isPressed(.page_next));

    // Stable release for 30 ms emits short press.
    try std.testing.expect(ctrl.update(.{ .page_next = false }, 300).isEmpty());
    try std.testing.expect(ctrl.update(.{ .page_next = false }, 329).isEmpty());
    const rel = ctrl.update(.{ .page_next = false }, 330);
    try std.testing.expectEqual(@as(usize, 1), rel.len);
    try std.testing.expectEqual(EventKind.page_next_short, rel.items[0].kind);
    try std.testing.expect(!ctrl.isPressed(.page_next));
}

test "short and long press thresholds for page, shutter, and power buttons" {
    var ctrl = ButtonErgonomics.init(.{});

    // page_prev short (< 500 ms)
    _ = ctrl.update(.{ .page_prev = true }, 0);
    _ = ctrl.update(.{ .page_prev = true }, 30);
    _ = ctrl.update(.{ .page_prev = false }, 200);
    const pp_short = ctrl.update(.{ .page_prev = false }, 230);
    try std.testing.expectEqual(EventKind.page_prev_short, pp_short.items[0].kind);

    // page_prev long (>= 500 ms) fires once while held and suppresses short on release.
    _ = ctrl.update(.{ .page_prev = true }, 1000);
    _ = ctrl.update(.{ .page_prev = true }, 1030);
    try std.testing.expect(ctrl.update(.{ .page_prev = true }, 1529).isEmpty());
    const pp_long = ctrl.update(.{ .page_prev = true }, 1530);
    try std.testing.expectEqual(@as(usize, 1), pp_long.len);
    try std.testing.expectEqual(EventKind.page_prev_long, pp_long.items[0].kind);
    try std.testing.expect(pp_long.items[0].isLongPress());
    try std.testing.expect(ctrl.update(.{ .page_prev = true }, 1800).isEmpty());
    _ = ctrl.update(.{ .page_prev = false }, 1900);
    try std.testing.expect(ctrl.update(.{ .page_prev = false }, 1930).isEmpty());

    // page_next long (>= 500 ms) fires once while held.
    _ = ctrl.update(.{ .page_next = true }, 1950);
    _ = ctrl.update(.{ .page_next = true }, 1980);
    const pn_long = ctrl.update(.{ .page_next = true }, 2480);
    try std.testing.expectEqual(EventKind.page_next_long, pn_long.items[0].kind);
    _ = ctrl.update(.{ .page_next = false }, 2500);
    try std.testing.expect(ctrl.update(.{ .page_next = false }, 2530).isEmpty());

    // cam_shutter short (< 600 ms) and long (>= 600 ms)
    _ = ctrl.update(.{ .cam_shutter = true }, 2600);
    _ = ctrl.update(.{ .cam_shutter = true }, 2630);
    _ = ctrl.update(.{ .cam_shutter = false }, 2750);
    const sh_snap = ctrl.update(.{ .cam_shutter = false }, 2780);
    try std.testing.expectEqual(EventKind.cam_shutter_snap, sh_snap.items[0].kind);

    _ = ctrl.update(.{ .cam_shutter = true }, 3000);
    _ = ctrl.update(.{ .cam_shutter = true }, 3030);
    try std.testing.expect(ctrl.update(.{ .cam_shutter = true }, 3629).isEmpty());
    const sh_long = ctrl.update(.{ .cam_shutter = true }, 3630);
    try std.testing.expectEqual(EventKind.cam_shutter_long, sh_long.items[0].kind);
    _ = ctrl.update(.{ .cam_shutter = false }, 3700);
    try std.testing.expect(ctrl.update(.{ .cam_shutter = false }, 3730).isEmpty());

    // power short (< 1500 ms) and long (>= 1500 ms)
    _ = ctrl.update(.{ .power = true }, 4000);
    _ = ctrl.update(.{ .power = true }, 4030);
    _ = ctrl.update(.{ .power = false }, 4200);
    const pwr_short = ctrl.update(.{ .power = false }, 4230);
    try std.testing.expectEqual(EventKind.power_sleep_wake, pwr_short.items[0].kind);

    _ = ctrl.update(.{ .power = true }, 5000);
    _ = ctrl.update(.{ .power = true }, 5030);
    try std.testing.expect(ctrl.update(.{ .power = true }, 6529).isEmpty());
    const pwr_long = ctrl.update(.{ .power = true }, 6530);
    try std.testing.expectEqual(EventKind.power_long_menu, pwr_long.items[0].kind);
    _ = ctrl.update(.{ .power = false }, 6600);
    try std.testing.expect(ctrl.update(.{ .power = false }, 6630).isEmpty());
}

test "volume short step and auto-repeat cadence: 400 ms delay then every 150 ms" {
    var ctrl = ButtonErgonomics.init(.{});

    // Short vol_up -> +2 half-dB (+1 dB) on release; short vol_down -> -2 half-dB (-1 dB).
    _ = ctrl.update(.{ .vol_up = true }, 0);
    _ = ctrl.update(.{ .vol_up = true }, 30);
    _ = ctrl.update(.{ .vol_up = false }, 150);
    const v_step = ctrl.update(.{ .vol_up = false }, 180);
    try std.testing.expectEqual(@as(usize, 1), v_step.len);
    try std.testing.expectEqual(EventKind.vol_up_step, v_step.items[0].kind);
    try std.testing.expectEqual(@as(i16, 2), v_step.items[0].volumeDeltaHalfDb());

    _ = ctrl.update(.{ .vol_down = true }, 200);
    _ = ctrl.update(.{ .vol_down = true }, 230);
    _ = ctrl.update(.{ .vol_down = false }, 350);
    const vd_step = ctrl.update(.{ .vol_down = false }, 380);
    try std.testing.expectEqual(EventKind.vol_down_step, vd_step.items[0].kind);
    try std.testing.expectEqual(@as(i16, -2), vd_step.items[0].volumeDeltaHalfDb());

    // Hold vol_up past 400 ms -> vol_up_repeat.
    _ = ctrl.update(.{ .vol_up = true }, 400);
    _ = ctrl.update(.{ .vol_up = true }, 430);
    const vu_rep = ctrl.update(.{ .vol_up = true }, 830);
    try std.testing.expectEqual(EventKind.vol_up_repeat, vu_rep.items[0].kind);
    try std.testing.expectEqual(@as(i16, 2), vu_rep.items[0].volumeDeltaHalfDb());
    _ = ctrl.update(.{ .vol_up = false }, 860);
    try std.testing.expect(ctrl.update(.{ .vol_up = false }, 890).isEmpty());

    // Hold vol_down past 400 ms -> repeat #1 at +400 ms, #2 at +550 ms, #3 at +700 ms.
    _ = ctrl.update(.{ .vol_down = true }, 1000);
    _ = ctrl.update(.{ .vol_down = true }, 1030);
    try std.testing.expect(ctrl.update(.{ .vol_down = true }, 1429).isEmpty());

    const r1 = ctrl.update(.{ .vol_down = true }, 1430);
    try std.testing.expectEqual(@as(usize, 1), r1.len);
    try std.testing.expectEqual(EventKind.vol_down_repeat, r1.items[0].kind);
    try std.testing.expectEqual(@as(i16, -2), r1.items[0].volumeDeltaHalfDb());
    try std.testing.expectEqual(@as(u16, 1), r1.items[0].repeat_count);

    try std.testing.expect(ctrl.update(.{ .vol_down = true }, 1579).isEmpty());
    const r2 = ctrl.update(.{ .vol_down = true }, 1580);
    try std.testing.expectEqual(EventKind.vol_down_repeat, r2.items[0].kind);
    try std.testing.expectEqual(@as(u16, 2), r2.items[0].repeat_count);

    try std.testing.expect(ctrl.update(.{ .vol_down = true }, 1729).isEmpty());
    const r3 = ctrl.update(.{ .vol_down = true }, 1730);
    try std.testing.expectEqual(EventKind.vol_down_repeat, r3.items[0].kind);
    try std.testing.expectEqual(@as(u16, 3), r3.items[0].repeat_count);

    // Releasing after auto-repeat emits NO extra short step.
    _ = ctrl.update(.{ .vol_down = false }, 1760);
    try std.testing.expect(ctrl.update(.{ .vol_down = false }, 1790).isEmpty());
}

test "chords within 120 ms fire clean refresh and pocket play/pause while suppressing single actions" {
    var ctrl = ButtonErgonomics.init(.{});

    // Chord 1: page_prev pressed at t=30, page_next pressed at t=150 (dt = 120 ms <= 120 ms).
    _ = ctrl.update(.{ .page_prev = true }, 0);
    _ = ctrl.update(.{ .page_prev = true }, 30);
    _ = ctrl.update(.{ .page_prev = true, .page_next = true }, 120);
    const gc16 = ctrl.update(.{ .page_prev = true, .page_next = true }, 150);
    try std.testing.expectEqual(@as(usize, 1), gc16.len);
    try std.testing.expectEqual(EventKind.chord_clean_refresh, gc16.items[0].kind);
    try std.testing.expect(gc16.items[0].isChord());

    // Holding both past 500 ms must NOT emit page_prev_long or page_next_long.
    try std.testing.expect(ctrl.update(.{ .page_prev = true, .page_next = true }, 800).isEmpty());

    // Staggered release must NOT emit page_prev_short or page_next_short.
    _ = ctrl.update(.{ .page_prev = false, .page_next = true }, 850);
    try std.testing.expect(ctrl.update(.{ .page_prev = false, .page_next = true }, 880).isEmpty());
    _ = ctrl.update(.{ .page_prev = false, .page_next = false }, 920);
    try std.testing.expect(ctrl.update(.{ .page_prev = false, .page_next = false }, 950).isEmpty());

    // Chord 2: vol_up + vol_down pressed simultaneously -> chord_play_pause, zero vol steps.
    _ = ctrl.update(.{ .vol_up = true, .vol_down = true }, 2000);
    const pp = ctrl.update(.{ .vol_up = true, .vol_down = true }, 2030);
    try std.testing.expectEqual(@as(usize, 1), pp.len);
    try std.testing.expectEqual(EventKind.chord_play_pause, pp.items[0].kind);
    try std.testing.expect(pp.items[0].isChord());

    // Holding past 400 ms must NOT trigger volume auto-repeat.
    try std.testing.expect(ctrl.update(.{ .vol_up = true, .vol_down = true }, 2600).isEmpty());

    // Release suppresses vol_up_step and vol_down_step.
    _ = ctrl.update(.{}, 2650);
    try std.testing.expect(ctrl.update(.{}, 2680).isEmpty());

    // Pressing second button outside 120 ms window (> 120 ms) must NOT fire a chord.
    _ = ctrl.update(.{ .page_prev = true }, 3000);
    _ = ctrl.update(.{ .page_prev = true }, 3030);
    _ = ctrl.update(.{ .page_prev = true, .page_next = true }, 3121);
    const no_chord = ctrl.update(.{ .page_prev = true, .page_next = true }, 3151);
    try std.testing.expect(!no_chord.hasKind(.chord_clean_refresh));
    _ = ctrl.update(.{}, 3200);
    const both_short = ctrl.update(.{}, 3230);
    try std.testing.expect(both_short.hasKind(.page_prev_short));
    try std.testing.expect(both_short.hasKind(.page_next_short));
}

test "Hall cover close and open transitions debounce cleanly and allow pocket audio controls" {
    var ctrl = ButtonErgonomics.init(.{});
    try std.testing.expect(!ctrl.isCoverClosed());

    // Brief magnetic bounce (< 30 ms) ignored.
    try std.testing.expect(ctrl.update(.{ .cover_closed = true }, 100).isEmpty());
    try std.testing.expect(ctrl.update(.{ .cover_closed = false }, 120).isEmpty());
    try std.testing.expect(!ctrl.isCoverClosed());

    // Stable close -> cover_closed emitted.
    _ = ctrl.update(.{ .cover_closed = true }, 200);
    const closed = ctrl.update(.{ .cover_closed = true }, 230);
    try std.testing.expectEqual(@as(usize, 1), closed.len);
    try std.testing.expectEqual(EventKind.cover_closed, closed.items[0].kind);
    try std.testing.expect(closed.items[0].isCoverEvent());
    try std.testing.expect(ctrl.isCoverClosed());

    // Pocket vol_up + vol_down Play/Pause still works while cover is closed.
    _ = ctrl.update(.{ .cover_closed = true, .vol_up = true, .vol_down = true }, 400);
    const pocket_pp = ctrl.update(.{ .cover_closed = true, .vol_up = true, .vol_down = true }, 430);
    try std.testing.expect(pocket_pp.hasKind(.chord_play_pause));
    _ = ctrl.update(.{ .cover_closed = true }, 480);
    _ = ctrl.update(.{ .cover_closed = true }, 510);

    // Stable open -> cover_opened emitted.
    _ = ctrl.update(.{ .cover_closed = false }, 600);
    const opened = ctrl.update(.{ .cover_closed = false }, 630);
    try std.testing.expectEqual(@as(usize, 1), opened.len);
    try std.testing.expectEqual(EventKind.cover_opened, opened.items[0].kind);
    try std.testing.expect(!ctrl.isCoverClosed());

    // Seeding initial closed state at boot produces no spurious event.
    var booted_closed = ButtonErgonomics.init(.{});
    booted_closed.seedCoverClosed(true);
    try std.testing.expect(booted_closed.isCoverClosed());
    try std.testing.expect(booted_closed.update(.{ .cover_closed = true }, 0).isEmpty());
    try std.testing.expect(booted_closed.update(.{ .cover_closed = true }, 50).isEmpty());
}

test "VolumeHud pill stores state, formats dB, truncates long labels, and expires cleanly" {
    var hud: VolumeHud = .{};
    try std.testing.expect(!hud.isVisible(0));

    hud.show(1000, -25, false, "4.4mm BAL");
    try std.testing.expect(hud.isVisible(1000));
    try std.testing.expect(hud.isVisible(2999));
    try std.testing.expect(!hud.isVisible(3000));
    try std.testing.expectEqual(@as(i16, -25), hud.volume_half_db);
    try std.testing.expect(!hud.muted);
    try std.testing.expectEqualStrings("4.4mm BAL", hud.outputLabel());

    var db_buf: [16]u8 = @splat(0);
    try std.testing.expectEqualStrings("-12.5 dB", hud.formatDb(&db_buf));

    // Re-showing extends expiry and handles muted + overlong output label safely.
    hud.showFor(2500, 1500, 0, true, "Very Long Bluetooth LDAC Output Name Beyond 32 Bytes");
    try std.testing.expect(hud.isVisible(3999));
    try std.testing.expect(!hud.isVisible(4000));
    try std.testing.expectEqual(@as(usize, max_output_label_len), hud.outputLabel().len);
    try std.testing.expectEqualStrings("MUTE", hud.formatDb(&db_buf));

    hud.hide();
    try std.testing.expect(!hud.isVisible(2600));
}

test "RawInputs.sampleMmio decodes all 7 active-low GPIO signals accurately" {
    const MockPortMmio = struct {
        port3_pcntr2: u32 = 0xFFFF_FFFF,
        port4_pcntr2: u32 = 0xFFFF_FFFF,
        port9_pcntr2: u32 = 0xFFFF_FFFF,

        fn bus(self: *@This()) hal_mmio.MmioBus {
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
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const p3 = hal_mmio.port_io.port0_base + 3 * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
            const p4 = hal_mmio.port_io.port0_base + 4 * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
            const p9 = hal_mmio.port_io.port0_base + 9 * hal_mmio.port_io.port_stride + hal_mmio.port_io.off_pcntr2;
            if (addr == p3) return self.port3_pcntr2;
            if (addr == p4) return self.port4_pcntr2;
            if (addr == p9) return self.port9_pcntr2;
            return 0xFFFF_FFFF;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    var mock: MockPortMmio = .{};
    const idle = RawInputs.sampleMmio(mock.bus());
    try std.testing.expect(!idle.page_prev and !idle.page_next and !idle.vol_up and !idle.vol_down and !idle.cam_shutter and !idle.power and !idle.cover_closed);

    // Pull PAGE_NEXT_N (P310), CAM_SHUTTER_N (P909), and COVER_INT_N (P412) low.
    mock.port3_pcntr2 &= ~(@as(u32, 1) << gpio.buttons.page_next_n.port.pin);
    mock.port9_pcntr2 &= ~(@as(u32, 1) << gpio.camera.shutter_n.port.pin);
    mock.port4_pcntr2 &= ~(@as(u32, 1) << gpio.buttons.cover_int_n.port.pin);

    const active = RawInputs.sampleMmio(mock.bus());
    try std.testing.expect(!active.page_prev);
    try std.testing.expect(active.page_next);
    try std.testing.expect(!active.vol_up);
    try std.testing.expect(!active.vol_down);
    try std.testing.expect(active.cam_shutter);
    try std.testing.expect(!active.power);
    try std.testing.expect(active.cover_closed);
}
