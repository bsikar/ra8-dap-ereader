//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap image and PDF/DjVu legibility enhancement pipeline for 4-bit E-Ink:
//! - Configurable gamma, contrast, white-point clip, black-point crush, and presets
//!   (`Original`, `Manga Crisp`, `Newsprint Clean`, `Faint Blueprint`) compiled to a
//!   256-byte `luma_lut`
//! - Zero-scratch separable 3x3 min-filter morphological ink emboldening (`embolden_px`)
//! - Rounded nearest, Bayer 4x4, and Floyd-Steinberg dithering (using caller-owned
//!   `[2 * 1448]i16` error buffer) packing 2 pixels/byte directly into `gray4`
//!   surfaces with a single coalesced `markDirtyLocal`.

const std = @import("std");
const ui_gfx = @import("ui_gfx");
const fw_pdf = @import("fw_pdf");

pub const max_dither_width: usize = 1448;
pub const fs_error_buf_len: usize = 2 * max_dither_width;
pub const max_gutter_crop_pct: u8 = 20;

pub const min_gamma_x100: u16 = 40;
pub const max_gamma_x100: u16 = 220;
pub const min_contrast_pct: u16 = 50;
pub const max_contrast_pct: u16 = 200;
pub const min_white_clip: u8 = 160;
pub const max_black_crush: u8 = 95;
pub const max_embolden_px: u8 = 2;

pub const ImageEnhancePreset = enum(u8) {
    original = 0,
    manga_crisp = 1,
    newsprint_clean = 2,
    faint_blueprint = 3,

    pub fn label(self: ImageEnhancePreset) []const u8 {
        return switch (self) {
            .original => "Original",
            .manga_crisp => "Manga Crisp",
            .newsprint_clean => "Newsprint Clean",
            .faint_blueprint => "Faint Blueprint",
        };
    }

    pub fn next(self: ImageEnhancePreset) ImageEnhancePreset {
        return switch (self) {
            .original => .manga_crisp,
            .manga_crisp => .newsprint_clean,
            .newsprint_clean => .faint_blueprint,
            .faint_blueprint => .original,
        };
    }
};

pub const ImageDitherMode = enum(u8) {
    nearest = 0,
    floyd_steinberg = 1,
    bayer4x4 = 2,

    pub fn label(self: ImageDitherMode) []const u8 {
        return switch (self) {
            .nearest => "Nearest",
            .floyd_steinberg => "Floyd-Steinberg",
            .bayer4x4 => "Bayer 4x4",
        };
    }

    pub fn next(self: ImageDitherMode) ImageDitherMode {
        return switch (self) {
            .nearest => .floyd_steinberg,
            .floyd_steinberg => .bayer4x4,
            .bayer4x4 => .nearest,
        };
    }
};

/// Fixed-layout image/PDF enhancement controls.
/// Gamma convention: `out = pow(t, gamma_x100 / 100.0)` where `0 = black`, `1 = white`.
/// Values > 100 darken midtones/faint ink; values < 100 open dark shadows; 100 is identity.
pub const ImageEnhanceSettings = struct {
    preset: ImageEnhancePreset = .original,
    gamma_x100: u16 = 100,
    contrast_pct: u16 = 100,
    white_clip: u8 = 255,
    black_crush: u8 = 0,
    embolden_px: u8 = 0,
    dither_mode: ImageDitherMode = .floyd_steinberg,
    gutter_crop_pct: u8 = 0,

    pub fn defaults() ImageEnhanceSettings {
        return .{};
    }

    pub fn fromPreset(preset: ImageEnhancePreset) ImageEnhanceSettings {
        return switch (preset) {
            .original => .{
                .preset = .original,
                .gamma_x100 = 100,
                .contrast_pct = 100,
                .white_clip = 255,
                .black_crush = 0,
                .embolden_px = 0,
                .dither_mode = .floyd_steinberg,
            },
            .manga_crisp => .{
                .preset = .manga_crisp,
                .gamma_x100 = 115,
                .contrast_pct = 122,
                .white_clip = 242,
                .black_crush = 18,
                .embolden_px = 0,
                .dither_mode = .floyd_steinberg,
            },
            .newsprint_clean => .{
                .preset = .newsprint_clean,
                .gamma_x100 = 125,
                .contrast_pct = 132,
                .white_clip = 216,
                .black_crush = 28,
                .embolden_px = 0,
                .dither_mode = .floyd_steinberg,
            },
            .faint_blueprint => .{
                .preset = .faint_blueprint,
                .gamma_x100 = 150,
                .contrast_pct = 140,
                .white_clip = 236,
                .black_crush = 12,
                .embolden_px = 1,
                .dither_mode = .nearest,
            },
        };
    }

    pub fn applyPreset(self: *ImageEnhanceSettings, preset: ImageEnhancePreset) void {
        const gcrop = self.gutter_crop_pct;
        self.* = fromPreset(preset);
        self.gutter_crop_pct = @min(gcrop, max_gutter_crop_pct);
    }

    pub fn normalize(self: *ImageEnhanceSettings) void {
        self.gamma_x100 = std.math.clamp(self.gamma_x100, min_gamma_x100, max_gamma_x100);
        self.contrast_pct = std.math.clamp(self.contrast_pct, min_contrast_pct, max_contrast_pct);
        self.black_crush = @min(self.black_crush, max_black_crush);
        self.white_clip = std.math.clamp(self.white_clip, min_white_clip, 255);
        if (self.white_clip <= self.black_crush + 16) {
            self.white_clip = self.black_crush + 16;
        }
        self.embolden_px = @min(self.embolden_px, max_embolden_px);
        self.gutter_crop_pct = @min(self.gutter_crop_pct, max_gutter_crop_pct);
    }

    pub fn isLutIdentity(self: ImageEnhanceSettings) bool {
        return self.gamma_x100 == 100 and self.contrast_pct == 100 and
            self.white_clip == 255 and self.black_crush == 0;
    }

    pub fn isIdentity(self: ImageEnhanceSettings) bool {
        return self.isLutIdentity() and self.embolden_px == 0;
    }

    /// Builds a 256-byte monotonic tone curve LUT from levels, gamma, and contrast.
    pub noinline fn buildLumaLut(self: ImageEnhanceSettings) [256]u8 {
        var lut: [256]u8 = undefined;
        if (self.isLutIdentity()) {
            for (0..256) |i| lut[i] = @intCast(i);
            return lut;
        }
        var s = self;
        s.normalize();
        const bc: f32 = @floatFromInt(s.black_crush);
        const span: f32 = @floatFromInt(@as(u16, s.white_clip) - @as(u16, s.black_crush));
        const gamma: f32 = @as(f32, @floatFromInt(s.gamma_x100)) / 100.0;
        const contrast: f32 = @as(f32, @floatFromInt(s.contrast_pct)) / 100.0;

        for (0..256) |i| {
            const v: f32 = @floatFromInt(i);
            var t: f32 = if (v <= bc) 0.0 else if (v >= @as(f32, @floatFromInt(s.white_clip))) 1.0 else (v - bc) / span;
            if (t > 0.0 and t < 1.0 and s.gamma_x100 != 100) {
                t = std.math.pow(f32, t, gamma);
            }
            if (s.contrast_pct != 100) {
                t = std.math.clamp((t - 0.5) * contrast + 0.5, 0.0, 1.0);
            }
            lut[i] = @intFromFloat(@round(t * 255.0));
        }
        return lut;
    }

    /// Computes a stable 64-bit cache tag incorporating all visual settings.
    pub fn cacheHash(self: ImageEnhanceSettings) u64 {
        var h: u64 = 0x454E_4831;
        h ^= @as(u64, self.gamma_x100) *% 0x9E37_79B9_7F4A_7C15;
        h = std.math.rotl(u64, h, 13) ^ (@as(u64, self.contrast_pct) << 16);
        h ^= (@as(u64, self.white_clip) << 32) | (@as(u64, self.black_crush) << 40);
        h ^= (@as(u64, self.embolden_px) << 48) | (@as(u64, @backingInt(self.dither_mode)) << 52);
        h ^= @as(u64, self.gutter_crop_pct) << 56;
        return h;
    }
};

/// Exact rounded 8-bit -> 4-bit quantization table matching `ui_gfx.Color.toGray4()`.
pub const nearest_gray4_lut: [256]u4 = blk: {
    var t: [256]u4 = undefined;
    for (0..256) |i| {
        t[i] = @intCast((@as(u16, @intCast(i)) * 15 + 127) / 255);
    }
    break :blk t;
};

pub inline fn quantizeNearestGray4(luma: u8) u4 {
    return nearest_gray4_lut[luma];
}

/// Applies `lut` in-place across a grayscale slice.
pub noinline fn applyLutInPlace(pixels: []u8, lut: *const [256]u8) void {
    for (pixels) |*p| p.* = lut[p.*];
}

/// Zero-scratch separable 3x3 minimum filter (morphological ink dilation) in-place.
/// Each pass dilates dark strokes by 1 px in all 8 directions with 0 bytes of scratch.
pub noinline fn emboldenMinFilter3x3InPlace(pixels: []u8, width: usize, height: usize, passes: u8) void {
    if (passes == 0 or width == 0 or height == 0 or pixels.len < width * height) return;
    const count = @min(passes, max_embolden_px);
    for (0..count) |_| {
        // Horizontal 3-tap min pass in-place.
        for (0..height) |y| {
            const row = pixels[y * width .. (y + 1) * width];
            var prev: u8 = row[0];
            for (0..width) |x| {
                const cur = row[x];
                const nxt = if (x + 1 < width) row[x + 1] else cur;
                row[x] = @min(@min(prev, cur), nxt);
                prev = cur;
            }
        }
        // Vertical 3-tap min pass in-place.
        for (0..width) |x| {
            var prev: u8 = pixels[x];
            for (0..height) |y| {
                const idx = y * width + x;
                const cur = pixels[idx];
                const nxt = if (y + 1 < height) pixels[idx + width] else cur;
                pixels[idx] = @min(@min(prev, cur), nxt);
                prev = cur;
            }
        }
    }
}

/// Applies `settings` (LUT + optional 3x3 min-filter embolden) in-place to a `gray8` rectangle.
pub noinline fn enhanceGray8InPlace(pixels: []u8, width: usize, height: usize, settings: ImageEnhanceSettings) void {
    if (settings.isIdentity() or width == 0 or height == 0 or pixels.len < width * height) return;
    if (!settings.isLutIdentity()) {
        const lut = settings.buildLumaLut();
        applyLutInPlace(pixels[0 .. width * height], &lut);
    }
    if (settings.embolden_px > 0) {
        emboldenMinFilter3x3InPlace(pixels, width, height, settings.embolden_px);
    }
}

/// Applies a 4-bit remapped LUT directly to packed `gray4` pixels inside `rect` as a
/// zero-RAM fallback when full `gray8` staging is unavailable.
pub noinline fn applyLutToGray4SurfaceRect(surf: *ui_gfx.Surface, rect: ui_gfx.Rect, settings: ImageEnhanceSettings) void {
    if (settings.isLutIdentity()) return;
    const cl = rect.clamp(surf.width(), surf.height());
    if (cl.isEmpty()) return;
    const lut = settings.buildLumaLut();
    var g4_map: [16]u8 = undefined;
    for (0..16) |i| {
        const mapped = lut[i * 17];
        g4_map[i] = quantizeNearestGray4(mapped);
    }
    if (surf.format == .gray4 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + cl.x;
        const gy0: usize = @as(usize, surf.clip.y) + cl.y;
        const max_w: usize = if (gx0 < surf.fb_w) @min(@as(usize, cl.w), surf.fb_w - gx0) else 0;
        const max_h: usize = if (gy0 < surf.fb_h) @min(@as(usize, cl.h), surf.fb_h - gy0) else 0;
        for (0..max_h) |dy| {
            const row = fb[(gy0 + dy) * surf.stride_bytes ..];
            for (0..max_w) |dx| {
                const gx = gx0 + dx;
                const bi = gx >> 1;
                const b = row[bi];
                if ((gx & 1) == 0) {
                    row[bi] = (b & 0x0F) | (g4_map[b >> 4] << 4);
                } else {
                    row[bi] = (b & 0xF0) | g4_map[b & 0x0F];
                }
            }
        }
        surf.markDirtyLocal(cl);
    } else if (surf.format == .gray8 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + cl.x;
        const gy0: usize = @as(usize, surf.clip.y) + cl.y;
        const max_w: usize = if (gx0 < surf.fb_w) @min(@as(usize, cl.w), surf.fb_w - gx0) else 0;
        const max_h: usize = if (gy0 < surf.fb_h) @min(@as(usize, cl.h), surf.fb_h - gy0) else 0;
        for (0..max_h) |dy| {
            const row = fb[(gy0 + dy) * surf.stride_bytes + gx0 ..][0..max_w];
            applyLutInPlace(row, &lut);
        }
        surf.markDirtyLocal(cl);
    }
}

inline fn addErrClamp(cell: *i16, delta: i32) void {
    cell.* = @intCast(std.math.clamp(@as(i32, cell.*) + delta, -512, 512));
}

/// Persistent Floyd-Steinberg error-diffusion state across multi-band renders (e.g. PDF bands).
pub const FsDitherState = struct {
    cur: []i16 = &.{},
    nxt: []i16 = &.{},
    active: bool = false,

    pub fn init(buf: ?[]i16, width: usize) FsDitherState {
        const b = buf orelse return .{};
        if (width == 0 or b.len < width * 2) return .{};
        const cur = b[0..width];
        const nxt = b[width .. width * 2];
        @memset(cur, 0);
        @memset(nxt, 0);
        return .{ .cur = cur, .nxt = nxt, .active = true };
    }
};

noinline fn blitRowGray4Packed(
    src_row: []const u8,
    dst_row: []u8,
    gx0: usize,
    local_x0: u16,
    local_y: u16,
    lut: ?*const [256]u8,
    dither: ImageDitherMode,
    fs: ?*FsDitherState,
) void {
    const w = src_row.len;
    if (w == 0) return;

    if (dither == .floyd_steinberg) {
        if (fs) |st| {
            if (st.active and st.cur.len >= w) {
                @memset(st.nxt[0..w], 0);
                var lx: usize = 0;
                if ((gx0 & 1) == 1) {
                    const q0 = fsStepPixel(src_row[0], lut, st, 0, w);
                    dst_row[gx0 >> 1] = (dst_row[gx0 >> 1] & 0xF0) | q0;
                    lx = 1;
                }
                var bi: usize = (gx0 + lx) >> 1;
                while (lx + 1 < w) : (lx += 2) {
                    const q0 = fsStepPixel(src_row[lx], lut, st, lx, w);
                    const q1 = fsStepPixel(src_row[lx + 1], lut, st, lx + 1, w);
                    dst_row[bi] = (q0 << 4) | q1;
                    bi += 1;
                }
                if (lx < w) {
                    const q0 = fsStepPixel(src_row[lx], lut, st, lx, w);
                    dst_row[bi] = (dst_row[bi] & 0x0F) | (q0 << 4);
                }
                std.mem.swap([]i16, &st.cur, &st.nxt);
                return;
            }
        }
    }

    const use_bayer = (dither == .bayer4x4);
    var lx: usize = 0;
    if ((gx0 & 1) == 1) {
        const l0 = if (lut) |t| t[src_row[0]] else src_row[0];
        const q0: u8 = if (use_bayer) ui_gfx.bayerGray4(local_x0, local_y, l0) else nearest_gray4_lut[l0];
        dst_row[gx0 >> 1] = (dst_row[gx0 >> 1] & 0xF0) | q0;
        lx = 1;
    }
    var bi: usize = (gx0 + lx) >> 1;
    if (use_bayer) {
        while (lx + 1 < w) : (lx += 2) {
            const l0 = if (lut) |t| t[src_row[lx]] else src_row[lx];
            const l1 = if (lut) |t| t[src_row[lx + 1]] else src_row[lx + 1];
            const px0: u16 = local_x0 +| @as(u16, @intCast(lx));
            const q0: u8 = ui_gfx.bayerGray4(px0, local_y, l0);
            const q1: u8 = ui_gfx.bayerGray4(px0 +| 1, local_y, l1);
            dst_row[bi] = (q0 << 4) | q1;
            bi += 1;
        }
        if (lx < w) {
            const l0 = if (lut) |t| t[src_row[lx]] else src_row[lx];
            const q0: u8 = ui_gfx.bayerGray4(local_x0 +| @as(u16, @intCast(lx)), local_y, l0);
            dst_row[bi] = (dst_row[bi] & 0x0F) | (q0 << 4);
        }
    } else {
        while (lx + 1 < w) : (lx += 2) {
            const l0 = if (lut) |t| t[src_row[lx]] else src_row[lx];
            const l1 = if (lut) |t| t[src_row[lx + 1]] else src_row[lx + 1];
            dst_row[bi] = (@as(u8, nearest_gray4_lut[l0]) << 4) | @as(u8, nearest_gray4_lut[l1]);
            bi += 1;
        }
        if (lx < w) {
            const l0 = if (lut) |t| t[src_row[lx]] else src_row[lx];
            dst_row[bi] = (dst_row[bi] & 0x0F) | (@as(u8, nearest_gray4_lut[l0]) << 4);
        }
    }
}

inline fn fsStepPixel(raw: u8, lut: ?*const [256]u8, st: *FsDitherState, dx: usize, w: usize) u8 {
    const luma = if (lut) |t| t[raw] else raw;
    const val: i32 = std.math.clamp(@as(i32, luma) + st.cur[dx], 0, 255);
    const q4: u8 = nearest_gray4_lut[@intCast(val)];
    const diff: i32 = val - @as(i32, q4) * 17;
    const e3 = @divTrunc(diff * 3, 16);
    const e5 = @divTrunc(diff * 5, 16);
    const e1 = @divTrunc(diff, 16);
    const e7 = diff - e3 - e5 - e1;
    if (dx + 1 < w) addErrClamp(&st.cur[dx + 1], e7);
    if (dx > 0) addErrClamp(&st.nxt[dx - 1], e3);
    addErrClamp(&st.nxt[dx], e5);
    if (dx + 1 < w) addErrClamp(&st.nxt[dx + 1], e1);
    return q4;
}

/// Blits an 8-bit grayscale buffer (`src_stride` bytes/row) directly into `dst_rect` on `surf`,
/// applying `settings` (LUT + optional embolden if `mutable_src` was pre-emboldened) and packing
/// 2 pixels/byte into `gray4` with a single coalesced `markDirtyLocal`.
pub noinline fn blitGray8RectToSurface(
    src_pixels: []const u8,
    src_stride: usize,
    src_x0: usize,
    src_y0: usize,
    w_in: usize,
    h_in: usize,
    surf: *ui_gfx.Surface,
    dst_x: u16,
    dst_y: u16,
    settings: ImageEnhanceSettings,
    dither_override: ?ImageDitherMode,
    fs_state: ?*FsDitherState,
) void {
    if (w_in == 0 or h_in == 0 or dst_x >= surf.clip.w or dst_y >= surf.clip.h) return;
    const max_w: usize = @min(w_in, @as(usize, surf.clip.w) - dst_x);
    const max_h: usize = @min(h_in, @as(usize, surf.clip.h) - dst_y);
    if (max_w == 0 or max_h == 0) return;

    const lut_val = if (!settings.isLutIdentity()) settings.buildLumaLut() else undefined;
    const lut_ptr: ?*const [256]u8 = if (!settings.isLutIdentity()) &lut_val else null;
    const dither = dither_override orelse settings.dither_mode;

    if (surf.format == .gray4 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + dst_x;
        const gy0: usize = @as(usize, surf.clip.y) + dst_y;
        const cw: usize = if (gx0 < surf.fb_w) @min(max_w, surf.fb_w - gx0) else 0;
        const ch: usize = if (gy0 < surf.fb_h) @min(max_h, surf.fb_h - gy0) else 0;
        if (cw == 0 or ch == 0) return;

        for (0..ch) |dy| {
            const s_off = (src_y0 + dy) * src_stride + src_x0;
            if (s_off + cw > src_pixels.len) break;
            const d_off = (gy0 + dy) * surf.stride_bytes;
            if (d_off + ((gx0 + cw + 1) >> 1) > fb.len) break;
            blitRowGray4Packed(
                src_pixels[s_off .. s_off + cw],
                fb[d_off..],
                gx0,
                dst_x,
                dst_y +| @as(u16, @intCast(dy)),
                lut_ptr,
                dither,
                fs_state,
            );
        }
        surf.markDirtyLocal(.{ .x = dst_x, .y = dst_y, .w = @intCast(cw), .h = @intCast(ch) });
        return;
    }

    if (surf.format == .gray8 and surf.pixels != null) {
        const fb = surf.pixels.?;
        const gx0: usize = @as(usize, surf.clip.x) + dst_x;
        const gy0: usize = @as(usize, surf.clip.y) + dst_y;
        const cw: usize = if (gx0 < surf.fb_w) @min(max_w, surf.fb_w - gx0) else 0;
        const ch: usize = if (gy0 < surf.fb_h) @min(max_h, surf.fb_h - gy0) else 0;
        if (cw == 0 or ch == 0) return;

        for (0..ch) |dy| {
            const s_off = (src_y0 + dy) * src_stride + src_x0;
            if (s_off + cw > src_pixels.len) break;
            const d_off = (gy0 + dy) * surf.stride_bytes + gx0;
            if (d_off + cw > fb.len) break;
            const srow = src_pixels[s_off .. s_off + cw];
            const drow = fb[d_off .. d_off + cw];
            if (lut_ptr) |t| {
                for (srow, 0..) |p, idx| drow[idx] = t[p];
            } else {
                @memcpy(drow, srow);
            }
        }
        surf.markDirtyLocal(.{ .x = dst_x, .y = dst_y, .w = @intCast(cw), .h = @intCast(ch) });
        return;
    }

    // Headless surface (`pixels == null`): track single coalesced dirty rect.
    surf.markDirtyLocal(.{ .x = dst_x, .y = dst_y, .w = @intCast(max_w), .h = @intCast(max_h) });
}

/// Fast packed-gray4 PDF/DjVu band blitter applying `settings` (LUT + optional 3x3 min-filter
/// embolden + rounded nearest / Bayer / Floyd-Steinberg dither) with a single `markDirtyLocal`.
pub noinline fn blitBandToSurfaceEnhanced(
    canvas: *fw_pdf.BandCanvas,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
    settings: ImageEnhanceSettings,
    fs_state: ?*FsDitherState,
) void {
    const band_h: usize = @min(@as(usize, canvas.band_height), @as(usize, canvas.page_height -| canvas.band_y));
    const band_w: usize = canvas.width;
    if (band_w == 0 or band_h == 0) return;
    const dst_y_u32 = @as(u32, rect.y) + canvas.band_y;
    if (dst_y_u32 >= surf.clip.h or rect.x >= surf.clip.w) return;

    if (settings.embolden_px > 0) {
        emboldenMinFilter3x3InPlace(canvas.pixels, band_w, band_h, settings.embolden_px);
    }
    const max_w: usize = @min(band_w, @as(usize, rect.w));
    const max_h: usize = @min(band_h, @as(usize, rect.h -| @as(u16, @intCast(@min(canvas.band_y, rect.h)))));
    blitGray8RectToSurface(
        canvas.pixels,
        band_w,
        0,
        0,
        max_w,
        max_h,
        surf,
        rect.x,
        @intCast(dst_y_u32),
        settings,
        null,
        fs_state,
    );
}

/// Cropped band blitter for zoomed/sub-viewport DjVu bands with LUT, embolden, and packed gray4 write.
pub noinline fn blitBandCroppedToSurfaceEnhanced(
    canvas: *fw_pdf.BandCanvas,
    src_x0: u32,
    dst_y0: u32,
    surf: *ui_gfx.Surface,
    rect: ui_gfx.Rect,
    settings: ImageEnhanceSettings,
    fs_state: ?*FsDitherState,
) void {
    const band_w: usize = canvas.width;
    const band_h: usize = canvas.band_height;
    if (band_w == 0 or band_h == 0 or src_x0 >= canvas.width) return;
    const dst_y_u32 = @as(u32, rect.y) + dst_y0;
    if (dst_y_u32 >= surf.clip.h or rect.x >= surf.clip.w) return;

    if (settings.embolden_px > 0) {
        emboldenMinFilter3x3InPlace(canvas.pixels, band_w, band_h, settings.embolden_px);
    }
    const max_w: usize = @min(@as(usize, rect.w), @as(usize, canvas.width -| src_x0));
    const max_h: usize = @min(band_h, @as(usize, rect.h -| @as(u16, @intCast(@min(dst_y0, rect.h)))));
    blitGray8RectToSurface(
        canvas.pixels,
        band_w,
        src_x0,
        0,
        max_w,
        max_h,
        surf,
        rect.x,
        @intCast(dst_y_u32),
        settings,
        null,
        fs_state,
    );
}

/// Backward-compatible band blitter using rounded nearest quantization (never truncated `>> 4`).
pub fn blitBandToSurface(canvas: *fw_pdf.BandCanvas, surf: *ui_gfx.Surface, rect: ui_gfx.Rect) void {
    blitBandToSurfaceEnhanced(canvas, surf, rect, .{ .dither_mode = .nearest }, null);
}

test "ImageEnhanceSettings presets, monotonic LUT, white_clip, black_crush, and cacheHash" {
    const orig = ImageEnhanceSettings.fromPreset(.original);
    try std.testing.expect(orig.isIdentity());
    const id_lut = orig.buildLumaLut();
    for (0..256) |i| try std.testing.expectEqual(@as(u8, @intCast(i)), id_lut[i]);

    const news = ImageEnhanceSettings.fromPreset(.newsprint_clean);
    try std.testing.expect(!news.isIdentity());
    const news_lut = news.buildLumaLut();
    try std.testing.expectEqual(@as(u8, 0), news_lut[0]);
    try std.testing.expectEqual(@as(u8, 0), news_lut[news.black_crush]);
    try std.testing.expectEqual(@as(u8, 255), news_lut[news.white_clip]);
    try std.testing.expectEqual(@as(u8, 255), news_lut[255]);
    // LUT must be monotonic non-decreasing across all 256 levels.
    for (1..256) |i| try std.testing.expect(news_lut[i] >= news_lut[i - 1]);

    // Faint blueprint darkens midtones AND enables 1px morphological emboldening.
    const bp = ImageEnhanceSettings.fromPreset(.faint_blueprint);
    try std.testing.expectEqual(@as(u8, 1), bp.embolden_px);
    const bp_lut = bp.buildLumaLut();
    try std.testing.expect(bp_lut[128] < 128);
    try std.testing.expect(orig.cacheHash() != bp.cacheHash());
    try std.testing.expect(orig.cacheHash() != news.cacheHash());
}

test "3x3 min-filter morphological embolden dilates 1px dark hairline in all 8 directions" {
    var img: [5 * 5]u8 = @splat(255);
    img[2 * 5 + 2] = 0; // single black pixel in center
    emboldenMinFilter3x3InPlace(&img, 5, 5, 1);
    for (0..5) |y| {
        for (0..5) |x| {
            const inside_3x3 = (x >= 1 and x <= 3 and y >= 1 and y <= 3);
            const expected: u8 = if (inside_3x3) 0 else 255;
            try std.testing.expectEqual(expected, img[y * 5 + x]);
        }
    }
}

test "blitBandToSurfaceEnhanced packs 2 px/byte with rounded nearest, FS dither, and single dirty rect" {
    var band_px: [8 * 4]u8 = undefined;
    // Value 0xF7 (247) rounds cleanly to 15 (pure white), 0x09 rounds to 1 (vs >>4 truncating to 0!).
    for (0..4) |y| {
        for (0..8) |x| {
            band_px[y * 8 + x] = switch (x) {
                0 => 0x09,
                1 => 0xF7,
                2 => 0xEF,
                3 => 0x80,
                else => 0xCC,
            };
        }
    }
    var canvas = try fw_pdf.BandCanvas.init(&band_px, 8, 0, 4, 4);
    var fb: [8 * 4 / 2]u8 = @splat(0x00);
    var surf = ui_gfx.Surface.init(8, 4, &fb, .gray4);

    blitBandToSurfaceEnhanced(&canvas, &surf, surf.bounds(), .{ .dither_mode = .nearest }, null);
    try std.testing.expect(surf.has_dirty);
    try std.testing.expectEqual(@as(u16, 8), surf.dirty_bounds.w);
    try std.testing.expectEqual(@as(u16, 4), surf.dirty_bounds.h);
    try std.testing.expectEqual(@as(u4, 1), surf.getPixel(0, 0).toGray4());
    try std.testing.expectEqual(@as(u4, 15), surf.getPixel(1, 0).toGray4());

    // Floyd-Steinberg error diffusion dithers off-white 0xF4 (244) into a mix of 14 and 15!
    @memset(&band_px, 0xF4);
    @memset(&fb, 0x00);
    var fs_buf: [2 * 8]i16 = @splat(0);
    var fs = FsDitherState.init(&fs_buf, 8);
    blitBandToSurfaceEnhanced(&canvas, &surf, surf.bounds(), .{ .dither_mode = .floyd_steinberg }, &fs);
    var count14: usize = 0;
    var count15: usize = 0;
    for (0..4) |y| {
        for (0..8) |x| {
            const g4 = surf.getPixel(@intCast(x), @intCast(y)).toGray4();
            if (g4 == 14) count14 += 1;
            if (g4 == 15) count15 += 1;
        }
    }
    try std.testing.expect(count14 > 0 and count15 > 0);

    // Newsprint Clean preset clips yellowed/off-white 0xEF directly to pure white (15).
    @memset(&band_px, 0xEF);
    @memset(&fb, 0x00);
    blitBandToSurfaceEnhanced(&canvas, &surf, surf.bounds(), ImageEnhanceSettings.fromPreset(.newsprint_clean), null);
    try std.testing.expectEqual(@as(u4, 15), surf.getPixel(3, 2).toGray4());
}
