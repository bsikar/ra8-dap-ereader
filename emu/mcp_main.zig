//! Ergonomic MCP server entrypoint (`zig build mcp` / `zig build mcp-http`)
//! for `bsikar/ra8-dap-ereader`.
//!
//! Registers the custom `ereader` board part in `ra8.board.BoardRegistry` and
//! forwards straight to `RA8EMU-1508` (`runWithRegistry`) for stdio or
//! `RA8EMU-1509` (`serveWithRegistry`) for `--mcp-http` (supporting both the
//! 4-arg `ra8.session.custom_part.RunnerFn` signature and the 5-arg
//! `RA8EMU-1509` `(gpa, io, env, argv, registry) !u8` signature), with a
//! built-in diagnostic `--probe` JSON fallback for pre-MCP emulator builds.
const std = @import("std");
const ra8 = @import("ra8");

pub const board = @import("parts");
pub const epd_panel = board.epd_panel;
pub const ics = board.ics;
pub const scenarios = @import("scenarios.zig");
pub const mcp_server = @import("mcp_server.zig");
const web_session = @import("web_session.zig");
const web_server = @import("web_server.zig");
const web_ui_html = @embedFile("web_ui.html");

pub const board_part_name = board.part_name;

pub const TransportMode = enum {
    stdio,
    mcp_http,
    web,
    probe,
    help,
};

pub fn buildRegistry() !ra8.board.BoardRegistry {
    var registry = ra8.board.BoardRegistry.init();
    try board.register(&registry);
    return registry;
}

fn flagTakesValue(arg: []const u8) bool {
    const value_flags = [_][]const u8{
        "--bind",
        "--port",
        "--public-url",
        "--allow-host",
        "--token",
        "--sse-keepalive-ms",
        "--elf",
        "--cpu0",
        "--cpu1",
        "--board",
        "--part",
        "--parts-dir",
        "--sd-image",
        "--sd-new",
        "--cam-image",
        "--config",
        "--log-level",
        "--origin",
    };
    for (value_flags) |flag| {
        if (std.mem.eql(u8, arg, flag)) return true;
    }
    return false;
}

pub const CliAssets = struct {
    parts_dir: ?[]const u8 = null,
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
    sd_new: ?[]const u8 = null,
    cam_image: ?[]const u8 = null,
};

pub fn parseCliAssets(argv: []const []const u8) CliAssets {
    var out: CliAssets = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--sd-writable")) {
            out.sd_writable = true;
            continue;
        }
        if (i + 1 < argv.len) {
            if (std.mem.eql(u8, arg, "--parts-dir")) {
                out.parts_dir = argv[i + 1];
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "--sd-image")) {
                out.sd_image = argv[i + 1];
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "--sd-new")) {
                out.sd_new = argv[i + 1];
                i += 1;
                continue;
            }
            if (std.mem.eql(u8, arg, "--cam-image")) {
                out.cam_image = argv[i + 1];
                i += 1;
                continue;
            }
        }
        if (flagTakesValue(arg)) i += 1;
    }
    return out;
}

pub fn detectTransportMode(argv: []const []const u8) TransportMode {
    if (argv.len <= 1) return .stdio;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (flagTakesValue(arg)) {
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--web")) {
            return .web;
        }
        if (std.mem.eql(u8, arg, "--mcp-http") or
            std.mem.eql(u8, arg, "--http") or
            std.mem.eql(u8, arg, "serve"))
        {
            return .mcp_http;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .help;
        }
        if (std.mem.eql(u8, arg, "--probe") or std.mem.eql(u8, arg, "--info")) {
            return .probe;
        }
    }
    return .stdio;
}

/// Comptime-polymorphic bridge supporting both:
/// - 4-arg `RunnerFn` / `RA8EMU-1508` `runWithRegistry(gpa, io, argv, registry) !void`
/// - 5-arg `RA8EMU-1509` `serveWithRegistry(gpa, io, env, argv, registry) !u8`
pub fn invokeRegistryRunner(
    comptime runner_fn: anytype,
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    registry: *const ra8.board.BoardRegistry,
) !u8 {
    const fn_info = @typeInfo(@TypeOf(runner_fn)).@"fn";
    const result = switch (fn_info.param_types.len) {
        4 => try runner_fn(allocator, io, argv, registry),
        5 => try runner_fn(allocator, io, env, argv, registry),
        else => @compileError("unsupported registry runner signature"),
    };
    return switch (@TypeOf(result)) {
        void => 0,
        u8 => result,
        else => @compileError("unsupported registry runner return type"),
    };
}

pub fn dispatchWithRegistry(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
    registry: *const ra8.board.BoardRegistry,
) !u8 {
    const mode = detectTransportMode(argv);
    const assets = parseCliAssets(argv);
    switch (mode) {
        .mcp_http => {
            if (@hasDecl(ra8, "serve") and @hasDecl(ra8.serve, "serveWithRegistry")) {
                return invokeRegistryRunner(ra8.serve.serveWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "serveWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.serveWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "http_cli") and @hasDecl(ra8.mcp.http_cli, "serveWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.http_cli.serveWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "runWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.runWithRegistry, allocator, io, env, argv, registry);
            }
            try runRegistryProbe(allocator, io, registry, "mcp-http", assets.parts_dir);
            return 0;
        },
        .stdio => {
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "runWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.runWithRegistry, allocator, io, env, argv, registry);
            }
            if (@hasDecl(ra8, "mcp") and @hasDecl(ra8.mcp, "cli") and @hasDecl(ra8.mcp.cli, "runWithRegistry")) {
                return invokeRegistryRunner(ra8.mcp.cli.runWithRegistry, allocator, io, env, argv, registry);
            }
            return mcp_server.runStdioWithOptions(allocator, io, registry, .{
                .parts_dir = assets.parts_dir,
                .sd_image = assets.sd_image,
                .sd_writable = assets.sd_writable,
                .sd_new = assets.sd_new,
                .cam_image = assets.cam_image,
            });
        },
        .web => {
            return runWebServer(allocator, io, env, argv);
        },
        .probe => {
            try runRegistryProbe(allocator, io, registry, "probe", assets.parts_dir);
            return 0;
        },
        .help => {
            var stdout_buf: [1024]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
            try stdout_writer.interface.writeAll(
                "usage: ra8-dap-ereader-mcp [--probe | --info | --mcp-http | --web | --help]\n" ++
                    "       [--bind ADDR] [--port PORT] [--token TOK] [--cpu0 ELF] [--cpu1 ELF] [--paused]\n" ++
                    "       [--parts-dir DIR] [--sd-image PATH [--sd-writable]] [--sd-new fat32[:LABEL]]\n" ++
                    "       [--cam-image PATH]\n" ++
                    "  (default)        Run MCP 2025-06-18 JSON-RPC 2.0 server over stdio\n" ++
                    "  --probe          Print registered ereader board + parts/ manifest JSON metadata\n" ++
                    "  --parts-dir DIR  Load declarative parts/manifest.toml (or parts.toml) metadata\n" ++
                    "  --sd-image PATH  Mount host FAT32 microSD image on SDHI1 (--sd-writable to persist)\n" ++
                    "  --sd-new SPEC    Create formatted FAT32 image (e.g. fat32:EREADER)\n" ++
                    "  --cam-image PATH Load host PGM grayscale frame into virtual IMX708 CEU sensor\n" ++
                    "  --mcp-http       Forward to streamable HTTP transport (when supported)\n" ++
                    "  --web            Start the Virtual Handheld HTTP/1.1 + SSE web UI server\n" ++
                    "  --help, -h       Show this help text and exit\n",
            );
            try stdout_writer.interface.flush();
            return 0;
        },
    }
}

pub const WebCliOptions = struct {
    bind: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    token: ?[]const u8 = null,
    cpu0: ?[]const u8 = null,
    cpu1: ?[]const u8 = null,
    parts_dir: ?[]const u8 = null,
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
    sd_new: ?[]const u8 = null,
    cam_image: ?[]const u8 = null,
    paused: bool = false,
};

pub fn parseWebCliOptions(argv: []const []const u8, env: *const std.process.Environ.Map) !WebCliOptions {
    var opts: WebCliOptions = .{};
    opts.token = env.get("RA8_WEB_TOKEN");
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--sd-writable")) {
            opts.sd_writable = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--paused")) {
            opts.paused = true;
            continue;
        }
        if (i + 1 < argv.len) {
            const val = argv[i + 1];
            if (std.mem.eql(u8, arg, "--bind")) {
                opts.bind = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--port")) {
                opts.port = try std.fmt.parseInt(u16, val, 10);
                i += 1;
            } else if (std.mem.eql(u8, arg, "--token")) {
                opts.token = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--cpu0")) {
                opts.cpu0 = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--cpu1")) {
                opts.cpu1 = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--parts-dir")) {
                opts.parts_dir = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--sd-image")) {
                opts.sd_image = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--sd-new")) {
                opts.sd_new = val;
                i += 1;
            } else if (std.mem.eql(u8, arg, "--cam-image")) {
                opts.cam_image = val;
                i += 1;
            } else if (flagTakesValue(arg)) {
                i += 1;
            }
        }
    }
    return opts;
}

const WebSessionAdapter = struct {
    fn mapErr(err: anyerror) web_server.SessionError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoSpaceLeft, error.DiskFull => error.NoSpaceLeft,
            error.ElfTooLarge, error.SdFileTooLarge => error.TooLarge,
            error.InvalidElfMagic,
            error.InvalidElfImage,
            error.NoLoadableSegment,
            error.TooManySegments,
            => error.InvalidElf,
            error.InvalidSdPath => error.InvalidPath,
            error.FileNotFound => error.NotFound,
            error.NoSession, error.NoBoardState, error.TouchInjectFailed => error.NotReady,
            error.InvalidTouchCoords,
            error.InvalidArg,
            error.UnknownCommand,
            error.InvalidCharacter,
            error.Overflow,
            error.InvalidFat32Image,
            error.InvalidPgm,
            error.UnsupportedMaxval,
            error.TruncatedPixels,
            => error.InvalidArgument,
            else => error.InternalError,
        };
    }
    fn statusJson(ctx: *anyopaque, gpa: std.mem.Allocator) web_server.SessionError![]u8 {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        return s.statusJsonAlloc(gpa) catch |e| mapErr(e);
    }
    fn framePng(ctx: *anyopaque, gpa: std.mem.Allocator, after_gen: ?u64) web_server.SessionError!web_server.FrameResult {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        const fr = s.encodeFramePng(gpa, after_gen) catch |e| return mapErr(e);
        return .{
            .png = fr.png,
            .refresh_count = fr.refresh_count,
            .width = fr.width,
            .height = fr.height,
            .frontlight_cool = fr.frontlight_cool,
            .frontlight_warm = fr.frontlight_warm,
        };
    }
    fn touch(ctx: *anyopaque, req: web_server.TouchRequest) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        switch (req.action) {
            .down => s.injectTouchId(req.id, .down, req.x, req.y, 200) catch |e| return mapErr(e),
            .move => s.injectTouchId(req.id, .move, req.x, req.y, 200) catch |e| return mapErr(e),
            .up => s.injectTouchId(req.id, .up, req.x, req.y, 0) catch |e| return mapErr(e),
            .cancel => s.injectTouchId(req.id, .cancel, req.x, req.y, 0) catch |e| return mapErr(e),
            .tap => s.touchTapId(req.id, req.x, req.y, req.ms) catch |e| return mapErr(e),
        }
    }
    fn control(ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) web_server.SessionError![]const u8 {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        return s.control(cmd, arg, out_buf) catch |e| mapErr(e);
    }
    fn loadElf(ctx: *anyopaque, slot: web_server.ElfSlot, name: []const u8, bytes: []const u8, reboot_now: bool) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        const ws_slot: web_session.ElfSlot = switch (slot) {
            .cpu0 => .cpu0,
            .cpu1 => .cpu1,
        };
        s.loadElf(ws_slot, name, bytes, reboot_now) catch |e| return mapErr(e);
    }
    fn uploadSd(ctx: *anyopaque, rel_path: []const u8, bytes: []const u8) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        s.uploadSdFile(rel_path, bytes) catch |e| return mapErr(e);
    }
    fn uploadSdStream(
        ctx: *anyopaque,
        rel_path: []const u8,
        content_len: u64,
        reader_ctx: *anyopaque,
        read_fn: web_server.StreamReadFn,
    ) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        s.uploadSdStream(rel_path, content_len, reader_ctx, read_fn) catch |e| return mapErr(e);
    }
    fn maxSdBytes(ctx: *anyopaque) u64 {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        return s.maxSdUploadBytes();
    }
    fn listSdJson(ctx: *anyopaque, gpa: std.mem.Allocator) web_server.SessionError![]u8 {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        return s.listSdFilesJsonAlloc(gpa) catch |e| mapErr(e);
    }
    fn downloadSd(ctx: *anyopaque, gpa: std.mem.Allocator, rel_path: []const u8) web_server.SessionError![]u8 {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        return s.readSdFileAlloc(gpa, rel_path, web_server.max_sd_bytes) catch |e| mapErr(e);
    }
    fn deleteSd(ctx: *anyopaque, rel_path: []const u8) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        s.deleteSdFile(rel_path) catch |e| return mapErr(e);
    }
    fn uploadCameraImage(ctx: *anyopaque, bytes: []const u8) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        s.loadCameraImage(bytes) catch |e| return mapErr(e);
    }
    fn reboot(ctx: *anyopaque) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        s.reboot() catch |e| return mapErr(e);
    }
    fn setPaused(ctx: *anyopaque, paused: bool) web_server.SessionError!void {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        s.setPaused(paused);
    }
    fn readAudio(ctx: *anyopaque, since_seq: u64, out_pcm: []i16) web_server.SessionError!web_server.AudioChunk {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        const ch = s.readAudioSince(since_seq, out_pcm);
        return .{
            .sample_count = ch.samples_copied,
            .sample_rate_hz = ch.sample_rate_hz,
            .next_seq = ch.seq,
        };
    }
    fn eventState(ctx: *anyopaque) web_server.EventState {
        const s: *web_session.WebSession = @ptrCast(@alignCast(ctx));
        const ev = s.eventState();
        return .{
            .refresh_count = ev.refresh_count,
            .audio_seq = ev.audio_seq,
            .paused = ev.paused,
            .frontlight_cool = ev.frontlight_cool,
            .frontlight_warm = ev.frontlight_warm,
            .fault_count = ev.fault_count,
        };
    }
    const vtable: web_server.SessionVTable = .{
        .statusJson = statusJson,
        .framePng = framePng,
        .touch = touch,
        .control = control,
        .loadElf = loadElf,
        .uploadSd = uploadSd,
        .uploadSdStream = uploadSdStream,
        .maxSdBytes = maxSdBytes,
        .listSdJson = listSdJson,
        .downloadSd = downloadSd,
        .deleteSd = deleteSd,
        .uploadCameraImage = uploadCameraImage,
        .reboot = reboot,
        .setPaused = setPaused,
        .readAudio = readAudio,
        .eventState = eventState,
    };
    fn handle(sess: *web_session.WebSession) web_server.SessionHandle {
        return .{ .ctx = @ptrCast(sess), .vtable = &vtable };
    }
};

const PumpCtx = struct {
    io: std.Io,
    session: *web_session.WebSession,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn simPumpThread(ctx: *PumpCtx) void {
    while (!ctx.stop.load(.acquire)) {
        if (!ctx.session.isPaused()) {
            _ = ctx.session.tick() catch {};
            ctx.io.sleep(.fromMilliseconds(5), .awake) catch {};
        } else {
            ctx.io.sleep(.fromMilliseconds(20), .awake) catch {};
        }
    }
}

fn runWebServer(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    const opts = try parseWebCliOptions(argv, env);
    if (opts.parts_dir) |dir| {
        var loaded = try ra8.rpc.parts_dir.load(allocator, io, dir);
        loaded.deinit(allocator);
    }
    const sess = try web_session.WebSession.init(allocator, .{
        .io = io,
        .cpu0_elf_path = opts.cpu0,
        .cpu1_elf_path = opts.cpu1,
        .sd_image_path = opts.sd_image,
        .sd_writable = opts.sd_writable,
        .sd_new_spec = opts.sd_new,
        .cam_image_path = opts.cam_image,
        .paused = opts.paused,
    });
    defer sess.deinit();
    var pump_ctx: PumpCtx = .{ .io = io, .session = sess };
    const pump_thread = try std.Thread.spawn(.{}, simPumpThread, .{&pump_ctx});
    defer {
        pump_ctx.stop.store(true, .release);
        pump_thread.join();
    }
    try web_server.serve(allocator, io, .{
        .bind = opts.bind,
        .port = opts.port,
        .ui_html = web_ui_html,
        .auth_token = opts.token,
    }, WebSessionAdapter.handle(sess));
    return 0;
}

pub fn formatProbeJson(
    allocator: std.mem.Allocator,
    registry: *const ra8.board.BoardRegistry,
    mode_label: []const u8,
) ![]u8 {
    return formatProbeJsonWithPartsDir(allocator, null, registry, mode_label, null);
}

pub fn formatProbeJsonWithPartsDir(
    allocator: std.mem.Allocator,
    io: ?std.Io,
    registry: *const ra8.board.BoardRegistry,
    mode_label: []const u8,
    parts_dir: ?[]const u8,
) ![]u8 {
    const part = registry.find(board_part_name) orelse return error.UnknownPart;
    var loaded_parts: ?ra8.rpc.parts_dir.Loaded = null;
    defer if (loaded_parts) |*lp| lp.deinit(allocator);
    if (parts_dir) |dir| {
        if (io) |host_io| {
            loaded_parts = try ra8.rpc.parts_dir.load(allocator, host_io, dir);
        }
    }

    const ProbePanel = struct {
        width: u32,
        height: u32,
        gray_levels: u32,
    };
    const ProbeManifest = struct {
        dir: []const u8,
        board_name: []const u8,
        base_mcu: []const u8,
        parts_count: usize,
        sd_writable: bool,
    };
    const ProbePayload = struct {
        mode: []const u8,
        registered: usize,
        part: []const u8,
        base_mcu: []const u8,
        panel: ?ProbePanel,
        parts_manifest: ?ProbeManifest,
    };
    const payload: ProbePayload = .{
        .mode = mode_label,
        .registered = registry.count(),
        .part = part.name,
        .base_mcu = part.base_mcu,
        .panel = if (part.panel_dims) |pd| .{
            .width = pd.width,
            .height = pd.height,
            .gray_levels = pd.gray_levels,
        } else null,
        .parts_manifest = if (loaded_parts) |*lp| .{
            .dir = parts_dir.?,
            .board_name = lp.manifest.board_name,
            .base_mcu = lp.manifest.base_mcu,
            .parts_count = lp.manifest.partItems().len,
            .sd_writable = lp.manifest.sd_writable,
        } else null,
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(payload, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn runRegistryProbe(
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *const ra8.board.BoardRegistry,
    mode_label: []const u8,
    parts_dir: ?[]const u8,
) !void {
    const line = try formatProbeJsonWithPartsDir(allocator, io, registry, mode_label, parts_dir);
    defer allocator.free(line);
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout_writer.interface.writeAll(line);
    try stdout_writer.interface.flush();
}

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const registry = try buildRegistry();
    return dispatchWithRegistry(allocator, io, init.environ_map, argv, &registry);
}

test "mcp_main builds BoardRegistry with ereader and detects stdio vs mcp-http modes" {
    const reg = try buildRegistry();
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.contains("ereader"));
    const part = reg.find("ereader") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ra8p1", part.base_mcu);

    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{"ra8-dap-ereader-mcp"}));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--mcp-http" }));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-dap-ereader-mcp", "serve" }));
    try std.testing.expectEqual(TransportMode.probe, detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--probe" }));
    try std.testing.expectEqual(TransportMode.web, detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--web", "--port", "8080" }));
}

test {
    std.testing.refAllDecls(@This());
}

test "detectTransportMode handles empty argv, value-taking flags, and -- separator safely" {
    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{}));
    try std.testing.expectEqual(TransportMode.stdio, detectTransportMode(&.{"ra8-dap-ereader-mcp"}));
    try std.testing.expectEqual(TransportMode.mcp_http, detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--http" }));
    try std.testing.expectEqual(TransportMode.probe, detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--info" }));

    // Values passed to value-taking flags must not hijack transport mode detection.
    try std.testing.expectEqual(
        TransportMode.stdio,
        detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--token", "serve", "--elf", "--probe" }),
    );
    try std.testing.expectEqual(
        TransportMode.mcp_http,
        detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--token", "--probe", "--mcp-http" }),
    );
    // Arguments after POSIX `--` end-of-options separator are positional, not mode flags.
    try std.testing.expectEqual(
        TransportMode.stdio,
        detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--", "--mcp-http", "--probe" }),
    );
    // Trailing value flag with missing argument does not overrun argv.
    try std.testing.expectEqual(
        TransportMode.stdio,
        detectTransportMode(&.{ "ra8-dap-ereader-mcp", "--token" }),
    );
}

test "formatProbeJson emits valid escaped RFC 8259 JSON and handles empty registry or null panel" {
    const gpa = std.testing.allocator;

    // Missing ereader registration fails closed with error.UnknownPart.
    const empty_reg = ra8.board.BoardRegistry.init();
    try std.testing.expectError(error.UnknownPart, formatProbeJson(gpa, &empty_reg, "probe"));

    // Valid ereader registration serializes and round-trips cleanly via std.json.
    const reg = try buildRegistry();
    const json_line = try formatProbeJson(gpa, &reg, "probe\"quoted\\");
    defer gpa.free(json_line);
    try std.testing.expect(json_line.len > 0 and json_line[json_line.len - 1] == '\n');

    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_line, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("probe\"quoted\\", (root.get("mode") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqual(@as(i64, 1), (root.get("registered") orelse return error.TestUnexpectedResult).integer);
    try std.testing.expectEqualStrings("ereader", (root.get("part") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("ra8p1", (root.get("base_mcu") orelse return error.TestUnexpectedResult).string);
    const panel = (root.get("panel") orelse return error.TestUnexpectedResult).object;
    try std.testing.expectEqual(@as(i64, 1072), (panel.get("width") orelse return error.TestUnexpectedResult).integer);
    try std.testing.expectEqual(@as(i64, 1448), (panel.get("height") orelse return error.TestUnexpectedResult).integer);
    try std.testing.expectEqual(@as(i64, 16), (panel.get("gray_levels") orelse return error.TestUnexpectedResult).integer);

    // Null panel_dims emits `"panel":null` cleanly without panicking.
    var headless_reg = ra8.board.BoardRegistry.init();
    var headless_part = (reg.find(board_part_name) orelse return error.TestUnexpectedResult).*;
    headless_part.panel_dims = null;
    try headless_reg.register(&headless_part);
    const headless_json = try formatProbeJson(gpa, &headless_reg, "probe");
    defer gpa.free(headless_json);
    var parsed_headless = try std.json.parseFromSlice(std.json.Value, gpa, headless_json, .{});
    defer parsed_headless.deinit();
    try std.testing.expect((parsed_headless.value.object.get("panel") orelse return error.TestUnexpectedResult) == .null);
}

test "invokeRegistryRunner bridges both 4-arg void and 5-arg u8 runners and propagates errors" {
    const reg = try buildRegistry();
    const empty_env: std.process.Environ.Map = .init(std.testing.allocator);

    const Runners = struct {
        fn run4(_: std.mem.Allocator, _: std.Io, _: []const []const u8, r: *const ra8.board.BoardRegistry) !void {
            if (!r.contains("ereader")) return error.UnexpectedMissing;
        }
        fn run5Code(
            _: std.mem.Allocator,
            _: std.Io,
            _: *const std.process.Environ.Map,
            _: []const []const u8,
            _: *const ra8.board.BoardRegistry,
        ) !u8 {
            return 42;
        }
        fn run4Fail(_: std.mem.Allocator, _: std.Io, _: []const []const u8, _: *const ra8.board.BoardRegistry) !void {
            return error.RunnerBoom;
        }
    };

    try std.testing.expectEqual(
        @as(u8, 0),
        try invokeRegistryRunner(Runners.run4, std.testing.allocator, std.testing.io, &empty_env, &.{"bin"}, &reg),
    );
    try std.testing.expectEqual(
        @as(u8, 42),
        try invokeRegistryRunner(Runners.run5Code, std.testing.allocator, std.testing.io, &empty_env, &.{"bin"}, &reg),
    );
    try std.testing.expectError(
        error.RunnerBoom,
        invokeRegistryRunner(Runners.run4Fail, std.testing.allocator, std.testing.io, &empty_env, &.{"bin"}, &reg),
    );
}

test "parseCliAssets and formatProbeJsonWithPartsDir validate parts/manifest.toml" {
    const assets = parseCliAssets(&.{
        "ra8-dap-ereader-mcp",
        "--probe",
        "--parts-dir",
        "parts",
        "--sd-image",
        "sd.img",
        "--sd-writable",
        "--sd-new",
        "fat32:BOOKS",
        "--cam-image",
        "scene.pgm",
    });
    try std.testing.expectEqualStrings("parts", assets.parts_dir.?);
    try std.testing.expectEqualStrings("sd.img", assets.sd_image.?);
    try std.testing.expect(assets.sd_writable);
    try std.testing.expectEqualStrings("fat32:BOOKS", assets.sd_new.?);
    try std.testing.expectEqualStrings("scene.pgm", assets.cam_image.?);

    const reg = try buildRegistry();
    const json_line = try formatProbeJsonWithPartsDir(std.testing.allocator, std.testing.io, &reg, "probe", "parts");
    defer std.testing.allocator.free(json_line);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json_line, .{});
    defer parsed.deinit();
    const pm = (parsed.value.object.get("parts_manifest") orelse return error.TestUnexpectedResult).object;
    try std.testing.expectEqualStrings("ra8-dap-ereader", (pm.get("board_name") orelse return error.TestUnexpectedResult).string);
    try std.testing.expectEqualStrings("ra8p1", (pm.get("base_mcu") orelse return error.TestUnexpectedResult).string);
    try std.testing.expect((pm.get("parts_count") orelse return error.TestUnexpectedResult).integer >= 20);
}

test {
    _ = mcp_server;
}

test "WebSessionAdapter.mapErr maps exact web_session and board_controls errors to HTTP errors" {
    try std.testing.expectEqual(web_server.SessionError.InvalidPath, WebSessionAdapter.mapErr(web_session.SessionError.InvalidSdPath));
    try std.testing.expectEqual(web_server.SessionError.NotReady, WebSessionAdapter.mapErr(web_session.SessionError.NoSession));
    try std.testing.expectEqual(web_server.SessionError.NotReady, WebSessionAdapter.mapErr(web_session.SessionError.NoBoardState));
    try std.testing.expectEqual(web_server.SessionError.NotReady, WebSessionAdapter.mapErr(web_session.SessionError.TouchInjectFailed));
    try std.testing.expectEqual(web_server.SessionError.InvalidArgument, WebSessionAdapter.mapErr(web_session.SessionError.InvalidTouchCoords));
    try std.testing.expectEqual(web_server.SessionError.InvalidArgument, WebSessionAdapter.mapErr(error.InvalidArg));
    try std.testing.expectEqual(web_server.SessionError.InvalidArgument, WebSessionAdapter.mapErr(error.UnknownCommand));
    try std.testing.expectEqual(web_server.SessionError.InvalidArgument, WebSessionAdapter.mapErr(error.InvalidFat32Image));
    try std.testing.expectEqual(web_server.SessionError.TooLarge, WebSessionAdapter.mapErr(web_session.SessionError.ElfTooLarge));
    try std.testing.expectEqual(web_server.SessionError.TooLarge, WebSessionAdapter.mapErr(web_session.SessionError.SdFileTooLarge));
    try std.testing.expectEqual(web_server.SessionError.NoSpaceLeft, WebSessionAdapter.mapErr(error.NoSpaceLeft));
    try std.testing.expectEqual(web_server.SessionError.NoSpaceLeft, WebSessionAdapter.mapErr(error.DiskFull));
    try std.testing.expectEqual(web_server.SessionError.InvalidArgument, WebSessionAdapter.mapErr(error.InvalidPgm));
    try std.testing.expectEqual(web_server.SessionError.InvalidElf, WebSessionAdapter.mapErr(web_session.SessionError.InvalidElfMagic));
    try std.testing.expectEqual(web_server.SessionError.InvalidElf, WebSessionAdapter.mapErr(web_session.SessionError.InvalidElfImage));
    try std.testing.expectEqual(web_server.SessionError.InvalidElf, WebSessionAdapter.mapErr(error.NoLoadableSegment));
    try std.testing.expectEqual(web_server.SessionError.OutOfMemory, WebSessionAdapter.mapErr(error.OutOfMemory));
    try std.testing.expectEqual(web_server.SessionError.InternalError, WebSessionAdapter.mapErr(error.Unexpected));

    const empty_env: std.process.Environ.Map = .init(std.testing.allocator);
    const wopts = try parseWebCliOptions(&.{
        "ra8-dap-ereader-mcp",
        "--web",
        "--sd-image",
        "sd.img",
        "--sd-new",
        "fat32:BOOKS",
        "--cam-image",
        "scene.pgm",
    }, &empty_env);
    try std.testing.expectEqualStrings("sd.img", wopts.sd_image.?);
    try std.testing.expectEqualStrings("fat32:BOOKS", wopts.sd_new.?);
    try std.testing.expectEqualStrings("scene.pgm", wopts.cam_image.?);
}
