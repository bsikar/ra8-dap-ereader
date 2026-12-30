//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Minimal zero-heap `.fwapp` v3 starter application for `ra8-dap-ereader`.
//! Build with `zig build` (uses `fwapp.ld` to preserve `.text` + `.rodata`),
//! pack and optionally Ed25519-sign with `pack_fwapp.py`, copy to `/APPS/` on
//! microSD, and install from `Settings -> Apps -> Install from /APPS/`.

const std = @import("std");
pub const sdk = @import("fwapp_sdk.zig");

pub const HostAbiV3 = sdk.HostAbiV3;
pub const CapMask = sdk.CapMask;

pub const app_id: []const u8 = "hello.fwapp";
pub const app_name: []const u8 = "Hello E-Reader";
pub const app_version: []const u8 = "0.1.0";
pub const app_author: []const u8 = "RA8 Developer";

/// Canonical 64-bit capability bitmask matching `src/board/app_installer.zig` (`CapMask`).
/// Bit 0 = display, Bit 3 = led (frontlight).
pub const cap_mask: u64 = CapMask.display | CapMask.led;

pub const greeting: []const u8 = "Hello from a third-party .fwapp!";

/// Zero-heap entry point invoked by `src/board/fwapp_runner.zig`.
pub export fn fwapp_main(host_opt: ?*const HostAbiV3) callconv(.c) i32 {
    const host = host_opt orelse return sdk.HostResult.err_null_host;
    if (host.abi_version != sdk.abi_version) return sdk.HostResult.err_abi_mismatch;
    if (host.draw_banner) |draw_fn| {
        const rc = draw_fn(greeting.ptr, @intCast(greeting.len));
        if (rc != 0) return rc;
    }
    if ((host.granted_caps & CapMask.led) != 0) {
        if (host.set_frontlight) |fl_fn| {
            _ = fl_fn(35, 35);
        }
    }
    if (host.request_refresh) |refresh_fn| {
        return refresh_fn(1);
    }
    return sdk.HostResult.ok;
}

test "hello_fwapp entry point uses canonical 64-bit CapMask and real HostAbiV3" {
    const State = struct {
        var last_len: u32 = 0;
        var refresh_count: u32 = 0;
        var fl_calls: u32 = 0;

        fn drawBanner(_: [*]const u8, len: u32) callconv(.c) i32 {
            last_len = len;
            return 0;
        }
        fn requestRefresh(_: u8) callconv(.c) i32 {
            refresh_count += 1;
            return 0;
        }
        fn setFrontlight(_: u8, _: u8) callconv(.c) i32 {
            fl_calls += 1;
            return 0;
        }
    };

    try std.testing.expectEqual(@as(u64, (1 << 0) | (1 << 3)), cap_mask);
    try std.testing.expectEqual(sdk.HostResult.err_null_host, fwapp_main(null));

    const bad_host = HostAbiV3{
        .abi_version = 2,
        .screen_w = 1072,
        .screen_h = 1448,
        .granted_caps = cap_mask,
        .draw_banner = State.drawBanner,
        .request_refresh = State.requestRefresh,
        .set_frontlight = State.setFrontlight,
    };
    try std.testing.expectEqual(sdk.HostResult.err_abi_mismatch, fwapp_main(&bad_host));

    const ok_host = HostAbiV3{
        .abi_version = sdk.abi_version,
        .screen_w = 1072,
        .screen_h = 1448,
        .granted_caps = cap_mask,
        .draw_banner = State.drawBanner,
        .request_refresh = State.requestRefresh,
        .set_frontlight = State.setFrontlight,
    };
    try std.testing.expectEqual(sdk.HostResult.ok, fwapp_main(&ok_host));
    try std.testing.expectEqual(@as(u32, @intCast(greeting.len)), State.last_len);
    try std.testing.expectEqual(@as(u32, 1), State.refresh_count);
    try std.testing.expectEqual(@as(u32, 1), State.fl_calls);
}
