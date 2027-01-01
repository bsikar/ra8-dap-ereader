//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware Camera Bridge for `RA8FW-2441` and `RA8FW-2442`:
//! - Drives `TPS61052 @ 0x33` flash/torch (`<= 150 mA` torch, `<= 300 mA` strobe)
//! - Drives `DW9807 @ 0x0C` 10-bit VCM autofocus sweep over `IIC1_CAM`
//! - Applies `IMX708 @ 0x1A` coarse exposure/analog gain (`0x0202..0x0205`) for EV bias
//! - Performs resolution-accurate capture (`1536x864`, `2304x1296`, `4608x2592` on Rev 1.1
//!   MIPI CSI-2/VIN0 silicon; honest `224x224` on CEU emulator bridge) with EV bias and
//!   spectral monochrome filters baked directly into saved JFIF JPEGs and true gallery dims.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const board = @import("board");
const camera = @import("root.zig");
const board_controls = @import("../../hw_board_controls.zig");
const media_hooks = @import("../../hw_media_hooks.zig");

pub const use_emu_camera_bridge: bool = build_options.emu_bridges;
const sdram_cam_base: usize = board.linker_contract.sdram_camera_capture.base;
const sdram_cam_size: usize = board.linker_contract.sdram_camera_capture.size;

pub const CaptureDims = struct {
    width: u16,
    height: u16,
    binned: bool,
};

/// Select honest capture dimensions supported by the active hardware transport.
pub fn selectCaptureDims(req_res: camera.CaptureResolution, emu_bridge: bool) CaptureDims {
    if (emu_bridge) {
        return .{
            .width = board.camera_ceu_driver.preview_width,
            .height = board.camera_ceu_driver.preview_height,
            .binned = true,
        };
    }
    const w = req_res.width();
    const h = req_res.height();
    const raw_bytes = @as(usize, w) * @as(usize, h);
    if (raw_bytes + 2 * 1024 * 1024 <= sdram_cam_size) {
        return .{ .width = w, .height = h, .binned = (req_res != .full_4608x2592) };
    }
    return .{
        .width = camera.CaptureResolution.hd_2304x1296.width(),
        .height = camera.CaptureResolution.hd_2304x1296.height(),
        .binned = true,
    };
}

/// Write `DW9807 @ 0x0C` power/control register (`0x02`: `0x00` active, `0x01` power-down).
pub fn writeDw9807Active(bus: board.camera_ceu_driver.I2cTransport, active: bool) bool {
    const regs = board.camera_ceu_driver.dw9807_regs;
    bus.write(regs.address, &.{ regs.reg_control, if (active) 0x00 else 0x01 }) catch return false;
    return true;
}

/// Write `DW9807 @ 0x0C` 10-bit VCM DAC code (`0..1023`) to registers `0x03..0x04`.
pub fn writeDw9807Position(bus: board.camera_ceu_driver.I2cTransport, code: u10) bool {
    const regs = board.camera_ceu_driver.dw9807_regs;
    const msb: u8 = @intCast((code >> 8) & 0x03);
    const lsb: u8 = @intCast(code & 0xFF);
    bus.write(regs.address, &.{ regs.reg_vcm_msb, msb, lsb }) catch return false;
    return true;
}

/// Write `IMX708 @ 0x1A` coarse exposure (`0x0202..0x0203`) and analog gain (`0x0204..0x0205`).
pub fn writeImx708ExposureGain(
    bus: board.camera_ceu_driver.I2cTransport,
    exposure_lines: u16,
    ana_gain_milli: u32,
) bool {
    const imx = board.camera_mipi_vin.imx708;
    const exp_tx = [4]u8{
        @truncate(imx.reg_coarse_exp_hi >> 8),
        @truncate(imx.reg_coarse_exp_hi & 0xFF),
        @truncate(exposure_lines >> 8),
        @truncate(exposure_lines & 0xFF),
    };
    bus.write(imx.address, &exp_tx) catch return false;

    const denom: u32 = @max(ana_gain_milli, 1000);
    const inv: u32 = (1024 * 1000) / denom;
    const gain_code: u16 = @intCast(@min(1024 -| inv, 978));
    const gain_tx = [4]u8{
        @truncate(imx.reg_ana_gain_hi >> 8),
        @truncate(imx.reg_ana_gain_hi & 0xFF),
        @truncate(gain_code >> 8),
        @truncate(gain_code & 0xFF),
    };
    bus.write(imx.address, &gain_tx) catch return false;
    return true;
}

/// Apply EV bias + monochrome filter to `raw8` in-place and encode a baseline JFIF JPEG (`SOF0`).
pub fn encodeFilteredBayer8ToJpeg(
    raw8: []u8,
    width: usize,
    height: usize,
    ev_thirds: i8,
    mono_filter: camera.MonoFilter,
    quality: u8,
    out_buf: []u8,
) board.cam_color_jpeg.JpegError!usize {
    const is_mono = camera.filter_isp.applyEvAndFilterToRggb8InPlace(raw8, width, height, ev_thirds, mono_filter);
    const isp: board.cam_color_jpeg.IspConfig = if (is_mono) .{
        .pattern = .rggb,
        .enable_awb = false,
        .ccm_q10 = board.cam_color_jpeg.ccm_identity_q10,
        .enable_gamma = false,
    } else .{
        .pattern = .rggb,
        .enable_awb = true,
        .ccm_q10 = board.cam_color_jpeg.ccm_srgb_default_q10,
        .enable_gamma = true,
    };
    return board.cam_color_jpeg.demosaicAndEncodeJpeg(raw8, width, height, isp, quality, out_buf);
}

/// Binds live `TPS61052`, `DW9807`, `IMX708` EV, and high-res filtered JPEG capture hooks
/// onto `sys.camera_app.inner` without modifying `src/hw_services*.zig` or `src/hw_media_hooks.zig`.
pub fn CameraHwBridge(comptime Sys: type) type {
    return struct {
        pub fn attach(sys: *Sys) void {
            sys.camera_app.inner.attachFlashHook(.{
                .ctx = @ptrCast(sys),
                .set_flash_fn = onSetFlash,
            });
            sys.camera_app.inner.attachVcmHook(.{
                .ctx = @ptrCast(sys),
                .set_active_fn = onSetVcmActive,
                .set_dac_fn = onSetVcmDac,
            });
            sys.camera_app.inner.attachAeHook(.{
                .ctx = @ptrCast(sys),
                .apply_ev_fn = onApplyEv,
            });
            if (sys.hw_services.attached) {
                sys.camera_app.inner.gal.attachCaptureSink(.{
                    .ctx = @ptrCast(sys),
                    .write_fn = onCaptureSinkWrite,
                });
                sys.camera_app.inner.attachPageLoader(.{
                    .ctx = @ptrCast(sys),
                    .load_page_fn = onLoadGalleryPage,
                });
                sys.camera_app.inner.attachPhotoRename(.{
                    .ctx = @ptrCast(sys),
                    .rename_photo_fn = onRenamePhoto,
                });
                sys.camera_app.inner.attachPhotoNote(.{
                    .ctx = @ptrCast(sys),
                    .attach_note_fn = onAttachNote,
                });
            }
        }

        fn onSetFlash(raw: ?*anyopaque, mode: camera.FlashHwMode, requested_ma: u16, strobe_high: bool) bool {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return false));
            if (!sys.hw_services.attached) return false;
            const hw_mode: board_controls.FlashMode = switch (mode) {
                .shutdown => .shutdown,
                .torch => .torch,
                .flash_strobe => .flash,
            };
            return board_controls.setCameraFlash(sys.hw_services.mmio, hw_mode, requested_ma, strobe_high);
        }

        fn onSetVcmActive(raw: ?*anyopaque, active: bool) bool {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return false));
            if (!sys.hw_services.attached or !sys.hw_services.cam_ready) return false;
            const bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&sys.hw_services.cam_riic);
            return writeDw9807Active(bus, active);
        }

        fn onSetVcmDac(raw: ?*anyopaque, dac_code: u10) bool {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return false));
            if (!sys.hw_services.attached or !sys.hw_services.cam_ready) return false;
            const bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&sys.hw_services.cam_riic);
            return writeDw9807Position(bus, dac_code);
        }

        fn onApplyEv(raw: ?*anyopaque, _: i8, exposure_lines: u16, ana_gain_milli: u32) bool {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return false));
            if (!sys.hw_services.attached or !sys.hw_services.cam_ready) return false;
            const bus = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&sys.hw_services.cam_riic);
            return writeImx708ExposureGain(bus, exposure_lines, ana_gain_milli);
        }

        fn onCaptureSinkWrite(
            raw: ?*anyopaque,
            req: camera.gallery.CaptureRequest,
        ) camera.gallery.CaptureError!u32 {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return error.CaptureUnavailable));
            const hws = &sys.hw_services;
            if (!hws.attached or !hws.sd_svc.isMounted()) return error.SdNotMounted;
            const cam = &sys.camera_app.inner;
            if (!cam.has_preview or !hws.cam_has_raw_bayer) return error.CaptureUnavailable;
            if (builtin.os.tag != .freestanding) return error.CaptureUnavailable;

            const dims = selectCaptureDims(req.resolution, use_emu_camera_bridge);
            const raw_ptr: [*]u8 = @ptrFromInt(sdram_cam_base);
            var actual_w: u16 = board.camera_ceu_driver.preview_width;
            var actual_h: u16 = board.camera_ceu_driver.preview_height;

            if (comptime !use_emu_camera_bridge) {
                const cam_i2c = board.camera_ceu_driver.I2cTransport.fromHardwareRiic(&hws.cam_riic);
                hws.cam_drv.i2c_bus = cam_i2c;
                defer {
                    _ = hws.cam_drv.configurePipeline(.{
                        .lanes = 2,
                        .csi_data_type = board.camera_mipi_vin.vin0.csi_dt_raw8,
                        .width = board.camera_ceu_driver.preview_width,
                        .height = board.camera_ceu_driver.preview_height,
                        .stride_px = board.camera_ceu_driver.preview_width,
                        .mb1_addr = @intCast(sdram_cam_base),
                        .bypass_csc = true,
                        .continuous = false,
                        .poll_limit = 2_000_000,
                    }) catch {};
                    _ = hws.cam_drv.initImx708Sccb(
                        board.camera_ceu_driver.preview_width,
                        board.camera_ceu_driver.preview_height,
                        true,
                    ) catch {};
                }
                const hi_ok = blk: {
                    hws.cam_drv.configurePipeline(.{
                        .lanes = 2,
                        .csi_data_type = board.camera_mipi_vin.vin0.csi_dt_raw8,
                        .width = dims.width,
                        .height = dims.height,
                        .stride_px = dims.width,
                        .mb1_addr = @intCast(sdram_cam_base),
                        .bypass_csc = true,
                        .continuous = false,
                        .poll_limit = 2_000_000,
                    }) catch break :blk false;
                    hws.cam_drv.initImx708Sccb(dims.width, dims.height, dims.binned) catch break :blk false;
                    const ae = camera.filter_isp.computeEvAeParams(cam.previewMeanLuma(), req.ev_thirds);
                    _ = writeImx708ExposureGain(cam_i2c, ae.exposure_lines, ae.ana_gain_milli);
                    const v = board.camera_mipi_vin.vin0;
                    hws.mmio.write32(v.base_addr + v.off_ints, v.int_w1c_mask);
                    hws.cam_drv.startCapture(true) catch break :blk false;
                    defer hws.cam_drv.stopCapture(65_536) catch {};
                    var polled: u32 = 0;
                    while (polled < 2_000_000) : (polled += 1) {
                        const ints = hws.mmio.read32(v.base_addr + v.off_ints);
                        if ((ints & v.int_axi_err) != 0) break :blk false;
                        if ((ints & (v.int_fme | v.int_eof)) != 0) break :blk true;
                    }
                    break :blk false;
                };
                if (hi_ok) {
                    actual_w = dims.width;
                    actual_h = dims.height;
                }
            }

            var capture_bytes: usize = @as(usize, actual_w) * @as(usize, actual_h);
            if (req.zoom_permille > 1000) {
                const cropped = camera.gallery_tools.cropRggbBayerInPlace(
                    raw_ptr[0..capture_bytes],
                    actual_w,
                    actual_h,
                    req.zoom_permille,
                );
                actual_w = cropped.w;
                actual_h = cropped.h;
                capture_bytes = @as(usize, actual_w) * @as(usize, actual_h);
            }
            const tail_off = std.mem.alignForward(usize, capture_bytes, 64);
            const jpg_buf: []u8 = if (tail_off < sdram_cam_size and (sdram_cam_size - tail_off) >= 256 * 1024)
                raw_ptr[tail_off..sdram_cam_size]
            else
                media_hooks.camJpegScratchBuf();
            if (jpg_buf.len == 0) return error.CaptureUnavailable;

            const jpg_len = encodeFilteredBayer8ToJpeg(
                raw_ptr[0..capture_bytes],
                actual_w,
                actual_h,
                req.ev_thirds,
                req.mono_filter,
                85,
                jpg_buf,
            ) catch return error.CaptureUnavailable;

            hws.rebindIoPtrs();
            const kb = hws.sd_svc.saveCameraJpg(req.path, jpg_buf[0..jpg_len]) catch |err| switch (err) {
                error.CardNotPresent, error.NotMounted, error.HotEjectLatched => return error.SdNotMounted,
                error.DiskFull, error.DirectoryFull => return error.StorageFull,
                else => return error.CaptureUnavailable,
            };

            if (req.out_actual_width) |w_out| w_out.* = actual_w;
            if (req.out_actual_height) |h_out| h_out.* = actual_h;

            hws.cam_captures_saved +|= 1;
            hws.sd_photos_count +|= 1;
            hws.sd_saves_count +|= 1;
            if (hws.launcher_app_ptr) |lapp| {
                var nbuf: [12]u8 = undefined;
                const fname = board.sd_storage.normalizeCameraPhotoName(req.path, &nbuf);
                lapp.recent_feed.record(.photo_capture, "camera", fname, "Saved to SD", req.timestamp_s);
                hws.persistRecentState(lapp);
            }
            if (hws.settings_app_ptr) |sapp| hws.applySettingsStorage(sapp);
            return kb;
        }

        fn onLoadGalleryPage(
            raw: ?*anyopaque,
            offset: usize,
            out: []camera.PhotoEntry,
        ) anyerror!camera.PhotoPageResult {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            const hws = &sys.hw_services;
            if (!hws.attached or !hws.sd_svc.isMounted()) return error.SdNotMounted;
            hws.rebindIoPtrs();

            // Use non-aliasing SDRAM JPEG scratch (128 KiB -> >1500 entries) when freestanding,
            // or a bounded stack buffer on host, to index well beyond 64 photos on microSD.
            const EntryT = board.sd_storage.MediaEntry;
            var host_list: if (builtin.os.tag == .freestanding) [0]EntryT else [256]EntryT = undefined;
            const scratch_items: []EntryT = if (builtin.os.tag == .freestanding) blk: {
                const jbuf = media_hooks.camJpegScratchBuf();
                const lim = (jbuf.len / @sizeOf(EntryT)) * @sizeOf(EntryT);
                const aligned: []align(@alignOf(EntryT)) u8 = @alignCast(jbuf[0..lim]);
                break :blk std.mem.bytesAsSlice(EntryT, aligned);
            } else host_list[0..];

            const items = try hws.sd_svc.listCamera(scratch_items);
            var max_id: u32 = 0;
            for (items, 0..) |it, i| {
                const pid = media_hooks.parseImgId(it.name()) orelse @as(u32, @intCast(i + 1));
                if (pid > max_id) max_id = pid;
            }
            var loaded: usize = 0;
            if (offset < items.len) {
                const slice = items[offset..];
                const lim = @min(slice.len, out.len);
                for (slice[0..lim], 0..) |it, idx| {
                    const nm = it.name();
                    var pbuf: [camera.gallery.max_path_len]u8 = @splat(0);
                    const full = media_hooks.joinDirAndFile(&pbuf, board.sd_storage.dir_camera, nm) orelse continue;
                    const pid = media_hooks.parseImgId(nm) orelse @as(u32, @intCast(offset + idx + 1));
                    var entry = camera.PhotoEntry{
                        .id = pid,
                        .path_len = @intCast(full.len),
                        .size_kb = media_hooks.bytesToKbCeil(it.file_size),
                    };
                    @memcpy(entry.path_buf[0..full.len], full);
                    out[loaded] = entry;
                    loaded += 1;
                }
            }
            return .{ .loaded = loaded, .total_count = items.len, .max_id = max_id };
        }

        fn onRenamePhoto(raw: ?*anyopaque, old_path: []const u8, new_name: []const u8) anyerror!void {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            const hws = &sys.hw_services;
            if (!hws.attached or !hws.sd_svc.isMounted()) return error.SdNotMounted;
            hws.rebindIoPtrs();
            const slash = std.mem.lastIndexOfScalar(u8, old_path, '/');
            const dir = if (slash) |idx| (if (idx == 0) "/" else old_path[0..idx]) else board.sd_storage.dir_camera;
            const old_name = if (slash) |idx| old_path[idx + 1 ..] else old_path;
            const fhook = sys.wavec_hooks.files_backend.hook();
            const ren_fn = fhook.rename orelse return error.RenameUnavailable;
            try ren_fn(fhook.ctx, dir, old_name, new_name);
        }

        fn onAttachNote(raw: ?*anyopaque, photo_path: []const u8, caption: []const u8) anyerror!void {
            const sys: *Sys = @ptrCast(@alignCast(raw orelse return error.NotMounted));
            const hws = &sys.hw_services;
            if (!hws.attached or !hws.sd_svc.isMounted()) return error.SdNotMounted;
            hws.rebindIoPtrs();

            var note_buf: [2048]u8 = undefined;
            var cur_len: usize = 0;
            if (hws.sd_svc.readFile("/NOTES/CAM_NOTE.TXT", note_buf[0 .. note_buf.len - 256])) |rn| {
                cur_len = rn;
            } else |_| {}
            var sw = @import("ui_gfx").fmt.SliceWriter.init(note_buf[cur_len..]);
            sw.writeSlice("PHOTO: ");
            sw.writeSlice(photo_path);
            if (caption.len > 0) {
                sw.writeSlice(" | ");
                sw.writeSlice(caption);
            }
            sw.writeByte('\n');
            const total_len = cur_len + sw.written().len;
            _ = hws.sd_svc.ensureDir("/NOTES") catch {};
            _ = hws.sd_svc.writeFileAtomic("/NOTES", "CAM_NOTE.TXT", note_buf[0..total_len]) catch |err| return err;
            hws.sd_saves_count +|= 1;
        }
    };
}

test "RA8FW-2442: selectCaptureDims respects 1.3/3/12 MP on silicon and honest 224x224 on CEU bridge" {
    const s1 = selectCaptureDims(.binned_1536x864, false);
    try std.testing.expectEqual(@as(u16, 1536), s1.width);
    try std.testing.expectEqual(@as(u16, 864), s1.height);
    try std.testing.expect(s1.binned);

    const s3 = selectCaptureDims(.hd_2304x1296, false);
    try std.testing.expectEqual(@as(u16, 2304), s3.width);
    try std.testing.expectEqual(@as(u16, 1296), s3.height);

    const s12 = selectCaptureDims(.full_4608x2592, false);
    try std.testing.expectEqual(@as(u16, 4608), s12.width);
    try std.testing.expectEqual(@as(u16, 2592), s12.height);
    try std.testing.expect(!s12.binned);

    const emu = selectCaptureDims(.full_4608x2592, true);
    try std.testing.expectEqual(board.camera_ceu_driver.preview_width, emu.width);
    try std.testing.expectEqual(board.camera_ceu_driver.preview_height, emu.height);
}

test "RA8FW-2442: encodeFilteredBayer8ToJpeg bakes EV bias and mono filter into real JFIF SOF0 output" {
    const w: usize = 32;
    const h: usize = 24;
    var raw_std: [w * h]u8 = undefined;
    var raw_red: [w * h]u8 = undefined;
    var raw_ev: [w * h]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            const v: u8 = if ((y & 1) == 0 and (x & 1) == 0) 200 else if ((y & 1) == 1 and (x & 1) == 1) 40 else 90;
            raw_std[y * w + x] = v;
            raw_red[y * w + x] = v;
            raw_ev[y * w + x] = v;
        }
    }
    var jpg_std: [16 * 1024]u8 = undefined;
    var jpg_red: [16 * 1024]u8 = undefined;
    var jpg_ev: [16 * 1024]u8 = undefined;
    const n_std = try encodeFilteredBayer8ToJpeg(&raw_std, w, h, 0, .standard, 85, &jpg_std);
    const n_red = try encodeFilteredBayer8ToJpeg(&raw_red, w, h, 0, .red, 85, &jpg_red);
    const n_ev = try encodeFilteredBayer8ToJpeg(&raw_ev, w, h, 4, .standard, 85, &jpg_ev);

    try std.testing.expect(n_std > 100 and jpg_std[0] == 0xFF and jpg_std[1] == 0xD8);
    try std.testing.expect(n_red > 100 and jpg_red[0] == 0xFF and jpg_red[1] == 0xD8);
    try std.testing.expect(n_ev > 100 and jpg_ev[0] == 0xFF and jpg_ev[1] == 0xD8);
    try std.testing.expect(!std.mem.eql(u8, jpg_std[0..n_std], jpg_red[0..n_red]));
    try std.testing.expect(!std.mem.eql(u8, jpg_std[0..n_std], jpg_ev[0..n_ev]));
}
