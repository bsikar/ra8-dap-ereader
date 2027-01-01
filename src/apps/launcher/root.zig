//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the Home Launcher & `.fwapp` app module.

pub const registry = @import("registry.zig");
pub const recent = @import("recent.zig");
pub const quick_shade = @import("quick_shade.zig");
pub const app = @import("app.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const layout = @import("layout.zig");
pub const render = @import("render.zig");
pub const shade_render = @import("shade_render.zig");
pub const ui_wiring = @import("ui_wiring.zig");
pub const status_bar = @import("status_bar.zig");
pub const interaction = @import("interaction.zig");
pub const oobe = @import("oobe.zig");

pub const Adapter = os_adapter.Adapter;
pub const Layout = layout.Layout;
pub const draw = render.draw;
pub const drawQuickShadeOverlay = render.drawQuickShadeOverlay;
pub const drawGlobalMicBannerOverlay = render.drawGlobalMicBannerOverlay;
pub const MicBannerState = status_bar.MicBannerState;
pub const GlobalStatusBarState = status_bar.GlobalStatusBarState;
pub const drawGlobalStatusBar = status_bar.drawGlobalStatusBar;
pub const SwitcherItem = status_bar.SwitcherItem;
pub const SwitcherLayout = status_bar.SwitcherLayout;
pub const computeSwitcherLayout = status_bar.computeSwitcherLayout;
pub const drawAppSwitcherOverlay = status_bar.drawAppSwitcherOverlay;
pub const OobeState = oobe.OobeState;
pub const HardwareMicChordDetector = status_bar.HardwareMicChordDetector;
pub const drawGlobalMicBanner = status_bar.drawGlobalMicBanner;
pub const PersistenceBridge = ui_wiring.PersistenceBridge;
pub const UiShell = ui_wiring.UiShell;
pub const TouchController = interaction.TouchController;
pub const HallCoverController = interaction.HallCoverController;
pub const OrientationController = interaction.OrientationController;
pub const ScreenAngle = interaction.ScreenAngle;

pub const LauncherApp = app.LauncherApp;
pub const Action = app.Action;
pub const LiveAudioStatus = app.LiveAudioStatus;
pub const AudioSyncUpdate = app.AudioSyncUpdate;
pub const AppRegistry = registry.AppRegistry;
pub const AppEntry = registry.AppEntry;
pub const AppKind = registry.AppKind;
pub const TileIcon = registry.TileIcon;
pub const FwappDescriptor = registry.FwappDescriptor;
pub const RecentActivity = recent.RecentActivity;
pub const RecentItem = recent.RecentItem;
pub const ActivityKind = recent.ActivityKind;
pub const QuickShade = quick_shade.QuickShade;
pub const RadioControlHook = quick_shade.RadioControlHook;
pub const SettingsSection = quick_shade.SettingsSection;
pub const OpenSettingsSectionHook = quick_shade.OpenSettingsSectionHook;
pub const CleanRefreshHook = quick_shade.CleanRefreshHook;
pub const PlayPauseHook = app.PlayPauseHook;
pub const AudioRoute = quick_shade.AudioRoute;
pub const RefreshMode = quick_shade.RefreshMode;
pub const FrontlightPreset = quick_shade.FrontlightPreset;

test {
    @import("std").testing.refAllDecls(@This());
}
