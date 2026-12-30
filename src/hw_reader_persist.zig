//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap freestanding Reader state persistence coordinator (`RA8FW-2396`, `RA8FW-2515`):
//! - Preserves & syncs active bookmarks into `/STATE/DEVICE.JSN` (never wiped on page turn)
//! - Persists & restores `ReaderSettings` (`/STATE/RSET.JSN`), full `AnnotationManager`
//!   bookmarks/highlights/notes (`/STATE/ANNOTS.JSN`), multi-book reading positions up to
//!   128 books (`/STATE/POSITS.JSN`), `ReadingStats` (`/STATE/STATS.JSN`), and Library
//!   collections/memberships (`/STATE/COLS.JSN`)
//! - Restores unified frontlight state from `/STATE/DEVICE.JSN` (`fl`) and supports
//!   optional `auto_open_last_book` resume on boot
//! - Uses Wyhash change tracking so unchanged sidecars incur zero extra SD writes.

const std = @import("std");
const board = @import("board");

pub const file_reader_settings: []const u8 = "RSET.JSN";
pub const path_reader_settings: []const u8 = "/STATE/RSET.JSN";
pub const file_annotations: []const u8 = "ANNOTS.JSN";
pub const path_annotations: []const u8 = "/STATE/ANNOTS.JSN";
pub const file_positions: []const u8 = "POSITS.JSN";
pub const path_positions: []const u8 = "/STATE/POSITS.JSN";
pub const file_stats: []const u8 = "STATS.JSN";
pub const path_stats: []const u8 = "/STATE/STATS.JSN";
pub const file_collections: []const u8 = "COLS.JSN";
pub const path_collections: []const u8 = "/STATE/COLS.JSN";

pub const schema_version: u16 = 1;
pub const max_sidecar_io_bytes: usize = 16 * 1024;

pub const PersistError = board.device_state.StateError;

/// Change-tracking signatures and dirty flags for debounced Reader sidecar persistence.
pub const PersistTracker = struct {
    sig_settings: u64 = 0,
    sig_annots: u64 = 0,
    sig_positions: u64 = 0,
    sig_stats: u64 = 0,
    sig_collections: u64 = 0,
    dirty_settings: bool = false,
    dirty_annots: bool = false,
    dirty_positions: bool = false,
    dirty_stats: bool = false,
    dirty_collections: bool = false,
    annots_synced: bool = false,
    sidecar_flushes: u32 = 0,

    pub fn reset(self: *PersistTracker) void {
        self.* = .{};
    }

    pub fn anyDirty(self: *const PersistTracker) bool {
        return self.dirty_settings or self.dirty_annots or self.dirty_positions or self.dirty_stats or self.dirty_collections;
    }
};

/// Shared static `.bss` JSON I/O buffer (zero DTCM stack pressure on Cortex-M85).
const ParsedColSlot = struct { active: bool = false, name_buf: [32]u8 = @splat(0), name_len: u8 = 0 };
var sidecar_io_buf: [max_sidecar_io_bytes]u8 = undefined;
var parsed_positions_scratch: [128]PositionWire = undefined;
var parsed_masks_scratch: [128]CollectionMaskWire = undefined;
var parsed_cols_scratch: [32]ParsedColSlot = undefined;

pub const PositionWire = struct {
    book_id: u32 = 0,
    chapter_index: u16 = 0,
    page_index: u32 = 0,
    scroll_y_px: u32 = 0,
    progress_permille: u16 = 0,
    timestamp_s: u64 = 0,
};

pub const CollectionMaskWire = struct {
    book_id: u32 = 0,
    mask: u32 = 0,
};

/// Encodes multi-book saved reading positions into compact RFC 8259 JSON (`/STATE/POSITS.JSN`).
pub noinline fn encodePositionsJson(positions: anytype, out: []u8) PersistError![]const u8 {
    var pos: usize = 0;
    pos = try appendStr(out, pos, "{\"v\":");
    pos = try appendU64(out, pos, schema_version);
    pos = try appendStr(out, pos, ",\"p\":[");
    var written: usize = 0;
    for (positions) |item| {
        if (item.book_id == 0) continue;
        if (written > 0) pos = try appendStr(out, pos, ",");
        pos = try ds.appendKvU64(out, pos, "{\"id\":", item.book_id);
        pos = try ds.appendKvU64(out, pos, ",\"ch\":", item.chapter_index);
        pos = try ds.appendKvU64(out, pos, ",\"pg\":", item.page_index);
        pos = try ds.appendKvU64(out, pos, ",\"pm\":", item.progress_permille);
        if (item.scroll_y_px > 0) pos = try ds.appendKvU64(out, pos, ",\"sy\":", item.scroll_y_px);
        pos = try ds.appendKvU64(out, pos, ",\"ts\":", item.timestamp_s);
        pos = try appendStr(out, pos, "}");
        written += 1;
    }
    pos = try appendStr(out, pos, "]}");
    return out[0..pos];
}

/// Decodes `/STATE/POSITS.JSN` into `out_positions`, returning the number of parsed records.
pub noinline fn decodePositionsJson(data: []const u8, out_positions: []PositionWire) PersistError!usize {
    const trimmed = std.mem.trim(u8, data, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return error.InvalidJson;
    const ver = parseJsonU32(trimmed, "v") orelse return error.InvalidJson;
    if (ver != schema_version) return error.UnsupportedVersion;
    const arr = (try extractJsonArray(trimmed, "p")) orelse return error.InvalidJson;
    var cur: usize = 0;
    var count: usize = 0;
    while (nextJsonObject(arr, &cur)) |obj| {
        if (count >= out_positions.len) break;
        const ch = parseJsonU32(obj, "ch") orelse return error.InvalidJson;
        const pm = parseJsonU32(obj, "pm") orelse return error.InvalidJson;
        if (ch > std.math.maxInt(u16) or pm > 1000) return error.CorruptState;
        out_positions[count] = .{
            .book_id = parseJsonU32(obj, "id") orelse return error.InvalidJson,
            .chapter_index = @intCast(ch),
            .page_index = parseJsonU32(obj, "pg") orelse return error.InvalidJson,
            .scroll_y_px = parseJsonU32(obj, "sy") orelse 0,
            .progress_permille = @intCast(pm),
            .timestamp_s = parseJsonU64(obj, "ts") orelse return error.InvalidJson,
        };
        count += 1;
    }
    if (!isOnlyWsAndCommas(arr[cur..])) return error.InvalidJson;
    return count;
}

/// Encodes Library collections and per-book collection bitmasks into RFC 8259 JSON (`/STATE/COLS.JSN`).
pub noinline fn encodeCollectionsJson(shelf: anytype, out: []u8) PersistError![]const u8 {
    var pos: usize = 0;
    pos = try appendStr(out, pos, "{\"v\":");
    pos = try appendU64(out, pos, schema_version);
    pos = try appendStr(out, pos, ",\"c\":[");
    var c_written: usize = 0;
    for (shelf.collections) |col| {
        if (!col.active) continue;
        if (c_written > 0) pos = try appendStr(out, pos, ",");
        pos = try ds.appendKvU64(out, pos, "{\"id\":", col.id);
        pos = try ds.appendKvStr(out, pos, ",\"n\":\"", col.name());
        pos = try appendStr(out, pos, "}");
        c_written += 1;
    }
    pos = try appendStr(out, pos, "],\"m\":[");
    var m_written: usize = 0;
    for (shelf.books[0..shelf.book_count]) |b| {
        if (b.collection_mask == 0) continue;
        if (m_written > 0) pos = try appendStr(out, pos, ",");
        pos = try ds.appendKvU64(out, pos, "{\"id\":", b.id);
        pos = try ds.appendKvU64(out, pos, ",\"mk\":", b.collection_mask);
        pos = try appendStr(out, pos, "}");
        m_written += 1;
    }
    pos = try appendStr(out, pos, "]}");
    return out[0..pos];
}

/// Decodes `/STATE/COLS.JSN` and applies collections + memberships onto `shelf`.
pub noinline fn decodeCollectionsInto(data: []const u8, shelf: anytype) PersistError!void {
    const trimmed = std.mem.trim(u8, data, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return error.InvalidJson;
    const ver = parseJsonU32(trimmed, "v") orelse return error.InvalidJson;
    if (ver != schema_version) return error.UnsupportedVersion;

    const c_arr = (try extractJsonArray(trimmed, "c")) orelse return error.InvalidJson;
    const m_arr = (try extractJsonArray(trimmed, "m")) orelse return error.InvalidJson;

    @memset(std.mem.asBytes(&parsed_cols_scratch), 0);
    const parsed_cols = &parsed_cols_scratch;
    var c_cur: usize = 0;
    while (nextJsonObject(c_arr, &c_cur)) |obj| {
        const cid = parseJsonU32(obj, "id") orelse return error.InvalidJson;
        if (cid >= 32) return error.CorruptState;
        const raw_n = extractJsonStringRaw(obj, "n") orelse return error.InvalidJson;
        var slot = &parsed_cols[cid];
        const unesc = try unescapeJsonString(raw_n, &slot.name_buf);
        slot.name_len = @intCast(unesc.len);
        slot.active = slot.name_len > 0;
    }
    if (!isOnlyWsAndCommas(c_arr[c_cur..])) return error.InvalidJson;

    const parsed_masks = &parsed_masks_scratch;
    var m_count: usize = 0;
    var m_cur: usize = 0;
    while (nextJsonObject(m_arr, &m_cur)) |obj| {
        if (m_count >= parsed_masks.len) break;
        parsed_masks[m_count] = .{
            .book_id = parseJsonU32(obj, "id") orelse return error.InvalidJson,
            .mask = parseJsonU32(obj, "mk") orelse return error.InvalidJson,
        };
        m_count += 1;
    }
    if (!isOnlyWsAndCommas(m_arr[m_cur..])) return error.InvalidJson;

    var active_mask: u32 = 0;
    for (0..@min(shelf.collections.len, parsed_cols.len)) |i| {
        shelf.collections[i] = .{};
        if (parsed_cols[i].active) {
            shelf.collections[i].id = @intCast(i);
            shelf.collections[i].active = true;
            const n = @min(parsed_cols[i].name_len, shelf.collections[i].name_buf.len);
            @memcpy(shelf.collections[i].name_buf[0..n], parsed_cols[i].name_buf[0..n]);
            shelf.collections[i].name_len = @intCast(n);
            active_mask |= (@as(u32, 1) << @as(u5, @intCast(i)));
        }
    }
    for (shelf.books[0..shelf.book_count]) |*b| {
        b.collection_mask = 0;
    }
    for (parsed_masks[0..m_count]) |mw| {
        if (shelf.findBookMut(mw.book_id)) |book| {
            book.collection_mask = mw.mask & active_mask;
        }
    }
}

pub fn ReaderPersistOps(comptime Owner: type, comptime ReaderMod: type) type {
    return struct {
        const has_full_reader = (@hasField(ReaderMod.ReaderApp, "ctrl") and
            @hasField(@FieldType(ReaderMod.ReaderApp, "ctrl"), "settings") and
            @hasField(@FieldType(ReaderMod.ReaderApp, "ctrl"), "annotations") and
            @hasField(@FieldType(ReaderMod.ReaderApp, "ctrl"), "shelf") and
            @hasField(@FieldType(ReaderMod.ReaderApp, "ctrl"), "saved_positions") and
            @hasField(ReaderMod.ReaderApp, "stats"));

        const has_sd_rw = (@hasField(Owner, "sd_svc") and
            @hasDecl(@FieldType(Owner, "sd_svc"), "readFile") and
            @hasDecl(@FieldType(Owner, "sd_svc"), "writeFileAtomic"));

        noinline fn fnvMix(seed: u64, bytes: []const u8) u64 {
            var h = seed;
            for (bytes) |b| {
                h ^= @as(u64, b);
                h *%= 0x0000_0100_0000_01b3;
            }
            return h;
        }

        noinline fn fnvInt(seed: u64, val: u64) u64 {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, val, .little);
            return fnvMix(seed, &buf);
        }

        noinline fn sigSettings(app: *const ReaderMod.ReaderApp) u64 {
            if (!comptime has_full_reader) return 0;
            var copy = app.ctrl.settings;
            copy.dirty = false;
            return fnvMix(0x5253_4554, std.mem.asBytes(&copy));
        }

        noinline fn sigAnnotations(app: *const ReaderMod.ReaderApp) u64 {
            if (!comptime has_full_reader) return 0;
            const am = &app.ctrl.annotations;
            var h = fnvInt(fnvInt(fnvInt(0x414E_4E4F, am.bookmark_count), am.highlight_count), am.next_id);
            for (am.bookmarks[0..am.bookmark_count]) |bm| {
                h = fnvMix(fnvInt(fnvInt(fnvInt(h, bm.id), bm.book_id), bm.page_index), bm.label());
            }
            for (am.highlights[0..am.highlight_count]) |hl| {
                h = fnvMix(fnvMix(fnvInt(fnvInt(h, hl.id), @intFromEnum(hl.color)), hl.quote()), hl.note());
            }
            return h;
        }

        noinline fn sigPositions(app: *const ReaderMod.ReaderApp) u64 {
            if (!comptime has_full_reader) return 0;
            var h = fnvInt(0x504F_5353, app.ctrl.saved_position_count);
            for (app.ctrl.saved_positions[0..app.ctrl.saved_position_count]) |p| {
                h = fnvInt(fnvInt(fnvInt(fnvInt(fnvInt(h, p.book_id), p.chapter_index), p.page_index), p.scroll_y_px), p.progress_permille);
            }
            return h;
        }

        noinline fn sigStats(app: *const ReaderMod.ReaderApp) u64 {
            if (!comptime has_full_reader) return 0;
            const st = &app.stats;
            return fnvInt(fnvInt(fnvInt(fnvInt(0x5354_4154, st.daily_goal_minutes), st.total_seconds_read), st.total_pages_read), st.day_count);
        }

        noinline fn sigCollections(app: *const ReaderMod.ReaderApp) u64 {
            if (!comptime has_full_reader) return 0;
            const sh = &app.ctrl.shelf;
            var h: u64 = 0x434F_4C53;
            for (sh.collections) |col| {
                if (!col.active) continue;
                h = fnvMix(fnvInt(h, col.id), col.name());
            }
            for (sh.books[0..sh.book_count]) |b| {
                if (b.collection_mask != 0) h = fnvInt(fnvInt(h, b.id), b.collection_mask);
            }
            return h;
        }

        pub fn snapshotSignatures(tracker: *PersistTracker, app: *const ReaderMod.ReaderApp) void {
            if (!comptime has_full_reader) return;
            tracker.sig_settings = sigSettings(app);
            tracker.sig_annots = sigAnnotations(app);
            tracker.sig_positions = sigPositions(app);
            tracker.sig_stats = sigStats(app);
            tracker.sig_collections = sigCollections(app);
            tracker.dirty_settings = false;
            tracker.dirty_annots = false;
            tracker.dirty_positions = false;
            tracker.dirty_stats = false;
            tracker.dirty_collections = false;
        }

        pub fn updateDirtyFlags(tracker: *PersistTracker, app: *const ReaderMod.ReaderApp) bool {
            if (!comptime has_full_reader) return false;
            var urgent = false;
            const s_set = sigSettings(app);
            if (s_set != tracker.sig_settings) {
                tracker.dirty_settings = true;
                urgent = true;
            }
            const s_ann = sigAnnotations(app);
            if (s_ann != tracker.sig_annots) {
                tracker.dirty_annots = true;
                urgent = true;
            }
            const s_pos = sigPositions(app);
            if (s_pos != tracker.sig_positions) {
                tracker.dirty_positions = true;
            }
            const s_st = sigStats(app);
            if (s_st != tracker.sig_stats) {
                tracker.dirty_stats = true;
            }
            const s_col = sigCollections(app);
            if (s_col != tracker.sig_collections) {
                tracker.dirty_collections = true;
                urgent = true;
            }
            return urgent;
        }

        /// Handles `ReaderApp` state change notifications: preserves/syncs bookmarks, updates
        /// `/STATE/DEVICE.JSN`, tracks sidecar diffs, and flushes coalesced/urgent changes.
        pub noinline fn handleReaderStateChanged(
            self: *Owner,
            app: *const ReaderMod.ReaderApp,
            coalescer: anytype,
            now_ms: u64,
        ) void {
            if (!self.sd_svc.isMounted()) return;
            const book_id = app.ctrl.engine.book_id;
            const same_book = self.device_state.has_reader and self.device_state.reader.book_id_64 == book_id;
            const prev_page: u16 = if (same_book) self.device_state.reader.page_index else 0;
            var rec = if (same_book) self.device_state.reader else board.sd_storage.ReaderStateRecord{};
            rec.book_id_64 = book_id;
            rec.chapter_index = app.ctrl.engine.current_chapter;
            rec.page_index = @intCast(@min(app.ctrl.engine.current_page, std.math.maxInt(u16)));
            if (comptime @hasField(@TypeOf(app.ctrl.engine), "scroll_y_px")) {
                rec.scroll_y_px = app.ctrl.engine.scroll_y_px;
            }
            const ann_synced = if (comptime @hasField(Owner, "reader_persist")) self.reader_persist.annots_synced else false;
            syncBookmarksToRecord(&rec, app, @truncate(book_id), same_book, ann_synced);
            if (app.activeBookPath()) |p_act| rec.setActivePath(p_act);
            self.device_state.reader = rec;
            self.device_state.has_reader = true;
            const sidecar_urgent = if (comptime @hasField(Owner, "reader_persist"))
                updateDirtyFlags(&self.reader_persist, app)
            else
                false;
            const book_changed = coalescer.last_book_id != book_id;
            const first_turn_from_zero = !book_changed and prev_page == 0 and rec.page_index > 0;
            const is_suspended = if (@hasField(ReaderMod.ReaderApp, "suspended")) app.suspended else false;
            coalescer.last_book_id = book_id;
            const force = book_changed or first_turn_from_zero or is_suspended or sidecar_urgent;
            if (!coalescer.shouldFlush(now_ms, force)) return;
            _ = self.persistDeviceState();
            _ = flushDirtySidecars(self, app);
            if (self.settings_app_ptr) |sapp| self.applySettingsStorage(sapp);
        }

        /// Populates `rec.bookmarks` from `app.ctrl.annotations` without wiping existing bookmarks.
        pub fn syncBookmarksToRecord(
            rec: *board.device_state.ReaderStateRecord,
            app: *const ReaderMod.ReaderApp,
            book_id: u32,
            same_book: bool,
            annots_synced: bool,
        ) void {
            if (!comptime has_full_reader) return;
            const am = &app.ctrl.annotations;
            var count: u8 = 0;
            var tmp: [board.device_state.max_bookmarks]u16 = @splat(0);
            for (am.bookmarks[0..am.bookmark_count]) |bm| {
                if (bm.book_id != book_id) continue;
                if (count >= board.device_state.max_bookmarks) break;
                tmp[count] = @intCast(@min(bm.page_index, std.math.maxInt(u16)));
                count += 1;
            }
            if (count > 0 or annots_synced or !same_book) {
                rec.bookmarks = tmp;
                rec.bookmark_count = count;
            }
        }

        noinline fn saveSidecar(self: *Owner, fname: []const u8, data: []const u8) bool {
            if (!comptime has_sd_rw) return false;
            _ = self.sd_svc.writeFileAtomic(board.sd_storage.dir_state, fname, data) catch |err| {
                if (@hasDecl(Owner, "recordStorageWriteFailure")) self.recordStorageWriteFailure(err);
                return false;
            };
            if (comptime @hasField(Owner, "reader_persist")) self.reader_persist.sidecar_flushes +|= 1;
            return true;
        }

        noinline fn loadSidecar(self: *Owner, abs_path: []const u8) ?[]const u8 {
            if (!comptime has_sd_rw) return null;
            const n = self.sd_svc.readFile(abs_path, &sidecar_io_buf) catch return null;
            return sidecar_io_buf[0..n];
        }

        /// Flushes any dirty Reader sidecar JSON files atomically to `/STATE/`.
        pub noinline fn flushDirtySidecars(self: *Owner, app: *const ReaderMod.ReaderApp) bool {
            if (!comptime (has_full_reader and has_sd_rw and @hasField(Owner, "reader_persist"))) return false;
            if (!self.sd_svc.isMounted()) return false;
            var tr = &self.reader_persist;
            if (!tr.anyDirty()) return false;
            if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
            var wrote_any = false;

            if (tr.dirty_settings) {
                if (app.ctrl.settings.encode(&sidecar_io_buf)) |n| {
                    if (saveSidecar(self, file_reader_settings, sidecar_io_buf[0..n])) {
                        tr.sig_settings = sigSettings(app);
                        tr.dirty_settings = false;
                        wrote_any = true;
                    }
                } else |_| {}
            }
            if (tr.dirty_annots) {
                if (app.ctrl.annotations.serialize(&sidecar_io_buf)) |n| {
                    if (saveSidecar(self, file_annotations, sidecar_io_buf[0..n])) {
                        tr.sig_annots = sigAnnotations(app);
                        tr.dirty_annots = false;
                        tr.annots_synced = true;
                        wrote_any = true;
                    }
                } else |_| {}
            }
            if (tr.dirty_positions and app.ctrl.saved_position_count > 0) {
                if (encodePositionsJson(app.ctrl.saved_positions[0..app.ctrl.saved_position_count], &sidecar_io_buf)) |enc| {
                    if (saveSidecar(self, file_positions, enc)) {
                        tr.sig_positions = sigPositions(app);
                        tr.dirty_positions = false;
                        wrote_any = true;
                    }
                } else |_| {}
            }
            if (tr.dirty_stats) {
                if (app.stats.serialize(&sidecar_io_buf)) |n| {
                    if (saveSidecar(self, file_stats, sidecar_io_buf[0..n])) {
                        tr.sig_stats = sigStats(app);
                        tr.dirty_stats = false;
                        wrote_any = true;
                    }
                } else |_| {}
            }
            if (tr.dirty_collections) {
                if (encodeCollectionsJson(&app.ctrl.shelf, &sidecar_io_buf)) |enc| {
                    if (saveSidecar(self, file_collections, enc)) {
                        tr.sig_collections = sigCollections(app);
                        tr.dirty_collections = false;
                        wrote_any = true;
                    }
                } else |_| {}
            }
            return wrote_any;
        }

        /// Restores frontlight levels from `/STATE/DEVICE.JSN` into compositor, QuickShade, and auto controller.
        pub noinline fn restoreFrontlight(self: *Owner, runtime: anytype, launcher_app: anytype) void {
            if (!self.device_state.has_frontlight) return;
            const fl = self.device_state.frontlight;
            const cool_c: u8 = @min(fl.cool_pct, 100);
            const warm_c: u8 = @min(fl.warm_pct, 100);
            if (comptime @hasField(@TypeOf(runtime.*), "compositor")) {
                if (comptime @hasField(@TypeOf(runtime.compositor), "frontlight")) {
                    runtime.compositor.frontlight.cool = cool_c;
                    runtime.compositor.frontlight.warm = warm_c;
                    runtime.compositor.frontlight.enabled = fl.enabled;
                }
            }
            if (comptime @hasField(@TypeOf(launcher_app.*), "shade")) {
                if (comptime @hasField(@TypeOf(launcher_app.shade), "frontlight_cool_pct")) {
                    launcher_app.shade.frontlight_cool_pct = cool_c;
                    launcher_app.shade.frontlight_warm_pct = warm_c;
                }
            }
            if (comptime @hasField(Owner, "fl_ctrl")) {
                self.fl_ctrl.setEnabled(fl.enabled);
                self.fl_ctrl.setAutoEnabled(fl.auto_enabled);
                self.fl_ctrl.setBrightness(@max(cool_c, warm_c));
                const sum: u32 = @as(u32, cool_c) + @as(u32, warm_c);
                if (sum > 0) {
                    self.fl_ctrl.setWarmth(@intCast((@as(u32, warm_c) * 100) / sum));
                }
            }
        }

        /// Restores all Reader state AFTER library indexing so book positions & collections bind cleanly.
        pub noinline fn restoreAllReaderState(self: *Owner, reader_app: *ReaderMod.ReaderApp, have_device_state: bool) void {
            if (!comptime (has_full_reader and has_sd_rw)) {
                if (have_device_state and self.device_state.has_reader) {
                    self.sd_state_loaded_mask |= 0x01;
                    const rrec = &self.device_state.reader;
                    if (rrec.book_id_64 != 0) {
                        reader_app.restoreSavedPosition(
                            @truncate(rrec.book_id_64),
                            rrec.chapter_index,
                            rrec.page_index,
                            0,
                        );
                    }
                }
                return;
            }

            if (@hasDecl(Owner, "rebindIoPtrs")) self.rebindIoPtrs();
            var loaded_any = false;

            // 1. ReaderSettings (/STATE/RSET.JSN)
            if (loadSidecar(self, path_reader_settings)) |raw| {
                if (ReaderMod.ReaderSettings.decode(raw)) |decoded| {
                    reader_app.ctrl.settings = decoded;
                    reader_app.ctrl.settings.clearDirty();
                    reader_app.ctrl.reflow_dirty = true;
                    reader_app.ctrl.cadence_dirty = true;
                    loaded_any = true;
                } else |_| {}
            }

            // 2. Bookmarks, highlights & notes (/STATE/ANNOTS.JSN + legacy DEVICE.JSN bookmark fallback)
            var loaded_annots = false;
            if (loadSidecar(self, path_annotations)) |raw| {
                if (ReaderMod.AnnotationManager.deserializeInto(raw, &reader_app.ctrl.annotations)) |_| {
                    reader_app.ctrl.annotations.clearDirty();
                    loaded_annots = true;
                    loaded_any = true;
                } else |_| {}
            }
            if (!loaded_annots and have_device_state and self.device_state.has_reader) {
                const rrec = &self.device_state.reader;
                const bid: u32 = @truncate(rrec.book_id_64);
                const bcnt: usize = @min(rrec.bookmark_count, board.device_state.max_bookmarks);
                if (bid != 0 and bcnt > 0) {
                    for (rrec.bookmarks[0..bcnt]) |pg| {
                        if (!reader_app.ctrl.annotations.isPageBookmarked(bid, pg)) {
                            _ = reader_app.ctrl.annotations.addBookmark(bid, rrec.chapter_index, pg, "Bookmark", 0) catch break;
                        }
                    }
                    reader_app.ctrl.annotations.clearDirty();
                }
            }

            // 3. ReadingStats (/STATE/STATS.JSN)
            if (loadSidecar(self, path_stats)) |raw| {
                if (ReaderMod.ReadingStats.deserialize(raw)) |decoded| {
                    reader_app.stats = decoded;
                    loaded_any = true;
                } else |_| {}
            }

            // 4. Library Collections (/STATE/COLS.JSN) --- applied after reloadBooksLibrary!
            if (loadSidecar(self, path_collections)) |raw| {
                if (decodeCollectionsInto(raw, &reader_app.ctrl.shelf)) |_| {
                    loaded_any = true;
                } else |_| {}
            }

            // 5. Multi-book positions (/STATE/POSITS.JSN) --- applied after reloadBooksLibrary!
            var pos_loaded = false;
            if (loadSidecar(self, path_positions)) |raw| {
                if (decodePositionsJson(raw, &parsed_positions_scratch)) |cnt| {
                    for (parsed_positions_scratch[0..cnt]) |pw| {
                        if (pw.book_id == 0) continue;
                        reader_app.ctrl.recordSavedPosition(.{
                            .book_id = pw.book_id,
                            .chapter_index = pw.chapter_index,
                            .page_index = pw.page_index,
                            .scroll_y_px = pw.scroll_y_px,
                            .progress_permille = pw.progress_permille,
                            .timestamp_s = pw.timestamp_s,
                        });
                        if (reader_app.ctrl.shelf.findBookMut(pw.book_id)) |book| {
                            book.current_page = pw.page_index;
                            book.progress_permille = pw.progress_permille;
                            book.last_opened_ts = pw.timestamp_s;
                        }
                    }
                    pos_loaded = cnt > 0;
                    if (pos_loaded) loaded_any = true;
                } else |_| {}
            }

            // 6. Active book fallback from /STATE/DEVICE.JSN (preserves legacy E2E compatibility)
            if (have_device_state and self.device_state.has_reader) {
                loaded_any = true;
                const rrec = &self.device_state.reader;
                const bid: u32 = @truncate(rrec.book_id_64);
                if (bid != 0) {
                    if (reader_app.ctrl.findSavedPosition(bid) == null) {
                        reader_app.restoreSavedPosition(bid, rrec.chapter_index, rrec.page_index, 0);
                        if (rrec.scroll_y_px > 0) {
                            if (reader_app.ctrl.findSavedPosition(bid)) |sp| {
                                var upd = sp;
                                upd.scroll_y_px = rrec.scroll_y_px;
                                reader_app.ctrl.recordSavedPosition(upd);
                            }
                        }
                        if (reader_app.ctrl.shelf.findBookMut(bid)) |book| {
                            book.current_page = rrec.page_index;
                            if (reader_app.ctrl.findSavedPosition(bid)) |sp| {
                                book.progress_permille = sp.progress_permille;
                            }
                        }
                    }
                }
            }

            if (loaded_any) self.sd_state_loaded_mask |= 0x01;
            if (comptime @hasField(Owner, "reader_persist")) {
                snapshotSignatures(&self.reader_persist, reader_app);
                self.reader_persist.annots_synced = true;
            }

            // 7. Optional Auto-open last book on boot (if enabled and book is present on shelf)
            if (have_device_state and self.device_state.has_reader and self.device_state.reader.auto_open_last_book) {
                const bid: u32 = @truncate(self.device_state.reader.book_id_64);
                if (bid != 0 and reader_app.ctrl.shelf.findBook(bid) != null) {
                    _ = reader_app.openBookFromLibrary(bid);
                }
            }
        }
    };
}

const ds = board.device_state;
pub const appendStr = ds.appendStr;
pub const appendU64 = ds.appendU64;
pub const appendJsonEscaped = ds.appendJsonEscaped;
pub const isOnlyWsAndCommas = ds.isOnlyWsAndCommas;
pub const findKeyValueStart = ds.findKeyVal;
pub const parseJsonU64 = ds.parseJsonU64;
pub const parseJsonU32 = ds.parseJsonU32;
pub const extractJsonStringRaw = ds.extractJsonStringRaw;
pub const extractJsonArray = ds.extractJsonArray;
pub const nextJsonObject = ds.nextJsonObject;
pub const unescapeJsonString = ds.unescapeJsonString;

test "positions and collections JSON codecs roundtrip multi-book positions and memberships" {
    const reader = @import("apps/reader/root.zig");
    const positions = [_]PositionWire{
        .{ .book_id = 101, .chapter_index = 2, .page_index = 14, .scroll_y_px = 320, .progress_permille = 450, .timestamp_s = 1000 },
        .{ .book_id = 202, .chapter_index = 0, .page_index = 7, .scroll_y_px = 0, .progress_permille = 250, .timestamp_s = 2000 },
        .{ .book_id = 303, .chapter_index = 5, .page_index = 99, .scroll_y_px = 12, .progress_permille = 995, .timestamp_s = 3000 },
    };
    var buf: [2048]u8 = undefined;
    const enc = try encodePositionsJson(&positions, &buf);
    var dec: [8]PositionWire = @splat(.{});
    const cnt = try decodePositionsJson(enc, &dec);
    try std.testing.expectEqual(@as(usize, 3), cnt);
    try std.testing.expectEqual(@as(u32, 101), dec[0].book_id);
    try std.testing.expectEqual(@as(u32, 320), dec[0].scroll_y_px);
    try std.testing.expectEqual(@as(u16, 450), dec[0].progress_permille);
    try std.testing.expectEqual(@as(u32, 303), dec[2].book_id);
    try std.testing.expectEqual(@as(u16, 995), dec[2].progress_permille);

    var shelf = reader.LibraryShelf.init();
    _ = try shelf.addBook(.{ .id = 101, .title = "Dune", .path = "/BOOKS/dune.epub" });
    _ = try shelf.addBook(.{ .id = 202, .title = "EE301", .path = "/BOOKS/EE301/notes.pdf" });
    const c_scifi = try shelf.createCollection("Sci-Fi");
    const c_study = try shelf.createCollection("EE301 Study");
    try shelf.assignToCollection(101, c_scifi, true);
    try shelf.assignToCollection(202, c_study, true);

    const col_enc = try encodeCollectionsJson(&shelf, &buf);
    var restored = reader.LibraryShelf.init();
    _ = try restored.addBook(.{ .id = 101, .title = "Dune", .path = "/BOOKS/dune.epub" });
    _ = try restored.addBook(.{ .id = 202, .title = "EE301", .path = "/BOOKS/EE301/notes.pdf" });
    try decodeCollectionsInto(col_enc, &restored);
    try std.testing.expect(restored.collections[c_scifi].active);
    try std.testing.expectEqualStrings("Sci-Fi", restored.collections[c_scifi].name());
    try std.testing.expect(restored.collections[c_study].active);
    try std.testing.expect(restored.findBook(101).?.inCollection(c_scifi));
    try std.testing.expect(!restored.findBook(101).?.inCollection(c_study));
    try std.testing.expect(restored.findBook(202).?.inCollection(c_study));
}

test "ReaderPersistOps survives full cold reboot for settings, bookmarks, highlights, stats, collections, frontlight, and multi-book positions" {
    const reader = @import("apps/reader/root.zig");
    const MemSd = struct {
        const Entry = struct {
            used: bool = false,
            path_buf: [64]u8 = @splat(0),
            path_len: u8 = 0,
            data: [8192]u8 = @splat(0),
            len: usize = 0,
        };
        files: [12]Entry = @splat(.{}),
        mounted: bool = true,
        pub fn isMounted(self: *const @This()) bool {
            return self.mounted;
        }
        pub fn writeFileAtomic(self: *@This(), dir_path: []const u8, file_name: []const u8, data: []const u8) board.sd_storage.StorageError!void {
            var pbuf: [64]u8 = @splat(0);
            const full = std.fmt.bufPrint(&pbuf, "{s}/{s}", .{ dir_path, file_name }) catch return error.InvalidPath;
            if (data.len > 8192) return error.BufferTooSmall;
            for (&self.files) |*e| {
                if (e.used and std.mem.eql(u8, e.path_buf[0..e.path_len], full)) {
                    @memcpy(e.data[0..data.len], data);
                    e.len = data.len;
                    return;
                }
            }
            for (&self.files) |*e| {
                if (!e.used) {
                    e.used = true;
                    @memcpy(e.path_buf[0..full.len], full);
                    e.path_len = @intCast(full.len);
                    @memcpy(e.data[0..data.len], data);
                    e.len = data.len;
                    return;
                }
            }
            return error.DirectoryFull;
        }
        pub fn readFile(self: *const @This(), abs_path: []const u8, out: []u8) board.sd_storage.StorageError!usize {
            for (self.files) |e| {
                if (e.used and std.mem.eql(u8, e.path_buf[0..e.path_len], abs_path)) {
                    if (e.len > out.len) return error.BufferTooSmall;
                    @memcpy(out[0..e.len], e.data[0..e.len]);
                    return e.len;
                }
            }
            return error.NotFound;
        }
    };
    const MockOwner = struct {
        sd_svc: MemSd = .{},
        device_state: board.device_state.DeviceState = .{},
        reader_persist: PersistTracker = .{},
        sd_state_loaded_mask: u16 = 0,
        fl_ctrl: board.frontlight_auto.FrontlightController = board.frontlight_auto.FrontlightController.init(40, 35),
    };
    const MockRt = struct {
        compositor: struct {
            frontlight: struct { cool: u8 = 40, warm: u8 = 35, enabled: bool = true } = .{},
        } = .{},
    };
    const MockLauncher = struct {
        shade: struct { frontlight_cool_pct: u8 = 40, frontlight_warm_pct: u8 = 35 } = .{},
    };

    const Ops = ReaderPersistOps(MockOwner, reader);
    var owner = MockOwner{};
    var app1 = reader.ReaderApp.create();
    _ = app1.syncLibraryFromSd(&.{
        .{ .name = "book_a.epub", .file_size_bytes = 20_000, .total_pages = 100 },
        .{ .name = "book_b.epub", .file_size_bytes = 30_000, .total_pages = 200 },
    });
    const id_a = app1.ctrl.shelf.books[0].id;
    const id_b = app1.ctrl.shelf.books[1].id;

    // Modify typography settings, bookmarks, highlights/notes, stats, collections, frontlight, and 2 book positions.
    app1.ctrl.settings.font_family = .dyslexic;
    app1.ctrl.settings.font_size_pt = 22;
    app1.ctrl.settings.gc16_cadence = 12;
    app1.ctrl.settings.tap_zone_layout = .one_hand_right;
    _ = try app1.ctrl.annotations.addBookmark(id_a, 1, 12, "Key theorem", 100);
    _ = try app1.ctrl.annotations.addHighlight(.{ .book_id = id_a, .chapter_index = 1, .page_index = 12, .start_offset = 10, .end_offset = 45 }, .green, "E=mc2", "Exam formula", 101);
    app1.stats.beginSession(id_a, 1000);
    app1.stats.recordPageTurn(250, 1060);
    _ = app1.stats.endSession(1090);
    const col_id = try app1.ctrl.shelf.createCollection("Favorites");
    try app1.ctrl.shelf.assignToCollection(id_a, col_id, true);
    app1.ctrl.recordSavedPosition(.{ .book_id = id_a, .chapter_index = 1, .page_index = 12, .scroll_y_px = 50, .progress_permille = 130, .timestamp_s = 1090 });
    app1.ctrl.recordSavedPosition(.{ .book_id = id_b, .chapter_index = 3, .page_index = 44, .scroll_y_px = 0, .progress_permille = 225, .timestamp_s = 1200 });

    owner.device_state.has_frontlight = true;
    owner.device_state.frontlight = .{ .cool_pct = 70, .warm_pct = 25, .enabled = true, .auto_enabled = true };
    owner.device_state.has_reader = true;
    owner.device_state.reader.book_id_64 = id_a;
    owner.device_state.reader.chapter_index = 1;
    owner.device_state.reader.page_index = 12;
    Ops.syncBookmarksToRecord(&owner.device_state.reader, &app1, id_a, true, true);
    try std.testing.expectEqual(@as(u8, 1), owner.device_state.reader.bookmark_count);
    try std.testing.expectEqual(@as(u16, 12), owner.device_state.reader.bookmarks[0]);

    // Simulate page turn: bookmarks must NEVER be wiped!
    owner.device_state.reader.page_index = 13;
    Ops.syncBookmarksToRecord(&owner.device_state.reader, &app1, id_a, true, true);
    try std.testing.expectEqual(@as(u8, 1), owner.device_state.reader.bookmark_count);
    try std.testing.expectEqual(@as(u16, 12), owner.device_state.reader.bookmarks[0]);

    _ = Ops.updateDirtyFlags(&owner.reader_persist, &app1);
    try std.testing.expect(Ops.flushDirtySidecars(&owner, &app1));
    try std.testing.expect(!owner.reader_persist.anyDirty());

    // Cold reboot: fresh ReaderApp, Runtime, Launcher, reload library first, then restore all state!
    var app2 = reader.ReaderApp.create();
    _ = app2.syncLibraryFromSd(&.{
        .{ .name = "book_a.epub", .file_size_bytes = 20_000, .total_pages = 100 },
        .{ .name = "book_b.epub", .file_size_bytes = 30_000, .total_pages = 200 },
    });
    var rt2 = MockRt{};
    var ln2 = MockLauncher{};
    owner.reader_persist.reset();
    Ops.restoreFrontlight(&owner, &rt2, &ln2);
    Ops.restoreAllReaderState(&owner, &app2, true);

    try std.testing.expectEqual(@as(u8, 70), rt2.compositor.frontlight.cool);
    try std.testing.expectEqual(@as(u8, 25), rt2.compositor.frontlight.warm);
    try std.testing.expectEqual(@as(u8, 70), ln2.shade.frontlight_cool_pct);
    try std.testing.expect(owner.fl_ctrl.auto_cfg.enabled);
    try std.testing.expectEqual(reader.FontFamily.dyslexic, app2.ctrl.settings.font_family);
    try std.testing.expectEqual(@as(u8, 22), app2.ctrl.settings.font_size_pt);
    try std.testing.expectEqual(@as(u8, 12), app2.ctrl.settings.gc16_cadence);
    try std.testing.expectEqual(reader.TapZoneLayout.one_hand_right, app2.ctrl.settings.tap_zone_layout);
    try std.testing.expectEqual(@as(usize, 1), app2.ctrl.annotations.bookmark_count);
    try std.testing.expectEqual(@as(usize, 1), app2.ctrl.annotations.highlight_count);
    try std.testing.expectEqualStrings("Exam formula", app2.ctrl.annotations.highlights[0].note());
    try std.testing.expectEqual(@as(u64, 1), app2.stats.total_pages_read);
    try std.testing.expectEqual(@as(u64, 90), app2.stats.total_seconds_read);
    try std.testing.expect(app2.ctrl.shelf.findBook(id_a).?.inCollection(col_id));
    // Both books' positions survive reboot with real progress_permille!
    try std.testing.expectEqual(@as(u32, 12), app2.ctrl.findSavedPosition(id_a).?.page_index);
    try std.testing.expectEqual(@as(u16, 130), app2.ctrl.findSavedPosition(id_a).?.progress_permille);
    try std.testing.expectEqual(@as(u32, 44), app2.ctrl.findSavedPosition(id_b).?.page_index);
    try std.testing.expectEqual(@as(u16, 225), app2.ctrl.findSavedPosition(id_b).?.progress_permille);
    try std.testing.expectEqual(@as(u16, 225), app2.ctrl.shelf.findBook(id_b).?.progress_permille);
}

