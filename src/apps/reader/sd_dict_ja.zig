//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap Yomitan-style multi-step DFS Japanese deinflector (`RA8FW-2434`)
//! and UTF-8 boundary helpers for `sd_dict.zig`.
//!
//! Covers depth `<= 4` chained suffixes with word-class bitmasks
//! (`v1`, `v5`, `vk`, `vs`, `adj-i`, `iru`, `te`, `masu`), explicitly handling
//! irregular `iku`/`kuru`/`suru`, plain negative, passive/potential, causative,
//! volitional, conditional, desiderative, colloquial contractions (`teru`,
//! `chau`, `nakya`), and deeply chained forms such as `tabesaserarenakatta`.

const std = @import("std");
const dict_popup = @import("dict_popup.zig");

pub const max_word_len: usize = dict_popup.max_word_len;
pub const max_deinflect_depth: usize = 4;

/// Yomitan-style word-class bitmask flags.
pub const CLASS_V1: u16 = 1 << 0; // ichidan verb (-ru)
pub const CLASS_V5: u16 = 1 << 1; // godan verb (-u/-ku/-gu/-su/-tsu/-nu/-bu/-mu/-ru)
pub const CLASS_VK: u16 = 1 << 2; // kuru irregular
pub const CLASS_VS: u16 = 1 << 3; // suru irregular & verbal noun + suru
pub const CLASS_ADJ_I: u16 = 1 << 4; // i-adjective
pub const CLASS_IRU: u16 = 1 << 5; // progressive auxiliary (-iru)
pub const CLASS_TE: u16 = 1 << 6; // te/de conjunctive stem
pub const CLASS_MASU: u16 = 1 << 7; // continuative / masu stem
pub const CLASS_ANY: u16 = 0xFFFF;

pub const DeinflectRule = struct {
    kana_in: []const u8,
    kana_out: []const u8,
    /// Required mask on the current candidate (`0` = surface form / any).
    rules_in: u16,
    /// Output word-class mask after rewriting `kana_in` -> `kana_out`.
    rules_out: u16,
};

pub const DeinflectCandidate = struct {
    buf: [max_word_len]u8 = @splat(0),
    len: u8 = 0,
    rules: u16 = 0,
    depth: u8 = 0,

    pub fn text(self: *const DeinflectCandidate) []const u8 {
        return self.buf[0..self.len];
    }
};

// Compact ~120-rule Yomitan-style Japanese deinflection table (100% 7-bit ASCII hex escapes).
const deinflect_rules = [_]DeinflectRule{
    // --- 1. Polite forms (-masu / -mashita / -masen / -mashou / -mashite) ---
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x93\xe3\x81\xa7\xe3\x81\x97\xe3\x81\x9f", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // masendeshita
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x97\xe3\x81\x9f", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // mashita
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x93", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // masen
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x97\xe3\x82\x87\xe3\x81\x86", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // mashou
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x97\xe3\x81\xa6", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // mashite
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x99", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // masu
    // Desiderative (-tai) maps to masu stem (and acts as adj-i so takatta/takunai chain!).
    .{ .kana_in = "\xe3\x81\x9f\xe3\x81\x84", .kana_out = "", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_MASU }, // tai
    .{ .kana_in = "\xe3\x81\x99\xe3\x81\x8e\xe3\x82\x8b", .kana_out = "", .rules_in = CLASS_V1, .rules_out = CLASS_MASU | CLASS_ADJ_I }, // sugiru
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x8c\xe3\x82\x89", .kana_out = "", .rules_in = 0, .rules_out = CLASS_MASU }, // nagara
    // Continuative (masu stem) -> dictionary verb forms (v1, v5, vk, vs)
    .{ .kana_in = "", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_MASU, .rules_out = CLASS_V1 }, // +ru (v1)
    .{ .kana_in = "\xe3\x81\x84", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // i -> u
    .{ .kana_in = "\xe3\x81\x8d", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // ki -> ku
    .{ .kana_in = "\xe3\x81\x8e", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // gi -> gu
    .{ .kana_in = "\xe3\x81\x97", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // shi -> su
    .{ .kana_in = "\xe3\x81\xa1", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // chi -> tsu
    .{ .kana_in = "\xe3\x81\xab", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // ni -> nu
    .{ .kana_in = "\xe3\x81\xb3", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // bi -> bu
    .{ .kana_in = "\xe3\x81\xbf", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // mi -> mu
    .{ .kana_in = "\xe3\x82\x8a", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_MASU, .rules_out = CLASS_V5 }, // ri -> ru
    .{ .kana_in = "\xe3\x81\x8d", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = CLASS_MASU, .rules_out = CLASS_VK }, // ki -> kuru
    .{ .kana_in = "\xe6\x9d\xa5", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = CLASS_MASU, .rules_out = CLASS_VK }, // ki(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe3\x81\x97", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = CLASS_MASU, .rules_out = CLASS_VS }, // shi -> suru
    .{ .kana_in = "\xe3\x81\x97", .kana_out = "", .rules_in = CLASS_MASU, .rules_out = CLASS_VS }, // noun+shi -> noun

    // --- 2. i-adjective & auxiliary -nai/-tai inflections ---
    .{ .kana_in = "\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f", .kana_out = "\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // katta -> i
    .{ .kana_in = "\xe3\x81\x8f\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x84", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_ADJ_I }, // kunai -> i
    .{ .kana_in = "\xe3\x81\x8f\xe3\x81\xa6", .kana_out = "\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // kute -> i
    .{ .kana_in = "\xe3\x81\x91\xe3\x82\x8c\xe3\x81\xb0", .kana_out = "\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // kereba -> i
    .{ .kana_in = "\xe3\x81\x8f", .kana_out = "\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // ku -> i
    .{ .kana_in = "\xe3\x81\x95", .kana_out = "\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // sa -> i
    .{ .kana_in = "\xe3\x81\x9d\xe3\x81\x86", .kana_out = "\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // sou -> i
    // Colloquial negative contractions: -nakya / -nakucha -> -nai
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x8d\xe3\x82\x83", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // nakya -> nai
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x8f\xe3\x81\xa1\xe3\x82\x83", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // nakucha -> nai
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x91\xe3\x82\x8c\xe3\x81\xb0", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // nakereba -> nai
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x95\xe3\x81\x9d\xe3\x81\x86", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // nasasou -> nai
    // Irregular ii / yoi
    .{ .kana_in = "\xe3\x82\x88\xe3\x81\x84", .kana_out = "\xe3\x81\x84\xe3\x81\x84", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_ADJ_I }, // yoi -> ii

    // --- 3. Plain negative (-nai / -zu / -zuni / -nu / -n) ---
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V1 }, // nai -> ru (v1)
    .{ .kana_in = "\xe3\x82\x8f\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // wanai -> u
    .{ .kana_in = "\xe3\x81\x8b\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // kanai -> ku
    .{ .kana_in = "\xe3\x81\x8c\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // ganai -> gu
    .{ .kana_in = "\xe3\x81\x95\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // sanai -> su
    .{ .kana_in = "\xe3\x81\x9f\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // tanai -> tsu
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // nanai -> nu
    .{ .kana_in = "\xe3\x81\xb0\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // banai -> bu
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // manai -> mu
    .{ .kana_in = "\xe3\x82\x89\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_V5 }, // ranai -> ru
    .{ .kana_in = "\xe3\x81\x93\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_VK }, // konai -> kuru
    .{ .kana_in = "\xe6\x9d\xa5\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_VK }, // konai(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\xaa\xe3\x81\x84", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_VS }, // shinai -> suru
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\xaa\xe3\x81\x84", .kana_out = "", .rules_in = CLASS_ADJ_I, .rules_out = CLASS_VS }, // noun+shinai -> noun
    // Archaic/literary negative -zu / -zuni / -nu -> -nai
    .{ .kana_in = "\xe3\x81\x9a\xe3\x81\xab", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // zuni -> nai
    .{ .kana_in = "\xe3\x81\x9a", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // zu -> nai
    .{ .kana_in = "\xe3\x81\x9b\xe3\x81\x9a", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VS }, // sezu -> suru
    .{ .kana_in = "\xe3\x81\xac", .kana_out = "\xe3\x81\xaa\xe3\x81\x84", .rules_in = 0, .rules_out = CLASS_ADJ_I }, // nu -> nai

    // --- 4. Progressive, auxiliary, and colloquial contractions (-teiru / -teru / -chau / -toku) ---
    .{ .kana_in = "\xe3\x81\xa6\xe3\x81\x84\xe3\x82\x8b", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V1, .rules_out = CLASS_TE }, // teiru -> te
    .{ .kana_in = "\xe3\x81\xa6\xe3\x82\x8b", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V1, .rules_out = CLASS_TE }, // teru -> te
    .{ .kana_in = "\xe3\x81\xa6\xe3\x81\x8a\xe3\x81\x8f", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // teoku -> te
    .{ .kana_in = "\xe3\x81\xa8\xe3\x81\x8f", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // toku -> te
    .{ .kana_in = "\xe3\x81\xa6\xe3\x81\x97\xe3\x81\xbe\xe3\x81\x86", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // teshimau -> te
    .{ .kana_in = "\xe3\x81\xa1\xe3\x82\x83\xe3\x81\x86", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // chau -> te
    .{ .kana_in = "\xe3\x81\xa1\xe3\x81\xbe\xe3\x81\x86", .kana_out = "\xe3\x81\xa6", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // chimau -> te
    .{ .kana_in = "\xe3\x81\xa7\xe3\x81\x84\xe3\x82\x8b", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V1, .rules_out = CLASS_TE }, // deiru -> de
    .{ .kana_in = "\xe3\x81\xa7\xe3\x82\x8b", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V1, .rules_out = CLASS_TE }, // deru -> de
    .{ .kana_in = "\xe3\x81\xa7\xe3\x81\x8a\xe3\x81\x8f", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // deoku -> de
    .{ .kana_in = "\xe3\x81\xa9\xe3\x81\x8f", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // doku -> de
    .{ .kana_in = "\xe3\x81\xa7\xe3\x81\x97\xe3\x81\xbe\xe3\x81\x86", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // deshimau -> de
    .{ .kana_in = "\xe3\x81\x98\xe3\x82\x83\xe3\x81\x86", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // jau -> de
    .{ .kana_in = "\xe3\x81\x98\xe3\x81\xbe\xe3\x81\x86", .kana_out = "\xe3\x81\xa7", .rules_in = CLASS_V5, .rules_out = CLASS_TE }, // jimau -> de

    // --- 5. Past (-ta/-da), Conditional (-tara/-dara), Representative (-tari/-dari), Te-form (-te/-de) ---
    .{ .kana_in = "\xe3\x81\x9f\xe3\x82\x89", .kana_out = "\xe3\x81\x9f", .rules_in = 0, .rules_out = CLASS_TE }, // tara -> ta
    .{ .kana_in = "\xe3\x81\xa0\xe3\x82\x89", .kana_out = "\xe3\x81\xa0", .rules_in = 0, .rules_out = CLASS_TE }, // dara -> da
    .{ .kana_in = "\xe3\x81\x9f\xe3\x82\x8a", .kana_out = "\xe3\x81\x9f", .rules_in = 0, .rules_out = CLASS_TE }, // tari -> ta
    .{ .kana_in = "\xe3\x81\xa0\xe3\x82\x8a", .kana_out = "\xe3\x81\xa0", .rules_in = 0, .rules_out = CLASS_TE }, // dari -> da
    // Onbin past/te -> godan + irregular iku (tta/tte -> ku!)
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\x9f", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tta -> u
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\x9f", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tta -> tsu
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\x9f", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tta -> ru
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\x9f", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tta -> ku (irregular iku!)
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\xa6", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tte -> u
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\xa6", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tte -> tsu
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\xa6", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tte -> ru
    .{ .kana_in = "\xe3\x81\xa3\xe3\x81\xa6", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // tte -> ku (irregular iku!)
    .{ .kana_in = "\xe3\x82\x93\xe3\x81\xa0", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // nda -> mu
    .{ .kana_in = "\xe3\x82\x93\xe3\x81\xa0", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // nda -> bu
    .{ .kana_in = "\xe3\x82\x93\xe3\x81\xa0", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // nda -> nu
    .{ .kana_in = "\xe3\x82\x93\xe3\x81\xa7", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // nde -> mu
    .{ .kana_in = "\xe3\x82\x93\xe3\x81\xa7", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // nde -> bu
    .{ .kana_in = "\xe3\x82\x93\xe3\x81\xa7", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // nde -> nu
    .{ .kana_in = "\xe3\x81\x84\xe3\x81\x9f", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // ita -> ku
    .{ .kana_in = "\xe3\x81\x84\xe3\x81\xa6", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // ite -> ku
    .{ .kana_in = "\xe3\x81\x84\xe3\x81\xa0", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // ida -> gu
    .{ .kana_in = "\xe3\x81\x84\xe3\x81\xa7", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // ide -> gu
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\x9f", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // shita -> su
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\x9f", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_VS }, // shita -> suru
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\x9f", .kana_out = "", .rules_in = CLASS_TE, .rules_out = CLASS_VS }, // noun+shita -> noun
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\xa6", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_TE, .rules_out = CLASS_V5 }, // shite -> su
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\xa6", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_VS }, // shite -> suru
    .{ .kana_in = "\xe3\x81\x97\xe3\x81\xa6", .kana_out = "", .rules_in = CLASS_TE, .rules_out = CLASS_VS }, // noun+shite -> noun
    .{ .kana_in = "\xe3\x81\x8d\xe3\x81\x9f", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_VK }, // kita -> kuru
    .{ .kana_in = "\xe3\x81\x8d\xe3\x81\xa6", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_VK }, // kite -> kuru
    .{ .kana_in = "\xe6\x9d\xa5\xe3\x81\x9f", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_VK }, // kita(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe6\x9d\xa5\xe3\x81\xa6", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_VK }, // kite(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe3\x81\x9f", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_V1 }, // ta -> ru (v1)
    .{ .kana_in = "\xe3\x81\xa6", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_TE, .rules_out = CLASS_V1 }, // te -> ru (v1)

    // --- 6. Passive & Potential (-rareru / -reru / godan e-row+ru) ---
    .{ .kana_in = "\xe3\x82\x89\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_V1 }, // rareru -> ru (v1)
    .{ .kana_in = "\xe3\x81\x93\xe3\x82\x89\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_VK }, // korareru -> kuru
    .{ .kana_in = "\xe6\x9d\xa5\xe3\x82\x89\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_VK }, // korareru(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe3\x82\x8f\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // wareru -> u
    .{ .kana_in = "\xe3\x81\x8b\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // kareru -> ku
    .{ .kana_in = "\xe3\x81\x8c\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // gareru -> gu
    .{ .kana_in = "\xe3\x81\x95\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // sareru -> su
    .{ .kana_in = "\xe3\x81\x95\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_VS }, // sareru -> suru
    .{ .kana_in = "\xe3\x81\x9f\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // tareru -> tsu
    .{ .kana_in = "\xe3\x81\xaa\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // nareru -> nu
    .{ .kana_in = "\xe3\x81\xb0\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // bareru -> bu
    .{ .kana_in = "\xe3\x81\xbe\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // mareru -> mu
    .{ .kana_in = "\xe3\x82\x89\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // rareru -> ru (v5)
    .{ .kana_in = "\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_V1 }, // ra-nuki potential reru -> ru
    // Godan potential (e-row + ru)
    .{ .kana_in = "\xe3\x81\x88\xe3\x82\x8b", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // eru -> u
    .{ .kana_in = "\xe3\x81\x91\xe3\x82\x8b", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // keru -> ku
    .{ .kana_in = "\xe3\x81\x92\xe3\x82\x8b", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // geru -> gu
    .{ .kana_in = "\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // seru -> su
    .{ .kana_in = "\xe3\x81\xa6\xe3\x82\x8b", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // teru -> tsu
    .{ .kana_in = "\xe3\x81\xad\xe3\x82\x8b", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // neru -> nu
    .{ .kana_in = "\xe3\x81\xb9\xe3\x82\x8b", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // beru -> bu
    .{ .kana_in = "\xe3\x82\x81\xe3\x82\x8b", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // meru -> mu
    .{ .kana_in = "\xe3\x82\x8c\xe3\x82\x8b", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // reru -> ru

    // --- 7. Causative (-saseru / -seru) & short causative-passive (-sareru) ---
    .{ .kana_in = "\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_V1 }, // saseru -> ru (v1)
    .{ .kana_in = "\xe3\x81\x93\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_VK }, // kosaseru -> kuru
    .{ .kana_in = "\xe6\x9d\xa5\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_VK }, // kosaseru(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_VS }, // saseru -> suru
    .{ .kana_in = "\xe3\x82\x8f\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x86", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // waseru -> u
    .{ .kana_in = "\xe3\x81\x8b\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x8f", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // kaseru -> ku
    .{ .kana_in = "\xe3\x81\x8c\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x90", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // gaseru -> gu
    .{ .kana_in = "\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\x99", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // saseru -> su
    .{ .kana_in = "\xe3\x81\x9f\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\xa4", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // taseru -> tsu
    .{ .kana_in = "\xe3\x81\xaa\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\xac", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // naseru -> nu
    .{ .kana_in = "\xe3\x81\xb0\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x81\xb6", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // baseru -> bu
    .{ .kana_in = "\xe3\x81\xbe\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x82\x80", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // maseru -> mu
    .{ .kana_in = "\xe3\x82\x89\xe3\x81\x9b\xe3\x82\x8b", .kana_out = "\xe3\x82\x8b", .rules_in = CLASS_V1, .rules_out = CLASS_V5 }, // raseru -> ru

    // --- 8. Volitional (-you / -ou) ---
    .{ .kana_in = "\xe3\x82\x88\xe3\x81\x86", .kana_out = "\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_V1 }, // you -> ru
    .{ .kana_in = "\xe3\x81\x93\xe3\x82\x88\xe3\x81\x86", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VK }, // koyou -> kuru
    .{ .kana_in = "\xe6\x9d\xa5\xe3\x82\x88\xe3\x81\x86", .kana_out = "\xe6\x9d\xa5\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VK }, // koyou(kanji) -> kuru(kanji)
    .{ .kana_in = "\xe3\x81\x97\xe3\x82\x88\xe3\x81\x86", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VS }, // shiyou -> suru
    .{ .kana_in = "\xe3\x81\x8a\xe3\x81\x86", .kana_out = "\xe3\x81\x86", .rules_in = 0, .rules_out = CLASS_V5 }, // ou -> u
    .{ .kana_in = "\xe3\x81\x93\xe3\x81\x86", .kana_out = "\xe3\x81\x8f", .rules_in = 0, .rules_out = CLASS_V5 }, // kou -> ku
    .{ .kana_in = "\xe3\x81\x94\xe3\x81\x86", .kana_out = "\xe3\x81\x90", .rules_in = 0, .rules_out = CLASS_V5 }, // gou -> gu
    .{ .kana_in = "\xe3\x81\x9d\xe3\x81\x86", .kana_out = "\xe3\x81\x99", .rules_in = 0, .rules_out = CLASS_V5 }, // sou -> su
    .{ .kana_in = "\xe3\x81\xa8\xe3\x81\x86", .kana_out = "\xe3\x81\xa4", .rules_in = 0, .rules_out = CLASS_V5 }, // tou -> tsu
    .{ .kana_in = "\xe3\x81\xae\xe3\x81\x86", .kana_out = "\xe3\x81\xac", .rules_in = 0, .rules_out = CLASS_V5 }, // nou -> nu
    .{ .kana_in = "\xe3\x81\xbc\xe3\x81\x86", .kana_out = "\xe3\x81\xb6", .rules_in = 0, .rules_out = CLASS_V5 }, // bou -> bu
    .{ .kana_in = "\xe3\x82\x82\xe3\x81\x86", .kana_out = "\xe3\x82\x80", .rules_in = 0, .rules_out = CLASS_V5 }, // mou -> mu
    .{ .kana_in = "\xe3\x82\x8d\xe3\x81\x86", .kana_out = "\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_V5 }, // rou -> ru

    // --- 9. Conditional (-ba) & Imperative ---
    .{ .kana_in = "\xe3\x82\x8c\xe3\x81\xb0", .kana_out = "\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_V1 | CLASS_V5 }, // reba -> ru
    .{ .kana_in = "\xe3\x81\x88\xe3\x81\xb0", .kana_out = "\xe3\x81\x86", .rules_in = 0, .rules_out = CLASS_V5 }, // eba -> u
    .{ .kana_in = "\xe3\x81\x91\xe3\x81\xb0", .kana_out = "\xe3\x81\x8f", .rules_in = 0, .rules_out = CLASS_V5 }, // keba -> ku
    .{ .kana_in = "\xe3\x81\x92\xe3\x81\xb0", .kana_out = "\xe3\x81\x90", .rules_in = 0, .rules_out = CLASS_V5 }, // geba -> gu
    .{ .kana_in = "\xe3\x81\x9b\xe3\x81\xb0", .kana_out = "\xe3\x81\x99", .rules_in = 0, .rules_out = CLASS_V5 }, // seba -> su
    .{ .kana_in = "\xe3\x81\xa6\xe3\x81\xb0", .kana_out = "\xe3\x81\xa4", .rules_in = 0, .rules_out = CLASS_V5 }, // teba -> tsu
    .{ .kana_in = "\xe3\x81\xad\xe3\x81\xb0", .kana_out = "\xe3\x81\xac", .rules_in = 0, .rules_out = CLASS_V5 }, // neba -> nu
    .{ .kana_in = "\xe3\x81\xb9\xe3\x81\xb0", .kana_out = "\xe3\x81\xb6", .rules_in = 0, .rules_out = CLASS_V5 }, // beba -> bu
    .{ .kana_in = "\xe3\x82\x81\xe3\x81\xb0", .kana_out = "\xe3\x82\x80", .rules_in = 0, .rules_out = CLASS_V5 }, // meba -> mu
    .{ .kana_in = "\xe3\x81\x8f\xe3\x82\x8c\xe3\x81\xb0", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VK }, // kureba -> kuru
    .{ .kana_in = "\xe3\x81\x99\xe3\x82\x8c\xe3\x81\xb0", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VS }, // sureba -> suru
    .{ .kana_in = "\xe3\x82\x8d", .kana_out = "\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_V1 }, // ro -> ru (imperative)
    .{ .kana_in = "\xe3\x81\x97\xe3\x82\x8d", .kana_out = "\xe3\x81\x99\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VS }, // shiro -> suru
    .{ .kana_in = "\xe3\x81\x93\xe3\x81\x84", .kana_out = "\xe3\x81\x8f\xe3\x82\x8b", .rules_in = 0, .rules_out = CLASS_VK }, // koi -> kuru
};

pub const deinflect_rule_count: usize = deinflect_rules.len;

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

fn markStemmedEntry(entry: dict_popup.DictEntry) dict_popup.DictEntry {
    var out = entry;
    out.was_stemmed = true;
    return out;
}

fn applyRule(src: []const u8, rule: DeinflectRule, dst: *[max_word_len]u8) ?u8 {
    if (src.len < rule.kana_in.len) return null;
    if (!std.mem.endsWith(u8, src, rule.kana_in)) return null;
    const stem_len = src.len - rule.kana_in.len;
    // Do not strip down to empty string unless kana_out produces a real word (e.g. kita -> kuru).
    if (stem_len == 0 and rule.kana_out.len == 0) return null;
    if (stem_len + rule.kana_out.len > max_word_len) return null;
    // Guard against matching empty kana_in on surface forms without CLASS_MASU.
    if (rule.kana_in.len == 0 and stem_len == 0) return null;

    if (stem_len > 0) @memcpy(dst[0..stem_len], src[0..stem_len]);
    if (rule.kana_out.len > 0) @memcpy(dst[stem_len .. stem_len + rule.kana_out.len], rule.kana_out);
    return @intCast(stem_len + rule.kana_out.len);
}

fn ruleApplies(cur_rules: u16, rule_in: u16) bool {
    // `cur_rules == 0` is the surface form: any rule may start from surface, except
    // CLASS_MASU-only rules which require a stripped polite/desiderative suffix first.
    if (cur_rules == 0) return rule_in != CLASS_MASU;
    if (rule_in == 0) return false;
    return (cur_rules & rule_in) != 0;
}

/// Zero-heap bounded DFS deinflector (depth `<= 4`) collecting unique candidate
/// stems in `out`. Returns the number of candidates written (excluding `norm`).
pub fn collectDeinflections(norm: []const u8, out: []DeinflectCandidate) usize {
    if (norm.len == 0 or norm.len > max_word_len or out.len == 0) return 0;

    var count: usize = 0;
    const State = struct {
        cand: DeinflectCandidate,
        rule_idx: usize,
    };
    // Bounded explicit DFS stack (max_deinflect_depth + 1 = 5 frames -> ~320 bytes stack!).
    var stack: [max_deinflect_depth + 1]State = undefined;
    var root = DeinflectCandidate{ .len = @intCast(norm.len), .rules = 0, .depth = 0 };
    @memcpy(root.buf[0..norm.len], norm);
    stack[0] = .{ .cand = root, .rule_idx = 0 };
    var sp: usize = 1;

    while (sp > 0) {
        var top = &stack[sp - 1];
        if (top.cand.depth >= max_deinflect_depth or top.rule_idx >= deinflect_rules.len) {
            sp -= 1;
            continue;
        }
        const r = deinflect_rules[top.rule_idx];
        top.rule_idx += 1;

        if (!ruleApplies(top.cand.rules, r.rules_in)) continue;
        var next_cand = DeinflectCandidate{
            .rules = r.rules_out,
            .depth = top.cand.depth + 1,
        };
        next_cand.len = applyRule(top.cand.text(), r, &next_cand.buf) orelse continue;
        if (std.mem.eql(u8, next_cand.text(), norm)) continue;

        // Deduplicate by (text, rules) to avoid redundant branches.
        var dup = false;
        for (out[0..count]) |*existing| {
            if (existing.len == next_cand.len and
                std.mem.eql(u8, existing.text(), next_cand.text()))
            {
                if ((existing.rules & next_cand.rules) == next_cand.rules) {
                    dup = true;
                } else {
                    existing.rules |= next_cand.rules;
                    dup = true;
                }
                break;
            }
        }
        if (dup) continue;

        if (count < out.len) {
            out[count] = next_cand;
            count += 1;
        }
        if (next_cand.depth < max_deinflect_depth and sp < stack.len) {
            stack[sp] = .{ .cand = next_cand, .rule_idx = 0 };
            sp += 1;
        }
    }
    return count;
}

/// Multi-step Japanese deinflection lookup via caller-provided exact lookup callback.
/// Uses iterative deepening (depth 1 -> 2 -> 3 -> 4) with bounded zero-heap DFS stack
/// so shorter, more direct dictionary stems always win over deeper speculative rewrites.
pub fn lookupJapaneseStemmed(
    ctx: anytype,
    norm: []const u8,
    comptime exact_fn: fn (@TypeOf(ctx), []const u8) ?dict_popup.DictEntry,
) ?dict_popup.DictEntry {
    if (norm.len == 0 or norm.len > max_word_len) return null;

    const State = struct {
        buf: [max_word_len]u8 = @splat(0),
        len: u8 = 0,
        rules: u16 = 0,
        depth: u8 = 0,
        rule_idx: usize = 0,
    };

    var max_d: u8 = 1;
    while (max_d <= max_deinflect_depth) : (max_d += 1) {
        var stack: [max_deinflect_depth + 1]State = undefined;
        stack[0] = .{ .len = @intCast(norm.len), .rules = 0, .depth = 0, .rule_idx = 0 };
        @memcpy(stack[0].buf[0..norm.len], norm);
        var sp: usize = 1;

        while (sp > 0) {
            var top = &stack[sp - 1];
            if (top.depth >= max_d or top.rule_idx >= deinflect_rules.len) {
                sp -= 1;
                continue;
            }
            const r = deinflect_rules[top.rule_idx];
            top.rule_idx += 1;

            if (!ruleApplies(top.rules, r.rules_in)) continue;
            var next_buf: [max_word_len]u8 = @splat(0);
            const next_len = applyRule(top.buf[0..top.len], r, &next_buf) orelse continue;
            const next_slice = next_buf[0..next_len];
            if (std.mem.eql(u8, next_slice, norm)) continue;

            const next_depth = top.depth + 1;
            if (next_depth == max_d) {
                if (exact_fn(ctx, next_slice)) |hit| return markStemmedEntry(hit);
            } else if (sp < stack.len) {
                stack[sp] = .{
                    .buf = next_buf,
                    .len = next_len,
                    .rules = r.rules_out,
                    .depth = next_depth,
                    .rule_idx = 0,
                };
                sp += 1;
            }
        }
    }
    return null;
}

test "RA8FW-2434: Yomitan-style multi-step DFS deinflector covers irregulars, contractions, and chained forms" {
    const MockDict = struct {
        words: []const []const u8,
        fn exact(self: *const @This(), w: []const u8) ?dict_popup.DictEntry {
            for (self.words) |item| {
                if (std.mem.eql(u8, item, w)) {
                    return dict_popup.DictEntry.fromSlices(item, .verb, "matched", false);
                }
            }
            return null;
        }
    };
    const lexicon = [_][]const u8{
        "\xe8\xa1\x8c\xe3\x81\x8f", // iku
        "\xe3\x81\x8f\xe3\x82\x8b", // kuru (hiragana)
        "\xe6\x9d\xa5\xe3\x82\x8b", // kuru (kanji)
        "\xe3\x81\x99\xe3\x82\x8b", // suru
        "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b", // taberu
        "\xe8\xaa\xad\xe3\x82\x80", // yomu
        "\xe6\x9b\xb8\xe3\x81\x8f", // kaku
        "\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84", // utsukushii
        "\xe5\x8b\x89\xe5\xbc\xb7", // benkyou (vs noun)
    };
    const mock = MockDict{ .words = &lexicon };

    const Case = struct { inflected: []const u8, expected: []const u8 };
    const cases = [_]Case{
        // Irregular iku (itta / itte)
        .{ .inflected = "\xe8\xa1\x8c\xe3\x81\xa3\xe3\x81\x9f", .expected = "\xe8\xa1\x8c\xe3\x81\x8f" },
        .{ .inflected = "\xe8\xa1\x8c\xe3\x81\xa3\xe3\x81\xa6", .expected = "\xe8\xa1\x8c\xe3\x81\x8f" },
        // Irregular kuru (konai / kita / korareru / koyou)
        .{ .inflected = "\xe3\x81\x93\xe3\x81\xaa\xe3\x81\x84", .expected = "\xe3\x81\x8f\xe3\x82\x8b" },
        .{ .inflected = "\xe3\x81\x8d\xe3\x81\x9f", .expected = "\xe3\x81\x8f\xe3\x82\x8b" },
        .{ .inflected = "\xe6\x9d\xa5\xe3\x81\xaa\xe3\x81\x84", .expected = "\xe6\x9d\xa5\xe3\x82\x8b" },
        .{ .inflected = "\xe6\x9d\xa5\xe3\x82\x89\xe3\x82\x8c\xe3\x81\x9f", .expected = "\xe6\x9d\xa5\xe3\x82\x8b" },
        // Irregular suru & verbal noun (shinai / shita / benkyoushiteiru)
        .{ .inflected = "\xe3\x81\x97\xe3\x81\xaa\xe3\x81\x84", .expected = "\xe3\x81\x99\xe3\x82\x8b" },
        .{ .inflected = "\xe5\x8b\x89\xe5\xbc\xb7\xe3\x81\x97\xe3\x81\xa6\xe3\x81\x84\xe3\x82\x8b", .expected = "\xe5\x8b\x89\xe5\xbc\xb7" },
        // Plain negative, negative past, -zu
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xaa\xe3\x81\x84", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xaa\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        .{ .inflected = "\xe8\xaa\xad\xe3\x81\xbe\xe3\x81\x9a", .expected = "\xe8\xaa\xad\xe3\x82\x80" },
        // Passive, potential, causative, volitional, conditional, desiderative
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x89\xe3\x82\x8c\xe3\x82\x8b", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        .{ .inflected = "\xe6\x9b\xb8\xe3\x81\x91\xe3\x82\x8b", .expected = "\xe6\x9b\xb8\xe3\x81\x8f" },
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x8b", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        .{ .inflected = "\xe8\xaa\xad\xe3\x82\x82\xe3\x81\x86", .expected = "\xe8\xaa\xad\xe3\x82\x80" },
        .{ .inflected = "\xe6\x9b\xb8\xe3\x81\x91\xe3\x81\xb0", .expected = "\xe6\x9b\xb8\xe3\x81\x8f" },
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\x9f\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        // Colloquial contractions: teru / chau / nakya
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xa6\xe3\x82\x8b", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        .{ .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\xa1\xe3\x82\x83\xe3\x81\xa3\xe3\x81\x9f", .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b" },
        .{ .inflected = "\xe8\xa1\x8c\xe3\x81\x8b\xe3\x81\xaa\xe3\x81\x8d\xe3\x82\x83", .expected = "\xe8\xa1\x8c\xe3\x81\x8f" },
        // Deep 4-step chain: tabesaserarenakatta -> taberu!
        .{
            .inflected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x89\xe3\x82\x8c\xe3\x81\xaa\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f",
            .expected = "\xe9\xa3\x9f\xe3\x81\xb9\xe3\x82\x8b",
        },
        // i-adjective negative past: utsukushikunakatta -> utsukushii
        .{
            .inflected = "\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x8f\xe3\x81\xaa\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f",
            .expected = "\xe7\xbe\x8e\xe3\x81\x97\xe3\x81\x84",
        },
    };

    try std.testing.expect(deinflect_rule_count >= 100);
    for (cases) |tc| {
        const hit = lookupJapaneseStemmed(&mock, tc.inflected, MockDict.exact) orelse {
            std.debug.print("FAILED to deinflect case\n", .{});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(tc.expected, hit.headword());
        try std.testing.expect(hit.was_stemmed);
    }

    // Verify zero-heap candidate collection API.
    var cands: [32]DeinflectCandidate = undefined;
    const nc = collectDeinflections("\xe9\xa3\x9f\xe3\x81\xb9\xe3\x81\x95\xe3\x81\x9b\xe3\x82\x89\xe3\x82\x8c\xe3\x81\xaa\xe3\x81\x8b\xe3\x81\xa3\xe3\x81\x9f", &cands);
    try std.testing.expect(nc >= 4);
}
