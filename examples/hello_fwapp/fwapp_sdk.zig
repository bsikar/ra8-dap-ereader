//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Standalone zero-heap `.fwapp` v3 SDK matching `src/board/fwapp_sdk.zig`
//! and `ra8-firmware` `fw_app` (`HeaderV3`, `CapMask`, `HostAbiV3`).

pub const abi_version: u32 = 3;
pub const header_size: usize = 224;
pub const sig_offset: usize = 160;

/// Canonical 64-bit capability bitmask matching `src/board/app_installer.zig` (`CapMask`).
pub const CapMask = struct {
    pub const display: u64 = 1 << 0;
    pub const storage: u64 = 1 << 1;
    pub const network: u64 = 1 << 2;
    pub const led: u64 = 1 << 3;
    pub const audio: u64 = 1 << 4;
    pub const camera: u64 = 1 << 5;
    pub const ipc: u64 = 1 << 6;
    pub const crypto: u64 = 1 << 7;
    pub const sensors: u64 = 1 << 8;
    pub const bluetooth: u64 = 1 << 9;
    pub const usb: u64 = 1 << 10;
    pub const timer_hr: u64 = 1 << 11;
    pub const rtc: u64 = 1 << 12;
    pub const power: u64 = 1 << 13;
    pub const clipboard: u64 = 1 << 14;
    pub const notifications: u64 = 1 << 15;
    pub const known: u64 = 0x0000_0000_0000_FFFF;
};

pub const HostResult = struct {
    pub const ok: i32 = 0;
    pub const err_null_host: i32 = -1;
    pub const err_abi_mismatch: i32 = -2;
    pub const err_cap_denied: i32 = -3;
    pub const err_invalid_arg: i32 = -4;
};

/// Real host ABI v3 syscall table implemented by `src/board/fwapp_runner.zig`.
pub const HostAbiV3 = extern struct {
    abi_version: u32 = abi_version,
    screen_w: u16 = 1072,
    screen_h: u16 = 1448,
    granted_caps: u64 = 0,
    draw_banner: ?*const fn (ptr: [*]const u8, len: u32) callconv(.c) i32 = null,
    request_refresh: ?*const fn (full_gc16: u8) callconv(.c) i32 = null,
    set_frontlight: ?*const fn (warm_pct: u8, cool_pct: u8) callconv(.c) i32 = null,
    log_line: ?*const fn (ptr: [*]const u8, len: u32) callconv(.c) i32 = null,
};
