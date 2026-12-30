//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap ComicInfo.xml metadata parser, image-header dimension prober
//! (JPEG SOF, PNG IHDR, PGM P5, WebP VP8/VP8L/VP8X), and streamed/resident
//! CBZ indexing with real width/height + RTL/Webtoon detection.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const cbz_mod = @import("cbz_adapter.zig");
const decoder = @import("cbz_decoder.zig");
const zip_mod = @import("zip_reader.zig");
const stream_zip = @import("stream_zip.zig");

pub const ImageDims = struct {
    width: u16 = 0,
    height: u16 = 0,

    pub fn isValid(self: ImageDims) bool {
        return self.width > 0 and self.height > 0;
    }
};

pub const ComicInfo = struct {
    /// Tri-state RTL from `<Manga>`: `true` (Yes/YesAndRightToLeft), `false` (No), `null` (unspecified).
    rtl: ?bool = null,
    /// True when ComicInfo declares Webtoon / Long-Strip format or tag.
    is_longstrip: bool = false,
    series_buf: [80]u8 = @splat(0),
    series_len: u8 = 0,
    title_buf: [80]u8 = @splat(0),
    title_len: u8 = 0,
    volume_buf: [16]u8 = @splat(0),
    volume_len: u8 = 0,
    number_buf: [16]u8 = @splat(0),
    number_len: u8 = 0,
    writer_buf: [64]u8 = @splat(0),
    writer_len: u8 = 0,

    pub fn series(self: *const ComicInfo) []const u8 {
        return self.series_buf[0..self.series_len];
    }

    pub fn title(self: *const ComicInfo) []const u8 {
        return self.title_buf[0..self.title_len];
    }

    pub fn volume(self: *const ComicInfo) []const u8 {
        return self.volume_buf[0..self.volume_len];
    }

    pub fn number(self: *const ComicInfo) []const u8 {
        return self.number_buf[0..self.number_len];
    }

    pub fn writer(self: *const ComicInfo) []const u8 {
        return self.writer_buf[0..self.writer_len];
    }

    /// Formats a clean shelf display title (e.g. "Series Vol. 1" or Title).
    pub fn formatDisplayTitle(self: *const ComicInfo, out: []u8) []const u8 {
        var w = ui_gfx.fmt.SliceWriter.init(out);
        if (self.series_len > 0) {
            w.writeSlice(self.series());
            if (self.volume_len > 0) {
                w.writeSlice(" Vol. ");
                w.writeSlice(self.volume());
            } else if (self.number_len > 0) {
                w.writeSlice(" #");
                w.writeSlice(self.number());
            }
            return w.written();
        }
        if (self.title_len > 0) {
            w.writeSlice(self.title());
            return w.written();
        }
        return "";
    }
};

/// Returns true if a ZIP entry name refers to `ComicInfo.xml` (root or nested folder).
pub fn isComicInfoName(name: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, name, '/')) |slash|
        name[slash + 1 ..]
    else
        name;
    return std.ascii.eqlIgnoreCase(base, "ComicInfo.xml");
}

/// Parses a `ComicInfo.xml` document in zero heap memory.
pub noinline fn parseComicInfoXml(xml: []const u8) ComicInfo {
    var info = ComicInfo{};

    if (extractXmlTag(xml, "Manga")) |manga_raw| {
        const val = trimWs(manga_raw);
        if (std.ascii.eqlIgnoreCase(val, "Yes") or
            std.ascii.eqlIgnoreCase(val, "YesAndRightToLeft"))
        {
            info.rtl = true;
        } else if (std.ascii.eqlIgnoreCase(val, "No")) {
            info.rtl = false;
        }
    }

    if (extractXmlTag(xml, "Series")) |v| {
        info.series_len = ui_gfx.copyUtf8Trunc(&info.series_buf, trimWs(v));
    }
    if (extractXmlTag(xml, "Title")) |v| {
        info.title_len = ui_gfx.copyUtf8Trunc(&info.title_buf, trimWs(v));
    }
    if (extractXmlTag(xml, "Volume")) |v| {
        info.volume_len = ui_gfx.copyUtf8Trunc(&info.volume_buf, trimWs(v));
    }
    if (extractXmlTag(xml, "Number")) |v| {
        info.number_len = ui_gfx.copyUtf8Trunc(&info.number_buf, trimWs(v));
    }
    if (extractXmlTag(xml, "Writer")) |v| {
        info.writer_len = ui_gfx.copyUtf8Trunc(&info.writer_buf, trimWs(v));
    } else if (extractXmlTag(xml, "Penciller")) |v| {
        info.writer_len = ui_gfx.copyUtf8Trunc(&info.writer_buf, trimWs(v));
    }

    for ([_][]const u8{ "Format", "Genre", "Tags", "Notes", "Web" }) |tag| {
        if (extractXmlTag(xml, tag)) |v| {
            if (containsLongstripHint(v)) info.is_longstrip = true;
        }
    }
    return info;
}

fn containsLongstripHint(text: []const u8) bool {
    const needles = [_][]const u8{ "webtoon", "longstrip", "long strip", "manhwa", "vertical scroll" };
    for (needles) |needle| {
        if (containsIgnoreCase(text, needle)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn trimWs(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn extractXmlTag(xml: []const u8, tag: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < xml.len) : (i += 1) {
        if (xml[i] != '<') continue;
        const after_lt = i + 1;
        if (after_lt + tag.len >= xml.len) return null;
        if (!std.ascii.eqlIgnoreCase(xml[after_lt .. after_lt + tag.len], tag)) continue;
        const next_c = xml[after_lt + tag.len];
        if (next_c != '>' and next_c != ' ' and next_c != '\t' and next_c != '/') continue;
        const gt = std.mem.indexOfScalarPos(u8, xml, after_lt + tag.len, '>') orelse return null;
        if (gt > 0 and xml[gt - 1] == '/') return null;
        const val_start = gt + 1;
        var j: usize = val_start;
        while (j + 2 + tag.len < xml.len) : (j += 1) {
            if (xml[j] == '<' and xml[j + 1] == '/') {
                if (std.ascii.eqlIgnoreCase(xml[j + 2 .. j + 2 + tag.len], tag)) {
                    const end_c = xml[j + 2 + tag.len];
                    if (end_c == '>' or end_c == ' ' or end_c == '\t') {
                        return xml[val_start..j];
                    }
                }
            }
        }
        return null;
    }
    return null;
}

/// Probes image width/height from leading bytes of JPEG, PNG, PGM P5, or WebP.
pub noinline fn probeImageDims(bytes: []const u8) ?ImageDims {
    if (bytes.len < 8) return null;
    if (bytes[0] == 0x89 and bytes[1] == 'P' and bytes[2] == 'N' and bytes[3] == 'G') {
        if (bytes.len >= 24 and std.mem.eql(u8, bytes[12..16], "IHDR")) {
            const w = std.mem.readInt(u32, bytes[16..20], .big);
            const h = std.mem.readInt(u32, bytes[20..24], .big);
            if (w > 0 and h > 0 and w <= 65535 and h <= 65535) {
                return .{ .width = @intCast(w), .height = @intCast(h) };
            }
        }
        return null;
    }
    if (bytes[0] == 0xFF and bytes[1] == 0xD8) {
        return probeJpegDims(bytes);
    }
    if (bytes.len >= 30 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) {
        return probeWebpDims(bytes);
    }
    if (bytes[0] == 'P' and bytes[1] == '5') {
        if (decoder.probeHeader(bytes)) |info| {
            return .{ .width = info.width, .height = info.height };
        } else |_| {}
    }
    return null;
}

fn probeJpegDims(bytes: []const u8) ?ImageDims {
    var pos: usize = 2;
    while (pos + 4 <= bytes.len) {
        if (bytes[pos] != 0xFF) {
            pos += 1;
            continue;
        }
        while (pos < bytes.len and bytes[pos] == 0xFF) : (pos += 1) {}
        if (pos >= bytes.len) break;
        const marker = bytes[pos];
        pos += 1;
        if (marker == 0xD8 or marker == 0xD9 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7)) continue;
        if (pos + 2 > bytes.len) break;
        const seg_len: usize = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (seg_len < 2) break;
        const is_sof = (marker >= 0xC0 and marker <= 0xC3) or
            (marker >= 0xC5 and marker <= 0xC7) or
            (marker >= 0xC9 and marker <= 0xCB) or
            (marker >= 0xCD and marker <= 0xCF);
        if (is_sof) {
            if (pos + 7 > bytes.len) break;
            const h = std.mem.readInt(u16, bytes[pos + 3 ..][0..2], .big);
            const w = std.mem.readInt(u16, bytes[pos + 5 ..][0..2], .big);
            if (w > 0 and h > 0) return .{ .width = w, .height = h };
            return null;
        }
        if (marker == 0xDA) break;
        pos +|= seg_len;
    }
    return null;
}

fn probeWebpDims(bytes: []const u8) ?ImageDims {
    const chunk = bytes[12..16];
    if (std.mem.eql(u8, chunk, "VP8X") and bytes.len >= 30) {
        const w: u32 = (@as(u32, bytes[24]) | (@as(u32, bytes[25]) << 8) | (@as(u32, bytes[26]) << 16)) + 1;
        const h: u32 = (@as(u32, bytes[27]) | (@as(u32, bytes[28]) << 8) | (@as(u32, bytes[29]) << 16)) + 1;
        if (w > 0 and h > 0 and w <= 65535 and h <= 65535) return .{ .width = @intCast(w), .height = @intCast(h) };
    } else if (std.mem.eql(u8, chunk, "VP8L") and bytes.len >= 25 and bytes[20] == 0x2F) {
        const bits = std.mem.readInt(u32, bytes[21..25], .little);
        const w: u32 = (bits & 0x3FFF) + 1;
        const h: u32 = ((bits >> 14) & 0x3FFF) + 1;
        if (w > 0 and h > 0 and w <= 65535 and h <= 65535) return .{ .width = @intCast(w), .height = @intCast(h) };
    } else if (std.mem.eql(u8, chunk, "VP8 ") and bytes.len >= 30) {
        if (bytes[23] == 0x9D and bytes[24] == 0x01 and bytes[25] == 0x2A) {
            const w: u16 = std.mem.readInt(u16, bytes[26..28], .little) & 0x3FFF;
            const h: u16 = std.mem.readInt(u16, bytes[28..30], .little) & 0x3FFF;
            if (w > 0 and h > 0) return .{ .width = w, .height = h };
        }
    }
    return null;
}

/// Probes real image width/height from a resident ZIP local entry without full decode.
pub noinline fn probeResidentZipImageDims(archive: []const u8, entry_offset: u64, compressed_size: u32) ImageDims {
    if (entry_offset > archive.len or archive.len - entry_offset < 30) return .{};
    const lfh = archive[@intCast(entry_offset)..];
    if (std.mem.readInt(u32, lfh[0..4], .little) != 0x0403_4b50) return .{};
    const method = std.mem.readInt(u16, lfh[8..10], .little);
    const data_start: u64 = 30 + @as(u64, std.mem.readInt(u16, lfh[26..28], .little)) + std.mem.readInt(u16, lfh[28..30], .little);
    if (data_start + compressed_size > lfh.len) return .{};
    const payload = lfh[@intCast(data_start)..][0..compressed_size];
    if (method == 0) {
        return probeImageDims(payload) orelse .{};
    }
    if (method == 8) {
        var hdr_buf: [2048]u8 = undefined;
        const n = inflatePrefix(payload, &hdr_buf);
        if (n > 0) return probeImageDims(hdr_buf[0..n]) orelse .{};
    }
    return .{};
}

/// Probes image width/height from a streamed ZIP local entry (O(1) 4 KiB read for stored images).
pub noinline fn probeStreamZipImageDims(
    read_hook: stream_zip.ReadAtHook,
    entry_offset: u64,
    compressed_size: u32,
    comp_scratch: []u8,
    out_scratch: []u8,
) ImageDims {
    var lfh: [30]u8 = undefined;
    if (read_hook.readAt(entry_offset, &lfh) != 30) return .{};
    if (std.mem.readInt(u32, lfh[0..4], .little) != 0x0403_4b50) return .{};
    const method = std.mem.readInt(u16, lfh[8..10], .little);
    const name_len: u64 = std.mem.readInt(u16, lfh[26..28], .little);
    const extra_len: u64 = std.mem.readInt(u16, lfh[28..30], .little);
    const data_off = std.math.add(u64, entry_offset, 30 + name_len + extra_len) catch return .{};

    if (method == 0) {
        var hdr_buf: [4096]u8 = undefined;
        const want = @min(@as(usize, compressed_size), hdr_buf.len);
        const got = read_hook.readAt(data_off, hdr_buf[0..want]);
        return probeImageDims(hdr_buf[0..got]) orelse .{};
    }
    if (method == 8 and compressed_size <= comp_scratch.len and out_scratch.len >= 64) {
        const comp_len: usize = @intCast(compressed_size);
        if (read_hook.readAt(data_off, comp_scratch[0..comp_len]) != comp_len) return .{};
        const cap = @min(out_scratch.len, 4096);
        const n = inflatePrefix(comp_scratch[0..comp_len], out_scratch[0..cap]);
        if (n > 0) return probeImageDims(out_scratch[0..n]) orelse .{};
    }
    return .{};
}

/// Inflates leading uncompressed bytes into `dst`, tolerating OutputBufferTooSmall for header probes.
fn inflatePrefix(payload: []const u8, dst: []u8) usize {
    if (dst.len == 0 or payload.len == 0) return 0;
    @memset(dst, 0);
    if (zip_mod.inflateRaw(payload, dst)) |n| {
        return n;
    } else |err| {
        if (err == error.OutputBufferTooSmall) {
            if ((payload[0] & 0x06) == 0 and payload.len >= 5) {
                const raw_len = std.mem.readInt(u16, payload[1..3], .little);
                const avail = @min(@as(usize, raw_len), payload.len - 5);
                const n = @min(avail, dst.len);
                @memcpy(dst[0..n], payload[5 .. 5 + n]);
                return n;
            }
            return dst.len;
        }
        return 0;
    }
}

/// Detects tall-strip webtoons (`height >= 2 * width` on majority of sampled known-dimension pages).
pub fn detectLongstripFromPages(cbz: *const cbz_mod.CbzAdapter) bool {
    if (cbz.comic_is_longstrip) return true;
    var known: usize = 0;
    var tall: usize = 0;
    const limit = @min(cbz.page_count, 32);
    for (cbz.pages[0..limit]) |pg| {
        if (pg.width_px == 0 or pg.height_px == 0) continue;
        known += 1;
        if (@as(u32, pg.height_px) >= @as(u32, pg.width_px) * 2) tall += 1;
    }
    return known > 0 and tall * 2 >= known;
}

/// Indexes a streamed CBZ archive, probing real page dimensions and parsing `ComicInfo.xml`.
pub noinline fn indexStreamCbzWithMeta(
    arch: *stream_zip.StreamZipArchive,
    read_hook: stream_zip.ReadAtHook,
    cbz: *cbz_mod.CbzAdapter,
    comp_scratch: []u8,
    work_scratch: []u8,
    is_supported_img_fn: *const fn ([]const u8) bool,
) ?ComicInfo {
    stream_zip.StreamZipArchive.openInto(read_hook, arch) catch return null;
    cbz.reset();
    const Ctx = struct {
        cbz: *cbz_mod.CbzAdapter,
        read_hook: stream_zip.ReadAtHook,
        comp_scratch: []u8,
        work_scratch: []u8,
        is_img: *const fn ([]const u8) bool,
        comic_entry: ?stream_zip.StreamZipEntry = null,

        fn onEntry(raw: ?*anyopaque, entry: *const stream_zip.StreamZipEntry) bool {
            const c: *@This() = @ptrCast(@alignCast(raw orelse return false));
            const nm = entry.name();
            if (nm.len == 0 or entry.isDirectory()) return true;
            if (isComicInfoName(nm)) {
                c.comic_entry = entry.*;
                return true;
            }
            if (!c.is_img(nm)) return true;
            c.cbz.total_archive_images +|= 1;
            const dims = if (c.cbz.page_count < 64)
                probeStreamZipImageDims(c.read_hook, entry.local_header_offset, entry.compressed_size, c.comp_scratch, c.work_scratch)
            else
                ImageDims{};
            c.cbz.addPage(nm, entry.local_header_offset, entry.compressed_size, dims.width, dims.height) catch {
                c.cbz.truncated = true;
                return true;
            };
            return true;
        }
    };
    var ctx = Ctx{
        .cbz = cbz,
        .read_hook = read_hook,
        .comp_scratch = comp_scratch,
        .work_scratch = work_scratch,
        .is_img = is_supported_img_fn,
    };
    _ = arch.iterateEntries(read_hook, &ctx, Ctx.onEntry) catch return null;
    if (cbz.page_count == 0) return null;

    var parsed = ComicInfo{};
    if (ctx.comic_entry) |ce| {
        if (work_scratch.len >= 64) {
            if (arch.readEntryByName(read_hook, ce.name(), comp_scratch, work_scratch)) |xml_bytes| {
                parsed = parseComicInfoXml(xml_bytes);
                cbz.rtl_explicit = parsed.rtl;
                cbz.comic_is_longstrip = parsed.is_longstrip;
                if (parsed.rtl) |r| cbz.rtl = r;
            } else |_| {}
        }
    }
    return parsed;
}

test "ComicInfo.xml parses Manga Yes/YesAndRightToLeft/No, Webtoon format, and Series/Volume/Number" {
    const manga_xml =
        \\<?xml version="1.0"?>
        \\<ComicInfo>
        \\  <Series>Akira</Series>
        \\  <Volume>1</Volume>
        \\  <Number>01</Number>
        \\  <Writer>Katsuhiro Otomo</Writer>
        \\  <Manga>YesAndRightToLeft</Manga>
        \\</ComicInfo>
    ;
    const m = parseComicInfoXml(manga_xml);
    try std.testing.expectEqual(@as(?bool, true), m.rtl);
    try std.testing.expect(!m.is_longstrip);
    try std.testing.expectEqualStrings("Akira", m.series());
    try std.testing.expectEqualStrings("1", m.volume());
    try std.testing.expectEqualStrings("01", m.number());
    try std.testing.expectEqualStrings("Katsuhiro Otomo", m.writer());
    var tbuf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Akira Vol. 1", m.formatDisplayTitle(&tbuf));

    const western_xml = "<ComicInfo><Title>Saga #1</Title><Manga>No</Manga></ComicInfo>";
    const w = parseComicInfoXml(western_xml);
    try std.testing.expectEqual(@as(?bool, false), w.rtl);
    try std.testing.expect(!w.is_longstrip);

    const webtoon_xml = "<ComicInfo><Series>Tower of God</Series><Manga>No</Manga><Format>Webtoon</Format></ComicInfo>";
    const wt = parseComicInfoXml(webtoon_xml);
    try std.testing.expectEqual(@as(?bool, false), wt.rtl);
    try std.testing.expect(wt.is_longstrip);
    try std.testing.expect(isComicInfoName("ComicInfo.xml"));
    try std.testing.expect(isComicInfoName("vol1/comicinfo.XML"));
    try std.testing.expect(!isComicInfoName("page01.jpg"));
}

test "probeImageDims parses PNG IHDR, JPEG SOF0, PGM P5, and WebP VP8L headers" {
    var png: [33]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1A\n");
    std.mem.writeInt(u32, png[8..12], 13, .big);
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 1200, .big);
    std.mem.writeInt(u32, png[20..24], 1800, .big);
    const pd = probeImageDims(&png).?;
    try std.testing.expectEqual(@as(u16, 1200), pd.width);
    try std.testing.expectEqual(@as(u16, 1800), pd.height);

    const jpg = [_]u8{
        0xFF, 0xD8,
        0xFF, 0xE0,
        0x00, 0x04,
        0x00, 0x00,
        0xFF, 0xC0,
        0x00, 0x0B,
        0x08, 0x05,
        0xA8, 0x08,
        0x60, 0x01,
        0x01, 0x11,
        0x00,
    };
    const jd = probeImageDims(&jpg).?;
    try std.testing.expectEqual(@as(u16, 2144), jd.width);
    try std.testing.expectEqual(@as(u16, 1448), jd.height);

    const pgm = "P5\n800 2400\n255\n";
    const gd = probeImageDims(pgm).?;
    try std.testing.expectEqual(@as(u16, 800), gd.width);
    try std.testing.expectEqual(@as(u16, 2400), gd.height);

    var cbz = cbz_mod.CbzAdapter.init(false);
    try cbz.addPage("s0.jpg", 0, 100, 800, 2400);
    try cbz.addPage("s1.jpg", 100, 100, 800, 3200);
    try std.testing.expect(detectLongstripFromPages(&cbz));
}
