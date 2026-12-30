//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap HTTP URL/header validation, RFC 1123 host checking, OPDS href
//! resolution, and bounded string writer extracted from `wifi_http_client.zig`.

const std = @import("std");

pub const max_url_len: usize = 256;
pub const max_host_len: usize = 253;
pub const max_header_name_len: usize = 64;
pub const max_header_value_len: usize = 256;
pub const max_ipd_bytes: usize = 8192;

pub const LinkError = error{ NotAttached, Offline, IoFailed, Timeout, InvalidUrl, InvalidHeader, InvalidArgument, CrlfInjection };
pub const SocketError = error{ RequestTooLarge, CommandRejected, ConnectFailed, SendFailed, ConnectionClosed };
pub const ResponseError = error{ MalformedResponse, TruncatedResponse, ResponseTooLarge, BufferTooSmall, UnsupportedTransferEncoding };
pub const Error = LinkError || SocketError || ResponseError;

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

pub fn checkNoCrlf(s: []const u8) Error!void {
    for (s) |c| if (c == '\r' or c == '\n') return error.CrlfInjection;
}

pub fn parseDecimalU64(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 19) return null;
    var v: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

pub fn hexValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub fn parsePort(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 5) return null;
    const v = parseDecimalU64(s) orelse return null;
    if (v == 0 or v > 65535) return null;
    return @intCast(v);
}

pub fn isTokenChar(c: u8) bool {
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

pub const BufWriter = struct {
    buf: []u8,
    len: usize = 0,

    pub fn put(self: *BufWriter, s: []const u8) error{Overflow}!void {
        if (s.len > self.buf.len - self.len) return error.Overflow;
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }

    pub fn putDec(self: *BufWriter, value: u64) error{Overflow}!void {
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

    pub fn putAll(self: *BufWriter, parts: []const []const u8) error{Overflow}!void {
        for (parts) |p| try self.put(p);
    }

    pub fn slice(self: *const BufWriter) []const u8 {
        return self.buf[0..self.len];
    }
};

pub fn parseIpdLen(fields: []const u8) Error!usize {
    if (std.mem.indexOfScalar(u8, fields, '"') != null) return error.MalformedResponse;
    const start = if (std.mem.lastIndexOfScalar(u8, fields, ',')) |i| i + 1 else 0;
    const n = parseDecimalU64(fields[start..]) orelse return error.MalformedResponse;
    if (n == 0 or n > max_ipd_bytes) return error.MalformedResponse;
    return @intCast(n);
}

pub fn joinParts(out: []u8, parts: []const []const u8) Error![]const u8 {
    var w: BufWriter = .{ .buf = out };
    for (parts) |p| w.put(p) catch return error.InvalidUrl;
    return w.slice();
}

pub fn trimTrailingSlash(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0 and s[end - 1] == '/') end -= 1;
    return s[0..end];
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
