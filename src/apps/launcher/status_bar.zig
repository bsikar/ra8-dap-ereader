//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Persistent global E-Ink top status-bar mic privacy indicator (`[ * MIC LIVE ]`
//! vs `[ X MIC MUTED ]`) and hardware mic-mute / Push-To-Talk chord detector
//! (`VOL_UP + VOL_DOWN` chord + `CAM_SHUTTER` tap / hold-for-PTT).

const std = @import("std");
const ui_gfx = @import("ui_gfx");

const Rect = ui_gfx.Rect;
const RenderCtx = ui_gfx.RenderCtx;

pub const MicBannerState = struct {
    mic_active: bool = false,
    mic_muted: bool = false,
    usb_call_active: bool = false,
    ptt_held: bool = false,

    pub fn isVisible(self: MicBannerState) bool {
        return self.mic_active or self.usb_call_active;
    }

    pub fn label(self: MicBannerState) []const u8 {
        if (self.mic_muted) return "[ X MIC MUTED ]";
        if (self.ptt_held) return "[ * PTT LIVE ]";
        return "[ * MIC LIVE ]";
    }
};

pub const MicChordAction = enum(u8) {
    none,
    toggle_mute,
    ptt_press,
    ptt_release,
};

/// Zero-heap hardware mic-mute chord & PTT state machine:
/// - `VOL_UP + VOL_DOWN` held simultaneously during an active mic/call session -> `.toggle_mute`
/// - `CAM_SHUTTER` tap (< 300 ms) during active call -> `.toggle_mute`
/// - `CAM_SHUTTER` hold (>= 300 ms) during active call -> `.ptt_press` (unmute while held), `.ptt_release` (re-mute on release)
pub const HardwareMicChordDetector = struct {
    pub const ptt_hold_ms: u32 = 300;

    vol_chord_latched: bool = false,
    shutter_down: bool = false,
    shutter_held_ms: u32 = 0,
    ptt_active: bool = false,

    pub fn update(
        self: *HardwareMicChordDetector,
        mic_session_active: bool,
        vol_up: bool,
        vol_down: bool,
        cam_shutter: bool,
        dt_ms: u32,
    ) MicChordAction {
        if (!mic_session_active) {
            self.vol_chord_latched = false;
            self.shutter_down = false;
            self.shutter_held_ms = 0;
            if (self.ptt_active) {
                self.ptt_active = false;
                return .ptt_release;
            }
            return .none;
        }

        // 1. Hardware VOL_UP + VOL_DOWN simultaneous chord toggles mute immediately.
        if (vol_up and vol_down) {
            if (!self.vol_chord_latched) {
                self.vol_chord_latched = true;
                return .toggle_mute;
            }
        } else {
            self.vol_chord_latched = false;
        }

        // 2. CAM_SHUTTER tap (toggle mute) vs hold-for-PTT.
        if (cam_shutter) {
            if (!self.shutter_down) {
                self.shutter_down = true;
                self.shutter_held_ms = 0;
            } else {
                self.shutter_held_ms +|= dt_ms;
                if (!self.ptt_active and self.shutter_held_ms >= ptt_hold_ms) {
                    self.ptt_active = true;
                    return .ptt_press;
                }
            }
        } else if (self.shutter_down) {
            self.shutter_down = false;
            const was_ptt = self.ptt_active;
            self.ptt_active = false;
            self.shutter_held_ms = 0;
            return if (was_ptt) .ptt_release else .toggle_mute;
        }
        return .none;
    }
};

/// Computes the top-bar rect for the persistent global E-Ink mic status banner.
pub fn bannerRect(vw: u16, vh: u16) Rect {
    if (vw < 160 or vh < 40) return .{};
    const bw: u16 = @min(@as(u16, 224), vw -| 16);
    const bh: u16 = 28;
    const bx: u16 = (vw -| bw) / 2;
    return Rect.init(bx, 4, bw, bh);
}

/// Renders the high-contrast global E-Ink top-bar mic privacy banner (`[ * MIC LIVE ]`
/// vs `[ X MIC MUTED ]`) designed for fast partial `DU` refresh (`< 120 ms`) across
/// every active app whenever USB mic or local recorder is active.
/// Returns `true` when drawn so the caller can schedule a fast `DU` partial refresh.
pub fn drawGlobalMicBanner(state: MicBannerState, ctx: RenderCtx) bool {
    if (!state.isVisible()) return false;
    const w = ctx.surf.width();
    const h = ctx.surf.height();
    const r = bannerRect(w, h);
    if (r.isEmpty()) return false;

    const th = ctx.theme;
    const rad = @min(th.radius_pill, r.h / 2);
    if (state.mic_muted) {
        // High-contrast outlined pill for MUTED state.
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.bg);
        ui_gfx.strokeRoundedRect(ctx.surf, r, rad, 2, th.accent);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(8, 0), state.label(), .center, th.ink, th.bg);
    } else {
        // Solid inverted black-on-white / accent pill for LIVE hot-mic warning!
        ui_gfx.fillRoundedRect(ctx.surf, r, rad, th.accent);
        ui_gfx.drawTextAligned(ctx.surf, ctx.font(.caption), r.insetXY(8, 0), state.label(), .center, th.accent_fg, th.accent);
    }
    return true;
}

test "HardwareMicChordDetector detects VOL_UP+VOL_DOWN mute chord and CAM_SHUTTER tap/PTT" {
    var det = HardwareMicChordDetector{};
    // Ignored when no mic/call session is active.
    try std.testing.expectEqual(MicChordAction.none, det.update(false, true, true, false, 10));

    // VOL_UP + VOL_DOWN fires once per chord press, never repeating until released.
    try std.testing.expectEqual(MicChordAction.toggle_mute, det.update(true, true, true, false, 10));
    try std.testing.expectEqual(MicChordAction.none, det.update(true, true, true, false, 50));
    try std.testing.expectEqual(MicChordAction.none, det.update(true, false, true, false, 10));
    try std.testing.expectEqual(MicChordAction.toggle_mute, det.update(true, true, true, false, 10));
    _ = det.update(true, false, false, false, 10);

    // CAM_SHUTTER short tap (< 300ms) -> toggle_mute on release.
    try std.testing.expectEqual(MicChordAction.none, det.update(true, false, false, true, 50));
    try std.testing.expectEqual(MicChordAction.toggle_mute, det.update(true, false, false, false, 50));

    // CAM_SHUTTER hold (>= 300ms) -> ptt_press, then ptt_release on release.
    try std.testing.expectEqual(MicChordAction.none, det.update(true, false, false, true, 100));
    try std.testing.expectEqual(MicChordAction.ptt_press, det.update(true, false, false, true, 320));
    try std.testing.expectEqual(MicChordAction.ptt_release, det.update(true, false, false, false, 20));
}

test "drawGlobalMicBanner renders distinct high-contrast MIC LIVE vs MIC MUTED pixels with zero OOB" {
    const buf = try std.testing.allocator.alloc(u8, ui_gfx.Surface.bytesPerRow(1072, .gray4) * 64);
    defer std.testing.allocator.free(buf);
    var surf = ui_gfx.Surface.init(1072, 64, buf, .gray4);
    const ctx = RenderCtx{ .surf = &surf, .theme = &ui_gfx.Theme.epaper_light };

    surf.clear(ui_gfx.Theme.epaper_light.bg);
    try std.testing.expect(!drawGlobalMicBanner(.{ .mic_active = false }, ctx));

    try std.testing.expect(drawGlobalMicBanner(.{ .mic_active = true, .mic_muted = false }, ctx));
    const crc_live = surf.crc32();

    surf.clear(ui_gfx.Theme.epaper_light.bg);
    try std.testing.expect(drawGlobalMicBanner(.{ .mic_active = true, .mic_muted = true }, ctx));
    const crc_muted = surf.crc32();

    try std.testing.expect(crc_live != crc_muted);
    try std.testing.expectEqual(@as(u32, 0), surf.oob_writes);
}
