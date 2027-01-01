//! Full-device Track B E2E verification suite for `bsikar/ra8-dap-ereader` on
//! `ra8-emulator` (`ra8p1` + `parts/board.zig`, dual-core CPU0 M85 + CPU1 M33):
//! - Test 1: Live FAT32 `/BOOKS/ALICE.EPUB` open, page turn, `/STATE/READER.BIN`
//!   cold-reboot persistence, and QuickShade open/close on the light E-Paper theme
//! - Test 2: Live `/MUSIC/TONE_48K.WAV` -> `PcmStagingRing` -> CPU1 `SSIE1` ->
//!   `parts/es9039q2m.zig` -> measured `AudioSignalIpcMirror` RMS/SNR + `DAP -> REC` mic VU
//! - Test 3: Camera capture -> Gallery `PhotoLoaderHook` -> `PhotoDeleteHook`
//!   removal verified directly on host FAT32 `.img`
//! - Test 4: Interactive `SCI0` Wi-Fi AT (`SCAN`/`JOIN`/`LEAVE`), `SCI5` BT AT
//!   (`SCAN`/`A2DPCONN`/`CODEC`/`A2DPDISC`), Settings Storage, and Settings Display.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const e2e_boot = @import("e2e_boot.zig");
const mcp_main = @import("mcp_main.zig");
const pins = board.pins;

const ipc_base: u32 = 0x2218_0000;
const audio_sig_mirror_base: u32 = ipc_base + 0xA0;
const audio_sig_mirror_magic: u32 = 0x5241_3841;
const hw_mirror_base: u32 = ipc_base + 0xC0;
const hw_mirror_magic: u32 = 0x5241_3853;

const MirrorSnap = struct {
    magic: u32,
    seq: u32,
    sd_present: u8,
    sd_mounted: u8,
    sd_stats_valid: u8,
    sd_safe_ejected: u8,
    sd_total_mib: u32,
    sd_free_mib: u32,
    sd_free_kb: u32,
    sd_photos_count: u16,
    sd_books_count: u16,
    sd_music_count: u16,
    sd_state_loaded_mask: u16,
    wifi_connected: u8,
    wifi_rssi_dbm: i8,
    wifi_snr_db: u8,
    bt_connected: u8,
    bt_bitrate_kbps: u16,
    cam_backend_ready: u8,
    cam_has_preview: u8,
    cam_captures_saved: u8,
    sd_saves_count: u16,
};

const AudioSigSnap = struct {
    magic: u32,
    seq: u32,
    rms_dbfs_dc: i16,
    peak_dbfs_dc: i16,
    noise_floor_dbfs_dc: i16,
    snr_db_dc: u16,
    mic_peak_dbfs_dc: i16,
    flags: u16,
    underrun_count: u32,
    dc_fault_count: u32,
    tx_frames: u32,
};

fn readHwMirror(sess: anytype) !MirrorSnap {
    var raw: [64]u8 = undefined;
    try sess.read(.cpu0, hw_mirror_base, &raw);
    return .{
        .magic = std.mem.readInt(u32, raw[0..4], .little),
        .seq = std.mem.readInt(u32, raw[4..8], .little),
        .sd_present = raw[8],
        .sd_mounted = raw[9],
        .sd_stats_valid = raw[10],
        .sd_safe_ejected = raw[11],
        .sd_total_mib = std.mem.readInt(u32, raw[12..16], .little),
        .sd_free_mib = std.mem.readInt(u32, raw[16..20], .little),
        .sd_free_kb = std.mem.readInt(u32, raw[20..24], .little),
        .sd_photos_count = std.mem.readInt(u16, raw[24..26], .little),
        .sd_books_count = std.mem.readInt(u16, raw[26..28], .little),
        .sd_music_count = std.mem.readInt(u16, raw[28..30], .little),
        .sd_state_loaded_mask = std.mem.readInt(u16, raw[30..32], .little),
        .wifi_connected = raw[32],
        .wifi_rssi_dbm = @bitCast(raw[33]),
        .wifi_snr_db = raw[35],
        .bt_connected = raw[40],
        .bt_bitrate_kbps = std.mem.readInt(u16, raw[46..48], .little),
        .cam_backend_ready = raw[49],
        .cam_has_preview = raw[50],
        .cam_captures_saved = raw[51],
        .sd_saves_count = std.mem.readInt(u16, raw[62..64], .little),
    };
}

fn readAudioSigMirror(sess: anytype) !AudioSigSnap {
    var raw: [32]u8 = undefined;
    try sess.read(.cpu0, audio_sig_mirror_base, &raw);
    return .{
        .magic = std.mem.readInt(u32, raw[0..4], .little),
        .seq = std.mem.readInt(u32, raw[4..8], .little),
        .rms_dbfs_dc = std.mem.readInt(i16, raw[8..10], .little),
        .peak_dbfs_dc = std.mem.readInt(i16, raw[10..12], .little),
        .noise_floor_dbfs_dc = std.mem.readInt(i16, raw[12..14], .little),
        .snr_db_dc = std.mem.readInt(u16, raw[14..16], .little),
        .mic_peak_dbfs_dc = std.mem.readInt(i16, raw[16..18], .little),
        .flags = std.mem.readInt(u16, raw[18..20], .little),
        .underrun_count = std.mem.readInt(u32, raw[20..24], .little),
        .dc_fault_count = std.mem.readInt(u32, raw[24..28], .little),
        .tx_frames = std.mem.readInt(u32, raw[28..32], .little),
    };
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

fn maybeDumpStage8(state: *const board.EreaderState, name: []const u8) !void {
    var env_map = try std.testing.environ.createMap(std.testing.allocator);
    defer env_map.deinit();
    const dir_s = env_map.get("RA8_STAGE9_DIR") orelse env_map.get("RA8_STAGE8_DIR") orelse return;
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.raw", .{ dir_s, name });
    const f = try std.Io.Dir.cwd().createFile(std.testing.io, path, .{});
    defer f.close(std.testing.io);
    try f.writeStreamingAll(std.testing.io, state.epd.visible);
}

fn darkPixelFractionPct(state: *const board.EreaderState) u32 {
    var dark: u64 = 0;
    var total: u64 = 0;
    for (state.epd.visible) |b| {
        const hi = b >> 4;
        const lo = b & 0x0F;
        if (hi <= 2) dark += 1;
        if (lo <= 2) dark += 1;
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
    var pre: usize = 0;
    while (state.touch.report_pending and pre < 96) : (pre += 1) {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
    }
    try std.testing.expect(!state.touch.report_pending);

    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = x, .y = y, .pressure = 200 }));
    var dr: usize = 0;
    while (state.touch.report_pending and dr < 96) : (dr += 1) {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
    }
    try std.testing.expect(!state.touch.report_pending);

    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .up, .x = x, .y = y, .pressure = 0 }));
    const flushes_at_up = state.epd.refresh_count;
    const crc_at_up = state.epd.visibleCrc32();
    var ur: usize = 0;
    while (state.touch.report_pending and ur < 96) : (ur += 1) {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
    }
    try std.testing.expect(!state.touch.report_pending);

    const max_rounds = @max(extra_rounds, 32);
    for (0..max_rounds) |sr| {
        try stepCores(sess, started, has_cpu1, 2_500_000, 200_000);
        if (sr + 1 >= extra_rounds and state.epd.refresh_count > flushes_at_up and state.epd.visibleCrc32() != crc_at_up) break;
    }
}

/// Build a valid uncompressed (STORE) multi-chapter EPUB archive for `/BOOKS/ALICE.EPUB`.
fn buildAliceEpub(allocator: std.mem.Allocator) ![]u8 {
    const EntrySpec = struct { name: []const u8, body: []const u8 };
    const ch1 =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter I</title></head><body>
        \\<h1>Chapter I. Down the Rabbit-Hole</h1>
        \\<p>Alice was beginning to get very tired of sitting by her sister on the bank, and of having nothing to do: once or twice she had peeped into the book her sister was reading, but it had no pictures or conversations in it, &ldquo;and what is the use of a book,&rdquo; thought Alice, &ldquo;without pictures or conversations?&rdquo;</p>
        \\<p>So she was considering in her own mind whether the pleasure of making a daisy-chain would be worth the trouble of getting up and picking the daisies, when suddenly a White Rabbit with pink eyes ran close by her. There was nothing so very remarkable in that; nor did Alice think it so very much out of the way to hear the Rabbit say to itself, &lsquo;Oh dear! Oh dear! I shall be late!&rsquo;</p>
        \\<p>In another moment down went Alice after it, never once considering how in the world she was to get out again. The rabbit-hole went straight on like a tunnel for some way, and then dipped suddenly down, so suddenly that Alice had not a moment to think about stopping herself before she found herself falling down a very deep well.</p>
        \\<p>Either the well was very deep, or she fell very slowly, for she had plenty of time as she went down to look about her and to wonder what was going to happen next. First, she tried to look down and make out what she was coming to, but it was too dark to see anything; then she looked at the sides of the well, and noticed that they were filled with cupboards and book-shelves.</p>
        \\<p>Down, down, down. Would the fall never come to an end? &ldquo;I wonder how many miles I have fallen by this time?&rdquo; she said aloud. &ldquo;I must be getting somewhere near the centre of the earth. Let me see: that would be four thousand miles down, I think. Yes, that is about the right distance, and then I wonder what Latitude or Longitude I have got to?&rdquo;</p>
        \\<p>Suddenly, thump! thump! down she came upon a heap of sticks and dry leaves, and the fall was over. Alice was not a bit hurt, and she jumped up on to her feet in a moment: she looked up, but it was all dark overhead; before her was another long passage, and the White Rabbit was still in sight, hurrying down it.</p>
        \\<p>There were doors all round the hall, but they were all locked; and when Alice had been all the way down one side and up the other, trying every door, she walked sadly down the middle, wondering how she was ever to get out again. Suddenly she came upon a little three-legged table, all made of solid glass; there was nothing on it except a tiny golden key.</p>
        \\<p>Alice opened the door and found that it led into a small passage, not much larger than a rat-hole: she knelt down and looked along the passage into the loveliest garden you ever saw. How she longed to get out of that dark hall, and wander about among those beds of bright flowers and those cool fountains, but she could not even get her head through the doorway.</p>
        \\<p>Oh, how I wish I could shut up like a telescope! I think I could, if I only knew how to begin. For, you see, so many out-of-the-way things had happened lately, that Alice had begun to think that very few things indeed were really impossible. There seemed to be no use in waiting by the little door, so she went back to the table, half hoping she might find another key on it, or at any rate a book of rules for shutting people up like telescopes.</p>
        \\<p>This time she found a little bottle on it, which certainly was not here before, said Alice, and round the neck of the bottle was a paper label, with the words DRINK ME beautifully printed on it in large letters. It was all very well to say Drink me, but the wise little Alice was not going to do that in a hurry. No, I will look first, she said, and see whether it is marked poison or not; for she had read several nice little histories about children who had got burnt, and eaten up by wild beasts and other unpleasant things, all because they would not remember the simple rules their friends had taught them.</p>
        \\<p>However, this bottle was not marked poison, so Alice ventured to taste it, and finding it very nice, it had, in fact, a sort of mixed flavour of cherry-tart, custard, pine-apple, roast turkey, toffee, and hot buttered toast, she very soon finished it off. What a curious feeling! said Alice; I must be shutting up like a telescope. And so it was indeed: she was now only ten inches high, and her face brightened up at the thought that she was now the right size for going through the little door into that lovely garden.</p>
        \\<p>First, however, she waited for a few minutes to see if she was going to shrink any further: she felt a little nervous about this; for it might end, you know, said Alice to herself, in my going out altogether, like a candle. I wonder what I should be like then? And she tried to fancy what the flame of a candle is like after the candle is blown out, for she could not remember ever having seen such a thing. After a while, finding that nothing more happened, she decided on going into the garden at once.</p>
        \\<p>Alas for poor Alice! when she got to the door, she found she had forgotten the little golden key, and when she went back to the table for it, she found she could not possibly reach it: she could see it quite plainly through the glass, and she tried her best to climb up one of the legs of the table, but it was too slippery; and when she had tired herself out with trying, the poor little thing sat down and cried. Come, there is no use in crying like that! said Alice to herself, rather sharply; I advise you to leave off this minute!</p>
        \\<p>Soon her eye fell on a little glass box that was lying under the table: she opened it, and found in it a very small cake, on which the words EAT ME were beautifully marked in currants. Well, I will eat it, said Alice, and if it makes me grow larger, I can reach the key; and if it makes me grow smaller, I can creep under the door; so either way I will get into the garden, and I do not care which happens! She ate a little bit, and said anxiously to herself, Which way? Which way?, holding her hand on the top of her head to feel which way it was growing.</p>
        \\<p>And she remained quite the same size: to be sure, this generally happens when one eats cake, but Alice had got so much into the way of expecting nothing but out-of-the-way things to happen, that it seemed quite dull and stupid for life to go on in the common way. So she set to work, and very soon finished off the cake, wondering all the while what new marvel awaited her beyond the tiny garden gate.</p>
        \\</body></html>
    ;
    const ch2 =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter II</title></head><body>
        \\<h1>Chapter II. The Pool of Tears</h1>
        \\<p>Curiouser and curiouser! cried Alice (she was so much surprised, that for the moment she quite forgot how to speak good English); now I am opening out like the largest telescope that ever was! Good-bye, feet!</p>
        \\</body></html>
    ;
    const container_xml =
        \\<?xml version="1.0"?>
        \\<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
        \\<rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
        \\</container>
    ;
    const opf_xml =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<package xmlns="http://www.idpf.org/2007/opf" version="2.0">
        \\<metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
        \\<dc:title>Alice's Adventures in Wonderland</dc:title>
        \\<dc:creator>Lewis Carroll</dc:creator>
        \\<dc:language>en</dc:language>
        \\</metadata>
        \\<manifest>
        \\<item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
        \\<item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
        \\<item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
        \\</manifest>
        \\<spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine>
        \\</package>
    ;
    const ncx_xml =
        \\<?xml version="1.0" encoding="utf-8"?>
        \\<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap>
        \\<navPoint id="p1" playOrder="1"><navLabel><text>I. Down the Rabbit-Hole</text></navLabel><content src="ch1.xhtml"/></navPoint>
        \\<navPoint id="p2" playOrder="2"><navLabel><text>II. The Pool of Tears</text></navLabel><content src="ch2.xhtml"/></navPoint>
        \\</navMap></ncx>
    ;
    const entries = [_]EntrySpec{
        .{ .name = "mimetype", .body = "application/epub+zip" },
        .{ .name = "META-INF/container.xml", .body = container_xml },
        .{ .name = "OEBPS/content.opf", .body = opf_xml },
        .{ .name = "OEBPS/toc.ncx", .body = ncx_xml },
        .{ .name = "OEBPS/ch1.xhtml", .body = ch1 },
        .{ .name = "OEBPS/ch2.xhtml", .body = ch2 },
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var offsets: [entries.len]u32 = undefined;
    var crcs: [entries.len]u32 = undefined;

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
    std.mem.writeInt(u16, eocd[8..10], entries.len, .little);
    std.mem.writeInt(u16, eocd[10..12], entries.len, .little);
    std.mem.writeInt(u32, eocd[12..16], cd_size, .little);
    std.mem.writeInt(u32, eocd[16..20], cd_offset, .little);
    try out.appendSlice(allocator, &eocd);
    return out.toOwnedSlice(allocator);
}

/// Build a valid 16-bit 48 kHz stereo PCM WAV file with a clean 1 kHz `-3 dBFS` sine tone.
fn buildTone48kWav(allocator: std.mem.Allocator, frames: usize) ![]u8 {
    const data_len: usize = frames * 4;
    const out = try allocator.alloc(u8, 44 + data_len);
    errdefer allocator.free(out);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], @intCast(36 + data_len), .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, out[22..24], 2, .little); // stereo
    std.mem.writeInt(u32, out[24..28], 48_000, .little);
    std.mem.writeInt(u32, out[28..32], 48_000 * 4, .little);
    std.mem.writeInt(u16, out[32..34], 4, .little);
    std.mem.writeInt(u16, out[34..36], 16, .little);
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], @intCast(data_len), .little);

    const amp: f64 = 23_170.0; // ~-3 dBFS peak
    for (0..frames) |i| {
        const theta = 2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / 48_000.0;
        const s: i16 = @intFromFloat(@round(@sin(theta) * amp));
        std.mem.writeInt(i16, out[44 + i * 4 ..][0..2], s, .little);
        std.mem.writeInt(i16, out[44 + i * 4 + 2 ..][0..2], s, .little);
    }
    return out;
}

fn seedMediaSdCard(allocator: std.mem.Allocator, brd: anytype, state: *board.EreaderState) !void {
    var seed = std.testing.tmpDir(.{ .iterate = true });
    defer seed.cleanup();

    try seed.dir.createDirPath(std.testing.io, "BOOKS");
    try seed.dir.createDirPath(std.testing.io, "MUSIC");

    const epub = try buildAliceEpub(allocator);
    defer allocator.free(epub);
    const ef = try seed.dir.createFile(std.testing.io, "BOOKS/alice.epub", .{});
    defer ef.close(std.testing.io);
    try ef.writeStreamingAll(std.testing.io, epub);

    const wav = try buildTone48kWav(allocator, 24_000); // 500 ms @ 48 kHz = 96 KiB
    defer allocator.free(wav);
    const wf = try seed.dir.createFile(std.testing.io, "MUSIC/tone_48k.wav", .{});
    defer wf.close(std.testing.io);
    try wf.writeStreamingAll(std.testing.io, wav);

    brd.host_card.release();
    const folder = ra8.host.folder.Folder.of(std.testing.io, seed.dir);
    _ = try ra8.components.sd_card.mkimage.build(allocator, &brd.host_card.img, folder, "EREADER");
    state.sd.setCardPresent(true);
    state.syncSdhiPresence();
    state.syncInputsToGpio(&brd.pins);
}

fn readFat32FileFromImage(allocator: std.mem.Allocator, img: []const u8, abs_path: []const u8) ![]u8 {
    if (img.len < 512 or img[510] != 0x55 or img[511] != 0xAA) return error.InvalidFat32;
    const spc: u32 = img[13];
    const rsvd: u32 = std.mem.readInt(u16, img[14..16], .little);
    const num_fats: u32 = img[16];
    const fat_sz: u32 = std.mem.readInt(u32, img[36..40], .little);
    const root_clus: u32 = std.mem.readInt(u32, img[44..48], .little);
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
        while (clus) |c| {
            const base_off: usize = @as(usize, data_start_lba + (c - 2) * spc) * 512;
            const clus_bytes: usize = @as(usize, spc) * 512;
            var off: usize = 0;
            while (off < clus_bytes) : (off += 32) {
                const ent = img[base_off + off ..][0..32];
                if (ent[0] == 0x00) break;
                if (ent[0] == 0xE5 or ent[11] == 0x0F or (ent[11] & 0x08) != 0) continue;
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
                if (std.ascii.eqlIgnoreCase(nbuf[0..nlen], seg)) {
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
            const fat_off: usize = @as(usize, fat_start_lba) * 512 + @as(usize, c) * 4;
            const next = std.mem.readInt(u32, img[fat_off..][0..4], .little) & 0x0FFF_FFFF;
            clus = if (next >= 0x0FFF_FFF8 or next < 2) null else next;
        }
        if (!found) return error.FileNotFound;
    }

    if (cur_is_dir) return error.IsADirectory;
    const out = try allocator.alloc(u8, cur_size);
    errdefer allocator.free(out);
    var written: usize = 0;
    var clus: ?u32 = if (cur_size > 0) cur_clus else null;
    while (clus) |c| {
        if (written >= out.len) break;
        const base_off: usize = @as(usize, data_start_lba + (c - 2) * spc) * 512;
        const clus_bytes: usize = @as(usize, spc) * 512;
        const take = @min(clus_bytes, out.len - written);
        @memcpy(out[written .. written + take], img[base_off .. base_off + take]);
        written += take;
        const fat_off: usize = @as(usize, fat_start_lba) * 512 + @as(usize, c) * 4;
        const next = std.mem.readInt(u32, img[fat_off..][0..4], .little) & 0x0FFF_FFFF;
        clus = if (next >= 0x0FFF_FFF8 or next < 2) null else next;
    }
    return out;
}

test "Full Device E2E 1: Live FAT32 /BOOKS/alice.epub open, QuickShade, and /STATE/READER.BIN cold reboot" {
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

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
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
        try seedMediaSdCard(std.testing.allocator, brd, state);

        var started = false;
        const m0 = try bootUntilReady(sess, state, &started, false);
        try std.testing.expectEqual(@as(u8, 1), m0.sd_mounted);
        try std.testing.expect(m0.sd_books_count >= 1);
        try std.testing.expect(m0.sd_music_count >= 1);
        try std.testing.expect(darkPixelFractionPct(state) < 30);
        try maybeDumpStage8(state, "14_freestanding_boot_epd");
        try maybeDumpStage8(state, "01_launcher_light");

        // Open QuickShade via status-bar tap (536, 20); the panel stays on the light theme.
        try tapAndSettle(sess, mounted, state, &started, false, 536, 20, 2);
        try std.testing.expect(darkPixelFractionPct(state) < 55);
        try maybeDumpStage8(state, "03_quickshade");

        // Close QuickShade by tapping below panel -> light Launcher.
        try tapAndSettle(sess, mounted, state, &started, false, 536, 700, 2);
        try std.testing.expect(darkPixelFractionPct(state) < 30);
        try maybeDumpStage8(state, "02_launcher_home");

        // Launch E-Reader card (275, 182) -> SD Library shows /BOOKS/alice.epub.
        try tapAndSettle(sess, mounted, state, &started, false, 275, 182, 2);
        try maybeDumpStage8(state, "04_reader_sd_library");

        // Tap Book 0 card (180, 260) -> BookLoaderHook loads & opens alice.epub!
        const crc_lib = state.epd.visibleCrc32();
        try tapAndSettle(sess, mounted, state, &started, false, 180, 260, 6);
        try std.testing.expect(state.epd.visibleCrc32() != crc_lib);
        try maybeDumpStage8(state, "05_reader_live_book");

        // Tap right edge (960, 740) to turn page -> StateChangedHook persists /STATE/READER.BIN!
        try tapAndSettle(sess, mounted, state, &started, false, 960, 740, 4);
        try ra8.host.disk_file.replace(std.testing.io, tmp.dir, "reader.img", &brd.host_card);
    }

    const img_path = try tmp.dir.realPathFileAlloc(std.testing.io, "reader.img", std.testing.allocator);
    defer std.testing.allocator.free(img_path);
    const saved_img = try ra8.host.disk_file.read(std.testing.allocator, std.testing.io, img_path, 128 * 1024 * 1024);
    defer std.testing.allocator.free(saved_img);

    const state_json = try readFat32FileFromImage(std.testing.allocator, saved_img, "/STATE/DEVICE.JSN");
    defer std.testing.allocator.free(state_json);
    try std.testing.expect(state_json.len >= 20 and state_json[0] == '{' and state_json[state_json.len - 1] == '}');
    try std.testing.expect(std.mem.indexOf(u8, state_json, "\"reader\":{") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_json, "\"book_id\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_json, "\"page\":0") == null);

    // Cold reboot from saved_img -> verify CPU0 restores /STATE/READER.BIN (mask bit 0).
    {
        var opened2 = try ra8.session.openWithRegistry(
            std.testing.allocator,
            std.testing.io,
            .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
            &reg,
            board.part_name,
        );
        defer opened2.deinit();

        const sess2 = opened2.session();
        const brd2 = opened2.board();
        const state2 = board.EreaderState.fromBoard(brd2) orelse return error.TestUnexpectedResult;
        sess2.history = null;
        board.driveGpioOutput(&brd2.pins, pins.power_kill_n, true);
        brd2.host_card.release();
        try brd2.host_card.loadBytes(saved_img);
        state2.sd.setCardPresent(true);
        state2.syncSdhiPresence();
        state2.syncInputsToGpio(&brd2.pins);

        var started2 = false;
        const m_reb = try bootUntilReady(sess2, state2, &started2, false);
        try std.testing.expectEqual(@as(u8, 1), m_reb.sd_mounted);
        try std.testing.expect(m_reb.sd_books_count >= 1);
        try std.testing.expect((m_reb.sd_state_loaded_mask & 0x01) != 0);
    }
}

test "Full Device E2E 2: Live /MUSIC/tone_48k.wav -> PcmStagingRing -> CPU1 SSIE1 -> ES9039Q2M SNR & Mic REC VU" {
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

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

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
    board.driveGpioOutput(&brd.pins, pins.audio_dig_en, true);
    board.driveGpioOutput(&brd.pins, pins.audio_aux_en, true);
    try seedMediaSdCard(std.testing.allocator, brd, state);

    var started = false;
    const m0 = try bootUntilReady(sess, state, &started, true);
    try std.testing.expectEqual(@as(u8, 1), m0.sd_mounted);
    try std.testing.expect(m0.sd_music_count >= 1);

    // Launch Music/DAP (797, 182), then tap Track 0 (536, 212) -> loads TONE_48K.WAV & pumps PCM!
    try tapAndSettle(sess, mounted, state, &started, true, 797, 182, 2);
    try tapAndSettle(sess, mounted, state, &started, true, 536, 212, 6);

    for (0..40) |_| {
        try stepCores(sess, &started, true, 2_500_000, 400_000);
        const sig = try readAudioSigMirror(sess);
        if (state.dac.frames_rx >= 64 and sig.magic == audio_sig_mirror_magic and sig.tx_frames >= 64) break;
    }

    const dac_sig = state.dac.signalTelemetry();
    try std.testing.expect(dac_sig.frames_rx >= 64);
    try std.testing.expect(dac_sig.clock_locked);
    try std.testing.expect(dac_sig.rms_dbfs_dc != null);
    try std.testing.expect(dac_sig.snr_db_dc != null and dac_sig.snr_db_dc.? >= 800);

    const ipc_sig = try readAudioSigMirror(sess);
    try std.testing.expectEqual(audio_sig_mirror_magic, ipc_sig.magic);
    try std.testing.expect(ipc_sig.tx_frames >= 64);
    try std.testing.expect(ipc_sig.rms_dbfs_dc != std.math.minInt(i16));
    try std.testing.expect(ipc_sig.snr_db_dc != std.math.maxInt(u16) and ipc_sig.snr_db_dc >= 800);

    // Step one more frame so CPU0 renders live WAV Now Playing + SNR telemetry in light mode.
    try stepCores(sess, &started, true, 2_500_000, 200_000);
    try maybeDumpStage8(state, "06_dap_live_wav_snr_light");

    // Persist SD and verify /STATE/DAP.BIN was written cleanly.
    try ra8.host.disk_file.replace(std.testing.io, tmp.dir, "dap.img", &brd.host_card);
    const dap_path = try tmp.dir.realPathFileAlloc(std.testing.io, "dap.img", std.testing.allocator);
    defer std.testing.allocator.free(dap_path);
    const dap_img = try ra8.host.disk_file.read(std.testing.allocator, std.testing.io, dap_path, 128 * 1024 * 1024);
    defer std.testing.allocator.free(dap_img);
    const dap_json = try readFat32FileFromImage(std.testing.allocator, dap_img, "/STATE/DEVICE.JSN");
    defer std.testing.allocator.free(dap_json);
    try std.testing.expect(dap_json.len >= 20 and dap_json[0] == '{' and dap_json[dap_json.len - 1] == '}');
    try std.testing.expect(std.mem.indexOf(u8, dap_json, "\"dap\":{") != null);

    // Switch directly to AMP tab at screen (749, 1410) = viewport (642..856, 1332..1408) and wait past
    // any in-flight Now Playing audio SNR refreshes so 07_dap_amp genuinely captures the Amp/DAC/SNR panel.
    const crc_dap_play = state.epd.visibleCrc32();
    try tapAndSettle(sess, mounted, state, &started, true, 749, 1410, 8);
    // Step extra rounds to ensure GC16 Amp panel flush finishes cleanly even while audio SNR telemetry ticks.
    for (0..4) |_| try stepCores(sess, &started, true, 2_500_000, 200_000);
    try std.testing.expect(state.epd.visibleCrc32() != crc_dap_play);
    try maybeDumpStage8(state, "07_dap_amp");

    // Inject live 1 kHz -12 dBFS mic tone on TLV320ADC5120 -> open REC tab -> tap REC start.
    state.adc.setInputTone(1000, -120);
    try tapAndSettle(sess, mounted, state, &started, true, 964, 1410, 2); // REC tab
    try tapAndSettle(sess, mounted, state, &started, true, 190, 510, 6); // REC start button
    for (0..25) |_| {
        try stepCores(sess, &started, true, 2_500_000, 300_000);
        const msig = try readAudioSigMirror(sess);
        if ((msig.flags & (1 << 4)) != 0 and msig.mic_peak_dbfs_dc > -300) break;
    }
    const mic_sig = try readAudioSigMirror(sess);
    try std.testing.expect(state.adc.isAwake());
    try std.testing.expect((mic_sig.flags & (1 << 4)) != 0);
    try std.testing.expect(mic_sig.mic_peak_dbfs_dc > -300);
    try maybeDumpStage8(state, "08_dap_rec_mic");
}

test "Full Device E2E 3: Camera capture -> Gallery PhotoLoaderHook -> PhotoDeleteHook verified on host .img" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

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

    brd.host_card.release();
    try std.testing.expect(brd.host_card.img.resize(64 * 2048));
    _ = try ra8.components.sd_card.format.apply(&brd.host_card.img, .fat32, "EREADER");
    state.sd.setCardPresent(true);
    state.syncSdhiPresence();
    state.syncInputsToGpio(&brd.pins);

    var started = false;
    _ = try bootUntilReady(sess, state, &started, false);

    // 1. Open Camera (275, 430) -> capture 09a Standby before CAM_PWUP 215 ms settle completes.
    try tapAndSettle(sess, mounted, state, &started, false, 275, 430, 2);
    const crc_cam_standby = state.epd.visibleCrc32();
    try maybeDumpStage8(state, "09a_camera_standby");

    // 2. Wait >= 215 ms for CAM_PWUP (R374/C367) + IMX708 + CEU preview, then wait for live viewfinder EPD flush.
    for (0..35) |_| {
        try stepCores(sess, &started, false, 10_000_000, 0);
        const m = try readHwMirror(sess);
        if (m.cam_backend_ready == 1 and m.cam_has_preview == 1) break;
    }
    for (0..36) |_| {
        if (state.epd.visibleCrc32() != crc_cam_standby) break;
        try stepCores(sess, &started, false, 2_500_000, 0);
    }
    const crc_cam_live = state.epd.visibleCrc32();
    try std.testing.expect(crc_cam_live != crc_cam_standby);
    try maybeDumpStage8(state, "09b_camera_live_viewfinder");

    // 3. Trigger shutter -> saves color IMG_0001.JPG, let shutter toast finish flushing, then open Gallery (110, 1380).
    var ctl: [64]u8 = undefined;
    _ = try mounted.control("cam.shutter", "1", &ctl);
    for (0..50) |_| {
        try stepCores(sess, &started, false, 2_500_000, 0);
        if ((try readHwMirror(sess)).cam_captures_saved >= 1) break;
    }
    _ = try mounted.control("cam.shutter", "0", &ctl);
    try std.testing.expect((try readHwMirror(sess)).sd_photos_count >= 1);
    // Wait until the post-shutter "PHOTO SAVED TO SD" toast finishes its GC16 flush before tapping Gallery.
    const flushes_pre_toast = state.epd.refresh_count;
    for (0..48) |_| {
        try stepCores(sess, &started, false, 2_500_000, 0);
        if (state.epd.refresh_count > flushes_pre_toast and state.epd.visibleCrc32() != crc_cam_live) break;
    }
    // Let any remaining SPI1 frame stream settle before tapping Gallery.
    for (0..4) |_| try stepCores(sess, &started, false, 2_500_000, 0);
    const crc_post_shutter = state.epd.visibleCrc32();

    // Open Gallery (110, 1380) -> PhotoLoaderHook decodes real color JPEG into grayscale E-Ink SDRAM viewer scratch!
    // Wait until the bright Photo Gallery header (`y=40..104`, <25% dark) replaces the dark viewfinder HUD (>70% dark).
    try tapAndSettle(sess, mounted, state, &started, false, 110, 1380, 6);
    for (0..64) |_| {
        if (state.epd.visibleCrc32() != crc_post_shutter and rectDarkPct(state, 0, 40, 1072, 64) < 25) break;
        try stepCores(sess, &started, false, 2_500_000, 0);
    }
    const crc_gallery = state.epd.visibleCrc32();
    try std.testing.expect(crc_gallery != crc_post_shutter);
    try std.testing.expect(rectDarkPct(state, 0, 40, 1072, 64) < 25);
    try maybeDumpStage8(state, "09_camera_gallery_loaded_light");

    // 4. Open Delete Confirmation Modal (`lo.gal_delete_pill` center at screen 972, 74) and wait for modal flush!
    // Confirm the solid-black DELETE confirm pill (x=612..800, y=768..812) and bright CANCEL pill (x=272..460, y=768..812)
    // are both flushed onto `state.epd.visible` before capturing `10_camera_gallery_delete`.
    try tapAndSettle(sess, mounted, state, &started, false, 972, 74, 6);
    for (0..64) |_| {
        if (state.epd.visibleCrc32() != crc_gallery and
            rectDarkPct(state, 612, 768, 188, 44) >= 70 and
            rectDarkPct(state, 272, 768, 188, 44) <= 25) break;
        try stepCores(sess, &started, false, 2_500_000, 0);
    }
    try std.testing.expect(state.epd.visibleCrc32() != crc_gallery);
    try std.testing.expect(rectDarkPct(state, 612, 768, 188, 44) >= 70);
    try std.testing.expect(rectDarkPct(state, 272, 768, 188, 44) <= 25);
    try maybeDumpStage8(state, "10_camera_gallery_delete");

    try tapAndSettle(sess, mounted, state, &started, false, 706, 790, 5); // Confirm DELETE
    const m_del = try readHwMirror(sess);
    try std.testing.expectEqual(@as(u16, 0), m_del.sd_photos_count);

    try ra8.host.disk_file.replace(std.testing.io, tmp.dir, "cam_del.img", &brd.host_card);
    const cam_path = try tmp.dir.realPathFileAlloc(std.testing.io, "cam_del.img", std.testing.allocator);
    defer std.testing.allocator.free(cam_path);
    const cam_img = try ra8.host.disk_file.read(std.testing.allocator, std.testing.io, cam_path, 128 * 1024 * 1024);
    defer std.testing.allocator.free(cam_img);
    try std.testing.expectError(error.FileNotFound, readFat32FileFromImage(std.testing.allocator, cam_img, "/DCIM/RA8CAM/IMG_0001.JPG"));
}

test "Full Device E2E 4: Interactive Wi-Fi SCI0 & BT SCI5 AT controls, Settings Storage, and Settings Display" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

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
    try seedMediaSdCard(std.testing.allocator, brd, state);

    var started = false;
    _ = try bootUntilReady(sess, state, &started, false);

    // Pre-enable BT rails in strict FSC-BT1058 order (PWR_EN -> SYS_CTRL >20ms & PWR>=100ms -> RESET_N).
    board.driveGpioOutput(&brd.pins, pins.bt_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.bt_sys_ctrl, true);
    state.bt.setControlPins(true, false, true, state.now_ns);
    state.now_ns +|= 150_000_000;
    board.driveGpioOutput(&brd.pins, pins.bt_reset_n, true);
    state.bt.setControlPins(true, true, true, state.now_ns);

    // 1. Settings -> Storage (light mode)
    try tapAndSettle(sess, mounted, state, &started, false, 797, 430, 2); // Settings
    try tapAndSettle(sess, mounted, state, &started, false, 536, 549, 2); // Storage row
    try maybeDumpStage8(state, "13_settings_storage_light");

    // 2. Settings -> Display page renders on the light theme (no global theme toggle).
    try tapAndSettle(sess, mounted, state, &started, false, 80, 72, 2); // < BACK
    try tapAndSettle(sess, mounted, state, &started, false, 536, 357, 2); // Display row
    try std.testing.expect(darkPixelFractionPct(state) < 55);

    // 3. Settings -> Wi-Fi -> seed OPEN AP 0 + WPA3 AP 1 -> Toggle ON -> SCAN -> JOIN -> LEAVE!
    state.wifi.clearScanTable();
    try state.wifi.addScanAp("RA8-OpenLab", -52, -94, 36, .open, 866);
    try state.wifi.addScanAp("Studio-WPA3", -64, -94, 149, .wpa3, 433);
    try tapAndSettle(sess, mounted, state, &started, false, 80, 72, 1); // < BACK
    try tapAndSettle(sess, mounted, state, &started, false, 536, 165, 1); // Wi-Fi row
    try tapAndSettle(sess, mounted, state, &started, false, 984, 156, 1); // Wi-Fi toggle ON
    try tapAndSettle(sess, mounted, state, &started, false, 858, 156, 2); // SCAN
    try std.testing.expect(state.wifi.scan_count >= 1);
    // Updated Stage 10 Settings Wi-Fi/BT coords (matches feat/s10-ui-core-shell layout; see #2704/#2706).
    try tapAndSettle(sess, mounted, state, &started, false, 960, 342, 2); // AP 0 CONNECT
    try std.testing.expectEqual(board.ics.esp32_c6.WifiState.connected, state.wifi.state);
    try maybeDumpStage8(state, "11_settings_wifi_interactive");

    try tapAndSettle(sess, mounted, state, &started, false, 960, 342, 1); // AP 0 row DISCONNECT (AT+LEAVE)
    try std.testing.expect(state.wifi.state != .connected);

    // 4. Settings -> Bluetooth -> SCAN -> A2DPCONN -> CODEC -> A2DPDISC!
    try tapAndSettle(sess, mounted, state, &started, false, 80, 72, 1); // < BACK
    try tapAndSettle(sess, mounted, state, &started, false, 536, 261, 1); // Bluetooth row
    try tapAndSettle(sess, mounted, state, &started, false, 858, 156, 2); // BT SCAN
    try tapAndSettle(sess, mounted, state, &started, false, 536, 270, 2); // Device 0 -> AT+A2DPCONN
    try std.testing.expect(state.bt.isConnected());
    // 7-pill BT codec bar (SBC, AAC, aptX, aptX HD, aptX Adaptive, aptX Lossless, LDAC):
    // pill centers at x = 109, 251, 393, 535, 677, 819, 961 (y = 488).
    try tapAndSettle(sess, mounted, state, &started, false, 535, 488, 1); // aptX HD pill
    try std.testing.expectEqual(board.ics.fsc_bt1058.BtCodec.aptx_hd, state.bt.active_codec);
    try tapAndSettle(sess, mounted, state, &started, false, 677, 488, 1); // aptX Adaptive pill
    try std.testing.expectEqual(board.ics.fsc_bt1058.BtCodec.aptx_adaptive, state.bt.active_codec);
    try tapAndSettle(sess, mounted, state, &started, false, 819, 488, 1); // aptX Lossless pill
    try std.testing.expectEqual(board.ics.fsc_bt1058.BtCodec.aptx_lossless, state.bt.active_codec);
    try tapAndSettle(sess, mounted, state, &started, false, 961, 488, 1); // LDAC pill
    try std.testing.expectEqual(board.ics.fsc_bt1058.BtCodec.ldac, state.bt.active_codec);
    try maybeDumpStage8(state, "12_settings_bt_codecs");

    try tapAndSettle(sess, mounted, state, &started, false, 536, 270, 1); // Device 0 row BT DISCONNECT
    try std.testing.expect(!state.bt.isConnected());
    try std.testing.expectEqual(@as(u32, 0), state.bt.seq_violation_count);
}
