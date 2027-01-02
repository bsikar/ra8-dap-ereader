//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! `fw_os.App` adapter for the Home Launcher app.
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
            return ui_gfx.surface.firstPartyDescriptor(Os, launcher_app.LauncherApp.app_id, launcher_app.LauncherApp.app_title, .launcher, 192, true);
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
                    if (self.inner.oobe.active) {
                        switch (btn.button) {
                            .page_next, .play_pause => {
                                _ = self.inner.oobe.nextStep();
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            },
                            .page_prev, .back => {
                                _ = self.inner.oobe.prevStep();
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            },
                            .home => {
                                self.inner.oobe.skip();
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            },
                            else => return false,
                        }
                    }
                    self.inner.nav_focus_visible = true;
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
                    if (hit == .shade_warm_slider or hit == .shade_cool_slider or hit == .shade_preset_pill) {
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
                        ctx.launchApp(target_id) catch {
                            self.inner.rollbackFailedLaunch(target_id);
                        };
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

        /// Routes system QuickShade overlay touch/button events without leaving the active app.
        pub fn handleOverlayEvent(self: *Self, ctx: *Os.AppContext, ev: Os.Event) bool {
            switch (ev) {
                .button => |btn| {
                    if (!btn.pressed or !self.inner.shade.open) return false;
                    if (btn.button == .back or btn.button == .home) {
                        self.inner.handleAction(.shade_close);
                        return true;
                    }
                    return false;
                },
                .touch => |t| {
                    const kind: launcher_interaction.TouchKind = switch (t.action) {
                        .tap => .tap,
                        .move => .drag,
                        .long_press => .long_press,
                        .swipe_down => .swipe_down,
                        .swipe_up => .swipe_up,
                        else => return false,
                    };
                    const hit = launcher_interaction.TouchController.handleOverlayTouch(
                        &self.inner,
                        ctx.viewport.w,
                        ctx.viewport.h,
                        .{ .kind = kind, .x = t.x, .y = t.y },
                    );
                    if (hit == .none) return false;
                    if (hit == .shade_warm_slider or hit == .shade_cool_slider or hit == .shade_preset_pill) {
                        ctx.setFrontlight(self.inner.shade.frontlight_warm_pct, self.inner.shade.frontlight_cool_pct);
                    }
                    if (hit == .shade_clean_refresh_tile and @hasDecl(Os.AppContext, "requestRefresh")) {
                        ctx.requestRefresh(.gc16);
                    }
                    return true;
                },
                else => return false,
            }
        }

        /// Renders QuickShade cleanly over an active app's canvas when open.
        pub fn drawQuickShadeOverlay(self: *const Self, canvas: *Os.Canvas) bool {
            if (!self.inner.shade.open) return false;
            const w = canvas.width();
            const h = canvas.height();
            if (w == 0 or h == 0) return false;
            var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
            const ctx = ui_gfx.RenderCtx{ .surf = &surf, .theme = ui_gfx.theme.activeTheme() };
            const drawn = launcher_render.drawQuickShadeOverlay(&self.inner, ctx);
            if (drawn) surf.commitToFwOsCanvas(canvas);
            return drawn;
        }

        pub fn onFrame(self: *Self, ctx: *Os.AppContext, canvas: *Os.Canvas) Os.RefreshMode {
            _ = ctx;
            const mode = ui_gfx.surface.renderAdapterFrame(Os, &self.inner, canvas, launcher_render.draw);
            if (mode == .none) return .none;
            return if (self.inner.shade.consumeManualRefresh()) .gc16 else mode;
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

const MockOs = @import("mock_os").MockOs;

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
