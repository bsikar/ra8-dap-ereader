//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Minimal zero-heap `.fwapp` v3 starter application for `ra8-dap-ereader`.
//! Build a raw Cortex-M85 Thumb binary or pack directly with `pack_fwapp.py`,
//! copy the resulting `.fwapp` to `/APPS/` on microSD, and install from
//! `Settings -> Apps -> Install from /APPS/`.

const std = @import("std");

pub const app_id: []const u8 = "hello.fwapp";
pub const app_name: []const u8 = "Hello E-Reader";
pub const app_version: []const u8 = "0.1.0";
pub const app_author: []const u8 = "RA8 Developer";

/// Bitmask matching `src/board/app_installer.zig` (`PermissionsMask`).
pub const permissions_mask: u32 = (1 << 0) | (1 << 6); // storage_read | frontlight

/// Minimal host ABI v3 syscall table passed to `_start` / `fwapp_main`.
pub const HostAbiV3 = extern struct {
    abi_version: u32,
    screen_w: u16,
    screen_h: u16,
    draw_banner: ?*const fn (ptr: [*]const u8, len: u32) callconv(.c) i32,
    request_refresh: ?*const fn (full_gc16: u8) callconv(.c) i32,
};

pub const greeting: []const u8 = "Hello from a third-party .fwapp!";

/// Zero-heap entry point invoked by the RA8 `.fwapp` loader.
pub export fn fwapp_main(host_opt: ?*const HostAbiV3) callconv(.c) i32 {
    const host = host_opt orelse return -1;
    if (host.abi_version != 3) return -2;
    if (host.draw_banner) |draw_fn| {
        const rc = draw_fn(greeting.ptr, @intCast(greeting.len));
        if (rc != 0) return rc;
    }
    if (host.request_refresh) |refresh_fn| {
        return refresh_fn(1);
    }
    return 0;
}

test "hello_fwapp entry point validates ABI v3 and invokes host banner callback" {
    const State = struct {
        var last_len: u32 = 0;
        var refresh_count: u32 = 0;

        fn drawBanner(_: [*]const u8, len: u32) callconv(.c) i32 {
            last_len = len;
            return 0;
        }
        fn requestRefresh(_: u8) callconv(.c) i32 {
            refresh_count += 1;
            return 0;
        }
    };

    try std.testing.expectEqual(@as(i32, -1), fwapp_main(null));

    const bad_host = HostAbiV3{
        .abi_version = 2,
        .screen_w = 1072,
        .screen_h = 1448,
        .draw_banner = State.drawBanner,
        .request_refresh = State.requestRefresh,
    };
    try std.testing.expectEqual(@as(i32, -2), fwapp_main(&bad_host));

    const ok_host = HostAbiV3{
        .abi_version = 3,
        .screen_w = 1072,
        .screen_h = 1448,
        .draw_banner = State.drawBanner,
        .request_refresh = State.requestRefresh,
    };
    try std.testing.expectEqual(@as(i32, 0), fwapp_main(&ok_host));
    try std.testing.expectEqual(@as(u32, @intCast(greeting.len)), State.last_len);
    try std.testing.expectEqual(@as(u32, 1), State.refresh_count);
}
