//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Library shelf renderer (grid hardcover cards, list rows, filter strip,
//! sort/view controls, status toast, and footer) extracted from `render.zig`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const library_mod = @import("library.zig");
const layout_mod = @import("layout.zig");
const render_mod = @import("render.zig");
const sheets_mod = @import("render_sheets.zig");
const library_series_mod = @import("library_series.zig");

const ReaderController = controller_mod.ReaderController;
const RenderCtx = ui_gfx.RenderCtx;
const Rect = ui_gfx.Rect;
const RenderStats = render_mod.RenderStats;

pub noinline fn renderLibraryCtx(ctrl: *const ReaderController, ctx: RenderCtx, search_query: []const u8) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 64 or h < 120) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.LibraryLayout.computeForShelf(w, h, ctrl.shelf.shouldShowFilterBar());

    // Header + < HOME pill + search/title row.
    ctx.surf.fillRect(lo.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawBackPill(ctx, lo.home_pill, "Home");
    ops += 3;

    if (!lo.search_box.isEmpty()) {
        const rad = @min(ctx.theme.radius_card, lo.search_box.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, lo.search_box, rad, ctx.theme.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.search_box, rad, 2, if (search_query.len > 0) ctx.theme.accent else ctx.theme.border_strong);

        const lx: i32 = @as(i32, lo.search_box.x) + 20;
        const ly: i32 = @as(i32, lo.search_box.y) + @as(i32, lo.search_box.h / 2) - 2;
        ui_gfx.strokeCircleAA(ctx.surf, lx, ly, 6, 2, ctx.theme.muted, ctx.theme.bg);
        ui_gfx.drawLineAA(ctx.surf, lx + 4, ly + 4, lx + 9, ly + 9, 2, ctx.theme.muted, ctx.theme.bg);

        const has_clear = search_query.len > 0 and !lo.search_clear_btn.isEmpty();
        const tx = lo.search_box.x +| 36;
        const text_right = if (has_clear) lo.search_clear_btn.x -| 6 else lo.search_box.right() -| 8;
        if (text_right > tx + 8) {
            const placeholder = if (text_right -| tx >= 200) "Search title or author..." else "Search...";
            ui_gfx.drawTextAligned(
                ctx.surf,
                ctx.font(.body),
                Rect.init(tx, lo.search_box.y +| 4, text_right -| tx, lo.search_box.h -| 8),
                if (search_query.len > 0) search_query else placeholder,
                .left,
                if (search_query.len > 0) ctx.theme.ink else ctx.theme.muted,
                ctx.theme.bg,
            );
        }
        if (has_clear) {
            ui_gfx.drawPill(ctx.surf, lo.search_clear_btn, ctx.font(.caption), "X", false, ctx.theme.border_strong, ctx.theme.surface);
        }
        ops += 4;
    }

    // Distinct icon-only Grid/List toggle button + `Sort: <Key> v` dropdown pill.
    drawViewModeButton(ctx, lo.view_pill, ctrl.shelf.view_mode);
    drawSortPillButton(ctx, lo.sort_pill, ctrl.shelf.sort_key);
    ops += 2;

    // Format & collection filter strip (hidden cleanly on 1-book shelves with no collections).
    if (!lo.tabs_bar.isEmpty()) {
        ctx.surf.fillRect(lo.tabs_bar, ctx.theme.bg);
        ctx.surf.hline(0, lo.tabs_bar.bottom() -| 1, w, ctx.theme.border);
        const all_active = ctrl.shelf.filter == .all;
        ui_gfx.drawPill(ctx.surf, lo.all_tab, ctx.font(.caption), "All", all_active, if (all_active) ctx.theme.accent else ctx.theme.border_strong, if (all_active) ctx.theme.accent_fg else ctx.theme.bg);
        ops += 3;
        if (!lo.epub_tab.isEmpty()) {
            const ep_act = switch (ctrl.shelf.filter) {
                .format => |f| f == .epub,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, lo.epub_tab, ctx.font(.caption), "EPUB", ep_act, if (ep_act) ctx.theme.accent else ctx.theme.border_strong, if (ep_act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        if (!lo.cbz_tab.isEmpty()) {
            const cbz_act = switch (ctrl.shelf.filter) {
                .format => |f| f == .cbz,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, lo.cbz_tab, ctx.font(.caption), "CBZ", cbz_act, if (cbz_act) ctx.theme.accent else ctx.theme.border_strong, if (cbz_act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        if (!lo.pdf_tab.isEmpty()) {
            const pdf_act = switch (ctrl.shelf.filter) {
                .format => |f| f == .pdf,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, lo.pdf_tab, ctx.font(.caption), "PDF", pdf_act, if (pdf_act) ctx.theme.accent else ctx.theme.border_strong, if (pdf_act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        if (!lo.rbook_tab.isEmpty()) {
            const rb_act = switch (ctrl.shelf.filter) {
                .format => |f| f == .rbook,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, lo.rbook_tab, ctx.font(.caption), "RBOOK", rb_act, if (rb_act) ctx.theme.accent else ctx.theme.border_strong, if (rb_act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        var tab_x: u16 = lo.tabsRightEdge() +| 8;
        for (ctrl.shelf.collections) |col| {
            if (!col.active) continue;
            const tab_r = lo.collectionTabRect(tab_x, col.name_len) orelse break;
            const active = switch (ctrl.shelf.filter) {
                .collection => |cid| cid == col.id,
                else => false,
            };
            ui_gfx.drawPill(ctx.surf, tab_r, ctx.font(.caption), col.name(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            tab_x = tab_r.right() +| 8;
            ops += 1;
        }
    }

    // Book shelf cards (grid or list).
    var indices: [library_mod.max_books]usize = undefined;
    const total_visible = ctrl.shelf.queryShelf(search_query, &indices);
    const metrics = lo.shelfMetrics(&ctrl.shelf);
    const per_page: usize = @max(metrics.items_per_page, 1);
    const start = std.math.mul(usize, ctrl.shelf.page_index, per_page) catch total_visible;

    if (total_visible == 0) {
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            Rect.init(32, lo.content.y +| 48, w -| 64, 36),
            "No books found",
            .center,
            ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 1;
    } else if (ctrl.shelf.view_mode == .grid) {
        ops += renderLibraryGrid(ctx, lo, ctrl, indices[0..total_visible], start, metrics);
    } else {
        ops += renderLibraryList(ctx, lo, ctrl, indices[0..total_visible], start, metrics);
    }

    if (ctrl.statusNotice().len > 0 and w > 64 and lo.footer.y > lo.content.y + 64) {
        const toast = Rect.init(24, lo.footer.y -| 56, w -| 48, 46);
        ui_gfx.drawCardElevated(ctx.surf, toast, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 1);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), toast.insetXY(16, 8), ctrl.statusNotice(), .center, ctx.theme.ink, ctx.theme.surface);
        ops += 2;
    }

    // Footer status strip + touch < Prev / Next > pagination + vertical scrollbar.
    const total_pages: usize = @max((total_visible + per_page - 1) / per_page, 1);
    const cur_page: usize = @min(ctrl.shelf.page_index, total_pages - 1);
    ops += render_mod.drawScrollbar(ctx, lo.scrollbar, cur_page, total_pages);

    ctx.surf.fillRect(lo.footer, ctx.theme.surface);
    ctx.surf.hline(0, lo.footer.y, w, ctx.theme.border);
    var left_buf: [32]u8 = undefined;
    var right_buf: [32]u8 = undefined;
    var lw = ui_gfx.fmt.SliceWriter.init(&left_buf);
    lw.writeUint(total_visible);
    lw.writeSlice(if (total_visible == 1) " Book" else " Books");
    var rw = ui_gfx.fmt.SliceWriter.init(&right_buf);
    rw.writeSlice("Page ");
    rw.writeUint(cur_page + 1);
    rw.writeSlice(" / ");
    rw.writeUint(total_pages);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_left, lw.written(), .left, ctx.theme.muted, ctx.theme.surface);
    if (!lo.prev_page_pill.isEmpty()) {
        const has_prev = cur_page > 0;
        ui_gfx.drawPill(ctx.surf, lo.prev_page_pill, ctx.font(.caption), "< Prev", false, if (has_prev) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
    }
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.footer_right, rw.written(), if (lo.prev_page_pill.isEmpty()) .right else .center, ctx.theme.muted, ctx.theme.surface);
    if (!lo.next_page_pill.isEmpty()) {
        const has_next = cur_page + 1 < total_pages;
        ui_gfx.drawPill(ctx.surf, lo.next_page_pill, ctx.font(.caption), "Next >", false, if (has_next) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
    }
    ops += 5;
    if (ctrl.sort_menu_open) {
        const dlo = layout_mod.SortDropdownLayout.compute(lo.sort_pill, w, h);
        ui_gfx.drawCardElevated(ctx.surf, dlo.menu, 8, ctx.theme.bg, ctx.theme.border_strong, 2);
        const all_sorts = [_]library_mod.SortKey{ .recent, .title_asc, .title_desc, .author_asc, .progress_desc, .added_desc, .size_desc };
        for (all_sorts, dlo.rows) |sk, sr| {
            const act = ctrl.shelf.sort_key == sk;
            ui_gfx.drawPill(ctx.surf, sr, ctx.font(.caption), sortLabel(sk), act, if (act) ctx.theme.accent else ctx.theme.border, if (act) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
    }
    if (ctrl.book_sheet.visible) {
        ops += sheets_mod.drawBookActionSheetCtx(ctrl, ctx);
    }
    return render_mod.finishStats(ctx, ops);
}

noinline fn renderLibraryGrid(
    ctx: RenderCtx,
    lo: layout_mod.LibraryLayout,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    metrics: library_mod.LayoutMetrics,
) u32 {
    var ops: u32 = 0;
    const card_bg = ctx.theme.bg;
    const spine_col = ctx.theme.border_strong;
    const prog_track = ctx.theme.surface;
    const cols: usize = @max(metrics.columns, 1);
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const card = lo.gridCardRect(slot % cols, slot / cols, metrics);
        if (card.w < 48 or card.h < 64) continue;

        ui_gfx.drawCardElevated(ctx.surf, card, ctx.theme.radius_card, card_bg, ctx.theme.border, ctx.theme.card_elevation);
        ops += 1;

        // Sculpted clothbound hardcover jacket with Bayer linen gradient & spine crease.
        const cover_h: u16 = (card.h * 68) / 100;
        const cover = Rect.init(card.x +| 18, card.y +| 14, card.w -| 36, cover_h);
        if (cover.w >= 36 and cover.h >= 48) {
            ui_gfx.drawGradientBand(ctx.surf, cover, 242, 208, true);
            ctx.surf.strokeRect(cover, 2, ctx.theme.border_strong);

            const spine_w: u16 = @min(14, cover.w / 6);
            ctx.surf.fillRect(Rect.init(cover.x +| 2, cover.y +| 2, spine_w, cover.h -| 4), spine_col);
            if (cover.w > spine_w + 6) {
                ctx.surf.vline(cover.x +| spine_w +| 5, cover.y +| 4, cover.h -| 8, ctx.theme.border);
            }

            const cov_tx: u16 = cover.x +| spine_w +| 14;
            const cov_tw: u16 = cover.w -| (spine_w +| 24);
            ui_gfx.drawPill(ctx.surf, Rect.init(cov_tx, cover.y +| 12, @min(cov_tw, 78), 24), ctx.font(.caption), book.format.badge(), true, ctx.theme.accent, ctx.theme.accent_fg);
            if (book.progress_permille > 0 and cover.w >= 140) {
                ui_gfx.drawIcon(ctx.surf, .bookmark, cover.right() -| 30, cover.y +| 8, 22, ctx.theme.ink, ctx.theme.surface_alt);
            }

            const drew_pgm = if (ctrl.cover_thumb_hook) |ch| blk_cov: {
                if (ch.load_fn(ch.ctx, book.id)) |pgm_bytes| {
                    if (library_series_mod.parsePgmThumbnail(pgm_bytes)) |thumb| {
                        library_series_mod.blitCoverThumbnail(ctx.surf, cover.insetXY(2, 2), thumb);
                        break :blk_cov true;
                    }
                }
                break :blk_cov false;
            } else false;
            if (!drew_pgm and cover.h >= 120 and cov_tw >= 64) {
                // Clean editorial emblem & series badge without duplicating title/author shown below card.
                if (book.series().len > 0) {
                    var sbuf: [40]u8 = undefined;
                    var sw = ui_gfx.fmt.SliceWriter.init(&sbuf);
                    sw.writeSlice(book.series());
                    if (book.series_index > 0) {
                        sw.writeSlice(" #");
                        sw.writeUint(book.series_index);
                    }
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(cov_tx, cover.bottom() -| 34, cov_tw, 24), sw.written(), .left, ctx.theme.muted, ctx.theme.surface_alt);
                }
                const mono_h: u16 = cover.h -| 96;
                const first_ch = if (book.title().len > 0) book.title()[0..@min(std.unicode.utf8ByteSequenceLength(book.title()[0]) catch 1, book.title().len)] else "?";
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.heading), Rect.init(cov_tx, cover.y +| 44, cov_tw, mono_h), first_ch, .center, ctx.theme.ink, ctx.theme.surface_alt);
            }
            ops += 6;
        }

        const meta_y: u16 = cover.bottom() +| 10;
        const menu_r = layout_mod.LibraryLayout.gridCardMenuRect(card);
        const meta_w: u16 = if (!menu_r.isEmpty()) (menu_r.x -| (card.x +| 32)) else (card.w -| 36);
        if (@as(u32, meta_y) + 54 <= card.bottom()) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(card.x +| 18, meta_y, meta_w, 28), book.title(), .left, ctx.theme.ink, card_bg);
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(card.x +| 18, meta_y +| 30, card.w -| 36, 20), book.author(), .left, ctx.theme.muted, card_bg);
            ops += 2;
        }
        if (!menu_r.isEmpty()) {
            ui_gfx.drawPill(ctx.surf, menu_r, ctx.font(.caption), "...", false, ctx.theme.border_strong, ctx.theme.surface);
            ops += 1;
        }
        if (card.h >= 120) {
            ui_gfx.drawProgressBar(ctx.surf, Rect.init(card.x +| 18, card.bottom() -| 22, card.w -| 90, 8), book.progress_permille, ctx.theme.accent, prog_track, ctx.theme.border, false);
            var pct_buf: [12]u8 = undefined;
            const pct_txt = ui_gfx.fmt.fmtPercent(&pct_buf, book.progressPercent());
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(card.right() -| 66, card.bottom() -| 28, 48, 20), pct_txt, .right, ctx.theme.ink, card_bg);
            ops += 2;
        }
    }
    return ops;
}

noinline fn renderLibraryList(
    ctx: RenderCtx,
    lo: layout_mod.LibraryLayout,
    ctrl: *const ReaderController,
    indices: []const usize,
    start: usize,
    metrics: library_mod.LayoutMetrics,
) u32 {
    var ops: u32 = 0;
    var slot: usize = 0;
    while (slot < metrics.items_per_page and start + slot < indices.len) : (slot += 1) {
        const book = &ctrl.shelf.books[indices[start + slot]];
        const row = lo.listRowRect(slot, metrics);
        if (row.w < 120 or row.h < 48) continue;

        ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 12), ctx.theme.surface, ctx.theme.border, 1);

        const thumb = Rect.init(row.x +| 12, row.y +| 10, 56, row.h -| 20);
        ui_gfx.drawGradientBand(ctx.surf, thumb, 238, 206, true);
        ctx.surf.strokeRect(thumb, 1, ctx.theme.border_strong);
        ctx.surf.fillRect(Rect.init(thumb.x +| 1, thumb.y +| 1, 7, thumb.h -| 2), ctx.theme.border_strong);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(thumb.x +| 10, thumb.y, thumb.w -| 12, thumb.h), book.format.badge(), .center, ctx.theme.ink, ctx.theme.surface_alt);

        const menu_r = layout_mod.LibraryLayout.listRowMenuRect(row);
        const text_w = row.w -| 312;
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(row.x +| 84, row.y +| 14, text_w, 32), book.title(), .left, ctx.theme.ink, ctx.theme.surface);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.x +| 84, row.y +| 52, text_w, 24), book.author(), .left, ctx.theme.muted, ctx.theme.surface);

        ui_gfx.drawProgressBar(ctx.surf, Rect.init(row.right() -| 212, row.y +| row.h / 2 -| 4, 100, 8), book.progress_permille, ctx.theme.accent, ctx.theme.bg, ctx.theme.border, false);
        var pct_buf: [12]u8 = undefined;
        const pct_txt = ui_gfx.fmt.fmtPercent(&pct_buf, book.progressPercent());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(row.right() -| 106, row.y +| row.h / 2 -| 10, 44, 20), pct_txt, .right, ctx.theme.ink, ctx.theme.surface);
        if (!menu_r.isEmpty()) {
            ui_gfx.drawPill(ctx.surf, menu_r, ctx.font(.caption), "...", false, ctx.theme.border_strong, ctx.theme.bg);
        }
        ops += 8;
    }
    return ops;
}

fn drawViewModeButton(ctx: RenderCtx, rect: Rect, mode: library_mod.ViewMode) void {
    if (rect.w < 24 or rect.h < 24) return;
    const rad = @min(ctx.theme.radius_card, rect.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 2, ctx.theme.border_strong);
    const cx = rect.x +| (rect.w / 2);
    const cy = rect.y +| (rect.h / 2);
    if (mode == .grid) {
        ctx.surf.fillRect(Rect.init(cx -| 8, cy -| 8, 6, 6), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx +| 2, cy -| 8, 6, 6), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx -| 8, cy +| 2, 6, 6), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx +| 2, cy +| 2, 6, 6), ctx.theme.ink);
    } else {
        ctx.surf.fillRect(Rect.init(cx -| 9, cy -| 7, 18, 3), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx -| 9, cy -| 1, 18, 3), ctx.theme.ink);
        ctx.surf.fillRect(Rect.init(cx -| 9, cy +| 5, 18, 3), ctx.theme.ink);
    }
}

fn drawSortPillButton(ctx: RenderCtx, rect: Rect, key: library_mod.SortKey) void {
    if (rect.w < 32 or rect.h < 24) return;
    const rad = @min(ctx.theme.radius_pill, rect.h / 2);
    ui_gfx.fillRoundedRect(ctx.surf, rect, rad, ctx.theme.bg);
    ui_gfx.strokeRoundedRect(ctx.surf, rect, rad, 2, ctx.theme.border_strong);
    var buf: [28]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&buf);
    sw.writeSlice("Sort: ");
    sw.writeSlice(sortLabel(key));
    const text_r = Rect.init(rect.x +| 12, rect.y +| 2, rect.w -| 34, rect.h -| 4);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), text_r, sw.written(), .left, ctx.theme.ink, ctx.theme.bg);
    ui_gfx.drawChevron(ctx.surf, rect.right() -| 22, rect.y +| (rect.h / 2) -| 6, 12, .down, ctx.theme.muted, ctx.theme.bg);
}

fn sortLabel(key: library_mod.SortKey) []const u8 {
    return switch (key) {
        .recent => "Recent",
        .title_asc => "Title A-Z",
        .title_desc => "Title Z-A",
        .author_asc => "Author",
        .progress_desc => "Progress",
        .added_desc => "Newest",
        .size_desc => "Size",
    };
}
