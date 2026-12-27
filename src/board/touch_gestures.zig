//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Stateful, zero-heap capacitive touch gesture recognizer for the 6-inch
//! 1072x1448 Carta 1300 E-Paper display (`TT21100` touch controller).
//!
//! Consumes raw `(down: bool, x: u16, y: u16, now_ms: u64)` samples plus
//! periodic `tick(now_ms)` calls and emits typed gesture events:
//! - `.down`, `.move` (continuous drag past 8 px deadzone), `.up`, `.cancel`
//! - `.tap` (< 450 ms and < 24 px drift, with double-tap window safety)
//! - `.long_press` (>= 450 ms held with < 24 px drift, single-shot while down)
//! - `.swipe_left`, `.swipe_right`, `.swipe_up`, `.swipe_down` (>= 60 px)
//! - `from_top_edge` (`y0 < 48`) and `from_bottom_edge` (`y0 > 1396`) flags
//! - `0..1071` / `0..1447` coordinate clamping and sticky-touch watchdog

const std = @import("std");

pub const DISPLAY_WIDTH: u16 = 1072;
pub const DISPLAY_HEIGHT: u16 = 1448;
pub const MAX_X: u16 = DISPLAY_WIDTH - 1;
pub const MAX_Y: u16 = DISPLAY_HEIGHT - 1;

pub const DEFAULT_DRAG_DEADZONE_PX: u16 = 8;
pub const DEFAULT_TAP_MAX_DRIFT_PX: u16 = 24;
pub const DEFAULT_TAP_MAX_DURATION_MS: u64 = 450;
pub const DEFAULT_LONG_PRESS_MS: u64 = 450;
pub const DEFAULT_SWIPE_MIN_PX: u16 = 60;
pub const DEFAULT_TOP_EDGE_MAX_Y: u16 = 48;
pub const DEFAULT_BOTTOM_EDGE_MIN_Y: u16 = 1396;
pub const DEFAULT_DOUBLE_TAP_WINDOW_MS: u64 = 350;
pub const DEFAULT_DOUBLE_TAP_RADIUS_PX: u16 = 48;
pub const DEFAULT_WATCHDOG_TIMEOUT_MS: u64 = 1200;

pub const MAX_BATCH_EVENTS: usize = 4;

pub const GestureKind = enum(u8) {
    down,
    move,
    up,
    cancel,
    tap,
    long_press,
    swipe_left,
    swipe_right,
    swipe_up,
    swipe_down,

    pub fn isSwipe(self: GestureKind) bool {
        return switch (self) {
            .swipe_left, .swipe_right, .swipe_up, .swipe_down => true,
            else => false,
        };
    }
};

pub const Config = struct {
    drag_deadzone_px: u16 = DEFAULT_DRAG_DEADZONE_PX,
    tap_max_drift_px: u16 = DEFAULT_TAP_MAX_DRIFT_PX,
    tap_max_duration_ms: u64 = DEFAULT_TAP_MAX_DURATION_MS,
    long_press_ms: u64 = DEFAULT_LONG_PRESS_MS,
    swipe_min_px: u16 = DEFAULT_SWIPE_MIN_PX,
    top_edge_max_y: u16 = DEFAULT_TOP_EDGE_MAX_Y,
    bottom_edge_min_y: u16 = DEFAULT_BOTTOM_EDGE_MIN_Y,
    double_tap_window_ms: u64 = DEFAULT_DOUBLE_TAP_WINDOW_MS,
    double_tap_radius_px: u16 = DEFAULT_DOUBLE_TAP_RADIUS_PX,
    watchdog_timeout_ms: u64 = DEFAULT_WATCHDOG_TIMEOUT_MS,
};

pub const GestureEvent = struct {
    kind: GestureKind,
    x: u16,
    y: u16,
    start_x: u16,
    start_y: u16,
    dx: i16 = 0,
    dy: i16 = 0,
    duration_ms: u64 = 0,
    timestamp_ms: u64 = 0,
    from_top_edge: bool = false,
    from_bottom_edge: bool = false,
    is_double_tap: bool = false,
};

pub const EventBatch = struct {
    items: [MAX_BATCH_EVENTS]GestureEvent = undefined,
    len: usize = 0,

    pub fn push(self: *EventBatch, ev: GestureEvent) void {
        if (self.len < MAX_BATCH_EVENTS) {
            self.items[self.len] = ev;
            self.len += 1;
        }
    }

    pub fn slice(self: *const EventBatch) []const GestureEvent {
        return self.items[0..self.len];
    }

    pub fn isEmpty(self: *const EventBatch) bool {
        return self.len == 0;
    }

    pub fn hasKind(self: *const EventBatch, kind: GestureKind) bool {
        return self.findKind(kind) != null;
    }

    pub fn findKind(self: *const EventBatch, kind: GestureKind) ?GestureEvent {
        for (self.slice()) |ev| {
            if (ev.kind == kind) return ev;
        }
        return null;
    }
};

pub fn clampX(x: u16) u16 {
    return @min(x, MAX_X);
}

pub fn clampY(y: u16) u16 {
    return @min(y, MAX_Y);
}

fn distSq(ax: u16, ay: u16, bx: u16, by: u16) u32 {
    const dx: i32 = @as(i32, ax) - @as(i32, bx);
    const dy: i32 = @as(i32, ay) - @as(i32, by);
    return @intCast(dx * dx + dy * dy);
}

fn signedDelta(cur: u16, start: u16) i16 {
    const diff: i32 = @as(i32, cur) - @as(i32, start);
    return @intCast(diff);
}

fn absI16(v: i16) u16 {
    return if (v < 0) @intCast(-@as(i32, v)) else @intCast(v);
}

pub const TouchGestureRecognizer = struct {
    config: Config = .{},

    active: bool = false,
    start_x: u16 = 0,
    start_y: u16 = 0,
    last_x: u16 = 0,
    last_y: u16 = 0,
    last_move_x: u16 = 0,
    last_move_y: u16 = 0,
    start_ms: u64 = 0,
    last_sample_ms: u64 = 0,
    max_drift_sq: u32 = 0,
    from_top_edge: bool = false,
    from_bottom_edge: bool = false,
    dragging: bool = false,
    long_press_fired: bool = false,

    last_tap_valid: bool = false,
    last_tap_ms: u64 = 0,
    last_tap_x: u16 = 0,
    last_tap_y: u16 = 0,

    pub fn init(config: Config) TouchGestureRecognizer {
        return .{ .config = config };
    }

    pub fn reset(self: *TouchGestureRecognizer) void {
        self.active = false;
        self.dragging = false;
        self.long_press_fired = false;
        self.max_drift_sq = 0;
        self.from_top_edge = false;
        self.from_bottom_edge = false;
        self.last_tap_valid = false;
    }

    pub fn isDown(self: *const TouchGestureRecognizer) bool {
        return self.active;
    }

    /// Consume a raw touch sample `(down, x, y, now_ms)`.
    ///
    /// Coordinates are clamped to `0..1071` x `0..1447`. On release (`down == false`),
    /// passing `(0, 0)` preserves the last active contact coordinates so hardware
    /// lift packets without coordinates (such as TT21100 `count == 0`) classify
    /// taps and swipes accurately.
    pub fn feed(
        self: *TouchGestureRecognizer,
        down: bool,
        raw_x: u16,
        raw_y: u16,
        now_ms: u64,
    ) EventBatch {
        var batch: EventBatch = .{};

        if (down) {
            const cx = clampX(raw_x);
            const cy = clampY(raw_y);

            if (self.active and self.isWatchdogExpired(now_ms)) {
                batch.push(self.cancelActive(now_ms));
            }

            if (!self.active) {
                self.beginTouch(cx, cy, now_ms, &batch);
            } else {
                self.continueTouch(cx, cy, now_ms, &batch);
            }
            return batch;
        }

        if (!self.active) return batch;

        if (self.isWatchdogExpired(now_ms)) {
            batch.push(self.cancelActive(now_ms));
            return batch;
        }

        const rx: u16 = if (raw_x == 0 and raw_y == 0) self.last_x else clampX(raw_x);
        const ry: u16 = if (raw_x == 0 and raw_y == 0) self.last_y else clampY(raw_y);
        self.finishTouch(rx, ry, now_ms, &batch);
        return batch;
    }

    /// Explicit coordinate-less lift helper (e.g. TT21100 `count == 0` packet).
    pub fn release(self: *TouchGestureRecognizer, now_ms: u64) EventBatch {
        var batch: EventBatch = .{};
        if (!self.active) return batch;

        if (self.isWatchdogExpired(now_ms)) {
            batch.push(self.cancelActive(now_ms));
            return batch;
        }

        self.finishTouch(self.last_x, self.last_y, now_ms, &batch);
        return batch;
    }

    /// Periodic time tick when no touch sample arrived.
    /// Fires single-shot `.long_press` while held stationary, or auto-cancels
    /// a sticky touch if no active sample arrives within `watchdog_timeout_ms`.
    pub fn tick(self: *TouchGestureRecognizer, now_ms: u64) EventBatch {
        var batch: EventBatch = .{};
        if (!self.active) return batch;

        if (self.isWatchdogExpired(now_ms)) {
            batch.push(self.cancelActive(now_ms));
            return batch;
        }

        self.maybeEmitLongPress(now_ms, &batch);
        return batch;
    }

    fn isWatchdogExpired(self: *const TouchGestureRecognizer, now_ms: u64) bool {
        if (self.config.watchdog_timeout_ms == 0) return false;
        return now_ms >= self.last_sample_ms and
            (now_ms - self.last_sample_ms) >= self.config.watchdog_timeout_ms;
    }

    fn cancelActive(self: *TouchGestureRecognizer, now_ms: u64) GestureEvent {
        const elapsed = if (now_ms >= self.start_ms) now_ms - self.start_ms else 0;
        const ev = GestureEvent{
            .kind = .cancel,
            .x = self.last_x,
            .y = self.last_y,
            .start_x = self.start_x,
            .start_y = self.start_y,
            .dx = signedDelta(self.last_x, self.start_x),
            .dy = signedDelta(self.last_y, self.start_y),
            .duration_ms = elapsed,
            .timestamp_ms = now_ms,
            .from_top_edge = self.from_top_edge,
            .from_bottom_edge = self.from_bottom_edge,
        };
        self.active = false;
        self.dragging = false;
        self.long_press_fired = false;
        self.last_tap_valid = false;
        return ev;
    }

    fn beginTouch(self: *TouchGestureRecognizer, x: u16, y: u16, now_ms: u64, batch: *EventBatch) void {
        self.active = true;
        self.start_x = x;
        self.start_y = y;
        self.last_x = x;
        self.last_y = y;
        self.last_move_x = x;
        self.last_move_y = y;
        self.start_ms = now_ms;
        self.last_sample_ms = now_ms;
        self.max_drift_sq = 0;
        self.from_top_edge = y < self.config.top_edge_max_y;
        self.from_bottom_edge = y > self.config.bottom_edge_min_y;
        self.dragging = false;
        self.long_press_fired = false;

        batch.push(.{
            .kind = .down,
            .x = x,
            .y = y,
            .start_x = x,
            .start_y = y,
            .dx = 0,
            .dy = 0,
            .duration_ms = 0,
            .timestamp_ms = now_ms,
            .from_top_edge = self.from_top_edge,
            .from_bottom_edge = self.from_bottom_edge,
        });
    }

    fn continueTouch(self: *TouchGestureRecognizer, x: u16, y: u16, now_ms: u64, batch: *EventBatch) void {
        self.last_x = x;
        self.last_y = y;
        self.last_sample_ms = now_ms;

        const d2 = distSq(x, y, self.start_x, self.start_y);
        if (d2 > self.max_drift_sq) self.max_drift_sq = d2;

        const elapsed = if (now_ms >= self.start_ms) now_ms - self.start_ms else 0;
        const deadzone_sq: u32 = @as(u32, self.config.drag_deadzone_px) * @as(u32, self.config.drag_deadzone_px);
        const crossed_deadzone = !self.dragging and d2 > deadzone_sq;
        const moved_while_dragging = self.dragging and (x != self.last_move_x or y != self.last_move_y);

        if (crossed_deadzone or moved_while_dragging) {
            self.dragging = true;
            self.last_move_x = x;
            self.last_move_y = y;
            batch.push(.{
                .kind = .move,
                .x = x,
                .y = y,
                .start_x = self.start_x,
                .start_y = self.start_y,
                .dx = signedDelta(x, self.start_x),
                .dy = signedDelta(y, self.start_y),
                .duration_ms = elapsed,
                .timestamp_ms = now_ms,
                .from_top_edge = self.from_top_edge,
                .from_bottom_edge = self.from_bottom_edge,
            });
        }

        self.maybeEmitLongPress(now_ms, batch);
    }

    fn maybeEmitLongPress(self: *TouchGestureRecognizer, now_ms: u64, batch: *EventBatch) void {
        if (self.long_press_fired) return;
        const elapsed = if (now_ms >= self.start_ms) now_ms - self.start_ms else 0;
        if (elapsed < self.config.long_press_ms) return;

        const tap_drift_sq: u32 = @as(u32, self.config.tap_max_drift_px) * @as(u32, self.config.tap_max_drift_px);
        if (self.max_drift_sq >= tap_drift_sq) return;

        self.long_press_fired = true;
        self.last_tap_valid = false;
        batch.push(.{
            .kind = .long_press,
            .x = self.last_x,
            .y = self.last_y,
            .start_x = self.start_x,
            .start_y = self.start_y,
            .dx = signedDelta(self.last_x, self.start_x),
            .dy = signedDelta(self.last_y, self.start_y),
            .duration_ms = elapsed,
            .timestamp_ms = now_ms,
            .from_top_edge = self.from_top_edge,
            .from_bottom_edge = self.from_bottom_edge,
        });
    }

    fn finishTouch(self: *TouchGestureRecognizer, x: u16, y: u16, now_ms: u64, batch: *EventBatch) void {
        self.last_x = x;
        self.last_y = y;
        const d2 = distSq(x, y, self.start_x, self.start_y);
        if (d2 > self.max_drift_sq) self.max_drift_sq = d2;

        const dx = signedDelta(x, self.start_x);
        const dy = signedDelta(y, self.start_y);
        const elapsed = if (now_ms >= self.start_ms) now_ms - self.start_ms else 0;
        const from_top = self.from_top_edge;
        const from_bottom = self.from_bottom_edge;
        const sx = self.start_x;
        const sy = self.start_y;
        const was_long_press = self.long_press_fired;
        const peak_drift_sq = self.max_drift_sq;

        self.active = false;
        self.dragging = false;
        self.long_press_fired = false;

        batch.push(.{
            .kind = .up,
            .x = x,
            .y = y,
            .start_x = sx,
            .start_y = sy,
            .dx = dx,
            .dy = dy,
            .duration_ms = elapsed,
            .timestamp_ms = now_ms,
            .from_top_edge = from_top,
            .from_bottom_edge = from_bottom,
        });

        if (was_long_press) {
            self.last_tap_valid = false;
            return;
        }

        const abs_dx = absI16(dx);
        const abs_dy = absI16(dy);
        if (abs_dx >= self.config.swipe_min_px or abs_dy >= self.config.swipe_min_px) {
            self.last_tap_valid = false;
            const swipe_kind: GestureKind = if (abs_dx >= abs_dy)
                (if (dx >= 0) .swipe_right else .swipe_left)
            else
                (if (dy >= 0) .swipe_down else .swipe_up);
            batch.push(.{
                .kind = swipe_kind,
                .x = x,
                .y = y,
                .start_x = sx,
                .start_y = sy,
                .dx = dx,
                .dy = dy,
                .duration_ms = elapsed,
                .timestamp_ms = now_ms,
                .from_top_edge = from_top,
                .from_bottom_edge = from_bottom,
            });
            return;
        }

        const tap_drift_sq: u32 = @as(u32, self.config.tap_max_drift_px) * @as(u32, self.config.tap_max_drift_px);
        if (elapsed < self.config.tap_max_duration_ms and peak_drift_sq < tap_drift_sq) {
            const dbl_radius_sq: u32 = @as(u32, self.config.double_tap_radius_px) * @as(u32, self.config.double_tap_radius_px);
            const is_double = self.last_tap_valid and
                now_ms >= self.last_tap_ms and
                (now_ms - self.last_tap_ms) <= self.config.double_tap_window_ms and
                distSq(x, y, self.last_tap_x, self.last_tap_y) <= dbl_radius_sq;

            if (is_double) {
                // Consume the double-tap window so a rapid 3rd tap starts a fresh sequence.
                self.last_tap_valid = false;
            } else {
                self.last_tap_valid = true;
                self.last_tap_ms = now_ms;
                self.last_tap_x = x;
                self.last_tap_y = y;
            }

            batch.push(.{
                .kind = .tap,
                .x = x,
                .y = y,
                .start_x = sx,
                .start_y = sy,
                .dx = dx,
                .dy = dy,
                .duration_ms = elapsed,
                .timestamp_ms = now_ms,
                .from_top_edge = from_top,
                .from_bottom_edge = from_bottom,
                .is_double_tap = is_double,
            });
            return;
        }

        // Intermediate drag (>= 24 px drift or >= 450 ms without long-press) ends with `.up` only.
        self.last_tap_valid = false;
    }
};

test "tap recognition: < 450 ms and < 24 px drift emits down, up, tap" {
    var rec = TouchGestureRecognizer.init(.{});

    const b1 = rec.feed(true, 500, 700, 100);
    try std.testing.expectEqual(@as(usize, 1), b1.len);
    try std.testing.expectEqual(GestureKind.down, b1.items[0].kind);
    try std.testing.expect(!b1.items[0].from_top_edge);
    try std.testing.expect(!b1.items[0].from_bottom_edge);

    // Slight finger jitter within 24 px drift (and past 8 px drag deadzone is still < 24 px).
    const b2 = rec.feed(true, 512, 708, 200);
    try std.testing.expect(b2.hasKind(.move));

    // Release at 549 ms (elapsed 449 ms < 450 ms) with coordinate-less lift (0, 0).
    const b3 = rec.feed(false, 0, 0, 549);
    try std.testing.expectEqual(@as(usize, 2), b3.len);
    try std.testing.expectEqual(GestureKind.up, b3.items[0].kind);
    try std.testing.expectEqual(GestureKind.tap, b3.items[1].kind);
    try std.testing.expectEqual(@as(u16, 512), b3.items[1].x);
    try std.testing.expectEqual(@as(u16, 708), b3.items[1].y);
    try std.testing.expect(!b3.items[1].is_double_tap);
    try std.testing.expect(!rec.isDown());

    // Excursion out past 24 px and back to origin must NOT be misclassified as tap.
    _ = rec.feed(true, 400, 400, 1000);
    _ = rec.feed(true, 430, 400, 1040);
    _ = rec.feed(true, 400, 400, 1080);
    const b_back = rec.feed(false, 400, 400, 1120);
    try std.testing.expectEqual(@as(usize, 1), b_back.len);
    try std.testing.expectEqual(GestureKind.up, b_back.items[0].kind);
    try std.testing.expect(!b_back.hasKind(.tap));
}

test "double-tap window safety: rapid pair sets is_double_tap once, third tap resets, far or late taps do not trigger" {
    var rec = TouchGestureRecognizer.init(.{});

    // Tap 1 at (500, 600), released at t=150.
    _ = rec.feed(true, 500, 600, 100);
    const t1 = rec.feed(false, 500, 600, 150);
    try std.testing.expect(t1.hasKind(.tap));
    try std.testing.expect(!t1.findKind(.tap).?.is_double_tap);

    // Tap 2 within 350 ms and within 48 px -> is_double_tap = true.
    _ = rec.feed(true, 510, 610, 260);
    const t2 = rec.feed(false, 510, 610, 320);
    try std.testing.expect(t2.hasKind(.tap));
    try std.testing.expect(t2.findKind(.tap).?.is_double_tap);

    // Tap 3 immediately after must NOT chain-fire double-tap.
    _ = rec.feed(true, 512, 612, 360);
    const t3 = rec.feed(false, 512, 612, 410);
    try std.testing.expect(t3.hasKind(.tap));
    try std.testing.expect(!t3.findKind(.tap).?.is_double_tap);

    // Tap 4 within window of Tap 3, but too far away (> 48 px) -> not double-tap.
    _ = rec.feed(true, 700, 612, 460);
    const t4 = rec.feed(false, 700, 612, 500);
    try std.testing.expect(t4.hasKind(.tap));
    try std.testing.expect(!t4.findKind(.tap).?.is_double_tap);

    // Tap 5 at same spot as Tap 4, but after 350 ms window -> not double-tap.
    _ = rec.feed(true, 700, 612, 860);
    const t5 = rec.feed(false, 700, 612, 900);
    try std.testing.expect(t5.hasKind(.tap));
    try std.testing.expect(!t5.findKind(.tap).?.is_double_tap);
}

test "long-press single-shot fires once while pressed and suppresses tap on release" {
    var rec = TouchGestureRecognizer.init(.{});

    _ = rec.feed(true, 320, 640, 1000);
    // Just before 450 ms -> no long_press yet.
    try std.testing.expect(rec.tick(1449).isEmpty());

    // At exactly 450 ms -> single-shot long_press fires while still pressed.
    const lp = rec.tick(1450);
    try std.testing.expectEqual(@as(usize, 1), lp.len);
    try std.testing.expectEqual(GestureKind.long_press, lp.items[0].kind);
    try std.testing.expectEqual(@as(u64, 450), lp.items[0].duration_ms);
    try std.testing.expect(rec.isDown());

    // Subsequent held samples and ticks must NEVER re-fire long_press.
    try std.testing.expect(rec.feed(true, 322, 641, 1600).isEmpty());
    try std.testing.expect(rec.tick(1900).isEmpty());

    // Release emits `.up` only (no `.tap`, no `.swipe_*`).
    const rel = rec.release(1950);
    try std.testing.expectEqual(@as(usize, 1), rel.len);
    try std.testing.expectEqual(GestureKind.up, rel.items[0].kind);
    try std.testing.expect(!rec.isDown());

    // Holding past 450 ms after drifting >= 24 px must NOT fire long_press.
    _ = rec.feed(true, 300, 600, 3000);
    _ = rec.feed(true, 325, 600, 3100);
    try std.testing.expect(rec.tick(3600).isEmpty());
    _ = rec.release(3650);
}

test "drag and move deadzone suppresses jitter <= 8 px and streams continuous moves past 8 px" {
    var rec = TouchGestureRecognizer.init(.{});

    _ = rec.feed(true, 200, 800, 10);
    // Exactly 8 px movement stays inside deadzone.
    try std.testing.expect(rec.feed(true, 208, 800, 20).isEmpty());
    try std.testing.expect(rec.feed(true, 200, 808, 30).isEmpty());
    try std.testing.expect(rec.feed(true, 195, 795, 40).isEmpty());

    // 9 px movement crosses deadzone and emits `.move`.
    const m1 = rec.feed(true, 209, 800, 50);
    try std.testing.expectEqual(@as(usize, 1), m1.len);
    try std.testing.expectEqual(GestureKind.move, m1.items[0].kind);
    try std.testing.expectEqual(@as(i16, 9), m1.items[0].dx);
    try std.testing.expectEqual(@as(i16, 0), m1.items[0].dy);

    // Duplicate coordinate while dragging emits nothing.
    try std.testing.expect(rec.feed(true, 209, 800, 60).isEmpty());

    // Continuous 1 px slider steps emit `.move` once dragging started.
    const m2 = rec.feed(true, 210, 800, 70);
    try std.testing.expectEqual(@as(usize, 1), m2.len);
    try std.testing.expectEqual(GestureKind.move, m2.items[0].kind);
    try std.testing.expectEqual(@as(u16, 210), m2.items[0].x);

    const m3 = rec.feed(true, 235, 802, 80);
    try std.testing.expectEqual(@as(usize, 1), m3.len);
    try std.testing.expectEqual(@as(i16, 35), m3.items[0].dx);

    // Short slider drag (35 px < 60 px swipe, >= 24 px tap drift) ends with `.up` only.
    const up = rec.release(90);
    try std.testing.expectEqual(@as(usize, 1), up.len);
    try std.testing.expectEqual(GestureKind.up, up.items[0].kind);
}

test "all four swipe directions require >= 60 px primary travel" {
    var rec = TouchGestureRecognizer.init(.{});

    // Swipe right (+60 px)
    _ = rec.feed(true, 400, 700, 0);
    _ = rec.feed(true, 460, 710, 40);
    const sr = rec.release(60);
    try std.testing.expectEqual(GestureKind.swipe_right, sr.items[1].kind);
    try std.testing.expectEqual(@as(i16, 60), sr.items[1].dx);

    // Swipe left (-90 px)
    _ = rec.feed(true, 500, 700, 200);
    _ = rec.feed(true, 410, 690, 250);
    const sl = rec.release(280);
    try std.testing.expectEqual(GestureKind.swipe_left, sl.items[1].kind);
    try std.testing.expectEqual(@as(i16, -90), sl.items[1].dx);

    // Swipe down (+120 px)
    _ = rec.feed(true, 500, 200, 400);
    _ = rec.feed(true, 515, 320, 450);
    const sd = rec.release(480);
    try std.testing.expectEqual(GestureKind.swipe_down, sd.items[1].kind);
    try std.testing.expectEqual(@as(i16, 120), sd.items[1].dy);

    // Swipe up (-150 px)
    _ = rec.feed(true, 500, 900, 600);
    _ = rec.feed(true, 490, 750, 650);
    const su = rec.release(680);
    try std.testing.expectEqual(GestureKind.swipe_up, su.items[1].kind);
    try std.testing.expectEqual(@as(i16, -150), su.items[1].dy);

    // 59 px travel must NOT trigger a swipe.
    _ = rec.feed(true, 500, 700, 800);
    _ = rec.feed(true, 559, 700, 840);
    const short_drag = rec.release(860);
    try std.testing.expectEqual(@as(usize, 1), short_drag.len);
    try std.testing.expectEqual(GestureKind.up, short_drag.items[0].kind);
}

test "top and bottom edge flags track start y0 boundaries accurately" {
    var rec = TouchGestureRecognizer.init(.{});

    // y0 = 47 -> from_top_edge = true (QuickShade pull-down)
    const d_top = rec.feed(true, 500, 47, 10);
    try std.testing.expect(d_top.items[0].from_top_edge);
    try std.testing.expect(!d_top.items[0].from_bottom_edge);
    _ = rec.feed(true, 500, 220, 60);
    const s_top = rec.release(90);
    try std.testing.expectEqual(GestureKind.swipe_down, s_top.items[1].kind);
    try std.testing.expect(s_top.items[1].from_top_edge);
    try std.testing.expectEqual(@as(u16, 47), s_top.items[1].start_y);

    // y0 = 48 -> NOT top edge
    const d_not_top = rec.feed(true, 500, 48, 200);
    try std.testing.expect(!d_not_top.items[0].from_top_edge);
    _ = rec.release(230);

    // y0 = 1396 -> NOT bottom edge
    const d_not_bot = rec.feed(true, 500, 1396, 300);
    try std.testing.expect(!d_not_bot.items[0].from_bottom_edge);
    _ = rec.release(330);

    // y0 = 1397 -> from_bottom_edge = true (Home/Switcher swipe-up)
    const d_bot = rec.feed(true, 500, 1397, 400);
    try std.testing.expect(!d_bot.items[0].from_top_edge);
    try std.testing.expect(d_bot.items[0].from_bottom_edge);
    _ = rec.feed(true, 500, 1200, 450);
    const s_bot = rec.release(480);
    try std.testing.expectEqual(GestureKind.swipe_up, s_bot.items[1].kind);
    try std.testing.expect(s_bot.items[1].from_bottom_edge);
    try std.testing.expectEqual(@as(u16, 1397), s_bot.items[1].start_y);
}

test "coordinate clamping restricts raw samples to 0..1071 and 0..1447" {
    var rec = TouchGestureRecognizer.init(.{});

    const d = rec.feed(true, 4095, 2500, 10);
    try std.testing.expectEqual(@as(u16, 1071), d.items[0].x);
    try std.testing.expectEqual(@as(u16, 1447), d.items[0].y);
    try std.testing.expect(d.items[0].from_bottom_edge);

    const up = rec.feed(false, 9999, 9999, 80);
    try std.testing.expectEqual(@as(u16, 1071), up.items[0].x);
    try std.testing.expectEqual(@as(u16, 1447), up.items[0].y);
    try std.testing.expect(up.hasKind(.tap));
}

test "missed-release sticky-touch watchdog cancels stale contact and recovers cleanly" {
    var rec = TouchGestureRecognizer.init(.{
        .watchdog_timeout_ms = 1000,
    });

    // Finger touches down and hardware misses the release interrupt.
    _ = rec.feed(true, 300, 400, 100);
    // Active samples refresh the watchdog timer so held drags stay alive indefinitely.
    _ = rec.feed(true, 340, 400, 800);
    try std.testing.expect(rec.tick(1799).isEmpty());

    // 1000 ms after last sample (t = 1800) watchdog auto-cancels.
    const canceled = rec.tick(1800);
    try std.testing.expectEqual(@as(usize, 1), canceled.len);
    try std.testing.expectEqual(GestureKind.cancel, canceled.items[0].kind);
    try std.testing.expect(!rec.isDown());

    // Next touch works immediately with clean state.
    const next_down = rec.feed(true, 100, 100, 1850);
    try std.testing.expectEqual(@as(usize, 1), next_down.len);
    try std.testing.expectEqual(GestureKind.down, next_down.items[0].kind);

    // If a new touch down arrives after a missed release without an intervening tick,
    // recognizer emits `.cancel` for the stale touch followed by `.down` for the new one.
    const recovered = rec.feed(true, 600, 700, 3000);
    try std.testing.expectEqual(@as(usize, 2), recovered.len);
    try std.testing.expectEqual(GestureKind.cancel, recovered.items[0].kind);
    try std.testing.expectEqual(GestureKind.down, recovered.items[1].kind);
    try std.testing.expectEqual(@as(u16, 600), recovered.items[1].x);
    try std.testing.expectEqual(@as(u16, 700), recovered.items[1].y);

    const tap_after = rec.release(3100);
    try std.testing.expect(tap_after.hasKind(.tap));
}
