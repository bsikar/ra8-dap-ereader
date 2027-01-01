//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! E-Reader SD asset helpers extracted from `hw_wavec_hooks.zig`: streaming
//! `.rdic` offline dictionary mount, Pan-CJK `.ttc`/`.ttf` font fallback,
//! SDRAM-backed `VocabStore` persistence + Anki TSV export, book file delete,
//! and Ethos-U55 Vela translation asset probes.

const std = @import("std");
const builtin = @import("builtin");
const board = @import("board");
const ui_gfx = @import("ui_gfx");
const media = @import("hw_media_hooks.zig");

inline fn sdramSlice(base: usize, size: usize) []u8 {
    if (builtin.os.tag == .freestanding) {
        const ptr: [*]u8 = @ptrFromInt(base);
        return ptr[0..size];
    }
    return &.{};
}

pub fn streamDictSlotPtr(comptime ReaderMod: type, base: usize, comptime size: usize) ?*ReaderMod.sd_dict.StreamingRdicSlot {
    comptime {
        if (@sizeOf(ReaderMod.sd_dict.StreamingRdicSlot) > size)
            @compileError("StreamingRdicSlot exceeds SDRAM_DICT_PACK window");
    }
    if (builtin.os.tag == .freestanding) return @ptrFromInt(base);
    return null;
}

pub fn vocabStorePtr(comptime ReaderMod: type, base: usize, comptime size: usize) ?*ReaderMod.VocabStore {
    comptime {
        if (@sizeOf(ReaderMod.VocabStore) > size)
            @compileError("VocabStore exceeds SDRAM_VOCAB_STORE window");
    }
    if (builtin.os.tag == .freestanding) return @ptrFromInt(base);
    return null;
}

pub fn loadVocabOnSdMount(
    comptime ReaderMod: type,
    sys: anytype,
    vocab_store_base: usize,
    comptime vocab_store_size: usize,
    vocab_io_base: usize,
    vocab_io_size: usize,
) void {
    if (vocabStorePtr(ReaderMod, vocab_store_base, vocab_store_size)) |vs| {
        const vbuf = sdramSlice(vocab_io_base, vocab_io_size);
        if (vbuf.len > 0) {
            if (sys.hw_services.sd_svc.readFile(ReaderMod.vocab_builder.default_state_path, vbuf)) |vn| {
                _ = vs.parseText(vbuf[0..vn], null);
            } else |_| {}
        }
    }
}

pub fn mountDictAndCjkFontsOnSd(
    comptime ReaderMod: type,
    self: anytype,
    sys: anytype,
    read_range_fn: *const fn (?*anyopaque, u64, []u8) usize,
    dict_base: usize,
    comptime dict_size: usize,
    cjk_base: usize,
    cjk_size: usize,
) void {
    if (builtin.os.tag != .freestanding) return;

    const dict_candidates = [_][]const u8{ ReaderMod.sd_dict.default_dict_path, "/DICTS/JA.RDIC" };
    for (dict_candidates) |dp| {
        if (sys.hw_services.sd_svc.statFileSize(dp)) |dsz| {
            if (dsz > 0) {
                const pl = @min(dp.len, self.stream_dict_path_buf.len);
                @memcpy(self.stream_dict_path_buf[0..pl], dp[0..pl]);
                self.stream_dict_path_len = @intCast(pl);
                if (streamDictSlotPtr(ReaderMod, dict_base, dict_size)) |slot| {
                    slot.* = ReaderMod.sd_dict.StreamingRdicSlot.init();
                    const rhook = ReaderMod.sd_dict.ReadRangeHook{ .ctx = @ptrCast(self), .read_range = read_range_fn };
                    if (slot.openStreaming(rhook, dsz, dp)) |_| {
                        sys.reader_app.attachDictBackend(slot.dict.asDictBackend());
                        self.dict_mounted = true;
                        break;
                    } else |_| {}
                }
            }
        } else |_| {}
    }

    const cjk_buf = sdramSlice(cjk_base, cjk_size);
    const font_paths = [_][]const u8{
        ui_gfx.ttf_fallback.default_cjk_mincho_path,
        ui_gfx.ttf_fallback.default_cjk_gothic_path,
        ui_gfx.ttf_fallback.default_sd_path,
    };
    var font_len: ?usize = null;
    for (font_paths) |fp| {
        font_len = sys.hw_services.sd_svc.readFile(fp, cjk_buf) catch null;
        if (font_len != null) break;
    }
    if (font_len == null) {
        const items = sys.hw_services.sd_svc.listDir(ui_gfx.ttf_fallback.default_sd_dir, &sys.hw_services.dir_entries_scratch) catch &.{};
        for (items) |*it| {
            if (it.is_dir) continue;
            const nm = it.name();
            if (!ui_gfx.ttf_fallback.isSupportedFontFilename(nm)) continue;
            var pbuf: [64]u8 = undefined;
            const full = media.joinDirAndFile(&pbuf, ui_gfx.ttf_fallback.default_sd_dir, nm) orelse continue;
            font_len = sys.hw_services.sd_svc.readFile(full, cjk_buf) catch null;
            if (font_len != null) break;
        }
    }
    if (font_len) |cn| {
        if (self.fallback_font.mountPreferredCjk(cjk_buf[0..cn], .jp)) |_| {
            ReaderMod.ReaderApp.attachFallbackFont(&self.fallback_font);
            ui_gfx.attachCjkMinchoFont(&self.fallback_font);
            self.cjk_mounted = true;
        } else |_| {}
    }
}

pub fn unmountDictAndCjkFonts(self: anytype, sys: anytype) void {
    if (self.dict_mounted) {
        self.dict.close();
        sys.reader_app.attachDictBackend(null);
        self.dict_mounted = false;
    }
    if (self.cjk_mounted) {
        ui_gfx.detachFallbackFont();
        self.fallback_font.unmount();
        self.cjk_mounted = false;
    }
}

pub fn saveReaderVocabEntry(
    comptime ReaderMod: type,
    sys: anytype,
    popup: *const ReaderMod.dict_popup.DictPopup,
    book_title: []const u8,
    ts: u64,
    vocab_store_base: usize,
    comptime vocab_store_size: usize,
    vocab_io_base: usize,
    vocab_io_size: usize,
) void {
    const vs = vocabStorePtr(ReaderMod, vocab_store_base, vocab_store_size) orelse return;
    _ = vs.addOrUpdate(.{
        .word = popup.queryWord(),
        .pos = @fromBackingInt(@intCast(@backingInt(popup.entry.pos))),
        .definition = popup.entry.definition(),
        .book_title = book_title,
        .timestamp_s = ts,
        .context_snippet = popup.contextSnippet(),
    }) catch |err| {
        if (err != error.StoreFull) return;
    };
    if (!sys.hw_services.sd_svc.isMounted()) return;
    const vbuf = sdramSlice(vocab_io_base, vocab_io_size);
    if (vbuf.len == 0) return;
    const txt = vs.formatAll(.tab, true, vbuf) catch return;
    sys.hw_services.rebindIoPtrs();
    _ = sys.hw_services.sd_svc.writeFileAtomic(board.sd_storage.dir_state, "VOCAB.TXT", txt) catch |err| {
        sys.hw_services.recordStorageWriteFailure(err);
        return;
    };
    if (vs.exportAnkiTsv(vbuf)) |anki_tsv| {
        _ = sys.hw_services.sd_svc.writeFileAtomic("/VOCAB", "ANKI.TSV", anki_tsv) catch {};
    } else |_| {}
    sys.hw_services.refreshLowStorageWarning();
    vs.dirty = false;
}

pub fn readStreamDictRange(self: anytype, sys: anytype, offset: u64, dst: []u8) usize {
    if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted() or self.stream_dict_path_len == 0) return 0;
    sys.hw_services.rebindIoPtrs();
    return sys.hw_services.sd_svc.readFileRange(self.stream_dict_path_buf[0..self.stream_dict_path_len], offset, dst) catch 0;
}

pub fn deleteReaderFile(sys: anytype, path: []const u8) bool {
    if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return false;
    sys.hw_services.rebindIoPtrs();
    _ = sys.hw_services.sd_svc.deleteFile(path) catch return false;
    return true;
}

pub fn probeVelaModelOnSd(comptime ReaderMod: type, sys: anytype, path: []const u8) ReaderMod.translate_bridge.ModelFileStatus {
    if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted()) return .{};
    sys.hw_services.rebindIoPtrs();
    var head: [96]u8 = undefined;
    const res = sys.hw_services.sd_svc.readFileHead(path, &head) catch return .{};
    return ReaderMod.translate_bridge.ModelFileStatus.fromHeaderPrefix(head[0..res.read], res.size);
}

pub fn readTranslateAssetOnSd(sys: anytype, path: []const u8, dst: []u8) ?usize {
    if (!sys.hw_services.attached or !sys.hw_services.sd_svc.isMounted() or dst.len == 0) return null;
    sys.hw_services.rebindIoPtrs();
    return sys.hw_services.sd_svc.readFile(path, dst) catch null;
}
