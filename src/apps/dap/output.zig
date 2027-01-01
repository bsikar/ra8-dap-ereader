//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! output route & amp stage switcher plus inline/MEMS mic recorder
//! stub for the DAP app.
//! Enforces break-before-make relay transitions, blocks +/-12V Desktop amp mode
//! on 3.5mm SE earbuds, requires USB-C PD >= 20W for Desktop mode, and demotes
//! immediately on thermal hot/critical trips.

const std = @import("std");
const board = @import("board");

pub const OutputRoute = enum(u8) {
    se_3_5mm,
    bal_4_4mm,
    bluetooth,
    usb_dac,

    pub fn label(self: OutputRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm Headphones (SE)",
            .bal_4_4mm => "4.4mm Balanced",
            .bluetooth => "Bluetooth",
            .usb_dac => "USB-DAC",
        };
    }

    pub fn isAnalog(self: OutputRoute) bool {
        return self == .se_3_5mm or self == .bal_4_4mm;
    }

    pub fn next(self: OutputRoute) OutputRoute {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

pub const AmpMode = enum(u8) {
    portable,
    desktop,

    pub fn label(self: AmpMode) []const u8 {
        return switch (self) {
            .portable => "Portable (+/-5.0V)",
            .desktop => "Desktop (+/-12.0V)",
        };
    }
};

pub const AudioInputSource = enum(u8) {
    local_sd,
    usb_dac,
    bt_sink,

    pub fn label(self: AudioInputSource) []const u8 {
        return switch (self) {
            .local_sd => "Local SD",
            .usb_dac => "USB-DAC",
            .bt_sink => "BT Receiver",
        };
    }
};

pub const AnalogOutputRoute = enum(u8) {
    se_3_5mm,
    bal_4_4mm,
    bt_tx,

    pub fn label(self: AnalogOutputRoute) []const u8 {
        return switch (self) {
            .se_3_5mm => "3.5mm SE",
            .bal_4_4mm => "4.4mm BAL",
            .bt_tx => "BT Audio",
        };
    }
};

pub const DesktopRailTier = enum(u8) {
    low_z_8v5,
    hi_z_12v,

    pub fn label(self: DesktopRailTier) []const u8 {
        return switch (self) {
            .low_z_8v5 => "Desktop Low-Z (+/-8.5V)",
            .hi_z_12v => "Desktop Hi-Z (+/-12.0V)",
        };
    }
};

pub const PortableGain = enum(u8) {
    low_6db,
    high_9p5db,

    pub fn label(self: PortableGain) []const u8 {
        return switch (self) {
            .low_6db => "Low Gain (+6 dB)",
            .high_9p5db => "High Gain (+9.5 dB)",
        };
    }
};

pub const SafetyConfirmModal = enum(u8) {
    none,
    confirm_desktop_hv,
    confirm_fixed_line_out,
};

pub const ThermalTier = enum(u8) {
    normal,
    warm_throttle,
    hot_disable_desktop_amp,
    critical_shutdown,

    pub fn allowsDesktopAmp(self: ThermalTier) bool {
        return self == .normal or self == .warm_throttle;
    }
};

pub const LockoutReason = enum(u8) {
    none,
    se_headphone_hv_blocked,
    pd_contract_required,
    thermal_hot_lockout,
    thermal_critical_mute,
    route_not_analog,

    pub fn bannerText(self: LockoutReason) []const u8 {
        return switch (self) {
            .none => "",
            .se_headphone_hv_blocked => "Desktop +/-12V locked out on 3.5mm SE jack",
            .pd_contract_required => "Connect >=20W USB-C PD for Desktop mode",
            .thermal_hot_lockout => "Thermal limit: Desktop amp locked out",
            .thermal_critical_mute => "Thermal critical: Audio outputs muted",
            .route_not_analog => "Analog amp stage inactive on digital route",
        };
    }
};

pub const EnvironmentTelemetry = struct {
    pd_desktop_capable: bool = false,
    pd_watts: ?u16 = null,
    thermal_tier: ThermalTier = .normal,
    board_temp_dc: ?i16 = null,
    bt_connected: bool = false,
    usb_host_attached: bool = false,
    se_jack_inserted: bool = false,
    bal_jack_inserted: bool = false,
    soc_pct: ?u8 = null,
    pack_mv: ?u16 = null,
    avg_current_ma: ?i16 = null,
    tte_min: ?u16 = null,
};

pub const SwitchResult = struct {
    accepted: bool,
    lockout: LockoutReason,
    requires_mute_transition: bool,
    demoted_to_portable: bool = false,
    jack_unplugged: bool = false,
    jack_replugged: bool = false,
};

pub const AudioSignalTelemetry = struct {
    rms_dbfs_dc: ?i16 = null,
    peak_dbfs_dc: ?i16 = null,
    noise_floor_dbfs_dc: ?i16 = null,
    snr_db_dc: ?u16 = null,
    clock_locked: ?bool = null,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    bt_rssi_dbm: ?i8 = null,
    bt_snr_db: ?u8 = null,
    bt_bitrate_kbps: ?u16 = null,
    bt_codec: board.bt_fsc_driver.BtCodec = .unknown,
    bt_sample_rate_hz: ?u32 = null,
    bt_role: board.bt_fsc_driver.BtAudioRole = .tx_source,
    bt_peer_name_buf: [24]u8 = @splat(0),
    bt_peer_name_len: u8 = 0,

    pub fn btPeerName(self: *const AudioSignalTelemetry) ?[]const u8 {
        return if (self.bt_peer_name_len == 0) null else self.bt_peer_name_buf[0..self.bt_peer_name_len];
    }

    pub fn setBtPeerName(self: *AudioSignalTelemetry, name_opt: ?[]const u8) void {
        @memset(&self.bt_peer_name_buf, 0);
        if (name_opt) |nm| {
            const n = @min(nm.len, self.bt_peer_name_buf.len);
            @memcpy(self.bt_peer_name_buf[0..n], nm[0..n]);
            self.bt_peer_name_len = @intCast(n);
        } else {
            self.bt_peer_name_len = 0;
        }
    }

    /// Returns measured SNR in tenths of dB (`snr_db_dc` if explicitly provided,
    /// otherwise `rms_dbfs_dc - noise_floor_dbfs_dc` clamped >= 0 when both are live).
    pub fn measuredSnrDc(self: *const AudioSignalTelemetry) ?u16 {
        if (self.snr_db_dc) |s| return s;
        const rms = self.rms_dbfs_dc orelse return null;
        const floor = self.noise_floor_dbfs_dc orelse return null;
        const diff: i32 = @as(i32, rms) - @as(i32, floor);
        return if (diff <= 0) 0 else @intCast(@min(diff, std.math.maxInt(u16)));
    }
};

pub const OutputController = struct {
    route: OutputRoute = .se_3_5mm,
    amp_mode: AmpMode = .portable,
    env: EnvironmentTelemetry = .{},
    signal: AudioSignalTelemetry = .{},
    active_lockout: LockoutReason = .none,
    switch_count: u32 = 0,
    mute_transitions: u32 = 0,
    emergency_muted: bool = false,
    wet_jack_muted: bool = false,
    thermal_muted: bool = false,
    input_source: AudioInputSource = .local_sd,
    analog_output: AnalogOutputRoute = .se_3_5mm,
    desktop_rail_tier: DesktopRailTier = .hi_z_12v,
    portable_gain: PortableGain = .low_6db,
    fixed_line_out: bool = false,
    hearing_cap_enabled: bool = true,
    prev_se_jack: ?bool = null,
    prev_bal_jack: ?bool = null,
    fault_class: board.audio_fault_recovery.FaultClass = .none,
    sidetone_level: board.xu316_driver.SidetoneLevel = .off,
    uac2_profile: board.xu316_driver.Uac2Profile = .call_gaming_duplex,
    usb_data_port_pref: board.usb_crossbar.DataPortPref = .auto,
    xu316_fb_ppm: i16 = 0,
    xu316_playback_rate_hz: u32 = 48_000,
    xu316_capture_rate_hz: u32 = 48_000,
    xu316_format: board.xu316_driver.Uac2Format = .pcm_32,
    desk_meters_enabled: bool = false,
    auto_switch_on_jack: bool = true,
    dual_jacks_prompt_pending: bool = false,
    otg_overcurrent_fault: bool = false,

    pub fn init() OutputController {
        return .{};
    }

    pub fn xu316FormatLabel(self: *const OutputController) []const u8 {
        return self.xu316_format.label();
    }

    pub fn dualJacksDetected(self: *const OutputController) bool {
        return self.env.se_jack_inserted and self.env.bal_jack_inserted;
    }

    pub fn setFaultClass(self: *OutputController, fc: board.audio_fault_recovery.FaultClass) void {
        self.fault_class = fc;
        if (fc == .recoverable_desktop_oc) {
            self.amp_mode = .portable;
        } else if (fc.isFatalLockout()) {
            self.amp_mode = .portable;
            self.emergency_muted = true;
        }
    }

    pub fn setWetJackMute(self: *OutputController, locked: bool) void {
        self.wet_jack_muted = locked;
        if (locked) {
            self.fault_class = .wet_jack;
            self.amp_mode = .portable;
        } else if (self.fault_class == .wet_jack) {
            self.fault_class = .none;
        }
        self.emergency_muted = self.wet_jack_muted or self.thermal_muted or self.fault_class.isFatalLockout();
    }

    pub fn canEnableDesktop(self: *const OutputController) LockoutReason {
        if (self.env.thermal_tier == .critical_shutdown) return .thermal_critical_mute;
        if (!self.env.thermal_tier.allowsDesktopAmp()) return .thermal_hot_lockout;
        const usb_on_bal = (self.route == .usb_dac and self.analog_output == .bal_4_4mm);
        if (!self.route.isAnalog() and !usb_on_bal) return .route_not_analog;
        if (self.route == .se_3_5mm or (self.route == .usb_dac and self.analog_output == .se_3_5mm)) return .se_headphone_hv_blocked;
        if (!self.env.pd_desktop_capable) return .pd_contract_required;
        return .none;
    }

    pub fn effectiveAnalogRoute(self: *const OutputController) AnalogOutputRoute {
        return switch (self.route) {
            .se_3_5mm => .se_3_5mm,
            .bal_4_4mm => .bal_4_4mm,
            .bluetooth => .bt_tx,
            .usb_dac => self.analog_output,
        };
    }

    pub fn setInputSource(self: *OutputController, src: AudioInputSource) void {
        self.input_source = src;
        if (src == .usb_dac) {
            self.route = .usb_dac;
        } else if (self.route == .usb_dac) {
            self.route = switch (self.analog_output) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bt_tx => .bluetooth,
            };
        }
    }

    pub fn setAnalogOutput(self: *OutputController, out: AnalogOutputRoute) SwitchResult {
        self.analog_output = out;
        if (out != .bal_4_4mm and self.amp_mode == .desktop) {
            self.amp_mode = .portable;
            self.mute_transitions +|= 1;
        }
        if (self.input_source != .usb_dac) {
            return self.setRoute(switch (out) {
                .se_3_5mm => .se_3_5mm,
                .bal_4_4mm => .bal_4_4mm,
                .bt_tx => .bluetooth,
            });
        }
        self.switch_count +|= 1;
        self.mute_transitions +|= 1;
        return .{ .accepted = true, .lockout = .none, .requires_mute_transition = true };
    }

    /// Enables or disables 0 dBFS Fixed Line-Out mode. Fails closed unless explicitly confirmed.
    pub fn setFixedLineOut(self: *OutputController, enable: bool, confirmed: bool) bool {
        if (!enable) {
            self.fixed_line_out = false;
            return true;
        }
        if (!confirmed or self.emergency_muted) return false;
        if (self.effectiveAnalogRoute() == .bt_tx) return false;
        self.fixed_line_out = true;
        return true;
    }

    pub fn setRoute(self: *OutputController, next_route: OutputRoute) SwitchResult {
        if (self.env.thermal_tier == .critical_shutdown) {
            self.active_lockout = .thermal_critical_mute;
            self.emergency_muted = true;
            return .{
                .accepted = false,
                .lockout = .thermal_critical_mute,
                .requires_mute_transition = false,
            };
        }
        if (next_route == self.route) {
            self.active_lockout = .none;
            return .{
                .accepted = true,
                .lockout = .none,
                .requires_mute_transition = false,
            };
        }

        var demoted = false;
        var lockout: LockoutReason = .none;
        const preserve_bal_desktop = (next_route == .usb_dac and self.analog_output == .bal_4_4mm);
        if (self.amp_mode == .desktop and next_route != .bal_4_4mm and !preserve_bal_desktop) {
            self.amp_mode = .portable;
            demoted = true;
            lockout = if (next_route == .se_3_5mm) .se_headphone_hv_blocked else .route_not_analog;
        }

        self.route = next_route;
        switch (next_route) {
            .se_3_5mm => {
                self.input_source = .local_sd;
                self.analog_output = .se_3_5mm;
            },
            .bal_4_4mm => {
                self.input_source = .local_sd;
                self.analog_output = .bal_4_4mm;
            },
            .bluetooth => {
                self.input_source = .local_sd;
                self.analog_output = .bt_tx;
                self.fixed_line_out = false;
            },
            .usb_dac => {
                self.input_source = .usb_dac;
            },
        }
        self.switch_count +|= 1;
        self.mute_transitions +|= 1;
        self.active_lockout = lockout;
        return .{
            .accepted = true,
            .lockout = lockout,
            .requires_mute_transition = true,
            .demoted_to_portable = demoted,
        };
    }

    pub fn setAmpMode(self: *OutputController, mode: AmpMode) SwitchResult {
        if (self.env.thermal_tier == .critical_shutdown) {
            self.amp_mode = .portable;
            self.emergency_muted = true;
            self.active_lockout = .thermal_critical_mute;
            return .{
                .accepted = false,
                .lockout = .thermal_critical_mute,
                .requires_mute_transition = false,
            };
        }

        if (mode == .portable) {
            const changed = self.amp_mode != .portable;
            self.amp_mode = .portable;
            self.active_lockout = .none;
            if (changed) {
                self.switch_count +|= 1;
                self.mute_transitions +|= 1;
            }
            return .{
                .accepted = true,
                .lockout = .none,
                .requires_mute_transition = changed,
            };
        }

        const reason = self.canEnableDesktop();
        if (reason != .none) {
            self.active_lockout = reason;
            return .{
                .accepted = false,
                .lockout = reason,
                .requires_mute_transition = false,
            };
        }

        const changed = self.amp_mode != .desktop;
        self.amp_mode = .desktop;
        self.active_lockout = .none;
        if (changed) {
            self.switch_count +|= 1;
            self.mute_transitions +|= 1;
        }
        return .{
            .accepted = true,
            .lockout = .none,
            .requires_mute_transition = changed,
        };
    }

    /// Updates PD/thermal/jack telemetry and enforces automatic safe demotion and
    /// IEM ear-safety hot-swap protection on active analog jack unplug/replug.
    pub fn updateEnvironment(self: *OutputController, env: EnvironmentTelemetry) SwitchResult {
        const eff = self.effectiveAnalogRoute();
        const active_unplugged =
            (eff == .se_3_5mm and (self.prev_se_jack orelse false) and !env.se_jack_inserted) or
            (eff == .bal_4_4mm and (self.prev_bal_jack orelse false) and !env.bal_jack_inserted);
        const any_replugged =
            (self.prev_se_jack != null and !self.prev_se_jack.? and env.se_jack_inserted) or
            (self.prev_bal_jack != null and !self.prev_bal_jack.? and env.bal_jack_inserted);
        self.prev_se_jack = env.se_jack_inserted;
        self.prev_bal_jack = env.bal_jack_inserted;
        self.env = env;

        if (active_unplugged or any_replugged) {
            const was_desktop = self.amp_mode == .desktop;
            if (was_desktop) self.amp_mode = .portable;
            self.fixed_line_out = false;
            self.mute_transitions +|= 1;
            if (env.thermal_tier != .critical_shutdown) {
                self.thermal_muted = false;
                self.emergency_muted = self.wet_jack_muted;
                return .{
                    .accepted = true,
                    .lockout = self.active_lockout,
                    .requires_mute_transition = true,
                    .demoted_to_portable = was_desktop,
                    .jack_unplugged = active_unplugged,
                    .jack_replugged = any_replugged,
                };
            }
        }

        if (env.thermal_tier == .critical_shutdown) {
            const was_desktop = self.amp_mode == .desktop;
            const newly_muted = !self.emergency_muted;
            self.amp_mode = .portable;
            self.thermal_muted = true;
            self.emergency_muted = true;
            self.active_lockout = .thermal_critical_mute;
            if (was_desktop or newly_muted) self.mute_transitions +|= 1;
            return .{
                .accepted = true,
                .lockout = .thermal_critical_mute,
                .requires_mute_transition = was_desktop or newly_muted,
                .demoted_to_portable = was_desktop,
            };
        }

        self.thermal_muted = false;
        self.emergency_muted = self.wet_jack_muted;
        if (self.amp_mode == .desktop) {
            const reason = self.canEnableDesktop();
            if (reason != .none) {
                self.amp_mode = .portable;
                self.mute_transitions +|= 1;
                self.active_lockout = reason;
                return .{
                    .accepted = true,
                    .lockout = reason,
                    .requires_mute_transition = true,
                    .demoted_to_portable = true,
                };
            }
        }

        if (self.active_lockout == .thermal_critical_mute or
            (self.active_lockout == .pd_contract_required and env.pd_desktop_capable) or
            (self.active_lockout == .thermal_hot_lockout and env.thermal_tier.allowsDesktopAmp()))
        {
            self.active_lockout = .none;
        }

        return .{
            .accepted = true,
            .lockout = self.active_lockout,
            .requires_mute_transition = false,
        };
    }
};

pub const MicSource = enum(u8) {
    mems_im73a135,
    inline_trrs_ctia,
    usb_otg_mic,

    pub fn label(self: MicSource) []const u8 {
        return switch (self) {
            .mems_im73a135 => "Built-in Mic",
            .inline_trrs_ctia => "Headset Mic",
            .usb_otg_mic => "USB-C Mic (OTG)",
        };
    }

    pub fn next(self: MicSource) MicSource {
        return switch (self) {
            .mems_im73a135 => .inline_trrs_ctia,
            .inline_trrs_ctia => .usb_otg_mic,
            .usb_otg_mic => .mems_im73a135,
        };
    }
};

pub const SavedClip = struct {
    id: u32 = 0,
    duration_ms: u32 = 0,
    name_buf: [24]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn name(self: *const SavedClip) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const RecorderState = enum(u8) {
    idle,
    recording,
    paused,
    saved,
};

pub const RecorderError = enum(u8) {
    none,
    backend_unavailable,
    inline_mic_absent,
    busy_recording,
};

pub const MicEarcon = enum(u8) {
    none,
    double_beep_muted,
    single_beep_unmuted,
};

/// Hardware mic-mute hook for TLV320ADC5120 channel mute + XU316 UAC2 HID Telephony Mute sync.
pub const MicMuteHwHook = struct {
    ctx: ?*anyopaque = null,
    set_adc_mute_fn: ?*const fn (ctx: ?*anyopaque, muted: bool) void = null,
    sync_xu316_hid_mute_fn: ?*const fn (ctx: ?*anyopaque, muted: bool) void = null,
    play_earcon_fn: ?*const fn (ctx: ?*anyopaque, earcon: MicEarcon) void = null,
    trigger_haptic_fn: ?*const fn (ctx: ?*anyopaque) void = null,
};

/// Inline/MEMS microphone recorder backed by TLV320ADC5120 + WAV writer on hardware.
/// Defaults to `backend_attached = false` and `peak_dbfs_tenths = null` so the UI
/// honestly reports unavailability until a real ADC + storage sink is attached.
pub const MicRecorderStub = struct {
    pub const max_gain_db: u8 = 42;
    pub const max_clip_ms: u32 = 3_600_000;
    pub const history_len: usize = 32;

    backend_attached: bool = false,
    source: MicSource = .mems_im73a135,
    state: RecorderState = .idle,
    last_error: RecorderError = .none,
    sample_rate_hz: u32 = 48_000,
    gain_db: u8 = 18,
    hpf_enabled: bool = true,
    muted: bool = false,
    usb_call_active: bool = false,
    ptt_held: bool = false,
    earcon_pending: MicEarcon = .none,
    haptic_pulse_pending: bool = false,
    mute_hw_hook: ?MicMuteHwHook = null,
    inline_mic_detected: bool = false,
    elapsed_ms: u32 = 0,
    peak_dbfs_tenths: ?i16 = null,
    peak_history: [history_len]i16 = @splat(-960),
    peak_history_count: u8 = 0,
    peak_history_head: u8 = 0,
    last_clip_ms: u32 = 0,
    saved_clips: u32 = 0,
    headset_mic_override: bool = false,
    usb_otg_mic_ready: bool = false,
    peak_hold_dbfs_tenths: ?i16 = null,
    peak_hold_remaining_ms: u32 = 0,
    clip_latched: bool = false,
    auto_gain_active: bool = false,
    auto_gain_elapsed_ms: u32 = 0,
    auto_gain_max_peak_tenths: i16 = -960,
    clips: [16]SavedClip = @splat(.{}),
    clip_count: usize = 0,
    selected_clip_index: usize = 0,
    playing_clip_id: ?u32 = null,
    toast_buf: [48]u8 = @splat(0),
    toast_len: u8 = 0,

    pub fn init() MicRecorderStub {
        return .{};
    }

    pub fn attachBackend(self: *MicRecorderStub, attached: bool) void {
        self.backend_attached = attached;
        if (!attached) {
            self.state = .idle;
            self.peak_dbfs_tenths = null;
            self.peak_history_count = 0;
            self.peak_history_head = 0;
        } else if (self.last_error == .backend_unavailable) {
            self.last_error = .none;
        }
    }

    pub fn hasLiveSignal(self: *const MicRecorderStub) bool {
        return self.peak_dbfs_tenths != null or self.peak_history_count > 0;
    }

    /// Returns the `idx`-th oldest live peak sample (`0 .. peak_history_count - 1`) in tenths of dBFS.
    pub fn historySampleAt(self: *const MicRecorderStub, idx: usize) ?i16 {
        if (idx >= self.peak_history_count) return null;
        const base_idx: usize = if (self.peak_history_count < history_len) 0 else self.peak_history_head;
        return self.peak_history[(base_idx + idx) % history_len];
    }

    pub fn selectSource(self: *MicRecorderStub, src: MicSource) error{ InlineMicAbsent, BusyRecording }!void {
        if (self.state == .recording) {
            self.last_error = .busy_recording;
            return error.BusyRecording;
        }
        if (src == .inline_trrs_ctia and !self.inline_mic_detected) {
            self.last_error = .inline_mic_absent;
            return error.InlineMicAbsent;
        }
        self.source = src;
        self.last_error = .none;
    }

    pub fn toastText(self: *const MicRecorderStub) ?[]const u8 {
        return if (self.toast_len == 0) null else self.toast_buf[0..self.toast_len];
    }

    pub fn setToast(self: *MicRecorderStub, msg: []const u8) void {
        const n = @min(msg.len, self.toast_buf.len);
        @memset(&self.toast_buf, 0);
        @memcpy(self.toast_buf[0..n], msg[0..n]);
        self.toast_len = @intCast(n);
    }

    pub fn clearClipLatch(self: *MicRecorderStub) void {
        self.clip_latched = false;
    }

    pub fn setHeadsetMicOverride(self: *MicRecorderStub, enabled: bool) void {
        self.headset_mic_override = enabled;
        self.setInlineDetected(enabled);
    }

    pub fn startAutoGain(self: *MicRecorderStub) void {
        self.auto_gain_active = true;
        self.auto_gain_elapsed_ms = 0;
        self.auto_gain_max_peak_tenths = -960;
        self.clip_latched = false;
        self.setToast("Auto-Gain: speak for 3s...");
    }

    /// Standby & active pre-roll VU metering with 2 s peak-hold, sticky CLIP, and 3 s Auto-Gain targeting -12 dBFS.
    pub fn feedStandbyPeak(self: *MicRecorderStub, dt_ms: u32, measured_peak_tenths: i16) void {
        if (!self.backend_attached or self.muted) return;
        const clamped = std.math.clamp(measured_peak_tenths, -960, 0);
        self.peak_dbfs_tenths = clamped;
        self.peak_history[self.peak_history_head] = clamped;
        self.peak_history_head = @intCast((@as(usize, self.peak_history_head) + 1) % history_len);
        if (self.peak_history_count < history_len) self.peak_history_count += 1;

        if (self.peak_hold_dbfs_tenths == null or clamped >= self.peak_hold_dbfs_tenths.?) {
            self.peak_hold_dbfs_tenths = clamped;
            self.peak_hold_remaining_ms = 2000;
        } else if (self.peak_hold_remaining_ms > dt_ms) {
            self.peak_hold_remaining_ms -= dt_ms;
        } else {
            self.peak_hold_dbfs_tenths = clamped;
            self.peak_hold_remaining_ms = 2000;
        }
        if (clamped >= -5) self.clip_latched = true;

        if (self.auto_gain_active) {
            if (clamped > self.auto_gain_max_peak_tenths) self.auto_gain_max_peak_tenths = clamped;
            self.auto_gain_elapsed_ms +|= dt_ms;
            if (self.auto_gain_elapsed_ms >= 3000) {
                self.auto_gain_active = false;
                // Target -12.0 dBFS (-120 tenths)
                const diff_db: i16 = @divTrunc(-120 - self.auto_gain_max_peak_tenths, 10);
                const next_g: i16 = std.math.clamp(@as(i16, self.gain_db) + diff_db, 0, max_gain_db);
                self.gain_db = @intCast(next_g);
                self.setToast("Auto-Gain calibrated (-12 dBFS)");
            }
        }
    }

    pub fn deleteClip(self: *MicRecorderStub, idx: usize) bool {
        if (idx >= self.clip_count) return false;
        if (self.playing_clip_id != null and self.playing_clip_id.? == self.clips[idx].id) {
            self.playing_clip_id = null;
        }
        var i = idx;
        while (i + 1 < self.clip_count) : (i += 1) {
            self.clips[i] = self.clips[i + 1];
        }
        self.clip_count -= 1;
        if (self.selected_clip_index >= self.clip_count and self.clip_count > 0) {
            self.selected_clip_index = self.clip_count - 1;
        }
        return true;
    }

    pub fn setInlineDetected(self: *MicRecorderStub, detected: bool) void {
        self.inline_mic_detected = detected or self.headset_mic_override;
        if (!self.inline_mic_detected and self.source == .inline_trrs_ctia) {
            self.source = .mems_im73a135;
        }
    }

    pub fn setGainDb(self: *MicRecorderStub, gain: u8) void {
        self.gain_db = @min(gain, max_gain_db);
    }

    pub fn adjustGainDb(self: *MicRecorderStub, delta: i8) void {
        const next_val: i16 = @as(i16, self.gain_db) + delta;
        self.gain_db = @intCast(std.math.clamp(next_val, 0, max_gain_db));
    }

    pub fn toggleHpf(self: *MicRecorderStub) void {
        self.hpf_enabled = !self.hpf_enabled;
    }

    pub fn attachMuteHwHook(self: *MicRecorderStub, hook: ?MicMuteHwHook) void {
        self.mute_hw_hook = hook;
    }

    pub fn isMicSessionActive(self: *const MicRecorderStub) bool {
        return self.usb_call_active or (self.backend_attached and self.state == .recording);
    }

    pub fn isMicLive(self: *const MicRecorderStub) bool {
        return self.isMicSessionActive() and !self.muted;
    }

    pub fn setUsbCallActive(self: *MicRecorderStub, active: bool) void {
        self.usb_call_active = active;
    }

    pub fn setMuted(self: *MicRecorderStub, muted: bool) void {
        const changed = (self.muted != muted);
        self.muted = muted;
        if (muted) self.peak_dbfs_tenths = null;
        if (changed) {
            const earcon: MicEarcon = if (muted) .double_beep_muted else .single_beep_unmuted;
            self.earcon_pending = earcon;
            self.haptic_pulse_pending = true;
            if (self.mute_hw_hook) |hook| {
                if (hook.set_adc_mute_fn) |f| f(hook.ctx, muted);
                if (hook.sync_xu316_hid_mute_fn) |f| f(hook.ctx, muted);
                if (hook.play_earcon_fn) |f| f(hook.ctx, earcon);
                if (hook.trigger_haptic_fn) |f| f(hook.ctx);
            }
        }
    }

    pub fn toggleMute(self: *MicRecorderStub) void {
        self.setMuted(!self.muted);
    }

    pub fn setPttHeld(self: *MicRecorderStub, held: bool) void {
        self.ptt_held = held;
        self.setMuted(!held);
    }

    pub fn consumeEarcon(self: *MicRecorderStub) MicEarcon {
        const e = self.earcon_pending;
        self.earcon_pending = .none;
        return e;
    }

    pub fn consumeHapticPulse(self: *MicRecorderStub) bool {
        const h = self.haptic_pulse_pending;
        self.haptic_pulse_pending = false;
        return h;
    }

    pub fn start(self: *MicRecorderStub) void {
        if (!self.backend_attached) {
            self.state = .idle;
            self.peak_dbfs_tenths = null;
            self.peak_history_count = 0;
            self.peak_history_head = 0;
            self.last_error = .backend_unavailable;
            return;
        }
        if (self.state == .idle or self.state == .saved) {
            self.elapsed_ms = 0;
            self.peak_dbfs_tenths = null;
            self.peak_history_count = 0;
            self.peak_history_head = 0;
        }
        self.last_error = .none;
        self.state = .recording;
    }

    pub fn pause(self: *MicRecorderStub) void {
        if (self.state == .recording) {
            self.state = .paused;
        }
    }

    pub fn tick(self: *MicRecorderStub, dt_ms: u32, measured_peak_tenths: ?i16) void {
        if (!self.backend_attached or self.state != .recording) return;
        const next_ms = @as(u64, self.elapsed_ms) + dt_ms;
        self.elapsed_ms = @intCast(@min(next_ms, max_clip_ms));
        if (self.muted) {
            self.peak_dbfs_tenths = null;
            return;
        }
        if (measured_peak_tenths) |pk| {
            const clamped = std.math.clamp(pk, -960, 0);
            self.peak_dbfs_tenths = clamped;
            self.peak_history[self.peak_history_head] = clamped;
            self.peak_history_head = @intCast((@as(usize, self.peak_history_head) + 1) % history_len);
            if (self.peak_history_count < history_len) {
                self.peak_history_count += 1;
            }
        }
    }

    pub fn stopAndSave(self: *MicRecorderStub) bool {
        if (!self.backend_attached) {
            self.state = .idle;
            self.last_error = .backend_unavailable;
            return false;
        }
        if (self.state != .recording and self.state != .paused) return false;
        if (self.elapsed_ms > 0) {
            self.last_clip_ms = self.elapsed_ms;
            self.state = .saved;
            self.saved_clips +|= 1;
            self.last_error = .none;
            var clip: SavedClip = .{ .id = self.saved_clips, .duration_ms = self.elapsed_ms };
            const nm = std.fmt.bufPrint(&clip.name_buf, "REC_{d:0>4}.WAV", .{self.saved_clips}) catch "REC.WAV";
            clip.name_len = @intCast(nm.len);
            if (self.clip_count < self.clips.len) {
                self.clips[self.clip_count] = clip;
                self.clip_count += 1;
            } else {
                for (0..self.clips.len - 1) |ci| self.clips[ci] = self.clips[ci + 1];
                self.clips[self.clips.len - 1] = clip;
            }
            return true;
        }
        self.state = .idle;
        return false;
    }
};

test "desktop amp lockouts for 3.5mm SE, missing PD, and thermal trip with auto-demotion" {
    var out = OutputController.init();
    // Honest defaults: no fabricated temperature, PD wattage, or audio/BLE signal telemetry.
    try std.testing.expectEqual(@as(?i16, null), out.env.board_temp_dc);
    try std.testing.expectEqual(@as(?u16, null), out.env.pd_watts);
    try std.testing.expectEqual(@as(?u16, null), out.signal.measuredSnrDc());
    try std.testing.expectEqual(@as(?bool, null), out.signal.clock_locked);
    try std.testing.expectEqual(@as(?i8, null), out.signal.bt_rssi_dbm);

    // Computed SNR from live RMS and noise floor + explicit SNR override + BLE telemetry.
    out.signal.rms_dbfs_dc = -142;
    out.signal.noise_floor_dbfs_dc = -1107;
    try std.testing.expectEqual(@as(?u16, 965), out.signal.measuredSnrDc());
    out.signal.snr_db_dc = 1024;
    try std.testing.expectEqual(@as(?u16, 1024), out.signal.measuredSnrDc());
    out.signal.bt_rssi_dbm = -58;
    out.signal.bt_snr_db = 30;
    out.signal.bt_bitrate_kbps = 990;
    try std.testing.expectEqual(@as(?i8, -58), out.signal.bt_rssi_dbm);

    // 3.5mm SE blocks desktop +/-12V even with PD active.
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .pd_watts = 30, .thermal_tier = .normal });
    const se_res = out.setAmpMode(.desktop);
    try std.testing.expect(!se_res.accepted);
    try std.testing.expectEqual(LockoutReason.se_headphone_hv_blocked, se_res.lockout);

    // 4.4mm BAL without PD blocks desktop mode cleanly.
    _ = out.setRoute(.bal_4_4mm);
    _ = out.updateEnvironment(.{ .pd_desktop_capable = false, .pd_watts = 0, .thermal_tier = .normal });
    const pd_res = out.setAmpMode(.desktop);
    try std.testing.expect(!pd_res.accepted);
    try std.testing.expectEqual(LockoutReason.pd_contract_required, pd_res.lockout);

    // 4.4mm BAL with PD >= 20W and normal thermal enables desktop mode.
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .pd_watts = 45, .thermal_tier = .normal });
    const ok_res = out.setAmpMode(.desktop);
    try std.testing.expect(ok_res.accepted);
    try std.testing.expect(ok_res.requires_mute_transition);
    try std.testing.expectEqual(AmpMode.desktop, out.amp_mode);

    // Thermal hot trip automatically demotes back to portable with mute transition.
    const hot_res = out.updateEnvironment(.{
        .pd_desktop_capable = true,
        .pd_watts = 45,
        .thermal_tier = .hot_disable_desktop_amp,
    });
    try std.testing.expect(hot_res.demoted_to_portable);
    try std.testing.expectEqual(AmpMode.portable, out.amp_mode);
    try std.testing.expectEqual(LockoutReason.thermal_hot_lockout, out.active_lockout);

    // Switching from desktop BAL to 3.5mm SE auto-demotes safely.
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .pd_watts = 45, .thermal_tier = .normal });
    try std.testing.expect(out.setAmpMode(.desktop).accepted);
    const sw = out.setRoute(.se_3_5mm);
    try std.testing.expect(sw.accepted);
    try std.testing.expect(sw.demoted_to_portable);
    try std.testing.expectEqual(AmpMode.portable, out.amp_mode);
}

test "inline and MEMS mic recorder honest unattached refusal and attached flow" {
    var rec = MicRecorderStub.init();
    // Unattached backend honestly refuses to record or save and exposes null peak.
    try std.testing.expect(!rec.backend_attached);
    try std.testing.expectEqual(@as(?i16, null), rec.peak_dbfs_tenths);
    rec.start();
    try std.testing.expectEqual(RecorderState.idle, rec.state);
    try std.testing.expectEqual(RecorderError.backend_unavailable, rec.last_error);
    try std.testing.expect(!rec.stopAndSave());

    // Once backend is attached, recording and peak telemetry work end-to-end.
    try std.testing.expectEqualStrings("Portable (+/-5.0V)", AmpMode.portable.label());
    rec.attachBackend(true);
    try std.testing.expect(!rec.hasLiveSignal());
    try std.testing.expectError(error.InlineMicAbsent, rec.selectSource(.inline_trrs_ctia));
    rec.setInlineDetected(true);
    try rec.selectSource(.inline_trrs_ctia);
    rec.setGainDb(60);
    try std.testing.expectEqual(MicRecorderStub.max_gain_db, rec.gain_db);
    rec.adjustGainDb(-3);
    try std.testing.expectEqual(@as(u8, MicRecorderStub.max_gain_db - 3), rec.gain_db);
    rec.start();
    try std.testing.expect(!rec.hasLiveSignal());
    try std.testing.expectError(error.BusyRecording, rec.selectSource(.mems_im73a135));
    rec.tick(2500, -125);
    try std.testing.expect(rec.hasLiveSignal());
    try std.testing.expectEqual(@as(u8, 1), rec.peak_history_count);
    try std.testing.expectEqual(@as(?i16, -125), rec.historySampleAt(0));
    try std.testing.expectEqual(@as(?i16, -125), rec.peak_dbfs_tenths);
    rec.pause();
    try std.testing.expect(rec.stopAndSave());
    try std.testing.expectEqual(@as(u32, 2500), rec.last_clip_ms);
    try std.testing.expectEqual(@as(u32, 1), rec.saved_clips);
    rec.setInlineDetected(false);
    try std.testing.expectEqual(MicSource.mems_im73a135, rec.source);
}

test "dap output fault injection: critical thermal mute from portable, counter saturation, and recorder bounds" {
    var out = OutputController.init();
    // Critical thermal from portable mode must still trigger an emergency mute transition once.
    const crit1 = out.updateEnvironment(.{ .thermal_tier = .critical_shutdown });
    try std.testing.expect(out.emergency_muted);
    try std.testing.expect(crit1.requires_mute_transition);
    try std.testing.expect(!crit1.demoted_to_portable);
    try std.testing.expectEqual(@as(u32, 1), out.mute_transitions);
    const crit2 = out.updateEnvironment(.{ .thermal_tier = .critical_shutdown });
    try std.testing.expect(!crit2.requires_mute_transition);

    // Route & amp changes refused while critical thermal stands.
    try std.testing.expect(!out.setRoute(.bal_4_4mm).accepted);
    try std.testing.expect(!out.setAmpMode(.desktop).accepted);

    // Recovery clears emergency mute and saturates counters without overflow.
    _ = out.updateEnvironment(.{ .thermal_tier = .normal, .pd_desktop_capable = true });
    try std.testing.expect(!out.emergency_muted);
    out.switch_count = std.math.maxInt(u32);
    out.mute_transitions = std.math.maxInt(u32);
    try std.testing.expect(out.setRoute(.bal_4_4mm).accepted);
    try std.testing.expectEqual(std.math.maxInt(u32), out.switch_count);
    try std.testing.expectEqual(std.math.maxInt(u32), out.mute_transitions);

    // Recorder bounds: zero-length save returns false, huge dt_ms clamps to max_clip_ms, saved_clips saturates.
    var rec = MicRecorderStub.init();
    rec.attachBackend(true);
    try std.testing.expect(!rec.stopAndSave());
    rec.start();
    try std.testing.expect(!rec.stopAndSave());
    rec.start();
    rec.tick(std.math.maxInt(u32), 500);
    try std.testing.expectEqual(MicRecorderStub.max_clip_ms, rec.elapsed_ms);
    try std.testing.expectEqual(@as(?i16, 0), rec.peak_dbfs_tenths);
    rec.saved_clips = std.math.maxInt(u32);
    try std.testing.expect(rec.stopAndSave());
    try std.testing.expectEqual(std.math.maxInt(u32), rec.saved_clips);
}

test "output controller preserves 4.4mm BAL Desktop-HV in USB-DAC mode and protects ears on jack hot-swap" {
    var out = OutputController.init();
    _ = out.setRoute(.bal_4_4mm);
    _ = out.updateEnvironment(.{ .pd_desktop_capable = true, .bal_jack_inserted = true, .thermal_tier = .normal });
    try std.testing.expect(out.setAmpMode(.desktop).accepted);
    // Switching to USB-DAC while on 4.4mm BAL must preserve Desktop-HV!
    const usb_res = out.setRoute(.usb_dac);
    try std.testing.expect(usb_res.accepted);
    try std.testing.expectEqual(AmpMode.desktop, out.amp_mode);
    try std.testing.expectEqual(AudioInputSource.usb_dac, out.input_source);
    try std.testing.expectEqual(AnalogOutputRoute.bal_4_4mm, out.analog_output);

    // Fixed Line-Out fails closed without explicit confirmation.
    try std.testing.expect(!out.setFixedLineOut(true, false));
    try std.testing.expect(out.setFixedLineOut(true, true));
    try std.testing.expect(out.fixed_line_out);

    // Unplugging 4.4mm jack exits Fixed Line-Out, demotes Desktop-HV, and flags jack_unplugged.
    const unp = out.updateEnvironment(.{ .pd_desktop_capable = true, .bal_jack_inserted = false, .thermal_tier = .normal });
    try std.testing.expect(unp.jack_unplugged);
    try std.testing.expect(unp.demoted_to_portable);
    try std.testing.expectEqual(AmpMode.portable, out.amp_mode);
    try std.testing.expect(!out.fixed_line_out);

    // Replugging SE IEM flags jack_replugged so UI drops volume to safe floor.
    const rep = out.updateEnvironment(.{ .pd_desktop_capable = true, .se_jack_inserted = true, .thermal_tier = .normal });
    try std.testing.expect(rep.jack_replugged);
}
