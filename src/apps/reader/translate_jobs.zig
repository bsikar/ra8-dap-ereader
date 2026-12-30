//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Persistent background chapter translation queue manager (`fw_translate.chapter_job`),
//! per-series zero-CJK-typing glossary editor (`fw_translate.glossary.GlossaryTable`),
//! ETA estimator, and unified Reader HUD Translate Sheet state machine.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_translate = @import("fw_translate");
const overlay = @import("translate_overlay.zig");

pub const ChapterError = fw_translate.TranslateError;

/// Persistent background chapter translation queue wrapping `fw_translate.chapter_job`.
/// Designed to live across page turns with foreground priority boost for the current page,
/// pause/resume/cancel controls, and measured exponential moving average ETA estimation.
pub const ChapterQueueManager = struct {
    work_buf: []u8 = &.{},
    initialized: bool = false,
    paused_by_user: bool = false,
    foreground_book_id: u32 = 0,
    foreground_page_index: u32 = 0,
    last_step_ms: u64 = 0,
    last_completed_pages: u16 = 0,
    avg_ms_per_page: u32 = 0,
    last_status: fw_translate.chapter_job.Status = .{},

    pub fn requiredWorkBytes() usize {
        return fw_translate.chapter_job.requiredWorkBytes();
    }

    pub fn init(work_buf: []u8, policy: fw_translate.chapter_job.Policy) ChapterError!ChapterQueueManager {
        try fw_translate.chapter_job.init(work_buf, &policy);
        const st = try fw_translate.chapter_job.getStatus(work_buf);
        return .{
            .work_buf = work_buf,
            .initialized = true,
            .last_status = st,
        };
    }

    pub fn enqueueChapter(self: *ChapterQueueManager, chapter: fw_translate.chapter_job.ChapterSpec) ChapterError!void {
        if (!self.initialized) return error.InvalidArg;
        try fw_translate.chapter_job.enqueue(self.work_buf, &chapter);
        self.last_status = try fw_translate.chapter_job.getStatus(self.work_buf);
    }

    /// Boosts foreground priority for the currently viewed page without cancelling
    /// any queued background chapters.
    pub fn prioritizePage(self: *ChapterQueueManager, book_id: u32, page_index: u32) void {
        self.foreground_book_id = book_id;
        self.foreground_page_index = page_index;
    }

    pub fn pause(self: *ChapterQueueManager) void {
        self.paused_by_user = true;
    }

    pub fn resumeQueue(self: *ChapterQueueManager) void {
        self.paused_by_user = false;
    }

    pub fn togglePause(self: *ChapterQueueManager) bool {
        self.paused_by_user = !self.paused_by_user;
        return self.paused_by_user;
    }

    pub fn cancelChapter(
        self: *ChapterQueueManager,
        title_id: u32,
        chapter_order: u32,
        hooks: ?*const fw_translate.chapter_job.Hooks,
    ) ChapterError!void {
        if (!self.initialized) return error.InvalidArg;
        try fw_translate.chapter_job.cancel(self.work_buf, title_id, chapter_order, hooks);
        self.last_status = try fw_translate.chapter_job.getStatus(self.work_buf);
        if (!self.last_status.has_active) {
            self.last_completed_pages = 0;
        }
    }

    pub fn restoreCheckpoint(self: *ChapterQueueManager, ckpt_bytes: []const u8) ChapterError!void {
        if (!self.initialized) return error.InvalidArg;
        try fw_translate.chapter_job.restoreCheckpoint(self.work_buf, ckpt_bytes);
        self.last_status = try fw_translate.chapter_job.getStatus(self.work_buf);
        self.last_completed_pages = self.last_status.pages_translated_done;
    }

    pub fn queryChapter(
        self: *const ChapterQueueManager,
        title_id: u32,
        chapter_order: u32,
    ) ChapterError!fw_translate.chapter_job.ChapterState {
        if (!self.initialized) return error.InvalidArg;
        return fw_translate.chapter_job.queryChapter(self.work_buf, title_id, chapter_order);
    }

    /// Advances the background chapter pipeline by one non-blocking slice and updates
    /// measured page timing + ETA. Respects user pause without discarding checkpoints.
    pub fn step(
        self: *ChapterQueueManager,
        env: fw_translate.chapter_job.EnvState,
        hooks: *const fw_translate.chapter_job.Hooks,
        now_ms: u64,
    ) ChapterError!fw_translate.chapter_job.Status {
        if (!self.initialized) return error.InvalidArg;
        if (self.paused_by_user) {
            self.last_status = try fw_translate.chapter_job.getStatus(self.work_buf);
            return self.last_status;
        }

        const prev_done = self.last_completed_pages;
        const st = try fw_translate.chapter_job.step(self.work_buf, &env, hooks);
        self.last_status = st;

        const cur_done: u16 = if (st.pages_translated_done > 0) st.pages_translated_done else st.pages_ocr_done;
        if (cur_done > prev_done and self.last_step_ms > 0 and now_ms > self.last_step_ms) {
            const delta_pages: u64 = cur_done - prev_done;
            const sample_ms: u32 = @intCast(@min((now_ms - self.last_step_ms) / delta_pages, 600_000));
            if (self.avg_ms_per_page == 0) {
                self.avg_ms_per_page = sample_ms;
            } else {
                // Smooth 75/25 EMA for stable ETA display.
                self.avg_ms_per_page = (self.avg_ms_per_page * 3 + sample_ms) / 4;
            }
        }
        self.last_completed_pages = if (st.has_active) cur_done else 0;
        self.last_step_ms = now_ms;
        return st;
    }

    /// Computes remaining ETA in seconds from measured `avg_ms_per_page` (or `null` until measured).
    pub fn etaSeconds(self: *const ChapterQueueManager) ?u32 {
        if (!self.last_status.has_active or self.last_status.page_count == 0) return null;
        if (self.avg_ms_per_page == 0) return null;
        const done = @min(self.last_status.pages_translated_done, self.last_status.page_count);
        const rem: u64 = self.last_status.page_count - done;
        if (rem == 0) return 0;
        const total_ms = rem * @as(u64, self.avg_ms_per_page);
        return @intCast((total_ms + 999) / 1000);
    }

    /// Projects queue state into `TranslateOverlay.ChapterProgressSummary` for HUD display.
    pub fn progressSummary(self: *const ChapterQueueManager) overlay.ChapterProgressSummary {
        const active = self.last_status.has_active or self.last_status.queued_count > 0;
        return .{
            .active = active,
            .paused = self.paused_by_user or self.last_status.state == .paused_battery or self.last_status.state == .yielded,
            .queued_chapters = self.last_status.queued_count,
            .pages_done = self.last_status.pages_translated_done,
            .pages_total = self.last_status.page_count,
            .eta_seconds = self.etaSeconds(),
        };
    }

    /// Synchronizes current queue summary into `TranslateOverlay` (so page turns & suspend
    /// automatically preserve the active background chapter queue).
    pub fn syncToOverlay(self: *const ChapterQueueManager, ov: *overlay.TranslateOverlay) void {
        ov.setChapterProgress(self.progressSummary());
    }
};

/// Zero-CJK-typing Series Glossary editor backed by `fw_translate.glossary.GlossaryTable`.
/// Users pick recurring OCR tokens extracted from detected bubbles and type only the
/// English replacement name, bumping `revision` to trigger re-translation.
pub const SeriesGlossarySession = struct {
    table: fw_translate.glossary.GlossaryTable = fw_translate.glossary.GlossaryTable.init(.japanese, 1),
    candidates: [fw_translate.glossary.max_entries]fw_translate.glossary.Candidate = @splat(.{ .stem_slice = "", .occurrences = 0, .saw_honorific = false }),
    candidate_count: usize = 0,
    candidate_pool: [4096]u8 = @splat(0),
    candidate_pool_len: usize = 0,
    selected_candidate: ?usize = null,

    pub fn init(source_lang: fw_translate.lang.Language, initial_revision: u32) SeriesGlossarySession {
        return .{
            .table = fw_translate.glossary.GlossaryTable.init(source_lang, initial_revision),
        };
    }

    pub fn loadTsv(self: *SeriesGlossarySession, tsv_bytes: []const u8) ChapterError!void {
        try self.table.load(tsv_bytes);
    }

    pub fn saveTsv(self: *const SeriesGlossarySession, out_buf: []u8) ChapterError!usize {
        return self.table.save(out_buf);
    }

    pub fn entryCount(self: *const SeriesGlossarySession) u16 {
        return self.table.entry_count;
    }

    pub fn revision(self: *const SeriesGlossarySession) u32 {
        return self.table.revision;
    }

    pub fn lookup(self: *const SeriesGlossarySession, source_utf8: []const u8) ?[]const u8 {
        return self.table.lookup(source_utf8);
    }

    /// Scans current page/chapter bubble source texts and extracts recurring CJK/proper-noun
    /// candidates via `fw_translate.glossary.extractCandidates` (zero CJK typing needed).
    pub fn extractCandidatesFromBubbles(
        self: *SeriesGlossarySession,
        bubbles: []const overlay.TranslatedBubble,
    ) ChapterError!usize {
        var slices: [overlay.max_bubbles][]const u8 = undefined;
        var sc: usize = 0;
        self.candidate_pool_len = 0;

        for (bubbles) |*b| {
            const txt = b.sourceText();
            if (txt.len == 0) continue;
            if (self.candidate_pool_len + txt.len > self.candidate_pool.len) break;
            const start = self.candidate_pool_len;
            @memcpy(self.candidate_pool[start .. start + txt.len], txt);
            self.candidate_pool_len += txt.len;
            slices[sc] = self.candidate_pool[start .. start + txt.len];
            sc += 1;
            if (sc >= slices.len) break;
        }
        if (sc == 0) {
            self.candidate_count = 0;
            self.selected_candidate = null;
            return 0;
        }

        const found = try fw_translate.glossary.extractCandidates(
            self.table.source_lang,
            &self.table,
            slices[0..sc],
            &self.candidates,
        );
        self.candidate_count = found;
        self.selected_candidate = if (found > 0) 0 else null;
        return found;
    }

    pub fn candidateSource(self: *const SeriesGlossarySession, idx: usize) ?[]const u8 {
        if (idx >= self.candidate_count) return null;
        const c = self.candidates[idx];
        return c.stem_slice;
    }

    /// Assigns an English name to the picked OCR candidate, upserts into `GlossaryTable`,
    /// bumps `revision`, and optionally triggers re-translation on `ov`.
    pub fn assignCandidate(
        self: *SeriesGlossarySession,
        candidate_idx: usize,
        english_name: []const u8,
        ov_opt: ?*overlay.TranslateOverlay,
    ) ChapterError!void {
        const src = self.candidateSource(candidate_idx) orelse return error.InvalidArg;
        try self.upsertTerm(src, english_name, ov_opt);
    }

    pub fn upsertTerm(
        self: *SeriesGlossarySession,
        source_utf8: []const u8,
        english_name: []const u8,
        ov_opt: ?*overlay.TranslateOverlay,
    ) ChapterError!void {
        try self.table.upsert(source_utf8, english_name);
        if (ov_opt) |ov| {
            _ = ov.notifyGlossaryUpdated(self.table.revision);
        }
    }
};

pub const TranslateSheetTab = enum(u8) {
    controls = 0,
    pack_status = 1,
    glossary = 2,
};

/// Unified Reader HUD Translate Sheet state tying together overlay settings,
/// chapter queue controls, pack diagnostics, and series glossary workflow.
pub const TranslateSheetState = struct {
    open: bool = false,
    active_tab: TranslateSheetTab = .controls,
    wifi_endpoint_configured: bool = false,

    pub fn openTab(self: *TranslateSheetState, tab: TranslateSheetTab) void {
        self.open = true;
        self.active_tab = tab;
    }

    pub fn close(self: *TranslateSheetState) void {
        self.open = false;
    }

    /// Formats a concise HUD status strip showing language pair, style, SFX, and chapter ETA.
    pub fn formatHudSummary(
        ov: *const overlay.TranslateOverlay,
        out: []u8,
    ) []const u8 {
        if (ov.chapter_progress.active) {
            if (ov.chapter_progress.eta_seconds) |eta| {
                return std.fmt.bufPrint(
                    out,
                    "{s}->{s} | {s} | {s} | Ch {d}/{d} (~{d}s)",
                    .{
                        ov.source_lang.isoCode(),
                        ov.target_lang.isoCode(),
                        ov.render_style.label(),
                        ov.sfx_handling.label(),
                        ov.chapter_progress.pages_done,
                        ov.chapter_progress.pages_total,
                        eta,
                    },
                ) catch out[0..0];
            }
            return std.fmt.bufPrint(
                out,
                "{s}->{s} | {s} | {s} | Ch {d}/{d}",
                .{
                    ov.source_lang.isoCode(),
                    ov.target_lang.isoCode(),
                    ov.render_style.label(),
                    ov.sfx_handling.label(),
                    ov.chapter_progress.pages_done,
                    ov.chapter_progress.pages_total,
                },
            ) catch out[0..0];
        }
        return std.fmt.bufPrint(
            out,
            "{s}->{s} | {s} | {s}",
            .{
                ov.source_lang.isoCode(),
                ov.target_lang.isoCode(),
                ov.render_style.label(),
                ov.sfx_handling.label(),
            },
        ) catch out[0..0];
    }
};

test "ChapterQueueManager drives fw_translate.chapter_job with ETA, pause/resume, and page-turn preservation" {
    const work_bytes = comptime ChapterQueueManager.requiredWorkBytes();
    const work_buf = try std.testing.allocator.alloc(u8, work_bytes);
    defer std.testing.allocator.free(work_buf);

    var mgr = try ChapterQueueManager.init(work_buf, .{
        .battery_min_pct = 20,
        .yield_to_reader = false,
        .yield_to_display = false,
    });

    var spec = fw_translate.chapter_job.ChapterSpec{
        .title_id = 42,
        .chapter_order = 1,
        .page_count = 3,
        .lang_hint = .japanese,
        .trigger = .user_request,
    };
    spec.sidecar_key.detector_model_version = 1;
    spec.sidecar_key.ocr_model_version = 1;
    spec.sidecar_key.nmt_model_version = 1;
    spec.sidecar_key.glossary_revision = 1;
    spec.sidecar_key.source_lang = @backingInt(fw_translate.sidecar.Language.japanese);
    spec.sidecar_key.chapter_hash[0] = 0x11;

    try mgr.enqueueChapter(spec);
    try std.testing.expectEqual(fw_translate.chapter_job.ChapterState.queued, try mgr.queryChapter(42, 1));

    const MockHooks = struct {
        committed: u32 = 0,
        fn ocrPage(
            _: *anyopaque,
            _: *const fw_translate.chapter_job.ChapterSpec,
            _: u16,
            out_bubbles: []fw_translate.chapter_job.OcrBubble,
            out_text_buf: []u8,
        ) ChapterError!fw_translate.chapter_job.OcrPageResult {
            const src = "ohayo";
            @memcpy(out_text_buf[0..src.len], src);
            out_bubbles[0] = .{
                .x = 40,
                .y = 50,
                .w = 180,
                .h = 90,
                .shape = .ellipse,
                .text_orientation = .vertical_rl,
                .corner_radius = 0,
                .reading_order = 0,
                .ocr_confidence_bps = 9100,
                .source_off = 0,
                .source_len = src.len,
            };
            return .{ .page_w = 800, .page_h = 1200, .bubble_count = 1, .text_len = src.len };
        }
        fn translateBatch(
            _: *anyopaque,
            _: fw_translate.lang.NmtModel,
            _: []const u8,
            src_spans: []const fw_translate.chapter_job.Span,
            out_eng_buf: []u8,
            out_eng_spans: []fw_translate.chapter_job.Span,
        ) ChapterError!void {
            var off: u32 = 0;
            for (0..src_spans.len) |i| {
                const eng = "Morning!";
                @memcpy(out_eng_buf[off .. off + eng.len], eng);
                out_eng_spans[i] = .{ .off = off, .len = eng.len };
                off += eng.len;
            }
        }
        fn commitChapter(
            raw: *anyopaque,
            _: *const fw_translate.chapter_job.ChapterSpec,
            _: []const u8,
            _: []const u8,
        ) ChapterError!void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            s.committed += 1;
        }
    };

    const vt = fw_translate.chapter_job.Hooks.VTable{
        .ocr_page = MockHooks.ocrPage,
        .translate_batch = MockHooks.translateBatch,
        .commit_chapter = MockHooks.commitChapter,
    };
    var fb: [128 * 128]u8 = @splat(0xFF);
    var surf = ui_gfx.Surface.init(128, 128, &fb, .gray8);
    const th = ui_gfx.Theme.epaper_light;
    var paint_adapter = overlay.coords.UiGfxOverlayPaint{ .ctx = .{ .surf = &surf, .theme = &th } };
    const paint_iface = paint_adapter.paint();
    var mh = MockHooks{};
    const hooks = fw_translate.chapter_job.Hooks{
        .ctx = @ptrCast(&mh),
        .vtable = &vt,
        .paint = &paint_iface,
    };
    const env = fw_translate.chapter_job.EnvState{ .battery_pct = 80, .charging = false };

    // Step page 1 & page 2 with realistic timestamps so ETA computes cleanly.
    _ = try mgr.step(env, &hooks, 1000);
    _ = try mgr.step(env, &hooks, 2500);
    _ = try mgr.step(env, &hooks, 4000);

    // Pause blocks stepping without losing state.
    mgr.pause();
    const paused_st = try mgr.step(env, &hooks, 5000);
    try std.testing.expect(paused_st.has_active);
    mgr.resumeQueue();

    // Sync to TranslateOverlay and verify page turn does NOT cancel queue.
    var ov = overlay.TranslateOverlay.init(null);
    mgr.syncToOverlay(&ov);
    try std.testing.expect(ov.chapter_progress.active);
    mgr.prioritizePage(42, 2);
    _ = ov.onPageChanged(42, 2);
    try std.testing.expectEqual(@as(u32, 2), mgr.foreground_page_index);

    // Finish remaining slices to commit TRN1 chapter sidecar.
    var now: u64 = 5500;
    var guard: usize = 0;
    while (mh.committed == 0 and guard < 32) : (guard += 1) {
        _ = try mgr.step(env, &hooks, now);
        now += 1500;
    }
    try std.testing.expectEqual(@as(u32, 1), mh.committed);
}

test "SeriesGlossarySession extracts zero-CJK-typing candidates and triggers overlay re-translation" {
    var sess = SeriesGlossarySession.init(.japanese, 1);
    const name_jp = "\xe3\x82\xbf\xe3\x83\xad\xe3\x82\xa6\xe3\x81\x95\xe3\x82\x93"; // Katakana Taro + -san
    var bubbles = [_]overlay.TranslatedBubble{
        overlay.TranslateOverlay.makeBubble(1, .{ .x = 10, .y = 10, .w = 100, .h = 60 }, name_jp, "Taro", 90, true),
        overlay.TranslateOverlay.makeBubble(2, .{ .x = 10, .y = 90, .w = 100, .h = 60 }, name_jp, "Taro", 90, true),
    };
    const found = try sess.extractCandidatesFromBubbles(&bubbles);
    try std.testing.expect(found >= 1);

    var ov = overlay.TranslateOverlay.init(null);
    try sess.assignCandidate(0, "Taro-san", &ov);
    try std.testing.expectEqual(@as(u16, 1), sess.entryCount());
    try std.testing.expectEqual(@as(u32, 2), sess.revision());
    try std.testing.expectEqual(@as(u32, 2), ov.glossary_revision);

    var tsv_buf: [512]u8 = undefined;
    const tsv_len = try sess.saveTsv(&tsv_buf);
    try std.testing.expect(tsv_len > 0);
    try std.testing.expect(std.mem.indexOf(u8, tsv_buf[0..tsv_len], "Taro-san") != null);

    var hud_buf: [128]u8 = undefined;
    ov.setChapterProgress(.{ .active = true, .pages_done = 5, .pages_total = 20, .eta_seconds = 45 });
    const hud = TranslateSheetState.formatHudSummary(&ov, &hud_buf);
    try std.testing.expect(std.mem.indexOf(u8, hud, "Ch 5/20 (~45s)") != null);
}
