//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zig zero-heap touch hit-testing & `fw_drv_audio` Phase-2 action
//! controller for the DAP app.
//! All touch hitboxes are queried strictly from `layout.zig` (`lo.<widget>.contains`)
//! so rendering and input geometry stay single-source across viewports.

const std = @import("std");
const dap_app = @import("app.zig");
const dap_dsp = @import("dsp.zig");
const dap_lib = @import("library.zig");
const dap_out = @import("output.zig");
const dap_layout = @import("layout.zig");
const render_panels = @import("render_panels.zig");
const render_modals = @import("render_modals.zig");
const render_usb_dac = @import("render_usb_dac.zig");
const lib_nav_mod = @import("library_nav.zig");

pub const TouchKind = enum(u8) { tap, drag, long_press, swipe_left, swipe_right, swipe_up, swipe_down };

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16,
    y: u16,
};

pub const DacFilterPreset = dap_dsp.DacFilterPreset;

pub const DsdTransportMode = enum(u8) {
    pcm,
    dsd_native,
    dsd_dop,

    pub fn next(self: DsdTransportMode) DsdTransportMode {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 3));
    }
};

pub const BtCodecProfileChoice = enum(u8) {
    audiophile_hi_res,
    low_latency,
    compatibility_aac_sbc,
    sbc_only,

    pub fn next(self: BtCodecProfileChoice) BtCodecProfileChoice {
        return @fromBackingInt(@intCast((@backingInt(self) + 1) % 4));
    }
};

/// State for ES9039Q2M advanced hardware controls + wet-jack lockout.
pub const HardwareDspControls = struct {
    dac_filter: DacFilterPreset = .linear_phase_fast_apodizing,
    thd_c2_ch1: i16 = 0,
    thd_c2_ch2: i16 = 0,
    thd_c3_ch1: i16 = 0,
    thd_c3_ch2: i16 = 0,
    dsd_mode: DsdTransportMode = .pcm,
    bt_profile: BtCodecProfileChoice = .audiophile_hi_res,
    wet_jack_locked: bool = false,
};

pub const HitResult = enum(u8) {
    none,
    header_back,
    nav_tab,
    browse_tab,
    library_track,
    transport_prev,
    transport_play_pause,
    transport_next,
    scrubber_seek,
    eq_band_drag,
    output_route_card,
    amp_mode_card,
    swipe_action,
    transport_shuffle,
    transport_repeat,
    volume_control,
    eq_control_pill,
    eq_preset_pill,
    eq_fine_adjust,
    recorder_control,
    dac_filter_card,
    track_action_sheet_open,
    track_sheet_play_now,
    track_sheet_play_next,
    track_sheet_add_queue,
    track_sheet_info,
    track_sheet_dismiss,
    safety_modal_action,
    library_pager,
    library_drill_open,
    library_drill_back,
    library_play_all,
    library_az_jump,
    error_banner_skip,
    error_banner_dismiss,
};

/// Pixel-accurate touch controller strictly backed by `src/apps/dap/layout.zig`.
pub const TouchController = struct {
    pub fn handleTouch(app: *dap_app.DapApp, vw: u16, vh: u16, input: TouchInput) HitResult {
        if (vw == 0 or vh == 0) return .none;
        const lo = dap_layout.Layout.compute(vw, vh, app.out_ctrl.active_lockout != .none);
        if (app.safety_modal != .none) {
            if (input.kind != .tap) return .none;
            const px: i32 = input.x;
            const py: i32 = input.y;
            if (lo.safety_modal_confirm.contains(px, py)) {
                app.handleAction(.confirm_safety_modal);
            } else {
                app.handleAction(.cancel_safety_modal);
            }
            return .safety_modal_action;
        }
        if (app.track_modal != .none) {
            return handleTrackModalTouch(app, &lo, input);
        }
        if (app.track_load_error != null and input.kind == .tap) {
            const epx: i32 = input.x;
            const epy: i32 = input.y;
            if (app.nextQueuedTrackId() != null and lo.err_skip_btn.contains(epx, epy)) {
                app.handleAction(.skip_failed_track);
                return .error_banner_skip;
            }
            if (lo.err_dismiss_btn.contains(epx, epy)) {
                app.handleAction(.dismiss_track_error);
                return .error_banner_dismiss;
            }
        }

        if (input.kind == .swipe_up and app.screen == .library) {
            app.handleAction(.lib_page_next);
            return .library_pager;
        }
        if (input.kind == .swipe_down and app.screen == .library) {
            app.handleAction(.lib_page_prev);
            return .library_pager;
        }
        if (input.kind == .swipe_left) {
            if (app.screen == .now_playing) {
                if (lo.np_scrubber_hit.contains(input.x, input.y)) return .scrubber_seek;
                app.handleAction(.next_track);
                return .swipe_action;
            } else if (app.screen == .eq_editor and lo.eq_chart.contains(input.x, input.y)) {
                return .eq_band_drag;
            } else if (app.screen == .library) {
                app.handleAction(.next_browse_tab);
                return .swipe_action;
            }
            return .none;
        }
        if (input.kind == .swipe_right) {
            if (app.screen == .now_playing) {
                if (lo.np_scrubber_hit.contains(input.x, input.y)) return .scrubber_seek;
                app.handleAction(.prev_track);
                return .swipe_action;
            } else if (app.screen == .eq_editor and lo.eq_chart.contains(input.x, input.y)) {
                return .eq_band_drag;
            } else if (app.screen == .library) {
                app.handleAction(.prev_browse_tab);
                return .swipe_action;
            }
            return .none;
        }

        const px: i32 = input.x;
        const py: i32 = input.y;

        if (input.kind == .tap and !lo.header_back_pill.isEmpty() and lo.header_back_pill.contains(px, py)) {
            if (app.screen == .library and app.lib_nav.isDrilled()) {
                app.handleAction(.drill_back);
                return .library_drill_back;
            }
            if (app.screen != .library) {
                app.handleAction(.back);
            }
            return .header_back;
        }

        if (input.kind == .tap and lo.nav_bar.contains(px, py)) {
            for (lo.nav_tabs, 0..) |tab_r, idx| {
                if (tab_r.contains(px, py)) {
                    app.handleAction(.{ .open_screen = @fromBackingInt(@intCast(idx)) });
                    return .nav_tab;
                }
            }
        }

        if (app.active_drawer != .none and input.kind == .tap) {
            return handleActiveDrawerTouch(app, &lo, px, py);
        }
        return switch (app.screen) {
            .library => handleLibraryTouch(app, &lo, input),
            .now_playing => handleNowPlayingTouch(app, &lo, input),
            .eq_editor => handleEqTouch(app, &lo, input),
            .output_amp => handleOutputAmpTouch(app, &lo, input),
            .recorder => handleRecorderTouch(app, &lo, input),
            .usb_dac => handleUsbDacTouch(app, &lo, px, py),
        };
    }

    fn handleTrackModalTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (app.track_modal == .action_sheet) {
            if (lo.track_sheet_btns[0].contains(px, py)) {
                app.handleAction(.track_action_play_now);
                return .track_sheet_play_now;
            }
            if (lo.track_sheet_btns[1].contains(px, py)) {
                app.handleAction(.track_action_play_next);
                return .track_sheet_play_next;
            }
            if (lo.track_sheet_btns[2].contains(px, py)) {
                app.handleAction(.track_action_add_to_queue);
                return .track_sheet_add_queue;
            }
            if (lo.track_sheet_btns[3].contains(px, py)) {
                app.handleAction(.track_action_info);
                return .track_sheet_info;
            }
            if (lo.track_sheet_cancel.contains(px, py) or !lo.track_sheet_card.contains(px, py)) {
                app.handleAction(.dismiss_track_modal);
                return .track_sheet_dismiss;
            }
            return .none;
        }

        if (app.track_modal == .track_info) {
            if (lo.track_info_close.contains(px, py) or !lo.track_info_card.contains(px, py)) {
                app.handleAction(.dismiss_track_modal);
                return .track_sheet_dismiss;
            }
        }
        return .none;
    }

    fn resolveTrackIdForRow(app: *const dap_app.DapApp, row: usize) ?u32 {
        var ids: [dap_lib.max_tracks]u32 = undefined;
        var names: [dap_lib.max_tracks][]const u8 = undefined;
        return switch (app.browse_tab) {
            .tracks => blk: {
                const n = app.lib.collectMusicTracks(&ids);
                break :blk if (row < n) ids[row] else null;
            },
            .audiobooks => blk: {
                const n = app.lib.collectAudiobooks(&ids);
                break :blk if (row < n) ids[row] else null;
            },
            .artists => blk: {
                const n = app.lib.collectUniqueArtists(&names);
                if (row >= n) break :blk null;
                const cnt = app.lib.collectTracksByArtist(names[row], &ids);
                break :blk if (cnt > 0) ids[0] else null;
            },
            .albums => blk: {
                const n = app.lib.collectUniqueAlbums(null, &names);
                if (row >= n) break :blk null;
                const cnt = app.lib.collectTracksByAlbum(names[row], &ids);
                break :blk if (cnt > 0) ids[0] else null;
            },
            .folders => blk: {
                const n = app.lib.collectUniqueFolders(&names);
                if (row >= n) break :blk null;
                const cnt = app.lib.collectTracksByFolder(names[row], &ids);
                break :blk if (cnt > 0) ids[0] else null;
            },
            .cue_sheets => if (row < app.lib.cue_count and app.lib.cue_sheets[row].track_count > 0)
                app.lib.cue_sheets[row].tracks()[0]
            else
                null,
            .playlists => if (row < app.lib.playlist_count and app.lib.playlists[row].track_count > 0)
                app.lib.playlists[row].tracks()[0]
            else
                null,
        };
    }

    fn openLongPressModalForRow(app: *dap_app.DapApp, row: usize) bool {
        var ids: [dap_lib.max_tracks]u32 = undefined;
        var names: [dap_lib.max_tracks][]const u8 = undefined;
        if (app.lib_nav.isDrilled()) {
            if (app.lib_nav.drill_level == .artist_albums) {
                const n = app.lib.collectUniqueAlbums(app.lib_nav.drillArtist(), &names);
                if (row >= n) return false;
                const cnt = app.lib.collectTracksByAlbum(names[row], &ids);
                if (cnt == 0) return false;
                app.handleAction(.{ .open_group_action_sheet = .{ .kind = .album, .name = names[row], .id = 0, .fallback_track_id = ids[0] } });
                return true;
            }
            const n = app.lib_nav.collectDrilledTrackIds(&app.lib, &ids);
            if (row >= n) return false;
            app.handleAction(.{ .open_track_action_sheet = ids[row] });
            return true;
        }
        switch (app.browse_tab) {
            .tracks, .audiobooks => {
                const tid = resolveTrackIdForRow(app, row) orelse return false;
                app.handleAction(.{ .open_track_action_sheet = tid });
                return true;
            },
            .artists => {
                const n = app.lib.collectUniqueArtists(&names);
                if (row >= n) return false;
                const cnt = app.lib.collectTracksByArtist(names[row], &ids);
                if (cnt == 0) return false;
                app.handleAction(.{ .open_group_action_sheet = .{ .kind = .artist, .name = names[row], .id = 0, .fallback_track_id = ids[0] } });
                return true;
            },
            .albums => {
                const n = app.lib.collectUniqueAlbums(null, &names);
                if (row >= n) return false;
                const cnt = app.lib.collectTracksByAlbum(names[row], &ids);
                if (cnt == 0) return false;
                app.handleAction(.{ .open_group_action_sheet = .{ .kind = .album, .name = names[row], .id = 0, .fallback_track_id = ids[0] } });
                return true;
            },
            .folders => {
                const n = app.lib.collectUniqueFolders(&names);
                if (row >= n) return false;
                const cnt = app.lib.collectTracksByFolder(names[row], &ids);
                if (cnt == 0) return false;
                app.handleAction(.{ .open_group_action_sheet = .{ .kind = .folder, .name = names[row], .id = 0, .fallback_track_id = ids[0] } });
                return true;
            },
            .cue_sheets => {
                if (row >= app.lib.cue_count or app.lib.cue_sheets[row].track_count == 0) return false;
                const c = &app.lib.cue_sheets[row];
                app.handleAction(.{ .open_group_action_sheet = .{ .kind = .cue_sheet, .name = c.title(), .id = c.id, .fallback_track_id = c.tracks()[0] } });
                return true;
            },
            .playlists => {
                if (row >= app.lib.playlist_count or app.lib.playlists[row].track_count == 0) return false;
                const pl = &app.lib.playlists[row];
                app.handleAction(.{ .open_group_action_sheet = .{ .kind = .playlist, .name = pl.name(), .id = pl.id, .fallback_track_id = pl.tracks()[0] } });
                return true;
            },
        }
    }

    fn handleLibraryTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap and input.kind != .long_press) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;
        const drilled = app.lib_nav.isDrilled();
        const list_r = lo.libraryListFor(drilled);
        const off = app.currentLibOffset();

        if (input.kind == .long_press) {
            if (list_r.contains(px, py) and lo.lib_row_h > 0) {
                const vis_row = (input.y - list_r.y) / lo.lib_row_h;
                if (!lo.libraryRowHitFor(vis_row, drilled).contains(px, py)) return .none;
                const row = off + vis_row;
                app.selected_index = row;
                if (openLongPressModalForRow(app, row)) return .track_action_sheet_open;
            }
            return .none;
        }

        for (lo.browse_tabs, 0..) |tab_r, idx| {
            if (tab_r.contains(px, py)) {
                app.handleAction(.{ .select_browse_tab = @fromBackingInt(@intCast(idx)) });
                return .browse_tab;
            }
        }
        if (drilled) {
            if (lo.lib_drill_back.contains(px, py)) {
                app.handleAction(.drill_back);
                return .library_drill_back;
            }
            if (lo.lib_drill_play_all.contains(px, py)) {
                app.handleAction(.play_drilled_all);
                return .library_play_all;
            }
        }
        if (!lo.lib_az_rail.isEmpty() and lo.lib_az_rail.contains(px, py)) {
            const letters = lib_nav_mod.az_letters;
            const rel_y: usize = input.y -| lo.lib_az_rail.y;
            const idx: usize = @min((rel_y * letters.len) / @max(@as(usize, lo.lib_az_rail.h), 1), letters.len - 1);
            app.handleAction(.{ .lib_jump_letter = letters[idx] });
            return .library_az_jump;
        }
        if (lo.lib_pager_prev.contains(px, py)) {
            app.handleAction(.lib_page_prev);
            return .library_pager;
        }
        if (lo.lib_pager_next.contains(px, py)) {
            app.handleAction(.lib_page_next);
            return .library_pager;
        }
        if (list_r.contains(px, py) and lo.lib_row_h > 0) {
            const vis_row = (input.y - list_r.y) / lo.lib_row_h;
            if (!lo.libraryRowHitFor(vis_row, drilled).contains(px, py)) return .none;
            const row = off + vis_row;
            if (drilled) {
                if (app.lib_nav.drill_level == .artist_albums) {
                    var names: [dap_lib.max_tracks][]const u8 = undefined;
                    const n = app.lib.collectUniqueAlbums(app.lib_nav.drillArtist(), &names);
                    if (row < n) {
                        app.selected_index = row;
                        app.handleAction(.{ .drill_album = .{ .name = names[row], .from_artist = true } });
                        return .library_drill_open;
                    }
                } else {
                    var ids: [dap_lib.max_tracks]u32 = undefined;
                    const n = app.lib_nav.collectDrilledTrackIds(&app.lib, &ids);
                    if (row < n) {
                        app.selected_index = row;
                        app.handleAction(.{ .play_track_id = ids[row] });
                        return .library_track;
                    }
                }
                return .none;
            }
            switch (app.browse_tab) {
                .artists => {
                    var names: [dap_lib.max_tracks][]const u8 = undefined;
                    var ids: [dap_lib.max_tracks]u32 = undefined;
                    const n = app.lib.collectUniqueArtists(&names);
                    if (row < n) {
                        app.selected_index = row;
                        if (app.lib.collectTracksByArtist(names[row], &ids) <= 1) {
                            app.handleAction(.{ .play_artist = names[row] });
                            return .library_track;
                        }
                        app.handleAction(.{ .drill_artist = names[row] });
                        return .library_drill_open;
                    }
                },
                .albums => {
                    var names: [dap_lib.max_tracks][]const u8 = undefined;
                    var ids: [dap_lib.max_tracks]u32 = undefined;
                    const n = app.lib.collectUniqueAlbums(null, &names);
                    if (row < n) {
                        app.selected_index = row;
                        if (app.lib.collectTracksByAlbum(names[row], &ids) <= 1) {
                            app.handleAction(.{ .play_album = names[row] });
                            return .library_track;
                        }
                        app.handleAction(.{ .drill_album = .{ .name = names[row], .from_artist = false } });
                        return .library_drill_open;
                    }
                },
                .tracks => {
                    var ids: [dap_lib.max_tracks]u32 = undefined;
                    const n = app.lib.collectMusicTracks(&ids);
                    if (row < n) {
                        app.selected_index = row;
                        app.handleAction(.{ .play_track_id = ids[row] });
                        return .library_track;
                    }
                },
                .folders => {
                    var names: [dap_lib.max_tracks][]const u8 = undefined;
                    var ids: [dap_lib.max_tracks]u32 = undefined;
                    const n = app.lib.collectUniqueFolders(&names);
                    if (row < n) {
                        app.selected_index = row;
                        if (app.lib.collectTracksByFolder(names[row], &ids) <= 1) {
                            app.handleAction(.{ .play_folder = names[row] });
                            return .library_track;
                        }
                        app.handleAction(.{ .drill_folder = names[row] });
                        return .library_drill_open;
                    }
                },
                .cue_sheets => {
                    if (row < app.lib.cue_count) {
                        app.selected_index = row;
                        app.handleAction(.{ .play_cue_sheet = app.lib.cue_sheets[row].id });
                        return .library_track;
                    }
                },
                .playlists => {
                    if (row < app.lib.playlist_count) {
                        app.selected_index = row;
                        app.handleAction(.{ .play_playlist = app.lib.playlists[row].id });
                        return .library_track;
                    }
                },
                .audiobooks => {
                    var ids: [dap_lib.max_tracks]u32 = undefined;
                    const n = app.lib.collectAudiobooks(&ids);
                    if (row < n) {
                        app.selected_index = row;
                        app.handleAction(.{ .play_track_id = ids[row] });
                        return .library_track;
                    }
                },
            }
        }
        return .none;
    }

    fn handleNowPlayingTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, input: TouchInput) HitResult {
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (lo.np_scrubber_hit.contains(px, py) and lo.np_scrubber.w > 0) {
            const rel: u32 = input.x -| lo.np_scrubber.x;
            const target_ms: u32 = @intCast((@as(u64, @min(rel, lo.np_scrubber.w)) * app.duration_ms) / lo.np_scrubber.w);
            app.handleAction(.{ .seek_to_ms = target_ms });
            return .scrubber_seek;
        }

        if (input.kind != .tap) return .none;
        if (app.out_ctrl.fault_class == .recoverable_desktop_oc and render_modals.faultRearmButtonRect(lo).contains(px, py)) {
            app.handleAction(.rearm_amp_oc);
            return .amp_mode_card;
        }
        if (lo.np_track_count.contains(px, py)) {
            app.handleAction(.{ .open_drawer = .queue });
            return .track_action_sheet_open;
        }
        if (lo.np_seek_back_15.contains(px, py)) {
            app.handleAction(.{ .seek_relative_ms = -15_000 });
            return .scrubber_seek;
        }
        if (lo.np_seek_fwd_15.contains(px, py)) {
            app.handleAction(.{ .seek_relative_ms = 15_000 });
            return .scrubber_seek;
        }
        if (lo.np_overflow_pill.contains(px, py)) {
            app.handleAction(.{ .open_drawer = .overflow });
            return .track_action_sheet_open;
        }
        if (lo.np_shuffle.contains(px, py)) {
            app.handleAction(.toggle_shuffle);
            return .transport_shuffle;
        }
        if (lo.np_repeat.contains(px, py)) {
            app.handleAction(.cycle_repeat);
            return .transport_repeat;
        }
        if (lo.np_prev.contains(px, py)) {
            app.handleAction(.prev_track);
            return .transport_prev;
        }
        if (lo.np_play_pause.contains(px, py)) {
            app.handleAction(.toggle_play_pause);
            return .transport_play_pause;
        }
        if (lo.np_next.contains(px, py)) {
            app.handleAction(.next_track);
            return .transport_next;
        }
        if (lo.np_vol_btns[0].contains(px, py)) {
            app.handleAction(.{ .volume_down = 4 });
            return .volume_control;
        }
        if (lo.np_vol_btns[1].contains(px, py)) {
            app.handleAction(.toggle_mute);
            return .volume_control;
        }
        if (lo.np_vol_btns[2].contains(px, py)) {
            app.handleAction(.{ .volume_up = 4 });
            return .volume_control;
        }
        if (lo.np_vol_fine_btns[0].contains(px, py)) {
            app.handleAction(.{ .volume_down = 1 });
            return .volume_control;
        }
        if (lo.np_vol_fine_btns[1].contains(px, py)) {
            app.handleAction(.{ .volume_up = 1 });
            return .volume_control;
        }
        return .none;
    }

    fn handleEqTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, input: TouchInput) HitResult {
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (input.kind == .tap) {
            if (lo.eq_pills[0].contains(px, py)) {
                app.handleAction(.{ .apply_eq_preset = app.dsp_state.preset.nextPreset() });
                return .eq_control_pill;
            }
            if (lo.eq_pills[1].contains(px, py)) {
                app.handleAction(.cycle_crossfeed);
                return .eq_control_pill;
            }
            if (lo.eq_pills[2].contains(px, py)) {
                app.handleAction(.cycle_loudness);
                return .eq_control_pill;
            }
            if (lo.eq_pills[3].contains(px, py)) {
                app.handleAction(.toggle_eq);
                return .eq_control_pill;
            }
        }

        if (lo.eq_chart.contains(px, py) and lo.eq_chart.h >= 24) {
            const col_w: u16 = lo.eq_chart.w / @as(u16, dap_dsp.eq_band_count);
            if (col_w == 0) return .none;
            const band: usize = @min((input.x - lo.eq_chart.x) / col_w, dap_dsp.eq_band_count - 1);
            const rel_y: i32 = @intCast(input.y - lo.eq_chart.y);
            const mid: i32 = @intCast(lo.eq_chart.h / 2);
            const half_h: i32 = @max(mid - 18, 1);
            const gain_raw: i32 = @divTrunc((mid - rel_y) * dap_dsp.eq_max_half_db, half_h);
            const gain: i8 = @intCast(std.math.clamp(gain_raw, dap_dsp.eq_min_half_db, dap_dsp.eq_max_half_db));
            app.setEqBand(band, gain) catch return .none;
            return .eq_band_drag;
        }

        if (input.kind != .tap) return .none;
        if (lo.eq_fine_btns[0].contains(px, py)) {
            app.handleAction(.{ .eq_adjust_band = -1 });
            return .eq_fine_adjust;
        }
        if (lo.eq_fine_btns[1].contains(px, py)) {
            const sb = @min(app.dsp_state.selected_band, dap_dsp.eq_band_count - 1);
            app.setEqBand(sb, 0) catch return .none;
            return .eq_fine_adjust;
        }
        if (lo.eq_fine_btns[2].contains(px, py)) {
            app.handleAction(.{ .eq_adjust_band = 1 });
            return .eq_fine_adjust;
        }

        if (lo.eq_peq_btns[0].contains(px, py)) {
            app.handleAction(.{ .eq_freq_step = true });
            return .eq_fine_adjust;
        }
        if (lo.eq_peq_btns[1].contains(px, py)) {
            app.handleAction(.{ .eq_q_step = true });
            return .eq_fine_adjust;
        }
        if (lo.eq_peq_btns[2].contains(px, py)) {
            app.handleAction(.eq_cycle_kind);
            return .eq_fine_adjust;
        }
        if (lo.eq_peq_btns[3].contains(px, py)) {
            app.handleAction(.eq_reset_flat);
            return .eq_preset_pill;
        }
        if (lo.eq_peq_btns[4].contains(px, py)) {
            app.handleAction(.eq_save_custom);
            return .eq_preset_pill;
        }

        const quick_presets = [_]dap_dsp.EqPreset{ .flat, .reference, .bass_boost, .vocal, .classical, .jazz, .rock, .electronic, .warm_tube };
        for (quick_presets, 0..) |pr, idx| {
            if (lo.eq_presets[idx].contains(px, py)) {
                app.handleAction(.{ .apply_eq_preset = pr });
                return .eq_preset_pill;
            }
        }
        return .none;
    }

    fn handleOutputAmpTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        const routes = [_]dap_out.OutputRoute{ .se_3_5mm, .bal_4_4mm, .bluetooth, .usb_dac };
        for (routes, 0..) |r, idx| {
            if (lo.amp_routes[idx].contains(px, py)) {
                app.handleAction(.{ .select_output_route = r });
                return .output_route_card;
            }
        }
        if (lo.amp_lineout_pill.contains(px, py)) {
            app.handleAction(.request_fixed_line_out_confirm);
            return .amp_mode_card;
        }
        const modes = [_]dap_out.AmpMode{ .portable, .desktop };
        for (modes, 0..) |m, idx| {
            if (lo.amp_modes[idx].contains(px, py)) {
                if (m == .desktop and app.out_ctrl.amp_mode != .desktop) {
                    app.handleAction(.request_desktop_hv_confirm);
                } else {
                    app.handleAction(.{ .select_amp_mode = m });
                }
                return .amp_mode_card;
            }
        }
        if (lo.amp_dac_card.contains(px, py)) {
            if (render_panels.dacThdPillRect(lo.amp_dac_card, lo.compact).contains(px, py)) {
                app.handleAction(.toggle_thd_comp);
                return .dac_filter_card;
            }
            if (!lo.compact) {
                for (0..8) |fi| {
                    if (render_panels.dacFilterPresetPillRect(lo.amp_dac_card, fi).contains(px, py)) {
                        app.handleAction(.{ .select_dac_filter = @fromBackingInt(@as(u3, @intCast(fi))) });
                        return .dac_filter_card;
                    }
                }
            }
            app.handleAction(.cycle_dac_filter);
            return .dac_filter_card;
        }
        return .none;
    }

    fn handleRecorderTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, input: TouchInput) HitResult {
        if (input.kind != .tap) return .none;
        const px: i32 = input.x;
        const py: i32 = input.y;

        if (render_panels.recorderMutePillRect(lo.rec_status_card, lo.compact).contains(px, py)) {
            app.handleAction(.recorder_toggle_mute);
            return .recorder_control;
        }
        if (lo.rec_btns[0].contains(px, py)) {
            if (app.recorder.state == .recording) {
                app.handleAction(.recorder_pause);
            } else {
                app.handleAction(.recorder_start);
            }
            return .recorder_control;
        }
        if (lo.rec_btns[1].contains(px, py)) {
            app.handleAction(.recorder_stop_save);
            return .recorder_control;
        }
        if (lo.rec_btns[2].contains(px, py)) {
            const next_src: dap_out.MicSource = if (app.recorder.source == .mems_im73a135) .inline_trrs_ctia else .mems_im73a135;
            app.handleAction(.{ .recorder_select_source = next_src });
            return .recorder_control;
        }
        if (lo.rec_gain_minus.contains(px, py)) {
            app.handleAction(.{ .recorder_gain_delta = -3 });
            return .recorder_control;
        }
        if (lo.rec_gain_plus.contains(px, py)) {
            app.handleAction(.{ .recorder_gain_delta = 3 });
            return .recorder_control;
        }
        if (lo.rec_hpf_toggle.contains(px, py)) {
            app.handleAction(.recorder_toggle_hpf);
            return .recorder_control;
        }
        return .none;
    }

    fn handleActiveDrawerTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, px: i32, py: i32) HitResult {
        switch (app.active_drawer) {
            .queue => {
                const r = render_modals.computeQueueDrawerRects(lo);
                if (r.close_btn.contains(px, py) or !r.sheet.contains(px, py)) {
                    app.handleAction(.close_drawer);
                    return .track_sheet_dismiss;
                }
                if (r.clear_btn.contains(px, py)) {
                    app.handleAction(.queue_clear);
                    return .track_sheet_dismiss;
                }
                for (0..8) |slot| {
                    const qi = app.queue_scroll_offset + slot;
                    if (qi >= app.queue_len) break;
                    if (r.row_remove[slot].contains(px, py)) {
                        app.handleAction(.{ .queue_remove_index = qi });
                        return .library_track;
                    }
                    if (r.rows[slot].contains(px, py)) {
                        app.handleAction(.{ .queue_jump_index = qi });
                        return .library_track;
                    }
                }
            },
            .overflow => {
                const r = render_modals.computeOverflowDrawerRects(lo);
                if (r.close_btn.contains(px, py) or !r.sheet.contains(px, py)) {
                    app.handleAction(.close_drawer);
                    return .track_sheet_dismiss;
                }
                if (r.sleep_btn.contains(px, py)) {
                    app.handleAction(.cycle_sleep_timer);
                    return .transport_repeat;
                }
                if (r.ab_loop_btn.contains(px, py)) {
                    app.handleAction(.ab_loop_tap);
                    return .transport_repeat;
                }
                if (r.gapless_btn.contains(px, py)) {
                    app.handleAction(.toggle_gapless);
                    return .transport_repeat;
                }
                if (r.fav_btn.contains(px, py)) {
                    app.handleAction(.toggle_favorite);
                    return .transport_repeat;
                }
                if (r.info_btn.contains(px, py)) {
                    app.handleAction(.close_drawer);
                    if (app.currentTrack()) |tr| app.handleAction(.{ .open_track_action_sheet = tr.id });
                    return .track_action_sheet_open;
                }
            },
            .filter_picker => {
                const r = render_modals.computeFilterPickerRects(lo);
                if (r.close_btn.contains(px, py) or !r.sheet.contains(px, py)) {
                    app.handleAction(.close_drawer);
                    return .track_sheet_dismiss;
                }
                for (0..8) |i| {
                    if (r.items[i].contains(px, py)) {
                        app.handleAction(.{ .select_dac_filter = @fromBackingInt(@as(u3, @intCast(i))) });
                        app.handleAction(.close_drawer);
                        return .dac_filter_card;
                    }
                }
            },
            .dual_jack => {
                const r = render_modals.computeDualJackRects(lo);
                if (r.use_35.contains(px, py)) {
                    app.handleAction(.{ .select_output_route = .se_3_5mm });
                    app.handleAction(.close_drawer);
                    return .output_route_card;
                }
                if (r.use_44.contains(px, py)) {
                    app.handleAction(.{ .select_output_route = .bal_4_4mm });
                    app.handleAction(.close_drawer);
                    return .output_route_card;
                }
                app.handleAction(.close_drawer);
                return .track_sheet_dismiss;
            },
            .none => {},
        }
        return .none;
    }

    fn handleUsbDacTouch(app: *dap_app.DapApp, lo: *const dap_layout.Layout, px: i32, py: i32) HitResult {
        const r = render_usb_dac.computeUsbDacRects(lo);
        if (r.profile_pill.contains(px, py)) {
            app.handleAction(.toggle_uac2_profile);
            return .output_route_card;
        }
        if (r.sidetone_pill.contains(px, py)) {
            app.handleAction(.cycle_sidetone);
            return .output_route_card;
        }
        if (r.port_pill.contains(px, py)) {
            app.handleAction(.cycle_usb_data_port);
            return .output_route_card;
        }
        if (r.meters_pill.contains(px, py)) {
            app.handleAction(.toggle_desk_meters);
            return .output_route_card;
        }
        if (r.vol_down.contains(px, py)) {
            app.handleAction(.{ .volume_down = 1 });
            return .volume_control;
        }
        if (r.vol_mute.contains(px, py)) {
            app.handleAction(.toggle_mute);
            return .volume_control;
        }
        if (r.vol_up.contains(px, py)) {
            app.handleAction(.{ .volume_up = 1 });
            return .volume_control;
        }
        return .none;
    }
};

/// Typed bridge into `fw_drv_audio` Phase-2 (`es9039q2m_dsp`, `ctia_detect`, `bt_controller`).
pub fn AudioDriverPhase2Bridge(comptime AudioDrv: type) type {
    return struct {
        pub fn mapFilter(preset: DacFilterPreset) AudioDrv.es9039q2m.FilterPreset {
            return @fromBackingInt(@intCast(@backingInt(preset)));
        }

        pub fn applyFilter(dac: *AudioDrv.es9039q2m.Es9039q2m, ctrl: *const HardwareDspControls) !void {
            try AudioDrv.es9039q2m_dsp.applyFilterVerified(dac, mapFilter(ctrl.dac_filter), 5);
        }

        pub fn applyThdProfile(dac: *AudioDrv.es9039q2m.Es9039q2m, ctrl: *const HardwareDspControls) !void {
            const prof = AudioDrv.es9039q2m_dsp.ThdProfile{
                .comp = .{
                    .c2_ch1 = ctrl.thd_c2_ch1,
                    .c2_ch2 = ctrl.thd_c2_ch2,
                    .c3_ch1 = ctrl.thd_c3_ch1,
                    .c3_ch2 = ctrl.thd_c3_ch2,
                },
            };
            _ = try AudioDrv.es9039q2m_dsp.applyThdProfileVerified(dac, prof.clamped());
        }

        pub fn mapBtProfile(choice: BtCodecProfileChoice) AudioDrv.bt_controller.CodecProfile {
            return switch (choice) {
                .audiophile_hi_res => .audiophile_hi_res,
                .low_latency => .low_latency,
                .compatibility_aac_sbc => .compatibility_aac_sbc,
                .sbc_only => .sbc_only,
            };
        }

        pub fn applyBtCodecProfile(bt_ctrl: *AudioDrv.bt_controller.BtAudioController, ctrl: *const HardwareDspControls) !void {
            try bt_ctrl.applyProfile(mapBtProfile(ctrl.bt_profile));
        }

        /// Translates `ctia_detect.ButtonEvent` (Play/Vol+/Vol-) directly into `DapApp` actions.
        pub fn dispatchCtiaButton(app: *dap_app.DapApp, ev: AudioDrv.ctia_detect.ButtonEvent) bool {
            switch (ev) {
                .none => return false,
                .short_press => |btn| switch (btn) {
                    .play_pause => app.handleAction(.toggle_play_pause),
                    .volume_up => app.handleAction(.{ .volume_up = 2 }),
                    .volume_down => app.handleAction(.{ .volume_down = 2 }),
                    else => return false,
                },
                .double_press => |btn| switch (btn) {
                    .play_pause => app.handleAction(.next_track),
                    else => return false,
                },
                .long_press => |btn| switch (btn) {
                    .play_pause => app.handleAction(.prev_track),
                    .volume_up => app.handleAction(.{ .volume_up = 6 }),
                    .volume_down => app.handleAction(.{ .volume_down = 6 }),
                    else => return false,
                },
            }
            return true;
        }

        /// Mirrors `WetJackGuard.isLockedOut()` into `HardwareDspControls` and enforces safe mute.
        pub fn syncWetJackGuard(
            app: *dap_app.DapApp,
            ctrl: *HardwareDspControls,
            guard: *const AudioDrv.ctia_detect.WetJackGuard,
        ) bool {
            const locked = guard.isLockedOut();
            ctrl.wet_jack_locked = locked;
            app.out_ctrl.setWetJackMute(locked);
            if (locked) {
                if (app.out_ctrl.amp_mode == .desktop) {
                    app.out_ctrl.amp_mode = .portable;
                }
                if (app.playback == .playing) {
                    app.handleAction(.toggle_play_pause);
                }
                app.dirty_refresh = .fast_du;
            }
            return locked;
        }
    };
}

test "dap interaction hits library tabs, rows, scrubber, transport, 10-band eq drag, and amp cards" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "One", .artist = "A", .album = "Alb", .duration_ms = 200_000 });
    try dap.lib.addTrack(.{ .id = 2, .title = "Two", .artist = "A", .album = "Alb", .duration_ms = 200_000 });

    // Library tab tap (index 2 = tracks) and track row 0 tap -> opens Now Playing.
    try std.testing.expectEqual(HitResult.browse_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 360, .y = 85 }));
    try std.testing.expectEqual(dap_lib.BrowseTab.tracks, dap.browse_tab);
    try std.testing.expectEqual(HitResult.library_track, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 200, .y = 150 }));
    try std.testing.expectEqual(dap_app.Screen.now_playing, dap.screen);
    try std.testing.expectEqual(dap_app.PlaybackState.playing, dap.playback);

    // Scrubber drag halfway -> ~100s; centered transport pause button toggles pause.
    const art_size: u16 = 440;
    const bar_y: u16 = 92 + art_size + 28 + 172;
    try std.testing.expectEqual(HitResult.scrubber_seek, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = 536, .y = bar_y + 8 }));
    try std.testing.expect(dap.position_ms >= 95_000 and dap.position_ms <= 105_000);
    try std.testing.expectEqual(HitResult.transport_play_pause, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 536, .y = bar_y + 92 }));
    try std.testing.expectEqual(dap_app.PlaybackState.paused, dap.playback);

    // Stage 4/5 shuffle/repeat & volume console buttons on Now Playing.
    try std.testing.expectEqual(HitResult.transport_shuffle, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 120, .y = bar_y + 92 }));
    try std.testing.expect(dap.shuffle);
    try std.testing.expectEqual(HitResult.transport_repeat, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 940, .y = bar_y + 92 }));
    try std.testing.expectEqual(dap_app.RepeatMode.all, dap.repeat);
    const step_before = dap.dsp_state.volume.step;
    try std.testing.expectEqual(HitResult.volume_control, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 940, .y = bar_y + 312 }));
    try std.testing.expectEqual(step_before + 4, dap.dsp_state.volume.step);

    // Bottom nav tap slot 2 -> EQ editor; top pills + drag band 0 near top -> positive boost.
    try std.testing.expectEqual(HitResult.nav_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 500, .y = 1310 }));
    try std.testing.expectEqual(dap_app.Screen.eq_editor, dap.screen);
    try std.testing.expectEqual(HitResult.eq_control_pill, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 400, .y = 96 }));
    try std.testing.expectEqual(dap_dsp.CrossfeedMode.subtle, dap.dsp_state.crossfeed);
    try std.testing.expectEqual(HitResult.eq_control_pill, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 960, .y = 96 }));
    try std.testing.expect(!dap.dsp_state.eq_enabled);
    try std.testing.expectEqual(HitResult.eq_control_pill, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 960, .y = 96 }));
    try std.testing.expect(dap.dsp_state.eq_enabled);
    try std.testing.expectEqual(HitResult.eq_band_drag, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = 120, .y = 180 }));
    try std.testing.expect(dap.dsp_state.bands_half_db[0] > 12);

    // Bottom nav tap slot 3 -> Output/Amp; tap BAL card -> bal_4_4mm.
    try std.testing.expectEqual(HitResult.nav_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 720, .y = 1310 }));
    try std.testing.expectEqual(dap_app.Screen.output_amp, dap.screen);
    try std.testing.expectEqual(HitResult.output_route_card, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 700, .y = 160 }));
    try std.testing.expectEqual(dap_out.OutputRoute.bal_4_4mm, dap.out_ctrl.route);

    // Swipe guard ignores swipes on Output/Amp and Recorder; Recorder Gain/HPF buttons respond cleanly.
    try std.testing.expectEqual(HitResult.none, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .swipe_left, .x = 500, .y = 500 }));
    try std.testing.expectEqual(HitResult.nav_tab, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = 960, .y = 1310 }));
    try std.testing.expectEqual(dap_app.Screen.recorder, dap.screen);
    const rlo = dap_layout.Layout.compute(1072, 1344, false);
    const gain0 = dap.recorder.gain_db;
    const hpf0 = dap.recorder.hpf_enabled;
    try std.testing.expectEqual(HitResult.recorder_control, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = rlo.rec_gain_plus.x + rlo.rec_gain_plus.w / 2,
        .y = rlo.rec_gain_plus.y + rlo.rec_gain_plus.h / 2,
    }));
    try std.testing.expectEqual(gain0 + 3, dap.recorder.gain_db);
    try std.testing.expectEqual(HitResult.recorder_control, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = rlo.rec_hpf_toggle.x + rlo.rec_hpf_toggle.w / 2,
        .y = rlo.rec_hpf_toggle.y + rlo.rec_hpf_toggle.h / 2,
    }));
    try std.testing.expectEqual(!hpf0, dap.recorder.hpf_enabled);
}

test "dap interaction fault injection: maxInt(u16) coords, tiny viewports, EQ sync_dsp, and wet-jack lockout" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 1, .title = "T1", .artist = "A", .album = "B", .duration_ms = 100_000 });
    dap.handleAction(.{ .play_track_id = 1 });

    // Extreme OOB touch coordinates and degenerate viewports must never overflow u16.
    try std.testing.expectEqual(HitResult.none, TouchController.handleTouch(&dap, 0, 0, .{ .kind = .tap, .x = 0, .y = 0 }));
    for ([_]dap_app.Screen{ .library, .now_playing, .eq_editor, .output_amp, .recorder }) |scr| {
        dap.screen = scr;
        _ = TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = std.math.maxInt(u16), .y = std.math.maxInt(u16) });
        _ = TouchController.handleTouch(&dap, 20, 20, .{ .kind = .tap, .x = 10, .y = 10 });
    }

    // EQ bar drag emits sync_dsp to the audio daemon.
    dap.screen = .eq_editor;
    const seq_before = dap.command_seq;
    try std.testing.expectEqual(HitResult.eq_band_drag, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .drag, .x = 120, .y = 180 }));
    try std.testing.expectEqual(dap_app.DaemonCommandKind.sync_dsp, dap.last_command.kind);
    try std.testing.expectEqual(seq_before +% 1, dap.command_seq);

    // WetJackGuard forces emergency mute, desktop demotion, and pause.
    const FakePhase2 = struct {
        pub const ctia_detect = struct {
            pub const Button = enum(u8) { play_pause, volume_up, volume_down };
            pub const ButtonEvent = union(enum) { none, short_press: Button, double_press: Button, long_press: Button };
            pub const WetJackGuard = struct {
                locked: bool = false,
                pub fn isLockedOut(self: *const WetJackGuard) bool {
                    return self.locked;
                }
            };
        };
    };
    const P2 = AudioDriverPhase2Bridge(FakePhase2);
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .thermal_tier = .normal } });
    dap.handleAction(.{ .select_amp_mode = .desktop });
    var hw_ctrl = HardwareDspControls{};
    const guard = FakePhase2.ctia_detect.WetJackGuard{ .locked = true };
    try std.testing.expect(P2.syncWetJackGuard(&dap, &hw_ctrl, &guard));
    try std.testing.expect(hw_ctrl.wet_jack_locked);
    try std.testing.expect(dap.out_ctrl.emergency_muted);
    try std.testing.expectEqual(dap_out.AmpMode.portable, dap.out_ctrl.amp_mode);
    try std.testing.expectEqual(dap_app.PlaybackState.paused, dap.playback);
}

test "dap interaction long-press track opens Track Action Sheet with Play Now/Next/Queue/Info and outside-tap dismiss" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 10, .title = "Alpha", .artist = "Art", .album = "Alb", .duration_ms = 120_000 });
    try dap.lib.addTrack(.{ .id = 20, .title = "Beta", .artist = "Art", .album = "Alb", .duration_ms = 150_000 });
    try dap.lib.addTrack(.{ .id = 30, .title = "Gamma", .artist = "Art", .album = "Alb", .duration_ms = 180_000 });
    dap.handleAction(.{ .select_browse_tab = .tracks });

    const lo = dap_layout.Layout.compute(1072, 1344, false);
    const row0 = lo.libraryRowHit(0);
    const row1 = lo.libraryRowHit(1);
    const row2 = lo.libraryRowHit(2);

    // Long-press row 0 -> Track Action Sheet -> Play Now.
    try std.testing.expectEqual(HitResult.track_action_sheet_open, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .long_press,
        .x = row0.x + row0.w / 2,
        .y = row0.y + row0.h / 2,
    }));
    try std.testing.expectEqual(dap_app.TrackModal.action_sheet, dap.track_modal);
    try std.testing.expectEqual(@as(u32, 10), dap.modal_track_id);
    try std.testing.expectEqual(HitResult.track_sheet_play_now, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.track_sheet_btns[0].x + lo.track_sheet_btns[0].w / 2,
        .y = lo.track_sheet_btns[0].y + lo.track_sheet_btns[0].h / 2,
    }));
    try std.testing.expectEqual(dap_app.Screen.now_playing, dap.screen);
    try std.testing.expectEqual(@as(u32, 10), dap.currentTrack().?.id);

    // Return to library, long-press row 2 -> Add to Queue, long-press row 1 -> Play Next.
    dap.handleAction(.{ .open_screen = .library });
    try std.testing.expectEqual(HitResult.track_action_sheet_open, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .long_press,
        .x = row2.x + row2.w / 2,
        .y = row2.y + row2.h / 2,
    }));
    try std.testing.expectEqual(HitResult.track_sheet_add_queue, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.track_sheet_btns[2].x + lo.track_sheet_btns[2].w / 2,
        .y = lo.track_sheet_btns[2].y + lo.track_sheet_btns[2].h / 2,
    }));
    try std.testing.expectEqual(@as(usize, 2), dap.queue_len);
    try std.testing.expectEqual(@as(u32, 30), dap.queue[1]);

    try std.testing.expectEqual(HitResult.track_action_sheet_open, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .long_press,
        .x = row1.x + row1.w / 2,
        .y = row1.y + row1.h / 2,
    }));
    try std.testing.expectEqual(HitResult.track_sheet_play_next, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.track_sheet_btns[1].x + lo.track_sheet_btns[1].w / 2,
        .y = lo.track_sheet_btns[1].y + lo.track_sheet_btns[1].h / 2,
    }));
    try std.testing.expectEqual(@as(usize, 3), dap.queue_len);
    try std.testing.expectEqual(@as(u32, 20), dap.queue[1]);
    try std.testing.expectEqual(@as(u32, 30), dap.queue[2]);

    // Long-press row 1 -> Track Info -> outside-tap dismiss.
    try std.testing.expectEqual(HitResult.track_action_sheet_open, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .long_press,
        .x = row1.x + row1.w / 2,
        .y = row1.y + row1.h / 2,
    }));
    try std.testing.expectEqual(HitResult.track_sheet_info, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.track_sheet_btns[3].x + lo.track_sheet_btns[3].w / 2,
        .y = lo.track_sheet_btns[3].y + lo.track_sheet_btns[3].h / 2,
    }));
    try std.testing.expectEqual(dap_app.TrackModal.track_info, dap.track_modal);
    try std.testing.expectEqual(HitResult.track_sheet_dismiss, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = 10,
        .y = 10,
    }));
    try std.testing.expectEqual(dap_app.TrackModal.none, dap.track_modal);

    // Outside-tap dismiss directly from Track Action Sheet.
    try std.testing.expectEqual(HitResult.track_action_sheet_open, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .long_press,
        .x = row0.x + row0.w / 2,
        .y = row0.y + row0.h / 2,
    }));
    try std.testing.expectEqual(HitResult.track_sheet_dismiss, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = 10,
        .y = 10,
    }));
    try std.testing.expectEqual(dap_app.TrackModal.none, dap.track_modal);
}

test "dap interaction supports library pagination, 0.5 dB fine volume buttons, and Desktop-HV confirmation modal" {
    var dap = dap_app.DapApp.init();
    var i: u32 = 1;
    while (i <= 15) : (i += 1) {
        try dap.lib.addTrack(.{ .id = i, .title = "Track", .artist = "Artist", .album = "Album", .duration_ms = 60_000 });
    }
    dap.screen = .library;
    dap.browse_tab = .tracks;
    const lo = dap_layout.Layout.compute(1072, 1344, false);
    try std.testing.expectEqual(HitResult.library_pager, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.lib_pager_next.x + lo.lib_pager_next.w / 2,
        .y = lo.lib_pager_next.y + lo.lib_pager_next.h / 2,
    }));
    try std.testing.expectEqual(@as(usize, 12), dap.lib_page_offset);

    // Fine +0.5 dB button adjusts volume by 1 step.
    dap.screen = .now_playing;
    const step0 = dap.dsp_state.volume.step;
    try std.testing.expectEqual(HitResult.volume_control, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.np_vol_fine_btns[1].x + lo.np_vol_fine_btns[1].w / 2,
        .y = lo.np_vol_fine_btns[1].y + lo.np_vol_fine_btns[1].h / 2,
    }));
    try std.testing.expectEqual(step0 + 1, dap.dsp_state.volume.step);

    // Tapping Desktop-HV card opens confirmation modal; tapping Confirm engages Desktop-HV.
    dap.handleAction(.{ .select_output_route = .bal_4_4mm });
    dap.handleAction(.{ .update_environment = .{ .pd_desktop_capable = true, .bal_jack_inserted = true } });
    dap.screen = .output_amp;
    try std.testing.expectEqual(HitResult.amp_mode_card, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.amp_modes[1].x + lo.amp_modes[1].w / 2,
        .y = lo.amp_modes[1].y + lo.amp_modes[1].h / 2,
    }));
    try std.testing.expectEqual(dap_app.SafetyConfirmModal.confirm_desktop_hv, dap.safety_modal);
    try std.testing.expectEqual(HitResult.safety_modal_action, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.safety_modal_confirm.x + lo.safety_modal_confirm.w / 2,
        .y = lo.safety_modal_confirm.y + lo.safety_modal_confirm.h / 2,
    }));
    try std.testing.expectEqual(dap_out.AmpMode.desktop, dap.out_ctrl.amp_mode);
}

test "dap interaction drill-down, A-Z jump, whole-group long press, post-scrub swipe guard, and error banner" {
    var dap = dap_app.DapApp.init();
    try dap.lib.addTrack(.{ .id = 10, .title = "Alpha", .artist = "Miles Davis", .album = "Kind of Blue", .folder = "/MUSIC/JAZZ", .duration_ms = 120_000 });
    try dap.lib.addTrack(.{ .id = 11, .title = "Beta", .artist = "Miles Davis", .album = "Kind of Blue", .folder = "/MUSIC/JAZZ", .duration_ms = 120_000 });
    try dap.lib.addTrack(.{ .id = 12, .title = "Zeta", .artist = "Pink Floyd", .album = "DSOTM", .folder = "/MUSIC/ROCK", .duration_ms = 120_000 });
    const lo = dap_layout.Layout.compute(1072, 1344, false);

    // 1. Tap Artist row 0 -> drills into artist_albums (does NOT rip to Now Playing).
    dap.screen = .library;
    dap.browse_tab = .artists;
    const r0 = lo.libraryRowHit(0);
    try std.testing.expectEqual(HitResult.library_drill_open, TouchController.handleTouch(&dap, 1072, 1344, .{ .kind = .tap, .x = r0.x + 80, .y = r0.y + 30 }));
    try std.testing.expectEqual(dap_app.Screen.library, dap.screen);
    try std.testing.expect(dap.lib_nav.isDrilled());

    // Tap Play All in breadcrumb -> plays all 2 Miles Davis tracks.
    try std.testing.expectEqual(HitResult.library_play_all, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.lib_drill_play_all.x + 20,
        .y = lo.lib_drill_play_all.y + 10,
    }));
    try std.testing.expectEqual(dap_app.Screen.now_playing, dap.screen);
    try std.testing.expectEqual(@as(usize, 2), dap.queue_len);

    // 2. Post-scrub swipe_left on Now Playing scrubber does NOT skip track!
    const cur_tid = dap.currentTrack().?.id;
    try std.testing.expectEqual(HitResult.scrubber_seek, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .swipe_left,
        .x = lo.np_scrubber_hit.x + 100,
        .y = lo.np_scrubber_hit.y + lo.np_scrubber_hit.h / 2,
    }));
    try std.testing.expectEqual(cur_tid, dap.currentTrack().?.id);

    // 3. Long-press Album row -> Add to Queue appends ALL tracks in the album.
    dap.handleAction(.{ .open_screen = .library });
    dap.handleAction(.{ .select_browse_tab = .albums });
    const q_before = dap.queue_len;
    try std.testing.expectEqual(HitResult.track_action_sheet_open, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .long_press,
        .x = r0.x + 80,
        .y = r0.y + 30,
    }));
    try std.testing.expectEqual(HitResult.track_sheet_add_queue, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.track_sheet_btns[2].x + 20,
        .y = lo.track_sheet_btns[2].y + 10,
    }));
    try std.testing.expectEqual(q_before + 2, dap.queue_len);

    // 4. Error banner Skip Next advances track and clears error.
    dap.track_load_error = error.UnsupportedFormat;
    try std.testing.expectEqual(HitResult.error_banner_skip, TouchController.handleTouch(&dap, 1072, 1344, .{
        .kind = .tap,
        .x = lo.err_skip_btn.x + 10,
        .y = lo.err_skip_btn.y + 10,
    }));
    try std.testing.expectEqual(@as(?dap_app.TrackLoadError, null), dap.track_load_error);
}
