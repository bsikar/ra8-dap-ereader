//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-dependency HTTP/1.1 server for the RA8 Virtual Handheld Web UI.
//!
//! Exposes a standalone `SessionHandle` vtable interface so the HTTP layer can
//! be compiled, unit-tested, and loopback-E2E-tested independently before being
//! wired to the live dual-core `WebSession` and embedded `web_ui.html`.
const std = @import("std");
const builtin = @import("builtin");

pub const default_bind = "127.0.0.1";
pub const default_port: u16 = 8080;

pub const panel_width: u16 = 1072;
pub const panel_height: u16 = 1448;

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const max_sd_bytes: u64 = 32 * 1024 * 1024;
pub const sd_stream_chunk_bytes: usize = 64 * 1024;
pub const max_json_body_bytes: usize = 64 * 1024;
pub const max_header_bytes: usize = 16 * 1024;
pub const max_headers: usize = 64;
pub const max_audio_samples: usize = 32 * 1024;

pub const elf_magic = "\x7fELF";
pub const auth_cookie_name = "ra8_web_token";
pub const csp_header_value =
    "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; " ++
    "img-src 'self' data: blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'";

pub const ElfSlot = enum {
    cpu0,
    cpu1,
    pub fn label(self: ElfSlot) []const u8 {
        return @tagName(self);
    }
};

pub const TouchAction = enum { down, move, up, tap };
pub const TouchRequest = struct { action: TouchAction, x: u16, y: u16, ms: u32 = 80 };

pub const FrameResult = struct {
    png: ?[]u8 = null,
    refresh_count: u64 = 0,
    width: u16 = panel_width,
    height: u16 = panel_height,
    frontlight_cool: u16 = 0,
    frontlight_warm: u16 = 0,
};

pub const AudioChunk = struct { sample_count: usize = 0, sample_rate_hz: u32 = 48_000, next_seq: u64 = 0 };

pub const EventState = struct {
    refresh_count: u64 = 0,
    audio_seq: u64 = 0,
    paused: bool = false,
    frontlight_cool: u16 = 0,
    frontlight_warm: u16 = 0,
    fault_count: u32 = 0,

    pub fn eql(a: EventState, b: EventState) bool {
        return std.meta.eql(a, b);
    }
};

pub const SessionError = error{ InvalidArgument, InvalidElf, InvalidPath, TooLarge, NotReady, OutOfMemory, InternalError };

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
    max_concurrent_conns: u32 = 32,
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

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config, session: SessionHandle) !Server {
        if (config.auth_token) |tok| {
            if (!isSafeToken(tok)) return error.InvalidAuthToken;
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
        const wake_addr = wakeupAddress(self.bound_addr);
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
                sendJson(self.io, stream, 503, "Service Unavailable", "", "{\"error\":\"server busy\"}");
                stream.close(self.io);
                continue;
            }
            const t = std.Thread.spawn(.{}, handleConnThread, .{ self, stream }) catch {
                self.handleConnection(stream);
                _ = self.active_conns.fetchSub(1, .acq_rel);
                continue;
            };
            t.detach();
        }
        while (self.active_conns.load(.acquire) != 0) self.sleepMs(2);
    }

    fn handleConnThread(self: *Server, stream: std.Io.net.Stream) void {
        defer _ = self.active_conns.fetchSub(1, .acq_rel);
        self.handleConnection(stream);
    }

    fn sleepMs(self: *const Server, ms: u32) void {
        const d: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(@as(i64, ms)), .clock = .awake };
        d.sleep(self.io) catch {};
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);

        const timeout_ms = if (self.config.read_timeout_ms == 0) 15_000 else self.config.read_timeout_ms;
        setSocketReadTimeout(stream, timeout_ms +| 1000);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(@as(i64, timeout_ms)));

        var rbuf: [sd_stream_chunk_bytes]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var head_buf: std.ArrayList(u8) = .empty;
        defer head_buf.deinit(self.gpa);

        const guard: ReadGuard = .{ .io = self.io, .stream = stream, .stopping = &self.stopping, .deadline = deadline };
        const sep = readHeaderBlock(self.gpa, guard, &sr.interface, &head_buf) catch |err| {
            if (err == error.ReadTimeout) {
                if (!self.stopping.load(.acquire)) sendErr(self.io, stream, 408, "Request Timeout", "request read timeout");
            } else if (err != error.EmptyConnection) {
                sendErr(self.io, stream, 400, "Bad Request", if (err == error.HeaderTooLarge) "request headers too large" else "malformed http request");
            }
            return;
        };
        const req = parseRequestHead(head_buf.items[0..sep]) catch |err| {
            sendErr(self.io, stream, 400, "Bad Request", switch (err) {
                error.UnsupportedTransferEncoding => "transfer-encoding not supported",
                error.DuplicateContentLength => "duplicate content-length",
                error.InvalidContentLength => "invalid content-length",
                error.TooManyHeaders => "too many headers",
                else => "malformed http request",
            });
            return;
        };
        var ctx: ConnCtx = .{ .server = self, .stream = stream, .reader = &sr.interface, .req = &req, .body_prefix = head_buf.items[sep + 4 ..], .read_deadline = deadline };
        ctx.dispatch();
    }
};

const ConnCtx = struct {
    server: *Server,
    stream: std.Io.net.Stream,
    reader: *std.Io.Reader,
    req: *const ParsedRequest,
    body_prefix: []const u8,
    read_deadline: std.Io.Timestamp,

    fn io(self: *const ConnCtx) std.Io {
        return self.server.io;
    }
    fn gpa(self: *const ConnCtx) std.mem.Allocator {
        return self.server.gpa;
    }
    fn fail(self: *const ConnCtx, status: u16, reason: []const u8, msg: []const u8) void {
        sendErr(self.io(), self.stream, status, reason, msg);
    }
    fn fail400(self: *const ConnCtx, msg: []const u8) void {
        sendErr(self.io(), self.stream, 400, "Bad Request", msg);
    }
    fn failSession(self: *const ConnCtx, err: SessionError) void {
        sendSessionError(self.io(), self.stream, err);
    }

    fn readBodyOrReply(self: *ConnCtx, max_len: usize, require_cl: bool) ?[]u8 {
        const guard: ReadGuard = .{ .io = self.io(), .stream = self.stream, .stopping = &self.server.stopping, .deadline = self.read_deadline };
        return readExactBody(self.gpa(), guard, self.reader, self.req, self.body_prefix, max_len, require_cl) catch |err| {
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
        if (self.server.config.auth_token) |expected| {
            if (std.mem.eql(u8, self.req.method, "GET") and std.mem.eql(u8, self.req.path, "/")) {
                const qtok = parseQueryParam(self.gpa(), self.req.query, "token") catch return self.fail400("invalid query encoding");
                if (qtok) |tok| {
                    defer self.gpa().free(tok);
                    if (!constantTimeEql(tok, expected)) return sendUnauthorized(self.io(), self.stream);
                    var hbuf: [768]u8 = undefined;
                    const extra = std.fmt.bufPrint(&hbuf, "Location: /\r\nSet-Cookie: {s}={s}; HttpOnly; SameSite=Lax; Path=/\r\n", .{ auth_cookie_name, expected }) catch return;
                    return sendRaw(self.io(), self.stream, 302, "Found", extra, null, "");
                }
            }
            if (!isRequestAuthorized(self.req, expected)) return sendUnauthorized(self.io(), self.stream);
        }

        const matched = matchRoute(self.req.path) orelse return self.fail(404, "Not Found", "not found");
        if (!std.mem.eql(u8, self.req.method, matched.method)) {
            var abuf: [32]u8 = undefined;
            const allow_hdr = std.fmt.bufPrint(&abuf, "Allow: {s}\r\n", .{matched.method}) catch "";
            return sendJson(self.io(), self.stream, 405, "Method Not Allowed", allow_hdr, "{\"error\":\"method not allowed\"}");
        }

        switch (matched.route) {
            .index => self.serveIndex(),
            .status => self.serveJsonGetter(false),
            .sd_list => self.serveJsonGetter(true),
            .frame => self.serveFrame(),
            .events => self.serveEvents(),
            .touch => self.serveTouch(),
            .control => self.serveControl(),
            .elf => self.serveElfUpload(),
            .sd_upload => self.serveSdUpload(),
            .reboot => self.serveSimpleAction(.reboot),
            .pause => self.serveSimpleAction(.pause),
            .@"resume" => self.serveSimpleAction(.@"resume"),
            .audio => self.serveAudio(),
        }
    }

    fn serveIndex(self: *const ConnCtx) void {
        var hbuf: [512]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "Content-Security-Policy: {s}\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n", .{csp_header_value}) catch return;
        sendRaw(self.io(), self.stream, 200, "OK", extra, "text/html; charset=utf-8", self.server.config.ui_html);
    }

    fn serveJsonGetter(self: *const ConnCtx, is_sd_list: bool) void {
        const res = if (is_sd_list) self.server.session.listSdJson(self.gpa()) else self.server.session.statusJson(self.gpa());
        const body = res catch |err| return self.failSession(err);
        defer self.gpa().free(body);
        sendJson(self.io(), self.stream, 200, "OK", "", body);
    }

    fn serveFrame(self: *const ConnCtx) void {
        const after_gen = parseOptionalU64Query(self.gpa(), self.req.query, "after") catch return self.fail400("invalid after parameter");
        const res = self.server.session.framePng(self.gpa(), after_gen) catch |err| return self.failSession(err);
        defer if (res.png) |p| self.gpa().free(p);
        var hbuf: [256]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "X-Epd-Refresh: {d}\r\nX-Epd-Width: {d}\r\nX-Epd-Height: {d}\r\nX-Frontlight-Cool: {d}\r\nX-Frontlight-Warm: {d}\r\n", .{ res.refresh_count, res.width, res.height, res.frontlight_cool, res.frontlight_warm }) catch return;
        if (res.png) |png| sendRaw(self.io(), self.stream, 200, "OK", extra, "image/png", png) else sendRaw(self.io(), self.stream, 304, "Not Modified", extra, null, "");
    }

    fn serveEvents(self: *const ConnCtx) void {
        var wbuf: [2048]u8 = undefined;
        var sw = self.stream.writer(self.io(), &wbuf);
        sw.interface.writeAll(
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n" ++
                "Connection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\n",
        ) catch return;

        var last = self.server.session.eventState();
        writeSseState(&sw.interface, last) catch return;
        sw.interface.flush() catch return;

        const poll_ms = @max(@as(u32, 5), @min(self.server.config.sse_poll_ms, 1000));
        const keepalive_ms = @max(@as(u32, 20), self.server.config.sse_keepalive_ms);
        var last_tx = std.Io.Clock.awake.now(self.io());

        while (!self.server.stopping.load(.acquire)) {
            self.server.sleepMs(poll_ms);
            if (self.server.stopping.load(.acquire)) break;
            const cur = self.server.session.eventState();
            if (!cur.eql(last)) {
                last = cur;
                writeSseState(&sw.interface, cur) catch break;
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
        if (!checkJsonContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected application/json");
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        const touch_req = parseTouchJson(self.gpa(), body) catch return self.fail400("invalid touch payload");
        self.server.session.touch(touch_req) catch |err| return self.failSession(err);
        sendJson(self.io(), self.stream, 200, "OK", "", "{\"ok\":true}");
    }

    fn serveControl(self: *ConnCtx) void {
        if (!checkJsonContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected application/json");
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa(), body, .{}) catch return self.fail400("invalid json");
        defer parsed.deinit();

        var arg_fmt_buf: [64]u8 = undefined;
        const ctl = extractControlArgs(parsed.value, &arg_fmt_buf) catch return self.fail400("invalid control payload");
        var out_buf: [2048]u8 = undefined;
        const result_text = self.server.session.control(ctl.cmd, ctl.arg, &out_buf) catch |err| return self.failSession(err);
        sendJsonResultString(self.gpa(), self.io(), self.stream, "result", result_text, null);
    }

    fn serveElfUpload(self: *ConnCtx) void {
        if (!checkBinaryContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected raw binary body");
        const slot = parseElfSlotQuery(self.gpa(), self.req.query) catch return self.fail400("invalid slot parameter");
        const reboot_now = parseBoolQuery(self.gpa(), self.req.query, "reboot", true) catch return self.fail400("invalid reboot parameter");
        const name_opt = parseQueryParam(self.gpa(), self.req.query, "name") catch return self.fail400("invalid name encoding");
        defer if (name_opt) |n| self.gpa().free(n);
        const name = name_opt orelse if (slot == .cpu0) "cpu0.elf" else "cpu1.elf";
        if (!isSafeFileName(name)) return self.fail400("invalid elf name");

        const body = self.readBodyOrReply(max_elf_bytes, true) orelse return;
        defer self.gpa().free(body);
        if (body.len < elf_magic.len or !std.mem.eql(u8, body[0..elf_magic.len], elf_magic)) return self.fail400("invalid ELF magic");
        self.server.session.loadElf(slot, name, body, reboot_now) catch |err| return self.failSession(err);

        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"ok\":true,\"slot\":\"{s}\",\"bytes\":{d},\"rebooted\":{}}}", .{ slot.label(), body.len, reboot_now }) catch "{\"ok\":true}";
        sendJson(self.io(), self.stream, 200, "OK", "", msg);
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
                waitReadable(.{ .io = self.conn.io(), .stream = self.conn.stream, .stopping = &self.conn.server.stopping, .deadline = deadline }) catch |err| {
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
        if (!checkBinaryContentType(self.req)) return self.fail(415, "Unsupported Media Type", "expected raw binary body");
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
            return sendJsonResultString(self.gpa(), self.io(), self.stream, "path", rel_path, content_len);
        }

        const body = self.readBodyOrReply(@intCast(@min(limit, std.math.maxInt(usize))), true) orelse return;
        defer self.gpa().free(body);
        self.server.session.uploadSd(rel_path, body) catch |err| return self.failSession(err);
        sendJsonResultString(self.gpa(), self.io(), self.stream, "path", rel_path, body.len);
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
        sendJson(self.io(), self.stream, 200, "OK", "", switch (action) {
            .reboot => "{\"ok\":true}",
            .pause => "{\"ok\":true,\"paused\":true}",
            .@"resume" => "{\"ok\":true,\"paused\":false}",
        });
    }

    fn serveAudio(self: *const ConnCtx) void {
        const since_seq = (parseOptionalU64Query(self.gpa(), self.req.query, "since") catch return self.fail400("invalid since parameter")) orelse 0;
        const pcm = self.gpa().alloc(i16, max_audio_samples) catch return self.fail(500, "Internal Server Error", "oom");
        defer self.gpa().free(pcm);

        const chunk = self.server.session.readAudio(since_seq, pcm) catch |err| return self.failSession(err);
        const count = @min(chunk.sample_count, pcm.len);
        const raw = self.gpa().alloc(u8, count * 2) catch return self.fail(500, "Internal Server Error", "oom");
        defer self.gpa().free(raw);
        for (pcm[0..count], 0..) |sample, idx| std.mem.writeInt(i16, raw[idx * 2 ..][0..2], sample, .little);

        var hbuf: [128]u8 = undefined;
        const extra = std.fmt.bufPrint(&hbuf, "X-Audio-Seq: {d}\r\nX-Audio-Rate: {d}\r\n", .{ chunk.next_seq, chunk.sample_rate_hz }) catch return;
        sendRaw(self.io(), self.stream, 200, "OK", extra, "application/octet-stream", raw);
    }
};

pub fn serve(gpa: std.mem.Allocator, io: std.Io, config: Config, session: SessionHandle) !void {
    var server = try Server.init(gpa, io, config, session);
    defer server.deinit();
    try server.run();
}

/// Constant-time comparison for authentication tokens of arbitrary length.
pub fn constantTimeEql(candidate: []const u8, secret: []const u8) bool {
    var diff: usize = candidate.len ^ secret.len;
    for (0..@max(candidate.len, secret.len)) |i| {
        const cb: u8 = if (i < candidate.len) candidate[i] else 0;
        const sb: u8 = if (i < secret.len) secret[i] else 0;
        diff |= @as(usize, cb ^ sb);
    }
    return diff == 0;
}

/// Strict RFC 3986 percent-decoding (`%XX`). Rejects truncated or non-hex escapes.
pub fn urlDecode(gpa: std.mem.Allocator, input: []const u8) error{ InvalidEncoding, OutOfMemory }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == '%') {
            if (i + 2 >= input.len) return error.InvalidEncoding;
            const hi = hexNibble(input[i + 1]) orelse return error.InvalidEncoding;
            const lo = hexNibble(input[i + 2]) orelse return error.InvalidEncoding;
            try out.append(gpa, (@as(u8, hi) << 4) | @as(u8, lo));
            i += 3;
        } else {
            try out.append(gpa, input[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Extracts and percent-decodes a single query parameter by exact key name.
pub fn parseQueryParam(
    gpa: std.mem.Allocator,
    query: []const u8,
    key: []const u8,
) error{ InvalidEncoding, OutOfMemory }!?[]u8 {
    if (query.len == 0) return null;
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const dec_k = try urlDecode(gpa, if (eq) |idx| pair[0..idx] else pair);
        defer gpa.free(dec_k);
        if (std.mem.eql(u8, dec_k, key)) {
            return try urlDecode(gpa, if (eq) |idx| pair[idx + 1 ..] else "");
        }
    }
    return null;
}

/// Validates a relative virtual-SD file path against traversal, absolute paths,
/// backslashes, drive prefixes, NUL bytes, and ASCII control characters.
pub fn validateSdRelPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 512 or path[0] == '/' or path[path.len - 1] == '/') return false;
    for (path) |c| {
        if (c == '\\' or c == ':' or c < 0x20 or c >= 0x7f) return false;
    }
    var segs = std.mem.splitScalar(u8, path, '/');
    while (segs.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

const Route = enum { index, status, frame, events, touch, control, elf, sd_upload, sd_list, reboot, pause, @"resume", audio };

const RouteMatch = struct { route: Route, method: []const u8 };

fn matchRoute(path: []const u8) ?RouteMatch {
    const map = .{
        .{ "/", Route.index, "GET" },
        .{ "/api/status", Route.status, "GET" },
        .{ "/api/frame", Route.frame, "GET" },
        .{ "/api/events", Route.events, "GET" },
        .{ "/api/touch", Route.touch, "POST" },
        .{ "/api/control", Route.control, "POST" },
        .{ "/api/elf", Route.elf, "POST" },
        .{ "/api/sd/upload", Route.sd_upload, "POST" },
        .{ "/api/sd/list", Route.sd_list, "GET" },
        .{ "/api/reboot", Route.reboot, "POST" },
        .{ "/api/pause", Route.pause, "POST" },
        .{ "/api/resume", Route.@"resume", "POST" },
        .{ "/api/audio", Route.audio, "GET" },
    };
    inline for (map) |e| {
        if (std.mem.eql(u8, path, e[0])) return .{ .route = e[1], .method = e[2] };
    }
    return null;
}

const HeaderEntry = struct { name: []const u8, value: []const u8 };

const ParsedRequest = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    headers: [max_headers]HeaderEntry = undefined,
    header_len: usize = 0,
    content_length: ?u64 = null,

    fn headerValue(self: *const ParsedRequest, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.header_len]) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

fn wakeupAddress(bound: std.Io.net.IpAddress) std.Io.net.IpAddress {
    return switch (bound) {
        .ip4 => |v4| if (std.mem.eql(u8, &v4.bytes, &[_]u8{ 0, 0, 0, 0 })) .{ .ip4 = .loopback(v4.port) } else bound,
        .ip6 => |v6| if (std.mem.allEqual(u8, &v6.bytes, 0)) .{ .ip6 = .loopback(v6.port) } else bound,
    };
}

fn isSafeToken(tok: []const u8) bool {
    if (tok.len == 0 or tok.len > 512) return false;
    for (tok) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ';') return false;
    }
    return true;
}

fn isSafeFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == ':' or c < 0x20 or c >= 0x7f) return false;
    }
    return true;
}

fn hexNibble(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

fn setSocketReadTimeout(stream: std.Io.net.Stream, timeout_ms: u32) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime !@hasDecl(std.posix, "SOL") or !@hasDecl(std.posix, "SO") or !@hasDecl(std.posix.SO, "RCVTIMEO")) return;
    const tv: std.posix.timeval = .{
        .sec = @intCast(timeout_ms / 1000),
        .usec = @intCast((timeout_ms % 1000) * 1000),
    };
    std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv)) catch {};
}

const ReadGuard = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    stopping: *const std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
};

fn waitReadable(g: ReadGuard) error{ ReadTimeout, ReadFailed }!void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    while (true) {
        if (g.stopping.load(.acquire)) return error.ReadTimeout;
        const rem_ms = std.Io.Clock.awake.now(g.io).durationTo(g.deadline).toMilliseconds();
        if (rem_ms <= 0) return error.ReadTimeout;
        const slice_ms: i32 = @intCast(@min(rem_ms, 50));
        var pfds = [_]std.posix.pollfd{.{ .fd = g.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfds, slice_ms) catch return error.ReadFailed;
        if (ready > 0) return;
    }
}

fn readHeaderBlock(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    reader: *std.Io.Reader,
    buf: *std.ArrayList(u8),
) error{ EmptyConnection, HeaderTooLarge, MalformedRequest, ReadTimeout, ReadFailed, OutOfMemory }!usize {
    while (true) {
        if (reader.bufferedLen() == 0) try waitReadable(guard);
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return if (buf.items.len == 0) error.EmptyConnection else error.MalformedRequest,
            else => return error.ReadFailed,
        };
        const take = @min(chunk.len, max_header_bytes + 4 - buf.items.len);
        try buf.appendSlice(gpa, chunk[0..take]);
        reader.toss(take);
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |sep| return sep;
        if (buf.items.len >= max_header_bytes) return error.HeaderTooLarge;
    }
}

fn parseRequestHead(raw: []const u8) error{ MalformedRequest, TooManyHeaders, InvalidContentLength, DuplicateContentLength, UnsupportedTransferEncoding }!ParsedRequest {
    var lines = std.mem.splitSequence(u8, raw, "\r\n");
    const req_line = lines.next() orelse return error.MalformedRequest;
    if (req_line.len == 0 or req_line.len > 4096) return error.MalformedRequest;

    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return error.MalformedRequest;
    const rest = req_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.MalformedRequest;
    const method = req_line[0..sp1];
    const target = rest[0..sp2];
    const version = rest[sp2 + 1 ..];

    if (method.len == 0 or target.len == 0 or target[0] != '/') return error.MalformedRequest;
    for (method) |c| if (c < 'A' or c > 'Z') return error.MalformedRequest;
    for (target) |c| if (c <= 0x20 or c >= 0x7f) return error.MalformedRequest;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return error.MalformedRequest;

    const qpos = std.mem.indexOfScalar(u8, target, '?');
    var out: ParsedRequest = .{ .method = method, .path = if (qpos) |idx| target[0..idx] else target, .query = if (qpos) |idx| target[idx + 1 ..] else "" };

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedRequest;
        const name = line[0..colon];
        if (name.len == 0) return error.MalformedRequest;
        for (name) |c| if (c <= 0x20 or c >= 0x7f) return error.MalformedRequest;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        for (value) |c| if ((c < 0x20 and c != '\t') or c >= 0x7f) return error.MalformedRequest;
        if (out.header_len >= max_headers) return error.TooManyHeaders;
        out.headers[out.header_len] = .{ .name = name, .value = value };
        out.header_len += 1;

        if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return error.UnsupportedTransferEncoding;
        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            if (out.content_length != null) return error.DuplicateContentLength;
            if (value.len == 0) return error.InvalidContentLength;
            for (value) |c| if (c < '0' or c > '9') return error.InvalidContentLength;
            out.content_length = std.fmt.parseInt(u64, value, 10) catch return error.InvalidContentLength;
        }
    }
    return out;
}

fn isRequestAuthorized(req: *const ParsedRequest, expected: []const u8) bool {
    if (req.headerValue("Authorization")) |auth| {
        const trimmed = std.mem.trim(u8, auth, " \t");
        if (trimmed.len > 7 and std.ascii.eqlIgnoreCase(trimmed[0..7], "Bearer ")) {
            if (constantTimeEql(std.mem.trim(u8, trimmed[7..], " \t"), expected)) return true;
        }
    }
    if (req.headerValue("Cookie")) |cookie_hdr| {
        var pairs = std.mem.splitScalar(u8, cookie_hdr, ';');
        while (pairs.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const name = std.mem.trim(u8, trimmed[0..eq], " \t");
            const val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
            if (std.mem.eql(u8, name, auth_cookie_name) and constantTimeEql(val, expected)) return true;
        }
    }
    return false;
}

fn mediaType(req: *const ParsedRequest) ?[]const u8 {
    const raw = req.headerValue("Content-Type") orelse return null;
    const semi = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    return std.mem.trim(u8, raw[0..semi], " \t");
}

fn checkJsonContentType(req: *const ParsedRequest) bool {
    const m = mediaType(req) orelse return true;
    return std.ascii.eqlIgnoreCase(m, "application/json");
}

fn checkBinaryContentType(req: *const ParsedRequest) bool {
    const m = mediaType(req) orelse return true;
    return !std.ascii.startsWithIgnoreCase(m, "multipart/") and
        !std.ascii.eqlIgnoreCase(m, "application/x-www-form-urlencoded");
}

const BodyReadError = error{ MissingContentLength, PayloadTooLarge, TruncatedBody, ReadTimeout, ReadFailed, OutOfMemory };

fn readExactBody(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    reader: *std.Io.Reader,
    req: *const ParsedRequest,
    body_prefix: []const u8,
    max_len: usize,
    require_content_length: bool,
) BodyReadError![]u8 {
    const content_len_u64 = req.content_length orelse {
        if (require_content_length) return error.MissingContentLength;
        return try gpa.alloc(u8, 0);
    };
    if (content_len_u64 > max_len) return error.PayloadTooLarge;
    const content_len: usize = @intCast(content_len_u64);
    const body = try gpa.alloc(u8, content_len);
    errdefer gpa.free(body);

    var filled: usize = @min(body_prefix.len, content_len);
    @memcpy(body[0..filled], body_prefix[0..filled]);
    while (filled < content_len) {
        if (reader.bufferedLen() == 0) try waitReadable(guard);
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedBody,
            else => return error.ReadFailed,
        };
        const take = @min(chunk.len, content_len - filled);
        @memcpy(body[filled .. filled + take], chunk[0..take]);
        reader.toss(take);
        filled += take;
    }
    return body;
}

fn parseOptionalU64Query(gpa: std.mem.Allocator, query: []const u8, key: []const u8) !?u64 {
    const raw = (try parseQueryParam(gpa, query, key)) orelse return null;
    defer gpa.free(raw);
    if (raw.len == 0) return error.InvalidNumber;
    return std.fmt.parseInt(u64, raw, 10) catch return error.InvalidNumber;
}

fn parseBoolQuery(gpa: std.mem.Allocator, query: []const u8, key: []const u8, default_val: bool) !bool {
    const raw = (try parseQueryParam(gpa, query, key)) orelse return default_val;
    defer gpa.free(raw);
    if (std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "0") or std.mem.eql(u8, raw, "false")) return false;
    return error.InvalidBool;
}

fn parseElfSlotQuery(gpa: std.mem.Allocator, query: []const u8) !ElfSlot {
    const raw = (try parseQueryParam(gpa, query, "slot")) orelse return .cpu0;
    defer gpa.free(raw);
    return std.meta.stringToEnum(ElfSlot, raw) orelse error.InvalidSlot;
}

const ControlArgs = struct { cmd: []const u8, arg: []const u8 };

fn extractControlArgs(val: std.json.Value, num_buf: *[64]u8) !ControlArgs {
    if (val != .object) return error.InvalidControl;
    const cmd_val = val.object.get("cmd") orelse return error.InvalidControl;
    if (cmd_val != .string or cmd_val.string.len == 0 or cmd_val.string.len > 128) return error.InvalidControl;
    const arg: []const u8 = if (val.object.get("arg")) |av| switch (av) {
        .string => |s| if (s.len <= 1024) s else return error.InvalidControl,
        .integer => |n| std.fmt.bufPrint(num_buf, "{d}", .{n}) catch return error.InvalidControl,
        .bool => |b| if (b) "true" else "false",
        .null => "",
        else => return error.InvalidControl,
    } else "";
    return .{ .cmd = cmd_val.string, .arg = arg };
}

fn parseTouchJson(gpa: std.mem.Allocator, body: []const u8) !TouchRequest {
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTouch;

    const act_val = parsed.value.object.get("action") orelse return error.InvalidTouch;
    if (act_val != .string) return error.InvalidTouch;
    const action = std.meta.stringToEnum(TouchAction, act_val.string) orelse return error.InvalidTouch;

    const x_val = parsed.value.object.get("x") orelse return error.InvalidTouch;
    const y_val = parsed.value.object.get("y") orelse return error.InvalidTouch;
    if (x_val != .integer or y_val != .integer) return error.InvalidTouch;
    if (x_val.integer < 0 or x_val.integer >= panel_width) return error.InvalidTouch;
    if (y_val.integer < 0 or y_val.integer >= panel_height) return error.InvalidTouch;

    var ms: u32 = 80;
    if (parsed.value.object.get("ms")) |ms_val| {
        if (ms_val != .integer or ms_val.integer < 1 or ms_val.integer > 10_000) return error.InvalidTouch;
        ms = @intCast(ms_val.integer);
    }
    return .{ .action = action, .x = @intCast(x_val.integer), .y = @intCast(y_val.integer), .ms = ms };
}

fn writeSseState(w: *std.Io.Writer, state: EventState) !void {
    try w.print(
        "data: {{\"refresh_count\":{d},\"audio_seq\":{d},\"paused\":{},\"frontlight_cool\":{d},\"frontlight_warm\":{d},\"fault_count\":{d}}}\n\n",
        .{ state.refresh_count, state.audio_seq, state.paused, state.frontlight_cool, state.frontlight_warm, state.fault_count },
    );
}

fn sendRaw(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, extra_hdrs: []const u8, content_type: ?[]const u8, body: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.print("HTTP/1.1 {d} {s}\r\nCache-Control: no-store\r\n{s}", .{ status, reason, extra_hdrs }) catch return;
    if (content_type) |ct| sw.interface.print("Content-Type: {s}\r\n", .{ct}) catch return;
    if (status != 304) sw.interface.print("Content-Length: {d}\r\n", .{body.len}) catch return;
    sw.interface.writeAll("Connection: close\r\n\r\n") catch return;
    if (body.len > 0 and status != 304) sw.interface.writeAll(body) catch return;
    sw.interface.flush() catch {};
}

fn sendJson(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, extra_hdrs: []const u8, body: []const u8) void {
    var hbuf: [256]u8 = undefined;
    const hdrs = std.fmt.bufPrint(&hbuf, "X-Content-Type-Options: nosniff\r\n{s}", .{extra_hdrs}) catch extra_hdrs;
    sendRaw(io, stream, status, reason, hdrs, "application/json", body);
}

fn sendJsonResultString(gpa: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, field: []const u8, val: []const u8, bytes_opt: ?u64) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const ok = blk: {
        out.writer.print("{{\"ok\":true,\"{s}\":", .{field}) catch break :blk false;
        std.json.Stringify.value(val, .{}, &out.writer) catch break :blk false;
        if (bytes_opt) |n| {
            out.writer.print(",\"bytes\":{d}}}", .{n}) catch break :blk false;
        } else {
            out.writer.writeByte('}') catch break :blk false;
        }
        break :blk true;
    };
    if (!ok) {
        sendErr(io, stream, 500, "Internal Server Error", "oom");
        return;
    }
    sendJson(io, stream, 200, "OK", "", out.written());
}

fn sendErr(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{{\"error\":\"{s}\"}}", .{msg}) catch "{\"error\":\"request failed\"}";
    sendJson(io, stream, status, reason, "", body);
}

fn sendUnauthorized(io: std.Io, stream: std.Io.net.Stream) void {
    sendJson(io, stream, 401, "Unauthorized", "WWW-Authenticate: Bearer realm=\"ra8-handheld\"\r\n", "{\"error\":\"unauthorized\"}");
}

fn sendSessionError(io: std.Io, stream: std.Io.net.Stream, err: SessionError) void {
    const st: struct { u16, []const u8, []const u8 } = switch (err) {
        error.InvalidArgument => .{ 400, "Bad Request", "invalid argument" },
        error.InvalidElf => .{ 400, "Bad Request", "invalid elf" },
        error.InvalidPath => .{ 400, "Bad Request", "invalid path" },
        error.TooLarge => .{ 413, "Payload Too Large", "payload too large" },
        error.NotReady => .{ 503, "Service Unavailable", "session not ready" },
        error.OutOfMemory => .{ 500, "Internal Server Error", "out of memory" },
        error.InternalError => .{ 500, "Internal Server Error", "internal error" },
    };
    sendErr(io, stream, st[0], st[1], st[2]);
}

test "constantTimeEql compares equal, different, and differing-length slices" {
    try std.testing.expect(constantTimeEql("secret-token-123", "secret-token-123"));
    try std.testing.expect(constantTimeEql("", ""));
    try std.testing.expect(!constantTimeEql("secret-token-123", "secret-token-124"));
    try std.testing.expect(!constantTimeEql("secret", "secret-longer"));
    try std.testing.expect(!constantTimeEql("secret-longer", "secret"));
    try std.testing.expect(!constantTimeEql("", "x"));
}

test "urlDecode and parseQueryParam decode percent escapes and reject malformed escapes" {
    const gpa = std.testing.allocator;

    const dec = try urlDecode(gpa, "BOOKS%2FMy%20Book+1.epub");
    defer gpa.free(dec);
    try std.testing.expectEqualStrings("BOOKS/My Book+1.epub", dec);

    try std.testing.expectError(error.InvalidEncoding, urlDecode(gpa, "bad%2"));
    try std.testing.expectError(error.InvalidEncoding, urlDecode(gpa, "bad%ZZ"));

    const slot = (try parseQueryParam(gpa, "slot=cpu1&name=fw%20test.elf&reboot=0", "slot")) orelse return error.TestUnexpectedResult;
    defer gpa.free(slot);
    try std.testing.expectEqualStrings("cpu1", slot);

    const name = (try parseQueryParam(gpa, "slot=cpu1&name=fw%20test.elf&reboot=0", "name")) orelse return error.TestUnexpectedResult;
    defer gpa.free(name);
    try std.testing.expectEqualStrings("fw test.elf", name);

    try std.testing.expectEqual(@as(?[]u8, null), try parseQueryParam(gpa, "slot=cpu0", "missing"));
}

test "validateSdRelPath accepts clean paths and rejects traversal, slashes, NUL, and controls" {
    try std.testing.expect(validateSdRelPath("BOOKS/novel.epub"));
    try std.testing.expect(validateSdRelPath("MUSIC/album/01 track.flac"));
    try std.testing.expect(validateSdRelPath("readme.txt"));

    try std.testing.expect(!validateSdRelPath(""));
    try std.testing.expect(!validateSdRelPath("/etc/passwd"));
    try std.testing.expect(!validateSdRelPath("BOOKS/"));
    try std.testing.expect(!validateSdRelPath(".."));
    try std.testing.expect(!validateSdRelPath("../secret.txt"));
    try std.testing.expect(!validateSdRelPath("BOOKS/../../secret.txt"));
    try std.testing.expect(!validateSdRelPath("BOOKS/./file.epub"));
    try std.testing.expect(!validateSdRelPath("BOOKS//file.epub"));
    try std.testing.expect(!validateSdRelPath("BOOKS\\file.epub"));
    try std.testing.expect(!validateSdRelPath("C:file.epub"));
    try std.testing.expect(!validateSdRelPath("BOOKS/null\x00byte.epub"));
    try std.testing.expect(!validateSdRelPath("BOOKS/ctrl\nname.epub"));
}

test "parseRequestHead parses case-insensitive headers and rejects malformed or smuggling requests" {
    const raw =
        "POST /api/touch?x=1 HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:8080\r\n" ++
        "cOnTeNt-TyPe: application/json; charset=utf-8\r\n" ++
        "Content-Length: 12\r\n" ++
        "Cookie: other=1; ra8_web_token=tok42";
    const req = try parseRequestHead(raw);
    try std.testing.expectEqualStrings("POST", req.method);
    try std.testing.expectEqualStrings("/api/touch", req.path);
    try std.testing.expectEqualStrings("x=1", req.query);
    try std.testing.expectEqual(@as(?usize, 12), req.content_length);
    try std.testing.expect(checkJsonContentType(&req));
    try std.testing.expect(isRequestAuthorized(&req, "tok42"));
    try std.testing.expect(!isRequestAuthorized(&req, "wrong"));

    try std.testing.expectError(error.MalformedRequest, parseRequestHead("GET relative HTTP/1.1"));
    try std.testing.expectError(error.MalformedRequest, parseRequestHead("GET / HTTP/2.0"));
    try std.testing.expectError(
        error.DuplicateContentLength,
        parseRequestHead("POST /api/touch HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2"),
    );
    try std.testing.expectError(
        error.UnsupportedTransferEncoding,
        parseRequestHead("POST /api/touch HTTP/1.1\r\nTransfer-Encoding: chunked"),
    );
    try std.testing.expectError(
        error.InvalidContentLength,
        parseRequestHead("POST /api/touch HTTP/1.1\r\nContent-Length: -5"),
    );
}

test "parseTouchJson validates action, coordinates, and optional duration bounds" {
    const gpa = std.testing.allocator;

    const t1 = try parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":1071,\"y\":1447,\"ms\":120}");
    try std.testing.expectEqual(TouchAction.tap, t1.action);
    try std.testing.expectEqual(@as(u16, 1071), t1.x);
    try std.testing.expectEqual(@as(u16, 1447), t1.y);
    try std.testing.expectEqual(@as(u32, 120), t1.ms);

    const t2 = try parseTouchJson(gpa, "{\"action\":\"down\",\"x\":0,\"y\":0}");
    try std.testing.expectEqual(TouchAction.down, t2.action);
    try std.testing.expectEqual(@as(u32, 80), t2.ms);

    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":1072,\"y\":0}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":0,\"y\":1448}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":-1,\"y\":0}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"swipe\",\"x\":10,\"y\":10}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":10,\"y\":10,\"ms\":0}"));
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

test "parseRequestHead parses multi-GB u64 Content-Length values cleanly" {
    const r1 = try parseRequestHead("POST /api/sd/upload?path=BOOKS/mega.epub HTTP/1.1\r\nHost: localhost\r\nContent-Length: 3500000000\r\n");
    try std.testing.expectEqual(@as(?u64, 3_500_000_000), r1.content_length);

    const r2 = try parseRequestHead("POST /api/sd/upload?path=BOOKS/max.epub HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4294967295\r\n");
    try std.testing.expectEqual(@as(?u64, 4_294_967_295), r2.content_length);

    try std.testing.expectError(
        error.InvalidContentLength,
        parseRequestHead("POST /api/sd/upload?path=a.bin HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n"),
    );
}
