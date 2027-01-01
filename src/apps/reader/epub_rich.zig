//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Rich EPUB XHTML helpers: inline style spans (bold/italic/sup/sub/link/blockquote/table),
//! EPUB 3 `nav.xhtml` TOC parsing (up to 256 entries), `rendition:layout` & inline
//! `<img>`/`<svg><image>` extraction, footnote fragment resolution, and windowed
//! pagination beyond the legacy 256-page cap. Pure freestanding zero-heap Zig.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const opf_mod = @import("epub_opf.zig");

pub const max_nav_toc_entries: usize = 256;
pub const max_inline_images: usize = 32;
pub const max_inline_links: usize = 32;
pub const max_href_len: usize = 128;
pub const page_window_size: usize = 256;

pub const InlineStyleFlags = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    superscript: bool = false,
    subscript: bool = false,
    link: bool = false,
    blockquote: bool = false,
    table_row: bool = false,
    code: bool = false,
};

pub const InlineLink = struct {
    text_buf: [64]u8 = @splat(0),
    text_len: u8 = 0,
    href_buf: [max_href_len]u8 = @splat(0),
    href_len: u8 = 0,
    line_index: u8 = 0,
    src_offset: u32 = 0,

    pub fn text(self: *const InlineLink) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    pub fn href(self: *const InlineLink) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

pub const InlineImageRef = struct {
    src_buf: [max_href_len]u8 = @splat(0),
    src_len: u8 = 0,
    alt_buf: [64]u8 = @splat(0),
    alt_len: u8 = 0,
    is_svg: bool = false,
    src_offset: u32 = 0,

    pub fn src(self: *const InlineImageRef) []const u8 {
        return self.src_buf[0..self.src_len];
    }

    pub fn alt(self: *const InlineImageRef) []const u8 {
        return self.alt_buf[0..self.alt_len];
    }
};

pub const RenditionLayout = enum(u8) {
    reflowable = 0,
    pre_paginated = 1,
    image_dominant = 2,
};

pub const NavTocEntry = struct {
    title_buf: [80]u8 = @splat(0),
    title_len: u8 = 0,
    href_buf: [max_href_len]u8 = @splat(0),
    href_len: u8 = 0,
    depth: u8 = 0,

    pub fn title(self: *const NavTocEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn href(self: *const NavTocEntry) []const u8 {
        return self.href_buf[0..self.href_len];
    }
};

/// Windowed page-offset table allowing chapters of arbitrary length (> 256 pages)
/// by sliding a 256-page window over `window_base_page..window_base_page+count`.
pub const WindowedPageIndex = struct {
    window_base_page: u32 = 0,
    window_count: u16 = 0,
    total_pages: u32 = 0,
    offsets: [page_window_size]u32 = @splat(0),
    ends: [page_window_size]u32 = @splat(0),

    pub fn reset(self: *WindowedPageIndex, base_page: u32) void {
        self.window_base_page = base_page;
        self.window_count = 0;
    }

    pub fn recordPage(self: *WindowedPageIndex, global_page: u32, start_byte: u32, end_byte: u32) void {
        if (global_page + 1 > self.total_pages) self.total_pages = global_page + 1;
        if (global_page >= self.window_base_page and global_page < self.window_base_page + page_window_size) {
            const slot: usize = @intCast(global_page - self.window_base_page);
            self.offsets[slot] = start_byte;
            self.ends[slot] = end_byte;
            if (slot + 1 > self.window_count) self.window_count = @intCast(slot + 1);
        }
    }

    pub fn spanForPage(self: *const WindowedPageIndex, global_page: u32) ?struct { start: u32, end: u32 } {
        if (global_page < self.window_base_page) return null;
        const rel = global_page - self.window_base_page;
        if (rel >= self.window_count) return null;
        return .{ .start = self.offsets[rel], .end = self.ends[rel] };
    }
};

/// Detects EPUB 3 `rendition:layout` (`pre-paginated`) from OPF XML or image-dominant
/// XHTML chapters (webtoons/fixed-layout comics wrapped as EPUB).
pub fn detectRenditionLayout(opf_xml: []const u8, chapter_xhtml: []const u8) RenditionLayout {
    if (containsIgnoreCase(opf_xml, "pre-paginated")) return .pre_paginated;
    var imgs: [4]InlineImageRef = @splat(.{});
    const img_count = extractInlineImages(chapter_xhtml, &imgs);
    if (img_count > 0) {
        const text_bytes = countVisibleTextBytes(chapter_xhtml);
        if (text_bytes < 48) return .image_dominant;
    }
    return .reflowable;
}

/// Extracts `<img src=...>` and `<svg><image href/xlink:href=...>` references from XHTML.
pub fn extractInlineImages(xhtml: []const u8, out: []InlineImageRef) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < xhtml.len and count < out.len) {
        const lt = std.mem.indexOfScalarPos(u8, xhtml, i, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, xhtml, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, xhtml[lt + 1 .. gt], " \t\r\n");
        const is_img = startsWithTag(tag, "img");
        const is_svg_img = startsWithTag(tag, "image");
        if (is_img or is_svg_img) {
            const src_val = extractAttr(tag, "src") orelse
                extractAttr(tag, "xlink:href") orelse
                extractAttr(tag, "href");
            if (src_val) |sv| {
                if (sv.len > 0) {
                    var item = InlineImageRef{
                        .is_svg = is_svg_img,
                        .src_offset = @intCast(lt),
                    };
                    item.src_len = ui_gfx.copyUtf8Trunc(&item.src_buf, sv);
                    if (extractAttr(tag, "alt")) |av| {
                        item.alt_len = ui_gfx.copyUtf8Trunc(&item.alt_buf, av);
                    }
                    out[count] = item;
                    count += 1;
                }
            }
        }
        i = gt + 1;
    }
    return count;
}

/// Extracts `<a href="...">label</a>` clickable links from an XHTML slice.
pub fn extractInlineLinks(xhtml: []const u8, out: []InlineLink) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < xhtml.len and count < out.len) {
        const lt = std.mem.indexOfScalarPos(u8, xhtml, i, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, xhtml, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, xhtml[lt + 1 .. gt], " \t\r\n");
        if (startsWithTag(tag, "a")) {
            if (extractAttr(tag, "href")) |href| {
                const close_pos = findClosingTag(xhtml, gt + 1, "a") orelse gt + 1;
                var link = InlineLink{ .src_offset = @intCast(lt) };
                link.href_len = ui_gfx.copyUtf8Trunc(&link.href_buf, href);
                var tbuf: [64]u8 = @splat(0);
                const tlen = stripTagsCompact(xhtml[gt + 1 .. close_pos], &tbuf);
                link.text_len = ui_gfx.copyUtf8Trunc(&link.text_buf, tbuf[0..tlen]);
                out[count] = link;
                count += 1;
                i = close_pos;
                continue;
            }
        }
        i = gt + 1;
    }
    return count;
}

/// Resolves an intra-chapter footnote/endnote fragment (`#fn1` or `fn1`) to plain text.
pub fn extractFootnoteText(xhtml: []const u8, raw_fragment: []const u8, out: []u8) ?[]const u8 {
    if (out.len == 0) return null;
    const frag = if (std.mem.indexOfScalar(u8, raw_fragment, '#')) |h| raw_fragment[h + 1 ..] else raw_fragment;
    if (frag.len == 0) return null;

    var i: usize = 0;
    while (i < xhtml.len) {
        const lt = std.mem.indexOfScalarPos(u8, xhtml, i, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, xhtml, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, xhtml[lt + 1 .. gt], " \t\r\n");
        if (tag.len > 0 and tag[0] != '/') {
            if (extractAttr(tag, "id")) |id_val| {
                if (std.mem.eql(u8, id_val, frag)) {
                    const name = tagName(tag);
                    const end_pos = findClosingTag(xhtml, gt + 1, name) orelse @min(gt + 1 + 512, xhtml.len);
                    const n = stripTagsCompact(xhtml[gt + 1 .. end_pos], out);
                    if (n > 0) return out[0..n];
                }
            }
        }
        i = gt + 1;
    }
    return null;
}

/// Parses EPUB 3 `nav.xhtml` (`<nav epub:type="toc">...<ol><li><a href="...">Title</a>...`)
/// into `out` (supports nested `<ol>` depth and up to `out.len` entries, e.g. 256).
pub fn parseNavXhtmlToc(nav_xhtml: []const u8, out: []NavTocEntry) usize {
    // Narrow to `<nav ... toc ...>...</nav>` when present; otherwise parse whole doc.
    var region = nav_xhtml;
    var scan: usize = 0;
    while (scan < nav_xhtml.len) {
        const lt = std.mem.indexOfScalarPos(u8, nav_xhtml, scan, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, nav_xhtml, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, nav_xhtml[lt + 1 .. gt], " \t\r\n");
        if (startsWithTag(tag, "nav") and containsIgnoreCase(tag, "toc")) {
            const nav_end = findClosingTag(nav_xhtml, gt + 1, "nav") orelse nav_xhtml.len;
            region = nav_xhtml[gt + 1 .. nav_end];
            break;
        }
        scan = gt + 1;
    }

    var count: usize = 0;
    var ol_depth: u8 = 0;
    var i: usize = 0;
    while (i < region.len and count < out.len) {
        const lt = std.mem.indexOfScalarPos(u8, region, i, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, region, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, region[lt + 1 .. gt], " \t\r\n");
        if (tag.len == 0) {
            i = gt + 1;
            continue;
        }
        if (tag[0] == '/') {
            const cname = tagName(tag[1..]);
            if (asciiEqlIgnoreCase(cname, "ol") or asciiEqlIgnoreCase(cname, "ul")) {
                ol_depth -|= 1;
            }
            i = gt + 1;
            continue;
        }
        const name = tagName(tag);
        if (asciiEqlIgnoreCase(name, "ol") or asciiEqlIgnoreCase(name, "ul")) {
            if (ol_depth < 8) ol_depth += 1;
            i = gt + 1;
            continue;
        }
        if (asciiEqlIgnoreCase(name, "a")) {
            const href = extractAttr(tag, "href") orelse "";
            const close_a = findClosingTag(region, gt + 1, "a") orelse gt + 1;
            var tbuf: [80]u8 = @splat(0);
            const tlen = stripTagsCompact(region[gt + 1 .. close_a], &tbuf);
            if (tlen > 0) {
                var e = NavTocEntry{
                    .depth = ol_depth -| 1,
                };
                e.title_len = ui_gfx.copyUtf8Trunc(&e.title_buf, tbuf[0..tlen]);
                e.href_len = ui_gfx.copyUtf8Trunc(&e.href_buf, href);
                out[count] = e;
                count += 1;
            }
            i = close_a;
            continue;
        }
        i = gt + 1;
    }
    return count;
}

/// Finds the manifest href of an EPUB 3 `nav` document (`properties="nav"`).
pub fn findNavHrefInOpf(opf_xml: []const u8, out_buf: []u8) ?[]const u8 {
    var i: usize = 0;
    while (i < opf_xml.len) {
        const lt = std.mem.indexOfScalarPos(u8, opf_xml, i, '<') orelse break;
        const gt = std.mem.indexOfScalarPos(u8, opf_xml, lt + 1, '>') orelse break;
        const tag = std.mem.trim(u8, opf_xml[lt + 1 .. gt], " \t\r\n");
        if (startsWithTag(tag, "item")) {
            if (extractAttr(tag, "properties")) |props| {
                if (hasWordToken(props, "nav")) {
                    if (extractAttr(tag, "href")) |href| {
                        const n = ui_gfx.font.copyUtf8TruncUsize(out_buf, href);
                        return out_buf[0..n];
                    }
                }
            }
        }
        i = gt + 1;
    }
    return null;
}

/// Formats ASCII digits/signs inside `<sup>` or `<sub>` cleanly (`10^-3`, `x^2`, `H_2O`)
/// when emitting reflow text so math/chemistry never collapses into `10-3` or `x2`.
pub fn formatScriptPrefix(is_sup: bool) []const u8 {
    return if (is_sup) "^" else "_";
}

/// Estimates honest whole-book progress permille (`0..1000`) across spine chapters
/// using cumulative chapter weights (`spine_weights`) rather than a single chapter.
pub fn computeWholeBookPermille(
    spine_weights: []const u32,
    current_chapter: u16,
    current_page: u32,
    chapter_pages: u32,
) u16 {
    if (spine_weights.len == 0) {
        const denom = @max(chapter_pages, 1);
        return @intCast(@min(((@as(u64, current_page) + 1) * 1000) / @as(u64, denom), 1000));
    }
    var total_w: u64 = 0;
    for (spine_weights) |w| total_w += @max(w, 1);
    if (total_w == 0) return 0;

    var before_w: u64 = 0;
    const ch_idx: usize = @min(@as(usize, current_chapter), spine_weights.len - 1);
    for (spine_weights[0..ch_idx]) |w| before_w += @max(w, 1);

    const cur_w: u64 = @max(spine_weights[ch_idx], 1);
    const ch_denom: u64 = @max(chapter_pages, 1);
    const cur_done = (cur_w * @min(@as(u64, current_page) + 1, ch_denom)) / ch_denom;
    return @intCast(@min(((before_w + cur_done) * 1000) / total_w, 1000));
}

fn hasWordToken(hay: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, hay, " \t\r\n");
    while (it.next()) |w| {
        if (asciiEqlIgnoreCase(w, token)) return true;
    }
    return false;
}

fn countVisibleTextBytes(xhtml: []const u8) usize {
    var in_tag = false;
    var n: usize = 0;
    for (xhtml) |b| {
        if (b == '<') {
            in_tag = true;
        } else if (b == '>') {
            in_tag = false;
        } else if (!in_tag and b > ' ') {
            n += 1;
        }
    }
    return n;
}

fn stripTagsCompact(src: []const u8, out: []u8) usize {
    var in_tag = false;
    var out_i: usize = 0;
    var prev_sp = true;
    for (src) |b| {
        if (b == '<') {
            in_tag = true;
            continue;
        }
        if (b == '>') {
            in_tag = false;
            continue;
        }
        if (in_tag) continue;
        const is_sp = (b == ' ' or b == '\t' or b == '\r' or b == '\n');
        if (is_sp) {
            if (!prev_sp and out_i < out.len) {
                out[out_i] = ' ';
                out_i += 1;
            }
            prev_sp = true;
        } else if (out_i < out.len) {
            out[out_i] = b;
            out_i += 1;
            prev_sp = false;
        }
    }
    while (out_i > 0 and out[out_i - 1] == ' ') : (out_i -= 1) {}
    return ui_gfx.utf8SafeLen(out[0..out_i]);
}

fn tagName(tag: []const u8) []const u8 {
    var end: usize = 0;
    while (end < tag.len and tag[end] != ' ' and tag[end] != '\t' and tag[end] != '/' and tag[end] != '\n' and tag[end] != '\r') : (end += 1) {}
    return tag[0..end];
}

fn startsWithTag(tag: []const u8, name: []const u8) bool {
    const tn = tagName(tag);
    return asciiEqlIgnoreCase(tn, name);
}

fn findClosingTag(src: []const u8, start: usize, name: []const u8) ?usize {
    var i = start;
    while (i < src.len) {
        const lt = std.mem.indexOfScalarPos(u8, src, i, '<') orelse return null;
        const gt = std.mem.indexOfScalarPos(u8, src, lt + 1, '>') orelse return null;
        const inner = std.mem.trim(u8, src[lt + 1 .. gt], " \t\r\n");
        if (inner.len > 1 and inner[0] == '/') {
            if (asciiEqlIgnoreCase(tagName(inner[1..]), name)) return lt;
        }
        i = gt + 1;
    }
    return null;
}

fn extractAttr(tag: []const u8, attr_name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i + attr_name.len + 2 < tag.len) : (i += 1) {
        const prev_ok = (i == 0 or tag[i - 1] == ' ' or tag[i - 1] == '\t' or tag[i - 1] == '\n');
        if (!prev_ok) continue;
        if (!asciiEqlIgnoreCase(tag[i .. i + attr_name.len], attr_name)) continue;
        var j = i + attr_name.len;
        while (j < tag.len and (tag[j] == ' ' or tag[j] == '\t')) : (j += 1) {}
        if (j >= tag.len or tag[j] != '=') continue;
        j += 1;
        while (j < tag.len and (tag[j] == ' ' or tag[j] == '\t')) : (j += 1) {}
        if (j >= tag.len) return null;
        const q = tag[j];
        if (q != '"' and q != '\'') continue;
        const vstart = j + 1;
        const vend = std.mem.indexOfScalarPos(u8, tag, vstart, q) orelse return null;
        return tag[vstart..vend];
    }
    return null;
}

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > hay.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (asciiEqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn tagLowerMatch(tag: []const u8, name: []const u8, closing: bool) bool {
    if (tag.len < 2 or tag[0] != '<') return false;
    var p: usize = 1;
    while (p < tag.len and (tag[p] == ' ' or tag[p] == '\t')) : (p += 1) {}
    if (closing) {
        if (p >= tag.len or tag[p] != '/') return false;
        p += 1;
    } else if (p < tag.len and tag[p] == '/') return false;
    if (p + name.len > tag.len) return false;
    for (0..name.len) |k| if (std.ascii.toLower(tag[p + k]) != name[k]) return false;
    const end = p + name.len;
    if (end >= tag.len) return true;
    const nxt = tag[end];
    return nxt == '>' or nxt == '/' or nxt == ' ' or nxt == '\t' or nxt == '\n' or nxt == '\r';
}

pub fn applyRichInlineTag(ws: anytype, tag: []const u8, tag_start: u32, tag_end: u32) void {
    if (tagLowerMatch(tag, "b", false) or tagLowerMatch(tag, "strong", false)) {
        ws.active_style.bold = true;
    } else if (tagLowerMatch(tag, "b", true) or tagLowerMatch(tag, "strong", true)) {
        ws.active_style.bold = false;
    } else if (tagLowerMatch(tag, "i", false) or tagLowerMatch(tag, "em", false)) {
        ws.active_style.italic = true;
    } else if (tagLowerMatch(tag, "i", true) or tagLowerMatch(tag, "em", true)) {
        ws.active_style.italic = false;
    } else if (tagLowerMatch(tag, "sup", false)) {
        ws.active_style.superscript = true;
        if (ws.word_len == 0) ws.word_start_byte = tag_start;
        ws.appendWordBytes("^", tag_start, tag_end, '^');
    } else if (tagLowerMatch(tag, "sup", true)) {
        ws.active_style.superscript = false;
    } else if (tagLowerMatch(tag, "sub", false)) {
        ws.active_style.subscript = true;
        if (ws.word_len == 0) ws.word_start_byte = tag_start;
        ws.appendWordBytes("_", tag_start, tag_end, '_');
    } else if (tagLowerMatch(tag, "sub", true)) {
        ws.active_style.subscript = false;
    } else if (tagLowerMatch(tag, "a", false)) {
        ws.active_style.link = true;
    } else if (tagLowerMatch(tag, "a", true)) {
        ws.active_style.link = false;
    } else if (tagLowerMatch(tag, "blockquote", false) or tagLowerMatch(tag, "blockquote", true)) {
        ws.flushWord(tag_start);
        ws.emitBlockEnd(tag_end);
        ws.active_style.blockquote = tagLowerMatch(tag, "blockquote", false);
    } else if (tagLowerMatch(tag, "tr", false) or tagLowerMatch(tag, "tr", true)) {
        ws.flushWord(tag_start);
        ws.emitBlockEnd(tag_end);
        ws.active_style.table_row = tagLowerMatch(tag, "tr", false);
    } else if (tagLowerMatch(tag, "td", true) or tagLowerMatch(tag, "th", true)) {
        ws.flushWord(tag_start);
        ws.appendWordBytes(" | ", tag_start, tag_end, '|');
        ws.flushWord(tag_end);
    } else if (tagLowerMatch(tag, "img", false) or tagLowerMatch(tag, "image", false)) {
        ws.flushWord(tag_start);
        ws.appendWordBytes("[Image]", tag_start, tag_end, '[');
        ws.flushWord(tag_end);
    }
}

test "epub_rich parses EPUB 3 nav.xhtml TOC, inline images/links, footnotes, windowed pages >256, and whole-book progress" {
    const nav =
        \\<html xmlns="http://www.w3.org/1999/xhtml"><nav epub:type="toc"><ol>
        \\<li><a href="ch1.xhtml">Chapter 1</a><ol><li><a href="ch1.xhtml#s1">Section 1.1</a></li></ol></li>
        \\<li><a href="ch2.xhtml">Chapter 2</a></li>
        \\</ol></nav></html>
    ;
    var toc: [8]NavTocEntry = @splat(.{});
    const n = parseNavXhtmlToc(nav, &toc);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings("Chapter 1", toc[0].title());
    try std.testing.expectEqual(@as(u8, 0), toc[0].depth);
    try std.testing.expectEqualStrings("Section 1.1", toc[1].title());
    try std.testing.expectEqual(@as(u8, 1), toc[1].depth);

    const xhtml =
        \\<body><p>See <a href="#fn1">note 1</a> and <img src="img/map.jpg" alt="World Map"/></p>
        \\<svg><image xlink:href="img/p01.png"/></svg>
        \\<aside id="fn1">Footnote body explaining x^2.</aside></body>
    ;
    var imgs: [4]InlineImageRef = @splat(.{});
    try std.testing.expectEqual(@as(usize, 2), extractInlineImages(xhtml, &imgs));
    try std.testing.expectEqualStrings("img/map.jpg", imgs[0].src());
    try std.testing.expect(imgs[1].is_svg);

    var links: [4]InlineLink = @splat(.{});
    try std.testing.expectEqual(@as(usize, 1), extractInlineLinks(xhtml, &links));
    try std.testing.expectEqualStrings("#fn1", links[0].href());

    var fbuf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Footnote body explaining x^2.", extractFootnoteText(xhtml, "#fn1", &fbuf).?);

    // Windowed pagination beyond 256 pages.
    var win = WindowedPageIndex{};
    win.reset(260);
    win.recordPage(300, 90000, 90400);
    try std.testing.expectEqual(@as(u32, 301), win.total_pages);
    try std.testing.expectEqual(@as(u32, 90000), win.spanForPage(300).?.start);

    // Whole-book progress across 4 equal chapters: end of Ch 0 is 25% (250 permille), not 100%!
    const weights = [_]u32{ 1000, 1000, 1000, 1000 };
    try std.testing.expectEqual(@as(u16, 250), computeWholeBookPermille(&weights, 0, 9, 10));
    try std.testing.expectEqual(@as(u16, 1000), computeWholeBookPermille(&weights, 3, 9, 10));
    _ = opf_mod;
}
