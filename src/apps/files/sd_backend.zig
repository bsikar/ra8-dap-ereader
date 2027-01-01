//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Binds a FAT32 directory-ops backend shaped like `board.sd_fileops.SdFileOps(Comms)`
//! (`listDirEntries`, `renameEntry`, `moveEntry`, `createDir`, `removeEmptyDir`)
//! onto the Files app `FileOpsHook`. Duck-typed over `Ops`, so the Files module
//! never imports `board`. Uses the mounted volume's own `io` as the `BlockIo`.

const std = @import("std");
const builtin = @import("builtin");
const hooks = @import("root.zig");

const FileError = hooks.FileError;
const FileEntry = hooks.FileEntry;

/// Bridge state lives in static storage (`items` is ~9 KiB for the board
/// `DirItem`): declare it as a field of the long-lived system struct, never on a stack.
pub fn SdFileOpsBackend(comptime Ops: type) type {
    const list_params = @typeInfo(@TypeOf(Ops.listDirEntries)).@"fn".param_types;
    const VolPtr = list_params[0].?;
    const BlockIo = list_params[1].?;
    const Item = @typeInfo(list_params[3].?).pointer.child;

    return struct {
        const Self = @This();
        const list_cap: usize = if (builtin.os.tag == .freestanding) 192 else hooks.max_dir_entries;

        vol: ?VolPtr = null,
        block_io: ?BlockIo = null,
        on_mutated_ctx: ?*anyopaque = null,
        on_mutated_fn: ?*const fn (ctx: ?*anyopaque) void = null,
        items: [list_cap]Item = undefined,
        copy_scratch: [512]u8 = undefined,

        /// Register an optional callback invoked after every successful write/delete/rename/move/mkdir
        /// so the host can flush caches and refresh storage stats immediately.
        pub fn setMutationCallback(self: *Self, ctx: ?*anyopaque, cb: ?*const fn (ctx: ?*anyopaque) void) void {
            self.on_mutated_ctx = ctx;
            self.on_mutated_fn = cb;
        }

        fn notifyMutated(self: *Self) void {
            if (self.on_mutated_fn) |cb| cb(self.on_mutated_ctx);
        }

        /// Points the bridge at the mounted FAT32 volume and its `BlockIo`.
        pub fn bind(self: *Self, vol: VolPtr, block_io: BlockIo) void {
            self.vol = vol;
            self.block_io = block_io;
        }

        /// Detaches the bridge (subsequent ops report `error.SdNotMounted`).
        pub fn unbind(self: *Self) void {
            self.vol = null;
            self.block_io = null;
        }

        /// Hook for `FilesApp.attachFileOps` / `FilesApp.attachFsBackend`.
        pub fn hook(self: *Self) hooks.FileOpsHook {
            return .{
                .ctx = self,
                .list_dir = listDir,
                .rename = rename,
                .move = move,
                .delete_entry = deleteEntry,
                .mkdir = mkdir,
                .rmdir = rmdir,
                .rmdir_recursive = if (comptime @hasDecl(Ops, "removeDirRecursive")) rmdirRecursive else null,
                .copy_entry = if (comptime @hasDecl(Ops, "copyFileAtomic")) copyEntry else null,
                .storage_space = if (comptime @hasDecl(Ops, "queryStorageSpace")) storageSpace else null,
                .count_dir = if (comptime @hasDecl(Ops, "countDirEntries")) countDir else null,
            };
        }

        fn selfOf(ctx: ?*anyopaque) FileError!*Self {
            return @ptrCast(@alignCast(ctx orelse return error.SdNotMounted));
        }

        const Bound = struct { vol: VolPtr, io: BlockIo };

        fn boundOf(ctx: ?*anyopaque) FileError!Bound {
            const self = try selfOf(ctx);
            const vol = self.vol orelse return error.SdNotMounted;
            const io = self.block_io orelse return error.SdNotMounted;
            if (!io.isCardInserted(io.ptr)) return error.SdNotMounted;
            return .{ .vol = vol, .io = io };
        }

        fn listDir(ctx: ?*anyopaque, dir_path: []const u8, out: []FileEntry) FileError!usize {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            const n = @min(out.len, self.items.len);
            const got = Ops.listDirEntries(b.vol, b.io, dir_path, self.items[0..n], .name) catch |err| return mapErr(err);
            for (got, 0..) |*it, i| {
                var fe = FileEntry.init(it.name(), it.size_bytes, it.is_dir);
                if (comptime @hasField(Item, "mod_date")) fe.mod_date = it.mod_date;
                if (comptime @hasField(Item, "mod_time")) fe.mod_time = it.mod_time;
                out[i] = fe;
            }
            return got.len;
        }

        fn rename(ctx: ?*anyopaque, dir_path: []const u8, old_name: []const u8, new_name: []const u8) FileError!void {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            Ops.renameEntry(b.vol, b.io, dir_path, old_name, new_name) catch |err| return mapErr(err);
            self.notifyMutated();
        }

        fn move(ctx: ?*anyopaque, src_dir: []const u8, entry_name: []const u8, dst_dir: []const u8) FileError!void {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            Ops.moveEntry(b.vol, b.io, src_dir, entry_name, dst_dir) catch |err| return mapErr(err);
            self.notifyMutated();
        }

        fn mkdir(ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            Ops.createDir(b.vol, b.io, dir_path, folder_name) catch |err| return mapErr(err);
            self.notifyMutated();
        }

        fn rmdir(ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            Ops.removeEmptyDir(b.vol, b.io, dir_path, folder_name) catch |err| return mapErr(err);
            self.notifyMutated();
        }

        fn rmdirRecursive(ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            Ops.removeDirRecursive(b.vol, b.io, dir_path, folder_name) catch |err| return mapErr(err);
            self.notifyMutated();
        }

        fn copyEntry(ctx: ?*anyopaque, src_dir: []const u8, src_name: []const u8, dst_dir: []const u8, dst_name: []const u8) FileError!void {
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            Ops.copyFileAtomic(b.vol, b.io, src_dir, src_name, dst_dir, dst_name, &self.copy_scratch) catch |err| return mapErr(err);
            self.notifyMutated();
        }

        fn storageSpace(ctx: ?*anyopaque) FileError!hooks.StorageSpace {
            const b = try boundOf(ctx);
            const sp = Ops.queryStorageSpace(b.vol, b.io) catch |err| return mapErr(err);
            return .{ .free_bytes = sp.free_bytes, .total_bytes = sp.total_bytes };
        }

        fn countDir(ctx: ?*anyopaque, dir_path: []const u8) FileError!u16 {
            const b = try boundOf(ctx);
            return Ops.countDirEntries(b.vol, b.io, dir_path, hooks.max_dir_entries) catch |err| return mapErr(err);
        }

        fn deleteEntry(ctx: ?*anyopaque, dir_path: []const u8, entry_name: []const u8, is_dir: bool) FileError!void {
            if (is_dir) return rmdir(ctx, dir_path, entry_name);
            const self = try selfOf(ctx);
            const b = try boundOf(ctx);
            if (comptime @hasDecl(Ops, "deleteFile")) {
                Ops.deleteFile(b.vol, b.io, dir_path, entry_name) catch |err| return mapErr(err);
                self.notifyMutated();
                return;
            }
            return error.Unsupported;
        }
    };
}

fn mapErr(err: anyerror) FileError {
    return switch (err) {
        error.WriteProtected => error.ReadOnly,
        error.AlreadyExists => error.NameExists,
        error.DirectoryNotEmpty => error.DirNotEmpty,
        error.InvalidFileName, error.InvalidPath, error.InvalidMove => error.InvalidName,
        error.NotFound, error.NotADirectory => error.NotFound,
        error.DiskFull, error.DirectoryFull => error.DiskFull,
        else => error.IoFailed,
    };
}

const MockIo = struct {
    ptr: *anyopaque,
    isCardInserted: *const fn (ptr: *anyopaque) bool,
};

const MockItem = struct {
    name_buf: [16]u8 = @splat(0),
    name_len: u8 = 0,
    size_bytes: u32 = 0,
    is_dir: bool = false,

    fn name(self: *const MockItem) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

const MockVol = struct {
    io: MockIo,
    inserted: bool = true,
    fail_with: ?anyerror = null,
    calls: u32 = 0,
    rmdir_calls: u32 = 0,

    fn cardInserted(ptr: *anyopaque) bool {
        const self: *MockVol = @ptrCast(@alignCast(ptr));
        return self.inserted;
    }

    fn step(self: *MockVol) MockOps.Error!void {
        self.calls += 1;
        if (self.fail_with) |e| return @errorCast(e);
    }
};

const MockOps = struct {
    const Error = error{ WriteProtected, AlreadyExists, DirectoryNotEmpty, InvalidFileName, NotFound, DiskFull };
    const Sort = enum { name, size, kind };

    pub fn listDirEntries(vol: *MockVol, _: MockIo, dir_path: []const u8, out: []MockItem, _: Sort) Error![]MockItem {
        try vol.step();
        if (!std.mem.eql(u8, dir_path, "/")) return error.NotFound;
        const names = [_][]const u8{ "BOOKS", "Dune.epub", "Song.m4a" };
        const n = @min(out.len, names.len);
        for (names[0..n], 0..) |nm, i| {
            out[i] = .{ .name_len = @intCast(nm.len), .size_bytes = 1000, .is_dir = i == 0 };
            @memcpy(out[i].name_buf[0..nm.len], nm);
        }
        return out[0..n];
    }
    pub fn renameEntry(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8, _: []const u8) Error!void {
        try vol.step();
    }
    pub fn moveEntry(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8, _: []const u8) Error!void {
        try vol.step();
    }
    pub fn createDir(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8) Error!void {
        try vol.step();
    }
    pub fn removeEmptyDir(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8) Error!void {
        vol.rmdir_calls += 1;
        try vol.step();
    }
};

test "sd_backend bridges SdFileOps-shaped ops onto FileOpsHook with honest error mapping" {
    const Bridge = SdFileOpsBackend(MockOps);
    var vol = MockVol{ .io = undefined };
    vol.io = .{ .ptr = &vol, .isCardInserted = MockVol.cardInserted };
    var bridge: Bridge = .{};
    const h = bridge.hook();
    var out: [4]FileEntry = undefined;

    // Unbound volume and pulled card both report SD NOT MOUNTED without touching the ops.
    try std.testing.expectError(error.SdNotMounted, h.list_dir.?(h.ctx, "/", &out));
    bridge.bind(&vol, vol.io);
    vol.inserted = false;
    try std.testing.expectError(error.SdNotMounted, h.mkdir.?(h.ctx, "/", "NEW"));
    try std.testing.expectEqual(@as(u32, 0), vol.calls);
    vol.inserted = true;

    // Listing converts names, sizes, and extension kinds (directories zero-sized).
    try std.testing.expectEqual(@as(usize, 3), try h.list_dir.?(h.ctx, "/", &out));
    try std.testing.expect(out[0].is_dir and out[0].size_bytes == 0);
    try std.testing.expectEqual(hooks.EntryKind.book, out[1].kind);
    try std.testing.expectEqual(hooks.FileKind.audio, hooks.FileKind.fromEntryKind(out[2].kind));
    try std.testing.expectError(error.NotFound, h.list_dir.?(h.ctx, "/MISSING", &out));

    // Directory delete routes to removeEmptyDir; file delete is honestly unsupported.
    try h.delete_entry.?(h.ctx, "/", "BOOKS", true);
    try std.testing.expectEqual(@as(u32, 1), vol.rmdir_calls);
    try std.testing.expectError(error.Unsupported, h.delete_entry.?(h.ctx, "/", "Dune.epub", false));

    const cases = [_]struct { in: anyerror, out: FileError }{
        .{ .in = error.WriteProtected, .out = error.ReadOnly },
        .{ .in = error.AlreadyExists, .out = error.NameExists },
        .{ .in = error.DirectoryNotEmpty, .out = error.DirNotEmpty },
        .{ .in = error.InvalidFileName, .out = error.InvalidName },
        .{ .in = error.DiskFull, .out = error.DiskFull },
    };
    for (cases) |c| {
        vol.fail_with = c.in;
        try std.testing.expectError(c.out, h.rename.?(h.ctx, "/", "a", "b"));
        try std.testing.expectError(c.out, h.move.?(h.ctx, "/", "a", "/BOOKS"));
        try std.testing.expectError(c.out, h.rmdir.?(h.ctx, "/", "a"));
    }
    vol.fail_with = null;

    // End-to-end: FilesApp lists the bridged volume, and unbind detaches cleanly.
    var app = hooks.FilesApp.init();
    app.attachFsBackend(bridge.hook());
    app.onEnter();
    try std.testing.expect(app.sd_mounted);
    try std.testing.expectEqual(@as(usize, 3), app.entry_count);

    bridge.unbind();
    app.refreshDir(true);
    try std.testing.expect(!app.sd_mounted);
    try std.testing.expectEqual(@as(usize, 0), app.entry_count);
}

test "sd_backend auto-wires optional removeDirRecursive, copyFileAtomic, queryStorageSpace, countDirEntries, and mod timestamps" {
    const RichItem = struct {
        name_buf: [16]u8 = @splat(0),
        name_len: u8 = 0,
        size_bytes: u32 = 0,
        mod_date: u16 = 0,
        mod_time: u16 = 0,
        is_dir: bool = false,
        fn name(self: *const @This()) []const u8 {
            return self.name_buf[0..self.name_len];
        }
    };
    const RichOps = struct {
        const Error = MockOps.Error;
        const Sort = MockOps.Sort;
        const Space = struct { free_bytes: u64, total_bytes: u64 };
        pub fn listDirEntries(vol: *MockVol, _: MockIo, _: []const u8, out: []RichItem, _: Sort) Error![]RichItem {
            try vol.step();
            out[0] = .{ .name_len = 5, .size_bytes = 0, .mod_date = ((2026 - 1980) << 9) | (4 << 5) | 12, .mod_time = (10 << 11), .is_dir = true };
            @memcpy(out[0].name_buf[0..5], "BOOKS");
            return out[0..1];
        }
        pub fn renameEntry(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8, _: []const u8) Error!void {
            try vol.step();
        }
        pub fn moveEntry(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8, _: []const u8) Error!void {
            try vol.step();
        }
        pub fn createDir(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8) Error!void {
            try vol.step();
        }
        pub fn removeEmptyDir(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8) Error!void {
            try vol.step();
        }
        pub fn removeDirRecursive(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8) Error!void {
            vol.rmdir_calls += 1;
            try vol.step();
        }
        pub fn copyFileAtomic(vol: *MockVol, _: MockIo, _: []const u8, _: []const u8, _: []const u8, _: []const u8, scratch: []u8) Error!void {
            if (scratch.len == 0) return error.DiskFull;
            try vol.step();
        }
        pub fn queryStorageSpace(vol: *MockVol, _: MockIo) Error!Space {
            try vol.step();
            return .{ .free_bytes = 1024, .total_bytes = 4096 };
        }
        pub fn countDirEntries(vol: *MockVol, _: MockIo, _: []const u8, _: u16) Error!u16 {
            try vol.step();
            return 7;
        }
    };

    const Bridge = SdFileOpsBackend(RichOps);
    var vol = MockVol{ .io = undefined };
    vol.io = .{ .ptr = &vol, .isCardInserted = MockVol.cardInserted };
    var bridge: Bridge = .{};
    bridge.bind(&vol, vol.io);
    const h = bridge.hook();

    try std.testing.expect(h.rmdir_recursive != null);
    try std.testing.expect(h.copy_entry != null);
    try std.testing.expect(h.storage_space != null);
    try std.testing.expect(h.count_dir != null);

    var out: [2]FileEntry = undefined;
    try std.testing.expectEqual(@as(usize, 1), try h.list_dir.?(h.ctx, "/", &out));
    try std.testing.expectEqual(@as(u16, ((2026 - 1980) << 9) | (4 << 5) | 12), out[0].mod_date);
    try std.testing.expectEqual(@as(u16, 7), try h.count_dir.?(h.ctx, "/BOOKS"));
    const sp = try h.storage_space.?(h.ctx);
    try std.testing.expectEqual(@as(u64, 1024), sp.free_bytes);
    try h.copy_entry.?(h.ctx, "/", "a.txt", "/BOOKS", "a.txt");
    try h.rmdir_recursive.?(h.ctx, "/", "BOOKS");
    try std.testing.expectEqual(@as(u32, 1), vol.rmdir_calls);
}
