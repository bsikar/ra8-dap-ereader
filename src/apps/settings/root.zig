//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point for the first-party System Settings app module.

pub const connectivity = @import("connectivity.zig");
pub const device = @import("device.zig");
pub const system = @import("system.zig");
pub const app = @import("app.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const layout = @import("layout.zig");
pub const render = @import("render.zig");
pub const interaction = @import("interaction.zig");

pub const Adapter = os_adapter.Adapter;
pub const Layout = layout.Layout;
pub const Renderer = render.Renderer;
pub const draw = render.draw;
pub const TouchController = interaction.TouchController;
pub const PowerBudgetView = interaction.PowerBudgetView;
pub const PowerBudgetBridge = interaction.PowerBudgetBridge;
pub const DisplayDiagnosticsView = interaction.DisplayDiagnosticsView;
pub const DisplayDiagnosticsBridge = interaction.DisplayDiagnosticsBridge;

pub const SettingsApp = app.SettingsApp;
pub const Section = app.Section;
pub const Action = app.Action;
pub const ThemeHook = app.ThemeHook;
pub const RadioControlHook = connectivity.RadioControlHook;
pub const WifiSettings = connectivity.WifiSettings;
pub const WifiState = connectivity.WifiState;
pub const WifiSecurity = connectivity.WifiSecurity;
pub const WifiRadioTelemetry = connectivity.WifiRadioTelemetry;
pub const BluetoothSettings = connectivity.BluetoothSettings;
pub const BtCodec = connectivity.BtCodec;
pub const BtRadioTelemetry = connectivity.BtRadioTelemetry;
pub const BtPairState = connectivity.BtPairState;
pub const DisplaySettings = device.DisplaySettings;
pub const RefreshPreference = device.RefreshPreference;
pub const PowerStatus = device.PowerStatus;
pub const ChargeState = device.ChargeState;
pub const PdVoltage = device.PdVoltage;
pub const StorageInfo = device.StorageInfo;
pub const ThermalTelemetry = device.ThermalTelemetry;
pub const ThermalTier = device.ThermalTier;
pub const AboutInfo = system.AboutInfo;
pub const OtaController = system.OtaController;
pub const OtaState = system.OtaState;
pub const FactoryResetController = system.FactoryResetController;
pub const FactoryResetStage = system.FactoryResetStage;
pub const WipeHook = system.WipeHook;

test {
    @import("std").testing.refAllDecls(@This());
}
