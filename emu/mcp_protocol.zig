//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! JSON-RPC 2.0 protocol helpers, MCP tool schemas, grayscale PNG encoding,
//! and bounded multi-chunk stdio line framing for `emu/mcp_server.zig`.
const std = @import("std");
const ra8 = @import("ra8");

pub const tools_list_json =
    "{\"tools\":[" ++
    "{\"name\":\"ereader_load_firmware\",\"description\":\"Boot custom ereader (ra8p1) board with freestanding CPU0 M85 and optional CPU1 M33 ELF images.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"cpu0_elf\":{\"type\":\"string\"},\"cpu1_elf\":{\"type\":\"string\"}},\"required\":[\"cpu0_elf\"]}}," ++
    "{\"name\":\"ereader_run\",\"description\":\"Step CPU0 M85 and CPU1 M33 in lockstep rounds, optionally stopping on EPD refresh or audio playback.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rounds\":{\"type\":\"integer\"},\"cpu0_steps\":{\"type\":\"integer\"},\"cpu1_steps\":{\"type\":\"integer\"},\"until_epd_refresh\":{\"type\":\"boolean\"},\"until_audio_playing\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_read_regs\",\"description\":\"Read Cortex-M core registers for cpu0 or cpu1.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"core\":{\"type\":\"string\",\"enum\":[\"cpu0\",\"cpu1\"]}}}}," ++
    "{\"name\":\"ereader_read_mem\",\"description\":\"Read memory bytes and u32 words from cpu0 or cpu1 address space.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"core\":{\"type\":\"string\",\"enum\":[\"cpu0\",\"cpu1\"]},\"address\":{\"type\":\"integer\"},\"length\":{\"type\":\"integer\"}},\"required\":[\"address\"]}}," ++
    "{\"name\":\"ereader_peripheral_state\",\"description\":\"Inspect live ED060KHE EPD, TT21100 touch, TPS651851 PMIC, board faults, IPC mailbox, and AudioDaemon state.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"ereader_capture_epd\",\"description\":\"Capture live 1072x1448 8-bit grayscale PNG of the ED060KHE visible framebuffer to disk and/or base64 image block.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"output_path\":{\"type\":\"string\"},\"include_base64\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_touch_tap\",\"description\":\"Inject a real TT21100 touch down/up tap at (x, y) and run CPU0/CPU1 through touch handling and EPD refresh.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"integer\"},\"y\":{\"type\":\"integer\"},\"pressure\":{\"type\":\"integer\"},\"run_rounds\":{\"type\":\"integer\"}},\"required\":[\"x\",\"y\"]}}," ++
    "{\"name\":\"ereader_sd_attach\",\"description\":\"Attach a host FAT32 microSD image or create a fresh formatted FAT32 card on SDHI1.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"image_path\":{\"type\":\"string\"},\"size_mb\":{\"type\":\"integer\"},\"format_fat32\":{\"type\":\"boolean\"},\"label\":{\"type\":\"string\"},\"writable\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_sd_eject\",\"description\":\"Eject the microSD card from SDHI1, optionally flushing writable changes atomically to disk.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"sync_to_disk\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_control\",\"description\":\"Invoke a custom ereader parts/board control knob (e.g. pd.contract, thermal.temp_mc, wifi.telemetry, bt.link, button.press).\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"},\"arg\":{\"type\":\"string\"}},\"required\":[\"cmd\"]}}," ++
    "{\"name\":\"ereader_reset\",\"description\":\"Tear down and reset the active ereader emulator session.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}" ++
    "]}";

fn appendPngChunk(out: *std.ArrayList(u8), gpa: std.mem.Allocator, tag: *const [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_be);
    try out.appendSlice(gpa, tag);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(gpa, &crc_be);
}

/// Encodes packed 4-bit grayscale (`2 px/byte`, high nibble = even x) into a valid
/// 8-bit grayscale (`color_type = 0`, mode `L`) PNG using stored zlib blocks.
pub fn encodeGray4ToPng(gpa: std.mem.Allocator, packed_gray4: []const u8, width: u32, height: u32) ![]u8 {
    const row_bytes: usize = 1 + @as(usize, width);
    const raw_len: usize = row_bytes * @as(usize, height);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);

    const packed_stride: usize = (@as(usize, width) + 1) / 2;
    for (0..height) |y| {
        const dst_off = y * row_bytes;
        raw[dst_off] = 0; // PNG filter type 0 (None)
        const src_off = y * packed_stride;
        for (0..width) |x| {
            const idx = src_off + (x >> 1);
            const b: u8 = if (idx < packed_gray4.len) packed_gray4[idx] else 0xFF;
            const nib: u8 = if ((x & 1) == 0) (b >> 4) else (b & 0x0F);
            raw[dst_off + 1 + x] = nib * 17;
        }
    }

    const adler_val = std.hash.Adler32.hash(raw);

    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(gpa);
    try zlib.appendSlice(gpa, &.{ 0x78, 0x01 }); // CMF=8/32K, FLG=no-dict
    var pos: usize = 0;
    while (pos < raw.len) {
        const rem = raw.len - pos;
        const blk: u16 = @intCast(@min(rem, 65535));
        const is_last: u8 = if (pos + blk >= raw.len) 1 else 0;
        var hdr: [5]u8 = undefined;
        hdr[0] = is_last;
        std.mem.writeInt(u16, hdr[1..3], blk, .little);
        std.mem.writeInt(u16, hdr[3..5], ~blk, .little);
        try zlib.appendSlice(gpa, &hdr);
        try zlib.appendSlice(gpa, raw[pos .. pos + blk]);
        pos += blk;
    }
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler_val, .big);
    try zlib.appendSlice(gpa, &adler_be);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(gpa);
    try png.appendSlice(gpa, &.{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A });
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 0; // grayscale (mode L)
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(&png, gpa, "IHDR", &ihdr);
    try appendPngChunk(&png, gpa, "IDAT", zlib.items);
    try appendPngChunk(&png, gpa, "IEND", &.{});
    return png.toOwnedSlice(gpa);
}

pub fn writeId(w: *std.Io.Writer, id: ?std.json.Value) !void {
    if (id) |v| {
        try std.json.Stringify.value(v, .{}, w);
    } else {
        try w.writeAll("null");
    }
}

pub fn formatJsonRpcError(gpa: std.mem.Allocator, id: ?std.json.Value, code: i32, msg: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(&out.writer, id);
    try out.writer.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.value(msg, .{}, &out.writer);
    try out.writer.writeAll("}}\n");
    return out.toOwnedSlice();
}

pub fn formatToolTextResult(gpa: std.mem.Allocator, id: ?std.json.Value, text: []const u8, is_error: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(&out.writer, id);
    try out.writer.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, &out.writer);
    try out.writer.print("}}],\"isError\":{}}}}}\n", .{is_error});
    return out.toOwnedSlice();
}

pub fn getOptString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getOptInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn getOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn parseCore(obj: std.json.ObjectMap) !ra8.session.api.Core {
    const name = getOptString(obj, "core") orelse return .cpu0;
    if (std.mem.eql(u8, name, "cpu0")) return .cpu0;
    if (std.mem.eql(u8, name, "cpu1")) return .cpu1;
    return error.InvalidCore;
}

pub fn dispatchLine(
    gpa: std.mem.Allocator,
    ctx: anytype,
    comptime on_tool_call: fn (@TypeOf(ctx), ?std.json.Value, []const u8, std.json.ObjectMap) anyerror![]u8,
    line: []const u8,
) !?[]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch {
        return try formatJsonRpcError(gpa, null, -32700, "Parse error");
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return try formatJsonRpcError(gpa, null, -32600, "Invalid Request");
    }
    const obj = parsed.value.object;
    const id = obj.get("id");
    const method_val = obj.get("method") orelse {
        return try formatJsonRpcError(gpa, id, -32600, "Missing method");
    };
    if (method_val != .string) {
        return try formatJsonRpcError(gpa, id, -32600, "Method must be string");
    }
    const method = method_val.string;

    // Notifications require no JSON-RPC response.
    if (std.mem.startsWith(u8, method, "notifications/")) return null;

    if (std.mem.eql(u8, method, "initialize")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&out.writer, id);
        try out.writer.writeAll(
            ",\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}}," ++
                "\"serverInfo\":{\"name\":\"ra8-dap-ereader-mcp\",\"version\":\"0.1.0\"}}}\n",
        );
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "ping")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&out.writer, id);
        try out.writer.writeAll(",\"result\":{}}\n");
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&out.writer, id);
        try out.writer.writeAll(",\"result\":");
        try out.writer.writeAll(tools_list_json);
        try out.writer.writeAll("}\n");
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params_val = obj.get("params") orelse return try formatJsonRpcError(gpa, id, -32602, "Missing params");
        if (params_val != .object) return try formatJsonRpcError(gpa, id, -32602, "params must be object");
        const name_val = params_val.object.get("name") orelse return try formatJsonRpcError(gpa, id, -32602, "Missing tool name");
        if (name_val != .string) return try formatJsonRpcError(gpa, id, -32602, "Tool name must be string");
        var empty_map: std.json.ObjectMap = .empty;
        defer empty_map.deinit(gpa);
        const args_obj = if (params_val.object.get("arguments")) |av| switch (av) {
            .object => |m| m,
            .null => empty_map,
            else => return try formatJsonRpcError(gpa, id, -32602, "arguments must be object"),
        } else empty_map;
        return try on_tool_call(ctx, id, name_val.string, args_obj);
    }

    if (id == null) return null;
    return try formatJsonRpcError(gpa, id, -32601, "Method not found");
}

/// Reads newline-delimited JSON-RPC frames from `reader` and writes responses to `writer`.
/// Any line exceeding `line_limit` bytes across one or more chunks is drained cleanly
/// until `\n` (or EOF) and answered with JSON-RPC `-32600 "Line too large"`, without
/// splicing or corrupting the next message.
pub fn runLineStream(
    gpa: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    line_limit: usize,
    ctx: anytype,
    comptime on_line: fn (@TypeOf(ctx), []const u8) anyerror!?[]u8,
) !void {
    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);
    var line_overflow = false;

    while (true) {
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        var consumed: usize = 0;
        while (consumed < chunk.len) {
            const rem = chunk[consumed..];
            if (std.mem.indexOfScalar(u8, rem, '\n')) |nl| {
                if (line_overflow or nl > line_limit -| line_buf.items.len) {
                    const err_resp = try formatJsonRpcError(gpa, null, -32600, "Line too large");
                    defer gpa.free(err_resp);
                    try writer.writeAll(err_resp);
                    try writer.flush();
                } else {
                    try line_buf.appendSlice(gpa, rem[0..nl]);
                    if (try on_line(ctx, line_buf.items)) |resp| {
                        defer gpa.free(resp);
                        try writer.writeAll(resp);
                        try writer.flush();
                    }
                }
                line_buf.clearRetainingCapacity();
                line_overflow = false;
                consumed += nl + 1;
            } else {
                if (!line_overflow) {
                    if (rem.len > line_limit -| line_buf.items.len) {
                        line_overflow = true;
                        line_buf.clearRetainingCapacity();
                    } else {
                        try line_buf.appendSlice(gpa, rem);
                    }
                }
                consumed += rem.len;
            }
        }
        reader.toss(chunk.len);
    }

    if (line_overflow) {
        const err_resp = try formatJsonRpcError(gpa, null, -32600, "Line too large");
        defer gpa.free(err_resp);
        try writer.writeAll(err_resp);
        try writer.flush();
    } else if (line_buf.items.len > 0) {
        if (try on_line(ctx, line_buf.items)) |resp| {
            defer gpa.free(resp);
            try writer.writeAll(resp);
            try writer.flush();
        }
    }
}

test "runLineStream drains multi-chunk oversized lines without corrupting subsequent JSON-RPC messages" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Build a stream with:
    // 1. An oversized 120-byte line (exceeding 64-byte limit across many 16-byte chunks)
    //    whose prefix + suffix would otherwise look like valid JSON if spliced.
    // 2. A valid JSON-RPC ping right after the newline.
    // 3. A trailing oversized line with no newline at EOF.
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try payload.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"pad\":\"");
    try payload.appendNTimes(gpa, 'x', 80);
    try payload.appendSlice(gpa, "\"}\n");
    try payload.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"ping\"}\n");
    try payload.appendNTimes(gpa, 'y', 90);

    const file_w = try tmp.dir.createFile(io, "mcp_stream.jsonl", .{});
    try file_w.writeStreamingAll(io, payload.items);
    file_w.close(io);

    const file_r = try tmp.dir.openFile(io, "mcp_stream.jsonl", .{});
    defer file_r.close(io);

    // 16-byte streaming buffer forces every line above 16 bytes across multiple peekGreedy chunks.
    var rbuf: [16]u8 = undefined;
    var fr = file_r.readerStreaming(io, &rbuf);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    const DummyCtx = struct {
        gpa: std.mem.Allocator,
        calls: usize = 0,
        fn onToolCall(self: *@This(), id: ?std.json.Value, _: []const u8, _: std.json.ObjectMap) ![]u8 {
            return formatJsonRpcError(self.gpa, id, -32602, "unexpected tool call");
        }
        fn onLine(self: *@This(), line: []const u8) !?[]u8 {
            self.calls += 1;
            return dispatchLine(self.gpa, self, onToolCall, line);
        }
    };
    var ctx: DummyCtx = .{ .gpa = gpa };
    try runLineStream(gpa, &fr.interface, &out.writer, 64, &ctx, DummyCtx.onLine);

    // Only the single valid ping line must reach onLine; both oversized lines must emit -32600.
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.written(), "\n"), '\n');
    const resp1 = lines.next() orelse return error.TestUnexpectedResult;
    const resp2 = lines.next() orelse return error.TestUnexpectedResult;
    const resp3 = lines.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(?[]const u8, null), lines.next());

    try std.testing.expect(std.mem.indexOf(u8, resp1, "-32600") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp1, "Line too large") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "\"id\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "\"result\":{}") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp3, "-32600") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp3, "Line too large") != null);
}
