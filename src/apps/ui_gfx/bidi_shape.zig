//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding Unicode BiDi (UAX #9 with paired brackets, explicit
//! isolates LRI/RLI/FSI/PDI, and CJK Ext B+ classification), Arabic contextual
//! shaping (`isol`/`init`/`medi`/`fina` + Lam-Alef ligatures), combining-mark
//! zero-advance classification, East Asian Width metrics, and UAX #14 / JIS X
//! 4051 Kinsoku line-break detection (`RA8FW-2551`).

const std = @import("std");

pub const max_line_codepoints: usize = 192;
const max_isolate_depth: usize = 16;
const max_bracket_stack: usize = 32;

pub const BaseDir = enum(u8) {
    auto,
    ltr,
    rtl,
};

pub const EastAsianWidth = enum(u8) {
    zero,
    narrow,
    wide,
};

pub const BidiClass = enum(u8) {
    L,
    R,
    AL,
    EN,
    ES,
    ET,
    AN,
    CS,
    NSM,
    BN,
    B,
    S,
    WS,
    ON,
    LRI,
    RLI,
    FSI,
    PDI,
};

pub fn isCombiningMark(cp: u21) bool {
    return (cp >= 0x0300 and cp <= 0x036F) or // Combining Diacritical Marks
        (cp >= 0x0483 and cp <= 0x0489) or // Cyrillic combining
        (cp >= 0x0591 and cp <= 0x05BD) or cp == 0x05BF or cp == 0x05C1 or cp == 0x05C2 or cp == 0x05C4 or cp == 0x05C7 or // Hebrew points
        (cp >= 0x0610 and cp <= 0x061A) or (cp >= 0x064B and cp <= 0x065F) or cp == 0x0670 or (cp >= 0x06D6 and cp <= 0x06ED) or // Arabic tashkil
        cp == 0x0E31 or (cp >= 0x0E34 and cp <= 0x0E3A) or (cp >= 0x0E47 and cp <= 0x0E4E) or // Thai combining
        (cp >= 0x1AB0 and cp <= 0x1AFF) or
        (cp >= 0x1DC0 and cp <= 0x1DFF) or
        (cp >= 0x20D0 and cp <= 0x20FF) or
        (cp >= 0xFE20 and cp <= 0xFE2F);
}

pub fn isInvisibleFormat(cp: u21) bool {
    return switch (cp) {
        0x00AD, // soft hyphen
        0x200B, // ZWSP
        0x200C, // ZWNJ
        0x200D, // ZWJ
        0x200E, // LRM
        0x200F, // RLM
        0x202A...0x202E, // BiDi embeddings/overrides
        0x2066...0x2069, // BiDi isolates LRI/RLI/FSI/PDI
        0xFEFF, // BOM / ZWNBSP
        => true,
        else => false,
    };
}

pub fn eastAsianWidth(cp: u21) EastAsianWidth {
    if (isCombiningMark(cp) or isInvisibleFormat(cp)) return .zero;
    if ((cp >= 0x1100 and cp <= 0x115F) or
        cp == 0x2329 or cp == 0x232A or
        (cp >= 0x2E80 and cp <= 0x303E) or
        (cp >= 0x3040 and cp <= 0x33FF) or
        (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x4E00 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE10 and cp <= 0xFE19) or
        (cp >= 0xFE30 and cp <= 0xFE6F) or
        (cp >= 0xFF01 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6) or
        (cp >= 0x1F300 and cp <= 0x1FAFF) or
        (cp >= 0x20000 and cp <= 0x323AF))
    {
        return .wide;
    }
    return .narrow;
}

/// UAX #9 BiDi character class including explicit isolates and CJK Ext B+ (`0x20000..0x323AF` -> `.L`).
pub fn bidiClass(cp: u21) BidiClass {
    if (cp == 0x2066) return .LRI;
    if (cp == 0x2067) return .RLI;
    if (cp == 0x2068) return .FSI;
    if (cp == 0x2069) return .PDI;
    if (cp == 0x200E) return .L;
    if (cp == 0x200F) return .R;
    if (cp == '\n' or cp == '\r') return .B;
    if (cp == '\t') return .S;
    if (cp == ' ' or cp == 0x00A0 or cp == 0x3000) return .WS;
    if (isCombiningMark(cp)) return .NSM;
    if (isInvisibleFormat(cp)) return .BN;

    if (cp >= '0' and cp <= '9') return .EN;
    if (cp == '+' or cp == '-') return .ES;
    if (cp == '#' or cp == '$' or cp == '%' or cp == 0x00A3 or cp == 0x00A5 or cp == 0x20AC) return .ET;
    if (cp == ',' or cp == '.' or cp == ':' or cp == '/') return .CS;

    // Hebrew -> R
    if ((cp >= 0x0590 and cp <= 0x05FF) or (cp >= 0xFB1D and cp <= 0xFB4F)) return .R;
    // Arabic-Indic digits -> AN, Extended Arabic-Indic -> EN, Arabic letters -> AL
    if (cp >= 0x0660 and cp <= 0x0669) return .AN;
    if (cp >= 0x06F0 and cp <= 0x06F9) return .EN;
    if ((cp >= 0x0600 and cp <= 0x06FF) or
        (cp >= 0x0750 and cp <= 0x077F) or
        (cp >= 0x08A0 and cp <= 0x08FF) or
        (cp >= 0xFB50 and cp <= 0xFDFF) or
        (cp >= 0xFE70 and cp <= 0xFEFF))
    {
        return .AL;
    }

    // ASCII & Latin / Greek / Cyrillic / CJK BMP + Ext B..G -> Strong L
    if ((cp >= 'A' and cp <= 'Z') or (cp >= 'a' and cp <= 'z') or
        (cp >= 0x00C0 and cp <= 0x024F) or
        (cp >= 0x0370 and cp <= 0x052F) or
        (cp >= 0x0E00 and cp <= 0x0E7F) or
        (cp >= 0x1100 and cp <= 0x11FF) or
        (cp >= 0x1E00 and cp <= 0x1EFF) or
        (cp >= 0x3040 and cp <= 0x9FFF) or
        (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0x20000 and cp <= 0x323AF))
    {
        return .L;
    }
    return .ON;
}

pub fn mirrorBracket(cp: u21) u21 {
    return switch (cp) {
        '(' => ')',
        ')' => '(',
        '[' => ']',
        ']' => '[',
        '{' => '}',
        '}' => '{',
        '<' => '>',
        '>' => '<',
        0x00AB => 0x00BB,
        0x00BB => 0x00AB,
        0x2039 => 0x203A,
        0x203A => 0x2039,
        0x3008 => 0x3009,
        0x3009 => 0x3008,
        0x300A => 0x300B,
        0x300B => 0x300A,
        0x300C => 0x300D,
        0x300D => 0x300C,
        0x300E => 0x300F,
        0x300F => 0x300E,
        0x3010 => 0x3011,
        0x3011 => 0x3010,
        else => cp,
    };
}

fn isOpenBracket(cp: u21) bool {
    return switch (cp) {
        '(', '[', '{', '<', 0x00AB, 0x2039, 0x3008, 0x300A, 0x300C, 0x300E, 0x3010 => true,
        else => false,
    };
}

fn isCloseBracket(cp: u21) bool {
    return switch (cp) {
        ')', ']', '}', '>', 0x00BB, 0x203A, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011 => true,
        else => false,
    };
}

/// UAX #9 P2/P3 paragraph base direction detection (skipping explicit isolate spans).
pub fn detectParagraphRtl(cps: []const u21) bool {
    var iso_depth: usize = 0;
    for (cps) |cp| {
        const cls = bidiClass(cp);
        if (cls == .LRI or cls == .RLI or cls == .FSI) {
            iso_depth += 1;
            continue;
        }
        if (cls == .PDI) {
            if (iso_depth > 0) iso_depth -= 1;
            continue;
        }
        if (iso_depth > 0) continue;
        if (cls == .R or cls == .AL) return true;
        if (cls == .L) return false;
    }
    return false;
}

/// Returns `true` if `text` contains any Arabic, Hebrew, BiDi isolate/mark, or combining mark.
pub fn needsBidiOrShaping(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch {
            i += 1;
            continue;
        };
        i += n;
        if (isCombiningMark(cp)) return true;
        if ((cp >= 0x0590 and cp <= 0x08FF) or
            (cp >= 0x200E and cp <= 0x200F) or
            (cp >= 0x2066 and cp <= 0x2069) or
            (cp >= 0xFB1D and cp <= 0xFEFF))
        {
            return true;
        }
    }
    return false;
}

// --- Arabic contextual shaping (`isol` / `init` / `medi` / `fina` + Lam-Alef) ---

const JoinType = enum(u8) { non_joining, right_joining, dual_joining, join_causing, transparent };

const ArabicForms = struct {
    cp: u16,
    join: JoinType,
    isol: u16,
    fina: u16,
    init: u16, // 0 if right-joining only
    medi: u16, // 0 if right-joining only
};

const arabic_table = [_]ArabicForms{
    .{ .cp = 0x0621, .join = .non_joining, .isol = 0xFE80, .fina = 0xFE80, .init = 0, .medi = 0 }, // hamza
    .{ .cp = 0x0622, .join = .right_joining, .isol = 0xFE81, .fina = 0xFE82, .init = 0, .medi = 0 }, // alef madda
    .{ .cp = 0x0623, .join = .right_joining, .isol = 0xFE83, .fina = 0xFE84, .init = 0, .medi = 0 }, // alef hamza above
    .{ .cp = 0x0624, .join = .right_joining, .isol = 0xFE85, .fina = 0xFE86, .init = 0, .medi = 0 }, // waw hamza
    .{ .cp = 0x0625, .join = .right_joining, .isol = 0xFE87, .fina = 0xFE88, .init = 0, .medi = 0 }, // alef hamza below
    .{ .cp = 0x0626, .join = .dual_joining, .isol = 0xFE89, .fina = 0xFE8A, .init = 0xFE8B, .medi = 0xFE8C }, // yeh hamza
    .{ .cp = 0x0627, .join = .right_joining, .isol = 0xFE8D, .fina = 0xFE8E, .init = 0, .medi = 0 }, // alef
    .{ .cp = 0x0628, .join = .dual_joining, .isol = 0xFE8F, .fina = 0xFE90, .init = 0xFE91, .medi = 0xFE92 }, // beh
    .{ .cp = 0x0629, .join = .right_joining, .isol = 0xFE93, .fina = 0xFE94, .init = 0, .medi = 0 }, // teh marbuta
    .{ .cp = 0x062A, .join = .dual_joining, .isol = 0xFE95, .fina = 0xFE96, .init = 0xFE97, .medi = 0xFE98 }, // teh
    .{ .cp = 0x062B, .join = .dual_joining, .isol = 0xFE99, .fina = 0xFE9A, .init = 0xFE9B, .medi = 0xFE9C }, // theh
    .{ .cp = 0x062C, .join = .dual_joining, .isol = 0xFE9D, .fina = 0xFE9E, .init = 0xFE9F, .medi = 0xFEA0 }, // jeem
    .{ .cp = 0x062D, .join = .dual_joining, .isol = 0xFEA1, .fina = 0xFEA2, .init = 0xFEA3, .medi = 0xFEA4 }, // hah
    .{ .cp = 0x062E, .join = .dual_joining, .isol = 0xFEA5, .fina = 0xFEA6, .init = 0xFEA7, .medi = 0xFEA8 }, // khah
    .{ .cp = 0x062F, .join = .right_joining, .isol = 0xFEA9, .fina = 0xFEAA, .init = 0, .medi = 0 }, // dal
    .{ .cp = 0x0630, .join = .right_joining, .isol = 0xFEAB, .fina = 0xFEAC, .init = 0, .medi = 0 }, // thal
    .{ .cp = 0x0631, .join = .right_joining, .isol = 0xFEAD, .fina = 0xFEAE, .init = 0, .medi = 0 }, // reh
    .{ .cp = 0x0632, .join = .right_joining, .isol = 0xFEAF, .fina = 0xFEB0, .init = 0, .medi = 0 }, // zain
    .{ .cp = 0x0633, .join = .dual_joining, .isol = 0xFEB1, .fina = 0xFEB2, .init = 0xFEB3, .medi = 0xFEB4 }, // seen
    .{ .cp = 0x0634, .join = .dual_joining, .isol = 0xFEB5, .fina = 0xFEB6, .init = 0xFEB7, .medi = 0xFEB8 }, // sheen
    .{ .cp = 0x0635, .join = .dual_joining, .isol = 0xFEB9, .fina = 0xFEBA, .init = 0xFEBB, .medi = 0xFEBC }, // sad
    .{ .cp = 0x0636, .join = .dual_joining, .isol = 0xFEBD, .fina = 0xFEBE, .init = 0xFEBF, .medi = 0xFEC0 }, // dad
    .{ .cp = 0x0637, .join = .dual_joining, .isol = 0xFEC1, .fina = 0xFEC2, .init = 0xFEC3, .medi = 0xFEC4 }, // tah
    .{ .cp = 0x0638, .join = .dual_joining, .isol = 0xFEC5, .fina = 0xFEC6, .init = 0xFEC7, .medi = 0xFEC8 }, // zah
    .{ .cp = 0x0639, .join = .dual_joining, .isol = 0xFEC9, .fina = 0xFECA, .init = 0xFECB, .medi = 0xFECC }, // ain
    .{ .cp = 0x063A, .join = .dual_joining, .isol = 0xFECD, .fina = 0xFECE, .init = 0xFECF, .medi = 0xFED0 }, // ghain
    .{ .cp = 0x0641, .join = .dual_joining, .isol = 0xFED1, .fina = 0xFED2, .init = 0xFED3, .medi = 0xFED4 }, // feh
    .{ .cp = 0x0642, .join = .dual_joining, .isol = 0xFED5, .fina = 0xFED6, .init = 0xFED7, .medi = 0xFED8 }, // qaf
    .{ .cp = 0x0643, .join = .dual_joining, .isol = 0xFED9, .fina = 0xFEDA, .init = 0xFEDB, .medi = 0xFEDC }, // kaf
    .{ .cp = 0x0644, .join = .dual_joining, .isol = 0xFEDD, .fina = 0xFEDE, .init = 0xFEDF, .medi = 0xFEE0 }, // lam
    .{ .cp = 0x0645, .join = .dual_joining, .isol = 0xFEE1, .fina = 0xFEE2, .init = 0xFEE3, .medi = 0xFEE4 }, // meem
    .{ .cp = 0x0646, .join = .dual_joining, .isol = 0xFEE5, .fina = 0xFEE6, .init = 0xFEE7, .medi = 0xFEE8 }, // noon
    .{ .cp = 0x0647, .join = .dual_joining, .isol = 0xFEE9, .fina = 0xFEEA, .init = 0xFEEB, .medi = 0xFEEC }, // heh
    .{ .cp = 0x0648, .join = .right_joining, .isol = 0xFEED, .fina = 0xFEEE, .init = 0, .medi = 0 }, // waw
    .{ .cp = 0x0649, .join = .right_joining, .isol = 0xFEEF, .fina = 0xFEF0, .init = 0, .medi = 0 }, // alef maksura
    .{ .cp = 0x064A, .join = .dual_joining, .isol = 0xFEF1, .fina = 0xFEF2, .init = 0xFEF3, .medi = 0xFEF4 }, // yeh
    // Persian / Urdu common extensions
    .{ .cp = 0x067E, .join = .dual_joining, .isol = 0xFB56, .fina = 0xFB57, .init = 0xFB58, .medi = 0xFB59 }, // peh
    .{ .cp = 0x0686, .join = .dual_joining, .isol = 0xFB7A, .fina = 0xFB7B, .init = 0xFB7C, .medi = 0xFB7D }, // tcheh
    .{ .cp = 0x0698, .join = .right_joining, .isol = 0xFB8A, .fina = 0xFB8B, .init = 0, .medi = 0 }, // jeh
    .{ .cp = 0x06A9, .join = .dual_joining, .isol = 0xFB8E, .fina = 0xFB8F, .init = 0xFB90, .medi = 0xFB91 }, // keheh
    .{ .cp = 0x06AF, .join = .dual_joining, .isol = 0xFB92, .fina = 0xFB93, .init = 0xFB94, .medi = 0xFB95 }, // gaf
    .{ .cp = 0x06CC, .join = .dual_joining, .isol = 0xFBFC, .fina = 0xFBFD, .init = 0xFBFE, .medi = 0xFBFF }, // farsi yeh
};

fn findArabicForms(cp: u21) ?ArabicForms {
    if (cp < 0x0621 or cp > 0x06CC) return null;
    for (arabic_table) |row| {
        if (row.cp == cp) return row;
    }
    return null;
}

fn arabicJoinType(cp: u21) JoinType {
    if (cp == 0x0640 or cp == 0x200D) return .join_causing; // tatweel or ZWJ
    if (isCombiningMark(cp)) return .transparent;
    if (findArabicForms(cp)) |f| return f.join;
    return .non_joining;
}

fn joinsLeft(jt: JoinType) bool {
    return jt == .dual_joining or jt == .join_causing;
}

fn joinsRight(jt: JoinType) bool {
    return jt == .dual_joining or jt == .right_joining or jt == .join_causing;
}

fn prevJoinType(cps: []const u21, idx: usize) JoinType {
    var j = idx;
    while (j > 0) {
        j -= 1;
        const jt = arabicJoinType(cps[j]);
        if (jt != .transparent) return jt;
    }
    return .non_joining;
}

fn nextJoinType(cps: []const u21, idx: usize) JoinType {
    var j = idx + 1;
    while (j < cps.len) : (j += 1) {
        const jt = arabicJoinType(cps[j]);
        if (jt != .transparent) return jt;
    }
    return .non_joining;
}

/// Applies Arabic contextual shaping (`isol`/`init`/`medi`/`fina`) and mandatory
/// Lam-Alef ligatures in logical order, ignoring transparent combining marks.
pub fn shapeArabic(logical_cps: []const u21, out: []u21) usize {
    var out_n: usize = 0;
    var i: usize = 0;
    while (i < logical_cps.len and out_n < out.len) {
        const cp = logical_cps[i];
        // Check mandatory Lam + Alef ligature (skipping transparent marks only when immediately adjacent).
        if (cp == 0x0644 and i + 1 < logical_cps.len) {
            const nxt = logical_cps[i + 1];
            const lig_isol: ?u21 = switch (nxt) {
                0x0622 => 0xFEF5,
                0x0623 => 0xFEF7,
                0x0625 => 0xFEF9,
                0x0627 => 0xFEFB,
                else => null,
            };
            if (lig_isol) |iso| {
                const prev_joins = joinsLeft(prevJoinType(logical_cps, i));
                out[out_n] = if (prev_joins) iso + 1 else iso;
                out_n += 1;
                i += 2;
                continue;
            }
        }
        if (findArabicForms(cp)) |f| {
            const prev_j = joinsLeft(prevJoinType(logical_cps, i));
            const next_j = joinsRight(nextJoinType(logical_cps, i));
            out[out_n] = if (f.join == .dual_joining) blk: {
                if (prev_j and next_j) break :blk f.medi;
                if (prev_j) break :blk f.fina;
                if (next_j) break :blk f.init;
                break :blk f.isol;
            } else if (f.join == .right_joining) blk: {
                break :blk if (prev_j) f.fina else f.isol;
            } else f.isol;
            out_n += 1;
            i += 1;
            continue;
        }
        out[out_n] = cp;
        out_n += 1;
        i += 1;
    }
    return out_n;
}

/// Resolves UAX #9 BiDi levels (with explicit isolates LRI/RLI/FSI/PDI and paired
/// brackets L4 mirroring) and writes visually ordered codepoints into `out_visual`.
/// Preserves combining marks directly after their base glyph in visual order.
pub fn resolveAndReorderLine(logical_cps: []const u21, base_dir: BaseDir, out_visual: []u21) usize {
    const n = @min(logical_cps.len, @min(out_visual.len, max_line_codepoints));
    if (n == 0) return 0;

    const para_rtl = switch (base_dir) {
        .ltr => false,
        .rtl => true,
        .auto => detectParagraphRtl(logical_cps[0..n]),
    };
    const base_level: u8 = if (para_rtl) 1 else 0;

    var types: [max_line_codepoints]BidiClass = undefined;
    var levels: [max_line_codepoints]u8 = undefined;

    // Explicit isolate stack (LRI / RLI / FSI / PDI).
    var iso_levels: [max_isolate_depth]u8 = @splat(base_level);
    var iso_top: usize = 0;
    var cur_level: u8 = base_level;

    for (0..n) |i| {
        const cls = bidiClass(logical_cps[i]);
        types[i] = cls;
        levels[i] = cur_level;
        if (cls == .LRI or cls == .RLI or cls == .FSI) {
            if (iso_top + 1 < max_isolate_depth) {
                iso_levels[iso_top] = cur_level;
                iso_top += 1;
                const want_rtl = switch (cls) {
                    .RLI => true,
                    .LRI => false,
                    .FSI => detectParagraphRtl(logical_cps[i + 1 .. n]),
                    else => false,
                };
                cur_level = if (want_rtl)
                    ((cur_level + 1) | 1)
                else
                    ((cur_level + 2) & ~@as(u8, 1));
            }
        } else if (cls == .PDI) {
            if (iso_top > 0) {
                iso_top -= 1;
                cur_level = iso_levels[iso_top];
            }
            levels[i] = cur_level;
        }
    }

    // W1: NSM adopts preceding type (or ON after isolate).
    var prev_t: BidiClass = if (para_rtl) .R else .L;
    for (0..n) |i| {
        if (types[i] == .NSM) {
            types[i] = if (prev_t == .LRI or prev_t == .RLI or prev_t == .FSI or prev_t == .PDI) .ON else prev_t;
        } else {
            prev_t = types[i];
        }
    }

    // W2 & W3: EN after AL -> AN; AL -> R.
    var last_strong: BidiClass = if (para_rtl) .R else .L;
    for (0..n) |i| {
        switch (types[i]) {
            .L, .R, .AL => last_strong = types[i],
            .EN => if (last_strong == .AL) {
                types[i] = .AN;
            },
            else => {},
        }
    }
    for (0..n) |i| {
        if (types[i] == .AL) types[i] = .R;
    }

    // W4-W7: separators and weak types.
    for (0..n) |i| {
        if (types[i] == .ES and i > 0 and i + 1 < n and types[i - 1] == .EN and types[i + 1] == .EN) {
            types[i] = .EN;
        } else if (types[i] == .CS and i > 0 and i + 1 < n and
            ((types[i - 1] == .EN and types[i + 1] == .EN) or (types[i - 1] == .AN and types[i + 1] == .AN)))
        {
            types[i] = types[i - 1];
        } else if (types[i] == .ET) {
            const adj_en = (i > 0 and types[i - 1] == .EN) or (i + 1 < n and types[i + 1] == .EN);
            types[i] = if (adj_en) .EN else .ON;
        } else if (types[i] == .ES or types[i] == .CS) {
            types[i] = .ON;
        }
    }
    var last_s7: BidiClass = if (para_rtl) .R else .L;
    for (0..n) |i| {
        if (types[i] == .L or types[i] == .R) last_s7 = types[i] else if (types[i] == .EN and last_s7 == .L) types[i] = .L;
    }

    // N0: Paired bracket resolution (UAX #9 BPA).
    var brk_idx: [max_bracket_stack]usize = undefined;
    var brk_cp: [max_bracket_stack]u21 = undefined;
    var brk_top: usize = 0;
    for (0..n) |i| {
        const cp = logical_cps[i];
        if (isOpenBracket(cp) and brk_top < max_bracket_stack) {
            brk_idx[brk_top] = i;
            brk_cp[brk_top] = mirrorBracket(cp);
            brk_top += 1;
        } else if (isCloseBracket(cp) and brk_top > 0) {
            var k = brk_top;
            while (k > 0) {
                k -= 1;
                if (brk_cp[k] == cp) {
                    const open_i = brk_idx[k];
                    const embed_dir: BidiClass = if ((levels[open_i] & 1) == 1) .R else .L;
                    var has_embed = false;
                    var has_opp = false;
                    for (open_i + 1..i) |m| {
                        const mt = if (types[m] == .EN or types[m] == .AN) BidiClass.R else types[m];
                        if (mt == embed_dir) has_embed = true else if (mt == .L or mt == .R) has_opp = true;
                    }
                    if (has_embed) {
                        types[open_i] = embed_dir;
                        types[i] = embed_dir;
                    } else if (has_opp) {
                        const opp: BidiClass = if (embed_dir == .R) .L else .R;
                        types[open_i] = opp;
                        types[i] = opp;
                    }
                    brk_top = k;
                    break;
                }
            }
        }
    }

    // N1 & N2: Neutrals & isolates.
    for (0..n) |i| {
        if (types[i] == .ON or types[i] == .WS or types[i] == .BN or
            types[i] == .LRI or types[i] == .RLI or types[i] == .FSI or types[i] == .PDI)
        {
            const emb: BidiClass = if ((levels[i] & 1) == 1) .R else .L;
            var left_dir: BidiClass = emb;
            var l = i;
            while (l > 0) {
                l -= 1;
                if (levels[l] != levels[i]) break;
                if (types[l] == .L) {
                    left_dir = .L;
                    break;
                }
                if (types[l] == .R or types[l] == .EN or types[l] == .AN) {
                    left_dir = .R;
                    break;
                }
            }
            var right_dir: BidiClass = emb;
            var r = i + 1;
            while (r < n) : (r += 1) {
                if (levels[r] != levels[i]) break;
                if (types[r] == .L) {
                    right_dir = .L;
                    break;
                }
                if (types[r] == .R or types[r] == .EN or types[r] == .AN) {
                    right_dir = .R;
                    break;
                }
            }
            types[i] = if (left_dir == right_dir) left_dir else emb;
        }
    }

    // I1 & I2: Implicit levels.
    var max_lvl: u8 = base_level;
    for (0..n) |i| {
        const even = (levels[i] & 1) == 0;
        if (even) {
            if (types[i] == .R) levels[i] += 1 else if (types[i] == .AN or types[i] == .EN) levels[i] += 2;
        } else {
            if (types[i] == .L or types[i] == .EN or types[i] == .AN) levels[i] += 1;
        }
        if (levels[i] > max_lvl) max_lvl = levels[i];
    }

    // Build visual array + L4 bracket mirroring on odd levels.
    for (0..n) |i| {
        const cp = logical_cps[i];
        out_visual[i] = if ((levels[i] & 1) == 1) mirrorBracket(cp) else cp;
    }

    // L2: Reverse contiguous runs at level >= lvl, from max_lvl down to 1.
    var vis_levels: [max_line_codepoints]u8 = undefined;
    @memcpy(vis_levels[0..n], levels[0..n]);
    var lvl: u8 = max_lvl;
    while (lvl >= 1) : (lvl -= 1) {
        var i: usize = 0;
        while (i < n) {
            if (vis_levels[i] >= lvl) {
                const start = i;
                while (i < n and vis_levels[i] >= lvl) : (i += 1) {}
                std.mem.reverse(u21, out_visual[start..i]);
                std.mem.reverse(u8, vis_levels[start..i]);
            } else {
                i += 1;
            }
        }
    }

    // Re-attach combining marks after their base character in RTL runs so zero-advance
    // overlay renders diacritics over the base glyph rather than before it.
    var j: usize = 0;
    while (j < n) {
        if ((vis_levels[j] & 1) == 1 and isCombiningMark(out_visual[j])) {
            const mark_start = j;
            while (j < n and isCombiningMark(out_visual[j])) : (j += 1) {}
            if (j < n) {
                const base_cp = out_visual[j];
                const mlen = j - mark_start;
                var k: usize = j;
                while (k > mark_start) : (k -= 1) out_visual[k] = out_visual[k - 1];
                out_visual[mark_start] = base_cp;
                std.mem.reverse(u21, out_visual[mark_start + 1 .. mark_start + 1 + mlen]);
                j += 1;
            }
        } else {
            j += 1;
        }
    }

    // Strip invisible BiDi isolate control characters from final visual output.
    var out_n: usize = 0;
    for (0..n) |i| {
        const cp = out_visual[i];
        if (cp >= 0x2066 and cp <= 0x2069) continue;
        if (cp == 0x200E or cp == 0x200F) continue;
        out_visual[out_n] = cp;
        out_n += 1;
    }
    return out_n;
}

/// Full line shaping pipeline: UTF-8 decode -> Arabic contextual shaping -> BiDi UAX #9 reorder.
pub fn shapeAndReorderUtf8(text: []const u8, base_dir: BaseDir, out_visual: []u21) usize {
    var logical: [max_line_codepoints]u21 = undefined;
    var shaped: [max_line_codepoints]u21 = undefined;
    var count: usize = 0;
    var has_arabic = false;

    var i: usize = 0;
    while (i < text.len and count < max_line_codepoints) {
        const b = text[i];
        if (b == '\n') break;
        if (b < 0x80) {
            logical[count] = if (b >= 0x20 and b <= 0x7E) b else ' ';
            count += 1;
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            logical[count] = '?';
            count += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + seq_len]) catch '?';
        i += seq_len;
        const clean_cp: u21 = if (cp == 0x00A0) ' ' else cp;
        if (clean_cp >= 0x0600 and clean_cp <= 0x06FF) has_arabic = true;
        logical[count] = clean_cp;
        count += 1;
    }

    const src_slice = if (has_arabic) blk: {
        const sn = shapeArabic(logical[0..count], &shaped);
        break :blk shaped[0..sn];
    } else logical[0..count];

    return resolveAndReorderLine(src_slice, base_dir, out_visual);
}

// --- UAX #14 / JIS X 4051 Kinsoku line breaking ---

pub fn isGyotoKinsoku(cp: u21) bool {
    return switch (cp) {
        ')',
        ']',
        '}',
        '.',
        ',',
        '!',
        '?',
        ':',
        ';',
        0x2019,
        0x201D,
        0x3001,
        0x3002,
        0x3005,
        0x3009,
        0x300B,
        0x300D,
        0x300F,
        0x3011,
        0x3015,
        0x3017,
        0x3019,
        0x301B,
        0x301C,
        0x303B,
        0x3041,
        0x3043,
        0x3045,
        0x3047,
        0x3049,
        0x3063,
        0x3083,
        0x3085,
        0x3087,
        0x308E,
        0x3095,
        0x3096,
        0x309D,
        0x309E,
        0x30A1,
        0x30A3,
        0x30A5,
        0x30A7,
        0x30A9,
        0x30C3,
        0x30E3,
        0x30E5,
        0x30E7,
        0x30EE,
        0x30F5,
        0x30F6,
        0x30FB,
        0x30FC,
        0x30FD,
        0x30FE,
        0xFF01,
        0xFF09,
        0xFF0C,
        0xFF0E,
        0xFF1A,
        0xFF1B,
        0xFF1F,
        0xFF3D,
        0xFF5D,
        0xFF5E,
        => true,
        else => (cp >= 0x31F0 and cp <= 0x31FF),
    };
}

pub fn isGyomatsuKinsoku(cp: u21) bool {
    return switch (cp) {
        '(',
        '[',
        '{',
        0x2018,
        0x201C,
        0x3008,
        0x300A,
        0x300C,
        0x300E,
        0x3010,
        0x3014,
        0x3016,
        0x3018,
        0x301A,
        0xFF08,
        0xFF3B,
        0xFF5B,
        => true,
        else => false,
    };
}

pub fn isLineBreakOpportunity(prev_cp: u21, next_cp: u21) bool {
    // Never break before a combining mark or inside inseparable pairs.
    if (isCombiningMark(next_cp)) return false;
    if (prev_cp == next_cp and (prev_cp == 0x2026 or prev_cp == 0x2025 or prev_cp == 0x2014 or prev_cp == 0x2015)) {
        return false;
    }
    if (prev_cp == ' ' or prev_cp == '\t' or prev_cp == 0x200B or prev_cp == 0x3000) return true;
    if (isGyomatsuKinsoku(prev_cp) or isGyotoKinsoku(next_cp)) return false;
    if (prev_cp == '-' or prev_cp == 0x00AD or prev_cp == '/' or prev_cp == 0x2014 or prev_cp == 0x2013) return true;
    return eastAsianWidth(prev_cp) == .wide or eastAsianWidth(next_cp) == .wide;
}

test "bidi_shape handles UAX #9 brackets, isolates, CJK Ext B+, Arabic shaping, and kinsoku" {
    // CJK Ext B+ classified as strong LTR (not neutral/RTL) and wide East Asian Width.
    try std.testing.expectEqual(BidiClass.L, bidiClass(0x20000));
    try std.testing.expectEqual(EastAsianWidth.wide, eastAsianWidth(0x20000));

    // Arabic contextual shaping: "salam" (seen 0633 + lam 0644 + alef 0627 + meem 0645) -> Lam-Alef ligature!
    const salam = [_]u21{ 0x0633, 0x0644, 0x0627, 0x0645 };
    var shaped: [8]u21 = undefined;
    const sn = shapeArabic(&salam, &shaped);
    try std.testing.expectEqual(@as(usize, 3), sn);
    try std.testing.expectEqual(@as(u21, 0xFEB3), shaped[0]); // seen initial
    try std.testing.expectEqual(@as(u21, 0xFEFC), shaped[1]); // lam-alef final (joined after seen)
    try std.testing.expectEqual(@as(u21, 0xFEE1), shaped[2]); // meem isolated (after right-joining alef)

    // BiDi reorder reverses RTL Arabic visual order & mirrors paired brackets!
    const rtl_brackets = [_]u21{ 0x0628, ' ', '(', 0x062A, ')' };
    var vis: [16]u21 = undefined;
    const vn = resolveAndReorderLine(&rtl_brackets, .auto, &vis);
    try std.testing.expectEqual(@as(usize, 5), vn);
    try std.testing.expectEqual(@as(u21, '('), vis[0]); // mirrored closing ')' becomes visual '(' at left!
    try std.testing.expectEqual(@as(u21, 0x062A), vis[1]);
    try std.testing.expectEqual(@as(u21, ')'), vis[2]);
    try std.testing.expectEqual(@as(u21, 0x0628), vis[4]);

    // Explicit LRI isolate keeps embedded LTR label intact inside RTL paragraph.
    const iso_line = [_]u21{ 0x0628, ' ', 0x2066, 'A', 'B', 0x2069 };
    const in = resolveAndReorderLine(&iso_line, .rtl, &vis);
    try std.testing.expectEqual(@as(usize, 4), in);
    try std.testing.expectEqual(@as(u21, 'A'), vis[0]);
    try std.testing.expectEqual(@as(u21, 'B'), vis[1]);
    try std.testing.expectEqual(@as(u21, ' '), vis[2]);
    try std.testing.expectEqual(@as(u21, 0x0628), vis[3]);

    // UAX #14 / Kinsoku: break allowed between kanji, prohibited before period or after opening quote.
    try std.testing.expect(isLineBreakOpportunity(0x65E5, 0x672C));
    try std.testing.expect(!isLineBreakOpportunity(0x65E5, 0x3002));
    try std.testing.expect(!isLineBreakOpportunity(0x300C, 0x65E5));
    try std.testing.expect(!isLineBreakOpportunity(0x2026, 0x2026));
    try std.testing.expect(!isLineBreakOpportunity('e', 0x0301));
}
