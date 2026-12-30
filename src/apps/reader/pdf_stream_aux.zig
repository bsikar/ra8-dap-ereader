//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap PDF dictionary/reference closure and stream-rewriting helpers
//! shared by `pdf_stream.zig` during bounded-RAM single-page mini-PDF
//! materialization.

const std = @import("std");
const fw_pdf = @import("fw_pdf");
const pdf_xref = @import("pdf_xref.zig");

pub const PdfError = pdf_xref.PdfError;
pub const max_closure_objs: usize = 96;

pub fn emitDecryptedStreamObj(
    out_pdf: []u8,
    pos: *usize,
    oid: u32,
    dict_bytes: []const u8,
    plain_stream: []const u8,
) PdfError!void {
    try appendUint(out_pdf, pos, oid);
    try appendBytes(out_pdf, pos, " 0 obj\n<< ");
    var lex = fw_pdf.lexer.Lexer.init(dict_bytes);
    while (true) {
        lex.skipWhitespaceAndComments();
        if (lex.pos >= dict_bytes.len) break;
        const k_start = lex.pos;
        const k_tok = lex.nextToken() catch break;
        const k_name = switch (k_tok) {
            .name => |n| n,
            else => break,
        };
        _ = lex.parseValue(0) catch break;
        const v_end = lex.pos;
        if (fw_pdf.lexer.nameEql(k_name, "Length")) continue;
        try appendBytes(out_pdf, pos, dict_bytes[k_start..v_end]);
        try appendBytes(out_pdf, pos, " ");
    }
    try appendBytes(out_pdf, pos, "/Length ");
    try appendUint(out_pdf, pos, plain_stream.len);
    try appendBytes(out_pdf, pos, " >>\nstream\n");
    try appendBytes(out_pdf, pos, plain_stream);
    try appendBytes(out_pdf, pos, "\nendstream\nendobj\n");
}

pub fn findDictRawValueSlice(dict_bytes: []const u8, key: []const u8) ?[]const u8 {
    var lex = fw_pdf.lexer.Lexer.init(dict_bytes);
    while (true) {
        lex.skipWhitespaceAndComments();
        if (lex.pos >= dict_bytes.len) return null;
        const k_tok = lex.nextToken() catch return null;
        const k_name = switch (k_tok) {
            .name => |n| n,
            else => return null,
        };
        lex.skipWhitespaceAndComments();
        const v_start = lex.pos;
        _ = lex.parseValue(0) catch return null;
        const v_end = lex.pos;
        if (fw_pdf.lexer.nameEql(k_name, key)) {
            return std.mem.trim(u8, dict_bytes[v_start..v_end], " \t\r\n");
        }
    }
}

pub fn collectDictRefsSkipParent(
    dict_bytes: []const u8,
    q: *[max_closure_objs]u32,
    qt: *usize,
    vis: *[max_closure_objs]u32,
    vc: *usize,
    max_obj: *u32,
    skip_num: u32,
) void {
    var lex = fw_pdf.lexer.Lexer.init(dict_bytes);
    while (true) {
        lex.skipWhitespaceAndComments();
        if (lex.pos >= dict_bytes.len) break;
        const k_tok = lex.nextToken() catch break;
        const k_name = switch (k_tok) {
            .name => |n| n,
            else => break,
        };
        lex.skipWhitespaceAndComments();
        const v_start = lex.pos;
        _ = lex.parseValue(0) catch break;
        const v_end = lex.pos;
        if (fw_pdf.lexer.nameEql(k_name, "Parent") or fw_pdf.lexer.nameEql(k_name, "Prev") or fw_pdf.lexer.nameEql(k_name, "Next")) {
            continue;
        }
        collectRefsInSlice(dict_bytes[v_start..v_end], q, qt, vis, vc, max_obj, skip_num);
    }
}

pub fn collectRefsInSlice(
    slice: []const u8,
    q: *[max_closure_objs]u32,
    qt: *usize,
    vis: *[max_closure_objs]u32,
    vc: *usize,
    max_obj: *u32,
    skip_num: u32,
) void {
    var lex = fw_pdf.lexer.Lexer.init(slice);
    var prev2: ?u32 = null;
    var prev1: ?u32 = null;
    while (true) {
        const tok = lex.nextToken() catch break;
        switch (tok) {
            .eof => break,
            .integer => |v| {
                prev2 = prev1;
                prev1 = if (v >= 0 and v <= std.math.maxInt(u32)) @intCast(v) else null;
            },
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "R") and prev2 != null and prev1 != null) {
                    const num = prev2.?;
                    if (num != 0 and num != skip_num) {
                        var seen = false;
                        for (vis[0..vc.*]) |v| {
                            if (v == num) {
                                seen = true;
                                break;
                            }
                        }
                        if (!seen and vc.* < max_closure_objs and qt.* < max_closure_objs) {
                            vis[vc.*] = num;
                            vc.* += 1;
                            q[qt.*] = num;
                            qt.* += 1;
                            if (num > max_obj.*) max_obj.* = num;
                        }
                    }
                }
                prev2 = null;
                prev1 = null;
            },
            else => {
                prev2 = null;
                prev1 = null;
            },
        }
    }
}

pub fn appendBytes(dst: []u8, pos: *usize, src: []const u8) PdfError!void {
    if (src.len > dst.len - pos.*) return error.BufferTooSmall;
    @memcpy(dst[pos.* .. pos.* + src.len], src);
    pos.* += src.len;
}

pub fn appendUint(dst: []u8, pos: *usize, val: u64) PdfError!void {
    var tmp: [24]u8 = undefined;
    var n: usize = 0;
    var v = val;
    if (v == 0) {
        try appendBytes(dst, pos, "0");
        return;
    }
    while (v > 0) : (v /= 10) {
        tmp[n] = @as(u8, @intCast(v % 10)) + '0';
        n += 1;
    }
    if (n > dst.len - pos.*) return error.BufferTooSmall;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        dst[pos.* + i] = tmp[n - 1 - i];
    }
    pos.* += n;
}

pub fn appendInt(dst: []u8, pos: *usize, val: i64) PdfError!void {
    if (val < 0) {
        try appendBytes(dst, pos, "-");
        const mag: u64 = @intCast(-val);
        try appendUint(dst, pos, mag);
    } else {
        try appendUint(dst, pos, @intCast(val));
    }
}

pub fn appendZeroPad10(dst: []u8, pos: *usize, val: u64) PdfError!void {
    if (10 > dst.len - pos.*) return error.BufferTooSmall;
    var v = val;
    var i: usize = 10;
    while (i > 0) {
        i -= 1;
        dst[pos.* + i] = @as(u8, @intCast(v % 10)) + '0';
        v /= 10;
    }
    pos.* += 10;
}

/// Zero-dependency fixed-point formatter (`%.2f` without pulling Dragonbox/Ryu into MRAM).
pub fn appendFixed2(dst: []u8, pos: *usize, val: f32) PdfError!void {
    const safe = if (std.math.isFinite(val)) std.math.clamp(val, -1_000_000.0, 1_000_000.0) else 0.0;
    const scaled_i64: i64 = @intFromFloat(@round(safe * 100.0));
    const neg = scaled_i64 < 0;
    const abs_val: u64 = if (neg) @intCast(-scaled_i64) else @intCast(scaled_i64);
    if (neg) try appendBytes(dst, pos, "-");
    try appendUint(dst, pos, abs_val / 100);
    const frac = abs_val % 100;
    if (frac != 0) {
        try appendBytes(dst, pos, ".");
        const d1: u8 = @as(u8, @intCast(frac / 10)) + '0';
        const d2: u8 = @as(u8, @intCast(frac % 10)) + '0';
        const pair = [2]u8{ d1, d2 };
        try appendBytes(dst, pos, &pair);
    }
}

test "pdf_stream_aux extracts dict slices, skips Parent refs, and rewrites stream Length" {
    const dict = "/Parent 2 0 R /Resources << /Font << /F1 5 0 R >> >> /Contents [4 0 R 9 0 R]";
    try std.testing.expectEqualStrings("[4 0 R 9 0 R]", findDictRawValueSlice(dict, "Contents").?);
    var q: [max_closure_objs]u32 = undefined;
    var vis: [max_closure_objs]u32 = undefined;
    var qt: usize = 0;
    var vc: usize = 0;
    var max_id: u32 = 3;
    collectDictRefsSkipParent(dict, &q, &qt, &vis, &vc, &max_id, 3);
    try std.testing.expectEqual(@as(usize, 3), qt);
    try std.testing.expectEqual(@as(u32, 5), q[0]);
    try std.testing.expectEqual(@as(u32, 4), q[1]);
    try std.testing.expectEqual(@as(u32, 9), q[2]);

    var out: [256]u8 = undefined;
    var pos: usize = 0;
    try emitDecryptedStreamObj(&out, &pos, 4, "/Filter /FlateDecode /Length 999", "abc");
    try std.testing.expect(std.mem.indexOf(u8, out[0..pos], "/Length 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[0..pos], "/Length 999") == null);
}
