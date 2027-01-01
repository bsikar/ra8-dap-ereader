//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Pure freestanding, zero-heap CBZ / Manga / Webtoon streaming image decoder
//! and 4-bit E-Ink compositor (`cbz_decoder`). Supports Baseline/Extended/
//! Progressive (`SOF0`/`SOF1`/`SOF2`) & Adobe RGB/CMYK/YCCK (`APP14`) JPEG,
//! 1/2/4/8/16-bit & indexed (`PLTE`+`tRNS`) & Adam7 interlaced PNG, Lossless
//! (`VP8L`) & Lossy (`VP8 `) & Extended (`VP8X`/`ALPH`/`ANMF`) WebP, and PGM
//! P5, streaming scanlines/MCU rows directly into packed `gray4` E-Ink
//! surfaces without whole-image SDRAM buffers.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const jpeg_mod = @import("jpeg_gray_decoder.zig");
const jpeg_prog_mod = @import("img_jpeg_prog.zig");
const png_mod = @import("img_png_decode.zig");
const webp_mod = @import("img_webp_vp8l.zig");
const vp8_mod = @import("img_webp_vp8.zig");
const scaler_mod = @import("img_stream_scaler.zig");
pub const image_enhance = @import("image_enhance.zig");

pub const ImageEnhancePreset = image_enhance.ImageEnhancePreset;
pub const ImageEnhanceSettings = image_enhance.ImageEnhanceSettings;
pub const ImageDitherMode = image_enhance.ImageDitherMode;
pub const fs_error_buf_len = image_enhance.fs_error_buf_len;
pub const JpegState = jpeg_mod.JpegState;
pub const decodeJpegToGray8WithState = jpeg_mod.decodeJpegToGray8WithState;
pub const decodeJpegToGray8 = jpeg_mod.decodeJpegToGray8;
pub const decodePngToGray8 = png_mod.decodePngToGray8;
pub const decodeWebpToGray8 = webp_mod.decodeWebpToGray8;
pub const CropRect32 = scaler_mod.CropRect32;
pub const StreamingViewportSink = scaler_mod.StreamingViewportSink;

pub const eink_width: u16 = 1072;
pub const eink_height: u16 = 1448;
pub const eink_gray4_bytes: usize = (@as(usize, eink_width) * @as(usize, eink_height)) / 2;
pub const max_image_width: u32 = 16_384;
pub const max_image_height: u32 = 262_144;
pub const max_image_dim: u32 = max_image_height;

pub const DecodeError = error{
    UnsupportedFormat,
    UnsupportedProgressive,
    UnsupportedArithmetic,
    UnsupportedColorSpace,
    UnsupportedInterlaced,
    UnsupportedBitDepth,
    InvalidJpeg,
    InvalidPng,
    InvalidPgm,
    InvalidWebp,
    InvalidDeflate,
    TruncatedInput,
    BufferTooSmall,
    InvalidDimensions,
    InvalidCropRect,
    IoFailed,
};

pub const ImageFormat = enum(u8) { unknown = 0, jpeg = 1, png = 2, pgm = 3, webp = 4 };
pub const ImageInfo = struct {
    format: ImageFormat,
    width: u16,
    height: u16,
    components: u8,
    full_width: u32 = 0,
    full_height: u32 = 0,

    pub fn widthPx(self: ImageInfo) u32 {
        return if (self.full_width != 0) self.full_width else self.width;
    }

    pub fn heightPx(self: ImageInfo) u32 {
        return if (self.full_height != 0) self.full_height else self.height;
    }
};
pub const DitherMode = enum(u8) { bayer4x4 = 0, floyd_steinberg = 1, nearest = 2 };

pub fn ditherModeFromEnhance(mode: ImageDitherMode) DitherMode {
    return switch (mode) {
        .nearest => .nearest,
        .floyd_steinberg => .floyd_steinberg,
        .bayer4x4 => .bayer4x4,
    };
}

pub fn enhanceDitherFromDecoder(mode: DitherMode) ImageDitherMode {
    return switch (mode) {
        .nearest => .nearest,
        .floyd_steinberg => .floyd_steinberg,
        .bayer4x4 => .bayer4x4,
    };
}
pub const ScaleMode = enum(u8) { fit_contain = 0, fit_cover = 1, stretch = 2, fit_width = 3 };
pub const CropRect = struct { x: u16 = 0, y: u16 = 0, w: u16 = 0, h: u16 = 0 };
pub const HalfCrop = enum(u8) { none = 0, left_half = 1, right_half = 2 };
pub const ZoomViewport = struct { scale_pct: u16 = 100, pan_x: i32 = 0, pan_y: i32 = 0 };
pub const Gray8Image = struct { width: u16, height: u16, pixels: []const u8 };

pub const DecodeOptions = struct {
    crop: ?CropRect = null,
    crop32: ?CropRect32 = null,
    dither: DitherMode = .bayer4x4,
    scale_mode: ScaleMode = .fit_contain,
    bg_gray4: u4 = 15,
    zoom: ZoomViewport = .{},
    rotate_90: bool = false,
    /// Required for `.floyd_steinberg`: at least `2 * dst_rect.w` signed error cells.
    fs_error_buf: ?[]i16 = null,
    /// Optional image legibility enhancement (levels, gamma, contrast, 3x3 embolden).
    enhance: ImageEnhanceSettings = .{},
};

/// Zero-heap host callback for streaming a single CBZ page entry into caller scratch.
pub const CbzPageLoaderHook = struct {
    ctx: ?*anyopaque = null,
    read_entry: *const fn (ctx: ?*anyopaque, entry_offset: u64, compressed_size: u32, dst: []u8) DecodeError![]const u8,
    pub fn loadPage(self: CbzPageLoaderHook, entry_offset: u64, compressed_size: u32, dst: []u8) DecodeError![]const u8 {
        return self.read_entry(self.ctx, entry_offset, compressed_size, dst);
    }
};

pub const SpreadPageRef = struct { entry_offset: u64, compressed_size: u32, crop: ?CropRect = null, half_crop: HalfCrop = .none };

pub const SpreadOptions = struct {
    rtl: bool = true,
    gutter_gap_px: u16 = 0,
    gutter_crop_pct: u8 = 0,
    dither: DitherMode = .bayer4x4,
    scale_mode: ScaleMode = .fit_contain,
    bg_gray4: u4 = 15,
    zoom: ZoomViewport = .{},
    rotate_90: bool = false,
    fs_error_buf: ?[]i16 = null,
    enhance: ImageEnhanceSettings = .{},
};

const PNG_SIG = png_mod.PNG_SIG;

/// Detects JPEG, PNG, WebP, or binary PGM (P5) from leading magic bytes.
pub fn detectFormat(bytes: []const u8) ImageFormat {
    if (bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], &PNG_SIG)) return .png;
    if (bytes.len >= 3 and bytes[0] == 0xFF and bytes[1] == 0xD8 and bytes[2] == 0xFF) return .jpeg;
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WEBP")) return .webp;
    if (bytes.len >= 3 and bytes[0] == 'P' and bytes[1] == '5' and isAsciiSpace(bytes[2])) return .pgm;
    return .unknown;
}

/// Parses format, dimensions, and component count without decoding image pixels.
pub noinline fn probeHeader(bytes: []const u8) DecodeError!ImageInfo {
    return switch (detectFormat(bytes)) {
        .jpeg => jpeg_mod.probeJpegHeader(bytes),
        .png => blk: {
            const hdr = try png_mod.parsePngHeader(bytes);
            break :blk png_mod.headerToImageInfo(hdr);
        },
        .webp => webp_mod.probeWebpHeader(bytes),
        .pgm => blk: {
            const hdr = try parsePgmHeader(bytes);
            break :blk .{
                .format = .pgm,
                .width = @intCast(@min(hdr.width, std.math.maxInt(u16))),
                .height = @intCast(@min(hdr.height, std.math.maxInt(u16))),
                .components = 1,
                .full_width = hdr.width,
                .full_height = hdr.height,
            };
        },
        .unknown => error.UnsupportedFormat,
    };
}

/// Decodes JPEG, PNG, WebP, or PGM P5 into 8-bit grayscale luma inside `dst_gray8`.
pub fn decodeToGray8(bytes: []const u8, dst_gray8: []u8, decode_scratch: []u8) DecodeError!Gray8Image {
    return switch (detectFormat(bytes)) {
        .jpeg => jpeg_mod.decodeJpegToGray8Scratch(bytes, dst_gray8, decode_scratch),
        .png => png_mod.decodePngToGray8(bytes, dst_gray8, decode_scratch),
        .webp => webp_mod.decodeWebpToGray8(bytes, dst_gray8, decode_scratch),
        .pgm => decodePgmToGray8(bytes, dst_gray8),
        .unknown => error.UnsupportedFormat,
    };
}

/// Decodes an image incrementally via streaming scanline/MCU decoders directly into `dst_rect` on `dst`.
/// Does NOT require `gray8_scratch` to hold the entire `width * height` image.
pub noinline fn decodeImageToGray4(bytes: []const u8, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: DecodeOptions) DecodeError!ImageInfo {
    const info = try probeHeader(bytes);
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return info;

    const iw = info.widthPx();
    const ih = info.heightPx();
    const plan_preview = try scaler_mod.buildSamplePlan32(
        if (opts.rotate_90) ih else iw,
        if (opts.rotate_90) iw else ih,
        cl,
        opts,
    );
    const sink_need = StreamingViewportSink.neededScratchBytes(plan_preview.out_rect.w, plan_preview.downscale_y, opts.rotate_90);

    const safe_g8: []u8 = if (!scaler_mod.slicesOverlap(bytes, gray8_scratch)) gray8_scratch else &.{};
    const safe_dec: []u8 = if (!scaler_mod.slicesOverlap(bytes, decode_scratch)) decode_scratch else &.{};

    const out_r = plan_preview.out_rect;
    const stage_bytes: usize = @as(usize, out_r.w) * @as(usize, out_r.h);
    const need_fs_stage = builtin.os.tag == .freestanding and opts.dither == .floyd_steinberg and dst.format == .gray4 and
        opts.fs_error_buf != null and opts.fs_error_buf.?.len >= @as(usize, out_r.w) * 2;
    const want_stage = !opts.rotate_90 and (!opts.enhance.isIdentity() or need_fs_stage);

    if (want_stage and stage_bytes > 0 and safe_g8.len >= stage_bytes) {
        const g8_tail = safe_g8[stage_bytes..];
        var s_buf: []u8 = &.{};
        var w_buf: []u8 = &.{};
        if (g8_tail.len >= sink_need) {
            s_buf = g8_tail[0..sink_need];
            w_buf = if (safe_dec.len > g8_tail.len - sink_need) safe_dec else g8_tail[sink_need..];
        } else if (safe_dec.len >= sink_need) {
            s_buf = safe_dec[0..sink_need];
            w_buf = safe_dec[sink_need..];
        }
        if (s_buf.len >= sink_need) {
            const stage_px = safe_g8[0..stage_bytes];
            var stage_surf = ui_gfx.Surface.init(out_r.w, out_r.h, stage_px, .gray8);
            var stage_opts = opts;
            stage_opts.dither = .nearest;
            stage_opts.fs_error_buf = null;
            var stage_plan = plan_preview;
            stage_plan.out_rect = stage_surf.bounds();
            var sink: StreamingViewportSink = undefined;
            try sink.initWithPlan(iw, ih, &stage_surf, stage_surf.bounds(), stage_plan, stage_opts, s_buf);
            switch (info.format) {
                .png => try png_mod.decodePngToSink(bytes, w_buf, &sink),
                .jpeg => try jpeg_mod.decodeJpegToSink(bytes, w_buf, &sink),
                .webp => try webp_mod.decodeWebpToSink(bytes, w_buf, &sink),
                .pgm => try decodePgmToSink(bytes, w_buf, &sink),
                .unknown => return error.UnsupportedFormat,
            }
            if (out_r.w < cl.w or out_r.h < cl.h) {
                dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
            }
            if (opts.enhance.embolden_px > 0) {
                image_enhance.emboldenMinFilter3x3InPlace(stage_px, out_r.w, out_r.h, opts.enhance.embolden_px);
            }
            var fs = image_enhance.FsDitherState.init(opts.fs_error_buf, out_r.w);
            image_enhance.blitGray8RectToSurface(
                stage_px,
                out_r.w,
                0,
                0,
                out_r.w,
                out_r.h,
                dst,
                out_r.x,
                out_r.y,
                opts.enhance,
                enhanceDitherFromDecoder(opts.dither),
                if (fs.active) &fs else null,
            );
            return info;
        }
    }

    var host_sink_fallback: if (builtin.os.tag == .freestanding) [0]u8 else [4096]u8 = undefined;
    var sink_buf: []u8 = &.{};
    var work_buf: []u8 = &.{};
    if (safe_g8.len >= sink_need) {
        sink_buf = safe_g8[0..sink_need];
        work_buf = if (safe_dec.len > safe_g8.len - sink_need) safe_dec else safe_g8[sink_need..];
    } else if (safe_dec.len >= sink_need) {
        sink_buf = safe_dec[0..sink_need];
        work_buf = safe_dec[sink_need..];
    } else if (builtin.os.tag != .freestanding and sink_need <= host_sink_fallback.len and iw <= 64 and ih <= 64) {
        sink_buf = host_sink_fallback[0..sink_need];
        work_buf = scaler_mod.selectSafeScratch(bytes, safe_g8, safe_dec);
    } else {
        return error.BufferTooSmall;
    }

    var sink: StreamingViewportSink = undefined;
    try sink.initWithPlan(iw, ih, dst, cl, plan_preview, opts, sink_buf);
    switch (info.format) {
        .png => try png_mod.decodePngToSink(bytes, work_buf, &sink),
        .jpeg => try jpeg_mod.decodeJpegToSink(bytes, work_buf, &sink),
        .webp => try webp_mod.decodeWebpToSink(bytes, work_buf, &sink),
        .pgm => try decodePgmToSink(bytes, work_buf, &sink),
        .unknown => return error.UnsupportedFormat,
    }
    if (!opts.enhance.isLutIdentity()) {
        image_enhance.applyLutToGray4SurfaceRect(dst, out_r, opts.enhance);
    }
    return info;
}

/// Convenience entry point targeting a raw packed `gray4` SDRAM buffer (e.g. 1072x1448).
pub fn decodeImageToGray4Buffer(bytes: []const u8, out_gray4: []u8, dst_w: u16, dst_h: u16, gray8_scratch: []u8, decode_scratch: []u8, opts: DecodeOptions) DecodeError!ImageInfo {
    if (dst_w == 0 or dst_h == 0) return error.InvalidDimensions;
    const needed: usize = ui_gfx.Surface.bytesPerRow(dst_w, .gray4) * @as(usize, dst_h);
    if (out_gray4.len < needed) return error.BufferTooSmall;
    var surf = ui_gfx.Surface.init(dst_w, dst_h, out_gray4[0..needed], .gray4);
    return decodeImageToGray4(bytes, &surf, surf.bounds(), gray8_scratch, decode_scratch, opts);
}

fn computeHalfCrop32(w: u32, h: u32, hc: HalfCrop) ?CropRect32 {
    if (hc == .none or w <= 1 or h == 0) return null;
    const hw: u32 = @max(w / 2, 1);
    return switch (hc) {
        .none => null,
        .left_half => .{ .x = 0, .y = 0, .w = hw, .h = h },
        .right_half => .{ .x = hw, .y = 0, .w = @max(w -| hw, 1), .h = h },
    };
}

noinline fn computeInnerGutterCrop32(w: u32, h: u32, pct: u8, is_left_slot: bool) ?CropRect32 {
    if (pct == 0 or w <= 1 or h == 0) return null;
    const crop_px: u32 = (w * @as(u32, @min(pct, 20))) / 100;
    if (crop_px == 0) return null;
    const usable_w: u32 = @max(w -| crop_px, 1);
    return if (is_left_slot) .{ .x = 0, .y = 0, .w = usable_w, .h = h } else .{ .x = @min(crop_px, w - 1), .y = 0, .w = usable_w, .h = h };
}

noinline fn resolveBaseCrop32(raw: []const u8, explicit_crop: ?CropRect, half_crop: HalfCrop, is_left_slot: ?bool, gutter_pct: u8) DecodeError!CropRect32 {
    const info = try probeHeader(raw);
    const iw = info.widthPx();
    const ih = info.heightPx();
    if (explicit_crop) |ec| return .{ .x = ec.x, .y = ec.y, .w = ec.w, .h = ec.h };
    if (computeHalfCrop32(iw, ih, half_crop)) |hc| return hc;
    if (is_left_slot) |is_left| if (computeInnerGutterCrop32(iw, ih, gutter_pct, is_left)) |gc| return gc;
    return .{ .x = 0, .y = 0, .w = iw, .h = ih };
}

noinline fn renderSpreadHalf(raw: []const u8, explicit_crop: ?CropRect, half_crop: HalfCrop, is_left_slot: ?bool, dst: *ui_gfx.Surface, rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    const crop32 = try resolveBaseCrop32(raw, explicit_crop, half_crop, is_left_slot, opts.gutter_crop_pct);
    _ = try decodeImageToGray4(raw, dst, rect, gray8_scratch, decode_scratch, .{
        .crop32 = crop32,
        .dither = opts.dither,
        .scale_mode = opts.scale_mode,
        .bg_gray4 = opts.bg_gray4,
        .zoom = opts.zoom,
        .rotate_90 = opts.rotate_90 and is_left_slot == null,
        .fs_error_buf = opts.fs_error_buf,
        .enhance = opts.enhance,
    });
}

noinline fn zoomSpan(base: u32, len: u32, p0: u32, p1: u32, span: u32) struct { s: u32, l: u32 } {
    const c0 = base +| @min(scaler_mod.mulDiv32(p0, len, span), len -| 1);
    const c1 = base +| @min(scaler_mod.mulDiv32(p1, len, span) + 1, len);
    return .{ .s = c0, .l = @max(c1 -| c0, 1) };
}

noinline fn renderZoomedDualHalf(
    raw: []const u8,
    explicit_crop: ?CropRect,
    is_left: bool,
    dst: *ui_gfx.Surface,
    cl: ui_gfx.Rect,
    gray8_scratch: []u8,
    decode_scratch: []u8,
    opts: SpreadOptions,
) DecodeError!void {
    const scale_pct: u32 = std.math.clamp(@as(u32, opts.zoom.scale_pct), 100, 400);
    const scaled_w: u32 = (@as(u32, cl.w) * scale_pct) / 100;
    const half_sw: u32 = @max(scaled_w / 2, 1);
    const pan_x: u32 = @min(@as(u32, @intCast(@max(opts.zoom.pan_x, 0))), scaled_w -| cl.w);
    const half_x0: u32 = if (is_left) 0 else half_sw;
    const half_x1: u32 = if (is_left) half_sw else scaled_w;
    const ov_x0: u32 = @max(pan_x, half_x0);
    const ov_x1: u32 = @min(pan_x + cl.w, half_x1);
    if (ov_x1 <= ov_x0) return;

    const base_crop = try resolveBaseCrop32(raw, explicit_crop, .none, is_left, opts.gutter_crop_pct);
    const half_span: u32 = @max(half_x1 - half_x0, 1);
    const zx = zoomSpan(base_crop.x, base_crop.w, ov_x0 - half_x0, ov_x1 - half_x0, half_span);
    const scaled_h: u32 = @max((@as(u32, cl.h) * scale_pct) / 100, 1);
    const pan_y: u32 = @min(@as(u32, @intCast(@max(opts.zoom.pan_y, 0))), scaled_h -| cl.h);
    const zy = zoomSpan(base_crop.y, base_crop.h, pan_y, pan_y + cl.h, scaled_h);
    const dst_x: u16 = cl.x +| @as(u16, @intCast(ov_x0 - pan_x));
    const dst_w: u16 = @intCast(ov_x1 - ov_x0);
    _ = try decodeImageToGray4(raw, dst, ui_gfx.Rect.init(dst_x, cl.y, dst_w, cl.h), gray8_scratch, decode_scratch, .{
        .crop32 = .{ .x = zx.s, .y = zy.s, .w = zx.l, .h = zy.l },
        .dither = opts.dither,
        .scale_mode = .stretch,
        .bg_gray4 = opts.bg_gray4,
        .fs_error_buf = opts.fs_error_buf,
        .enhance = opts.enhance,
    });
}

fn splitSpreadRects(cl: ui_gfx.Rect, gap_px: u16) ?struct { left: ui_gfx.Rect, right: ui_gfx.Rect } {
    const gap = @min(gap_px, cl.w -| 2);
    const half_w = (cl.w -| gap) / 2;
    if (half_w == 0) return null;
    return .{
        .left = ui_gfx.Rect.init(cl.x, cl.y, half_w, cl.h),
        .right = ui_gfx.Rect.init(cl.x +| half_w +| gap, cl.y, cl.w -| half_w -| gap, cl.h),
    };
}

/// Composites explicit visual `left_bytes` and/or `right_bytes` pages onto `dst_rect`.
pub fn compositeSpreadToSurface(left_bytes: ?[]const u8, right_bytes: ?[]const u8, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return;
    dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    if (left_bytes != null and right_bytes != null) {
        if (opts.zoom.scale_pct > 100) {
            try renderZoomedDualHalf(left_bytes.?, null, true, dst, cl, gray8_scratch, decode_scratch, opts);
            try renderZoomedDualHalf(right_bytes.?, null, false, dst, cl, gray8_scratch, decode_scratch, opts);
        } else {
            const rects = splitSpreadRects(cl, opts.gutter_gap_px) orelse return;
            try renderSpreadHalf(left_bytes.?, null, .none, true, dst, rects.left, gray8_scratch, decode_scratch, opts);
            try renderSpreadHalf(right_bytes.?, null, .none, false, dst, rects.right, gray8_scratch, decode_scratch, opts);
        }
    } else if (left_bytes orelse right_bytes) |solo| {
        try renderSpreadHalf(solo, null, .none, null, dst, cl, gray8_scratch, decode_scratch, opts);
    }
}

/// Composites reading-order `primary_bytes` + optional `secondary_bytes` using `opts.rtl`.
pub fn compositeSpreadOrdered(primary_bytes: []const u8, secondary_bytes: ?[]const u8, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    if (secondary_bytes) |sec| {
        if (opts.rtl) return compositeSpreadToSurface(sec, primary_bytes, dst, dst_rect, gray8_scratch, decode_scratch, opts);
        return compositeSpreadToSurface(primary_bytes, sec, dst, dst_rect, gray8_scratch, decode_scratch, opts);
    }
    return compositeSpreadToSurface(primary_bytes, null, dst, dst_rect, gray8_scratch, decode_scratch, opts);
}

/// Streams one page at a time via `CbzPageLoaderHook` and composites a solo or RTL/LTR spread.
pub noinline fn loadAndCompositeSpread(hook: CbzPageLoaderHook, primary_page: SpreadPageRef, secondary_page: ?SpreadPageRef, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, io_scratch: []u8, gray8_scratch: []u8, decode_scratch: []u8, opts: SpreadOptions) DecodeError!void {
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return;
    dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    if (secondary_page) |sec| {
        const left_ref = if (opts.rtl) sec else primary_page;
        const right_ref = if (opts.rtl) primary_page else sec;
        if (opts.zoom.scale_pct > 100) {
            const left_raw = try hook.loadPage(left_ref.entry_offset, left_ref.compressed_size, io_scratch);
            try renderZoomedDualHalf(left_raw, left_ref.crop, true, dst, cl, gray8_scratch, decode_scratch, opts);
            const right_raw = try hook.loadPage(right_ref.entry_offset, right_ref.compressed_size, io_scratch);
            try renderZoomedDualHalf(right_raw, right_ref.crop, false, dst, cl, gray8_scratch, decode_scratch, opts);
        } else {
            const rects = splitSpreadRects(cl, opts.gutter_gap_px) orelse return;
            const left_raw = try hook.loadPage(left_ref.entry_offset, left_ref.compressed_size, io_scratch);
            try renderSpreadHalf(left_raw, left_ref.crop, left_ref.half_crop, true, dst, rects.left, gray8_scratch, decode_scratch, opts);
            const right_raw = try hook.loadPage(right_ref.entry_offset, right_ref.compressed_size, io_scratch);
            try renderSpreadHalf(right_raw, right_ref.crop, right_ref.half_crop, false, dst, rects.right, gray8_scratch, decode_scratch, opts);
        }
    } else {
        const raw = try hook.loadPage(primary_page.entry_offset, primary_page.compressed_size, io_scratch);
        try renderSpreadHalf(raw, primary_page.crop, primary_page.half_crop, null, dst, cl, gray8_scratch, decode_scratch, opts);
    }
}

const isAsciiSpace = @import("epub_opf.zig").isAsciiSpace;
inline fn readU32Be(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .big);
}
inline fn rgbToLuma(r: u8, g: u8, b: u8) u8 {
    return @intCast((@as(u32, r) * 77 + @as(u32, g) * 150 + @as(u32, b) * 29 + 128) >> 8);
}
inline fn blendOverWhite(luma: u8, alpha: u8) u8 {
    if (alpha == 255) return luma;
    if (alpha == 0) return 255;
    return @intCast((@as(u16, luma) * alpha + 255 * @as(u16, 255 - alpha) + 127) / 255);
}

// --- PGM (P5) Binary Grayscale Decoder (Whole & Streaming) ---

const PgmHeader = struct { width: u32, height: u32, maxval: u8, data_offset: usize };

fn parsePgmToken(bytes: []const u8, pos: *usize) DecodeError!u32 {
    while (pos.* < bytes.len) {
        const c = bytes[pos.*];
        if (isAsciiSpace(c)) {
            pos.* += 1;
        } else if (c == '#') {
            while (pos.* < bytes.len and bytes[pos.*] != '\n') : (pos.* += 1) {}
        } else break;
    }
    if (pos.* >= bytes.len) return error.TruncatedInput;
    const start = pos.*;
    var val: u32 = 0;
    while (pos.* < bytes.len and bytes[pos.*] >= '0' and bytes[pos.*] <= '9') : (pos.* += 1) {
        if (val > 300_000) return error.InvalidPgm;
        val = val * 10 + (bytes[pos.*] - '0');
    }
    return if (pos.* == start) error.InvalidPgm else val;
}

fn parsePgmHeader(bytes: []const u8) DecodeError!PgmHeader {
    if (bytes.len < 3 or bytes[0] != 'P' or bytes[1] != '5' or !isAsciiSpace(bytes[2])) return error.InvalidPgm;
    var pos: usize = 2;
    const w = try parsePgmToken(bytes, &pos);
    const h = try parsePgmToken(bytes, &pos);
    const maxv = try parsePgmToken(bytes, &pos);
    if (w == 0 or h == 0 or maxv == 0) return error.InvalidPgm;
    if (w > max_image_width or h > max_image_height) return error.InvalidDimensions;
    if (maxv > 255) return error.UnsupportedBitDepth;
    if (pos >= bytes.len or !isAsciiSpace(bytes[pos])) return error.InvalidPgm;
    return .{ .width = w, .height = h, .maxval = @intCast(maxv), .data_offset = pos + 1 };
}

/// Decodes a binary PGM (`P5`) grayscale image into 8-bit luma inside `dst_gray8`.
pub noinline fn decodePgmToGray8(bytes: []const u8, dst_gray8: []u8) DecodeError!Gray8Image {
    const hdr = try parsePgmHeader(bytes);
    if (hdr.width > std.math.maxInt(u16) or hdr.height > std.math.maxInt(u16)) return error.InvalidDimensions;
    const px_count: usize = @as(usize, hdr.width) * @as(usize, hdr.height);
    if (bytes.len - hdr.data_offset < px_count) return error.TruncatedInput;
    if (dst_gray8.len < px_count) return error.BufferTooSmall;
    const src = bytes[hdr.data_offset .. hdr.data_offset + px_count];
    if (hdr.maxval == 255) {
        @memcpy(dst_gray8[0..px_count], src);
    } else {
        const half: u16 = hdr.maxval / 2;
        for (src, 0..) |v, idx| dst_gray8[idx] = @intCast((@as(u16, @min(v, hdr.maxval)) * 255 + half) / hdr.maxval);
    }
    return .{ .width = @intCast(hdr.width), .height = @intCast(hdr.height), .pixels = dst_gray8[0..px_count] };
}

/// Streams a binary PGM (`P5`) directly into `sink` in O(dst_w) RAM (supports heights > 65535 px).
noinline fn decodePgmToSink(bytes: []const u8, work_buf: []u8, sink: *StreamingViewportSink) DecodeError!void {
    const hdr = try parsePgmHeader(bytes);
    const px_count = std.math.mul(usize, hdr.width, hdr.height) catch return error.InvalidDimensions;
    if (bytes.len - hdr.data_offset < px_count) return error.TruncatedInput;
    const w_usize: usize = @intCast(hdr.width);
    const half: u16 = hdr.maxval / 2;
    if (hdr.maxval != 255 and work_buf.len < w_usize) return error.BufferTooSmall;
    var sy: u32 = sink.minSrcY();
    const max_y = @min(sink.maxSrcY(), hdr.height - 1);
    while (sy <= max_y) : (sy += 1) {
        const off: usize = hdr.data_offset + @as(usize, sy) * w_usize;
        const raw_row = bytes[off .. off + w_usize];
        var row_slice = raw_row;
        if (hdr.maxval != 255) {
            for (raw_row, 0..) |v, x| work_buf[x] = @intCast((@as(u16, @min(v, hdr.maxval)) * 255 + half) / hdr.maxval);
            row_slice = work_buf[0..w_usize];
        }
        if (sink.pushRow(sy, row_slice)) break;
    }
}

// --- 4-bit E-Ink Dithered Scaler (Direct Gray8Image -> Surface) ---

const FP_SHIFT = scaler_mod.fp_shift;
const FP_ONE: u32 = scaler_mod.fp_one;

const RowCtx = struct { fy: u32, r0: usize, r1: usize, xb: u32 };

inline fn rowCtx(src: Gray8Image, plan: scaler_mod.SamplePlan32, dy: u16) RowCtx {
    const py_fp: u32 = (plan.src_y0_fp +| @as(u32, dy) * plan.step_y_fp +| (plan.step_y_fp >> 1)) -| (FP_ONE >> 1);
    const y0 = std.math.clamp(@as(usize, py_fp >> FP_SHIFT), plan.min_y, plan.max_y);
    return .{ .fy = (py_fp >> 4) & 0xFF, .r0 = y0 * src.width, .r1 = @min(y0 + 1, plan.max_y) * src.width, .xb = plan.src_x0_fp +| (plan.step_x_fp >> 1) };
}

inline fn sampleBilinearPx(src: Gray8Image, plan: scaler_mod.SamplePlan32, rc: RowCtx, px_fp: u32) u8 {
    const x0 = std.math.clamp(@as(usize, px_fp >> FP_SHIFT), plan.min_x, plan.max_x);
    const x1 = @min(x0 + 1, plan.max_x);
    const fx: u32 = (px_fp >> 4) & 0xFF;
    const top = @as(u32, src.pixels[rc.r0 + x0]) * (256 - fx) + @as(u32, src.pixels[rc.r0 + x1]) * fx;
    const bot = @as(u32, src.pixels[rc.r1 + x0]) * (256 - fx) + @as(u32, src.pixels[rc.r1 + x1]) * fx;
    return @intCast((top * (256 - rc.fy) + bot * rc.fy + 32768) >> 16);
}

fn sampleDownscale(src: Gray8Image, plan: scaler_mod.SamplePlan32, dx: u16, dy: u16) u8 {
    const fx0: u32 = plan.src_x0_fp +| @as(u32, dx) * plan.step_x_fp;
    const fy0: u32 = plan.src_y0_fp +| @as(u32, dy) * plan.step_y_fp;
    const x0: usize = std.math.clamp(fx0 >> FP_SHIFT, plan.min_x, plan.max_x);
    const y0: usize = std.math.clamp(fy0 >> FP_SHIFT, plan.min_y, plan.max_y);
    const x1: usize = std.math.clamp((fx0 +| plan.step_x_fp -| 1) >> FP_SHIFT, x0, plan.max_x);
    const y1: usize = std.math.clamp((fy0 +| plan.step_y_fp -| 1) >> FP_SHIFT, y0, plan.max_y);
    var sum: u64 = 0;
    for (y0..y1 + 1) |sy| for (x0..x1 + 1) |sx| {
        sum += src.pixels[sy * src.width + sx];
    };
    const cnt: u64 = @as(u64, y1 - y0 + 1) * @as(u64, x1 - x0 + 1);
    return @intCast((sum + cnt / 2) / cnt);
}

inline fn addErrClamp(cell: *i16, delta: i32) void {
    cell.* = @intCast(std.math.clamp(@as(i32, cell.*) + delta, -512, 512));
}

fn scaleAndDitherRotated90(src: Gray8Image, dst: *ui_gfx.Surface, cl: ui_gfx.Rect, opts: DecodeOptions) DecodeError!void {
    const plan = try scaler_mod.buildSamplePlan32(src.height, src.width, cl, opts);
    const out = plan.out_rect;
    if (out.x > cl.x or out.y > cl.y or out.w < cl.w or out.h < cl.h) dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    dst.markDirtyLocal(out);
    for (0..out.h) |dy_u| {
        const dy: u16 = @intCast(dy_u);
        const py = out.y +| dy;
        const ly_fp: u32 = plan.src_y0_fp +| @as(u32, @intCast(dy_u)) * plan.step_y_fp;
        const sx: usize = std.math.clamp(ly_fp >> FP_SHIFT, 0, @as(usize, src.width) - 1);
        for (0..out.w) |dx_u| {
            const dx: u16 = @intCast(dx_u);
            const px = out.x +| dx;
            const lx_fp: u32 = plan.src_x0_fp +| @as(u32, @intCast(dx_u)) * plan.step_x_fp;
            const lx: usize = std.math.clamp(lx_fp >> FP_SHIFT, 0, @as(usize, src.height) - 1);
            const sy = (@as(usize, src.height) - 1) - lx;
            const luma = src.pixels[sy * src.width + sx];
            const col: ui_gfx.Color = if (dst.format == .gray8)
                ui_gfx.Color.fromGray8(luma)
            else if (opts.dither == .bayer4x4)
                ui_gfx.Color.fromGray4(ui_gfx.bayerGray4(px, py, luma))
            else
                ui_gfx.Color.fromGray8(luma);
            dst.setPixelUncheckedDirty(px, py, col);
        }
    }
}

/// Scales and dithers an 8-bit grayscale image directly into `dst_rect` on `dst`.
pub noinline fn scaleAndDitherToSurface(src: Gray8Image, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, opts: DecodeOptions) DecodeError!void {
    if (src.width == 0 or src.height == 0) return error.InvalidDimensions;
    if (src.pixels.len < @as(usize, src.width) * @as(usize, src.height)) return error.TruncatedInput;
    const cl = dst_rect.clamp(dst.width(), dst.height());
    if (cl.isEmpty()) return;
    if (opts.rotate_90) return scaleAndDitherRotated90(src, dst, cl, opts);
    const plan = try scaler_mod.buildSamplePlan32(src.width, src.height, cl, opts);
    const out = plan.out_rect;
    const downscale = plan.downscale_x or plan.downscale_y;
    const use_fs = opts.dither == .floyd_steinberg and dst.format == .gray4;
    if (use_fs and (opts.fs_error_buf == null or opts.fs_error_buf.?.len < @as(usize, out.w) * 2)) return error.BufferTooSmall;
    if (out.x > cl.x or out.y > cl.y or out.w < cl.w or out.h < cl.h) dst.fillRect(cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
    dst.markDirtyLocal(out);
    const step_x32: u32 = plan.step_x_fp;
    const half32: u32 = FP_ONE >> 1;
    const lut_val = if (!opts.enhance.isLutIdentity()) opts.enhance.buildLumaLut() else undefined;
    const has_lut = !opts.enhance.isLutIdentity();
    if (use_fs) {
        const eb = opts.fs_error_buf.?;
        var cur = eb[0..out.w];
        var nxt = eb[out.w .. @as(usize, out.w) * 2];
        @memset(cur, 0);
        for (0..out.h) |dy_u| {
            const dy: u16 = @intCast(dy_u);
            const rc = rowCtx(src, plan, dy);
            var ax = rc.xb;
            @memset(nxt, 0);
            for (0..out.w) |dx_u| {
                const dx: u16 = @intCast(dx_u);
                const raw_luma = if (downscale) sampleDownscale(src, plan, dx, dy) else sampleBilinearPx(src, plan, rc, ax -| half32);
                const s_luma = if (has_lut) lut_val[raw_luma] else raw_luma;
                ax +%= step_x32;
                const val: i32 = std.math.clamp(@as(i32, s_luma) + cur[dx], 0, 255);
                const q4: u4 = image_enhance.quantizeNearestGray4(@intCast(val));
                const diff: i32 = val - @as(i32, q4) * 17;
                const e3 = @divTrunc(diff * 3, 16);
                const e5 = @divTrunc(diff * 5, 16);
                const e1 = @divTrunc(diff, 16);
                const e7 = diff - e3 - e5 - e1;
                if (dx + 1 < out.w) addErrClamp(&cur[dx + 1], e7);
                if (dx > 0) addErrClamp(&nxt[dx - 1], e3);
                addErrClamp(&nxt[dx], e5);
                if (dx + 1 < out.w) addErrClamp(&nxt[dx + 1], e1);
                dst.setPixelUncheckedDirty(out.x +| dx, out.y +| dy, ui_gfx.Color.fromGray4(q4));
            }
            std.mem.swap([]i16, &cur, &nxt);
        }
        return;
    }
    const fast_g4 = dst.format == .gray4 and dst.pixels != null and !downscale;
    for (0..out.h) |dy_u| {
        const dy: u16 = @intCast(dy_u);
        const py = out.y +| dy;
        const rc = rowCtx(src, plan, dy);
        var ax = rc.xb;
        if (fast_g4) {
            const gy: usize = @as(usize, dst.clip.y) + py;
            if (gy >= dst.fb_h) continue;
            const row_dst = dst.pixels.?[gy * dst.stride_bytes ..];
            const gx0: usize = @as(usize, dst.clip.x) + out.x;
            for (0..out.w) |dx_u| {
                const gx = gx0 + dx_u;
                const px = out.x +| @as(u16, @intCast(dx_u));
                const raw_luma = sampleBilinearPx(src, plan, rc, ax -| half32);
                const luma = if (has_lut) lut_val[raw_luma] else raw_luma;
                ax +%= step_x32;
                if (gx >= dst.fb_w) continue;
                const q4: u8 = if (opts.dither == .bayer4x4) ui_gfx.bayerGray4(px, py, luma) else image_enhance.quantizeNearestGray4(luma);
                const bi = gx >> 1;
                row_dst[bi] = if ((gx & 1) == 0) (row_dst[bi] & 0x0F) | (q4 << 4) else (row_dst[bi] & 0xF0) | q4;
            }
        } else for (0..out.w) |dx_u| {
            const dx: u16 = @intCast(dx_u);
            const px = out.x +| dx;
            const raw_luma = if (downscale) sampleDownscale(src, plan, dx, dy) else sampleBilinearPx(src, plan, rc, ax -| half32);
            const luma = if (has_lut) lut_val[raw_luma] else raw_luma;
            ax +%= step_x32;
            const col: ui_gfx.Color = if (dst.format == .gray8) ui_gfx.Color.fromGray8(luma) else if (opts.dither == .bayer4x4) ui_gfx.Color.fromGray4(ui_gfx.bayerGray4(px, py, luma)) else ui_gfx.Color.fromGray4(image_enhance.quantizeNearestGray4(luma));
            dst.setPixelUncheckedDirty(px, py, col);
        }
    }
}

test {
    _ = scaler_mod;
    _ = png_mod;
    _ = jpeg_prog_mod;
    _ = webp_mod;
    _ = vp8_mod;
    _ = image_enhance;
}

test "detectFormat and PGM P5 decoding with comments, scaling, streaming >65535px, and fault handling" {
    const pgm_ok = "P5\n# manga page test\n4 2\n255\n\x00\x55\xAA\xFF\x10\x40\x80\xF0";
    try std.testing.expectEqual(ImageFormat.pgm, detectFormat(pgm_ok));
    try std.testing.expectEqual(ImageFormat.webp, detectFormat("RIFF\x10\x00\x00\x00WEBP"));
    const info = try probeHeader(pgm_ok);
    try std.testing.expectEqual(@as(u16, 4), info.width);
    try std.testing.expectEqual(@as(u16, 2), info.height);
    var gray: [16]u8 = undefined;
    const img = try decodePgmToGray8(pgm_ok, &gray);
    try std.testing.expectEqual(@as(u8, 0x00), img.pixels[0]);
    try std.testing.expectEqual(@as(u8, 0xFF), img.pixels[3]);
    try std.testing.expectError(error.UnsupportedBitDepth, decodePgmToGray8("P5 2 2 65535\n12345678", &gray));

    // RA8FW-2423: 16x70000 tall webtoon PGM (> 65535 px height!) decodes viewport slice with tiny 256 B scratch!
    const alloc = std.testing.allocator;
    const tall_h: u32 = 70_000;
    const hdr_s = "P5\n16 70000\n255\n";
    const tall_pgm = try alloc.alloc(u8, hdr_s.len + 16 * tall_h);
    defer alloc.free(tall_pgm);
    @memcpy(tall_pgm[0..hdr_s.len], hdr_s);
    @memset(tall_pgm[hdr_s.len..], 30);
    @memset(tall_pgm[hdr_s.len + 68_000 * 16 .. hdr_s.len + 68_100 * 16], 240);

    const tall_info = try probeHeader(tall_pgm);
    try std.testing.expectEqual(@as(u32, 70_000), tall_info.heightPx());

    var fb: [16 * 10]u8 = @splat(0);
    var surf = ui_gfx.Surface.init(16, 10, &fb, .gray8);
    var tiny_scratch: [256]u8 = undefined;
    _ = try decodeImageToGray4(tall_pgm, &surf, surf.bounds(), &tiny_scratch, &.{}, .{
        .crop32 = .{ .x = 0, .y = 68_000, .w = 16, .h = 100 },
        .scale_mode = .stretch,
        .dither = .nearest,
    });
    try std.testing.expectEqual(@as(u8, 240), fb[0]);
    try std.testing.expectEqual(@as(u8, 240), fb[9 * 16 + 15]);
}

const TestBuf = struct {
    data: [4096]u8 = undefined,
    len: usize = 0,
    fn appendByte(self: *TestBuf, b: u8) void {
        self.data[self.len] = b;
        self.len += 1;
    }
    fn appendSlice(self: *TestBuf, s: []const u8) void {
        @memcpy(self.data[self.len .. self.len + s.len], s);
        self.len += s.len;
    }
    fn appendU16Be(self: *TestBuf, v: u16) void {
        std.mem.writeInt(u16, self.data[self.len..][0..2], v, .big);
        self.len += 2;
    }
    fn appendU32Be(self: *TestBuf, v: u32) void {
        std.mem.writeInt(u32, self.data[self.len..][0..4], v, .big);
        self.len += 4;
    }
    fn slice(self: *const TestBuf) []const u8 {
        return self.data[0..self.len];
    }
};

fn testAppendPngChunk(tb: *TestBuf, ctype: *const [4]u8, payload: []const u8) void {
    tb.appendU32Be(@intCast(payload.len));
    const crc_start = tb.len;
    tb.appendSlice(ctype);
    tb.appendSlice(payload);
    tb.appendU32Be(std.hash.Crc32.hash(tb.data[crc_start..tb.len]));
}

fn testMakeSyntheticPng(tb: *TestBuf, w: u16, h: u16, color_type: u8, bpp: u8, raw_pixels: []const u8, filters: []const u8, split_idat: bool, interlace: u8) void {
    tb.len = 0;
    tb.appendSlice(&PNG_SIG);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8] = 8;
    ihdr[9] = color_type;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = interlace;
    testAppendPngChunk(tb, "IHDR", &ihdr);

    const rb: usize = @as(usize, w) * @as(usize, bpp);
    const raw_sz: usize = @as(usize, h) * (1 + rb);
    var scan: [1024]u8 = undefined;
    for (0..h) |y| {
        const ft = filters[y % filters.len];
        const rs = y * (1 + rb);
        scan[rs] = ft;
        const cur = raw_pixels[y * rb .. (y + 1) * rb];
        const prev = if (y > 0) raw_pixels[(y - 1) * rb .. y * rb] else cur;
        for (0..rb) |i| {
            const l: u8 = if (i >= bpp) cur[i - bpp] else 0;
            const u: u8 = if (y > 0) prev[i] else 0;
            const ul: u8 = if (y > 0 and i >= bpp) prev[i - bpp] else 0;
            const pred: u8 = switch (ft) {
                0 => 0,
                1 => l,
                2 => u,
                3 => @intCast((@as(u16, l) + @as(u16, u)) >> 1),
                4 => blk: {
                    const p: i32 = @as(i32, l) + @as(i32, u) - @as(i32, ul);
                    const pa = @abs(p - l);
                    const pb = @abs(p - u);
                    const pc = @abs(p - ul);
                    break :blk if (pa <= pb and pa <= pc) l else if (pb <= pc) u else ul;
                },
                else => 0,
            };
            scan[rs + 1 + i] = cur[i] -% pred;
        }
    }

    var zbuf: [1100]u8 = undefined;
    zbuf[0] = 0x78;
    zbuf[1] = 0x01;
    zbuf[2] = 0x01;
    const n16: u16 = @intCast(raw_sz);
    std.mem.writeInt(u16, zbuf[3..5], n16, .little);
    std.mem.writeInt(u16, zbuf[5..7], ~n16, .little);
    @memcpy(zbuf[7 .. 7 + raw_sz], scan[0..raw_sz]);
    std.mem.writeInt(u32, zbuf[7 + raw_sz ..][0..4], std.hash.Adler32.hash(scan[0..raw_sz]), .big);
    const zlen = 11 + raw_sz;
    if (split_idat) {
        const mid = zlen / 2;
        testAppendPngChunk(tb, "IDAT", zbuf[0..mid]);
        testAppendPngChunk(tb, "IDAT", zbuf[mid..zlen]);
    } else {
        testAppendPngChunk(tb, "IDAT", zbuf[0..zlen]);
    }
    testAppendPngChunk(tb, "IEND", &.{});
}

test "PNG decoder supports gray/RGB/GA/RGBA, all filters, invalid depth/color rejection, and integrity checks" {
    var tb = TestBuf{};
    var dst: [256]u8 = undefined;
    var scratch: [1024]u8 = undefined;

    var gray_src: [8 * 5]u8 = undefined;
    for (&gray_src, 0..) |*p, i| p.* = @intCast((i * 29 + 11) & 0xFF);
    testMakeSyntheticPng(&tb, 8, 5, 0, 1, &gray_src, &.{ 0, 1, 2, 3, 4 }, true, 0);
    const g_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    try std.testing.expectEqualSlices(u8, &gray_src, g_img.pixels);

    var rgb_src: [4 * 4 * 3]u8 = undefined;
    for (0..16) |p| {
        rgb_src[p * 3 + 0] = @intCast((p * 17) & 0xFF);
        rgb_src[p * 3 + 1] = @intCast((p * 41 + 20) & 0xFF);
        rgb_src[p * 3 + 2] = @intCast((p * 73 + 5) & 0xFF);
    }
    testMakeSyntheticPng(&tb, 4, 4, 2, 3, &rgb_src, &.{ 1, 2, 3, 4 }, true, 0);
    const rgb_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    for (0..16) |p| {
        try std.testing.expectEqual(rgbToLuma(rgb_src[p * 3], rgb_src[p * 3 + 1], rgb_src[p * 3 + 2]), rgb_img.pixels[p]);
    }

    const ga_src = [_]u8{ 0, 255, 0, 0, 100, 128, 200, 255 };
    testMakeSyntheticPng(&tb, 2, 2, 4, 2, &ga_src, &.{ 1, 4 }, false, 0);
    const ga_img = try decodePngToGray8(tb.slice(), &dst, &scratch);
    try std.testing.expectEqual(@as(u8, 0), ga_img.pixels[0]);
    try std.testing.expectEqual(@as(u8, 255), ga_img.pixels[1]);
    try std.testing.expectEqual(blendOverWhite(100, 128), ga_img.pixels[2]);
    try std.testing.expectEqual(@as(u8, 200), ga_img.pixels[3]);

    // Invalid bit depth (3), invalid color type (5), bad interlace (2), missing PLTE, bad Adler32, bad CRC.
    testMakeSyntheticPng(&tb, 4, 4, 0, 1, gray_src[0..16], &.{0}, false, 0);
    tb.data[24] = 3;
    std.mem.writeInt(u32, tb.data[29..33], std.hash.Crc32.hash(tb.data[12..29]), .big);
    try std.testing.expectError(error.UnsupportedBitDepth, decodePngToGray8(tb.slice(), &dst, &scratch));

    tb.data[24] = 8;
    tb.data[25] = 5;
    std.mem.writeInt(u32, tb.data[29..33], std.hash.Crc32.hash(tb.data[12..29]), .big);
    try std.testing.expectError(error.UnsupportedColorSpace, decodePngToGray8(tb.slice(), &dst, &scratch));

    tb.data[25] = 3; // indexed without PLTE -> InvalidPng
    std.mem.writeInt(u32, tb.data[29..33], std.hash.Crc32.hash(tb.data[12..29]), .big);
    try std.testing.expectError(error.InvalidPng, decodePngToGray8(tb.slice(), &dst, &scratch));

    testMakeSyntheticPng(&tb, 4, 4, 0, 1, gray_src[0..16], &.{0}, false, 0);
    try std.testing.expectError(error.BufferTooSmall, decodePngToGray8(tb.slice(), &dst, scratch[0..8]));
    try std.testing.expectError(error.TruncatedInput, decodePngToGray8(tb.slice()[0 .. tb.len - 8], &dst, &scratch));
    const idat_len = readU32Be(tb.slice(), 33);
    const idat_crc_pos: usize = 33 + 8 + idat_len;
    tb.data[idat_crc_pos - 1] ^= 0x01;
    std.mem.writeInt(u32, tb.data[idat_crc_pos..][0..4], std.hash.Crc32.hash(tb.data[37..idat_crc_pos]), .big);
    try std.testing.expectError(error.InvalidDeflate, decodePngToGray8(tb.slice(), &dst, &scratch));
    tb.data[idat_crc_pos] ^= 0xFF;
    try std.testing.expectError(error.InvalidPng, decodePngToGray8(tb.slice(), &dst, &scratch));
}

test "JPEG rejects arithmetic SOF9, hierarchical SOF6, 5-comp, and truncated headers" {
    var dst: [256]u8 = undefined;
    const sof6 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC6, 0x00, 0x0B, 8, 0, 8, 0, 8, 1, 1, 0x11, 0, 0xFF, 0xD9 };
    try std.testing.expectError(error.UnsupportedProgressive, decodeJpegToGray8(&sof6, &dst));

    const sof9 = [_]u8{ 0xFF, 0xD8, 0xFF, 0xC9, 0x00, 0x0B, 8, 0, 8, 0, 8, 1, 1, 0x11, 0, 0xFF, 0xD9 };
    try std.testing.expectError(error.UnsupportedArithmetic, decodeJpegToGray8(&sof9, &dst));

    const comp5 = [_]u8{
        0xFF, 0xD8, 0xFF, 0xC0, 0x00, 0x17, 8, 0,    8, 0, 8,    5,
        1,    0x11, 0,    2,    0x11, 0,    3, 0x11, 0, 4, 0x11, 0,
        5,    0x11, 0,    0xFF, 0xD9,
    };
    try std.testing.expectError(error.UnsupportedColorSpace, decodeJpegToGray8(&comp5, &dst));
    try std.testing.expectError(error.TruncatedInput, decodeJpegToGray8(&.{ 0xFF, 0xD8, 0xFF, 0xC0, 0x00 }, &dst));
    try std.testing.expectError(error.InvalidJpeg, decodeJpegToGray8(&.{ 0x00, 0x00, 0x00, 0x00 }, &dst));
}

test "RTL/LTR manga spread compositing, inner gutter crop, and CbzPageLoaderHook streaming" {
    var p1_buf: [128]u8 = undefined;
    var p2_buf: [128]u8 = undefined;
    const hdr = "P5 10 10 255\n";
    @memcpy(p1_buf[0..hdr.len], hdr);
    @memcpy(p2_buf[0..hdr.len], hdr);
    for (0..10) |y| {
        for (0..10) |x| {
            p1_buf[hdr.len + y * 10 + x] = if (x < 2) 0 else 238;
            p2_buf[hdr.len + y * 10 + x] = if (x >= 8) 0 else 68;
        }
    }
    const p1 = p1_buf[0 .. hdr.len + 100];
    const p2 = p2_buf[0 .. hdr.len + 100];

    const MockArchive = struct {
        pages: [2][]const u8,
        calls: u32 = 0,
        fn readEntry(ctx: ?*anyopaque, offset: u64, size: u32, dst: []u8) DecodeError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            const idx: usize = @intCast(offset);
            if (idx >= self.pages.len) return error.IoFailed;
            const src = self.pages[idx];
            if (size != src.len or dst.len < src.len) return error.BufferTooSmall;
            @memcpy(dst[0..src.len], src);
            return dst[0..src.len];
        }
    };

    var mock = MockArchive{ .pages = .{ p1, p2 } };
    const hook = CbzPageLoaderHook{ .ctx = &mock, .read_entry = MockArchive.readEntry };

    var io_scratch: [256]u8 = undefined;
    var gray_scratch: [256]u8 = undefined;
    var dec_scratch: [256]u8 = undefined;
    var fb: [(40 * 20) / 2]u8 = undefined;
    var surf = ui_gfx.Surface.init(40, 20, &fb, .gray4);

    try loadAndCompositeSpread(
        hook,
        .{ .entry_offset = 0, .compressed_size = @intCast(p1.len) },
        .{ .entry_offset = 1, .compressed_size = @intCast(p2.len) },
        &surf,
        surf.bounds(),
        &io_scratch,
        &gray_scratch,
        &dec_scratch,
        .{ .rtl = true, .gutter_crop_pct = 20, .dither = .nearest },
    );
    try std.testing.expectEqual(@as(u32, 2), mock.calls);
    try std.testing.expectEqual(@as(u4, 4), surf.getPixel(10, 10).toGray4());
    try std.testing.expectEqual(@as(u4, 14), surf.getPixel(22, 10).toGray4());

    try compositeSpreadOrdered(p1, p2, &surf, surf.bounds(), &gray_scratch, &dec_scratch, .{ .rtl = false, .gutter_crop_pct = 0, .dither = .nearest });
    try std.testing.expectEqual(@as(u4, 14), surf.getPixel(14, 10).toGray4());
    try std.testing.expectEqual(@as(u4, 4), surf.getPixel(26, 10).toGray4());

    try std.testing.expectEqual(@as(usize, 776_128), eink_gray4_bytes);
    var out_buf: [(20 * 20) / 2]u8 = undefined;
    const decoded_info = try decodeImageToGray4Buffer(p1, &out_buf, 20, 20, &gray_scratch, &dec_scratch, .{ .dither = .bayer4x4 });
    try std.testing.expectEqual(ImageFormat.pgm, decoded_info.format);
    try std.testing.expectEqual(@as(u16, 10), decoded_info.width);
}
