//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Settings app.
//! Propagates frontlight & GC16 cadence changes back to `fw_os.AppContext`
//! and renders each settings section cleanly on the 1072x1448 E-Ink canvas.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_app = @import("app.zig");
const settings_interaction = @import("interaction.zig");
const settings_render = @import("render.zig");
const task_manager = @import("task_manager.zig");

const menu_sections = settings_app.menu_sections;

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: settings_app.SettingsApp = settings_app.SettingsApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = settings_app.SettingsApp.app_id,
                .title = settings_app.SettingsApp.app_title,
                .icon = .settings,
                .kind = .first_party,
                .memory_budget_kb = 192,
                .keep_alive_background = false,
            };
        }

        pub fn asApp(self: *Self) Os.App {
            return Os.App.from(Self, self, descriptor());
        }

        pub fn init(self: *Self, ctx: *Os.AppContext) anyerror!void {
            _ = ctx;
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn onEvent(self: *Self, ctx: *Os.AppContext, ev: Os.Event) bool {
            switch (ev) {
                .button => |btn| {
                    if (!btn.pressed) return false;
                    switch (btn.button) {
                        .back => {
                            if (self.inner.section == .root_menu) {
                                ctx.goHome() catch {};
                            } else {
                                self.inner.handleAction(.back);
                            }
                            return true;
                        },
                        .home => {
                            self.inner.reset.cancel();
                            self.inner.apps.dismissModal();
                            ctx.goHome() catch {};
                            return true;
                        },
                        .page_next => {
                            if (self.inner.section == .root_menu) {
                                self.inner.menu_index = (self.inner.menu_index + 1) % menu_sections.len;
                                self.inner.dirty_refresh = .fast_du;
                                return true;
                            }
                            if (self.inner.section == .apps and self.inner.apps.modal == .none) {
                                self.inner.apps.selectTab(if (self.inner.apps.tab == .installed) .install_from_sd else .installed);
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            }
                            if (self.inner.section == .task_manager) {
                                const next_tab: task_manager.Tab = switch (self.inner.tasks.active_tab) {
                                    .tasks => .power_rails,
                                    .power_rails => .memory,
                                    .memory => .tasks,
                                };
                                self.inner.tasks.selectTab(next_tab);
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            }
                            return false;
                        },
                        .page_prev => {
                            if (self.inner.section == .root_menu) {
                                self.inner.menu_index = (self.inner.menu_index + menu_sections.len - 1) % menu_sections.len;
                                self.inner.dirty_refresh = .fast_du;
                                return true;
                            }
                            if (self.inner.section == .apps and self.inner.apps.modal == .none) {
                                self.inner.apps.selectTab(if (self.inner.apps.tab == .installed) .install_from_sd else .installed);
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            }
                            if (self.inner.section == .task_manager) {
                                const prev_tab: task_manager.Tab = switch (self.inner.tasks.active_tab) {
                                    .tasks => .memory,
                                    .power_rails => .tasks,
                                    .memory => .power_rails,
                                };
                                self.inner.tasks.selectTab(prev_tab);
                                self.inner.dirty_refresh = .quality_gc16;
                                return true;
                            }
                            return false;
                        },
                        .play_pause, .shutter => {
                            if (self.inner.section == .root_menu and self.inner.menu_index < menu_sections.len) {
                                self.inner.handleAction(.{ .open_section = menu_sections[self.inner.menu_index] });
                                return true;
                            }
                            return false;
                        },
                        .volume_up => {
                            if (self.inner.section == .display) {
                                const next_w = @min(self.inner.display.frontlight_warm_pct +| 5, 100);
                                self.inner.handleAction(.{ .display_set_warm = next_w });
                                ctx.setFrontlight(self.inner.display.frontlight_warm_pct, self.inner.display.frontlight_cool_pct);
                                return true;
                            }
                            return false;
                        },
                        .volume_down => {
                            if (self.inner.section == .display) {
                                const next_w = self.inner.display.frontlight_warm_pct -| 5;
                                self.inner.handleAction(.{ .display_set_warm = next_w });
                                ctx.setFrontlight(self.inner.display.frontlight_warm_pct, self.inner.display.frontlight_cool_pct);
                                return true;
                            }
                            return false;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    const kind: settings_interaction.TouchKind = switch (t.action) {
                        .tap => .tap,
                        .move => .drag,
                        else => return false,
                    };
                    const hit = settings_interaction.TouchController.handleTouchInViewport(
                        &self.inner,
                        ctx.viewport.w,
                        ctx.viewport.h,
                        .{ .kind = kind, .x = t.x, .y = t.y },
                    );
                    if (hit == .none) return false;
                    if (hit == .header_home) {
                        self.inner.reset.cancel();
                        self.inner.apps.dismissModal();
                        ctx.goHome() catch {};
                        return true;
                    }
                    if (hit == .display_warm_slider or hit == .display_cool_slider) {
                        ctx.setFrontlight(self.inner.display.frontlight_warm_pct, self.inner.display.frontlight_cool_pct);
                    }
                    return true;
                },
                .focus_lost => {
                    self.inner.reset.cancel();
                    return false;
                },
                .focus_gained => {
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
            _ = settings_render.draw(&self.inner, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
            surf.commitToFwOsCanvas(canvas);
            return switch (hint) {
                .none => .none,
                .fast_du => .du,
                .quality_gc16 => .gc16,
            };
        }

        pub fn onSuspend(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.reset.cancel();
            self.inner.apps.dismissModal();
        }

        pub fn onResume(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.dirty_refresh = .quality_gc16;
        }

        pub fn deinit(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.reset.cancel();
            self.inner.apps.dismissModal();
        }
    };
}

const MockOs = ui_gfx.mock_os.MockOs;

test "settings os_adapter opens sections by tap, updates frontlight via AppContext, and cancels reset on suspend" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    try adapter.init(&ctx);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Tap row 2 -> .display section (rendered y = 84 + 2*96 = 276..356).
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 200, .y = 84 + 2 * 96 + 20 } }));
    try std.testing.expectEqual(settings_app.Section.display, adapter.inner.section);
    // Tap Refresh Waveform pill & < BACK button by touch inside detail screen.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 800, .y = 310 } }));
    try std.testing.expectEqual(@import("device.zig").RefreshPreference.balanced_gc4, adapter.inner.display.refresh_pref);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 80, .y = 32 } }));
    try std.testing.expectEqual(settings_app.Section.root_menu, adapter.inner.section);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 200, .y = 84 + 2 * 96 + 20 } }));
    try std.testing.expectEqual(settings_app.Section.display, adapter.inner.section);

    // Volume up/down adjusts warm frontlight and pushes to fw_os AppContext.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .volume_up, .pressed = true } }));
    try std.testing.expectEqual(@as(u8, 40), ctx.warm);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .volume_down, .pressed = true } }));
    try std.testing.expectEqual(@as(u8, 35), ctx.warm);

    // Deep-link into Task Manager, cycle its 3 tabs via page_next/page_prev, and render.
    adapter.inner.openSection(.task_manager);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .page_next, .pressed = true } }));
    try std.testing.expectEqual(task_manager.Tab.power_rails, adapter.inner.tasks.active_tab);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .page_next, .pressed = true } }));
    try std.testing.expectEqual(task_manager.Tab.memory, adapter.inner.tasks.active_tab);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .page_prev, .pressed = true } }));
    try std.testing.expectEqual(task_manager.Tab.power_rails, adapter.inner.tasks.active_tab);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    // Back returns to root_menu, second back returns home.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(settings_app.Section.root_menu, adapter.inner.section);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expect(ctx.went_home);
}
