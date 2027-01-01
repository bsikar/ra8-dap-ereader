//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Action dispatch helpers for `DapApp` (DSP, Recorder, and Safety modals)
//! keeping `app.zig` modular and well under the 950 production-line budget.

const dap_app = @import("app.zig");
const dsp = @import("dsp.zig");
const output = @import("output.zig");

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
            self.recorder.selectSource(src) catch |err| {
                if (err == error.InlineMicAbsent) {
                    self.recorder.setToast("No headset mic detected");
                } else if (err == error.BusyRecording) {
                    self.recorder.setToast("Stop recording to switch mic");
                }
            };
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

pub fn handleExtendedAction(self: *dap_app.DapApp, action: dap_app.Action) bool {
    switch (action) {
        .open_drawer => |dr| {
            self.active_drawer = dr;
            self.dirty_refresh = .fast_du;
        },
        .close_drawer => {
            self.active_drawer = .none;
            self.dirty_refresh = .quality_gc16;
        },
        .queue_jump_index => |qi| {
            if (qi < self.queue_len) {
                self.queue_index = qi;
                self.startCurrentTrack(false);
                self.active_drawer = .none;
                self.dirty_refresh = .fast_du;
            }
        },
        .queue_remove_index => |qi| {
            if (qi < self.queue_len) {
                var i = qi;
                while (i + 1 < self.queue_len) : (i += 1) self.queue[i] = self.queue[i + 1];
                self.queue_len -= 1;
                if (self.queue_len == 0) {
                    self.playback = .stopped;
                    self.queue_index = 0;
                } else if (self.queue_index >= self.queue_len) {
                    self.queue_index = self.queue_len - 1;
                }
                self.dirty_refresh = .fast_du;
            }
        },
        .queue_clear => {
            self.queue_len = 0;
            self.queue_index = 0;
            self.playback = .stopped;
            self.active_drawer = .none;
            self.dirty_refresh = .fast_du;
        },
        .cycle_sleep_timer => {
            self.sleep_timer_mode = self.sleep_timer_mode.next();
            self.sleep_timer.setPreset(self.sleep_timer_mode.toBoardPreset());
            self.dirty_refresh = .fast_du;
        },
        .ab_loop_tap => {
            self.ab_loop.toggleStep(self.position_ms) catch {
                self.ab_loop.setA(self.position_ms);
            };
            self.dirty_refresh = .fast_du;
        },
        .toggle_favorite => {
            if (self.currentTrack()) |tr| toggleFavoriteId(self, tr.id);
            self.dirty_refresh = .fast_du;
        },
        .adjust_balance => |d| {
            self.dsp_state.adjustBalanceHalfDb(d);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .reset_balance => {
            self.dsp_state.resetBalance();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .toggle_mono_downmix => {
            self.dsp_state.toggleMonoDownmix();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .set_user_max_vol_lock => |cap| {
            self.dsp_state.volume.setUserMaxLock(cap);
            saveCurrentRouteProfile(self);
            self.emit(.{ .kind = .set_volume_half_db, .volume_step = self.dsp_state.volume.step });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .eq_reset_flat => {
            self.dsp_state.resetFlat();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .eq_save_custom => {
            self.dsp_state.saveCustomSlot();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
            self.notifyStateChanged();
        },
        .eq_freq_step => |up| {
            self.dsp_state.adjustSelectedBandFreq(up);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
        },
        .eq_q_step => |up| {
            self.dsp_state.adjustSelectedBandQ(up);
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
        },
        .eq_cycle_kind => {
            self.dsp_state.cycleSelectedBandKind();
            self.emit(.{ .kind = .sync_dsp });
            self.dirty_refresh = .fast_du;
        },
        .cycle_sidetone => {
            self.out_ctrl.sidetone_level = self.out_ctrl.sidetone_level.next();
            self.dirty_refresh = .fast_du;
        },
        .toggle_uac2_profile => {
            self.out_ctrl.uac2_profile = self.out_ctrl.uac2_profile.toggle();
            self.dirty_refresh = .fast_du;
        },
        .cycle_usb_data_port => {
            self.out_ctrl.usb_data_port_pref = self.out_ctrl.usb_data_port_pref.next();
            self.dirty_refresh = .fast_du;
        },
        .toggle_desk_meters => {
            self.out_ctrl.desk_meters_enabled = !self.out_ctrl.desk_meters_enabled;
            self.dirty_refresh = .fast_du;
        },
        .rearm_amp_oc => {
            if (self.out_ctrl.fault_class == .recoverable_desktop_oc) {
                self.out_ctrl.fault_class = .none;
                self.dirty_refresh = .fast_du;
            }
        },
        .recorder_start_auto_gain => {
            self.recorder.startAutoGain();
            self.dirty_refresh = .fast_du;
        },
        .recorder_toggle_headset_mic => {
            self.recorder.setHeadsetMicOverride(!self.recorder.headset_mic_override);
            self.dirty_refresh = .fast_du;
        },
        .recorder_play_clip => |ci| {
            if (ci < self.recorder.clip_count) {
                self.recorder.playing_clip_id = self.recorder.clips[ci].id;
                self.dirty_refresh = .fast_du;
            }
        },
        .recorder_delete_clip => |ci| {
            if (self.recorder.deleteClip(ci)) self.dirty_refresh = .fast_du;
        },
        else => return false,
    }
    return true;
}

pub fn activeFaultBannerText(self: *const dap_app.DapApp) ?[]const u8 {
    if (self.out_ctrl.wet_jack_muted) return "Moisture detected in headphone jack - audio muted";
    if (self.out_ctrl.fault_class != .none) return self.out_ctrl.fault_class.bannerText();
    if (self.out_ctrl.emergency_muted) return "Safety mute active (DC or thermal limit)";
    if (self.out_ctrl.otg_overcurrent_fault) return @import("board").usb_crossbar.UsbCrossbarManager.overcurrent_toast;
    if (self.track_load_error != null) return "Could not open audio file - check SD card or format";
    return null;
}

pub fn abLoopLabel(self: *const dap_app.DapApp) []const u8 {
    if (self.ab_loop.active) return "A-B Active (Tap to Clear)";
    if (self.ab_loop.mark_a_ms != null) return "A Set (Tap to Set B)";
    return "Off (Tap to Set A)";
}

pub fn isCurrentTrackFavorite(self: *const dap_app.DapApp) bool {
    const tr = self.currentTrack() orelse return false;
    for (self.favorite_ids[0..self.favorite_count]) |fid| if (fid == tr.id) return true;
    return false;
}

pub fn toggleFavoriteId(self: *dap_app.DapApp, tid: u32) void {
    for (self.favorite_ids[0..self.favorite_count], 0..) |fid, i| {
        if (fid == tid) {
            var j = i;
            while (j + 1 < self.favorite_count) : (j += 1) self.favorite_ids[j] = self.favorite_ids[j + 1];
            self.favorite_count -= 1;
            return;
        }
    }
    if (self.favorite_count < self.favorite_ids.len) {
        self.favorite_ids[self.favorite_count] = tid;
        self.favorite_count += 1;
    }
}

pub fn saveCurrentRouteProfile(self: *dap_app.DapApp) void {
    const idx: usize = @backingInt(self.out_ctrl.route);
    if (idx >= self.route_profiles.len) return;
    self.route_profiles[idx] = .{
        .volume_step = self.dsp_state.volume.step,
        .max_volume_lock = self.dsp_state.volume.user_max_lock_step,
        .high_gain = (self.out_ctrl.portable_gain == .high_9p5db),
        .amp_mode = self.out_ctrl.amp_mode,
        .eq_preset = self.dsp_state.preset,
        .dac_filter = self.dsp_state.dac_filter,
    };
}

pub fn restoreRouteProfile(self: *dap_app.DapApp, route: output.OutputRoute) void {
    const idx: usize = @backingInt(route);
    if (idx >= self.route_profiles.len) return;
    const rp = self.route_profiles[idx];
    self.dsp_state.volume.setUserMaxLock(rp.max_volume_lock);
    self.dsp_state.volume.setStep(rp.volume_step);
    self.out_ctrl.portable_gain = if (rp.high_gain) .high_9p5db else .low_6db;
    self.dsp_state.dac_filter = rp.dac_filter;
}

pub fn tickSleepTimer(self: *dap_app.DapApp, dt_ms: u32) void {
    if (self.sleep_timer_mode == .off) return;
    const st_res = self.sleep_timer.tick(dt_ms);
    if (st_res == .pause_now) {
        self.sleep_timer_mode = .off;
        if (self.playback == .playing) {
            self.playback = .paused;
            self.emit(.{ .kind = .pause });
            self.dirty_refresh = .fast_du;
        }
    }
}

pub fn handleSleepEndOfTrack(self: *dap_app.DapApp) bool {
    if (self.sleep_timer_mode == .end_of_track and self.sleep_timer.onTrackEnded()) {
        self.sleep_timer_mode = .off;
        self.playback = .paused;
        self.emit(.{ .kind = .pause });
        self.dirty_refresh = .fast_du;
        return true;
    }
    return false;
}
