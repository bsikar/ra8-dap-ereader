//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding local translation runner backed by `fw_translate`
//! (`bsikar/fw-translate`), implementing `translate_overlay.NpuBackend` for
//! `TranslateBridge.setLocalRunner(...)`:
//! - Fast O(1) `TRN1` chapter sidecar loading via `fw_translate.sidecar.SidecarView`
//!   (works completely independently of NPU model presence).
//! - Full on-device Ethos-U55 pipeline interface (`EthosU55DetOcrHook`):
//!   `MANGA_DET` -> `fw_translate.detector_post.postProcessI8` ->
//!   `MANGA_OCR` -> `fw_translate.ctc_decode.decodeI8` ->
//!   `fw_translate.lang.selectLanguage` -> optional `GlossaryTable` ->
//!   `MANGA_NMT` (`fw_translate.marian.TmntView` / paged `TmntStreamView`).
//! - Supports `> 4 MiB` SDRAM staging buffers (recommended 24-64 MiB for real
//!   17-55 MiB Bergamot `.tmnt` models) AND paged `TmntStreamView` streaming.
//! - Zero hardcoded dummy bubble boxes; never fabricates translations or scores.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_translate = @import("fw_translate");
const overlay = @import("translate_overlay.zig");
const bridge = @import("translate_bridge.zig");
const npu_probe = @import("npu_model_probe.zig");

pub const TranslateError = fw_translate.TranslateError;

/// Recommended SDRAM staging buffer for resident 17-55 MiB Bergamot `.tmnt` models (> 4 MiB).
pub const recommended_tmnt_sdram_bytes: usize = 24 * 1024 * 1024;
/// Maximum supported `.tmnt` container size for Bergamot/Marian models on SDRAM/SD.
pub const max_tmnt_model_bytes: usize = 64 * 1024 * 1024;
/// Minimum metadata scratch required for paged `TmntStreamView` when full model exceeds RAM.
pub const min_paged_meta_scratch_bytes: usize = 64 * 1024;
/// Token cap per bubble raised to 256 (matching raised 384B/512B text caps).
pub const max_nmt_tokens: usize = 256;

/// Host callback reading a `.trn1` sidecar or `.tmnt`/`.npub` model file into caller-owned SDRAM scratch.
pub const TranslateFileHook = struct {
    ctx: ?*anyopaque = null,
    read_file: *const fn (ctx: ?*anyopaque, path: []const u8, dst: []u8) ?usize,

    pub fn read(self: TranslateFileHook, path: []const u8, dst: []u8) ?usize {
        return self.read_file(self.ctx, path, dst);
    }
};

/// Random-access file hook enabling paged `fw_translate.marian.TmntStreamView`
/// for 17-55 MiB `.tmnt` models without requiring a contiguous 55 MiB SDRAM copy.
pub const TranslateRangeHook = struct {
    ctx: ?*anyopaque = null,
    file_size_fn: *const fn (ctx: ?*anyopaque, path: []const u8) ?u64,
    read_range_fn: *const fn (ctx: ?*anyopaque, path: []const u8, offset: u64, dst: []u8) bool,

    pub fn fileSize(self: TranslateRangeHook, path: []const u8) ?u64 {
        return self.file_size_fn(self.ctx, path);
    }

    pub fn readRange(self: TranslateRangeHook, path: []const u8, offset: u64, dst: []u8) bool {
        return self.read_range_fn(self.ctx, path, offset, dst);
    }
};

/// Optional callback supplying source prose text (legacy hook; no longer uses dummy boxes).
pub const PageTextHook = struct {
    ctx: ?*anyopaque = null,
    read_page_text: *const fn (ctx: ?*anyopaque, book_id: u32, page_index: u32, out: []u8) usize,

    pub fn read(self: PageTextHook, book_id: u32, page_index: u32, out: []u8) usize {
        return self.read_page_text(self.ctx, book_id, page_index, out);
    }
};

/// Real bounding-box + OCR text region supplied by an external detector/OCR stage.
pub const PageRegion = struct {
    box: overlay.Rect = .{},
    source_buf: [overlay.max_source_text_len]u8 = @splat(0),
    source_len: u16 = 0,
    confidence_pct: u8 = 0,
    vertical_source: bool = true,
    is_sfx: bool = false,
    shape: overlay.BubbleShape = .rect,

    pub fn sourceText(self: *const PageRegion) []const u8 {
        return self.source_buf[0..self.source_len];
    }
};

/// Callback supplying real detected bounding boxes + OCR source text for a page.
pub const PageRegionsHook = struct {
    ctx: ?*anyopaque = null,
    read_regions: *const fn (ctx: ?*anyopaque, book_id: u32, page_index: u32, out_regions: []PageRegion) usize,

    pub fn read(self: PageRegionsHook, book_id: u32, page_index: u32, out_regions: []PageRegion) usize {
        return self.read_regions(self.ctx, book_id, page_index, out_regions);
    }
};

/// Quantized detector output tensor metadata returned by Ethos-U55 `MANGA_DET.NPUB`.
pub const DetTensorResult = struct {
    map_width: u16 = 0,
    map_height: u16 = 0,
    page_width: u16 = 0,
    page_height: u16 = 0,
    text_scale: f32 = 1.0 / 127.0,
    text_zp: i8 = 0,
    has_bubble_map: bool = false,
    bubble_scale: f32 = 1.0 / 127.0,
    bubble_zp: i8 = 0,
    reading_order: fw_translate.detector_post.ReadingOrder = .manga_rtl,
};

/// Quantized CTC logit tensor metadata returned by Ethos-U55 `MANGA_OCR.NPUB`.
pub const OcrTensorResult = struct {
    time_steps: u32 = 0,
    class_stride: u32 = 0,
    quant_scale: f32 = 1.0 / 16.0,
    zero_point: i8 = 0,
    score_mode: fw_translate.ctc_decode.ScoreMode = .logits,
};

/// Freestanding Ethos-U55 NPU execution interface for `MANGA_DET.NPUB` and `MANGA_OCR.NPUB`.
pub const EthosU55DetOcrHook = struct {
    ctx: ?*anyopaque = null,
    run_detector: *const fn (
        ctx: ?*anyopaque,
        book_id: u32,
        page_index: u32,
        det_npub: []const u8,
        out_text_map: []i8,
        out_bubble_map: []i8,
    ) ?DetTensorResult,
    run_ocr: *const fn (
        ctx: ?*anyopaque,
        book_id: u32,
        page_index: u32,
        ocr_npub: []const u8,
        box: overlay.Rect,
        vertical: bool,
        out_logits: []i8,
    ) ?OcrTensorResult,
};

pub const LocalRunnerBuffers = struct {
    asset_scratch: []u8,
    work_scratch: []u8,
};

pub const LocalTranslateRunner = struct {
    file_hook: ?TranslateFileHook = null,
    range_hook: ?TranslateRangeHook = null,
    page_text_hook: ?PageTextHook = null,
    page_regions_hook: ?PageRegionsHook = null,
    det_ocr_hook: ?EthosU55DetOcrHook = null,
    glossary: ?*const fw_translate.glossary.GlossaryTable = null,
    det_ocr_exec: ?*const fn (*LocalTranslateRunner, EthosU55DetOcrHook, []overlay.TranslatedBubble) ?usize = null,
    regions_exec: ?*const fn (*LocalTranslateRunner, PageRegionsHook, []overlay.TranslatedBubble) ?usize = null,
    bufs: ?LocalRunnerBuffers = null,

    /// Optional pre-loaded `TRN1` sidecar slice (e.g. host tests or active chapter cache).
    resident_sidecar: []const u8 = &.{},
    /// Optional pre-loaded `TMNT` model slice (e.g. host tests or SDRAM resident model).
    resident_tmnt: []const u8 = &.{},
    /// Optional pre-loaded `NPU1` detector blob (`MANGA_DET.NPUB`).
    resident_det_npub: []const u8 = &.{},
    /// Optional pre-loaded `NPU1` OCR blob (`MANGA_OCR*.NPUB`).
    resident_ocr_npub: []const u8 = &.{},
    /// Optional pre-loaded `TCHR` charset table (auto-extracted from `resident_ocr_npub` if empty).
    resident_charset: []const u8 = &.{},

    pending: bool = false,
    pending_req: overlay.TranslateJobRequest = .{
        .book_id = 0,
        .page_index = 0,
        .source_lang = .ja,
        .target_lang = .en,
    },
    last_sidecar_hits: u32 = 0,
    last_det_ocr_runs: u32 = 0,
    last_nmt_runs: u32 = 0,
    last_detected_lang: fw_translate.lang.Language = .unknown,
    last_staging_required_bytes: u64 = 0,
    last_staging_available_bytes: usize = 0,
    staging_buffer_too_small: bool = false,

    pub fn setFileHook(self: *LocalTranslateRunner, hook: ?TranslateFileHook) void {
        self.file_hook = hook;
    }

    pub fn setRangeHook(self: *LocalTranslateRunner, hook: ?TranslateRangeHook) void {
        self.range_hook = hook;
    }

    pub fn setPageTextHook(self: *LocalTranslateRunner, hook: ?PageTextHook) void {
        self.page_text_hook = hook;
    }

    pub fn setPageRegionsHook(self: *LocalTranslateRunner, hook: ?PageRegionsHook) void {
        self.page_regions_hook = hook;
        self.regions_exec = if (hook != null) runRegionsNmtPipeline else null;
    }

    pub fn setDetOcrHook(self: *LocalTranslateRunner, hook: ?EthosU55DetOcrHook) void {
        self.det_ocr_hook = hook;
        self.det_ocr_exec = if (hook != null) runEthosDetOcrPipeline else null;
    }

    pub fn setGlossary(self: *LocalTranslateRunner, tbl: ?*const fw_translate.glossary.GlossaryTable) void {
        self.glossary = tbl;
    }

    pub fn setBuffers(self: *LocalTranslateRunner, bufs: ?LocalRunnerBuffers) void {
        self.bufs = bufs;
        self.last_staging_available_bytes = if (bufs) |b| b.asset_scratch.len else 0;
    }

    pub fn bindResidentSidecar(self: *LocalTranslateRunner, trn1_bytes: []const u8) void {
        self.resident_sidecar = trn1_bytes;
    }

    pub fn bindResidentTmnt(self: *LocalTranslateRunner, tmnt_bytes: []const u8) void {
        self.resident_tmnt = tmnt_bytes;
    }

    pub fn bindResidentDetNpub(self: *LocalTranslateRunner, npub_bytes: []const u8) void {
        self.resident_det_npub = npub_bytes;
    }

    pub fn bindResidentOcrNpub(self: *LocalTranslateRunner, npub_bytes: []const u8) void {
        self.resident_ocr_npub = npub_bytes;
    }

    pub fn bindResidentCharset(self: *LocalTranslateRunner, tchr_bytes: []const u8) void {
        self.resident_charset = tchr_bytes;
    }

    pub fn asNpuBackend(self: *LocalTranslateRunner) overlay.NpuBackend {
        return .{
            .ctx = @ptrCast(self),
            .availability_fn = availVtable,
            .submit_fn = submitVtable,
            .poll_fn = pollVtable,
            .cancel_fn = cancelVtable,
            .availability_for_book_fn = availForBookVtable,
        };
    }

    /// Checks whether the configured SDRAM asset scratch can hold `model_bytes` resident
    /// (and whether paged streaming via `range_hook` is available as fallback).
    pub fn canStageModelBytes(self: *const LocalTranslateRunner, model_bytes: u64) bool {
        if (model_bytes > max_tmnt_model_bytes) return false;
        if (self.bufs) |b| {
            if (b.asset_scratch.len >= model_bytes) return true;
        }
        if (self.range_hook != null) {
            if (self.bufs) |b| {
                if (b.asset_scratch.len >= min_paged_meta_scratch_bytes) return true;
            }
        }
        return false;
    }

    /// Opens a paged `fw_translate.marian.TmntStreamView` over `range_hook` using
    /// caller-owned metadata scratch (supports 17-55 MiB Bergamot models on tight RAM).
    pub fn openStreamedTmnt(
        self: *const LocalTranslateRunner,
        path: []const u8,
        meta_buf: []u8,
    ) TranslateError!fw_translate.marian.TmntStreamView {
        const rh = self.range_hook orelse return error.NotFound;
        const total_size = rh.fileSize(path) orelse return error.NotFound;
        if (total_size > max_tmnt_model_bytes) return error.InvalidSize;

        const StreamCtx = struct {
            hook: TranslateRangeHook,
            path: []const u8,
            fn readAt(raw: *anyopaque, offset: u64, dst: []u8) TranslateError!void {
                const s: *@This() = @ptrCast(@alignCast(raw));
                if (!s.hook.readRange(s.path, offset, dst)) return error.InvalidArg;
            }
        };
        var sctx = StreamCtx{ .hook = rh, .path = path };
        const reader = fw_translate.marian.StreamReader{
            .ctx = @ptrCast(&sctx),
            .total_bytes = total_size,
            .read_at = StreamCtx.readAt,
        };
        return fw_translate.marian.TmntStreamView.open(reader, meta_buf);
    }

    /// Translates `src_utf8` offline using a validated `fw_translate` `TMNT` model container
    /// (embedded `TVOC` vocabulary + int8 Marian greedy decode) with zero heap allocation
    /// and raised 256-token sequence capacity.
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

        var src_ids: [max_nmt_tokens]u32 = undefined;
        const src_len = try vocab.encode(
            src_utf8,
            fw_translate.tokenizer.enc_add_eos,
            work_buf,
            &src_ids,
        );

        var tgt_ids: [max_nmt_tokens]u32 = undefined;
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

    /// Translates `src_utf8` with optional `GlossaryTable` placeholder masking & restoration.
    pub fn translateWithGlossary(
        tmnt_bytes: []const u8,
        glossary_opt: ?*const fw_translate.glossary.GlossaryTable,
        src_utf8: []const u8,
        work_buf: []u8,
        out_utf8: []u8,
    ) TranslateError![]const u8 {
        if (glossary_opt) |tbl| {
            var masked_buf: [overlay.max_source_text_len + 64]u8 = undefined;
            const mask_res = try tbl.maskText(src_utf8, &masked_buf);
            var raw_eng: [overlay.max_translated_text_len]u8 = undefined;
            const eng = try translateTextWithTmnt(tmnt_bytes, masked_buf[0..mask_res.masked_len], work_buf, &raw_eng);
            const restored_len = try tbl.restoreText(&mask_res.plan, eng, out_utf8);
            return out_utf8[0..restored_len];
        }
        return translateTextWithTmnt(tmnt_bytes, src_utf8, work_buf, out_utf8);
    }

    /// Formats the deterministic SD path `/TRANSLATIONS/<8-hex-book-id>.TRN1` for `book_id`.
    pub fn formatSidecarPath(book_id: u32, out: *[64]u8) []const u8 {
        return bridge.formatSidecarPath(book_id, out);
    }

    fn isSupportedPair(src: overlay.Language, dst: overlay.Language) bool {
        if (dst != .en) return false;
        return switch (src) {
            .auto, .ja, .ko, .zh_hans, .zh_hant => true,
            else => false,
        };
    }

    fn hasSidecarForBook(self: *const LocalTranslateRunner, book_id: u32) bool {
        if (self.resident_sidecar.len >= fw_translate.sidecar.header_bytes) {
            if (npu_probe.isValidTrn1Header(self.resident_sidecar)) return true;
        }
        const hk = self.file_hook orelse return false;
        var path_buf: [64]u8 = undefined;
        const path = formatSidecarPath(book_id, &path_buf);
        if (path.len == 0) return false;
        var hdr_buf: [npu_probe.trn1_header_bytes]u8 = undefined;
        const n = hk.read(path, &hdr_buf) orelse return false;
        return n >= npu_probe.trn1_prefix_bytes and npu_probe.isValidTrn1Header(hdr_buf[0..n]);
    }

    fn hasUsableAssets(self: *const LocalTranslateRunner, book_id: ?u32) bool {
        if (book_id) |bid| {
            if (self.hasSidecarForBook(bid)) return true;
        } else if (self.resident_sidecar.len >= fw_translate.sidecar.header_bytes) {
            return true;
        }
        if (self.resident_tmnt.len >= fw_translate.marian_container.header_bytes) return true;
        if (self.det_ocr_hook != null and self.bufs != null) return true;
        if (self.page_regions_hook != null and self.bufs != null) return true;
        return self.file_hook != null and self.bufs != null;
    }

    fn availVtable(ctx: *anyopaque, src: overlay.Language, dst: overlay.Language) overlay.NpuAvailability {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (!isSupportedPair(src, dst)) return .unavailable;
        return if (self.hasUsableAssets(null)) .available else .model_missing;
    }

    fn availForBookVtable(ctx: *anyopaque, book_id: u32, src: overlay.Language, dst: overlay.Language) overlay.NpuAvailability {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (!isSupportedPair(src, dst)) return .unavailable;
        return if (self.hasUsableAssets(book_id)) .available else .model_missing;
    }

    fn submitVtable(ctx: *anyopaque, req: overlay.TranslateJobRequest) bool {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (availForBookVtable(ctx, req.book_id, req.source_lang, req.target_lang) != .available) return false;
        self.pending_req = req;
        self.pending = true;
        return true;
    }

    fn pollVtable(ctx: *anyopaque, out_bubbles: []overlay.TranslatedBubble) overlay.PollOutcome {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        if (!self.pending) return .failed;
        self.pending = false;
        self.staging_buffer_too_small = false;

        // 1. Prefer validated TRN1 chapter sidecar (resident or loaded from /TRANSLATIONS/<id>.TRN1).
        if (self.loadSidecarBytes(self.pending_req.book_id)) |trn_bytes| {
            if (extractSidecarPageBubbles(trn_bytes, self.pending_req.page_index, out_bubbles)) |count| {
                self.last_sidecar_hits +|= 1;
                return .{ .completed = count };
            }
        }

        // 2. Full Ethos-U55 DET -> detector_post -> OCR -> ctc_decode -> lang -> NMT pipeline.
        if (self.det_ocr_hook) |det_ocr| {
            if (self.det_ocr_exec) |exec_fn| {
                if (exec_fn(self, det_ocr, out_bubbles)) |count| {
                    self.last_det_ocr_runs +|= 1;
                    return .{ .completed = count };
                }
            }
        }

        // 3. External real-box OCR regions (`PageRegionsHook`) + offline Marian NMT (zero dummy boxes!).
        if (self.page_regions_hook) |reg_hook| {
            if (self.regions_exec) |exec_fn| {
                if (exec_fn(self, reg_hook, out_bubbles)) |count| {
                    return .{ .completed = count };
                }
            }
        }

        return .failed;
    }

    fn cancelVtable(ctx: *anyopaque) void {
        const self: *LocalTranslateRunner = @ptrCast(@alignCast(ctx));
        self.pending = false;
    }

    fn runEthosDetOcrPipeline(
        self: *LocalTranslateRunner,
        det_ocr: EthosU55DetOcrHook,
        out_bubbles: []overlay.TranslatedBubble,
    ) ?usize {
        const bufs = self.bufs orelse return null;
        const det_npub = self.resident_det_npub;
        const ocr_npub = self.resident_ocr_npub;

        var text_map: [4096]i8 = undefined;
        var bubble_map: [4096]i8 = undefined;
        const det_res = det_ocr.run_detector(
            det_ocr.ctx,
            self.pending_req.book_id,
            self.pending_req.page_index,
            det_npub,
            &text_map,
            &bubble_map,
        ) orelse return null;

        const map_pixels: usize = @as(usize, det_res.map_width) * @as(usize, det_res.map_height);
        if (map_pixels == 0 or map_pixels > text_map.len) return null;

        var det_lines: [64]fw_translate.DetLine = undefined;
        var det_bubbles: [overlay.max_bubbles]fw_translate.DetBubble = undefined;
        const det_cfg = fw_translate.DetCfg{
            .map_width = det_res.map_width,
            .map_height = det_res.map_height,
            .page_width = if (det_res.page_width > 0) det_res.page_width else det_res.map_width,
            .page_height = if (det_res.page_height > 0) det_res.page_height else det_res.map_height,
            .reading_order = det_res.reading_order,
        };
        const summary = fw_translate.detector_post.postProcessI8(
            text_map[0..map_pixels],
            det_res.text_scale,
            det_res.text_zp,
            if (det_res.has_bubble_map) bubble_map[0..map_pixels] else null,
            det_res.bubble_scale,
            det_res.bubble_zp,
            det_cfg,
            bufs.work_scratch,
            &det_lines,
            &det_bubbles,
        ) catch return null;

        // Resolve CTC charset table (embedded TCHR region inside OCR .NPUB or resident TCHR).
        const tchr_bytes = if (self.resident_charset.len >= fw_translate.ctc_decode.header_bytes)
            self.resident_charset
        else
            npu_probe.findBakedRegionByMagic(ocr_npub, .other, fw_translate.ctc_decode.magic) orelse return null;
        const charset = fw_translate.ctc_decode.CharsetView.open(tchr_bytes) catch return null;

        const tmnt_opt = self.loadTmntBytes(self.pending_req.source_lang);
        const hint_lang = bridge.toFwLanguage(self.pending_req.source_lang);

        var count: usize = 0;
        var logits_buf: [2048]i8 = undefined;
        const limit = @min(@as(usize, summary.bubble_count), out_bubbles.len);

        for (det_bubbles[0..limit]) |db| {
            const box = overlay.Rect{ .x = db.x, .y = db.y, .w = db.w, .h = db.h };
            const vertical = db.text_orientation != .horizontal;
            const ocr_res = det_ocr.run_ocr(
                det_ocr.ctx,
                self.pending_req.book_id,
                self.pending_req.page_index,
                ocr_npub,
                box,
                vertical,
                &logits_buf,
            ) orelse continue;

            const needed_logits: usize = @as(usize, ocr_res.time_steps) * @as(usize, ocr_res.class_stride);
            if (needed_logits == 0 or needed_logits > logits_buf.len) continue;

            var src_buf: [overlay.max_source_text_len]u8 = @splat(0);
            const ctc_res = fw_translate.ctc_decode.decodeI8(
                charset,
                logits_buf[0..needed_logits],
                ocr_res.quant_scale,
                ocr_res.zero_point,
                .{
                    .time_steps = ocr_res.time_steps,
                    .class_stride = ocr_res.class_stride,
                    .score_mode = ocr_res.score_mode,
                },
                &src_buf,
            ) catch continue;
            const src_txt = src_buf[0..@min(ctc_res.text_bytes, src_buf.len)];
            if (src_txt.len == 0) continue;

            if (fw_translate.lang.selectLanguage(hint_lang, src_txt)) |sel| {
                self.last_detected_lang = sel.language;
            } else |_| {}

            var tr_buf: [overlay.max_translated_text_len]u8 = @splat(0);
            const translated: []const u8 = if (tmnt_opt) |tmnt_bytes|
                translateWithGlossary(tmnt_bytes, self.glossary, src_txt, bufs.work_scratch, &tr_buf) catch src_txt
            else
                src_txt;
            if (tmnt_opt != null) self.last_nmt_runs +|= 1;

            var b = overlay.TranslateOverlay.makeBubble(
                @intCast(count + 1),
                box,
                src_txt,
                translated,
                @intCast(@min(ctc_res.confidence_bps / 100, 100)),
                vertical,
            );
            b.shape = mapSidecarShape(db.shape);
            out_bubbles[count] = b;
            count += 1;
        }
        return count;
    }

    fn runRegionsNmtPipeline(
        self: *LocalTranslateRunner,
        reg_hook: PageRegionsHook,
        out_bubbles: []overlay.TranslatedBubble,
    ) ?usize {
        const bufs = self.bufs orelse return null;
        const tmnt_bytes = self.loadTmntBytes(self.pending_req.source_lang) orelse return null;

        var regions: [overlay.max_bubbles]PageRegion = @splat(.{});
        const reg_count = reg_hook.read(self.pending_req.book_id, self.pending_req.page_index, &regions);
        if (reg_count == 0) return 0;

        var count: usize = 0;
        const limit = @min(reg_count, out_bubbles.len);
        for (regions[0..limit]) |reg| {
            if (reg.box.w == 0 or reg.box.h == 0 or reg.source_len == 0) continue;
            var out_txt: [overlay.max_translated_text_len]u8 = @splat(0);
            const tr = translateWithGlossary(
                tmnt_bytes,
                self.glossary,
                reg.sourceText(),
                bufs.work_scratch,
                &out_txt,
            ) catch continue;

            var b = overlay.TranslateOverlay.makeBubble(
                @intCast(count + 1),
                reg.box,
                reg.sourceText(),
                tr,
                reg.confidence_pct,
                reg.vertical_source,
            );
            b.is_sfx = reg.is_sfx;
            b.shape = reg.shape;
            out_bubbles[count] = b;
            count += 1;
            self.last_nmt_runs +|= 1;
        }
        return count;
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

    fn loadTmntBytes(self: *LocalTranslateRunner, src: overlay.Language) ?[]const u8 {
        if (self.resident_tmnt.len >= fw_translate.marian_container.header_bytes) {
            return self.resident_tmnt;
        }
        const hk = self.file_hook orelse return null;
        const bufs = self.bufs orelse return null;
        self.last_staging_available_bytes = bufs.asset_scratch.len;

        const lang_path = bridge.nmtModelPathFor(src);
        const candidates = [_][]const u8{ lang_path, bridge.default_nmt_model_path };
        for (candidates) |path| {
            if (self.range_hook) |rh| {
                if (rh.fileSize(path)) |sz| {
                    self.last_staging_required_bytes = sz;
                    if (sz > bufs.asset_scratch.len) {
                        self.staging_buffer_too_small = true;
                        continue;
                    }
                }
            }
            if (hk.read(path, bufs.asset_scratch)) |n| {
                if (n >= fw_translate.marian_container.header_bytes and n <= bufs.asset_scratch.len) {
                    return bufs.asset_scratch[0..n];
                }
            }
        }
        return null;
    }
};

fn mapSidecarShape(shape: fw_translate.sidecar.Shape) overlay.BubbleShape {
    return switch (shape) {
        .rect => .rect,
        .rounded_rect => .rounded_rect,
        .ellipse => .ellipse,
        .cloud => .cloud,
    };
}

fn copyUtf8U16(dst: []u8, src: []const u8) u16 {
    const n = ui_gfx.utf8SafeLen(src[0..@min(src.len, dst.len)]);
    @memcpy(dst[0..n], src[0..n]);
    return @intCast(n);
}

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
            .shape = switch (rec.shape) {
                @backingInt(fw_translate.sidecar.Shape.rounded_rect) => .rounded_rect,
                @backingInt(fw_translate.sidecar.Shape.ellipse) => .ellipse,
                @backingInt(fw_translate.sidecar.Shape.cloud) => .cloud,
                else => .rect,
            },
            .corner_radius = rec.corner_radius,
            .font_size_px = rec.font_size_px,
        };
        b.source_len = copyUtf8U16(&b.source_buf, src_txt);
        b.translated_len = copyUtf8U16(&b.translated_buf, eng_txt);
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

    try std.testing.expectEqual(overlay.NpuAvailability.model_missing, backend.availability(.ja, .en));
    try std.testing.expectEqual(overlay.NpuAvailability.unavailable, backend.availability(.en, .fr));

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
            try std.testing.expectEqual(overlay.BubbleShape.ellipse, out[0].shape);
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

test "LocalTranslateRunner runs Ethos-U55 DET/OCR pipeline with real detector boxes (no dummy box)" {
    // Build a valid TCHR charset: [0=blank, 1="H", 2="i"].
    const glyphs = [_][]const u8{ "", "H", "i" };
    var tchr_buf: [256]u8 = undefined;
    const tchr_len = try fw_translate.ctc_decode.writeCharset(.{
        .ocr_model = .japanese,
        .blank_index = 0,
    }, &glyphs, &tchr_buf);

    const MockEthos = struct {
        fn runDet(
            _: ?*anyopaque,
            _: u32,
            _: u32,
            _: []const u8,
            out_text_map: []i8,
            _: []i8,
        ) ?DetTensorResult {
            // 16x16 map representing an 800x800 page; activate a 4x2 text region at (4..8, 6..8).
            @memset(out_text_map[0..256], -100);
            var y: usize = 6;
            while (y < 8) : (y += 1) {
                var x: usize = 4;
                while (x < 8) : (x += 1) {
                    out_text_map[y * 16 + x] = 100;
                }
            }
            return .{
                .map_width = 16,
                .map_height = 16,
                .page_width = 800,
                .page_height = 800,
                .text_scale = 1.0 / 127.0,
                .text_zp = 0,
                .has_bubble_map = false,
                .reading_order = .manga_rtl,
            };
        }

        fn runOcr(
            _: ?*anyopaque,
            _: u32,
            _: u32,
            _: []const u8,
            _: overlay.Rect,
            _: bool,
            out_logits: []i8,
        ) ?OcrTensorResult {
            // 3 timesteps x 3 classes: [H, blank, i] -> decodes "Hi".
            const data = [_]i8{
                -40, 80,  -40,
                80,  -40, -40,
                -40, -40, 80,
            };
            @memcpy(out_logits[0..data.len], &data);
            return .{
                .time_steps = 3,
                .class_stride = 3,
                .quant_scale = 1.0 / 16.0,
                .zero_point = 0,
                .score_mode = .logits,
            };
        }
    };

    var asset_buf: [1024]u8 = undefined;
    var work_buf: [64 * 1024]u8 = undefined;
    var runner = LocalTranslateRunner{};
    runner.setBuffers(.{ .asset_scratch = &asset_buf, .work_scratch = &work_buf });
    runner.setDetOcrHook(.{ .run_detector = MockEthos.runDet, .run_ocr = MockEthos.runOcr });
    runner.bindResidentCharset(tchr_buf[0..tchr_len]);

    const backend = runner.asNpuBackend();
    try std.testing.expect(backend.submit(.{
        .book_id = 5,
        .page_index = 2,
        .source_lang = .ja,
        .target_lang = .en,
    }));

    var out: [4]overlay.TranslatedBubble = @splat(.{});
    switch (backend.poll(&out)) {
        .completed => |n| {
            try std.testing.expectEqual(@as(usize, 1), n);
            // Detector box must come from real 16x16 -> 800x800 region (x=200, y=300), NOT dummy {40,60,400,120}!
            try std.testing.expect(out[0].box.x >= 180 and out[0].box.x <= 220);
            try std.testing.expect(out[0].box.y >= 280 and out[0].box.y <= 320);
            try std.testing.expect(out[0].box.x != 40);
            try std.testing.expectEqualStrings("Hi", out[0].sourceText());
            try std.testing.expect(out[0].confidence_pct >= 80);
        },
        else => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(@as(u32, 1), runner.last_det_ocr_runs);

    // Staging capacity check verifies > 4 MiB contract.
    try std.testing.expect(recommended_tmnt_sdram_bytes > 4 * 1024 * 1024);
    try std.testing.expect(!runner.canStageModelBytes(20 * 1024 * 1024));
}

test "LocalTranslateRunner rejects corrupt TMNT in translateTextWithTmnt and binds cleanly to TranslateBridge (M5)" {
    var work: [4096]u8 = undefined;
    var out: [128]u8 = undefined;
    try std.testing.expectError(
        error.InvalidSize,
        LocalTranslateRunner.translateTextWithTmnt("bad", "hello", &work, &out),
    );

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
