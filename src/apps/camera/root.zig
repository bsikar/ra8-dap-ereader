//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the first-party rear Camera app module
//! (RPi Cam 3 SC1223 / Sony IMX708 @ 0x1A + DW9807 @ 0x0C + TPS61052 @ 0x33).

pub const sensor = @import("sensor.zig");
pub const gallery = @import("gallery.zig");
pub const gallery_tools = @import("gallery_tools.zig");
pub const app = @import("app.zig");
pub const layout = @import("layout.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const render = @import("render.zig");
pub const render_gallery = @import("render_gallery.zig");
pub const interaction = @import("interaction.zig");
pub const filter_isp = @import("filter_isp.zig");

pub const Layout = layout.Layout;
pub const Adapter = os_adapter.Adapter;
pub const Renderer = render.Renderer;
pub const TouchController = interaction.TouchController;
pub const PreviewZoom = interaction.PreviewZoom;
pub const IspAeAdapter = interaction.IspAeAdapter;

pub const CameraApp = app.CameraApp;
pub const Screen = app.Screen;
pub const Action = app.Action;
pub const StatusNotice = app.StatusNotice;
pub const GridMode = app.GridMode;
pub const SelfTimerMode = app.SelfTimerMode;
pub const SensorState = sensor.SensorState;
pub const PreviewMode = sensor.PreviewMode;
pub const CaptureResolution = sensor.CaptureResolution;
pub const AfState = sensor.AfState;
pub const AeTelemetry = sensor.AeTelemetry;
pub const FlashMode = sensor.FlashMode;
pub const MonoFilter = sensor.MonoFilter;
pub const ThermalStatus = sensor.ThermalStatus;
pub const SensorController = sensor.SensorController;
pub const FlashHwMode = sensor.FlashHwMode;
pub const FlashHardwareHook = sensor.FlashHardwareHook;
pub const VcmHardwareHook = sensor.VcmHardwareHook;
pub const AeHardwareHook = sensor.AeHardwareHook;
pub const PhotoPixels = gallery.PhotoPixels;
pub const PhotoEntry = gallery.PhotoEntry;
pub const StorageStatus = gallery.StorageStatus;
pub const CaptureRequest = gallery.CaptureRequest;
pub const CaptureSink = gallery.CaptureSink;
pub const PhotoLoaderHook = gallery.PhotoLoaderHook;
pub const PhotoDeleteHook = gallery.PhotoDeleteHook;
pub const PhotoPageHook = gallery.PhotoPageHook;
pub const PhotoPageResult = gallery.PhotoPageResult;
pub const PhotoRenameHook = gallery.PhotoRenameHook;
pub const PhotoAttachNoteHook = gallery.PhotoAttachNoteHook;
pub const PhotoOcrHook = gallery.PhotoOcrHook;
pub const OcrAnalysis = gallery_tools.OcrAnalysis;
pub const LoadError = gallery.LoadError;
pub const DeleteError = gallery.DeleteError;
pub const Gallery = gallery.Gallery;

test {
    @import("std").testing.refAllDecls(@This());
}
