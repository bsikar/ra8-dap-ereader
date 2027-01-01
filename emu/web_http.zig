//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! HTTP/1.1 request/header/query/body parsing, authentication helpers,
//! socket timeout configuration (`SO_RCVTIMEO` + `SO_SNDTIMEO`), and response
//! writers for `emu/web_server.zig`.
const std = @import("std");
const builtin = @import("builtin");

pub const panel_width: u16 = 1072;
pub const panel_height: u16 = 1448;
pub const max_header_bytes: usize = 16 * 1024;
pub const max_headers: usize = 64;
pub const auth_cookie_name = "ra8_web_token";

pub const ElfSlot = enum {
    cpu0,
    cpu1,
    pub fn label(self: ElfSlot) []const u8 {
        return @tagName(self);
    }
};

pub const TouchAction = enum { down, move, up, cancel, tap };
pub const TouchRequest = struct { action: TouchAction, x: u16, y: u16, ms: u32 = 80, id: u8 = 0 };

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

pub const SessionError = error{ InvalidArgument, InvalidElf, InvalidPath, NotFound, TooLarge, NoSpaceLeft, NotReady, OutOfMemory, InternalError };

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

pub const Route = enum { index, auth, status, frame, events, touch, control, elf, sd_upload, sd_list, sd_file, camera_image, reboot, pause, @"resume", audio };

pub const RouteMatch = struct {
    route: Route,
    method: []const u8,
    alt_method: ?[]const u8 = null,

    pub fn allowsMethod(self: RouteMatch, req_method: []const u8) bool {
        if (std.mem.eql(u8, req_method, self.method)) return true;
        if (self.alt_method) |alt| return std.mem.eql(u8, req_method, alt);
        return false;
    }
};

pub fn matchRoute(path: []const u8) ?RouteMatch {
    const map = .{
        .{ "/", Route.index, "GET", null },
        .{ "/api/auth", Route.auth, "POST", null },
        .{ "/api/status", Route.status, "GET", null },
        .{ "/api/frame", Route.frame, "GET", null },
        .{ "/api/events", Route.events, "GET", null },
        .{ "/api/touch", Route.touch, "POST", null },
        .{ "/api/control", Route.control, "POST", null },
        .{ "/api/elf", Route.elf, "POST", null },
        .{ "/api/sd/upload", Route.sd_upload, "POST", null },
        .{ "/api/sd/list", Route.sd_list, "GET", null },
        .{ "/api/sd/file", Route.sd_file, "GET", "DELETE" },
        .{ "/api/camera/image", Route.camera_image, "POST", null },
        .{ "/api/reboot", Route.reboot, "POST", null },
        .{ "/api/pause", Route.pause, "POST", null },
        .{ "/api/resume", Route.@"resume", "POST", null },
        .{ "/api/audio", Route.audio, "GET", null },
    };
    inline for (map) |e| {
        if (std.mem.eql(u8, path, e[0])) return .{ .route = e[1], .method = e[2], .alt_method = e[3] };
    }
    return null;
}

pub const HeaderEntry = struct { name: []const u8, value: []const u8 };

pub const ParsedRequest = struct {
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

pub fn wakeupAddress(bound: std.Io.net.IpAddress) std.Io.net.IpAddress {
    return switch (bound) {
        .ip4 => |v4| if (std.mem.eql(u8, &v4.bytes, &[_]u8{ 0, 0, 0, 0 })) .{ .ip4 = .loopback(v4.port) } else bound,
        .ip6 => |v6| if (std.mem.allEqual(u8, &v6.bytes, 0)) .{ .ip6 = .loopback(v6.port) } else bound,
    };
}

pub fn isSafeToken(tok: []const u8) bool {
    if (tok.len == 0 or tok.len > 512) return false;
    for (tok) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ';') return false;
    }
    return true;
}

pub fn isSafeFileName(name: []const u8) bool {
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

pub fn setSocketTimeouts(stream: std.Io.net.Stream, read_timeout_ms: u32, write_timeout_ms: u32) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime !@hasDecl(std.posix, "SOL") or !@hasDecl(std.posix, "SO")) return;
    if (comptime @hasDecl(std.posix.SO, "RCVTIMEO")) {
        const rtv: std.posix.timeval = .{
            .sec = @intCast(read_timeout_ms / 1000),
            .usec = @intCast((read_timeout_ms % 1000) * 1000),
        };
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&rtv)) catch {};
    }
    if (comptime @hasDecl(std.posix.SO, "SNDTIMEO")) {
        const stv: std.posix.timeval = .{
            .sec = @intCast(write_timeout_ms / 1000),
            .usec = @intCast((write_timeout_ms % 1000) * 1000),
        };
        std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&stv)) catch {};
    }
}

pub const ReadGuard = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    stopping: *const std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
};

pub fn waitReadable(g: ReadGuard) error{ ReadTimeout, ReadFailed }!void {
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

/// Non-blocking check for whether an idle SSE peer closed its TCP connection.
/// Returns `true` immediately when the browser closes or refreshes the tab so
/// SSE worker slots are reclaimed promptly without waiting for keepalive.
pub fn isPeerDisconnected(stream: std.Io.net.Stream) bool {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return false;
    var events: i16 = std.posix.POLL.IN;
    if (comptime @hasDecl(std.posix.POLL, "RDHUP")) {
        events |= std.posix.POLL.RDHUP;
    }
    var pfds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = events, .revents = 0 }};
    const ready = std.posix.poll(&pfds, 0) catch return true;
    if (ready <= 0) return false;
    const rev = pfds[0].revents;
    // On an open SSE stream the client sends no further bytes after the HTTP request head,
    // so POLL.IN (TCP FIN / EOF) or POLL.HUP/ERR/RDHUP immediately signals peer disconnect.
    if ((rev & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) return true;
    if (comptime @hasDecl(std.posix.POLL, "RDHUP")) {
        if ((rev & std.posix.POLL.RDHUP) != 0) return true;
    }
    return false;
}

pub fn readHeaderBlock(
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

pub fn parseRequestHead(raw: []const u8) error{ MalformedRequest, TooManyHeaders, InvalidContentLength, DuplicateContentLength, UnsupportedTransferEncoding }!ParsedRequest {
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

pub fn isRequestAuthorized(req: *const ParsedRequest, expected: []const u8) bool {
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

pub fn checkJsonContentType(req: *const ParsedRequest) bool {
    const m = mediaType(req) orelse return true;
    return std.ascii.eqlIgnoreCase(m, "application/json");
}

pub fn checkBinaryContentType(req: *const ParsedRequest) bool {
    const m = mediaType(req) orelse return true;
    return !std.ascii.startsWithIgnoreCase(m, "multipart/") and
        !std.ascii.eqlIgnoreCase(m, "application/x-www-form-urlencoded");
}

pub const BodyReadError = error{ MissingContentLength, PayloadTooLarge, TruncatedBody, ReadTimeout, ReadFailed, OutOfMemory };

pub fn readExactBody(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    reader: *std.Io.Reader,
    req: *const ParsedRequest,
    body_prefix: []const u8,
    max_len: usize,
    require_content_length: bool,
) BodyReadError![]u8 {
    return readExactBodyWithIdle(gpa, guard, null, reader, req, body_prefix, max_len, require_content_length);
}

/// Reads an exact `Content-Length` body while refreshing the wait deadline on
/// each incoming chunk (`idle_timeout_ms`), so large ELF or camera image
/// uploads over slow links do not hit a fixed total timeout while stalled peers
/// still time out cleanly with `error.ReadTimeout`.
pub fn readExactBodyIdle(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    idle_timeout_ms: u32,
    reader: *std.Io.Reader,
    req: *const ParsedRequest,
    body_prefix: []const u8,
    max_len: usize,
    require_content_length: bool,
) BodyReadError![]u8 {
    return readExactBodyWithIdle(gpa, guard, idle_timeout_ms, reader, req, body_prefix, max_len, require_content_length);
}

fn readExactBodyWithIdle(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    idle_timeout_ms: ?u32,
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
        if (reader.bufferedLen() == 0) {
            var iter_guard = guard;
            if (idle_timeout_ms) |ms| {
                iter_guard.deadline = std.Io.Clock.awake.now(guard.io).addDuration(.fromMilliseconds(@as(i64, ms)));
            }
            try waitReadable(iter_guard);
        }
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

pub fn parseOptionalU64Query(gpa: std.mem.Allocator, query: []const u8, key: []const u8) !?u64 {
    const raw = (try parseQueryParam(gpa, query, key)) orelse return null;
    defer gpa.free(raw);
    if (raw.len == 0) return error.InvalidNumber;
    return std.fmt.parseInt(u64, raw, 10) catch return error.InvalidNumber;
}

pub fn parseBoolQuery(gpa: std.mem.Allocator, query: []const u8, key: []const u8, default_val: bool) !bool {
    const raw = (try parseQueryParam(gpa, query, key)) orelse return default_val;
    defer gpa.free(raw);
    if (std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "0") or std.mem.eql(u8, raw, "false")) return false;
    return error.InvalidBool;
}

pub fn parseElfSlotQuery(gpa: std.mem.Allocator, query: []const u8) !ElfSlot {
    const raw = (try parseQueryParam(gpa, query, "slot")) orelse return .cpu0;
    defer gpa.free(raw);
    return std.meta.stringToEnum(ElfSlot, raw) orelse error.InvalidSlot;
}

pub const ControlArgs = struct { cmd: []const u8, arg: []const u8 };

pub fn extractControlArgs(val: std.json.Value, num_buf: *[64]u8) !ControlArgs {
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

pub fn parseTouchJson(gpa: std.mem.Allocator, body: []const u8) !TouchRequest {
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
    var id: u8 = 0;
    if (parsed.value.object.get("id")) |id_val| {
        if (id_val != .integer or id_val.integer < 0 or id_val.integer >= 10) return error.InvalidTouch;
        id = @intCast(id_val.integer);
    }
    return .{ .action = action, .x = @intCast(x_val.integer), .y = @intCast(y_val.integer), .ms = ms, .id = id };
}

pub fn writeSseState(w: *std.Io.Writer, state: EventState) !void {
    try w.print(
        "data: {{\"refresh_count\":{d},\"audio_seq\":{d},\"paused\":{},\"frontlight_cool\":{d},\"frontlight_warm\":{d},\"fault_count\":{d}}}\n\n",
        .{ state.refresh_count, state.audio_seq, state.paused, state.frontlight_cool, state.frontlight_warm, state.fault_count },
    );
}

pub fn sendRaw(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, extra_hdrs: []const u8, content_type: ?[]const u8, body: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.print("HTTP/1.1 {d} {s}\r\nCache-Control: no-store\r\n{s}", .{ status, reason, extra_hdrs }) catch return;
    if (content_type) |ct| sw.interface.print("Content-Type: {s}\r\n", .{ct}) catch return;
    if (status != 304) sw.interface.print("Content-Length: {d}\r\n", .{body.len}) catch return;
    sw.interface.writeAll("Connection: close\r\n\r\n") catch return;
    if (body.len > 0 and status != 304) sw.interface.writeAll(body) catch return;
    sw.interface.flush() catch {};
}

pub fn sendJson(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, extra_hdrs: []const u8, body: []const u8) void {
    var hbuf: [256]u8 = undefined;
    const hdrs = std.fmt.bufPrint(&hbuf, "X-Content-Type-Options: nosniff\r\n{s}", .{extra_hdrs}) catch extra_hdrs;
    sendRaw(io, stream, status, reason, hdrs, "application/json", body);
}

pub fn sendJsonResultString(gpa: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, field: []const u8, val: []const u8, bytes_opt: ?u64) void {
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

pub fn sendErr(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{{\"error\":\"{s}\"}}", .{msg}) catch "{\"error\":\"request failed\"}";
    sendJson(io, stream, status, reason, "", body);
}

pub fn sendUnauthorized(io: std.Io, stream: std.Io.net.Stream) void {
    sendJson(io, stream, 401, "Unauthorized", "WWW-Authenticate: Bearer realm=\"ra8-handheld\"\r\n", "{\"error\":\"unauthorized\"}");
}

pub fn sendLoginHtml(io: std.Io, stream: std.Io.net.Stream, csp: []const u8, invalid_token: bool) void {
    const err_html: []const u8 = if (invalid_token)
        "<p class=\"err\">Invalid access token. Check the token printed by the emulator and try again.</p>"
    else
        "";
    const body_prefix =
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">" ++
        "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">" ++
        "<title>RA8 Virtual Handheld - Unlock</title>" ++
        "<style>:root{color-scheme:dark light}body{margin:0;min-height:100dvh;display:grid;place-items:center;" ++
        "font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;background:#141413;color:#f3f1ea;padding:20px}" ++
        ".card{width:100%;max-width:380px;background:#1e1d1b;border:1px solid #35322d;border-radius:16px;padding:24px;box-sizing:border-box}" ++
        "h1{margin:0 0 6px;font-size:18px}p{margin:0 0 16px;font-size:13px;color:#b8b2a6;line-height:1.45}" ++
        ".err{color:#ff8a80;background:#3a1d1c;border:1px solid #6b2c2a;border-radius:8px;padding:8px 10px}" ++
        "input{width:100%;box-sizing:border-box;padding:10px 12px;border-radius:10px;border:1px solid #44403a;background:#121110;color:#f3f1ea;font-size:14px;margin-bottom:12px}" ++
        "button{width:100%;padding:10px 14px;border-radius:10px;border:0;background:#3d8b6e;color:#fff;font-size:14px;font-weight:600;cursor:pointer}" ++
        ".hint{margin-top:12px;font-size:12px;color:#8e887d}code{background:#2a2825;padding:1px 5px;border-radius:4px}</style>" ++
        "</head><body><main class=\"card\"><h1>RA8 Virtual Handheld</h1>" ++
        "<p>This emulator session is protected by an access token.</p>";
    const body_suffix =
        "<form method=\"GET\" action=\"/\">" ++
        "<input type=\"password\" name=\"token\" placeholder=\"Enter access token\" autocomplete=\"off\" autofocus required>" ++
        "<button type=\"submit\">Unlock Session</button></form>" ++
        "<p class=\"hint\">Or open <code>/?token=&lt;secret&gt;</code> directly.</p></main></body></html>";
    var body_buf: [2048]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{s}{s}{s}", .{ body_prefix, err_html, body_suffix }) catch body_prefix;
    var hbuf: [640]u8 = undefined;
    const extra = std.fmt.bufPrint(
        &hbuf,
        "WWW-Authenticate: Bearer realm=\"ra8-handheld\"\r\nContent-Security-Policy: {s}\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n",
        .{csp},
    ) catch "WWW-Authenticate: Bearer realm=\"ra8-handheld\"\r\nX-Content-Type-Options: nosniff\r\n";
    sendRaw(io, stream, 401, "Unauthorized", extra, "text/html; charset=utf-8", body);
}

pub fn sendSessionError(io: std.Io, stream: std.Io.net.Stream, err: SessionError) void {
    const st: struct { u16, []const u8, []const u8 } = switch (err) {
        error.InvalidArgument => .{ 400, "Bad Request", "invalid argument" },
        error.InvalidElf => .{ 400, "Bad Request", "invalid elf" },
        error.InvalidPath => .{ 400, "Bad Request", "invalid path" },
        error.NotFound => .{ 404, "Not Found", "not found" },
        error.TooLarge => .{ 413, "Payload Too Large", "payload too large" },
        error.NoSpaceLeft => .{ 507, "Insufficient Storage", "insufficient storage" },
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

    const t2 = try parseTouchJson(gpa, "{\"action\":\"down\",\"x\":0,\"y\":0,\"id\":2}");
    try std.testing.expectEqual(TouchAction.down, t2.action);
    try std.testing.expectEqual(@as(u32, 80), t2.ms);
    try std.testing.expectEqual(@as(u8, 2), t2.id);

    const t3 = try parseTouchJson(gpa, "{\"action\":\"cancel\",\"x\":50,\"y\":60,\"id\":9}");
    try std.testing.expectEqual(TouchAction.cancel, t3.action);
    try std.testing.expectEqual(@as(u8, 9), t3.id);

    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":1072,\"y\":0}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":0,\"y\":1448}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":-1,\"y\":0}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"down\",\"x\":10,\"y\":10,\"id\":10}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"down\",\"x\":10,\"y\":10,\"id\":-1}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"swipe\",\"x\":10,\"y\":10}"));
    try std.testing.expectError(error.InvalidTouch, parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":10,\"y\":10,\"ms\":0}"));

    const cam_route = matchRoute("/api/camera/image") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Route.camera_image, cam_route.route);
    try std.testing.expect(cam_route.allowsMethod("POST"));
    try std.testing.expect(!cam_route.allowsMethod("GET"));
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

test "setSocketTimeouts configures both SO_RCVTIMEO and SO_SNDTIMEO on POSIX sockets" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime !@hasDecl(std.posix, "SOL") or !@hasDecl(std.posix, "SO") or
        !@hasDecl(std.posix.SO, "RCVTIMEO") or !@hasDecl(std.posix.SO, "SNDTIMEO") or
        !@hasDecl(std.posix.system, "getsockopt")) return;

    const io = std.testing.io;
    const bind_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try bind_addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const client = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer client.close(io);
    const accepted = try listener.accept(io);
    defer accepted.close(io);

    setSocketTimeouts(accepted, 3_250, 1_500);

    var rtv: std.posix.timeval = .{ .sec = 0, .usec = 0 };
    var rlen: std.posix.socklen_t = @sizeOf(std.posix.timeval);
    const rrc = std.posix.system.getsockopt(accepted.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, @ptrCast(&rtv), &rlen);
    try std.testing.expectEqual(@as(@TypeOf(rrc), 0), rrc);

    var stv: std.posix.timeval = .{ .sec = 0, .usec = 0 };
    var slen: std.posix.socklen_t = @sizeOf(std.posix.timeval);
    const src = std.posix.system.getsockopt(accepted.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, @ptrCast(&stv), &slen);
    try std.testing.expectEqual(@as(@TypeOf(src), 0), src);

    try std.testing.expectEqual(@as(@TypeOf(rtv.sec), 3), rtv.sec);
    try std.testing.expect(rtv.usec >= 200_000);
    try std.testing.expectEqual(@as(@TypeOf(stv.sec), 1), stv.sec);
    try std.testing.expect(stv.usec >= 450_000);
}
