// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Brighton Sikarskie

//! Global CPU0 input wiring for `src/main.zig`:
//! - `TT21100` RIIC0 HID packet reads (Renesas HUM Ch 39.3.4 `ICSR2.RDRF` + `ICMR3.WAIT/ACKWP/ACKBT`,
//!   `U304` `TP_PWR_EN` isolator guard) feeding `board.touch_gestures` (tap / long-press / swipes,
//!   top-edge QuickShade pull-down from ANY app).
//! - `board.button_ergonomics` (30 ms debounce, 6 buttons + `DRV5032` Hall cover) routed into `fw_os`:
//!   page short/long, volume step + auto-repeat with a global Volume HUD pill, `VOL_UP+VOL_DOWN`
//!   pocket Play/Pause, `PAGE_PREV+PAGE_NEXT` GC16 clean refresh, `CAM_SHUTTER` snap / long-press
//!   Camera launch, `POWER` short sleep/wake and 1.5 s quick menu, and cover-close auto-sleep that
//!   keeps DAP playback running.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const board = @import("board");
const launcher_layout = @import("apps/launcher/layout.zig");
const launcher_shade_render = @import("apps/launcher/shade_render.zig");
const overlays = @import("hw_input_overlays.zig");

const tg = board.touch_gestures;
const be = board.button_ergonomics;
const riic = board.hal_mmio.riic;

pub const volume_hud_ms: u64 = 1500;
pub const hud_rect = ui_gfx.Rect.init(296, 1264, 480, 88);

pub const riic_off_icmr3: usize = 0x04;
pub const riic_icmr3_ackbt: u8 = 1 << 3;
pub const riic_icmr3_ackwp: u8 = 1 << 4;
pub const riic_icmr3_wait: u8 = 1 << 6;
pub const riic_icsr2_rdrf: u8 = 1 << 5;
const riic_icsr2_err_stop_mask: u8 = riic.icsr2_stop | riic.icsr2_nackf | riic.icsr2_al;
/// Realistic 1 GHz Cortex-M85 polling ceiling for 400 kHz RIIC0 bytes + clock stretching.
pub const riic_poll_limit: u32 = 32_768;

/// Clamp raw touch coordinates to `ED060KHE` `1072x1448` bounds (`0..1071`, `0..1447`).
pub fn clampTouchCoord(x: u16, y: u16) struct { x: u16, y: u16 } {
    return .{
        .x = @min(x, board.epd_port9_driver.panel_width - 1),
        .y = @min(y, board.epd_port9_driver.panel_height - 1),
    };
}

fn riicWaitFlag(mmio: board.hal_mmio.MmioBus, base: usize, mask: u8, poll_limit: u32) bool {
    for (0..poll_limit) |_| {
        const sr = mmio.read8(base + riic.off_icsr2);
        if ((sr & (riic.icsr2_nackf | riic.icsr2_al)) != 0) return false;
        if ((sr & mask) != 0) return true;
    }
    return false;
}

fn riicWaitStopAndClear(mmio: board.hal_mmio.MmioBus, base: usize, poll_limit: u32) bool {
    for (0..poll_limit) |_| {
        const cr2 = mmio.read8(base + riic.off_iccr2);
        const sr = mmio.read8(base + riic.off_icsr2);
        if ((sr & riic.icsr2_stop) != 0) {
            mmio.write8(base + riic.off_icsr2, sr & ~riic_icsr2_err_stop_mask);
            return true;
        }
        if ((cr2 & (riic.iccr2_bbsy | riic.iccr2_sp)) == 0) {
            return true;
        }
    }
    return false;
}

fn riicSetIcmr3(mmio: board.hal_mmio.MmioBus, base: usize, set_mask: u8, clr_mask: u8) void {
    const cur = mmio.read8(base + riic_off_icmr3);
    const next = (cur & ~clr_mask) | set_mask;
    mmio.write8(base + riic_off_icmr3, cur | riic_icmr3_ackwp);
    mmio.write8(base + riic_off_icmr3, next | riic_icmr3_ackwp);
    mmio.write8(base + riic_off_icmr3, next & ~riic_icmr3_ackwp);
}

fn riicAbortStop(mmio: board.hal_mmio.MmioBus, base: usize) usize {
    riicSetIcmr3(mmio, base, 0, riic_icmr3_wait | riic_icmr3_ackbt);
    mmio.write8(base + riic.off_icsr2, mmio.read8(base + riic.off_icsr2) & ~riic_icsr2_err_stop_mask);
    mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
    // HUM Ch 39.3.4: dummy ICDRR read releases SCL if receive held it LOW on NACK/abort.
    _ = mmio.read8(base + riic.off_icdrr);
    _ = riicWaitStopAndClear(mmio, base, riic_poll_limit);
    return 0;
}

/// Read a TT21100 HID touch report packet over RIIC0 (`0x24`) enforcing the
/// `HardwareRiicBus` `U304` `PCA9306` isolator guard (`TP_PWR_EN`) and the
/// Renesas HUM Ch 39.3.4 `ICSR2.RDRF` + `ICMR3.WAIT` / `ACKWP` / `ACKBT` NACK sequence.
pub fn readTt21100PacketRiic0(mmio: board.hal_mmio.MmioBus, out: []u8) usize {
    if (out.len < 7) return 0;
    const sens_bus = board.bsp_bindings.HardwareRiicBus.init(mmio, .i2c_sens) orelse return 0;
    sens_bus.checkAccessPolicy(board.i2c.addr.tt21100) catch return 0;
    const base = riic.base(0) orelse return 0;
    const lock = board.ipc_layout.riic0LockPtr();
    if (!lock.tryAcquireCpu0(mmio, 32)) return 0;
    defer lock.releaseCpu0(mmio);
    if ((mmio.read8(base + riic.off_iccr2) & riic.iccr2_bbsy) != 0) return 0;

    mmio.write8(base + riic.off_icsr2, mmio.read8(base + riic.off_icsr2) & ~riic_icsr2_err_stop_mask);
    mmio.write8(base + riic.off_iccr2, riic.iccr2_st);
    if (!riicWaitFlag(mmio, base, riic.icsr2_tdre, riic_poll_limit)) return riicAbortStop(mmio, base);

    mmio.write8(base + riic.off_icdrt, (@as(u8, board.i2c.addr.tt21100) << 1) | 1);
    if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, riic_poll_limit)) return riicAbortStop(mmio, base);
    _ = mmio.read8(base + riic.off_icdrr); // HUM Ch 39.3.4 mandatory dummy read

    if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, riic_poll_limit)) return riicAbortStop(mmio, base);
    out[0] = mmio.read8(base + riic.off_icdrr);
    if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, riic_poll_limit)) return riicAbortStop(mmio, base);
    out[1] = mmio.read8(base + riic.off_icdrr);
    const pkt_len: usize = @as(usize, out[0]) | (@as(usize, out[1]) << 8);
    if (pkt_len < 7) {
        // HUM Ch 39.3.4 clean idle abort: set WAIT|ACKBT, wait trailing byte, issue STOP,
        // dummy-read ICDRR to release SCL, clear WAIT|ACKBT so deferred STOP fires, then wait STOP.
        riicSetIcmr3(mmio, base, riic_icmr3_wait | riic_icmr3_ackbt, 0);
        _ = riicWaitFlag(mmio, base, riic_icsr2_rdrf, riic_poll_limit);
        mmio.write8(base + riic.off_icsr2, mmio.read8(base + riic.off_icsr2) & ~riic_icsr2_err_stop_mask);
        mmio.write8(base + riic.off_iccr2, riic.iccr2_sp);
        _ = mmio.read8(base + riic.off_icdrr);
        riicSetIcmr3(mmio, base, 0, riic_icmr3_wait | riic_icmr3_ackbt);
        _ = riicWaitStopAndClear(mmio, base, riic_poll_limit);
        return 2;
    }

    const want: usize = @min(pkt_len, out.len);
    for (2..want) |idx| {
        if (!riicWaitFlag(mmio, base, riic_icsr2_rdrf, riic_poll_limit)) return riicAbortStop(mmio, base);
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
    _ = riicWaitStopAndClear(mmio, base, riic_poll_limit);
    return want;
}

/// Decoded TT21100 sample: `null` = no new report, `.down == false` = lift (`count == 0`).
/// Supports 2 simultaneous contacts (`pkt[7..16]` and `pkt[17..26]`) plus TT21100 contact
/// ellipse (`major`/`minor`/`pressure`) for palm rejection and pinch-to-zoom.
pub const TouchSample = struct {
    down: bool,
    x: u16 = 0,
    y: u16 = 0,
    pressure: u8 = 0,
    major: u8 = 0,
    minor: u8 = 0,
    has_second: bool = false,
    x2: u16 = 0,
    y2: u16 = 0,
    major2: u8 = 0,
    minor2: u8 = 0,
    palm_rejected: bool = false,
};

/// Decode one TT21100 packet (`n` bytes read) into a touch sample with 2nd finger & palm check.
pub fn decodeTt21100(pkt: []const u8, n: usize) ?TouchSample {
    if (n == 2 and pkt[0] == 0 and pkt[1] == 0) return .{ .down = false };
    if (n < 7 or pkt[2] != 0x01) return null;
    const touch_count = pkt[6] & 0x1F;
    if (touch_count == 0) return .{ .down = false };
    if (n < 17) return null;
    const pt = clampTouchCoord(
        @as(u16, pkt[9]) | (@as(u16, pkt[10]) << 8),
        @as(u16, pkt[11]) | (@as(u16, pkt[12]) << 8),
    );
    const pressure = pkt[13];
    const major = pkt[14];
    const minor = pkt[15];
    const palm = tg.isPalmContact(major, minor, pt.x, pt.y);

    var sample = TouchSample{
        .down = true,
        .x = pt.x,
        .y = pt.y,
        .pressure = pressure,
        .major = major,
        .minor = minor,
        .palm_rejected = palm,
    };
    if (touch_count >= 2 and n >= 27) {
        const pt2 = clampTouchCoord(
            @as(u16, pkt[19]) | (@as(u16, pkt[20]) << 8),
            @as(u16, pkt[21]) | (@as(u16, pkt[22]) << 8),
        );
        sample.has_second = true;
        sample.x2 = pt2.x;
        sample.y2 = pt2.y;
        sample.major2 = pkt[24];
        sample.minor2 = pkt[25];
    }
    return sample;
}

/// Bounded zero-heap input event queue with rapid page-next/page-prev `+N` coalescing
/// and DU-burst -> GC16 settle timer tracking.
pub const InputQueue = struct {
    pub const capacity: usize = 32;

    items: [capacity]be.ButtonEvent = undefined,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    dropped: u32 = 0,
    coalesced_page_steps: u32 = 0,

    pub fn push(self: *InputQueue, ev: be.ButtonEvent) bool {
        if (self.count >= capacity) {
            self.dropped +|= 1;
            return false;
        }
        self.items[self.tail] = ev;
        self.tail = (self.tail + 1) % capacity;
        self.count += 1;
        return true;
    }

    pub fn pop(self: *InputQueue) ?be.ButtonEvent {
        if (self.count == 0) return null;
        const ev = self.items[self.head];
        self.head = (self.head + 1) % capacity;
        self.count -= 1;
        return ev;
    }

    /// Pop next event, coalescing consecutive identical short page turns into a signed delta.
    pub fn popCoalesced(self: *InputQueue) ?struct { ev: be.ButtonEvent, repeat_steps: u16 } {
        const first = self.pop() orelse return null;
        if (first.kind != .page_next_short and first.kind != .page_prev_short) {
            return .{ .ev = first, .repeat_steps = 1 };
        }
        var steps: u16 = 1;
        while (self.count > 0 and self.items[self.head].kind == first.kind) {
            _ = self.pop();
            steps +|= 1;
            self.coalesced_page_steps +|= 1;
        }
        return .{ .ev = first, .repeat_steps = steps };
    }
};

/// Global gesture + button router, generic over the `fw_os` module (real or test fake).
/// System callbacks take `sys: anytype` exposing `runtime` (`fw_os.Os`), `camera_app.inner`,
/// and `launcher_app.inner` so this file stays decoupled from `FullSystem`.
pub fn InputWiring(comptime FwOs: type) type {
    return struct {
        const Self = @This();

        pub const move_throttle_ms: u64 = 50;
        pub const move_min_delta_px: u16 = 12;
        pub const burst_settle_ms: u64 = 400;

        gestures: tg.TouchGestureRecognizer = tg.TouchGestureRecognizer.init(.{}),
        buttons: be.ButtonErgonomics = be.ButtonErgonomics.init(be.Config.fast_responsive),
        input_queue: InputQueue = .{},
        button_remap: board.orientation_mgr.ButtonRemapConfig = .{},
        power_ux: board.orientation_mgr.PowerUxManager = board.orientation_mgr.PowerUxManager.init(0),
        pocket_hold: board.dap_extras.PocketHoldLock = .{ .allow_volume_when_locked = true },
        cover_sleeping: bool = false,
        sleep_screen_rendered: bool = false,
        open_shade_direct: bool = false,
        hud_on_screen: bool = false,
        overlay_shade_open: bool = false,
        overlay_playing: bool = false,
        overlay_vol_half_db: i16 = -40,
        overlay_vol_muted: bool = false,
        overlay_vol_0_100: bool = true,
        overlay_title_buf: [64]u8 = @splat(0),
        overlay_title_len: u8 = 0,
        last_move_ms: u64 = 0,
        last_move_x: u16 = 0,
        last_move_y: u16 = 0,
        last_double_tap_ms: u64 = 0,
        burst_settle_due_ms: u64 = 0,
        last_wired_jack_plugged: bool = false,
        wired_jack_seeded: bool = false,
        gestures_routed: u32 = 0,
        moves_routed: u32 = 0,
        pinches_routed: u32 = 0,
        bottom_home_swipes: u32 = 0,
        double_taps_seen: u32 = 0,
        palms_rejected: u32 = 0,
        pocket_hold_toggles: u32 = 0,
        unplug_auto_pauses: u32 = 0,
        buttons_routed: u32 = 0,
        quick_shade_pulls: u32 = 0,
        clean_refreshes: u32 = 0,
        power_menus: u32 = 0,
        sleep_requests: u32 = 0,
        camera_launches: u32 = 0,

        pub fn isDisplaySleeping(self: *const Self) bool {
            return self.cover_sleeping or self.power_ux.isSleeping();
        }

        /// Feed one decoded TT21100 sample (or `null` for an idle tick) and route gestures.
        /// Enforces screen-off touch lockout, PocketHoldLock, palm rejection, and 2-finger pinch.
        pub fn feedTouch(self: *Self, sys: anytype, sample: ?TouchSample, now_ms: u64) bool {
            self.syncShadeMediator(sys, now_ms);
            if (self.isDisplaySleeping()) {
                if (self.gestures.isDown()) _ = self.gestures.release(now_ms);
                return false;
            }
            if (sample) |s| {
                if (s.down) {
                    if (s.palm_rejected) {
                        self.palms_rejected +|= 1;
                        return false;
                    }
                    if (!self.pocket_hold.filterEvent(.touch, now_ms).allowed) return false;
                    _ = self.power_ux.noteActivity(now_ms);
                }
            }
            // Transform TT21100 coordinates into active logical orientation (`RA8FW-2380`).
            const mapped_sample: ?TouchSample = if (sample) |s| blk_rot: {
                var out = s;
                if (s.down and comptime @hasField(@TypeOf(sys.*), "hw_services")) {
                    if (comptime @hasField(@TypeOf(sys.hw_services), "orient_mgr")) {
                        if (comptime @hasField(@TypeOf(sys.hw_services.orient_mgr), "current")) {
                            const orient = sys.hw_services.orient_mgr.current;
                            if (orient != .deg_0) {
                                const p0 = board.orientation_mgr.transformTouchCoord(
                                    s.x,
                                    s.y,
                                    board.epd_port9_driver.panel_width,
                                    board.epd_port9_driver.panel_height,
                                    orient,
                                );
                                out.x = p0.x;
                                out.y = p0.y;
                                if (s.has_second) {
                                    const p1 = board.orientation_mgr.transformTouchCoord(
                                        s.x2,
                                        s.y2,
                                        board.epd_port9_driver.panel_width,
                                        board.epd_port9_driver.panel_height,
                                        orient,
                                    );
                                    out.x2 = p1.x;
                                    out.y2 = p1.y;
                                }
                            }
                        }
                    }
                }
                break :blk_rot out;
            } else null;

            // Interactive App Switcher modal tap intercept (`RA8FW-2529`): prevents invisible input traps.
            if (comptime @hasField(@TypeOf(sys.runtime.apps), "switcher_open")) {
                if (sys.runtime.apps.switcher_open) {
                    if (mapped_sample) |ms| {
                        if (ms.down) {
                            return self.handleAppSwitcherTap(sys, ms.x, ms.y);
                        }
                    }
                    return false;
                }
            }

            const batch = if (mapped_sample) |s| blk: {
                if (!s.down) break :blk self.gestures.feedMulti(null, null, now_ms);
                const c0 = tg.ContactPoint{
                    .x = s.x,
                    .y = s.y,
                    .major = s.major,
                    .minor = s.minor,
                    .pressure = s.pressure,
                };
                const c1: ?tg.ContactPoint = if (s.has_second) .{
                    .x = s.x2,
                    .y = s.y2,
                    .major = s.major2,
                    .minor = s.minor2,
                } else null;
                break :blk self.gestures.feedMulti(c0, c1, now_ms);
            } else self.gestures.tick(now_ms);
            return self.routeGestures(sys, batch);
        }

        fn handleAppSwitcherTap(self: *Self, sys: anytype, x: u16, y: u16) bool {
            _ = self;
            return overlays.handleAppSwitcherTap(sys, x, y);
        }

        /// Draw the interactive App Switcher modal overlay when `switcher_open` is active (`RA8FW-2529`).
        pub noinline fn drawSwitcherOverlayIfOpen(self: *Self, sys: anytype, fb: []u8) void {
            _ = self;
            overlays.drawSwitcherOverlayIfOpen(sys, fb);
        }

        fn pushTouchEvent(sys: anytype, action: FwOs.TouchAction, x: u16, y: u16, dx: i16, dy: i16, scale_permille: u16) bool {
            if (comptime @hasField(FwOs.TouchEvent, "scale_permille")) {
                return sys.runtime.pushTouch(.{
                    .action = action,
                    .x = x,
                    .y = y,
                    .dx = dx,
                    .dy = dy,
                    .scale_permille = scale_permille,
                });
            }
            return sys.runtime.pushTouch(.{ .action = action, .x = x, .y = y, .dx = dx, .dy = dy });
        }

        pub fn routeGestures(self: *Self, sys: anytype, batch: tg.EventBatch) bool {
            var consumed = false;
            for (batch.slice()) |ev| {
                switch (ev.kind) {
                    .move => {
                        if (comptime !@hasField(FwOs.TouchAction, "move")) continue;
                        const dist_x: u16 = if (ev.x >= self.last_move_x) ev.x - self.last_move_x else self.last_move_x - ev.x;
                        const dist_y: u16 = if (ev.y >= self.last_move_y) ev.y - self.last_move_y else self.last_move_y - ev.y;
                        const first_move = (self.last_move_ms == 0);
                        if (!first_move) {
                            if (ev.timestamp_ms > 0 and (ev.timestamp_ms -| self.last_move_ms) < move_throttle_ms) continue;
                            if (dist_x < move_min_delta_px and dist_y < move_min_delta_px) continue;
                        }
                        self.last_move_ms = if (ev.timestamp_ms > 0) ev.timestamp_ms else 1;
                        self.last_move_x = ev.x;
                        self.last_move_y = ev.y;
                        self.gestures_routed +|= 1;
                        self.moves_routed +|= 1;
                        if (pushTouchEvent(sys, .move, ev.x, ev.y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .pinch_in => {
                        if (comptime !@hasField(FwOs.TouchAction, "pinch_in")) continue;
                        self.gestures_routed +|= 1;
                        self.pinches_routed +|= 1;
                        if (pushTouchEvent(sys, .pinch_in, ev.x, ev.y, ev.dx, ev.dy, ev.scale_permille)) consumed = true;
                        continue;
                    },
                    .pinch_out => {
                        if (comptime !@hasField(FwOs.TouchAction, "pinch_out")) continue;
                        self.gestures_routed +|= 1;
                        self.pinches_routed +|= 1;
                        if (pushTouchEvent(sys, .pinch_out, ev.x, ev.y, ev.dx, ev.dy, ev.scale_permille)) consumed = true;
                        continue;
                    },
                    .swipe_up => {
                        if (ev.from_bottom_edge) {
                            self.bottom_home_swipes +|= 1;
                            if (ev.duration_ms >= 350 and @hasDecl(@TypeOf(sys.runtime.apps), "openSwitcher")) {
                                sys.runtime.apps.openSwitcher();
                                sys.runtime.compositor.dirty.markAll(.du);
                            } else if (@hasDecl(@TypeOf(sys.runtime), "goHome")) {
                                sys.runtime.goHome() catch {};
                            } else if (comptime @hasField(FwOs.Button, "home")) {
                                _ = pressRelease(sys, .home, ev.duration_ms >= 350);
                            }
                            consumed = true;
                            continue;
                        }
                        self.gestures_routed +|= 1;
                        if (pushTouchEvent(sys, .swipe_up, ev.start_x, ev.start_y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .swipe_down => {
                        if (ev.from_top_edge) {
                            sys.runtime.quick_shade_requested = true;
                            self.open_shade_direct = true;
                            self.quick_shade_pulls +|= 1;
                            consumed = true;
                            continue;
                        }
                        self.gestures_routed +|= 1;
                        if (pushTouchEvent(sys, .swipe_down, ev.start_x, ev.start_y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .tap => {
                        if (ev.is_double_tap) {
                            self.double_taps_seen +|= 1;
                            self.last_double_tap_ms = ev.timestamp_ms;
                        }
                        self.gestures_routed +|= 1;
                        if (pushTouchEvent(sys, .tap, ev.x, ev.y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .long_press => {
                        self.gestures_routed +|= 1;
                        if (pushTouchEvent(sys, .long_press, ev.x, ev.y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .swipe_left => {
                        self.gestures_routed +|= 1;
                        if (pushTouchEvent(sys, .swipe_left, ev.start_x, ev.start_y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .swipe_right => {
                        self.gestures_routed +|= 1;
                        if (pushTouchEvent(sys, .swipe_right, ev.start_x, ev.start_y, ev.dx, ev.dy, 1000)) consumed = true;
                        continue;
                    },
                    .down => {
                        self.last_move_ms = 0;
                        self.last_move_x = ev.x;
                        self.last_move_y = ev.y;
                        continue;
                    },
                    .up, .cancel => {
                        self.last_move_ms = 0;
                        continue;
                    },
                }
            }
            return consumed;
        }

        fn pressRelease(sys: anytype, button: FwOs.Button, long_press: bool) bool {
            const handled = sys.runtime.pushButton(.{ .button = button, .pressed = true, .long_press = long_press });
            _ = sys.runtime.pushButton(.{ .button = button, .pressed = false, .long_press = long_press });
            return handled;
        }

        fn showVolumeHud(self: *Self, sys: anytype, now_ms: u64) void {
            const st = sys.runtime.services.audio.status();
            const label: []const u8 = switch (st.route) {
                .se_3_5mm => "3.5mm SE",
                .bal_4_4mm => "4.4mm BAL",
                .bluetooth => "Bluetooth",
                .usb_dac => "USB DAC",
            };
            self.buttons.volume_hud.showFor(now_ms, volume_hud_ms, st.volume_half_db, st.muted, label);
            sys.runtime.compositor.markDirty(.{
                .x = hud_rect.x,
                .y = hud_rect.y,
                .w = hud_rect.w,
                .h = hud_rect.h,
            }, .du);
        }

        fn holdKindFor(kind: be.EventKind) board.dap_extras.HoldInputEvent {
            return switch (kind) {
                .vol_up_step, .vol_up_repeat => .vol_up,
                .vol_down_step, .vol_down_repeat => .vol_down,
                .page_prev_short, .page_prev_long => .page_prev,
                .page_next_short, .page_next_long => .page_next,
                .power_sleep_wake => .power_short,
                .power_long_menu => .power_long,
                .chord_play_pause => .vol_chord,
                .chord_pocket_hold => .hold_switch_toggle,
                else => .cam_shutter,
            };
        }

        fn isAudioActive(sys: anytype) bool {
            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                return sys.dap_app.inner.playback == .playing or sys.dap_app.inner.playback == .paused;
            }
            return false;
        }

        /// Toggle audio play/pause keeping `DapApp.playback`, `hw_services.wav_streaming`,
        /// and `services.audio` atomically synchronized so SD streaming never fights pause.
        fn togglePocketPlayPause(sys: anytype) void {
            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                sys.dap_app.inner.handleAction(.toggle_play_pause);
                const now_playing = (sys.dap_app.inner.playback == .playing);
                if (comptime @hasField(@TypeOf(sys.*), "hw_services")) {
                    if (!now_playing) {
                        sys.hw_services.wav_streaming = false;
                    } else if (sys.dap_app.inner.loaded_track != null) {
                        sys.hw_services.wav_streaming = true;
                    }
                }
                if (now_playing) {
                    if (@hasDecl(@TypeOf(sys.runtime.services.audio), "play")) {
                        sys.runtime.services.audio.play() catch {};
                    } else {
                        sys.runtime.services.audio.togglePlayPause() catch {};
                    }
                } else {
                    if (@hasDecl(@TypeOf(sys.runtime.services.audio), "pause")) {
                        sys.runtime.services.audio.pause() catch {};
                    } else {
                        sys.runtime.services.audio.togglePlayPause() catch {};
                    }
                }
                return;
            }
            sys.runtime.services.audio.togglePlayPause() catch {};
        }

        fn stepGlobalAudioVolume(self: *Self, sys: anytype, delta_up: bool, steps: u8, now_ms: u64) void {
            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                if (delta_up) {
                    sys.dap_app.inner.handleAction(.{ .volume_up = steps });
                } else {
                    sys.dap_app.inner.handleAction(.{ .volume_down = steps });
                }
                const half_db: i16 = -@as(i16, sys.dap_app.inner.dsp_state.volume.attenuationHalfDb());
                if (@hasDecl(@TypeOf(sys.runtime.services.audio), "setVolumeHalfDb")) {
                    sys.runtime.services.audio.setVolumeHalfDb(half_db) catch {};
                }
                if (!self.isDisplaySleeping()) {
                    const label: []const u8 = switch (sys.dap_app.inner.out_ctrl.route) {
                        .se_3_5mm => "3.5mm SE",
                        .bal_4_4mm => "4.4mm BAL",
                        .bluetooth => "Bluetooth",
                        .usb_dac => "USB DAC",
                    };
                    self.buttons.volume_hud.showFor(now_ms, volume_hud_ms, half_db, sys.dap_app.inner.dsp_state.volume.muted, label);
                    sys.runtime.compositor.markDirty(.{ .x = hud_rect.x, .y = hud_rect.y, .w = hud_rect.w, .h = hud_rect.h }, .du);
                }
                return;
            }
            const btn: FwOs.Button = if (delta_up) .volume_up else .volume_down;
            _ = pressRelease(sys, btn, false);
            if (!self.isDisplaySleeping()) self.showVolumeHud(sys, now_ms);
        }

        /// Synchronizes QuickShade inline audio/hold-lock controls bidirectionally with
        /// `PocketHoldLock`, `DapApp`, `hw_services`, and `services.audio`.
        pub fn syncShadeMediator(self: *Self, sys: anytype, now_ms: u64) void {
            if (comptime !@hasField(@TypeOf(sys.*), "launcher_app")) return;
            const sh = &sys.launcher_app.inner.shade;
            if (sh.consumePendingPocketHold()) |want_lock| {
                if (want_lock) self.pocket_hold.lock(true) else self.pocket_hold.unlock();
                self.pocket_hold_toggles +|= 1;
            }
            _ = sh.syncPocketHold(self.pocket_hold.isLocked());
            switch (sh.consumePendingAudioCmd()) {
                .none => {},
                .prev_track => if (comptime @hasField(@TypeOf(sys.*), "dap_app")) sys.dap_app.inner.handleAction(.prev_track),
                .toggle_play_pause => togglePocketPlayPause(sys),
                .next_track => if (comptime @hasField(@TypeOf(sys.*), "dap_app")) sys.dap_app.inner.handleAction(.next_track),
                .volume_down => self.stepGlobalAudioVolume(sys, false, 2, now_ms),
                .volume_up => self.stepGlobalAudioVolume(sys, true, 2, now_ms),
                .toggle_mute => if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                    sys.dap_app.inner.handleAction(.toggle_mute);
                },
            }
            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                const vol = &sys.dap_app.inner.dsp_state.volume;
                const hdb: i16 = -@as(i16, vol.attenuationHalfDb());
                sys.launcher_app.inner.syncAudioVolume(hdb, vol.muted);
                self.overlay_vol_half_db = hdb;
                self.overlay_vol_muted = vol.muted;
                self.overlay_vol_0_100 = sh.volume_display_0_100;
                self.overlay_playing = (sys.dap_app.inner.playback == .playing);
                const t = if (sys.dap_app.inner.currentTrack()) |tr| tr.title() else "";
                const tn = @min(t.len, self.overlay_title_buf.len);
                @memcpy(self.overlay_title_buf[0..tn], t[0..tn]);
                self.overlay_title_len = @intCast(tn);
            }
            const on_launcher = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "launcher") else false;
            self.overlay_shade_open = (!on_launcher and sh.open);
        }

        /// Auto-pause wired DAP playback when headphones are unplugged (3.5 mm / 4.4 mm).
        pub fn onJackStateChanged(self: *Self, sys: anytype, plugged: bool) bool {
            const was_plugged = self.wired_jack_seeded and self.last_wired_jack_plugged;
            self.wired_jack_seeded = true;
            self.last_wired_jack_plugged = plugged;
            if (!was_plugged or plugged) return false;
            const st = sys.runtime.services.audio.status();
            const is_wired = st.route == .se_3_5mm or st.route == .bal_4_4mm;
            if (!is_wired) return false;
            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                if (sys.dap_app.inner.playback == .playing) {
                    sys.dap_app.inner.handleAction(.toggle_play_pause);
                    if (@hasDecl(@TypeOf(sys.runtime.services.audio), "pause")) {
                        sys.runtime.services.audio.pause() catch {};
                    }
                    self.unplug_auto_pauses +|= 1;
                    return true;
                }
                return false;
            }
            sys.runtime.services.audio.togglePlayPause() catch {};
            self.unplug_auto_pauses +|= 1;
            return true;
        }

        fn dispatchVolumeKey(self: *Self, sys: anytype, btn: FwOs.Button, now_ms: u64) void {
            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                self.stepGlobalAudioVolume(sys, btn == .volume_up, 2, now_ms);
                return;
            }
            const pre = sys.runtime.services.audio.status();
            const active_id = if (sys.runtime.apps.activeApp()) |a| a.id else "";
            const handled = pressRelease(sys, btn, false);
            const post = sys.runtime.services.audio.status();
            const audio_changed = post.volume_half_db != pre.volume_half_db or post.muted != pre.muted;
            const non_audio_consumer = handled and !audio_changed and
                (std.mem.eql(u8, active_id, "reader") or
                    std.mem.eql(u8, active_id, "camera") or
                    std.mem.eql(u8, active_id, "settings"));
            if (!non_audio_consumer and !self.isDisplaySleeping()) {
                self.showVolumeHud(sys, now_ms);
            }
        }

        fn dispatchRemappedAction(self: *Self, sys: anytype, action: board.orientation_mgr.ButtonAction, now_ms: u64) void {
            switch (action) {
                .none => {},
                .page_prev => {
                    _ = pressRelease(sys, .page_prev, false);
                    self.burst_settle_due_ms = now_ms + burst_settle_ms;
                },
                .page_next => {
                    _ = pressRelease(sys, .page_next, false);
                    self.burst_settle_due_ms = now_ms + burst_settle_ms;
                },
                .chapter_prev => {
                    _ = pressRelease(sys, .page_prev, true);
                    self.burst_settle_due_ms = now_ms + burst_settle_ms;
                },
                .chapter_next => {
                    _ = pressRelease(sys, .page_next, true);
                    self.burst_settle_due_ms = now_ms + burst_settle_ms;
                },
                .vol_up => self.dispatchVolumeKey(sys, .volume_up, now_ms),
                .vol_down => self.dispatchVolumeKey(sys, .volume_down, now_ms),
                .play_pause => togglePocketPlayPause(sys),
                .refresh_gc16 => self.requestCleanRefresh(sys),
                .open_menu => {
                    sys.runtime.quick_shade_requested = true;
                    self.open_shade_direct = true;
                },
                .sleep_now => self.enterManualSleep(sys, now_ms),
                .toggle_frontlight => {
                    if (comptime @hasField(@TypeOf(sys.runtime.compositor), "frontlight")) {
                        sys.runtime.compositor.frontlight.enabled = !sys.runtime.compositor.frontlight.enabled;
                        sys.runtime.compositor.dirty.markAll(.du);
                    }
                },
                .toggle_orientation_lock => {
                    if (comptime @hasField(@TypeOf(sys.*), "hw_services")) {
                        const locked = sys.hw_services.orient_mgr.config.locked;
                        sys.hw_services.orient_mgr.setLocked(!locked);
                    }
                },
                .bookmark_toggle => {
                    if (comptime @hasField(@TypeOf(sys.*), "reader_app")) {
                        if (sys.reader_app.ctrl.engine.book_open) {
                            _ = sys.reader_app.ctrl.toggleCurrentPageBookmark("Bookmark") catch {};
                            sys.runtime.compositor.dirty.markAll(.du);
                        }
                    }
                },
            }
        }

        /// Render the editorial E-Ink sleep screen directly into the active framebuffer via `ui_gfx.sleep_screen`.
        pub fn renderSleepScreen(self: *Self, sys: anytype) void {
            if (!overlays.renderSleepScreen(sys)) return;
            self.sleep_screen_rendered = true;
            self.requestCleanRefresh(sys);
        }

        /// Enqueue a button event batch into the bounded `InputQueue` and drain with `+N` coalescing.
        pub fn routeButtons(self: *Self, sys: anytype, batch: be.EventBatch, now_ms: u64) bool {
            for (batch.slice()) |ev| {
                _ = self.input_queue.push(ev);
            }
            return self.drainButtonQueue(sys, now_ms);
        }

        pub fn drainButtonQueue(self: *Self, sys: anytype, now_ms: u64) bool {
            const flip_180 = if (@hasField(@TypeOf(sys.*), "hw_services"))
                sys.hw_services.orient_mgr.buttonsFlipped()
            else
                false;
            var consumed = false;
            while (self.input_queue.popCoalesced()) |item| {
                const ev = item.ev;
                const steps = item.repeat_steps;
                if (ev.kind == .chord_pocket_hold) {
                    _ = self.pocket_hold.filterEvent(.hold_switch_toggle, now_ms);
                    self.pocket_hold_toggles +|= 1;
                    if (comptime @hasField(@TypeOf(sys.*), "launcher_app")) _ = sys.launcher_app.inner.shade.syncPocketHold(self.pocket_hold.isLocked());
                    self.buttons_routed +|= 1;
                    consumed = true;
                    continue;
                }
                if (ev.kind != .cover_closed and ev.kind != .cover_opened) {
                    const filt = self.pocket_hold.filterEvent(holdKindFor(ev.kind), now_ms);
                    if (!filt.allowed) continue;
                    // Screen-off lockout: when sleeping, only wake & pocket audio keys are allowed
                    // (blocks accidental pocket Camera shutter backdoor and page-turn wakeups).
                    if (self.isDisplaySleeping()) {
                        if ((ev.kind == .page_next_short or ev.kind == .page_prev_short or ev.kind == .page_next_long or ev.kind == .page_prev_long) and isAudioActive(sys)) {
                            if (comptime @hasField(@TypeOf(sys.*), "dap_app")) {
                                switch (ev.kind) {
                                    .page_next_short => sys.dap_app.inner.handleAction(.next_track),
                                    .page_prev_short => sys.dap_app.inner.handleAction(.prev_track),
                                    .page_next_long => sys.dap_app.inner.seekByMs(15_000),
                                    .page_prev_long => sys.dap_app.inner.seekByMs(-15_000),
                                    else => {},
                                }
                                self.buttons_routed +|= steps;
                                consumed = true;
                            }
                            continue;
                        }
                        const allowed_asleep = switch (ev.kind) {
                            .power_sleep_wake, .vol_up_step, .vol_up_repeat, .vol_down_step, .vol_down_repeat, .chord_play_pause => true,
                            else => false,
                        };
                        if (!allowed_asleep) continue;
                    } else {
                        _ = self.power_ux.noteActivity(now_ms);
                    }
                }
                self.buttons_routed +|= steps;
                consumed = true;
                if (self.button_remap.resolveEvent(ev.kind, flip_180)) |action| {
                    var step_i: u16 = 0;
                    while (step_i < steps) : (step_i += 1) {
                        self.dispatchRemappedAction(sys, action, now_ms);
                    }
                    continue;
                }
                switch (ev.kind) {
                    .page_prev_short, .page_next_short, .page_prev_long, .page_next_long, .vol_up_step, .vol_up_repeat, .vol_down_step, .vol_down_repeat, .chord_pocket_hold => {},
                    .chord_play_pause => togglePocketPlayPause(sys),
                    .chord_clean_refresh => self.requestCleanRefresh(sys),
                    .cam_shutter_snap => {
                        const on_camera = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "camera") else false;
                        if (on_camera) {
                            const hw_handles_shutter = if (comptime @hasField(@TypeOf(sys.*), "hw_services")) sys.hw_services.cam_ready else false;
                            if (!hw_handles_shutter) {
                                sys.camera_app.inner.handleAction(.{ .shutter_press = now_ms / 1000 });
                            }
                        } else if (comptime @hasField(FwOs.Button, "shutter")) {
                            _ = pressRelease(sys, .shutter, false);
                        }
                    },
                    .cam_shutter_long => {
                        const on_camera = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "camera") else false;
                        if (!on_camera) {
                            sys.runtime.launchApp("camera") catch {};
                            self.camera_launches +|= 1;
                        }
                    },
                    .power_sleep_wake => {
                        if (self.isDisplaySleeping()) {
                            _ = self.power_ux.wake(now_ms);
                            self.wake(sys);
                        } else {
                            self.enterManualSleep(sys, now_ms);
                        }
                    },
                    .power_long_menu => {
                        sys.runtime.quick_shade_requested = true;
                        self.open_shade_direct = true;
                        self.power_menus +|= 1;
                    },
                    .cover_closed => {
                        // Auto-sleep the display/UI but never pause DAP playback (pocket listening).
                        _ = self.power_ux.onCoverChanged(true, now_ms);
                        self.cover_sleeping = true;
                        self.commitSleepTransition(sys);
                    },
                    .cover_opened => {
                        _ = self.power_ux.onCoverChanged(false, now_ms);
                        self.wake(sys);
                    },
                }
            }
            return consumed;
        }

        fn commitSleepTransition(self: *Self, sys: anytype) void {
            if (comptime @hasField(@TypeOf(sys.*), "hw_services")) _ = sys.hw_services.flushDeviceStateIfDirty(true);
            sys.runtime.services.power.requestSleep() catch {};
            self.sleep_requests +|= 1;
            self.renderSleepScreen(sys);
        }

        pub fn enterManualSleep(self: *Self, sys: anytype, now_ms: u64) void {
            _ = self.power_ux.requestManualSleep(now_ms);
            self.commitSleepTransition(sys);
        }

        fn wake(self: *Self, sys: anytype) void {
            self.cover_sleeping = false;
            self.sleep_screen_rendered = false;
            sys.runtime.services.power.sleep_requested = false;
            self.requestCleanRefresh(sys);
        }

        /// One-shot full-screen GC16 clean refresh (button chord or QuickShade tile).
        pub fn requestCleanRefresh(self: *Self, sys: anytype) void {
            sys.runtime.compositor.forceFullRefresh();
            sys.runtime.compositor.dirty.markAll(.gc16);
            self.clean_refreshes +|= 1;
        }

        /// Sample the 6 buttons + Hall cover over MMIO, check wired headphone unplug auto-pause,
        /// service the post-burst GC16 settle timer, and route queued events.
        pub fn pollButtons(self: *Self, sys: anytype, mmio: board.hal_mmio.MmioBus, now_ms: u64) bool {
            self.syncShadeMediator(sys, now_ms);
            const batch = self.buttons.pollMmio(mmio, now_ms);
            var consumed = self.routeButtons(sys, batch, now_ms);
            const jack_35_in = !board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.hp_jack_det_35_n).readHigh();
            const jack_44_in = !board.bsp_bindings.HardwareGpioPin.init(mmio, board.gpio.audio.hp_jack_det_44_n).readHigh();
            if (self.onJackStateChanged(sys, jack_35_in or jack_44_in)) consumed = true;
            if (self.burst_settle_due_ms != 0 and now_ms >= self.burst_settle_due_ms and !self.isDisplaySleeping()) {
                self.burst_settle_due_ms = 0;
                sys.runtime.compositor.dirty.markAll(.gc16);
            }
            if (self.power_ux.tick(now_ms) == .enter_sleep_idle) self.commitSleepTransition(sys);
            if (self.hud_on_screen and !self.buttons.volume_hud.isVisible(now_ms)) {
                sys.runtime.compositor.dirty.markAll(.du); // erase the pill on the next frame
            }
            return consumed;
        }

        /// Composite the Volume HUD pill into the gray4 framebuffer right before EPD flush.
        pub fn drawOverlay(self: *Self, fb: []u8, now_ms: u64) void {
            const w = board.epd_port9_driver.panel_width;
            const h = board.epd_port9_driver.panel_height;
            if (fb.len < ui_gfx.Surface.bytesPerRow(w, .gray4) * h) return;
            const th = ui_gfx.theme.activeTheme();
            if (self.overlay_shade_open and h > 40) {
                var root_s = ui_gfx.Surface.init(w, h, fb, .gray4);
                var sub_s = root_s.subSurface(ui_gfx.Rect.init(0, 40, w, h -| 40));
                const sctx = ui_gfx.RenderCtx{ .surf = &sub_s, .theme = th };
                const slo = launcher_layout.Layout.compute(sub_s.width(), sub_s.height(), th.pad_screen);
                launcher_shade_render.drawHoldLockPill(sctx, &slo, self.pocket_hold.isLocked());
                launcher_shade_render.drawMediaVolumeStripEx(
                    sctx,
                    &slo,
                    self.overlay_playing,
                    self.overlay_title_buf[0..self.overlay_title_len],
                    self.overlay_vol_half_db,
                    self.overlay_vol_muted,
                    self.overlay_vol_0_100,
                );
            }
            const hud = &self.buttons.volume_hud;
            self.hud_on_screen = hud.isVisible(now_ms);
            if (!self.hud_on_screen) return;
            var surf = ui_gfx.Surface.init(w, h, fb, .gray4);
            ui_gfx.fillRoundedRect(&surf, hud_rect, 44, th.ink);
            var db_buf: [24]u8 = undefined;
            const db = if (hud.muted)
                "Muted"
            else if (self.overlay_vol_0_100)
                launcher_shade_render.formatVolume(&db_buf, hud.volume_half_db, false, true)
            else
                hud.formatDb(&db_buf);
            var line_buf: [64]u8 = undefined;
            const line = joinHud(&line_buf, db, hud.outputLabel());
            ui_gfx.drawTextAligned(&surf, .sans_24, hud_rect, line, .center, th.bg, th.ink);
        }
    };
}

fn joinHud(out: []u8, a: []const u8, b: []const u8) []const u8 {
    const sep = "  |  ";
    if (a.len + sep.len + b.len > out.len) return a;
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..][0..sep.len], sep);
    @memcpy(out[a.len + sep.len ..][0..b.len], b);
    return out[0 .. a.len + sep.len + b.len];
}

test "TT21100 packet decode, top-edge QuickShade pull, swipes and taps route through fw_os" {
    // Lift / empty / malformed / active packets.
    try std.testing.expectEqual(false, decodeTt21100(&.{ 0, 0 }, 2).?.down);
    try std.testing.expectEqual(@as(?TouchSample, null), decodeTt21100(&.{ 9, 0, 0x02, 0, 0, 0, 1 }, 7));
    var pkt: [17]u8 = @splat(0);
    pkt[2] = 0x01;
    pkt[6] = 1;
    pkt[9] = 0xFF;
    pkt[10] = 0x0F;
    pkt[11] = 0x10;
    const s = decodeTt21100(&pkt, 17).?;
    try std.testing.expect(s.down);
    try std.testing.expectEqual(@as(u16, 1071), s.x);
    try std.testing.expectEqual(@as(u16, 16), s.y);

    var sys: FakeSys = .{};
    var w: InputWiring(FakeOs) = .{};
    // Quick tap -> fw_os .tap at the contact point.
    _ = w.feedTouch(&sys, .{ .down = true, .x = 500, .y = 700 }, 1000);
    _ = w.feedTouch(&sys, .{ .down = false }, 1080);
    try std.testing.expectEqual(@as(usize, 1), sys.runtime.touch_len);
    try std.testing.expectEqual(FakeOs.TouchAction.tap, sys.runtime.touches[0].action);

    // Top-edge swipe down from inside any app requests the global QuickShade (not an app swipe).
    _ = w.feedTouch(&sys, .{ .down = true, .x = 540, .y = 10 }, 2000);
    _ = w.feedTouch(&sys, .{ .down = true, .x = 540, .y = 200 }, 2060);
    _ = w.feedTouch(&sys, .{ .down = false }, 2100);
    try std.testing.expect(sys.runtime.quick_shade_requested);
    try std.testing.expectEqual(@as(u32, 1), w.quick_shade_pulls);

    // Mid-screen swipe left routes as .swipe_left anchored at the start point.
    _ = w.feedTouch(&sys, .{ .down = true, .x = 800, .y = 700 }, 3000);
    _ = w.feedTouch(&sys, .{ .down = true, .x = 500, .y = 705 }, 3060);
    _ = w.feedTouch(&sys, .{ .down = false }, 3100);
    const last = sys.runtime.touches[sys.runtime.touch_len - 1];
    try std.testing.expectEqual(FakeOs.TouchAction.swipe_left, last.action);
    try std.testing.expectEqual(@as(u16, 800), last.x);
}

test "button ergonomics route volume HUD, chords, shutter, power menu and cover sleep without pausing audio" {
    var sys: FakeSys = .{};
    var w: InputWiring(FakeOs) = .{};
    var batch: be.EventBatch = .{};
    batch.push(.{ .kind = .vol_up_step, .timestamp_ms = 100, .hold_ms = 0, .repeat_count = 0 });
    batch.push(.{ .kind = .page_next_long, .timestamp_ms = 100, .hold_ms = 600, .repeat_count = 0 });
    batch.push(.{ .kind = .chord_play_pause, .timestamp_ms = 100, .hold_ms = 0, .repeat_count = 0 });
    batch.push(.{ .kind = .chord_clean_refresh, .timestamp_ms = 100, .hold_ms = 0, .repeat_count = 0 });
    try std.testing.expect(w.routeButtons(&sys, batch, 100));
    try std.testing.expect(w.buttons.volume_hud.isVisible(200));
    try std.testing.expectEqualStrings("4.4mm BAL", w.buttons.volume_hud.outputLabel());
    try std.testing.expectEqual(@as(u32, 1), sys.runtime.long_presses);
    try std.testing.expectEqual(@as(u32, 1), sys.runtime.services.audio.toggles);
    try std.testing.expectEqual(@as(u32, 1), sys.runtime.compositor.full);

    var b2: be.EventBatch = .{};
    b2.push(.{ .kind = .cam_shutter_long, .timestamp_ms = 200, .hold_ms = 700, .repeat_count = 0 });
    b2.push(.{ .kind = .power_long_menu, .timestamp_ms = 200, .hold_ms = 1500, .repeat_count = 0 });
    b2.push(.{ .kind = .cover_closed, .timestamp_ms = 200, .hold_ms = 0, .repeat_count = 0 });
    _ = w.routeButtons(&sys, b2, 200);
    try std.testing.expect(sys.runtime.launched_camera);
    try std.testing.expect(sys.runtime.quick_shade_requested);
    try std.testing.expect(sys.runtime.services.power.sleep_requested);
    try std.testing.expect(w.cover_sleeping);
    try std.testing.expectEqual(@as(u32, 1), sys.runtime.services.audio.toggles); // playback untouched

    var b3: be.EventBatch = .{};
    b3.push(.{ .kind = .cover_opened, .timestamp_ms = 300, .hold_ms = 0, .repeat_count = 0 });
    _ = w.routeButtons(&sys, b3, 300);
    try std.testing.expect(!w.cover_sleeping);
    try std.testing.expect(!sys.runtime.services.power.sleep_requested);

    // HUD overlay composites into a real gray4 framebuffer and expires after 1.5 s.
    const fb_len = ui_gfx.Surface.bytesPerRow(1072, .gray4) * 1448;
    const fb = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb);
    @memset(fb, 0xFF);
    w.drawOverlay(fb, 150);
    try std.testing.expect(w.hud_on_screen);
    const row = (hud_rect.y + 44) * ui_gfx.Surface.bytesPerRow(1072, .gray4);
    try std.testing.expect(fb[row + hud_rect.x / 2 + 20] != 0xFF);
    w.drawOverlay(fb, 100 + volume_hud_ms + 1);
    try std.testing.expect(!w.hud_on_screen);
}

test "readTt21100PacketRiic0 handles idle < 7 packet with HUM Ch 39.3.4 dummy ICDRR + STOP wait and realistic poll budget" {
    const StatefulRiic0 = struct {
        port_in: [16]u32 = @splat(0),
        iccr2: u8 = 0,
        icmr3: u8 = 0,
        icsr2_sticky: u8 = 0,
        rx_data: []const u8 = &.{},
        rx_idx: usize = 0,
        byte_delay_polls: u32 = 300, // Exceeds legacy 256-poll budget to verify silicon timeout fix
        cur_byte_wait: u32 = 0,
        stop_delay_polls: u32 = 6,
        cur_stop_wait: u32 = 0,
        stop_pending: bool = false,
        awaiting_icdrr_release: bool = false,
        saw_wait_ackbt_at_sp: bool = false,
        saw_dummy_icdrr_after_sp: bool = false,
        stops_completed: u32 = 0,
        stops_cleared: u32 = 0,

        fn bus(self: *@This()) board.hal_mmio.MmioBus {
            return .{ .ptr = self, .read8Fn = r8, .write8Fn = w8, .read16Fn = r16, .write16Fn = w16, .read32Fn = r32, .write32Fn = w32, .barrierFn = bar };
        }
        fn setPin(self: *@This(), p: board.mcu.PortId, high: bool) void {
            const bit: u32 = @as(u32, 1) << p.pin;
            if (high) self.port_in[p.bank] |= bit else self.port_in[p.bank] &= ~bit;
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == riic.off_iccr2) return s.iccr2;
            if (off == riic_off_icmr3) return s.icmr3;
            if (off == riic.off_icsr2) {
                if (s.stop_pending and !s.awaiting_icdrr_release and (s.icmr3 & riic_icmr3_wait) == 0) {
                    if (s.cur_stop_wait > 0) s.cur_stop_wait -= 1;
                    if (s.cur_stop_wait == 0) {
                        s.stop_pending = false;
                        s.iccr2 &= ~(riic.iccr2_bbsy | riic.iccr2_sp);
                        s.icsr2_sticky |= riic.icsr2_stop;
                        s.stops_completed += 1;
                    }
                }
                var sr: u8 = riic.icsr2_tdre | s.icsr2_sticky;
                if (s.cur_byte_wait > 0) {
                    s.cur_byte_wait -= 1;
                } else {
                    sr |= riic_icsr2_rdrf;
                }
                return sr;
            }
            if (off == riic.off_icdrr) {
                if (s.stop_pending and s.awaiting_icdrr_release) {
                    s.awaiting_icdrr_release = false;
                    s.saw_dummy_icdrr_after_sp = true;
                }
                s.cur_byte_wait = s.byte_delay_polls;
                const idx = s.rx_idx;
                s.rx_idx += 1;
                if (idx == 0) return 0x00; // address dummy read
                const pos = idx - 1;
                return if (pos < s.rx_data.len) s.rx_data[pos] else 0x00;
            }
            return 0;
        }
        fn w8(ptr: *anyopaque, addr: usize, val: u8) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            const off = addr & 0xFF;
            if (off == riic_off_icmr3) {
                // Model RA8P1 ACKWP write-protect for ACKBT.
                const ackwp_was_set = (s.icmr3 & riic_icmr3_ackwp) != 0;
                const next_ackbt = if (ackwp_was_set) (val & riic_icmr3_ackbt) else (s.icmr3 & riic_icmr3_ackbt);
                s.icmr3 = (val & ~riic_icmr3_ackbt) | next_ackbt;
            } else if (off == riic.off_icsr2) {
                if ((s.icsr2_sticky & riic.icsr2_stop) != 0 and (val & riic.icsr2_stop) == 0) {
                    s.stops_cleared += 1;
                }
                s.icsr2_sticky &= val;
            } else if (off == riic.off_iccr2) {
                if ((val & riic.iccr2_st) != 0) {
                    s.iccr2 |= riic.iccr2_bbsy;
                    s.icsr2_sticky &= ~riic.icsr2_stop;
                    s.rx_idx = 0;
                    s.stop_pending = false;
                    s.awaiting_icdrr_release = false;
                }
                if ((val & riic.iccr2_sp) != 0) {
                    if ((s.icmr3 & (riic_icmr3_wait | riic_icmr3_ackbt)) == (riic_icmr3_wait | riic_icmr3_ackbt)) {
                        s.saw_wait_ackbt_at_sp = true;
                    }
                    s.iccr2 |= riic.iccr2_sp;
                    s.stop_pending = true;
                    s.awaiting_icdrr_release = true;
                    s.cur_stop_wait = s.stop_delay_polls;
                }
            } else if (off == riic.off_icdrt) {
                s.cur_byte_wait = s.byte_delay_polls;
            }
        }
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(ptr: *anyopaque, addr: usize) u32 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if (addr >= board.hal_mmio.port_io.port0_base and addr < board.hal_mmio.port_io.port0_base + 16 * 0x20) {
                const bank = (addr - board.hal_mmio.port_io.port0_base) / 0x20;
                return s.port_in[bank];
            }
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(_: *anyopaque) void {}
    };

    try std.testing.expect(riic_poll_limit >= 16_384);

    var hw: StatefulRiic0 = .{ .rx_data = &.{ 0x00, 0x00, 0xFF } };
    hw.setPin(board.gpio.touch.pwr_en.port, true);

    var pkt: [27]u8 = @splat(0xAA);
    // 1. Idle < 7 packet (pkt_len == 0) must keep WAIT|ACKBT across SP + dummy ICDRR, wait STOP, and clear flags.
    try std.testing.expectEqual(@as(usize, 2), readTt21100PacketRiic0(hw.bus(), &pkt));
    try std.testing.expectEqual(@as(u8, 0), pkt[0]);
    try std.testing.expectEqual(@as(u8, 0), pkt[1]);
    try std.testing.expect(hw.saw_wait_ackbt_at_sp);
    try std.testing.expect(hw.saw_dummy_icdrr_after_sp);
    try std.testing.expectEqual(@as(u32, 1), hw.stops_completed);
    try std.testing.expectEqual(@as(u32, 1), hw.stops_cleared);
    try std.testing.expectEqual(@as(u8, 0), hw.iccr2 & riic.iccr2_bbsy);
    try std.testing.expectEqual(@as(u8, 0), hw.icmr3 & (riic_icmr3_wait | riic_icmr3_ackbt));

    // 2. Immediate back-to-back active 17-byte packet succeeds with zero BusBusy wedge!
    const touch_pkt = [_]u8{ 17, 0, 0x01, 0, 0, 1, 1, 0, 0, 0x20, 0x01, 0x40, 0x02, 100, 8, 8, 0 };
    hw.rx_data = &touch_pkt;
    hw.saw_wait_ackbt_at_sp = false;
    hw.saw_dummy_icdrr_after_sp = false;
    try std.testing.expectEqual(@as(usize, 17), readTt21100PacketRiic0(hw.bus(), &pkt));
    try std.testing.expect(hw.saw_wait_ackbt_at_sp);
    try std.testing.expect(hw.saw_dummy_icdrr_after_sp);
    try std.testing.expectEqual(@as(u32, 2), hw.stops_completed);
    try std.testing.expectEqual(@as(u32, 2), hw.stops_cleared);
    try std.testing.expectEqual(@as(u8, 0), hw.iccr2 & riic.iccr2_bbsy);
    const decoded = decodeTt21100(&pkt, 17) orelse return error.TestUnexpectedResult;
    try std.testing.expect(decoded.down);
    try std.testing.expectEqual(@as(u16, 0x0120), decoded.x);
    try std.testing.expectEqual(@as(u16, 0x0240), decoded.y);

    // 3. When CPU1 holds Riic0BusLock, CPU0 touch polling yields cleanly without touching RIIC0.
    const lock = board.ipc_layout.riic0LockPtr();
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    defer lock.releaseCpu1(hw.bus());
    try std.testing.expectEqual(@as(usize, 0), readTt21100PacketRiic0(hw.bus(), &pkt));
    try std.testing.expectEqual(@as(u32, 2), hw.stops_completed);
}

test "InputWiring routes 2-finger pinch, palm rejection, drag move, bottom-edge Home, PocketHold, screen-off lockout, unplug auto-pause, and +N coalescing" {
    // 1. TT21100 2-finger packet decode + palm rejection.
    var pkt2: [27]u8 = @splat(0);
    pkt2[2] = 0x01;
    pkt2[6] = 2; // 2 contacts
    pkt2[9] = 0x90;
    pkt2[10] = 0x01; // x1 = 400
    pkt2[11] = 0xF4;
    pkt2[12] = 0x01; // y1 = 500
    pkt2[14] = 8;
    pkt2[15] = 8; // normal finger major/minor
    pkt2[19] = 0x58;
    pkt2[20] = 0x02; // x2 = 600
    pkt2[21] = 0xF4;
    pkt2[22] = 0x01; // y2 = 500
    pkt2[24] = 8;
    pkt2[25] = 8;
    const s2 = decodeTt21100(&pkt2, 27).?;
    try std.testing.expect(s2.down and s2.has_second and !s2.palm_rejected);
    try std.testing.expectEqual(@as(u16, 400), s2.x);
    try std.testing.expectEqual(@as(u16, 600), s2.x2);

    // Palm contact (major=40 > 28) is rejected.
    pkt2[14] = 40;
    const spalm = decodeTt21100(&pkt2, 27).?;
    try std.testing.expect(spalm.palm_rejected);

    var sys: FakeSys = .{};
    var w: InputWiring(FakeOs) = .{};

    // Palm sample does not route to fw_os.
    try std.testing.expect(!w.feedTouch(&sys, spalm, 100));
    try std.testing.expectEqual(@as(u32, 1), w.palms_rejected);
    try std.testing.expectEqual(@as(usize, 0), sys.runtime.touch_len);

    // 2. Pinch-out gesture emits .pinch_out with scale_permille > 1000.
    _ = w.feedTouch(&sys, .{ .down = true, .x = 400, .y = 500, .has_second = true, .x2 = 600, .y2 = 500 }, 200);
    _ = w.feedTouch(&sys, .{ .down = true, .x = 300, .y = 500, .has_second = true, .x2 = 700, .y2 = 500 }, 240);
    _ = w.feedTouch(&sys, .{ .down = false }, 280);
    try std.testing.expectEqual(@as(u32, 1), w.pinches_routed);
    try std.testing.expectEqual(FakeOs.TouchAction.pinch_out, sys.runtime.touches[0].action);
    try std.testing.expect(sys.runtime.touches[0].scale_permille > 1500);

    // 3. Continuous drag emits throttled .move events.
    _ = w.feedTouch(&sys, .{ .down = true, .x = 200, .y = 600 }, 400);
    _ = w.feedTouch(&sys, .{ .down = true, .x = 240, .y = 600 }, 450);
    _ = w.feedTouch(&sys, .{ .down = false }, 500);
    try std.testing.expect(w.moves_routed >= 1);

    // 4. Bottom-edge swipe-up triggers goHome().
    _ = w.feedTouch(&sys, .{ .down = true, .x = 540, .y = 1430 }, 700);
    _ = w.feedTouch(&sys, .{ .down = true, .x = 540, .y = 1200 }, 760);
    _ = w.feedTouch(&sys, .{ .down = false }, 800);
    try std.testing.expect(sys.runtime.went_home);
    try std.testing.expectEqual(@as(u32, 1), w.bottom_home_swipes);

    // 5. Shutter outside Camera forwards .shutter to fw_os.
    var sb: be.EventBatch = .{};
    sb.push(.{ .kind = .cam_shutter_snap, .timestamp_ms = 900 });
    _ = w.routeButtons(&sys, sb, 900);
    try std.testing.expectEqual(@as(u32, 1), sys.runtime.shutter_presses);

    // 6. PocketHoldLock chord toggles lock & blocks touch/page presses; screen-off blocks Camera shutter.
    var pb: be.EventBatch = .{};
    pb.push(.{ .kind = .chord_pocket_hold, .timestamp_ms = 1000 });
    _ = w.routeButtons(&sys, pb, 1000);
    try std.testing.expect(w.pocket_hold.isLocked());
    try std.testing.expect(!w.feedTouch(&sys, .{ .down = true, .x = 500, .y = 500 }, 1050));
    _ = w.routeButtons(&sys, pb, 1100);
    try std.testing.expect(!w.pocket_hold.isLocked());

    // Sleep via cover_closed -> blocks touch and Camera shutter long-press!
    var cb: be.EventBatch = .{};
    cb.push(.{ .kind = .cover_closed, .timestamp_ms = 1200 });
    _ = w.routeButtons(&sys, cb, 1200);
    try std.testing.expect(w.isDisplaySleeping());
    try std.testing.expect(!w.feedTouch(&sys, .{ .down = true, .x = 500, .y = 500 }, 1250));
    sys.runtime.launched_camera = false;
    var cam_b: be.EventBatch = .{};
    cam_b.push(.{ .kind = .cam_shutter_long, .timestamp_ms = 1300 });
    _ = w.routeButtons(&sys, cam_b, 1300);
    try std.testing.expect(!sys.runtime.launched_camera);

    // 7. Headphone unplug auto-pause on wired route.
    try std.testing.expect(!w.onJackStateChanged(&sys, true));
    try std.testing.expect(w.onJackStateChanged(&sys, false));
    try std.testing.expectEqual(@as(u32, 1), w.unplug_auto_pauses);

    // 8. InputQueue coalesces rapid page_next_short presses into +N steps.
    var q: InputQueue = .{};
    try std.testing.expect(q.push(.{ .kind = .page_next_short, .timestamp_ms = 10 }));
    try std.testing.expect(q.push(.{ .kind = .page_next_short, .timestamp_ms = 20 }));
    try std.testing.expect(q.push(.{ .kind = .page_next_short, .timestamp_ms = 30 }));
    const popped = q.popCoalesced().?;
    try std.testing.expectEqual(@as(u16, 3), popped.repeat_steps);
    try std.testing.expectEqual(@as(u32, 2), q.coalesced_page_steps);
}

const FakeOs = struct {
    pub const TouchAction = enum { down, move, up, cancel, tap, long_press, swipe_left, swipe_right, swipe_up, swipe_down, pinch_in, pinch_out };
    pub const Button = enum { page_next, page_prev, volume_up, volume_down, home, back, shutter };
    pub const TouchEvent = struct { action: TouchAction, x: u16, y: u16, dx: i16 = 0, dy: i16 = 0, scale_permille: u16 = 1000 };
    pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
};

const FakeSys = struct {
    const Route = enum { se_3_5mm, bal_4_4mm, bluetooth, usb_dac };
    const AudioSt = struct { volume_half_db: i16 = -40, muted: bool = false, route: Route = .bal_4_4mm };
    runtime: struct {
        quick_shade_requested: bool = false,
        touches: [24]FakeOs.TouchEvent = undefined,
        touch_len: usize = 0,
        presses: u32 = 0,
        long_presses: u32 = 0,
        launched_camera: bool = false,
        went_home: bool = false,
        shutter_presses: u32 = 0,
        active_id: []const u8 = "reader",
        apps: struct {
            id: []const u8 = "reader",
            fn activeApp(a: *@This()) ?*@This() {
                return a;
            }
        } = .{},
        services: struct {
            audio: struct {
                st: AudioSt = .{},
                toggles: u32 = 0,
                fn status(a: *const @This()) AudioSt {
                    return a.st;
                }
                fn togglePlayPause(a: *@This()) error{X}!void {
                    a.toggles += 1;
                }
            } = .{},
            power: struct {
                sleep_requested: bool = false,
                fn requestSleep(p: *@This()) error{X}!void {
                    p.sleep_requested = true;
                }
            } = .{},
        } = .{},
        compositor: struct {
            full: u32 = 0,
            dirty_rects: u32 = 0,
            dirty: struct {
                marks: u32 = 0,
                fn markAll(d: *@This(), _: anytype) void {
                    d.marks += 1;
                }
            } = .{},
            fn forceFullRefresh(c: *@This()) void {
                c.full += 1;
            }
            fn markDirty(c: *@This(), _: ui_gfx.Rect, _: anytype) void {
                c.dirty_rects += 1;
            }
        } = .{},
        fn pushTouch(r: *@This(), ev: FakeOs.TouchEvent) bool {
            r.touches[r.touch_len] = ev;
            r.touch_len += 1;
            return true;
        }
        fn pushButton(r: *@This(), ev: FakeOs.ButtonEvent) bool {
            if (ev.pressed) r.presses += 1;
            if (ev.pressed and ev.long_press) r.long_presses += 1;
            if (ev.pressed and ev.button == .shutter) r.shutter_presses += 1;
            if (ev.pressed and (ev.button == .volume_up or ev.button == .volume_down)) {
                r.services.audio.st.volume_half_db += if (ev.button == .volume_up) 2 else -2;
            }
            return true;
        }
        pub fn goHome(r: *@This()) error{X}!void {
            r.went_home = true;
        }
        fn launchApp(r: *@This(), id: []const u8) error{X}!void {
            r.launched_camera = std.mem.eql(u8, id, "camera");
        }
    } = .{},
    camera_app: struct {
        inner: struct {
            shots: u32 = 0,
            fn handleAction(c: *@This(), _: anytype) void {
                c.shots += 1;
            }
        } = .{},
    } = .{},
};

test "RA8FW-2359 and RA8FW-2360: global Vol+/- never hijacked by Reader, pocket sleep tracks work silently, and QuickShade Hold/Audio mediator syncs" {
    const dap_mod = @import("apps/dap/root.zig");
    const launcher_mod = @import("apps/launcher/root.zig");
    const HybridSys = struct {
        runtime: @TypeOf((FakeSys{}).runtime) = .{},
        camera_app: @TypeOf((FakeSys{}).camera_app) = .{},
        dap_app: struct { inner: dap_mod.DapApp = dap_mod.DapApp.init() } = .{},
        launcher_app: struct { inner: launcher_mod.LauncherApp = launcher_mod.LauncherApp.init() } = .{},
        hw_services: struct {
            wav_streaming: bool = true,
            cam_ready: bool = false,
            orient_mgr: struct {
                config: struct { locked: bool = false } = .{},
                fn buttonsFlipped(_: *const @This()) bool {
                    return false;
                }
                fn setLocked(o: *@This(), v: bool) void {
                    o.config.locked = v;
                }
            } = .{},
            fn flushDeviceStateIfDirty(_: *@This(), _: bool) bool {
                return true;
            }
        } = .{},
    };
    var sys: HybridSys = .{};
    try sys.dap_app.inner.lib.addTrack(.{ .id = 1, .title = "Time", .artist = "PF", .album = "DSOTM", .duration_ms = 200_000 });
    try sys.dap_app.inner.lib.addTrack(.{ .id = 2, .title = "Money", .artist = "PF", .album = "DSOTM", .duration_ms = 200_000 });
    sys.dap_app.inner.handleAction(.{ .play_album = "DSOTM" });
    try std.testing.expectEqual(dap_mod.app.PlaybackState.playing, sys.dap_app.inner.playback);

    var w: InputWiring(FakeOs) = .{};
    // 1. Reader is foreground: hardware VOL_UP adjusts DAP volume globally, NEVER forwarded to Reader!
    const vol0 = sys.dap_app.inner.dsp_state.volume.step;
    var vb: be.EventBatch = .{};
    vb.push(.{ .kind = .vol_up_step, .timestamp_ms = 100 });
    _ = w.routeButtons(&sys, vb, 100);
    try std.testing.expectEqual(vol0 + 2, sys.dap_app.inner.dsp_state.volume.step);
    try std.testing.expectEqual(@as(u32, 0), sys.runtime.presses);
    try std.testing.expect(w.buttons.volume_hud.isVisible(150));

    // 2. QuickShade Hold Lock toggle engages PocketHoldLock with volume allow-list!
    sys.launcher_app.inner.handleAction(.shade_toggle_pocket_hold);
    w.syncShadeMediator(&sys, 200);
    try std.testing.expect(w.pocket_hold.isLocked());
    try std.testing.expect(!w.feedTouch(&sys, .{ .down = true, .x = 500, .y = 500 }, 220));
    var vb2: be.EventBatch = .{};
    vb2.push(.{ .kind = .vol_down_step, .timestamp_ms = 240 });
    _ = w.routeButtons(&sys, vb2, 240);
    try std.testing.expectEqual(vol0, sys.dap_app.inner.dsp_state.volume.step);

    // Unlock hold via QuickShade
    sys.launcher_app.inner.handleAction(.shade_toggle_pocket_hold);
    w.syncShadeMediator(&sys, 260);
    try std.testing.expect(!w.pocket_hold.isLocked());

    // 3. Cover sleep: page_next skips track silently without waking E-Ink or turning Reader pages!
    var cb: be.EventBatch = .{};
    cb.push(.{ .kind = .cover_closed, .timestamp_ms = 300 });
    _ = w.routeButtons(&sys, cb, 300);
    try std.testing.expect(w.isDisplaySleeping());
    var pb: be.EventBatch = .{};
    pb.push(.{ .kind = .page_next_short, .timestamp_ms = 400 });
    _ = w.routeButtons(&sys, pb, 400);
    try std.testing.expectEqual(@as(u32, 2), sys.dap_app.inner.currentTrack().?.id);
    try std.testing.expectEqual(@as(u32, 0), sys.runtime.presses);
    try std.testing.expect(w.isDisplaySleeping());

    // 4. Chord play/pause while sleeping pauses BOTH dap_app and hw_services.wav_streaming atomically!
    var cp: be.EventBatch = .{};
    cp.push(.{ .kind = .chord_play_pause, .timestamp_ms = 500 });
    _ = w.routeButtons(&sys, cp, 500);
    try std.testing.expectEqual(dap_mod.app.PlaybackState.paused, sys.dap_app.inner.playback);
    try std.testing.expect(!sys.hw_services.wav_streaming);
}
