//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Action dispatch helpers for `DapApp` (DSP, Recorder, and Safety modals)
//! keeping `app.zig` modular and well under the 950 production-line budget.

const dap_app = @import("app.zig");
const dsp = @import("dsp.zig");

pub fn handleDspOrRecorderAction(self: *dap_app.DapApp, action: dap_app.Action) bool {
    switch (action) {
        .eq_select_next_band => {
            self.dsp_state.selectNextBand();
            self.dirty_refresh = .fast_du;
        },
        .eq_select_prev_band => {
            self.dsp_state.selectPrevBand();
            self.dirty_refresh = .fast_du;
        },
        .eq_adjust_band => |delta| {
            self.dsp_state.adjustSelectedBand(delta);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .toggle_eq => {
            self.dsp_state.toggleEq();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .cycle_crossfeed => {
            self.dsp_state.cycleCrossfeed();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .cycle_loudness => {
            self.dsp_state.cycleLoudness();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .cycle_dac_filter => {
            self.dsp_state.cycleDacFilter();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .select_dac_filter => |preset| {
            self.dsp_state.setDacFilter(preset);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .toggle_thd_comp => {
            self.dsp_state.toggleThdComp();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .adjust_thd_c2 => |d| {
            self.dsp_state.adjustThdC2(d);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .adjust_thd_c3 => |d| {
            self.dsp_state.adjustThdC3(d);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .adjust_rg_preamp => |d| {
            self.dsp_state.adjustReplayGainPreamp(d);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .recorder_start => {
            self.recorder.start();
            self.dirty_refresh = .fast_du;
        },
        .recorder_pause => {
            self.recorder.pause();
            self.dirty_refresh = .fast_du;
        },
        .recorder_stop_save => {
            _ = self.recorder.stopAndSave();
            self.dirty_refresh = .fast_du;
        },
        .recorder_select_source => |src| {
            self.recorder.selectSource(src) catch {};
            self.dirty_refresh = .fast_du;
        },
        .recorder_gain_delta => |delta| {
            self.recorder.adjustGainDb(delta);
            self.dirty_refresh = .fast_du;
        },
        .recorder_toggle_hpf => {
            self.recorder.toggleHpf();
            self.dirty_refresh = .fast_du;
        },
        .recorder_toggle_mute, .mic_mute_chord => {
            self.recorder.toggleMute();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
        },
        .recorder_set_mute => |m| {
            self.recorder.setMuted(m);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
        },
        .recorder_ptt_set => |held| {
            self.recorder.setPttHeld(held);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
        },
        .request_desktop_hv_confirm => {
            if (self.out_ctrl.canEnableDesktop() == .none) {
                self.safety_modal = .confirm_desktop_hv;
            } else {
                _ = self.out_ctrl.setAmpMode(.desktop);
            }
            self.dirty_refresh = .fast_du;
        },
        .request_fixed_line_out_confirm => {
            if (self.out_ctrl.fixed_line_out) {
                _ = self.out_ctrl.setFixedLineOut(false, true);
                self.dsp_state.volume.syncRouteCap(self.out_ctrl.effectiveAnalogRoute() == .se_3_5mm, self.out_ctrl.hearing_cap_enabled, false);
            } else if (self.out_ctrl.effectiveAnalogRoute() != .bt_tx) {
                self.safety_modal = .confirm_fixed_line_out;
            }
            self.dirty_refresh = .fast_du;
        },
        .confirm_safety_modal => {
            const m = self.safety_modal;
            self.safety_modal = .none;
            if (m == .confirm_desktop_hv) {
                self.handleAction(.{ .select_amp_mode = .desktop });
            } else if (m == .confirm_fixed_line_out and self.out_ctrl.setFixedLineOut(true, true)) {
                self.dsp_state.volume.setLimit(dsp.VolumeControl.max_step);
                self.dsp_state.volume.setStep(dsp.VolumeControl.max_step);
                self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
            }
            self.dirty_refresh = .fast_du;
        },
        .cancel_safety_modal => {
            self.safety_modal = .none;
            self.dirty_refresh = .fast_du;
        },
        else => return false,
    }
    return true;
}
