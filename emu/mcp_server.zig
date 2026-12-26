//! Live MCP `2025-06-18` JSON-RPC 2.0 stdio server for `bsikar/ra8-dap-ereader`.
//!
//! Runs directly on the registered custom `ereader` (`ra8p1`) board part via
//! `ra8.session.openWithRegistry` + dual-core `cpu1` bringup, exposing live
//! firmware loading, dual-core stepping, ARM register/memory inspection,
//! virtual ED060KHE EPD PNG capture, TT21100 touch injection, and AudioDaemon
//! IPC / peripheral telemetry strictly over stdio JSON-RPC 2.0.

const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const e2e_boot = @import("e2e_boot.zig");
const epd_panel = board.epd_panel;
const pins = board.pins;

const ipc_base: u32 = 0x2218_0000;
const mirror_base: u32 = ipc_base + 0x80;
const max_line_bytes: usize = 4 * 1024 * 1024;
const max_elf_bytes: usize = 32 * 1024 * 1024;
const max_sd_image_bytes: usize = 256 * 1024 * 1024;
const max_cam_image_bytes: usize = 8 * 1024 * 1024;

pub const RunOptions = struct {
    parts_dir: ?[]const u8 = null,
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
    sd_new: ?[]const u8 = null,
    cam_image: ?[]const u8 = null,
};

pub const LiveSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    registry: *const ra8.board.BoardRegistry,
    options: RunOptions = .{},
    opened: ?ra8.session.harness.Harness = null,
    cpu1: ra8.session.cpu1.bringup.Cpu1 = .{},
    cpu1_loaded: bool = false,
    cpu0_started: bool = false,
    cpu0_elf_path: ?[]u8 = null,
    cpu1_elf_path: ?[]u8 = null,
    sd_backing_path: ?[]u8 = null,
    sd_writable: bool = false,
    total_rounds: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, registry: *const ra8.board.BoardRegistry) LiveSession {
        return initWithOptions(allocator, io, registry, .{});
    }

    pub fn initWithOptions(
        allocator: std.mem.Allocator,
        io: std.Io,
        registry: *const ra8.board.BoardRegistry,
        options: RunOptions,
    ) LiveSession {
        return .{ .allocator = allocator, .io = io, .registry = registry, .options = options };
    }

    pub fn syncSdToHost(self: *LiveSession) void {
        if (!self.sd_writable) return;
        const path = self.sd_backing_path orelse return;
        const op = &(self.opened orelse return);
        ra8.host.disk_file.replace(self.io, std.Io.Dir.cwd(), path, &op.board().host_card) catch {};
    }

    pub fn reset(self: *LiveSession) void {
        self.syncSdToHost();
        if (self.cpu1_loaded) {
            self.cpu1.close(self.allocator);
            self.cpu1 = .{};
            self.cpu1_loaded = false;
        }
        if (self.opened) |*op| {
            op.deinit();
            self.opened = null;
        }
        if (self.cpu0_elf_path) |p| {
            self.allocator.free(p);
            self.cpu0_elf_path = null;
        }
        if (self.cpu1_elf_path) |p| {
            self.allocator.free(p);
            self.cpu1_elf_path = null;
        }
        if (self.sd_backing_path) |p| {
            self.allocator.free(p);
            self.sd_backing_path = null;
        }
        self.sd_writable = false;
        self.cpu0_started = false;
        self.total_rounds = 0;
    }

    pub fn attachSdCard(
        self: *LiveSession,
        image_path: ?[]const u8,
        size_mb_in: u32,
        format_fat32: bool,
        label: []const u8,
        writable: bool,
    ) !void {
        self.syncSdToHost();
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        brd.host_card.release();

        if (image_path != null and !format_fat32) {
            const bytes = try ra8.host.disk_file.read(self.allocator, self.io, image_path.?, max_sd_image_bytes);
            defer self.allocator.free(bytes);
            try brd.host_card.loadBytes(bytes);
        } else if (format_fat32) {
            const mb = @max(size_mb_in, 64);
            if (!brd.host_card.img.resize(mb * 2048)) return error.InvalidSdSize;
            _ = try ra8.components.sd_card.format.apply(&brd.host_card.img, .fat32, label);
            if (image_path) |p| {
                if (writable) try ra8.host.disk_file.replace(self.io, std.Io.Dir.cwd(), p, &brd.host_card);
            }
        } else {
            const mb = @max(size_mb_in, 32);
            if (!brd.host_card.img.resize(mb * 2048)) return error.InvalidSdSize;
        }

        if (self.sd_backing_path) |old| self.allocator.free(old);
        self.sd_backing_path = if (image_path) |p| try self.allocator.dupe(u8, p) else null;
        self.sd_writable = writable and (self.sd_backing_path != null);
        st.sd.setCardPresent(true);
        st.sd.setBackingInfo(image_path orelse "", self.sd_writable, @as(u64, brd.host_card.capacity()) * 512);
        st.sd.setMountedOnSdhi(true);
        st.syncSdhiPresence();
        st.syncInputsToGpio(&brd.pins);
    }

    pub fn ejectSdCard(self: *LiveSession, sync_to_disk: bool) !void {
        if (sync_to_disk) self.syncSdToHost();
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        if (self.sd_backing_path) |old| {
            self.allocator.free(old);
            self.sd_backing_path = null;
        }
        self.sd_writable = false;
        st.sd.setCardPresent(false);
        st.sd.setBackingInfo("", false, 0);
        st.sd.setMountedOnSdhi(false);
        st.syncSdhiPresence();
        st.syncInputsToGpio(&brd.pins);
    }

    fn applyStartupAssets(self: *LiveSession) !void {
        if (self.options.sd_new) |spec| {
            const label = if (std.mem.indexOfScalar(u8, spec, ':')) |c| spec[c + 1 ..] else "EREADER";
            try self.attachSdCard(self.options.sd_image, 64, true, label, self.options.sd_writable);
        } else if (self.options.sd_image) |img_path| {
            try self.attachSdCard(img_path, 64, false, "EREADER", self.options.sd_writable);
        }
        if (self.options.cam_image) |pgm_path| {
            const op = &(self.opened orelse return);
            const st = board.EreaderState.fromBoard(op.board()) orelse return;
            const pgm = try ra8.host.disk_file.read(self.allocator, self.io, pgm_path, max_cam_image_bytes);
            defer self.allocator.free(pgm);
            try st.imx708.loadHostPgm(pgm);
        }
    }

    pub fn deinit(self: *LiveSession) void {
        self.reset();
    }

    fn readFileAlloc(self: *LiveSession, path: []const u8) ![]u8 {
        var f = try std.Io.Dir.cwd().openFile(self.io, path, .{ .mode = .read_only });
        defer f.close(self.io);
        const st = try f.stat(self.io);
        if (st.kind != .file or st.size == 0 or st.size > max_elf_bytes) return error.InvalidElfFile;
        const buf = try self.allocator.alloc(u8, @intCast(st.size));
        errdefer self.allocator.free(buf);
        var rbuf: [4096]u8 = undefined;
        var r = f.reader(self.io, &rbuf);
        try r.interface.readSliceAll(buf);
        return buf;
    }

    pub fn loadFirmware(self: *LiveSession, cpu0_path: []const u8, cpu1_path: ?[]const u8) !struct {
        cpu0_entry: u32,
        cpu0_pc: u32,
        cpu0_sp: u32,
        cpu1_loaded: bool,
        cpu1_entry: u32,
    } {
        self.reset();
        const raw0 = try self.readFileAlloc(cpu0_path);
        defer self.allocator.free(raw0);
        const elf0 = try e2e_boot.ensureCortexMVectorTable(
            self.allocator,
            raw0,
            e2e_boot.cpu0_vector_vaddr,
            e2e_boot.cpu0_initial_sp,
        );
        defer self.allocator.free(elf0.bytes);

        self.opened = try ra8.session.openWithRegistry(
            self.allocator,
            self.io,
            .{ .elf_bytes = elf0.bytes, .history_frames = 0 },
            self.registry,
            board.part_name,
        );
        errdefer self.reset();

        const op = &self.opened.?;
        const sess = op.session();
        const brd = op.board();
        sess.history = null;
        board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

        var cpu1_entry: u32 = 0;
        if (cpu1_path) |p1| {
            const raw1 = try self.readFileAlloc(p1);
            defer self.allocator.free(raw1);
            const elf1 = try e2e_boot.ensureCortexMVectorTable(
                self.allocator,
                raw1,
                e2e_boot.cpu1_vector_vaddr,
                e2e_boot.cpu1_initial_sp,
            );
            defer self.allocator.free(elf1.bytes);
            try self.cpu1.openBytes(self.allocator, op, elf1.bytes);
            self.cpu1_loaded = true;
            cpu1_entry = elf1.entry_thumb;
            self.cpu1_elf_path = try self.allocator.dupe(u8, p1);
        }
        self.cpu0_elf_path = try self.allocator.dupe(u8, cpu0_path);
        try self.applyStartupAssets();

        return .{
            .cpu0_entry = elf0.entry_thumb,
            .cpu0_pc = try sess.register(.cpu0, .pc),
            .cpu0_sp = try sess.register(.cpu0, .sp),
            .cpu1_loaded = self.cpu1_loaded,
            .cpu1_entry = cpu1_entry,
        };
    }

    fn readU32(sess: *ra8.session.api.Session, addr: u32) u32 {
        var b: [4]u8 = undefined;
        sess.read(.cpu0, addr, &b) catch return 0;
        return std.mem.readInt(u32, &b, .little);
    }

    fn readU16(sess: *ra8.session.api.Session, addr: u32) u16 {
        var b: [2]u8 = undefined;
        sess.read(.cpu0, addr, &b) catch return 0;
        return std.mem.readInt(u16, &b, .little);
    }

    fn readU8(sess: *ra8.session.api.Session, addr: u32) u8 {
        var b: [1]u8 = undefined;
        sess.read(.cpu0, addr, &b) catch return 0;
        return b[0];
    }

    fn stepOneRound(self: *LiveSession, cpu0_steps: u64, cpu1_steps: u64) !void {
        const op = &(self.opened orelse return error.NoSession);
        const sess = op.session();
        try sess.setRunBudget(.cpu0, cpu0_steps);
        const cmd: ra8.session.api.Run = if (!self.cpu0_started) .run else .cont;
        _ = try sess.run(.cpu0, cmd);
        self.cpu0_started = true;
        if (self.cpu1_loaded and cpu1_steps > 0) {
            try sess.setRunBudget(.cpu1, cpu1_steps);
            _ = try sess.run(.cpu1, .cont);
        }
        self.total_rounds += 1;
    }

    pub fn runRounds(
        self: *LiveSession,
        max_rounds: u32,
        cpu0_steps: u64,
        cpu1_steps: u64,
        until_epd_refresh: bool,
        until_audio_playing: bool,
    ) !u32 {
        const op = &(self.opened orelse return error.NoSession);
        const sess = op.session();
        const st = board.EreaderState.fromBoard(op.board()) orelse return error.NoBoardState;
        const start_ref = st.epd.refresh_count;
        var executed: u32 = 0;
        while (executed < max_rounds) : (executed += 1) {
            try self.stepOneRound(cpu0_steps, cpu1_steps);
            const ref_ok = !until_epd_refresh or (st.epd.refresh_count > start_ref);
            const audio_ok = !until_audio_playing or (readU8(sess, mirror_base + 0x08) == 1 and readU32(sess, mirror_base + 0x14) > 0);
            if ((until_epd_refresh or until_audio_playing) and ref_ok and audio_ok) {
                executed += 1;
                break;
            }
        }
        return executed;
    }

    pub fn touchTap(self: *LiveSession, x: u16, y: u16, pressure: u8, run_rounds: u32) !struct {
        rounds_run: u32,
        down_acked: bool,
        up_acked: bool,
        refresh_before: u32,
        refresh_after: u32,
        crc_before: u32,
        crc_after: u32,
    } {
        const op = &(self.opened orelse return error.NoSession);
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        const mounted = brd.custom_part orelse return error.NoBoardState;

        const ref_before = st.epd.refresh_count;
        const crc_before = st.epd.visibleCrc32();
        if (!mounted.injectTouch(.{ .id = 0, .action = .down, .x = x, .y = y, .pressure = pressure })) {
            return error.TouchInjectFailed;
        }
        var down_acked = false;
        var up_sent = false;
        var up_acked = false;
        var executed: u32 = 0;
        while (executed < run_rounds) : (executed += 1) {
            try self.stepOneRound(2_500_000, 250_000);
            if (!down_acked and !st.touch.report_pending) {
                down_acked = true;
                _ = mounted.injectTouch(.{ .id = 0, .action = .up, .x = x, .y = y, .pressure = 0 });
                up_sent = true;
            } else if (up_sent and !up_acked and !st.touch.report_pending) {
                up_acked = true;
                if (st.epd.refresh_count > ref_before) {
                    executed += 1;
                    break;
                }
            } else if (up_acked and st.epd.refresh_count > ref_before) {
                executed += 1;
                break;
            }
        }
        return .{
            .rounds_run = executed,
            .down_acked = down_acked,
            .up_acked = up_acked,
            .refresh_before = ref_before,
            .refresh_after = st.epd.refresh_count,
            .crc_before = crc_before,
            .crc_after = st.epd.visibleCrc32(),
        };
    }

    pub fn formatTelemetryJson(self: *LiveSession, w: *std.Io.Writer) !void {
        const op = &(self.opened orelse return error.NoSession);
        const sess = op.session();
        const brd = op.board();
        const st = board.EreaderState.fromBoard(brd) orelse return error.NoBoardState;
        const frep = ra8.session.custom_part.faultReport(brd);

        var non_white: usize = 0;
        for (st.epd.visible) |b| {
            if ((b >> 4) != 0xF) non_white += 1;
            if ((b & 0xF) != 0xF) non_white += 1;
        }
        const total_px: usize = @as(usize, epd_panel.width) * @as(usize, epd_panel.height);
        const nw_pct_x100: u64 = (@as(u64, non_white) * 10000) / total_px;

        const now_ns = sess.now() catch 0;
        const pc0 = sess.register(.cpu0, .pc) catch 0;
        const sp0 = sess.register(.cpu0, .sp) catch 0;
        const pc1: u32 = if (self.cpu1_loaded) (sess.register(.cpu1, .pc) catch 0) else 0;
        const sp1: u32 = if (self.cpu1_loaded) (sess.register(.cpu1, .sp) catch 0) else 0;

        try w.print(
            "{{\"part\":\"{s}\",\"now_ns\":{d},\"total_rounds\":{d}," ++
                "\"cpu0\":{{\"pc\":\"0x{x:0>8}\",\"sp\":\"0x{x:0>8}\",\"heartbeat\":{d}}}," ++
                "\"cpu1\":{{\"loaded\":{},\"pc\":\"0x{x:0>8}\",\"sp\":\"0x{x:0>8}\",\"ack\":\"0x{x:0>8}\",\"ready\":{d},\"heartbeat\":{d}}}," ++
                "\"epd\":{{\"width\":{d},\"height\":{d},\"refresh_count\":{d},\"full_refreshes\":{d},\"partial_refreshes\":{d}," ++
                "\"last_mode\":\"{s}\",\"visible_crc32\":\"0x{x:0>8}\",\"non_white_pct\":{d}.{d:0>2},\"hv_not_ready_faults\":{d}}},",
            .{
                board.part_name,
                now_ns,
                self.total_rounds,
                pc0,
                sp0,
                readU32(sess, ipc_base + 0x0C),
                self.cpu1_loaded,
                pc1,
                sp1,
                readU32(sess, ipc_base + 0x20),
                readU32(sess, ipc_base + 0x24) & 0xFFFF,
                readU32(sess, ipc_base + 0x2C),
                epd_panel.width,
                epd_panel.height,
                st.epd.refresh_count,
                st.epd.full_refresh_count,
                st.epd.partial_refresh_count,
                @tagName(st.epd.last_mode),
                st.epd.visibleCrc32(),
                nw_pct_x100 / 100,
                nw_pct_x100 % 100,
                st.epd.hv_not_ready_faults,
            },
        );
        try w.print(
            "\"touch\":{{\"report_pending\":{}}}," ++
                "\"pmic\":{{\"seq_fault_count\":{d}}}," ++
                "\"sd\":{{\"present\":{},\"mounted_sdhi\":{},\"writable\":{},\"capacity_blocks\":{d},\"held_blocks\":{d}}}," ++
                "\"faults\":{{\"custom_mounted\":{},\"has_critical\":{},\"has_any\":{}}}," ++
                "\"audio_ipc\":{{\"magic\":\"0x{x:0>8}\",\"snap_seq\":{d},\"playing\":{d},\"active_faults\":{d}," ++
                "\"underrun_count\":{d},\"frames_rendered\":{d},\"rpc_peer_ready\":{d},\"watchdog_faulted\":{d}}}}}",
            .{
                st.touch.report_pending,
                st.pmic.seq_fault_count,
                st.sd.card_present,
                st.sd.mounted_on_sdhi,
                self.sd_writable,
                brd.host_card.capacity(),
                brd.host_card.held(),
                frep.custom_mounted,
                frep.hasCritical(),
                frep.hasAny(),
                readU32(sess, mirror_base + 0x00),
                readU32(sess, mirror_base + 0x04),
                readU8(sess, mirror_base + 0x08),
                readU16(sess, mirror_base + 0x0E),
                readU32(sess, mirror_base + 0x10),
                readU32(sess, mirror_base + 0x14),
                readU32(sess, mirror_base + 0x18),
                readU32(sess, mirror_base + 0x1C),
            },
        );
    }
};

fn appendPngChunk(out: *std.ArrayList(u8), gpa: std.mem.Allocator, tag: *const [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_be);
    try out.appendSlice(gpa, tag);
    try out.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(tag);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(gpa, &crc_be);
}

/// Encodes packed 4-bit grayscale (`2 px/byte`, high nibble = even x) into a valid
/// 8-bit grayscale (`color_type = 0`, mode `L`) PNG using stored zlib blocks.
pub fn encodeGray4ToPng(gpa: std.mem.Allocator, packed_gray4: []const u8, width: u32, height: u32) ![]u8 {
    const row_bytes: usize = 1 + @as(usize, width);
    const raw_len: usize = row_bytes * @as(usize, height);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);

    const packed_stride: usize = (@as(usize, width) + 1) / 2;
    var y: usize = 0;
    while (y < height) : (y += 1) {
        const dst_off = y * row_bytes;
        raw[dst_off] = 0; // PNG filter type 0 (None)
        const src_off = y * packed_stride;
        var x: usize = 0;
        while (x < width) : (x += 1) {
            const idx = src_off + (x >> 1);
            const b: u8 = if (idx < packed_gray4.len) packed_gray4[idx] else 0xFF;
            const nib: u8 = if ((x & 1) == 0) (b >> 4) else (b & 0x0F);
            raw[dst_off + 1 + x] = nib * 17;
        }
    }

    const adler_val = std.hash.Adler32.hash(raw);

    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(gpa);
    try zlib.appendSlice(gpa, &.{ 0x78, 0x01 }); // CMF=8/32K, FLG=no-dict
    var pos: usize = 0;
    while (pos < raw.len) {
        const rem = raw.len - pos;
        const blk: u16 = @intCast(@min(rem, 65535));
        const is_last: u8 = if (pos + blk >= raw.len) 1 else 0;
        var hdr: [5]u8 = undefined;
        hdr[0] = is_last;
        std.mem.writeInt(u16, hdr[1..3], blk, .little);
        std.mem.writeInt(u16, hdr[3..5], ~blk, .little);
        try zlib.appendSlice(gpa, &hdr);
        try zlib.appendSlice(gpa, raw[pos .. pos + blk]);
        pos += blk;
    }
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler_val, .big);
    try zlib.appendSlice(gpa, &adler_be);

    var png: std.ArrayList(u8) = .empty;
    errdefer png.deinit(gpa);
    try png.appendSlice(gpa, &.{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A });
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 0; // grayscale (mode L)
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(&png, gpa, "IHDR", &ihdr);
    try appendPngChunk(&png, gpa, "IDAT", zlib.items);
    try appendPngChunk(&png, gpa, "IEND", &.{});
    return png.toOwnedSlice(gpa);
}

const tools_list_json =
    "{\"tools\":[" ++
    "{\"name\":\"ereader_load_firmware\",\"description\":\"Boot custom ereader (ra8p1) board with freestanding CPU0 M85 and optional CPU1 M33 ELF images.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"cpu0_elf\":{\"type\":\"string\"},\"cpu1_elf\":{\"type\":\"string\"}},\"required\":[\"cpu0_elf\"]}}," ++
    "{\"name\":\"ereader_run\",\"description\":\"Step CPU0 M85 and CPU1 M33 in lockstep rounds, optionally stopping on EPD refresh or audio playback.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"rounds\":{\"type\":\"integer\"},\"cpu0_steps\":{\"type\":\"integer\"},\"cpu1_steps\":{\"type\":\"integer\"},\"until_epd_refresh\":{\"type\":\"boolean\"},\"until_audio_playing\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_read_regs\",\"description\":\"Read Cortex-M core registers for cpu0 or cpu1.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"core\":{\"type\":\"string\",\"enum\":[\"cpu0\",\"cpu1\"]}}}}," ++
    "{\"name\":\"ereader_read_mem\",\"description\":\"Read memory bytes and u32 words from cpu0 or cpu1 address space.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"core\":{\"type\":\"string\",\"enum\":[\"cpu0\",\"cpu1\"]},\"address\":{\"type\":\"integer\"},\"length\":{\"type\":\"integer\"}},\"required\":[\"address\"]}}," ++
    "{\"name\":\"ereader_peripheral_state\",\"description\":\"Inspect live ED060KHE EPD, TT21100 touch, TPS651851 PMIC, board faults, IPC mailbox, and AudioDaemon state.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}," ++
    "{\"name\":\"ereader_capture_epd\",\"description\":\"Capture live 1072x1448 8-bit grayscale PNG of the ED060KHE visible framebuffer to disk and/or base64 image block.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"output_path\":{\"type\":\"string\"},\"include_base64\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_touch_tap\",\"description\":\"Inject a real TT21100 touch down/up tap at (x, y) and run CPU0/CPU1 through touch handling and EPD refresh.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"integer\"},\"y\":{\"type\":\"integer\"},\"pressure\":{\"type\":\"integer\"},\"run_rounds\":{\"type\":\"integer\"}},\"required\":[\"x\",\"y\"]}}," ++
    "{\"name\":\"ereader_sd_attach\",\"description\":\"Attach a host FAT32 microSD image or create a fresh formatted FAT32 card on SDHI1.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"image_path\":{\"type\":\"string\"},\"size_mb\":{\"type\":\"integer\"},\"format_fat32\":{\"type\":\"boolean\"},\"label\":{\"type\":\"string\"},\"writable\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_sd_eject\",\"description\":\"Eject the microSD card from SDHI1, optionally flushing writable changes atomically to disk.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"sync_to_disk\":{\"type\":\"boolean\"}}}}," ++
    "{\"name\":\"ereader_control\",\"description\":\"Invoke a custom ereader parts/board control knob (e.g. pd.contract, thermal.temp_mc, wifi.telemetry, bt.link, button.press).\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"cmd\":{\"type\":\"string\"},\"arg\":{\"type\":\"string\"}},\"required\":[\"cmd\"]}}," ++
    "{\"name\":\"ereader_reset\",\"description\":\"Tear down and reset the active ereader emulator session.\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}}" ++
    "]}";

fn writeId(w: *std.Io.Writer, id: ?std.json.Value) !void {
    if (id) |v| {
        try std.json.Stringify.value(v, .{}, w);
    } else {
        try w.writeAll("null");
    }
}

fn formatJsonRpcError(gpa: std.mem.Allocator, id: ?std.json.Value, code: i32, msg: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(&out.writer, id);
    try out.writer.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.value(msg, .{}, &out.writer);
    try out.writer.writeAll("}}\n");
    return out.toOwnedSlice();
}

fn formatToolTextResult(gpa: std.mem.Allocator, id: ?std.json.Value, text: []const u8, is_error: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeId(&out.writer, id);
    try out.writer.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, &out.writer);
    try out.writer.print("}}],\"isError\":{}}}}}\n", .{is_error});
    return out.toOwnedSlice();
}

fn getOptString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getOptInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn getOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn parseCore(obj: std.json.ObjectMap) !ra8.session.api.Core {
    const name = getOptString(obj, "core") orelse "cpu0";
    if (std.mem.eql(u8, name, "cpu0")) return .cpu0;
    if (std.mem.eql(u8, name, "cpu1")) return .cpu1;
    return error.BadCore;
}

fn handleToolCall(
    sess: *LiveSession,
    id: ?std.json.Value,
    name: []const u8,
    args: std.json.ObjectMap,
) ![]u8 {
    const gpa = sess.allocator;
    if (std.mem.eql(u8, name, "ereader_load_firmware")) {
        const cpu0_path = getOptString(args, "cpu0_elf") orelse
            return formatJsonRpcError(gpa, id, -32602, "missing required string param: cpu0_elf");
        const cpu1_path = getOptString(args, "cpu1_elf");
        const info = sess.loadFirmware(cpu0_path, cpu1_path) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "load_firmware failed: {s}", .{@errorName(err)}) catch "load_firmware failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.print(
            "{{\"loaded\":true,\"part\":\"{s}\",\"cpu0_entry\":\"0x{x:0>8}\",\"cpu0_pc\":\"0x{x:0>8}\",\"cpu0_sp\":\"0x{x:0>8}\"," ++
                "\"cpu1_loaded\":{},\"cpu1_entry\":\"0x{x:0>8}\",\"panel\":{{\"width\":{d},\"height\":{d},\"gray_levels\":16}}}}",
            .{ board.part_name, info.cpu0_entry, info.cpu0_pc, info.cpu0_sp, info.cpu1_loaded, info.cpu1_entry, epd_panel.width, epd_panel.height },
        );
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_reset")) {
        sess.reset();
        return formatToolTextResult(gpa, id, "{\"reset\":true}", false);
    }

    if (std.mem.eql(u8, name, "ereader_run")) {
        const rounds_raw = getOptInt(args, "rounds") orelse 1;
        if (rounds_raw < 1 or rounds_raw > 100) return formatJsonRpcError(gpa, id, -32602, "rounds must be 1..100");
        const s0_raw = getOptInt(args, "cpu0_steps") orelse 2_500_000;
        const s1_raw = getOptInt(args, "cpu1_steps") orelse 200_000;
        if (s0_raw < 1 or s1_raw < 0) return formatJsonRpcError(gpa, id, -32602, "invalid step budget");
        const executed = sess.runRounds(
            @intCast(rounds_raw),
            @intCast(s0_raw),
            @intCast(s1_raw),
            getOptBool(args, "until_epd_refresh") orelse false,
            getOptBool(args, "until_audio_playing") orelse false,
        ) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "run failed: {s}", .{@errorName(err)}) catch "run failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.print("{{\"rounds_executed\":{d},\"state\":", .{executed});
        try sess.formatTelemetryJson(&out.writer);
        try out.writer.writeByte('}');
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_read_regs")) {
        const core = parseCore(args) catch return formatJsonRpcError(gpa, id, -32602, "core must be cpu0 or cpu1");
        const op = &(sess.opened orelse return formatToolTextResult(gpa, id, "no active session; call ereader_load_firmware first", true));
        const s = op.session();
        if (!s.hasCore(core)) return formatToolTextResult(gpa, id, "requested core is not loaded", true);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const regs = [_]ra8.session.api.Register{
            .r0,  .r1,  .r2, .r3, .r4, .r5,   .r6,  .r7,  .r8,      .r9,      .r10,
            .r11, .r12, .sp, .lr, .pc, .xpsr, .msp, .psp, .primask, .control,
        };
        try out.writer.print("{{\"core\":\"{s}\",\"regs\":{{", .{@tagName(core)});
        for (regs, 0..) |r, idx| {
            if (idx > 0) try out.writer.writeByte(',');
            const val = s.register(core, r) catch 0;
            try out.writer.print("\"{s}\":\"0x{x:0>8}\"", .{ @tagName(r), val });
        }
        try out.writer.writeAll("}}");
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_read_mem")) {
        const core = parseCore(args) catch return formatJsonRpcError(gpa, id, -32602, "core must be cpu0 or cpu1");
        const addr_raw = getOptInt(args, "address") orelse return formatJsonRpcError(gpa, id, -32602, "missing required integer param: address");
        const len_raw = getOptInt(args, "length") orelse 64;
        if (addr_raw < 0 or addr_raw > std.math.maxInt(u32) or len_raw < 1 or len_raw > 4096) {
            return formatJsonRpcError(gpa, id, -32602, "address must be u32 and length must be 1..4096");
        }
        const op = &(sess.opened orelse return formatToolTextResult(gpa, id, "no active session; call ereader_load_firmware first", true));
        const s = op.session();
        if (!s.hasCore(core)) return formatToolTextResult(gpa, id, "requested core is not loaded", true);
        const buf = try gpa.alloc(u8, @intCast(len_raw));
        defer gpa.free(buf);
        s.read(core, @intCast(addr_raw), buf) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "memory read failed: {s}", .{@errorName(err)}) catch "memory read failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.print("{{\"core\":\"{s}\",\"address\":\"0x{x:0>8}\",\"length\":{d},\"hex\":\"", .{ @tagName(core), @as(u32, @intCast(addr_raw)), buf.len });
        for (buf) |b| try out.writer.print("{x:0>2}", .{b});
        try out.writer.writeAll("\",\"words_le\":[");
        var off: usize = 0;
        var first = true;
        while (off + 4 <= buf.len) : (off += 4) {
            if (!first) try out.writer.writeByte(',');
            first = false;
            const w32 = std.mem.readInt(u32, buf[off..][0..4], .little);
            try out.writer.print("\"0x{x:0>8}\"", .{w32});
        }
        try out.writer.writeAll("]}");
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_peripheral_state")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        sess.formatTelemetryJson(&out.writer) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "peripheral_state failed: {s}", .{@errorName(err)}) catch "peripheral_state failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_capture_epd")) {
        const op = &(sess.opened orelse return formatToolTextResult(gpa, id, "no active session; call ereader_load_firmware first", true));
        const st = board.EreaderState.fromBoard(op.board()) orelse return formatToolTextResult(gpa, id, "missing ereader board state", true);
        const png_bytes = try encodeGray4ToPng(gpa, st.epd.visible, epd_panel.width, epd_panel.height);
        defer gpa.free(png_bytes);

        const out_path = getOptString(args, "output_path");
        if (out_path) |p| {
            const f = std.Io.Dir.cwd().createFile(sess.io, p, .{}) catch |err| {
                var eb: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&eb, "failed to create output_path: {s}", .{@errorName(err)}) catch "failed to create output_path";
                return formatToolTextResult(gpa, id, msg, true);
            };
            defer f.close(sess.io);
            try f.writeStreamingAll(sess.io, png_bytes);
        }

        var non_white: usize = 0;
        for (st.epd.visible) |b| {
            if ((b >> 4) != 0xF) non_white += 1;
            if ((b & 0xF) != 0xF) non_white += 1;
        }
        const nw_pct_x100: u64 = (@as(u64, non_white) * 10000) / (@as(u64, epd_panel.width) * epd_panel.height);

        var meta: std.Io.Writer.Allocating = .init(gpa);
        defer meta.deinit();
        try meta.writer.print(
            "{{\"width\":{d},\"height\":{d},\"mode\":\"L\",\"refresh_count\":{d},\"visible_crc32\":\"0x{x:0>8}\"," ++
                "\"non_white_pct\":{d}.{d:0>2},\"png_bytes\":{d},\"output_path\":",
            .{ epd_panel.width, epd_panel.height, st.epd.refresh_count, st.epd.visibleCrc32(), nw_pct_x100 / 100, nw_pct_x100 % 100, png_bytes.len },
        );
        if (out_path) |p| {
            try std.json.Stringify.value(p, .{}, &meta.writer);
        } else {
            try meta.writer.writeAll("null");
        }
        try meta.writer.writeByte('}');

        const inc_b64 = getOptBool(args, "include_base64") orelse false;
        if (!inc_b64) return formatToolTextResult(gpa, id, meta.written(), false);

        const b64_len = std.base64.standard.Encoder.calcSize(png_bytes.len);
        const b64 = try gpa.alloc(u8, b64_len);
        defer gpa.free(b64);
        _ = std.base64.standard.Encoder.encode(b64, png_bytes);

        var resp: std.Io.Writer.Allocating = .init(gpa);
        errdefer resp.deinit();
        try resp.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&resp.writer, id);
        try resp.writer.writeAll(",\"result\":{\"content\":[{\"type\":\"text\",\"text\":");
        try std.json.Stringify.value(meta.written(), .{}, &resp.writer);
        try resp.writer.writeAll("},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"");
        try resp.writer.writeAll(b64);
        try resp.writer.writeAll("\"}],\"isError\":false}}\n");
        return resp.toOwnedSlice();
    }

    if (std.mem.eql(u8, name, "ereader_touch_tap")) {
        const x_raw = getOptInt(args, "x") orelse return formatJsonRpcError(gpa, id, -32602, "missing required integer param: x");
        const y_raw = getOptInt(args, "y") orelse return formatJsonRpcError(gpa, id, -32602, "missing required integer param: y");
        const p_raw = getOptInt(args, "pressure") orelse 180;
        const r_raw = getOptInt(args, "run_rounds") orelse 45;
        if (x_raw < 0 or x_raw >= epd_panel.width or y_raw < 0 or y_raw >= epd_panel.height or p_raw < 1 or p_raw > 255 or r_raw < 1 or r_raw > 100) {
            return formatJsonRpcError(gpa, id, -32602, "touch coords/pressure/run_rounds out of range");
        }
        const res = sess.touchTap(@intCast(x_raw), @intCast(y_raw), @intCast(p_raw), @intCast(r_raw)) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "touch_tap failed: {s}", .{@errorName(err)}) catch "touch_tap failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.print(
            "{{\"x\":{d},\"y\":{d},\"rounds_run\":{d},\"down_acked\":{},\"up_acked\":{}," ++
                "\"refresh_before\":{d},\"refresh_after\":{d},\"crc_before\":\"0x{x:0>8}\",\"crc_after\":\"0x{x:0>8}\",\"state\":",
            .{ x_raw, y_raw, res.rounds_run, res.down_acked, res.up_acked, res.refresh_before, res.refresh_after, res.crc_before, res.crc_after },
        );
        try sess.formatTelemetryJson(&out.writer);
        try out.writer.writeByte('}');
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_sd_attach")) {
        const img_path = getOptString(args, "image_path");
        const size_raw = getOptInt(args, "size_mb") orelse 64;
        if (size_raw < 1 or size_raw > 512) return formatJsonRpcError(gpa, id, -32602, "size_mb must be 1..512");
        const fmt32 = getOptBool(args, "format_fat32") orelse (img_path == null);
        const label = getOptString(args, "label") orelse "EREADER";
        const writable = getOptBool(args, "writable") orelse false;
        sess.attachSdCard(img_path, @intCast(size_raw), fmt32, label, writable) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "sd_attach failed: {s}", .{@errorName(err)}) catch "sd_attach failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll("{\"attached\":true,\"state\":");
        try sess.formatTelemetryJson(&out.writer);
        try out.writer.writeByte('}');
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_sd_eject")) {
        const sync = getOptBool(args, "sync_to_disk") orelse true;
        sess.ejectSdCard(sync) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "sd_eject failed: {s}", .{@errorName(err)}) catch "sd_eject failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll("{\"ejected\":true,\"state\":");
        try sess.formatTelemetryJson(&out.writer);
        try out.writer.writeByte('}');
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    if (std.mem.eql(u8, name, "ereader_control")) {
        const cmd = getOptString(args, "cmd") orelse
            return formatJsonRpcError(gpa, id, -32602, "missing required string param: cmd");
        const arg = getOptString(args, "arg") orelse "";
        const op = &(sess.opened orelse return formatToolTextResult(gpa, id, "no active session; call ereader_load_firmware first", true));
        const mounted = if (op.board().custom_part) |*p| p else return formatToolTextResult(gpa, id, "missing custom part", true);
        var ctl_buf: [256]u8 = undefined;
        const reply = mounted.control(cmd, arg, &ctl_buf) catch |err| {
            var eb: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&eb, "control failed: {s}", .{@errorName(err)}) catch "control failed";
            return formatToolTextResult(gpa, id, msg, true);
        };
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll("{\"ok\":true,\"reply\":");
        try std.json.Stringify.value(reply, .{}, &out.writer);
        try out.writer.writeByte('}');
        return formatToolTextResult(gpa, id, out.written(), false);
    }

    var eb: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&eb, "Unknown tool: {s}", .{name}) catch "Unknown tool";
    return formatJsonRpcError(gpa, id, -32602, msg);
}

pub fn handleLine(sess: *LiveSession, line: []const u8) !?[]u8 {
    const gpa = sess.allocator;
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;

    var parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch {
        return try formatJsonRpcError(gpa, null, -32700, "Parse error");
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return try formatJsonRpcError(gpa, null, -32600, "Invalid Request");
    }
    const obj = parsed.value.object;
    const id = obj.get("id");
    const method_val = obj.get("method") orelse {
        return try formatJsonRpcError(gpa, id, -32600, "Missing method");
    };
    if (method_val != .string) {
        return try formatJsonRpcError(gpa, id, -32600, "Method must be string");
    }
    const method = method_val.string;

    // Notifications require no JSON-RPC response.
    if (std.mem.startsWith(u8, method, "notifications/")) return null;

    if (std.mem.eql(u8, method, "initialize")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&out.writer, id);
        try out.writer.writeAll(
            ",\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}}," ++
                "\"serverInfo\":{\"name\":\"ra8-dap-ereader-mcp\",\"version\":\"0.1.0\"}}}\n",
        );
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "ping")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&out.writer, id);
        try out.writer.writeAll(",\"result\":{}}\n");
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "tools/list")) {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
        try writeId(&out.writer, id);
        try out.writer.writeAll(",\"result\":");
        try out.writer.writeAll(tools_list_json);
        try out.writer.writeAll("}\n");
        return try out.toOwnedSlice();
    }

    if (std.mem.eql(u8, method, "tools/call")) {
        const params_val = obj.get("params") orelse return try formatJsonRpcError(gpa, id, -32602, "Missing params");
        if (params_val != .object) return try formatJsonRpcError(gpa, id, -32602, "params must be object");
        const name_val = params_val.object.get("name") orelse return try formatJsonRpcError(gpa, id, -32602, "Missing tool name");
        if (name_val != .string) return try formatJsonRpcError(gpa, id, -32602, "Tool name must be string");
        var empty_map: std.json.ObjectMap = .empty;
        defer empty_map.deinit(gpa);
        const args_obj = if (params_val.object.get("arguments")) |av| switch (av) {
            .object => |m| m,
            .null => empty_map,
            else => return try formatJsonRpcError(gpa, id, -32602, "arguments must be object"),
        } else empty_map;
        return try handleToolCall(sess, id, name_val.string, args_obj);
    }

    if (id == null) return null;
    return try formatJsonRpcError(gpa, id, -32601, "Method not found");
}

pub fn runStdio(gpa: std.mem.Allocator, io: std.Io, registry: *const ra8.board.BoardRegistry) !u8 {
    return runStdioWithOptions(gpa, io, registry, .{});
}

pub fn runStdioWithOptions(
    gpa: std.mem.Allocator,
    io: std.Io,
    registry: *const ra8.board.BoardRegistry,
    options: RunOptions,
) !u8 {
    var sess = LiveSession.initWithOptions(gpa, io, registry, options);
    defer sess.deinit();

    var rbuf: [8192]u8 = undefined;
    var stdin_r = std.Io.File.stdin().readerStreaming(io, &rbuf);
    var wbuf: [8192]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writerStreaming(io, &wbuf);

    var line_buf: std.ArrayList(u8) = .empty;
    defer line_buf.deinit(gpa);

    while (true) {
        const chunk = stdin_r.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        var consumed: usize = 0;
        while (consumed < chunk.len) {
            const rem = chunk[consumed..];
            if (std.mem.indexOfScalar(u8, rem, '\n')) |nl| {
                if (line_buf.items.len + nl <= max_line_bytes) {
                    try line_buf.appendSlice(gpa, rem[0..nl]);
                    if (try handleLine(&sess, line_buf.items)) |resp| {
                        defer gpa.free(resp);
                        try stdout_w.interface.writeAll(resp);
                        try stdout_w.interface.flush();
                    }
                } else {
                    const err_resp = try formatJsonRpcError(gpa, null, -32600, "Line too large");
                    defer gpa.free(err_resp);
                    try stdout_w.interface.writeAll(err_resp);
                    try stdout_w.interface.flush();
                }
                line_buf.clearRetainingCapacity();
                consumed += nl + 1;
            } else {
                if (line_buf.items.len + rem.len <= max_line_bytes) {
                    try line_buf.appendSlice(gpa, rem);
                }
                consumed += rem.len;
            }
        }
        stdin_r.interface.toss(chunk.len);
    }
    if (line_buf.items.len > 0) {
        if (try handleLine(&sess, line_buf.items)) |resp| {
            defer gpa.free(resp);
            try stdout_w.interface.writeAll(resp);
            try stdout_w.interface.flush();
        }
    }
    return 0;
}

test "mcp_server handles initialize, tools/list, error recovery, and gray4 PNG encoding" {
    const gpa = std.testing.allocator;
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    var sess = LiveSession.init(gpa, std.testing.io, &reg);
    defer sess.deinit();

    // 1. initialize
    const r_init = (try handleLine(&sess, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}")).?;
    defer gpa.free(r_init);
    try std.testing.expect(std.mem.indexOf(u8, r_init, "\"protocolVersion\":\"2025-06-18\"") != null);

    // 2. notification returns null
    try std.testing.expect((try handleLine(&sess, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")) == null);

    // 3. tools/list returns all 11 ereader tools (including SD attach/eject + control)
    const r_list = (try handleLine(&sess, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}")).?;
    defer gpa.free(r_list);
    try std.testing.expect(std.mem.indexOf(u8, r_list, "ereader_capture_epd") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_list, "ereader_touch_tap") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_list, "ereader_sd_attach") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_list, "ereader_sd_eject") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_list, "ereader_control") != null);

    // 4. malformed JSON & unknown tool return clean JSON-RPC errors without crashing
    const r_bad = (try handleLine(&sess, "{not valid json")).?;
    defer gpa.free(r_bad);
    try std.testing.expect(std.mem.indexOf(u8, r_bad, "-32700") != null);

    const r_unk = (try handleLine(&sess, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"no_such_tool\",\"arguments\":{}}}")).?;
    defer gpa.free(r_unk);
    try std.testing.expect(std.mem.indexOf(u8, r_unk, "-32602") != null);

    // 5. valid ping still succeeds after errors
    const r_ping = (try handleLine(&sess, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}")).?;
    defer gpa.free(r_ping);
    try std.testing.expect(std.mem.indexOf(u8, r_ping, "\"result\":{}") != null);

    // 6. encodeGray4ToPng produces valid PNG signature + IHDR + IDAT + IEND
    const px = [_]u8{ 0x0F, 0x84, 0xF0, 0x48 };
    const png = try encodeGray4ToPng(gpa, &px, 4, 2);
    defer gpa.free(png);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A }, png[0..8]);
    try std.testing.expect(std.mem.indexOf(u8, png, "IHDR") != null);
    try std.testing.expect(std.mem.indexOf(u8, png, "IDAT") != null);
    try std.testing.expect(std.mem.indexOf(u8, png, "IEND") != null);
}

test "mcp_server supports ereader_sd_attach (FAT32 format), ereader_sd_eject, and ereader_control" {
    const gpa = std.testing.allocator;
    var reg = ra8.board.BoardRegistry.init();
    try board.register(&reg);
    var sess = LiveSession.init(gpa, std.testing.io, &reg);
    defer sess.deinit();

    // Open minimal ARM session via LiveSession so SDHI1 + custom part are mounted.
    const elf = @import("scenarios.zig").buildMinimalArmElf();
    sess.opened = try ra8.session.openWithRegistry(
        gpa,
        std.testing.io,
        .{ .elf_bytes = &elf, .history_frames = 0 },
        &reg,
        board.part_name,
    );

    // 1. Format and attach a fresh 64 MiB FAT32 card via MCP JSON-RPC.
    const r_att = (try handleLine(
        &sess,
        "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"ereader_sd_attach\",\"arguments\":{\"size_mb\":64,\"format_fat32\":true,\"label\":\"EREADER\"}}}",
    )).?;
    defer gpa.free(r_att);
    try std.testing.expect(std.mem.indexOf(u8, r_att, "\\\"attached\\\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_att, "\\\"mounted_sdhi\\\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_att, "\"isError\":false") != null);

    // 2. Invoke a live parts/board control knob over MCP JSON-RPC.
    const r_ctl = (try handleLine(
        &sess,
        "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"ereader_control\",\"arguments\":{\"cmd\":\"wifi.telemetry\",\"arg\":\"-55,-95,40,866\"}}}",
    )).?;
    defer gpa.free(r_ctl);
    try std.testing.expect(std.mem.indexOf(u8, r_ctl, "\"isError\":false") != null);

    // 3. Eject the SD card over MCP JSON-RPC.
    const r_ej = (try handleLine(
        &sess,
        "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{\"name\":\"ereader_sd_eject\",\"arguments\":{\"sync_to_disk\":false}}}",
    )).?;
    defer gpa.free(r_ej);
    try std.testing.expect(std.mem.indexOf(u8, r_ej, "\\\"ejected\\\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_ej, "\\\"mounted_sdhi\\\":false") != null);
}
