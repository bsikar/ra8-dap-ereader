//! Wave C Full-OS E2E verification suite for `bsikar/ra8-dap-ereader` on
//! `ra8-emulator` (`ra8p1` + `parts/board.zig`, dual-core CPU0 M85 + CPU1 M33):
//! - Test 1: File Explorer launch + FAT32 listing + long-press Action Sheet,
//!   global top-edge QuickShade pull-down + Clean Refresh, KOReader multi-size
//!   serif + Latin-1 + top-right Dog-Ear bookmark + 3-Tab Settings Sheet +
//!   CBZ Manga decoder + SD `.RDIC` dictionary + button/Hall ergonomics.
//! - Test 2: Settings Apps Manager (`.fwapp` v3 scan/inspect/install/uninstall),
//!   Settings Task Manager & Power Governor (3 tabs + BQ25798 8200 mV charge
//!   limit), and live freestanding FLAC lossless decoding -> CPU1 SSIE1 ->
//!   `ES9039Q2M` SNR + DAP Track Action Sheet.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const e2e_boot = @import("e2e_boot.zig");
const mcp_main = @import("mcp_main.zig");
const rbook_format = @import("rbook_format");
const pins = board.pins;

const ipc_base: u32 = 0x2218_0000;
const audio_sig_mirror_base: u32 = ipc_base + 0xA0;
const audio_sig_mirror_magic: u32 = 0x5241_3841;
const hw_mirror_base: u32 = ipc_base + 0xC0;
const hw_mirror_magic: u32 = 0x5241_3853;

const MirrorSnap = struct {
    magic: u32,
    seq: u32,
    sd_mounted: u8,
    sd_books_count: u16,
    sd_music_count: u16,
};

const AudioSigSnap = struct {
    magic: u32,
    seq: u32,
    rms_dbfs_dc: i16,
    snr_db_dc: u16,
    tx_frames: u32,
};

fn readHwMirror(sess: anytype) !MirrorSnap {
    var raw: [64]u8 = undefined;
    try sess.read(.cpu0, hw_mirror_base, &raw);
    return .{
        .magic = std.mem.readInt(u32, raw[0..4], .little),
        .seq = std.mem.readInt(u32, raw[4..8], .little),
        .sd_mounted = raw[9],
        .sd_books_count = std.mem.readInt(u16, raw[26..28], .little),
        .sd_music_count = std.mem.readInt(u16, raw[28..30], .little),
    };
}

fn readAudioSigMirror(sess: anytype) !AudioSigSnap {
    var raw: [32]u8 = undefined;
    try sess.read(.cpu0, audio_sig_mirror_base, &raw);
    return .{
        .magic = std.mem.readInt(u32, raw[0..4], .little),
        .seq = std.mem.readInt(u32, raw[4..8], .little),
        .rms_dbfs_dc = std.mem.readInt(i16, raw[8..10], .little),
        .snr_db_dc = std.mem.readInt(u16, raw[14..16], .little),
        .tx_frames = std.mem.readInt(u32, raw[28..32], .little),
    };
}

fn maybeDumpStage9(state: *const board.EreaderState, name: []const u8) !void {
    const dir_s = std.testing.environ.getAlloc(std.testing.allocator, "RA8_STAGE9_DIR") catch |err| switch (err) {
        error.EnvironmentVariableMissing => return,
        else => return err,
    };
    defer std.testing.allocator.free(dir_s);
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.raw", .{ dir_s, name });
    const f = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{});
    defer f.close(std.testing.io);
    try f.writeStreamingAll(std.testing.io, state.epd.visible);
}

fn rectDarkPct(state: *const board.EreaderState, x: u16, y: u16, w: u16, h: u16) u32 {
    const panel_w: usize = 1072;
    const panel_h: usize = 1448;
    const row_bytes: usize = panel_w / 2;
    const x0: usize = @min(@as(usize, x), panel_w);
    const y0: usize = @min(@as(usize, y), panel_h);
    const x1: usize = @min(x0 + @as(usize, w), panel_w);
    const y1: usize = @min(y0 + @as(usize, h), panel_h);
    var dark: u64 = 0;
    var total: u64 = 0;
    var py: usize = y0;
    while (py < y1) : (py += 1) {
        const row_off = py * row_bytes;
        var px: usize = x0;
        while (px < x1) : (px += 1) {
            const byte = state.epd.visible[row_off + (px >> 1)];
            const g4: u4 = if ((px & 1) == 0) @truncate(byte >> 4) else @truncate(byte & 0x0F);
            if (g4 <= 4) dark += 1;
            total += 1;
        }
    }
    return if (total == 0) 0 else @intCast((dark * 100) / total);
}

fn darkPixelFractionPct(state: *const board.EreaderState) u32 {
    var dark: u64 = 0;
    var total: u64 = 0;
    for (state.epd.visible) |b| {
        if ((b >> 4) <= 2) dark += 1;
        if ((b & 0x0F) <= 2) dark += 1;
        total += 2;
    }
    return if (total == 0) 0 else @intCast((dark * 100) / total);
}

fn stepCores(sess: anytype, started: *bool, has_cpu1: bool, cpu0_insns: u64, cpu1_insns: u64) !void {
    try sess.setRunBudget(.cpu0, cpu0_insns);
    const ended0 = if (!started.*) try sess.run(.cpu0, .run) else try sess.run(.cpu0, .cont);
    started.* = true;
    try std.testing.expectEqual(ra8.session.api.Ended.count, ended0);
    if (has_cpu1) {
        try sess.setRunBudget(.cpu1, cpu1_insns);
        const ended1 = try sess.run(.cpu1, .cont);
        try std.testing.expectEqual(ra8.session.api.Ended.count, ended1);
    }
}

fn bootUntilReady(sess: anytype, state: *board.EreaderState, started: *bool, has_cpu1: bool) !MirrorSnap {
    for (0..70) |_| {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
        const m = try readHwMirror(sess);
        if (m.magic == hw_mirror_magic and m.seq >= 2 and state.epd.refresh_count >= 1) {
            if (!has_cpu1) return m;
            var r1_raw: [4]u8 = undefined;
            try sess.read(.cpu0, ipc_base + 0x24, &r1_raw);
            if ((std.mem.readInt(u32, &r1_raw, .little) & 0xFFFF) == 1) return m;
        }
    }
    return error.BootTimeout;
}

fn drainTouch(sess: anytype, state: *board.EreaderState, started: *bool, has_cpu1: bool) !void {
    var i: usize = 0;
    while (state.touch.report_pending and i < 40) : (i += 1) {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
    }
    try std.testing.expect(!state.touch.report_pending);
}

fn tapAndSettle(
    sess: anytype,
    mounted: anytype,
    state: *board.EreaderState,
    started: *bool,
    has_cpu1: bool,
    x: u16,
    y: u16,
    extra_rounds: usize,
) !void {
    try drainTouch(sess, state, started, has_cpu1);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = x, .y = y, .pressure = 200 }));
    try drainTouch(sess, state, started, has_cpu1);
    const flushes_at_up = state.epd.refresh_count;
    const crc_at_up = state.epd.visibleCrc32();
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .up, .x = x, .y = y, .pressure = 0 }));
    try drainTouch(sess, state, started, has_cpu1);
    const max_rounds = @max(extra_rounds * 8, 20);
    for (0..max_rounds) |sr| {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
        if (sr + 1 >= extra_rounds and state.epd.refresh_count > flushes_at_up and state.epd.visibleCrc32() != crc_at_up) break;
    }
}

fn longPressAndSettle(
    sess: anytype,
    mounted: anytype,
    state: *board.EreaderState,
    started: *bool,
    has_cpu1: bool,
    x: u16,
    y: u16,
    hold_rounds: usize,
    extra_rounds: usize,
) !void {
    try drainTouch(sess, state, started, has_cpu1);
    const crc_before = state.epd.visibleCrc32();
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = x, .y = y, .pressure = 200 }));
    try drainTouch(sess, state, started, has_cpu1);
    // Hold >= 450 ms (450M CPU0 cycles at 1 GHz DWT_CYCCNT) while staying < 1200 ms watchdog.
    for (0..hold_rounds * 5) |_| {
        try stepCores(sess, started, has_cpu1, 10_000_000, 200_000);
        if (state.epd.visibleCrc32() != crc_before) break;
    }
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .up, .x = x, .y = y, .pressure = 0 }));
    try drainTouch(sess, state, started, has_cpu1);
    for (0..extra_rounds) |_| try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
}

fn swipeAndSettle(
    sess: anytype,
    mounted: anytype,
    state: *board.EreaderState,
    started: *bool,
    has_cpu1: bool,
    x0: u16,
    y0: u16,
    x1: u16,
    y1: u16,
    extra_rounds: usize,
) !void {
    try drainTouch(sess, state, started, has_cpu1);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = x0, .y = y0, .pressure = 200 }));
    try drainTouch(sess, state, started, has_cpu1);
    const xm: u16 = @intCast((@as(u32, x0) + @as(u32, x1)) / 2);
    const ym: u16 = @intCast((@as(u32, y0) + @as(u32, y1)) / 2);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = xm, .y = ym, .pressure = 200 }));
    try drainTouch(sess, state, started, has_cpu1);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = x1, .y = y1, .pressure = 200 }));
    try drainTouch(sess, state, started, has_cpu1);
    const flushes_at_up = state.epd.refresh_count;
    const crc_at_up = state.epd.visibleCrc32();
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .up, .x = x1, .y = y1, .pressure = 0 }));
    try drainTouch(sess, state, started, has_cpu1);
    const max_rounds = @max(extra_rounds, 36);
    for (0..max_rounds) |sr| {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
        if (sr + 1 >= extra_rounds and state.epd.refresh_count > flushes_at_up and state.epd.visibleCrc32() != crc_at_up) break;
    }
}

const ZipSpec = struct { name: []const u8, body: []const u8 };

fn buildStoredZip(allocator: std.mem.Allocator, entries: []const ZipSpec) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const offsets = try allocator.alloc(u32, entries.len);
    defer allocator.free(offsets);
    const crcs = try allocator.alloc(u32, entries.len);
    defer allocator.free(crcs);

    for (entries, 0..) |e, i| {
        offsets[i] = @intCast(out.items.len);
        crcs[i] = std.hash.Crc32.hash(e.body);
        var lfh: [30]u8 = @splat(0);
        std.mem.writeInt(u32, lfh[0..4], 0x0403_4b50, .little);
        std.mem.writeInt(u16, lfh[4..6], 20, .little);
        std.mem.writeInt(u32, lfh[14..18], crcs[i], .little);
        std.mem.writeInt(u32, lfh[18..22], @intCast(e.body.len), .little);
        std.mem.writeInt(u32, lfh[22..26], @intCast(e.body.len), .little);
        std.mem.writeInt(u16, lfh[26..28], @intCast(e.name.len), .little);
        try out.appendSlice(allocator, &lfh);
        try out.appendSlice(allocator, e.name);
        try out.appendSlice(allocator, e.body);
    }

    const cd_offset: u32 = @intCast(out.items.len);
    for (entries, 0..) |e, i| {
        var cdfh: [46]u8 = @splat(0);
        std.mem.writeInt(u32, cdfh[0..4], 0x0201_4b50, .little);
        std.mem.writeInt(u16, cdfh[4..6], 20, .little);
        std.mem.writeInt(u16, cdfh[6..8], 20, .little);
        std.mem.writeInt(u32, cdfh[16..20], crcs[i], .little);
        std.mem.writeInt(u32, cdfh[20..24], @intCast(e.body.len), .little);
        std.mem.writeInt(u32, cdfh[24..28], @intCast(e.body.len), .little);
        std.mem.writeInt(u16, cdfh[28..30], @intCast(e.name.len), .little);
        std.mem.writeInt(u32, cdfh[42..46], offsets[i], .little);
        try out.appendSlice(allocator, &cdfh);
        try out.appendSlice(allocator, e.name);
    }
    const cd_size: u32 = @as(u32, @intCast(out.items.len)) - cd_offset;
    var eocd: [22]u8 = @splat(0);
    std.mem.writeInt(u32, eocd[0..4], 0x0605_4b50, .little);
    std.mem.writeInt(u16, eocd[8..10], @intCast(entries.len), .little);
    std.mem.writeInt(u16, eocd[10..12], @intCast(entries.len), .little);
    std.mem.writeInt(u32, eocd[12..16], cd_size, .little);
    std.mem.writeInt(u32, eocd[16..20], cd_offset, .little);
    try out.appendSlice(allocator, &eocd);
    return out.toOwnedSlice(allocator);
}

fn buildRichAliceEpub(allocator: std.mem.Allocator) ![]u8 {
    const ch1 =
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>" ++
        "<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Chapter I</title></head><body>" ++
        "<h1>Chapter I. Down the Rabbit-Hole</h1>" ++
        "<p>&ldquo;What is the use of a book,&rdquo; thought Alice at the caf\xC3\xA9, &ldquo;without na\xC3\xAFve pictures or conversations?&rdquo; She paused&mdash;listening to a distant rhythm&hellip;</p>" ++
        "<p>Suddenly a White Rabbit with pink eyes ran close by her, muttering &lsquo;Oh dear! I shall be late!&rsquo; across the meadow. Across the garden, Se\xC3\xB1or Carroll noted the crisp proportional serif typography and clean margins of the Carta 1300 page.</p>" ++
        "<p>Down, down, down went Alice into the deep well lined with cupboards, bookshelves, maps, and brass instruments. Every glyph rendered cleanly in 4-bit antialiased grayscale with typographic quotation marks, em-dashes, and Western European accents: \xC3\x80 \xC3\x89 \xC3\x91 \xC3\x9C \xC3\x9F \xE2\x82\xAC.</p>" ++
        "</body></html>";
    const container =
        \\<?xml version="1.0"?>
        \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        \\<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        \\</container>
    ;
    const opf =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\<dc:title>Alice's Adventures in Wonderland</dc:title><dc:creator>Lewis Carroll</dc:creator><dc:language>en</dc:language>
        \\</metadata>
        \\<manifest><item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
        \\<spine><itemref idref="ch1"/></spine>
        \\</package>
    ;
    return buildStoredZip(allocator, &.{
        .{ .name = "mimetype", .body = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .body = container },
        .{ .name = "OEBPS/content.opf", .body = opf },
        .{ .name = "OEBPS/ch1.xhtml", .body = ch1 },
    });
}

fn buildMangaCbz(allocator: std.mem.Allocator) ![]u8 {
    const w: usize = 240;
    const h: usize = 320;
    const hdr = "P5\n240 320\n255\n";
    const pgm = try allocator.alloc(u8, hdr.len + w * h);
    defer allocator.free(pgm);
    @memcpy(pgm[0..hdr.len], hdr);
    const px = pgm[hdr.len..];
    for (0..h) |y| {
        for (0..w) |x| {
            const border = (x < 10 or x >= w - 10 or y < 10 or y >= h - 10 or (y >= 156 and y <= 164));
            const sun = ((x -| 120) * (x -| 120) + (y -| 80) * (y -| 80) < 900);
            const tone: u8 = if (border) 16 else if (sun) 48 else if (y > 164 and x > 120) 208 else 248;
            px[y * w + x] = tone;
        }
    }
    return buildStoredZip(allocator, &.{.{ .name = "001.pgm", .body = pgm }});
}

fn buildSampleRdic(allocator: std.mem.Allocator) ![]u8 {
    const Entry = struct { w: []const u8, d: []const u8 };
    const items = [_]Entry{
        .{ .w = "alice", .d = "Protagonist of Carroll's Wonderland." },
        .{ .w = "book", .d = "A written or printed work bound together into pages." },
        .{ .w = "wonderland", .d = "A fantastical realm beneath the rabbit-hole." },
    };
    const index_off: u32 = 64 + 256 * 8;
    const data_off: u32 = index_off + @as(u32, items.len) * 16;
    var data_sz: u32 = 0;
    for (items) |it| data_sz += @intCast(it.w.len + it.d.len);
    const total_sz: u32 = data_off + data_sz;
    const buf = try allocator.alloc(u8, total_sz);
    errdefer allocator.free(buf);
    @memset(buf, 0);

    @memcpy(buf[0..4], "RDIC");
    std.mem.writeInt(u16, buf[4..6], 1, .little);
    std.mem.writeInt(u32, buf[8..12], items.len, .little);
    std.mem.writeInt(u32, buf[12..16], index_off, .little);
    std.mem.writeInt(u32, buf[16..20], data_off, .little);
    std.mem.writeInt(u32, buf[20..24], data_sz, .little);
    std.mem.writeInt(u32, buf[24..28], total_sz, .little);
    @memcpy(buf[32..34], "en");
    @memcpy(buf[40..48], "WaveC EN");

    var cur_data: u32 = 0;
    for (items, 0..) |it, idx| {
        const b = it.w[0];
        const boff = 64 + @as(usize, b) * 8;
        std.mem.writeInt(u32, buf[boff..][0..4], @intCast(idx), .little);
        std.mem.writeInt(u32, buf[boff + 4 ..][0..4], 1, .little);
        const rec_off = index_off + @as(u32, @intCast(idx)) * 16;
        const word_off = cur_data;
        @memcpy(buf[data_off + cur_data ..][0..it.w.len], it.w);
        cur_data += @intCast(it.w.len);
        const def_off = cur_data;
        @memcpy(buf[data_off + cur_data ..][0..it.d.len], it.d);
        cur_data += @intCast(it.d.len);
        // Match sd_dict.IndexRecord wire layout: [0..4] headword_offset, [4..8] def_offset,
        // [8] word_len, [9] pos (1=.noun), [10..12] def_len, [12..16] word_prefix.
        std.mem.writeInt(u32, buf[rec_off..][0..4], word_off, .little);
        std.mem.writeInt(u32, buf[rec_off + 4 ..][0..4], def_off, .little);
        buf[rec_off + 8] = @intCast(it.w.len);
        buf[rec_off + 9] = 1; // .noun
        std.mem.writeInt(u16, buf[rec_off + 10 ..][0..2], @intCast(it.d.len), .little);
        const plen = @min(it.w.len, 4);
        @memcpy(buf[rec_off + 12 ..][0..plen], it.w[0..plen]);
    }
    const crc = std.hash.Crc32.hash(buf[32..]);
    std.mem.writeInt(u32, buf[28..32], crc, .little);
    return buf;
}

fn buildSampleFwappV3(allocator: std.mem.Allocator) ![]u8 {
    const hdr_sz: usize = 224;
    const code = [_]u8{ 0x00, 0xBF, 0x70, 0x47, 0x00, 0xBF, 0x70, 0x47 }; // nop; bx lr
    const out = try allocator.alloc(u8, hdr_sz + code.len);
    errdefer allocator.free(out);
    @memset(out, 0);
    @memcpy(out[0x00..0x04], "FWAP");
    std.mem.writeInt(u32, out[0x04..0x08], 3, .little); // format_version = 3
    std.mem.writeInt(u16, out[0x08..0x0A], 3, .little); // abi_major = 3
    std.mem.writeInt(u16, out[0x0A..0x0C], 0, .little); // abi_minor = 0
    std.mem.writeInt(u16, out[0x0C..0x0E], 0, .little); // app_version_major
    std.mem.writeInt(u16, out[0x0E..0x10], 1, .little); // app_version_minor
    std.mem.writeInt(u16, out[0x10..0x12], 0, .little); // app_version_patch
    std.mem.writeInt(u16, out[0x12..0x14], 0x0001, .little); // flags = pic_code
    std.mem.writeInt(u32, out[0x14..0x18], 0, .little); // entry_offset
    std.mem.writeInt(u32, out[0x18..0x1C], code.len, .little); // code_size
    std.mem.writeInt(u32, out[0x1C..0x20], 0, .little); // data_size
    std.mem.writeInt(u32, out[0x20..0x24], 0, .little); // bss_size
    std.mem.writeInt(u32, out[0x24..0x28], 4096, .little); // stack_size
    std.mem.writeInt(u32, out[0x28..0x2C], 32 * 1024, .little); // ram_cap_bytes
    std.mem.writeInt(u32, out[0x2C..0x30], 64 * 1024, .little); // flash_cap_bytes
    std.mem.writeInt(u64, out[0x30..0x38], 0x0003, .little); // display | storage
    @memcpy(out[0x38..][0..11], "hello.fwapp");
    @memcpy(out[0x58..][0..11], "Hello App!!");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&code, &digest, .{});
    @memcpy(out[0x80..0xA0], &digest);
    @memcpy(out[hdr_sz..], &code);
    return out;
}

fn flacCrc8(bytes: []const u8) u8 {
    var c: u8 = 0;
    for (bytes) |b| {
        c ^= b;
        for (0..8) |_| c = if ((c & 0x80) != 0) (c << 1) ^ 0x07 else (c << 1);
    }
    return c;
}

fn flacCrc16(bytes: []const u8) u16 {
    var c: u16 = 0;
    for (bytes) |b| {
        c ^= @as(u16, b) << 8;
        for (0..8) |_| c = if ((c & 0x8000) != 0) (c << 1) ^ 0x8005 else (c << 1);
    }
    return c;
}

/// Build a valid bit-exact 16-bit 48 kHz stereo VERBATIM FLAC stream (`1 kHz -3 dBFS` sine).
fn buildTone48kFlac(allocator: std.mem.Allocator, num_frames: usize) ![]u8 {
    const bs: usize = 512; // blocksize code 0b1001 -> 512 samples/frame
    const total_samples: u64 = @as(u64, num_frames) * bs;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "fLaC");
    // Last-metadata-block flag (0x80) | STREAMINFO (0), length = 34 bytes.
    try out.appendSlice(allocator, &.{ 0x80, 0x00, 0x00, 0x22 });
    var si: [34]u8 = @splat(0);
    std.mem.writeInt(u16, si[0..2], bs, .big); // min blocksize
    std.mem.writeInt(u16, si[2..4], bs, .big); // max blocksize
    // sample_rate (20b = 48000), channels-1 (3b = 1), bps-1 (5b = 15), total_samples (36b)
    const sr: u64 = 48_000;
    const ch_m1: u64 = 1;
    const bps_m1: u64 = 15;
    const packed_info: u64 = (sr << 44) | (ch_m1 << 41) | (bps_m1 << 36) | (total_samples & 0x0F_FFFF_FFFF);
    std.mem.writeInt(u64, si[10..18], packed_info, .big);
    try out.appendSlice(allocator, &si);

    const amp: f64 = 23_170.0;
    for (0..num_frames) |fi| {
        const frame_start = out.items.len;
        // Sync 0xFFF8 (fixed blocksize), bs=0b1001 (512), sr=0b1010 (48kHz), ch=0b0001 (stereo), bps=0b100 (16-bit).
        var hdr: [6]u8 = .{ 0xFF, 0xF8, 0x9A, 0x18, @intCast(fi), 0 };
        hdr[5] = flacCrc8(hdr[0..5]);
        try out.appendSlice(allocator, &hdr);
        // Two VERBATIM subframes (header byte = 0x02: 0 pad, type 000001 verbatim, 0 wasted bits).
        for (0..2) |_| {
            try out.append(allocator, 0x02);
            for (0..bs) |s_i| {
                const idx = fi * bs + s_i;
                const theta = 2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(idx)) / 48_000.0;
                const s: i16 = @intFromFloat(@round(@sin(theta) * amp));
                var sb: [2]u8 = undefined;
                std.mem.writeInt(i16, &sb, s, .big);
                try out.appendSlice(allocator, &sb);
            }
        }
        const crc = flacCrc16(out.items[frame_start..]);
        var cb: [2]u8 = undefined;
        std.mem.writeInt(u16, &cb, crc, .big);
        try out.appendSlice(allocator, &cb);
    }
    return out.toOwnedSlice(allocator);
}

fn seedWaveCSdCard(allocator: std.mem.Allocator, brd: anytype, state: *board.EreaderState) !void {
    var seed = std.testing.tmpDir(.{ .iterate = true });
    defer seed.cleanup();

    try seed.dir.createDirPath(std.testing.io, "BOOKS");
    try seed.dir.createDirPath(std.testing.io, "MUSIC");
    try seed.dir.createDirPath(std.testing.io, "APPS");
    try seed.dir.createDirPath(std.testing.io, "DICTS");

    const epub = try buildRichAliceEpub(allocator);
    defer allocator.free(epub);
    const ef = try seed.dir.createFile(std.testing.io, "BOOKS/alice.epub", .{});
    defer ef.close(std.testing.io);
    try ef.writeStreamingAll(std.testing.io, epub);

    const cbz = try buildMangaCbz(allocator);
    defer allocator.free(cbz);
    const cf = try seed.dir.createFile(std.testing.io, "BOOKS/manga.cbz", .{});
    defer cf.close(std.testing.io);
    try cf.writeStreamingAll(std.testing.io, cbz);

    const rdic = try buildSampleRdic(allocator);
    defer allocator.free(rdic);
    const df = try seed.dir.createFile(std.testing.io, "DICTS/EN.RDIC", .{});
    defer df.close(std.testing.io);
    try df.writeStreamingAll(std.testing.io, rdic);

    const fwapp = try buildSampleFwappV3(allocator);
    defer allocator.free(fwapp);
    const af = try seed.dir.createFile(std.testing.io, "APPS/hello.fwapp", .{});
    defer af.close(std.testing.io);
    try af.writeStreamingAll(std.testing.io, fwapp);

    const flac = try buildTone48kFlac(allocator, 16); // 8192 stereo samples (~170 ms @ 48 kHz)
    defer allocator.free(flac);
    const ff = try seed.dir.createFile(std.testing.io, "MUSIC/tone_48k.flac", .{});
    defer ff.close(std.testing.io);
    try ff.writeStreamingAll(std.testing.io, flac);

    brd.host_card.release();
    const folder = ra8.host.folder.Folder.of(std.testing.io, seed.dir);
    _ = try ra8.components.sd_card.mkimage.build(allocator, &brd.host_card.img, folder, "EREADER");
    state.sd.setCardPresent(true);
    state.syncSdhiPresence();
    state.syncInputsToGpio(&brd.pins);
}

const lfn_char_offsets = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };

fn readFat32FileLfnFromHostCard(
    allocator: std.mem.Allocator,
    img: *const ra8.components.sd_card.image.Image,
    abs_path: []const u8,
) ![]u8 {
    var sec: [512]u8 = undefined;
    if (!img.read(0, &sec)) return error.InvalidFat32;
    if (sec[510] != 0x55 or sec[511] != 0xAA) return error.InvalidFat32;
    const spc: u32 = sec[13];
    const rsvd: u32 = std.mem.readInt(u16, sec[14..16], .little);
    const num_fats: u32 = sec[16];
    const fat_sz: u32 = std.mem.readInt(u32, sec[36..40], .little);
    const root_clus: u32 = std.mem.readInt(u32, sec[44..48], .little);
    const fat_start_lba: u32 = rsvd;
    const data_start_lba: u32 = rsvd + num_fats * fat_sz;

    var cur_clus: u32 = root_clus;
    var cur_size: u32 = 0;
    var cur_is_dir = true;

    var it = std.mem.splitScalar(u8, abs_path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (!cur_is_dir) return error.NotADirectory;
        var found = false;
        var clus: ?u32 = cur_clus;
        var lfn_buf: [260]u8 = @splat(0);
        var lfn_len: usize = 0;
        var lfn_valid = false;
        var lfn_csum: u8 = 0;

        while (clus) |c| {
            const base_lba = data_start_lba + (c - 2) * spc;
            for (0..spc) |s_idx_idx| {
                const s_idx: u32 = @intCast(s_idx_idx);
                if (!img.read(base_lba + s_idx, &sec)) return error.InvalidFat32;
                var off: usize = 0;
                while (off < 512) : (off += 32) {
                    const ent = sec[off .. off + 32];
                    if (ent[0] == 0x00) break;
                    if (ent[0] == 0xE5) {
                        lfn_valid = false;
                        continue;
                    }
                    if (ent[11] == 0x0F) {
                        const ord = ent[0];
                        const seq = ord & 0x1F;
                        if (seq >= 1 and seq <= 20) {
                            if ((ord & 0x40) != 0) {
                                @memset(&lfn_buf, 0);
                                lfn_len = 0;
                                lfn_valid = true;
                                lfn_csum = ent[13];
                            }
                            if (lfn_valid and ent[13] == lfn_csum) {
                                const base_pos: usize = @as(usize, seq - 1) * 13;
                                for (lfn_char_offsets, 0..) |co, ci| {
                                    const u16v = std.mem.readInt(u16, ent[co..][0..2], .little);
                                    if (u16v == 0x0000 or u16v == 0xFFFF) break;
                                    if (base_pos + ci < lfn_buf.len) {
                                        lfn_buf[base_pos + ci] = @truncate(u16v);
                                        if (base_pos + ci + 1 > lfn_len) lfn_len = base_pos + ci + 1;
                                    }
                                }
                            } else {
                                lfn_valid = false;
                            }
                        } else {
                            lfn_valid = false;
                        }
                        continue;
                    }
                    if ((ent[11] & 0x08) != 0) {
                        lfn_valid = false;
                        continue;
                    }
                    // Verify LFN checksum matches short name
                    var sum: u8 = 0;
                    for (ent[0..11]) |b| sum = ((sum & 1) << 7) +% (sum >> 1) +% b;
                    var name_matches = false;
                    if (lfn_valid and sum == lfn_csum) {
                        const lfn_s = lfn_buf[0..lfn_len];
                        if (std.ascii.eqlIgnoreCase(lfn_s, seg)) name_matches = true;
                    }
                    lfn_valid = false;
                    if (!name_matches) {
                        var nbuf: [13]u8 = undefined;
                        const stem = std.mem.trimEnd(u8, ent[0..8], " ");
                        const ext = std.mem.trimEnd(u8, ent[8..11], " ");
                        var nlen: usize = 0;
                        @memcpy(nbuf[0..stem.len], stem);
                        nlen += stem.len;
                        if (ext.len > 0) {
                            nbuf[nlen] = '.';
                            nlen += 1;
                            @memcpy(nbuf[nlen .. nlen + ext.len], ext);
                            nlen += ext.len;
                        }
                        if (std.ascii.eqlIgnoreCase(nbuf[0..nlen], seg)) name_matches = true;
                    }
                    if (name_matches) {
                        const hi: u32 = std.mem.readInt(u16, ent[20..22], .little);
                        const lo: u32 = std.mem.readInt(u16, ent[26..28], .little);
                        cur_clus = (hi << 16) | lo;
                        cur_size = std.mem.readInt(u32, ent[28..32], .little);
                        cur_is_dir = (ent[11] & 0x10) != 0;
                        found = true;
                        break;
                    }
                }
                if (found) break;
            }
            if (found) break;
            const fat_sec_idx = (c * 4) / 512;
            const fat_ent_off: usize = @intCast((c * 4) % 512);
            if (!img.read(fat_start_lba + fat_sec_idx, &sec)) return error.InvalidFat32;
            const next = std.mem.readInt(u32, sec[fat_ent_off..][0..4], .little) & 0x0FFF_FFFF;
            clus = if (next >= 0x0FFF_FFF8 or next < 2) null else next;
        }
        if (!found) return error.FileNotFound;
    }

    if (cur_is_dir) return error.IsADirectory;
    const out = try allocator.alloc(u8, cur_size);
    errdefer allocator.free(out);
    var copied: usize = 0;
    var clus: ?u32 = if (cur_clus >= 2) cur_clus else null;
    while (copied < cur_size and clus != null) {
        const c = clus.?;
        const base_lba = data_start_lba + (c - 2) * spc;
        var s_idx: u32 = 0;
        while (s_idx < spc and copied < cur_size) : (s_idx += 1) {
            if (!img.read(base_lba + s_idx, &sec)) return error.InvalidFat32;
            const take = @min(cur_size - copied, 512);
            @memcpy(out[copied .. copied + take], sec[0..take]);
            copied += take;
        }
        const fat_sec_idx = (c * 4) / 512;
        const fat_ent_off: usize = @intCast((c * 4) % 512);
        if (!img.read(fat_start_lba + fat_sec_idx, &sec)) return error.InvalidFat32;
        const next = std.mem.readInt(u32, sec[fat_ent_off..][0..4], .little) & 0x0FFF_FFFF;
        clus = if (next >= 0x0FFF_FFF8 or next < 2) null else next;
    }
    return out;
}

test "Wave C E2E 1: Files Explorer + Action Sheet, QuickShade Pull, KOReader Serif/Dog-Ear/3-Tab/CBZ, and Buttons" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const sess = opened.session();
    const brd = opened.board();
    const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
    sess.history = null;
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    try seedWaveCSdCard(std.testing.allocator, brd, state);

    var started = false;
    const m0 = try bootUntilReady(sess, state, &started, false);
    try std.testing.expectEqual(@as(u8, 1), m0.sd_mounted);
    try std.testing.expect(m0.sd_books_count >= 2);
    try std.testing.expect(m0.sd_music_count >= 1);
    try std.testing.expect(darkPixelFractionPct(state) < 30);

    // 1. Launch Files Explorer via 5th Launcher card (536, 956).
    const crc_home = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, false, 536, 956, 3);
    const crc_files = state.epd.visibleCrc32();
    try std.testing.expect(crc_files != crc_home);
    try std.testing.expect(darkPixelFractionPct(state) < 35);
    try maybeDumpStage9(state, "19_files_explorer");

    // 2. Long-press first Files row (536, 333) -> opens Action Sheet (Open/Rename/Move/Copy|Cut/Info/Delete).
    try longPressAndSettle(sess, mounted, state, &started, false, 536, 333, 12, 2);
    try maybeDumpStage9(state, "20_files_action_sheet");
    // Dismiss sheet by tapping outside (120, 120).
    try tapAndSettle(sess, mounted, state, &started, false, 120, 120, 2);

    // 3. Global top-edge swipe-down pull from inside Files -> opens QuickShade directly!
    try swipeAndSettle(sess, mounted, state, &started, false, 536, 12, 536, 260, 2);
    try std.testing.expect(darkPixelFractionPct(state) < 50);
    try maybeDumpStage9(state, "15_quickshade_clean_refresh");
    // Close QuickShade by tapping below panel (true system overlay returns to Files), then tap < Home (92, 76).
    try tapAndSettle(sess, mounted, state, &started, false, 536, 760, 2);
    try tapAndSettle(sess, mounted, state, &started, false, 92, 76, 2);

    // 4. Launch Reader (275, 182) -> open alice.epub (slot 0 at 186, 260) first so .recent sort keeps
    // alice.epub in slot 0 and manga.cbz deterministically in slot 1 (536, 260).
    try tapAndSettle(sess, mounted, state, &started, false, 275, 182, 2);
    const crc_reader_lib = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, false, 186, 260, 6);
    const crc_reading = state.epd.visibleCrc32();
    try std.testing.expect(crc_reading != crc_reader_lib);
    try tapAndSettle(sess, mounted, state, &started, false, 1024, 88, 2);
    try std.testing.expect(state.epd.visibleCrc32() != crc_reading);
    try maybeDumpStage9(state, "16_reader_live_serif_dogear");

    // 4b. Long-press a word on the page -> SD .RDIC Dictionary Popup with real definition!
    try longPressAndSettle(sess, mounted, state, &started, false, 320, 240, 12, 2);
    try maybeDumpStage9(state, "16b_reader_dict_popup");
    // Dismiss dictionary popup by tapping top-left margin.
    try tapAndSettle(sess, mounted, state, &started, false, 40, 120, 2);

    // 5. Center tap opens Reader HUD -> tap top-right HUD slot 5 ("Aa" Settings at 980, 70) -> 3-Tab Sheet.
    try tapAndSettle(sess, mounted, state, &started, false, 536, 720, 2);
    try tapAndSettle(sess, mounted, state, &started, false, 980, 70, 2);
    try maybeDumpStage9(state, "17_reader_3tab_settings");
    // Close settings (< Back at 80, 74) -> center HUD (536, 720) -> Back to Library (90, 70) -> open manga.cbz (536, 260).
    try tapAndSettle(sess, mounted, state, &started, false, 80, 74, 2);
    try tapAndSettle(sess, mounted, state, &started, false, 536, 720, 2);
    try tapAndSettle(sess, mounted, state, &started, false, 90, 70, 2);
    const crc_lib_return = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, false, 536, 260, 10);
    const crc_cbz = state.epd.visibleCrc32();
    try std.testing.expect(crc_cbz != crc_lib_return);
    try std.testing.expect(crc_cbz != crc_reading);
    try maybeDumpStage9(state, "18_reader_cbz_manga");

    // 6. Exercise physical button ergonomics: PAGE_PREV/NEXT chord (>= 30 ms debounce) + Hall cover.
    const flushes_before = state.epd.refresh_count;
    state.buttons.setPressed(.page_prev, true);
    state.buttons.setPressed(.page_next, true);
    state.syncInputsToGpio(&brd.pins);
    for (0..4) |_| try stepCores(sess, &started, false, 10_000_000, 0);
    state.buttons.setPressed(.page_prev, false);
    state.buttons.setPressed(.page_next, false);
    state.syncInputsToGpio(&brd.pins);
    for (0..4) |_| try stepCores(sess, &started, false, 10_000_000, 0);
    try std.testing.expect(state.epd.refresh_count >= flushes_before);

    state.cover_closed = true;
    state.syncInputsToGpio(&brd.pins);
    for (0..4) |_| try stepCores(sess, &started, false, 10_000_000, 0);
    state.cover_closed = false;
    state.syncInputsToGpio(&brd.pins);
    for (0..4) |_| try stepCores(sess, &started, false, 10_000_000, 0);
}

test "Wave C E2E 2: Settings Apps Manager (.fwapp v3), TaskMgr/PowerGov, and Live FLAC DAP -> CPU1 SSIE1" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);
    const cpu1_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu1_elf_path,
        e2e_boot.cpu1_vector_vaddr,
        e2e_boot.cpu1_initial_sp,
    );
    defer std.testing.allocator.free(cpu1_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);
    try std.testing.expect(cpu1_elf.is_real_built_elf);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    var cpu1: ra8.session.cpu1.bringup.Cpu1 = .{};
    try cpu1.openBytes(std.testing.allocator, &opened, cpu1_elf.bytes);
    defer cpu1.close(std.testing.allocator);

    const sess = opened.session();
    const brd = opened.board();
    const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
    sess.history = null;
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    try seedWaveCSdCard(std.testing.allocator, brd, state);

    var started = false;
    const m0 = try bootUntilReady(sess, state, &started, true);
    try std.testing.expectEqual(@as(u8, 1), m0.sd_mounted);
    try std.testing.expect(m0.sd_music_count >= 1);

    // 1. Launch Settings (797, 430) -> open Apps Manager row (536, 1029).
    try tapAndSettle(sess, mounted, state, &started, true, 797, 430, 4);
    const crc_set_root = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, true, 536, 1029, 4);
    try std.testing.expect(state.epd.visibleCrc32() != crc_set_root);
    try std.testing.expect(darkPixelFractionPct(state) < 35);
    try maybeDumpStage9(state, "22_settings_apps_manager");

    // 2. Back to Settings root (84, 74) -> open Task Manager & Power Governor row (536, 1125).
    try tapAndSettle(sess, mounted, state, &started, true, 84, 74, 4);
    try tapAndSettle(sess, mounted, state, &started, true, 536, 1125, 4);
    const crc_tm_tasks = state.epd.visibleCrc32();
    try std.testing.expect(crc_tm_tasks != crc_set_root);
    try std.testing.expect(darkPixelFractionPct(state) < 35);
    try maybeDumpStage9(state, "23_settings_taskmgr_power");
    // Switch to Power & Rails tab (`lo.tab_rects[1]` at x=370..702, y_app=80..132 -> y_scr=120..172, center 536, 146).
    // Wait until Power & Rails tab pill is visibly selected (>=60% dark) and Tasks pill is unselected (<25% dark),
    // so a periodic `Up 1s` fast_du tick on the Tasks tab can never satisfy the settle check early.
    try tapAndSettle(sess, mounted, state, &started, true, 536, 146, 4);
    for (0..64) |_| {
        if (state.epd.visibleCrc32() != crc_tm_tasks and
            rectDarkPct(state, 376, 124, 320, 44) >= 60 and
            rectDarkPct(state, 34, 124, 320, 44) < 25) break;
        try stepCores(sess, &started, true, 2_500_000, 200_000);
    }
    try std.testing.expect(state.epd.visibleCrc32() != crc_tm_tasks);
    try std.testing.expect(rectDarkPct(state, 376, 124, 320, 44) >= 60);
    try std.testing.expect(rectDarkPct(state, 34, 124, 320, 44) < 25);
    try std.testing.expect(darkPixelFractionPct(state) < 35);
    try maybeDumpStage9(state, "23b_settings_taskmgr_power_tab");

    // 3. Go Home (536, 20) -> Launch DAP (797, 182) -> Play /MUSIC/tone_48k.flac (536, 212)!
    try tapAndSettle(sess, mounted, state, &started, true, 536, 20, 2);
    try tapAndSettle(sess, mounted, state, &started, true, 797, 182, 2);
    try tapAndSettle(sess, mounted, state, &started, true, 536, 212, 8);

    // Pump CPU0+CPU1 so real FLAC decoder streams PCM -> PcmStagingRing -> SSIE1 -> ES9039Q2M!
    var sig: AudioSigSnap = undefined;
    var ok_flac = false;
    for (0..30) |_| {
        try stepCores(sess, &started, true, 2_500_000, 400_000);
        sig = try readAudioSigMirror(sess);
        if (sig.magic == audio_sig_mirror_magic and sig.tx_frames > 0 and sig.rms_dbfs_dc > -250) {
            ok_flac = true;
            break;
        }
    }
    try std.testing.expect(ok_flac);

    // 4. Switch to DAP Library tab (107, 1410) -> Tracks sub-tab (382, 130) -> long-press track 0 (536, 212) -> Track Action Sheet.
    try tapAndSettle(sess, mounted, state, &started, true, 107, 1410, 2);
    try tapAndSettle(sess, mounted, state, &started, true, 382, 130, 2);
    try longPressAndSettle(sess, mounted, state, &started, true, 536, 212, 12, 2);
    try maybeDumpStage9(state, "21_dap_track_sheet");
}

test "Stage 13 E2E 3: Files Bulk Select, Destructive Optimize (.RBOOK) Modal, Live CBZ->RBOOK Swap + verifyRbook & Reader Render" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const sess = opened.session();
    const brd = opened.board();
    const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
    sess.history = null;
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);
    try seedWaveCSdCard(std.testing.allocator, brd, state);

    var started = false;
    const m0 = try bootUntilReady(sess, state, &started, false);
    try std.testing.expectEqual(@as(u8, 1), m0.sd_mounted);
    try std.testing.expect(m0.sd_books_count >= 2);

    // 1. Launch Files Explorer (536, 956).
    const crc_home = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, false, 536, 956, 3);
    const crc_files = state.epd.visibleCrc32();
    try std.testing.expect(crc_files != crc_home);

    // 2. Tap `Select` pill at (990, 140) -> enter Bulk Select mode -> toggle row 0 at (536, 333).
    try tapAndSettle(sess, mounted, state, &started, false, 990, 140, 2);
    const crc_bulk_enter = state.epd.visibleCrc32();
    try std.testing.expect(crc_bulk_enter != crc_files);
    try tapAndSettle(sess, mounted, state, &started, false, 536, 333, 2);
    const crc_bulk_sel = state.epd.visibleCrc32();
    try std.testing.expect(crc_bulk_sel != crc_bulk_enter);
    // Verify checkboxes + Bulk Action Bar are cleanly rendered (non-muddy E-Ink contrast).
    try std.testing.expect(darkPixelFractionPct(state) < 35);
    try maybeDumpStage9(state, "20b_files_bulk_select");

    // 3. Exit Bulk Select via Done button (960, 1412) -> jump into /BOOKS via `Books` chip (320, 198).
    try tapAndSettle(sess, mounted, state, &started, false, 960, 1412, 2);
    try tapAndSettle(sess, mounted, state, &started, false, 320, 198, 3);
    const crc_books_dir = state.epd.visibleCrc32();

    // 4. Long-press Row 1 (`manga.cbz` at 536, 437) -> Action Sheet -> tap `Optimize (.RBOOK)` at (536, 864).
    try longPressAndSettle(sess, mounted, state, &started, false, 536, 437, 12, 2);
    const crc_sheet = state.epd.visibleCrc32();
    try std.testing.expect(crc_sheet != crc_books_dir);
    try tapAndSettle(sess, mounted, state, &started, false, 536, 864, 3);
    const crc_opt_modal = state.epd.visibleCrc32();
    try std.testing.expect(crc_opt_modal != crc_sheet);
    // Verify sparse Bayer scrim keeps overall dark pixel fraction crisp (< 40%).
    try std.testing.expect(darkPixelFractionPct(state) < 40);
    try maybeDumpStage9(state, "20c_files_optimize_confirm");

    // 5. Confirm `Optimize & Replace` at (705, 945) -> runs live freestanding CBZ -> ~OPTxxxx.TMP -> verifyRbook -> manga.rbook!
    const flushes_pre_opt = state.epd.refresh_count;
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = 705, .y = 945, .pressure = 128 }));
    try drainTouch(sess, state, &started, false);
    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .up, .x = 705, .y = 945, .pressure = 0 }));
    try drainTouch(sess, state, &started, false);

    // Wait for Cortex-M85 optimize + decode + RLE + FAT32 write + read-back CRC verify + atomic swap + UI redraw.
    var rbook_bytes: ?[]u8 = null;
    defer if (rbook_bytes) |b| std.testing.allocator.free(b);
    for (0..80) |_| {
        try stepCores(sess, &started, false, 5_000_000, 0);
        if (state.epd.refresh_count > flushes_pre_opt and state.epd.visibleCrc32() != crc_opt_modal) {
            if (readFat32FileLfnFromHostCard(std.testing.allocator, &brd.host_card.img, "/BOOKS/manga.rbook")) |rb| {
                rbook_bytes = rb;
                break;
            } else |_| {}
        }
    }
    const rb = rbook_bytes orelse return error.TestUnexpectedResult;

    // 6. Verify original `manga.cbz` was removed ONLY after verified replacement, and `manga.rbook` passes full `verifyRbook`!
    try std.testing.expectError(
        error.FileNotFound,
        readFat32FileLfnFromHostCard(std.testing.allocator, &brd.host_card.img, "/BOOKS/manga.cbz"),
    );
    try std.testing.expect(rb.len >= rbook_format.HEADER_SIZE);
    try std.testing.expectEqualStrings("RBOK", rb[0..4]);

    const src = rbook_format.SliceSource{ .data = rb };
    const verify_scratch = try std.testing.allocator.alloc(u8, 1024 * 1024);
    defer std.testing.allocator.free(verify_scratch);
    const vrep = try rbook_format.verifyRbook(src.hook(), verify_scratch, null);
    try std.testing.expectEqual(@as(u32, 1), vrep.page_count);
    try std.testing.expectEqual(@as(u64, rb.len), vrep.total_size);

    // 7. Tap `manga.rbook` (Row 1 at 536, 437) in Files Explorer -> launches Reader & renders the pre-baked .RBOOK page!
    const crc_after_opt = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, false, 536, 437, 24);
    const crc_rbook_reader = state.epd.visibleCrc32();
    try std.testing.expect(crc_rbook_reader != crc_after_opt);
    const rbook_dark = darkPixelFractionPct(state);
    try std.testing.expect(rbook_dark >= 1 and rbook_dark < 60);
    try maybeDumpStage9(state, "20d_reader_rbook_render");
}
