//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the DAP app module.

pub const library = @import("library.zig");
pub const dsp = @import("dsp.zig");
pub const output = @import("output.zig");
pub const app = @import("app.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const layout = @import("layout.zig");
pub const render = @import("render.zig");
pub const render_usb_dac = @import("render_usb_dac.zig");
pub const render_modals = @import("render_modals.zig");
pub const drivers = @import("drivers.zig");
pub const interaction = @import("interaction.zig");
pub const tag_parser = @import("tag_parser.zig");
pub const sd_scanner = @import("sd_scanner.zig");
pub const gapless = @import("gapless.zig");
pub const library_nav = @import("library_nav.zig");
pub const app_helpers = @import("app_helpers.zig");
pub const sheets = @import("sheets.zig");
pub const render_sheets = @import("render_sheets.zig");

pub const Adapter = os_adapter.Adapter;
pub const Layout = layout.Layout;
pub const draw = render.draw;
pub const AudioBridge = drivers.AudioBridge;
pub const PowerThermalBridge = drivers.PowerThermalBridge;
pub const AudioSignalFlags = drivers.AudioSignalFlags;
pub const AudioSignalIpcMirror = drivers.AudioSignalIpcMirror;
pub const AudioSignalMirrorBridge = drivers.AudioSignalMirrorBridge;
pub const PcmStagingCtrl = drivers.PcmStagingCtrl;
pub const PcmStagingRing = drivers.PcmStagingRing;
pub const TouchController = interaction.TouchController;
pub const AudioDriverPhase2Bridge = interaction.AudioDriverPhase2Bridge;
pub const HardwareDspControls = interaction.HardwareDspControls;

pub const DapApp = app.DapApp;
pub const Screen = app.Screen;
pub const Action = app.Action;
pub const TrackLoadError = app.TrackLoadError;
pub const LoadedTrackInfo = app.LoadedTrackInfo;
pub const TrackLoaderHook = app.TrackLoaderHook;
pub const BrowseTab = library.BrowseTab;
pub const Codec = library.Codec;
pub const TrackMeta = library.TrackMeta;
pub const TrackSpec = library.TrackSpec;
pub const MusicLibrary = library.MusicLibrary;
pub const EqPreset = dsp.EqPreset;
pub const CrossfeedMode = dsp.CrossfeedMode;
pub const LoudnessNorm = dsp.LoudnessNorm;
pub const DacFilterPreset = dsp.DacFilterPreset;
pub const VolumeControl = dsp.VolumeControl;
pub const DspState = dsp.DspState;
pub const OutputRoute = output.OutputRoute;
pub const AudioInputSource = output.AudioInputSource;
pub const AnalogOutputRoute = output.AnalogOutputRoute;
pub const DesktopRailTier = output.DesktopRailTier;
pub const PortableGain = output.PortableGain;
pub const SafetyConfirmModal = output.SafetyConfirmModal;
pub const AmpMode = output.AmpMode;
pub const ThermalTier = output.ThermalTier;
pub const LockoutReason = output.LockoutReason;
pub const EnvironmentTelemetry = output.EnvironmentTelemetry;
pub const AudioSignalTelemetry = output.AudioSignalTelemetry;
pub const OutputController = output.OutputController;
pub const MicSource = output.MicSource;
pub const RecorderError = output.RecorderError;
pub const MicRecorderStub = output.MicRecorderStub;

test {
    @import("std").testing.refAllDecls(@This());
}
