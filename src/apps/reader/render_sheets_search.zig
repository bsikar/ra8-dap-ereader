//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! KOSync conflict modal, In-Book Search, Book Action Sheet, and Dict Action
//! Bar renderers extracted from `render_sheets.zig`.

const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const layout_mod = @import("layout.zig");
const render_mod = @import("render.zig");

const ReaderController = controller_mod.ReaderController;
const RenderCtx = ui_gfx.RenderCtx;
const Rect = ui_gfx.Rect;
const RenderStats = render_mod.RenderStats;

pub fn renderKosyncConflictModalCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    if (ctrl.engine.book_open) {
        ops += render_mod.drawReadingContentsCtx(ctrl, ctx);
    }

    const lo = layout_mod.ConflictLayout.compute(ctx.surf.width(), ctx.surf.height());
    if (lo.modal.isEmpty()) return render_mod.finishStats(ctx, ops);

    ui_gfx.drawCardElevated(ctx.surf, lo.modal, ctx.theme.radius_card, ctx.theme.bg, ctx.theme.border_strong, 3);
    ui_gfx.fillRoundedRect(ctx.surf, lo.header, @min(ctx.theme.radius_card, 14), ctx.theme.surface);
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.header.insetXY(22, 10), "Reading Progress Conflict", .left, ctx.theme.ink, ctx.theme.surface);
    ops += 4;

    const conf = ctrl.sync.kosync.pending_conflict;
    var buf: [96]u8 = undefined;

    if (!lo.local_card.isEmpty()) {
        ui_gfx.drawCardElevated(ctx.surf, lo.local_card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 0);
        var lw = ui_gfx.fmt.SliceWriter.init(&buf);
        lw.writeSlice("Local: p.");
        lw.writeUint(@as(u64, conf.local.page_index) + 1);
        lw.writeSlice(" (");
        lw.writeUint(conf.local.progress_permille / 10);
        lw.writeSlice("%) - ");
        lw.writeSlice(conf.local.deviceName());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.local_card.insetXY(14, 12), lw.written(), .left, ctx.theme.ink, ctx.theme.surface);

        ui_gfx.drawCardElevated(ctx.surf, lo.remote_card, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 0);
        var rw = ui_gfx.fmt.SliceWriter.init(&buf);
        rw.writeSlice("Remote: p.");
        rw.writeUint(@as(u64, conf.remote.page_index) + 1);
        rw.writeSlice(" (");
        rw.writeUint(conf.remote.progress_permille / 10);
        rw.writeSlice("%) - ");
        rw.writeSlice(conf.remote.deviceName());
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.remote_card.insetXY(14, 12), rw.written(), .left, ctx.theme.ink, ctx.theme.surface);
        ops += 4;
    }

    const btn_font = if (lo.keep_local_pill.w >= 170) ctx.font(.body) else ctx.font(.caption);
    var kl_buf: [32]u8 = undefined;
    var klw = ui_gfx.fmt.SliceWriter.init(&kl_buf);
    klw.writeSlice(if (lo.keep_local_pill.w >= 180) "Keep Local (p." else "Local p.");
    klw.writeUint(@as(u64, conf.local.page_index) + 1);
    if (lo.keep_local_pill.w >= 180) klw.writeByte(')');

    var ur_buf: [32]u8 = undefined;
    var urw = ui_gfx.fmt.SliceWriter.init(&ur_buf);
    urw.writeSlice(if (lo.use_remote_pill.w >= 180) "Use Remote (p." else "Remote p.");
    urw.writeUint(@as(u64, conf.remote.page_index) + 1);
    if (lo.use_remote_pill.w >= 180) urw.writeByte(')');

    ui_gfx.drawPill(ctx.surf, lo.keep_local_pill, btn_font, klw.written(), false, ctx.theme.border_strong, ctx.theme.bg);
    ui_gfx.drawPill(ctx.surf, lo.cancel_pill, btn_font, "Cancel", false, ctx.theme.border_strong, ctx.theme.surface);
    ui_gfx.drawPill(ctx.surf, lo.use_remote_pill, btn_font, urw.written(), true, ctx.theme.accent, ctx.theme.accent_fg);
    ops += 3;
    return render_mod.finishStats(ctx, ops);
}

pub fn renderInBookSearchCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.InBookSearchLayout.compute(w, h, ctrl.isKeyboardOpen());
    ctx.surf.fillRect(lo.hdr.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.hdr.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.hdr.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.hdr.title, "Find in Book", .left, ctx.theme.ink, ctx.theme.surface);

    const hit_count: usize = if (ctrl.book_search) |bs| bs.hit_count else 0;
    const total_matches: usize = if (ctrl.book_search) |bs| @max(bs.total_matches, bs.hit_count) else 0;
    if (!lo.hdr.badge_pill.isEmpty()) {
        var hbuf: [32]u8 = undefined;
        var hw = ui_gfx.fmt.SliceWriter.init(&hbuf);
        hw.writeUint(total_matches);
        hw.writeSlice(if (total_matches == 1) " hit" else " hits");
        ui_gfx.drawPill(ctx.surf, lo.hdr.badge_pill, ctx.font(.caption), hw.written(), total_matches > 0, if (total_matches > 0) ctx.theme.accent else ctx.theme.border_strong, if (total_matches > 0) ctx.theme.accent_fg else ctx.theme.surface);
    }
    ops += 5;

    // Query box + Prev / Next match pills.
    if (!lo.query_box.isEmpty()) {
        const rad = @min(ctx.theme.radius_card, lo.query_box.h / 2);
        ui_gfx.fillRoundedRect(ctx.surf, lo.query_box, rad, ctx.theme.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, lo.query_box, rad, 2, ctx.theme.border_strong);
        const q = ctrl.inBookQuery();
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            lo.query_box.insetXY(14, 6),
            if (q.len > 0) q else "Tap to search full book...",
            .left,
            if (q.len > 0) ctx.theme.ink else ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 2;
    }
    if (!lo.prev_match_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.prev_match_pill, ctx.font(.caption), "< Prev", false, if (hit_count > 0) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
        ops += 1;
    }
    if (!lo.next_match_pill.isEmpty()) {
        ui_gfx.drawPill(ctx.surf, lo.next_match_pill, ctx.font(.caption), "Next >", false, if (hit_count > 0) ctx.theme.border_strong else ctx.theme.border, ctx.theme.bg);
        ops += 1;
    }

    const per = lo.rowsPerPage();
    const total_pages: usize = @max((hit_count + per - 1) / per, 1);
    const page: usize = @min(ctrl.search_page, total_pages - 1);
    const start: usize = page * per;

    if (hit_count == 0) {
        const empty_msg = if (ctrl.inBookQuery().len == 0) "Type a word to search the entire book" else "No matches found in book";
        if (lo.list_area.h >= 32) {
            ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(lo.list_area.x +| 8, lo.list_area.y +| 16, lo.list_area.w -| 16, 32), empty_msg, .left, ctx.theme.muted, ctx.theme.bg);
            ops += 1;
        }
    } else if (ctrl.book_search) |bs| {
        const show_ch = ctrl.engine.total_chapters > 1;
        var slot: usize = 0;
        while (slot < per and start + slot < bs.hit_count) : (slot += 1) {
            const row = lo.rowRect(slot) orelse break;
            const hit = &bs.hits[start + slot];
            const active = (start + slot == bs.active_hit);
            ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, if (active) ctx.theme.accent else ctx.theme.border, 1);
            var pbuf: [32]u8 = undefined;
            var pw = ui_gfx.fmt.SliceWriter.init(&pbuf);
            if (show_ch) {
                pw.writeSlice("Ch.");
                pw.writeUint(@as(u32, hit.spine_index) + 1);
                pw.writeSlice(" p.");
                pw.writeUint(@as(u64, hit.page_index) + 1);
            } else {
                pw.writeSlice("p.");
                pw.writeUint(@as(u64, hit.page_index) + 1);
            }
            const pg_w: u16 = @min(if (show_ch) @as(u16, 112) else @as(u16, 76), row.w / 3);
            ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 10, row.y +| 16, pg_w, 30), ctx.font(.caption), pw.written(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            const sx = row.x +| pg_w +| 20;
            if (row.right() > sx + 12) {
                ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), Rect.init(sx, row.y +| 12, row.right() -| (sx +| 10), row.h -| 24), hit.snippet(), .left, ctx.theme.ink, ctx.theme.surface);
            }
            ops += 3;
        }
    }

    const global_pages: usize = @max((total_matches + per - 1) / per, 1);
    const win_page_base: usize = if (ctrl.book_search) |bs| (bs.window_offset / per) else 0;
    const global_page: usize = @min(win_page_base + page, global_pages - 1);
    ops += render_mod.drawScrollbar(ctx, lo.scrollbar, global_page, global_pages);
    if (!lo.footer.isEmpty()) {
        ops += render_mod.drawPaginationFooter(ctx, lo.footer, lo.prev_page_pill, lo.page_label, lo.next_page_pill, global_page, global_pages);
    }
    return render_mod.finishStats(ctx, ops);
}

pub fn drawBookActionSheetCtx(ctrl: *const ReaderController, ctx: RenderCtx) u32 {
    if (!ctrl.book_sheet.visible) return 0;
    const book = ctrl.shelf.findBook(ctrl.book_sheet.book_id) orelse return 0;
    const lo = layout_mod.BookActionSheetLayout.compute(ctx.surf.width(), ctx.surf.height(), ctrl.book_sheet.showing_info);
    if (lo.sheet.isEmpty()) return 0;

    var ops: u32 = 0;
    ui_gfx.drawCardElevated(ctx.surf, lo.sheet, ctx.theme.radius_card, ctx.theme.bg, ctx.theme.border_strong, 3);
    ui_gfx.fillRoundedRect(ctx.surf, lo.header, @min(ctx.theme.radius_card, 12), ctx.theme.surface);
    ctx.surf.hline(lo.header.x, lo.header.bottom(), lo.header.w, ctx.theme.border_strong);
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.title, book.title(), .left, ctx.theme.ink, ctx.theme.surface);
    var sub_buf: [96]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&sub_buf);
    sw.writeSlice(book.author());
    sw.writeSlice(" \xC2\xB7 ");
    sw.writeSlice(book.format.badge());
    sw.writeSlice(" \xC2\xB7 ");
    sw.writeUint(book.progressPercent());
    sw.writeByte('%');
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), lo.subtitle, sw.written(), .left, ctx.theme.muted, ctx.theme.surface);
    ops += 5;

    if (ctrl.book_sheet.confirming_delete) {
        var msg_buf: [160]u8 = undefined;
        var mw = ui_gfx.fmt.SliceWriter.init(&msg_buf);
        mw.writeSlice("Delete '");
        mw.writeSlice(book.title());
        mw.writeSlice("'?\nThis removes the book from your library.");
        _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), lo.info_body, mw.written(), .left, ctx.theme.ink, ctx.theme.bg, 6);
        ui_gfx.drawPill(ctx.surf, lo.confirm_cancel_pill, ctx.font(.body), "Cancel", false, ctx.theme.border_strong, ctx.theme.bg);
        ui_gfx.drawPill(ctx.surf, lo.confirm_delete_pill, ctx.font(.body), "Confirm Delete", true, ctx.theme.accent, ctx.theme.accent_fg);
        ops += 3;
    } else if (!ctrl.book_sheet.showing_info) {
        const is_bm = ctrl.annotations.isPageBookmarked(book.id, book.current_page);
        const labels = [_][]const u8{
            "Open",
            if (is_bm) "Remove Bookmark" else "Bookmark",
            "Info",
            "Delete",
        };
        for (labels, lo.action_pills, 0..) |lbl, r, idx| {
            if (r.isEmpty()) continue;
            const filled = (idx == 0);
            ui_gfx.drawPill(ctx.surf, r, ctx.font(.body), lbl, filled, if (filled) ctx.theme.accent else ctx.theme.border_strong, if (filled) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
    } else {
        var info_buf: [192]u8 = undefined;
        const size_kb = (book.file_size_bytes +| 1023) / 1024;
        const path_str = if (book.path_len > 0) book.path() else "Local";
        var iw = ui_gfx.fmt.SliceWriter.init(&info_buf);
        iw.writeSlice("Format: ");
        iw.writeSlice(book.format.badge());
        iw.writeSlice("\nPages: ");
        iw.writeUint(book.total_pages);
        iw.writeSlice(" (at p.");
        iw.writeUint(@as(u64, book.current_page) + 1);
        iw.writeSlice(")\nProgress: ");
        iw.writeUint(book.progressPercent());
        iw.writeSlice("%\nSize: ");
        iw.writeUint(size_kb);
        iw.writeSlice(" KiB\nPath: ");
        iw.writeSlice(path_str);
        _ = ui_gfx.drawTextWrapped(ctx.surf, ctx.font(.body), lo.info_body, iw.written(), .left, ctx.theme.ink, ctx.theme.bg, 6);
        ui_gfx.drawPill(ctx.surf, lo.close_pill, ctx.font(.body), "Close", true, ctx.theme.accent, ctx.theme.accent_fg);
        ops += 2;
    }
    return ops;
}

pub fn drawDictActionBarCtx(popup_bounds: Rect, ctx: RenderCtx) u32 {
    const lo = layout_mod.DictActionBarLayout.compute(popup_bounds, ctx.surf.width(), ctx.surf.height());
    if (lo.bar.isEmpty()) return 0;
    ctx.surf.hline(lo.bar.x, lo.bar.y, lo.bar.w, ctx.theme.border);
    const labels = [_][]const u8{ "Highlight", "Note", "+Span", "Close" };
    for (labels, lo.pills, 0..) |lbl, r, idx| {
        if (r.isEmpty()) continue;
        const filled = (idx == 0);
        ui_gfx.drawPill(ctx.surf, r, ctx.font(.caption), lbl, filled, if (filled) ctx.theme.accent else ctx.theme.border_strong, if (filled) ctx.theme.accent_fg else ctx.theme.bg);
    }
    return 5;
}
