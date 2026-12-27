//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Home Launcher app.
//! Dispatches app grid launches through `AppContext.launchApp`, synchronizes
//! frontlight sliders via `AppContext.setFrontlight`, and renders the 3x3
//! app grid, recent activity strip, and pull-down quick-toggles shade.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const launcher_app = @import("app.zig");
const launcher_interaction = @import("interaction.zig");
const launcher_registry = @import("registry.zig");
const launcher_render = @import("render.zig");

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: launcher_app.LauncherApp = launcher_app.LauncherApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = launcher_app.LauncherApp.app_id,
                .title = launcher_app.LauncherApp.app_title,
                .icon = .launcher,
                .kind = .first_party,
                .memory_budget_kb = 192,
                .keep_alive_background = true,
            };
        }

        pub fn asApp(self: *Self) Os.App {
            return Os.App.from(Self, self, descriptor());
        }

        pub fn init(self: *Self, ctx: *Os.AppContext) anyerror!void {
            _ = ctx;
            if (self.inner.reg.count == 0) {
                self.inner.reg.initWithFirstPartyInPlace();
            }
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn onEvent(self: *Self, ctx: *Os.AppContext, ev: Os.Event) bool {
            if (@hasField(Os.AppContext, "uptime_ms")) {
                self.inner.setNowSeconds(ctx.uptime_ms / 1000);
            }
            switch (ev) {
                .button => |btn| {
                    if (!btn.pressed) return false;
                    switch (btn.button) {
                        .page_next => {
                            self.inner.handleAction(.next_page);
                            return true;
                        },
                        .page_prev => {
                            self.inner.handleAction(.prev_page);
                            return true;
                        },
                        .home => {
                            if (self.inner.shade.open) {
                                self.inner.handleAction(.shade_close);
                                return true;
                            }
                            return false;
                        },
                        .back => {
                            if (self.inner.shade.open) {
                                self.inner.handleAction(.shade_close);
                                return true;
                            }
                            return false;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    if (t.action == .swipe_left and !self.inner.shade.open) {
                        self.inner.handleAction(.next_page);
                        return true;
                    }
                    if (t.action == .swipe_right and !self.inner.shade.open) {
                        self.inner.handleAction(.prev_page);
                        return true;
                    }
                    const kind: launcher_interaction.TouchKind = switch (t.action) {
                        .tap => .tap,
                        .move => .drag,
                        .long_press => .long_press,
                        .swipe_down => .swipe_down,
                        .swipe_up => .swipe_up,
                        else => return false,
                    };
                    const hit = launcher_interaction.TouchController.handleTouch(
                        &self.inner,
                        ctx.viewport.w,
                        ctx.viewport.h,
                        .{ .kind = kind, .x = t.x, .y = t.y },
                    );
                    if (hit == .none) return false;
                    if (hit == .shade_warm_slider or hit == .shade_cool_slider) {
                        ctx.setFrontlight(self.inner.shade.frontlight_warm_pct, self.inner.shade.frontlight_cool_pct);
                    }
                    if (hit == .shade_clean_refresh_tile and @hasDecl(Os.AppContext, "requestRefresh")) {
                        ctx.requestRefresh(.gc16);
                    }
                    if (hit == .shade_toggle_tile and @hasDecl(Os.AppContext, "requestRefresh")) {
                        const mode: Os.RefreshMode = switch (self.inner.shade.refresh_mode) {
                            .gc16 => .gc16,
                            .gc4 => .gc4,
                            .du => .du,
                            .a2 => .a2,
                        };
                        ctx.requestRefresh(mode);
                    }
                    if (self.inner.consumeLaunchIntent()) |target_id| {
                        ctx.launchApp(target_id) catch {};
                    }
                    return true;
                },
                .focus_gained => {
                    self.inner.shade.setOpen(false);
                    self.inner.dirty_refresh = .quality_gc16;
                    return true;
                },
                else => return false,
            }
        }

        pub fn onFrame(self: *Self, ctx: *Os.AppContext, canvas: *Os.Canvas) Os.RefreshMode {
            _ = ctx;
            const hint = self.inner.consumeRefreshHint();
            if (hint == .none) return .none;
            var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
            const rctx = ui_gfx.RenderCtx{
                .surf = &surf,
                .theme = &ui_gfx.Theme.epaper_light,
            };
            _ = launcher_render.draw(&self.inner, rctx);
            surf.commitToFwOsCanvas(canvas);
            if (self.inner.shade.consumeManualRefresh()) {
                return .gc16;
            }
            return switch (hint) {
                .none => .none,
                .fast_du => .du,
                .quality_gc16 => .gc16,
            };
        }

        pub fn onSuspend(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.shade.setOpen(false);
        }

        pub fn onResume(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn deinit(self: *Self, ctx: *Os.AppContext) void {
            _ = self;
            _ = ctx;
        }
    };
}

const MockOs = struct {
    pub const BLACK: u4 = 0;
    pub const DARK_GRAY: u4 = 4;
    pub const MID_GRAY: u4 = 8;
    pub const LIGHT_GRAY: u4 = 12;
    pub const WHITE: u4 = 15;
    pub const Error = error{NotSupported};
    pub const Rect = struct { x: u16, y: u16, w: u16, h: u16 };
    pub const RefreshMode = enum(u8) { none, a2, du, gc4, gc16 };
    pub const IconId = enum(u16) { none, launcher, reader, music, camera, settings, third_party, folder, book, audio, custom };
    pub const AppKind = enum(u8) { first_party, third_party };
    pub const Button = enum(u8) { page_next, page_prev, volume_up, volume_down, home, back, power, play_pause, shutter };
    pub const TouchAction = enum(u8) { down, move, up, cancel, tap, long_press, swipe_left, swipe_right, swipe_up, swipe_down, pinch_in, pinch_out };
    pub const TouchEvent = struct { action: TouchAction, x: u16, y: u16, dx: i16 = 0, dy: i16 = 0, scale_permille: u16 = 1000 };
    pub const ButtonEvent = struct { button: Button, pressed: bool, long_press: bool = false };
    pub const Event = union(enum) { touch: TouchEvent, button: ButtonEvent, tick: u32, service: u8, memory_pressure: u8, focus_gained, focus_lost };
    pub const AppDescriptor = struct {
        id: []const u8,
        title: []const u8,
        icon: IconId = .none,
        kind: AppKind = .first_party,
        memory_budget_kb: u32 = 256,
        keep_alive_background: bool = false,
    };
    pub const Canvas = struct {
        w: u16 = 1072,
        h: u16 = 1408,
        draw_calls: u32 = 0,
        pub fn width(self: *const Canvas) u16 {
            return self.w;
        }
        pub fn height(self: *const Canvas) u16 {
            return self.h;
        }
        pub fn clear(self: *Canvas, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn fillRect(self: *Canvas, _: Rect, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn strokeRect(self: *Canvas, _: Rect, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawHLine(self: *Canvas, _: u16, _: u16, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawVLine(self: *Canvas, _: u16, _: u16, _: u16, _: u4) void {
            self.draw_calls += 1;
        }
        pub fn drawText(self: *Canvas, _: u16, _: u16, _: []const u8, _: u4, _: u8) void {
            self.draw_calls += 1;
        }
    };
    pub const AppContext = struct {
        viewport: Rect = .{ .x = 0, .y = 40, .w = 1072, .h = 1408 },
        uptime_ms: u64 = 0,
        launched_buf: [32]u8 = @splat(0),
        launched_len: usize = 0,
        warm: u8 = 0,
        cool: u8 = 0,
        pub fn launchApp(self: *AppContext, id: []const u8) Error!void {
            const n = @min(id.len, 32);
            @memcpy(self.launched_buf[0..n], id[0..n]);
            self.launched_len = n;
        }
        pub fn setFrontlight(self: *AppContext, warm: u8, cool: u8) void {
            self.warm = warm;
            self.cool = cool;
        }
    };
    pub const App = struct {
        desc: AppDescriptor,
        pub fn from(comptime _: type, _: anytype, desc: AppDescriptor) App {
            return .{ .desc = desc };
        }
    };
};

test "launcher os_adapter launches tile via AppContext and controls quick shade sliders and toggles" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    try adapter.init(&ctx);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Tap core card 1 (Music/DAP) in top-right 2x2 card (x=550..1044, y=32..252) with real uptime.
    ctx.uptime_ms = 123_456;
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 700, .y = 120 } }));
    try std.testing.expectEqualStrings("dap", ctx.launched_buf[0..ctx.launched_len]);
    try std.testing.expectEqual(@as(u64, 123), adapter.inner.last_timestamp_s);
    try std.testing.expectEqual(@as(u64, 123), adapter.inner.recent_feed.items[0].timestamp_s);

    // Swipe down opens quick toggles shade, sliders (y=148 warm, y=220 cool) & tiles (y=316..420) work.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .swipe_down, .x = 500, .y = 60 } }));
    try std.testing.expect(adapter.inner.shade.open);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 550, .y = 160 } }));
    try std.testing.expect(ctx.warm >= 48 and ctx.warm <= 52);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 751, .y = 232 } }));
    try std.testing.expect(ctx.cool >= 73 and ctx.cool <= 77);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 100, .y = 360 } }));
    try std.testing.expect(adapter.inner.shade.wifi_enabled);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 350, .y = 360 } }));
    try std.testing.expect(adapter.inner.shade.bt_enabled);
    try std.testing.expectEqual(MockOs.RefreshMode.du, adapter.onFrame(&ctx, &canvas));
    // Out-of-bounds shade slider X clamps to 100% instead of @intCast panicking.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 160 } }));
    try std.testing.expectEqual(@as(u8, 100), ctx.warm);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 232 } }));
    try std.testing.expectEqual(@as(u8, 100), ctx.cool);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .swipe_up, .x = 500, .y = 200 } }));
    try std.testing.expect(!adapter.inner.shade.open);
}

test "launcher os_adapter self-heals zeroed registry to restore all 5 core apps on init" {
    var adapter = Adapter(MockOs){};
    adapter.inner.reg.count = 0;
    var ctx = MockOs.AppContext{};
    try adapter.init(&ctx);
    try std.testing.expectEqual(@as(usize, 5), adapter.inner.reg.count);
    try std.testing.expectEqualStrings("reader", adapter.inner.reg.entries[0].id());
    try std.testing.expectEqualStrings("dap", adapter.inner.reg.entries[1].id());
    try std.testing.expectEqualStrings("camera", adapter.inner.reg.entries[2].id());
    try std.testing.expectEqualStrings("settings", adapter.inner.reg.entries[3].id());
    try std.testing.expectEqualStrings("files", adapter.inner.reg.entries[4].id());

    // Tapping the appended Files card dispatches launchApp("files").
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 536, .y = 916 } }));
    try std.testing.expectEqualStrings("files", ctx.launched_buf[0..ctx.launched_len]);
}

test "launcher os_adapter QuickShade Clean Refresh (GC16) and long-press settings routing fire hooks cleanly" {
    const HookSink = struct {
        clean_refresh_calls: u32 = 0,
        settings_calls: u32 = 0,
        last_section: launcher_app.SettingsSection = .wifi,

        fn onCleanRefresh(raw: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.clean_refresh_calls += 1;
        }
        fn onOpenSettings(raw: ?*anyopaque, sec: launcher_app.SettingsSection) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.settings_calls += 1;
            self.last_section = sec;
        }
    };

    var adapter = Adapter(MockOs){};
    var sink = HookSink{};
    adapter.inner.attachCleanRefreshHook(.{ .ctx = &sink, .request_clean_refresh_fn = HookSink.onCleanRefresh });
    adapter.inner.attachOpenSettingsSectionHook(.{ .ctx = &sink, .open_section_fn = HookSink.onOpenSettings });
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};
    try adapter.init(&ctx);
    _ = adapter.onFrame(&ctx, &canvas);

    // Open QuickShade and tap the Clean Refresh (GC16) tile in top-right header.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .swipe_down, .x = 500, .y = 60 } }));
    const lo = @import("layout.zig").Layout.computeDefault(1072, 1408);
    const cr_tile = launcher_interaction.cleanRefreshTileRect(&lo);
    try std.testing.expect(!cr_tile.isEmpty());
    try std.testing.expect(cr_tile.intersect(lo.shade_title).isEmpty());

    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .tap,
        .x = cr_tile.x + 20,
        .y = cr_tile.y + 12,
    } }));
    try std.testing.expectEqual(@as(u32, 1), sink.clean_refresh_calls);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Long-press Bluetooth QuickShade tile emits open_settings_section(.bluetooth) & closes shade.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .long_press,
        .x = lo.shade_toggles[1].x + lo.shade_toggles[1].w / 2,
        .y = lo.shade_toggles[1].y + lo.shade_toggles[1].h / 2,
    } }));
    try std.testing.expect(!adapter.inner.shade.open);
    try std.testing.expectEqual(@as(u32, 1), sink.settings_calls);
    try std.testing.expectEqual(launcher_app.SettingsSection.bluetooth, sink.last_section);
    try std.testing.expectEqual(@as(?launcher_app.SettingsSection, .bluetooth), adapter.inner.consumePendingSettingsSection());
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Long-press Frontlight warm slider row emits open_settings_section(.frontlight).
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .swipe_down, .x = 500, .y = 60 } }));
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .long_press,
        .x = lo.shade_warm_row.x + lo.shade_warm_row.w / 2,
        .y = lo.shade_warm_row.y + lo.shade_warm_row.h / 2,
    } }));
    try std.testing.expectEqual(@as(u32, 2), sink.settings_calls);
    try std.testing.expectEqual(launcher_app.SettingsSection.frontlight, sink.last_section);
    try std.testing.expectEqual(@as(?launcher_app.SettingsSection, .frontlight), adapter.inner.consumePendingSettingsSection());
}
