//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-dependency HTTP/1.1 server for the RA8 Virtual Handheld Web UI.
//!
//! Exposes a standalone `SessionHandle` vtable interface so the HTTP layer can
//! be compiled, unit-tested, and loopback-E2E-tested independently before being
//! wired to the live dual-core `WebSession` and embedded `web_ui.html`.
const std = @import("std");
const web_http = @import("web_http.zig");

pub const default_bind = "127.0.0.1";
pub const default_port: u16 = 8080;

pub const panel_width = web_http.panel_width;
pub const panel_height = web_http.panel_height;

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const max_cam_image_bytes: usize = 8 * 1024 * 1024;
pub const max_sd_bytes: u64 = 32 * 1024 * 1024;
pub const sd_stream_chunk_bytes: usize = 64 * 1024;
pub const max_json_body_bytes: usize = 64 * 1024;
pub const max_header_bytes = web_http.max_header_bytes;
pub const max_headers = web_http.max_headers;
pub const max_audio_samples: usize = 32 * 1024;

pub const elf_magic = "\x7fELF";
pub const auth_cookie_name = web_http.auth_cookie_name;
pub const csp_header_value =
    "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; " ++
    "img-src 'self' data: blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'";

pub const ElfSlot = web_http.ElfSlot;
pub const TouchAction = web_http.TouchAction;
pub const TouchRequest = web_http.TouchRequest;
pub const EventState = web_http.EventState;
pub const SessionError = web_http.SessionError;

pub const constantTimeEql = web_http.constantTimeEql;
pub const urlDecode = web_http.urlDecode;
pub const parseQueryParam = web_http.parseQueryParam;
pub const validateSdRelPath = web_http.validateSdRelPath;

pub const FrameResult = struct {
    png: ?[]u8 = null,
    refresh_count: u64 = 0,
    width: u16 = panel_width,
    height: u16 = panel_height,
    frontlight_cool: u16 = 0,
    frontlight_warm: u16 = 0,
};

pub const AudioChunk = struct { sample_count: usize = 0, sample_rate_hz: u32 = 48_000, next_seq: u64 = 0 };

pub const StreamReadError = error{ TruncatedBody, ReadTimeout, ReadFailed };
pub const StreamReadFn = *const fn (ctx: *anyopaque, buf: []u8) StreamReadError!usize;

pub const SessionVTable = struct {
    statusJson: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) SessionError![]u8,
    framePng: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult,
    touch: *const fn (ctx: *anyopaque, req: TouchRequest) SessionError!void,
    control: *const fn (ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8,
    loadElf: *const fn (ctx: *anyopaque, slot: ElfSlot, name: []const u8, bytes: []const u8, reboot_now: bool) SessionError!void,
    uploadSd: *const fn (ctx: *anyopaque, rel_path: []const u8, bytes: []const u8) SessionError!void,
    uploadSdStream: ?*const fn (ctx: *anyopaque, rel_path: []const u8, content_len: u64, reader_ctx: *anyopaque, read_fn: StreamReadFn) SessionError!void = null,
    maxSdBytes: ?*const fn (ctx: *anyopaque) u64 = null,
    listSdJson: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) SessionError![]u8,
    downloadSd: ?*const fn (ctx: *anyopaque, gpa: std.mem.Allocator, rel_path: []const u8) SessionError![]u8 = null,
    deleteSd: ?*const fn (ctx: *anyopaque, rel_path: []const u8) SessionError!void = null,
    uploadCameraImage: ?*const fn (ctx: *anyopaque, bytes: []const u8) SessionError!void = null,
    reboot: *const fn (ctx: *anyopaque) SessionError!void,
    setPaused: *const fn (ctx: *anyopaque, paused: bool) SessionError!void,
    readAudio: *const fn (ctx: *anyopaque, since_seq: u64, out_pcm: []i16) SessionError!AudioChunk,
    eventState: *const fn (ctx: *anyopaque) EventState,
};

pub const SessionHandle = struct {
    ctx: *anyopaque,
    vtable: *const SessionVTable,

    pub fn statusJson(self: SessionHandle, gpa: std.mem.Allocator) SessionError![]u8 {
        return self.vtable.statusJson(self.ctx, gpa);
    }
    pub fn framePng(self: SessionHandle, gpa: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult {
        return self.vtable.framePng(self.ctx, gpa, after_gen);
    }
    pub fn touch(self: SessionHandle, req: TouchRequest) SessionError!void {
        return self.vtable.touch(self.ctx, req);
    }
    pub fn control(self: SessionHandle, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8 {
        return self.vtable.control(self.ctx, cmd, arg, out_buf);
    }
    pub fn loadElf(self: SessionHandle, slot: ElfSlot, name: []const u8, bytes: []const u8, reboot_now: bool) SessionError!void {
        return self.vtable.loadElf(self.ctx, slot, name, bytes, reboot_now);
    }
    pub fn uploadSd(self: SessionHandle, rel_path: []const u8, bytes: []const u8) SessionError!void {
        return self.vtable.uploadSd(self.ctx, rel_path, bytes);
    }
    pub fn maxSdBytes(self: SessionHandle) ?u64 {
        return if (self.vtable.maxSdBytes) |f| f(self.ctx) else null;
    }
    pub fn listSdJson(self: SessionHandle, gpa: std.mem.Allocator) SessionError![]u8 {
        return self.vtable.listSdJson(self.ctx, gpa);
    }
    pub fn reboot(self: SessionHandle) SessionError!void {
        return self.vtable.reboot(self.ctx);
    }
    pub fn setPaused(self: SessionHandle, paused: bool) SessionError!void {
        return self.vtable.setPaused(self.ctx, paused);
    }
    pub fn readAudio(self: SessionHandle, since_seq: u64, out_pcm: []i16) SessionError!AudioChunk {
        return self.vtable.readAudio(self.ctx, since_seq, out_pcm);
    }
    pub fn eventState(self: SessionHandle) EventState {
        return self.vtable.eventState(self.ctx);
    }
};

pub const Config = struct {
    bind: []const u8 = default_bind,
    port: u16 = default_port,
    ui_html: []const u8,
    auth_token: ?[]const u8 = null,
    sse_poll_ms: u32 = 50,
    sse_keepalive_ms: u32 = 15_000,
    read_timeout_ms: u32 = 15_000,
    write_timeout_ms: u32 = 5_000,
    max_concurrent_conns: u32 = 32,
    max_sse_conns: u32 = 8,
    max_sd_bytes: u64 = max_sd_bytes,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    config: Config,
    session: SessionHandle,
    listener: std.Io.net.Server,
    bound_addr: std.Io.net.IpAddress,
    stopping: std.atomic.Value(bool) = .init(false),
    active_conns: std.atomic.Value(u32) = .init(0),
    active_sse_conns: std.atomic.Value(u32) = .init(0),
    active_workers: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config, session: SessionHandle) !Server {
        if (config.auth_token) |tok| {
            if (!web_http.isSafeToken(tok)) return error.InvalidAuthToken;
        }
        const bind_addr = try std.Io.net.IpAddress.parse(config.bind, config.port);
        var listener = try bind_addr.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .session = session,
            .listener = listener,
            .bound_addr = listener.socket.address,
        };
    }

    pub fn port(self: *const Server) u16 {
        return self.bound_addr.getPort();
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
    }

    pub fn stop(self: *Server) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        const wake_addr = web_http.wakeupAddress(self.bound_addr);
        if (wake_addr.connect(self.io, .{ .mode = .stream })) |s| s.close(self.io) else |_| {}
    }

    pub fn run(self: *Server) !void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| switch (err) {
                error.ConnectionAborted => continue,
                error.SocketNotListening, error.Canceled => break,
                else => if (self.stopping.load(.acquire)) break else return err,
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            const limit = if (self.config.max_concurrent_conns == 0) 32 else self.config.max_concurrent_conns;
            if (self.active_conns.fetchAdd(1, .acq_rel) >= limit) {
                _ = self.active_conns.fetchSub(1, .acq_rel);
                web_http.sendJson(self.io, stream, 503, "Service Unavailable", "", "{\"error\":\"server busy\"}");
                stream.close(self.io);
                continue;
            }
            _ = self.active_workers.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{}, handleConnThread, .{ self, stream }) catch {
                self.handleConnection(stream);
                _ = self.active_workers.fetchSub(1, .acq_rel);
                continue;
            };
            t.detach();
        }
        while (self.active_workers.load(.acquire) != 0) self.sleepMs(2);
    }

    fn handleConnThread(self: *Server, stream: std.Io.net.Stream) void {
        defer _ = self.active_workers.fetchSub(1, .acq_rel);
        self.handleConnection(stream);
    }

    fn sleepMs(self: *const Server, ms: u32) void {
        const d: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(@as(i64, ms)), .clock = .awake };
        d.sleep(self.io) catch {};
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream) void {
        var holds_general_slot = true;
        defer if (holds_general_slot) {
            _ = self.active_conns.fetchSub(1, .acq_rel);
        };
        defer stream.close(self.io);

        const timeout_ms = if (self.config.read_timeout_ms == 0) 15_000 else self.config.read_timeout_ms;
        const write_timeout_ms = if (self.config.write_timeout_ms == 0) 5_000 else self.config.write_timeout_ms;
        web_http.setSocketTimeouts(stream, timeout_ms +| 1000, write_timeout_ms);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(@as(i64, timeout_ms)));

        var rbuf: [sd_stream_chunk_bytes]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var head_buf: std.ArrayList(u8) = .empty;
        defer head_buf.deinit(self.gpa);

        const guard: web_http.ReadGuard = .{ .io = self.io, .stream = stream, .stopping = &self.stopping, .deadline = deadline };
        const sep = web_http.readHeaderBlock(self.gpa, guard, &sr.interface, &head_buf) catch |err| {
            if (err == error.ReadTimeout) {
                if (!self.stopping.load(.acquire)) web_http.sendErr(self.io, stream, 408, "Request Timeout", "request read timeout");
            } else if (err != error.EmptyConnection) {
                web_http.sendErr(self.io, stream, 400, "Bad Request", if (err == error.HeaderTooLarge) "request headers too large" else "malformed http request");
            }
            return;
        };
        const req = web_http.parseRequestHead(head_buf.items[0..sep]) catch |err| {
            web_http.sendErr(self.io, stream, 400, "Bad Request", switch (err) {
                error.UnsupportedTransferEncoding => "transfer-encoding not supported",
                error.DuplicateContentLength => "duplicate content-length",
                error.InvalidContentLength => "invalid content-length",
                error.TooManyHeaders => "too many headers",
                else => "malformed http request",
            });
            return;
        };
        var ctx: ConnCtx = .{
            .server = self,
            .stream = stream,
            .reader = &sr.interface,
            .req = &req,
            .body_prefix = head_buf.items[sep + 4 ..],
            .read_deadline = deadline,
            .holds_general_slot = &holds_general_slot,
        };
        ctx.dispatch();
    }
};

const ConnCtx = struct {
    server: *Server,
    stream: std.Io.net.Stream,
    reader: *std.Io.Reader,
    req: *const web_http.ParsedRequest,
    body_prefix: []const u8,
    read_deadline: std.Io.Timestamp,
    holds_general_slot: *bool,

    fn io(self: *const ConnCtx) std.Io {
        return self.server.io;
    }
    fn gpa(self: *const ConnCtx) std.mem.Allocator {
        return self.server.gpa;
    }
    fn fail(self: *const ConnCtx, status: u16, reason: []const u8, msg: []const u8) void {
        web_http.sendErr(self.io(), self.stream, status, reason, msg);
    }
    fn fail400(self: *const ConnCtx, msg: []const u8) void {
        web_http.sendErr(self.io(), self.stream, 400, "Bad Request", msg);
    }
    fn failSession(self: *const ConnCtx, err: SessionError) void {
        web_http.sendSessionError(self.io(), self.stream, err);
    }

    fn releaseGeneralSlot(self: *ConnCtx) void {
        if (self.holds_general_slot.*) {
            self.holds_general_slot.* = false;
            _ = self.server.active_conns.fetchSub(1, .acq_rel);
        }
    }

    fn readBodyOrReply(self: *ConnCtx, max_len: usize, require_cl: bool) ?[]u8 {
        return self.readBodyCommon(max_len, require_cl, false);
    }

    fn readBodyIdleOrReply(self: *ConnCtx, max_len: usize, require_cl: bool) ?[]u8 {
        return self.readBodyCommon(max_len, require_cl, true);
    }

    fn readBodyCommon(self: *ConnCtx, max_len: usize, require_cl: bool, per_read_idle: bool) ?[]u8 {
        const guard: web_http.ReadGuard = .{ .io = self.io(), .stream = self.stream, .stopping = &self.server.stopping, .deadline = self.read_deadline };
        const idle_ms = if (self.server.config.read_timeout_ms == 0) 15_000 else self.server.config.read_timeout_ms;
        const res = if (per_read_idle)
            web_http.readExactBodyIdle(self.gpa(), guard, idle_ms, self.reader, self.req, self.body_prefix, max_len, require_cl)
        else
            web_http.readExactBody(self.gpa(), guard, self.reader, self.req, self.body_prefix, max_len, require_cl);
        return res catch |err| {
            if (err == error.ReadTimeout and self.server.stopping.load(.acquire)) return null;
            const st: struct { u16, []const u8, []const u8 } = switch (err) {
                error.PayloadTooLarge => .{ 413, "Payload Too Large", "payload too large" },
                error.MissingContentLength => .{ 400, "Bad Request", "missing content-length" },
                error.TruncatedBody => .{ 400, "Bad Request", "truncated request body" },
                error.ReadTimeout => .{ 408, "Request Timeout", "request body timeout" },
                error.OutOfMemory => .{ 500, "Internal Server Error", "out of memory" },
                error.ReadFailed => .{ 400, "Bad Request", "failed reading body" },
            };
            self.fail(st[0], st[1], st[2]);
            return null;
        };
    }

    fn dispatch(self: *ConnCtx) void {
        if (std.mem.eql(u8, self.req.path, "/api/auth")) {
            if (!std.mem.eql(u8, self.req.method, "POST")) {
                return web_http.sendJson(self.io(), self.stream, 405, "Method Not Allowed", "Allow: POST\r\n", "{\"error\":\"method not allowed\"}");
            }
            return self.serveAuth();
        }
        if (self.server.config.auth_token) |expected| {
            const is_index = std.mem.eql(u8, self.req.method, "GET") and std.mem.eql(u8, self.req.path, "/");
            if (is_index) {
                const qtok = parseQueryParam(self.gpa(), self.req.query, "token") catch return self.fail400("invalid query encoding");
                if (qtok) |tok| {
                    defer self.gpa().free(tok);
                    if (!constantTimeEql(tok, expected)) return web_http.sendLoginHtml(self.io(), self.stream, csp_header_value, true);
                    var hbuf: [768]u8 = undefined;
                    const extra = std.fmt.bufPrint(&hbuf, "Location: /\r\nSet-Cookie: {s}={s}; HttpOnly; SameSite=Lax; Path=/\r\n", .{ auth_cookie_name, expected }) catch return;
                    return web_http.sendRaw(self.io(), self.stream, 302, "Found", extra, null, "");
                }
            }
            if (!web_http.isRequestAuthorized(self.req, expected)) {
                if (is_index) return web_http.sendLoginHtml(self.io(), self.stream, csp_header_value, false);
                return web_http.sendUnauthorized(self.io(), self.stream);
            }
        }

        const matched = web_http.matchRoute(self.req.path) orelse return self.fail(404, "Not Found", "not found");
        if (!matched.allowsMethod(self.req.method)) {
            var abuf: [48]u8 = undefined;
            const allow_hdr = if (matched.alt_method) |alt|
                std.fmt.bufPrint(&abuf, "Allow: {s}, {s}\r\n", .{ matched.method, alt }) catch ""
            else
                std.fmt.bufPrint(&abuf, "Allow: {s}\r\n", .{matched.method}) catch "";
            return web_http.sendJson(self.io(), self.stream, 405, "Method Not Allowed", allow_hdr, "{\"error\":\"method not allowed\"}");
        }

        switch (matched.route) {
            .index => self.serveIndex(),
            .auth => self.serveAuth(),
            .status => self.serveJsonGetter(false),
            .sd_list => self.serveJsonGetter(true),
            .sd_file => if (std.mem.eql(u8, self.req.method, "DELETE")) self.serveSdDelete() else self.serveSdDownload(),
            .frame => self.serveFrame(),
            .events => self.serveEvents(),
            .touch => self.serveTouch(),
            .control => self.serveControl(),
            .elf => self.serveElfUpload(),
            .sd_upload => self.serveSdUpload(),
            .camera_image => self.serveCameraImage(),
            .reboot => self.serveSimpleAction(.reboot),
            .pause => self.serveSimpleAction(.pause),
            .@"resume" => self.serveSimpleAction(.@"resume"),
            .audio => self.serveAudio(),
        }
    }

    fn serveAuth(self: *ConnCtx) void {
        if (!web_http.checkJsonContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected application/json");
        const body = self.readBodyOrReply(max_json_body_bytes, false) orelse return;
        defer self.gpa().free(body);
        const expected = self.server.config.auth_token orelse {
            return web_http.sendJson(self.io(), self.stream, 200, "OK", "", "{\"ok\":true,\"auth_required\":false}");
        };
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa(), body, .{}) catch return self.fail400("invalid json");
        defer parsed.deinit();
        if (parsed.value != .object) return self.fail400("invalid auth payload");
        const tok_val = parsed.value.object.get("token") orelse return self.fail400("missing token");
        if (tok_val != .string) return self.fail400("invalid token");
        if (!constantTimeEql(tok_val.string, expected)) return web_http.sendUnauthorized(self.io(), self.stream);
        var hbuf: [768]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "Set-Cookie: {s}={s}; HttpOnly; SameSite=Lax; Path=/\r\n", .{ auth_cookie_name, expected }) catch return;
        web_http.sendJson(self.io(), self.stream, 200, "OK", extra, "{\"ok\":true}");
    }

    fn serveIndex(self: *const ConnCtx) void {
        var hbuf: [512]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "Content-Security-Policy: {s}\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n", .{csp_header_value}) catch return;
        web_http.sendRaw(self.io(), self.stream, 200, "OK", extra, "text/html; charset=utf-8", self.server.config.ui_html);
    }

    fn serveJsonGetter(self: *const ConnCtx, is_sd_list: bool) void {
        const res = if (is_sd_list) self.server.session.listSdJson(self.gpa()) else self.server.session.statusJson(self.gpa());
        const body = res catch |err| return self.failSession(err);
        defer self.gpa().free(body);
        web_http.sendJson(self.io(), self.stream, 200, "OK", "", body);
    }

    fn serveFrame(self: *const ConnCtx) void {
        const after_gen = web_http.parseOptionalU64Query(self.gpa(), self.req.query, "after") catch return self.fail400("invalid after parameter");
        const res = self.server.session.framePng(self.gpa(), after_gen) catch |err| return self.failSession(err);
        defer if (res.png) |p| self.gpa().free(p);
        var hbuf: [256]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "X-Epd-Refresh: {d}\r\nX-Epd-Width: {d}\r\nX-Epd-Height: {d}\r\nX-Frontlight-Cool: {d}\r\nX-Frontlight-Warm: {d}\r\n", .{ res.refresh_count, res.width, res.height, res.frontlight_cool, res.frontlight_warm }) catch return;
        if (res.png) |png| web_http.sendRaw(self.io(), self.stream, 200, "OK", extra, "image/png", png) else web_http.sendRaw(self.io(), self.stream, 304, "Not Modified", extra, null, "");
    }

    fn serveEvents(self: *ConnCtx) void {
        const sse_limit = if (self.server.config.max_sse_conns == 0) 8 else self.server.config.max_sse_conns;
        if (self.server.active_sse_conns.fetchAdd(1, .acq_rel) >= sse_limit) {
            _ = self.server.active_sse_conns.fetchSub(1, .acq_rel);
            web_http.sendJson(self.io(), self.stream, 503, "Service Unavailable", "", "{\"error\":\"too many event streams\"}");
            return;
        }
        defer _ = self.server.active_sse_conns.fetchSub(1, .acq_rel);
        // Transfer out of general HTTP request pool so SSE clients never starve API requests.
        self.releaseGeneralSlot();

        var wbuf: [2048]u8 = undefined;
        var sw = self.stream.writer(self.io(), &wbuf);
        sw.interface.writeAll(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n" ++
                "Connection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\n",
        ) catch return;

        var last = self.server.session.eventState();
        web_http.writeSseState(&sw.interface, last) catch return;
        sw.interface.flush() catch return;

        const poll_ms = @max(@as(u32, 5), @min(self.server.config.sse_poll_ms, 1000));
        const keepalive_ms = @max(@as(u32, 20), self.server.config.sse_keepalive_ms);
        var last_tx = std.Io.Clock.awake.now(self.io());

        while (!self.server.stopping.load(.acquire)) {
            self.server.sleepMs(poll_ms);
            if (self.server.stopping.load(.acquire)) break;
            if (web_http.isPeerDisconnected(self.stream)) break;
            const cur = self.server.session.eventState();
            if (!cur.eql(last)) {
                last = cur;
                web_http.writeSseState(&sw.interface, cur) catch break;
                sw.interface.flush() catch break;
                last_tx = std.Io.Clock.awake.now(self.io());
            } else {
                const now = std.Io.Clock.awake.now(self.io());
                if (last_tx.durationTo(now).toMilliseconds() >= @as(i64, keepalive_ms)) {
                    sw.interface.writeAll(": keepalive\n\n") catch break;
                    sw.interface.flush() catch break;
                    last_tx = now;
                }
            }
        }
    }

    fn serveTouch(self: *ConnCtx) void {
        if (!web_http.checkJsonContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected application/json");
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        const touch_req = web_http.parseTouchJson(self.gpa(), body) catch return self.fail400("invalid touch payload");
        self.server.session.touch(touch_req) catch |err| return self.failSession(err);
        web_http.sendJson(self.io(), self.stream, 200, "OK", "", "{\"ok\":true}");
    }

    fn serveControl(self: *ConnCtx) void {
        if (!web_http.checkJsonContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected application/json");
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa(), body, .{}) catch return self.fail400("invalid json");
        defer parsed.deinit();

        var arg_fmt_buf: [64]u8 = undefined;
        const ctl = web_http.extractControlArgs(parsed.value, &arg_fmt_buf) catch return self.fail400("invalid control payload");
        var out_buf: [2048]u8 = undefined;
        const result_text = self.server.session.control(ctl.cmd, ctl.arg, &out_buf) catch |err| return self.failSession(err);
        web_http.sendJsonResultString(self.gpa(), self.io(), self.stream, "result", result_text, null);
    }

    fn serveElfUpload(self: *ConnCtx) void {
        if (!web_http.checkBinaryContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected raw binary body");
        const slot = web_http.parseElfSlotQuery(self.gpa(), self.req.query) catch return self.fail400("invalid slot parameter");
        const reboot_now = web_http.parseBoolQuery(self.gpa(), self.req.query, "reboot", true) catch return self.fail400("invalid reboot parameter");
        const name_opt = parseQueryParam(self.gpa(), self.req.query, "name") catch return self.fail400("invalid name encoding");
        defer if (name_opt) |n| self.gpa().free(n);
        const name = name_opt orelse if (slot == .cpu0) "cpu0.elf" else "cpu1.elf";
        if (!web_http.isSafeFileName(name)) return self.fail400("invalid elf name");

        const body = self.readBodyIdleOrReply(max_elf_bytes, true) orelse return;
        defer self.gpa().free(body);
        if (body.len < elf_magic.len or !std.mem.eql(u8, body[0..elf_magic.len], elf_magic)) return self.fail400("invalid ELF magic");
        self.server.session.loadElf(slot, name, body, reboot_now) catch |err| return self.failSession(err);

        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"ok\":true,\"slot\":\"{s}\",\"bytes\":{d},\"rebooted\":{}}}", .{ slot.label(), body.len, reboot_now }) catch "{\"ok\":true}";
        web_http.sendJson(self.io(), self.stream, 200, "OK", "", msg);
    }

    fn serveCameraImage(self: *ConnCtx) void {
        const cam_fn = self.server.session.vtable.uploadCameraImage orelse return self.fail(501, "Not Implemented", "camera image upload unavailable");
        if (!web_http.checkBinaryContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected raw PGM binary body");
        const clear_req = web_http.parseBoolQuery(self.gpa(), self.req.query, "clear", false) catch return self.fail400("invalid clear parameter");
        const body = self.readBodyIdleOrReply(max_cam_image_bytes, !clear_req) orelse return;
        defer self.gpa().free(body);
        const payload: []const u8 = if (clear_req) &.{} else body;
        cam_fn(self.server.session.ctx, payload) catch |err| return self.failSession(err);
        var buf: [160]u8 = undefined;
        const source = if (payload.len == 0) "virtual-optics" else "host-pgm";
        const msg = std.fmt.bufPrint(&buf, "{{\"ok\":true,\"bytes\":{d},\"source\":\"{s}\"}}", .{ payload.len, source }) catch "{\"ok\":true}";
        web_http.sendJson(self.io(), self.stream, 200, "OK", "", msg);
    }

    const BodyStream = struct {
        conn: *ConnCtx,
        prefix_off: usize = 0,
        remaining: u64,
        timeout_ms: u32,
        last_err: ?StreamReadError = null,

        fn readChunk(raw: *anyopaque, dst: []u8) StreamReadError!usize {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.remaining == 0 or dst.len == 0) return 0;
            const want: usize = @intCast(@min(@as(u64, dst.len), self.remaining));
            if (self.prefix_off < self.conn.body_prefix.len) {
                const take = @min(self.conn.body_prefix.len - self.prefix_off, want);
                @memcpy(dst[0..take], self.conn.body_prefix[self.prefix_off .. self.prefix_off + take]);
                self.prefix_off += take;
                self.remaining -= take;
                return take;
            }
            if (self.conn.reader.bufferedLen() == 0) {
                const deadline = std.Io.Clock.awake.now(self.conn.io()).addDuration(.fromMilliseconds(@as(i64, self.timeout_ms)));
                web_http.waitReadable(.{ .io = self.conn.io(), .stream = self.conn.stream, .stopping = &self.conn.server.stopping, .deadline = deadline }) catch |err| {
                    const se: StreamReadError = if (err == error.ReadTimeout) error.ReadTimeout else error.ReadFailed;
                    self.last_err = se;
                    return se;
                };
            }
            const chunk = self.conn.reader.peekGreedy(1) catch |err| {
                const se: StreamReadError = if (err == error.EndOfStream) error.TruncatedBody else error.ReadFailed;
                self.last_err = se;
                return se;
            };
            const take = @min(chunk.len, want);
            @memcpy(dst[0..take], chunk[0..take]);
            self.conn.reader.toss(take);
            self.remaining -= take;
            return take;
        }
    };

    fn serveSdUpload(self: *ConnCtx) void {
        if (!web_http.checkBinaryContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected raw binary body");
        const rel_path = (parseQueryParam(self.gpa(), self.req.query, "path") catch return self.fail400("invalid path encoding")) orelse return self.fail400("missing path parameter");
        defer self.gpa().free(rel_path);
        if (!validateSdRelPath(rel_path)) return self.fail400("invalid sd path");

        const content_len = self.req.content_length orelse return self.fail400("missing content-length");
        const limit = self.server.session.maxSdBytes() orelse self.server.config.max_sd_bytes;
        if (content_len > limit) return self.fail(413, "Payload Too Large", "payload too large");

        if (self.server.session.vtable.uploadSdStream) |stream_fn| {
            var bs: BodyStream = .{
                .conn = self,
                .remaining = content_len,
                .timeout_ms = if (self.server.config.read_timeout_ms == 0) 15_000 else self.server.config.read_timeout_ms,
            };
            stream_fn(self.server.session.ctx, rel_path, content_len, &bs, BodyStream.readChunk) catch |err| {
                if (bs.last_err) |se| {
                    if (se == error.ReadTimeout and self.server.stopping.load(.acquire)) return;
                    return switch (se) {
                        error.ReadTimeout => self.fail(408, "Request Timeout", "request body timeout"),
                        error.TruncatedBody => self.fail400("truncated request body"),
                        error.ReadFailed => self.fail400("failed reading body"),
                    };
                }
                return self.failSession(err);
            };
            if (bs.remaining != 0) return self.fail400("truncated request body");
            return web_http.sendJsonResultString(self.gpa(), self.io(), self.stream, "path", rel_path, content_len);
        }

        const body = self.readBodyOrReply(@intCast(@min(limit, std.math.maxInt(usize))), true) orelse return;
        defer self.gpa().free(body);
        self.server.session.uploadSd(rel_path, body) catch |err| return self.failSession(err);
        web_http.sendJsonResultString(self.gpa(), self.io(), self.stream, "path", rel_path, body.len);
    }

    fn serveSdDownload(self: *const ConnCtx) void {
        const dl_fn = self.server.session.vtable.downloadSd orelse return self.fail(501, "Not Implemented", "sd download unavailable");
        const rel_path = (parseQueryParam(self.gpa(), self.req.query, "path") catch return self.fail400("invalid path encoding")) orelse return self.fail400("missing path parameter");
        defer self.gpa().free(rel_path);
        if (!validateSdRelPath(rel_path)) return self.fail400("invalid sd path");
        const bytes = dl_fn(self.server.session.ctx, self.gpa(), rel_path) catch |err| return self.failSession(err);
        defer self.gpa().free(bytes);

        const base_idx = if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |i| i + 1 else 0;
        var safe_name: [128]u8 = undefined;
        var sn_len: usize = 0;
        for (rel_path[base_idx..]) |c| {
            if (sn_len >= safe_name.len) break;
            if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '.' or c == '-' or c == '_') {
                safe_name[sn_len] = c;
            } else {
                safe_name[sn_len] = '_';
            }
            sn_len += 1;
        }
        const fname = if (sn_len > 0) safe_name[0..sn_len] else "download.bin";
        var hbuf: [320]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "X-Content-Type-Options: nosniff\r\nContent-Disposition: attachment; filename=\"{s}\"\r\n", .{fname}) catch "X-Content-Type-Options: nosniff\r\n";
        web_http.sendRaw(self.io(), self.stream, 200, "OK", extra, "application/octet-stream", bytes);
    }

    fn serveSdDelete(self: *const ConnCtx) void {
        const del_fn = self.server.session.vtable.deleteSd orelse return self.fail(501, "Not Implemented", "sd delete unavailable");
        const rel_path = (parseQueryParam(self.gpa(), self.req.query, "path") catch return self.fail400("invalid path encoding")) orelse return self.fail400("missing path parameter");
        defer self.gpa().free(rel_path);
        if (!validateSdRelPath(rel_path)) return self.fail400("invalid sd path");
        del_fn(self.server.session.ctx, rel_path) catch |err| return self.failSession(err);
        web_http.sendJsonResultString(self.gpa(), self.io(), self.stream, "deleted", rel_path, null);
    }

    const SimpleAction = enum { reboot, pause, @"resume" };

    fn serveSimpleAction(self: *ConnCtx, action: SimpleAction) void {
        const body = self.readBodyOrReply(max_json_body_bytes, false) orelse return;
        defer self.gpa().free(body);
        const res = switch (action) {
            .reboot => self.server.session.reboot(),
            .pause => self.server.session.setPaused(true),
            .@"resume" => self.server.session.setPaused(false),
        };
        res catch |err| return self.failSession(err);
        web_http.sendJson(self.io(), self.stream, 200, "OK", "", switch (action) {
            .reboot => "{\"ok\":true}",
            .pause => "{\"ok\":true,\"paused\":true}",
            .@"resume" => "{\"ok\":true,\"paused\":false}",
        });
    }

    fn serveAudio(self: *const ConnCtx) void {
        const since_seq = (web_http.parseOptionalU64Query(self.gpa(), self.req.query, "since") catch return self.fail400("invalid since parameter")) orelse 0;
        const pcm = self.gpa().alloc(i16, max_audio_samples) catch return self.fail(500, "Internal Server Error", "oom");
        defer self.gpa().free(pcm);

        const chunk = self.server.session.readAudio(since_seq, pcm) catch |err| return self.failSession(err);
        const count = @min(chunk.sample_count, pcm.len);
        const raw = self.gpa().alloc(u8, count * 2) catch return self.fail(500, "Internal Server Error", "oom");
        defer self.gpa().free(raw);
        for (pcm[0..count], 0..) |sample, idx| std.mem.writeInt(i16, raw[idx * 2 ..][0..2], sample, .little);

        var hbuf: [128]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "X-Audio-Seq: {d}\r\nX-Audio-Rate: {d}\r\n", .{ chunk.next_seq, chunk.sample_rate_hz }) catch return;
        web_http.sendRaw(self.io(), self.stream, 200, "OK", extra, "application/octet-stream", raw);
    }
};

pub fn serve(gpa: std.mem.Allocator, io: std.Io, config: Config, session: SessionHandle) !void {
    var server = try Server.init(gpa, io, config, session);
    defer server.deinit();
    try server.run();
}

test "web_server enforces dedicated SSE cap without starving API slots and shuts down cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const StubSession = struct {
        fn handle(self: *@This()) SessionHandle {
            return .{ .ctx = self, .vtable = &vtable };
        }
        fn statusJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"ok\":true}") catch return error.OutOfMemory;
        }
        fn framePng(_: *anyopaque, _: std.mem.Allocator, _: ?u64) SessionError!FrameResult {
            return .{};
        }
        fn touch(_: *anyopaque, _: TouchRequest) SessionError!void {}
        fn control(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) SessionError![]const u8 {
            return "ok";
        }
        fn loadElf(_: *anyopaque, _: ElfSlot, _: []const u8, _: []const u8, _: bool) SessionError!void {}
        fn uploadSd(_: *anyopaque, _: []const u8, _: []const u8) SessionError!void {}
        fn listSdJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"files\":[]}") catch return error.OutOfMemory;
        }
        fn reboot(_: *anyopaque) SessionError!void {}
        fn setPaused(_: *anyopaque, _: bool) SessionError!void {}
        fn readAudio(_: *anyopaque, _: u64, _: []i16) SessionError!AudioChunk {
            return .{};
        }
        fn eventState(_: *anyopaque) EventState {
            return .{ .refresh_count = 1 };
        }
        const vtable: SessionVTable = .{
            .statusJson = statusJson,
            .framePng = framePng,
            .touch = touch,
            .control = control,
            .loadElf = loadElf,
            .uploadSd = uploadSd,
            .listSdJson = listSdJson,
            .reboot = reboot,
            .setPaused = setPaused,
            .readAudio = readAudio,
            .eventState = eventState,
        };
    };

    var stub: StubSession = .{};
    var server = try Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = "<html></html>",
        .sse_poll_ms = 10,
        .sse_keepalive_ms = 40,
        .read_timeout_ms = 2_000,
        .write_timeout_ms = 500,
        .max_concurrent_conns = 2,
        .max_sse_conns = 2,
    }, stub.handle());
    defer server.deinit();

    const RunFn = struct {
        fn run(s: *Server) void {
            s.run() catch {};
        }
    };
    const srv_thread = try std.Thread.spawn(.{}, RunFn.run, .{&server});

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.port());

    // Open 2 SSE streams (reaching both max_sse_conns=2 and max_concurrent_conns=2).
    const sse1 = try addr.connect(io, .{ .mode = .stream });
    defer sse1.close(io);
    const sse2 = try addr.connect(io, .{ .mode = .stream });
    defer sse2.close(io);

    const sse_req = "GET /api/events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    for ([_]std.Io.net.Stream{ sse1, sse2 }) |s| {
        var wbuf: [256]u8 = undefined;
        var sw = s.writer(io, &wbuf);
        try sw.interface.writeAll(sse_req);
        try sw.interface.flush();

        var rbuf: [512]u8 = undefined;
        var sr = s.reader(io, &rbuf);
        const chunk = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "200 OK") != null);
        sr.interface.toss(chunk.len);
    }

    // 3rd SSE stream must be rejected with 503 without blocking.
    {
        const sse3 = try addr.connect(io, .{ .mode = .stream });
        defer sse3.close(io);
        var wbuf: [256]u8 = undefined;
        var sw = sse3.writer(io, &wbuf);
        try sw.interface.writeAll(sse_req);
        try sw.interface.flush();

        var rbuf: [512]u8 = undefined;
        var sr = sse3.reader(io, &rbuf);
        const chunk = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "503 Service Unavailable") != null);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "too many event streams") != null);
    }

    // Normal API request must still succeed (200 OK) while both SSE slots are held.
    {
        const api = try addr.connect(io, .{ .mode = .stream });
        defer api.close(io);
        var wbuf: [256]u8 = undefined;
        var sw = api.writer(io, &wbuf);
        try sw.interface.writeAll("GET /api/status HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        try sw.interface.flush();

        var rbuf: [512]u8 = undefined;
        var sr = api.reader(io, &rbuf);
        const chunk = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "200 OK") != null);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "\"ok\":true") != null);
    }

    // Graceful shutdown must drain active SSE threads promptly without hanging.
    server.stop();
    srv_thread.join();
    try std.testing.expectEqual(@as(u32, 0), server.active_workers.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), server.active_sse_conns.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), server.active_conns.load(.acquire));
}

test "web_server bounds stalled clients with read timeout and unblocks stop promptly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const Stub = struct {
        fn statusJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"ok\":true}");
        }
        fn framePng(_: *anyopaque, _: std.mem.Allocator, _: ?u64) SessionError!FrameResult {
            return .{};
        }
        fn touch(_: *anyopaque, _: TouchRequest) SessionError!void {}
        fn control(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) SessionError![]const u8 {
            return "ok";
        }
        fn loadElf(_: *anyopaque, _: ElfSlot, _: []const u8, _: []const u8, _: bool) SessionError!void {}
        fn uploadSd(_: *anyopaque, _: []const u8, _: []const u8) SessionError!void {}
        fn listSdJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"files\":[]}");
        }
        fn reboot(_: *anyopaque) SessionError!void {}
        fn setPaused(_: *anyopaque, _: bool) SessionError!void {}
        fn readAudio(_: *anyopaque, _: u64, _: []i16) SessionError!AudioChunk {
            return .{};
        }
        fn eventState(_: *anyopaque) EventState {
            return .{};
        }
        const vtable: SessionVTable = .{
            .statusJson = statusJson,
            .framePng = framePng,
            .touch = touch,
            .control = control,
            .loadElf = loadElf,
            .uploadSd = uploadSd,
            .listSdJson = listSdJson,
            .reboot = reboot,
            .setPaused = setPaused,
            .readAudio = readAudio,
            .eventState = eventState,
        };
    };

    var dummy: u8 = 0;
    const handle: SessionHandle = .{ .ctx = @ptrCast(&dummy), .vtable = &Stub.vtable };
    var server = try Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = "<html></html>",
        .read_timeout_ms = 120,
        .max_concurrent_conns = 2,
    }, handle);
    defer server.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.run() catch {};
        }
    }.run, .{&server});

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(server.port()) };
    // Stalled client opens TCP socket and never sends HTTP headers.
    const stalled = try addr.connect(io, .{ .mode = .stream });
    defer stalled.close(io);

    var rbuf: [512]u8 = undefined;
    var sr = stalled.reader(io, &rbuf);
    const resp = sr.interface.peekGreedy(1) catch "";
    try std.testing.expect(std.mem.indexOf(u8, resp, "408 Request Timeout") != null);

    // Wait briefly for server connection counter to drop back to 0.
    var polls: usize = 0;
    while (server.active_conns.load(.acquire) != 0 and polls < 50) : (polls += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 0), server.active_conns.load(.acquire));

    server.stop();
    srv_thread.join();

    // Also verify stop() unblocks a stalled client promptly even with a long read_timeout_ms.
    var server2 = try Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = "<html></html>",
        .read_timeout_ms = 10_000,
        .max_concurrent_conns = 2,
    }, handle);
    defer server2.deinit();

    const srv2_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.run() catch {};
        }
    }.run, .{&server2});

    const addr2: std.Io.net.IpAddress = .{ .ip4 = .loopback(server2.port()) };
    const stalled2 = try addr2.connect(io, .{ .mode = .stream });
    defer stalled2.close(io);
    io.sleep(.fromMilliseconds(30), .awake) catch {};

    const t0 = std.Io.Clock.awake.now(io);
    server2.stop();
    srv2_thread.join();
    const elapsed_ms = t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(elapsed_ms < 2000);
}

test "web_server releases SSE slots promptly on peer disconnect and maps NoSpaceLeft to HTTP 507" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const Stub = struct {
        fn statusJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"ok\":true}");
        }
        fn framePng(_: *anyopaque, _: std.mem.Allocator, _: ?u64) SessionError!FrameResult {
            return .{};
        }
        fn touch(_: *anyopaque, _: TouchRequest) SessionError!void {}
        fn control(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) SessionError![]const u8 {
            return "ok";
        }
        fn loadElf(_: *anyopaque, _: ElfSlot, _: []const u8, _: []const u8, _: bool) SessionError!void {}
        fn uploadSd(_: *anyopaque, _: []const u8, _: []const u8) SessionError!void {
            return error.NoSpaceLeft;
        }
        fn listSdJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"files\":[]}");
        }
        fn reboot(_: *anyopaque) SessionError!void {}
        fn setPaused(_: *anyopaque, _: bool) SessionError!void {}
        fn readAudio(_: *anyopaque, _: u64, _: []i16) SessionError!AudioChunk {
            return .{};
        }
        fn eventState(_: *anyopaque) EventState {
            return .{};
        }
        const vtable: SessionVTable = .{
            .statusJson = statusJson,
            .framePng = framePng,
            .touch = touch,
            .control = control,
            .loadElf = loadElf,
            .uploadSd = uploadSd,
            .listSdJson = listSdJson,
            .reboot = reboot,
            .setPaused = setPaused,
            .readAudio = readAudio,
            .eventState = eventState,
        };
        fn handle(self: *@This()) SessionHandle {
            return .{ .ctx = self, .vtable = &vtable };
        }
    };

    var stub: Stub = .{};
    var server = try Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = "<html></html>",
        .sse_poll_ms = 10,
        .sse_keepalive_ms = 60_000,
        .max_sse_conns = 2,
    }, stub.handle());
    defer server.deinit();

    const RunFn = struct {
        fn run(s: *Server) void {
            s.run() catch {};
        }
    };
    const srv_thread = try std.Thread.spawn(.{}, RunFn.run, .{&server});
    defer {
        server.stop();
        srv_thread.join();
    }

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", server.port());

    // 1. Upload hitting NoSpaceLeft returns HTTP 507 Insufficient Storage (never 500).
    {
        const s = try addr.connect(io, .{ .mode = .stream });
        defer s.close(io);
        var wbuf: [256]u8 = undefined;
        var sw = s.writer(io, &wbuf);
        try sw.interface.writeAll(
            "POST /api/sd/upload?path=BOOKS/full.epub HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 4\r\n\r\ndata",
        );
        try sw.interface.flush();
        var rbuf: [512]u8 = undefined;
        var sr = s.reader(io, &rbuf);
        const chunk = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "507 Insufficient Storage") != null);
    }

    // 2. Simulating 5 rapid browser refreshes with max_sse_conns=2 & 60s keepalive must NOT exhaust slots!
    const sse_req = "GET /api/events HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n";
    for (0..5) |_| {
        const s = try addr.connect(io, .{ .mode = .stream });
        var wbuf: [256]u8 = undefined;
        var sw = s.writer(io, &wbuf);
        try sw.interface.writeAll(sse_req);
        try sw.interface.flush();
        var rbuf: [512]u8 = undefined;
        var sr = s.reader(io, &rbuf);
        const chunk = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, chunk, "200 OK") != null);
        s.close(io);
        var tries: usize = 0;
        while (server.active_sse_conns.load(.acquire) > 0 and tries < 80) : (tries += 1) {
            server.sleepMs(10);
        }
        try std.testing.expectEqual(@as(u32, 0), server.active_sse_conns.load(.acquire));
    }
}
