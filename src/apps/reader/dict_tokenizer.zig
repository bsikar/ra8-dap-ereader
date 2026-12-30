//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap UTF-8 / CJK / Greek / STEM-aware dictionary tokenizer,
//! word normalizer, rich dictionary entry representation (reading + pitch +
//! 512 B definition), dictionary filename classifier, and compact STEM/Greek
//! fallback lexicon for `sd_dict.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const dict_popup = @import("dict_popup.zig");

pub const max_word_len: usize = dict_popup.max_word_len;
pub const max_reading_len: usize = 64;
pub const max_rich_def_len: usize = 512;

pub const TokenKind = enum(u8) {
    latin_word,
    cjk_span,
    stem_math,
    number_code,
};

pub const TokenSpan = struct {
    start: usize = 0,
    end: usize = 0,
    kind: TokenKind = .latin_word,

    pub fn slice(self: TokenSpan, line: []const u8) []const u8 {
        if (self.start >= self.end or self.end > line.len) return "";
        return line[self.start..self.end];
    }
};

pub const RichDictEntry = struct {
    headword_buf: [max_word_len]u8 = @splat(0),
    headword_len: u8 = 0,
    reading_buf: [max_reading_len]u8 = @splat(0),
    reading_len: u8 = 0,
    /// -1 = unknown, 0 = heiban (flat), 1..N = downstep mora index.
    pitch_accent: i8 = -1,
    pos: dict_popup.PartOfSpeech = .unknown,
    def_buf: [max_rich_def_len]u8 = @splat(0),
    def_len: u16 = 0,
    found: bool = false,
    was_stemmed: bool = false,

    pub fn headword(self: *const RichDictEntry) []const u8 {
        return self.headword_buf[0..self.headword_len];
    }

    pub fn reading(self: *const RichDictEntry) []const u8 {
        return self.reading_buf[0..self.reading_len];
    }

    pub fn definition(self: *const RichDictEntry) []const u8 {
        return self.def_buf[0..self.def_len];
    }

    pub fn fromSlices(
        word: []const u8,
        rd: []const u8,
        pitch: i8,
        pos: dict_popup.PartOfSpeech,
        def: []const u8,
        stemmed: bool,
    ) RichDictEntry {
        var e = RichDictEntry{
            .pitch_accent = pitch,
            .pos = pos,
            .found = true,
            .was_stemmed = stemmed,
        };
        e.headword_len = copyTruncU8(&e.headword_buf, word);
        e.reading_len = copyTruncU8(&e.reading_buf, rd);
        e.def_len = copyTruncU16(&e.def_buf, def);
        return e;
    }

    pub fn toDictEntry(self: *const RichDictEntry) dict_popup.DictEntry {
        if (!self.found) return .{ .found = false };
        return dict_popup.DictEntry.fromSlices(
            self.headword(),
            self.pos,
            self.definition(),
            self.was_stemmed,
        );
    }

    pub fn toFormattedDictEntry(self: *const RichDictEntry) dict_popup.DictEntry {
        if (!self.found) return .{ .found = false };
        if (self.reading_len == 0) return self.toDictEntry();
        var buf: [dict_popup.max_def_len]u8 = @splat(0);
        var pos_i: usize = 0;
        pos_i += appendTrunc(buf[pos_i..], "[");
        pos_i += appendTrunc(buf[pos_i..], self.reading());
        if (self.pitch_accent >= 0) {
            pos_i += appendTrunc(buf[pos_i..], " ");
            var pbuf: [8]u8 = undefined;
            const pstr = std.fmt.bufPrint(&pbuf, "p{d}", .{self.pitch_accent}) catch "";
            pos_i += appendTrunc(buf[pos_i..], pstr);
        }
        pos_i += appendTrunc(buf[pos_i..], "] ");
        pos_i += appendTrunc(buf[pos_i..], self.definition());
        return dict_popup.DictEntry.fromSlices(
            self.headword(),
            self.pos,
            buf[0..pos_i],
            self.was_stemmed,
        );
    }
};

pub const DictPackFormat = enum(u8) {
    rdic,
    stardict_idx,
    stardict_dict,
    stardict_ifo,
};

pub const DictPackInfo = struct {
    format: DictPackFormat,
    lang_buf: [8]u8 = @splat(0),
    lang_len: u8 = 0,

    pub fn lang(self: *const DictPackInfo) []const u8 {
        return self.lang_buf[0..self.lang_len];
    }
};

pub fn classifyDictFilename(filename: []const u8) ?DictPackInfo {
    const base = if (std.mem.lastIndexOfScalar(u8, filename, '/')) |slash|
        filename[slash + 1 ..]
    else
        filename;
    const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
    const stem = base[0..dot];
    const ext = base[dot + 1 ..];

    const fmt: DictPackFormat = if (eqlAsciiIgnoreCase(ext, "rdic"))
        .rdic
    else if (eqlAsciiIgnoreCase(ext, "idx"))
        .stardict_idx
    else if (eqlAsciiIgnoreCase(ext, "dict"))
        .stardict_dict
    else if (eqlAsciiIgnoreCase(ext, "ifo"))
        .stardict_ifo
    else
        return null;

    var info = DictPackInfo{ .format = fmt };
    const inferred = inferLangFromStem(stem);
    info.lang_len = copyTruncU8(&info.lang_buf, inferred);
    return info;
}

fn inferLangFromStem(stem: []const u8) []const u8 {
    var low_buf: [64]u8 = @splat(0);
    const n = @min(stem.len, low_buf.len);
    for (0..n) |i| low_buf[i] = std.ascii.toLower(stem[i]);
    const low = low_buf[0..n];

    if (std.mem.eql(u8, low, "ja") or std.mem.eql(u8, low, "jp") or
        std.mem.startsWith(u8, low, "ja_") or std.mem.startsWith(u8, low, "ja-") or
        std.mem.indexOf(u8, low, "jmdict") != null or std.mem.indexOf(u8, low, "edict") != null or
        std.mem.indexOf(u8, low, "japanese") != null) return "ja";
    if (std.mem.eql(u8, low, "ko") or std.mem.startsWith(u8, low, "ko_") or
        std.mem.startsWith(u8, low, "ko-") or std.mem.indexOf(u8, low, "korean") != null) return "ko";
    if (std.mem.eql(u8, low, "zh") or std.mem.startsWith(u8, low, "zh_") or
        std.mem.startsWith(u8, low, "zh-") or std.mem.indexOf(u8, low, "cedict") != null) return "zh";
    if (std.mem.eql(u8, low, "fr") or std.mem.startsWith(u8, low, "fr_")) return "fr";
    if (std.mem.eql(u8, low, "de") or std.mem.startsWith(u8, low, "de_")) return "de";
    if (std.mem.eql(u8, low, "es") or std.mem.startsWith(u8, low, "es_")) return "es";
    if (std.mem.eql(u8, low, "en") or std.mem.startsWith(u8, low, "en_") or
        std.mem.startsWith(u8, low, "en-") or std.mem.indexOf(u8, low, "wiktionary") != null or
        std.mem.indexOf(u8, low, "wordnet") != null) return "en";
    return "en";
}

pub fn isCjkOrKanaOrHangul(cp: u21) bool {
    return (cp >= 0x3040 and cp <= 0x30FF) or
        (cp >= 0x31F0 and cp <= 0x31FF) or
        (cp >= 0x3400 and cp <= 0x4DBF) or
        (cp >= 0x4E00 and cp <= 0x9FFF) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xAC00 and cp <= 0xD7AF) or
        (cp >= 0x1100 and cp <= 0x11FF) or
        (cp >= 0x3130 and cp <= 0x318F) or
        cp == 0x3005;
}

pub fn isGreekOrMathSymbol(cp: u21) bool {
    return (cp >= 0x0370 and cp <= 0x03FF) or
        (cp >= 0x2200 and cp <= 0x22FF) or
        cp == 0x00B5 or
        cp == 0x2126 or
        cp == 0x210F;
}

pub fn isLatinExtendedLetter(cp: u21) bool {
    return (cp >= 0x00C0 and cp <= 0x00D6) or
        (cp >= 0x00D8 and cp <= 0x00F6) or
        (cp >= 0x00F8 and cp <= 0x024F) or
        (cp >= 0x0400 and cp <= 0x04FF);
}

pub fn isSubOrSuperscriptDigit(cp: u21) bool {
    return (cp >= 0x2080 and cp <= 0x2089) or
        cp == 0x2070 or cp == 0x00B9 or cp == 0x00B2 or cp == 0x00B3 or
        (cp >= 0x2074 and cp <= 0x2079);
}

pub fn isUnicodeDelimiter(cp: u21) bool {
    if (cp < 0x80) {
        return !std.ascii.isAlphanumeric(@intCast(cp));
    }
    if (cp == 0x00A0 or cp == 0x00A1 or cp == 0x00AB or cp == 0x00B7 or cp == 0x00BB or cp == 0x00BF) return true;
    if (cp >= 0x2000 and cp <= 0x206F) return true;
    if (cp >= 0x3000 and cp <= 0x303F) return cp != 0x3005;
    if (cp == 0x30FB) return true;
    if (cp >= 0xFE10 and cp <= 0xFE4F) return true;
    if (cp >= 0xFF01 and cp <= 0xFF0F) return true;
    if (cp >= 0xFF1A and cp <= 0xFF20) return true;
    if (cp >= 0xFF3B and cp <= 0xFF40) return true;
    if (cp >= 0xFF5B and cp <= 0xFF65) return true;
    return false;
}

pub fn isWordCoreCodepoint(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    return isCjkOrKanaOrHangul(cp) or
        isGreekOrMathSymbol(cp) or
        isLatinExtendedLetter(cp) or
        isSubOrSuperscriptDigit(cp) or
        (cp >= 0xFF10 and cp <= 0xFF19) or
        (cp >= 0xFF21 and cp <= 0xFF3A) or
        (cp >= 0xFF41 and cp <= 0xFF5A);
}

pub fn foldCodepoint(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 0x20;
    if ((cp >= 0x00C0 and cp <= 0x00D6) or (cp >= 0x00D8 and cp <= 0x00DE)) return cp + 0x20;
    if ((cp >= 0x0391 and cp <= 0x03A1) or (cp >= 0x03A3 and cp <= 0x03A9)) return cp + 0x20;
    if (cp == 0x2126) return 0x03C9;
    if (cp == 0x00B5) return 0x03BC;
    if (cp >= 0x2080 and cp <= 0x2089) return '0' + (cp - 0x2080);
    if (cp == 0x2070) return '0';
    if (cp == 0x00B9) return '1';
    if (cp == 0x00B2) return '2';
    if (cp == 0x00B3) return '3';
    if (cp >= 0x2074 and cp <= 0x2079) return '0' + (cp - 0x2070);
    if (cp >= 0xFF10 and cp <= 0xFF19) return '0' + (cp - 0xFF10);
    if (cp >= 0xFF21 and cp <= 0xFF3A) return 'a' + (cp - 0xFF21);
    if (cp >= 0xFF41 and cp <= 0xFF5A) return 'a' + (cp - 0xFF41);
    return cp;
}

/// UTF-8 / CJK / Greek / STEM-aware word normalizer.
/// Trims leading/trailing ASCII & Unicode delimiters while preserving digits,
/// internal hyphens/dots (`802.11ax`, `well-known`, `CO2`, `C++`), Greek
/// symbols, Latin accents, and CJK/kana/Hangul; folds uppercase Latin/Greek
/// and subscript/superscript digits into canonical lowercase UTF-8.
pub fn normalizeWord(raw: []const u8, out: []u8) []const u8 {
    if (raw.len == 0 or out.len == 0) return out[0..0];

    var s: usize = 0;
    while (s < raw.len) {
        const dec = decodeNextCp(raw, s);
        if (isWordCoreCodepoint(dec.cp)) break;
        s += dec.len;
    }
    if (s >= raw.len) return out[0..0];

    var e: usize = raw.len;
    while (e > s) {
        const prev = decodePrevCp(raw[0..e]);
        if (isWordCoreCodepoint(prev.cp)) break;
        if ((prev.cp == '+' or prev.cp == '#') and prev.start > s) {
            const before = decodePrevCp(raw[0..prev.start]);
            if (isWordCoreCodepoint(before.cp) or before.cp == '+') break;
        }
        e = prev.start;
    }
    if (s >= e) return out[0..0];

    var out_len: usize = 0;
    var i: usize = s;
    while (i < e) {
        const dec = decodeNextCp(raw, i);
        i += dec.len;
        const folded = foldCodepoint(dec.cp);
        var enc: [4]u8 = undefined;
        const elen = std.unicode.utf8Encode(folded, &enc) catch continue;
        if (out_len + elen > out.len) break;
        @memcpy(out[out_len .. out_len + elen], enc[0..elen]);
        out_len += elen;
    }
    return out[0..out_len];
}

pub fn containsCjkOrKana(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const dec = decodeNextCp(s, i);
        if (isCjkOrKanaOrHangul(dec.cp)) return true;
        i += dec.len;
    }
    return false;
}

/// Extracts the lookup-able token at `byte_offset` in a UTF-8 prose line.
/// - For CJK/Japanese/Hangul characters: returns a Yomitan-style forward scan
///   span starting at the tapped character (up to `max_word_len` bytes, stopping
///   at punctuation/whitespace) ready for longest-prefix dictionary lookup.
/// - For Latin/European/STEM/Greek text: expands left and right across letters,
///   digits, Greek, accents, and internal hyphens/dots/apostrophes/plus (`802.11ax`,
///   `well-known`, `CO2`, `C++`, `alpha/Omega`).
pub fn extractTokenAtOffset(line: []const u8, byte_offset: usize) ?TokenSpan {
    if (line.len == 0) return null;
    var pos: usize = @min(byte_offset, line.len - 1);
    while (pos > 0 and (line[pos] & 0xC0) == 0x80) : (pos -= 1) {}

    var dec = decodeNextCp(line, pos);
    if (!isWordCoreCodepoint(dec.cp) and pos > 0) {
        const prev = decodePrevCp(line[0..pos]);
        if (isWordCoreCodepoint(prev.cp)) {
            pos = prev.start;
            dec = .{ .cp = prev.cp, .len = prev.len };
        } else {
            return null;
        }
    }
    if (!isWordCoreCodepoint(dec.cp)) return null;

    if (isCjkOrKanaOrHangul(dec.cp)) {
        var end: usize = pos + dec.len;
        while (end < line.len) {
            const nxt = decodeNextCp(line, end);
            if (!isCjkOrKanaOrHangul(nxt.cp)) break;
            if (end + nxt.len - pos > max_word_len) break;
            end += nxt.len;
        }
        return .{ .start = pos, .end = end, .kind = .cjk_span };
    }

    var start: usize = pos;
    while (start > 0) {
        const prev = decodePrevCp(line[0..start]);
        if (isLatinStemCore(prev.cp)) {
            start = prev.start;
        } else if (isInternalConnector(prev.cp) and prev.start > 0) {
            const before = decodePrevCp(line[0..prev.start]);
            if (isLatinStemCore(before.cp)) {
                start = prev.start;
            } else break;
        } else break;
    }

    var end: usize = pos + dec.len;
    while (end < line.len) {
        const nxt = decodeNextCp(line, end);
        if (isLatinStemCore(nxt.cp)) {
            end += nxt.len;
        } else if (nxt.cp == '+' or nxt.cp == '#') {
            end += nxt.len;
        } else if (isInternalConnector(nxt.cp) and end + nxt.len < line.len) {
            const after = decodeNextCp(line, end + nxt.len);
            if (isLatinStemCore(after.cp)) {
                end += nxt.len;
            } else break;
        } else break;
    }

    if (end <= start) return null;
    return .{
        .start = start,
        .end = end,
        .kind = classifyLatinStemSpan(line[start..end]),
    };
}

/// Tokenizes a mixed Latin/STEM/CJK prose line into lookup-able spans.
pub fn tokenizeLine(line: []const u8, out: []TokenSpan) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < line.len and count < out.len) {
        const dec = decodeNextCp(line, i);
        if (!isWordCoreCodepoint(dec.cp)) {
            i += dec.len;
            continue;
        }
        if (extractTokenAtOffset(line, i)) |span| {
            out[count] = span;
            count += 1;
            i = if (span.end > i) span.end else i + dec.len;
        } else {
            i += dec.len;
        }
    }
    return count;
}

const StemFallbackItem = struct {
    key: []const u8,
    reading: []const u8,
    pos: dict_popup.PartOfSpeech,
    def: []const u8,
};

// Strictly sorted by UTF-8 byte order for O(log N) binary search.
const stem_fallback_table = [_]StemFallbackItem{
    .{ .key = "802.11ax", .reading = "Wi-Fi 6", .pos = .noun, .def = "IEEE 802.11ax high-efficiency wireless LAN standard (Wi-Fi 6)." },
    .{ .key = "atp", .reading = "adenosine triphosphate", .pos = .noun, .def = "Primary energy-carrying nucleotide molecule in living cells." },
    .{ .key = "c++", .reading = "C plus plus", .pos = .noun, .def = "General-purpose compiled systems programming language." },
    .{ .key = "co2", .reading = "carbon dioxide", .pos = .noun, .def = "Colorless greenhouse gas composed of one carbon and two oxygen atoms." },
    .{ .key = "db", .reading = "decibel", .pos = .noun, .def = "Logarithmic unit expressing the ratio of two power or field quantities." },
    .{ .key = "dna", .reading = "deoxyribonucleic acid", .pos = .noun, .def = "Double-helix polymer carrying genetic instructions in organisms." },
    .{ .key = "ghz", .reading = "gigahertz", .pos = .noun, .def = "Unit of frequency equal to one billion cycles per second." },
    .{ .key = "h2o", .reading = "water", .pos = .noun, .def = "Chemical formula for water: two hydrogen atoms bonded to one oxygen atom." },
    .{ .key = "hz", .reading = "hertz", .pos = .noun, .def = "SI derived unit of frequency equal to one cycle per second." },
    .{ .key = "khz", .reading = "kilohertz", .pos = .noun, .def = "Unit of frequency equal to one thousand cycles per second." },
    .{ .key = "mhz", .reading = "megahertz", .pos = .noun, .def = "Unit of frequency equal to one million cycles per second." },
    .{ .key = "mol", .reading = "mole", .pos = .noun, .def = "SI base unit of amount of substance (6.022e23 elementary entities)." },
    .{ .key = "n2", .reading = "dinitrogen", .pos = .noun, .def = "Diatomic nitrogen gas making up ~78% of Earth's atmosphere." },
    .{ .key = "o2", .reading = "dioxygen", .pos = .noun, .def = "Diatomic oxygen gas essential for aerobic cellular respiration." },
    .{ .key = "ohm", .reading = "omega", .pos = .noun, .def = "SI derived unit of electrical resistance (1 volt per ampere)." },
    .{ .key = "ph", .reading = "potential of hydrogen", .pos = .noun, .def = "Logarithmic scale measuring acidity or basicity of an aqueous solution." },
    .{ .key = "rna", .reading = "ribonucleic acid", .pos = .noun, .def = "Single-stranded nucleic acid essential for coding and regulating genes." },
    .{ .key = "\xce\xb1", .reading = "alpha", .pos = .noun, .def = "Greek letter alpha; denotes angles, fine-structure constant, or significance level." },
    .{ .key = "\xce\xb2", .reading = "beta", .pos = .noun, .def = "Greek letter beta; denotes beta particles, velocity ratio v/c, or regression coefficient." },
    .{ .key = "\xce\xb3", .reading = "gamma", .pos = .noun, .def = "Greek letter gamma; denotes Lorentz factor, photon, or surface tension." },
    .{ .key = "\xce\xb4", .reading = "delta", .pos = .noun, .def = "Greek letter delta; denotes finite change, difference, or Dirac delta." },
    .{ .key = "\xce\xb5", .reading = "epsilon", .pos = .noun, .def = "Greek letter epsilon; denotes small positive quantity, strain, or permittivity." },
    .{ .key = "\xce\xb8", .reading = "theta", .pos = .noun, .def = "Greek letter theta; denotes plane angle or potential temperature." },
    .{ .key = "\xce\xbb", .reading = "lambda", .pos = .noun, .def = "Greek letter lambda; denotes wavelength, eigenvalue, or decay constant." },
    .{ .key = "\xce\xbc", .reading = "mu", .pos = .noun, .def = "Greek letter mu; denotes micro (10^-6), mean, friction coefficient, or permeability." },
    .{ .key = "\xcf\x80", .reading = "pi", .pos = .noun, .def = "Mathematical constant pi (~3.14159), ratio of a circle's circumference to diameter." },
    .{ .key = "\xcf\x81", .reading = "rho", .pos = .noun, .def = "Greek letter rho; denotes mass density, resistivity, or correlation coefficient." },
    .{ .key = "\xcf\x83", .reading = "sigma", .pos = .noun, .def = "Greek letter sigma; denotes standard deviation, conductivity, or mechanical stress." },
    .{ .key = "\xcf\x84", .reading = "tau", .pos = .noun, .def = "Greek letter tau; denotes torque, time constant, or shear stress." },
    .{ .key = "\xcf\x86", .reading = "phi", .pos = .noun, .def = "Greek letter phi; denotes phase angle, magnetic flux, or golden ratio." },
    .{ .key = "\xcf\x88", .reading = "psi", .pos = .noun, .def = "Greek letter psi; denotes quantum wave function or water potential." },
    .{ .key = "\xcf\x89", .reading = "omega", .pos = .noun, .def = "Greek letter omega; denotes angular frequency (rad/s) or electrical resistance (ohm)." },
    .{ .key = "\xe2\x88\x9e", .reading = "infinity", .pos = .noun, .def = "Mathematical symbol denoting an unbounded quantity larger than any real number." },
};

/// Looks up a normalized STEM, chemistry, or Greek/math symbol in the compact fallback table.
pub fn lookupStemFallback(raw_word: []const u8) ?RichDictEntry {
    var norm_buf: [max_word_len]u8 = @splat(0);
    const norm = normalizeWord(raw_word, &norm_buf);
    if (norm.len == 0) return null;

    var lo: usize = 0;
    var hi: usize = stem_fallback_table.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, norm, stem_fallback_table[mid].key)) {
            .eq => {
                const it = stem_fallback_table[mid];
                return RichDictEntry.fromSlices(it.key, it.reading, -1, it.pos, it.def, false);
            },
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return null;
}

fn isLatinStemCore(cp: u21) bool {
    if (isCjkOrKanaOrHangul(cp)) return false;
    return isWordCoreCodepoint(cp);
}

fn isInternalConnector(cp: u21) bool {
    return cp == '-' or cp == '.' or cp == '\'' or cp == 0x2019 or cp == '/';
}

fn classifyLatinStemSpan(span: []const u8) TokenKind {
    var has_digit = false;
    var has_alpha = false;
    var has_sym = false;
    var i: usize = 0;
    while (i < span.len) {
        const dec = decodeNextCp(span, i);
        i += dec.len;
        if (dec.cp < 0x80) {
            const c: u8 = @intCast(dec.cp);
            if (std.ascii.isDigit(c)) {
                has_digit = true;
            } else if (std.ascii.isAlphabetic(c)) {
                has_alpha = true;
            } else if (c == '+' or c == '#' or c == '.') {
                has_sym = true;
            }
        } else if (isGreekOrMathSymbol(dec.cp) or isSubOrSuperscriptDigit(dec.cp)) {
            has_sym = true;
        } else {
            has_alpha = true;
        }
    }
    if (has_sym or (has_digit and has_alpha)) return .stem_math;
    if (has_digit and !has_alpha) return .number_code;
    return .latin_word;
}

const DecodedCp = struct {
    cp: u21,
    len: usize,
};

const PrevCp = struct {
    cp: u21,
    start: usize,
    len: usize,
};

pub fn decodeNextCp(s: []const u8, pos: usize) DecodedCp {
    if (pos >= s.len) return .{ .cp = 0, .len = 0 };
    const seq = std.unicode.utf8ByteSequenceLength(s[pos]) catch return .{ .cp = s[pos], .len = 1 };
    if (pos + seq > s.len) return .{ .cp = s[pos], .len = 1 };
    const cp = std.unicode.utf8Decode(s[pos .. pos + seq]) catch return .{ .cp = s[pos], .len = 1 };
    return .{ .cp = cp, .len = seq };
}

pub fn decodePrevCp(s: []const u8) PrevCp {
    if (s.len == 0) return .{ .cp = 0, .start = 0, .len = 0 };
    var p: usize = s.len - 1;
    while (p > 0 and (s[p] & 0xC0) == 0x80) : (p -= 1) {}
    const dec = decodeNextCp(s, p);
    return .{ .cp = dec.cp, .start = p, .len = s.len - p };
}

fn eqlAsciiIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn copyTruncU8(dst: []u8, src: []const u8) u8 {
    return ui_gfx.copyUtf8Trunc(dst, src);
}

fn copyTruncU16(dst: []u8, src: []const u8) u16 {
    const n = ui_gfx.utf8SafeLen(src[0..@min(src.len, dst.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

fn appendTrunc(dst: []u8, src: []const u8) usize {
    const n = ui_gfx.utf8SafeLen(src[0..@min(src.len, dst.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

test "dict_tokenizer preserves UTF-8, STEM, digits, hyphens, Greek, Latin accents, and CJK" {
    var buf: [max_word_len]u8 = @splat(0);

    try std.testing.expectEqualStrings("co2", normalizeWord("CO2", &buf));
    try std.testing.expectEqualStrings("co2", normalizeWord("CO\xe2\x82\x82,", &buf));
    try std.testing.expectEqualStrings("h2o", normalizeWord("(H\xe2\x82\x82O).", &buf));
    try std.testing.expectEqualStrings("802.11ax", normalizeWord("\"802.11ax\"", &buf));
    try std.testing.expectEqualStrings("well-known", normalizeWord("well-known!", &buf));
    try std.testing.expectEqualStrings("c++", normalizeWord("C++,", &buf));
    try std.testing.expectEqualStrings("\xcf\x89", normalizeWord("\xce\xa9", &buf));
    try std.testing.expectEqualStrings("\xcf\x89", normalizeWord("\xe2\x84\xa6", &buf));
    try std.testing.expectEqualStrings("\xce\xb1", normalizeWord("(\xce\xb1)", &buf));
    try std.testing.expectEqualStrings("\xc3\xa9tude", normalizeWord("\xc3\x89tude.", &buf));
    try std.testing.expectEqualStrings(
        "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e",
        normalizeWord("\xe3\x80\x8c\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e\xe3\x80\x8d", &buf),
    );
}

test "dict_tokenizer extractTokenAtOffset handles STEM, mixed Latin/CJK, and Yomitan forward scan" {
    const line = "Wi-Fi 802.11ax uses CO2 & \xce\xa9; \xe9\x9b\xbb\xe5\xad\x90\xe6\x9b\xb8\xe7\xb1\x8d\xe3\x82\x92\xe8\xaa\xad\xe3\x82\x80";

    const t_wifi = extractTokenAtOffset(line, 1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Wi-Fi", t_wifi.slice(line));

    const t_802 = extractTokenAtOffset(line, 9) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("802.11ax", t_802.slice(line));
    try std.testing.expectEqual(TokenKind.stem_math, t_802.kind);

    const t_co2 = extractTokenAtOffset(line, 21) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("CO2", t_co2.slice(line));
    try std.testing.expectEqual(TokenKind.stem_math, t_co2.kind);

    const cjk_start = std.mem.indexOf(u8, line, "\xe6\x9b\xb8") orelse return error.TestUnexpectedResult;
    const t_cjk = extractTokenAtOffset(line, cjk_start) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(TokenKind.cjk_span, t_cjk.kind);
    try std.testing.expect(std.mem.startsWith(u8, t_cjk.slice(line), "\xe6\x9b\xb8\xe7\xb1\x8d\xe3\x82\x92\xe8\xaa\xad\xe3\x82\x80"));

    const fb_co2 = lookupStemFallback("CO\xe2\x82\x82") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("carbon dioxide", fb_co2.reading());
    const fb_omega = lookupStemFallback("\xce\xa9") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("omega", fb_omega.reading());

    const ja_info = classifyDictFilename("/DICTS/jmdict_ja.rdic") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(DictPackFormat.rdic, ja_info.format);
    try std.testing.expectEqualStrings("ja", ja_info.lang());
    const sd_info = classifyDictFilename("/DICTS/en_wiktionary.idx") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(DictPackFormat.stardict_idx, sd_info.format);
    try std.testing.expectEqualStrings("en", sd_info.lang());
}
