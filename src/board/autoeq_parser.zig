//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap AutoEQ / Oratory1990 `ParametricEQ.txt` parser and serializer for
//! `/EQ/*.TXT` headphone calibration profiles (`RA8FW-2558`, `RA8FW-2593`).

const std = @import("std");
const dsp_pro = @import("audio_dsp_pro.zig");

pub const max_profile_name_len: usize = 32;

pub const CustomPeqProfile = struct {
    name_buf: [max_profile_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    preamp_tenth_db: i16 = 0,
    band_count: u8 = 0,
    bands: [dsp_pro.eq_band_count]dsp_pro.EqBandSpec = defaultGraphicSpecs(),

    pub fn name(self: *const CustomPeqProfile) []const u8 {
        return if (self.name_len == 0) "Custom" else self.name_buf[0..self.name_len];
    }

    pub fn setName(self: *CustomPeqProfile, text: []const u8) void {
        const n = @min(text.len, self.name_buf.len);
        @memset(&self.name_buf, 0);
        @memcpy(self.name_buf[0..n], text[0..n]);
        self.name_len = @intCast(n);
    }

    pub fn defaultGraphicSpecs() [dsp_pro.eq_band_count]dsp_pro.EqBandSpec {
        const freqs = [_]u32{ 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 };
        var out: [dsp_pro.eq_band_count]dsp_pro.EqBandSpec = undefined;
        for (freqs, 0..) |f, i| {
            out[i] = .{
                .kind = if (i == 0) .low_shelf else if (i == 9) .high_shelf else .peaking,
                .freq_hz = f,
                .q_milli = if (i == 0 or i == 9) 707 else 1414,
                .gain_tenth_db = 0,
                .enabled = true,
            };
        }
        return out;
    }
};

fn parseScaledDecimal(raw: []const u8, scale: i32) ?i32 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    if (s.len == 0) return null;
    var neg = false;
    var i: usize = 0;
    if (s[0] == '-') {
        neg = true;
        i = 1;
    } else if (s[0] == '+') {
        i = 1;
    }
    if (i >= s.len) return null;

    var int_part: i64 = 0;
    var saw_digit = false;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
        int_part = int_part * 10 + (s[i] - '0');
        saw_digit = true;
        if (int_part > 1_000_000) return null;
    }
    var frac_num: i64 = 0;
    var frac_div: i64 = 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            saw_digit = true;
            if (frac_div < 10_000) {
                frac_num = frac_num * 10 + (s[i] - '0');
                frac_div *= 10;
            }
        }
    }
    if (!saw_digit) return null;
    const total: i64 = int_part * scale + @divTrunc(frac_num * scale + @divTrunc(frac_div, 2), frac_div);
    const signed = if (neg) -total else total;
    return @intCast(std.math.clamp(signed, std.math.minInt(i32), std.math.maxInt(i32)));
}

pub fn parseParametricEqTxt(profile_name: []const u8, text: []const u8) ?CustomPeqProfile {
    var prof: CustomPeqProfile = .{};
    prof.setName(profile_name);
    for (&prof.bands) |*b| {
        b.* = .{ .kind = .bypass, .freq_hz = 1000, .q_milli = 1000, .gain_tenth_db = 0, .enabled = false };
    }

    var saw_any = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        if (std.ascii.startsWithIgnoreCase(line, "Preamp:")) {
            const rest = std.mem.trim(u8, line["Preamp:".len..], " \t");
            var tok = std.mem.tokenizeAny(u8, rest, " \t");
            if (tok.next()) |val_s| {
                if (parseScaledDecimal(val_s, 10)) |tdb| {
                    prof.preamp_tenth_db = @intCast(std.math.clamp(tdb, -240, 120));
                    saw_any = true;
                }
            }
            continue;
        }

        if (!std.ascii.startsWithIgnoreCase(line, "Filter")) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const rest = std.mem.trim(u8, line[colon + 1 ..], " \t");
        var tok = std.mem.tokenizeAny(u8, rest, " \t");

        const on_off = tok.next() orelse continue;
        const is_on = std.ascii.eqlIgnoreCase(on_off, "ON");
        if (!is_on and !std.ascii.eqlIgnoreCase(on_off, "OFF")) continue;

        const ftype = tok.next() orelse continue;
        const kind: dsp_pro.EqFilterKind = if (!is_on)
            .bypass
        else if (std.ascii.eqlIgnoreCase(ftype, "PK") or std.ascii.eqlIgnoreCase(ftype, "PEQ"))
            .peaking
        else if (std.ascii.eqlIgnoreCase(ftype, "LSC") or std.ascii.eqlIgnoreCase(ftype, "LS") or std.ascii.eqlIgnoreCase(ftype, "LSQ"))
            .low_shelf
        else if (std.ascii.eqlIgnoreCase(ftype, "HSC") or std.ascii.eqlIgnoreCase(ftype, "HS") or std.ascii.eqlIgnoreCase(ftype, "HSQ"))
            .high_shelf
        else
            continue;

        var freq_hz: u32 = 1000;
        var gain_tdb: i16 = 0;
        var q_milli: u16 = 1000;
        var saw_fc = false;

        while (tok.next()) |kw| {
            if (std.ascii.eqlIgnoreCase(kw, "Fc")) {
                if (tok.next()) |v| {
                    if (parseScaledDecimal(v, 1)) |hz| {
                        freq_hz = @intCast(std.math.clamp(hz, 20, 20_000));
                        saw_fc = true;
                    }
                }
            } else if (std.ascii.eqlIgnoreCase(kw, "Gain")) {
                if (tok.next()) |v| {
                    if (parseScaledDecimal(v, 10)) |g| {
                        gain_tdb = @intCast(std.math.clamp(g, -180, 180));
                    }
                }
            } else if (std.ascii.eqlIgnoreCase(kw, "Q")) {
                if (tok.next()) |v| {
                    if (parseScaledDecimal(v, 1000)) |q| {
                        q_milli = @intCast(std.math.clamp(q, 200, 12_000));
                    }
                }
            }
        }

        if (saw_fc and prof.band_count < dsp_pro.eq_band_count) {
            prof.bands[prof.band_count] = .{
                .kind = kind,
                .freq_hz = freq_hz,
                .q_milli = q_milli,
                .gain_tenth_db = gain_tdb,
                .enabled = is_on and kind != .bypass,
            };
            prof.band_count += 1;
            saw_any = true;
        }
    }

    if (!saw_any) return null;
    return prof;
}

pub fn formatParametricEqTxt(prof: *const CustomPeqProfile, out: []u8) ?[]const u8 {
    var pos: usize = 0;
    const pre_abs: u16 = @intCast(@abs(prof.preamp_tenth_db));
    const pre_sign: []const u8 = if (prof.preamp_tenth_db < 0) "-" else "";
    const hdr = std.fmt.bufPrint(out[pos..], "Preamp: {s}{d}.{d} dB\n", .{ pre_sign, pre_abs / 10, pre_abs % 10 }) catch return null;
    pos += hdr.len;

    for (prof.bands, 0..) |b, idx| {
        const state_s: []const u8 = if (b.enabled and b.kind != .bypass) "ON" else "OFF";
        const kind_s: []const u8 = switch (b.kind) {
            .low_shelf => "LSC",
            .high_shelf => "HSC",
            else => "PK",
        };
        const g_abs: u16 = @intCast(@abs(b.gain_tenth_db));
        const g_sign: []const u8 = if (b.gain_tenth_db < 0) "-" else "";
        const line = std.fmt.bufPrint(
            out[pos..],
            "Filter {d}: {s} {s} Fc {d} Hz Gain {s}{d}.{d} dB Q {d}.{d:0>2}\n",
            .{ idx + 1, state_s, kind_s, b.freq_hz, g_sign, g_abs / 10, g_abs % 10, b.q_milli / 1000, (b.q_milli % 1000) / 10 },
        ) catch return null;
        pos += line.len;
    }
    return out[0..pos];
}

test "parseParametricEqTxt parses Oratory1990 HD800S AutoEQ profile and round-trips" {
    const sample =
        \\Preamp: -6.4 dB
        \\Filter 1: ON LSC Fc 105 Hz Gain 5.5 dB Q 0.71
        \\Filter 2: ON PK Fc 5980 Hz Gain -6.8 dB Q 4.30
        \\Filter 3: ON HSC Fc 10000 Hz Gain -2.0 dB Q 0.70
        \\Filter 4: OFF PK Fc 200 Hz Gain 1.0 dB Q 1.41
    ;
    const prof = parseParametricEqTxt("HD800S", sample) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("HD800S", prof.name());
    try std.testing.expectEqual(@as(i16, -64), prof.preamp_tenth_db);
    try std.testing.expectEqual(@as(u8, 4), prof.band_count);
    try std.testing.expectEqual(dsp_pro.EqFilterKind.low_shelf, prof.bands[0].kind);
    try std.testing.expectEqual(@as(u32, 105), prof.bands[0].freq_hz);
    try std.testing.expectEqual(@as(i16, 55), prof.bands[0].gain_tenth_db);
    try std.testing.expectEqual(@as(u16, 710), prof.bands[0].q_milli);
    try std.testing.expectEqual(dsp_pro.EqFilterKind.peaking, prof.bands[1].kind);
    try std.testing.expectEqual(@as(i16, -68), prof.bands[1].gain_tenth_db);
    try std.testing.expectEqual(dsp_pro.EqFilterKind.high_shelf, prof.bands[2].kind);
    try std.testing.expect(!prof.bands[3].enabled);

    var buf: [1024]u8 = undefined;
    const txt = formatParametricEqTxt(&prof, &buf) orelse return error.TestUnexpectedResult;
    const reparsed = parseParametricEqTxt("HD800S", txt) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(prof.preamp_tenth_db, reparsed.preamp_tenth_db);
    try std.testing.expectEqual(prof.bands[0].freq_hz, reparsed.bands[0].freq_hz);
    try std.testing.expectEqual(prof.bands[1].gain_tenth_db, reparsed.bands[1].gain_tenth_db);
}
