//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-boilerplate `fw_os.App` adapter for the first-party File Explorer app
//! (`files`). Matches the exact `fw_os.App` contract (`descriptor`, `asApp`,
//! `init`, `onEvent`, `onFrame`, `onSuspend`, `onResume`, `deinit`).

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const files_app = @import("app.zig");
const files_interaction = @import("interaction.zig");
const files_layout = @import("layout.zig");
const files_render = @import("render.zig");

pub fn Adapter(comptime Os: type) type {
    return struct {
        const Self = @This();

        inner: files_app.FilesApp = files_app.FilesApp.init(),

        pub fn descriptor() Os.AppDescriptor {
            return .{
                .id = files_app.FilesApp.app_id,
                .title = files_app.FilesApp.display_name,
                .icon = .folder,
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
                        .back => {
                            switch (self.inner.modal) {
                                .action_sheet => self.inner.handleAction(.action_sheet_cancel),
                                .info_sheet => self.inner.handleAction(.info_close),
                                .text_input => self.inner.handleAction(.text_input_cancel),
                                .move_picker => self.inner.handleAction(.move_cancel),
                                .delete_confirm => self.inner.handleAction(.delete_cancel),
                                .optimize_confirm => self.inner.handleAction(.optimize_cancel),
                                .none => {
                                    if (self.inner.bulk_mode) {
                                        self.inner.exitBulkMode();
                                    } else if (!self.inner.isAtRoot()) {
                                        self.inner.handleAction(.navigate_up);
                                    } else {
                                        self.inner.handleAction(.go_home);
                                        _ = self.inner.consumeExitRequest();
                                        ctx.goHome() catch {};
                                    }
                                },
                            }
                            return true;
                        },
                        .home => {
                            self.inner.handleAction(.go_home);
                            _ = self.inner.consumeExitRequest();
                            ctx.goHome() catch {};
                            return true;
                        },
                        .page_next => {
                            if (self.inner.modal == .move_picker) {
                                self.inner.handleAction(.move_next_page);
                            } else if (self.inner.modal == .none) {
                                self.inner.handleAction(.next_page);
                            }
                            return true;
                        },
                        .page_prev => {
                            if (self.inner.modal == .move_picker) {
                                self.inner.handleAction(.move_prev_page);
                            } else if (self.inner.modal == .none) {
                                self.inner.handleAction(.prev_page);
                            }
                            return true;
                        },
                        else => return false,
                    }
                },
                .touch => |t| {
                    const kind: files_interaction.TouchKind = switch (t.action) {
                        .tap => .tap,
                        .long_press => .long_press,
                        .swipe_left => .swipe_left,
                        .swipe_right => .swipe_right,
                        else => return false,
                    };
                    const hit = files_interaction.TouchController.handleTouch(
                        &self.inner,
                        ctx.viewport.w,
                        ctx.viewport.h,
                        .{ .kind = kind, .x = t.x, .y = t.y },
                    );
                    if (self.inner.consumeExitRequest()) {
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
            _ = files_render.Renderer.draw(&self.inner, .{
                .surf = &surf,
                .theme = &ui_gfx.Theme.epaper_light,
            });
            surf.commitToFwOsCanvas(canvas);
            return switch (hint) {
                .none => .none,
                .fast_du => .du,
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
        uptime_ms: u64 = 10_000,
        went_home: bool = false,
        pub fn goHome(self: *AppContext) Error!void {
            self.went_home = true;
        }
    };
    pub const App = struct {
        desc: AppDescriptor,
        pub fn from(comptime _: type, _: anytype, desc: AppDescriptor) App {
            return .{ .desc = desc };
        }
    };
};

fn testListDir(_: ?*anyopaque, dir_path: []const u8, out: []files_app.FileEntry) files_app.FileError!usize {
    if (std.mem.eql(u8, dir_path, "/BOOKS")) {
        out[0] = files_app.FileEntry.init("Dune.EPUB", 145_408, false);
        return 1;
    }
    out[0] = files_app.FileEntry.init("BOOKS", 0, true);
    out[1] = files_app.FileEntry.init("Demo.FLAC", 12_000_000, false);
    return 2;
}

test "files os_adapter matches fw_os.App contract, navigates via touch & buttons, and returns home cleanly" {
    var adapter = Adapter(MockOs){};
    var ctx = MockOs.AppContext{};
    var canvas = MockOs.Canvas{};

    const handle = adapter.asApp();
    try std.testing.expectEqualStrings("files", handle.desc.id);
    try std.testing.expectEqualStrings("Files", handle.desc.title);
    try std.testing.expectEqual(MockOs.IconId.folder, handle.desc.icon);

    adapter.inner.attachFileOps(.{ .list_dir = testListDir });
    try adapter.init(&ctx);
    try std.testing.expectEqual(MockOs.RefreshMode.gc16, adapter.onFrame(&ctx, &canvas));
    try std.testing.expectEqual(MockOs.RefreshMode.none, adapter.onFrame(&ctx, &canvas));

    // Tap quick-jump Books chip -> navigates to /BOOKS.
    const lo = files_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);
    const chip = lo.quick_jump_chips[1];
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .tap,
        .x = chip.x + chip.w / 2,
        .y = chip.y + chip.h / 2,
    } }));
    try std.testing.expectEqualStrings("/BOOKS", adapter.inner.currentPath());

    // Hardware BACK navigates up to /, second BACK goes home.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqualStrings("/", adapter.inner.currentPath());
    try std.testing.expect(!ctx.went_home);

    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expect(ctx.went_home);

    // Long-press on file row opens Action Sheet; Info opens info_sheet; BACK dismisses.
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .long_press,
        .x = lo.rows[1].card.x + lo.rows[1].card.w / 2,
        .y = lo.rows[1].card.y + lo.rows[1].card.h / 2,
    } }));
    try std.testing.expectEqual(files_app.ModalState.action_sheet, adapter.inner.modal);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .tap,
        .x = lo.sheet_btns[4].x + lo.sheet_btns[4].w / 2,
        .y = lo.sheet_btns[4].y + lo.sheet_btns[4].h / 2,
    } }));
    try std.testing.expectEqual(files_app.ModalState.info_sheet, adapter.inner.modal);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .button = .{ .button = .back, .pressed = true } }));
    try std.testing.expectEqual(files_app.ModalState.none, adapter.inner.modal);

    // Header BACK tap also triggers goHome via LaunchHomeHook / exit_requested.
    ctx.went_home = false;
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .tap,
        .x = lo.header_back_pill.x + lo.header_back_pill.w / 2,
        .y = lo.header_back_pill.y + lo.header_back_pill.h / 2,
    } }));
    try std.testing.expect(ctx.went_home);

    // Fault injection: zero viewport and OOB touch do not panic.
    ctx.viewport = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    try std.testing.expect(!adapter.onEvent(&ctx, .{ .touch = .{ .action = .tap, .x = std.math.maxInt(u16), .y = 0 } }));
}

test "files os_adapter self-heals zeroed path_buf on init and dispatches OpenFileHook on file tap" {
    const OpenSink = struct {
        calls: u32 = 0,
        last_kind: files_app.FileKind = .other,
        path_buf: [files_app.max_path_len]u8 = @splat(0),
        path_len: usize = 0,

        fn open(raw: ?*anyopaque, kind: files_app.FileKind, path: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.last_kind = kind;
            @memcpy(self.path_buf[0..path.len], path);
            self.path_len = path.len;
            return true;
        }
    };

    var adapter: Adapter(MockOs) = undefined;
    @memset(std.mem.asBytes(&adapter), 0);
    var sink = OpenSink{};
    adapter.inner.attachFsBackend(.{ .list_dir = testListDir });
    adapter.inner.attachOpenFileHook(.{ .ctx = &sink, .open_fn = OpenSink.open });

    var ctx = MockOs.AppContext{};
    try adapter.init(&ctx);
    try std.testing.expectEqualStrings("/", adapter.inner.currentPath());
    try std.testing.expectEqual(@as(usize, 2), adapter.inner.entry_count);

    // Tap row 1 (Demo.FLAC) -> fires OpenFileHook with .audio and "/Demo.FLAC".
    const lo = files_layout.Layout.compute(1072, 1408, &ui_gfx.Theme.epaper_light);
    try std.testing.expect(adapter.onEvent(&ctx, .{ .touch = .{
        .action = .tap,
        .x = lo.rows[1].card.x + lo.rows[1].card.w / 2,
        .y = lo.rows[1].card.y + lo.rows[1].card.h / 2,
    } }));
    try std.testing.expectEqual(@as(u32, 1), sink.calls);
    try std.testing.expectEqual(files_app.FileKind.audio, sink.last_kind);
    try std.testing.expectEqualStrings("/Demo.FLAC", sink.path_buf[0..sink.path_len]);
}
