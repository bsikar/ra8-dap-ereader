//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! E-Reader typography, margins, frontlight presets, E-Ink GC16 cadence, and
//! default reading-direction settings with zero-heap RFC 8259 JSON persistence.

const std = @import("std");

pub const display_width_px: u16 = 1072;
pub const display_height_px: u16 = 1448;

pub const min_font_size_pt: u8 = 8;
pub const max_font_size_pt: u8 = 48;
pub const default_font_size_pt: u8 = 16;

pub const min_margin_px: u16 = 0;
pub const max_margin_px: u16 = 240;
pub const default_margin_h_px: u16 = 48;
pub const default_margin_v_px: u16 = 56;

pub const min_line_spacing_pct: u16 = 100;
pub const max_line_spacing_pct: u16 = 250;
pub const default_line_spacing_pct: u16 = 135;

pub const min_para_spacing_px: u8 = 0;
pub const max_para_spacing_px: u8 = 48;
pub const default_para_spacing_px: u8 = 12;
pub const step_para_spacing_px: u8 = 4;

pub const min_letter_spacing_px: u8 = 0;
pub const max_letter_spacing_px: u8 = 8;
pub const default_letter_spacing_px: u8 = 0;

pub const min_word_spacing_pct: u16 = 100;
pub const max_word_spacing_pct: u16 = 220;
pub const default_word_spacing_pct: u16 = 100;
pub const step_word_spacing_pct: u16 = 15;

pub const step_margin_h_min_px: u16 = 16;
pub const step_margin_h_max_px: u16 = 120;
pub const step_margin_h_px: u16 = 8;
pub const step_margin_v_min_px: u16 = 24;
pub const step_margin_v_max_px: u16 = 112;
pub const step_margin_v_px: u16 = 8;

pub const step_line_spacing_min_pct: u16 = 110;
pub const step_line_spacing_max_pct: u16 = 210;
pub const step_line_spacing_pct: u16 = 10;

pub const step_font_size_min_pt: u8 = 12;
pub const step_font_size_max_pt: u8 = 36;
pub const step_font_size_pt: u8 = 2;

pub const max_gc16_cadence: u8 = 30;
pub const default_gc16_cadence: u8 = 6;
pub const gc16_cadence_presets = [_]u8{ 0, 3, 6, 12, 20 };

pub const SETTINGS_VERSION_V1: u16 = 1;
pub const SETTINGS_VERSION: u16 = 2;
pub const ENCODED_LEN: usize = 512;

pub const SettingsError = error{
    BufferTooSmall,
    InvalidJson,
    UnsupportedVersion,
    InvalidEnumValue,
};

pub const FontFamily = enum(u8) {
    serif = 0,
    sans_serif = 1,
    monospace = 2,
    dyslexic = 3,
    cjk_mincho = 4,

    pub fn label(self: FontFamily) []const u8 {
        return switch (self) {
            .serif => "Serif",
            .sans_serif => "Sans",
            .monospace => "Mono",
            .dyslexic => "OpenDyslexic",
            .cjk_mincho => "Mincho",
        };
    }

    pub fn displayLabel(self: FontFamily) []const u8 {
        return switch (self) {
            .serif => "Serif (Literata)",
            .sans_serif => "Sans Serif",
            .monospace => "Monospace",
            .dyslexic => "OpenDyslexic",
            .cjk_mincho => "Japanese Serif (Mincho)",
        };
    }

    pub fn name(self: FontFamily) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(s: []const u8) SettingsError!FontFamily {
        return std.meta.stringToEnum(FontFamily, s) orelse error.InvalidEnumValue;
    }
};

pub const FrontlightPreset = enum(u8) {
    off = 0,
    daylight = 1,
    reading_warm = 2,
    night_amber = 3,
    bright_cool = 4,
    custom = 5,

    pub fn label(self: FrontlightPreset) []const u8 {
        return switch (self) {
            .off => "Off",
            .daylight => "Daylight",
            .reading_warm => "Warm Reading",
            .night_amber => "Night Amber",
            .bright_cool => "Bright Cool",
            .custom => "Custom",
        };
    }

    pub fn name(self: FrontlightPreset) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(s: []const u8) SettingsError!FrontlightPreset {
        return std.meta.stringToEnum(FrontlightPreset, s) orelse error.InvalidEnumValue;
    }
};

pub const TapZoneLayout = enum(u8) {
    standard = 0,
    left_handed = 1,
    one_hand_right = 2,
    edges_only = 3,

    /// One-handed left-thumb preset alias (shares enum tag with `left_handed` for unowned `reader.zig` parity).
    pub const one_hand_left: TapZoneLayout = .left_handed;

    pub fn label(self: TapZoneLayout) []const u8 {
        return switch (self) {
            .standard => "Standard",
            .left_handed => "One-Hand L",
            .one_hand_right => "One-Hand R",
            .edges_only => "Edges",
        };
    }

    pub fn name(self: TapZoneLayout) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(s: []const u8) SettingsError!TapZoneLayout {
        return std.meta.stringToEnum(TapZoneLayout, s) orelse error.InvalidEnumValue;
    }
};

pub const MarginPreset = enum(u8) {
    narrow = 0,
    balanced = 1,
    wide = 2,

    pub fn label(self: MarginPreset) []const u8 {
        return switch (self) {
            .narrow => "Narrow",
            .balanced => "Balanced",
            .wide => "Wide",
        };
    }

    pub fn detailLabel(self: MarginPreset) []const u8 {
        return switch (self) {
            .narrow => "Narrow 24/32",
            .balanced => "Balanced 56/56",
            .wide => "Wide 96/80",
        };
    }

    pub fn margins(self: MarginPreset) Margins {
        return switch (self) {
            .narrow => .{ .top = 32, .bottom = 32, .left = 24, .right = 24 },
            .balanced => .{ .top = 56, .bottom = 56, .left = 56, .right = 56 },
            .wide => .{ .top = 80, .bottom = 80, .left = 96, .right = 96 },
        };
    }
};

pub const FooterInfoMode = enum(u8) {
    page_count = 0,
    percent = 1,
    time_left = 2,
    clock_battery = 3,

    pub fn next(self: FooterInfoMode) FooterInfoMode {
        return switch (self) {
            .page_count => .percent,
            .percent => .time_left,
            .time_left => .clock_battery,
            .clock_battery => .page_count,
        };
    }

    pub fn label(self: FooterInfoMode) []const u8 {
        return switch (self) {
            .page_count => "Page X/Y",
            .percent => "Percent",
            .time_left => "Time Left",
            .clock_battery => "Clock + Bat",
        };
    }

    pub fn name(self: FooterInfoMode) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(s: []const u8) SettingsError!FooterInfoMode {
        return std.meta.stringToEnum(FooterInfoMode, s) orelse error.InvalidEnumValue;
    }
};

pub const TextAlignment = enum(u8) {
    justified = 0,
    left = 1,

    pub fn label(self: TextAlignment) []const u8 {
        return switch (self) {
            .justified => "Justified",
            .left => "Left",
        };
    }

    pub fn name(self: TextAlignment) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(s: []const u8) SettingsError!TextAlignment {
        return std.meta.stringToEnum(TextAlignment, s) orelse error.InvalidEnumValue;
    }
};

pub const FooterStyle = enum(u8) {
    full = 0,
    compact = 1,
    hidden = 2,

    pub fn label(self: FooterStyle) []const u8 {
        return switch (self) {
            .full => "Full",
            .compact => "Compact",
            .hidden => "Hidden",
        };
    }

    pub fn name(self: FooterStyle) []const u8 {
        return @tagName(self);
    }

    pub fn fromName(s: []const u8) SettingsError!FooterStyle {
        return std.meta.stringToEnum(FooterStyle, s) orelse error.InvalidEnumValue;
    }
};

pub const Margins = struct {
    top: u16 = default_margin_v_px,
    bottom: u16 = default_margin_v_px,
    left: u16 = default_margin_h_px,
    right: u16 = default_margin_h_px,

    pub fn clamped(self: Margins) Margins {
        return .{
            .top = std.math.clamp(self.top, min_margin_px, max_margin_px),
            .bottom = std.math.clamp(self.bottom, min_margin_px, max_margin_px),
            .left = std.math.clamp(self.left, min_margin_px, max_margin_px),
            .right = std.math.clamp(self.right, min_margin_px, max_margin_px),
        };
    }

    pub fn contentWidth(self: Margins, viewport_w: u16) u16 {
        const c = self.clamped();
        const used: u32 = @as(u32, c.left) + @as(u32, c.right);
        if (used >= viewport_w) return 1;
        return @intCast(@as(u32, viewport_w) - used);
    }

    pub fn contentHeight(self: Margins, viewport_h: u16) u16 {
        const c = self.clamped();
        const used: u32 = @as(u32, c.top) + @as(u32, c.bottom);
        if (used >= viewport_h) return 1;
        return @intCast(@as(u32, viewport_h) - used);
    }
};

pub const RefreshWaveform = enum(u8) {
    crisp = 0,
    balanced = 1,
    fast = 2,
    turbo = 3,

    pub fn label(self: RefreshWaveform) []const u8 {
        return switch (self) {
            .crisp => "Crisp",
            .balanced => "Balanced",
            .fast => "Fast",
            .turbo => "Turbo",
        };
    }
};

pub const OrientationLock = enum(u8) {
    auto = 0,
    portrait = 1,
    landscape = 2,

    pub fn label(self: OrientationLock) []const u8 {
        return switch (self) {
            .auto => "Auto",
            .portrait => "Portrait",
            .landscape => "Landscape",
        };
    }

    pub fn next(self: OrientationLock) OrientationLock {
        return switch (self) {
            .auto => .portrait,
            .portrait => .landscape,
            .landscape => .auto,
        };
    }
};

pub const FrontlightMixPct = struct {
    warm_pct: u8,
    cool_pct: u8,
};

pub const FrontlightMix = struct {
    cool_duty: u16,
    warm_duty: u16,
};

pub const FrontlightState = struct {
    preset: FrontlightPreset = .reading_warm,
    brightness_pct: u8 = 45,
    warmth_pct: u8 = 55,

    pub fn applyPreset(self: *FrontlightState, preset: FrontlightPreset) void {
        self.preset = preset;
        switch (preset) {
            .off => {
                self.brightness_pct = 0;
            },
            .daylight => {
                self.brightness_pct = 65;
                self.warmth_pct = 25;
            },
            .reading_warm => {
                self.brightness_pct = 45;
                self.warmth_pct = 55;
            },
            .night_amber => {
                self.brightness_pct = 18;
                self.warmth_pct = 90;
            },
            .bright_cool => {
                self.brightness_pct = 85;
                self.warmth_pct = 10;
            },
            .custom => {},
        }
    }

    pub fn setCustom(self: *FrontlightState, brightness_pct: u8, warmth_pct: u8) void {
        self.brightness_pct = @min(brightness_pct, 100);
        self.warmth_pct = @min(warmth_pct, 100);
        self.preset = if (self.brightness_pct == 0) .off else .custom;
    }

    pub fn adjustBrightness(self: *FrontlightState, delta: i8) void {
        const next: i16 = @as(i16, self.brightness_pct) + @as(i16, delta);
        self.brightness_pct = @intCast(std.math.clamp(next, 0, 100));
        self.preset = if (self.brightness_pct == 0) .off else .custom;
    }

    pub fn adjustWarmth(self: *FrontlightState, delta: i8) void {
        const next: i16 = @as(i16, self.warmth_pct) + @as(i16, delta);
        self.warmth_pct = @intCast(std.math.clamp(next, 0, 100));
        if (self.brightness_pct > 0) self.preset = .custom;
    }

    /// Computes gamma-shaped cool/warm PWM duty values in 0..65535 for TPS61165.
    pub fn computeDuty(self: FrontlightState) FrontlightMix {
        const b: u32 = @min(self.brightness_pct, 100);
        if (b == 0) return .{ .cool_duty = 0, .warm_duty = 0 };
        const w: u32 = @min(self.warmth_pct, 100);
        const c: u32 = 100 - w;
        const total_duty: u32 = (b * b * 65535) / 10000;
        const warm_duty: u16 = @intCast((total_duty * w) / 100);
        const cool_duty: u16 = @intCast((total_duty * c) / 100);
        return .{ .cool_duty = cool_duty, .warm_duty = warm_duty };
    }

    /// Converts perceptual gamma PWM duty into 0..100 warm/cool percentages for
    /// `fw_os.AppContext.setFrontlight`, preserving 1% ultra-dim nighttime steps.
    pub fn computeDutyPercent(self: FrontlightState) FrontlightMixPct {
        if (self.brightness_pct == 0) return .{ .warm_pct = 0, .cool_pct = 0 };
        const mix = self.computeDuty();
        var warm: u8 = @intCast((@as(u32, mix.warm_duty) * 100 + 32767) / 65535);
        var cool: u8 = @intCast((@as(u32, mix.cool_duty) * 100 + 32767) / 65535);
        if (warm == 0 and cool == 0) {
            if (self.warmth_pct >= 50) warm = 1 else cool = 1;
        }
        return .{ .warm_pct = @min(warm, 100), .cool_pct = @min(cool, 100) };
    }

    /// Synchronizes local state from live system warm/cool percentages without marking dirty.
    pub fn syncFromSystem(self: *FrontlightState, warm_pct: u8, cool_pct: u8) void {
        const total: u16 = @min(@as(u16, warm_pct) + @as(u16, cool_pct), 100);
        if (total == 0) {
            self.brightness_pct = 0;
            self.preset = .off;
            return;
        }
        // Invert quadratic perceptual curve: b = isqrt(total * 100).
        var b: u8 = @intCast(std.math.sqrt(@as(u32, total) * 100));
        if (b == 0) b = 1;
        self.brightness_pct = @min(b, 100);
        self.warmth_pct = @intCast((@as(u32, warm_pct) * 100) / total);
        self.preset = .custom;
    }
};

pub const ReaderSettings = struct {
    font_family: FontFamily = .serif,
    font_size_pt: u8 = default_font_size_pt,
    margins: Margins = .{},
    line_spacing_pct: u16 = default_line_spacing_pct,
    para_spacing_px: u8 = default_para_spacing_px,
    letter_spacing_px: u8 = default_letter_spacing_px,
    word_spacing_pct: u16 = default_word_spacing_pct,
    text_align: TextAlignment = .justified,
    footer_style: FooterStyle = .full,
    footer_info_mode: FooterInfoMode = .page_count,
    show_status_bar: bool = true,
    font_bold: bool = false,
    dark_mode: bool = false,
    frontlight: FrontlightState = .{},
    gc16_cadence: u8 = default_gc16_cadence,
    rtl_default: bool = false,
    tap_zone_layout: TapZoneLayout = .standard,
    justify_text: bool = true,
    show_progress_bar: bool = true,
    show_clock_in_footer: bool = true,
    auto_crop_margins: bool = false,
    fast_du_turns: bool = true,
    a2_for_scroll: bool = true,
    refresh_waveform: RefreshWaveform = .balanced,
    orientation_lock: OrientationLock = .auto,
    guided_panel_view: bool = false,
    lock_zoom_across_pages: bool = false,
    two_column_pdf: bool = false,
    image_enhance_preset: u8 = 0,
    image_dither_mode: u8 = 0,
    gutter_crop_pct: u8 = 0,
    longstrip_overlap_pct: u8 = 20,
    custom_font_index: ?u8 = null,
    dirty: bool = false,

    pub fn defaults() ReaderSettings {
        return .{};
    }

    pub fn markDirty(self: *ReaderSettings) void {
        self.dirty = true;
    }

    pub fn clearDirty(self: *ReaderSettings) void {
        self.dirty = false;
    }

    pub fn isDirty(self: *const ReaderSettings) bool {
        return self.dirty;
    }

    pub fn normalize(self: *ReaderSettings) void {
        self.font_size_pt = std.math.clamp(self.font_size_pt, min_font_size_pt, max_font_size_pt);
        self.margins = self.margins.clamped();
        self.line_spacing_pct = std.math.clamp(self.line_spacing_pct, min_line_spacing_pct, max_line_spacing_pct);
        self.para_spacing_px = std.math.clamp(self.para_spacing_px, min_para_spacing_px, max_para_spacing_px);
        self.letter_spacing_px = std.math.clamp(self.letter_spacing_px, min_letter_spacing_px, max_letter_spacing_px);
        self.word_spacing_pct = std.math.clamp(self.word_spacing_pct, min_word_spacing_pct, max_word_spacing_pct);
        self.frontlight.brightness_pct = @min(self.frontlight.brightness_pct, 100);
        self.frontlight.warmth_pct = @min(self.frontlight.warmth_pct, 100);
        self.gc16_cadence = @min(self.gc16_cadence, max_gc16_cadence);
    }

    pub fn isJustified(self: ReaderSettings) bool {
        return self.text_align == .justified and self.justify_text;
    }

    pub fn setTextAlign(self: *ReaderSettings, align_mode: TextAlignment) void {
        self.text_align = align_mode;
        self.justify_text = (align_mode == .justified);
        self.dirty = true;
    }

    pub fn effectiveFooterStyle(self: ReaderSettings) FooterStyle {
        return if (!self.show_progress_bar) .hidden else self.footer_style;
    }

    pub fn setFooterStyle(self: *ReaderSettings, style: FooterStyle) void {
        self.footer_style = style;
        self.show_progress_bar = (style != .hidden);
        self.dirty = true;
    }

    pub fn cycleFooterInfoMode(self: *ReaderSettings) FooterInfoMode {
        self.footer_info_mode = self.footer_info_mode.next();
        self.dirty = true;
        return self.footer_info_mode;
    }

    pub fn applyMarginPreset(self: *ReaderSettings, preset: MarginPreset) void {
        self.margins = preset.margins();
        self.dirty = true;
    }

    pub fn matchingMarginPreset(self: ReaderSettings) ?MarginPreset {
        inline for (std.enums.values(MarginPreset)) |p| {
            const m = p.margins();
            if (self.margins.left == m.left and self.margins.right == m.right and
                self.margins.top == m.top and self.margins.bottom == m.bottom)
            {
                return p;
            }
        }
        return null;
    }

    pub fn stepFontSize(self: *ReaderSettings, delta_pt: i8) void {
        const next: i16 = @as(i16, self.font_size_pt) + @as(i16, delta_pt);
        self.font_size_pt = @intCast(std.math.clamp(next, min_font_size_pt, max_font_size_pt));
        self.dirty = true;
    }

    pub fn stepFontSizePreset(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const delta: i16 = if (dir > 0) step_font_size_pt else -@as(i16, step_font_size_pt);
        const next: i16 = @as(i16, self.font_size_pt) + delta;
        self.font_size_pt = @intCast(std.math.clamp(next, step_font_size_min_pt, step_font_size_max_pt));
        self.dirty = true;
    }

    pub fn stepMarginH(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const delta: i32 = if (dir > 0) step_margin_h_px else -@as(i32, step_margin_h_px);
        const next: u16 = @intCast(std.math.clamp(@as(i32, self.margins.left) + delta, step_margin_h_min_px, step_margin_h_max_px));
        self.margins.left = next;
        self.margins.right = next;
        self.dirty = true;
    }

    pub fn stepMarginV(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const delta: i32 = if (dir > 0) step_margin_v_px else -@as(i32, step_margin_v_px);
        const next: u16 = @intCast(std.math.clamp(@as(i32, self.margins.top) + delta, step_margin_v_min_px, step_margin_v_max_px));
        self.margins.top = next;
        self.margins.bottom = next;
        self.dirty = true;
    }

    pub fn stepLineSpacing(self: *ReaderSettings, delta_pct: i16) void {
        const next: i32 = @as(i32, self.line_spacing_pct) + @as(i32, delta_pct);
        self.line_spacing_pct = @intCast(std.math.clamp(next, min_line_spacing_pct, max_line_spacing_pct));
        self.dirty = true;
    }

    pub fn stepLineSpacingPreset(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const delta: i32 = if (dir > 0) step_line_spacing_pct else -@as(i32, step_line_spacing_pct);
        const next: i32 = @as(i32, self.line_spacing_pct) + delta;
        self.line_spacing_pct = @intCast(std.math.clamp(next, step_line_spacing_min_pct, step_line_spacing_max_pct));
        self.dirty = true;
    }

    pub fn stepParaSpacing(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const delta: i16 = if (dir > 0) step_para_spacing_px else -@as(i16, step_para_spacing_px);
        const next: i16 = @as(i16, self.para_spacing_px) + delta;
        self.para_spacing_px = @intCast(std.math.clamp(next, min_para_spacing_px, max_para_spacing_px));
        self.dirty = true;
    }

    pub fn stepLetterSpacing(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const next: i16 = @as(i16, self.letter_spacing_px) + (if (dir > 0) @as(i16, 1) else -1);
        self.letter_spacing_px = @intCast(std.math.clamp(next, min_letter_spacing_px, max_letter_spacing_px));
        self.dirty = true;
    }

    pub fn stepWordSpacing(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const delta: i32 = if (dir > 0) step_word_spacing_pct else -@as(i32, step_word_spacing_pct);
        const next: i32 = @as(i32, self.word_spacing_pct) + delta;
        self.word_spacing_pct = @intCast(std.math.clamp(next, min_word_spacing_pct, max_word_spacing_pct));
        self.dirty = true;
    }

    /// One-tap Dyslexia-friendly reading preset (WCAG 1.4.12 spacing + ragged-left alignment + narrower column).
    pub fn applyDyslexiaPreset(self: *ReaderSettings) void {
        self.font_family = .dyslexic;
        self.font_size_pt = @max(self.font_size_pt, 18);
        self.setTextAlign(.left);
        self.line_spacing_pct = 160;
        self.para_spacing_px = 24;
        self.letter_spacing_px = 2;
        self.word_spacing_pct = 130;
        self.margins = .{ .top = 72, .bottom = 72, .left = 120, .right = 120 };
        self.dirty = true;
    }

    pub fn setUniformMargins(self: *ReaderSettings, px: u16) void {
        const clamped = std.math.clamp(px, min_margin_px, max_margin_px);
        self.margins = .{ .top = clamped, .bottom = clamped, .left = clamped, .right = clamped };
        self.dirty = true;
    }

    pub fn setDarkMode(self: *ReaderSettings, enabled: bool) void {
        if (self.dark_mode != enabled) {
            self.dark_mode = enabled;
            self.dirty = true;
        }
    }

    pub fn toggleDarkMode(self: *ReaderSettings) bool {
        self.dark_mode = !self.dark_mode;
        self.dirty = true;
        return self.dark_mode;
    }

    pub fn setGc16Cadence(self: *ReaderSettings, cadence: u8) void {
        self.gc16_cadence = @min(cadence, max_gc16_cadence);
        self.dirty = true;
    }

    pub fn setGc16CadencePreset(self: *ReaderSettings, idx: usize) void {
        const cad = gc16_cadence_presets[@min(idx, gc16_cadence_presets.len - 1)];
        self.gc16_cadence = cad;
        self.fast_du_turns = (cad != 0);
        self.dirty = true;
    }

    pub fn gc16PresetIndex(self: ReaderSettings) usize {
        var best_idx: usize = 0;
        var best_dist: u16 = std.math.maxInt(u16);
        for (gc16_cadence_presets, 0..) |preset, idx| {
            const dist: u16 = if (self.gc16_cadence >= preset) self.gc16_cadence - preset else preset - self.gc16_cadence;
            if (dist < best_dist) {
                best_dist = dist;
                best_idx = idx;
            }
        }
        return best_idx;
    }

    pub fn stepGc16Cadence(self: *ReaderSettings, dir: i8) void {
        if (dir == 0) return;
        const cur: i32 = @intCast(self.gc16PresetIndex());
        const next: usize = @intCast(std.math.clamp(cur + (if (dir > 0) @as(i32, 1) else -1), 0, @as(i32, gc16_cadence_presets.len - 1)));
        self.setGc16CadencePreset(next);
    }

    /// Returns true if a GC16 full refresh should fire after `pages_since_gc16` fast turns.
    pub fn shouldTriggerGc16(self: ReaderSettings, pages_since_gc16: u16) bool {
        if (self.gc16_cadence == 0) return true;
        return pages_since_gc16 >= self.gc16_cadence;
    }

    /// Serializes settings into compact RFC 8259 JSON (zero heap).
    pub fn encode(self: ReaderSettings, out: []u8) SettingsError!usize {
        var norm = self;
        norm.normalize();
        const slice = std.fmt.bufPrint(
            out,
            "{{\"v\":{d},\"font\":\"{s}\",\"size\":{d},\"mt\":{d},\"mb\":{d},\"ml\":{d},\"mr\":{d}," ++
                "\"ls\":{d},\"ps\":{d},\"lsp\":{d},\"wsp\":{d},\"align\":\"{s}\",\"footer\":\"{s}\",\"finfo\":\"{s}\"," ++
                "\"sb\":{s},\"bold\":{s},\"dark\":{s},\"fl_p\":\"{s}\",\"fl_b\":{d},\"fl_w\":{d},\"gc16\":{d}," ++
                "\"rtl\":{s},\"tap\":\"{s}\",\"just\":{s},\"prog\":{s},\"clk\":{s},\"crop\":{s}," ++
                "\"du\":{s},\"a2\":{s}}}",
            .{
                SETTINGS_VERSION,
                norm.font_family.name(),
                norm.font_size_pt,
                norm.margins.top,
                norm.margins.bottom,
                norm.margins.left,
                norm.margins.right,
                norm.line_spacing_pct,
                norm.para_spacing_px,
                norm.letter_spacing_px,
                norm.word_spacing_pct,
                norm.text_align.name(),
                norm.footer_style.name(),
                norm.footer_info_mode.name(),
                boolStr(norm.show_status_bar),
                boolStr(norm.font_bold),
                boolStr(norm.dark_mode),
                norm.frontlight.preset.name(),
                norm.frontlight.brightness_pct,
                norm.frontlight.warmth_pct,
                norm.gc16_cadence,
                boolStr(norm.rtl_default),
                norm.tap_zone_layout.name(),
                boolStr(norm.justify_text),
                boolStr(norm.show_progress_bar),
                boolStr(norm.show_clock_in_footer),
                boolStr(norm.auto_crop_margins),
                boolStr(norm.fast_du_turns),
                boolStr(norm.a2_for_scroll),
            },
        ) catch return error.BufferTooSmall;
        return slice.len;
    }

    /// Parses strict zero-heap RFC 8259 JSON settings (supports schema v1 and v2).
    pub fn decode(data: []const u8) SettingsError!ReaderSettings {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') {
            return error.InvalidJson;
        }
        const ver = parseJsonU16(trimmed, "v") orelse return error.InvalidJson;
        if (ver != SETTINGS_VERSION_V1 and ver != SETTINGS_VERSION) return error.UnsupportedVersion;

        const font_str = extractJsonStr(trimmed, "font") orelse return error.InvalidJson;
        const fl_str = extractJsonStr(trimmed, "fl_p") orelse return error.InvalidJson;
        const tap_str = extractJsonStr(trimmed, "tap") orelse return error.InvalidJson;
        const just_flag = parseJsonBool(trimmed, "just") orelse return error.InvalidJson;
        const prog_flag = parseJsonBool(trimmed, "prog") orelse return error.InvalidJson;

        var s = ReaderSettings{
            .font_family = try FontFamily.fromName(font_str),
            .font_size_pt = parseJsonU8(trimmed, "size") orelse return error.InvalidJson,
            .margins = .{
                .top = parseJsonU16(trimmed, "mt") orelse return error.InvalidJson,
                .bottom = parseJsonU16(trimmed, "mb") orelse return error.InvalidJson,
                .left = parseJsonU16(trimmed, "ml") orelse return error.InvalidJson,
                .right = parseJsonU16(trimmed, "mr") orelse return error.InvalidJson,
            },
            .line_spacing_pct = parseJsonU16(trimmed, "ls") orelse return error.InvalidJson,
            .para_spacing_px = if (ver == SETTINGS_VERSION)
                (parseJsonU8(trimmed, "ps") orelse return error.InvalidJson)
            else
                default_para_spacing_px,
            .letter_spacing_px = parseJsonU8(trimmed, "lsp") orelse default_letter_spacing_px,
            .word_spacing_pct = parseJsonU16(trimmed, "wsp") orelse default_word_spacing_pct,
            .text_align = if (ver == SETTINGS_VERSION)
                try TextAlignment.fromName(extractJsonStr(trimmed, "align") orelse return error.InvalidJson)
            else
                (if (just_flag) .justified else .left),
            .footer_style = if (ver == SETTINGS_VERSION)
                try FooterStyle.fromName(extractJsonStr(trimmed, "footer") orelse return error.InvalidJson)
            else
                (if (prog_flag) .full else .hidden),
            .footer_info_mode = if (ver == SETTINGS_VERSION)
                try FooterInfoMode.fromName(extractJsonStr(trimmed, "finfo") orelse return error.InvalidJson)
            else
                .page_count,
            .show_status_bar = if (ver == SETTINGS_VERSION)
                (parseJsonBool(trimmed, "sb") orelse return error.InvalidJson)
            else
                true,
            .font_bold = if (ver == SETTINGS_VERSION)
                (parseJsonBool(trimmed, "bold") orelse return error.InvalidJson)
            else
                false,
            .dark_mode = parseJsonBool(trimmed, "dark") orelse false,
            .frontlight = .{
                .preset = try FrontlightPreset.fromName(fl_str),
                .brightness_pct = parseJsonU8(trimmed, "fl_b") orelse return error.InvalidJson,
                .warmth_pct = parseJsonU8(trimmed, "fl_w") orelse return error.InvalidJson,
            },
            .gc16_cadence = parseJsonU8(trimmed, "gc16") orelse return error.InvalidJson,
            .rtl_default = parseJsonBool(trimmed, "rtl") orelse return error.InvalidJson,
            .tap_zone_layout = try TapZoneLayout.fromName(tap_str),
            .justify_text = just_flag,
            .show_progress_bar = prog_flag,
            .show_clock_in_footer = parseJsonBool(trimmed, "clk") orelse return error.InvalidJson,
            .auto_crop_margins = parseJsonBool(trimmed, "crop") orelse return error.InvalidJson,
            .fast_du_turns = parseJsonBool(trimmed, "du") orelse return error.InvalidJson,
            .a2_for_scroll = parseJsonBool(trimmed, "a2") orelse return error.InvalidJson,
        };
        s.normalize();
        s.dirty = false;
        return s;
    }

    /// Alias for `encode` so persistence callers can use a uniform `serialize`/`deserialize` contract.
    pub fn serialize(self: ReaderSettings, out: []u8) SettingsError!usize {
        return self.encode(out);
    }

    /// Alias for `decode` so persistence callers can use a uniform `serialize`/`deserialize` contract.
    pub fn deserialize(data: []const u8) SettingsError!ReaderSettings {
        return decode(data);
    }
};

pub const ReadingSettings = ReaderSettings;

fn boolStr(v: bool) []const u8 {
    return if (v) "true" else "false";
}

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn findKeyVal(obj: []const u8, key: []const u8) ?usize {
    var i: usize = 0;
    var depth: usize = 0;
    while (i < obj.len) {
        const c = obj[i];
        if (c == '"') {
            const start = i + 1;
            i += 1;
            while (i < obj.len) : (i += 1) {
                if (obj[i] == '\\') {
                    i += 1;
                    continue;
                }
                if (obj[i] == '"') break;
            }
            if (i >= obj.len) return null;
            const k = obj[start..i];
            i += 1;
            var j = i;
            while (j < obj.len and isWs(obj[j])) : (j += 1) {}
            if (j < obj.len and obj[j] == ':') {
                if (depth == 1 and std.mem.eql(u8, k, key)) {
                    j += 1;
                    while (j < obj.len and isWs(obj[j])) : (j += 1) {}
                    return if (j < obj.len) j else null;
                }
                i = j + 1;
            }
            continue;
        }
        if (c == '{' or c == '[') depth += 1 else if ((c == '}' or c == ']') and depth > 0) depth -= 1;
        i += 1;
    }
    return null;
}

fn parseJsonU16(obj: []const u8, key: []const u8) ?u16 {
    var i = findKeyVal(obj, key) orelse return null;
    if (i >= obj.len or !std.ascii.isDigit(obj[i])) return null;
    var acc: u32 = 0;
    while (i < obj.len and std.ascii.isDigit(obj[i])) : (i += 1) {
        acc = acc * 10 + (obj[i] - '0');
        if (acc > std.math.maxInt(u16)) return null;
    }
    if (i < obj.len and obj[i] != ',' and obj[i] != '}' and !isWs(obj[i])) return null;
    return @intCast(acc);
}

fn parseJsonU8(obj: []const u8, key: []const u8) ?u8 {
    const v = parseJsonU16(obj, key) orelse return null;
    return std.math.cast(u8, v);
}

fn parseJsonBool(obj: []const u8, key: []const u8) ?bool {
    const i = findKeyVal(obj, key) orelse return null;
    if (std.mem.startsWith(u8, obj[i..], "true")) {
        const end = i + 4;
        if (end < obj.len and obj[end] != ',' and obj[end] != '}' and !isWs(obj[end])) return null;
        return true;
    }
    if (std.mem.startsWith(u8, obj[i..], "false")) {
        const end = i + 5;
        if (end < obj.len and obj[end] != ',' and obj[end] != '}' and !isWs(obj[end])) return null;
        return false;
    }
    return null;
}

fn extractJsonStr(obj: []const u8, key: []const u8) ?[]const u8 {
    var i = findKeyVal(obj, key) orelse return null;
    if (i >= obj.len or obj[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < obj.len and obj[i] != '"') : (i += 1) {
        if (obj[i] == '\\' or obj[i] < 0x20) return null;
    }
    if (i >= obj.len) return null;
    return obj[start..i];
}

test "settings defaults and clamping bounds" {
    var s = ReaderSettings.defaults();
    try std.testing.expectEqual(FontFamily.serif, s.font_family);
    try std.testing.expectEqual(@as(u8, 16), s.font_size_pt);
    try std.testing.expectEqual(@as(u16, 135), s.line_spacing_pct);
    try std.testing.expectEqual(@as(u8, 6), s.gc16_cadence);
    try std.testing.expect(!s.rtl_default);

    s.stepFontSize(100);
    try std.testing.expectEqual(max_font_size_pt, s.font_size_pt);
    s.stepFontSize(-100);
    try std.testing.expectEqual(min_font_size_pt, s.font_size_pt);

    s.stepLineSpacing(500);
    try std.testing.expectEqual(max_line_spacing_pct, s.line_spacing_pct);
    s.stepLineSpacing(-500);
    try std.testing.expectEqual(min_line_spacing_pct, s.line_spacing_pct);

    s.setUniformMargins(999);
    try std.testing.expectEqual(max_margin_px, s.margins.left);
    try std.testing.expectEqual(@as(u16, display_width_px - 2 * max_margin_px), s.margins.contentWidth(display_width_px));
    try std.testing.expectEqual(@as(u16, display_height_px - 2 * max_margin_px), s.margins.contentHeight(display_height_px));
}

test "frontlight presets and cool/warm PWM duty mixing" {
    var fl = FrontlightState{};
    fl.applyPreset(.off);
    try std.testing.expectEqual(@as(u16, 0), fl.computeDuty().cool_duty);
    try std.testing.expectEqual(@as(u16, 0), fl.computeDuty().warm_duty);

    fl.applyPreset(.night_amber);
    const night = fl.computeDuty();
    try std.testing.expect(night.warm_duty > night.cool_duty * 5);

    fl.applyPreset(.bright_cool);
    const cool = fl.computeDuty();
    try std.testing.expect(cool.cool_duty > cool.warm_duty * 5);

    fl.setCustom(100, 50);
    try std.testing.expectEqual(FrontlightPreset.custom, fl.preset);
    const half = fl.computeDuty();
    try std.testing.expectEqual(half.cool_duty, half.warm_duty);
    try std.testing.expect(half.cool_duty > 32000);
}

test "gc16 cadence trigger policy" {
    var s = ReaderSettings.defaults();
    s.setGc16Cadence(5);
    try std.testing.expect(!s.shouldTriggerGc16(0));
    try std.testing.expect(!s.shouldTriggerGc16(4));
    try std.testing.expect(s.shouldTriggerGc16(5));
    s.setGc16Cadence(0);
    try std.testing.expect(s.shouldTriggerGc16(0));
}

test "dark_mode toggle and JSON persistence round-trip" {
    var s = ReaderSettings.defaults();
    try std.testing.expect(!s.dark_mode);
    try std.testing.expect(s.toggleDarkMode());
    try std.testing.expect(s.dark_mode and s.isDirty());
    var buf: [ENCODED_LEN]u8 = undefined;
    const len = try s.encode(&buf);
    const dec = try ReaderSettings.decode(buf[0..len]);
    try std.testing.expect(dec.dark_mode);
}

test "settings zero-heap JSON encode/decode round-trip and validation" {
    const orig = ReaderSettings{
        .font_family = .cjk_mincho,
        .font_size_pt = 22,
        .margins = .{ .top = 40, .bottom = 44, .left = 36, .right = 36 },
        .line_spacing_pct = 150,
        .frontlight = .{ .preset = .night_amber, .brightness_pct = 20, .warmth_pct = 88 },
        .gc16_cadence = 10,
        .rtl_default = true,
        .tap_zone_layout = .one_hand_right,
        .justify_text = false,
        .show_progress_bar = true,
        .show_clock_in_footer = false,
        .auto_crop_margins = true,
        .fast_du_turns = true,
        .a2_for_scroll = false,
    };

    var buf: [ENCODED_LEN]u8 = undefined;
    const written = try orig.encode(&buf);
    try std.testing.expect(written > 0 and written <= ENCODED_LEN);
    try std.testing.expectEqual(@as(u8, '{'), buf[0]);

    const decoded = try ReaderSettings.decode(buf[0..written]);
    try std.testing.expectEqual(orig, decoded);

    try std.testing.expectError(error.InvalidJson, ReaderSettings.decode(buf[0 .. written - 1]));
    try std.testing.expectError(error.InvalidJson, ReaderSettings.decode("not json"));
    try std.testing.expectError(error.BufferTooSmall, orig.encode(buf[0..16]));
}

test "settings version, enum errors, and frontlight delta clamping" {
    var fl = FrontlightState{ .preset = .daylight, .brightness_pct = 95, .warmth_pct = 5 };
    fl.adjustBrightness(20);
    try std.testing.expectEqual(@as(u8, 100), fl.brightness_pct);
    try std.testing.expectEqual(FrontlightPreset.custom, fl.preset);
    fl.adjustBrightness(-120);
    try std.testing.expectEqual(@as(u8, 0), fl.brightness_pct);
    try std.testing.expectEqual(FrontlightPreset.off, fl.preset);
    fl.adjustWarmth(-50);
    try std.testing.expectEqual(@as(u8, 0), fl.warmth_pct);
    fl.adjustWarmth(127);
    try std.testing.expectEqual(@as(u8, 100), fl.warmth_pct);

    try std.testing.expectError(error.UnsupportedVersion, ReaderSettings.decode("{\"v\":99,\"font\":\"serif\"}"));

    const bad_enum =
        "{\"v\":2,\"font\":\"comic_sans\",\"size\":16,\"mt\":56,\"mb\":56,\"ml\":48,\"mr\":48," ++
        "\"ls\":135,\"ps\":12,\"align\":\"justified\",\"footer\":\"full\",\"finfo\":\"page_count\"," ++
        "\"sb\":true,\"bold\":false,\"fl_p\":\"reading_warm\",\"fl_b\":45,\"fl_w\":55,\"gc16\":6," ++
        "\"rtl\":false,\"tap\":\"standard\",\"just\":true,\"prog\":true,\"clk\":true,\"crop\":false," ++
        "\"du\":true,\"a2\":true}";
    try std.testing.expectError(error.InvalidEnumValue, ReaderSettings.decode(bad_enum));
}

test "settings v1 backward-compatible JSON decode, v2 fields roundtrip, and KOReader step helpers" {
    const v1_json =
        "{\"v\":1,\"font\":\"sans_serif\",\"size\":20,\"mt\":40,\"mb\":40,\"ml\":32,\"mr\":32," ++
        "\"ls\":150,\"fl_p\":\"daylight\",\"fl_b\":65,\"fl_w\":25,\"gc16\":12," ++
        "\"rtl\":true,\"tap\":\"left_handed\",\"just\":false,\"prog\":false,\"clk\":false," ++
        "\"crop\":false,\"du\":true,\"a2\":false}";

    const dec_v1 = try ReaderSettings.decode(v1_json);
    try std.testing.expectEqual(FontFamily.sans_serif, dec_v1.font_family);
    try std.testing.expectEqual(@as(u8, 20), dec_v1.font_size_pt);
    try std.testing.expectEqual(@as(u8, default_para_spacing_px), dec_v1.para_spacing_px);
    try std.testing.expectEqual(TextAlignment.left, dec_v1.text_align);
    try std.testing.expectEqual(FooterStyle.hidden, dec_v1.footer_style);
    try std.testing.expect(dec_v1.show_status_bar);
    try std.testing.expect(!dec_v1.font_bold);
    try std.testing.expect(!dec_v1.isJustified());

    var v2 = ReaderSettings.defaults();
    v2.para_spacing_px = 20;
    v2.setTextAlign(.left);
    v2.setFooterStyle(.compact);
    v2.show_status_bar = false;
    v2.font_bold = true;
    v2.setGc16CadencePreset(4);
    var v2_buf: [ENCODED_LEN]u8 = undefined;
    const v2_len = try v2.encode(&v2_buf);
    const dec_v2 = try ReaderSettings.decode(v2_buf[0..v2_len]);
    try std.testing.expect(v2.isDirty());
    try std.testing.expect(!dec_v2.isDirty());
    v2.clearDirty();
    try std.testing.expectEqual(v2, dec_v2);
    try std.testing.expectEqual(FooterStyle.compact, dec_v2.effectiveFooterStyle());

    var st = ReaderSettings.defaults();
    for (0..30) |_| st.stepMarginH(1);
    try std.testing.expectEqual(step_margin_h_max_px, st.margins.left);
    try std.testing.expectEqual(step_margin_h_max_px, st.margins.right);
    for (0..30) |_| st.stepMarginH(-1);
    try std.testing.expectEqual(step_margin_h_min_px, st.margins.left);

    for (0..30) |_| st.stepMarginV(1);
    try std.testing.expectEqual(step_margin_v_max_px, st.margins.top);
    try std.testing.expectEqual(step_margin_v_max_px, st.margins.bottom);
    for (0..30) |_| st.stepMarginV(-1);
    try std.testing.expectEqual(step_margin_v_min_px, st.margins.top);

    for (0..30) |_| st.stepLineSpacingPreset(1);
    try std.testing.expectEqual(step_line_spacing_max_pct, st.line_spacing_pct);
    for (0..30) |_| st.stepLineSpacingPreset(-1);
    try std.testing.expectEqual(step_line_spacing_min_pct, st.line_spacing_pct);

    for (0..15) |_| st.stepParaSpacing(1);
    try std.testing.expectEqual(max_para_spacing_px, st.para_spacing_px);
    for (0..15) |_| st.stepParaSpacing(-1);
    try std.testing.expectEqual(min_para_spacing_px, st.para_spacing_px);

    for (0..30) |_| st.stepFontSizePreset(1);
    try std.testing.expectEqual(step_font_size_max_pt, st.font_size_pt);
    for (0..30) |_| st.stepFontSizePreset(-1);
    try std.testing.expectEqual(step_font_size_min_pt, st.font_size_pt);

    st.setGc16CadencePreset(0);
    try std.testing.expectEqual(@as(u8, 0), st.gc16_cadence);
    st.stepGc16Cadence(1);
    try std.testing.expectEqual(@as(u8, 3), st.gc16_cadence);
    st.stepGc16Cadence(1);
    try std.testing.expectEqual(@as(u8, 6), st.gc16_cadence);
    st.stepGc16Cadence(1);
    try std.testing.expectEqual(@as(u8, 12), st.gc16_cadence);
    st.stepGc16Cadence(1);
    try std.testing.expectEqual(@as(u8, 20), st.gc16_cadence);
}

test "margin presets, footer info cycle persistence, and one-handed tap-zone presets" {
    var s = ReaderSettings.defaults();
    try std.testing.expectEqual(@as(?MarginPreset, null), s.matchingMarginPreset());

    s.applyMarginPreset(.narrow);
    try std.testing.expectEqual(@as(u16, 24), s.margins.left);
    try std.testing.expectEqual(@as(u16, 32), s.margins.top);
    try std.testing.expectEqual(@as(?MarginPreset, .narrow), s.matchingMarginPreset());

    s.applyMarginPreset(.balanced);
    try std.testing.expectEqual(@as(u16, 56), s.margins.left);
    try std.testing.expectEqual(@as(u16, 56), s.margins.top);
    try std.testing.expectEqual(@as(?MarginPreset, .balanced), s.matchingMarginPreset());

    s.applyMarginPreset(.wide);
    try std.testing.expectEqual(@as(u16, 96), s.margins.left);
    try std.testing.expectEqual(@as(u16, 80), s.margins.top);
    try std.testing.expectEqual(@as(?MarginPreset, .wide), s.matchingMarginPreset());

    try std.testing.expectEqual(FooterInfoMode.page_count, s.footer_info_mode);
    try std.testing.expectEqual(FooterInfoMode.percent, s.cycleFooterInfoMode());
    try std.testing.expectEqual(FooterInfoMode.time_left, s.cycleFooterInfoMode());
    try std.testing.expectEqual(FooterInfoMode.clock_battery, s.cycleFooterInfoMode());

    s.tap_zone_layout = .one_hand_left;
    try std.testing.expectEqual(TapZoneLayout.left_handed, s.tap_zone_layout);
    try std.testing.expectEqualStrings("One-Hand L", s.tap_zone_layout.label());
    try std.testing.expectEqualStrings("One-Hand R", TapZoneLayout.one_hand_right.label());

    var buf: [ENCODED_LEN]u8 = undefined;
    const len = try s.encode(&buf);
    const dec = try ReaderSettings.decode(buf[0..len]);
    try std.testing.expectEqual(FooterInfoMode.clock_battery, dec.footer_info_mode);
    try std.testing.expectEqual(TapZoneLayout.one_hand_left, dec.tap_zone_layout);
    try std.testing.expectEqual(@as(?MarginPreset, .wide), dec.matchingMarginPreset());

    try std.testing.expectEqual(FooterInfoMode.page_count, s.cycleFooterInfoMode());
}

test "ReaderSettings dirty tracking hooks and serialize/deserialize aliases" {
    var s = ReaderSettings.defaults();
    try std.testing.expect(!s.isDirty());

    s.stepFontSizePreset(1);
    try std.testing.expect(s.isDirty());
    s.clearDirty();
    try std.testing.expect(!s.isDirty());

    s.markDirty();
    try std.testing.expect(s.isDirty());

    var buf: [ENCODED_LEN]u8 = undefined;
    const n = try s.serialize(&buf);
    const dec = try ReaderSettings.deserialize(buf[0..n]);
    try std.testing.expect(!dec.isDirty());
    s.clearDirty();
    try std.testing.expectEqual(s, dec);
}

test "RA8FW-2534: dyslexia spacing controls, expanded bounds, and 1-tap preset round-trip" {
    var s = ReaderSettings.defaults();
    s.applyDyslexiaPreset();
    try std.testing.expectEqual(FontFamily.dyslexic, s.font_family);
    try std.testing.expectEqual(TextAlignment.left, s.text_align);
    try std.testing.expect(!s.isJustified());
    try std.testing.expectEqual(@as(u8, 2), s.letter_spacing_px);
    try std.testing.expectEqual(@as(u16, 130), s.word_spacing_pct);
    try std.testing.expectEqual(@as(u16, 160), s.line_spacing_pct);
    try std.testing.expectEqual(@as(u8, 24), s.para_spacing_px);

    for (0..12) |_| s.stepLetterSpacing(1);
    try std.testing.expectEqual(max_letter_spacing_px, s.letter_spacing_px);
    for (0..12) |_| s.stepWordSpacing(1);
    try std.testing.expectEqual(max_word_spacing_pct, s.word_spacing_pct);
    s.setUniformMargins(240);
    try std.testing.expectEqual(@as(u16, 240), s.margins.left);

    var buf: [ENCODED_LEN]u8 = undefined;
    const n = try s.encode(&buf);
    const dec = try ReaderSettings.decode(buf[0..n]);
    s.clearDirty();
    try std.testing.expectEqual(s, dec);
}

test "RA8FW-2405 & RA8FW-2589: perceptual gamma computeDutyPercent preserves 1% night step and syncFromSystem" {
    var fl = FrontlightState{};
    fl.setCustom(1, 80);
    const dim = fl.computeDutyPercent();
    try std.testing.expectEqual(@as(u8, 1), dim.warm_pct + dim.cool_pct);
    fl.setCustom(50, 50);
    const mid = fl.computeDutyPercent();
    // Quadratic perceptual gamma: 50% brightness -> ~25% total PWM duty, not linear 50%!
    try std.testing.expect(mid.warm_pct + mid.cool_pct <= 28);
    fl.syncFromSystem(20, 5);
    try std.testing.expect(fl.brightness_pct >= 45 and fl.brightness_pct <= 55);
    try std.testing.expectEqualStrings("Japanese Serif (Mincho)", FontFamily.cjk_mincho.displayLabel());
    try std.testing.expectEqualStrings("Crisp", RefreshWaveform.crisp.label());
    try std.testing.expectEqual(OrientationLock.portrait, OrientationLock.auto.next());
}
