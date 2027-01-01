//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Editorial light-only E-Ink Sleep Screen renderer for `ui_gfx`
//! (`Theme.epaper_light`, `Surface`, `Color.fromGray8` / `Color.fromGray4`, and
//! zero-copy `fw_os.Canvas` adapter). Supports Book Cover + Title/Author cards,
//! Reading Progress (`%` / page / chapter), subtle Battery & Sleep indicator,
//! optional custom status line, and geometric placeholder cover art when no
//! bitmap is supplied.

const std = @import("std");
const surface = @import("surface.zig");
const theme_mod = @import("theme.zig");
const font = @import("font.zig");
const prim = @import("primitives.zig");
const icons = @import("icons.zig");
const fmt = @import("fmt.zig");

pub const Surface = surface.Surface;
pub const Color = surface.Color;
pub const Rect = surface.Rect;
pub const Theme = theme_mod.Theme;
pub const FontRole = theme_mod.FontRole;

/// Visual presentation mode for the E-Ink sleep screen.
pub const SleepMode = enum(u8) {
    book_cover = 0,
    minimal_card = 1,
    progress_focus = 2,
    custom_message = 3,
};

/// Optional 8-bit grayscale cover artwork buffer (blitted via Bayer dithering).
pub const CoverBitmap = struct {
    pixels_gray8: []const u8,
    width: u16,
    height: u16,
    stride: u16,

    pub fn isValid(self: CoverBitmap) bool {
        if (self.width == 0 or self.height == 0 or self.stride < self.width) return false;
        const needed: usize = @as(usize, self.height - 1) * self.stride + self.width;
        return self.pixels_gray8.len >= needed;
    }
};

/// Immutable view-model rendered onto the E-Ink sleep screen.
pub const SleepScreenModel = struct {
    mode: SleepMode = .book_cover,
    book_title: []const u8 = "",
    book_author: []const u8 = "",
    chapter_title: []const u8 = "",
    current_page: u32 = 0,
    total_pages: u32 = 0,
    /// Explicit reading progress in `0..1000` permille; if `0` and `total_pages > 0`,
    /// derived automatically from `current_page / total_pages`.
    progress_permille: u16 = 0,
    battery_pct: u8 = 100,
    battery_charging: bool = false,
    sleep_label: []const u8 = "SLEEPING",
    status_line: []const u8 = "",
    wake_hint: []const u8 = "Top-right Power button or open cover to wake",
    cover: ?CoverBitmap = null,
    show_progress: bool = true,
    show_battery: bool = true,
    /// Optional wall-clock time text (e.g. `"14:32"` or `"2:32 PM"`), rendered in header & clock card.
    clock_time: []const u8 = "",
    /// Optional wall-clock date text (e.g. `"Thu, Jan 1"`).
    clock_date: []const u8 = "",
    /// Optional audio playback indicator shown while music plays during sleep.
    audio_playing: bool = false,
    audio_title: []const u8 = "",
    audio_artist: []const u8 = "",
    /// Optional PIN lock badge / entry dots shown when screen lock is enabled.
    pin_locked: bool = false,
    pin_digits_entered: u8 = 0,
    pin_error: bool = false,

    pub fn effectiveProgressPermille(self: *const SleepScreenModel) u16 {
        if (self.progress_permille > 0) return @min(self.progress_permille, 1000);
        if (self.total_pages == 0) return 0;
        const clamped_page: u64 = @min(self.current_page, self.total_pages);
        return @intCast((clamped_page * 1000 + self.total_pages / 2) / self.total_pages);
    }

    pub fn effectiveProgressPct(self: *const SleepScreenModel) u8 {
        const pm = self.effectiveProgressPermille();
        return @intCast(@min((@as(u32, pm) + 5) / 10, 100));
    }
};

/// Single-source geometry for the E-Ink sleep screen (portrait, landscape, or compact).
pub const SleepScreenLayout = struct {
    bounds: Rect = .{},
    header_bar: Rect = .{},
    sleep_pill: Rect = .{},
    battery_rect: Rect = .{},
    cover_frame: Rect = .{},
    cover_inner: Rect = .{},
    title_rect: Rect = .{},
    author_rect: Rect = .{},
    progress_card: Rect = .{},
    progress_bar: Rect = .{},
    progress_meta: Rect = .{},
    status_rect: Rect = .{},
    footer_rect: Rect = .{},
    compact: bool = false,
    landscape: bool = false,

    pub fn compute(w: u16, h: u16, mode: SleepMode) SleepScreenLayout {
        var lo = SleepScreenLayout{
            .bounds = Rect.init(0, 0, w, h),
            .compact = w < 520 or h < 640,
            .landscape = w > h,
        };
        if (w < 64 or h < 64) return lo;

        const pad: u16 = if (lo.compact) 14 else 36;
        const inner = lo.bounds.insetXY(pad, if (lo.compact) 12 else 28);

        // Top subtle status header: left Sleep pill, right Battery indicator.
        const hdr_h: u16 = if (lo.compact) 32 else 48;
        const top_split = inner.splitTop(hdr_h);
        lo.header_bar = top_split.top;
        const pill_w: u16 = @min(if (lo.compact) @as(u16, 130) else @as(u16, 184), lo.header_bar.w / 2);
        lo.sleep_pill = Rect.init(lo.header_bar.x, lo.header_bar.y +| (lo.header_bar.h -| 30) / 2, pill_w, @min(@as(u16, 30), lo.header_bar.h));
        const bat_w: u16 = @min(if (lo.compact) @as(u16, 96) else @as(u16, 132), lo.header_bar.w -| pill_w);
        lo.battery_rect = Rect.init(lo.header_bar.right() -| bat_w, lo.header_bar.y, bat_w, lo.header_bar.h);

        // Bottom wake hint + optional custom status line.
        const footer_h: u16 = if (lo.compact) 32 else 74;
        const bot_split = top_split.rest.splitBottom(footer_h);
        lo.footer_rect = bot_split.bottom;

        const status_h: u16 = if (lo.compact) 24 else 38;
        const st_split = bot_split.rest.splitBottom(status_h);
        lo.status_rect = st_split.bottom;
        const main_area = st_split.rest.insetXY(0, if (lo.compact) 8 else 18);

        // Progress card at bottom of main_area.
        const prog_h: u16 = if (lo.compact) 56 else 108;
        const prog_split = main_area.splitBottom(@min(prog_h, main_area.h / 3));
        lo.progress_card = prog_split.bottom;
        const prog_in = lo.progress_card.insetXY(if (lo.compact) 12 else 24, if (lo.compact) 8 else 16);
        const meta_split = prog_in.splitTop(prog_in.h / 2);
        lo.progress_meta = meta_split.top;
        const bar_h: u16 = if (lo.compact) 8 else 12;
        lo.progress_bar = Rect.init(
            meta_split.rest.x,
            meta_split.rest.y +| (meta_split.rest.h -| bar_h) / 2,
            meta_split.rest.w,
            @min(bar_h, meta_split.rest.h),
        );

        const body = prog_split.rest.insetXY(0, if (lo.compact) 6 else 14);
        if (mode == .minimal_card or mode == .custom_message or mode == .progress_focus) {
            const card_w = @min(body.w, if (lo.compact) body.w else @as(u16, 760));
            const card_h = @min(body.h, if (lo.compact) body.h else @as(u16, 620));
            lo.cover_frame = Rect.init(
                body.x +| (body.w -| card_w) / 2,
                body.y +| (body.h -| card_h) / 2,
                card_w,
                card_h,
            );
            lo.cover_inner = lo.cover_frame.insetXY(if (lo.compact) 14 else 32, if (lo.compact) 14 else 32);
            const t_h: u16 = @min(if (lo.compact) @as(u16, 48) else @as(u16, 120), lo.cover_inner.h / 2);
            lo.title_rect = Rect.init(lo.cover_inner.x, lo.cover_inner.y +| lo.cover_inner.h / 5, lo.cover_inner.w, t_h);
            lo.author_rect = Rect.init(lo.cover_inner.x, lo.title_rect.bottom() +| 12, lo.cover_inner.w, if (lo.compact) 28 else 44);
            return lo;
        }

        // Default `.book_cover` editorial layout (side-by-side in landscape, stacked in portrait).
        if (lo.landscape and body.w >= 480) {
            const left_w: u16 = @min((body.w * 42) / 100, (body.h * 3) / 4);
            const lr = body.splitLeft(left_w);
            lo.cover_frame = Rect.init(lr.left.x, lr.left.y, lr.left.w, lr.left.h);
            lo.cover_inner = lo.cover_frame.insetXY(14, 14);
            const txt = lr.rest.insetXY(24, 12);
            const t_h: u16 = @min(if (lo.compact) @as(u16, 60) else @as(u16, 150), txt.h / 2);
            lo.title_rect = Rect.init(txt.x, txt.y +| txt.h / 5, txt.w, t_h);
            lo.author_rect = Rect.init(txt.x, lo.title_rect.bottom() +| 14, txt.w, if (lo.compact) 30 else 48);
        } else {
            const title_block_h: u16 = @min(if (lo.compact) @as(u16, 68) else @as(u16, 146), body.h / 3);
            const cov_split = body.splitBottom(title_block_h);
            const avail = cov_split.rest;
            // Classic 2:3 editorial book aspect ratio centered in available space.
            const cov_h: u16 = avail.h -| (if (lo.compact) @as(u16, 8) else @as(u16, 16));
            const ideal_w: u16 = @intCast((@as(u32, cov_h) * 2) / 3);
            const cov_w: u16 = @min(ideal_w, avail.w -| (if (lo.compact) @as(u16, 16) else @as(u16, 48)));
            lo.cover_frame = Rect.init(
                avail.x +| (avail.w -| cov_w) / 2,
                avail.y +| (avail.h -| cov_h) / 2,
                cov_w,
                cov_h,
            );
            const inset_p: u16 = if (lo.compact) 8 else 16;
            lo.cover_inner = lo.cover_frame.insetXY(inset_p, inset_p);
            const tb = cov_split.bottom.insetXY(8, 4);
            const t_split = tb.splitTop((tb.h * 62) / 100);
            lo.title_rect = t_split.top;
            lo.author_rect = t_split.rest;
        }
        return lo;
    }
};

/// Renders the E-Ink sleep screen using the active global theme (`theme_mod.activeTheme()`).
pub fn render(surf: *Surface, model: *const SleepScreenModel) SleepScreenLayout {
    return renderWithTheme(surf, theme_mod.activeTheme(), model);
}

/// Renders the sleep screen onto any `fw_os.Canvas`-compatible target with zero-copy adapter.
pub fn renderToCanvas(canvas: anytype, model: *const SleepScreenModel) SleepScreenLayout {
    var surf = Surface.fromFwOsCanvas(canvas);
    const lo = render(&surf, model);
    surf.commitToFwOsCanvas(canvas);
    return lo;
}

/// Renders the sleep screen using explicit light theme tokens (`Theme.epaper_light`).
pub fn renderWithTheme(surf: *Surface, th: *const Theme, model: *const SleepScreenModel) SleepScreenLayout {
    const w = surf.width();
    const h = surf.height();
    const lo = SleepScreenLayout.compute(w, h, model.mode);
    if (w < 64 or h < 64) return lo;

    // 1. Clean paper/dark background + subtle outer editorial border rule.
    surf.fillRect(lo.bounds, th.bg);
    if (!lo.compact and w > 32 and h > 32) {
        prim.strokeRoundedRect(surf, lo.bounds.insetXY(14, 14), 8, th.border_width, th.border);
    }

    // 2. Top status header: subtle Sleep pill on left, Battery icon + % on right.
    drawHeaderStrip(surf, th, &lo, model);

    // 3. Mode-specific centerpiece.
    switch (model.mode) {
        .book_cover => drawBookCoverBody(surf, th, &lo, model),
        .minimal_card => drawMinimalCardBody(surf, th, &lo, model),
        .progress_focus => drawProgressFocusBody(surf, th, &lo, model),
        .custom_message => drawCustomMessageBody(surf, th, &lo, model),
    }

    // 4. Reading progress card (when enabled and not redundant with custom_message empty book).
    if (model.show_progress and (model.total_pages > 0 or model.progress_permille > 0 or model.chapter_title.len > 0)) {
        drawProgressCard(surf, th, &lo, model);
    }

    // 5. Optional audio playback strip, PIN lock badge, custom status line, and subtle bottom wake hint.
    if (model.pin_locked and !lo.status_rect.isEmpty()) {
        var pin_buf: [64]u8 = undefined;
        var pw = fmt.SliceWriter.init(&pin_buf);
        pw.writeSlice(if (model.pin_error) "WRONG PIN  " else "PIN LOCKED  ");
        var di: u8 = 0;
        while (di < 4) : (di += 1) {
            pw.writeSlice(if (di < model.pin_digits_entered) "* " else "_ ");
        }
        const badge_w: u16 = @min(@as(u16, 360), lo.status_rect.w);
        const badge = Rect.init(lo.status_rect.x +| (lo.status_rect.w -| badge_w) / 2, lo.status_rect.y, badge_w, lo.status_rect.h);
        prim.fillRoundedRect(surf, badge, @min(th.radius_pill, badge.h / 2), th.accent);
        font.drawTextAligned(surf, th.font(.caption), badge.insetXY(12, 0), pw.written(), .center, th.accent_fg, th.accent);
    } else if (model.audio_playing and !lo.status_rect.isEmpty()) {
        var aud_buf: [96]u8 = undefined;
        var aw = fmt.SliceWriter.init(&aud_buf);
        aw.writeSlice("Playing: ");
        aw.writeSlice(if (model.audio_title.len > 0) model.audio_title else "Audio");
        if (model.audio_artist.len > 0) {
            aw.writeSlice(" - ");
            aw.writeSlice(model.audio_artist);
        }
        var clip_buf: [96]u8 = undefined;
        const clipped = fmt.truncateEllipsis(&clip_buf, aw.written(), 56);
        const pill_w: u16 = @min(@as(u16, 560), lo.status_rect.w);
        const pill = Rect.init(lo.status_rect.x +| (lo.status_rect.w -| pill_w) / 2, lo.status_rect.y, pill_w, lo.status_rect.h);
        prim.fillRoundedRect(surf, pill, @min(th.radius_pill, pill.h / 2), th.surface);
        prim.strokeRoundedRect(surf, pill, @min(th.radius_pill, pill.h / 2), 1, th.border_strong);
        font.drawTextAligned(surf, th.font(.caption), pill.insetXY(14, 0), clipped, .center, th.ink, th.surface);
    } else if (model.status_line.len > 0 and model.mode != .custom_message and !lo.status_rect.isEmpty()) {
        var st_buf: [96]u8 = undefined;
        const clipped = fmt.truncateEllipsis(&st_buf, model.status_line, 64);
        font.drawTextAligned(surf, th.font(.body), lo.status_rect, clipped, .center, th.ink_soft, th.bg);
    }
    // Top-right bezel arrow callout pointing directly to physical SW300 Power button.
    if (!lo.compact and w >= 520 and h >= 640) {
        const badge_w: u16 = 128;
        const badge_h: u16 = 28;
        const bx: u16 = w -| (badge_w +| 16);
        const by: u16 = lo.header_bar.bottom() +| 10;
        if (by + badge_h < lo.footer_rect.y) {
            const badge = Rect.init(bx, by, badge_w, badge_h);
            prim.fillRoundedRect(surf, badge, 10, th.surface);
            prim.strokeRoundedRect(surf, badge, 10, 1, th.border_strong);
            font.drawTextAligned(surf, th.font(.caption), badge.insetXY(4, 2), "POWER ->", .center, th.ink, th.surface);
            // Pointer tick reaching the right bezel edge.
            const mid_y: u16 = by +| badge_h / 2;
            if (w >= 16) {
                surf.fillRect(Rect.init(w -| 14, mid_y -| 2, 12, 4), th.ink);
            }
        }
    }

    if (model.wake_hint.len > 0 and !lo.footer_rect.isEmpty()) {
        prim.drawRule(surf, lo.footer_rect.x, lo.footer_rect.y, lo.footer_rect.w, th.border, false);
        if (!lo.compact and lo.footer_rect.h >= 60 and lo.footer_rect.w >= 420) {
            // Compact right-edge physical button diagram beside wake hint.
            const dev_w: u16 = 34;
            const dev_h: u16 = 46;
            const dx: u16 = lo.footer_rect.x +| 8;
            const dy: u16 = lo.footer_rect.y +| 14;
            const dev_r = Rect.init(dx, dy, dev_w, dev_h);
            prim.fillRoundedRect(surf, dev_r, 4, th.surface);
            prim.strokeRoundedRect(surf, dev_r, 4, 2, th.border_strong);
            // 6 right-edge physical buttons (top button = Power highlighted solid).
            var bi: u16 = 0;
            while (bi < 6) : (bi += 1) {
                const by_tick: u16 = dy +| 5 +| bi * 6;
                const bh_tick: u16 = if (bi == 0) 5 else 3;
                const bw_tick: u16 = if (bi == 0) 6 else 4;
                const c = if (bi == 0) th.ink else th.muted;
                surf.fillRect(Rect.init(dev_r.right(), by_tick, bw_tick, bh_tick), c);
            }
            const text_x: u16 = dev_r.right() +| 18;
            const text_w: u16 = lo.footer_rect.right() -| text_x;
            const top_r = Rect.init(text_x, lo.footer_rect.y +| 10, text_w, 26);
            const bot_r = Rect.init(text_x, lo.footer_rect.y +| 38, text_w, 26);
            font.drawTextAligned(surf, th.font(.caption), top_r, model.wake_hint, .left, th.ink_soft, th.bg);
            font.drawTextAligned(
                surf,
                th.font(.caption),
                bot_r,
                "RIGHT EDGE (TOP->BOT): POWER | VOL+/- | PAGE < > | CAM",
                .left,
                th.muted,
                th.bg,
            );
        } else {
            const hint_r = Rect.init(lo.footer_rect.x, lo.footer_rect.y +| 6, lo.footer_rect.w, lo.footer_rect.h -| 6);
            font.drawTextAligned(surf, th.font(.caption), hint_r, model.wake_hint, .center, th.muted, th.bg);
        }
    }

    return lo;
}

fn drawHeaderStrip(surf: *Surface, th: *const Theme, lo: *const SleepScreenLayout, model: *const SleepScreenModel) void {
    // Sleep indicator pill with subtle crescent icon.
    if (lo.sleep_pill.w >= 48 and lo.sleep_pill.h >= 20) {
        const rad = @min(th.radius_pill, lo.sleep_pill.h / 2);
        prim.fillRoundedRect(surf, lo.sleep_pill, rad, th.surface);
        prim.strokeRoundedRect(surf, lo.sleep_pill, rad, 1, th.border);
        const icon_sz: u16 = @min(@as(u16, 16), lo.sleep_pill.h -| 6);
        const ix = lo.sleep_pill.x +| 10;
        const iy = lo.sleep_pill.y +| (lo.sleep_pill.h -| icon_sz) / 2;
        icons.drawIcon(surf, if (model.pin_locked) .lock else .moon, ix, iy, icon_sz, th.ink_soft, th.surface);
        const lbl = if (model.pin_locked) "LOCKED" else if (model.sleep_label.len > 0) model.sleep_label else "SLEEPING";
        const lbl_x = ix +| icon_sz +| 6;
        if (lbl_x < lo.sleep_pill.right()) {
            const lbl_r = Rect.init(lbl_x, lo.sleep_pill.y, lo.sleep_pill.right() -| lbl_x -| 6, lo.sleep_pill.h);
            font.drawTextAligned(surf, th.font(.caption), lbl_r, lbl, .left, th.ink_soft, th.surface);
        }
    }

    // Center wall-clock time & date when supplied by real RTC.
    if (model.clock_time.len > 0 and lo.battery_rect.x > lo.sleep_pill.right() + 24) {
        const cx0 = lo.sleep_pill.right() +| 8;
        const cw = lo.battery_rect.x -| (cx0 +| 8);
        var clk_buf: [48]u8 = undefined;
        var cw_w = fmt.SliceWriter.init(&clk_buf);
        cw_w.writeSlice(model.clock_time);
        if (model.clock_date.len > 0 and cw >= 180) {
            cw_w.writeDotSep();
            cw_w.writeSlice(model.clock_date);
        }
        font.drawTextAligned(surf, th.font(if (lo.compact) .caption else .body), Rect.init(cx0, lo.header_bar.y, cw, lo.header_bar.h), cw_w.written(), .center, th.ink, th.bg);
    }

    // Battery icon + percentage readout.
    if (model.show_battery and lo.battery_rect.w >= 48) {
        const pct: u8 = @min(model.battery_pct, 100);
        const bat_sz: u16 = if (lo.compact) 20 else 28;
        const bx = lo.battery_rect.right() -| bat_sz;
        const by = lo.battery_rect.y +| (lo.battery_rect.h -| bat_sz) / 2;
        icons.drawBatteryIcon(surf, bx, by, bat_sz, pct, model.battery_charging, th.ink, th.bg);

        var pct_buf: [16]u8 = undefined;
        const pct_str = fmt.fmtPercent(&pct_buf, pct);
        const txt_w = lo.battery_rect.w -| (bat_sz +| 6);
        if (txt_w >= 20) {
            const txt_r = Rect.init(lo.battery_rect.x, lo.battery_rect.y, txt_w, lo.battery_rect.h);
            font.drawTextAligned(surf, th.font(.caption), txt_r, pct_str, .right, th.muted, th.bg);
        }
    }

    // Thin double editorial rule under header bar.
    if (lo.header_bar.bottom() + 4 < lo.bounds.h) {
        prim.drawRule(surf, lo.header_bar.x, lo.header_bar.bottom() +| 2, lo.header_bar.w, th.border, !lo.compact);
    }
}

fn drawBookCoverBody(surf: *Surface, th: *const Theme, lo: *const SleepScreenLayout, model: *const SleepScreenModel) void {
    // Book cover card with subtle paper elevation.
    prim.drawCardElevated(surf, lo.cover_frame, th.radius_card, th.surface, th.border_strong, if (lo.compact) 1 else 2);

    if (model.cover) |cov| {
        if (cov.isValid() and !lo.cover_inner.isEmpty()) {
            const draw_w: u16 = @min(cov.width, lo.cover_inner.w);
            const draw_h: u16 = @min(cov.height, lo.cover_inner.h);
            const dst = Rect.init(
                lo.cover_inner.x +| (lo.cover_inner.w -| draw_w) / 2,
                lo.cover_inner.y +| (lo.cover_inner.h -| draw_h) / 2,
                draw_w,
                draw_h,
            );
            surf.blitGray8Dither(dst, cov.pixels_gray8, cov.stride);
            prim.strokeRoundedRect(surf, dst, 4, 1, th.border);
        } else {
            drawGeometricCoverPlaceholder(surf, th, lo.cover_inner, model);
        }
    } else {
        drawGeometricCoverPlaceholder(surf, th, lo.cover_inner, model);
    }

    // Title & Author below (portrait) or beside (landscape) cover art.
    const title = if (model.book_title.len > 0) model.book_title else "Ready to Read";
    const align_h: font.TextAlign = if (lo.landscape) .left else .center;
    if (!lo.title_rect.isEmpty()) {
        _ = font.drawTextWrapped(surf, th.font(.heading), lo.title_rect, title, align_h, th.ink, th.bg, 4);
    }
    if (model.book_author.len > 0 and !lo.author_rect.isEmpty()) {
        var auth_buf: [80]u8 = undefined;
        const auth = fmt.truncateEllipsis(&auth_buf, model.book_author, 48);
        font.drawTextAligned(surf, th.font(.book_body), lo.author_rect, auth, align_h, th.muted, th.bg);
    }
}

fn drawGeometricCoverPlaceholder(surf: *Surface, th: *const Theme, r: Rect, model: *const SleepScreenModel) void {
    if (r.w < 32 or r.h < 32) return;
    // Soft paper/dark backdrop with classic book-spine groove and geometric frame.
    if (th.no_dither) {
        surf.fillRect(r, th.surface_alt);
    } else {
        prim.fillRectDither(surf, r, th.surface_alt.toGray8());
    }
    prim.strokeRoundedRect(surf, r, 6, 2, th.border_strong);

    const spine_x: u16 = r.x +| @max(r.w / 14, 10);
    if (spine_x + 4 < r.right()) {
        surf.vline(spine_x, r.y +| 4, r.h -| 8, th.border);
        surf.vline(spine_x + 2, r.y +| 4, r.h -| 8, th.bg);
    }

    const plate = r.insetXY(@max(r.w / 8, 16), @max(r.h / 9, 18));
    if (plate.w >= 24 and plate.h >= 24) {
        prim.fillRoundedRect(surf, plate, 6, th.bg);
        prim.strokeRoundedRect(surf, plate, 6, 1, th.border_strong);
        if (plate.w >= 40 and plate.h >= 40) {
            prim.strokeRoundedRect(surf, plate.insetXY(6, 6), 4, 1, th.border);
        }

        // Upper geometric motif: book icon + decorative horizontal double rule.
        const icon_sz: u16 = @min(@as(u16, 44), @min(plate.w / 3, plate.h / 4));
        if (icon_sz >= 16) {
            const ix = plate.x +| (plate.w -| icon_sz) / 2;
            const iy = plate.y +| plate.h / 5;
            icons.drawIcon(surf, .book, ix, iy, icon_sz, th.ink, th.bg);
            const rule_y = iy +| icon_sz +| 14;
            if (rule_y + 6 < plate.bottom()) {
                const rule_w = plate.w / 2;
                prim.drawRule(surf, plate.x +| (plate.w -| rule_w) / 2, rule_y, rule_w, th.border_strong, true);
            }
            // Centered title snippet inside the geometric cover plate.
            const label = if (model.book_title.len > 0) model.book_title else "E-READER";
            const txt_y = rule_y +| 16;
            if (txt_y + 20 < plate.bottom()) {
                const txt_r = Rect.init(plate.x +| 10, txt_y, plate.w -| 20, plate.bottom() -| txt_y -| 10);
                _ = font.drawTextWrapped(surf, th.font(.body), txt_r, label, .center, th.ink, th.bg, 4);
            }
        }
    }
}

fn drawMinimalCardBody(surf: *Surface, th: *const Theme, lo: *const SleepScreenLayout, model: *const SleepScreenModel) void {
    prim.drawCard(surf, lo.cover_frame, th.radius_card, th.surface, th.border_strong, 2, false);
    if (lo.cover_inner.w >= 32 and lo.cover_inner.h >= 32) {
        prim.strokeRoundedRect(surf, lo.cover_inner, 8, 1, th.border);
    }
    const title = if (model.book_title.len > 0) model.book_title else if (model.clock_time.len > 0) model.clock_time else "Sleep Mode";
    if (!lo.title_rect.isEmpty()) {
        _ = font.drawTextWrapped(surf, th.font(.heading), lo.title_rect, title, .center, th.ink, th.surface, 6);
    }
    const rule_y = lo.title_rect.bottom() +| 4;
    if (rule_y + 4 < lo.cover_inner.bottom()) {
        const rw = lo.cover_inner.w / 3;
        prim.drawRule(surf, lo.cover_inner.x +| (lo.cover_inner.w -| rw) / 2, rule_y, rw, th.border_strong, true);
    }
    const sub = if (model.book_author.len > 0) model.book_author else model.clock_date;
    if (sub.len > 0 and !lo.author_rect.isEmpty()) {
        font.drawTextAligned(surf, th.font(.book_body), lo.author_rect, sub, .center, th.muted, th.surface);
    }
}

fn drawProgressFocusBody(surf: *Surface, th: *const Theme, lo: *const SleepScreenLayout, model: *const SleepScreenModel) void {
    prim.drawCardElevated(surf, lo.cover_frame, th.radius_card, th.surface, th.border_strong, 2);
    const pm = model.effectiveProgressPermille();
    const pct = model.effectiveProgressPct();

    // Circular editorial progress gauge centered in upper half of card.
    const gauge_r: i32 = @intCast(@min(lo.cover_inner.w, lo.cover_inner.h) / 5);
    if (gauge_r >= 20) {
        const cx: i32 = @as(i32, lo.cover_inner.x) + @as(i32, lo.cover_inner.w / 2);
        const cy: i32 = @as(i32, lo.cover_inner.y) + gauge_r + 24;
        prim.drawArcGauge(surf, cx, cy, gauge_r, @max(@divTrunc(gauge_r, 7), 4), -90, 360, pm, th.ink, th.track, th.surface);

        var pct_buf: [16]u8 = undefined;
        const pct_str = fmt.fmtPercent(&pct_buf, pct);
        const pct_r = Rect.init(
            @intCast(@max(cx - gauge_r, 0)),
            @intCast(@max(cy - 18, 0)),
            @intCast(gauge_r * 2),
            36,
        );
        font.drawTextAligned(surf, th.font(.heading), pct_r, pct_str, .center, th.ink, th.surface);

        const title_y: u16 = @intCast(@min(@as(u32, @intCast(cy + gauge_r + 20)), lo.cover_inner.bottom()));
        if (title_y + 28 < lo.cover_inner.bottom()) {
            const title = if (model.book_title.len > 0) model.book_title else "Current Reading";
            const tr = Rect.init(lo.cover_inner.x, title_y, lo.cover_inner.w, 44);
            font.drawTextAligned(surf, th.font(.body), tr, title, .center, th.ink, th.surface);
            if (model.book_author.len > 0 and title_y + 52 < lo.cover_inner.bottom()) {
                const ar = Rect.init(lo.cover_inner.x, title_y + 46, lo.cover_inner.w, 30);
                font.drawTextAligned(surf, th.font(.caption), ar, model.book_author, .center, th.muted, th.surface);
            }
        }
    }
}

fn drawCustomMessageBody(surf: *Surface, th: *const Theme, lo: *const SleepScreenLayout, model: *const SleepScreenModel) void {
    prim.drawCard(surf, lo.cover_frame, th.radius_card, th.bg, th.border_strong, 2, false);
    if (lo.cover_inner.w >= 28 and lo.cover_inner.h >= 28) {
        if (th.no_dither) {
            surf.fillRect(lo.cover_inner, th.surface);
        } else {
            prim.fillRectDither(surf, lo.cover_inner, th.surface.toGray8());
        }
        prim.strokeRoundedRect(surf, lo.cover_inner, 6, 1, th.border);
        const msg = if (model.status_line.len > 0) model.status_line else if (model.book_title.len > 0) model.book_title else "Quietly resting.";
        const msg_r = lo.cover_inner.insetXY(18, 24);
        _ = font.drawTextWrapped(surf, th.font(.heading), msg_r, msg, .center, th.ink, th.surface, 8);
    }
}

fn drawProgressCard(surf: *Surface, th: *const Theme, lo: *const SleepScreenLayout, model: *const SleepScreenModel) void {
    if (lo.progress_card.w < 48 or lo.progress_card.h < 28) return;
    prim.drawCard(surf, lo.progress_card, th.radius_card, th.surface, th.border, 1, false);

    const pm = model.effectiveProgressPermille();
    const pct = model.effectiveProgressPct();

    // Left metadata: chapter title or "Reading Progress".
    var left_buf: [64]u8 = undefined;
    const left_raw = if (model.chapter_title.len > 0) model.chapter_title else "Reading Progress";
    const left_txt = fmt.truncateEllipsis(&left_buf, left_raw, 36);

    // Right metadata: "64%  Page 192/300" (zero std.fmt).
    var right_buf: [48]u8 = undefined;
    var w = fmt.SliceWriter.init(&right_buf);
    w.writeUint(pct);
    w.writeByte('%');
    if (model.total_pages > 0) {
        w.writeSlice("  p.");
        w.writeUint(model.current_page);
        w.writeByte('/');
        w.writeUint(model.total_pages);
    }

    if (!lo.progress_meta.isEmpty()) {
        font.drawTextAligned(surf, th.font(.caption), lo.progress_meta, left_txt, .left, th.ink, th.surface);
        font.drawTextAligned(surf, th.font(.caption), lo.progress_meta, w.written(), .right, th.muted, th.surface);
    }

    if (!lo.progress_bar.isEmpty()) {
        prim.drawProgressBar(surf, lo.progress_bar, pm, th.ink, th.track, th.border_strong, false);
    }
}

test "SleepScreenModel derives progress cleanly from pages or explicit permille" {
    const from_pages = SleepScreenModel{ .current_page = 150, .total_pages = 300 };
    try std.testing.expectEqual(@as(u16, 500), from_pages.effectiveProgressPermille());
    try std.testing.expectEqual(@as(u8, 50), from_pages.effectiveProgressPct());

    const explicit = SleepScreenModel{ .current_page = 10, .total_pages = 300, .progress_permille = 825 };
    try std.testing.expectEqual(@as(u16, 825), explicit.effectiveProgressPermille());
    try std.testing.expectEqual(@as(u8, 83), explicit.effectiveProgressPct());

    const clamped = SleepScreenModel{ .current_page = 999, .total_pages = 100 };
    try std.testing.expectEqual(@as(u16, 1000), clamped.effectiveProgressPermille());
    try std.testing.expectEqual(@as(u8, 100), clamped.effectiveProgressPct());
}

test "sleep_screen renders all 4 modes cleanly onto gray4 and gray8 surfaces with zero OOB writes" {
    var fb_gray4: [320 * 240 / 2]u8 = @splat(0);
    var fb_gray8: [400 * 300]u8 = @splat(0);

    var cover_art: [64 * 96]u8 = undefined;
    for (0..cover_art.len) |i| {
        cover_art[i] = @intCast((i * 7) & 0xFF);
    }

    const modes = [_]SleepMode{ .book_cover, .minimal_card, .progress_focus, .custom_message };
    for (modes) |mode| {
        const model = SleepScreenModel{
            .mode = mode,
            .book_title = "Frankenstein",
            .book_author = "Mary Shelley",
            .chapter_title = "Chapter 12",
            .current_page = 128,
            .total_pages = 256,
            .battery_pct = 74,
            .battery_charging = (mode == .progress_focus),
            .status_line = "Return to owner if found",
            .cover = if (mode == .book_cover) CoverBitmap{
                .pixels_gray8 = &cover_art,
                .width = 64,
                .height = 96,
                .stride = 64,
            } else null,
        };

        var s4 = Surface.init(320, 240, &fb_gray4, .gray4);
        const lo4 = render(&s4, &model);
        try std.testing.expectEqual(@as(u32, 0), s4.oob_writes);
        try std.testing.expect(s4.has_dirty);
        try std.testing.expect(!lo4.cover_frame.isEmpty());

        var s8 = Surface.init(400, 300, &fb_gray8, .gray8);
        _ = render(&s8, &model);
        try std.testing.expectEqual(@as(u32, 0), s8.oob_writes);
        try std.testing.expect(s8.has_dirty);
    }
}

test "sleep_screen headless portrait 1072x1448, landscape 1448x1072, placeholder cover, and Canvas adapter" {
    const model = SleepScreenModel{
        .mode = .book_cover,
        .book_title = "The Great Gatsby",
        .book_author = "F. Scott Fitzgerald",
        .chapter_title = "Chapter IV",
        .current_page = 64,
        .total_pages = 180,
        .battery_pct = 88,
        .cover = null, // exercises geometric placeholder art
    };

    var portrait = Surface.headless(1072, 1448, .gray4);
    const plo = render(&portrait, &model);
    try std.testing.expect(!plo.landscape);
    try std.testing.expect(!plo.compact);
    try std.testing.expectEqual(@as(u32, 0), portrait.oob_writes);
    try std.testing.expect(portrait.has_dirty);

    var landscape = Surface.headless(1448, 1072, .gray4);
    const llo = render(&landscape, &model);
    try std.testing.expect(llo.landscape);
    try std.testing.expectEqual(@as(u32, 0), landscape.oob_writes);

    // Mock fw_os.Canvas adapter check.
    const MockCanvas = struct {
        dirty_calls: u32 = 0,
        pub fn width(_: *const @This()) u16 {
            return 1072;
        }
        pub fn height(_: *const @This()) u16 {
            return 1448;
        }
        pub fn markDirty(self: *@This(), _: anytype) void {
            self.dirty_calls += 1;
        }
    };
    var mock: MockCanvas = .{};
    _ = renderToCanvas(&mock, &model);
    try std.testing.expectEqual(@as(u32, 1), mock.dirty_calls);
}

test "RA8FW-2572 & RA8FW-2533: sleep screen renders wall-clock, audio strip, PIN lock, and dark theme" {
    var fb: [540 * 720 / 2]u8 = @splat(0);
    var surf = Surface.init(540, 720, &fb, .gray4);
    const model = SleepScreenModel{
        .mode = .minimal_card,
        .clock_time = "14:32",
        .clock_date = "Thu, Jan 1",
        .audio_playing = true,
        .audio_title = "Kind of Blue",
        .audio_artist = "Miles Davis",
        .pin_locked = true,
        .pin_digits_entered = 2,
        .battery_pct = 62,
    };
    _ = renderWithTheme(&surf, &Theme.epaper_dark, &model);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
    try std.testing.expectEqual(@as(u4, 0), surf.getPixel(4, 4).toGray4());
}
