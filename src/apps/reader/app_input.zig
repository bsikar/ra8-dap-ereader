//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Touch, dictionary popup, chapter boundary advance, and hardware button
//! input handlers extracted from `app.zig`.

const std = @import("std");
const os = @import("fw_os");
const ui_gfx = @import("ui_gfx");
const controller_mod = @import("controller.zig");
const layout_mod = @import("layout.zig");
const render_mod = @import("render.zig");
const book_loader_mod = @import("book_loader.zig");
const stream_book_mod = @import("stream_book.zig");
const annotations_mod = @import("annotations.zig");
const text_sel_mod = @import("text_selection.zig");
const vocab_ui_mod = @import("vocab_ui.zig");

pub fn handleDictPopupTap(self: anytype, x: u16, y: u16) bool {
    const pb = self.dict_popup.bounds;
    const bar = layout_mod.DictActionBarLayout.compute(ui_gfx.Rect.init(pb.x, pb.y, pb.w, pb.h), self.ctrl.engine.viewport_w, self.ctrl.engine.viewport_h);

    // Dedicated `+ Vocab` pill capturing surrounding sentence context (RA8FW-2411).
    if (!bar.vocab_pill.isEmpty() and bar.vocab_pill.contains(x, y)) {
        const wtxt = self.dict_popup.activeQuote();
        if (wtxt.len > 0) {
            var sbuf: [128]u8 = undefined;
            const sent = vocab_ui_mod.extractSentenceContext(&self.ctrl.page_lines, self.ctrl.page_line_count, wtxt, &sbuf);
            if (sent.len > 0) self.dict_popup.setContextSnippet(sent);
            if (self.on_vocab_save) |cb| {
                cb(
                    self.vocab_ctx,
                    &self.dict_popup,
                    if (self.ctrl.shelf.findBook(self.ctrl.engine.book_id)) |b| b.title() else "",
                    self.ctrl.now_ts,
                );
            } else if (self.ctrl.vocab_store_ptr) |vs| {
                _ = vs.addOrUpdate(.{
                    .word = wtxt,
                    .pos = @fromBackingInt(@intCast(@backingInt(self.dict_popup.entry.pos))),
                    .definition = self.dict_popup.entry.definition(),
                    .book_title = if (self.ctrl.shelf.findBook(self.ctrl.engine.book_id)) |b| b.title() else "",
                    .timestamp_s = self.ctrl.now_ts,
                    .context_snippet = self.dict_popup.contextSnippet(),
                }) catch {};
            }
            self.ctrl.setStatusNotice("Saved to Vocabulary");
            self.ctrl.settings_dirty = true;
            self.ctrl.needs_redraw = true;
            self.ctrl.pending_refresh = .du_fast;
        }
        return true;
    }

    // Highlight color selector pills (all 6 HighlightColor options).
    for (layout_mod.DictActionBarLayout.color_choices, bar.color_pills) |col, cr| {
        if (!cr.isEmpty() and cr.contains(x, y)) {
            self.dict_popup.setSelectedColor(col);
            self.ctrl.needs_redraw = true;
            self.ctrl.pending_refresh = .du_fast;
            return true;
        }
    }

    for (bar.pills, 0..) |r, idx| {
        if (r.isEmpty() or !r.contains(x, y)) continue;
        // Lexicon miss button 0 = Translate.
        if (!self.dict_popup.entry.found and idx == 0) {
            self.dict_popup.close();
            self.ctrl.text_sel.clear();
            _ = self.ctrl.toggleTranslateOverlay();
            self.ctrl.pending_refresh = .gc16_full;
            return true;
        }
        // Lexicon hit button 2 = +Span (expand multi-word range selection by 1 word).
        if (self.dict_popup.entry.found and idx == 2) {
            if (self.ctrl.text_sel.expandNextWord(&self.ctrl)) {
                self.dict_popup.setSelectionQuote(self.ctrl.text_sel.quote());
                self.ctrl.needs_redraw = true;
                self.ctrl.pending_refresh = .du_fast;
            }
            return true;
        }
        // [Note] is ALWAYS available: idx==1 on hit, idx==2 on miss -> opens VirtualKeyboard!
        const is_note = if (self.dict_popup.entry.found) (idx == 1) else (idx == 2);
        if (is_note) {
            const qtext = if (self.ctrl.text_sel.isMultiWord())
                self.ctrl.text_sel.quote()
            else
                self.dict_popup.activeQuote();
            if (self.ctrl.engine.book_open and qtext.len > 0) {
                const n = ui_gfx.utf8SafeLen(qtext[0..@min(qtext.len, self.pending_note_word_buf.len)]);
                @memcpy(self.pending_note_word_buf[0..n], qtext[0..n]);
                self.pending_note_word_len = @intCast(n);
                self.pending_note_locator = if (self.ctrl.text_sel.active)
                    self.ctrl.text_sel.toLocator()
                else
                    annotations_mod.Locator{
                        .book_id = self.ctrl.engine.book_id,
                        .chapter_index = self.ctrl.engine.current_chapter,
                        .page_index = self.ctrl.engine.current_page,
                    };
                self.pending_note_color = self.dict_popup.selected_color;
                self.pending_note_active = true;
                self.dict_popup.close();
                self.ctrl.openKeyboard(.dict_note, "", ui_gfx.keyboard.max_capacity, "Enter note...");
                self.ctrl.needs_redraw = true;
                self.ctrl.pending_refresh = .du_fast;
                return true;
            }
        }
        const do_hl = if (self.dict_popup.entry.found) (idx == 0) else (idx == 1);
        if (do_hl and self.ctrl.engine.book_open) {
            const qtext = if (self.ctrl.text_sel.isMultiWord())
                self.ctrl.text_sel.quote()
            else
                self.dict_popup.activeQuote();
            if (qtext.len > 0) {
                const loc = if (self.ctrl.text_sel.active)
                    self.ctrl.text_sel.toLocator()
                else
                    annotations_mod.Locator{
                        .book_id = self.ctrl.engine.book_id,
                        .chapter_index = self.ctrl.engine.current_chapter,
                        .page_index = self.ctrl.engine.current_page,
                    };
                if (self.ctrl.annotations.addHighlight(loc, self.dict_popup.selected_color, qtext, "", self.ctrl.now_ts)) |_| {
                    var sbuf: [128]u8 = undefined;
                    const sent = vocab_ui_mod.extractSentenceContext(&self.ctrl.page_lines, self.ctrl.page_line_count, qtext, &sbuf);
                    if (sent.len > 0) self.dict_popup.setContextSnippet(sent);
                    if (self.on_vocab_save) |cb| cb(
                        self.vocab_ctx,
                        &self.dict_popup,
                        if (self.ctrl.shelf.findBook(self.ctrl.engine.book_id)) |b| b.title() else "",
                        self.ctrl.now_ts,
                    );
                    self.ctrl.setStatusNotice("Highlight saved");
                    self.ctrl.settings_dirty = true;
                } else |err| {
                    self.ctrl.setStatusNotice(if (err == error.StoreFull) "Annotations full (128 max) - delete or export" else "Highlight failed");
                }
            }
        }
        self.dict_popup.close();
        self.ctrl.text_sel.clear();
        self.ctrl.needs_redraw = true;
        self.ctrl.pending_refresh = .gc16_full;
        return true;
    }
    // Check if user tapped a selection handle to begin dragging or tapped another word to extend selection.
    const handle = self.ctrl.text_sel.hitTestHandle(x, y);
    if (handle != .none) {
        self.ctrl.text_sel.dragging = handle;
        return true;
    }
    _ = self.dict_popup.handleTap(x, y);
    if (!self.dict_popup.visible) self.ctrl.text_sel.clear();
    self.ctrl.needs_redraw = true;
    self.ctrl.pending_refresh = .du_fast;
    return true;
}

pub noinline fn handleTouch(self: anytype, ctx: *os.AppContext, t: os.TouchEvent) bool {
    // Guard all non-tap gestures when VirtualKeyboard or dict_popup is open!
    if (self.ctrl.isKeyboardOpen()) {
        self.last_tap_ms = 0;
        self.last_tap_mutated_reading = false;
        return switch (t.action) {
            .tap => self.ctrl.handleTap(t.x, t.y),
            .swipe_left, .swipe_right, .swipe_up, .swipe_down, .pinch_in, .pinch_out, .long_press, .move => true,
            .down, .up, .cancel => false,
        };
    }
    if (self.loupe.isActive() and self.ctrl.screen == .reading) {
        const vp = ui_gfx.Rect.init(0, 0, @max(self.ctrl.engine.viewport_w, 1), @max(self.ctrl.engine.viewport_h, 1));
        return switch (t.action) {
            .move => blk_lm: {
                if (self.loupe.updateDrag(t.x, t.y, vp)) self.ctrl.markDirty(.du_fast);
                break :blk_lm true;
            },
            .tap => blk_lt: {
                _ = self.loupe.handleTap(t.x, t.y, vp);
                self.ctrl.markDirty(if (self.loupe.isActive()) .du_fast else .gc16_full);
                break :blk_lt true;
            },
            .up, .cancel => false,
            else => true,
        };
    }
    if (self.dict_popup.visible) {
        self.last_tap_ms = 0;
        self.last_tap_mutated_reading = false;
        return switch (t.action) {
            .tap => handleDictPopupTap(self, t.x, t.y),
            .move => blk: {
                if (self.ctrl.text_sel.active) {
                    if (text_sel_mod.hitTestProseWordPos(&self.ctrl, t.x, t.y)) |pos| {
                        self.ctrl.text_sel.extendToHit(&self.ctrl, pos, self.ctrl.text_sel.dragging == .start);
                        self.dict_popup.setSelectionQuote(self.ctrl.text_sel.quote());
                        self.ctrl.needs_redraw = true;
                        self.ctrl.pending_refresh = .du_fast;
                    }
                }
                break :blk true;
            },
            .swipe_left, .swipe_right, .swipe_up, .swipe_down, .pinch_in, .pinch_out, .long_press => true,
            .down => blk: {
                const h = self.ctrl.text_sel.hitTestHandle(t.x, t.y);
                if (h != .none) self.ctrl.text_sel.dragging = h;
                break :blk false;
            },
            .up, .cancel => blk: {
                self.ctrl.text_sel.dragging = .none;
                break :blk false;
            },
        };
    }
    return switch (t.action) {
        .tap => blk: {
            // Restrict double-tap zoom strictly to fixed/image/PDF/manga layouts (NEVER trigger on EPUB reflow rapid taps!).
            const allow_double_tap_zoom = self.ctrl.screen == .reading and
                self.ctrl.engine.book_open and
                self.ctrl.engine.isFixedLayout() and
                !(self.ctrl.engine.hud_visible and t.y < 60);
            const is_double = allow_double_tap_zoom and self.last_tap_screen == .reading and isDoubleTap(self, ctx.uptime_ms, t.x, t.y);
            if (is_double) {
                self.last_tap_ms = 0;
                if (self.last_tap_mutated_reading and self.ctrl.engine.book_open) {
                    self.ctrl.engine.current_page = @min(self.last_tap_prev_page, self.ctrl.engine.total_pages -| 1);
                    self.ctrl.engine.current_chapter = self.last_tap_prev_chapter;
                    self.ctrl.engine.hud_visible = self.last_tap_prev_hud;
                }
                self.last_tap_mutated_reading = false;
                break :blk self.ctrl.handleDoubleTap(t.x, t.y);
            }
            const prev_screen = self.ctrl.screen;
            const prev_page = self.ctrl.engine.current_page;
            const prev_ch = self.ctrl.engine.current_chapter;
            const prev_hud = self.ctrl.engine.hud_visible;
            if (self.ctrl.screen == .library) {
                if (self.ctrl.book_sheet.visible) {
                    const slo = layout_mod.BookActionSheetLayout.compute(self.ctrl.engine.viewport_w, self.ctrl.engine.viewport_h, self.ctrl.book_sheet.showing_info);
                    if (!self.ctrl.book_sheet.showing_info and !self.ctrl.book_sheet.confirming_delete and slo.action_pills[0].contains(t.x, t.y)) {
                        const bid = self.ctrl.book_sheet.book_id;
                        self.ctrl.closeBookActionSheet();
                        self.last_tap_ms = 0;
                        self.last_tap_mutated_reading = false;
                        break :blk self.openBookFromLibrary(bid);
                    }
                    break :blk self.ctrl.handleTap(t.x, t.y);
                }
                if (self.ctrl.hitTestLibraryBookMenu(t.x, t.y)) |menu_book_id| {
                    self.last_tap_ms = 0;
                    self.last_tap_mutated_reading = false;
                    break :blk self.ctrl.openBookActionSheet(menu_book_id);
                }
                if (self.ctrl.hitTestLibraryBook(t.x, t.y)) |book_id| {
                    self.last_tap_ms = 0;
                    self.last_tap_mutated_reading = false;
                    break :blk self.openBookFromLibrary(book_id);
                }
            }
            var ok = self.ctrl.handleTap(t.x, t.y);
            // Seamless EPUB chapter boundary advance on touch taps.
            if (prev_screen == .reading and self.ctrl.screen == .reading and self.ctrl.engine.book_open) {
                if (self.ctrl.last_reader_action == .reached_book_end) {
                    if (advanceChapter(self, 1)) ok = true;
                } else if (self.ctrl.last_reader_action == .reached_book_start) {
                    if (advanceChapter(self, -1)) ok = true;
                }
            }
            if (self.ctrl.home_requested) {
                self.ctrl.home_requested = false;
                self.last_tap_ms = 0;
                self.last_tap_mutated_reading = false;
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                ctx.goHome() catch {};
                break :blk true;
            }
            if (allow_double_tap_zoom and prev_screen == .reading and self.ctrl.screen == .reading and self.ctrl.engine.book_open) {
                self.last_tap_ms = ctx.uptime_ms;
                self.last_tap_x = t.x;
                self.last_tap_y = t.y;
                self.last_tap_screen = .reading;
                self.last_tap_prev_page = prev_page;
                self.last_tap_prev_chapter = prev_ch;
                self.last_tap_prev_hud = prev_hud;
                self.last_tap_mutated_reading = (self.ctrl.engine.current_page != prev_page or
                    self.ctrl.engine.current_chapter != prev_ch or
                    self.ctrl.engine.hud_visible != prev_hud);
            } else {
                self.last_tap_ms = 0;
                self.last_tap_mutated_reading = false;
            }
            break :blk ok;
        },
        .long_press => if (self.ctrl.screen == .reading) blk: {
            var word_buf: [48]u8 = undefined;
            if (text_sel_mod.hitTestProseWordPos(&self.ctrl, t.x, t.y)) |pos| {
                self.ctrl.text_sel.beginFromHit(&self.ctrl, pos);
            }
            if (render_mod.hitTestProseWordRect(&self.ctrl, t.x, t.y, &word_buf)) |hit| {
                _ = self.dict_popup.openForWordAtRect(
                    hit.word,
                    os.Rect.init(hit.rect.x, hit.rect.y, hit.rect.w, hit.rect.h),
                    self.ctrl.engine.viewport_w,
                    self.ctrl.engine.viewport_h,
                );
                if (self.ctrl.text_sel.isMultiWord()) {
                    self.dict_popup.setSelectionQuote(self.ctrl.text_sel.quote());
                }
                self.ctrl.needs_redraw = true;
                self.ctrl.pending_refresh = .du_fast;
                break :blk true;
            }
            if (self.ctrl.page_line_count == 0 and self.ctrl.engine.isFixedLayout()) {
                const vp = ui_gfx.Rect.init(0, 0, @max(self.ctrl.engine.viewport_w, 1), @max(self.ctrl.engine.viewport_h, 1));
                self.loupe.beginCircle(t.x, t.y, vp);
                self.ctrl.setStatusNotice("Magnifier Loupe active");
                self.ctrl.markDirty(.du_fast);
                break :blk true;
            }
            break :blk false;
        } else if (self.ctrl.screen == .library) self.ctrl.handleLibraryLongPress(t.x, t.y) else false,
        .swipe_left => handleSwipeWithChapterAdvance(self, .left),
        .swipe_right => handleSwipeWithChapterAdvance(self, .right),
        .swipe_up => if (self.ctrl.screen == .reading and self.ctrl.engine.book_open and t.x < 64)
            adjustFrontlightEdgeSwipe(self, 1)
        else
            handleSwipeWithChapterAdvance(self, .up),
        .swipe_down => if (self.ctrl.screen == .reading and self.ctrl.engine.book_open and t.x < 64)
            adjustFrontlightEdgeSwipe(self, -1)
        else
            handleSwipeWithChapterAdvance(self, .down),
        .pinch_in, .pinch_out => self.ctrl.handlePinchAt(t.scale_permille, t.x, t.y),
        .move => self.ctrl.handleSettingsSliderDrag(t.x, t.y),
        .down, .up, .cancel => false,
    };
}

fn handleSwipeWithChapterAdvance(self: anytype, dir: controller_mod.SwipeDirection) bool {
    var ok = self.ctrl.handleSwipe(dir);
    if (self.ctrl.screen == .reading and self.ctrl.engine.book_open) {
        if (self.ctrl.last_reader_action == .reached_book_end) {
            if (advanceChapter(self, 1)) ok = true;
        } else if (self.ctrl.last_reader_action == .reached_book_start) {
            if (advanceChapter(self, -1)) ok = true;
        }
    }
    return ok;
}

fn advanceChapter(self: anytype, delta: i8) bool {
    if (book_loader_mod.advanceChapterIfResident(self, delta)) return true;
    if (self.active_stream_kind != .stream_epub or !self.ctrl.engine.book_open) return false;
    const hook = self.book_loader orelse return false;
    var target: i32 = @as(i32, self.ctrl.engine.current_chapter) + delta;
    while (target >= 0 and target < @as(i32, self.ctrl.engine.total_chapters)) : (target += delta) {
        const spine: u16 = @intCast(target);
        self.ctrl.engine.current_chapter = spine;
        self.ctrl.engine.current_page = if (delta > 0) 0 else std.math.maxInt(u32);
        if (stream_book_mod.extractStreamSpineChapter(self, hook.scratch_buf, spine)) {
            self.ctrl.recordSavedPosition(self.ctrl.engine.capturePosition(self.ctrl.now_ts));
            self.ctrl.engine.markProgressSaved();
            self.ctrl.pending_refresh = .gc16_full;
            self.notifyStateChanged();
            return true;
        }
    }
    return false;
}

pub fn handleButton(self: anytype, ctx: *os.AppContext, b: os.ButtonEvent) bool {
    if (!b.pressed) return false;
    // Guard hardware buttons when VirtualKeyboard is active.
    if (self.ctrl.isKeyboardOpen()) {
        return switch (b.button) {
            .back => self.ctrl.handleButton(.back),
            .home => blk: {
                self.ctrl.closeKeyboard();
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                ctx.goHome() catch {};
                break :blk true;
            },
            .page_next, .page_prev, .volume_up, .volume_down, .shutter => true,
            .power, .play_pause => false,
        };
    }
    // Guard hardware buttons when dict_popup is visible (never turn pages/zoom/translate underneath!).
    if (self.dict_popup.visible) {
        return switch (b.button) {
            .back => blk: {
                self.dict_popup.close();
                self.ctrl.text_sel.clear();
                self.ctrl.needs_redraw = true;
                self.ctrl.pending_refresh = .gc16_full;
                break :blk true;
            },
            .home => blk: {
                self.dict_popup.close();
                self.ctrl.text_sel.clear();
                _ = self.stats.endSession(ctx.uptime_ms / 1000);
                self.ctrl.onSuspend();
                ctx.goHome() catch {};
                break :blk true;
            },
            .page_next, .page_prev, .volume_up, .volume_down, .shutter => true,
            .power, .play_pause => false,
        };
    }
    return switch (b.button) {
        .page_next => blk: {
            if (self.ctrl.screen == .reading and self.ctrl.engine.book_open) {
                if (b.long_press) {
                    if (self.ctrl.engine.current_page + 1 >= self.ctrl.engine.total_pages) {
                        break :blk advanceChapter(self, 1);
                    }
                    if (self.ctrl.engine.current_page + 10 < self.ctrl.engine.total_pages) {
                        const act = self.ctrl.engine.jumpToPage(self.ctrl.engine.current_page + 10, true, self.ctrl.settings) catch break :blk false;
                        self.ctrl.afterReaderAction(act);
                        break :blk true;
                    }
                    if (advanceChapter(self, 1)) break :blk true;
                    const last_pg = self.ctrl.engine.total_pages -| 1;
                    if (self.ctrl.engine.current_page < last_pg) {
                        const act = self.ctrl.engine.jumpToPage(last_pg, true, self.ctrl.settings) catch break :blk false;
                        self.ctrl.afterReaderAction(act);
                        break :blk true;
                    }
                    break :blk false;
                }
                if (self.ctrl.engine.current_page + 1 >= self.ctrl.engine.total_pages and advanceChapter(self, 1)) {
                    break :blk true;
                }
            }
            break :blk self.ctrl.handleButton(.page_next);
        },
        .page_prev => blk: {
            if (self.ctrl.screen == .reading and self.ctrl.engine.book_open) {
                if (b.long_press) {
                    if (self.ctrl.engine.current_page == 0) {
                        break :blk advanceChapter(self, -1);
                    }
                    const target = self.ctrl.engine.current_page -| 10;
                    const act = self.ctrl.engine.jumpToPage(target, true, self.ctrl.settings) catch break :blk false;
                    self.ctrl.afterReaderAction(act);
                    break :blk true;
                }
                if (self.ctrl.engine.current_page == 0 and advanceChapter(self, -1)) {
                    break :blk true;
                }
            }
            break :blk self.ctrl.handleButton(.page_prev);
        },
        .back => blk: {
            if (self.ctrl.screen == .library) {
                if (self.ctrl.book_sheet.visible) {
                    if (self.ctrl.book_sheet.confirming_delete) {
                        self.ctrl.book_sheet.confirming_delete = false;
                        self.ctrl.markDirty(.du_fast);
                        break :blk true;
                    }
                    self.ctrl.closeBookActionSheet();
                    break :blk true;
                }
                ctx.goHome() catch {};
                break :blk true;
            }
            break :blk self.ctrl.handleButton(.back);
        },
        .home => blk: {
            _ = self.stats.endSession(ctx.uptime_ms / 1000);
            self.ctrl.onSuspend();
            ctx.goHome() catch {};
            break :blk true;
        },
        .volume_up => self.ctrl.handleButton(.zoom_in),
        .volume_down => self.ctrl.handleButton(.zoom_out),
        .shutter => self.ctrl.handleButton(.translate_toggle),
        .power, .play_pause => false,
    };
}

fn isDoubleTap(self: anytype, now_ms: u64, x: u16, y: u16) bool {
    if (self.last_tap_ms == 0 or now_ms < self.last_tap_ms) return false;
    if (now_ms - self.last_tap_ms > 380) return false;
    const dx = if (x >= self.last_tap_x) x - self.last_tap_x else self.last_tap_x - x;
    const dy = if (y >= self.last_tap_y) y - self.last_tap_y else self.last_tap_y - y;
    return dx <= 48 and dy <= 48;
}

fn adjustFrontlightEdgeSwipe(self: anytype, dir: i8) bool {
    const cur = self.ctrl.settings.frontlight.brightness_pct;
    const step: i8 = if (cur <= 15) 1 else 5;
    self.ctrl.settings.frontlight.adjustBrightness(if (dir > 0) step else -step);
    self.ctrl.settings.markDirty();
    self.ctrl.frontlight_dirty = true;
    self.ctrl.settings_dirty = true;
    var msg_buf: [32]u8 = undefined;
    var sw = ui_gfx.fmt.SliceWriter.init(&msg_buf);
    sw.writeSlice("Frontlight: ");
    sw.writeUint(self.ctrl.settings.frontlight.brightness_pct);
    sw.writeByte('%');
    self.ctrl.setStatusNotice(sw.written());
    self.ctrl.markDirty(.du_fast);
    return true;
}
