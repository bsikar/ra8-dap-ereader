//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap EPUB OPF package and NCX table-of-contents parsers with O(1)-RAM
//! on-demand `<itemref idref="..."/>` manifest resolution.

const std = @import("std");
const canvas4 = @import("canvas4");
const adapter = @import("epub_adapter.zig");

pub const MAX_MANIFEST_ITEMS: usize = 64;
pub const MAX_SPINE_ITEMS: usize = 512;
pub const MAX_TOC_POINTS: usize = 64;
pub const MAX_ID_LEN: usize = 48;
pub const MAX_HREF_LEN: usize = 96;
pub const MAX_META_LEN: usize = 96;
pub const MAX_XML_NESTING_DEPTH: usize = 64;
const MAX_NCX_LOOKAHEAD: usize = 4096;

pub const EpubError = adapter.EpubError;

pub const ManifestItem = struct {
    id_buf: [MAX_ID_LEN]u8 = @splat(0),
    id_len: u8 = 0,
    href_buf: [MAX_HREF_LEN]u8 = @splat(0),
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
    idref_buf: [MAX_ID_LEN]u8 = @splat(0),
    idref_len: u8 = 0,
    href_buf: [MAX_HREF_LEN]u8 = @splat(0),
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
    title_buf: [MAX_META_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_META_LEN]u8 = @splat(0),
    author_len: u8 = 0,
    lang_buf: [16]u8 = @splat(0),
    lang_len: u8 = 0,
    rtl_progression: bool = false,
    manifest: [MAX_MANIFEST_ITEMS]ManifestItem = @splat(.{}),
    manifest_count: usize = 0,
    total_manifest_count: u32 = 0,
    spine: [MAX_SPINE_ITEMS]SpineEntry = @splat(.{}),
    spine_count: usize = 0,
    total_spine_count: u32 = 0,
    ncx_href_buf: [MAX_HREF_LEN]u8 = @splat(0),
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
    label_buf: [MAX_META_LEN]u8 = @splat(0),
    label_len: u8 = 0,
    src_buf: [MAX_HREF_LEN]u8 = @splat(0),
    src_len: u8 = 0,

    pub fn label(self: *const TocNavPoint) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn src(self: *const TocNavPoint) []const u8 {
        return self.src_buf[0..self.src_len];
    }
};

pub const OpfSummary = struct {
    title_buf: [MAX_META_LEN]u8 = @splat(0),
    title_len: u8 = 0,
    author_buf: [MAX_META_LEN]u8 = @splat(0),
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

/// Lightweight O(1)-RAM OPF metadata scanner with no manifest/spine entry cap.
pub fn parseOpfMetadata(xml: []const u8) EpubError!OpfSummary {
    if (std.mem.indexOf(u8, xml, "<package") == null) return error.InvalidOpf;
    var sum = OpfSummary{};

    if (extractTagDecoded(xml, "dc:title") orelse extractTagDecoded(xml, "title")) |t| {
        sum.title_len = copyDecoded(&sum.title_buf, t);
    }
    if (extractTagDecoded(xml, "dc:creator") orelse extractTagDecoded(xml, "creator")) |a| {
        sum.author_len = copyDecoded(&sum.author_buf, a);
    }
    if (extractTagDecoded(xml, "dc:language") orelse extractTagDecoded(xml, "language")) |l| {
        sum.lang_len = copyDecoded(&sum.lang_buf, l);
    }

    if (std.mem.indexOf(u8, xml, "<spine")) |sp_start| {
        if (std.mem.indexOfScalar(u8, xml[sp_start..], '>')) |sp_end| {
            const spine_tag = xml[sp_start .. sp_start + sp_end + 1];
            if (extractAttr(spine_tag, "page-progression-direction")) |dir| {
                sum.rtl_progression = std.ascii.eqlIgnoreCase(dir, "rtl");
            }
        }
    }

    var cursor: usize = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<item") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 5 and isTagDelimiter(xml[start + 5])) {
            const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
            sum.manifest_count += 1;
            cursor = start + end_rel + 1;
        } else if (std.mem.startsWith(u8, xml[start..], "<itemref") and xml.len - start > 8 and isTagDelimiter(xml[start + 8])) {
            const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
            sum.spine_count += 1;
            cursor = start + end_rel + 1;
        } else {
            cursor = start + 5;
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
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<item") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 5 and !isTagDelimiter(xml[start + 5])) {
            cursor = start + 5;
            continue;
        }
        const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + end_rel + 1];
        cursor = start + end_rel + 1;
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
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<itemref") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 8 and !isTagDelimiter(xml[start + 8])) {
            cursor = start + 8;
            continue;
        }
        const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + end_rel + 1];
        cursor = start + end_rel + 1;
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
    if (std.mem.indexOf(u8, xml, "<package") == null) return error.InvalidOpf;
    pkg.* = .{};

    if (extractTagDecoded(xml, "dc:title") orelse extractTagDecoded(xml, "title")) |t| {
        pkg.title_len = copyDecoded(&pkg.title_buf, t);
    }
    if (extractTagDecoded(xml, "dc:creator") orelse extractTagDecoded(xml, "creator")) |a| {
        pkg.author_len = copyDecoded(&pkg.author_buf, a);
    }
    if (extractTagDecoded(xml, "dc:language") orelse extractTagDecoded(xml, "language")) |l| {
        pkg.lang_len = copyDecoded(&pkg.lang_buf, l);
    }

    var cursor: usize = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<item") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 5 and !isTagDelimiter(xml[start + 5])) {
            cursor = start + 5;
            continue;
        }
        const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + end_rel + 1];
        cursor = start + end_rel + 1;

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
        if (pkg.manifest_count < MAX_MANIFEST_ITEMS) {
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

    if (std.mem.indexOf(u8, xml, "<spine")) |sp_start| {
        if (std.mem.indexOfScalar(u8, xml[sp_start..], '>')) |sp_end| {
            const spine_tag = xml[sp_start .. sp_start + sp_end + 1];
            if (extractAttr(spine_tag, "page-progression-direction")) |dir| {
                pkg.rtl_progression = std.ascii.eqlIgnoreCase(dir, "rtl");
            }
        }
    }

    cursor = 0;
    while (cursor < xml.len) {
        const rel = std.mem.indexOf(u8, xml[cursor..], "<itemref") orelse break;
        const start = cursor + rel;
        if (xml.len - start > 8 and !isTagDelimiter(xml[start + 8])) {
            cursor = start + 8;
            continue;
        }
        const end_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + end_rel + 1];
        cursor = start + end_rel + 1;

        const idref = extractAttr(tag, "idref") orelse continue;
        if (idref.len == 0) continue;
        pkg.total_spine_count += 1;
        if (pkg.spine_count >= MAX_SPINE_ITEMS) {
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
pub fn parseOpf(xml: []const u8) EpubError!OpfPackage {
    var pkg: OpfPackage = undefined;
    try parseOpfInto(xml, &pkg);
    return pkg;
}

/// Parses an EPUB NCX table of contents (`<navPoint>` tree) into `out_toc`.
pub fn parseNcx(xml: []const u8, out_toc: []TocNavPoint) EpubError!usize {
    if (std.mem.indexOf(u8, xml, "<navMap") == null) return error.InvalidNcx;
    var count: usize = 0;
    var depth: usize = 0;
    var cursor: usize = 0;

    while (cursor < xml.len) {
        const lt = std.mem.indexOfScalar(u8, xml[cursor..], '<') orelse break;
        const start = cursor + lt;
        const gt_rel = std.mem.indexOfScalar(u8, xml[start..], '>') orelse return error.MalformedTag;
        const tag = xml[start .. start + gt_rel + 1];
        cursor = start + gt_rel + 1;

        if (std.mem.startsWith(u8, tag, "</navPoint")) {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (std.mem.startsWith(u8, tag, "<navPoint") and (tag.len > 9 and isTagDelimiter(tag[9]))) {
            if (depth >= MAX_XML_NESTING_DEPTH) return error.MalformedTag;
            const cur_depth: u8 = @intCast(@min(depth, 3));
            if (!isSelfClosingTag(tag)) depth += 1;
            if (count >= out_toc.len) continue;

            // Search ahead within bounded window to prevent O(N^2) DoS on unclosed navPoints.
            const look_len = @min(xml.len - cursor, MAX_NCX_LOOKAHEAD);
            const look_win = xml[cursor .. cursor + look_len];
            const next_open = std.mem.indexOf(u8, look_win, "<navPoint") orelse look_len;
            const next_close = std.mem.indexOf(u8, look_win, "</navPoint") orelse look_len;
            const span = look_win[0..@min(next_open, next_close)];

            var pt = TocNavPoint{ .depth = cur_depth };
            if (extractTagDecoded(span, "text")) |lbl| {
                pt.label_len = copyDecoded(&pt.label_buf, lbl);
            }
            if (std.mem.indexOf(u8, span, "<content")) |c_rel| {
                if (std.mem.indexOfScalar(u8, span[c_rel..], '>')) |c_end| {
                    const ctag = span[c_rel .. c_rel + c_end + 1];
                    if (extractAttr(ctag, "src")) |src_raw| {
                        pt.src_len = copyUtf8Trunc(&pt.src_buf, stripFragment(src_raw));
                    }
                }
            }
            out_toc[count] = pt;
            count += 1;
        }
    }
    return count;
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
                const wrote = adapter.decodeEntity(src[i + 1 .. i + semi], dst[out_i..]);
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
    return @intCast(canvas4.utf8SafeLen(dst[0..out_i]));
}

fn copyUtf8Trunc(dst: []u8, src: []const u8) u8 {
    return canvas4.copyUtf8Trunc(dst, src);
}
