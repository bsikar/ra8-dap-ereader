//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding local translation runner backed by `fw_translate`
//! (`bsikar/fw-translate`), implementing `translate_overlay.NpuBackend` for
//! `TranslateBridge.setLocalRunner(...)`:
//! - Fast O(1) `TRN1` chapter sidecar loading via `fw_translate.sidecar.SidecarView`
//! - Live offline int8 Marian NMT translation via `fw_translate.marian.TmntView`
//!   + embedded `TVOC` SentencePiece tokenizer (`vocabView`, `greedyDecode`).
//! Never fabricates translations or confidence scores when models/sidecars are absent.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_translate = @import("fw_translate");
const overlay = @import("translate_overlay.zig");
const bridge = @import("translate_bridge.zig");

pub const TranslateError = fw_translate.TranslateError;

/// Host callback reading a `.trn1` sidecar or `.tmnt` model file into caller-owned SDRAM scratch.
pub const TranslateFileHook = struct {
    ctx: ?*anyopaque = null,
    read_file: *const fn (ctx: ?*anyopaque, path: []const u8, dst: []u8) ?usize,

    pub fn read(self: TranslateFileHook, path: []const u8, dst: []u8) ?usize {
        return self.read_file(self.ctx, path, dst);
    }
};

/// Optional callback supplying source OCR/prose text for a page when no `TRN1` sidecar exists.
pub const PageTextHook = struct {
    ctx: ?*anyopaque = null,
    read_page_text: *const fn (ctx: ?*anyopaque, book_id: u32, page_index: u32, out: []u8) usize,

    pub fn read(self: PageTextHook, book_id: u32, page_index: u32, out: []u8) usize {
        return self.read_page_text(self.ctx, book_id, page_index, out);
    }
};

pub const LocalRunnerBuffers = struct {
    asset_scratch: []u8,
    work_scratch: []u8,
};

pub const LocalTranslateRunner = struct {
    file_hook: ?TranslateFileHook = null,
    page_text_hook: ?PageTextHook = null,
    bufs: ?LocalRunnerBuffers = null,
    /// Optional pre-loaded `TRN1` sidecar slice (e.g. host tests or active chapter cache).
    resident_sidecar: []const u8 = &.{},
    /// Optional pre-loaded `TMNT` model slice (e.g. host tests or SDRAM resident model).
    resident_tmnt: []const u8 = &.{},

    pending: bool = false,
    pending_req: overlay.TranslateJobRequest = .{
        .book_id = 0,
        .page_index = 0,
        .source_lang = .ja,
        .target_lang = .en,
    },
    last_sidecar_hits: u32 = 0,
    last_nmt_runs: u32 = 0,

    pub fn setFileHook(self: *LocalTranslateRunner, hook: ?TranslateFileHook) void {
        self.file_hook = hook;
    }

    pub fn setPageTextHook(self: *LocalTranslateRunner, hook: ?PageTextHook) void {
        self.page_text_hook = hook;
    }

    pub fn setBuffers(self: *LocalTranslateRunner, bufs: ?LocalRunnerBuffers) void {
        self.bufs = bufs;
    }

    pub fn bindResidentSidecar(self: *LocalTranslateRunner, trn1_bytes: []const u8) void {
        self.resident_sidecar = trn1_bytes;
    }

    pub fn bindResidentTmnt(self: *LocalTranslateRunner, tmnt_bytes: []const u8) void {
        self.resident_tmnt = tmnt_bytes;
    }

    pub fn asNpuBackend(self: *LocalTranslateRunner) overlay.NpuBackend {
        return .{
            .ctx = @ptrCast(self),
            .availability_fn = availVtable,
            .submit_fn = submitVtable,
            .poll_fn = pollVtable,
            .cancel_fn = cancelVtable,
        };
    }

    /// Translates `src_utf8` offline using a validated `fw_translate` `TMNT` model container
    /// (embedded `TVOC` vocabulary + int8 Marian greedy decode) with zero heap allocation.
    pub noinline fn translateTextWithTmnt(
        tmnt_bytes: []const u8,
        src_utf8: []const u8,
        work_buf: []u8,
        out_utf8: []u8,
    ) TranslateError![]const u8 {
        if (src_utf8.len == 0) return out_utf8[0..0];
        const model = try fw_translate.marian.TmntView.open(
            tmnt_bytes,
            fw_translate.marian_container.open_verify_payload,
        );
        const vocab = (try model.vocabView()) orelse return error.NotFound;

        var src_ids: [128]u32 = undefined;
        const src_len = try vocab.encode(
            src_utf8,
            fw_translate.tokenizer.enc_add_eos,
            work_buf,
            &src_ids,
        );

        var tgt_ids: [128]u32 = undefined;
        const max_tgt: usize = @min(tgt_ids.len, model.header.max_seq);
        const stats = try fw_translate.marian.greedyDecode(
            model,
            src_ids[0..src_len],
            max_tgt,
            work_buf,
            &tgt_ids,
        );

        const out_len = try vocab.decode(tgt_ids[0..stats.generated_tokens], out_utf8);
        return out_utf8[0..out_len];
    }

    /// Formats the deterministic SD path `/TRANSLATIONS/<8-hex-book-id>.TRN1` for `book_id`.
    pub fn formatSidecarPath(book_id: u32, out: *[64]u8) []const u8 {
        return std.fmt.bufPrint(out, "{s}/{X:0>8}.TRN1", .{ bridge.default_sidecar_dir, book_id }) catch "";
    }

    fn isSupportedPair(src: overlay.Language, dst: overlay.Language) bool {
        if (dst != .en) return false;
        return switch (src) {
            .auto, .ja, .ko, .zh_hans, .zh_hant => true,
            else => false,
        };
    }

    fn hasUsableAssets(self: *const LocalTranslateRunner) bool {
        if (self.resident_sidecar.len >= fw_translate.sidecar.header_bytes) return true;
        if (self.resident_tmnt.len >= fw_translate.marian_container.header_bytes) return true;
        return self.file_hook != null and self.bufs != null;
    }

    fn availVtable(ctx: *anyopaque, src: overlay.Language, dst: overlay.Language) overlay.NpuAvailability {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (!isSupportedPair(src, dst)) return .unavailable;
        return if (self.hasUsableAssets()) .available else .model_missing;
    }

    fn submitVtable(ctx: *anyopaque, req: overlay.TranslateJobRequest) bool {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (availVtable(ctx, req.source_lang, req.target_lang) != .available) return false;
        self.pending_req = req;
        self.pending = true;
        return true;
    }

    fn pollVtable(ctx: *anyopaque, out_bubbles: []overlay.TranslatedBubble) overlay.PollOutcome {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (!self.pending) return .failed;
        self.pending = false;

        // 1. Prefer validated TRN1 chapter sidecar (resident or loaded from /TRANSLATIONS/<id>.TRN1).
        if (self.loadSidecarBytes(self.pending_req.book_id)) |trn_bytes| {
            if (extractSidecarPageBubbles(trn_bytes, self.pending_req.page_index, out_bubbles)) |count| {
                self.last_sidecar_hits +|= 1;
                return .{ .completed = count };
            }
        }

        // 2. Otherwise run live offline Marian NMT (fw_translate.marian) if TMNT + page source text exist.
        if (self.bufs) |bufs| {
            if (self.loadTmntBytes()) |tmnt_bytes| {
                var src_buf: [overlay.max_source_text_len]u8 = @splat(0);
                const src_len = if (self.page_text_hook) |hk|
                    hk.read(self.pending_req.book_id, self.pending_req.page_index, &src_buf)
                else
                    0;
                if (src_len > 0 and out_bubbles.len > 0) {
                    var out_txt: [overlay.max_translated_text_len]u8 = @splat(0);
                    if (translateTextWithTmnt(tmnt_bytes, src_buf[0..src_len], bufs.work_scratch, &out_txt)) |tr| {
                        var b = overlay.TranslatedBubble{
                            .id = 1,
                            .box = .{ .x = 40, .y = 60, .w = 400, .h = 120 },
                            .confidence_pct = 85,
                            .vertical_source = false,
                        };
                        b.source_len = ui_gfx.copyUtf8Trunc(&b.source_buf, src_buf[0..src_len]);
                        b.translated_len = ui_gfx.copyUtf8Trunc(&b.translated_buf, tr);
                        out_bubbles[0] = b;
                        self.last_nmt_runs +|= 1;
                        return .{ .completed = 1 };
                    } else |_| {}
                }
            }
        }

        return .failed;
    }

    fn cancelVtable(ctx: *anyopaque) void {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        self.pending = false;
    }

    fn loadSidecarBytes(self: *const LocalTranslateRunner, book_id: u32) ?[]const u8 {
        if (self.resident_sidecar.len >= fw_translate.sidecar.header_bytes) {
            return self.resident_sidecar;
        }
        const hk = self.file_hook orelse return null;
        const bufs = self.bufs orelse return null;
        var path_buf: [64]u8 = undefined;
        const path = formatSidecarPath(book_id, &path_buf);
        if (path.len == 0) return null;
        const n = hk.read(path, bufs.asset_scratch) orelse return null;
        if (n < fw_translate.sidecar.header_bytes or n > bufs.asset_scratch.len) return null;
        return bufs.asset_scratch[0..n];
    }

    fn loadTmntBytes(self: *const LocalTranslateRunner) ?[]const u8 {
        if (self.resident_tmnt.len >= fw_translate.marian_container.header_bytes) {
            return self.resident_tmnt;
        }
        const hk = self.file_hook orelse return null;
        const bufs = self.bufs orelse return null;
        const n = hk.read(bridge.default_nmt_model_path, bufs.asset_scratch) orelse return null;
        if (n < fw_translate.marian_container.header_bytes or n > bufs.asset_scratch.len) return null;
        return bufs.asset_scratch[0..n];
    }
};

fn extractSidecarPageBubbles(
    trn1_bytes: []const u8,
    page_index: u32,
    out_bubbles: []overlay.TranslatedBubble,
) ?usize {
    const view = fw_translate.sidecar.SidecarView.open(trn1_bytes) catch return null;
    if (page_index >= view.header.page_count) return null;
    const page = view.pageAt(@intCast(page_index)) catch return null;

    var count: usize = 0;
    var bi: u32 = 0;
    while (bi < page.bubble_count and count < out_bubbles.len) : (bi += 1) {
        const global_idx = page.first_bubble + bi;
        const rec = view.bubbleAt(global_idx) catch return null;
        const src_txt = view.sourceText(global_idx) catch return null;
        const eng_txt = view.englishText(global_idx) catch return null;

        var b = overlay.TranslatedBubble{
            .id = @intCast(@min(global_idx + 1, std.math.maxInt(u16))),
            .box = .{ .x = rec.x, .y = rec.y, .w = rec.w, .h = rec.h },
            .confidence_pct = @intCast(@min(rec.ocr_confidence_bps / 100, 100)),
            .vertical_source = rec.text_orientation != @backingInt(fw_translate.sidecar.TextOrientation.horizontal),
        };
        b.source_len = ui_gfx.copyUtf8Trunc(&b.source_buf, src_txt);
        b.translated_len = ui_gfx.copyUtf8Trunc(&b.translated_buf, eng_txt);
        out_bubbles[count] = b;
        count += 1;
    }
    return count;
}

test "LocalTranslateRunner decodes real fw_translate TRN1 sidecar bubbles via NpuBackend (M5)" {
    const pages = [_]fw_translate.PageEntry{
        .{ .page_index = 0, .bubble_count = 1, .first_bubble = 0, .page_width = 1072, .page_height = 1448 },
    };
    const breaks = [_]u16{13};
    const bubbles = [_]fw_translate.sidecar.BubbleInput{
        .{
            .x = 120,
            .y = 240,
            .w = 220,
            .h = 160,
            .shape = .ellipse,
            .text_orientation = .vertical_rl,
            .reading_order = 0,
            .ocr_confidence_bps = 9200,
            .font_size_px = 20,
            .line_breaks = &breaks,
            .source_text = "ohayo",
            .english_text = "Good morning!",
        },
    };
    var key = fw_translate.SidecarKey{
        .detector_model_version = 1,
        .ocr_model_version = 1,
        .nmt_model_version = 1,
        .source_lang = @backingInt(fw_translate.sidecar.Language.japanese),
    };
    key.chapter_hash[0] = 0x42;

    var trn_buf: [512]u8 = undefined;
    const written = try fw_translate.sidecar.writeSidecarFromInputs(&key, &pages, &bubbles, &trn_buf);

    var runner = LocalTranslateRunner{};
    const backend = runner.asNpuBackend();

    // Unbound assets -> honest .model_missing.
    try std.testing.expectEqual(overlay.NpuAvailability.model_missing, backend.availability(.ja, .en));
    try std.testing.expectEqual(overlay.NpuAvailability.unavailable, backend.availability(.en, .fr));

    // Bind validated TRN1 sidecar -> TranslateBridge/NpuBackend returns real translated bubble.
    runner.bindResidentSidecar(trn_buf[0..written]);
    try std.testing.expectEqual(overlay.NpuAvailability.available, backend.availability(.ja, .en));
    try std.testing.expect(backend.submit(.{
        .book_id = 0x1234_5678,
        .page_index = 0,
        .source_lang = .ja,
        .target_lang = .en,
    }));

    var out: [4]overlay.TranslatedBubble = @splat(.{});
    const outcome = backend.poll(&out);
    switch (outcome) {
        .completed => |n| {
            try std.testing.expectEqual(@as(usize, 1), n);
            try std.testing.expectEqual(@as(u16, 120), out[0].box.x);
            try std.testing.expectEqual(@as(u8, 92), out[0].confidence_pct);
            try std.testing.expect(out[0].vertical_source);
            try std.testing.expectEqualStrings("ohayo", out[0].sourceText());
            try std.testing.expectEqualStrings("Good morning!", out[0].translatedText());
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u32, 1), runner.last_sidecar_hits);

    var pbuf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/TRANSLATIONS/12345678.TRN1", LocalTranslateRunner.formatSidecarPath(0x1234_5678, &pbuf));
}

test "LocalTranslateRunner rejects corrupt TMNT in translateTextWithTmnt and binds cleanly to TranslateBridge (M5)" {
    var work: [4096]u8 = undefined;
    var out: [128]u8 = undefined;
    try std.testing.expectError(
        error.InvalidSize,
        LocalTranslateRunner.translateTextWithTmnt("bad", "hello", &work, &out),
    );

    // Verify TranslateBridge routes to bound LocalTranslateRunner instead of npu_runtime_unbound.
    const MockProbe = struct {
        fn probe(_: ?*anyopaque, path: []const u8) bridge.ModelFileStatus {
            if (std.mem.eql(u8, path, bridge.default_ocr_model_path)) {
                return .{ .exists = true, .size_bytes = 4096, .format = .npu1, .valid_header = true, .valid_vela_header = true };
            }
            if (std.mem.eql(u8, path, bridge.default_nmt_model_path)) {
                return .{ .exists = true, .size_bytes = 4096, .format = .tmnt, .valid_header = true, .valid_vela_header = true };
            }
            return .{};
        }
    };

    var trn_buf: [512]u8 = undefined;
    const pages = [_]fw_translate.PageEntry{
        .{ .page_index = 0, .bubble_count = 0, .first_bubble = 0, .page_width = 800, .page_height = 1200 },
    };
    const key = fw_translate.SidecarKey{
        .detector_model_version = 1,
        .ocr_model_version = 1,
        .nmt_model_version = 1,
        .source_lang = @backingInt(fw_translate.sidecar.Language.japanese),
    };
    const written = try fw_translate.sidecar.writeSidecarFromInputs(&key, &pages, &.{}, &trn_buf);

    var runner = LocalTranslateRunner{};
    runner.bindResidentSidecar(trn_buf[0..written]);
    var tb = bridge.TranslateBridge.init(.{ .ctx = null, .probe_file = MockProbe.probe }, null);
    tb.setLocalRunner(runner.asNpuBackend());

    try std.testing.expectEqual(overlay.NpuAvailability.available, tb.checkAvailability(.ja, .en));
    try std.testing.expectEqual(bridge.BridgeFailure.none, tb.last_failure);
}
