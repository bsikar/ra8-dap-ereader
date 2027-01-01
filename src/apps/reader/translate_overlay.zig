//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Offline Ethos-U55 NPU manga translation bubble overlay state machine.
//! Manages toggle state, source/target language selection, overlay & SFX styles,
//! confidence badges, viewport-transformed hit-testing, unobstructed original-art
//! peek, actionable retry/diagnostic banners, persistent chapter-queue awareness,
//! and graceful fallback when the NPU is unavailable, thermal-throttled, or
//! missing language packs.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
pub const coords = @import("translate_coords.zig");
pub const jobs = @import("translate_jobs.zig");

pub const max_bubbles: usize = 64;
pub const max_source_text_len: usize = 384;
pub const max_translated_text_len: usize = 512;
pub const max_status_msg_len: usize = 128;

pub const ViewportTransform = coords.ViewportTransform;
pub const PagePoint = coords.PagePoint;

pub const Language = enum(u8) {
    auto = 0,
    ja = 1,
    ko = 2,
    zh_hans = 3,
    zh_hant = 4,
    en = 5,
    es = 6,
    fr = 7,
    de = 8,

    pub fn isoCode(self: Language) []const u8 {
        return switch (self) {
            .auto => "auto",
            .ja => "ja",
            .ko => "ko",
            .zh_hans => "zh-Hans",
            .zh_hant => "zh-Hant",
            .en => "en",
            .es => "es",
            .fr => "fr",
            .de => "de",
        };
    }

    pub fn displayName(self: Language) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .ja => "Japanese",
            .ko => "Korean",
            .zh_hans => "Chinese (Simp)",
            .zh_hant => "Chinese (Trad)",
            .en => "English",
            .es => "Spanish",
            .fr => "French",
            .de => "German",
        };
    }

    pub fn nextSourcePreset(self: Language) Language {
        return switch (self) {
            .auto => .ja,
            .ja => .ko,
            .ko => .zh_hans,
            .zh_hans => .zh_hant,
            .zh_hant => .auto,
            else => .auto,
        };
    }
};

pub const NpuAvailability = enum(u8) {
    available = 0,
    busy = 1,
    thermal_throttled = 2,
    model_missing = 3,
    unavailable = 4,
};

pub const OverlayStatus = enum(u8) {
    disabled = 0,
    idle = 1,
    detecting_bubbles = 2,
    translating = 3,
    ready = 4,
    fallback_no_npu = 5,
    fallback_thermal = 6,
    fallback_model_missing = 7,
    error_recoverable = 8,

    pub fn isFallback(self: OverlayStatus) bool {
        return switch (self) {
            .fallback_no_npu, .fallback_thermal, .fallback_model_missing => true,
            else => false,
        };
    }
};

pub const ConfidenceBadge = enum(u8) {
    low = 0,
    medium = 1,
    high = 2,

    pub fn fromPercent(pct: u8) ConfidenceBadge {
        if (pct >= 85) return .high;
        if (pct >= 60) return .medium;
        return .low;
    }

    pub fn label(self: ConfidenceBadge) []const u8 {
        return switch (self) {
            .high => "HIGH",
            .medium => "MED",
            .low => "LOW",
        };
    }
};

pub const RenderStyle = enum(u8) {
    opaque_white_fill = 0,
    bordered_callout = 1,
    translucent_badge = 2,
    caption_below = 3,
    side_by_side_card = 4,

    pub fn label(self: RenderStyle) []const u8 {
        return switch (self) {
            .opaque_white_fill => "Bubble Replace",
            .bordered_callout => "Bordered Callout",
            .translucent_badge => "Translucent Badge",
            .caption_below => "Caption Below",
            .side_by_side_card => "Side-by-Side Card",
        };
    }

    pub fn next(self: RenderStyle) RenderStyle {
        return switch (self) {
            .opaque_white_fill => .bordered_callout,
            .bordered_callout => .translucent_badge,
            .translucent_badge => .caption_below,
            .caption_below => .side_by_side_card,
            .side_by_side_card => .opaque_white_fill,
        };
    }
};

pub const SfxHandling = enum(u8) {
    hide = 0,
    margin = 1,
    inline_overlay = 2,

    pub fn label(self: SfxHandling) []const u8 {
        return switch (self) {
            .hide => "Hide SFX",
            .margin => "Margin SFX",
            .inline_overlay => "Inline SFX",
        };
    }

    pub fn next(self: SfxHandling) SfxHandling {
        return switch (self) {
            .hide => .margin,
            .margin => .inline_overlay,
            .inline_overlay => .hide,
        };
    }
};

pub const BubbleShape = enum(u8) {
    rect = 0,
    rounded_rect = 1,
    ellipse = 2,
    cloud = 3,
};

pub const BannerTapAction = enum(u8) {
    none = 0,
    retried = 1,
    open_pack_diagnostics = 2,
    open_translate_sheet = 3,
};

pub const TapOutcome = union(enum) {
    none,
    bubble_peek_toggled: usize,
    banner_action: BannerTapAction,
};

pub const ChapterProgressSummary = struct {
    active: bool = false,
    paused: bool = false,
    queued_chapters: u16 = 0,
    pages_done: u16 = 0,
    pages_total: u16 = 0,
    eta_seconds: ?u32 = null,

    pub fn percent(self: ChapterProgressSummary) u8 {
        if (self.pages_total == 0) return 0;
        const pct: u32 = (@as(u32, self.pages_done) * 100) / @as(u32, self.pages_total);
        return @intCast(@min(pct, 100));
    }
};

pub const Rect = struct {
    x: u16 = 0,
    y: u16 = 0,
    w: u16 = 0,
    h: u16 = 0,

    pub fn contains(self: Rect, px: u16, py: u16) bool {
        if (self.w == 0 or self.h == 0) return false;
        const x1: u32 = @as(u32, self.x) + @as(u32, self.w);
        const y1: u32 = @as(u32, self.y) + @as(u32, self.h);
        return px >= self.x and @as(u32, px) < x1 and py >= self.y and @as(u32, py) < y1;
    }
};

pub const TranslatedBubble = struct {
    id: u16 = 0,
    box: Rect = .{},
    source_buf: [max_source_text_len]u8 = @splat(0),
    source_len: u16 = 0,
    translated_buf: [max_translated_text_len]u8 = @splat(0),
    translated_len: u16 = 0,
    confidence_pct: u8 = 0,
    vertical_source: bool = true,
    show_original: bool = false,
    inspect_open: bool = false,
    is_sfx: bool = false,
    shape: BubbleShape = .rect,
    corner_radius: u16 = 0,
    font_size_px: u16 = 0,

    pub fn sourceText(self: *const TranslatedBubble) []const u8 {
        return self.source_buf[0..self.source_len];
    }

    pub fn translatedText(self: *const TranslatedBubble) []const u8 {
        return self.translated_buf[0..self.translated_len];
    }

    pub fn activeText(self: *const TranslatedBubble) []const u8 {
        return if (self.show_original) self.sourceText() else self.translatedText();
    }

    pub fn badge(self: *const TranslatedBubble) ConfidenceBadge {
        return ConfidenceBadge.fromPercent(self.confidence_pct);
    }
};

/// Returns false when `show_original` is active so callers skip painting any opaque
/// bubble mask and reveal clean unobstructed manga artwork underneath.
pub fn shouldPaintBubbleMask(bubble: *const TranslatedBubble) bool {
    return !bubble.show_original;
}

pub const TranslateJobRequest = struct {
    book_id: u32,
    page_index: u32,
    source_lang: Language,
    target_lang: Language,
};

pub const PollOutcome = union(enum) {
    pending_detect,
    pending_translate: u8,
    completed: usize,
    failed,
};

/// Optional hardware NPU backend vtable (Ethos-U55 / `fw_translate`).
pub const NpuBackend = struct {
    ctx: *anyopaque,
    availability_fn: *const fn (ctx: *anyopaque, src: Language, dst: Language) NpuAvailability,
    submit_fn: *const fn (ctx: *anyopaque, req: TranslateJobRequest) bool,
    poll_fn: *const fn (ctx: *anyopaque, out_bubbles: []TranslatedBubble) PollOutcome,
    cancel_fn: *const fn (ctx: *anyopaque) void,
    /// Optional book-aware availability hook allowing `.TRN1` sidecar check before NPU models.
    availability_for_book_fn: ?*const fn (ctx: *anyopaque, book_id: u32, src: Language, dst: Language) NpuAvailability = null,

    pub fn availability(self: NpuBackend, src: Language, dst: Language) NpuAvailability {
        return self.availability_fn(self.ctx, src, dst);
    }

    pub fn availabilityForBook(self: NpuBackend, book_id: u32, src: Language, dst: Language) NpuAvailability {
        if (self.availability_for_book_fn) |f| {
            return f(self.ctx, book_id, src, dst);
        }
        return self.availability_fn(self.ctx, src, dst);
    }

    pub fn submit(self: NpuBackend, req: TranslateJobRequest) bool {
        return self.submit_fn(self.ctx, req);
    }

    pub fn poll(self: NpuBackend, out_bubbles: []TranslatedBubble) PollOutcome {
        return self.poll_fn(self.ctx, out_bubbles);
    }

    pub fn cancel(self: NpuBackend) void {
        self.cancel_fn(self.ctx);
    }
};

pub const TranslateOverlay = struct {
    enabled: bool = false,
    source_lang: Language = .ja,
    target_lang: Language = .en,
    render_style: RenderStyle = .opaque_white_fill,
    sfx_handling: SfxHandling = .margin,
    show_confidence_badges: bool = true,
    preserve_queue_on_page_turn: bool = true,
    status: OverlayStatus = .disabled,
    progress_pct: u8 = 0,
    retry_count: u16 = 0,
    glossary_revision: u32 = 0,
    active_book_id: u32 = 0,
    active_page_index: u32 = 0,
    viewport_xform: ?ViewportTransform = null,
    chapter_progress: ChapterProgressSummary = .{},
    bubbles: [max_bubbles]TranslatedBubble = @splat(.{}),
    bubble_count: usize = 0,
    status_msg_buf: [max_status_msg_len]u8 = @splat(0),
    status_msg_len: u8 = 0,
    backend: ?NpuBackend = null,

    pub fn init(backend: ?NpuBackend) TranslateOverlay {
        return .{ .backend = backend };
    }

    pub fn setBackend(self: *TranslateOverlay, backend: ?NpuBackend) void {
        self.backend = backend;
    }

    pub fn setViewportTransform(self: *TranslateOverlay, xform: ?ViewportTransform) void {
        self.viewport_xform = xform;
    }

    pub fn setRenderStyle(self: *TranslateOverlay, style: RenderStyle) void {
        self.render_style = style;
    }

    pub fn cycleRenderStyle(self: *TranslateOverlay) RenderStyle {
        self.render_style = self.render_style.next();
        return self.render_style;
    }

    pub fn setSfxHandling(self: *TranslateOverlay, mode: SfxHandling) void {
        self.sfx_handling = mode;
    }

    pub fn cycleSfxHandling(self: *TranslateOverlay) SfxHandling {
        self.sfx_handling = self.sfx_handling.next();
        return self.sfx_handling;
    }

    pub fn cycleSourceLanguage(self: *TranslateOverlay) Language {
        const next_src = self.source_lang.nextSourcePreset();
        self.setLanguages(next_src, self.target_lang);
        return self.source_lang;
    }

    pub fn setChapterProgress(self: *TranslateOverlay, progress: ChapterProgressSummary) void {
        self.chapter_progress = progress;
    }

    pub fn notifyGlossaryUpdated(self: *TranslateOverlay, new_revision: u32) OverlayStatus {
        self.glossary_revision = new_revision;
        if (!self.enabled) return self.status;
        return self.requestPage(self.active_book_id, self.active_page_index);
    }

    pub fn statusMessage(self: *const TranslateOverlay) []const u8 {
        return self.status_msg_buf[0..self.status_msg_len];
    }

    pub fn setLanguages(self: *TranslateOverlay, source: Language, target: Language) void {
        const resolved_target: Language = if (target == .auto) .en else target;
        const changed = self.source_lang != source or self.target_lang != resolved_target;
        self.source_lang = source;
        self.target_lang = resolved_target;
        if (changed and self.enabled) {
            self.clearBubbles();
            _ = self.requestPage(self.active_book_id, self.active_page_index);
        }
    }

    pub fn toggle(self: *TranslateOverlay, book_id: u32, page_index: u32) OverlayStatus {
        return self.setEnabled(!self.enabled, book_id, page_index);
    }

    pub fn setEnabled(self: *TranslateOverlay, enable: bool, book_id: u32, page_index: u32) OverlayStatus {
        self.enabled = enable;
        if (!enable) {
            if (!self.chapter_progress.active) {
                if (self.backend) |b| b.cancel();
            }
            self.clearBubbles();
            self.status = .disabled;
            self.progress_pct = 0;
            self.setStatusMsg("Translation overlay off");
            return self.status;
        }
        return self.requestPage(book_id, page_index);
    }

    /// Invalidates cached bubbles on page change and starts a fresh pass if enabled.
    /// Preserves any background chapter translation queue when `preserve_queue_on_page_turn`
    /// is active (never cancels the background queue on a page turn).
    pub fn onPageChanged(self: *TranslateOverlay, book_id: u32, page_index: u32) OverlayStatus {
        if (self.active_book_id == book_id and self.active_page_index == page_index and self.status == .ready) {
            return self.status;
        }
        if (!self.preserve_queue_on_page_turn and (self.status == .detecting_bubbles or self.status == .translating)) {
            if (self.backend) |b| b.cancel();
        }
        self.active_book_id = book_id;
        self.active_page_index = page_index;
        self.clearBubbles();
        if (!self.enabled) {
            self.status = .disabled;
            return self.status;
        }
        return self.requestPage(book_id, page_index);
    }

    pub fn requestPage(self: *TranslateOverlay, book_id: u32, page_index: u32) OverlayStatus {
        self.active_book_id = book_id;
        self.active_page_index = page_index;
        self.clearBubbles();
        self.progress_pct = 0;

        if (!self.enabled) {
            self.status = .disabled;
            return self.status;
        }

        const backend = self.backend orelse {
            self.status = .fallback_no_npu;
            self.setStatusMsg("Offline translation unavailable; showing original page");
            return self.status;
        };

        switch (backend.availabilityForBook(book_id, self.source_lang, self.target_lang)) {
            .available => {},
            .busy => {
                self.status = .detecting_bubbles;
                self.setStatusMsg("Translation busy; page queued");
                return self.status;
            },
            .thermal_throttled => {
                self.status = .fallback_thermal;
                self.setStatusMsg("Offline translation paused while device cools down");
                return self.status;
            },
            .model_missing => {
                self.status = .fallback_model_missing;
                var msg_buf: [max_status_msg_len]u8 = undefined;
                var w = ui_gfx.fmt.SliceWriter.init(&msg_buf);
                w.writeSlice("Pack missing (");
                w.writeSlice(self.source_lang.isoCode());
                w.writeSlice("->");
                w.writeSlice(self.target_lang.isoCode());
                w.writeSlice("); tap for SD status & rescan");
                self.setStatusMsg(w.written());
                return self.status;
            },
            .unavailable => {
                self.status = .fallback_no_npu;
                self.setStatusMsg("Offline translation unavailable; showing original page");
                return self.status;
            },
        }

        const submitted = backend.submit(.{
            .book_id = book_id,
            .page_index = page_index,
            .source_lang = self.source_lang,
            .target_lang = self.target_lang,
        });
        if (!submitted) {
            self.status = .error_recoverable;
            self.setStatusMsg("Failed to start translation; tap to retry");
            return self.status;
        }

        self.status = .detecting_bubbles;
        self.setStatusMsg("Detecting speech bubbles...");
        return self.status;
    }

    /// Retries the active page translation after an error or fallback state.
    pub fn retry(self: *TranslateOverlay) OverlayStatus {
        if (!self.enabled) return self.status;
        self.retry_count +|= 1;
        return self.requestPage(self.active_book_id, self.active_page_index);
    }

    /// Handles a tap on the status/error banner (fixes dead retry & pack-status banners).
    pub fn tapBanner(self: *TranslateOverlay) BannerTapAction {
        if (!self.enabled) return .none;
        return switch (self.status) {
            .error_recoverable => blk: {
                _ = self.retry();
                break :blk .retried;
            },
            .fallback_model_missing => .open_pack_diagnostics,
            .detecting_bubbles, .translating => .open_translate_sheet,
            else => .none,
        };
    }

    /// Unified tap dispatcher checking the status banner first (when not ready) and
    /// otherwise performing viewport-transformed bubble peek hit-testing.
    pub fn tapAt(self: *TranslateOverlay, x: u16, y: u16, banner_rect: Rect) TapOutcome {
        if (!self.enabled) return .none;
        if (self.status != .ready and banner_rect.contains(x, y)) {
            const act = self.tapBanner();
            if (act != .none) return .{ .banner_action = act };
        }
        if (self.tapBubbleAt(x, y)) |idx| {
            return .{ .bubble_peek_toggled = idx };
        }
        return .none;
    }

    pub fn poll(self: *TranslateOverlay) OverlayStatus {
        if (!self.enabled) return self.status;
        if (self.status != .detecting_bubbles and self.status != .translating) return self.status;
        const backend = self.backend orelse {
            self.status = .fallback_no_npu;
            self.setStatusMsg("Offline translation unavailable; showing original page");
            return self.status;
        };

        switch (backend.poll(&self.bubbles)) {
            .pending_detect => {
                self.status = .detecting_bubbles;
                self.progress_pct = 20;
            },
            .pending_translate => |pct| {
                self.status = .translating;
                self.progress_pct = @min(pct, 99);
                self.setStatusMsg("Translating speech bubbles...");
            },
            .completed => |count| {
                self.bubble_count = @min(count, max_bubbles);
                for (self.bubbles[0..self.bubble_count]) |*b| {
                    b.confidence_pct = @min(b.confidence_pct, 100);
                }
                self.status = .ready;
                self.progress_pct = 100;
                self.retry_count = 0;
                self.setStatusMsg("Translation ready");
            },
            .failed => {
                self.clearBubbles();
                self.status = .error_recoverable;
                self.progress_pct = 0;
                self.setStatusMsg("Translation failed");
            },
        }
        return self.status;
    }

    /// Cancels in-flight single-page NPU work cleanly on suspend, or pauses
    /// gracefully without cancelling when a persistent chapter queue is active.
    pub fn onSuspend(self: *TranslateOverlay) void {
        self.onSuspendWithMode(self.chapter_progress.active);
    }

    pub fn onSuspendWithMode(self: *TranslateOverlay, preserve_background_chapter: bool) void {
        if (preserve_background_chapter) {
            self.chapter_progress.paused = true;
            if (self.status == .detecting_bubbles or self.status == .translating) {
                self.status = .idle;
                self.setStatusMsg("Chapter queue paused (resumable)");
            }
            return;
        }
        if (self.status == .detecting_bubbles or self.status == .translating) {
            if (self.backend) |b| b.cancel();
            self.status = .idle;
            self.progress_pct = 0;
        }
    }

    /// Hit-tests `(x, y)` against ready bubbles (mapping through `viewport_xform` when
    /// attached) and toggles unobstructed original-artwork peek.
    pub fn tapBubbleAt(self: *TranslateOverlay, x: u16, y: u16) ?usize {
        if (self.viewport_xform) |xf| {
            return self.tapBubbleAtScreen(x, y, xf);
        }
        return self.tapBubbleAtPage(x, y);
    }

    pub fn tapBubbleAtScreen(self: *TranslateOverlay, screen_x: u16, screen_y: u16, xform: ViewportTransform) ?usize {
        const pt = coords.screenToPagePoint(xform, screen_x, screen_y) orelse return null;
        return self.tapBubbleAtPage(pt.x, pt.y);
    }

    pub fn tapBubbleAtPage(self: *TranslateOverlay, page_x: u16, page_y: u16) ?usize {
        if (!self.enabled or self.status != .ready) return null;
        for (0..self.bubble_count) |i| {
            if (self.bubbles[i].box.contains(page_x, page_y)) {
                self.bubbles[i].show_original = !self.bubbles[i].show_original;
                if (!self.bubbles[i].show_original) {
                    self.bubbles[i].inspect_open = false;
                }
                return i;
            }
        }
        return null;
    }

    /// Long-press hit-test opens the inspect/glossary card for a bubble without blocking tap peek.
    pub fn longPressBubbleAt(self: *TranslateOverlay, x: u16, y: u16) ?usize {
        if (!self.enabled or self.status != .ready) return null;
        const pt: PagePoint = if (self.viewport_xform) |xf|
            coords.screenToPagePoint(xf, x, y) orelse return null
        else
            .{ .x = x, .y = y };

        for (0..self.bubble_count) |i| {
            if (self.bubbles[i].box.contains(pt.x, pt.y)) {
                self.bubbles[i].inspect_open = !self.bubbles[i].inspect_open;
                return i;
            }
        }
        return null;
    }

    pub fn meanConfidencePct(self: *const TranslateOverlay) u8 {
        if (self.bubble_count == 0) return 0;
        var sum: u32 = 0;
        for (self.bubbles[0..self.bubble_count]) |b| {
            sum += b.confidence_pct;
        }
        return @intCast(sum / @as(u32, @intCast(self.bubble_count)));
    }

    pub fn makeBubble(
        id: u16,
        box: Rect,
        src: []const u8,
        dst: []const u8,
        confidence_pct: u8,
        vertical_source: bool,
    ) TranslatedBubble {
        var b = TranslatedBubble{
            .id = id,
            .box = box,
            .confidence_pct = @min(confidence_pct, 100),
            .vertical_source = vertical_source,
        };
        const sn = ui_gfx.utf8SafeLen(src[0..@min(src.len, max_source_text_len)]);
        @memcpy(b.source_buf[0..sn], src[0..sn]);
        b.source_len = @intCast(sn);
        const dn = ui_gfx.utf8SafeLen(dst[0..@min(dst.len, max_translated_text_len)]);
        @memcpy(b.translated_buf[0..dn], dst[0..dn]);
        b.translated_len = @intCast(dn);
        return b;
    }

    fn clearBubbles(self: *TranslateOverlay) void {
        self.bubble_count = 0;
    }

    fn setStatusMsg(self: *TranslateOverlay, msg: []const u8) void {
        const n = ui_gfx.utf8SafeLen(msg[0..@min(msg.len, max_status_msg_len)]);
        @memcpy(self.status_msg_buf[0..n], msg[0..n]);
        self.status_msg_len = @intCast(n);
    }
};

test {
    _ = coords;
    _ = jobs;
}

test "translate overlay graceful fallback when NPU is absent or throttled" {
    var ov = TranslateOverlay.init(null);
    try std.testing.expectEqual(OverlayStatus.disabled, ov.status);

    const st = ov.toggle(1, 0);
    try std.testing.expectEqual(OverlayStatus.fallback_no_npu, st);
    try std.testing.expect(st.isFallback());
    try std.testing.expect(ov.statusMessage().len > 0);

    const MockThermal = struct {
        mode: NpuAvailability = .thermal_throttled,
        fn avail(ctx: *anyopaque, _: Language, _: Language) NpuAvailability {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.mode;
        }
        fn submit(_: *anyopaque, _: TranslateJobRequest) bool {
            return false;
        }
        fn poll(_: *anyopaque, _: []TranslatedBubble) PollOutcome {
            return .failed;
        }
        fn cancel(_: *anyopaque) void {}
    };

    var thermal = MockThermal{};
    ov.setBackend(.{
        .ctx = &thermal,
        .availability_fn = MockThermal.avail,
        .submit_fn = MockThermal.submit,
        .poll_fn = MockThermal.poll,
        .cancel_fn = MockThermal.cancel,
    });

    try std.testing.expectEqual(OverlayStatus.fallback_thermal, ov.requestPage(1, 2));
    thermal.mode = .model_missing;
    try std.testing.expectEqual(OverlayStatus.fallback_model_missing, ov.requestPage(1, 3));
    try std.testing.expectEqual(BannerTapAction.open_pack_diagnostics, ov.tapBanner());
}

test "translate overlay NPU lifecycle, confidence badges, viewport hit-test, and unobstructed peek" {
    const MockNpu = struct {
        step: u8 = 0,
        cancelled: u32 = 0,

        fn avail(_: *anyopaque, _: Language, _: Language) NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.step = 0;
            return true;
        }
        fn poll(ctx: *anyopaque, out: []TranslatedBubble) PollOutcome {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.step += 1;
            if (self.step == 1) return .{ .pending_translate = 60 };
            out[0] = TranslateOverlay.makeBubble(
                1,
                .{ .x = 120, .y = 200, .w = 240, .h = 160 },
                "Nani?!",
                "What?!",
                92,
                true,
            );
            out[1] = TranslateOverlay.makeBubble(
                2,
                .{ .x = 600, .y = 400, .w = 200, .h = 120 },
                "Ikuzo!",
                "Let's go!",
                74,
                true,
            );
            return .{ .completed = 2 };
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancelled += 1;
        }
    };

    var npu = MockNpu{};
    var ov = TranslateOverlay.init(.{
        .ctx = &npu,
        .availability_fn = MockNpu.avail,
        .submit_fn = MockNpu.submit,
        .poll_fn = MockNpu.poll,
        .cancel_fn = MockNpu.cancel,
    });

    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.toggle(9, 4));
    try std.testing.expectEqual(OverlayStatus.translating, ov.poll());
    try std.testing.expectEqual(@as(u8, 60), ov.progress_pct);
    try std.testing.expectEqual(OverlayStatus.ready, ov.poll());
    try std.testing.expectEqual(@as(usize, 2), ov.bubble_count);
    try std.testing.expectEqual(ConfidenceBadge.high, ov.bubbles[0].badge());
    try std.testing.expectEqual(ConfidenceBadge.medium, ov.bubbles[1].badge());
    try std.testing.expectEqual(@as(u8, 83), ov.meanConfidencePct());

    try std.testing.expect(shouldPaintBubbleMask(&ov.bubbles[0]));
    try std.testing.expectEqualStrings("What?!", ov.bubbles[0].activeText());
    try std.testing.expectEqual(@as(?usize, 0), ov.tapBubbleAt(180, 260));
    try std.testing.expect(!shouldPaintBubbleMask(&ov.bubbles[0]));
    try std.testing.expectEqualStrings("Nani?!", ov.bubbles[0].activeText());
    try std.testing.expectEqual(@as(?usize, null), ov.tapBubbleAt(10, 10));

    ov.setViewportTransform(.{
        .page_rect = ui_gfx.Rect.init(40, 80, 500, 700),
        .source_w = 1000,
        .source_h = 1400,
        .scroll_y_px = 50,
        .zoom_scale_pct = 100,
        .viewport_w = 600,
        .viewport_h = 800,
    });
    try std.testing.expectEqual(@as(?usize, 0), ov.tapBubbleAt(160, 170));
    try std.testing.expect(shouldPaintBubbleMask(&ov.bubbles[0]));

    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.onPageChanged(9, 5));
    try std.testing.expectEqual(@as(u32, 0), npu.cancelled);
    try std.testing.expectEqual(@as(usize, 0), ov.bubble_count);

    ov.onSuspend();
    try std.testing.expectEqual(@as(u32, 1), npu.cancelled);
    try std.testing.expectEqual(OverlayStatus.idle, ov.status);
}

test "translate overlay retry banner, language/style/SFX controls, and persistent chapter suspend" {
    const FailingNpu = struct {
        fail_submit: bool = true,
        cancels: u32 = 0,
        submits: u32 = 0,

        fn avail(_: *anyopaque, _: Language, _: Language) NpuAvailability {
            return .available;
        }
        fn submit(ctx: *anyopaque, _: TranslateJobRequest) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.submits += 1;
            return !self.fail_submit;
        }
        fn poll(_: *anyopaque, _: []TranslatedBubble) PollOutcome {
            return .failed;
        }
        fn cancel(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cancels += 1;
        }
    };

    var npu = FailingNpu{};
    var ov = TranslateOverlay.init(.{
        .ctx = &npu,
        .availability_fn = FailingNpu.avail,
        .submit_fn = FailingNpu.submit,
        .poll_fn = FailingNpu.poll,
        .cancel_fn = FailingNpu.cancel,
    });

    try std.testing.expectEqual(OverlayStatus.error_recoverable, ov.setEnabled(true, 1, 0));
    npu.fail_submit = false;
    const banner = Rect{ .x = 24, .y = 68, .w = 400, .h = 46 };
    const tap_res = ov.tapAt(100, 90, banner);
    try std.testing.expectEqual(TapOutcome{ .banner_action = .retried }, tap_res);
    try std.testing.expectEqual(@as(u16, 1), ov.retry_count);
    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.status);

    ov.setLanguages(.ko, .auto);
    try std.testing.expectEqual(Language.en, ov.target_lang);
    try std.testing.expectEqual(OverlayStatus.detecting_bubbles, ov.status);
    try std.testing.expectEqual(OverlayStatus.error_recoverable, ov.poll());

    try std.testing.expectEqual(RenderStyle.bordered_callout, ov.cycleRenderStyle());
    try std.testing.expectEqual(SfxHandling.inline_overlay, ov.cycleSfxHandling());
    try std.testing.expectEqual(Language.zh_hans, ov.cycleSourceLanguage());

    ov.setChapterProgress(.{ .active = true, .queued_chapters = 2, .pages_done = 4, .pages_total = 20 });
    ov.onSuspend();
    try std.testing.expectEqual(@as(u32, 0), npu.cancels);
    try std.testing.expect(ov.chapter_progress.paused);

    ov.setChapterProgress(.{});
    try std.testing.expectEqual(OverlayStatus.disabled, ov.setEnabled(false, 1, 0));
    try std.testing.expectEqual(@as(u32, 1), npu.cancels);
}
