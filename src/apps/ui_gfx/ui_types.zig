//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Shared UI input and E-Ink refresh hint types used across first-party apps.

pub const RefreshHint = enum(u8) {
    none,
    fast_du,
    quality_gc16,
};

pub const TouchKind = enum(u8) {
    tap,
    drag,
    long_press,
    swipe_left,
    swipe_right,
    swipe_up,
    swipe_down,
    pinch,
};

pub const TouchInput = struct {
    kind: TouchKind,
    x: u16 = 0,
    y: u16 = 0,
    scale_permille: u16 = 1000,
    timestamp_s: u64 = 0,
};
