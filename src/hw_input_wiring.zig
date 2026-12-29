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
pub const TouchSample = struct { down: bool, x: u16 = 0, y: u16 = 0 };

/// Decode one TT21100 packet (`n` bytes read) into a touch sample.
pub fn decodeTt21100(pkt: []const u8, n: usize) ?TouchSample {
    if (n == 2 and pkt[0] == 0 and pkt[1] == 0) return .{ .down = false };
    if (n < 7 or pkt[2] != 0x01) return null;
    if (pkt[6] == 0) return .{ .down = false };
    if (n < 17) return null;
    const pt = clampTouchCoord(
        @as(u16, pkt[9]) | (@as(u16, pkt[10]) << 8),
        @as(u16, pkt[11]) | (@as(u16, pkt[12]) << 8),
    );
    return .{ .down = true, .x = pt.x, .y = pt.y };
}

/// Global gesture + button router, generic over the `fw_os` module (real or test fake).
/// System callbacks take `sys: anytype` exposing `runtime` (`fw_os.Os`), `camera_app.inner`,
/// and `launcher_app.inner` so this file stays decoupled from `FullSystem`.
pub fn InputWiring(comptime FwOs: type) type {
    return struct {
        const Self = @This();

        gestures: tg.TouchGestureRecognizer = tg.TouchGestureRecognizer.init(.{}),
        buttons: be.ButtonErgonomics = be.ButtonErgonomics.init(.{}),
        button_remap: board.orientation_mgr.ButtonRemapConfig = .{},
        power_ux: board.orientation_mgr.PowerUxManager = board.orientation_mgr.PowerUxManager.init(0),
        pocket_hold: board.dap_extras.PocketHoldLock = .{},
        cover_sleeping: bool = false,
        sleep_screen_rendered: bool = false,
        open_shade_direct: bool = false,
        hud_on_screen: bool = false,
        gestures_routed: u32 = 0,
        buttons_routed: u32 = 0,
        quick_shade_pulls: u32 = 0,
        clean_refreshes: u32 = 0,
        power_menus: u32 = 0,
        sleep_requests: u32 = 0,
        camera_launches: u32 = 0,

        /// Feed one decoded TT21100 sample (or `null` for an idle tick) and route gestures.
        pub fn feedTouch(self: *Self, sys: anytype, sample: ?TouchSample, now_ms: u64) bool {
            if (sample) |s| {
                if (s.down) {
                    if (!self.pocket_hold.filterEvent(.touch, now_ms).allowed) return false;
                    _ = self.power_ux.noteActivity(now_ms);
                }
            }
            const batch = if (sample) |s|
                (if (s.down) self.gestures.feed(true, s.x, s.y, now_ms) else self.gestures.release(now_ms))
            else
                self.gestures.tick(now_ms);
            return self.routeGestures(sys, batch);
        }

        pub fn routeGestures(self: *Self, sys: anytype, batch: tg.EventBatch) bool {
            var consumed = false;
            for (batch.slice()) |ev| {
                const action: FwOs.TouchAction = switch (ev.kind) {
                    .tap => .tap,
                    .long_press => .long_press,
                    .swipe_left => .swipe_left,
                    .swipe_right => .swipe_right,
                    .swipe_up => .swipe_up,
                    .swipe_down => blk: {
                        if (ev.from_top_edge) {
                            // Global QuickShade pull-down from any app (handled in FullSystem.tick).
                            sys.runtime.quick_shade_requested = true;
                            self.open_shade_direct = true;
                            self.quick_shade_pulls +|= 1;
                            consumed = true;
                            continue;
                        }
                        break :blk .swipe_down;
                    },
                    .down, .move, .up, .cancel => continue,
                };
                const is_swipe = action != .tap and action != .long_press;
                const x = if (is_swipe) ev.start_x else ev.x;
                const y = if (is_swipe) ev.start_y else ev.y;
                self.gestures_routed +|= 1;
                if (sys.runtime.pushTouch(.{ .action = action, .x = x, .y = y, .dx = ev.dx, .dy = ev.dy })) consumed = true;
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
                else => .cam_shutter,
            };
        }

        fn dispatchRemappedAction(self: *Self, sys: anytype, action: board.orientation_mgr.ButtonAction, now_ms: u64) void {
            switch (action) {
                .none => {},
                .page_prev => _ = pressRelease(sys, .page_prev, false),
                .page_next => _ = pressRelease(sys, .page_next, false),
                .chapter_prev => _ = pressRelease(sys, .page_prev, true),
                .chapter_next => _ = pressRelease(sys, .page_next, true),
                .vol_up => {
                    _ = pressRelease(sys, .volume_up, false);
                    self.showVolumeHud(sys, now_ms);
                },
                .vol_down => {
                    _ = pressRelease(sys, .volume_down, false);
                    self.showVolumeHud(sys, now_ms);
                },
                .play_pause => sys.runtime.services.audio.togglePlayPause() catch {},
                .refresh_gc16 => self.requestCleanRefresh(sys),
                .open_menu => {
                    sys.runtime.quick_shade_requested = true;
                    self.open_shade_direct = true;
                },
                .sleep_now => {
                    _ = self.power_ux.requestManualSleep(now_ms);
                    sys.runtime.services.power.requestSleep() catch {};
                    self.sleep_requests +|= 1;
                    self.renderSleepScreen(sys);
                },
                .toggle_frontlight, .toggle_orientation_lock, .bookmark_toggle => {},
            }
        }

        /// Render the editorial E-Ink sleep screen directly into the active framebuffer via `ui_gfx.sleep_screen`.
        pub fn renderSleepScreen(self: *Self, sys: anytype) void {
            if (!@hasField(@TypeOf(sys.runtime.compositor), "framebuffer")) return;
            const fb = sys.runtime.compositor.framebuffer orelse return;
            const w = board.epd_port9_driver.panel_width;
            const h = board.epd_port9_driver.panel_height;
            if (fb.len < ui_gfx.Surface.bytesPerRow(w, .gray4) * h) return;
            const CanvasWrap = struct {
                const Format = enum(u8) { gray4_packed = 0, gray8 = 1 };
                const CRect = struct { x: u16, y: u16, w: u16, h: u16 };
                pixels: ?[]u8,
                fb_width: u16,
                fb_height: u16,
                format: Format = .gray4_packed,
                viewport: CRect,
                pub fn markDirty(_: *@This(), _: CRect) void {}
            };
            var model = ui_gfx.sleep_screen.SleepScreenModel{ .mode = .book_cover };
            if (@hasField(@TypeOf(sys.*), "reader_app")) {
                if (sys.reader_app.ctrl.engine.book_open) {
                    if (sys.reader_app.ctrl.shelf.findBook(sys.reader_app.ctrl.engine.book_id)) |b| {
                        model.book_title = b.title();
                        model.book_author = b.author();
                    }
                    model.current_page = sys.reader_app.ctrl.engine.current_page + 1;
                    model.total_pages = sys.reader_app.ctrl.engine.total_pages;
                }
            }
            if (@hasField(@TypeOf(sys.*), "last_telemetry")) {
                if (sys.last_telemetry.soc_pct) |soc| model.battery_pct = soc else model.show_battery = false;
                model.battery_charging = sys.last_telemetry.isCharging();
            }
            var canvas = CanvasWrap{
                .pixels = fb,
                .fb_width = w,
                .fb_height = h,
                .viewport = .{ .x = 0, .y = 0, .w = w, .h = h },
            };
            _ = ui_gfx.sleep_screen.renderToCanvas(&canvas, &model);
            self.sleep_screen_rendered = true;
            self.requestCleanRefresh(sys);
        }

        /// Route one debounced button/Hall batch into `fw_os` + first-party apps.
        pub fn routeButtons(self: *Self, sys: anytype, batch: be.EventBatch, now_ms: u64) bool {
            const flip_180 = if (@hasField(@TypeOf(sys.*), "hw_services"))
                sys.hw_services.orient_mgr.buttonsFlipped()
            else
                false;
            var consumed = false;
            for (batch.slice()) |ev| {
                if (ev.kind != .cover_closed and ev.kind != .cover_opened) {
                    if (!self.pocket_hold.filterEvent(holdKindFor(ev.kind), now_ms).allowed) continue;
                    _ = self.power_ux.noteActivity(now_ms);
                }
                self.buttons_routed +|= 1;
                consumed = true;
                if (self.button_remap.resolveEvent(ev.kind, flip_180)) |action| {
                    self.dispatchRemappedAction(sys, action, now_ms);
                    continue;
                }
                switch (ev.kind) {
                    .page_prev_short, .page_next_short, .page_prev_long, .page_next_long, .vol_up_step, .vol_up_repeat, .vol_down_step, .vol_down_repeat => {},
                    .chord_play_pause => sys.runtime.services.audio.togglePlayPause() catch {},
                    .chord_clean_refresh => self.requestCleanRefresh(sys),
                    .cam_shutter_snap => {
                        const hw_handles_shutter = if (@hasField(@TypeOf(sys.*), "hw_services")) sys.hw_services.attached else false;
                        const on_camera = if (sys.runtime.apps.activeApp()) |a| std.mem.eql(u8, a.id, "camera") else false;
                        if (on_camera and !hw_handles_shutter) sys.camera_app.inner.handleAction(.{ .shutter_press = now_ms / 1000 });
                    },
                    .cam_shutter_long => {
                        sys.runtime.launchApp("camera") catch {};
                        self.camera_launches +|= 1;
                    },
                    .power_sleep_wake => {
                        if (self.cover_sleeping or self.power_ux.isSleeping()) {
                            _ = self.power_ux.wake(now_ms);
                            self.wake(sys);
                        } else {
                            _ = self.power_ux.requestManualSleep(now_ms);
                            sys.runtime.services.power.requestSleep() catch {};
                            self.sleep_requests +|= 1;
                            self.renderSleepScreen(sys);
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
                        sys.runtime.services.power.requestSleep() catch {};
                        self.sleep_requests +|= 1;
                        self.renderSleepScreen(sys);
                    },
                    .cover_opened => {
                        _ = self.power_ux.onCoverChanged(false, now_ms);
                        self.wake(sys);
                    },
                }
            }
            return consumed;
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

        /// Sample the 6 buttons + Hall cover over MMIO and route the resulting events.
        pub fn pollButtons(self: *Self, sys: anytype, mmio: board.hal_mmio.MmioBus, now_ms: u64) bool {
            const batch = self.buttons.pollMmio(mmio, now_ms);
            const consumed = self.routeButtons(sys, batch, now_ms);
            if (self.power_ux.tick(now_ms) == .enter_sleep_idle) {
                sys.runtime.services.power.requestSleep() catch {};
                self.sleep_requests +|= 1;
                self.renderSleepScreen(sys);
            }
            if (self.hud_on_screen and !self.buttons.volume_hud.isVisible(now_ms)) {
                sys.runtime.compositor.dirty.markAll(.du); // erase the pill on the next frame
            }
            return consumed;
        }

        /// Composite the Volume HUD pill into the gray4 framebuffer right before EPD flush.
        pub fn drawOverlay(self: *Self, fb: []u8, now_ms: u64) void {
            const hud = &self.buttons.volume_hud;
            self.hud_on_screen = hud.isVisible(now_ms);
            if (!self.hud_on_screen) return;
            const w = board.epd_port9_driver.panel_width;
            const h = board.epd_port9_driver.panel_height;
            if (fb.len < ui_gfx.Surface.bytesPerRow(w, .gray4) * h) return;
            var surf = ui_gfx.Surface.init(w, h, fb, .gray4);
            const th = &ui_gfx.Theme.epaper_light;
            ui_gfx.fillRoundedRect(&surf, hud_rect, 44, th.ink);
            var db_buf: [24]u8 = undefined;
            const db = if (hud.muted) "Muted" else hud.formatDb(&db_buf);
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

const FakeOs = struct {
    pub const TouchAction = enum { tap, long_press, swipe_left, swipe_right, swipe_up, swipe_down };
    pub const Button = enum { page_next, page_prev, volume_up, volume_down };
    pub const TouchEvent = struct { action: TouchAction, x: u16, y: u16, dx: i16 = 0, dy: i16 = 0 };
    pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
};

const FakeSys = struct {
    const Route = enum { se_3_5mm, bal_4_4mm, bluetooth, usb_dac };
    const AudioSt = struct { volume_half_db: i16 = -40, muted: bool = false, route: Route = .bal_4_4mm };
    runtime: struct {
        quick_shade_requested: bool = false,
        touches: [8]FakeOs.TouchEvent = undefined,
        touch_len: usize = 0,
        presses: u32 = 0,
        long_presses: u32 = 0,
        launched_camera: bool = false,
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
            return true;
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
