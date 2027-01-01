//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! STMicro LIS2DTW12TR (`I2C_SENS` @ 0x18) 3-axis accelerometer Auto-Rotate
//! manager (`0 / 90 / 180 / 270 deg`) with tilt hysteresis, settle debounce,
//! flat-table deadzone, Orientation Lock, automatic `180 deg` page/volume button
//! flip helper, hardware Button Remap config, Smart Cover Hall wake-sleep toggle,
//! and Auto-Sleep timeout (`1/3/5/10/15/30 min` / `Never`) idle countdown FSM.

const std = @import("std");
const hal_mmio = @import("hal_mmio.zig");
const bsp_bindings = @import("bsp_bindings.zig");
const ipc_layout = @import("ipc_layout.zig");
const i2c = @import("i2c.zig");
const button_ergonomics = @import("button_ergonomics.zig");

pub const LIS2DTW12_ADDR: u7 = i2c.addr.lis2dtw12;
pub const LIS2DTW12_WHO_AM_I: u8 = 0x44;
pub const LIS2DTW12_REG_WHO_AM_I: u8 = 0x0F;
pub const LIS2DTW12_REG_CTRL6: u8 = 0x25;
pub const LIS2DTW12_REG_OUT_X_L: u8 = 0x28;

pub const ButtonId = button_ergonomics.ButtonId;
pub const EventKind = button_ergonomics.EventKind;

/// Full-scale accelerometer sensitivity matching `parts/lis2dtw12.zig` and `hw_services.zig`.
pub const FullScale = enum(u2) {
    g2 = 0,
    g4 = 1,
    g8 = 2,
    g16 = 3,

    pub fn ugPerLsb(self: FullScale) i32 {
        return switch (self) {
            .g2 => 244,
            .g4 => 488,
            .g8 => 976,
            .g16 => 1952,
        };
    }
};

/// 3-axis acceleration sample in milli-g (`1000 mg = 1 g`).
/// Axis convention matches `parts/lis2dtw12.zig` `OrientationPreset.gravityMg`:
/// - `deg_0` (portrait):     `x ~ 0, y ~ +1000`
/// - `deg_90` (landscape):   `x ~ +1000, y ~ 0`
/// - `deg_180` (inverted):   `x ~ 0, y ~ -1000`
/// - `deg_270` (landscape):  `x ~ -1000, y ~ 0`
/// - flat on table:          `x ~ 0, y ~ 0, |z| ~ 1000`
pub const AccelSample = struct {
    x_mg: i32 = 0,
    y_mg: i32 = 1000,
    z_mg: i32 = 0,
};

/// Display rotation in clockwise 90-degree increments.
pub const Orientation = enum(u8) {
    deg_0 = 0,
    deg_90 = 1,
    deg_180 = 2,
    deg_270 = 3,

    pub fn degrees(self: Orientation) u16 {
        return switch (self) {
            .deg_0 => 0,
            .deg_90 => 90,
            .deg_180 => 180,
            .deg_270 => 270,
        };
    }

    pub fn isPortrait(self: Orientation) bool {
        return self == .deg_0 or self == .deg_180;
    }

    pub fn isLandscape(self: Orientation) bool {
        return self == .deg_90 or self == .deg_270;
    }

    pub fn isInverted(self: Orientation) bool {
        return self == .deg_180;
    }

    pub fn shouldFlipButtons(self: Orientation) bool {
        return self == .deg_180;
    }

    pub fn label(self: Orientation) []const u8 {
        return switch (self) {
            .deg_0 => "0 deg",
            .deg_90 => "90 deg",
            .deg_180 => "180 deg",
            .deg_270 => "270 deg",
        };
    }

    pub fn nextCw(self: Orientation) Orientation {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }

    pub fn opposite(self: Orientation) Orientation {
        return @fromBackingInt(@intCast((@backingInt(self) + 2) % 4));
    }
};

/// Return logical `(w, h)` for a physical panel rotated by `orient`.
pub fn logicalDimensions(panel_w: u16, panel_h: u16, orient: Orientation) struct { w: u16, h: u16 } {
    return switch (orient) {
        .deg_0, .deg_180 => .{ .w = panel_w, .h = panel_h },
        .deg_90, .deg_270 => .{ .w = panel_h, .h = panel_w },
    };
}

/// Transform raw TT21100 panel coordinates `(raw_x, raw_y)` into logical coordinates
/// matching the active display `orient` (`RA8FW-2380`).
pub fn transformTouchCoord(
    raw_x: u16,
    raw_y: u16,
    panel_w: u16,
    panel_h: u16,
    orient: Orientation,
) struct { x: u16, y: u16 } {
    const cx = @min(raw_x, panel_w -| 1);
    const cy = @min(raw_y, panel_h -| 1);
    return switch (orient) {
        .deg_0 => .{ .x = cx, .y = cy },
        .deg_180 => .{ .x = (panel_w -| 1) -| cx, .y = (panel_h -| 1) -| cy },
        .deg_90 => .{ .x = cy, .y = (panel_w -| 1) -| cx },
        .deg_270 => .{ .x = (panel_h -| 1) -| cy, .y = cx },
    };
}

/// Decodes one 14-bit left-justified little-endian LIS2DTW12 axis pair to milli-g.
pub fn decodeLis2dtw12AxisMg(lo: u8, hi: u8, fs: FullScale) i32 {
    const signed: i16 = @bitCast(@as(u16, lo) | (@as(u16, hi) << 8));
    return @divTrunc(@as(i32, signed >> 2) * fs.ugPerLsb(), 1000);
}

/// Decodes a 6-byte `OUT_X_L..OUT_Z_H` burst from `LIS2DTW12TR`.
pub fn decodeLis2dtw12Burst(xyz: [6]u8, fs: FullScale) AccelSample {
    return .{
        .x_mg = decodeLis2dtw12AxisMg(xyz[0], xyz[1], fs),
        .y_mg = decodeLis2dtw12AxisMg(xyz[2], xyz[3], fs),
        .z_mg = decodeLis2dtw12AxisMg(xyz[4], xyz[5], fs),
    };
}

/// Polls `LIS2DTW12 @ 0x18` on `I2C_SENS` (`RIIC0`), verifying `WHO_AM_I == 0x44`.
pub fn pollLis2dtw12(mmio: hal_mmio.MmioBus) ?AccelSample {
    var bus = bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return null;
    const lock = ipc_layout.riic0LockPtr();
    if (!lock.tryAcquireCpu0(mmio, 32)) return null;
    defer lock.releaseCpu0(mmio);
    var who: [1]u8 = .{0};
    bus.writeRead(LIS2DTW12_ADDR, &.{LIS2DTW12_REG_WHO_AM_I}, &who) catch return null;
    if (who[0] != LIS2DTW12_WHO_AM_I) return null;
    var ctrl6: [1]u8 = .{0x14};
    bus.writeRead(LIS2DTW12_ADDR, &.{LIS2DTW12_REG_CTRL6}, &ctrl6) catch return null;
    const fs: FullScale = @fromBackingInt(@as(u2, @truncate((ctrl6[0] >> 4) & 0x03)));
    var xyz: [6]u8 = undefined;
    bus.writeRead(LIS2DTW12_ADDR, &.{LIS2DTW12_REG_OUT_X_L}, &xyz) catch return null;
    return decodeLis2dtw12Burst(xyz, fs);
}

pub const AutoRotateConfig = struct {
    enabled: bool = true,
    locked: bool = false,
    /// Ignore orientation switches when `|z_mg| >= flat_z_deadzone_mg` (flat on table).
    flat_z_deadzone_mg: i32 = 820,
    /// Dominant in-plane axis magnitude required to classify an orientation.
    enter_tilt_mg: i32 = 620,
    /// Dominant in-plane axis must beat the orthogonal axis by this margin (tilt hysteresis).
    axis_hysteresis_margin_mg: i32 = 220,
    /// Consecutive agreeing samples required before committing a rotation.
    settle_samples: u8 = 4,
    /// Minimum dwell time (ms) a candidate orientation must hold before committing.
    settle_min_ms: u64 = 250,
    /// Automatically swap page/volume physical buttons when rotated 180 degrees.
    auto_flip_buttons_180: bool = true,
};

/// Debounced, hysteresis-stabilized 4-way accelerometer auto-rotate manager.
pub const OrientationManager = struct {
    current: Orientation = .deg_0,
    pending: ?Orientation = null,
    pending_count: u8 = 0,
    pending_since_ms: u64 = 0,
    is_flat: bool = false,
    config: AutoRotateConfig = .{},

    pub fn init(cfg: AutoRotateConfig) OrientationManager {
        return .{ .config = cfg };
    }

    pub fn setLocked(self: *OrientationManager, locked: bool) void {
        self.config.locked = locked;
        if (locked) self.clearPending();
    }

    pub fn setAutoRotateEnabled(self: *OrientationManager, enabled: bool) void {
        self.config.enabled = enabled;
        if (!enabled) self.clearPending();
    }

    pub fn setManualOrientation(self: *OrientationManager, orient: Orientation) void {
        self.current = orient;
        self.clearPending();
    }

    fn clearPending(self: *OrientationManager) void {
        self.pending = null;
        self.pending_count = 0;
        self.pending_since_ms = 0;
    }

    /// Classifies a single accelerometer sample into a candidate orientation,
    /// or `null` when flat on a table or inside the diagonal hysteresis band.
    pub fn classifySample(self: *const OrientationManager, s: AccelSample) ?Orientation {
        const ax: u32 = @abs(s.x_mg);
        const ay: u32 = @abs(s.y_mg);
        const az: u32 = @abs(s.z_mg);

        const flat_z: u32 = @intCast(@max(self.config.flat_z_deadzone_mg, 0));
        const enter_tilt: u32 = @intCast(@max(self.config.enter_tilt_mg, 0));
        const margin: u32 = @intCast(@max(self.config.axis_hysteresis_margin_mg, 0));

        // Flat-table deadzone: strong Z gravity and insufficient tilt ignores small XY/Z noise.
        if (az >= flat_z and @max(ax, ay) < enter_tilt) {
            return null;
        }
        if (@max(ax, ay) < enter_tilt) {
            return null;
        }

        // Diagonal tilt hysteresis: dominant axis must clearly beat the orthogonal axis.
        if (ay >= ax) {
            if (ay - ax < margin) return null;
            return if (s.y_mg >= 0) .deg_0 else .deg_180;
        } else {
            if (ax - ay < margin) return null;
            return if (s.x_mg >= 0) .deg_90 else .deg_270;
        }
    }

    /// Processes one accelerometer sample at `now_ms`. Returns `true` if `self.current` changed.
    pub fn update(self: *OrientationManager, s: AccelSample, now_ms: u64) bool {
        const ax: u32 = @abs(s.x_mg);
        const ay: u32 = @abs(s.y_mg);
        const az: u32 = @abs(s.z_mg);
        const flat_z: u32 = @intCast(@max(self.config.flat_z_deadzone_mg, 0));
        const enter_tilt: u32 = @intCast(@max(self.config.enter_tilt_mg, 0));
        self.is_flat = az >= flat_z and @max(ax, ay) < enter_tilt;

        if (!self.config.enabled or self.config.locked) {
            self.clearPending();
            return false;
        }

        const candidate = self.classifySample(s) orelse {
            self.clearPending();
            return false;
        };

        if (candidate == self.current) {
            self.clearPending();
            return false;
        }

        if (self.pending) |p| {
            if (p == candidate) {
                self.pending_count +|= 1;
            } else {
                self.pending = candidate;
                self.pending_count = 1;
                self.pending_since_ms = now_ms;
            }
        } else {
            self.pending = candidate;
            self.pending_count = 1;
            self.pending_since_ms = now_ms;
        }

        const required_samples: u8 = @max(self.config.settle_samples, 1);
        const elapsed: u64 = now_ms -| self.pending_since_ms;
        if (self.pending_count >= required_samples and elapsed >= self.config.settle_min_ms) {
            self.current = candidate;
            self.clearPending();
            return true;
        }
        return false;
    }

    /// True when physical page and volume buttons should be inverted for `180 deg` grip.
    pub fn buttonsFlipped(self: *const OrientationManager) bool {
        return self.config.auto_flip_buttons_180 and self.current.shouldFlipButtons();
    }

    /// Maps a physical `ButtonId`, automatically swapping page and volume pairs at `180 deg`.
    pub fn mapPhysicalButton(self: *const OrientationManager, id: ButtonId) ButtonId {
        if (!self.buttonsFlipped()) return id;
        return flipButtonId180(id);
    }

    /// Maps a `button_ergonomics.EventKind`, flipping page and volume events at `180 deg`.
    pub fn mapButtonEventKind(self: *const OrientationManager, kind: EventKind) EventKind {
        if (!self.buttonsFlipped()) return kind;
        return flipEventKind180(kind);
    }
};

pub fn flipButtonId180(id: ButtonId) ButtonId {
    return switch (id) {
        .page_prev => .page_next,
        .page_next => .page_prev,
        .vol_up => .vol_down,
        .vol_down => .vol_up,
        .cam_shutter => .cam_shutter,
        .power => .power,
    };
}

pub fn flipEventKind180(kind: EventKind) EventKind {
    return switch (kind) {
        .page_prev_short => .page_next_short,
        .page_next_short => .page_prev_short,
        .page_prev_long => .page_next_long,
        .page_next_long => .page_prev_long,
        .vol_up_step => .vol_down_step,
        .vol_down_step => .vol_up_step,
        .vol_up_repeat => .vol_down_repeat,
        .vol_down_repeat => .vol_up_repeat,
        else => kind,
    };
}

/// The 4 user-remappable side buttons (page-prev/next, vol-down/up).
pub const RemappableButton = enum(u8) {
    page_prev = 0,
    page_next = 1,
    vol_down = 2,
    vol_up = 3,

    pub fn flipped180(self: RemappableButton) RemappableButton {
        return switch (self) {
            .page_prev => .page_next,
            .page_next => .page_prev,
            .vol_down => .vol_up,
            .vol_up => .vol_down,
        };
    }

    pub fn fromButtonId(id: ButtonId) ?RemappableButton {
        return switch (id) {
            .page_prev => .page_prev,
            .page_next => .page_next,
            .vol_down => .vol_down,
            .vol_up => .vol_up,
            .cam_shutter, .power => null,
        };
    }
};

/// Logical actions assignable to short or long presses of remappable hardware buttons.
pub const ButtonAction = enum(u8) {
    none = 0,
    page_prev = 1,
    page_next = 2,
    chapter_prev = 3,
    chapter_next = 4,
    vol_down = 5,
    vol_up = 6,
    play_pause = 7,
    toggle_frontlight = 8,
    refresh_gc16 = 9,
    toggle_orientation_lock = 10,
    bookmark_toggle = 11,
    open_menu = 12,
    sleep_now = 13,

    pub fn label(self: ButtonAction) []const u8 {
        return switch (self) {
            .none => "Disabled",
            .page_prev => "Previous Page",
            .page_next => "Next Page",
            .chapter_prev => "Previous Chapter",
            .chapter_next => "Next Chapter",
            .vol_down => "Volume Down",
            .vol_up => "Volume Up",
            .play_pause => "Play / Pause",
            .toggle_frontlight => "Toggle Frontlight",
            .refresh_gc16 => "Full Refresh (GC16)",
            .toggle_orientation_lock => "Orientation Lock",
            .bookmark_toggle => "Toggle Bookmark",
            .open_menu => "Open Menu",
            .sleep_now => "Sleep Now",
        };
    }
};

pub const ButtonBinding = struct {
    short_press: ButtonAction = .none,
    long_press: ButtonAction = .none,
};

/// Hardware button remap table for page-prev/next and vol-down/up short/long presses.
pub const ButtonRemapConfig = struct {
    bindings: [4]ButtonBinding = defaultBindings(),

    pub fn defaultBindings() [4]ButtonBinding {
        return .{
            .{ .short_press = .page_prev, .long_press = .chapter_prev },
            .{ .short_press = .page_next, .long_press = .chapter_next },
            .{ .short_press = .vol_down, .long_press = .vol_down },
            .{ .short_press = .vol_up, .long_press = .vol_up },
        };
    }

    pub fn get(self: *const ButtonRemapConfig, btn: RemappableButton) ButtonBinding {
        return self.bindings[@backingInt(btn)];
    }

    pub fn set(self: *ButtonRemapConfig, btn: RemappableButton, binding: ButtonBinding) void {
        self.bindings[@backingInt(btn)] = binding;
    }

    pub fn setShort(self: *ButtonRemapConfig, btn: RemappableButton, action: ButtonAction) void {
        self.bindings[@backingInt(btn)].short_press = action;
    }

    pub fn setLong(self: *ButtonRemapConfig, btn: RemappableButton, action: ButtonAction) void {
        self.bindings[@backingInt(btn)].long_press = action;
    }

    pub fn swapPageButtons(self: *ButtonRemapConfig) void {
        const tmp = self.bindings[@backingInt(RemappableButton.page_prev)];
        self.bindings[@backingInt(RemappableButton.page_prev)] = self.bindings[@backingInt(RemappableButton.page_next)];
        self.bindings[@backingInt(RemappableButton.page_next)] = tmp;
    }

    pub fn swapVolumeButtons(self: *ButtonRemapConfig) void {
        const tmp = self.bindings[@backingInt(RemappableButton.vol_down)];
        self.bindings[@backingInt(RemappableButton.vol_down)] = self.bindings[@backingInt(RemappableButton.vol_up)];
        self.bindings[@backingInt(RemappableButton.vol_up)] = tmp;
    }

    pub fn resetDefaults(self: *ButtonRemapConfig) void {
        self.bindings = defaultBindings();
    }

    /// Resolves a physical button press (applying `180 deg` flip if active) to its configured action.
    pub fn resolve(self: *const ButtonRemapConfig, physical_btn: RemappableButton, is_long: bool, flip_180: bool) ButtonAction {
        const logical_btn = if (flip_180) physical_btn.flipped180() else physical_btn;
        const binding = self.get(logical_btn);
        return if (is_long) binding.long_press else binding.short_press;
    }

    /// Resolves a `button_ergonomics.EventKind` through the remap table with optional `180 deg` flip.
    pub fn resolveEvent(self: *const ButtonRemapConfig, kind: EventKind, flip_180: bool) ?ButtonAction {
        return switch (kind) {
            .page_prev_short => self.resolve(.page_prev, false, flip_180),
            .page_next_short => self.resolve(.page_next, false, flip_180),
            .page_prev_long => self.resolve(.page_prev, true, flip_180),
            .page_next_long => self.resolve(.page_next, true, flip_180),
            .vol_down_step => self.resolve(.vol_down, false, flip_180),
            .vol_up_step => self.resolve(.vol_up, false, flip_180),
            .vol_down_repeat => self.resolve(.vol_down, true, flip_180),
            .vol_up_repeat => self.resolve(.vol_up, true, flip_180),
            else => null,
        };
    }
};

/// Preset Auto-Sleep timeout options (`1/3/5/10/15/30 min` or `Never`).
pub const AutoSleepTimeout = enum(u8) {
    min_1 = 0,
    min_3 = 1,
    min_5 = 2,
    min_10 = 3,
    min_15 = 4,
    min_30 = 5,
    never = 6,

    pub fn durationSeconds(self: AutoSleepTimeout) ?u16 {
        return switch (self) {
            .min_1 => 60,
            .min_3 => 180,
            .min_5 => 300,
            .min_10 => 600,
            .min_15 => 900,
            .min_30 => 1800,
            .never => null,
        };
    }

    pub fn durationMs(self: AutoSleepTimeout) ?u64 {
        const secs = self.durationSeconds() orelse return null;
        return @as(u64, secs) * 1000;
    }

    pub fn label(self: AutoSleepTimeout) []const u8 {
        return switch (self) {
            .min_1 => "1 min",
            .min_3 => "3 min",
            .min_5 => "5 min",
            .min_10 => "10 min",
            .min_15 => "15 min",
            .min_30 => "30 min",
            .never => "Never",
        };
    }

    pub fn next(self: AutoSleepTimeout) AutoSleepTimeout {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 7));
    }

    pub fn prev(self: AutoSleepTimeout) AutoSleepTimeout {
        return @fromBackingInt(@intCast((@backingInt(self) + 6) % 7));
    }
};

pub const SleepState = enum(u8) {
    awake = 0,
    dim_warning = 1,
    sleeping_idle = 2,
    sleeping_cover = 3,
    sleeping_manual = 4,
};

pub const SleepTransition = enum(u8) {
    none = 0,
    enter_dim_warning = 1,
    enter_sleep_idle = 2,
    enter_sleep_cover = 3,
    enter_sleep_manual = 4,
    wake_from_sleep = 5,
};

/// Smart Cover (Hall sensor) + Auto-Sleep idle countdown state machine.
pub const PowerUxManager = struct {
    smart_cover_enabled: bool = true,
    cover_closed: bool = false,
    auto_sleep: AutoSleepTimeout = .min_5,
    dim_lead_ms: u64 = 15_000,
    state: SleepState = .awake,
    last_activity_ms: u64 = 0,
    sleep_entered_ms: u64 = 0,
    inhibit_idle_sleep: bool = false,

    pub fn init(now_ms: u64) PowerUxManager {
        return .{ .last_activity_ms = now_ms };
    }

    pub fn setSmartCoverEnabled(self: *PowerUxManager, enabled: bool) void {
        self.smart_cover_enabled = enabled;
    }

    pub fn setAutoSleepTimeout(self: *PowerUxManager, timeout: AutoSleepTimeout) void {
        self.auto_sleep = timeout;
        if (timeout == .never and self.state == .dim_warning) {
            self.state = .awake;
        }
    }

    pub fn isSleeping(self: *const PowerUxManager) bool {
        return switch (self.state) {
            .sleeping_idle, .sleeping_cover, .sleeping_manual => true,
            .awake, .dim_warning => false,
        };
    }

    /// Records user interaction (touch/button), resetting the idle timer and waking if needed.
    pub fn noteActivity(self: *PowerUxManager, now_ms: u64) SleepTransition {
        self.last_activity_ms = now_ms;
        if (self.isSleeping()) {
            self.state = .awake;
            return .wake_from_sleep;
        }
        if (self.state == .dim_warning) {
            self.state = .awake;
        }
        return .none;
    }

    /// Handles debounced Hall cover state transitions (`COVER_INT_N`).
    pub fn onCoverChanged(self: *PowerUxManager, closed: bool, now_ms: u64) SleepTransition {
        const changed = self.cover_closed != closed;
        self.cover_closed = closed;
        if (!changed or !self.smart_cover_enabled) return .none;

        if (closed) {
            if (!self.isSleeping()) {
                self.state = .sleeping_cover;
                self.sleep_entered_ms = now_ms;
                return .enter_sleep_cover;
            }
            return .none;
        } else {
            self.last_activity_ms = now_ms;
            if (self.isSleeping()) {
                self.state = .awake;
                return .wake_from_sleep;
            }
            self.state = .awake;
            return .none;
        }
    }

    /// Explicitly puts the display into manual sleep (e.g., short press on Power button).
    pub fn requestManualSleep(self: *PowerUxManager, now_ms: u64) SleepTransition {
        if (self.isSleeping()) return .none;
        self.state = .sleeping_manual;
        self.sleep_entered_ms = now_ms;
        return .enter_sleep_manual;
    }

    /// Explicitly wakes the display from any sleep state.
    pub fn wake(self: *PowerUxManager, now_ms: u64) SleepTransition {
        self.last_activity_ms = now_ms;
        if (self.isSleeping()) {
            self.state = .awake;
            return .wake_from_sleep;
        }
        self.state = .awake;
        return .none;
    }

    /// Advances the idle auto-sleep countdown at `now_ms`.
    pub fn tick(self: *PowerUxManager, now_ms: u64) SleepTransition {
        if (self.isSleeping() or self.inhibit_idle_sleep) return .none;
        const limit_ms = self.auto_sleep.durationMs() orelse return .none;
        const idle_ms = now_ms -| self.last_activity_ms;

        if (idle_ms >= limit_ms) {
            self.state = .sleeping_idle;
            self.sleep_entered_ms = now_ms;
            return .enter_sleep_idle;
        }

        if (self.dim_lead_ms > 0 and limit_ms > self.dim_lead_ms) {
            const dim_at = limit_ms - self.dim_lead_ms;
            if (idle_ms >= dim_at and self.state == .awake) {
                self.state = .dim_warning;
                return .enter_dim_warning;
            }
        }
        return .none;
    }

    /// Returns milliseconds remaining until auto-sleep, or `null` if disabled or already sleeping.
    pub fn remainingIdleMs(self: *const PowerUxManager, now_ms: u64) ?u64 {
        if (self.isSleeping()) return null;
        const limit_ms = self.auto_sleep.durationMs() orelse return null;
        const idle_ms = now_ms -| self.last_activity_ms;
        return if (idle_ms >= limit_ms) 0 else limit_ms - idle_ms;
    }
};

test "LIS2DTW12 burst decode matches +/-4g 14-bit signed left-justified format" {
    // +1000 mg ~ 2049 counts << 2 = 0x2004, -1000 mg = 0xDFFC at +/-4g (488 ug/LSB).
    const s = decodeLis2dtw12Burst(.{ 0x04, 0x20, 0xFC, 0xDF, 0x00, 0x00 }, .g4);
    try std.testing.expectEqual(@as(i32, 999), s.x_mg);
    try std.testing.expectEqual(@as(i32, -999), s.y_mg);
    try std.testing.expectEqual(@as(i32, 0), s.z_mg);
}

test "OrientationManager auto-rotates 0/90/180/270 with hysteresis, settle debounce, flat deadzone, lock, and 180 button flip" {
    var mgr = OrientationManager.init(.{
        .settle_samples = 3,
        .settle_min_ms = 200,
    });
    try std.testing.expectEqual(Orientation.deg_0, mgr.current);
    try std.testing.expect(!mgr.buttonsFlipped());

    // Flat on table with small Z/XY noise must NOT trigger rotation.
    try std.testing.expect(!mgr.update(.{ .x_mg = 180, .y_mg = -150, .z_mg = 970 }, 100));
    try std.testing.expect(mgr.is_flat);
    try std.testing.expect(!mgr.update(.{ .x_mg = -220, .y_mg = 120, .z_mg = -960 }, 400));
    try std.testing.expect(mgr.is_flat);
    try std.testing.expectEqual(Orientation.deg_0, mgr.current);

    // Ambiguous 45-degree diagonal tilt inside hysteresis margin must NOT rotate.
    try std.testing.expect(!mgr.update(.{ .x_mg = 700, .y_mg = 680, .z_mg = 100 }, 500));
    try std.testing.expect(!mgr.update(.{ .x_mg = 700, .y_mg = 680, .z_mg = 100 }, 800));
    try std.testing.expectEqual(Orientation.deg_0, mgr.current);

    // Rotate cleanly to 90 deg: requires >= 3 samples AND >= 200 ms settle dwell.
    const s90 = AccelSample{ .x_mg = 980, .y_mg = 40, .z_mg = 80 };
    try std.testing.expect(!mgr.update(s90, 1000));
    try std.testing.expect(!mgr.update(s90, 1100));
    try std.testing.expect(!mgr.update(s90, 1150)); // 3 samples but only 150 ms < 200 ms
    try std.testing.expect(mgr.update(s90, 1210));
    try std.testing.expectEqual(Orientation.deg_90, mgr.current);
    try std.testing.expect(!mgr.buttonsFlipped());

    // Rotate to 180 deg -> automatically flips page and volume buttons.
    const s180 = AccelSample{ .x_mg = 20, .y_mg = -990, .z_mg = 50 };
    try std.testing.expect(!mgr.update(s180, 2000));
    try std.testing.expect(!mgr.update(s180, 2100));
    try std.testing.expect(mgr.update(s180, 2250));
    try std.testing.expectEqual(Orientation.deg_180, mgr.current);
    try std.testing.expect(mgr.buttonsFlipped());
    try std.testing.expectEqual(ButtonId.page_next, mgr.mapPhysicalButton(.page_prev));
    try std.testing.expectEqual(ButtonId.page_prev, mgr.mapPhysicalButton(.page_next));
    try std.testing.expectEqual(ButtonId.vol_down, mgr.mapPhysicalButton(.vol_up));
    try std.testing.expectEqual(ButtonId.vol_up, mgr.mapPhysicalButton(.vol_down));
    try std.testing.expectEqual(ButtonId.power, mgr.mapPhysicalButton(.power));
    try std.testing.expectEqual(EventKind.page_next_long, mgr.mapButtonEventKind(.page_prev_long));
    try std.testing.expectEqual(EventKind.vol_down_step, mgr.mapButtonEventKind(.vol_up_step));

    // Orientation lock blocks further auto-rotation to 270 deg.
    mgr.setLocked(true);
    const s270 = AccelSample{ .x_mg = -980, .y_mg = 10, .z_mg = 50 };
    try std.testing.expect(!mgr.update(s270, 3000));
    try std.testing.expect(!mgr.update(s270, 3150));
    try std.testing.expect(!mgr.update(s270, 3300));
    try std.testing.expectEqual(Orientation.deg_180, mgr.current);

    // Unlocking allows rotation to 270 deg.
    mgr.setLocked(false);
    try std.testing.expect(!mgr.update(s270, 4000));
    try std.testing.expect(!mgr.update(s270, 4150));
    try std.testing.expect(mgr.update(s270, 4250));
    try std.testing.expectEqual(Orientation.deg_270, mgr.current);
    try std.testing.expect(!mgr.buttonsFlipped());
}

test "ButtonRemapConfig resolves custom short/long mappings and respects 180-deg flip" {
    var remap: ButtonRemapConfig = .{};
    try std.testing.expectEqual(ButtonAction.page_prev, remap.resolve(.page_prev, false, false));
    try std.testing.expectEqual(ButtonAction.chapter_next, remap.resolve(.page_next, true, false));
    try std.testing.expectEqual(ButtonAction.page_next, remap.resolve(.page_prev, false, true));
    try std.testing.expectEqual(ButtonAction.vol_up, remap.resolve(.vol_down, false, true));

    // Customize vol_up short -> page_next, long -> toggle_frontlight.
    remap.set(.vol_up, .{ .short_press = .page_next, .long_press = .toggle_frontlight });
    try std.testing.expectEqual(ButtonAction.page_next, remap.resolve(.vol_up, false, false));
    try std.testing.expectEqual(ButtonAction.toggle_frontlight, remap.resolve(.vol_up, true, false));
    // Under 180-deg flip, pressing physical vol_down triggers logical vol_up binding.
    try std.testing.expectEqual(ButtonAction.toggle_frontlight, remap.resolveEvent(.vol_down_repeat, true).?);

    remap.swapPageButtons();
    try std.testing.expectEqual(ButtonAction.page_next, remap.resolve(.page_prev, false, false));
    remap.resetDefaults();
    try std.testing.expectEqual(ButtonAction.page_prev, remap.resolve(.page_prev, false, false));
}

test "PowerUxManager enforces Smart Cover toggle and Auto-Sleep 1/3/5/10/15/30/Never countdown" {
    // Verify exact preset durations.
    try std.testing.expectEqual(@as(?u64, 60_000), AutoSleepTimeout.min_1.durationMs());
    try std.testing.expectEqual(@as(?u64, 180_000), AutoSleepTimeout.min_3.durationMs());
    try std.testing.expectEqual(@as(?u64, 300_000), AutoSleepTimeout.min_5.durationMs());
    try std.testing.expectEqual(@as(?u64, 600_000), AutoSleepTimeout.min_10.durationMs());
    try std.testing.expectEqual(@as(?u64, 900_000), AutoSleepTimeout.min_15.durationMs());
    try std.testing.expectEqual(@as(?u64, 1_800_000), AutoSleepTimeout.min_30.durationMs());
    try std.testing.expectEqual(@as(?u64, null), AutoSleepTimeout.never.durationMs());

    var ux = PowerUxManager.init(1000);
    ux.setAutoSleepTimeout(.min_1); // 60 s timeout, 15 s dim warning -> dim at 45 s

    try std.testing.expectEqual(SleepTransition.none, ux.tick(40_000));
    try std.testing.expectEqual(@as(?u64, 21_000), ux.remainingIdleMs(40_000));
    try std.testing.expectEqual(SleepTransition.enter_dim_warning, ux.tick(46_000));
    try std.testing.expectEqual(SleepState.dim_warning, ux.state);

    // Activity during dim warning resets timer back to awake.
    try std.testing.expectEqual(SleepTransition.none, ux.noteActivity(50_000));
    try std.testing.expectEqual(SleepState.awake, ux.state);
    try std.testing.expectEqual(SleepTransition.none, ux.tick(90_000));

    // Full 60 s idle triggers sleeping_idle.
    try std.testing.expectEqual(SleepTransition.enter_dim_warning, ux.tick(96_000));
    try std.testing.expectEqual(SleepTransition.enter_sleep_idle, ux.tick(110_000));
    try std.testing.expect(ux.isSleeping());
    try std.testing.expectEqual(@as(?u64, null), ux.remainingIdleMs(115_000));

    // Wake on user activity.
    try std.testing.expectEqual(SleepTransition.wake_from_sleep, ux.noteActivity(120_000));
    try std.testing.expect(!ux.isSleeping());

    // Smart Cover enabled: close sleeps, open wakes.
    try std.testing.expectEqual(SleepTransition.enter_sleep_cover, ux.onCoverChanged(true, 125_000));
    try std.testing.expectEqual(SleepState.sleeping_cover, ux.state);
    try std.testing.expectEqual(SleepTransition.wake_from_sleep, ux.onCoverChanged(false, 130_000));
    try std.testing.expectEqual(SleepState.awake, ux.state);

    // Smart Cover disabled: Hall magnet transitions do nothing.
    ux.setSmartCoverEnabled(false);
    try std.testing.expectEqual(SleepTransition.none, ux.onCoverChanged(true, 135_000));
    try std.testing.expectEqual(SleepState.awake, ux.state);
    try std.testing.expectEqual(SleepTransition.none, ux.onCoverChanged(false, 140_000));

    // Never timeout never sleeps on tick.
    ux.setAutoSleepTimeout(.never);
    try std.testing.expectEqual(SleepTransition.none, ux.tick(10_000_000));
    try std.testing.expectEqual(SleepState.awake, ux.state);
}

test "pollLis2dtw12 yields cleanly when CPU1 holds Riic0BusLock" {
    const MockI2c = struct {
        starts: u32 = 0,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn r8(_: *anyopaque, addr: usize) u8 {
            if ((addr & 0xFF) == hal_mmio.riic.off_icsr2) return hal_mmio.riic.icsr2_tdre | (1 << 5) | (1 << 6) | hal_mmio.riic.icsr2_stop;
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2 and (val & hal_mmio.riic.iccr2_st) != 0) s.starts += 1;
        }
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

    var hw: MockI2c = .{};
    const lock = ipc_layout.riic0LockPtr();
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    defer lock.releaseCpu1(hw.bus());
    try std.testing.expectEqual(@as(?AccelSample, null), pollLis2dtw12(hw.bus()));
    try std.testing.expectEqual(@as(u32, 0), hw.starts);
}

test "RA8FW-2380: transformTouchCoord and logicalDimensions handle 0/90/180/270 rotations" {
    const w: u16 = 1072;
    const h: u16 = 1448;
    try std.testing.expectEqual(@as(u16, 1072), logicalDimensions(w, h, .deg_0).w);
    try std.testing.expectEqual(@as(u16, 1448), logicalDimensions(w, h, .deg_90).w);
    const p0 = transformTouchCoord(100, 200, w, h, .deg_0);
    try std.testing.expectEqual(@as(u16, 100), p0.x);
    try std.testing.expectEqual(@as(u16, 200), p0.y);
    const p180 = transformTouchCoord(100, 200, w, h, .deg_180);
    try std.testing.expectEqual(@as(u16, 971), p180.x);
    try std.testing.expectEqual(@as(u16, 1247), p180.y);
    const p90 = transformTouchCoord(100, 200, w, h, .deg_90);
    try std.testing.expectEqual(@as(u16, 200), p90.x);
    try std.testing.expectEqual(@as(u16, 971), p90.y);
    const p270 = transformTouchCoord(100, 200, w, h, .deg_270);
    try std.testing.expectEqual(@as(u16, 1247), p270.x);
    try std.testing.expectEqual(@as(u16, 100), p270.y);
}
