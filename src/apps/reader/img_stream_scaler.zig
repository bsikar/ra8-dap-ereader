//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap streaming scanline viewport cropper, area/bilinear resampler, and
//! 4-bit E-Ink ditherer (Bayer 4x4, Floyd-Steinberg, Nearest). Uses compact
//! 32-bit 20.12 fixed-point coordinates (supporting up to 262,144 px height)
//! and O(dst_w) scratch RAM so tall webtoons and high-res manga scans render
//! without whole-image SDRAM buffers.

const std = @import("std");
const builtin = @import("builtin");
const ui_gfx = @import("ui_gfx");
const cbz_decoder = @import("cbz_decoder.zig");

pub const DecodeError = cbz_decoder.DecodeError;
pub const DecodeOptions = cbz_decoder.DecodeOptions;

pub const CropRect32 = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32 = 0,
    h: u32 = 0,
};

pub const fp_shift = 12;
pub const fp_one: u32 = 1 << fp_shift;

pub const SamplePlan32 = struct {
    out_rect: ui_gfx.Rect,
    min_x: u32,
    max_x: u32,
    min_y: u32,
    max_y: u32,
    src_x0_fp: u32,
    src_y0_fp: u32,
    step_x_fp: u32,
    step_y_fp: u32,
    downscale_x: bool,
    downscale_y: bool,
    vis_min_y: u32,
    vis_max_y: u32,
};

noinline fn mulDiv32R(a: u32, b: u32, d: u32, round: bool) u32 {
    if (d == 0) return 0;
    return @intCast((@as(u64, a) * @as(u64, b) + if (round) d / 2 else 0) / @as(u64, d));
}

pub fn mulDiv32(a: u32, b: u32, d: u32) u32 {
    return mulDiv32R(a, b, d, false);
}

fn scaleFit(num_a: u32, num_b: u32, den: u32, cap: u16) u16 {
    return @min(@as(u16, @intCast(@max(mulDiv32R(num_a, num_b, den, true), 1))), cap);
}

pub noinline fn buildSamplePlan32(src_w: u32, src_h: u32, dst_rect: ui_gfx.Rect, opts: DecodeOptions) DecodeError!SamplePlan32 {
    if (src_w == 0 or src_h == 0 or dst_rect.isEmpty()) return error.InvalidDimensions;
    const crop: CropRect32 = if (opts.crop32) |c32|
        c32
    else if (opts.crop) |c16|
        .{ .x = c16.x, .y = c16.y, .w = c16.w, .h = c16.h }
    else
        .{ .x = 0, .y = 0, .w = src_w, .h = src_h };

    if (crop.w == 0 or crop.h == 0) return error.InvalidCropRect;
    if (crop.x > src_w or crop.w > src_w - crop.x or crop.y > src_h or crop.h > src_h - crop.y) return error.InvalidCropRect;

    var sx0_fp: u32 = crop.x << fp_shift;
    var sy0_fp: u32 = crop.y << fp_shift;
    var sw_fp: u32 = crop.w << fp_shift;
    var sh_fp: u32 = crop.h << fp_shift;
    var out_rect = dst_rect;

    const zoom_pct: u32 = std.math.clamp(@as(u32, opts.zoom.scale_pct), 100, 400);
    if (zoom_pct > 100) {
        const vis_w_fp = @max(mulDiv32(sw_fp, 100, zoom_pct), fp_one);
        const vis_h_fp = @max(mulDiv32(sh_fp, 100, zoom_pct), fp_one);
        const max_px: u32 = @max((@as(u32, dst_rect.w) * zoom_pct) / 100, dst_rect.w) - dst_rect.w;
        const max_py: u32 = @max((@as(u32, dst_rect.h) * zoom_pct) / 100, dst_rect.h) - dst_rect.h;
        const px: u32 = @min(@as(u32, @intCast(@max(opts.zoom.pan_x, 0))), max_px);
        const py: u32 = @min(@as(u32, @intCast(@max(opts.zoom.pan_y, 0))), max_py);
        if (max_px > 0) sx0_fp +|= mulDiv32(sw_fp - vis_w_fp, px, max_px);
        if (max_py > 0) sy0_fp +|= mulDiv32(sh_fp - vis_h_fp, py, max_py);
        sw_fp = vis_w_fp;
        sh_fp = vis_h_fp;
    } else {
        const lhs = crop.w *| dst_rect.h;
        const rhs = @as(u32, dst_rect.w) *| crop.h;
        if (opts.scale_mode == .fit_contain) {
            if (lhs >= rhs) {
                const fh = scaleFit(dst_rect.w, crop.h, crop.w, dst_rect.h);
                out_rect = ui_gfx.Rect.init(dst_rect.x, dst_rect.y +| (dst_rect.h -| fh) / 2, dst_rect.w, fh);
            } else {
                const fw = scaleFit(dst_rect.h, crop.w, crop.h, dst_rect.w);
                out_rect = ui_gfx.Rect.init(dst_rect.x +| (dst_rect.w -| fw) / 2, dst_rect.y, fw, dst_rect.h);
            }
        } else if (opts.scale_mode == .fit_cover) {
            if (lhs > rhs) {
                const nsw = mulDiv32(sh_fp, dst_rect.w, dst_rect.h);
                sx0_fp +|= (sw_fp -| nsw) / 2;
                sw_fp = nsw;
            } else if (lhs < rhs) {
                const nsh = mulDiv32(sw_fp, dst_rect.h, dst_rect.w);
                sy0_fp +|= (sh_fp -| nsh) / 2;
                sh_fp = nsh;
            }
        } else if (opts.scale_mode == .fit_width) {
            const sh_u = mulDiv32(dst_rect.w, crop.h, crop.w);
            if (sh_u > dst_rect.h) {
                sh_fp = @min(sh_fp, @max(mulDiv32(sw_fp, dst_rect.h, dst_rect.w), fp_one));
            } else {
                out_rect = ui_gfx.Rect.init(dst_rect.x, dst_rect.y, dst_rect.w, @min(@as(u16, @intCast(@max(sh_u, 1))), dst_rect.h));
            }
        }
    }

    const step_x_fp: u32 = @max(sw_fp / out_rect.w, 1);
    const step_y_fp: u32 = @max(sh_fp / out_rect.h, 1);
    const max_y = crop.y + crop.h - 1;
    const ds_y = step_y_fp > fp_one;
    const last_off: u32 = @as(u32, out_rect.h - 1) * step_y_fp;
    const vis_min_y = std.math.clamp((if (ds_y) sy0_fp else (sy0_fp + (step_y_fp >> 1)) -| (fp_one >> 1)) >> fp_shift, crop.y, max_y);
    const vis_max_y = if (ds_y)
        std.math.clamp((sy0_fp +| last_off +| step_y_fp -| 1) >> fp_shift, vis_min_y, max_y)
    else
        @min(std.math.clamp(((sy0_fp +| last_off +| (step_y_fp >> 1)) -| (fp_one >> 1)) >> fp_shift, crop.y, max_y) + 1, max_y);

    return .{
        .out_rect = out_rect,
        .min_x = crop.x,
        .max_x = crop.x + crop.w - 1,
        .min_y = crop.y,
        .max_y = max_y,
        .src_x0_fp = sx0_fp,
        .src_y0_fp = sy0_fp,
        .step_x_fp = step_x_fp,
        .step_y_fp = step_y_fp,
        .downscale_x = step_x_fp > fp_one,
        .downscale_y = ds_y,
        .vis_min_y = vis_min_y,
        .vis_max_y = vis_max_y,
    };
}

noinline fn addErrClamp(cell: *i16, delta: i32) void {
    cell.* = @intCast(std.math.clamp(@as(i32, cell.*) + delta, -512, 512));
}

pub noinline fn buildCanonicalHuff(lens: []const u8, counts: *[16]u16, syms: []u16, check_over: bool) DecodeError!usize {
    @memset(counts, 0);
    var total: usize = 0;
    var space: i32 = 1;
    for (lens) |l| {
        if (l > 15) return error.InvalidDeflate;
        if (l > 0) {
            counts[l] += 1;
            total += 1;
        }
    }
    if (total == 0) return 0;
    var offsets: [16]u16 = @splat(0);
    var acc: u16 = 0;
    for (1..16) |l| {
        offsets[l] = acc;
        acc += counts[l];
        space = (space << 1) - @as(i32, counts[l]);
        if (check_over and space < 0) return error.InvalidDeflate;
    }
    if (syms.len < total) return error.BufferTooSmall;
    for (lens, 0..) |l, sym| {
        if (l > 0) {
            syms[offsets[l]] = @intCast(sym);
            offsets[l] += 1;
        }
    }
    return total;
}

pub fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a0 = @intFromPtr(a.ptr);
    const b0 = @intFromPtr(b.ptr);
    return a0 < b0 + b.len and b0 < a0 + a.len;
}

pub fn selectSafeScratch(src: []const u8, primary: []u8, secondary: []u8) []u8 {
    const p_ok = primary.len > 0 and !slicesOverlap(src, primary);
    const s_ok = secondary.len > 0 and !slicesOverlap(src, secondary);
    if (p_ok and s_ok) return if (primary.len >= secondary.len) primary else secondary;
    if (p_ok) return primary;
    if (s_ok) return secondary;
    return &.{};
}

pub const StreamingViewportSink = struct {
    src_w: u32 = 0,
    src_h: u32 = 0,
    dst: *ui_gfx.Surface,
    cl: ui_gfx.Rect,
    opts: DecodeOptions,
    plan: SamplePlan32,
    rotate_90: bool = false,
    empty: bool = false,

    acc_u32: []u32 = &.{},
    row_a: []u8 = &.{},
    row_b: []u8 = &.{},
    use_a_as_curr: bool = false,
    have_prev: bool = false,
    prev_sy: u32 = 0,
    curr_sy: u32 = 0,
    acc_rows: u32 = 0,
    cur_dy: u16 = 0,

    use_fs: bool = false,
    fs_cur: []i16 = &.{},
    fs_nxt: []i16 = &.{},
    rot_next_dx_plus1: u16 = 0,

    pub fn neededScratchBytes(out_w: u16, downscale_y: bool, rotate_90: bool) usize {
        if (rotate_90 or out_w == 0) return 0;
        const w: usize = out_w;
        return if (downscale_y) (w * 5 + 8) else (w * 2);
    }

    pub noinline fn initInto(
        self: *StreamingViewportSink,
        src_w: u32,
        src_h: u32,
        dst: *ui_gfx.Surface,
        dst_rect: ui_gfx.Rect,
        opts: DecodeOptions,
        scratch: []u8,
    ) DecodeError!void {
        if (src_w == 0 or src_h == 0) return error.InvalidDimensions;
        const cl = dst_rect.clamp(dst.width(), dst.height());
        if (cl.isEmpty()) {
            @memset(std.mem.asBytes(self), 0);
            self.empty = true;
            return;
        }
        const plan = try buildSamplePlan32(
            if (opts.rotate_90) src_h else src_w,
            if (opts.rotate_90) src_w else src_h,
            cl,
            opts,
        );
        try self.initWithPlan(src_w, src_h, dst, cl, plan, opts, scratch);
    }

    pub noinline fn initWithPlan(
        self: *StreamingViewportSink,
        src_w: u32,
        src_h: u32,
        dst: *ui_gfx.Surface,
        cl: ui_gfx.Rect,
        plan: SamplePlan32,
        opts: DecodeOptions,
        scratch: []u8,
    ) DecodeError!void {
        @memset(std.mem.asBytes(self), 0);
        self.src_w = src_w;
        self.src_h = src_h;
        self.dst = dst;
        self.cl = cl;
        self.opts = opts;
        const out = plan.out_rect;
        const use_fs = builtin.os.tag != .freestanding and !opts.rotate_90 and opts.dither == .floyd_steinberg and dst.format == .gray4;
        if (use_fs and (opts.fs_error_buf == null or opts.fs_error_buf.?.len < @as(usize, out.w) * 2)) return error.BufferTooSmall;
        self.plan = plan;
        self.rotate_90 = opts.rotate_90;
        self.use_fs = use_fs;
        self.rot_next_dx_plus1 = out.w;

        if (!opts.rotate_90) {
            const w: usize = out.w;
            if (plan.downscale_y) {
                const pad = (4 - (@intFromPtr(scratch.ptr) & 3)) & 3;
                if (pad + w * 5 > scratch.len) return error.BufferTooSmall;
                self.acc_u32 = std.mem.bytesAsSlice(u32, @as([]align(@alignOf(u32)) u8, @alignCast(scratch[pad .. pad + w * 4])));
                @memset(self.acc_u32, 0);
                self.row_a = scratch[pad + w * 4 .. pad + w * 5];
            } else {
                if (scratch.len < w * 2) return error.BufferTooSmall;
                self.row_a = scratch[0..w];
                self.row_b = scratch[w .. w * 2];
            }
            if (use_fs) {
                const eb = opts.fs_error_buf.?;
                self.fs_cur = eb[0..w];
                self.fs_nxt = eb[w .. w * 2];
                @memset(self.fs_cur, 0);
            }
        }
        if (out.w < self.cl.w or out.h < self.cl.h) {
            dst.fillRect(self.cl, ui_gfx.Color.fromGray4(opts.bg_gray4));
        }
        dst.markDirtyLocal(out);
    }

    pub fn init(src_w: u32, src_h: u32, dst: *ui_gfx.Surface, dst_rect: ui_gfx.Rect, opts: DecodeOptions, scratch: []u8) DecodeError!StreamingViewportSink {
        var s: StreamingViewportSink = undefined;
        try s.initInto(src_w, src_h, dst, dst_rect, opts, scratch);
        return s;
    }

    pub fn minSrcY(self: *const StreamingViewportSink) u32 {
        return if (self.empty or self.rotate_90) 0 else self.plan.vis_min_y;
    }

    pub fn maxSrcY(self: *const StreamingViewportSink) u32 {
        if (self.empty) return 0;
        return if (self.rotate_90) self.src_h -| 1 else self.plan.vis_max_y;
    }

    pub fn isFinished(self: *const StreamingViewportSink) bool {
        if (self.empty) return true;
        return if (self.rotate_90) self.rot_next_dx_plus1 == 0 else self.cur_dy >= self.plan.out_rect.h;
    }

    pub noinline fn writePixel(self: *StreamingViewportSink, px: u16, py: u16, luma: u8) void {
        const col: ui_gfx.Color = if (self.dst.format != .gray8 and self.opts.dither == .bayer4x4)
            ui_gfx.Color.fromGray4(ui_gfx.bayerGray4(px, py, luma))
        else
            ui_gfx.Color.fromGray8(luma);
        self.dst.setPixelUncheckedDirty(px, py, col);
    }

    pub noinline fn scatterPixel(self: *StreamingViewportSink, sx: u32, sy: u32, luma: u8) void {
        if (self.empty) return;
        const plan = self.plan;
        if (sx < plan.min_x or sx > plan.max_x or sy < plan.min_y or sy > plan.max_y) return;
        const out = plan.out_rect;
        const dx_u = ((sx << fp_shift) -| plan.src_x0_fp) / plan.step_x_fp;
        const dy_u = ((sy << fp_shift) -| plan.src_y0_fp) / plan.step_y_fp;
        if (dx_u >= out.w or dy_u >= out.h) return;
        self.writePixel(out.x +| @as(u16, @intCast(dx_u)), out.y +| @as(u16, @intCast(dy_u)), luma);
    }

    noinline fn sampleRowHorizontal(self: *const StreamingViewportSink, src_row: []const u8, out_row: []u8) void {
        const plan = self.plan;
        const w: usize = plan.out_rect.w;
        if (plan.downscale_x) {
            var fx0: u32 = plan.src_x0_fp;
            for (0..w) |dx| {
                const x0 = std.math.clamp(fx0 >> fp_shift, plan.min_x, plan.max_x);
                const x1 = std.math.clamp((fx0 +| plan.step_x_fp -| 1) >> fp_shift, x0, plan.max_x);
                fx0 +|= plan.step_x_fp;
                var sum: u32 = 0;
                var sx: u32 = x0;
                while (sx <= x1) : (sx += 1) sum += src_row[sx];
                const cnt: u32 = x1 - x0 + 1;
                out_row[dx] = @intCast((sum + cnt / 2) / cnt);
            }
        } else {
            const half: u32 = fp_one >> 1;
            var ax: u32 = plan.src_x0_fp +| (plan.step_x_fp >> 1);
            for (0..w) |dx| {
                const px_fp = ax -| half;
                ax +|= plan.step_x_fp;
                const x0 = std.math.clamp(px_fp >> fp_shift, plan.min_x, plan.max_x);
                const x1 = @min(x0 + 1, plan.max_x);
                const fx: u32 = (px_fp >> 4) & 0xFF;
                out_row[dx] = @intCast((@as(u32, src_row[x0]) * (256 - fx) + @as(u32, src_row[x1]) * fx + 128) >> 8);
            }
        }
    }

    noinline fn emitBlendedRow(self: *StreamingViewportSink, dy: u16, top: []const u8, bot: []const u8, fy: u32) void {
        const out = self.plan.out_rect;
        const py = out.y +| dy;
        if (self.dst.format == .gray8 and self.dst.pixels != null) {
            const fb = self.dst.pixels.?;
            const gx0: usize = @as(usize, self.dst.clip.x) + out.x;
            const gy: usize = @as(usize, self.dst.clip.y) + py;
            if (gy < self.dst.fb_h and gx0 < self.dst.fb_w) {
                const cw: usize = @min(@as(usize, out.w), self.dst.fb_w - gx0);
                const row_off = gy * self.dst.stride_bytes + gx0;
                if (row_off + cw <= fb.len) {
                    if (fy == 0) {
                        @memcpy(fb[row_off .. row_off + cw], top[0..cw]);
                    } else {
                        const inv = 256 - fy;
                        for (0..cw) |dx| {
                            fb[row_off + dx] = @intCast((@as(u32, top[dx]) * inv + @as(u32, bot[dx]) * fy + 128) >> 8);
                        }
                    }
                    return;
                }
            }
        }
        if (builtin.os.tag != .freestanding and self.use_fs) @memset(self.fs_nxt, 0);
        for (0..out.w) |dx_u| {
            const dx: u16 = @intCast(dx_u);
            const s_luma: u8 = if (fy == 0) top[dx] else @intCast((@as(u32, top[dx]) * (256 - fy) + @as(u32, bot[dx]) * fy + 128) >> 8);
            if (builtin.os.tag != .freestanding and self.use_fs) {
                const val: i32 = std.math.clamp(@as(i32, s_luma) + self.fs_cur[dx], 0, 255);
                const q4: u4 = @intCast((@as(u32, @intCast(val)) * 15 + 127) / 255);
                const diff: i32 = val - @as(i32, q4) * 17;
                const e7 = @divTrunc(diff * 7, 16);
                const e3 = @divTrunc(diff * 3, 16);
                const e5 = @divTrunc(diff * 5, 16);
                if (dx + 1 < out.w) addErrClamp(&self.fs_cur[dx + 1], e7);
                if (dx > 0) addErrClamp(&self.fs_nxt[dx - 1], e3);
                addErrClamp(&self.fs_nxt[dx], e5);
                if (dx + 1 < out.w) addErrClamp(&self.fs_nxt[dx + 1], diff - e7 - e3 - e5);
                self.dst.setPixelUncheckedDirty(out.x +| dx, py, ui_gfx.Color.fromGray4(q4));
            } else {
                self.writePixel(out.x +| dx, py, s_luma);
            }
        }
        if (builtin.os.tag != .freestanding and self.use_fs) std.mem.swap([]i16, &self.fs_cur, &self.fs_nxt);
    }

    pub noinline fn pushRow(self: *StreamingViewportSink, sy: u32, row: []const u8) bool {
        if (self.empty) return true;
        const plan = self.plan;
        const out = plan.out_rect;
        if (self.rotate_90) {
            while (self.rot_next_dx_plus1 > 0) {
                const dx: u16 = self.rot_next_dx_plus1 - 1;
                const lx = @min((plan.src_x0_fp +| @as(u32, dx) * plan.step_x_fp) >> fp_shift, self.src_h - 1);
                if ((self.src_h - 1) - lx > sy) break;
                if ((self.src_h - 1) - lx == sy) {
                    var ly_fp = plan.src_y0_fp;
                    for (0..out.h) |dy_u| {
                        self.writePixel(out.x +| dx, out.y +| @as(u16, @intCast(dy_u)), row[@min(ly_fp >> fp_shift, self.src_w - 1)]);
                        ly_fp +|= plan.step_y_fp;
                    }
                }
                self.rot_next_dx_plus1 -= 1;
            }
            return self.rot_next_dx_plus1 == 0;
        }
        if (self.cur_dy >= out.h) return true;
        if (sy < plan.vis_min_y) return false;
        if (sy > plan.vis_max_y) return true;

        if (plan.downscale_y) {
            var sampled = false;
            while (self.cur_dy < out.h) {
                const fy0 = plan.src_y0_fp +| @as(u32, self.cur_dy) * plan.step_y_fp;
                const y0 = std.math.clamp(fy0 >> fp_shift, plan.min_y, plan.max_y);
                const y1 = std.math.clamp((fy0 +| plan.step_y_fp -| 1) >> fp_shift, y0, plan.max_y);
                if (sy < y0) break;
                if (sy <= y1) {
                    if (!sampled) {
                        self.sampleRowHorizontal(row, self.row_a);
                        sampled = true;
                    }
                    for (0..out.w) |dx| self.acc_u32[dx] += self.row_a[dx];
                    self.acc_rows += 1;
                    if (sy == y1) {
                        const cnt = @max(self.acc_rows, 1);
                        for (0..out.w) |dx| {
                            self.row_a[dx] = @intCast((self.acc_u32[dx] + cnt / 2) / cnt);
                            self.acc_u32[dx] = 0;
                        }
                        self.emitBlendedRow(self.cur_dy, self.row_a, self.row_a, 0);
                        self.acc_rows = 0;
                        self.cur_dy += 1;
                        sampled = false;
                        continue;
                    }
                    break;
                }
                self.cur_dy += 1;
            }
            return self.cur_dy >= out.h;
        }

        self.use_a_as_curr = !self.use_a_as_curr;
        if (sy > plan.vis_min_y) {
            self.have_prev = true;
            self.prev_sy = self.curr_sy;
        }
        self.curr_sy = sy;
        const curr = if (self.use_a_as_curr) self.row_a else self.row_b;
        const prev = if (self.use_a_as_curr) self.row_b else self.row_a;
        self.sampleRowHorizontal(row, curr);

        const half: u32 = fp_one >> 1;
        while (self.cur_dy < out.h) {
            const py_fp = (plan.src_y0_fp +| @as(u32, self.cur_dy) * plan.step_y_fp +| (plan.step_y_fp >> 1)) -| half;
            const y0 = std.math.clamp(py_fp >> fp_shift, plan.min_y, plan.max_y);
            const y1 = @min(y0 + 1, plan.max_y);
            if (y1 > sy) break;
            const fy: u32 = (py_fp >> 4) & 0xFF;
            const blend = (y0 != sy and self.have_prev and y0 == self.prev_sy and y1 == sy);
            const top = if (y0 == sy or !self.have_prev) curr else prev;
            self.emitBlendedRow(self.cur_dy, top, if (blend) curr else top, if (blend) fy else 0);
            self.cur_dy += 1;
        }
        return self.cur_dy >= out.h;
    }
};

test "StreamingViewportSink handles 800x40000 tall webtoon viewport crop with < 8 KiB scratch and early stop" {
    var fb: [100 * 50]u8 = @splat(0);
    var surf = ui_gfx.Surface.init(100, 50, &fb, .gray8);
    var scratch: [4096]u8 = undefined;

    var sink = try StreamingViewportSink.init(800, 40_000, &surf, surf.bounds(), .{
        .crop32 = .{ .x = 0, .y = 20_000, .w = 800, .h = 100 },
        .scale_mode = .stretch,
        .dither = .nearest,
    }, &scratch);

    try std.testing.expectEqual(@as(u32, 20_000), sink.minSrcY());
    try std.testing.expectEqual(@as(u32, 20_099), sink.maxSrcY());

    var row_buf: [800]u8 = undefined;
    var rows_pushed: u32 = 0;
    var sy: u32 = 20_000;
    while (sy < 40_000) : (sy += 1) {
        const val: u8 = if (sy < 20_050) 40 else 200;
        @memset(&row_buf, val);
        rows_pushed += 1;
        if (sink.pushRow(sy, &row_buf)) break;
    }
    try std.testing.expectEqual(@as(u32, 100), rows_pushed);
    try std.testing.expect(sink.isFinished());
    try std.testing.expectEqual(@as(u8, 40), fb[0]);
    try std.testing.expectEqual(@as(u8, 40), fb[24 * 100 + 50]);
    try std.testing.expectEqual(@as(u8, 200), fb[25 * 100 + 50]);
    try std.testing.expectEqual(@as(u8, 200), fb[49 * 100 + 99]);
}

test "StreamingViewportSink downscale and upscale match exact area and bilinear reference" {
    var fb: [4 * 4]u8 = @splat(0);
    var surf = ui_gfx.Surface.init(4, 4, &fb, .gray8);
    var scratch: [256]u8 = undefined;
    var sink = try StreamingViewportSink.init(8, 8, &surf, surf.bounds(), .{ .scale_mode = .stretch }, &scratch);
    var row: [8]u8 = undefined;
    for (0..8) |y| {
        for (0..8) |x| row[x] = if (((x + y) & 1) == 0) 0 else 255;
        _ = sink.pushRow(@intCast(y), &row);
    }
    for (fb) |px| try std.testing.expectEqual(@as(u8, 128), px);

    var up_fb: [4 * 4]u8 = @splat(0);
    var up_surf = ui_gfx.Surface.init(4, 4, &up_fb, .gray8);
    var up_sink = try StreamingViewportSink.init(2, 2, &up_surf, up_surf.bounds(), .{ .scale_mode = .stretch }, &scratch);
    _ = up_sink.pushRow(0, &.{ 0, 200 });
    _ = up_sink.pushRow(1, &.{ 100, 255 });
    try std.testing.expect(up_sink.isFinished());
    try std.testing.expectEqual(@as(u8, 0), up_fb[0]);
    try std.testing.expectEqual(@as(u8, 200), up_fb[3]);
    try std.testing.expectEqual(@as(u8, 100), up_fb[12]);
    try std.testing.expectEqual(@as(u8, 255), up_fb[15]);
}
