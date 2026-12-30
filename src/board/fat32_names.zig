//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! FAT32 LFN (Long File Name) reader/encoder, 8.3 short-name codec/validator,
//! and raw 32-byte directory entry slot helpers shared by `sd_fileops.zig`.

const std = @import("std");

pub const max_name_len: usize = 128;
pub const max_lfn_slots: usize = 20;
pub const lfn_char_offsets = [_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 };

pub const NameError = error{
    InvalidFileName,
};

/// Count UTF-16LE code units required to encode a valid UTF-8 filename (including surrogate pairs).
pub fn utf16UnitCount(utf8: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < utf8.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            count += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > utf8.len) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            count += 1;
            i += seq_len;
            continue;
        };
        count += if (cp > 0xFFFF) 2 else 1;
        i += seq_len;
    }
    return count;
}

/// Number of 13-unit VFAT LFN directory entries required for `entry_name`.
pub fn lfnSlotCount(entry_name: []const u8) u8 {
    const units = utf16UnitCount(entry_name);
    if (units == 0) return 0;
    return @intCast(@min(max_lfn_slots, (units + 12) / 13));
}

/// Strictly validate a single FAT32 directory/file name (8.3 or valid UTF-8 LFN).
pub fn validateEntryName(entry_name: []const u8) NameError!void {
    if (entry_name.len == 0 or entry_name.len > max_name_len) return NameError.InvalidFileName;
    if (std.mem.eql(u8, entry_name, ".") or std.mem.eql(u8, entry_name, "..")) return NameError.InvalidFileName;
    if (entry_name[0] == ' ' or entry_name[entry_name.len - 1] == ' ' or entry_name[entry_name.len - 1] == '.') {
        return NameError.InvalidFileName;
    }
    if (!std.unicode.utf8ValidateSlice(entry_name)) return NameError.InvalidFileName;
    var units: usize = 0;
    var i: usize = 0;
    while (i < entry_name.len) {
        const b = entry_name[i];
        if (b < 0x80) {
            if (b < 0x20 or b == 0x7F) return NameError.InvalidFileName;
            switch (b) {
                '/', '\\', ':', '*', '?', '"', '<', '>', '|' => return NameError.InvalidFileName,
                else => {},
            }
            units += 1;
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch return NameError.InvalidFileName;
            if (i + seq_len > entry_name.len) return NameError.InvalidFileName;
            const cp = std.unicode.utf8Decode(entry_name[i .. i + seq_len]) catch return NameError.InvalidFileName;
            if (cp == 0 or cp == 0xFFFF or cp == 0xFFFE) return NameError.InvalidFileName;
            units += if (cp > 0xFFFF) 2 else 1;
            i += seq_len;
        }
    }
    if (units == 0 or units > max_name_len or units > max_lfn_slots * 13) return NameError.InvalidFileName;
}

/// Stateful FAT32 VFAT Long File Name sequence accumulator.
pub const LfnReader = struct {
    active: bool = false,
    expected_seq: u8 = 0,
    checksum: u8 = 0,
    ucs2: [max_name_len]u16 = @splat(0),
    max_len: usize = 0,

    pub fn reset(self: *LfnReader) void {
        self.active = false;
        self.expected_seq = 0;
        self.max_len = 0;
    }

    pub fn feed(self: *LfnReader, ent: []const u8) void {
        const seq = ent[0] & 0x1F;
        if (seq == 0 or seq > max_lfn_slots) return self.reset();
        if ((ent[0] & 0x40) != 0) {
            self.* = .{ .active = true, .expected_seq = seq, .checksum = ent[13] };
        } else if (!self.active or seq != self.expected_seq or ent[13] != self.checksum) return self.reset();
        const base_idx: usize = @as(usize, seq - 1) * 13;
        for (lfn_char_offsets, 0..) |off, k| {
            const idx = base_idx + k;
            if (idx >= self.ucs2.len) break;
            const code = std.mem.readInt(u16, ent[off..][0..2], .little);
            if (code == 0x0000 or code == 0xFFFF) {
                if (idx > self.max_len and code == 0x0000) self.max_len = idx;
                break;
            }
            self.ucs2[idx] = code;
            if (idx + 1 > self.max_len) self.max_len = idx + 1;
        }
        self.expected_seq = seq - 1;
    }

    pub fn finalize(self: *const LfnReader, expected_csum: u8, out: *[max_name_len]u8) ?u8 {
        if (!self.active or self.expected_seq != 0 or self.checksum != expected_csum or self.max_len == 0) return null;
        var dst: usize = 0;
        var idx: usize = 0;
        while (idx < self.max_len) : (idx += 1) {
            const cu = self.ucs2[idx];
            if (cu == 0) break;
            var cp: u21 = '?';
            if (cu >= 0xD800 and cu <= 0xDBFF) {
                if (idx + 1 < self.max_len) {
                    const lo = self.ucs2[idx + 1];
                    if (lo >= 0xDC00 and lo <= 0xDFFF) {
                        cp = 0x10000 + ((@as(u21, cu - 0xD800) << 10) | @as(u21, lo - 0xDC00));
                        idx += 1;
                    }
                }
            } else if (cu < 0xD800 or cu > 0xDFFF) {
                cp = @as(u21, cu);
            }
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch continue;
            if (dst + n > out.len) break;
            @memcpy(out[dst .. dst + n], enc[0..n]);
            dst += n;
        }
        return if (dst > 0) @intCast(dst) else null;
    }
};

pub fn buildLfnEntry(name: []const u8, seq: u8, is_last: bool, csum: u8, out: *[32]u8) void {
    @memset(out, 0);
    out[0] = if (is_last) (0x40 | seq) else seq;
    out[11] = 0x0F;
    out[13] = csum;
    var units: [max_name_len]u16 = undefined;
    var ulen: usize = 0;
    var i: usize = 0;
    while (i < name.len and ulen < units.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(name[i]) catch {
            units[ulen] = name[i];
            ulen += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > name.len) break;
        const cp = std.unicode.utf8Decode(name[i .. i + seq_len]) catch {
            units[ulen] = '?';
            ulen += 1;
            i += seq_len;
            continue;
        };
        if (cp <= 0xFFFF) {
            units[ulen] = @intCast(cp);
            ulen += 1;
        } else if (ulen + 2 <= units.len) {
            const v: u21 = cp - 0x10000;
            units[ulen] = @intCast(0xD800 + (v >> 10));
            units[ulen + 1] = @intCast(0xDC00 + (v & 0x3FF));
            ulen += 2;
        } else {
            break;
        }
        i += seq_len;
    }
    const base_idx: usize = @as(usize, seq - 1) * 13;
    for (lfn_char_offsets, 0..) |off, k| {
        const idx = base_idx + k;
        const code: u16 = if (idx < ulen) units[idx] else if (idx == ulen) 0x0000 else 0xFFFF;
        std.mem.writeInt(u16, out[off..][0..2], code, .little);
    }
}

pub fn lfnChecksum(short_11: []const u8) u8 {
    var sum: u8 = 0;
    for (short_11[0..11]) |b| sum = ((sum & 1) << 7) +% (sum >> 1) +% b;
    return sum;
}

pub fn decodeShortName(short_11: []const u8, out: []u8) u8 {
    const base = std.mem.trimEnd(u8, short_11[0..8], " ");
    const ext = std.mem.trimEnd(u8, short_11[8..11], " ");
    const b_n = @min(base.len, out.len);
    @memcpy(out[0..b_n], base[0..b_n]);
    var dst = b_n;
    if (ext.len > 0 and dst < out.len) {
        out[dst] = '.';
        dst += 1;
        const e_n = @min(ext.len, out.len - dst);
        @memcpy(out[dst .. dst + e_n], ext[0..e_n]);
        dst += e_n;
    }
    return @intCast(dst);
}

pub fn sanitizeFat83(src: []const u8, dst: []u8) usize {
    var n: usize = 0;
    for (src) |ch| {
        if (n >= dst.len) break;
        const up = std.ascii.toUpper(ch);
        if (isValidFat83Char(up)) {
            dst[n] = up;
            n += 1;
        }
    }
    return n;
}

pub fn copyPureUpper83(src: []const u8, dst: []u8) bool {
    for (src, 0..) |ch, i| {
        if ((ch >= 'a' and ch <= 'z') or !isValidFat83Char(ch)) return false;
        dst[i] = ch;
    }
    return true;
}

pub fn tryEncodeExactUpper83(name: []const u8, out: *[11]u8) bool {
    if (name.len == 0 or name.len > 12) return false;
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const stem = if (dot) |d| name[0..d] else name;
    const ext = if (dot) |d| name[d + 1 ..] else "";
    if (stem.len == 0 or stem.len > 8 or ext.len > 3) return false;
    if (dot != null and (ext.len == 0 or std.mem.indexOfScalar(u8, ext, '.') != null)) return false;
    @memset(out, ' ');
    return copyPureUpper83(stem, out[0..8]) and copyPureUpper83(ext, out[8..11]);
}

pub fn isValidFat83Char(ch: u8) bool {
    return (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or
        std.mem.indexOfScalar(u8, "!#$%&'()-@^_`{}~", ch) != null;
}

pub fn readEntryCluster(ent: []const u8) u32 {
    return (@as(u32, std.mem.readInt(u16, ent[20..22], .little)) << 16) | std.mem.readInt(u16, ent[26..28], .little);
}

pub fn writeDirEntryBytes(dst: []u8, short_name: *const [11]u8, attr: u8, first_cluster: u32, file_size: u32) void {
    @memset(dst, 0);
    @memcpy(dst[0..11], short_name);
    dst[11] = attr;
    std.mem.writeInt(u16, dst[20..22], @truncate(first_cluster >> 16), .little);
    std.mem.writeInt(u16, dst[26..28], @truncate(first_cluster & 0xFFFF), .little);
    std.mem.writeInt(u32, dst[28..32], file_size, .little);
}

pub fn hasAnyExtIgnoreCase(name: []const u8, exts: []const []const u8) bool {
    for (exts) |ext| if (name.len > ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) return true;
    return false;
}

pub fn orderName(a: []const u8, b: []const u8) std.math.Order {
    for (0..@min(a.len, b.len)) |idx| {
        const ca = std.ascii.toLower(a[idx]);
        const cb = std.ascii.toLower(b[idx]);
        if (ca != cb) return std.math.order(ca, cb);
    }
    return if (a.len != b.len) std.math.order(a.len, b.len) else std.mem.order(u8, a, b);
}

test "fat32_names LfnReader round-trips multi-slot names and rejects bad checksums" {
    const long_name = "Mary Shelley - Frankenstein (1818).epub";
    const short_11 = "MARYSH~1EPU";
    const csum = lfnChecksum(short_11);
    const lfn_cnt: u8 = @intCast((long_name.len + 12) / 13);

    var reader = LfnReader{};
    var idx: u8 = 0;
    while (idx < lfn_cnt) : (idx += 1) {
        var raw: [32]u8 = undefined;
        buildLfnEntry(long_name, lfn_cnt - idx, idx == 0, csum, &raw);
        reader.feed(&raw);
    }

    var out: [max_name_len]u8 = @splat(0);
    const decoded_len = reader.finalize(csum, &out) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(long_name, out[0..decoded_len]);
    try std.testing.expect(reader.finalize(csum ^ 0xFF, &out) == null);
}

test "fat32_names 8.3 short-name codec, sanitizeFat83, and orderName" {
    var sh: [11]u8 = undefined;
    var bad_sh: [11]u8 = undefined;
    try std.testing.expect(tryEncodeExactUpper83("BOOK1.TXT", &sh));
    try std.testing.expectEqualStrings("BOOK1   TXT", &sh);
    try std.testing.expect(!tryEncodeExactUpper83("book1.txt", &bad_sh));
    try std.testing.expect(!tryEncodeExactUpper83("LONGFILENAME.TXT", &bad_sh));
    try std.testing.expect(!tryEncodeExactUpper83("A.B.C", &bad_sh));

    var dec: [12]u8 = undefined;
    const dec_len = decodeShortName(&sh, &dec);
    try std.testing.expectEqualStrings("BOOK1.TXT", dec[0..dec_len]);

    var clean: [8]u8 = @splat(' ');
    try std.testing.expectEqual(@as(usize, 7), sanitizeFat83("a b+c.d_1!", &clean));
    try std.testing.expectEqualStrings("ABCD_1! ", &clean);

    try std.testing.expectEqual(std.math.Order.lt, orderName("alpha.txt", "Beta.txt"));
    try std.testing.expectEqual(std.math.Order.lt, orderName("A.txt", "a.txt"));
    try std.testing.expectEqual(std.math.Order.eq, orderName("SAME", "SAME"));
}

test "fat32_names accepts valid UTF-8 CJK, Latin, and surrogate-pair names without corruption" {
    const names = [_][]const u8{
        "\xe3\x83\xaf\xe3\x83\xb3\xe3\x83\x94\xe3\x83\xbc\xe3\x82\xb9.cbz",
        "Caf\xc3\xa9_2026.epub",
        "\xf0\x9f\x93\x9aManga_01.rbook",
    };
    const short_11 = "UTF8FN~1CBZ";
    const csum = lfnChecksum(short_11);
    for (names) |nm| {
        try validateEntryName(nm);
        const lfn_cnt = lfnSlotCount(nm);
        try std.testing.expect(lfn_cnt >= 1);
        var reader = LfnReader{};
        var idx: u8 = 0;
        while (idx < lfn_cnt) : (idx += 1) {
            var raw: [32]u8 = undefined;
            buildLfnEntry(nm, lfn_cnt - idx, idx == 0, csum, &raw);
            reader.feed(&raw);
        }
        var out: [max_name_len]u8 = @splat(0);
        const dec_len = reader.finalize(csum, &out) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(nm, out[0..dec_len]);
    }
    // Reject invalid UTF-8 and control/DEL bytes.
    try std.testing.expectError(NameError.InvalidFileName, validateEntryName(&.{ 0xFF, 0xFE, 'a' }));
    try std.testing.expectError(NameError.InvalidFileName, validateEntryName(&.{ 'a', 0x7F, 'b' }));
    try std.testing.expectError(NameError.InvalidFileName, validateEntryName(&.{ 0xE3, 0x83 }));
}
