//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding HTTP/1.1 client over ESP32-C6 ESP-AT sockets
//! (`AT+CIPSTART` / `AT+CIPSEND` / `+IPD` / `AT+CIPCLOSE`): pluggable
//! `AtTransport` (binds `wifi_c6_driver.ByteTransport` via `ByteTransportAdapter`),
//! `GET`/`PUT`/`POST`, `Content-Length` + chunked decoding, strict URL/header
//! validation (CRLF injection rejected before any radio byte), bounded timeouts,
//! `https://` -> `"SSL"` socket, plus KOSync / OPDS / `TranslateHttpHook` adapters.
//! Single-connection framing (`HttpClient.prepareLink`); credentials are never
//! logged and the request head buffer is wiped after every request.

const std = @import("std");

pub const max_url_len: usize = 256;
pub const max_host_len: usize = 253;
pub const max_header_name_len: usize = 64;
pub const max_header_value_len: usize = 256;
pub const max_request_head_bytes: usize = 1024;
pub const max_request_body_bytes: usize = 64 * 1024;
pub const max_response_line_bytes: usize = 512;
pub const max_response_head_bytes: usize = 4096;
pub const max_content_type_len: usize = 64;
pub const max_cipsend_bytes: usize = 2048;
pub const max_ipd_bytes: usize = 8192;
pub const max_write_stalls: u32 = 1024;
pub const default_user_agent: []const u8 = "ra8-dap-ereader/0.1";

pub const LinkError = error{ NotAttached, Offline, IoFailed, Timeout, InvalidUrl, InvalidHeader, InvalidArgument, CrlfInjection };
pub const SocketError = error{ RequestTooLarge, CommandRejected, ConnectFailed, SendFailed, ConnectionClosed };
pub const ResponseError = error{ MalformedResponse, ResponseTooLarge, BufferTooSmall, UnsupportedTransferEncoding };
pub const Error = LinkError || SocketError || ResponseError;

/// Freestanding zero-heap byte transport to the ESP32-C6 AT UART.
pub const AtTransport = struct {
    ptr: *anyopaque,
    writeFn: *const fn (ptr: *anyopaque, data: []const u8) Error!usize,
    /// Non-blocking read; returns `0` when no byte is pending.
    readFn: *const fn (ptr: *anyopaque, out: []u8) Error!usize,
    /// Station link state (`null` = assume online and let `AT+CIPSTART` decide).
    isOnlineFn: ?*const fn (ptr: *anyopaque) bool = null,
    /// Monotonic millisecond clock (`null` = poll-count timeouts).
    nowMsFn: ?*const fn (ptr: *anyopaque) u64 = null,

    pub fn writeAll(self: AtTransport, data: []const u8) Error!void {
        var sent: usize = 0;
        var stalls: u32 = 0;
        while (sent < data.len) {
            const n = try self.writeFn(self.ptr, data[sent..]);
            if (n > data.len - sent) return error.IoFailed;
            stalls = if (n == 0) stalls + 1 else 0;
            if (stalls >= max_write_stalls) return error.Timeout;
            sent += n;
        }
    }

    pub fn read(self: AtTransport, out: []u8) Error!usize {
        const n = try self.readFn(self.ptr, out);
        if (n > out.len) return error.IoFailed;
        return n;
    }

    pub fn online(self: AtTransport) bool {
        const f = self.isOnlineFn orelse return true;
        return f(self.ptr);
    }

    pub fn nowMs(self: AtTransport) ?u64 {
        const f = self.nowMsFn orelse return null;
        return f(self.ptr);
    }
};

fn mapInnerError(err: anyerror) Error {
    if (err == error.Timeout) return error.Timeout;
    if (err == error.NotAttached) return error.NotAttached;
    return error.IoFailed;
}

/// Adapts any `{ ptr, writeFn, readFn }` byte transport (for example
/// `wifi_c6_driver.ByteTransport`) into an `AtTransport` with optional link
/// state and clock hooks (e.g. `WifiC6Driver.telemetry.connected`, SysTick ms).
pub fn ByteTransportAdapter(comptime Inner: type) type {
    return struct {
        const Self = @This();

        inner: Inner,
        online_ctx: ?*anyopaque = null,
        online_fn: ?*const fn (ctx: ?*anyopaque) bool = null,
        now_ctx: ?*anyopaque = null,
        now_fn: ?*const fn (ctx: ?*anyopaque) u64 = null,

        pub fn transport(self: *Self) AtTransport {
            const now: ?*const fn (*anyopaque) u64 = if (self.now_fn != null) &nowImpl else null;
            return .{ .ptr = self, .writeFn = &writeImpl, .readFn = &readImpl, .isOnlineFn = &onlineImpl, .nowMsFn = now };
        }

        fn writeImpl(raw: *anyopaque, data: []const u8) Error!usize {
            const self: *Self = @ptrCast(@alignCast(raw));
            return self.inner.writeFn(self.inner.ptr, data) catch |e| return mapInnerError(e);
        }

        fn readImpl(raw: *anyopaque, out: []u8) Error!usize {
            const self: *Self = @ptrCast(@alignCast(raw));
            return self.inner.readFn(self.inner.ptr, out) catch |e| return mapInnerError(e);
        }

        fn onlineImpl(raw: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(raw));
            const f = self.online_fn orelse return true;
            return f(self.online_ctx);
        }

        fn nowImpl(raw: *anyopaque) u64 {
            const self: *Self = @ptrCast(@alignCast(raw));
            const f = self.now_fn orelse return 0;
            return f(self.now_ctx);
        }
    };
}

pub const Method = enum {
    get,
    put,
    post,

    pub fn token(self: Method) []const u8 {
        return switch (self) {
            .get => "GET",
            .put => "PUT",
            .post => "POST",
        };
    }
};

pub const Scheme = enum {
    http,
    https,

    pub fn defaultPort(self: Scheme) u16 {
        return if (self == .https) 443 else 80;
    }

    /// ESP-AT `AT+CIPSTART` socket type (`"SSL"` terminates TLS on the ESP32-C6).
    pub fn socketType(self: Scheme) []const u8 {
        return if (self == .https) "SSL" else "TCP";
    }

    pub fn prefix(self: Scheme) []const u8 {
        return if (self == .https) "https://" else "http://";
    }
};

/// Borrowed view into a validated absolute `http(s)://host[:port]/path` URL.
pub const Url = struct { scheme: Scheme, host: []const u8, port: u16, path: []const u8 };

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    method: Method = .get,
    url: []const u8,
    headers: []const Header = &.{},
    content_type: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    body: []const u8 = "",
};

/// Parsed response; `body` borrows the caller-owned response buffer.
pub const Response = struct {
    status_code: u16 = 0,
    body: []const u8 = "",
    content_length: ?u64 = null,
    chunked: bool = false,
    content_type_buf: [max_content_type_len]u8 = @splat(0),
    content_type_len: u8 = 0,

    pub fn contentType(self: *const Response) []const u8 {
        return self.content_type_buf[0..self.content_type_len];
    }

    pub fn isSuccess(self: *const Response) bool {
        return self.status_code >= 200 and self.status_code < 300;
    }
};

fn checkNoCrlf(s: []const u8) Error!void {
    for (s) |c| if (c == '\r' or c == '\n') return error.CrlfInjection;
}

fn parseDecimalU64(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 19) return null;
    var v: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn parsePort(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 5) return null;
    const v = parseDecimalU64(s) orelse return null;
    if (v == 0 or v > 65535) return null;
    return @intCast(v);
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
}

/// RFC 1123 hostname / dotted IPv4 check (labels `[A-Za-z0-9-]{1,63}`).
pub fn isValidHost(host: []const u8) bool {
    if (host.len == 0 or host.len > max_host_len) return false;
    var label_len: usize = 0;
    var prev: u8 = '.';
    for (host) |c| {
        if (c == '.') {
            if (label_len == 0 or prev == '-') return false;
            label_len = 0;
        } else if (std.ascii.isAlphanumeric(c) or c == '-') {
            if (label_len == 0 and c == '-') return false;
            label_len += 1;
            if (label_len > 63) return false;
        } else return false;
        prev = c;
    }
    return label_len != 0 and prev != '-';
}

/// Strictly parses `http(s)://host[:port][/path[?query]]`; rejects userinfo,
/// fragments, whitespace, non-ASCII, and CR/LF (`error.CrlfInjection`).
pub fn parseUrl(url: []const u8) Error!Url {
    try checkNoCrlf(url);
    if (url.len == 0 or url.len > max_url_len) return error.InvalidUrl;
    for (url) |c| if (c <= 0x20 or c >= 0x7F) return error.InvalidUrl;
    const scheme: Scheme = if (std.mem.startsWith(u8, url, "https://"))
        .https
    else if (std.mem.startsWith(u8, url, "http://"))
        .http
    else
        return error.InvalidUrl;
    const rest = url[scheme.prefix().len..];

    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];
    const path: []const u8 = if (auth_end == rest.len) "/" else rest[auth_end..];
    if (path[0] != '/') return error.InvalidUrl;
    if (std.mem.indexOfScalar(u8, path, '#') != null) return error.InvalidUrl;
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;

    var host = authority;
    var port = scheme.defaultPort();
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = parsePort(authority[colon + 1 ..]) orelse return error.InvalidUrl;
    }
    if (!isValidHost(host)) return error.InvalidUrl;
    return .{ .scheme = scheme, .host = host, .port = port, .path = path };
}

pub fn validateHeaderValue(value: []const u8) Error!void {
    try checkNoCrlf(value);
    if (value.len > max_header_value_len) return error.InvalidHeader;
    for (value) |c| if ((c < 0x20 and c != '\t') or c >= 0x7F) return error.InvalidHeader;
}

/// Headers the client always emits itself (smuggling / duplication guard).
const reserved_headers = [_][]const u8{
    "host",         "content-length", "transfer-encoding", "connection",
    "content-type", "accept",         "user-agent",        "accept-encoding",
};

pub fn validateHeader(h: Header) Error!void {
    try checkNoCrlf(h.name);
    if (h.name.len == 0 or h.name.len > max_header_name_len) return error.InvalidHeader;
    for (h.name) |c| if (!isTokenChar(c)) return error.InvalidHeader;
    for (reserved_headers) |r| if (std.ascii.eqlIgnoreCase(h.name, r)) return error.InvalidHeader;
    try validateHeaderValue(h.value);
}

const BufWriter = struct {
    buf: []u8,
    len: usize = 0,

    fn put(self: *BufWriter, s: []const u8) error{Overflow}!void {
        if (s.len > self.buf.len - self.len) return error.Overflow;
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }

    fn putDec(self: *BufWriter, value: u64) error{Overflow}!void {
        var tmp: [20]u8 = undefined;
        var i: usize = tmp.len;
        var v = value;
        while (true) {
            i -= 1;
            tmp[i] = '0' + @as(u8, @intCast(v % 10));
            v /= 10;
            if (v == 0) break;
        }
        try self.put(tmp[i..]);
    }

    fn putAll(self: *BufWriter, parts: []const []const u8) error{Overflow}!void {
        for (parts) |p| try self.put(p);
    }

    fn slice(self: *const BufWriter) []const u8 {
        return self.buf[0..self.len];
    }
};

const ParseState = enum { status_line, headers, body_length, body_close, chunk_size, chunk_data, chunk_cr, chunk_lf, trailers, done };

/// Incremental byte-fed HTTP/1.x response decoder writing into a caller buffer.
const HttpParser = struct {
    body: []u8,
    body_len: usize = 0,
    state: ParseState = .status_line,
    line: [max_response_line_bytes]u8 = undefined,
    line_len: usize = 0,
    head_bytes: usize = 0,
    status_code: u16 = 0,
    content_length: ?u64 = null,
    chunked: bool = false,
    remaining: u64 = 0,
    ct_buf: [max_content_type_len]u8 = @splat(0),
    ct_len: u8 = 0,

    fn isDone(self: *const HttpParser) bool {
        return self.state == .done;
    }

    fn feed(self: *HttpParser, b: u8) Error!void {
        switch (self.state) {
            .status_line, .headers, .chunk_size, .trailers => try self.feedLine(b),
            .body_length, .chunk_data => {
                try self.append(b);
                self.remaining -= 1;
                if (self.remaining == 0) self.state = if (self.state == .chunk_data) .chunk_cr else .done;
            },
            .body_close => try self.append(b),
            .chunk_cr => {
                if (b != '\r') return error.MalformedResponse;
                self.state = .chunk_lf;
            },
            .chunk_lf => {
                if (b != '\n') return error.MalformedResponse;
                self.state = .chunk_size;
            },
            .done => {},
        }
    }

    fn append(self: *HttpParser, b: u8) Error!void {
        if (self.body_len >= self.body.len) return error.BufferTooSmall;
        self.body[self.body_len] = b;
        self.body_len += 1;
    }

    fn feedLine(self: *HttpParser, b: u8) Error!void {
        if (self.state != .chunk_size) {
            self.head_bytes += 1;
            if (self.head_bytes > max_response_head_bytes) return error.ResponseTooLarge;
        }
        if (b != '\n') {
            if (self.line_len >= self.line.len) return error.ResponseTooLarge;
            self.line[self.line_len] = b;
            self.line_len += 1;
            return;
        }
        var text: []const u8 = self.line[0..self.line_len];
        self.line_len = 0;
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        for (text) |c| if ((c < 0x20 and c != '\t') or c == 0x7F) return error.MalformedResponse;
        switch (self.state) {
            .status_line => try self.onStatusLine(text),
            .headers => if (text.len == 0) try self.onHeadersEnd() else try self.onHeader(text),
            .chunk_size => try self.onChunkSize(text),
            .trailers => if (text.len == 0) {
                self.state = .done;
            },
            else => unreachable,
        }
    }

    fn onStatusLine(self: *HttpParser, text: []const u8) Error!void {
        if (text.len < 12) return error.MalformedResponse;
        if (!std.mem.startsWith(u8, text, "HTTP/1.1 ") and !std.mem.startsWith(u8, text, "HTTP/1.0 ")) {
            return error.MalformedResponse;
        }
        if (text.len > 12 and text[12] != ' ') return error.MalformedResponse;
        var code: u16 = 0;
        for (text[9..12]) |c| {
            if (c < '0' or c > '9') return error.MalformedResponse;
            code = code * 10 + (c - '0');
        }
        if (code < 100 or code > 599) return error.MalformedResponse;
        self.status_code = code;
        self.content_length = null;
        self.chunked = false;
        self.ct_len = 0;
        self.state = .headers;
    }

    fn onHeader(self: *HttpParser, text: []const u8) Error!void {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.MalformedResponse;
        const name = text[0..colon];
        if (name.len == 0) return error.MalformedResponse;
        for (name) |c| if (!isTokenChar(c)) return error.MalformedResponse;
        const value = std.mem.trim(u8, text[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const n = parseDecimalU64(value) orelse return error.MalformedResponse;
            if (self.content_length) |prev| {
                if (prev != n) return error.MalformedResponse;
            }
            self.content_length = n;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) return error.UnsupportedTransferEncoding;
            self.chunked = true;
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            const n = @min(value.len, self.ct_buf.len);
            @memcpy(self.ct_buf[0..n], value[0..n]);
            self.ct_len = @intCast(n);
        }
    }

    fn onHeadersEnd(self: *HttpParser) Error!void {
        if (self.status_code < 200) {
            self.state = .status_line; // 1xx interim response (e.g. 100 Continue)
            return;
        }
        if (self.status_code == 204 or self.status_code == 304) {
            self.state = .done;
            return;
        }
        if (self.chunked) {
            if (self.content_length != null) return error.MalformedResponse;
            self.state = .chunk_size;
            return;
        }
        if (self.content_length) |n| {
            if (n > self.body.len - self.body_len) return error.BufferTooSmall;
            self.remaining = n;
            self.state = if (n == 0) .done else .body_length;
            return;
        }
        self.state = .body_close;
    }

    fn onChunkSize(self: *HttpParser, text: []const u8) Error!void {
        const end = std.mem.indexOfScalar(u8, text, ';') orelse text.len;
        const digits = std.mem.trim(u8, text[0..end], " \t");
        if (digits.len == 0 or digits.len > 8) return error.MalformedResponse;
        var size: u64 = 0;
        for (digits) |c| size = size * 16 + (hexValue(c) orelse return error.MalformedResponse);
        if (size == 0) {
            self.state = .trailers;
            return;
        }
        if (size > self.body.len - self.body_len) return error.BufferTooSmall;
        self.remaining = size;
        self.state = .chunk_data;
    }

    fn finishOnClose(self: *HttpParser) Error!void {
        switch (self.state) {
            .done => {},
            .body_close => self.state = .done,
            else => return error.ConnectionClosed,
        }
    }

    fn response(self: *const HttpParser) Response {
        var r: Response = .{
            .status_code = self.status_code,
            .body = self.body[0..self.body_len],
            .content_length = self.content_length,
            .chunked = self.chunked,
            .content_type_len = self.ct_len,
        };
        @memcpy(r.content_type_buf[0..self.ct_len], self.ct_buf[0..self.ct_len]);
        return r;
    }
};

fn parseIpdLen(fields: []const u8) Error!usize {
    if (std.mem.indexOfScalar(u8, fields, '"') != null) return error.MalformedResponse;
    const start = if (std.mem.lastIndexOfScalar(u8, fields, ',')) |i| i + 1 else 0;
    const n = parseDecimalU64(fields[start..]) orelse return error.MalformedResponse;
    if (n == 0 or n > max_ipd_bytes) return error.MalformedResponse;
    return @intCast(n);
}

/// ESP-AT receive framing: status lines, `>` prompt, and `+IPD,<len>:` payloads.
const RxPump = struct {
    line: [48]u8 = undefined,
    line_len: usize = 0,
    ipd_remaining: usize = 0,
    ok: bool = false,
    err: bool = false,
    already: bool = false,
    prompt: bool = false,
    send_ok: bool = false,
    send_fail: bool = false,
    closed: bool = false,

    fn clearFlags(self: *RxPump) void {
        const closed = self.closed;
        self.* = .{ .line = self.line, .line_len = self.line_len, .ipd_remaining = self.ipd_remaining, .closed = closed };
    }

    fn feed(self: *RxPump, b: u8, parser: ?*HttpParser) Error!void {
        if (self.ipd_remaining > 0) {
            self.ipd_remaining -= 1;
            if (parser) |p| try p.feed(b);
            return;
        }
        if (b == '\n') return self.endLine();
        if (self.line_len == 0 and b == '>') {
            self.prompt = true;
            return;
        }
        if (self.line_len < self.line.len) self.line[self.line_len] = b;
        self.line_len +|= 1;
        if (b == ':' and self.line_len <= self.line.len and std.mem.startsWith(u8, self.line[0..self.line_len], "+IPD,")) {
            const fields = self.line[5 .. self.line_len - 1];
            self.line_len = 0;
            self.ipd_remaining = try parseIpdLen(fields);
        }
    }

    fn endLine(self: *RxPump) void {
        const overflow = self.line_len > self.line.len;
        var text: []const u8 = self.line[0..@min(self.line_len, self.line.len)];
        self.line_len = 0;
        if (overflow) return;
        if (text.len > 0 and text[text.len - 1] == '\r') text = text[0 .. text.len - 1];
        if (std.mem.eql(u8, text, "OK")) {
            self.ok = true;
        } else if (std.mem.eql(u8, text, "ERROR") or std.mem.eql(u8, text, "FAIL")) {
            self.err = true;
        } else if (std.mem.eql(u8, text, "SEND OK")) {
            self.send_ok = true;
        } else if (std.mem.eql(u8, text, "SEND FAIL")) {
            self.send_fail = true;
        } else if (std.mem.eql(u8, text, "ALREADY CONNECTED")) {
            self.already = true;
        } else if (std.mem.eql(u8, text, "CLOSED") or std.mem.endsWith(u8, text, ",CLOSED")) {
            self.closed = true;
        }
    }
};

pub const Config = struct {
    /// Millisecond budgets (used when the transport provides `nowMsFn`).
    connect_timeout_ms: u32 = 10_000,
    io_timeout_ms: u32 = 15_000,
    close_timeout_ms: u32 = 2_000,
    request_timeout_ms: u32 = 60_000,
    /// Poll budgets (used when the transport has no clock, e.g. host mocks).
    idle_poll_limit: u32 = 50_000,
    total_poll_limit: u32 = 5_000_000,
    user_agent: []const u8 = default_user_agent,
};

const Want = enum { ok_or_err, prompt, send_result, http_done };

/// Zero-heap single-connection HTTP/1.1 client over ESP-AT sockets.
pub const HttpClient = struct {
    transport: ?AtTransport = null,
    config: Config = .{},
    head_buf: [max_request_head_bytes]u8 = @splat(0),
    pump: RxPump = .{},
    polls_used: u32 = 0,
    request_start_ms: ?u64 = null,

    pub fn init(transport: ?AtTransport, config: Config) HttpClient {
        return .{ .transport = transport, .config = config };
    }

    /// Zero-copy in-place initializer (avoids ~1.1 KiB by-value stack copy on Cortex-M85).
    pub fn initInPlace(self: *HttpClient, transport: ?AtTransport, config: Config) void {
        self.transport = transport;
        self.config = config;
        self.pump = .{};
        self.polls_used = 0;
        self.request_start_ms = null;
    }

    pub fn attach(self: *HttpClient, transport: ?AtTransport) void {
        self.transport = transport;
        self.pump = .{};
    }

    pub fn isOnline(self: *const HttpClient) bool {
        const xport = self.transport orelse return false;
        return xport.online();
    }

    /// Selects ESP-AT single-connection, normal-transfer, plain `+IPD,<len>:` framing.
    pub fn prepareLink(self: *HttpClient) Error!void {
        if (self.transport == null) return error.NotAttached;
        const cmds = [_][]const u8{ "AT+CIPMUX=0", "AT+CIPMODE=0", "AT+CIPDINFO=0" };
        self.beginBudget();
        self.pump = .{};
        for (cmds) |cmd| try self.command(cmd, self.config.io_timeout_ms, null);
    }

    pub fn get(self: *HttpClient, url: []const u8, headers: []const Header, resp_buf: []u8) Error!Response {
        return self.request(.{ .method = .get, .url = url, .headers = headers }, resp_buf);
    }

    pub fn put(self: *HttpClient, url: []const u8, headers: []const Header, content_type: []const u8, body: []const u8, resp_buf: []u8) Error!Response {
        return self.request(.{ .method = .put, .url = url, .headers = headers, .content_type = content_type, .body = body }, resp_buf);
    }

    pub fn post(self: *HttpClient, url: []const u8, headers: []const Header, content_type: []const u8, body: []const u8, resp_buf: []u8) Error!Response {
        return self.request(.{ .method = .post, .url = url, .headers = headers, .content_type = content_type, .body = body }, resp_buf);
    }

    /// Validates, connects (`"TCP"` / `"SSL"`), sends, decodes, and closes.
    /// Non-2xx statuses are returned as a `Response`; check `isSuccess()`.
    pub fn request(self: *HttpClient, req: Request, resp_buf: []u8) Error!Response {
        const xport = self.transport orelse return error.NotAttached;
        defer @memset(&self.head_buf, 0);
        const url = try parseUrl(req.url);
        const head = try self.buildHead(req, url);
        if (!xport.online()) return error.Offline;

        self.beginBudget();
        var parser: HttpParser = .{ .body = resp_buf };
        try self.connect(url);
        const outcome = self.transfer(head, req.body, &parser);
        if (!self.pump.closed) self.closeSocket();
        try outcome;
        return parser.response();
    }

    fn buildHead(self: *HttpClient, req: Request, url: Url) Error![]const u8 {
        for (req.headers) |h| try validateHeader(h);
        if (req.content_type) |ct| try validateHeaderValue(ct);
        if (req.accept) |a| try validateHeaderValue(a);
        try validateHeaderValue(self.config.user_agent);
        if (req.method == .get and req.body.len != 0) return error.InvalidArgument;
        if (req.body.len > max_request_body_bytes) return error.RequestTooLarge;
        var w: BufWriter = .{ .buf = &self.head_buf };
        writeHead(&w, req, url, self.config.user_agent) catch return error.RequestTooLarge;
        return w.slice();
    }

    fn writeHead(w: *BufWriter, req: Request, url: Url, user_agent: []const u8) error{Overflow}!void {
        try w.putAll(&.{ req.method.token(), " ", url.path, " HTTP/1.1\r\nHost: ", url.host });
        if (url.port != url.scheme.defaultPort()) {
            try w.put(":");
            try w.putDec(url.port);
        }
        try w.putAll(&.{ "\r\nUser-Agent: ", user_agent, "\r\nAccept: ", req.accept orelse "*/*" });
        try w.put("\r\nAccept-Encoding: identity\r\nConnection: close\r\n");
        if (req.method != .get) {
            if (req.content_type) |ct| try w.putAll(&.{ "Content-Type: ", ct, "\r\n" });
            try w.put("Content-Length: ");
            try w.putDec(req.body.len);
            try w.put("\r\n");
        }
        for (req.headers) |h| try w.putAll(&.{ h.name, ": ", h.value, "\r\n" });
        try w.put("\r\n");
    }

    fn beginBudget(self: *HttpClient) void {
        self.polls_used = 0;
        self.request_start_ms = if (self.transport) |x| x.nowMs() else null;
    }

    fn connect(self: *HttpClient, url: Url) Error!void {
        var buf: [max_host_len + 48]u8 = undefined;
        var w: BufWriter = .{ .buf = &buf };
        w.putAll(&.{ "AT+CIPSTART=\"", url.scheme.socketType(), "\",\"", url.host, "\"," }) catch return error.InvalidUrl;
        w.putDec(url.port) catch return error.InvalidUrl;

        self.pump = .{};
        var attempt: u8 = 0;
        while (true) : (attempt += 1) {
            self.command(w.slice(), self.config.connect_timeout_ms, null) catch |err| {
                if (err != error.CommandRejected) return err;
                if (self.pump.already and attempt == 0) {
                    self.closeSocket(); // stale socket from an aborted request
                    self.pump = .{};
                    continue;
                }
                return error.ConnectFailed;
            };
            self.pump.closed = false;
            return;
        }
    }

    fn transfer(self: *HttpClient, head: []const u8, body: []const u8, parser: *HttpParser) Error!void {
        self.sendAll(head, body, parser) catch |err| {
            // A server may answer early (e.g. 413) and close before the body is sent.
            if (!parser.isDone()) return err;
        };
        try self.waitFor(.http_done, self.config.io_timeout_ms, parser);
        if (!parser.isDone()) try parser.finishOnClose();
    }

    fn sendAll(self: *HttpClient, head: []const u8, body: []const u8, parser: *HttpParser) Error!void {
        try self.cipsend(head, parser);
        var off: usize = 0;
        while (off < body.len) {
            const n = @min(body.len - off, max_cipsend_bytes);
            try self.cipsend(body[off..][0..n], parser);
            off += n;
        }
    }

    fn cipsend(self: *HttpClient, data: []const u8, parser: *HttpParser) Error!void {
        const xport = self.transport orelse return error.NotAttached;
        var buf: [32]u8 = undefined;
        var w: BufWriter = .{ .buf = &buf };
        w.put("AT+CIPSEND=") catch unreachable;
        w.putDec(data.len) catch unreachable;
        w.put("\r\n") catch unreachable;

        self.pump.clearFlags();
        try xport.writeAll(w.slice());
        try self.waitFor(.prompt, self.config.io_timeout_ms, parser);
        if (!self.pump.prompt) return if (self.pump.closed) error.ConnectionClosed else error.SendFailed;

        self.pump.clearFlags();
        try xport.writeAll(data);
        try self.waitFor(.send_result, self.config.io_timeout_ms, parser);
        if (!self.pump.send_ok) return if (self.pump.closed) error.ConnectionClosed else error.SendFailed;
    }

    fn command(self: *HttpClient, cmd: []const u8, timeout_ms: u32, parser: ?*HttpParser) Error!void {
        const xport = self.transport orelse return error.NotAttached;
        self.pump.clearFlags();
        try xport.writeAll(cmd);
        try xport.writeAll("\r\n");
        try self.waitFor(.ok_or_err, timeout_ms, parser);
        if (!self.pump.ok) return error.CommandRejected;
    }

    /// Best-effort `AT+CIPCLOSE` with a fresh, short budget; errors are ignored.
    fn closeSocket(self: *HttpClient) void {
        self.beginBudget();
        self.command("AT+CIPCLOSE", self.config.close_timeout_ms, null) catch {};
        self.pump.closed = true;
    }

    fn satisfied(self: *const HttpClient, want: Want, parser: ?*const HttpParser) bool {
        const p = &self.pump;
        return switch (want) {
            .ok_or_err => p.ok or p.err,
            .prompt => p.prompt or p.err or p.closed,
            .send_result => p.send_ok or p.send_fail or p.err or p.closed,
            .http_done => p.closed or (if (parser) |hp| hp.isDone() else true),
        };
    }

    fn waitFor(self: *HttpClient, want: Want, timeout_ms: u32, parser: ?*HttpParser) Error!void {
        const xport = self.transport orelse return error.NotAttached;
        var idle: u32 = 0;
        var last_ms: ?u64 = xport.nowMs();
        var tmp: [64]u8 = undefined;
        while (!self.satisfied(want, parser)) {
            const n = try xport.read(&tmp);
            var first_err: ?Error = null; // keep framing in sync after a decode error
            for (tmp[0..n]) |b| self.pump.feed(b, if (first_err == null) parser else null) catch |e| {
                if (first_err == null) first_err = e;
            };
            if (first_err) |e| return e;

            // Always enforce hard monotonic poll caps even when `nowMs()` returns a
            // non-null stagnant cached timestamp so a stalled ESP32-C6 response can
            // never deadlock CPU0.
            self.polls_used +|= 1;
            if (self.polls_used >= self.config.total_poll_limit) return error.Timeout;
            idle = if (n != 0) 0 else idle + 1;
            if (idle >= self.config.idle_poll_limit) return error.Timeout;

            if (xport.nowMs()) |now| {
                if (n != 0 or last_ms == null) last_ms = now;
                if (now -% last_ms.? >= timeout_ms) return error.Timeout;
                if (self.request_start_ms) |start| {
                    if (now -% start >= self.config.request_timeout_ms) return error.Timeout;
                }
            }
        }
    }
};

fn joinParts(out: []u8, parts: []const []const u8) Error![]const u8 {
    var w: BufWriter = .{ .buf = out };
    for (parts) |p| w.put(p) catch return error.InvalidUrl;
    return w.slice();
}

fn trimTrailingSlash(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and s[end - 1] == '/') end -= 1;
    return s[0..end];
}

/// KOSync (`koreader-sync-server`) vendor media type.
pub const kosync_accept: []const u8 = "application/vnd.koreader.v1+json";

/// Runtime-supplied KOSync credentials (never stored or logged by this module).
/// `user` -> `x-auth-user`; `key` -> `x-auth-key` (MD5 hex of the password per KOSync).
pub const KosyncAuth = struct { user: []const u8, key: []const u8 };

/// KOReader partial-MD5 / file-hash document id (`[A-Za-z0-9_-]{1,64}`).
pub fn isValidDocumentHash(doc: []const u8) bool {
    if (doc.len == 0 or doc.len > 64) return false;
    for (doc) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

/// Ready-to-bind KOSync transport for `reader/sync_protocol.zig`:
/// `putProgress(encodeKosyncJson(..))` and `decodeKosyncJson(getProgress(..).body)`.
pub const KosyncHttp = struct {
    client: *HttpClient,
    /// e.g. `https://sync.example.invalid` (optional path prefix, no query).
    base_url: []const u8,
    auth: KosyncAuth,

    /// `GET {base}/syncs/progress/{doc_hash}`.
    pub fn getProgress(self: KosyncHttp, doc_hash: []const u8, resp_buf: []u8) Error!Response {
        if (!isValidDocumentHash(doc_hash)) return error.InvalidArgument;
        var url_buf: [max_url_len]u8 = undefined;
        const url = try joinParts(&url_buf, &.{ trimTrailingSlash(self.base_url), "/syncs/progress/", doc_hash });
        return self.send(.get, url, "", resp_buf);
    }

    /// `PUT {base}/syncs/progress` (the document hash travels inside the JSON body).
    pub fn putProgress(self: KosyncHttp, progress_json: []const u8, resp_buf: []u8) Error!Response {
        if (progress_json.len == 0) return error.InvalidArgument;
        var url_buf: [max_url_len]u8 = undefined;
        const url = try joinParts(&url_buf, &.{ trimTrailingSlash(self.base_url), "/syncs/progress" });
        return self.send(.put, url, progress_json, resp_buf);
    }

    /// `GET {base}/users/auth` credential check (`200` = authorized).
    pub fn authorize(self: KosyncHttp, resp_buf: []u8) Error!Response {
        var url_buf: [max_url_len]u8 = undefined;
        const url = try joinParts(&url_buf, &.{ trimTrailingSlash(self.base_url), "/users/auth" });
        return self.send(.get, url, "", resp_buf);
    }

    fn send(self: KosyncHttp, method: Method, url: []const u8, body: []const u8, resp_buf: []u8) Error!Response {
        if (self.auth.user.len == 0 or self.auth.key.len == 0) return error.InvalidHeader;
        const headers = [_]Header{ .{ .name = "x-auth-user", .value = self.auth.user }, .{ .name = "x-auth-key", .value = self.auth.key } };
        const ct: ?[]const u8 = if (method == .get) null else "application/json";
        return self.client.request(.{ .method = method, .url = url, .headers = &headers, .accept = kosync_accept, .content_type = ct, .body = body }, resp_buf);
    }
};

pub const opds_accept: []const u8 = "application/atom+xml;profile=opds-catalog, application/atom+xml;q=0.9, application/xml;q=0.8";

/// `GET` an OPDS 1.2 Atom catalog; feed `resp.body` to `sync_protocol.parseOpdsAtomFeed`.
/// `authorization` is an optional runtime `Authorization` value (e.g. `Basic ...`).
pub fn fetchOpdsFeed(client: *HttpClient, url: []const u8, authorization: ?[]const u8, resp_buf: []u8) Error!Response {
    var hdr: [1]Header = undefined;
    var n: usize = 0;
    if (authorization) |a| {
        hdr[0] = .{ .name = "Authorization", .value = a };
        n = 1;
    }
    return client.request(.{ .method = .get, .url = url, .headers = hdr[0..n], .accept = opds_accept }, resp_buf);
}

/// Resolves an OPDS `href` (absolute, `//host`, `/path`, or relative) against the
/// feed URL into `out`, returning a validated absolute URL.
pub fn resolveHref(base_url: []const u8, href: []const u8, out: []u8) Error![]const u8 {
    const base = try parseUrl(base_url);
    try checkNoCrlf(href);
    if (href.len == 0) return error.InvalidUrl;
    var w: BufWriter = .{ .buf = out };
    writeResolved(&w, base, href) catch return error.InvalidUrl;
    _ = try parseUrl(w.slice());
    return w.slice();
}

fn writeResolved(w: *BufWriter, base: Url, href: []const u8) error{Overflow}!void {
    if (std.mem.startsWith(u8, href, "http://") or std.mem.startsWith(u8, href, "https://")) return w.put(href);
    if (std.mem.startsWith(u8, href, "//")) return w.putAll(&.{ base.scheme.prefix()[0 .. base.scheme.prefix().len - 2], href });
    try w.putAll(&.{ base.scheme.prefix(), base.host });
    if (base.port != base.scheme.defaultPort()) {
        try w.put(":");
        try w.putDec(base.port);
    }
    if (href[0] != '/') {
        const path_only = base.path[0 .. std.mem.indexOfScalar(u8, base.path, '?') orelse base.path.len];
        try w.put(path_only[0 .. (std.mem.lastIndexOfScalar(u8, path_only, '/') orelse 0) + 1]);
    }
    try w.put(href);
}

/// `POST` JSON with an optional `Authorization: Bearer <api_key>` header.
pub fn postJson(client: *HttpClient, url: []const u8, api_key: []const u8, content_type: []const u8, body: []const u8, resp_buf: []u8) Error!Response {
    var auth_buf: [max_header_value_len]u8 = undefined;
    var hdr: [1]Header = undefined;
    var n: usize = 0;
    if (api_key.len != 0) {
        try validateHeaderValue(api_key);
        const value = joinParts(&auth_buf, &.{ "Bearer ", api_key }) catch return error.InvalidHeader;
        hdr[0] = .{ .name = "Authorization", .value = value };
        n = 1;
    }
    return client.request(.{ .method = .post, .url = url, .headers = hdr[0..n], .content_type = content_type, .accept = "application/json", .body = body }, resp_buf);
}

/// Builds a `reader/translate_bridge.zig` `TranslateHttpHook` (passed as `Hook`)
/// backed by an `HttpClient`, without importing the reader module:
/// `TranslateHookAdapter(translate_bridge.TranslateHttpHook).hook(&client)`.
/// Any complete HTTP response maps to `.ok` (the bridge checks `status_code`).
pub fn TranslateHookAdapter(comptime Hook: type) type {
    const PostFn = @typeInfo(@FieldType(Hook, "post_json")).pointer.child;
    const fn_info = @typeInfo(PostFn).@"fn";
    const Req = fn_info.param_types[1].?;
    const Resp = fn_info.return_type.?;
    return struct {
        pub fn hook(client: *HttpClient) Hook {
            return .{ .ctx = client, .is_online = &isOnline, .post_json = &post };
        }

        fn isOnline(ctx: ?*anyopaque) bool {
            const raw = ctx orelse return false;
            const client: *HttpClient = @ptrCast(@alignCast(raw));
            return client.isOnline();
        }

        fn post(ctx: ?*anyopaque, req: Req, resp_buf: []u8) Resp {
            const raw = ctx orelse return .{ .outcome = .offline };
            const client: *HttpClient = @ptrCast(@alignCast(raw));
            const content_type: []const u8 = if (@hasField(Req, "content_type")) req.content_type else "application/json";
            const resp = postJson(client, req.endpoint, req.api_key, content_type, req.body, resp_buf) catch |err| {
                return .{ .outcome = switch (err) {
                    error.NotAttached, error.Offline => .offline,
                    error.Timeout => .timeout,
                    error.BufferTooSmall => .buffer_too_small,
                    else => .http_error,
                } };
            };
            return .{ .outcome = .ok, .status_code = resp.status_code, .body_len = resp.body.len };
        }
    };
}

test "URL, host, port, and header validation rejects CRLF injection and unsafe input" {
    const u = try parseUrl("https://opds.example.invalid/catalog?page=2");
    try std.testing.expectEqual(Scheme.https, u.scheme);
    try std.testing.expectEqualStrings("opds.example.invalid", u.host);
    try std.testing.expectEqual(@as(u16, 443), u.port);
    try std.testing.expectEqualStrings("/catalog?page=2", u.path);
    const p = try parseUrl("http://sync.example.invalid:7200");
    try std.testing.expectEqual(@as(u16, 7200), p.port);
    try std.testing.expectEqualStrings("/", p.path);
    try std.testing.expectEqualStrings("SSL", Scheme.https.socketType());
    try std.testing.expectEqualStrings("TCP", Scheme.http.socketType());

    const bad = [_][]const u8{
        "ftp://example.invalid/",        "http://",                   "http:///path",
        "http://user@example.invalid/",  "http://example.invalid:0/", "http://example.invalid:70000/",
        "http://example.invalid/a#frag", "http://exa mple.invalid/",  "http://-bad.example.invalid/",
        "http://bad-.example.invalid/",  "http://a..b/",              "http://example.invalid?x",
        "http://example.invalid:/",      "http://ex\"ample.invalid/", "",
    };
    for (bad) |s| try std.testing.expectError(error.InvalidUrl, parseUrl(s));
    try std.testing.expectError(error.CrlfInjection, parseUrl("http://example.invalid/\r\nX-Evil: 1"));
    var long: [max_url_len + 8]u8 = @splat('a');
    @memcpy(long[0..8], "http://a");
    try std.testing.expectError(error.InvalidUrl, parseUrl(&long));

    try validateHeader(.{ .name = "x-auth-user", .value = "reader" });
    try std.testing.expectError(error.CrlfInjection, validateHeader(.{ .name = "X-A", .value = "v\r\nHost: evil" }));
    try std.testing.expectError(error.CrlfInjection, validateHeader(.{ .name = "X-A\n", .value = "v" }));
    try std.testing.expectError(error.InvalidHeader, validateHeader(.{ .name = "Host", .value = "evil" }));
    try std.testing.expectError(error.InvalidHeader, validateHeader(.{ .name = "Content-Length", .value = "0" }));
    try std.testing.expectError(error.InvalidHeader, validateHeader(.{ .name = "Bad Name", .value = "v" }));
    try std.testing.expectError(error.InvalidHeader, validateHeader(.{ .name = "X-A", .value = "nul\x00" }));
    try std.testing.expect(isValidDocumentHash("0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!isValidDocumentHash("../etc"));
    try std.testing.expect(!isValidDocumentHash(""));
}

const MockEsp = struct {
    rx: [16384]u8 = undefined,
    rx_len: usize = 0,
    rx_pos: usize = 0,
    cmd: [384]u8 = undefined,
    cmd_len: usize = 0,
    data_expect: usize = 0,
    req: [8192]u8 = undefined,
    req_len: usize = 0,
    http_response: []const u8 = "",
    ipd_chunk: usize = 64,
    read_chunk: usize = 7,
    close_after: bool = true,
    online: bool = true,
    silent: bool = false,
    stall_send: bool = false,
    reject_connect: bool = false,
    already_once: bool = false,
    reply_after_head: bool = false,
    raw_rx_after_send: ?[]const u8 = null,
    connected: bool = false,
    responded: bool = false,
    start_line: [384]u8 = undefined,
    start_len: usize = 0,
    writes: usize = 0,
    close_cmds: usize = 0,
    cipsends: usize = 0,
    clock_ms: u64 = 0,

    fn transport(self: *MockEsp) AtTransport {
        return .{ .ptr = self, .writeFn = &write, .readFn = &read, .isOnlineFn = &isOnline };
    }

    fn clockedTransport(self: *MockEsp) AtTransport {
        var t = self.transport();
        t.nowMsFn = &nowMs;
        return t;
    }

    fn nextExchange(self: *MockEsp, response: []const u8) void {
        self.http_response = response;
        self.responded = false;
        self.req_len = 0;
    }

    fn write(raw: *anyopaque, data: []const u8) Error!usize {
        const self: *MockEsp = @ptrCast(@alignCast(raw));
        self.writes += data.len;
        for (data) |b| self.onByte(b);
        return data.len;
    }

    fn read(raw: *anyopaque, out: []u8) Error!usize {
        const self: *MockEsp = @ptrCast(@alignCast(raw));
        const n = @min(out.len, self.read_chunk, self.rx_len - self.rx_pos);
        @memcpy(out[0..n], self.rx[self.rx_pos..][0..n]);
        self.rx_pos += n;
        return n;
    }

    fn isOnline(raw: *anyopaque) bool {
        const self: *MockEsp = @ptrCast(@alignCast(raw));
        return self.online;
    }

    fn nowMs(raw: *anyopaque) u64 {
        const self: *MockEsp = @ptrCast(@alignCast(raw));
        self.clock_ms += 50;
        return self.clock_ms;
    }

    fn queue(self: *MockEsp, s: []const u8) void {
        if (self.rx_pos == self.rx_len) {
            self.rx_pos = 0;
            self.rx_len = 0;
        }
        @memcpy(self.rx[self.rx_len..][0..s.len], s);
        self.rx_len += s.len;
    }

    fn onByte(self: *MockEsp, b: u8) void {
        if (self.data_expect > 0) {
            self.req[self.req_len] = b;
            self.req_len += 1;
            self.data_expect -= 1;
            if (self.data_expect == 0) self.onDataDone();
            return;
        }
        if (b == '\n') {
            const line = std.mem.trimEnd(u8, self.cmd[0..self.cmd_len], "\r");
            self.cmd_len = 0;
            self.onCommand(line);
            return;
        }
        if (self.cmd_len < self.cmd.len) {
            self.cmd[self.cmd_len] = b;
            self.cmd_len += 1;
        }
    }

    fn onCommand(self: *MockEsp, line: []const u8) void {
        if (self.silent) return;
        if (std.mem.startsWith(u8, line, "AT+CIPSTART=")) {
            @memcpy(self.start_line[0..line.len], line);
            self.start_len = line.len;
            if (self.already_once) {
                self.already_once = false;
                self.connected = true;
                return self.queue("ALREADY CONNECTED\r\n\r\nERROR\r\n");
            }
            if (self.reject_connect) return self.queue("ERROR\r\nCLOSED\r\n");
            self.connected = true;
            self.queue("CONNECT\r\n\r\nOK\r\n");
        } else if (std.mem.startsWith(u8, line, "AT+CIPSEND=")) {
            if (self.stall_send) return;
            if (!self.connected) return self.queue("\r\nERROR\r\n");
            self.data_expect = std.fmt.parseInt(usize, line[11..], 10) catch 0;
            self.cipsends += 1;
            self.queue("\r\nOK\r\n\r\n>");
        } else if (std.mem.eql(u8, line, "AT+CIPCLOSE")) {
            self.close_cmds += 1;
            if (self.connected) {
                self.connected = false;
                self.queue("CLOSED\r\n\r\nOK\r\n");
            } else self.queue("\r\nERROR\r\n");
        } else self.queue("\r\nOK\r\n");
    }

    fn onDataDone(self: *MockEsp) void {
        self.queue("\r\nRecv bytes\r\n\r\nSEND OK\r\n");
        if (self.responded or !(self.reply_after_head or requestComplete(self.req[0..self.req_len]))) return;
        self.responded = true;
        if (self.raw_rx_after_send) |raw| return self.queue(raw);
        var off: usize = 0;
        while (off < self.http_response.len) {
            const n = @min(self.ipd_chunk, self.http_response.len - off);
            var hdr: [24]u8 = undefined;
            self.queue(std.fmt.bufPrint(&hdr, "+IPD,{d}:", .{n}) catch unreachable);
            self.queue(self.http_response[off..][0..n]);
            off += n;
        }
        if (self.close_after) {
            self.connected = false;
            self.queue("\r\nCLOSED\r\n");
        }
    }

    fn requestComplete(req: []const u8) bool {
        const end = std.mem.indexOf(u8, req, "\r\n\r\n") orelse return false;
        var cl: usize = 0;
        if (std.mem.indexOf(u8, req[0..end], "Content-Length: ")) |i| {
            const s = req[i + 16 ..];
            const e = std.mem.indexOfScalar(u8, s, '\r') orelse return false;
            cl = std.fmt.parseInt(usize, s[0..e], 10) catch return false;
        }
        return req.len >= end + 4 + cl;
    }

    fn sentRequest(self: *const MockEsp) []const u8 {
        return self.req[0..self.req_len];
    }

    fn startLine(self: *const MockEsp) []const u8 {
        return self.start_line[0..self.start_len];
    }
};

fn expectContains(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing {s}\n", .{needle});
        return error.TestExpectedContains;
    }
}

const opds_xml =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<feed xmlns="http://www.w3.org/2005/Atom">
    \\  <title>Example Catalog</title>
    \\  <entry><title>Book</title><id>urn:x:1</id>
    \\    <link rel="http://opds-spec.org/acquisition" href="/dl/book.epub" type="application/epub+zip"/>
    \\  </entry>
    \\</feed>
;

test "OPDS GET over SSL socket decodes Content-Length Atom XML across fragmented +IPD frames" {
    var resp_text: [1024]u8 = undefined;
    const resp_bytes = try std.fmt.bufPrint(&resp_text, "HTTP/1.1 200 OK\r\nContent-Type: application/atom+xml;profile=opds-catalog\r\nContent-Length: {d}\r\n\r\n{s}", .{ opds_xml.len, opds_xml });
    var mock: MockEsp = .{ .http_response = resp_bytes, .ipd_chunk = 13, .read_chunk = 7 };
    var client = HttpClient.init(mock.transport(), .{});
    var buf: [1024]u8 = undefined;
    const resp = try fetchOpdsFeed(&client, "https://opds.example.invalid/catalog", null, &buf);

    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    try std.testing.expect(resp.isSuccess());
    try std.testing.expectEqualStrings(opds_xml, resp.body);
    try std.testing.expectEqualStrings("application/atom+xml;profile=opds-catalog", resp.contentType());
    try std.testing.expectEqualStrings("AT+CIPSTART=\"SSL\",\"opds.example.invalid\",443", mock.startLine());
    const sent = mock.sentRequest();
    try expectContains(sent, "GET /catalog HTTP/1.1\r\nHost: opds.example.invalid\r\n");
    try expectContains(sent, "Accept: application/atom+xml;profile=opds-catalog");
    try expectContains(sent, "Connection: close\r\n");
    try std.testing.expect(std.mem.indexOf(u8, sent, "Content-Length") == null);
    try std.testing.expectEqual(@as(usize, 1), mock.close_cmds);
    for (client.head_buf) |b| try std.testing.expectEqual(@as(u8, 0), b);

    var out: [max_url_len]u8 = undefined;
    try std.testing.expectEqualStrings("https://opds.example.invalid/dl/book.epub", try resolveHref("https://opds.example.invalid/catalog", "/dl/book.epub", &out));
    try std.testing.expectEqualStrings("http://cdn.example.invalid:8080/opds/next.xml", try resolveHref("http://cdn.example.invalid:8080/opds/root.xml?q=1", "next.xml", &out));
    try std.testing.expectEqualStrings("https://img.example.invalid/c.jpg", try resolveHref("https://opds.example.invalid/", "//img.example.invalid/c.jpg", &out));
    try std.testing.expectEqualStrings("http://other.example.invalid/x", try resolveHref("https://opds.example.invalid/", "http://other.example.invalid/x", &out));
    try std.testing.expectError(error.CrlfInjection, resolveHref("https://opds.example.invalid/", "/a\r\nb", &out));
}

test "KOSync PUT then GET progress with auth headers, Content-Length and chunked JSON" {
    const put_json = "{\"document\":\"0123456789abcdef0123456789abcdef\",\"progress\":\"p.42\",\"percentage\":0.42,\"device\":\"ra8\"}";
    const put_reply = "{\"document\":\"0123456789abcdef0123456789abcdef\",\"timestamp\":17}";
    var mock: MockEsp = .{ .close_after = false, .read_chunk = 11 };
    mock.nextExchange("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " ++
        std.fmt.comptimePrint("{d}", .{put_reply.len}) ++ "\r\n\r\n" ++ put_reply);
    var client = HttpClient.init(mock.transport(), .{});
    const kosync: KosyncHttp = .{
        .client = &client,
        .base_url = "http://sync.example.invalid:7200/",
        .auth = .{ .user = "reader", .key = "5f4dcc3b5aa765d61d8327deb882cf99" },
    };
    var buf: [512]u8 = undefined;
    const put_resp = try kosync.putProgress(put_json, &buf);
    try std.testing.expectEqual(@as(u16, 200), put_resp.status_code);
    try std.testing.expect(std.mem.endsWith(u8, put_resp.body, "\"timestamp\":17}"));
    try std.testing.expectEqual(@as(usize, 1), mock.close_cmds);
    try std.testing.expectEqualStrings("AT+CIPSTART=\"TCP\",\"sync.example.invalid\",7200", mock.startLine());
    var sent = mock.sentRequest();
    try expectContains(sent, "PUT /syncs/progress HTTP/1.1\r\nHost: sync.example.invalid:7200\r\n");
    try expectContains(sent, "Accept: application/vnd.koreader.v1+json\r\n");
    try expectContains(sent, "Content-Type: application/json\r\n");
    try expectContains(sent, "x-auth-user: reader\r\nx-auth-key: 5f4dcc3b5aa765d61d8327deb882cf99\r\n\r\n");
    try std.testing.expect(std.mem.endsWith(u8, sent, put_json));

    const get_body = "{\"document\":\"0123456789abcdef0123456789abcdef\",\"percentage\":0.5,\"progress\":\"p.50\",\"device\":\"kobo\",\"timestamp\":1700000000}";
    mock.nextExchange("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "20\r\n" ++ get_body[0..32] ++ "\r\n" ++
        "1a;ext=1\r\n" ++ get_body[32..58] ++ "\r\n" ++
        std.fmt.comptimePrint("{x}", .{get_body.len - 58}) ++ "\r\n" ++ get_body[58..] ++ "\r\n" ++
        "0\r\nX-Trailer: done\r\n\r\n");
    const get_resp = try kosync.getProgress("0123456789abcdef0123456789abcdef", &buf);
    try std.testing.expect(get_resp.chunked);
    try std.testing.expectEqualStrings(get_body, get_resp.body);
    sent = mock.sentRequest();
    try expectContains(sent, "GET /syncs/progress/0123456789abcdef0123456789abcdef HTTP/1.1\r\n");
    try std.testing.expect(std.mem.indexOf(u8, sent, "Content-Type") == null);

    mock.nextExchange("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n");
    const auth_resp = try kosync.authorize(&buf);
    try std.testing.expectEqual(@as(u16, 401), auth_resp.status_code);
    try std.testing.expect(!auth_resp.isSuccess());
    try expectContains(mock.sentRequest(), "GET /users/auth HTTP/1.1\r\n");

    try std.testing.expectError(error.InvalidArgument, kosync.getProgress("../../etc", &buf));
    const no_auth: KosyncHttp = .{ .client = &client, .base_url = kosync.base_url, .auth = .{ .user = "", .key = "" } };
    try std.testing.expectError(error.InvalidHeader, no_auth.getProgress("abc", &buf));
}

test "translate POST via TranslateHookAdapter maps online, ok, offline, and injection outcomes" {
    const Req = struct { endpoint: []const u8, api_key: []const u8, content_type: []const u8 = "application/json", body: []const u8 };
    const Outcome = enum(u8) { ok = 0, offline = 1, timeout = 2, http_error = 3, buffer_too_small = 4 };
    const Resp = struct { outcome: Outcome = .offline, status_code: u16 = 0, body_len: usize = 0 };
    const Hook = struct {
        ctx: ?*anyopaque = null,
        is_online: *const fn (ctx: ?*anyopaque) bool,
        post_json: *const fn (ctx: ?*anyopaque, req: Req, resp_buf: []u8) Resp,
    };

    const reply = "{\"version\":1,\"bubbles\":[{\"id\":1,\"translated\":\"What?!\"}]}";
    var resp_text: [256]u8 = undefined;
    var mock: MockEsp = .{ .http_response = try std.fmt.bufPrint(&resp_text, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ reply.len, reply }) };
    var client = HttpClient.init(mock.transport(), .{});
    const hook = TranslateHookAdapter(Hook).hook(&client);
    try std.testing.expect(hook.is_online(hook.ctx));

    const body = "{\"src\":\"ja\",\"dst\":\"en\",\"image_sha256\":\"00\"}";
    var buf: [256]u8 = undefined;
    const r = hook.post_json(hook.ctx, .{ .endpoint = "https://translate.example.invalid/v1/manga", .api_key = "demo-token", .body = body }, &buf);
    try std.testing.expectEqual(Outcome.ok, r.outcome);
    try std.testing.expectEqual(@as(u16, 200), r.status_code);
    try std.testing.expectEqualStrings(reply, buf[0..r.body_len]);
    const sent = mock.sentRequest();
    try expectContains(sent, "POST /v1/manga HTTP/1.1\r\nHost: translate.example.invalid\r\n");
    try expectContains(sent, "Authorization: Bearer demo-token\r\n");
    try expectContains(sent, std.fmt.comptimePrint("Content-Length: {d}\r\n", .{body.len}));
    try std.testing.expect(std.mem.endsWith(u8, sent, body));

    var small: [8]u8 = undefined;
    mock.nextExchange(mock.http_response);
    try std.testing.expectEqual(Outcome.buffer_too_small, hook.post_json(hook.ctx, .{ .endpoint = "https://translate.example.invalid/", .api_key = "", .body = body }, &small).outcome);

    const writes_before = mock.writes;
    const inj = hook.post_json(hook.ctx, .{ .endpoint = "https://translate.example.invalid/", .api_key = "k\r\nX-Evil: 1", .body = body }, &buf);
    try std.testing.expectEqual(Outcome.http_error, inj.outcome);
    try std.testing.expectEqual(writes_before, mock.writes);

    mock.online = false;
    try std.testing.expect(!hook.is_online(hook.ctx));
    try std.testing.expectEqual(Outcome.offline, hook.post_json(hook.ctx, .{ .endpoint = "https://translate.example.invalid/", .api_key = "", .body = body }, &buf).outcome);
    try std.testing.expectEqual(writes_before, mock.writes);
    const null_hook: Hook = .{ .is_online = hook.is_online, .post_json = hook.post_json };
    try std.testing.expect(!null_hook.is_online(null));
    try std.testing.expectEqual(Outcome.offline, null_hook.post_json(null, .{ .endpoint = "", .api_key = "", .body = "" }, &buf).outcome);
}

test "offline, unattached, CRLF injection, and invalid requests are rejected before any AT byte" {
    var mock: MockEsp = .{ .online = false, .http_response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n" };
    var client = HttpClient.init(mock.transport(), .{});
    var buf: [64]u8 = undefined;
    try std.testing.expect(!client.isOnline());
    try std.testing.expectError(error.Offline, client.get("http://example.invalid/", &.{}, &buf));
    mock.online = true;

    try std.testing.expectError(error.CrlfInjection, client.get("http://example.invalid/\r\nHost: evil", &.{}, &buf));
    try std.testing.expectError(error.CrlfInjection, client.get("http://example.invalid/", &.{.{ .name = "X-A", .value = "1\r\n\r\nGET /evil" }}, &buf));
    try std.testing.expectError(error.CrlfInjection, client.post("http://example.invalid/", &.{}, "application/json\r\nX: 1", "{}", &buf));
    try std.testing.expectError(error.InvalidHeader, client.get("http://example.invalid/", &.{.{ .name = "Transfer-Encoding", .value = "chunked" }}, &buf));
    try std.testing.expectError(error.InvalidArgument, client.request(.{ .url = "http://example.invalid/", .body = "x" }, &buf));
    var many: [max_request_head_bytes / 16]Header = undefined;
    for (&many) |*h| h.* = .{ .name = "X-Pad", .value = "0123456789" };
    try std.testing.expectError(error.RequestTooLarge, client.get("http://example.invalid/", &many, &buf));
    try std.testing.expectEqual(@as(usize, 0), mock.writes);

    var unattached = HttpClient.init(null, .{});
    try std.testing.expect(!unattached.isOnline());
    try std.testing.expectError(error.NotAttached, unattached.get("http://example.invalid/", &.{}, &buf));
    try std.testing.expectError(error.NotAttached, unattached.prepareLink());
}

test "poll and millisecond timeouts are bounded and still attempt CIPCLOSE" {
    var buf: [64]u8 = undefined;
    var silent: MockEsp = .{ .silent = true };
    var c1 = HttpClient.init(silent.transport(), .{ .idle_poll_limit = 32 });
    try std.testing.expectError(error.Timeout, c1.get("http://example.invalid/", &.{}, &buf));

    var stall: MockEsp = .{ .stall_send = true };
    var c2 = HttpClient.init(stall.transport(), .{ .idle_poll_limit = 32 });
    try std.testing.expectError(error.Timeout, c2.get("http://example.invalid/", &.{}, &buf));
    try std.testing.expectEqual(@as(usize, 1), stall.close_cmds);

    var slow: MockEsp = .{ .http_response = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc", .close_after = false };
    var c3 = HttpClient.init(slow.clockedTransport(), .{ .io_timeout_ms = 500, .close_timeout_ms = 200 });
    try std.testing.expectError(error.Timeout, c3.get("http://example.invalid/", &.{}, &buf));
    try std.testing.expectEqual(@as(usize, 1), slow.close_cmds);
    try std.testing.expect(slow.clock_ms < 5_000);

    var budget: MockEsp = .{ .silent = true };
    var c4 = HttpClient.init(budget.transport(), .{ .idle_poll_limit = 1_000_000, .total_poll_limit = 64 });
    try std.testing.expectError(error.Timeout, c4.get("http://example.invalid/", &.{}, &buf));
}

test "malformed HTTP responses, truncation, and buffer overflows are reported honestly" {
    const Case = struct { resp: []const u8, err: Error };
    const cases = [_]Case{
        .{ .resp = "HTCPCP/1.0 418 TEAPOT\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 2x0 OK\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 700 Nope\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200OK\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nNoColonHere\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\nabc", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", .err = error.UnsupportedTransferEncoding },
        .{ .resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcX\r\n", .err = error.MalformedResponse },
        .{ .resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n", .err = error.ConnectionClosed },
        .{ .resp = "HTTP/1.1 200 OK\r\nContent-Length: 30\r\n\r\nshort", .err = error.ConnectionClosed },
        .{ .resp = "HTTP/1.1 200 OK\r\nContent-Length: 99\r\n\r\n", .err = error.BufferTooSmall },
        .{ .resp = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n80\r\n", .err = error.BufferTooSmall },
        .{ .resp = "HTTP/1.1 200 OK\r\n\r\nxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .err = error.BufferTooSmall },
        .{ .resp = "HTTP/1.1 200 OK\r\nX-Bad: a\x01b\r\n\r\n", .err = error.MalformedResponse },
        .{ .resp = "", .err = error.ConnectionClosed },
    };
    var buf: [32]u8 = undefined;
    for (cases) |c| {
        var mock: MockEsp = .{ .http_response = c.resp, .ipd_chunk = 5 };
        var client = HttpClient.init(mock.transport(), .{ .idle_poll_limit = 64 });
        try std.testing.expectError(c.err, client.get("http://example.invalid/", &.{}, &buf));
    }

    var big_head: [max_response_head_bytes + 64]u8 = @splat('a');
    @memcpy(big_head[0..17], "HTTP/1.1 200 OK\r\n");
    var i: usize = 17;
    while (i + 100 < big_head.len) : (i += 100) @memcpy(big_head[i..][0..8], "X-P: v\r\n");
    var huge: MockEsp = .{ .http_response = &big_head, .ipd_chunk = 512 };
    var hc = HttpClient.init(huge.transport(), .{ .idle_poll_limit = 64 });
    try std.testing.expectError(error.ResponseTooLarge, hc.get("http://example.invalid/", &.{}, &buf));

    var bad_ipd: MockEsp = .{ .raw_rx_after_send = "+IPD,abc:HTTP/1.1" };
    var bc = HttpClient.init(bad_ipd.transport(), .{ .idle_poll_limit = 64 });
    try std.testing.expectError(error.MalformedResponse, bc.get("http://example.invalid/", &.{}, &buf));
    var info_ipd: MockEsp = .{ .raw_rx_after_send = "+IPD,5,\"203.0.113.9\",80:HTTP/" };
    var ic = HttpClient.init(info_ipd.transport(), .{ .idle_poll_limit = 64 });
    try std.testing.expectError(error.MalformedResponse, ic.get("http://example.invalid/", &.{}, &buf));

    var close_body: MockEsp = .{ .http_response = "HTTP/1.0 200 OK\r\n\r\nuntil-close" };
    var cc = HttpClient.init(close_body.transport(), .{});
    const r = try cc.get("http://example.invalid/", &.{}, &buf);
    try std.testing.expectEqualStrings("until-close", r.body);
    try std.testing.expectEqual(@as(?u64, null), r.content_length);

    var no_content: MockEsp = .{ .http_response = "HTTP/1.1 204 No Content\r\n\r\n", .close_after = false };
    var nc = HttpClient.init(no_content.transport(), .{});
    const r2 = try nc.request(.{ .method = .put, .url = "http://example.invalid/x", .content_type = "application/json", .body = "{}" }, &buf);
    try std.testing.expectEqual(@as(u16, 204), r2.status_code);
    try std.testing.expectEqual(@as(usize, 0), r2.body.len);
}

test "connect failure, stale socket retry, multi-segment CIPSEND, and early server reply" {
    var buf: [128]u8 = undefined;
    var reject: MockEsp = .{ .reject_connect = true };
    var c1 = HttpClient.init(reject.transport(), .{ .idle_poll_limit = 64 });
    try std.testing.expectError(error.ConnectFailed, c1.get("http://example.invalid/", &.{}, &buf));

    var stale: MockEsp = .{ .already_once = true, .http_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" };
    var c2 = HttpClient.init(stale.transport(), .{ .idle_poll_limit = 64 });
    try std.testing.expectEqualStrings("ok", (try c2.get("http://example.invalid/", &.{}, &buf)).body);
    try std.testing.expectEqual(@as(usize, 2), stale.close_cmds);

    const big_body: [max_cipsend_bytes + 900]u8 = @splat('z');
    var bulk: MockEsp = .{ .http_response = "HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n" };
    var c3 = HttpClient.init(bulk.transport(), .{});
    const r = try c3.post("https://example.invalid/upload", &.{}, "application/json", &big_body, &buf);
    try std.testing.expectEqual(@as(u16, 201), r.status_code);
    try std.testing.expectEqual(@as(usize, 3), bulk.cipsends);
    try std.testing.expect(std.mem.endsWith(u8, bulk.sentRequest(), &big_body));

    var early: MockEsp = .{ .reply_after_head = true, .http_response = "HTTP/1.1 413 Too Large\r\nContent-Length: 4\r\n\r\nbig!" };
    var c4 = HttpClient.init(early.transport(), .{ .idle_poll_limit = 64 });
    const r4 = try c4.post("http://example.invalid/upload", &.{}, "application/json", &big_body, &buf);
    try std.testing.expectEqual(@as(u16, 413), r4.status_code);
    try std.testing.expectEqualStrings("big!", r4.body);
    try std.testing.expectEqual(@as(usize, 1), early.cipsends);
}

test "ByteTransportAdapter binds wifi_c6_driver.ByteTransport and prepareLink selects +IPD framing" {
    const wifi_c6 = @import("wifi_c6_driver.zig");
    const Shim = struct {
        fn w(p: *anyopaque, d: []const u8) wifi_c6.Error!usize {
            return MockEsp.write(p, d) catch error.IoFailed;
        }
        fn r(p: *anyopaque, o: []u8) wifi_c6.Error!usize {
            return MockEsp.read(p, o) catch error.IoFailed;
        }
        fn linkUp(ctx: ?*anyopaque) bool {
            const flag: *bool = @ptrCast(@alignCast(ctx.?));
            return flag.*;
        }
        fn failW(_: *anyopaque, _: []const u8) wifi_c6.Error!usize {
            return error.Timeout;
        }
    };
    var mock: MockEsp = .{ .http_response = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" };
    var link_up = false;
    var adapter: ByteTransportAdapter(wifi_c6.ByteTransport) = .{
        .inner = .{ .ptr = &mock, .writeFn = Shim.w, .readFn = Shim.r },
        .online_ctx = &link_up,
        .online_fn = Shim.linkUp,
    };
    var client = HttpClient.init(adapter.transport(), .{});
    try std.testing.expect(!client.isOnline());
    link_up = true;
    try client.prepareLink();
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hello", (try client.get("http://example.invalid/", &.{}, &buf)).body);

    var dead: ByteTransportAdapter(wifi_c6.ByteTransport) = .{ .inner = .{ .ptr = &mock, .writeFn = Shim.failW, .readFn = Shim.r } };
    client.attach(dead.transport());
    try std.testing.expectError(error.Timeout, client.get("http://example.invalid/", &.{}, &buf));
}

test "HttpClient.waitFor terminates via hard poll caps even when nowMs returns a stagnant timestamp" {
    const StagnantTransport = struct {
        reads: u32 = 0,
        fn write(_: *anyopaque, data: []const u8) Error!usize {
            return data.len;
        }
        fn read(ctx: *anyopaque, _: []u8) Error!usize {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.reads += 1;
            return 0;
        }
        fn nowMs(_: *anyopaque) u64 {
            return 42_000; // stagnant cached uptime_ms (never advances)
        }
    };
    var st: StagnantTransport = .{};
    var client = HttpClient.init(.{
        .ptr = @ptrCast(&st),
        .writeFn = StagnantTransport.write,
        .readFn = StagnantTransport.read,
        .nowMsFn = StagnantTransport.nowMs,
    }, .{
        .idle_poll_limit = 16,
        .total_poll_limit = 64,
    });
    var resp_buf: [64]u8 = undefined;
    try std.testing.expectError(error.Timeout, client.get("http://example.com/", &.{}, &resp_buf));
    try std.testing.expect(st.reads <= 64);
    try std.testing.expect(client.polls_used >= 16);
}
