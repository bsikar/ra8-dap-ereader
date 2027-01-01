//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Public entry point & zero-heap filesystem/navigation hooks for the
//! editorial E-Ink File Explorer app (`app_id = "files"`,
//! `display_name = "Files"`).

const std = @import("std");

pub const max_name_len: usize = 64;
pub const max_path_len: usize = 128;
pub const max_dir_entries: usize = 512;
pub const max_move_targets: usize = 16;

pub const EntryKind = enum(u8) {
    dir,
    book,
    audio,
    image,
    app_pkg,
    other,

    /// Classifies an entry by `is_dir` and case-insensitive file extension.
    pub fn classify(entry_name: []const u8, is_dir: bool) EntryKind {
        if (is_dir) return .dir;
        const dot_idx = std.mem.lastIndexOfScalar(u8, entry_name, '.') orelse return .other;
        if (dot_idx + 1 >= entry_name.len) return .other;
        const ext = entry_name[dot_idx + 1 ..];
        if (extIn(ext, &.{ "epub", "cbz", "rbook", "txt", "pdf", "djvu" })) return .book;
        if (extIn(ext, &.{ "wav", "flac", "mp3", "aif", "aiff", "dsf", "dff", "ogg", "opus", "aac", "alac", "m4a", "m4b", "m3u", "m3u8", "cue" })) return .audio;
        if (extIn(ext, &.{ "pgm", "ppm", "bmp", "png", "jpg", "jpeg", "gif" })) return .image;
        if (eqlIgnoreCase(ext, "fwapp")) {
            return .app_pkg;
        }
        return .other;
    }

    pub fn label(self: EntryKind) []const u8 {
        return switch (self) {
            .dir => "DIR",
            .book => "BOOK",
            .audio => "AUDIO",
            .image => "IMAGE",
            .app_pkg => "APP",
            .other => "FILE",
        };
    }

    /// Canonical app route for each supported file kind.
    pub fn targetAppId(self: EntryKind) ?[]const u8 {
        return switch (self) {
            .book => "reader",
            .audio => "dap",
            .image => "camera",
            .app_pkg => "launcher",
            .dir, .other => null,
        };
    }
};

/// Open-target category passed to `OpenFileHook` (book -> Reader, audio -> DAP,
/// image -> Gallery; `.fwapp` packages and unknown files are `.other`).
pub const FileKind = enum(u8) {
    book,
    audio,
    image,
    other,

    pub fn fromEntryKind(kind: EntryKind) FileKind {
        return switch (kind) {
            .book => .book,
            .audio => .audio,
            .image => .image,
            .dir, .app_pkg, .other => .other,
        };
    }

    /// Classifies a file name by case-insensitive extension.
    pub fn classify(entry_name: []const u8) FileKind {
        return fromEntryKind(EntryKind.classify(entry_name, false));
    }
};

pub const StorageSpace = struct {
    free_bytes: u64 = 0,
    total_bytes: u64 = 0,
};

pub const FileEntry = struct {
    name_buf: [max_name_len]u8 = @splat(0),
    name_len: u8 = 0,
    size_bytes: u64 = 0,
    item_count: ?u16 = null,
    mod_date: u16 = 0,
    mod_time: u16 = 0,
    is_dir: bool = false,
    kind: EntryKind = .other,

    pub fn init(entry_name: []const u8, size_bytes: u64, is_dir: bool) FileEntry {
        return initWithKind(entry_name, size_bytes, is_dir, EntryKind.classify(entry_name, is_dir));
    }

    pub fn initWithKind(entry_name: []const u8, size_bytes: u64, is_dir: bool, kind: EntryKind) FileEntry {
        var e: FileEntry = .{
            .size_bytes = if (is_dir) 0 else size_bytes,
            .is_dir = is_dir,
            .kind = if (is_dir) .dir else kind,
        };
        const n = @min(entry_name.len, max_name_len);
        @memcpy(e.name_buf[0..n], entry_name[0..n]);
        e.name_len = @intCast(n);
        return e;
    }

    pub fn initWithMeta(
        entry_name: []const u8,
        size_bytes: u64,
        is_dir: bool,
        item_count: ?u16,
        mod_date: u16,
        mod_time: u16,
    ) FileEntry {
        var e = init(entry_name, size_bytes, is_dir);
        e.item_count = if (is_dir) item_count else null;
        e.mod_date = mod_date;
        e.mod_time = mod_time;
        return e;
    }

    pub fn name(self: *const FileEntry) []const u8 {
        return self.name_buf[0..self.name_len];
    }
};

pub const FileError = error{
    SdNotMounted,
    NameExists,
    DirNotEmpty,
    InvalidName,
    NotFound,
    ReadOnly,
    DiskFull,
    IoFailed,
    Unsupported,
};

/// Zero-heap filesystem operations hook injected by the board/OS layer.
pub const FileOpsHook = struct {
    ctx: ?*anyopaque = null,
    list_dir: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8, out: []FileEntry) FileError!usize = null,
    rename: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8, old_name: []const u8, new_name: []const u8) FileError!void = null,
    move: ?*const fn (ctx: ?*anyopaque, src_dir: []const u8, entry_name: []const u8, dst_dir: []const u8) FileError!void = null,
    delete_entry: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8, entry_name: []const u8, is_dir: bool) FileError!void = null,
    mkdir: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void = null,
    rmdir: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void = null,
    rmdir_recursive: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8, folder_name: []const u8) FileError!void = null,
    copy_entry: ?*const fn (ctx: ?*anyopaque, src_dir: []const u8, src_name: []const u8, dst_dir: []const u8, dst_name: []const u8) FileError!void = null,
    storage_space: ?*const fn (ctx: ?*anyopaque) FileError!StorageSpace = null,
    count_dir: ?*const fn (ctx: ?*anyopaque, dir_path: []const u8) FileError!u16 = null,
};

pub const FsBackend = FileOpsHook;

/// Fired when the user opens a file. `path` is the absolute normalized path
/// (e.g. `/BOOKS/Dune.epub`), valid only for the duration of the call.
/// Return `true` if the target app accepted it ("OPENED" toast), `false` fo
/// "CANNOT OPEN". Unbound (`open_fn == null`) always reports "CANNOT OPEN".
pub const OpenFileHook = struct {
    ctx: ?*anyopaque = null,
    open_fn: ?*const fn (ctx: ?*anyopaque, kind: FileKind, path: []const u8) bool = null,
};

/// Returns control to the Home Launcher when BACK is tapped.
pub const LaunchHomeHook = struct {
    ctx: ?*anyopaque = null,
    go_home: ?*const fn (ctx: ?*anyopaque) void = null,
};

pub const TextInputPurpose = enum(u8) {
    new_folder,
    rename_entry,
    search,
};

/// Optional external keyboard callback so `ui_gfx/keyboard.zig` can bind cleanly.
pub const TextInputHook = struct {
    ctx: ?*anyopaque = null,
    requestTextInput: ?*const fn (
        ctx: ?*anyopaque,
        purpose: TextInputPurpose,
        initial_text: []const u8,
        max_len: usize,
    ) bool = null,
};

pub const OptimizeError = error{
    NotSupported,
    SdNotMounted,
    LowSpace,
    VerificationFailed,
    IoError,
    BackendUnavailable,
};

pub const OptimizeReport = struct {
    saved_bytes: u64 = 0,
    original_bytes: u64 = 0,
    optimized_bytes: u64 = 0,
    pages: u32 = 0,
};

/// Pluggable `.EPUB`/`.CBZ` -> 4-bit `.RBOOK` optimizer hook.
/// Invoked strictly after explicit user confirmation in `ModalState.optimize_confirm`.
pub const OptimizeFileHook = struct {
    ctx: ?*anyopaque = null,
    optimize_fn: *const fn (ctx: ?*anyopaque, abs_path: []const u8) OptimizeError!OptimizeReport,
    optimize_keep_fn: ?*const fn (ctx: ?*anyopaque, abs_path: []const u8) OptimizeError!OptimizeReport = null,
};

/// Returns true iff `entry_name` ends with `.epub` or `.cbz` (case-insensitive).
pub fn isOptimizableExt(entry_name: []const u8) bool {
    const dot_idx = std.mem.lastIndexOfScalar(u8, entry_name, '.') orelse return false;
    if (dot_idx == 0 or dot_idx + 1 >= entry_name.len) return false;
    const ext = entry_name[dot_idx + 1 ..];
    return extIn(ext, &.{ "epub", "cbz" });
}

fn toLowerAscii(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn extIn(ext: []const u8, comptime list: []const []const u8) bool {
    inline for (list) |cand| {
        if (eqlIgnoreCase(ext, cand)) return true;
    }
    return false;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (toLowerAscii(ca) != toLowerAscii(cb)) return false;
    }
    return true;
}

pub fn compareNamesIgnoreCase(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (0..n) |i| {
        const ca = toLowerAscii(a[i]);
        const cb = toLowerAscii(b[i]);
        if (ca < cb) return .lt;
        if (ca > cb) return .gt;
    }
    if (a.len < b.len) return .lt;
    if (a.len > b.len) return .gt;
    return .eq;
}

pub fn isValidEntryName(candidate: []const u8) bool {
    if (candidate.len == 0 or candidate.len > max_name_len) return false;
    if (std.mem.eql(u8, candidate, ".") or std.mem.eql(u8, candidate, "..")) return false;
    for (candidate) |ch| {
        if (ch < 0x20 or ch > 0x7E) return false;
        if (ch == '/' or ch == '\\' or ch == ':' or ch == '*' or ch == '?' or ch == '"' or ch == '<' or ch == '>' or ch == '|') {
            return false;
        }
    }
    return true;
}

pub fn normalizePath(raw: []const u8, out: *[max_path_len]u8) []const u8 {
    var len: usize = 0;
    out[0] = '/';
    len = 1;
    var i: usize = 0;
    while (i < raw.len and len < max_path_len) {
        while (i < raw.len and raw[i] == '/') : (i += 1) {}
        if (i >= raw.len) break;
        const start = i;
        while (i < raw.len and raw[i] != '/') : (i += 1) {}
        const seg = raw[start..i];
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (len > 1) {
                var k: usize = len - 1;
                while (k > 0 and out[k] != '/') : (k -= 1) {}
                len = if (k == 0) 1 else k;
            }
            continue;
        }
        if (len > 1) {
            if (len >= max_path_len) break;
            out[len] = '/';
            len += 1;
        }
        const copy_n = @min(seg.len, max_path_len - len);
        @memcpy(out[len..][0..copy_n], seg[0..copy_n]);
        len += copy_n;
    }
    return out[0..len];
}

pub fn joinPath(dir_path: []const u8, child_name: []const u8, out: *[max_path_len]u8) []const u8 {
    var norm_dir: [max_path_len]u8 = undefined;
    const base = normalizePath(dir_path, &norm_dir);
    var len: usize = base.len;
    @memcpy(out[0..len], base);
    if (child_name.len == 0) return out[0..len];
    if (!(len == 1 and out[0] == '/')) {
        if (len < max_path_len) {
            out[len] = '/';
            len += 1;
        }
    }
    const copy_n = @min(child_name.len, max_path_len - len);
    @memcpy(out[len..][0..copy_n], child_name[0..copy_n]);
    len += copy_n;
    return out[0..len];
}

pub fn parentPath(dir_path: []const u8, out: *[max_path_len]u8) []const u8 {
    const norm = normalizePath(dir_path, out);
    if (norm.len <= 1) return out[0..1];
    var k: usize = norm.len - 1;
    while (k > 0 and norm[k] != '/') : (k -= 1) {}
    return if (k == 0) out[0..1] else out[0..k];
}

/// Local human-readable byte size formatter (swappable with `ui_gfx/fmt.zig`).
pub fn formatSize(buf: []u8, size_bytes: u64, is_dir: bool) []const u8 {
    if (is_dir) return "DIR";
    if (size_bytes < 1024) {
        return std.fmt.bufPrint(buf, "{d} B", .{size_bytes}) catch "0 B";
    } else if (size_bytes < 1024 * 1024) {
        const kib = (size_bytes + 512) / 1024;
        return std.fmt.bufPrint(buf, "{d} KiB", .{kib}) catch "1 KiB";
    } else if (size_bytes < 1024 * 1024 * 1024) {
        const mib_tenths = (size_bytes * 10 + (512 * 1024)) / (1024 * 1024);
        return std.fmt.bufPrint(buf, "{d}.{d} MiB", .{ mib_tenths / 10, mib_tenths % 10 }) catch "1.0 MiB";
    } else {
        const gib_tenths = (size_bytes * 10 + (512 * 1024 * 1024)) / (1024 * 1024 * 1024);
        return std.fmt.bufPrint(buf, "{d}.{d} GiB", .{ gib_tenths / 10, gib_tenths % 10 }) catch "1.0 GiB";
    }
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |i| {
        if (eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Formats a FAT32 packed write date (`YYYY-MM-DD`), returning `""` if unset/invalid.
pub fn formatModDate(buf: []u8, mod_date: u16) []const u8 {
    if (mod_date == 0) return "";
    const year: u32 = 1980 + @as(u32, (mod_date >> 9) & 0x7F);
    const month: u32 = (mod_date >> 5) & 0x0F;
    const day: u32 = mod_date & 0x1F;
    if (month < 1 or month > 12 or day < 1 or day > 31) return "";
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day }) catch "";
}

/// Formats a FAT32 packed write date & time (`YYYY-MM-DD HH:MM`), returning `""` if unset.
pub fn formatModDateTime(buf: []u8, mod_date: u16, mod_time: u16) []const u8 {
    if (mod_date == 0) return "";
    const year: u32 = 1980 + @as(u32, (mod_date >> 9) & 0x7F);
    const month: u32 = (mod_date >> 5) & 0x0F;
    const day: u32 = mod_date & 0x1F;
    if (month < 1 or month > 12 or day < 1 or day > 31) return "";
    const hour: u32 = (mod_time >> 11) & 0x1F;
    const minute: u32 = (mod_time >> 5) & 0x3F;
    if (hour > 23 or minute > 59) return formatModDate(buf, mod_date);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ year, month, day, hour, minute }) catch "";
}

/// Formats SD free / total capacity (e.g., `"18.4 GiB free / 64.0 GiB"`).
pub fn formatStorageSpace(buf: []u8, free_bytes: u64, total_bytes: u64) []const u8 {
    var f_buf: [24]u8 = undefined;
    var t_buf: [24]u8 = undefined;
    const f_str = formatSize(&f_buf, free_bytes, false);
    const t_str = formatSize(&t_buf, total_bytes, false);
    return std.fmt.bufPrint(buf, "{s} free / {s}", .{ f_str, t_str }) catch "";
}

pub const app = @import("app.zig");
pub const bulk = @import("bulk.zig");
pub const features = @import("features.zig");
pub const layout = @import("layout.zig");
pub const interaction = @import("interaction.zig");
pub const render = @import("render.zig");
pub const render_modals = @import("render_modals.zig");
pub const os_adapter = @import("os_adapter.zig");
pub const sd_backend = @import("sd_backend.zig");

pub const FilesApp = app.FilesApp;
pub const SortMode = app.SortMode;
pub const QuickJump = app.QuickJump;
pub const ModalState = app.ModalState;
pub const ToastNotice = app.ToastNotice;
pub const RefreshHint = app.RefreshHint;
pub const Action = app.Action;
pub const MoveTarget = app.MoveTarget;
pub const TypeFilter = features.TypeFilter;
pub const ClipboardOp = features.ClipboardOp;
pub const ClipboardItem = features.ClipboardItem;
pub const ClipboardState = features.ClipboardState;
pub const SearchResult = features.SearchResult;

pub const Layout = layout.Layout;
pub const RowLayout = layout.RowLayout;

pub const TouchController = interaction.TouchController;
pub const TouchKind = interaction.TouchKind;
pub const TouchInput = interaction.TouchInput;
pub const HitResult = interaction.HitResult;

pub const Renderer = render.Renderer;
pub const RenderStats = render.RenderStats;
pub const draw = render.draw;
pub const formatEllipsis = render.formatEllipsis;

pub const Adapter = os_adapter.Adapter;
pub const SdFileOpsBackend = sd_backend.SdFileOpsBackend;

test {
    std.testing.refAllDecls(@This());
}

test "FileKind classifies book, audio, image, and other extensions case-insensitively" {
    for ([_][]const u8{ "a.epub", "b.CBZ", "c.txt", "d.PDF" }) |nm| {
        try std.testing.expectEqual(FileKind.book, FileKind.classify(nm));
    }
    for ([_][]const u8{ "a.mp3", "b.FLAC", "c.wav", "d.OGG", "e.aac", "f.M4A" }) |nm| {
        try std.testing.expectEqual(FileKind.audio, FileKind.classify(nm));
    }
    for ([_][]const u8{ "a.bmp", "b.PNG", "c.jpg", "d.JPEG", "e.gif" }) |nm| {
        try std.testing.expectEqual(FileKind.image, FileKind.classify(nm));
    }
    for ([_][]const u8{ "notes.bin", "README", "chess.fwapp", "trailing." }) |nm| {
        try std.testing.expectEqual(FileKind.other, FileKind.classify(nm));
    }
}

test "isOptimizableExt matches .epub and .cbz case-insensitively and rejects others" {
    for ([_][]const u8{ "dune.epub", "DUNE.EPUB", "Manga.Cbz", "vol01.CBZ", "a.EpUb" }) |nm| {
        try std.testing.expect(isOptimizableExt(nm));
    }
    for ([_][]const u8{ "", ".epub", ".cbz", "book.rbook", "book.RBOOK", "notes.txt", "doc.pdf", "track.flac", "photo.jpg", "BOOKS", "trailing." }) |nm| {
        try std.testing.expect(!isOptimizableExt(nm));
    }
}

test "EntryKind.classify recognizes DSD, ALAC, M4B, M3U8, AIFF, and CUE as audio (RA8FW-2351)" {
    for ([_][]const u8{ "a.dsf", "b.DFF", "c.m4b", "d.alac", "e.opus", "f.ogg", "g.m3u8", "h.cue", "i.aiff" }) |nm| {
        try std.testing.expectEqual(EntryKind.audio, EntryKind.classify(nm, false));
    }
}
