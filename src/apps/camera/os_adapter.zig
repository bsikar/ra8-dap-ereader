//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party Camera app
//! (RPi Cam 3 SC1223 / Sony IMX708 + DW9807 VCM AF + TPS61052 flash).
//! Guarantees safe rail shutdown on `onSuspend`, `deinit`, and exit.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cam_app = @import("app.zig");
const cam_interaction = @import("interaction.zig");
const cam_sensor = @import("sensor.zig");
const cam_render = @import("render.zig");

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: cam_app.CameraApp = cam_app.CameraApp.init(),
        zoom: cam_interaction.PreviewZoom = .{},

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = cam_app.CameraApp.app_id,
                .title = cam_app.CameraApp.app_title,
                .icon = .camera,
                .kind = .first_party,
                .memory_budget_kb = 512,
                .keep_alive_background = false,
            };
        }

        pub fn asApp(self: *Self) Os.App {
            return Os.App.from(Self, self, descriptor());
        }

        pub fn init(self: *Self, ctx: *Os.AppContext) anyerror!void {
            _ = ctx;
            self.inner.onEnter();
        }

        pub fn onEvent(self: *Self, ctx: *Os.AppContext, ev: Os.Event) bool {
            switch (ev) {
                .tick => |dt_ms| {
                    self.inner.tick(dt_ms);
                    return self.inner.dirty_refresh != .none;
                },
                .button => |btn| {
                    if (!btn.pressed) return false;
                    switch (btn.button) {
                        .shutter => {
                            if (self.inner.screen == .viewfinder) {
                                self.inner.handleAction(.{ .shutter_press = ctx.uptime_ms / 1000 });
                                return true;
                            }
                            return false;
                        },
                        .volume_up => {
                            if (self.inner.screen == .viewfinder) {
                                self.inner.handleAction(.ev_up);
                            } else {
                                self.inner.handleAction(.gallery_next);
                            }
                            return true;
                        },
                        .volume_down => {
                            if (self.inner.screen == .viewfinder) {
                                self.inner.handleAction(.ev_down);
                            } else {
                                self.inner.handleAction(.gallery_prev);
                            }
                            return true;
                        },
                        .page_next => {
                            if (self.inner.screen == .gallery) {
                                self.inner.handleAction(.gallery_next);
                            } else {
                                self.inner.handleAction(.cycle_flash_mode);
                            }
                            return true;
                        },
                        .page_prev => {
                            if (self.inner.screen == .gallery) {
                                self.inner.handleAction(.gallery_prev);
                            } else {
                                self.inner.handleAction(.cycle_preview_mode);
                            }
                            return true;
                        },
                        .back => {
                            if (self.inner.screen == .gallery) {
                                if (self.inner.gal.delete_confirm_pending) {
                                    self.inner.handleAction(.gallery_cancel_delete);
                                } else {
                                    self.inner.handleAction(.open_viewfinder);
                                }
                            } else {
                                self.inner.handleAction(.exit_camera);
                                ctx.goHome() catch {};
                            }
                            return true;
                        },
                        .home => {
                            self.inner.handleAction(.exit_camera);
                            ctx.goHome() catch {};
                            return true;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    const kind: cam_interaction.TouchKind = switch (t.action) {
                        .tap => .tap,
                        .move => .drag,
                        .swipe_left => .swipe_left,
                        .swipe_right => .swipe_right,
                        .pinch_in, .pinch_out => .pinch,
                        else => return false,
                    };
                    const hit = cam_interaction.TouchController.handleTouch(
                        &self.inner,
                        &self.zoom,
                        ctx.viewport.w,
                        ctx.viewport.h,
                        .{
                            .kind = kind,
                            .x = t.x,
                            .y = t.y,
                            .scale_permille = t.scale_permille,
                            .timestamp_s = ctx.uptime_ms / 1000,
                        },
                    );
                    if (hit == .hud_home) {
                        ctx.goHome() catch {};
                    }
                    return hit != .none;
                },
                .focus_lost => {
                    self.inner.onSuspend();
                    return false;
                },
                .focus_gained => {
                    self.inner.onResume();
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
            const theme: *const ui_gfx.Theme = &ui_gfx.Theme.epaper_light;
            _ = cam_render.Renderer.draw(&self.inner, .{
                .surf = &surf,
                .theme = theme,
            });
            surf.commitToFwOsCanvas(canvas);
            return switch (hint) {
                .none => .none,
                .fast_du => .du,
                .ultra_a2 => .a2,
                .quality_gc16 => .gc16,
            };
        }

        pub fn onSuspend(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.onSuspend();
        }

        pub fn onResume(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.onResume();
        }

        pub fn deinit(self: *Self, ctx: *Os.AppContext) void {
            _ = ctx;
            self.inner.deinit();
        }
    };
}

const MockOs = ui_gfx.mock_os.MockOs;

fn testAdapterSinkWrite(_: ?*anyopaque, req: @import("gallery.zig").CaptureRequest) @import("gallery.zig").CaptureError!u32 {
    return req.resolution.estimatedJpegKb();
}

test "camera os_adapter handles shutter button, tap-to-focus, gallery, and safe rail shutdown on home/suspend" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{ .uptime_ms = 50_000 };
    var canvas = MockOs.Canvas{};

    adapter.inner.sensor_ctrl.attachBackend(true);
    adapter.inner.gal.attachCaptureSink(.{ .write_fn = testAdapterSinkWrite });
    adapter.inner.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    try adapter.init(&ctx);
    try std.testing.expect(adapter.inner.sensor_ctrl.rails.isFullyActive());
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));

    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .shutter, .pressed = true } }));
    try std.testing.expectEqual(@as(usize, 1), adapter.inner.gal.count);

    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 536, .y = 704 } }));
    try std.testing.expectEqual(cam_sensor.AfState.scanning, adapter.inner.sensor_ctrl.af_state);

    // Bottom-left tap opens gallery and safely powers down sensor rails.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 120, .y = 1350 } }));
    try std.testing.expectEqual(cam_app.Screen.gallery, adapter.inner.screen);
    try std.testing.expect(!adapter.inner.sensor_ctrl.rails.isPowered());
    _ = adapter.onFrame(&ctx, &canvas);

    // Back from gallery returns to viewfinder; a forced full-quality hint schedules gc16; home exits cleanly.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(cam_app.Screen.viewfinder, adapter.inner.screen);
    _ = adapter.onFrame(&ctx, &canvas);
    adapter.inner.dirty_refresh = .quality_gc16;
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .home, .pressed = true } }));
    try std.testing.expect(ctx.went_home);
    try std.testing.expect(!adapter.inner.sensor_ctrl.rails.isPowered());
}

test "camera os_adapter fault injection: OOB maxInt(u16) touch coords, zero viewport, and focus_lost/gained rails" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{ .viewport = .{ .x = 0, .y = 0, .w = 0, .h = 0 } };
    adapter.inner.sensor_ctrl.attachBackend(true);
    try adapter.init(&ctx);

    // Zero viewport must never divide by zero.
    _ = adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 0 } });

    // Extreme OOB touch x=65535 on viewfinder is rejected safely without @intCast overflow.
    ctx.viewport = .{ .x = 0, .y = 0, .w = 1072, .h = 1408 };
    try std.testing.expect(!adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 500 } }));
    // Right-edge viewfinder tap sets AF ROI near 90% and HUD tap steps EV.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 980, .y = 500 } }));
    try std.testing.expectEqual(@as(u8, 90), adapter.inner.sensor_ctrl.af_roi.x_pct);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = 960, .y = 32 } }));
    try std.testing.expectEqual(@as(i8, 1), adapter.inner.sensor_ctrl.ev_thirds);

    // focus_lost powers down rails cleanly, focus_gained restores them.
    _ = adapter.onEvent(&ctx, .focus_lost);
    try std.testing.expect(!adapter.inner.sensor_ctrl.rails.isPowered());
    _ = adapter.onEvent(&ctx, .focus_gained);
    try std.testing.expect(adapter.inner.sensor_ctrl.rails.isFullyActive());

    // Spec badge tap cycles resolution; EV scale tap sets EV directly; gallery back dismisses delete modal first.
    const lo = @import("layout.zig").Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);
    const prev_res = adapter.inner.sensor_ctrl.resolution;
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = lo.vf_spec_badge.x + 20, .y = lo.vf_spec_badge.y + 12 } }));
    try std.testing.expect(adapter.inner.sensor_ctrl.resolution != prev_res);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = lo.vf_ev_scale.right() - 12, .y = lo.vf_ev_scale.y + lo.vf_ev_scale.h / 2 } }));
    try std.testing.expectEqual(cam_sensor.ev_max_thirds, adapter.inner.sensor_ctrl.ev_thirds);

    adapter.inner.gal.attachCaptureSink(.{ .write_fn = testAdapterSinkWrite });
    adapter.inner.handleAction(.{ .update_storage = .{ .sd_mounted = true, .free_kb = 512_000 } });
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .shutter, .pressed = true } }));
    adapter.inner.handleAction(.open_gallery);
    adapter.inner.handleAction(.gallery_request_delete);
    try std.testing.expect(adapter.inner.gal.delete_confirm_pending);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(cam_app.Screen.gallery, adapter.inner.screen);
    try std.testing.expect(!adapter.inner.gal.delete_confirm_pending);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(cam_app.Screen.viewfinder, adapter.inner.screen);
}
