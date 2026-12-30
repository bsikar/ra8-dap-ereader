//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap CBZ / Manga / Webtoon-Longstrip open, resume, ComicInfo.xml RTL
//! reconciliation, spread layout synchronization, and longstrip mode toggle
//! helpers called by `app.zig`.

const std = @import("std");
const cbz_mod = @import("cbz_adapter.zig");
const cbz_pages_mod = @import("cbz_pages.zig");
const comic_info_mod = @import("comic_info.zig");
const longstrip_mod = @import("longstrip.zig");
const reader_mod = @import("reader.zig");

/// Single source of truth for applying effective RTL direction across
/// `ReaderEngine`, `CbzAdapter`, spread layout, page cache, and shelf override.
pub fn applyEffectiveRtl(app: anytype, rtl: bool) void {
    const was_cbz = app.cbz.page_count > 0;
    const anchor_page: usize = if (was_cbz and app.ctrl.engine.mode != .longstrip) blk: {
        const cur_sp: usize = @intCast(@min(app.ctrl.engine.current_page, std.math.maxInt(usize)));
        break :blk if (app.cbz.spreadAt(cur_sp)) |slot| slot.primary_page else 0;
    } else 0;

    app.cbz.rtl = rtl;
    if (app.ctrl.engine.book_open and app.ctrl.engine.mode != .longstrip) {
        app.ctrl.engine.setRtl(rtl);
        if (was_cbz and (app.ctrl.engine.format == .cbz or app.ctrl.engine.format == .manga)) {
            const spreads = @max(app.cbz.spreadCount(), 1);
            app.ctrl.engine.total_pages = @intCast(spreads);
            const mapped = @min(app.cbz.spreadIndexForPage(anchor_page), spreads - 1);
            app.cbz.current_spread = mapped;
            app.ctrl.engine.current_page = @intCast(mapped);
            app.loaded_page_index = @intCast(mapped);
            if (app.ctrl.shelf.findBookMut(app.ctrl.engine.book_id)) |b| {
                b.total_pages = @intCast(spreads);
                b.rtl_override = rtl;
            }
        } else if (app.ctrl.shelf.findBookMut(app.ctrl.engine.book_id)) |b| {
            b.rtl_override = rtl;
        }
    }
    app.cbz_pages.bumpGeneration();
    app.ctrl.markDirty(.gc16_full);
}

/// Applies CBZ spread policy / wide-spread mode / cover-single changes from UI settings.
pub fn syncCbzLayoutFromController(app: anytype) void {
    const anchor_page: usize = if (app.cbz.page_count > 0 and app.ctrl.engine.mode != .longstrip) blk: {
        const cur_sp: usize = @intCast(@min(app.ctrl.engine.current_page, std.math.maxInt(usize)));
        break :blk if (app.cbz.spreadAt(cur_sp)) |slot| slot.primary_page else 0;
    } else 0;

    app.cbz.spread_mode = app.ctrl.cbz_spread_mode;
    app.cbz.wide_spread_mode = app.ctrl.cbz_wide_mode;
    app.cbz.cover_single = app.ctrl.cbz_cover_single;

    if (app.ctrl.engine.book_open and app.cbz.page_count > 0 and app.ctrl.engine.mode != .longstrip) {
        const spreads = @max(app.cbz.spreadCount(), 1);
        const mapped = @min(app.cbz.spreadIndexForPage(anchor_page), spreads - 1);
        app.cbz.current_spread = mapped;
        app.ctrl.engine.total_pages = @intCast(spreads);
        app.ctrl.engine.current_page = @intCast(mapped);
        app.loaded_page_index = @intCast(mapped);
        if (app.ctrl.shelf.findBookMut(app.ctrl.engine.book_id)) |b| {
            b.total_pages = @intCast(spreads);
        }
    }
    app.cbz_pages.bumpGeneration();
    app.ctrl.markDirty(.gc16_full);
}

/// Toggles `ReadingMode.longstrip` on/off for the active CBZ/Manga/Longstrip book.
pub fn applyLongstripMode(app: anytype, enable: bool) void {
    if (!app.ctrl.engine.book_open) return;
    if (enable) {
        app.ctrl.engine.setLongstrip(true);
        if (app.cbz.page_count > 0) {
            const vw = @max(app.ctrl.engine.viewport_w, 1);
            const vh = @max(app.ctrl.engine.viewport_h, 1);
            const total_h = longstrip_mod.VirtualStripLayout.totalHeightPx(&app.cbz, vw, vh);
            app.ctrl.engine.setLongstripLayout(total_h, @intCast(app.cbz.page_count));
            const cur_sp: usize = @intCast(@min(app.ctrl.engine.current_page, std.math.maxInt(usize)));
            const start_slice = if (app.cbz.spreadAt(cur_sp)) |slot| slot.primary_page else 0;
            const gy = longstrip_mod.VirtualStripLayout.globalYFor(&app.cbz, start_slice, 0, vw, vh);
            app.ctrl.engine.setLongstripGlobalY(gy);
        }
    } else {
        const vw = @max(app.ctrl.engine.viewport_w, 1);
        const vh = @max(app.ctrl.engine.viewport_h, 1);
        const cur_slice = if (app.cbz.page_count > 0)
            longstrip_mod.VirtualStripLayout.locateGlobalY(&app.cbz, app.ctrl.engine.stripGlobalY(), vw, vh).slice_idx
        else
            0;
        app.ctrl.engine.setLongstrip(false);
        const eff_rtl = app.cbz.rtl;
        app.ctrl.engine.setRtl(eff_rtl);
        if (app.cbz.page_count > 0) {
            const spreads = @max(app.cbz.spreadCount(), 1);
            const mapped = @min(app.cbz.spreadIndexForPage(cur_slice), spreads - 1);
            app.cbz.current_spread = mapped;
            app.ctrl.engine.total_pages = @intCast(spreads);
            app.ctrl.engine.current_page = @intCast(mapped);
            app.loaded_page_index = @intCast(mapped);
        }
    }
    app.cbz_pages.bumpGeneration();
    app.ctrl.markDirty(.gc16_full);
}

/// Natural-sorts loaded `app.cbz`, resolves RTL & longstrip & portrait spread defaults,
/// and opens the reader engine while restoring any saved reading position.
pub fn openLoadedCbzWithResume(
    app: anytype,
    book_id: u32,
    format_hint: ?reader_mod.DocumentFormat,
    saved_opt: ?reader_mod.SavedPosition,
) cbz_mod.CbzError!usize {
    if (app.cbz.page_count == 0) return error.EmptyArchive;
    app.cbz.sortNatural();

    const book_opt = app.ctrl.shelf.findBook(book_id);
    const saved = saved_opt orelse app.ctrl.findSavedPosition(book_id);
    const is_portrait = app.ctrl.engine.viewport_w <= app.ctrl.engine.viewport_h;

    // Apply sensible portrait (.single) vs landscape (.dual_auto) default when user hasn't forced a mode.
    if (!app.ctrl.cbz_spread_user_set) {
        app.cbz.spread_mode = if (is_portrait) .single else .dual_auto;
        app.ctrl.cbz_spread_mode = app.cbz.spread_mode;
    } else {
        app.cbz.spread_mode = app.ctrl.cbz_spread_mode;
    }
    app.cbz.wide_spread_mode = app.ctrl.cbz_wide_mode;
    app.cbz.cover_single = app.ctrl.cbz_cover_single;

    // Determine effective RTL: ComicInfo.xml > per-book override > explicit .manga > existing cbz.rtl / settings.
    const eff_rtl: bool = if (app.cbz.rtl_explicit) |r|
        r
    else if (book_opt != null and book_opt.?.rtl_override != null)
        book_opt.?.rtl_override.?
    else if (format_hint == .manga or (book_opt != null and book_opt.?.format == .manga))
        true
    else
        app.cbz.rtl;
    app.cbz.rtl = eff_rtl;

    const want_longstrip = (format_hint == .longstrip) or
        (book_opt != null and book_opt.?.format == .longstrip) or
        comic_info_mod.detectLongstripFromPages(&app.cbz);

    app.active_chapter_xhtml = null;
    app.active_chapter_book_id = book_id;
    app.ctrl.clearPageText();
    app.ctrl.clearStatusNotice();

    if (want_longstrip) {
        const vw = @max(app.ctrl.engine.viewport_w, 1);
        const vh = @max(app.ctrl.engine.viewport_h, 1);
        const total_h = longstrip_mod.VirtualStripLayout.totalHeightPx(&app.cbz, vw, vh);
        app.ctrl.engine.openBook(.{
            .book_id = book_id,
            .format = .longstrip,
            .total_pages = @intCast(app.cbz.page_count),
            .page_height_px = vh,
            .rtl_override = false,
            .resume_pos = saved,
        }, app.ctrl.settings);
        app.ctrl.engine.setLongstripLayout(total_h, @intCast(app.cbz.page_count));
        if (saved) |pos| {
            if (pos.book_id == book_id) {
                app.ctrl.engine.setLongstripGlobalY(pos.scroll_y_px);
            }
        }
        app.loaded_page_index = app.ctrl.engine.current_page;
        if (app.ctrl.shelf.findBookMut(book_id)) |b| {
            b.total_pages = @intCast(app.cbz.page_count);
        }
        app.cbz_pages.bumpGeneration();
        app.enterReadingView(book_id);
        return app.cbz.page_count;
    }

    const spreads = @max(app.cbz.spreadCount(), 1);
    const fmt: reader_mod.DocumentFormat = if (eff_rtl) .manga else .cbz;
    app.ctrl.engine.openBook(.{
        .book_id = book_id,
        .format = fmt,
        .total_pages = @intCast(spreads),
        .rtl_override = eff_rtl,
        .resume_pos = saved,
    }, app.ctrl.settings);
    const resumed_spread: usize = @intCast(@min(app.ctrl.engine.current_page, spreads - 1));
    app.cbz.current_spread = resumed_spread;
    app.loaded_page_index = app.ctrl.engine.current_page;
    if (app.ctrl.shelf.findBookMut(book_id)) |b| {
        b.total_pages = @intCast(spreads);
    }
    app.cbz_pages.bumpGeneration();
    app.enterReadingView(book_id);
    return spreads;
}

/// Opens a resident CBZ byte buffer with real image dims, ComicInfo.xml, and saved-position resume.
pub noinline fn openCbzFromBytesWithResume(
    app: anytype,
    book_id: u32,
    archive_bytes: []const u8,
    format_hint: ?reader_mod.DocumentFormat,
    saved_opt: ?reader_mod.SavedPosition,
) bool {
    const meta = cbz_pages_mod.indexCbzArchiveWithMeta(&app.cbz, archive_bytes) orelse return false;
    applyComicInfoToShelf(app, book_id, &meta);
    _ = openLoadedCbzWithResume(app, book_id, format_hint, saved_opt) catch return false;
    return true;
}

/// Opens a `.cbz`, `.manga`, or `.longstrip` book from Library (resident or streamed),
/// preserving saved reading progress and applying `ComicInfo.xml` + tall-strip detection.
pub noinline fn openCbzOrLongstripFromLibrary(
    app: anytype,
    book_id: u32,
    format: reader_mod.DocumentFormat,
    path: []const u8,
    saved: ?reader_mod.SavedPosition,
) bool {
    const hook = app.book_loader orelse return app.failLibraryOpen("No book loader attached");
    if (hook.scratch_buf.len == 0) return app.failLibraryOpen("Book buffer unavailable");

    app.active_stream_kind = .none;
    app.active_stream_zip = null;

    if (hook.load_book_fn(hook.ctx, path, hook.scratch_buf)) |n| {
        if (n == 0 or n > hook.scratch_buf.len) return app.failLibraryOpen("Book file is empty");
        const raw_bytes = hook.scratch_buf[0..n];
        if (!openCbzFromBytesWithResume(app, book_id, raw_bytes, format, saved)) {
            return app.failLibraryOpen("Invalid CBZ archive");
        }
        app.active_archive_len = n;
    } else |err| {
        if (err == error.BufferTooSmall and app.stream_book_hook != null) {
            const shook = app.stream_book_hook.?;
            const read_hook = shook.open_fn(shook.ctx, path) catch return app.failLibraryOpen("Failed to read book");
            const meta = comic_info_mod.indexStreamCbzWithMeta(
                shook.archive_storage,
                read_hook,
                &app.cbz,
                shook.comp_scratch,
                hook.scratch_buf,
                cbz_pages_mod.isSupportedImageName,
            ) orelse return app.failLibraryOpen("Invalid CBZ archive");
            applyComicInfoToShelf(app, book_id, &meta);
            app.active_stream_kind = .stream_cbz;
            app.active_stream_zip = read_hook;
            app.active_archive_len = 0;
            _ = openLoadedCbzWithResume(app, book_id, format, saved) catch {
                app.active_stream_kind = .none;
                app.active_stream_zip = null;
                return app.failLibraryOpen("Invalid CBZ archive");
            };
        } else {
            return app.failLibraryOpen(switch (err) {
                error.BufferTooSmall => "Book exceeds memory limit",
                error.NotFound => "Book file not found",
                error.NotMounted, error.CardNotPresent => "SD card not mounted",
                else => "Failed to read book",
            });
        }
    }

    app.ctrl.recordSavedPosition(app.ctrl.engine.capturePosition(app.ctrl.now_ts));
    app.ctrl.engine.markProgressSaved();
    app.notifyStateChanged();
    return true;
}

fn applyComicInfoToShelf(app: anytype, book_id: u32, meta: *const comic_info_mod.ComicInfo) void {
    const book = app.ctrl.shelf.findBookMut(book_id) orelse return;
    var tbuf: [96]u8 = undefined;
    const display_title = meta.formatDisplayTitle(&tbuf);
    if (display_title.len > 0) book.setTitle(display_title);
    if (meta.writer().len > 0) book.setAuthor(meta.writer());
    if (meta.rtl) |r| {
        if (book.rtl_override == null) book.rtl_override = r;
    }
}
