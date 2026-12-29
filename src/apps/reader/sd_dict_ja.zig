//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Japanese UTF-8 delimiter, boundary, and conjugation stemming helpers
//! extracted from `src/apps/reader/sd_dict.zig` to keep both modules concise.

const std = @import("std");
const dict_popup = @import("dict_popup.zig");

pub const max_word_len: usize = dict_popup.max_word_len;

fn markStemmedEntry(entry: dict_popup.DictEntry) dict_popup.DictEntry {
    var out = entry;
    out.was_stemmed = true;
    return out;
}

pub fn isCjkDelimiter3(seq: []const u8) bool {
    if (seq.len < 3) return false;
    // U+3000..U+3002 (space, ideographic comma/period), U+300A..U+3011 (CJK brackets),
    // U+30FB (katakana middle dot), U+FF01/FF08/FF09/FF0C/FF0E/FF1F (fullwidth punct).
    const delims = [_][3]u8{
        .{ 0xE3, 0x80, 0x80 }, .{ 0xE3, 0x80, 0x81 }, .{ 0xE3, 0x80, 0x82 },
        .{ 0xE3, 0x80, 0x8A }, .{ 0xE3, 0x80, 0x8B }, .{ 0xE3, 0x80, 0x8C },
        .{ 0xE3, 0x80, 0x8D }, .{ 0xE3, 0x80, 0x8E }, .{ 0xE3, 0x80, 0x8F },
        .{ 0xE3, 0x80, 0x90 }, .{ 0xE3, 0x80, 0x91 }, .{ 0xE3, 0x83, 0xBB },
        .{ 0xEF, 0xBC, 0x81 }, .{ 0xEF, 0xBC, 0x88 }, .{ 0xEF, 0xBC, 0x89 },
        .{ 0xEF, 0xBC, 0x8C }, .{ 0xEF, 0xBC, 0x8E }, .{ 0xEF, 0xBC, 0x9F },
    };
    for (delims) |d| {
        if (seq[0] == d[0] and seq[1] == d[1] and seq[2] == d[2]) return true;
    }
    return false;
}

pub fn hasNonAscii(s: []const u8) bool {
    for (s) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

pub fn prevUtf8Boundary(s: []const u8, pos: usize) usize {
    if (pos == 0) return 0;
    var p = pos - 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    return p;
}

fn tryCandidate(
    ctx: anytype,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
    base: []const u8,
    tail: []const u8,
    buf: *[max_word_len]u8,
) ?dict_popup.DictEntry {
    if (base.len == 0 or base.len + tail.len > buf.len) return null;
    @memcpy(buf[0..base.len], base);
    @memcpy(buf[base.len .. base.len + tail.len], tail);
    if (exact_fn(ctx, buf[0 .. base.len + tail.len])) |hit| return markStemmedEntry(hit);
    return null;
}

pub fn lookupJapaneseStemmed(
    ctx: anytype,
    norm: []const u8,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
) ?dict_popup.DictEntry {
    var buf: [max_word_len]u8 = @splat(0);

    // Polite verb endings: mashita, masen, mashite, masu (3-byte hiragana UTF-8).
    const polite_sufs = [_][]const u8{
        "\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f", // mashita
        "\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x93", // masen
        "\xe3\x81\xbe\xe3\x81\x97\xe3\x81\xa6", // mashite
        "\xe3\x81\xbe\xe3\x81\x99", // masu
    };
    const godan_i_to_u = [_]struct { i_kana: [3]u8, u_kana: [3]u8 }{
        .{ .i_kana = .{ 0xE3, 0x81, 0x84 }, .u_kana = .{ 0xE3, 0x81, 0x86 } }, // i -> u
        .{ .i_kana = .{ 0xE3, 0x81, 0x8D }, .u_kana = .{ 0xE3, 0x81, 0x8F } }, // ki -> ku
        .{ .i_kana = .{ 0xE3, 0x81, 0x8E }, .u_kana = .{ 0xE3, 0x81, 0x90 } }, // gi -> gu
        .{ .i_kana = .{ 0xE3, 0x81, 0x97 }, .u_kana = .{ 0xE3, 0x81, 0x99 } }, // shi -> su
        .{ .i_kana = .{ 0xE3, 0x81, 0xA1 }, .u_kana = .{ 0xE3, 0x81, 0xA4 } }, // chi -> tsu
        .{ .i_kana = .{ 0xE3, 0x81, 0xAB }, .u_kana = .{ 0xE3, 0x81, 0xAC } }, // ni -> nu
        .{ .i_kana = .{ 0xE3, 0x81, 0xB3 }, .u_kana = .{ 0xE3, 0x81, 0xB6 } }, // bi -> bu
        .{ .i_kana = .{ 0xE3, 0x81, 0xBF }, .u_kana = .{ 0xE3, 0x82, 0x80 } }, // mi -> mu
        .{ .i_kana = .{ 0xE3, 0x82, 0x8A }, .u_kana = .{ 0xE3, 0x82, 0x8B } }, // ri -> ru
    };
    const kana_ru = "\xe3\x82\x8b";
    const kana_i = "\xe3\x81\x84";
    const kana_shi = "\xe3\x81\x97";

    for (polite_sufs) |suf| {
        if (norm.len > suf.len and std.mem.endsWith(u8, norm, suf)) {
            const stem = norm[0 .. norm.len - suf.len];
            // Ichidan verb: stem + ru (tabemasu -> taberu).
            if (tryCandidate(ctx, exact_fn, stem, kana_ru, &buf)) |hit| return hit;
            // Godan continuative stem: i-row -> u-row (yomimashita -> yomu, kakimashita -> kaku).
            if (stem.len >= 3) {
                const last3 = stem[stem.len - 3 ..];
                for (godan_i_to_u) |pair| {
                    if (std.mem.eql(u8, last3, &pair.i_kana)) {
                        if (tryCandidate(ctx, exact_fn, stem[0 .. stem.len - 3], &pair.u_kana, &buf)) |hit| return hit;
                    }
                }
                // Suru-verb stem ending in shi -> bare verbal noun.
                if (stem.len > 3 and std.mem.eql(u8, last3, kana_shi)) {
                    if (exact_fn(ctx, stem[0 .. stem.len - 3])) |hit| return markStemmedEntry(hit);
                }
            }
            if (exact_fn(ctx, stem)) |hit| return markStemmedEntry(hit);
        }
    }

    // i-adjective conjugations: katta, kunai, kute, ku, sa -> + i (utsukushiku -> utsukushii).
    const adj_sufs = [_][]const u8{
        "\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f", // katta
        "\xe3\x81\x8f\xe3\x81\xaa\xe3\x81\x84", // kunai
        "\xe3\x81\x8f\xe3\x81\xa6", // kute
        "\xe3\x81\x8f", // ku
        "\xe3\x81\x95", // sa
    };
    for (adj_sufs) |suf| {
        if (norm.len > suf.len and std.mem.endsWith(u8, norm, suf)) {
            if (tryCandidate(ctx, exact_fn, norm[0 .. norm.len - suf.len], kana_i, &buf)) |hit| return hit;
        }
    }

    // Plain past/te-form euphonic stems (onbin) & ichidan te/ta.
    const onbin_rules = [_]struct { suf: []const u8, tails: []const []const u8 }{
        .{ .suf = "\xe3\x81\xa3\xe3\x81\x9f", .tails = &.{ "\xe3\x81\x86", "\xe3\x81\xa4", kana_ru } }, // tta
        .{ .suf = "\xe3\x81\xa3\xe3\x81\xa6", .tails = &.{ "\xe3\x81\x86", "\xe3\x81\xa4", kana_ru } }, // tte
        .{ .suf = "\xe3\x82\x93\xe3\x81\xa0", .tails = &.{ "\xe3\x82\x80", "\xe3\x81\xb6", "\xe3\x81\xac" } }, // nda
        .{ .suf = "\xe3\x82\x93\xe3\x81\xa7", .tails = &.{ "\xe3\x82\x80", "\xe3\x81\xb6", "\xe3\x81\xac" } }, // nde
        .{ .suf = "\xe3\x81\x84\xe3\x81\x9f", .tails = &.{"\xe3\x81\x8f"} }, // ita -> ku
        .{ .suf = "\xe3\x81\x84\xe3\x81\xa6", .tails = &.{"\xe3\x81\x8f"} }, // ite -> ku
        .{ .suf = "\xe3\x81\x84\xe3\x81\xa0", .tails = &.{"\xe3\x81\x90"} }, // ida -> gu
        .{ .suf = "\xe3\x81\x84\xe3\x81\xa7", .tails = &.{"\xe3\x81\x90"} }, // ide -> gu
        .{ .suf = "\xe3\x81\x97\xe3\x81\x9f", .tails = &.{ "\xe3\x81\x99", "" } }, // shita
        .{ .suf = "\xe3\x81\x97\xe3\x81\xa6", .tails = &.{ "\xe3\x81\x99", "" } }, // shite
        .{ .suf = "\xe3\x81\xa6", .tails = &.{kana_ru} }, // te (ichidan)
        .{ .suf = "\xe3\x81\x9f", .tails = &.{kana_ru} }, // ta (ichidan)
    };
    for (onbin_rules) |rule| {
        if (norm.len > rule.suf.len and std.mem.endsWith(u8, norm, rule.suf)) {
            const stem = norm[0 .. norm.len - rule.suf.len];
            for (rule.tails) |t| {
                if (t.len == 0) {
                    if (exact_fn(ctx, stem)) |hit| return markStemmedEntry(hit);
                } else if (tryCandidate(ctx, exact_fn, stem, t, &buf)) |hit| {
                    return hit;
                }
            }
        }
    }
    return null;
}
