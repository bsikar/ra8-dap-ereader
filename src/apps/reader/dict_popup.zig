//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap offline dictionary popup for tapped words in the E-Reader.
//! Features a compact freestanding built-in lexicon, morphological inflection
//! stemmer fallback, pluggable external `DictBackend` vtable (StarDict /
//! `packages/fw_reader` trie), word lookup history stack, and smart viewport-clamped
//! popup layout with `fw_os.Canvas` rendering.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const os = @import("fw_os");
const layout_mod = @import("layout.zig");
const controller_mod = @import("controller.zig");
const epub_mod = @import("epub_adapter.zig");
const annotations_mod = @import("annotations.zig");

pub const max_word_len: usize = 48;
pub const max_def_len: usize = 192;
pub const max_history: usize = 8;

pub const PartOfSpeech = enum(u8) {
    unknown = 0,
    noun = 1,
    verb = 2,
    adjective = 3,
    adverb = 4,
    conjunction = 5,

    pub fn abbrev(self: PartOfSpeech) []const u8 {
        return switch (self) {
            .unknown => "",
            .noun => "n.",
            .verb => "v.",
            .adjective => "adj.",
            .adverb => "adv.",
            .conjunction => "conj.",
        };
    }
};

pub const DictEntry = struct {
    headword_buf: [max_word_len]u8 = @splat(0),
    headword_len: u8 = 0,
    pos: PartOfSpeech = .unknown,
    def_buf: [max_def_len]u8 = @splat(0),
    def_len: u8 = 0,
    found: bool = false,
    was_stemmed: bool = false,

    pub fn headword(self: *const DictEntry) []const u8 {
        return self.headword_buf[0..self.headword_len];
    }

    pub fn definition(self: *const DictEntry) []const u8 {
        return self.def_buf[0..self.def_len];
    }

    pub fn fromSlices(word: []const u8, pos: PartOfSpeech, def: []const u8, stemmed: bool) DictEntry {
        var e = DictEntry{
            .pos = pos,
            .found = true,
            .was_stemmed = stemmed,
        };
        e.headword_len = copyTrunc(&e.headword_buf, word);
        e.def_len = copyTrunc(&e.def_buf, def);
        return e;
    }
};

/// External dictionary backend vtable (for StarDict or `packages/fw_reader` `dict_trie`).
pub const DictBackend = struct {
    ctx: *anyopaque,
    lookup_fn: *const fn (ctx: *anyopaque, normalized_word: []const u8) ?DictEntry,

    pub fn lookup(self: DictBackend, word: []const u8) ?DictEntry {
        return self.lookup_fn(self.ctx, word);
    }
};

const BuiltinLexiconItem = struct {
    word: []const u8,
    pos: PartOfSpeech,
    def: []const u8,
};

/// Compact sorted freestanding built-in fallback dictionary.
const builtin_lexicon = [_]BuiltinLexiconItem{
    .{ .word = "alacrity", .pos = .noun, .def = "Brisk and cheerful readiness." },
    .{ .word = "ardor", .pos = .noun, .def = "Enthusiasm, passion, or intense warmth of feeling." },
    .{ .word = "chasm", .pos = .noun, .def = "A deep fissure or gorge in the earth or rock." },
    .{ .word = "countenance", .pos = .noun, .def = "A person's face or facial expression." },
    .{ .word = "daunt", .pos = .verb, .def = "To make someone feel intimidated or apprehensive." },
    .{ .word = "ephemeral", .pos = .adjective, .def = "Lasting for a very short time." },
    .{ .word = "glacier", .pos = .noun, .def = "A slowly moving mass or river of compacted snow and ice." },
    .{ .word = "labyrinth", .pos = .noun, .def = "A complicated irregular network of passages or paths." },
    .{ .word = "melancholy", .pos = .noun, .def = "A feeling of pensive sadness, typically with no obvious cause." },
    .{ .word = "monster", .pos = .noun, .def = "An imaginary or extraordinary creature inspiring fear or awe." },
    .{ .word = "oblivion", .pos = .noun, .def = "The state of being unaware or forgotten." },
    .{ .word = "peril", .pos = .noun, .def = "Serious and immediate danger." },
    .{ .word = "resolve", .pos = .verb, .def = "To settle or find a firm solution to a problem or decision." },
    .{ .word = "solitude", .pos = .noun, .def = "The state or situation of being alone." },
    .{ .word = "tempest", .pos = .noun, .def = "A violent windy storm." },
    .{ .word = "verdant", .pos = .adjective, .def = "Green with grass or other rich vegetation." },
    .{ .word = "wander", .pos = .verb, .def = "To walk or move in a leisurely, casual, or aimless way." },
    .{ .word = "zeal", .pos = .noun, .def = "Great energy or enthusiasm in pursuit of a cause." },
};

pub const DictPopup = struct {
    visible: bool = false,
    query_buf: [max_word_len]u8 = @splat(0),
    query_len: u8 = 0,
    entry: DictEntry = .{},
    bounds: os.Rect = os.Rect.init(0, 0, 0, 0),
    word_rect: os.Rect = os.Rect.init(0, 0, 0, 0),
    caret_x: u16 = 0,
    placed_above: bool = false,
    history: [max_history][max_word_len]u8 = @splat(@splat(0)),
    history_lens: [max_history]u8 = @splat(0),
    history_depth: usize = 0,
    backend: ?DictBackend = null,
    selected_color: annotations_mod.HighlightColor = .yellow,
    context_buf: [128]u8 = @splat(0),
    context_len: u8 = 0,
    selection_quote_buf: [annotations_mod.max_quote_len]u8 = @splat(0),
    selection_quote_len: u16 = 0,

    pub fn init(backend: ?DictBackend) DictPopup {
        return .{ .backend = backend };
    }

    pub fn setContextSnippet(self: *DictPopup, snippet: []const u8) void {
        self.context_len = ui_gfx.copyUtf8Trunc(&self.context_buf, snippet);
    }

    pub fn contextSnippet(self: *const DictPopup) []const u8 {
        return self.context_buf[0..self.context_len];
    }

    pub fn setSelectedColor(self: *DictPopup, color: annotations_mod.HighlightColor) void {
        self.selected_color = color;
    }

    pub fn setSelectionQuote(self: *DictPopup, text: []const u8) void {
        const n = ui_gfx.utf8SafeLen(text[0..@min(text.len, self.selection_quote_buf.len)]);
        if (n > 0) @memcpy(self.selection_quote_buf[0..n], text[0..n]);
        self.selection_quote_len = @intCast(n);
    }

    pub fn activeQuote(self: *const DictPopup) []const u8 {
        if (self.selection_quote_len > 0) return self.selection_quote_buf[0..self.selection_quote_len];
        return self.queryWord();
    }

    pub fn setBackend(self: *DictPopup, backend: ?DictBackend) void {
        self.backend = backend;
    }

    pub fn queryWord(self: *const DictPopup) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    /// Looks up `raw_word` (normalizing case/punctuation and trying stems) and
    /// opens the popup anchored safely inside `(viewport_w, viewport_h)`.
    pub fn openForWord(
        self: *DictPopup,
        raw_word: []const u8,
        anchor_x: u16,
        anchor_y: u16,
        viewport_w: u16,
        viewport_h: u16,
    ) bool {
        const wrect = os.Rect.init(anchor_x -| 24, anchor_y -| 14, 48, 28);
        return self.openForWordAtRect(raw_word, wrect, viewport_w, viewport_h);
    }

    /// Opens the unified dictionary card anchored cleanly to the tapped word's bounding rect.
    pub fn openForWordAtRect(
        self: *DictPopup,
        raw_word: []const u8,
        word_rect: os.Rect,
        viewport_w: u16,
        viewport_h: u16,
    ) bool {
        var norm_buf: [max_word_len]u8 = @splat(0);
        const norm = normalizeWord(raw_word, &norm_buf);
        if (norm.len == 0) return false;

        if (self.visible and self.query_len > 0 and !std.mem.eql(u8, self.queryWord(), norm)) {
            self.pushHistory(self.queryWord());
        }

        self.query_len = copyTrunc(&self.query_buf, norm);
        self.selection_quote_len = 0;
        self.entry = self.lookupWithStemming(norm);
        self.word_rect = word_rect;
        const body = self.bodyText();
        const placed = computeUnifiedPopupRect(word_rect, body, viewport_w, viewport_h);
        self.bounds = placed.rect;
        self.caret_x = placed.caret_x;
        self.placed_above = placed.placed_above;
        self.visible = true;
        return self.entry.found;
    }

    pub fn bodyText(self: *const DictPopup) []const u8 {
        return if (self.entry.found)
            self.entry.definition()
        else
            "Not in local dictionary. Tap Translate or add an .RDIC pack to /DICTS/.";
    }

    pub fn historyBack(self: *DictPopup) bool {
        if (self.history_depth == 0) return false;
        self.history_depth -= 1;
        const prev = self.history[self.history_depth][0..self.history_lens[self.history_depth]];
        self.query_len = copyTrunc(&self.query_buf, prev);
        self.entry = self.lookupWithStemming(self.queryWord());
        self.visible = true;
        return true;
    }

    pub fn close(self: *DictPopup) void {
        self.visible = false;
        self.history_depth = 0;
        self.selection_quote_len = 0;
    }

    /// Returns true if `(x, y)` lies outside the popup and dismisses it cleanly.
    pub fn handleTap(self: *DictPopup, x: u16, y: u16) bool {
        if (!self.visible) return false;
        const inside = x >= self.bounds.x and
            @as(u32, x) < @as(u32, self.bounds.x) + @as(u32, self.bounds.w) and
            y >= self.bounds.y and
            @as(u32, y) < @as(u32, self.bounds.y) + @as(u32, self.bounds.h);
        if (!inside) {
            self.close();
            return true;
        }
        return true;
    }

    /// Renders ONE unified dictionary card onto `ui_gfx.RenderCtx` with tapped-word highlight,
    /// `2px` white outer halo, anchor caret (`>= 10px` descender clearance), shrink-to-fit body,
    /// and a `1px` internal divider above the integrated action buttons.
    pub noinline fn renderCtx(self: *const DictPopup, ctx: ui_gfx.RenderCtx) bool {
        if (!self.visible or self.bounds.w < 48 or self.bounds.h < 48) return false;
        const sw = ctx.surf.width();
        const sh = ctx.surf.height();
        const r = ui_gfx.Rect.init(self.bounds.x, self.bounds.y, self.bounds.w, self.bounds.h).clamp(sw, sh);
        if (r.w < 48 or r.h < 48) return false;

        // 1. Highlight the tapped word in prose without obscuring its dark AA glyphs.
        if (self.word_rect.w >= 4 and self.word_rect.h >= 8) {
            const wr = ui_gfx.Rect.init(self.word_rect.x, self.word_rect.y, self.word_rect.w, self.word_rect.h).clamp(sw, sh);
            if (!wr.isEmpty()) {
                const frame = ui_gfx.Rect.init(wr.x -| 3, wr.y -| 2, wr.w +| 6, wr.h +| 4).clamp(sw, sh);
                ui_gfx.strokeRoundedRect(ctx.surf, frame, 5, 1, ctx.theme.border_strong);
                if (wr.bottom() + 2 < sh) {
                    ctx.surf.hline(wr.x, wr.bottom() +| 1, wr.w, ctx.theme.ink);
                    ctx.surf.hline(wr.x, wr.bottom() +| 2, wr.w, ctx.theme.ink);
                }
            }
        }

        // 2. Crisp 2px pure-white outer halo enclosing both the card and its drop shadow
        // (elevation=2 shadow extends +5px right, +6px bottom -> +7px/+8px outer halo bounds).
        const rad: u16 = @min(ctx.theme.radius_card, 12);
        const halo = ui_gfx.Rect.init(r.x -| 2, r.y -| 2, r.w +| 9, r.h +| 10).clamp(sw, sh);
        ui_gfx.fillRoundedRect(ctx.surf, halo, rad +| 4, ctx.theme.bg);

        // 3. ONE unified elevated rounded card with crisp 2px border.
        ui_gfx.drawCardElevated(ctx.surf, r, rad, ctx.theme.bg, ctx.theme.border_strong, 2);
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, ctx.theme.border_strong);
        const hdr_h: u16 = 44;
        const hdr_r = ui_gfx.Rect.init(r.x +| 2, r.y +| 2, r.w -| 4, hdr_h);
        ui_gfx.fillRoundedRect(ctx.surf, hdr_r, @min(rad, 10), ctx.theme.surface);
        // Square off bottom corners of header band cleanly.
        ctx.surf.fillRect(ui_gfx.Rect.init(hdr_r.x, hdr_r.y +| (hdr_h / 2), hdr_r.w, hdr_h -| (hdr_h / 2)), ctx.theme.surface);
        ctx.surf.hline(hdr_r.x, hdr_r.bottom(), hdr_r.w, ctx.theme.border);

        const title = if (self.entry.found) self.entry.headword() else self.queryWord();
        const pos_txt = if (self.entry.found) self.entry.pos.abbrev() else "";
        const badge_w: u16 = if (pos_txt.len > 0 and r.w >= 180) 64 else if (!self.entry.found and r.w >= 240) 88 else 0;

        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            ui_gfx.Rect.init(r.x +| 16, r.y +| 6, r.w -| (32 +| badge_w), 34),
            title,
            .left,
            ctx.theme.ink,
            ctx.theme.surface,
        );
        if (pos_txt.len > 0 and badge_w > 0) {
            const badge_r = ui_gfx.Rect.init(r.right() -| (badge_w +| 14), r.y +| 11, badge_w, 24);
            ui_gfx.drawPill(ctx.surf, badge_r, ctx.font(.caption), pos_txt, true, ctx.theme.accent, ctx.theme.accent_fg);
        } else if (!self.entry.found and badge_w > 0) {
            const miss_r = ui_gfx.Rect.init(r.right() -| (badge_w +| 14), r.y +| 11, badge_w, 24);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), miss_r, "Offline", .right, ctx.theme.muted, ctx.theme.surface);
        }

        // 4. Shrink-to-fit definition or helpful lexicon-miss hint.
        const action_lo = layout_mod.DictActionBarLayout.compute(r, sw, sh);
        const body_bottom: u16 = if (!action_lo.color_bar.isEmpty())
            action_lo.color_bar.y -| 4
        else if (!action_lo.bar.isEmpty())
            action_lo.bar.y -| 4
        else
            r.bottom() -| 10;
        const body_y: u16 = r.y +| hdr_h +| 8;
        if (body_bottom > body_y + 14) {
            _ = ui_gfx.drawTextWrapped(
                ctx.surf,
                ctx.font(.book_body),
                ui_gfx.Rect.init(r.x +| 16, body_y, r.w -| 32, body_bottom -| body_y),
                self.bodyText(),
                .left,
                if (self.entry.found) ctx.theme.ink else ctx.theme.muted,
                ctx.theme.bg,
                4,
            );
        }

        // 4b. Highlight color selector pills (all 6 HighlightColor variants).
        if (!action_lo.color_bar.isEmpty()) {
            ctx.surf.hline(r.x +| 2, action_lo.color_bar.y, r.w -| 4, ctx.theme.border);
            const color_labels = [_][]const u8{ "Yel", "Blu", "Pnk", "Grn", "Org", "Und" };
            for (layout_mod.DictActionBarLayout.color_choices, action_lo.color_pills, 0..) |col, cp_r, ci| {
                if (cp_r.isEmpty()) continue;
                const active = self.selected_color == col;
                ui_gfx.drawPill(
                    ctx.surf,
                    cp_r,
                    ctx.font(.caption),
                    color_labels[ci],
                    active,
                    if (active) ctx.theme.accent else ctx.theme.border_strong,
                    if (active) ctx.theme.accent_fg else ctx.theme.bg,
                );
            }
        }

        // 4b. Dedicated `+ Vocab` pill in header (RA8FW-2411).
        if (!action_lo.vocab_pill.isEmpty()) {
            ui_gfx.drawPill(ctx.surf, action_lo.vocab_pill, ctx.font(.caption), "+ Vocab", false, ctx.theme.accent, ctx.theme.surface);
        }

        // 5. Integrated 1px internal divider + 4 action buttons (`Note` ALWAYS visible!).
        if (!action_lo.bar.isEmpty()) {
            ctx.surf.hline(r.x +| 2, action_lo.bar.y, r.w -| 4, ctx.theme.border);
            const labels = if (self.entry.found)
                [_][]const u8{ "Highlight", "Note", "+Span", "Close" }
            else
                [_][]const u8{ "Translate", "Highlight", "Note", "Close" };
            for (labels, action_lo.pills, 0..) |lbl, pill_r, idx| {
                if (pill_r.isEmpty()) continue;
                const filled = (idx == 0);
                ui_gfx.drawPill(
                    ctx.surf,
                    pill_r,
                    ctx.font(.caption),
                    lbl,
                    filled,
                    if (filled) ctx.theme.accent else ctx.theme.border_strong,
                    if (filled) ctx.theme.accent_fg else ctx.theme.bg,
                );
            }
        }

        // 6. Anchor caret pointing cleanly toward the tapped word.
        if (self.caret_x >= r.x +| 20 and self.caret_x +| 20 <= r.right()) {
            drawAnchorCaret(ctx, r, self.caret_x, self.placed_above);
        }
        return true;
    }

    /// Backwards-compatible `fw_os.Canvas` render wrapper (E-Paper light theme).
    pub fn render(self: *const DictPopup, canvas: *os.Canvas) bool {
        var surf = ui_gfx.Surface.fromFwOsCanvas(canvas);
        const ok = self.renderCtx(.{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
        surf.commitToFwOsCanvas(canvas);
        return ok;
    }

    fn lookupWithStemming(self: *const DictPopup, norm: []const u8) DictEntry {
        if (self.lookupExact(norm)) |hit| return hit;

        // Morphological inflection fallback (-ies -> -y, -es, -s, -ing, -ed, -er, -est, -ly).
        var stem_buf: [max_word_len]u8 = @splat(0);
        if (norm.len > 4 and std.mem.endsWith(u8, norm, "ies")) {
            const base = norm.len - 3;
            @memcpy(stem_buf[0..base], norm[0..base]);
            stem_buf[base] = 'y';
            if (self.lookupExact(stem_buf[0 .. base + 1])) |hit| return markStemmed(hit);
        }

        const suffixes = [_][]const u8{ "ing", "ed", "es", "s", "er", "est", "ly" };
        for (suffixes) |suf| {
            if (norm.len > suf.len + 2 and std.mem.endsWith(u8, norm, suf)) {
                const stem = norm[0 .. norm.len - suf.len];
                if (self.lookupExact(stem)) |hit| return markStemmed(hit);
                // Try restoring silent 'e' (e.g., "resolving" -> "resolve", "resolved" -> "resolve").
                if (stem.len + 1 <= stem_buf.len) {
                    @memcpy(stem_buf[0..stem.len], stem);
                    stem_buf[stem.len] = 'e';
                    if (self.lookupExact(stem_buf[0 .. stem.len + 1])) |hit| return markStemmed(hit);
                }
            }
        }

        var miss = DictEntry{ .found = false };
        miss.headword_len = copyTrunc(&miss.headword_buf, norm);
        return miss;
    }

    fn lookupExact(self: *const DictPopup, word: []const u8) ?DictEntry {
        if (self.backend) |b| {
            if (b.lookup(word)) |hit| return hit;
        }
        // Binary search over sorted BUILTIN_LEXICON.
        var lo: usize = 0;
        var hi: usize = builtin_lexicon.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, word, builtin_lexicon[mid].word)) {
                .eq => {
                    const item = builtin_lexicon[mid];
                    return DictEntry.fromSlices(item.word, item.pos, item.def, false);
                },
                .lt => hi = mid,
                .gt => lo = mid + 1,
            }
        }
        return null;
    }

    fn pushHistory(self: *DictPopup, word: []const u8) void {
        if (self.history_depth < max_history) {
            self.history_lens[self.history_depth] = copyTrunc(&self.history[self.history_depth], word);
            self.history_depth += 1;
            return;
        }
        for (0..max_history - 1) |i| {
            self.history[i] = self.history[i + 1];
            self.history_lens[i] = self.history_lens[i + 1];
        }
        self.history_lens[max_history - 1] = copyTrunc(&self.history[max_history - 1], word);
    }
};

fn markStemmed(entry: DictEntry) DictEntry {
    var out = entry;
    out.was_stemmed = true;
    return out;
}

fn normalizeWord(raw: []const u8, out: []u8) []const u8 {
    var s: usize = 0;
    var e: usize = raw.len;
    while (s < e and !std.ascii.isAlphabetic(raw[s])) : (s += 1) {}
    while (e > s and !std.ascii.isAlphabetic(raw[e - 1])) : (e -= 1) {}
    const n = @min(e - s, out.len);
    for (0..n) |i| {
        out[i] = std.ascii.toLower(raw[s + i]);
    }
    return out[0..n];
}

const PlacedPopup = struct {
    rect: os.Rect,
    caret_x: u16,
    placed_above: bool,
};

fn estimateWrappedLines(font: ui_gfx.FontId, text: []const u8, max_w: u16) u16 {
    if (text.len == 0 or max_w < 24) return 1;
    var lines: u16 = 1;
    var pen_w: u32 = 0;
    const sp_w: u32 = @max(ui_gfx.measureText(font, " "), 4);
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            lines +|= 1;
            pen_w = 0;
            i += 1;
            continue;
        }
        while (i < text.len and text[i] == ' ') : (i += 1) {}
        const ws = i;
        while (i < text.len and text[i] != ' ' and text[i] != '\n') : (i += 1) {}
        if (i == ws) continue;
        const ww: u32 = ui_gfx.measureText(font, text[ws..i]);
        if (pen_w > 0 and pen_w + sp_w + ww > max_w) {
            lines +|= 1;
            pen_w = ww;
        } else {
            pen_w += (if (pen_w > 0) sp_w else 0) + ww;
        }
    }
    return @min(lines, 5);
}

fn computeUnifiedPopupRect(word_rect: os.Rect, body_text: []const u8, vp_w: u16, vp_h: u16) PlacedPopup {
    const pw: u16 = @min(vp_w -| 48, 600);
    if (pw < 120 or vp_h < 180) return .{ .rect = os.Rect.init(0, 0, 0, 0), .caret_x = 0, .placed_above = false };

    const body_font = ui_gfx.Theme.epaper_light.font(.book_body);
    const body_lh: u16 = @max(ui_gfx.lineHeight(body_font), 20);
    const body_lines = estimateWrappedLines(body_font, body_text, pw -| 32);
    const body_h: u16 = @max(body_lines *| (body_lh +| 2) +| 10, 48);
    const max_ph: u16 = @min(vp_h -| 48, 292);
    const min_ph: u16 = @min(@as(u16, 176), max_ph);
    const ph: u16 = std.math.clamp(44 +| body_h +| 78, min_ph, max_ph);

    const clamped_wx: u16 = @min(word_rect.x, vp_w -| 1);
    const clamped_wy: u16 = @min(word_rect.y, vp_h -| 1);
    const clamped_ww: u16 = @min(word_rect.w, vp_w -| clamped_wx);
    const clamped_wh: u16 = @min(word_rect.h, vp_h -| clamped_wy);

    const word_cx: u16 = clamped_wx +| (clamped_ww / 2);
    const half_w: u16 = pw / 2;
    const raw_x: u16 = if (word_cx > half_w) word_cx - half_w else 24;
    const max_x: u16 = @max(vp_w -| (pw +| 24), 24);
    const x: u16 = std.math.clamp(raw_x, 24, max_x);

    // >= 14px clearance below word_rect.bottom() (4px descender margin + 10px caret height).
    const clearance: u16 = 14;
    const word_bot: u16 = clamped_wy +| clamped_wh;
    const below_y: u16 = word_bot +| clearance;
    const max_y: u16 = vp_h -| (ph +| 20);
    var y: u16 = undefined;
    var placed_above = false;
    if (@as(u32, below_y) + ph + 20 <= vp_h) {
        y = below_y;
    } else if (clamped_wy >= ph +| clearance +| 16) {
        y = @min(clamped_wy - (ph +| clearance), max_y);
        placed_above = true;
    } else {
        y = @min(below_y, max_y);
    }

    const lo_cx: u16 = x +| 28;
    const hi_cx: u16 = @max(x +| pw -| 28, lo_cx);
    const caret_x = std.math.clamp(word_cx, lo_cx, hi_cx);
    return .{
        .rect = os.Rect.init(x, y, pw, ph),
        .caret_x = caret_x,
        .placed_above = placed_above,
    };
}

fn drawAnchorCaret(ctx: ui_gfx.RenderCtx, card: ui_gfx.Rect, cx: u16, placed_above: bool) void {
    const ch: u16 = 10;
    const fill_col = if (placed_above) ctx.theme.bg else ctx.theme.surface;
    const sh = ctx.surf.height();
    if (!placed_above) {
        if (card.y < ch + 2) return;
        const tip_y: u16 = card.y - ch;
        // White halo behind caret + filled triangle merging seamlessly into header band.
        var row: u16 = 0;
        while (row <= ch) : (row += 1) {
            const yy = tip_y + row;
            const hw: u16 = row;
            ctx.surf.hline(cx -| (hw +| 3), yy, (hw +| 3) * 2 + 1, ctx.theme.bg);
        }
        row = 1;
        while (row <= ch + 1) : (row += 1) {
            const yy = tip_y + row;
            const hw: u16 = if (row > 0) row - 1 else 0;
            if (hw > 0) ctx.surf.hline(cx -| hw, yy, hw * 2 + 1, fill_col);
        }
        // Erase top card border across caret base, then draw AA legs.
        ctx.surf.hline(cx -| (ch - 1), card.y, (ch - 1) * 2 + 1, fill_col);
        ctx.surf.hline(cx -| (ch - 1), card.y +| 1, (ch - 1) * 2 + 1, fill_col);
        ui_gfx.drawLineAA(ctx.surf, @intCast(cx), @intCast(tip_y), @intCast(cx -| ch), @intCast(card.y), 2, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawLineAA(ctx.surf, @intCast(cx), @intCast(tip_y), @intCast(cx +| ch), @intCast(card.y), 2, ctx.theme.border_strong, ctx.theme.bg);
    } else {
        const base_y: u16 = card.bottom() -| 1;
        if (@as(u32, base_y) + ch + 2 >= sh) return;
        const tip_y: u16 = base_y + ch;
        var row: u16 = 0;
        while (row <= ch) : (row += 1) {
            const yy = base_y + row;
            const hw: u16 = ch - row;
            ctx.surf.hline(cx -| (hw +| 3), yy, (hw +| 3) * 2 + 1, ctx.theme.bg);
        }
        row = 0;
        while (row < ch) : (row += 1) {
            const yy = base_y + row;
            const hw: u16 = ch - row - 1;
            ctx.surf.hline(cx -| hw, yy, hw * 2 + 1, fill_col);
        }
        ctx.surf.hline(cx -| (ch - 1), base_y -| 1, (ch - 1) * 2 + 1, fill_col);
        ui_gfx.drawLineAA(ctx.surf, @intCast(cx), @intCast(tip_y), @intCast(cx -| ch), @intCast(base_y), 2, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawLineAA(ctx.surf, @intCast(cx), @intCast(tip_y), @intCast(cx +| ch), @intCast(base_y), 2, ctx.theme.border_strong, ctx.theme.bg);
    }
}

pub const WordHit = struct {
    word: []const u8,
    rect: ui_gfx.Rect,
};

pub fn hitTestProseWord(ctrl: *const controller_mod.ReaderController, tap_x: u16, tap_y: u16, out: *[48]u8) ?[]const u8 {
    return if (hitTestProseWordRect(ctrl, tap_x, tap_y, out)) |h| h.word else null;
}

/// Hit-tests `(tap_x, tap_y)` against rendered prose lines, returning both the cleaned word and its exact rect.
pub noinline fn hitTestProseWordRect(ctrl: *const controller_mod.ReaderController, tap_x: u16, tap_y: u16, out: *[48]u8) ?WordHit {
    if (!ctrl.engine.book_open or ctrl.engine.mode != .paged_reflow or ctrl.page_line_count == 0) return null;
    const w = @max(ctrl.engine.viewport_w, 1);
    const h = @max(ctrl.engine.viewport_h, 1);
    const lo = layout_mod.ReadingLayout.computeForSettings(w, h, ctrl.settings, ctrl.engine.rtl_active);
    const page = lo.page_rect;
    if (!page.contains(tap_x, tap_y) or page.w < 64 or page.h < 80) return null;

    const body_font = epub_mod.bodyFontForSettings(ctrl.settings.font_family, ctrl.settings.font_size_pt, ctrl.settings.font_bold);
    const serif_head = (ctrl.settings.font_family == .serif or ctrl.settings.font_family == .dyslexic or ctrl.settings.font_family == .cjk_mincho);
    const head_font: ui_gfx.FontId = if (serif_head) .serif_34 else ui_gfx.Theme.epaper_light.font(.book_heading);
    const pm = epub_mod.proseMetricsEx(page.w, body_font, ctrl.settings.font_size_pt, ctrl.settings.line_spacing_pct, ctrl.settings.para_spacing_px);
    const is_mono = ctrl.settings.font_family == .monospace;
    const is_bold = ctrl.settings.font_bold;
    const is_justified = ctrl.settings.isJustified();
    const text_x: u16 = page.x +| pm.pad_x;
    const text_w: u16 = pm.text_w;
    var y: u16 = page.y +| 32;
    const y_limit: u32 = @as(u32, page.y) + page.h -| 16;

    if (ctrl.chapterHeading().len > 0 and @as(u32, y) + 64 < y_limit) {
        const h_font = if (text_w >= 360) head_font else ui_gfx.Theme.epaper_light.font(.body);
        const h_lh = ui_gfx.lineHeight(h_font);
        const h_lines: u16 = if (ui_gfx.measureText(h_font, ctrl.chapterHeading()) > text_w) 2 else 1;
        y +|= h_lines *| (h_lh +| 4) +| 36;
    }

    for (ctrl.page_lines[0..ctrl.page_line_count], 0..) |*ln, li| {
        const txt = ln.text();
        if (txt.len == 0) continue;
        if (li == 0 and ln.is_paragraph_end and ctrl.chapterHeading().len > 0 and std.mem.endsWith(u8, ctrl.chapterHeading(), txt)) continue;
        const f_eff = if (ln.is_heading) head_font else body_font;
        const lh_eff = ui_gfx.lineHeight(f_eff);
        const step_eff: u16 = lh_eff +| (if (ln.is_heading) @as(u16, 4) else pm.line_gap);
        if (@as(u32, y) + lh_eff > y_limit) break;

        const row_bot: u16 = y +| step_eff +| (if (ln.is_paragraph_end) pm.para_gap else 0);
        if (tap_y >= y and tap_y < row_bot) {
            const line_indent: u16 = if (ln.is_indented and !ln.is_heading) pm.indent_px else 0;
            const lx: u16 = text_x +| line_indent;
            const avail_w: u16 = @max(text_w -| line_indent, 16);
            const line_mono = is_mono and !ln.is_heading;
            const line_bold = if (ln.is_heading) serif_head else is_bold;
            const sp_w: u16 = @max(epub_mod.measureProseText(f_eff, " ", line_mono, false), 1);
            var extra_sp: u16 = 0;
            if (is_justified and !ln.is_paragraph_end and !ln.is_heading) {
                const nat_w = epub_mod.measureProseText(f_eff, txt, line_mono, line_bold);
                var sp_cnt: usize = 0;
                for (txt) |b| {
                    if (b == ' ') sp_cnt += 1;
                }
                if (nat_w < avail_w and @as(u32, nat_w) >= (@as(u32, avail_w) * 76) / 100 and sp_cnt >= 2) {
                    const slack: usize = avail_w - nat_w;
                    if (slack * 10 <= sp_cnt * @as(usize, sp_w) * 12) extra_sp = @intCast(slack / sp_cnt);
                }
            }
            var pen: u16 = lx;
            var best: ?[]const u8 = null;
            var best_rect: ui_gfx.Rect = .{};
            var best_dist: u32 = std.math.maxInt(u32);
            var i: usize = 0;
            while (i < txt.len) {
                while (i < txt.len and txt[i] == ' ') : (i += 1) pen +|= sp_w +| extra_sp;
                const ws = i;
                while (i < txt.len and txt[i] != ' ') : (i += 1) {}
                if (i == ws) break;
                const word = txt[ws..i];
                const ww = epub_mod.measureProseText(f_eff, word, line_mono, line_bold);
                const dist: u32 = if (tap_x < pen) pen - tap_x else if (tap_x > pen +| ww) tap_x - (pen +| ww) else 0;
                if (dist < best_dist) {
                    best_dist = dist;
                    best = word;
                    const tb = trimWordPunctBounds(word);
                    const lead_w: u16 = if (tb.start > 0) epub_mod.measureProseText(f_eff, word[0..tb.start], line_mono, line_bold) else 0;
                    const core_w: u16 = if (tb.end > tb.start) epub_mod.measureProseText(f_eff, word[tb.start..tb.end], line_mono, line_bold) else ww;
                    best_rect = ui_gfx.Rect.init(pen +| lead_w, y, core_w, lh_eff);
                }
                pen +|= ww;
            }
            if (best) |raw_w| {
                if (cleanTappedWord(raw_w, out)) |cleaned| return .{ .word = cleaned, .rect = best_rect };
            }
        }
        y = row_bot +| (if (ln.is_heading) @as(u16, 10) else 0);
    }
    return null;
}

fn isAsciiWordPunct(c: u8) bool {
    return switch (c) {
        ',', '.', ';', ':', '"', '\'', '(', ')', '[', ']', '{', '}', '!', '?', '-', '_' => true,
        else => false,
    };
}

fn matchUtf8PunctPrefix(s: []const u8) usize {
    if (s.len >= 3 and s[0] == 0xE2 and s[1] == 0x80) {
        // Curly quotes (U+2018..U+201D), en/em dashes (U+2013/2014), ellipsis (U+2026).
        if (s[2] == 0x98 or s[2] == 0x99 or s[2] == 0x9C or s[2] == 0x9D or s[2] == 0x93 or s[2] == 0x94 or s[2] == 0xA6) return 3;
    }
    if (s.len >= 2 and s[0] == 0xC2 and (s[1] == 0xAB or s[1] == 0xBB)) return 2;
    return 0;
}

fn matchUtf8PunctSuffix(s: []const u8) usize {
    if (s.len >= 3 and s[s.len - 3] == 0xE2 and s[s.len - 2] == 0x80) {
        const b = s[s.len - 1];
        if (b == 0x98 or b == 0x99 or b == 0x9C or b == 0x9D or b == 0x93 or b == 0x94 or b == 0xA6) return 3;
    }
    if (s.len >= 2 and s[s.len - 2] == 0xC2 and (s[s.len - 1] == 0xAB or s[s.len - 1] == 0xBB)) return 2;
    return 0;
}

fn trimWordPunctBounds(raw: []const u8) struct { start: usize, end: usize } {
    var s: usize = 0;
    var e: usize = raw.len;
    while (s < e) {
        if (isAsciiWordPunct(raw[s])) {
            s += 1;
            continue;
        }
        const n = matchUtf8PunctPrefix(raw[s..e]);
        if (n > 0) {
            s += n;
            continue;
        }
        break;
    }
    while (e > s) {
        if (isAsciiWordPunct(raw[e - 1])) {
            e -= 1;
            continue;
        }
        const n = matchUtf8PunctSuffix(raw[s..e]);
        if (n > 0) {
            e -= n;
            continue;
        }
        break;
    }
    return .{ .start = s, .end = e };
}

fn cleanTappedWord(raw: []const u8, out: *[48]u8) ?[]const u8 {
    var s: usize = 0;
    var e: usize = raw.len;
    while (s < e and !std.ascii.isAlphabetic(raw[s])) : (s += 1) {}
    while (e > s and !std.ascii.isAlphabetic(raw[e - 1])) : (e -= 1) {}
    if (s >= e) return null;
    const n = @min(e - s, out.len);
    @memcpy(out[0..n], raw[s .. s + n]);
    return out[0..n];
}

const copyTrunc = ui_gfx.copyUtf8Trunc;

test "dict_popup exact lookup, stemming, punctuation strip, history, and external backend" {
    var popup = DictPopup.init(null);

    // Punctuation + uppercase normalization -> exact hit.
    try std.testing.expect(popup.openForWord("\"Solitude,\"", 500, 600, 1072, 1448));
    try std.testing.expect(popup.visible);
    try std.testing.expectEqualStrings("solitude", popup.entry.headword());
    try std.testing.expect(!popup.entry.was_stemmed);

    // Stemmed inflections: "monsters" -> "monster", "wandering" -> "wander", "resolved" -> "resolve".
    try std.testing.expect(popup.openForWord("Monsters!", 500, 600, 1072, 1448));
    try std.testing.expectEqualStrings("monster", popup.entry.headword());
    try std.testing.expect(popup.entry.was_stemmed);

    try std.testing.expect(popup.openForWord("resolving", 500, 600, 1072, 1448));
    try std.testing.expectEqualStrings("resolve", popup.entry.headword());
    try std.testing.expect(popup.entry.was_stemmed);

    // History back steps through "monsters" -> "solitude".
    try std.testing.expect(popup.historyBack());
    try std.testing.expectEqualStrings("monster", popup.entry.headword());
    try std.testing.expect(popup.historyBack());
    try std.testing.expectEqualStrings("solitude", popup.entry.headword());

    // Miss returns graceful not-found state.
    try std.testing.expect(!popup.openForWord("qwertyxyz", 100, 100, 1072, 1448));
    try std.testing.expect(popup.visible);
    try std.testing.expect(!popup.entry.found);

    // External backend overrides built-in lexicon.
    const MockDict = struct {
        fn lookup(_: *anyopaque, word: []const u8) ?DictEntry {
            if (std.mem.eql(u8, word, "melange")) {
                return DictEntry.fromSlices("melange", .noun, "The geriatric spice of Arrakis.", false);
            }
            return null;
        }
    };
    var dummy: u8 = 0;
    popup.setBackend(.{ .ctx = &dummy, .lookup_fn = MockDict.lookup });
    try std.testing.expect(popup.openForWord("melange", 200, 1200, 1072, 1448));
    try std.testing.expectEqualStrings("melange", popup.entry.headword());

    // Tap outside dismisses popup.
    try std.testing.expect(popup.handleTap(1, 1));
    try std.testing.expect(!popup.visible);
}

test "dict_popup renders cleanly inside 1072x1448 fw_os.Canvas without OOB draws" {
    const fb_len: usize = (@as(usize, os.DISPLAY_WIDTH) * @as(usize, os.DISPLAY_HEIGHT)) / 2;
    const fb = try std.testing.allocator.alloc(u8, fb_len);
    defer std.testing.allocator.free(fb);

    var dirty = os.DirtyTracker.init(os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT, 16);
    var canvas = os.Canvas{
        .pixels = fb,
        .fb_width = os.DISPLAY_WIDTH,
        .fb_height = os.DISPLAY_HEIGHT,
        .format = .gray4_packed,
        .viewport = os.Rect.init(0, 0, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT),
        .dirty = &dirty,
    };
    canvas.clear(os.WHITE);

    var popup = DictPopup.init(null);
    _ = popup.openForWord("glacier", 980, 1380, os.DISPLAY_WIDTH, os.DISPLAY_HEIGHT);
    try std.testing.expect(@as(u32, popup.bounds.x) + @as(u32, popup.bounds.w) <= os.DISPLAY_WIDTH);
    try std.testing.expect(@as(u32, popup.bounds.y) + @as(u32, popup.bounds.h) <= os.DISPLAY_HEIGHT);
    try std.testing.expect(popup.render(&canvas));
}

test "dict_popup unified card shrink-to-fit height, descender clearance, and lexicon-miss hint" {
    var popup = DictPopup.init(null);
    const wrect = os.Rect.init(280, 220, 68, 28);
    const found = popup.openForWordAtRect("book", wrect, 1072, 1408);
    try std.testing.expect(!found);
    try std.testing.expect(popup.visible);
    // Shrink-to-fit height (min_h 160, no giant blank void) and >= 10px descender clearance.
    try std.testing.expect(popup.bounds.h >= 160 and popup.bounds.h <= 210);
    try std.testing.expect(popup.bounds.y >= wrect.y + wrect.h + 10);
    try std.testing.expect(std.mem.indexOf(u8, popup.bodyText(), "Translate") != null);

    var fb: [1072 * 1408 / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(1072, 1408, &fb, .gray4);
    try std.testing.expect(popup.renderCtx(.{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light }));
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    // Trailing comma + curly right quote trimmed cleanly from highlighted word bounds.
    const tb = trimWordPunctBounds("book,\xE2\x80\x9D");
    try std.testing.expectEqualStrings("book", "book,\xE2\x80\x9D"[tb.start..tb.end]);
    const tb2 = trimWordPunctBounds("\xE2\x80\x9CWhat?!");
    try std.testing.expectEqualStrings("What", "\xE2\x80\x9CWhat?!"[tb2.start..tb2.end]);
}

test "dict_popup highlight color selection renders cleanly with zero OOB" {
    var popup = DictPopup.init(null);
    try std.testing.expectEqual(annotations_mod.HighlightColor.yellow, popup.selected_color);
    _ = popup.openForWord("solitude", 400, 300, 1072, 1408);
    popup.setSelectedColor(.blue);
    try std.testing.expectEqual(annotations_mod.HighlightColor.blue, popup.selected_color);

    var fb: [1072 * 1408 / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(1072, 1408, &fb, .gray4);
    try std.testing.expect(popup.renderCtx(.{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light }));
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
