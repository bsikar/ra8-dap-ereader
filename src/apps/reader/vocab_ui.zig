//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Vocabulary & Anki Flashcard Review modal UI wired to `VocabStore`
//! (`nextUnmastered`, `recordReview`, `stats`, `exportAnkiTsv`), plus
//! surrounding-sentence context capture from `ReaderController.page_lines`.
//! Pure freestanding zero-heap Zig.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const vocab_mod = @import("vocab_builder.zig");

pub const Rect = ui_gfx.Rect;
pub const RenderCtx = ui_gfx.RenderCtx;

pub const VocabReviewAction = enum(u8) {
    none = 0,
    closed = 1,
    revealed = 2,
    reviewed_again = 3,
    reviewed_mastered = 4,
    export_requested = 5,
};

pub const VocabReviewLayout = struct {
    modal: Rect,
    header: Rect,
    close_btn: Rect,
    stats_pill: Rect,
    card: Rect,
    reveal_btn: Rect,
    again_btn: Rect,
    mastered_btn: Rect,
    export_btn: Rect,

    pub fn compute(w: u16, h: u16) VocabReviewLayout {
        const mw: u16 = @min(w -| 48, 860);
        const mh: u16 = @min(h -| 120, 760);
        const mx: u16 = (w -| mw) / 2;
        const my: u16 = (h -| mh) / 2;
        const modal = Rect.init(mx, my, mw, mh);
        const header = Rect.init(modal.x +| 2, modal.y +| 2, modal.w -| 4, 58);
        const close_btn = Rect.init(header.right() -| 56, header.y +| 9, 44, 40);
        const stats_pill = Rect.init(header.right() -| 246, header.y +| 11, 180, 36);
        const body_y = header.bottom() +| 16;
        const btn_h: u16 = 48;
        const export_btn = Rect.init(modal.x +| 24, modal.bottom() -| (btn_h +| 18), modal.w -| 48, btn_h);
        const act_y = export_btn.y -| (btn_h +| 12);
        const act_band = Rect.init(modal.x +| 24, act_y, modal.w -| 48, btn_h);
        const again_btn = act_band.gridCell(2, 1, 0, 0, 14, 0);
        const mastered_btn = act_band.gridCell(2, 1, 1, 0, 14, 0);
        const reveal_btn = act_band;
        const card_h = act_y -| (body_y +| 14);
        const card = Rect.init(modal.x +| 24, body_y, modal.w -| 48, card_h);
        return .{
            .modal = modal,
            .header = header,
            .close_btn = close_btn,
            .stats_pill = stats_pill,
            .card = card,
            .reveal_btn = reveal_btn,
            .again_btn = again_btn,
            .mastered_btn = mastered_btn,
            .export_btn = export_btn,
        };
    }
};

pub const VocabReviewState = struct {
    active_index: ?usize = null,
    answer_revealed: bool = false,
    session_reviewed: u16 = 0,
    session_mastered: u16 = 0,

    pub fn open(self: *VocabReviewState, store: *const vocab_mod.VocabStore) void {
        self.answer_revealed = false;
        self.active_index = store.nextUnmastered(null);
        if (self.active_index == null and store.count > 0) {
            self.active_index = 0;
        }
    }

    pub fn currentEntry(self: *const VocabReviewState, store: *const vocab_mod.VocabStore) ?*const vocab_mod.VocabEntry {
        const idx = self.active_index orelse return null;
        if (idx >= store.count) return null;
        return &store.entries[idx];
    }

    pub fn handleTap(self: *VocabReviewState, store: *vocab_mod.VocabStore, w: u16, h: u16, x: u16, y: u16) VocabReviewAction {
        const lo = VocabReviewLayout.compute(w, h);
        if (!lo.modal.contains(x, y) or lo.close_btn.contains(x, y)) {
            return .closed;
        }
        if (lo.export_btn.contains(x, y)) {
            return .export_requested;
        }
        const entry = self.currentEntry(store) orelse return .none;
        if (!self.answer_revealed) {
            if (lo.reveal_btn.contains(x, y) or lo.card.contains(x, y)) {
                self.answer_revealed = true;
                return .revealed;
            }
            return .none;
        }
        if (lo.again_btn.contains(x, y)) {
            store.recordReview(entry.word(), false) catch {};
            self.session_reviewed +|= 1;
            self.answer_revealed = false;
            self.active_index = store.nextUnmastered(self.active_index);
            return .reviewed_again;
        }
        if (lo.mastered_btn.contains(x, y)) {
            store.recordReview(entry.word(), true) catch {};
            self.session_reviewed +|= 1;
            self.session_mastered +|= 1;
            self.answer_revealed = false;
            self.active_index = store.nextUnmastered(self.active_index);
            return .reviewed_mastered;
        }
        return .none;
    }

    pub fn render(self: *const VocabReviewState, store: ?*const vocab_mod.VocabStore, ctx: RenderCtx) u32 {
        var ops: u32 = 0;
        const w = ctx.surf.width();
        const h = ctx.surf.height();
        const lo = VocabReviewLayout.compute(w, h);
        if (lo.modal.w < 160 or lo.modal.h < 180) return ops;

        ui_gfx.drawCardElevated(ctx.surf, lo.modal, @min(ctx.theme.radius_card, 14), ctx.theme.bg, ctx.theme.border_strong, 2);
        ctx.surf.fillRect(lo.header, ctx.theme.surface);
        ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.header.x +| 18, lo.header.y +| 12, lo.header.w -| 270, 34), "Vocabulary Review", .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawPill(ctx.surf, lo.close_btn, ctx.font(.caption), "X", false, ctx.theme.border_strong, ctx.theme.bg);

        const st: vocab_mod.ReviewStats = if (store) |st_p| st_p.stats() else .{};
        var sb: [36]u8 = undefined;
        var sw = ui_gfx.fmt.SliceWriter.init(&sb);
        sw.writeUint(st.mastered);
        sw.writeSlice("/");
        sw.writeUint(st.total);
        sw.writeSlice(" mastered");
        ui_gfx.drawPill(ctx.surf, lo.stats_pill, ctx.font(.caption), sw.written(), false, ctx.theme.border_strong, ctx.theme.bg);
        ops += 5;

        ui_gfx.drawCardElevated(ctx.surf, lo.card, 10, ctx.theme.surface, ctx.theme.border_strong, 1);
        ops += 1;

        const cur_entry = if (store) |st_p| self.currentEntry(st_p) else null;
        if (cur_entry) |entry| {
            const inner = lo.card.insetXY(22, 18);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.heading), Rect.init(inner.x, inner.y, inner.w, 46), entry.word(), .center, ctx.theme.ink, ctx.theme.surface);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(inner.x, inner.y +| 50, inner.w, 24), entry.pos.abbrev(), .center, ctx.theme.muted, ctx.theme.surface);
            ops += 2;

            if (entry.contextSnippet().len > 0) {
                const ctx_r = Rect.init(inner.x, inner.y +| 86, inner.w, 72);
                _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), ctx_r, entry.contextSnippet(), .center, ctx.theme.muted, ctx.theme.surface, 3);
                ops += 1;
            }

            if (self.answer_revealed) {
                ctx.surf.hline(inner.x, inner.y +| 170, inner.w, ctx.theme.border);
                const def_y = inner.y +| 184;
                const def_h = inner.bottom() -| (def_y +| 28);
                if (def_h >= 24) {
                    _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), Rect.init(inner.x, def_y, inner.w, def_h), entry.definition(), .left, ctx.theme.ink, ctx.theme.surface, 5);
                }
                if (entry.bookTitle().len > 0) {
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(inner.x, inner.bottom() -| 24, inner.w, 22), entry.bookTitle(), .left, ctx.theme.muted, ctx.theme.surface);
                }
                ui_gfx.drawPill(ctx.surf, lo.again_btn, ctx.font(.body), "Review Again", false, ctx.theme.border_strong, ctx.theme.surface);
                ui_gfx.drawPill(ctx.surf, lo.mastered_btn, ctx.font(.body), "Mastered", true, ctx.theme.accent, ctx.theme.accent_fg);
                ops += 4;
            } else {
                ui_gfx.drawPill(ctx.surf, lo.reveal_btn, ctx.font(.body), "Show Definition", true, ctx.theme.accent, ctx.theme.accent_fg);
                ops += 1;
            }
        } else {
            const empty_store = if (store) |st_p| st_p.count == 0 else true;
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.card, if (empty_store) "No saved words yet. Long-press a word and tap + Vocab." else "All cards mastered!", .center, ctx.theme.muted, ctx.theme.surface);
            ops += 1;
        }

        ui_gfx.drawPill(ctx.surf, lo.export_btn, ctx.font(.body), "Export Anki TSV (/VOCAB/ANKI.TSV)", false, ctx.theme.border_strong, ctx.theme.surface);
        ops += 1;
        return ops;
    }
};

/// Captures the surrounding sentence around `word` from `page_lines` into `out`
/// (up to `vocab_mod.max_context_len` bytes, UTF-8 safe).
pub fn extractSentenceContext(page_lines: anytype, line_count: usize, word: []const u8, out: []u8) []const u8 {
    if (out.len == 0 or line_count == 0 or word.len == 0) return "";
    // Concatenate visible lines (bounded) to locate the sentence containing `word`.
    var flat: [1024]u8 = undefined;
    var flen: usize = 0;
    const n = @min(line_count, page_lines.len);
    for (0..n) |i| {
        const txt = page_lines[i].text();
        if (txt.len == 0) continue;
        if (flen > 0 and flen < flat.len) {
            flat[flen] = ' ';
            flen += 1;
        }
        const take = @min(txt.len, flat.len - flen);
        @memcpy(flat[flen .. flen + take], txt[0..take]);
        flen += take;
        if (flen >= flat.len) break;
    }
    const hay = flat[0..flen];
    const hit_pos = indexOfIgnoreCase(hay, word) orelse {
        // Fallback: first non-empty line.
        const first = page_lines[0].text();
        const k = ui_gfx.font.copyUtf8TruncUsize(out, first);
        return out[0..k];
    };

    var start = hit_pos;
    while (start > 0) {
        const prev = hay[start - 1];
        if (prev == '.' or prev == '!' or prev == '?' or prev == '\n') break;
        start -= 1;
    }
    while (start < hit_pos and hay[start] == ' ') : (start += 1) {}

    var end = @min(hit_pos + word.len, hay.len);
    while (end < hay.len) : (end += 1) {
        const ch = hay[end];
        if (ch == '.' or ch == '!' or ch == '?' or ch == '\n') {
            end += 1;
            break;
        }
    }
    const sentence = std.mem.trim(u8, hay[start..end], " \t\r\n");
    const cap = @min(out.len, vocab_mod.max_context_len);
    const copied = ui_gfx.font.copyUtf8TruncUsize(out[0..cap], sentence);
    return out[0..copied];
}

fn indexOfIgnoreCase(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > hay.len) return null;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var ok = true;
        for (0..needle.len) |j| {
            if (std.ascii.toLower(hay[i + j]) != std.ascii.toLower(needle[j])) {
                ok = false;
                break;
            }
        }
        if (ok) return i;
    }
    return null;
}

test "vocab_ui flashcard review advances cards and extracts sentence context" {
    var store = vocab_mod.VocabStore.init();
    _ = try store.addOrUpdate(.{ .word = "ephemeral", .pos = .adjective, .definition = "Lasting a very short time.", .book_title = "Essays", .context_snippet = "Ephemeral clouds drifted by." });
    _ = try store.addOrUpdate(.{ .word = "laconic", .pos = .adjective, .definition = "Using very few words.", .book_title = "Essays", .context_snippet = "His laconic reply ended debate." });

    var ui = VocabReviewState{};
    ui.open(&store);
    try std.testing.expectEqual(@as(?usize, 0), ui.active_index);
    const lo = VocabReviewLayout.compute(1072, 1448);

    // Tap reveal then mastered.
    try std.testing.expectEqual(VocabReviewAction.revealed, ui.handleTap(&store, 1072, 1448, lo.reveal_btn.x + 10, lo.reveal_btn.y + 10));
    try std.testing.expectEqual(VocabReviewAction.reviewed_mastered, ui.handleTap(&store, 1072, 1448, lo.mastered_btn.x + 10, lo.mastered_btn.y + 10));
    try std.testing.expectEqual(@as(usize, 1), store.stats().mastered);
    try std.testing.expectEqual(@as(?usize, 1), ui.active_index);

    // Render smoke check.
    var fb: [(600 * 800) / 2]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(600, 800, &fb, .gray4);
    const ops = ui.render(&store, .{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light });
    try std.testing.expect(ops >= 5);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);

    // Sentence context capture.
    const FakeLine = struct {
        s: []const u8,
        pub fn text(self: *const @This()) []const u8 {
            return self.s;
        }
    };
    const lines = [_]FakeLine{
        .{ .s = "The morning was quiet." },
        .{ .s = "An ephemeral mist clung to the hills." },
        .{ .s = "Then the sun rose." },
    };
    var cbuf: [128]u8 = undefined;
    const ctx = extractSentenceContext(&lines, lines.len, "ephemeral", &cbuf);
    try std.testing.expectEqualStrings("An ephemeral mist clung to the hills.", ctx);
}
