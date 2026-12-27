//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-stack freestanding in-place struct default initializer.
//! Zeroes the target storage once with `@memset`, then writes only fields with
//! non-zero comptime defaults so large BSS structs avoid emitting thousands of
//! redundant zero stores into MRAM `.text`.

const std = @import("std");

fn isScalarZeroCheckable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .void, .bool, .int, .float, .@"enum" => true,
        else => false,
    };
}

fn isAllZeroComptime(comptime T: type, comptime val: T) bool {
    @setEvalBranchQuota(2_000_000);
    return switch (@typeInfo(T)) {
        .void => true,
        .bool => !val,
        .int => val == 0,
        .float => switch (T) {
            f16 => @as(u16, @bitCast(val)) == 0,
            f32 => @as(u32, @bitCast(val)) == 0,
            f64 => @as(u64, @bitCast(val)) == 0,
            else => false,
        },
        .@"enum" => @backingInt(val) == 0,
        else => false,
    };
}

fn isSkippedField(comptime skip_fields: []const []const u8, comptime fname: []const u8) bool {
    inline for (skip_fields) |skip| {
        if (std.mem.eql(u8, fname, skip)) return true;
    }
    return false;
}

fn structHasNonZeroDefaults(comptime T: type, comptime skip_fields: []const []const u8) bool {
    @setEvalBranchQuota(2_000_000);
    const info = @typeInfo(T);
    if (info != .@"struct") return false;
    const st = info.@"struct";
    inline for (st.field_names, st.field_types, st.field_attrs) |fname, FType, fattr| {
        if (comptime isSkippedField(skip_fields, fname)) continue;
        const fi = @typeInfo(FType);
        if (fi == .@"struct" and @sizeOf(FType) > 64) {
            if (structHasNonZeroDefaults(FType, &.{})) return true;
        } else if (fi == .array and @sizeOf(FType) > 64) {
            if (@typeInfo(fi.array.child) == .@"struct" and structHasNonZeroDefaults(fi.array.child, &.{})) return true;
        } else if (fattr.default_value_ptr) |raw_ptr| {
            if (isScalarZeroCheckable(FType)) {
                const typed: *const FType = @ptrCast(@alignCast(raw_ptr));
                if (!isAllZeroComptime(FType, typed.*)) return true;
            } else {
                return true;
            }
        }
    }
    return false;
}

/// Zeroes `ptr` in-place and applies non-zero comptime defaults for `T`,
/// skipping any top-level field names listed in `skip_fields`.
pub noinline fn initDefaultsInPlace(comptime T: type, ptr: *T, comptime skip_fields: []const []const u8) void {
    @memset(std.mem.asBytes(ptr), 0);
    initStructFields(T, ptr, skip_fields);
}

fn initStructFields(comptime T: type, ptr: *T, comptime skip_fields: []const []const u8) void {
    @setEvalBranchQuota(2_000_000);
    const info = @typeInfo(T);
    if (info != .@"struct") return;
    const st = info.@"struct";
    inline for (st.field_names, st.field_types, st.field_attrs) |fname, FType, fattr| {
        if (comptime isSkippedField(skip_fields, fname)) continue;
        const fi = @typeInfo(FType);
        if (fi == .@"struct" and @sizeOf(FType) > 64) {
            if (comptime structHasNonZeroDefaults(FType, &.{})) {
                initStructFields(FType, &@field(ptr.*, fname), &.{});
            }
        } else if (fi == .array and @sizeOf(FType) > 64) {
            if (@typeInfo(fi.array.child) == .@"struct") {
                if (comptime structHasNonZeroDefaults(fi.array.child, &.{})) {
                    for (&@field(ptr.*, fname)) |*elem| {
                        initStructFields(fi.array.child, elem, &.{});
                    }
                }
            }
            // Large scalar/byte buffers remain zero-initialized from @memset.
        } else if (fattr.default_value_ptr) |raw_ptr| {
            const typed: *const FType = @ptrCast(@alignCast(raw_ptr));
            if (comptime isScalarZeroCheckable(FType)) {
                if (comptime !isAllZeroComptime(FType, typed.*)) {
                    @field(ptr.*, fname) = typed.*;
                }
            } else {
                @field(ptr.*, fname) = typed.*;
            }
        }
    }
}

test "initDefaultsInPlace matches struct literal defaults while skipping all-zero fields" {
    const Mode = enum(u8) { idle = 0, active = 2 };
    const Inner = struct {
        zero_buf: [128]u8 = @splat(0),
        flag: bool = true,
        limit: u32 = 42,
        opt_none: ?u16 = null,
        opt_some: ?i16 = -7,
        mode_zero: Mode = .idle,
        mode_nz: Mode = .active,
    };
    const Outer = struct {
        pad: [96]u8 = @splat(0),
        inner: Inner = .{},
        count: u16 = 0,
        bias: f32 = 1.5,
        zero_f: f32 = 0.0,
    };
    var actual: Outer = undefined;
    @memset(std.mem.asBytes(&actual), 0xA5);
    initDefaultsInPlace(Outer, &actual, &.{});
    const expected: Outer = .{};
    try std.testing.expectEqualSlices(u8, &expected.pad, &actual.pad);
    try std.testing.expectEqualSlices(u8, &expected.inner.zero_buf, &actual.inner.zero_buf);
    try std.testing.expectEqual(expected.inner.flag, actual.inner.flag);
    try std.testing.expectEqual(expected.inner.limit, actual.inner.limit);
    try std.testing.expectEqual(expected.inner.opt_none, actual.inner.opt_none);
    try std.testing.expectEqual(expected.inner.opt_some, actual.inner.opt_some);
    try std.testing.expectEqual(expected.inner.mode_zero, actual.inner.mode_zero);
    try std.testing.expectEqual(expected.inner.mode_nz, actual.inner.mode_nz);
    try std.testing.expectEqual(expected.count, actual.count);
    try std.testing.expectEqual(expected.bias, actual.bias);
    try std.testing.expectEqual(expected.zero_f, actual.zero_f);
}
