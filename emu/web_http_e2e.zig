//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Loopback TCP end-to-end test suite for `emu/web_server.zig`.
//!
//! Spins up a real `web_server.Server` on `127.0.0.1:0` backed by a
//! deterministic thread-safe `MockSession` implementing `SessionHandle`, and
//! exercises every HTTP/1.1 endpoint, auth mechanism, security header, input
//! bound, error code, PCM audio stream, and SSE live-push/keepalive stream.
const std = @import("std");
const web_server = @import("web_server.zig");

const test_token = "ra8-handheld-e2e-token-0123456789abcdef";
const test_ui_html = "<!doctype html><html><body>ra8-handheld-ui</body></html>\n";
const fake_png_bytes = [_]u8{
    0x89, 'P',  'N',  'G',  '\r', '\n', 0x1a, '\n',
    0x00, 0x00, 0x00, 0x0d, 'I',  'H',  'D',  'R',
    0x00, 0x00, 0x04, 0x30, 0x00, 0x00, 0x05, 0xa8,
    0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00,
};
const max_http_response_bytes: usize = 256 * 1024;

const HttpResponse = struct {
    status: u16,
    headers: []u8,
    body: []u8,

    fn deinit(self: *HttpResponse, gpa: std.mem.Allocator) void {
        gpa.free(self.headers);
        gpa.free(self.body);
    }

    fn headerValue(self: *const HttpResponse, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.headers, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

const SdEntry = struct {
    path_buf: [128]u8 = undefined,
    path_len: usize = 0,
    data_buf: [256]u8 = undefined,
    data_len: usize = 0,
    size: usize = 0,

    fn path(self: *const SdEntry) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn data(self: *const SdEntry) []const u8 {
        return self.data_buf[0..self.data_len];
    }
};

const MockSession = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,

    refresh_count: u64 = 7,
    frontlight_cool: u16 = 350,
    frontlight_warm: u16 = 620,
    paused: bool = false,
    reboot_count: u32 = 0,
    fault_count: u32 = 0,

    touch_count: u32 = 0,
    last_touch: web_server.TouchRequest = .{ .action = .tap, .x = 0, .y = 0, .ms = 0 },

    control_count: u32 = 0,
    last_cmd_buf: [64]u8 = undefined,
    last_cmd_len: usize = 0,
    last_arg_buf: [128]u8 = undefined,
    last_arg_len: usize = 0,

    cpu0_name_buf: [64]u8 = undefined,
    cpu0_name_len: usize = 0,
    cpu0_size: usize = 0,
    cpu1_name_buf: [64]u8 = undefined,
    cpu1_name_len: usize = 0,
    cpu1_size: usize = 0,

    sd_entries: [8]SdEntry = undefined,
    sd_count: usize = 0,

    audio_seq: u64 = 10,
    audio_rate_hz: u32 = 48_000,
    cam_image_bytes: usize = 0,
    cam_uploads: u32 = 0,

    fn handle(self: *MockSession) web_server.SessionHandle {
        return .{
            .ctx = @ptrCast(self),
            .vtable = &vtable,
        };
    }

    fn bumpRefresh(self: *MockSession) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.refresh_count += 1;
    }

    const vtable: web_server.SessionVTable = .{
        .statusJson = statusJsonImpl,
        .framePng = framePngImpl,
        .touch = touchImpl,
        .control = controlImpl,
        .loadElf = loadElfImpl,
        .uploadSd = uploadSdImpl,
        .listSdJson = listSdJsonImpl,
        .downloadSd = downloadSdImpl,
        .deleteSd = deleteSdImpl,
        .uploadCameraImage = uploadCameraImageImpl,
        .reboot = rebootImpl,
        .setPaused = setPausedImpl,
        .readAudio = readAudioImpl,
        .eventState = eventStateImpl,
    };

    fn fromCtx(ctx: *anyopaque) *MockSession {
        return @ptrCast(@alignCast(ctx));
    }

    fn statusJsonImpl(ctx: *anyopaque, gpa: std.mem.Allocator) web_server.SessionError![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        out.writer.print(
            "{{\"paused\":{},\"refresh_count\":{d},\"audio_seq\":{d},\"reboots\":{d}," ++
                "\"cpu0_bytes\":{d},\"cpu1_bytes\":{d},\"sd_files\":{d},\"faults\":[]}}",
            .{
                self.paused,
                self.refresh_count,
                self.audio_seq,
                self.reboot_count,
                self.cpu0_size,
                self.cpu1_size,
                self.sd_count,
            },
        ) catch return error.OutOfMemory;
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn framePngImpl(ctx: *anyopaque, gpa: std.mem.Allocator, after_gen: ?u64) web_server.SessionError!web_server.FrameResult {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (after_gen) |gen| {
            if (gen >= self.refresh_count) {
                return .{
                    .png = null,
                    .refresh_count = self.refresh_count,
                    .width = web_server.panel_width,
                    .height = web_server.panel_height,
                    .frontlight_cool = self.frontlight_cool,
                    .frontlight_warm = self.frontlight_warm,
                };
            }
        }
        const copy = gpa.dupe(u8, &fake_png_bytes) catch return error.OutOfMemory;
        return .{
            .png = copy,
            .refresh_count = self.refresh_count,
            .width = web_server.panel_width,
            .height = web_server.panel_height,
            .frontlight_cool = self.frontlight_cool,
            .frontlight_warm = self.frontlight_warm,
        };
    }

    fn touchImpl(ctx: *anyopaque, req: web_server.TouchRequest) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.touch_count += 1;
        self.last_touch = req;
    }

    fn controlImpl(ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) web_server.SessionError![]const u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.control_count += 1;
        self.last_cmd_len = @min(cmd.len, self.last_cmd_buf.len);
        @memcpy(self.last_cmd_buf[0..self.last_cmd_len], cmd[0..self.last_cmd_len]);
        self.last_arg_len = @min(arg.len, self.last_arg_buf.len);
        @memcpy(self.last_arg_buf[0..self.last_arg_len], arg[0..self.last_arg_len]);
        return std.fmt.bufPrint(out_buf, "applied:{s}={s}", .{ cmd, arg }) catch return error.InternalError;
    }

    fn loadElfImpl(
        ctx: *anyopaque,
        slot: web_server.ElfSlot,
        name: []const u8,
        bytes: []const u8,
        reboot_now: bool,
    ) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (slot) {
            .cpu0 => {
                self.cpu0_name_len = @min(name.len, self.cpu0_name_buf.len);
                @memcpy(self.cpu0_name_buf[0..self.cpu0_name_len], name[0..self.cpu0_name_len]);
                self.cpu0_size = bytes.len;
            },
            .cpu1 => {
                self.cpu1_name_len = @min(name.len, self.cpu1_name_buf.len);
                @memcpy(self.cpu1_name_buf[0..self.cpu1_name_len], name[0..self.cpu1_name_len]);
                self.cpu1_size = bytes.len;
            },
        }
        if (reboot_now) self.reboot_count += 1;
    }

    fn uploadSdImpl(ctx: *anyopaque, rel_path: []const u8, bytes: []const u8) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.sd_count >= self.sd_entries.len) return error.InternalError;
        var entry: SdEntry = .{};
        entry.path_len = @min(rel_path.len, entry.path_buf.len);
        @memcpy(entry.path_buf[0..entry.path_len], rel_path[0..entry.path_len]);
        entry.data_len = @min(bytes.len, entry.data_buf.len);
        @memcpy(entry.data_buf[0..entry.data_len], bytes[0..entry.data_len]);
        entry.size = bytes.len;
        self.sd_entries[self.sd_count] = entry;
        self.sd_count += 1;
    }

    fn downloadSdImpl(ctx: *anyopaque, gpa: std.mem.Allocator, rel_path: []const u8) web_server.SessionError![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sd_entries[0..self.sd_count]) |*entry| {
            if (std.mem.eql(u8, entry.path(), rel_path)) {
                return gpa.dupe(u8, entry.data()) catch return error.OutOfMemory;
            }
        }
        return error.NotFound;
    }

    fn deleteSdImpl(ctx: *anyopaque, rel_path: []const u8) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (0..self.sd_count) |idx| {
            if (std.mem.eql(u8, self.sd_entries[idx].path(), rel_path)) {
                var j = idx;
                while (j + 1 < self.sd_count) : (j += 1) {
                    self.sd_entries[j] = self.sd_entries[j + 1];
                }
                self.sd_count -= 1;
                return;
            }
        }
        return error.NotFound;
    }

    fn uploadCameraImageImpl(ctx: *anyopaque, bytes: []const u8) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (bytes.len > 0 and (bytes.len < 2 or bytes[0] != 'P' or (bytes[1] != '5' and bytes[1] != '2'))) {
            return error.InvalidArgument;
        }
        self.cam_image_bytes = bytes.len;
        self.cam_uploads += 1;
    }

    fn listSdJsonImpl(ctx: *anyopaque, gpa: std.mem.Allocator) web_server.SessionError![]u8 {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        out.writer.writeAll("{\"files\":[") catch return error.OutOfMemory;
        for (self.sd_entries[0..self.sd_count], 0..) |entry, idx| {
            if (idx > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            out.writer.writeAll("{\"path\":") catch return error.OutOfMemory;
            std.json.Stringify.value(entry.path(), .{}, &out.writer) catch return error.OutOfMemory;
            out.writer.print(",\"bytes\":{d}}}", .{entry.size}) catch return error.OutOfMemory;
        }
        out.writer.writeAll("]}") catch return error.OutOfMemory;
        return out.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn rebootImpl(ctx: *anyopaque) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.reboot_count += 1;
    }

    fn setPausedImpl(ctx: *anyopaque, paused: bool) web_server.SessionError!void {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.paused = paused;
    }

    fn readAudioImpl(ctx: *anyopaque, since_seq: u64, out_pcm: []i16) web_server.SessionError!web_server.AudioChunk {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (since_seq >= self.audio_seq) {
            return .{
                .sample_count = 0,
                .sample_rate_hz = self.audio_rate_hz,
                .next_seq = self.audio_seq,
            };
        }
        const samples = [_]i16{ 1000, -1000, 16384, -16384, 32767, -32768 };
        const n = @min(samples.len, out_pcm.len);
        @memcpy(out_pcm[0..n], samples[0..n]);
        return .{
            .sample_count = n,
            .sample_rate_hz = self.audio_rate_hz,
            .next_seq = self.audio_seq,
        };
    }

    fn eventStateImpl(ctx: *anyopaque) web_server.EventState {
        const self = fromCtx(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .refresh_count = self.refresh_count,
            .audio_seq = self.audio_seq,
            .paused = self.paused,
            .frontlight_cool = self.frontlight_cool,
            .frontlight_warm = self.frontlight_warm,
            .fault_count = self.fault_count,
        };
    }
};

fn rawHttpRequest(gpa: std.mem.Allocator, io: std.Io, port: u16, req: []const u8) !HttpResponse {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(req);
    try sw.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    while (true) {
        const chunk = sr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (bytes.items.len + chunk.len > max_http_response_bytes) return error.ResponseTooLarge;
        try bytes.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }

    const sep = std.mem.indexOf(u8, bytes.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const hdrs = bytes.items[0..sep];
    const body = bytes.items[sep + 4 ..];
    const line_end = std.mem.indexOf(u8, hdrs, "\r\n") orelse hdrs.len;
    const status_line = hdrs[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.InvalidHttpResponse;
    if (sp1 + 4 > status_line.len) return error.InvalidHttpResponse;
    const status = std.fmt.parseInt(u16, status_line[sp1 + 1 .. sp1 + 4], 10) catch return error.InvalidHttpResponse;
    return .{
        .status = status,
        .headers = try gpa.dupe(u8, hdrs),
        .body = try gpa.dupe(u8, body),
    };
}

fn serverThreadMain(server: *web_server.Server) void {
    server.run() catch {};
}

fn sendAuthedGet(gpa: std.mem.Allocator, io: std.Io, port: u16, target: []const u8) !HttpResponse {
    const req = try std.fmt.allocPrint(
        gpa,
        "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n\r\n",
        .{ target, port, test_token },
    );
    defer gpa.free(req);
    return rawHttpRequest(gpa, io, port, req);
}

fn sendAuthedPost(
    gpa: std.mem.Allocator,
    io: std.Io,
    port: u16,
    target: []const u8,
    content_type: ?[]const u8,
    body: []const u8,
) !HttpResponse {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try out.writer.print(
        "POST {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\n",
        .{ target, port, test_token },
    );
    if (content_type) |ct| {
        try out.writer.print("Content-Type: {s}\r\n", .{ct});
    }
    try out.writer.print("Content-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len});
    try out.writer.writeAll(body);
    return rawHttpRequest(gpa, io, port, out.written());
}

test "web_server loopback E2E: auth, CSP, status, frame, touch, control, elf, sd, power, audio, and SSE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: MockSession = .{ .io = io };
    var server = try web_server.Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = test_ui_html,
        .auth_token = test_token,
        .sse_poll_ms = 10,
        .sse_keepalive_ms = 40,
    }, mock.handle());
    defer server.deinit();

    const port = server.port();
    try std.testing.expect(port != 0);

    const thread = try std.Thread.spawn(.{}, serverThreadMain, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    // 1. Unauthenticated GET / returns 401 HTML token unlock screen; /api/status returns 401 JSON
    {
        const req = try std.fmt.allocPrint(gpa, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
        const ct = resp.headerValue("Content-Type") orelse "";
        try std.testing.expect(std.mem.indexOf(u8, ct, "text/html") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "name=\"token\"") != null);
    }
    // 1b. POST /api/auth validates JSON token and sets HttpOnly cookie
    {
        const bad_body = "{\"token\":\"wrong\"}";
        const bad_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/auth HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, bad_body.len, bad_body },
        );
        defer gpa.free(bad_req);
        var bad_resp = try rawHttpRequest(gpa, io, port, bad_req);
        defer bad_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), bad_resp.status);

        const ok_body = "{\"token\":\"" ++ test_token ++ "\"}";
        const ok_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/auth HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, ok_body.len, ok_body },
        );
        defer gpa.free(ok_req);
        var ok_resp = try rawHttpRequest(gpa, io, port, ok_req);
        defer ok_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), ok_resp.status);
        const cookie = ok_resp.headerValue("Set-Cookie") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, cookie, "ra8_web_token=" ++ test_token) != null);
    }
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "GET /api/status HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer wrong-token\r\n\r\n",
            .{port},
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), resp.status);
    }

    // 2. GET /?token=... exchanges valid token for HttpOnly SameSite=Lax cookie + 302 to /
    {
        const bad_req = try std.fmt.allocPrint(gpa, "GET /?token=nope HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
        defer gpa.free(bad_req);
        var bad_resp = try rawHttpRequest(gpa, io, port, bad_req);
        defer bad_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 401), bad_resp.status);

        const good_req = try std.fmt.allocPrint(
            gpa,
            "GET /?token={s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n",
            .{ test_token, port },
        );
        defer gpa.free(good_req);
        var good_resp = try rawHttpRequest(gpa, io, port, good_req);
        defer good_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 302), good_resp.status);
        try std.testing.expectEqualStrings("/", good_resp.headerValue("Location") orelse "");
        const cookie = good_resp.headerValue("Set-Cookie") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, cookie, "ra8_web_token=" ++ test_token) != null);
        try std.testing.expect(std.mem.indexOf(u8, cookie, "HttpOnly") != null);
        try std.testing.expect(std.mem.indexOf(u8, cookie, "SameSite=Lax") != null);
        try std.testing.expect(std.mem.indexOf(u8, cookie, "Path=/") != null);
    }

    // 3. GET / authenticated via Cookie -> 200, ui_html, strict CSP, no-store
    {
        const req = try std.fmt.allocPrint(
            gpa,
            "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nCookie: ra8_web_token={s}\r\n\r\n",
            .{ port, test_token },
        );
        defer gpa.free(req);
        var resp = try rawHttpRequest(gpa, io, port, req);
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings(test_ui_html, resp.body);
        try std.testing.expectEqualStrings("text/html; charset=utf-8", resp.headerValue("Content-Type") orelse "");
        try std.testing.expectEqualStrings("no-store", resp.headerValue("Cache-Control") orelse "");
        try std.testing.expectEqualStrings(web_server.csp_header_value, resp.headerValue("Content-Security-Policy") orelse "");
    }

    // 4. GET /api/status -> 200 JSON
    {
        var resp = try sendAuthedGet(gpa, io, port, "/api/status");
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("application/json", resp.headerValue("Content-Type") orelse "");
        try std.testing.expect(std.mem.indexOf(u8, resp.body, "\"refresh_count\":7") != null);
    }

    // 5. GET /api/frame -> 200 PNG + headers, ?after=7 -> 304, bump -> 200
    {
        var resp = try sendAuthedGet(gpa, io, port, "/api/frame");
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("image/png", resp.headerValue("Content-Type") orelse "");
        try std.testing.expectEqualSlices(u8, &fake_png_bytes, resp.body);
        try std.testing.expectEqualStrings("7", resp.headerValue("X-Epd-Refresh") orelse "");
        try std.testing.expectEqualStrings("1072", resp.headerValue("X-Epd-Width") orelse "");
        try std.testing.expectEqualStrings("1448", resp.headerValue("X-Epd-Height") orelse "");
        try std.testing.expectEqualStrings("350", resp.headerValue("X-Frontlight-Cool") orelse "");
        try std.testing.expectEqualStrings("620", resp.headerValue("X-Frontlight-Warm") orelse "");

        var not_mod = try sendAuthedGet(gpa, io, port, "/api/frame?after=7");
        defer not_mod.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 304), not_mod.status);
        try std.testing.expectEqual(@as(usize, 0), not_mod.body.len);
        try std.testing.expectEqualStrings("7", not_mod.headerValue("X-Epd-Refresh") orelse "");

        mock.bumpRefresh();
        var updated = try sendAuthedGet(gpa, io, port, "/api/frame?after=7");
        defer updated.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), updated.status);
        try std.testing.expectEqualStrings("8", updated.headerValue("X-Epd-Refresh") orelse "");
    }

    // 6. POST /api/touch -> valid 200, out-of-bounds 400, bad media type 415
    {
        var ok = try sendAuthedPost(gpa, io, port, "/api/touch", "application/json", "{\"action\":\"tap\",\"x\":512,\"y\":700,\"ms\":95}");
        defer ok.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), ok.status);
        try std.testing.expectEqual(@as(u32, 1), mock.touch_count);
        try std.testing.expectEqual(@as(u16, 512), mock.last_touch.x);
        try std.testing.expectEqual(@as(u16, 700), mock.last_touch.y);
        try std.testing.expectEqual(@as(u32, 95), mock.last_touch.ms);

        var oob = try sendAuthedPost(gpa, io, port, "/api/touch", "application/json", "{\"action\":\"tap\",\"x\":1072,\"y\":10}");
        defer oob.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), oob.status);

        var bad_ct = try sendAuthedPost(gpa, io, port, "/api/touch", "text/plain", "{\"action\":\"tap\",\"x\":10,\"y\":10}");
        defer bad_ct.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 415), bad_ct.status);

        // Multi-touch contact ID + cancel action + out-of-range ID rejection
        var mt_ok = try sendAuthedPost(gpa, io, port, "/api/touch", "application/json", "{\"action\":\"down\",\"id\":2,\"x\":400,\"y\":600}");
        defer mt_ok.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), mt_ok.status);
        try std.testing.expectEqual(@as(u8, 2), mock.last_touch.id);

        var mt_cancel = try sendAuthedPost(gpa, io, port, "/api/touch", "application/json", "{\"action\":\"cancel\",\"id\":2,\"x\":400,\"y\":600}");
        defer mt_cancel.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), mt_cancel.status);
        try std.testing.expectEqual(web_server.TouchAction.cancel, mock.last_touch.action);

        var mt_bad = try sendAuthedPost(gpa, io, port, "/api/touch", "application/json", "{\"action\":\"down\",\"id\":10,\"x\":400,\"y\":600}");
        defer mt_bad.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), mt_bad.status);
    }

    // 6b. POST /api/camera/image -> valid PGM 200, invalid 400, ?clear=1 200
    {
        const pgm = "P5\n2 2\n255\n\x10\x20\x30\x40";
        var cam_ok = try sendAuthedPost(gpa, io, port, "/api/camera/image", "application/octet-stream", pgm);
        defer cam_ok.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), cam_ok.status);
        try std.testing.expect(std.mem.indexOf(u8, cam_ok.body, "\"source\":\"host-pgm\"") != null);
        try std.testing.expectEqual(pgm.len, mock.cam_image_bytes);

        var cam_bad = try sendAuthedPost(gpa, io, port, "/api/camera/image", "application/octet-stream", "BADDATA");
        defer cam_bad.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), cam_bad.status);

        var cam_clr = try sendAuthedPost(gpa, io, port, "/api/camera/image?clear=1", "application/octet-stream", "");
        defer cam_clr.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), cam_clr.status);
        try std.testing.expect(std.mem.indexOf(u8, cam_clr.body, "\"source\":\"virtual-optics\"") != null);
        try std.testing.expectEqual(@as(usize, 0), mock.cam_image_bytes);
    }

    // 7. POST /api/control -> valid 200, malformed JSON 400
    {
        var ok = try sendAuthedPost(gpa, io, port, "/api/control", "application/json", "{\"cmd\":\"als.lux\",\"arg\":\"420\"}");
        defer ok.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), ok.status);
        try std.testing.expect(std.mem.indexOf(u8, ok.body, "applied:als.lux=420") != null);

        var bad = try sendAuthedPost(gpa, io, port, "/api/control", "application/json", "{not-json");
        defer bad.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), bad.status);
    }

    // 8. POST /api/elf -> valid 200, bad magic 400, >16 MiB Content-Length 413
    {
        const elf_payload = "\x7fELF\x01\x01\x01\x00dummy-firmware-bytes";
        var ok = try sendAuthedPost(
            gpa,
            io,
            port,
            "/api/elf?slot=cpu0&name=ereader_cpu0.elf&reboot=1",
            "application/octet-stream",
            elf_payload,
        );
        defer ok.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), ok.status);
        try std.testing.expectEqual(elf_payload.len, mock.cpu0_size);
        try std.testing.expectEqual(@as(u32, 1), mock.reboot_count);

        var bad_magic = try sendAuthedPost(
            gpa,
            io,
            port,
            "/api/elf?slot=cpu0&name=bad.elf&reboot=0",
            "application/octet-stream",
            "NOT_AN_ELF_FILE",
        );
        defer bad_magic.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), bad_magic.status);

        const oversized_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/elf?slot=cpu0&name=huge.elf HTTP/1.1\r\n" ++
                "Host: 127.0.0.1:{d}\r\n" ++
                "Authorization: Bearer {s}\r\n" ++
                "Content-Type: application/octet-stream\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n",
            .{ port, test_token, web_server.max_elf_bytes + 1 },
        );
        defer gpa.free(oversized_req);
        var too_big = try rawHttpRequest(gpa, io, port, oversized_req);
        defer too_big.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 413), too_big.status);
    }

    // 9. POST /api/sd/upload + GET /api/sd/list + traversal rejection + >32 MiB 413
    {
        var ok = try sendAuthedPost(
            gpa,
            io,
            port,
            "/api/sd/upload?path=BOOKS%2Fdemo.epub",
            "application/epub+zip",
            "EPUB-SAMPLE-BYTES",
        );
        defer ok.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), ok.status);

        var bad_mp = try sendAuthedPost(
            gpa,
            io,
            port,
            "/api/sd/upload?path=BOOKS/form.epub",
            "multipart/form-data; boundary=xyz",
            "raw",
        );
        defer bad_mp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 415), bad_mp.status);

        const bad_paths = [_][]const u8{
            "/api/sd/upload?path=../etc/passwd",
            "/api/sd/upload?path=BOOKS/../../secret.txt",
            "/api/sd/upload?path=%2e%2e%2fsecret.txt",
            "/api/sd/upload?path=/leading.epub",
            "/api/sd/upload?path=BOOKS%5Cwin.epub",
            "/api/sd/upload?path=BOOKS/bad%00name.epub",
        };
        for (bad_paths) |target| {
            var bad = try sendAuthedPost(gpa, io, port, target, "application/octet-stream", "x");
            defer bad.deinit(gpa);
            try std.testing.expectEqual(@as(u16, 400), bad.status);
        }

        const huge_sd_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/sd/upload?path=BOOKS/huge.epub HTTP/1.1\r\n" ++
                "Host: 127.0.0.1:{d}\r\n" ++
                "Authorization: Bearer {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n",
            .{ port, test_token, web_server.max_sd_bytes + 1 },
        );
        defer gpa.free(huge_sd_req);
        var huge_sd = try rawHttpRequest(gpa, io, port, huge_sd_req);
        defer huge_sd.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 413), huge_sd.status);

        var list = try sendAuthedGet(gpa, io, port, "/api/sd/list");
        defer list.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), list.status);
        try std.testing.expect(std.mem.indexOf(u8, list.body, "BOOKS/demo.epub") != null);

        // GET /api/sd/file downloads uploaded bytes with Content-Disposition
        var dl = try sendAuthedGet(gpa, io, port, "/api/sd/file?path=BOOKS%2Fdemo.epub");
        defer dl.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), dl.status);
        try std.testing.expectEqualStrings("EPUB-SAMPLE-BYTES", dl.body);
        const cd = dl.headerValue("Content-Disposition") orelse "";
        try std.testing.expect(std.mem.indexOf(u8, cd, "demo.epub") != null);

        // DELETE /api/sd/file removes the file and subsequent GET returns 404
        const del_req = try std.fmt.allocPrint(
            gpa,
            "DELETE /api/sd/file?path=BOOKS%2Fdemo.epub HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nConnection: close\r\n\r\n",
            .{ port, test_token },
        );
        defer gpa.free(del_req);
        var del_resp = try rawHttpRequest(gpa, io, port, del_req);
        defer del_resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), del_resp.status);
        try std.testing.expect(std.mem.indexOf(u8, del_resp.body, "BOOKS/demo.epub") != null);

        var dl_gone = try sendAuthedGet(gpa, io, port, "/api/sd/file?path=BOOKS%2Fdemo.epub");
        defer dl_gone.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), dl_gone.status);
    }

    // 10. POST /api/pause, /api/resume, /api/reboot
    {
        var p = try sendAuthedPost(gpa, io, port, "/api/pause", null, "");
        defer p.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), p.status);
        try std.testing.expect(mock.paused);

        var r = try sendAuthedPost(gpa, io, port, "/api/resume", null, "");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try std.testing.expect(!mock.paused);

        const prev_reboots = mock.reboot_count;
        var rb = try sendAuthedPost(gpa, io, port, "/api/reboot", null, "");
        defer rb.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), rb.status);
        try std.testing.expectEqual(prev_reboots + 1, mock.reboot_count);
    }

    // 11. GET /api/audio?since=0 -> raw i16 LE PCM + X-Audio-Seq/X-Audio-Rate
    {
        var resp = try sendAuthedGet(gpa, io, port, "/api/audio?since=0");
        defer resp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), resp.status);
        try std.testing.expectEqualStrings("application/octet-stream", resp.headerValue("Content-Type") orelse "");
        try std.testing.expectEqualStrings("10", resp.headerValue("X-Audio-Seq") orelse "");
        try std.testing.expectEqualStrings("48000", resp.headerValue("X-Audio-Rate") orelse "");
        try std.testing.expectEqual(@as(usize, 12), resp.body.len);
        try std.testing.expectEqual(@as(i16, 1000), std.mem.readInt(i16, resp.body[0..2], .little));
        try std.testing.expectEqual(@as(i16, -1000), std.mem.readInt(i16, resp.body[2..4], .little));
        try std.testing.expectEqual(@as(i16, -32768), std.mem.readInt(i16, resp.body[10..12], .little));

        var empty = try sendAuthedGet(gpa, io, port, "/api/audio?since=10");
        defer empty.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 200), empty.status);
        try std.testing.expectEqual(@as(usize, 0), empty.body.len);
    }

    // 12. GET /api/events -> SSE initial event + live push update + : keepalive
    {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        const sse_req = try std.fmt.allocPrint(
            gpa,
            "GET /api/events HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nAccept: text/event-stream\r\n\r\n",
            .{ port, test_token },
        );
        defer gpa.free(sse_req);
        var wbuf: [1024]u8 = undefined;
        var sw = stream.writer(io, &wbuf);
        try sw.interface.writeAll(sse_req);
        try sw.interface.flush();

        var rbuf: [2048]u8 = undefined;
        var sr = stream.reader(io, &rbuf);
        var acc: std.ArrayList(u8) = .empty;
        defer acc.deinit(gpa);

        var bumped = false;
        while (acc.items.len < 16_384) {
            const chunk = sr.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            try acc.appendSlice(gpa, chunk);
            sr.interface.toss(chunk.len);

            if (!bumped and std.mem.indexOf(u8, acc.items, "\"refresh_count\":8") != null) {
                mock.bumpRefresh();
                bumped = true;
            }
            if (bumped and
                std.mem.indexOf(u8, acc.items, "\"refresh_count\":9") != null and
                std.mem.indexOf(u8, acc.items, ": keepalive\n\n") != null)
            {
                break;
            }
        }

        try std.testing.expect(std.mem.indexOf(u8, acc.items, "Content-Type: text/event-stream") != null);
        try std.testing.expect(std.mem.indexOf(u8, acc.items, "Cache-Control: no-cache") != null);
        try std.testing.expect(std.mem.indexOf(u8, acc.items, "Connection: keep-alive") != null);
        try std.testing.expect(std.mem.indexOf(u8, acc.items, "\"refresh_count\":8") != null);
        try std.testing.expect(std.mem.indexOf(u8, acc.items, "\"refresh_count\":9") != null);
        try std.testing.expect(std.mem.indexOf(u8, acc.items, ": keepalive\n\n") != null);
    }

    // 13. 404 Not Found, 405 Method Not Allowed, and 400 malformed request
    {
        var nf = try sendAuthedGet(gpa, io, port, "/api/does-not-exist");
        defer nf.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 404), nf.status);

        var mna = try sendAuthedGet(gpa, io, port, "/api/reboot");
        defer mna.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 405), mna.status);
        try std.testing.expectEqualStrings("POST", mna.headerValue("Allow") orelse "");

        var bad = try rawHttpRequest(gpa, io, port, "BROKEN_LINE\r\n\r\n");
        defer bad.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), bad.status);
    }
}

test "web_server loopback E2E: unauthenticated mode serves index and status without token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: MockSession = .{ .io = io };
    var server = try web_server.Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = test_ui_html,
        .auth_token = null,
    }, mock.handle());
    defer server.deinit();

    const port = server.port();
    const thread = try std.Thread.spawn(.{}, serverThreadMain, .{&server});
    defer {
        server.stop();
        thread.join();
    }

    const req = try std.fmt.allocPrint(gpa, "GET / HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{port});
    defer gpa.free(req);
    var resp = try rawHttpRequest(gpa, io, port, req);
    defer resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqualStrings(test_ui_html, resp.body);
}

test "web_server loopback E2E: streaming 64 KiB SD upload with dynamic > 32 MiB cap" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const StreamMock = struct {
        io: std.Io,
        max_sd: u64 = 2 * 1024 * 1024 * 1024,
        chunks_seen: usize = 0,
        bytes_seen: u64 = 0,
        xor_acc: u8 = 0,

        fn handle(self: *@This()) web_server.SessionHandle {
            return .{ .ctx = @ptrCast(self), .vtable = &vtable };
        }
        fn statusJson(_: *anyopaque, a: std.mem.Allocator) web_server.SessionError![]u8 {
            return a.dupe(u8, "{\"sd\":{\"disk_backed\":true,\"max_upload_bytes\":2147483648}}");
        }
        fn framePng(_: *anyopaque, _: std.mem.Allocator, _: ?u64) web_server.SessionError!web_server.FrameResult {
            return .{};
        }
        fn touch(_: *anyopaque, _: web_server.TouchRequest) web_server.SessionError!void {}
        fn control(_: *anyopaque, _: []const u8, _: []const u8, _: []u8) web_server.SessionError![]const u8 {
            return "ok";
        }
        fn loadElf(_: *anyopaque, _: web_server.ElfSlot, _: []const u8, _: []const u8, _: bool) web_server.SessionError!void {}
        fn uploadSd(_: *anyopaque, _: []const u8, _: []const u8) web_server.SessionError!void {
            return error.InternalError;
        }
        fn uploadSdStream(
            ctx: *anyopaque,
            _: []const u8,
            content_len: u64,
            reader_ctx: *anyopaque,
            read_fn: web_server.StreamReadFn,
        ) web_server.SessionError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var buf: [web_server.sd_stream_chunk_bytes]u8 = undefined;
            var rem = content_len;
            while (rem > 0) {
                const want: usize = @intCast(@min(@as(u64, buf.len), rem));
                const n = read_fn(reader_ctx, buf[0..want]) catch return error.InternalError;
                if (n == 0) return error.InvalidArgument;
                self.chunks_seen += 1;
                self.bytes_seen += n;
                for (buf[0..n]) |b| self.xor_acc ^= b;
                rem -= n;
            }
        }
        fn maxSdBytes(ctx: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.max_sd;
        }
        fn listSdJson(_: *anyopaque, a: std.mem.Allocator) web_server.SessionError![]u8 {
            return a.dupe(u8, "{\"files\":[]}");
        }
        fn reboot(_: *anyopaque) web_server.SessionError!void {}
        fn setPaused(_: *anyopaque, _: bool) web_server.SessionError!void {}
        fn readAudio(_: *anyopaque, _: u64, _: []i16) web_server.SessionError!web_server.AudioChunk {
            return .{};
        }
        fn eventState(_: *anyopaque) web_server.EventState {
            return .{};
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
            .reboot = reboot,
            .setPaused = setPaused,
            .readAudio = readAudio,
            .eventState = eventState,
        };
    };

    var sm: StreamMock = .{ .io = io };
    var server = try web_server.Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = test_ui_html,
    }, sm.handle());
    defer server.deinit();

    const srv_thread = try std.Thread.spawn(.{}, serverThreadMain, .{&server});
    defer {
        server.stop();
        srv_thread.join();
    }

    const port = server.port();

    const total_len: usize = 256 * 1024 + 91;
    var expected_xor: u8 = 0;
    {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
        const conn = try addr.connect(io, .{ .mode = .stream });
        defer conn.close(io);
        var wbuf: [4096]u8 = undefined;
        var sw = conn.writer(io, &wbuf);
        try sw.interface.print(
            "POST /api/sd/upload?path=BOOKS/streamed.epub HTTP/1.1\r\n" ++
                "Host: 127.0.0.1:{d}\r\n" ++
                "Content-Type: application/octet-stream\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n",
            .{ port, total_len },
        );
        var chunk: [16384]u8 = undefined;
        var sent: usize = 0;
        while (sent < total_len) {
            const n = @min(chunk.len, total_len - sent);
            for (0..n) |i| {
                const b: u8 = @truncate((sent + i) *% 17 +% 3);
                chunk[i] = b;
                expected_xor ^= b;
            }
            try sw.interface.writeAll(chunk[0..n]);
            sent += n;
        }
        try sw.interface.flush();

        var rbuf: [1024]u8 = undefined;
        var sr = conn.reader(io, &rbuf);
        var resp: std.ArrayList(u8) = .empty;
        defer resp.deinit(gpa);
        while (true) {
            const got = sr.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            try resp.appendSlice(gpa, got);
            sr.interface.toss(got.len);
        }
        try std.testing.expect(std.mem.indexOf(u8, resp.items, "200 OK") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp.items, "\"bytes\":262235") != null);
    }
    try std.testing.expectEqual(@as(u64, total_len), sm.bytes_seen);
    try std.testing.expectEqual(expected_xor, sm.xor_acc);
    try std.testing.expect(sm.chunks_seen >= 4);

    const over_req = try std.fmt.allocPrint(
        gpa,
        "POST /api/sd/upload?path=BOOKS/too_big.epub HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n\r\n",
        .{ port, sm.max_sd + 1 },
    );
    defer gpa.free(over_req);
    var over_resp = try rawHttpRequest(gpa, io, port, over_req);
    defer over_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 413), over_resp.status);
}

test "web_server loopback E2E: ELF upload uses per-read idle timeout instead of fixed total deadline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var mock: MockSession = .{ .io = io };
    var server = try web_server.Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = test_ui_html,
        .read_timeout_ms = 120,
    }, mock.handle());
    defer server.deinit();

    const srv_thread = try std.Thread.spawn(.{}, serverThreadMain, .{&server});
    defer {
        server.stop();
        srv_thread.join();
    }

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(server.port()) };
    const conn = try addr.connect(io, .{ .mode = .stream });
    defer conn.close(io);

    const part1 = "\x7fELF\x01\x01\x01\x00";
    const part2 = "0123456789abcdef";
    const part3 = "fedcba9876543210";
    const part4 = "slow-link-elf-ok";
    const total = part1.len + part2.len + part3.len + part4.len;

    var wbuf: [512]u8 = undefined;
    var sw = conn.writer(io, &wbuf);
    try sw.interface.print(
        "POST /api/elf?slot=cpu0&name=slow.elf&reboot=0 HTTP/1.1\r\n" ++
            "Host: 127.0.0.1:{d}\r\n" ++
            "Content-Type: application/octet-stream\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: close\r\n\r\n",
        .{ server.port(), total },
    );
    try sw.interface.flush();

    // Send 4 chunks spaced 50ms apart (~200ms total > 120ms read_timeout_ms, each gap < 120ms).
    for ([_][]const u8{ part1, part2, part3, part4 }) |chunk| {
        io.sleep(.fromMilliseconds(50), .awake) catch {};
        try sw.interface.writeAll(chunk);
        try sw.interface.flush();
    }

    var rbuf: [1024]u8 = undefined;
    var sr = conn.reader(io, &rbuf);
    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    while (true) {
        const got = sr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try resp.appendSlice(gpa, got);
        sr.interface.toss(got.len);
    }
    try std.testing.expect(std.mem.indexOf(u8, resp.items, "200 OK") != null);
    try std.testing.expectEqual(total, mock.cpu0_size);
}
