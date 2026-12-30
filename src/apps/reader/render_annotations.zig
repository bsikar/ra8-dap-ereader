//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Annotations drawer concrete `ui_gfx.RenderCtx` renderer (`RA8FW-2408`).
//! Draws scope/kind/color filter chips, Markdown/JSON export toolbar buttons,
//! scrollable/paginated bookmark & highlight cards with `[Edit]` and `[Del]`
//! actions, and non-blocking export/status toast feedback.

const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const layout_mod = @import("layout.zig");
const render_mod = @import("render.zig");
const annot_ui_mod = @import("annotations_ui.zig");
const hl_render = @import("highlight_render.zig");

const ReaderController = controller_mod.ReaderController;
const RenderCtx = ui_gfx.RenderCtx;
const Rect = ui_gfx.Rect;
const RenderStats = render_mod.RenderStats;

pub fn renderAnnotationsDrawerCtx(ctrl: *const ReaderController, ctx: RenderCtx) RenderStats {
    var ops: u32 = 0;
    ctx.surf.clear(ctx.theme.bg);
    ops += 1;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    if (w < 80 or h < 120) return render_mod.finishStats(ctx, ops);

    const lo = layout_mod.AnnotationsLayout.compute(w, h);
    ctx.surf.fillRect(lo.hdr.header, ctx.theme.surface);
    ctx.surf.hline(0, lo.hdr.header.bottom() -| 1, w, ctx.theme.border_strong);
    render_mod.drawIconPill(ctx, lo.hdr.back_pill, .back, "Back", false, ctx.font(.body));
    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.body), lo.hdr.title, "Annotations", .left, ctx.theme.ink, ctx.theme.surface);

    const active_bid: ?u32 = if (ctrl.engine.book_open) ctrl.engine.book_id else null;
    var items: [annot_ui_mod.max_filtered_items]annot_ui_mod.FilteredAnnotItem = undefined;
    const total = annot_ui_mod.collectFilteredItems(&ctrl.annotations, ctrl.annot_ui, active_bid, &items);

    if (!lo.hdr.badge_pill.isEmpty()) {
        var cnt_buf: [40]u8 = undefined;
        var bw_w = ui_gfx.fmt.SliceWriter.init(&cnt_buf);
        bw_w.writeUint(total);
        bw_w.writeSlice(if (total == 1) " item" else " items");
        ui_gfx.drawPill(ctx.surf, lo.hdr.badge_pill, ctx.font(.caption), bw_w.written(), true, ctx.theme.accent, ctx.theme.accent_fg);
    }
    ops += 5;

    // Filter chip row: [This Book / All Books] | [All | BM | HL | Notes] | [Color].
    if (!lo.filter_bar.isEmpty()) {
        const cap_font = ctx.font(.caption);
        if (!lo.scope_pill.isEmpty()) {
            const is_book = ctrl.annot_ui.scope == .this_book;
            ui_gfx.drawPill(ctx.surf, lo.scope_pill, cap_font, ctrl.annot_ui.scope.label(), is_book, if (is_book) ctx.theme.accent else ctx.theme.border_strong, if (is_book) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        const kinds = [_]annot_ui_mod.AnnotKindFilter{ .all, .bookmarks, .highlights, .notes };
        for (kinds, lo.kind_pills) |kf, r| {
            if (r.isEmpty()) continue;
            const active = ctrl.annot_ui.kind_filter == kf;
            ui_gfx.drawPill(ctx.surf, r, cap_font, kf.label(), active, if (active) ctx.theme.accent else ctx.theme.border_strong, if (active) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
        if (!lo.color_pill.isEmpty()) {
            const has_col = ctrl.annot_ui.color_filter != null;
            ui_gfx.drawPill(ctx.surf, lo.color_pill, cap_font, ctrl.annot_ui.colorFilterLabel(), has_col, if (has_col) ctx.theme.accent else ctx.theme.border_strong, if (has_col) ctx.theme.accent_fg else ctx.theme.bg);
            ops += 1;
        }
    }

    // Export toolbar row: [Export MD] [Export JSON] [Export All].
    if (!lo.export_bar.isEmpty()) {
        const exp_labels = [_][]const u8{ "Export MD", "Export JSON", "Export All" };
        for (exp_labels, lo.export_pills) |lbl, r| {
            if (r.isEmpty()) continue;
            ui_gfx.drawPill(ctx.surf, r, ctx.font(.caption), lbl, false, ctx.theme.border_strong, ctx.theme.surface);
            ops += 1;
        }
    }

    const per = lo.rowsPerPage();
    const total_pages: usize = @max((total + per - 1) / per, 1);
    const page: usize = @min(ctrl.annotations_page, total_pages - 1);
    const start: usize = page * per;

    if (total == 0) {
        const empty_msg = if (ctrl.annotations.bookmark_count + ctrl.annotations.highlight_count == 0)
            "No bookmarks or highlights yet"
        else
            "No annotations match current filter";
        ui_gfx.drawTextAligned(
            ctx.surf,
            ctx.font(.body),
            Rect.init(lo.list_area.x +| 8, lo.list_area.y +| 24, lo.list_area.w -| 16, 32),
            empty_msg,
            .left,
            ctx.theme.muted,
            ctx.theme.bg,
        );
        ops += 1;
    } else {
        var slot: usize = 0;
        while (slot < per and start + slot < total) : (slot += 1) {
            const row = lo.rowRect(slot) orelse break;
            const item = items[start + slot];
            const del_r = layout_mod.AnnotationsLayout.deletePillRect(row);
            const edit_r = if (item.kind == .highlight) layout_mod.AnnotationsLayout.editPillRect(row) else Rect{};
            const content_right = if (!edit_r.isEmpty()) edit_r.x -| 8 else if (!del_r.isEmpty()) del_r.x -| 10 else row.right() -| 12;

            if (item.kind == .bookmark) {
                const bm = ctrl.annotations.bookmarks[item.index];
                ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border, 1);
                ui_gfx.drawIcon(ctx.surf, .bookmark, row.x +| 12, row.y +| 12, 22, ctx.theme.ink, ctx.theme.surface);
                var loc_buf: [32]u8 = undefined;
                var lw = ui_gfx.fmt.SliceWriter.init(&loc_buf);
                lw.writeSlice("Ch.");
                lw.writeUint(@as(u32, bm.chapter_index) + 1);
                lw.writeSlice(" p.");
                lw.writeUint(@as(u64, bm.page_index) + 1);
                const loc_w: u16 = @min(126, row.w / 3);
                ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 40, row.y +| 10, loc_w, 26), ctx.font(.caption), lw.written(), false, ctx.theme.border_strong, ctx.theme.bg);
                const lbl_x = row.x +| 14;
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.body),
                    Rect.init(lbl_x, row.y +| 44, content_right -| lbl_x, 28),
                    if (bm.label().len > 0) bm.label() else "Bookmark",
                    .left,
                    ctx.theme.ink,
                    ctx.theme.surface,
                );
            } else {
                const hl = ctrl.annotations.highlights[item.index];
                ui_gfx.drawCardElevated(ctx.surf, row, @min(ctx.theme.radius_card, 10), ctx.theme.surface, ctx.theme.border_strong, 1);
                ctx.surf.fillRect(Rect.init(row.x +| 4, row.y +| 8, 5, row.h -| 16), ctx.theme.accent);
                const badge_w: u16 = @min(88, row.w / 4);
                ui_gfx.drawPill(ctx.surf, Rect.init(row.x +| 16, row.y +| 8, badge_w, 24), ctx.font(.caption), hl.color.name(), true, ctx.theme.accent, ctx.theme.accent_fg);
                var loc_buf: [32]u8 = undefined;
                var lw = ui_gfx.fmt.SliceWriter.init(&loc_buf);
                lw.writeSlice("Ch.");
                lw.writeUint(@as(u32, hl.locator.chapter_index) + 1);
                lw.writeSlice(" p.");
                lw.writeUint(@as(u64, hl.locator.page_index) + 1);
                const q_x = row.x +| 24 +| badge_w;
                if (content_right > q_x + 12) {
                    ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), Rect.init(q_x, row.y +| 10, content_right -| q_x, 22), lw.written(), .left, ctx.theme.muted, ctx.theme.surface);
                }
                ui_gfx.drawTextAligned(
                    ctx.surf,
                    ctx.font(.book_body),
                    Rect.init(row.x +| 16, row.y +| 36, content_right -| (row.x +| 16), 24),
                    hl.quote(),
                    .left,
                    ctx.theme.ink,
                    ctx.theme.surface,
                );
                if (hl.note_len > 0) {
                    var note_buf: [128]u8 = undefined;
                    var nw = ui_gfx.fmt.SliceWriter.init(&note_buf);
                    nw.writeSlice("Note: ");
                    nw.writeSlice(hl.note());
                    ui_gfx.drawTextAligned(
                        ctx.surf,
                        ctx.font(.caption),
                        Rect.init(row.x +| 16, row.y +| 60, content_right -| (row.x +| 16), 18),
                        nw.written(),
                        .left,
                        ctx.theme.muted,
                        ctx.theme.surface,
                    );
                }
                if (!edit_r.isEmpty()) {
                    ui_gfx.drawPill(ctx.surf, edit_r, ctx.font(.caption), "Edit", false, ctx.theme.border_strong, ctx.theme.bg);
                }
            }
            if (!del_r.isEmpty()) {
                ui_gfx.drawPill(ctx.surf, del_r, ctx.font(.caption), "Del", false, ctx.theme.border_strong, ctx.theme.bg);
            }
            ops += 5;
        }
    }
    ops += render_mod.drawScrollbar(ctx, lo.scrollbar, page, total_pages);
    ops += render_mod.drawPaginationFooter(ctx, lo.footer, lo.prev_pill, lo.page_label, lo.next_pill, page, total_pages);
    ops += hl_render.drawStatusToast(ctx, ctrl.statusNotice());
    return render_mod.finishStats(ctx, ops);
}
