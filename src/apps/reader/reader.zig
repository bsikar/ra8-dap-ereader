//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! EPUB, CBZ, CBR, Manga (RTL), and Longstrip reader state machine.
//! Handles tap zones, swipe gestures, hardware buttons, pinch/double-tap zoom,
//! TOC jumping with return history, progress save/resume, and E-Ink refresh planning.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const settings_mod = @import("settings.zig");

pub const ReaderSettings = settings_mod.ReaderSettings;
pub const TapZoneLayout = settings_mod.TapZoneLayout;
pub const display_width_px = settings_mod.display_width_px;
pub const display_height_px = settings_mod.display_height_px;

pub const max_toc_entries: usize = 256;
pub const max_pinned_pages: usize = 4;
pub const idle_settle_delay_ms: u32 = 350;
pub const max_jump_history: usize = 16;
pub const max_toc_title_len: usize = 64;
pub const min_zoom_pct: u16 = 100;
pub const max_zoom_pct: u16 = 400;
pub const double_tap_zoom_pct: u16 = 200;

pub const ReaderError = error{
    NoBookOpen,
    InvalidPage,
    TocFull,
    TocIndexOutOfBounds,
    JumpHistoryEmpty,
};

pub const DocumentFormat = enum(u8) {
    epub = 0,
    cbz = 1,
    cbr = 2,
    manga = 3,
    longstrip = 4,
    pdf = 5,
    txt = 6,
    rbook = 7,
    djvu = 8,
};

pub const ReadingMode = enum(u8) {
    paged_reflow = 0,
    paged_fixed = 1,
    manga_rtl = 2,
    longstrip = 3,

    pub fn fromFormat(fmt: DocumentFormat, rtl_default: bool) ReadingMode {
        return switch (fmt) {
            .manga => .manga_rtl,
            .longstrip => .longstrip,
            .cbz, .cbr, .pdf, .rbook, .djvu => if (rtl_default) .manga_rtl else .paged_fixed,
            .epub, .txt => .paged_reflow,
        };
    }
};

pub const RefreshHint = enum(u8) {
    none = 0,
    a2_pan = 1,
    du_fast = 2,
    gc16_full = 3,
};

pub const HardwareButton = enum(u8) {
    page_next = 0,
    page_prev = 1,
    menu = 2,
    back = 3,
    zoom_in = 4,
    zoom_out = 5,
    translate_toggle = 6,
};

pub const SwipeDirection = enum(u8) {
    left = 0,
    right = 1,
    up = 2,
    down = 3,
};

pub const ReaderAction = enum(u8) {
    none = 0,
    page_changed = 1,
    scrolled = 2,
    zoom_changed = 3,
    hud_toggled = 4,
    translate_toggled = 5,
    exit_to_library = 6,
    reached_book_start = 7,
    reached_book_end = 8,
};

pub const TocEntry = struct {
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    depth: u8 = 0,
    title_buf: [max_toc_title_len]u8 = @splat(0),
    title_len: u8 = 0,

    pub fn title(self: *const TocEntry) []const u8 {
        return self.title_buf[0..self.title_len];
    }
};

pub const SavedPosition = struct {
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    scroll_y_px: u32 = 0,
    progress_permille: u16 = 0,
    timestamp_s: u64 = 0,
};

pub const ZoomState = struct {
    scale_pct: u16 = min_zoom_pct,
    pan_x: i32 = 0,
    pan_y: i32 = 0,
    pinch_active: bool = false,
    pinch_base_scale: u16 = min_zoom_pct,
    pinch_start_dist: u16 = 0,

    pub fn reset(self: *ZoomState) void {
        self.scale_pct = min_zoom_pct;
        self.pan_x = 0;
        self.pan_y = 0;
        self.pinch_active = false;
    }

    pub fn isZoomed(self: ZoomState) bool {
        return self.scale_pct > min_zoom_pct;
    }

    pub fn setScale(self: *ZoomState, new_scale_pct: u16, viewport_w: u16, viewport_h: u16) void {
        self.scale_pct = std.math.clamp(new_scale_pct, min_zoom_pct, max_zoom_pct);
        self.clampPan(viewport_w, viewport_h);
    }

    pub fn stepZoom(self: *ZoomState, delta_pct: i16, viewport_w: u16, viewport_h: u16) void {
        const next: i32 = @as(i32, self.scale_pct) + @as(i32, delta_pct);
        self.setScale(@intCast(std.math.clamp(next, min_zoom_pct, max_zoom_pct)), viewport_w, viewport_h);
    }

    pub fn doubleTapToggle(self: *ZoomState, tap_x: u16, tap_y: u16, viewport_w: u16, viewport_h: u16) void {
        if (self.isZoomed()) {
            self.reset();
            return;
        }
        self.scale_pct = double_tap_zoom_pct;
        const scaled_x: i32 = @intCast((@as(u32, tap_x) * @as(u32, self.scale_pct)) / 100);
        const scaled_y: i32 = @intCast((@as(u32, tap_y) * @as(u32, self.scale_pct)) / 100);
        self.pan_x = scaled_x - @as(i32, viewport_w / 2);
        self.pan_y = scaled_y - @as(i32, viewport_h / 2);
        self.clampPan(viewport_w, viewport_h);
    }

    pub fn pinchBegin(self: *ZoomState, finger_distance_px: u16) void {
        self.pinch_active = true;
        self.pinch_base_scale = self.scale_pct;
        self.pinch_start_dist = @max(finger_distance_px, 1);
    }

    pub fn pinchUpdate(self: *ZoomState, finger_distance_px: u16, viewport_w: u16, viewport_h: u16) void {
        if (!self.pinch_active) return;
        const dist: u32 = @max(finger_distance_px, 1);
        const raw: u32 = (@as(u32, self.pinch_base_scale) * dist) / @as(u32, self.pinch_start_dist);
        self.setScale(@intCast(std.math.clamp(raw, min_zoom_pct, max_zoom_pct)), viewport_w, viewport_h);
    }

    pub fn doubleTapCycle(self: *ZoomState, tap_x: u16, tap_y: u16, page_rect: ui_gfx.Rect) void {
        const next_scale: u16 = if (self.scale_pct < 175) 200 else if (self.scale_pct < 275) 300 else min_zoom_pct;
        if (next_scale == min_zoom_pct) {
            self.reset();
            return;
        }
        const pw: u16 = @max(page_rect.w, 1);
        const ph: u16 = @max(page_rect.h, 1);
        const lx: i32 = @as(i32, std.math.clamp(tap_x, page_rect.x, page_rect.right())) - @as(i32, page_rect.x);
        const ly: i32 = @as(i32, std.math.clamp(tap_y, page_rect.y, page_rect.bottom())) - @as(i32, page_rect.y);
        const old_scale: i32 = @max(@as(i32, self.scale_pct), 100);
        const content_x: i32 = @divTrunc((self.pan_x + lx) * 100, old_scale);
        const content_y: i32 = @divTrunc((self.pan_y + ly) * 100, old_scale);
        self.scale_pct = next_scale;
        self.pan_x = @divTrunc(content_x * @as(i32, next_scale), 100) - @divTrunc(@as(i32, pw), 2);
        self.pan_y = @divTrunc(content_y * @as(i32, next_scale), 100) - @divTrunc(@as(i32, ph), 2);
        self.clampPan(pw, ph);
    }

    pub fn pinchUpdateAnchored(self: *ZoomState, finger_distance_px: u16, focal_x: u16, focal_y: u16, page_rect: ui_gfx.Rect) void {
        if (!self.pinch_active) return;
        const dist: u32 = @max(finger_distance_px, 1);
        const raw: u32 = (@as(u32, self.pinch_base_scale) * dist) / @as(u32, self.pinch_start_dist);
        const next_scale: u16 = @intCast(std.math.clamp(raw, min_zoom_pct, max_zoom_pct));
        const pw: u16 = @max(page_rect.w, 1);
        const ph: u16 = @max(page_rect.h, 1);
        const lx: i32 = @as(i32, std.math.clamp(focal_x, page_rect.x, page_rect.right())) - @as(i32, page_rect.x);
        const ly: i32 = @as(i32, std.math.clamp(focal_y, page_rect.y, page_rect.bottom())) - @as(i32, page_rect.y);
        const old_scale: i32 = @max(@as(i32, self.scale_pct), 100);
        const content_x: i32 = @divTrunc((self.pan_x + lx) * 100, old_scale);
        const content_y: i32 = @divTrunc((self.pan_y + ly) * 100, old_scale);
        self.scale_pct = next_scale;
        self.pan_x = @divTrunc(content_x * @as(i32, next_scale), 100) - lx;
        self.pan_y = @divTrunc(content_y * @as(i32, next_scale), 100) - ly;
        self.clampPan(pw, ph);
    }

    pub fn panToMinimapPermille(self: *ZoomState, norm_x_pm: u16, norm_y_pm: u16, page_w: u16, page_h: u16) void {
        if (!self.isZoomed()) return;
        const scaled_w: i32 = @intCast((@as(u32, page_w) * @as(u32, self.scale_pct)) / 100);
        const scaled_h: i32 = @intCast((@as(u32, page_h) * @as(u32, self.scale_pct)) / 100);
        const cx: i32 = @intCast((@as(u32, @intCast(@max(scaled_w, 1))) * @min(norm_x_pm, 1000)) / 1000);
        const cy: i32 = @intCast((@as(u32, @intCast(@max(scaled_h, 1))) * @min(norm_y_pm, 1000)) / 1000);
        self.pan_x = cx - @as(i32, page_w / 2);
        self.pan_y = cy - @as(i32, page_h / 2);
        self.clampPan(page_w, page_h);
    }

    pub fn pinchEnd(self: *ZoomState) void {
        self.pinch_active = false;
    }

    pub fn pan(self: *ZoomState, dx: i32, dy: i32, viewport_w: u16, viewport_h: u16) void {
        if (!self.isZoomed()) return;
        self.pan_x +|= dx;
        self.pan_y +|= dy;
        self.clampPan(viewport_w, viewport_h);
    }

    pub fn clampPan(self: *ZoomState, viewport_w: u16, viewport_h: u16) void {
        const scaled_w: i32 = @intCast((@as(u32, viewport_w) * @as(u32, self.scale_pct)) / 100);
        const scaled_h: i32 = @intCast((@as(u32, viewport_h) * @as(u32, self.scale_pct)) / 100);
        const max_x: i32 = @max(scaled_w - @as(i32, viewport_w), 0);
        const max_y: i32 = @max(scaled_h - @as(i32, viewport_h), 0);
        self.pan_x = std.math.clamp(self.pan_x, 0, max_x);
        self.pan_y = std.math.clamp(self.pan_y, 0, max_y);
    }
};

pub const JumpEntry = struct {
    chapter_index: u16 = 0,
    page_index: u32 = 0,
};

pub const OpenBookParams = struct {
    book_id: u32,
    format: DocumentFormat,
    total_pages: u32,
    total_chapters: u16 = 0,
    page_height_px: u32 = display_height_px,
    rtl_override: ?bool = null,
    resume_pos: ?SavedPosition = null,
};

pub const ReaderEngine = struct {
    book_open: bool = false,
    book_id: u32 = 0,
    format: DocumentFormat = .epub,
    mode: ReadingMode = .paged_reflow,
    rtl_active: bool = false,
    total_pages: u32 = 1,
    total_chapters: u16 = 0,
    current_page: u32 = 0,
    current_chapter: u16 = 0,
    page_height_px: u32 = display_height_px,
    scroll_y_px: u32 = 0,
    strip_total_height_px: u64 = 0,
    strip_global_y_px: u64 = 0,
    viewport_w: u16 = display_width_px,
    viewport_h: u16 = display_height_px,
    hud_visible: bool = false,
    zoom: ZoomState = .{},
    toc: [max_toc_entries]TocEntry = @splat(.{}),
    toc_count: usize = 0,
    jump_history: [max_jump_history]JumpEntry = @splat(.{}),
    jump_history_len: usize = 0,
    jump_forward: [max_jump_history]SavedPosition = @splat(.{}),
    jump_forward_len: usize = 0,
    pinned_pages: [max_pinned_pages]SavedPosition = @splat(.{}),
    pinned_count: usize = 0,
    scroll_distance_since_gc16_px: u32 = 0,
    settle_timer_ms: u32 = 0,
    settle_pending: bool = false,
    resume_hairline_y: ?u64 = null,
    pages_since_gc16: u16 = 0,
    last_refresh_hint: RefreshHint = .none,
    progress_dirty: bool = false,

    pub fn init() ReaderEngine {
        return .{};
    }

    pub fn openBook(self: *ReaderEngine, params: OpenBookParams, settings: ReaderSettings) void {
        self.book_open = true;
        self.book_id = params.book_id;
        self.format = params.format;
        self.total_pages = @max(params.total_pages, 1);
        self.total_chapters = params.total_chapters;
        self.page_height_px = @max(params.page_height_px, 1);
        self.strip_total_height_px = 0;
        self.strip_global_y_px = 0;
        self.mode = ReadingMode.fromFormat(params.format, settings.rtl_default);
        self.rtl_active = if (params.rtl_override) |ov|
            ov
        else
            (self.mode == .manga_rtl or (settings.rtl_default and self.mode != .longstrip));
        self.hud_visible = false;
        self.zoom.reset();
        self.toc_count = 0;
        self.jump_history_len = 0;
        self.jump_forward_len = 0;
        self.pinned_count = 0;
        self.pages_since_gc16 = 0;
        self.scroll_distance_since_gc16_px = 0;
        self.settle_timer_ms = 0;
        self.settle_pending = false;
        self.resume_hairline_y = null;
        self.last_refresh_hint = .gc16_full;

        if (params.resume_pos) |pos| {
            if (pos.book_id == params.book_id) {
                self.current_page = @min(pos.page_index, self.total_pages -| 1);
                self.current_chapter = pos.chapter_index;
                self.scroll_y_px = @min(pos.scroll_y_px, self.page_height_px -| 1);
            } else {
                self.current_page = 0;
                self.current_chapter = 0;
                self.scroll_y_px = 0;
            }
        } else {
            self.current_page = 0;
            self.current_chapter = 0;
            self.scroll_y_px = 0;
        }
        self.progress_dirty = false;
    }

    pub fn closeBook(self: *ReaderEngine, now_ts: u64) ?SavedPosition {
        if (!self.book_open) return null;
        const snap = self.capturePosition(now_ts);
        self.book_open = false;
        self.total_chapters = 0;
        self.strip_total_height_px = 0;
        self.strip_global_y_px = 0;
        self.hud_visible = false;
        self.zoom.reset();
        return snap;
    }

    pub fn isFixedLayout(self: *const ReaderEngine) bool {
        return self.mode != .paged_reflow;
    }

    pub fn setRtl(self: *ReaderEngine, rtl: bool) void {
        self.rtl_active = rtl;
        if (self.format == .cbz or self.format == .cbr or self.format == .manga or self.format == .rbook or self.format == .pdf or self.format == .djvu) {
            self.mode = if (rtl) .manga_rtl else .paged_fixed;
        }
    }

    pub fn setLongstrip(self: *ReaderEngine, enable: bool) void {
        if (enable) {
            self.mode = .longstrip;
            self.rtl_active = false;
        } else {
            self.mode = if (self.format == .manga) .manga_rtl else .paged_fixed;
            self.rtl_active = (self.mode == .manga_rtl);
            self.scroll_y_px = 0;
            self.strip_total_height_px = 0;
            self.strip_global_y_px = 0;
        }
    }

    pub fn setLongstripLayout(self: *ReaderEngine, total_height_px: u64, slice_count: u32) void {
        self.strip_total_height_px = total_height_px;
        self.total_pages = @max(slice_count, 1);
        const max_g = total_height_px -| @as(u64, self.viewport_h);
        self.strip_global_y_px = @min(self.strip_global_y_px, max_g);
        self.scroll_y_px = @intCast(@min(self.strip_global_y_px, std.math.maxInt(u32)));
    }

    pub fn setLongstripGlobalY(self: *ReaderEngine, global_y: u64) void {
        const total_h = self.effectiveStripTotalHeight();
        const max_g = total_h -| @as(u64, self.viewport_h);
        const clamped = @min(global_y, max_g);
        self.strip_global_y_px = clamped;
        if (self.strip_total_height_px > 0) {
            self.scroll_y_px = @intCast(@min(clamped, std.math.maxInt(u32)));
        } else {
            const ph: u64 = @max(self.page_height_px, 1);
            self.current_page = @intCast(@min(clamped / ph, self.total_pages -| 1));
            self.scroll_y_px = @intCast(clamped % ph);
        }
    }

    pub fn effectiveStripTotalHeight(self: *const ReaderEngine) u64 {
        if (self.strip_total_height_px > 0) return self.strip_total_height_px;
        return @as(u64, self.total_pages) * @as(u64, @max(self.page_height_px, 1));
    }

    pub fn stripGlobalY(self: *const ReaderEngine) u64 {
        if (self.strip_total_height_px > 0) return self.strip_global_y_px;
        return @as(u64, self.current_page) * @as(u64, @max(self.page_height_px, 1)) + @as(u64, self.scroll_y_px);
    }

    pub fn addTocEntry(self: *ReaderEngine, title_text: []const u8, chapter_index: u16, page_index: u32, depth: u8) ReaderError!void {
        if (self.toc_count >= max_toc_entries) return error.TocFull;
        var entry = TocEntry{
            .chapter_index = chapter_index,
            .page_index = @min(page_index, self.total_pages -| 1),
            .depth = @min(depth, 3),
        };
        const n = ui_gfx.utf8SafeLen(title_text[0..@min(title_text.len, max_toc_title_len)]);
        @memcpy(entry.title_buf[0..n], title_text[0..n]);
        entry.title_len = @intCast(n);
        self.toc[self.toc_count] = entry;
        self.toc_count += 1;
    }

    pub fn jumpToToc(self: *ReaderEngine, toc_idx: usize) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (toc_idx >= self.toc_count) return error.TocIndexOutOfBounds;
        const target = self.toc[toc_idx];
        self.pushJumpHistory(self.current_chapter, self.current_page);
        self.current_page = @min(target.page_index, self.total_pages -| 1);
        self.current_chapter = target.chapter_index;
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.hud_visible = false;
        self.pages_since_gc16 = 0;
        self.last_refresh_hint = .gc16_full;
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn jumpToPage(self: *ReaderEngine, page_index: u32, record_history: bool, settings: ReaderSettings) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (page_index >= self.total_pages) return error.InvalidPage;
        if (record_history and page_index != self.current_page) {
            self.pushJumpHistory(self.current_chapter, self.current_page);
        }
        self.current_page = page_index;
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.recordPageTurnRefresh(settings, true);
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn canJumpBack(self: *const ReaderEngine) bool {
        return self.book_open and self.jump_history_len > 0;
    }

    pub fn canJumpForward(self: *const ReaderEngine) bool {
        return self.book_open and self.jump_forward_len > 0;
    }

    pub fn peekJumpBack(self: *const ReaderEngine) ?JumpEntry {
        if (self.jump_history_len == 0) return null;
        return self.jump_history[self.jump_history_len - 1];
    }

    pub fn jumpBack(self: *ReaderEngine) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (self.jump_history_len == 0) return error.JumpHistoryEmpty;
        if (self.jump_forward_len < max_jump_history) {
            self.jump_forward[self.jump_forward_len] = .{
                .book_id = self.book_id,
                .chapter_index = self.current_chapter,
                .page_index = self.current_page,
            };
            self.jump_forward_len += 1;
        }
        self.jump_history_len -= 1;
        const prev = self.jump_history[self.jump_history_len];
        self.current_chapter = prev.chapter_index;
        self.current_page = @min(prev.page_index, self.total_pages -| 1);
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.pages_since_gc16 = 0;
        self.last_refresh_hint = .gc16_full;
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn jumpForward(self: *ReaderEngine) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (self.jump_forward_len == 0) return error.JumpHistoryEmpty;
        self.pushJumpHistoryRaw(self.current_chapter, self.current_page);
        self.jump_forward_len -= 1;
        const nxt = self.jump_forward[self.jump_forward_len];
        self.current_chapter = nxt.chapter_index;
        self.current_page = @min(nxt.page_index, self.total_pages -| 1);
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.syncChapterFromToc();
        self.pages_since_gc16 = 0;
        self.last_refresh_hint = .gc16_full;
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn pinCurrentPage(self: *ReaderEngine) bool {
        if (!self.book_open) return false;
        for (self.pinned_pages[0..self.pinned_count]) |p| {
            if (p.chapter_index == self.current_chapter and p.page_index == self.current_page) return false;
        }
        const snap = SavedPosition{ .book_id = self.book_id, .chapter_index = self.current_chapter, .page_index = self.current_page };
        if (self.pinned_count < max_pinned_pages) {
            self.pinned_pages[self.pinned_count] = snap;
            self.pinned_count += 1;
        } else {
            for (0..max_pinned_pages - 1) |k| self.pinned_pages[k] = self.pinned_pages[k + 1];
            self.pinned_pages[max_pinned_pages - 1] = snap;
        }
        return true;
    }

    pub fn jumpToPinned(self: *ReaderEngine, slot: usize) ReaderError!ReaderAction {
        if (!self.book_open) return error.NoBookOpen;
        if (slot >= self.pinned_count) return error.InvalidPage;
        const p = self.pinned_pages[slot];
        self.pushJumpHistory(self.current_chapter, self.current_page);
        self.current_chapter = p.chapter_index;
        self.current_page = @min(p.page_index, self.total_pages -| 1);
        self.scroll_y_px = 0;
        self.zoom.reset();
        self.last_refresh_hint = .gc16_full;
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn tickSettle(self: *ReaderEngine, dt_ms: u32) bool {
        if (!self.settle_pending) return false;
        if (dt_ms < self.settle_timer_ms) {
            self.settle_timer_ms -= dt_ms;
            return false;
        }
        self.settle_pending = false;
        self.settle_timer_ms = 0;
        self.last_refresh_hint = .gc16_full;
        return true;
    }

    pub fn armIdleSettle(self: *ReaderEngine) void {
        self.settle_pending = true;
        self.settle_timer_ms = idle_settle_delay_ms;
    }

    pub fn wholeBookProgressPermille(self: *const ReaderEngine) u16 {
        if (self.total_chapters > 1 and self.format == .epub) {
            const ch_total: u64 = self.total_chapters;
            const ch_cur: u64 = @min(@as(u64, self.current_chapter), ch_total - 1);
            const pg_total: u64 = @max(self.total_pages, 1);
            const pg_cur: u64 = @min(@as(u64, self.current_page) + 1, pg_total);
            return @intCast(@min((ch_cur * pg_total * 1000 + pg_cur * 1000) / (ch_total * pg_total), 1000));
        }
        return self.progressPermille();
    }

    pub fn nextPage(self: *ReaderEngine, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.current_page + 1 >= self.total_pages) return .reached_book_end;
        const prev_chapter = self.current_chapter;
        self.current_page += 1;
        self.scroll_y_px = 0;
        if (!settings.lock_zoom_across_pages) self.zoom.reset();
        self.syncChapterFromToc();
        self.recordPageTurnRefresh(settings, self.current_chapter != prev_chapter);
        self.progress_dirty = true;
        return .page_changed;
    }

    pub fn prevPage(self: *ReaderEngine, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.current_page == 0) return .reached_book_start;
        const prev_chapter = self.current_chapter;
        self.current_page -= 1;
        self.scroll_y_px = 0;
        if (!settings.lock_zoom_across_pages) self.zoom.reset();
        self.syncChapterFromToc();
        self.recordPageTurnRefresh(settings, self.current_chapter != prev_chapter);
        self.progress_dirty = true;
        return .page_changed;
    }

    /// Scrolls vertically in `.longstrip` mode (automatically stitching across pages).
    pub fn scrollVertical(self: *ReaderEngine, delta_y_px: i32, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.zoom.isZoomed()) {
            self.zoom.pan(0, delta_y_px, self.viewport_w, self.viewport_h);
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
            self.armIdleSettle();
            return .scrolled;
        }
        if (self.mode != .longstrip) {
            return if (delta_y_px > 0) self.nextPage(settings) else self.prevPage(settings);
        }

        const total_h: u64 = self.effectiveStripTotalHeight();
        const cur_global: u64 = self.stripGlobalY();
        const max_global: u64 = total_h -| @as(u64, self.viewport_h);
        const next_global: u64 = if (delta_y_px >= 0)
            @min(cur_global +| @as(u64, @intCast(delta_y_px)), max_global)
        else
            cur_global -| @as(u64, @intCast(-@as(i64, delta_y_px)));

        if (next_global == cur_global) {
            return if (delta_y_px > 0) .reached_book_end else .reached_book_start;
        }
        var page_changed = false;
        self.strip_global_y_px = next_global;
        if (self.strip_total_height_px > 0) {
            self.scroll_y_px = @intCast(@min(next_global, std.math.maxInt(u32)));
            const approx_slice: u32 = @intCast(@min((next_global * self.total_pages) / @max(total_h, 1), self.total_pages -| 1));
            page_changed = approx_slice != self.current_page;
            self.current_page = approx_slice;
        } else {
            const ph: u64 = @max(self.page_height_px, 1);
            const next_page: u32 = @intCast(@min(next_global / ph, self.total_pages -| 1));
            const next_scroll: u32 = @intCast(next_global % ph);
            page_changed = next_page != self.current_page;
            self.current_page = next_page;
            self.scroll_y_px = next_scroll;
        }
        self.syncChapterFromToc();
        self.progress_dirty = true;
        if (page_changed) {}
        const abs_delta: u32 = @intCast(if (delta_y_px < 0) -delta_y_px else delta_y_px);
        self.resume_hairline_y = self.stripGlobalY();
        self.scroll_distance_since_gc16_px +|= abs_delta;
        const screen_h: u32 = @max(self.viewport_h, 1);
        const cadence_screens: u32 = if (settings.gc16_cadence == 0) 1 else settings.gc16_cadence;
        if (self.scroll_distance_since_gc16_px >= screen_h * cadence_screens) {
            self.scroll_distance_since_gc16_px = 0;
            self.settle_pending = false;
            self.last_refresh_hint = .gc16_full;
        } else {
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
            self.armIdleSettle();
        }
        return .scrolled;
    }

    /// Handles single-tap screen coordinates using tap-zone layout and RTL direction.
    pub fn handleTap(self: *ReaderEngine, x: u16, y: u16, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        const w: u32 = @max(self.viewport_w, 1);
        const h: u32 = @max(self.viewport_h, 1);

        // Top 10% band always toggles the reading HUD for quick access.
        if (@as(u32, y) * 10 < h) {
            self.hud_visible = !self.hud_visible;
            self.last_refresh_hint = if (self.hud_visible) .du_fast else .gc16_full;
            return .hud_toggled;
        }

        const x_pct: u32 = (@as(u32, x) * 100) / w;
        const zone: enum { left, center, right } = switch (settings.tap_zone_layout) {
            .standard => if (x_pct < 30) .left else if (x_pct >= 70) .right else .center,
            // One-Hand Left parity with controller.zig: 0..44% = Next, 45..74% = Prev, 75..100% = HUD toggle.
            .left_handed => if (x_pct < 45) .right else if (x_pct < 75) .left else .center,
            .one_hand_right => if (x_pct < 25) .center else if (x_pct < 55) .left else .right,
            .edges_only => if (x_pct < 20) .left else if (x_pct >= 80) .right else .center,
        };

        if (zone == .center) {
            self.hud_visible = !self.hud_visible;
            self.last_refresh_hint = if (self.hud_visible) .du_fast else .gc16_full;
            return .hud_toggled;
        }

        if (self.hud_visible) {
            self.hud_visible = false;
        }

        if (self.mode == .longstrip) {
            const overlap: u32 = std.math.clamp(settings.longstrip_overlap_pct, 5, 45);
            const step: i32 = @intCast(@max((@as(u32, self.viewport_h) * (100 - overlap)) / 100, 1));
            return self.scrollVertical(if (zone == .right) step else -step, settings);
        }

        if (self.zoom.isZoomed() and self.isFixedLayout()) {
            const pan_dx: i32 = @intCast(@max(self.viewport_w / 3, 80));
            self.zoom.pan(if (zone == .right) pan_dx else -pan_dx, 0, self.viewport_w, self.viewport_h);
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
            self.armIdleSettle();
            return .scrolled;
        }

        const go_next = if (self.rtl_active) (zone == .left) else (zone == .right);
        return if (go_next) self.nextPage(settings) else self.prevPage(settings);
    }

    pub fn handleDoubleTap(self: *ReaderEngine, x: u16, y: u16) ReaderAction {
        if (!self.book_open) return .none;
        self.zoom.doubleTapToggle(x, y, self.viewport_w, self.viewport_h);
        self.last_refresh_hint = .gc16_full;
        return .zoom_changed;
    }

    pub fn handleSwipe(self: *ReaderEngine, dir: SwipeDirection, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        if (self.zoom.isZoomed()) {
            const pan_step: i32 = 180;
            switch (dir) {
                .left => self.zoom.pan(pan_step, 0, self.viewport_w, self.viewport_h),
                .right => self.zoom.pan(-pan_step, 0, self.viewport_w, self.viewport_h),
                .up => self.zoom.pan(0, pan_step, self.viewport_w, self.viewport_h),
                .down => self.zoom.pan(0, -pan_step, self.viewport_w, self.viewport_h),
            }
            self.last_refresh_hint = if (settings.a2_for_scroll) .a2_pan else .du_fast;
            return .scrolled;
        }

        return switch (dir) {
            .left => if (self.rtl_active) self.prevPage(settings) else self.nextPage(settings),
            .right => if (self.rtl_active) self.nextPage(settings) else self.prevPage(settings),
            .up => self.scrollVertical(@intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1)), settings),
            .down => self.scrollVertical(-@as(i32, @intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1))), settings),
        };
    }

    pub fn handleHardwareButton(self: *ReaderEngine, btn: HardwareButton, settings: ReaderSettings) ReaderAction {
        if (!self.book_open) return .none;
        return switch (btn) {
            .page_next => if (self.mode == .longstrip)
                self.scrollVertical(@intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1)), settings)
            else
                self.nextPage(settings),
            .page_prev => if (self.mode == .longstrip)
                self.scrollVertical(-@as(i32, @intCast(@max((@as(u32, self.viewport_h) * 3) / 4, 1))), settings)
            else
                self.prevPage(settings),
            .menu => blk: {
                self.hud_visible = !self.hud_visible;
                self.last_refresh_hint = if (self.hud_visible) .du_fast else .gc16_full;
                break :blk .hud_toggled;
            },
            .back => blk: {
                if (self.hud_visible) {
                    self.hud_visible = false;
                    self.last_refresh_hint = .gc16_full;
                    break :blk .hud_toggled;
                }
                if (self.zoom.isZoomed()) {
                    self.zoom.reset();
                    self.last_refresh_hint = .gc16_full;
                    break :blk .zoom_changed;
                }
                break :blk .exit_to_library;
            },
            .zoom_in => blk: {
                self.zoom.stepZoom(25, self.viewport_w, self.viewport_h);
                self.last_refresh_hint = .du_fast;
                break :blk .zoom_changed;
            },
            .zoom_out => blk: {
                self.zoom.stepZoom(-25, self.viewport_w, self.viewport_h);
                self.last_refresh_hint = if (self.zoom.isZoomed()) .du_fast else .gc16_full;
                break :blk .zoom_changed;
            },
            .translate_toggle => .translate_toggled,
        };
    }

    pub fn progressPermille(self: *const ReaderEngine) u16 {
        if (!self.book_open or self.total_pages == 0) return 0;
        if (self.mode == .longstrip) {
            const total_h = self.effectiveStripTotalHeight();
            if (total_h == 0) return 0;
            const vh: u64 = @max(@as(u64, self.viewport_h), 1);
            if (total_h <= vh) return 1000;
            const bottom = @min(self.stripGlobalY() +| vh, total_h);
            return @intCast(@min((bottom * 1000) / total_h, 1000));
        }
        if (self.total_pages == 1) return 1000;
        return @intCast(@min(((@as(u64, self.current_page) + 1) * 1000) / @as(u64, self.total_pages), 1000));
    }

    pub fn capturePosition(self: *const ReaderEngine, now_ts: u64) SavedPosition {
        return .{
            .book_id = self.book_id,
            .chapter_index = self.current_chapter,
            .page_index = self.current_page,
            .scroll_y_px = if (self.mode == .longstrip and self.strip_total_height_px > 0) @intCast(@min(self.strip_global_y_px, std.math.maxInt(u32))) else self.scroll_y_px,
            .progress_permille = self.progressPermille(),
            .timestamp_s = now_ts,
        };
    }

    pub fn markProgressSaved(self: *ReaderEngine) void {
        self.progress_dirty = false;
    }

    fn pushJumpHistory(self: *ReaderEngine, chapter_index: u16, page_index: u32) void {
        self.jump_forward_len = 0;
        self.pushJumpHistoryRaw(chapter_index, page_index);
    }

    fn pushJumpHistoryRaw(self: *ReaderEngine, chapter_index: u16, page_index: u32) void {
        const entry = JumpEntry{ .chapter_index = chapter_index, .page_index = page_index };
        if (self.jump_history_len < max_jump_history) {
            self.jump_history[self.jump_history_len] = entry;
            self.jump_history_len += 1;
            return;
        }
        for (0..max_jump_history - 1) |i| {
            self.jump_history[i] = self.jump_history[i + 1];
        }
        self.jump_history[max_jump_history - 1] = entry;
    }

    fn syncChapterFromToc(self: *ReaderEngine) void {
        if (self.toc_count == 0) return;
        var has_paged_toc = false;
        for (self.toc[0..self.toc_count]) |entry| {
            if (entry.page_index > 0) {
                has_paged_toc = true;
                break;
            }
        }
        if (!has_paged_toc) return;
        var matched: u16 = self.toc[0].chapter_index;
        for (self.toc[0..self.toc_count]) |entry| {
            if (entry.page_index <= self.current_page) {
                matched = entry.chapter_index;
            }
        }
        self.current_chapter = matched;
    }

    fn recordPageTurnRefresh(self: *ReaderEngine, settings: ReaderSettings, force_gc16: bool) void {
        self.pages_since_gc16 +|= 1;
        if (force_gc16 or settings.shouldTriggerGc16(self.pages_since_gc16) or !settings.fast_du_turns) {
            self.pages_since_gc16 = 0;
            self.last_refresh_hint = .gc16_full;
        } else {
            self.last_refresh_hint = .du_fast;
        }
    }
};

test "reader LTR EPUB tap zones, swipe, hardware buttons, and GC16 cadence" {
    var settings = ReaderSettings.defaults();
    settings.setGc16Cadence(3);

    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 1, .format = .epub, .total_pages = 10 }, settings);
    try std.testing.expect(!eng.rtl_active);
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);

    // Tap right zone advances page in LTR.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(900, 700, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);
    try std.testing.expectEqual(RefreshHint.du_fast, eng.last_refresh_hint);

    // Swipe left advances page in LTR.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleSwipe(.left, settings));
    try std.testing.expectEqual(@as(u32, 2), eng.current_page);
    try std.testing.expectEqual(RefreshHint.du_fast, eng.last_refresh_hint);

    // 3rd turn hits GC16 cadence!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleHardwareButton(.page_next, settings));
    try std.testing.expectEqual(@as(u32, 3), eng.current_page);
    try std.testing.expectEqual(RefreshHint.gc16_full, eng.last_refresh_hint);

    // Center tap toggles HUD.
    try std.testing.expectEqual(ReaderAction.hud_toggled, eng.handleTap(536, 724, settings));
    try std.testing.expect(eng.hud_visible);
    try std.testing.expectEqual(ReaderAction.hud_toggled, eng.handleHardwareButton(.back, settings));
    try std.testing.expect(!eng.hud_visible);
}

test "reader RTL manga mode swaps tap zones and swipes but keeps hardware next logical" {
    const settings = ReaderSettings.defaults();
    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 2, .format = .manga, .total_pages = 20 }, settings);
    try std.testing.expect(eng.rtl_active);
    try std.testing.expectEqual(ReadingMode.manga_rtl, eng.mode);

    // In RTL manga mode, tapping LEFT advances forward!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(120, 700, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);

    // Swiping RIGHT advances forward in RTL!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleSwipe(.right, settings));
    try std.testing.expectEqual(@as(u32, 2), eng.current_page);

    // Hardware page_next still moves forward logically.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleHardwareButton(.page_next, settings));
    try std.testing.expectEqual(@as(u32, 3), eng.current_page);

    // Tapping RIGHT goes backward in RTL.
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(950, 700, settings));
    try std.testing.expectEqual(@as(u32, 2), eng.current_page);
}

test "reader pinch zoom, double-tap zoom, pan clamping, and longstrip scrolling" {
    const settings = ReaderSettings.defaults();
    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 3, .format = .cbz, .total_pages = 5 }, settings);

    // Pinch zoom 100% -> 250%.
    eng.zoom.pinchBegin(100);
    eng.zoom.pinchUpdate(250, display_width_px, display_height_px);
    eng.zoom.pinchEnd();
    try std.testing.expectEqual(@as(u16, 250), eng.zoom.scale_pct);

    // Swiping while zoomed pans instead of turning page.
    try std.testing.expectEqual(ReaderAction.scrolled, eng.handleSwipe(.left, settings));
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);
    try std.testing.expect(eng.zoom.pan_x > 0);

    // Double-tap resets zoom to 100%.
    try std.testing.expectEqual(ReaderAction.zoom_changed, eng.handleDoubleTap(500, 600));
    try std.testing.expect(!eng.zoom.isZoomed());
    try std.testing.expectEqual(@as(i32, 0), eng.zoom.pan_x);

    // Longstrip stitches continuous scroll across page boundaries.
    eng.openBook(.{ .book_id = 4, .format = .longstrip, .total_pages = 3, .page_height_px = 1000 }, settings);
    try std.testing.expectEqual(ReaderAction.scrolled, eng.scrollVertical(1250, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);
    try std.testing.expectEqual(@as(u32, 250), eng.scroll_y_px);
}

test "reader TOC jump, return history, and progress save/resume" {
    const settings = ReaderSettings.defaults();
    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 5, .format = .epub, .total_pages = 100 }, settings);
    try eng.addTocEntry("Prologue", 0, 0, 0);
    try eng.addTocEntry("Chapter 1", 1, 10, 0);
    try eng.addTocEntry("Chapter 2", 2, 55, 0);

    _ = try eng.jumpToPage(12, false, settings);
    try std.testing.expectEqual(@as(u16, 1), eng.current_chapter);

    _ = try eng.jumpToToc(2);
    try std.testing.expectEqual(@as(u32, 55), eng.current_page);
    try std.testing.expectEqual(@as(u16, 2), eng.current_chapter);

    _ = try eng.jumpBack();
    try std.testing.expectEqual(@as(u32, 12), eng.current_page);
    try std.testing.expectEqual(@as(u16, 1), eng.current_chapter);

    const saved = eng.closeBook(7777).?;
    try std.testing.expect(!eng.book_open);
    try std.testing.expectEqual(@as(u32, 12), saved.page_index);
    try std.testing.expectEqual(@as(u64, 7777), saved.timestamp_s);

    eng.openBook(.{ .book_id = 5, .format = .epub, .total_pages = 100, .resume_pos = saved }, settings);
    try std.testing.expectEqual(@as(u32, 12), eng.current_page);
    try std.testing.expectEqual(@as(u16, 1), eng.current_chapter);
}

test "reader CBR format, alternate tap layouts, bounds, and jump history FIFO" {
    var settings = ReaderSettings.defaults();
    settings.tap_zone_layout = .left_handed;

    var eng = ReaderEngine.init();
    eng.openBook(.{ .book_id = 8, .format = .cbr, .total_pages = 30 }, settings);
    try std.testing.expectEqual(ReadingMode.paged_fixed, eng.mode);
    try std.testing.expectEqual(ReaderAction.reached_book_start, eng.prevPage(settings));

    // Left-handed layout: tapping left advances forward in LTR!
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(100, 700, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);

    // Zoom in with hardware button, back resets zoom first, second back exits.
    try std.testing.expectEqual(ReaderAction.zoom_changed, eng.handleHardwareButton(.zoom_in, settings));
    try std.testing.expect(eng.zoom.isZoomed());
    try std.testing.expectEqual(ReaderAction.zoom_changed, eng.handleHardwareButton(.back, settings));
    try std.testing.expect(!eng.zoom.isZoomed());
    try std.testing.expectEqual(ReaderAction.exit_to_library, eng.handleHardwareButton(.back, settings));

    // Jump history ring shifts cleanly when exceeding MAX_JUMP_HISTORY.
    for (0..max_jump_history + 4) |i| {
        _ = try eng.jumpToPage(@intCast(i + 2), true, settings);
    }
    try std.testing.expectEqual(max_jump_history, eng.jump_history_len);
    _ = try eng.jumpBack();
    try std.testing.expectEqual(max_jump_history - 1, eng.jump_history_len);

    // End bound check
    _ = try eng.jumpToPage(29, false, settings);
    try std.testing.expectEqual(ReaderAction.reached_book_end, eng.nextPage(settings));

    // jumpBack restores chapter_index alongside page_index even when TOC entries all use page_index == 0.
    eng.openBook(.{ .book_id = 9, .format = .epub, .total_pages = 5, .total_chapters = 4 }, settings);
    try eng.addTocEntry("Ch 1", 0, 0, 0);
    try eng.addTocEntry("Ch 3", 2, 0, 0);
    eng.current_chapter = 0;
    eng.current_page = 3;
    _ = try eng.jumpToToc(1);
    try std.testing.expectEqual(@as(u16, 2), eng.current_chapter);
    _ = try eng.jumpBack();
    try std.testing.expectEqual(@as(u16, 0), eng.current_chapter);
    try std.testing.expectEqual(@as(u32, 3), eng.current_page);
}

test "reader one_hand_left tap-zone parity: 0..44% next, 45..74% prev, 75..100% and top 10% HUD" {
    var settings = ReaderSettings.defaults();
    settings.tap_zone_layout = .one_hand_left;

    var eng = ReaderEngine.init();
    eng.viewport_w = 1000;
    eng.viewport_h = 1000;
    eng.openBook(.{ .book_id = 12, .format = .epub, .total_pages = 20 }, settings);
    try std.testing.expect(!eng.isFixedLayout());

    // 0..44% -> Next
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(440, 500, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);
    // 45..74% -> Prev
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(450, 500, settings));
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(100, 500, settings));
    try std.testing.expectEqual(@as(u32, 1), eng.current_page);
    try std.testing.expectEqual(ReaderAction.page_changed, eng.handleTap(740, 500, settings));
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);
    // 75..100% -> HUD toggle
    try std.testing.expectEqual(ReaderAction.hud_toggled, eng.handleTap(750, 500, settings));
    try std.testing.expect(eng.hud_visible);
    // Top 10% -> HUD toggle off
    try std.testing.expectEqual(ReaderAction.hud_toggled, eng.handleTap(100, 50, settings));
    try std.testing.expect(!eng.hud_visible);
}

test "RA8FW-2404 & RA8FW-2415 & RA8FW-2426: jump history, pinned pages, anchored zoom cycle, and longstrip GC16 settle" {
    var eng = ReaderEngine.init();
    var s = ReaderSettings.defaults();
    s.gc16_cadence = 2;
    eng.openBook(.{ .book_id = 55, .format = .cbz, .total_pages = 20, .total_chapters = 1 }, s);
    try std.testing.expectEqual(ReaderAction.page_changed, try eng.jumpToPage(10, true, s));
    try std.testing.expect(eng.canJumpBack());
    try std.testing.expect(eng.pinCurrentPage());
    try std.testing.expectEqual(ReaderAction.page_changed, try eng.jumpBack());
    try std.testing.expectEqual(@as(u32, 0), eng.current_page);
    try std.testing.expect(eng.canJumpForward());
    try std.testing.expectEqual(ReaderAction.page_changed, try eng.jumpForward());
    try std.testing.expectEqual(@as(u32, 10), eng.current_page);

    // Progressive double-tap cycle anchored to page_rect (100 -> 200 -> 300 -> 100)
    const pr = ui_gfx.Rect.init(48, 56, 976, 1336);
    eng.zoom.doubleTapCycle(500, 700, pr);
    try std.testing.expectEqual(@as(u16, 200), eng.zoom.scale_pct);
    eng.zoom.doubleTapCycle(500, 700, pr);
    try std.testing.expectEqual(@as(u16, 300), eng.zoom.scale_pct);
    eng.zoom.doubleTapCycle(500, 700, pr);
    try std.testing.expectEqual(@as(u16, 100), eng.zoom.scale_pct);

    // Long-strip pixel-distance GC16 cadence decoupled from slice seams + 350ms idle settle
    eng.setLongstrip(true);
    eng.setLongstripLayout(20000, 14);
    _ = eng.scrollVertical(400, s);
    try std.testing.expect(eng.settle_pending);
    try std.testing.expect(eng.tickSettle(400));
    try std.testing.expectEqual(RefreshHint.gc16_full, eng.last_refresh_hint);
}
