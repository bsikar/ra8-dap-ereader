//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared zero-heap radio poll pacer and bounded exponential auto-reconnect
//! backoff helper for `wifi_c6_driver.zig` and `bt_fsc_driver.zig`.

const std = @import("std");

pub const default_poll_interval_ms: u32 = 2_500;
pub const background_poll_timeout_ms: u32 = 5;
pub const background_poll_read_polls: u32 = 24;
pub const background_poll_delay_us: u32 = 100;

/// Minimum-interval pacer that decouples background radio AT polling from
/// 62.5 Hz main-loop cadence so audio PCM streaming is never starved.
pub const PollPacer = struct {
    interval_ms: u32 = default_poll_interval_ms,
    last_poll_ms: u64 = 0,
    has_polled: bool = false,

    pub fn isDue(self: *const PollPacer, now_ms: u64) bool {
        if (!self.has_polled) return true;
        return (now_ms -| self.last_poll_ms) >= self.interval_ms;
    }

    pub fn markPolled(self: *PollPacer, now_ms: u64) void {
        self.last_poll_ms = now_ms;
        self.has_polled = true;
    }

    pub fn reset(self: *PollPacer) void {
        self.last_poll_ms = 0;
        self.has_polled = false;
    }
};

/// Bounded exponential auto-reconnect backoff (`2s -> 4s -> 8s -> 16s -> 32s -> 60s`,
/// capped at `max_attempts`) for transit Wi-Fi and Bluetooth headset drops.
pub const ReconnectBackoff = struct {
    pub const default_base_ms: u32 = 2_000;
    pub const default_max_ms: u32 = 60_000;
    pub const default_max_attempts: u8 = 8;

    base_delay_ms: u32 = default_base_ms,
    max_delay_ms: u32 = default_max_ms,
    max_attempts: u8 = default_max_attempts,
    armed: bool = false,
    attempts: u8 = 0,
    current_delay_ms: u32 = default_base_ms,
    next_attempt_ms: u64 = 0,

    pub fn arm(self: *ReconnectBackoff, now_ms: u64) void {
        if (self.armed) return;
        self.armed = true;
        self.attempts = 0;
        self.current_delay_ms = self.base_delay_ms;
        self.next_attempt_ms = now_ms +| self.current_delay_ms;
    }

    pub fn reset(self: *ReconnectBackoff) void {
        self.armed = false;
        self.attempts = 0;
        self.current_delay_ms = self.base_delay_ms;
        self.next_attempt_ms = 0;
    }

    pub fn isDue(self: *const ReconnectBackoff, now_ms: u64) bool {
        if (!self.armed) return false;
        if (self.attempts >= self.max_attempts) return false;
        return now_ms >= self.next_attempt_ms;
    }

    pub fn onAttemptResult(self: *ReconnectBackoff, now_ms: u64, succeeded: bool) void {
        if (succeeded) {
            self.reset();
            return;
        }
        self.attempts +|= 1;
        if (self.attempts >= self.max_attempts) {
            self.armed = false;
            return;
        }
        self.current_delay_ms = @min(self.current_delay_ms *| 2, self.max_delay_ms);
        self.next_attempt_ms = now_ms +| self.current_delay_ms;
    }
};

test "PollPacer enforces 2.5 s cadence and ReconnectBackoff doubles up to 60 s and caps attempts" {
    var pacer: PollPacer = .{};
    try std.testing.expect(pacer.isDue(1000));
    pacer.markPolled(1000);
    try std.testing.expect(!pacer.isDue(1016));
    try std.testing.expect(!pacer.isDue(3499));
    try std.testing.expect(pacer.isDue(3500));

    var bo: ReconnectBackoff = .{ .max_attempts = 4 };
    try std.testing.expect(!bo.isDue(1000));
    bo.arm(1000);
    try std.testing.expect(!bo.isDue(2999));
    try std.testing.expect(bo.isDue(3000));

    // Failures double: 2s -> 4s -> 8s -> 16s, then stop after max_attempts (4).
    bo.onAttemptResult(3000, false);
    try std.testing.expectEqual(@as(u32, 4_000), bo.current_delay_ms);
    try std.testing.expect(!bo.isDue(6999));
    try std.testing.expect(bo.isDue(7000));

    bo.onAttemptResult(7000, false);
    try std.testing.expectEqual(@as(u32, 8_000), bo.current_delay_ms);
    bo.onAttemptResult(15000, false);
    try std.testing.expectEqual(@as(u32, 16_000), bo.current_delay_ms);
    bo.onAttemptResult(31000, false);
    try std.testing.expect(!bo.armed);
    try std.testing.expect(!bo.isDue(100_000));

    // Success resets cleanly.
    bo.arm(100_000);
    bo.onAttemptResult(102_000, true);
    try std.testing.expect(!bo.armed);
    try std.testing.expectEqual(@as(u8, 0), bo.attempts);
}
