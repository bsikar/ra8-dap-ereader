//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap EPUB OPF package and NCX table-of-contents parsers with O(1)-RAM
//! on-demand `<itemref idref="..."/>` manifest resolution.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const adapter = @import("epub_adapter.zig");

pub const max_manifest_items: usize = 64;
pub const max_spine_items: usize = 512;
pub const max_toc_points: usize = 64;
pub const max_id_len: usize = 48;
pub const max_href_len: usize = 96;
pub const max_meta_len: usize = 96;
pub const max_xml_nesting_depth: usize = 64;
const max_ncx_lookahead: usize = 4096;

pub const EpubError = adapter.EpubError;

pub const ManifestItem = struct {
    id_buf: [max_id_len]u8 = @splat(0),
    id_len: u8 = 0,
    href_buf: [max_href_len]u8 = @splat(0),
    href_len: u8 = 0,
    is_xhtml: bool = false,
    is_ncx: bool = false,

    pub fn id(self: *const ManifestItem) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    pub fn href(self: *const ManifestItem) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

pub const SpineEntry = struct {
    idref_buf: [max_id_len]u8 = @splat(0),
    idref_len: u8 = 0,
    href_buf: [max_href_len]u8 = @splat(0),
    href_len: u8 = 0,
    manifest_index: ?u16 = null,

    pub fn idref(self: *const SpineEntry) []const u8 {
        return self.idref_buf[0..self.idref_len];
    }

    pub fn href(self: *const SpineEntry) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

pub const OpfPackage = struct {
    title_buf: [max_meta_len]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [max_meta_len]u8 = @splat(0),
    author_len: u8 = 0,
    lang_buf: [16]u8 = @splat(0),
    lang_len: u8 = 0,
    rtl_progression: bool = false,
    manifest: [max_manifest_items]ManifestItem = @splat(.{}),
    manifest_count: usize = 0,
    total_manifest_count: u32 = 0,
    spine: [max_spine_items]SpineEntry = @splat(.{}),
    spine_count: usize = 0,
    total_spine_count: u32 = 0,
    ncx_href_buf: [max_href_len]u8 = @splat(0),
    ncx_href_len: u8 = 0,
    truncated: bool = false,

    pub fn ncxHref(self: *const OpfPackage) ?[]const u8 {
        if (self.ncx_href_len == 0) return null;
        return self.ncx_href_buf[0..self.ncx_href_len];
    }

    pub fn title(self: *const OpfPackage) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpfPackage) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn language(self: *const OpfPackage) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }

    pub fn findManifestById(self: *const OpfPackage, target_id: []const u8) ?usize {
        for (0..self.manifest_count) |i| {
            if (std.mem.eql(u8, self.manifest[i].id(), target_id)) return i;
        }
        return null;
    }

    pub fn findSpineByHref(self: *const OpfPackage, target_href: []const u8) ?usize {
        const clean = stripFragment(target_href);
        for (0..self.spine_count) |i| {
            if (std.mem.eql(u8, self.spine[i].href(), clean)) return i;
        }
        return null;
    }
};

pub const TocNavPoint = struct {
    depth: u8 = 0,
    label_buf: [max_meta_len]u8 = @splat(0),
    label_len: u8 = 0,
    src_buf: [max_href_len]u8 = @splat(0),
    src_len: u8 = 0,

    pub fn label(self: *const TocNavPoint) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn src(self: *const TocNavPoint) []const u8 {
        return self.src_buf[0..self.src_len];
    }
};

pub const OpfSummary = struct {
    title_buf: [max_meta_len]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [max_meta_len]u8 = @splat(0),
    author_len: u8 = 0,
    lang_buf: [16]u8 = @splat(0),
    lang_len: u8 = 0,
    rtl_progression: bool = false,
    manifest_count: u32 = 0,
    spine_count: u32 = 0,

    pub fn title(self: *const OpfSummary) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn author(self: *const OpfSummary) []const u8 {
        return self.author_buf[0..self.author_len];
    }

    pub fn language(self: *const OpfSummary) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }
};

const TagOpenMatch = struct {
    start: usize,
    name_start: usize,
    name_end: usize,
};

/// Finds the next XML open tag `<local_name` or `<prefix:local_name` followed by a
/// tag delimiter (or EOF so truncated tags still report `MalformedTag`).
fn findTagOpen(xml: []const u8, start_cursor: usize, local_name: []const u8) ?TagOpenMatch {
    var cursor = start_cursor;
    while (cursor < xml.len) {
        const lt_rel = std.mem.indexOfScalar(u8, xml[cursor..], '<') orelse return null;
        const start = cursor + lt_rel;
        const after_lt = start + 1;
        if (after_lt >= xml.len) return null;
        const first = xml[after_lt];
        if (first == '/' or first == '!' or first == '?') {
            cursor = after_lt + 1;
            continue;
        }
        var end = after_lt;
        var colon_pos: ?usize = null;
        while (end < xml.len and !isTagDelimiter(xml[end])) : (end += 1) {
            if (xml[end] == ':') colon_pos = end;
        }
        const local_start = if (colon_pos) |cp| cp + 1 else after_lt;
        if (std.mem.eql(u8, xml[local_start..end], local_name)) {
            if (end == xml.len or isTagDelimiter(xml[end])) {
                return .{ .start = start, .name_start = after_lt, .name_end = end };
            }
        }
        cursor = end;
    }
    return null;
}

/// Lightweight O(1)-RAM OPF metadata scanner with no manifest/spine entry cap.
pub fn parseOpfMetadata(xml: []const u8) EpubError!OpfSummary {
    if (findTagOpen(xml, 0, "package") == null) return error.InvalidOpf;
    var sum = OpfSummary{};

    if (extractTagDecoded(xml, "dc:title") orelse extractTagDecodedByLocal(xml, "title")) |t| {
        sum.title_len = copyDecoded(&sum.title_buf, t);
    }
    if (extractTagDecoded(xml, "dc:creator") orelse extractTagDecodedByLocal(xml, "creator")) |a| {
        sum.author_len = copyDecoded(&sum.author_buf, a);
    }
    if (extractTagDecoded(xml, "dc:language") orelse extractTagDecodedByLocal(xml, "language")) |l| {
        sum.lang_len = copyDecoded(&sum.lang_buf, l);
    }

    if (findTagOpen(xml, 0, "spine")) |sp| {
        if (std.mem.indexOfScalar(u8, xml[sp.start..], '>')) |sp_end| {
            const spine_tag = xml[sp.start .. sp.start + sp_end + 1];
            if (extractAttr(spine_tag, "page-progression-direction")) |dir| {
                sum.rtl_progression = std.ascii.eqlIgnoreCase(dir, "rtl");
            }
        }
    }

    var cursor: usize = 0;
    while (cursor < xml.len) {
        const lt_rel = std.mem.indexOfScalar(u8, xml[cursor..], '<') orelse break;
        const start = cursor + lt_rel;
        const after_lt = start + 1;
        if (after_lt >= xml.len) break;
        const first = xml[after_lt];
        if (first == '/' or first == '!' or first == '?') {
            cursor = after_lt + 1;
            continue;
        }
        var end = after_lt;
        var colon_pos: ?usize = null;
        while (end < xml.len and !isTagDelimiter(xml[end])) : (end += 1) {
            if (xml[end] == ':') colon_pos = end;
        }
        const local_start = if (colon_pos) |cp| cp + 1 else after_lt;
        const local = xml[local_start..end];
        if (end < xml.len and isTagDelimiter(xml[end]) and std.mem.eql(u8, local, "item")) {
            const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
            sum.manifest_count += 1;
            cursor = start + end_rel + 1;
        } else if (end < xml.len and isTagDelimiter(xml[end]) and std.mem.eql(u8, local, "itemref")) {
            const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
            sum.spine_count += 1;
            cursor = start + end_rel + 1;
        } else {
            cursor = end;
        }
    }

    if (sum.spine_count == 0) return error.InvalidOpf;
    return sum;
}

pub const ResolvedManifestItem = struct {
    id: []const u8,
    href: []const u8,
    is_xhtml: bool,
    is_ncx: bool,
    index: usize,
};

/// O(1)-RAM on-demand manifest lookup directly over raw OPF XML (no entry cap).
pub fn findManifestItemInOpf(xml: []const u8, target_id: []const u8) EpubError!?ResolvedManifestItem {
    var cursor: usize = 0;
    var index: usize = 0;
    while (findTagOpen(xml, cursor, "item")) |m| {
        const end_rel = std.mem.indexOfScalar(u8, xml[m.start..], '>') orelse return error.MalformedTag;
        const tag = xml[m.start .. m.start + end_rel + 1];
        cursor = m.start + end_rel + 1;
        const id_val = extractAttr(tag, "id") orelse continue;
        const href_val = extractAttr(tag, "href") orelse continue;
        if (id_val.len == 0 or href_val.len == 0) continue;
        if (std.mem.eql(u8, id_val, target_id)) {
            const media = extractAttr(tag, "media-type") orelse "";
            return .{
                .id = id_val,
                .href = href_val,
                .is_xhtml = std.mem.indexOf(u8, media, "xhtml") != null or std.mem.indexOf(u8, media, "html") != null,
                .is_ncx = std.mem.indexOf(u8, media, "dtbncx") != null,
                .index = index,
            };
        }
        index += 1;
    }
    return null;
}

/// O(1)-RAM on-demand `<itemref idref="..."/>` href resolution for any spine index.
pub fn resolveSpineHrefInOpf(xml: []const u8, spine_index: usize) EpubError!?[]const u8 {
    var cursor: usize = 0;
    var cur_idx: usize = 0;
    while (findTagOpen(xml, cursor, "itemref")) |m| {
        const end_rel = std.mem.indexOfScalar(u8, xml[m.start..], '>') orelse return error.MalformedTag;
        const tag = xml[m.start .. m.start + end_rel + 1];
        cursor = m.start + end_rel + 1;
        const idref = extractAttr(tag, "idref") orelse continue;
        if (idref.len == 0) continue;
        if (cur_idx == spine_index) {
            const item = (try findManifestItemInOpf(xml, idref)) orelse return null;
            return item.href;
        }
        cur_idx += 1;
    }
    return null;
}

/// Parses an EPUB `.opf` package document into `pkg` without stack return copies.
/// Resolves `<itemref idref="..."/>` against raw OPF XML on demand (O(1) RAM) so
/// manifest size never truncates spine chapter hrefs or NCX discovery.
pub fn parseOpfInto(xml: []const u8, pkg: *OpfPackage) EpubError!void {
    if (findTagOpen(xml, 0, "package") == null) return error.InvalidOpf;
    pkg.* = .{};

    if (extractTagDecoded(xml, "dc:title") orelse extractTagDecodedByLocal(xml, "title")) |t| {
        pkg.title_len = copyDecoded(&pkg.title_buf, t);
    }
    if (extractTagDecoded(xml, "dc:creator") orelse extractTagDecodedByLocal(xml, "creator")) |a| {
        pkg.author_len = copyDecoded(&pkg.author_buf, a);
    }
    if (extractTagDecoded(xml, "dc:language") orelse extractTagDecodedByLocal(xml, "language")) |l| {
        pkg.lang_len = copyDecoded(&pkg.lang_buf, l);
    }

    var cursor: usize = 0;
    while (findTagOpen(xml, cursor, "item")) |m| {
        const end_rel = std.mem.indexOfScalar(u8, xml[m.start..], '>') orelse return error.MalformedTag;
        const tag = xml[m.start .. m.start + end_rel + 1];
        cursor = m.start + end_rel + 1;

        const id_val = extractAttr(tag, "id") orelse continue;
        const href_val = extractAttr(tag, "href") orelse continue;
        if (id_val.len == 0 or href_val.len == 0) continue;
        if (pkg.findManifestById(id_val) != null) continue;
        pkg.total_manifest_count += 1;
        const media = extractAttr(tag, "media-type") orelse "";
        const is_ncx = std.mem.indexOf(u8, media, "dtbncx") != null;
        if (is_ncx and pkg.ncx_href_len == 0) {
            pkg.ncx_href_len = copyUtf8Trunc(&pkg.ncx_href_buf, href_val);
        }
        if (pkg.manifest_count < max_manifest_items) {
            var item = ManifestItem{
                .is_xhtml = std.mem.indexOf(u8, media, "xhtml") != null or std.mem.indexOf(u8, media, "html") != null,
                .is_ncx = is_ncx,
            };
            item.id_len = copyUtf8Trunc(&item.id_buf, id_val);
            item.href_len = copyUtf8Trunc(&item.href_buf, href_val);
            pkg.manifest[pkg.manifest_count] = item;
            pkg.manifest_count += 1;
        }
    }

    if (findTagOpen(xml, 0, "spine")) |sp| {
        if (std.mem.indexOfScalar(u8, xml[sp.start..], '>')) |sp_end| {
            const spine_tag = xml[sp.start .. sp.start + sp_end + 1];
            if (extractAttr(spine_tag, "page-progression-direction")) |dir| {
                pkg.rtl_progression = std.ascii.eqlIgnoreCase(dir, "rtl");
            }
        }
    }

    cursor = 0;
    while (findTagOpen(xml, cursor, "itemref")) |m| {
        const end_rel = std.mem.indexOfScalar(u8, xml[m.start..], '>') orelse return error.MalformedTag;
        const tag = xml[m.start .. m.start + end_rel + 1];
        cursor = m.start + end_rel + 1;

        const idref = extractAttr(tag, "idref") orelse continue;
        if (idref.len == 0) continue;
        pkg.total_spine_count += 1;
        if (pkg.spine_count >= max_spine_items) {
            pkg.truncated = true;
            continue;
        }

        var entry = SpineEntry{};
        entry.idref_len = copyUtf8Trunc(&entry.idref_buf, idref);
        if (pkg.findManifestById(idref)) |midx| {
            entry.manifest_index = @intCast(midx);
            entry.href_len = copyUtf8Trunc(&entry.href_buf, pkg.manifest[midx].href());
        } else if (try findManifestItemInOpf(xml, idref)) |resolved| {
            entry.manifest_index = @intCast(@min(resolved.index, std.math.maxInt(u16)));
            entry.href_len = copyUtf8Trunc(&entry.href_buf, resolved.href);
        }
        pkg.spine[pkg.spine_count] = entry;
        pkg.spine_count += 1;
    }

    if (pkg.spine_count == 0) return error.InvalidOpf;
}

/// Parses an EPUB `.opf` package document into metadata, manifest cache, and full spine.
/// Host-only convenience wrapper: `OpfPackage` is ~87.5 KiB, exceeding the 32 KiB DTCM stack.
pub fn parseOpf(xml: []const u8) EpubError!OpfPackage {
    if (builtin.os.tag == .freestanding) {
        @compileError("parseOpf returns ~87.5 KiB OpfPackage by value; use parseOpfInto or parseOpfMetadata on freestanding");
    }
    var pkg: OpfPackage = undefined;
    try parseOpfInto(xml, &pkg);
    return pkg;
}

/// Streams EPUB NCX `<navPoint>` entries into `on_point` using a single `TocNavPoint` on stack.
/// Returning `false` from `on_point` stops parsing early without error.
pub fn parseNcxWithSink(
    xml: []const u8,
    ctx: ?*anyopaque,
    on_point: *const fn (?*anyopaque, *const TocNavPoint) bool,
) EpubError!usize {
    if (findTagOpen(xml, 0, "navMap") == null) return error.InvalidNcx;
    var count: usize = 0;
    var depth: usize = 0;
    var cursor: usize = 0;

    while (cursor < xml.len) {
        const lt = std.mem.indexOfScalar(u8, xml[cursor..], '<') orelse break;
        const start = cursor + lt;
        const gt_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + gt_rel + 1];
        cursor = start + gt_rel + 1;

        if (isTagLocalName(tag, true, "navPoint")) {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (isTagLocalName(tag, false, "navPoint")) {
            if (depth >= max_xml_nesting_depth) return error.MalformedTag;
            const cur_depth: u8 = @intCast(@min(depth, 3));
            if (!isSelfClosingTag(tag)) depth += 1;

            const look_len = @min(xml.len - cursor, max_ncx_lookahead);
            const look_win = xml[cursor .. cursor + look_len];
            const next_open = if (findTagOpen(look_win, 0, "navPoint")) |m| m.start else look_len;
            const next_close = findTagClose(look_win, 0, "navPoint") orelse look_len;
            const span = look_win[0..@min(next_open, next_close)];

            var pt = TocNavPoint{ .depth = cur_depth };
            if (extractTagDecodedByLocal(span, "text")) |lbl| {
                pt.label_len = copyDecoded(&pt.label_buf, lbl);
            }
            if (findTagOpen(span, 0, "content")) |cm| {
                if (std.mem.indexOfScalar(u8, span[cm.start..], '>')) |c_end| {
                    const ctag = span[cm.start .. cm.start + c_end + 1];
                    if (extractAttr(ctag, "src")) |src_raw| {
                        pt.src_len = copyUtf8Trunc(&pt.src_buf, stripFragment(src_raw));
                    }
                }
            }
            count += 1;
            if (!on_point(ctx, &pt)) return count;
        }
    }
    return count;
}

/// Parses an EPUB NCX table of contents (`<navPoint>` tree) into `out_toc`.
pub fn parseNcx(xml: []const u8, out_toc: []TocNavPoint) EpubError!usize {
    const Collect = struct {
        out: []TocNavPoint,
        n: usize = 0,
        fn onPoint(raw: ?*anyopaque, pt: *const TocNavPoint) bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.n < self.out.len) {
                self.out[self.n] = pt.*;
                self.n += 1;
            }
            return true;
        }
    };
    var col = Collect{ .out = out_toc };
    _ = try parseNcxWithSink(xml, &col, Collect.onPoint);
    return col.n;
}

fn isTagLocalName(tag: []const u8, closing: bool, local_name: []const u8) bool {
    if (tag.len < 3 or tag[0] != '<') return false;
    var p: usize = 1;
    if (closing) {
        if (tag[1] != '/') return false;
        p = 2;
    } else if (tag[1] == '/' or tag[1] == '!' or tag[1] == '?') {
        return false;
    }
    var end = p;
    var colon_pos: ?usize = null;
    while (end < tag.len and !isTagDelimiter(tag[end])) : (end += 1) {
        if (tag[end] == ':') colon_pos = end;
    }
    if (end >= tag.len) return false;
    const local_start = if (colon_pos) |cp| cp + 1 else p;
    return std.mem.eql(u8, tag[local_start..end], local_name);
}

fn findTagClose(xml: []const u8, start_cursor: usize, local_name: []const u8) ?usize {
    var cursor = start_cursor;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "</") orelse return null;
        const start = cursor + rel;
        var end = start + 2;
        var colon_pos: ?usize = null;
        while (end < xml.len and !isTagDelimiter(xml[end])) : (end += 1) {
            if (xml[end] == ':') colon_pos = end;
        }
        const local_start = if (colon_pos) |cp| cp + 1 else start + 2;
        if (std.mem.eql(u8, xml[local_start..end], local_name)) return start;
        cursor = end;
    }
    return null;
}

pub fn isSelfClosingTag(tag: []const u8) bool {
    if (tag.len < 3 or tag[tag.len - 1] != '>') return false;
    var j: usize = tag.len - 1;
    while (j > 0 and isAsciiSpace(tag[j - 1])) : (j -= 1) {}
    return j > 0 and tag[j - 1] == '/';
}

pub fn isTagDelimiter(ch: u8) bool {
    return ch == '>' or ch == '/' or isAsciiSpace(ch);
}

pub fn isAsciiSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n';
}

fn stripFragment(href: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, href, '#')) |hash| return href[0..hash];
    return href;
}

fn extractAttr(tag: []const u8, comptime attr_name: []const u8) ?[]const u8 {
    const dq = attr_name ++ "=\"";
    var cur: usize = 0;
    while (cur < tag.len) {
        const rel = std.mem.indexOf(u8, tag[cur..], dq) orelse break;
        const pos = cur + rel;
        if (pos == 0 or isAsciiSpace(tag[pos - 1])) {
            const s = pos + dq.len;
            const e = std.mem.indexOfScalar(u8, tag[s..], '"') orelse return null;
            return tag[s .. s + e];
        }
        cur = pos + 1;
    }
    const sq = attr_name ++ "='";
    cur = 0;
    while (cur < tag.len) {
        const rel = std.mem.indexOf(u8, tag[cur..], sq) orelse break;
        const pos = cur + rel;
        if (pos == 0 or isAsciiSpace(tag[pos - 1])) {
            const s = pos + sq.len;
            const e = std.mem.indexOfScalar(u8, tag[s..], '\'') orelse return null;
            return tag[s .. s + e];
        }
        cur = pos + 1;
    }
    return null;
}

fn extractTagDecodedByLocal(xml: []const u8, local_name: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (findTagOpen(xml, cursor, local_name)) |m| {
        const gt_rel = std.mem.indexOfScalar(u8, xml[m.start..], '>') orelse return null;
        const body_start = m.start + gt_rel + 1;
        if (isSelfClosingTag(xml[m.start..body_start])) {
            cursor = body_start;
            continue;
        }
        const close_pos = findTagClose(xml, body_start, local_name) orelse return null;
        return std.mem.trim(u8, xml[body_start..close_pos], " \t\r\n");
    }
    return null;
}

fn extractTagDecoded(xml: []const u8, comptime tag_name: []const u8) ?[]const u8 {
    const open_prefix = "<" ++ tag_name;
    const close_tag = "</" ++ tag_name ++ ">";
    var cursor: usize = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], open_prefix) orelse return null;
        const start = cursor + rel;
        const after_name = start + open_prefix.len;
        if (after_name >= xml.len or !isTagDelimiter(xml[after_name])) {
            cursor = after_name;
            continue;
        }
        const gt_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return null;
        const body_start = start + gt_rel + 1;
        const close_rel = std.mem.indexOf(u8, xml[body_start..], close_tag) orelse return null;
        return std.mem.trim(u8, xml[body_start .. body_start + close_rel], " \t\r\n");
    }
    return null;
}

fn copyDecoded(dst: []u8, src: []const u8) u8 {
    var out_i: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_i < dst.len) {
        if (src[i] == '&') {
            if (std.mem.indexOfScalar(u8, src[i .. i + @min(@as(usize, 12), src.len - i)], ';')) |semi| {
                const wrote = decodeEntity(src[i + 1 .. i + semi], dst[out_i..]);
                if (wrote > 0) {
                    out_i += wrote;
                    i += semi + 1;
                    continue;
                }
            }
        }
        dst[out_i] = src[i];
        out_i += 1;
        i += 1;
    }
    return @intCast(ui_gfx.utf8SafeLen(dst[0..out_i]));
}

const copyUtf8Trunc = ui_gfx.copyUtf8Trunc;

fn writeEntitySlice(dst: []u8, s: []const u8) usize {
    const n = @min(dst.len, s.len);
    @memcpy(dst[0..n], s[0..n]);
    return n;
}

pub fn parseUintRadix(digits: []const u8, radix: u8) ?u64 {
    if (digits.len == 0 or (radix != 10 and radix != 16)) return null;
    var acc: u64 = 0;
    for (digits) |ch| {
        const d: u64 = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (radix == 16 and ch >= 'a' and ch <= 'f')
            ch - 'a' + 10
        else if (radix == 16 and ch >= 'A' and ch <= 'F')
            ch - 'A' + 10
        else
            return null;
        acc = std.math.mul(u64, acc, radix) catch return null;
        acc = std.math.add(u64, acc, d) catch return null;
    }
    return acc;
}

pub fn decodeEntity(body: []const u8, out: []u8) usize {
    if (body.len == 0 or out.len == 0) return 0;
    if (std.mem.eql(u8, body, "amp")) return writeEntitySlice(out, "&");
    if (std.mem.eql(u8, body, "lt")) return writeEntitySlice(out, "<");
    if (std.mem.eql(u8, body, "gt")) return writeEntitySlice(out, ">");
    if (std.mem.eql(u8, body, "quot")) return writeEntitySlice(out, "\"");
    if (std.mem.eql(u8, body, "apos")) return writeEntitySlice(out, "'");
    if (std.mem.eql(u8, body, "nbsp") or std.mem.eql(u8, body, "ensp") or std.mem.eql(u8, body, "emsp") or std.mem.eql(u8, body, "thinsp")) return writeEntitySlice(out, " ");
    if (std.mem.eql(u8, body, "shy")) return writeEntitySlice(out, "\xC2\xAD");
    if (std.mem.eql(u8, body, "lsquo") or std.mem.eql(u8, body, "sbquo") or std.mem.eql(u8, body, "lsaquo")) return writeEntitySlice(out, "\xE2\x80\x98");
    if (std.mem.eql(u8, body, "rsquo") or std.mem.eql(u8, body, "rsaquo")) return writeEntitySlice(out, "\xE2\x80\x99");
    if (std.mem.eql(u8, body, "ldquo") or std.mem.eql(u8, body, "laquo") or std.mem.eql(u8, body, "bdquo")) return writeEntitySlice(out, "\xE2\x80\x9C");
    if (std.mem.eql(u8, body, "rdquo") or std.mem.eql(u8, body, "raquo")) return writeEntitySlice(out, "\xE2\x80\x9D");
    if (std.mem.eql(u8, body, "mdash")) return writeEntitySlice(out, "\xE2\x80\x94");
    if (std.mem.eql(u8, body, "ndash")) return writeEntitySlice(out, "\xE2\x80\x93");
    if (std.mem.eql(u8, body, "hellip")) return writeEntitySlice(out, "\xE2\x80\xA6");
    if (std.mem.eql(u8, body, "middot")) return writeEntitySlice(out, "\xC2\xB7");

    if (body[0] == '#' and body.len >= 2) {
        const is_hex = (body[1] == 'x' or body[1] == 'X');
        const digits = if (is_hex) body[2..] else body[1..];
        const raw = parseUintRadix(digits, if (is_hex) 16 else 10) orelse return 0;
        const cp = std.math.cast(u21, raw) orelse return 0;
        if (cp == 0 or cp == 0x7F or (cp < 0x20 and cp != '\t' and cp != '\n' and cp != '\r')) return 0;
        if (!std.unicode.utf8ValidCodepoint(cp)) return 0;
        const needed = std.unicode.utf8CodepointSequenceLength(cp) catch return 0;
        if (needed > out.len) return 0;
        return std.unicode.utf8Encode(cp, out) catch 0;
    }
    return 0;
}

pub noinline fn populateOpfPkgSummary(dst: *?OpfPackage, sum: OpfSummary) void {
    dst.* = undefined;
    const pkg = &dst.*.?;
    pkg.title_len = sum.title_len;
    @memcpy(pkg.title_buf[0..sum.title_len], sum.title());
    pkg.author_len = sum.author_len;
    @memcpy(pkg.author_buf[0..sum.author_len], sum.author());
    pkg.lang_len = sum.lang_len;
    @memcpy(pkg.lang_buf[0..sum.lang_len], sum.language());
    pkg.rtl_progression = sum.rtl_progression;
    pkg.manifest_count = 0;
    pkg.total_manifest_count = sum.manifest_count;
    pkg.spine_count = @intCast(@min(sum.spine_count, max_spine_items));
    pkg.total_spine_count = sum.spine_count;
    pkg.ncx_href_len = 0;
    pkg.truncated = false;
}

pub fn isFrontMatterHref(href: []const u8) bool {
    const tags = [_][]const u8{ "titlepage", "imprint", "epigraph", "frontispiece", "halftitle", "colophon", "uncopyright", "cover" };
    for (tags) |tag| {
        if (std.mem.indexOf(u8, href, tag) != null) return true;
    }
    return false;
}

pub fn findNcxHrefInOpf(xml: []const u8) ?[]const u8 {
    var cursor: usize = 0;
    while (findTagOpen(xml, cursor, "item")) |m| {
        const end_rel = std.mem.indexOfScalar(u8, xml[m.start..], '>') orelse break;
        const tag = xml[m.start .. m.start + end_rel + 1];
        cursor = m.start + end_rel + 1;
        if (std.mem.indexOf(u8, tag, "dtbncx") == null) continue;
        if (extractAttr(tag, "href")) |href_val| {
            if (href_val.len > 0) return href_val;
        }
    }
    return null;
}

pub fn isInlineQuoteTag(tag: []const u8) ?[]const u8 {
    if (tag.len < 3 or tag[0] != '<') return null;
    const closing = tag[1] == '/';
    const p: usize = if (closing) 2 else 1;
    if (p >= tag.len or (tag[p] != 'q' and tag[p] != 'Q')) return null;
    if (p + 1 < tag.len and tag[p + 1] != '>' and tag[p + 1] != ' ' and tag[p + 1] != '\t' and tag[p + 1] != '/') return null;
    return if (closing) "\xE2\x80\x9D" else "\xE2\x80\x9C";
}

test "epub_opf supports XML-namespaced EPUB 3 opf tags across metadata, parseOpfInto, and lookups" {
    const epub3_ns_opf =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<opf:package xmlns:opf="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/" version="3.0">
        \\  <opf:metadata>
        \\    <dc:title id="t1">Akira &amp; Friends</dc:title>
        \\    <dc:creator>Katsuhiro Otomo</dc:creator>
        \\    <dc:language>ja</dc:language>
        \\  </opf:metadata>
        \\  <opf:manifest>
        \\    <opf:item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
        \\    <opf:item id="ch1" href="text/ch01.xhtml" media-type="application/xhtml+xml"/>
        \\    <opf:item id="ch2" href="text/ch02.xhtml" media-type="application/xhtml+xml"/>
        \\  </opf:manifest>
        \\  <opf:spine toc="ncx" page-progression-direction="rtl">
        \\    <opf:itemref idref="ch1"/>
        \\    <opf:itemref idref="ch2"/>
        \\  </opf:spine>
        \\</opf:package>
    ;

    const sum = try parseOpfMetadata(epub3_ns_opf);
    try std.testing.expectEqualStrings("Akira & Friends", sum.title());
    try std.testing.expectEqualStrings("Katsuhiro Otomo", sum.author());
    try std.testing.expectEqualStrings("ja", sum.language());
    try std.testing.expect(sum.rtl_progression);
    try std.testing.expectEqual(@as(u32, 3), sum.manifest_count);
    try std.testing.expectEqual(@as(u32, 2), sum.spine_count);

    var pkg: OpfPackage = undefined;
    try parseOpfInto(epub3_ns_opf, &pkg);
    try std.testing.expectEqualStrings("Akira & Friends", pkg.title());
    try std.testing.expectEqualStrings("Katsuhiro Otomo", pkg.author());
    try std.testing.expect(pkg.rtl_progression);
    try std.testing.expectEqual(@as(usize, 3), pkg.manifest_count);
    try std.testing.expectEqual(@as(usize, 2), pkg.spine_count);
    try std.testing.expectEqualStrings("text/ch01.xhtml", pkg.spine[0].href());
    try std.testing.expectEqualStrings("text/ch02.xhtml", pkg.spine[1].href());
    try std.testing.expectEqualStrings("toc.ncx", pkg.ncxHref().?);
    try std.testing.expectEqualStrings("toc.ncx", findNcxHrefInOpf(epub3_ns_opf).?);

    const ch2_href = (try resolveSpineHrefInOpf(epub3_ns_opf, 1)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("text/ch02.xhtml", ch2_href);
    const ch1_item = (try findManifestItemInOpf(epub3_ns_opf, "ch1")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(ch1_item.is_xhtml);

    // Malformed / truncated namespaced tags still return error.MalformedTag.
    try std.testing.expectError(error.MalformedTag, parseOpfMetadata("<opf:package><opf:manifest><opf:item id=\"a\""));
    try std.testing.expectError(error.MalformedTag, parseOpfMetadata("<opf:package><opf:spine><opf:itemref idref=\"a\""));
    try std.testing.expectError(error.MalformedTag, parseOpfInto("<opf:package><opf:manifest><opf:item", &pkg));
    try std.testing.expectError(error.MalformedTag, parseOpfInto("<opf:package><opf:spine><opf:itemref", &pkg));
}

test "epub_opf parseNcxWithSink streams navPoints with early stop and XML namespaces" {
    const ncx =
        \\<ncx:ncx xmlns:ncx="http://www.daisy.org/z3986/2005/ncx/">
        \\  <ncx:navMap>
        \\    <ncx:navPoint id="p1"><ncx:navLabel><ncx:text>Prologue</ncx:text></ncx:navLabel><ncx:content src="ch0.xhtml#top"/></ncx:navPoint>
        \\    <ncx:navPoint id="p2"><ncx:navLabel><ncx:text>Chapter 1</ncx:text></ncx:navLabel><ncx:content src="ch1.xhtml"/></ncx:navPoint>
        \\  </ncx:navMap>
        \\</ncx:ncx>
    ;
    var pts: [4]TocNavPoint = undefined;
    const n = try parseNcx(ncx, &pts);
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("Prologue", pts[0].label());
    try std.testing.expectEqualStrings("ch0.xhtml", pts[0].src());
    try std.testing.expectEqualStrings("Chapter 1", pts[1].label());

    const Early = struct {
        seen: usize = 0,
        fn cb(raw: ?*anyopaque, _: *const TocNavPoint) bool {
            const s: *@This() = @ptrCast(@alignCast(raw.?));
            s.seen += 1;
            return false;
        }
    };
    var early = Early{};
    const stopped = try parseNcxWithSink(ncx, &early, Early.cb);
    try std.testing.expectEqual(@as(usize, 1), stopped);
    try std.testing.expectEqual(@as(usize, 1), early.seen);
}
