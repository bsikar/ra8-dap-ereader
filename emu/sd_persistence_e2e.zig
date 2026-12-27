//! Real virtual microSD FAT32 persistence + full hardware bus E2E test suite
//! for `bsikar/ra8-dap-ereader` on `ra8-emulator` (`ra8p1` + `parts/`):
//! - Test A: Detached SD honesty (`Settings -> Storage` unmounted, Camera refuses capture)
//! - Test B: Real `SDHI1` FAT32 write (`/DCIM/RA8CAM/IMG_0001.JPG` + `/STATE/RECENT.BIN`),
//!   host `.img` readback verification, and cold-reboot persistence in a fresh emulator session
//! - Test C: Clean `Settings -> Safe Eject` (0 faults) vs abrupt hot-eject (`SD_UNSAFE_HOT_EJECT`)
//! - Test D: Live `ESP32-C6` (`SCI0`), `FSC-BT1058` (`SCI5`), `GPT10` -> `TPS61165` frontlight,
//!   and `IMX708` + `CEU` capture roundtrip.
const std = @import("std");
const ra8 = @import("ra8");

const board = @import("parts");
const e2e_boot = @import("e2e_boot.zig");
const mcp_main = @import("mcp_main.zig");
const pins = board.pins;

const ipc_base: u32 = 0x2218_0000;
const hw_mirror_base: u32 = ipc_base + 0xC0;
const hw_mirror_magic: u32 = 0x5241_3853;

const MirrorSnap = struct {
    magic: u32,
    seq: u32,
    sd_present: u8,
    sd_mounted: u8,
    sd_stats_valid: u8,
    sd_safe_ejected: u8,
    sd_total_mib: u32,
    sd_free_mib: u32,
    sd_free_kb: u32,
    sd_photos_count: u16,
    sd_books_count: u16,
    sd_music_count: u16,
    sd_state_loaded_mask: u16,
    wifi_connected: u8,
    wifi_rssi_dbm: i8,
    wifi_noise_dbm: i8,
    wifi_snr_db: u8,
    wifi_channel: u8,
    wifi_valid: u8,
    wifi_rate_mbps: u16,
    bt_connected: u8,
    bt_rssi_dbm: i8,
    bt_tx_power_dbm: i8,
    bt_snr_db: u8,
    bt_lq_pct: u8,
    bt_peer_batt_pct: u8,
    bt_bitrate_kbps: u16,
    bt_valid: u8,
    cam_backend_ready: u8,
    cam_has_preview: u8,
    cam_captures_saved: u8,
    cam_exposure_us: u32,
    cam_iso: u16,
    fl_cool_lvl: u8,
    fl_warm_lvl: u8,
    recent_count: u8,
    cam_aperture_tenths: u8,
    sd_saves_count: u16,
};

fn readMirror(sess: anytype) !MirrorSnap {
    var raw: [64]u8 = undefined;
    try sess.read(.cpu0, hw_mirror_base, &raw);
    return .{
        .magic = std.mem.readInt(u32, raw[0..4], .little),
        .seq = std.mem.readInt(u32, raw[4..8], .little),
        .sd_present = raw[8],
        .sd_mounted = raw[9],
        .sd_stats_valid = raw[10],
        .sd_safe_ejected = raw[11],
        .sd_total_mib = std.mem.readInt(u32, raw[12..16], .little),
        .sd_free_mib = std.mem.readInt(u32, raw[16..20], .little),
        .sd_free_kb = std.mem.readInt(u32, raw[20..24], .little),
        .sd_photos_count = std.mem.readInt(u16, raw[24..26], .little),
        .sd_books_count = std.mem.readInt(u16, raw[26..28], .little),
        .sd_music_count = std.mem.readInt(u16, raw[28..30], .little),
        .sd_state_loaded_mask = std.mem.readInt(u16, raw[30..32], .little),
        .wifi_connected = raw[32],
        .wifi_rssi_dbm = @bitCast(raw[33]),
        .wifi_noise_dbm = @bitCast(raw[34]),
        .wifi_snr_db = raw[35],
        .wifi_channel = raw[36],
        .wifi_valid = raw[37],
        .wifi_rate_mbps = std.mem.readInt(u16, raw[38..40], .little),
        .bt_connected = raw[40],
        .bt_rssi_dbm = @bitCast(raw[41]),
        .bt_tx_power_dbm = @bitCast(raw[42]),
        .bt_snr_db = raw[43],
        .bt_lq_pct = raw[44],
        .bt_peer_batt_pct = raw[45],
        .bt_bitrate_kbps = std.mem.readInt(u16, raw[46..48], .little),
        .bt_valid = raw[48],
        .cam_backend_ready = raw[49],
        .cam_has_preview = raw[50],
        .cam_captures_saved = raw[51],
        .cam_exposure_us = std.mem.readInt(u32, raw[52..56], .little),
        .cam_iso = std.mem.readInt(u16, raw[56..58], .little),
        .fl_cool_lvl = raw[58],
        .fl_warm_lvl = raw[59],
        .recent_count = raw[60],
        .cam_aperture_tenths = raw[61],
        .sd_saves_count = std.mem.readInt(u16, raw[62..64], .little),
    };
}

fn stepCpu0(sess: anytype, started: *bool, insns: u64) !void {
    try sess.setRunBudget(.cpu0, insns);
    const ended = if (!started.*) try sess.run(.cpu0, .run) else try sess.run(.cpu0, .cont);
    started.* = true;
    try std.testing.expectEqual(ra8.session.api.Ended.count, ended);
}

fn bootUntilReady(sess: anytype, state: *board.EreaderState, started: *bool) !MirrorSnap {
    var rounds: usize = 0;
    while (rounds < 60) : (rounds += 1) {
        try stepCpu0(sess, started, 2_500_000);
        const m = try readMirror(sess);
        if (m.magic == hw_mirror_magic and m.seq >= 2 and state.epd.refresh_count >= 1) {
            return m;
        }
    }
    return error.BootTimeout;
}

fn tapAndSettle(
    sess: anytype,
    mounted: anytype,
    state: *board.EreaderState,
    started: *bool,
    x: u16,
    y: u16,
    extra_rounds: usize,
) !void {
    var pre: usize = 0;
    while (state.touch.report_pending and pre < 40) : (pre += 1) {
        try stepCpu0(sess, started, 2_500_000);
    }
    try std.testing.expect(!state.touch.report_pending);

    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .down, .x = x, .y = y, .pressure = 200 }));
    var dr: usize = 0;
    while (state.touch.report_pending and dr < 40) : (dr += 1) {
        try stepCpu0(sess, started, 2_500_000);
    }
    try std.testing.expect(!state.touch.report_pending);

    try std.testing.expect(mounted.injectTouch(.{ .id = 0, .action = .up, .x = x, .y = y, .pressure = 0 }));
    var ur: usize = 0;
    while (state.touch.report_pending and ur < 40) : (ur += 1) {
        try stepCpu0(sess, started, 2_500_000);
    }
    try std.testing.expect(!state.touch.report_pending);

    var sr: usize = 0;
    while (sr < extra_rounds) : (sr += 1) {
        try stepCpu0(sess, started, 2_500_000);
    }
}

/// Minimal host-side FAT32 file reader directly over raw `.img` bytes to prove
/// host-visible persistence without depending on firmware code.
fn readFat32FileFromImage(allocator: std.mem.Allocator, img: []const u8, abs_path: []const u8) ![]u8 {
    if (img.len < 512 or img[510] != 0x55 or img[511] != 0xAA) return error.InvalidFat32;
    const spc: u32 = img[13];
    const rsvd: u32 = std.mem.readInt(u16, img[14..16], .little);
    const num_fats: u32 = img[16];
    const fat_sz: u32 = std.mem.readInt(u32, img[36..40], .little);
    const root_clus: u32 = std.mem.readInt(u32, img[44..48], .little);
    const fat_start_lba: u32 = rsvd;
    const data_start_lba: u32 = rsvd + num_fats * fat_sz;

    var cur_clus: u32 = root_clus;
    var cur_size: u32 = 0;
    var cur_is_dir = true;

    var it = std.mem.splitScalar(u8, abs_path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        if (!cur_is_dir) return error.NotADirectory;
        var found = false;
        var clus: ?u32 = cur_clus;
        while (clus) |c| {
            const base_off: usize = @as(usize, data_start_lba + (c - 2) * spc) * 512;
            const clus_bytes: usize = @as(usize, spc) * 512;
            var off: usize = 0;
            while (off < clus_bytes) : (off += 32) {
                const ent = img[base_off + off ..][0..32];
                if (ent[0] == 0x00) break;
                if (ent[0] == 0xE5 or ent[11] == 0x0F or (ent[11] & 0x08) != 0) continue;
                var nbuf: [13]u8 = undefined;
                const stem = std.mem.trimEnd(u8, ent[0..8], " ");
                const ext = std.mem.trimEnd(u8, ent[8..11], " ");
                var nlen: usize = 0;
                @memcpy(nbuf[0..stem.len], stem);
                nlen += stem.len;
                if (ext.len > 0) {
                    nbuf[nlen] = '.';
                    nlen += 1;
                    @memcpy(nbuf[nlen .. nlen + ext.len], ext);
                    nlen += ext.len;
                }
                if (std.ascii.eqlIgnoreCase(nbuf[0..nlen], seg)) {
                    const hi: u32 = std.mem.readInt(u16, ent[20..22], .little);
                    const lo: u32 = std.mem.readInt(u16, ent[26..28], .little);
                    cur_clus = (hi << 16) | lo;
                    cur_size = std.mem.readInt(u32, ent[28..32], .little);
                    cur_is_dir = (ent[11] & 0x10) != 0;
                    found = true;
                    break;
                }
            }
            if (found) break;
            const fat_off: usize = @as(usize, fat_start_lba) * 512 + @as(usize, c) * 4;
            const next = std.mem.readInt(u32, img[fat_off..][0..4], .little) & 0x0FFF_FFFF;
            clus = if (next >= 0x0FFF_FFF8 or next < 2) null else next;
        }
        if (!found) return error.FileNotFound;
    }

    if (cur_is_dir) return error.IsADirectory;
    const out = try allocator.alloc(u8, cur_size);
    errdefer allocator.free(out);
    var written: usize = 0;
    var clus: ?u32 = if (cur_size > 0) cur_clus else null;
    while (clus) |c| {
        if (written >= out.len) break;
        const base_off: usize = @as(usize, data_start_lba + (c - 2) * spc) * 512;
        const clus_bytes: usize = @as(usize, spc) * 512;
        const take = @min(clus_bytes, out.len - written);
        @memcpy(out[written .. written + take], img[base_off .. base_off + take]);
        written += take;
        const fat_off: usize = @as(usize, fat_start_lba) * 512 + @as(usize, c) * 4;
        const next = std.mem.readInt(u32, img[fat_off..][0..4], .little) & 0x0FFF_FFFF;
        clus = if (next >= 0x0FFF_FFF8 or next < 2) null else next;
    }
    return out;
}

test "Test A: Detached microSD boots honestly unmounted and Camera refuses capture" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const sess = opened.session();
    const brd = opened.board();
    const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
    sess.history = null;
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

    // Detach SD card before CPU0 boots.
    var ctl: [64]u8 = undefined;
    _ = try mounted.control("sd.present", "0", &ctl);

    var started = false;
    const m0 = try bootUntilReady(sess, state, &started);
    try std.testing.expectEqual(@as(u8, 0), m0.sd_present);
    try std.testing.expectEqual(@as(u8, 0), m0.sd_mounted);
    try std.testing.expectEqual(@as(u8, 0), m0.sd_stats_valid);
    try std.testing.expectEqual(@as(u32, 0), m0.sd_total_mib);
    try std.testing.expectEqual(@as(u32, 0), m0.sd_free_kb);
    try std.testing.expectEqual(@as(u32, 0), brd.card.writes);

    // Open Camera and wait >= 215 ms for CAM_PWUP (R374/C367), then press shutter with no SD card -> honestly refuses save.
    try tapAndSettle(sess, mounted, state, &started, 275, 430, 1);
    var r: usize = 0;
    while (r < 35) : (r += 1) {
        try stepCpu0(sess, &started, 10_000_000);
        const m = try readMirror(sess);
        if (m.cam_backend_ready == 1 and m.cam_has_preview == 1) break;
    }
    _ = try mounted.control("cam.shutter", "1", &ctl);
    try stepCpu0(sess, &started, 2_500_000);
    try stepCpu0(sess, &started, 2_500_000);
    _ = try mounted.control("cam.shutter", "0", &ctl);

    const m1 = try readMirror(sess);
    try std.testing.expectEqual(@as(u8, 1), m1.cam_backend_ready);
    try std.testing.expectEqual(@as(u8, 1), m1.cam_has_preview);
    try std.testing.expectEqual(@as(u8, 0), m1.cam_captures_saved);
    try std.testing.expectEqual(@as(u32, 0), brd.card.writes);
}

test "Test B: Real FAT32 SD write persists to host .img and reloads across emulator cold reboot" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);
    try std.testing.expect(cpu0_elf.is_real_built_elf);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // --- Session 1: Mount fresh 64 MiB FAT32 SD, capture real color JPEG + RECENT.BIN, flush to host .img ---
    {
        var opened = try ra8.session.openWithRegistry(
            std.testing.allocator,
            std.testing.io,
            .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
            &reg,
            board.part_name,
        );
        defer opened.deinit();

        const sess = opened.session();
        const brd = opened.board();
        const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
        const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
        sess.history = null;
        board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

        // Format real 64 MiB FAT32 card on Board.host_card and attach to SDHI1.
        brd.host_card.release();
        try std.testing.expect(brd.host_card.img.resize(64 * 2048));
        _ = try ra8.components.sd_card.format.apply(&brd.host_card.img, .fat32, "EREADER");
        state.sd.setCardPresent(true);
        state.syncSdhiPresence();
        state.syncInputsToGpio(&brd.pins);

        var started = false;
        const m_boot = try bootUntilReady(sess, state, &started);
        try std.testing.expectEqual(@as(u8, 1), m_boot.sd_present);
        try std.testing.expectEqual(@as(u8, 1), m_boot.sd_mounted);
        try std.testing.expectEqual(@as(u8, 1), m_boot.sd_stats_valid);
        try std.testing.expect(m_boot.sd_total_mib >= 60);
        try std.testing.expect(m_boot.sd_free_kb >= 60_000);
        try std.testing.expect(brd.card.reads > 0);

        // Tap Camera card (275, 430), wait >= 215 ms for CAM_PWUP (R374/C367) + IMX708 + CEU preview, then press shutter!
        try tapAndSettle(sess, mounted, state, &started, 275, 430, 1);
        var wait_r: usize = 0;
        while (wait_r < 35) : (wait_r += 1) {
            try stepCpu0(sess, &started, 10_000_000);
            const m = try readMirror(sess);
            if (m.cam_backend_ready == 1 and m.cam_has_preview == 1) break;
        }
        const m_cam = try readMirror(sess);
        try std.testing.expectEqual(@as(u8, 1), m_cam.cam_backend_ready);
        try std.testing.expectEqual(@as(u8, 1), m_cam.cam_has_preview);
        try std.testing.expect(m_cam.cam_exposure_us > 0);
        try std.testing.expect(m_cam.cam_iso > 0);

        var ctl: [64]u8 = undefined;
        _ = try mounted.control("cam.shutter", "1", &ctl);
        var cap_r: usize = 0;
        while (cap_r < 60) : (cap_r += 1) {
            try stepCpu0(sess, &started, 2_500_000);
            const m = try readMirror(sess);
            if (m.cam_captures_saved >= 1) break;
        }
        _ = try mounted.control("cam.shutter", "0", &ctl);

        const m_saved = try readMirror(sess);
        try std.testing.expect(m_saved.cam_captures_saved >= 1);
        try std.testing.expect(m_saved.sd_saves_count >= 1);
        try std.testing.expect(brd.card.writes >= 35);

        // Persist SDHI1 virtual card to host file card.img.
        try ra8.host.disk_file.replace(std.testing.io, tmp.dir, "card.img", &brd.host_card);
    }

    // --- Host-side direct verification of card.img bytes ---
    const img_path = try tmp.dir.realPathFileAlloc(std.testing.io, "card.img", std.testing.allocator);
    defer std.testing.allocator.free(img_path);
    const saved_img = try ra8.host.disk_file.read(std.testing.allocator, std.testing.io, img_path, 128 * 1024 * 1024);
    defer std.testing.allocator.free(saved_img);

    const jpg_bytes = try readFat32FileFromImage(std.testing.allocator, saved_img, "/DCIM/RA8CAM/IMG_0001.JPG");
    defer std.testing.allocator.free(jpg_bytes);
    try verifyColorJpegSof0AndChroma(jpg_bytes, 224, 224);

    const recent_bytes = try readFat32FileFromImage(std.testing.allocator, saved_img, "/STATE/RECENT.BIN");
    defer std.testing.allocator.free(recent_bytes);
    try std.testing.expect(recent_bytes.len >= 492);
    try std.testing.expectEqualStrings("R8RC", recent_bytes[0..4]);
    const stored_crc = std.mem.readInt(u32, recent_bytes[488..492], .little);
    try std.testing.expectEqual(std.hash.Crc32.hash(recent_bytes[0..488]), stored_crc);
    try std.testing.expect(std.mem.indexOf(u8, recent_bytes, "IMG_0001.JPG") != null);

    // --- Session 2: Cold-boot a brand new emulator loading saved_img and confirm CPU0 reloads state ---
    {
        var opened2 = try ra8.session.openWithRegistry(
            std.testing.allocator,
            std.testing.io,
            .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
            &reg,
            board.part_name,
        );
        defer opened2.deinit();

        const sess2 = opened2.session();
        const brd2 = opened2.board();
        const state2 = board.EreaderState.fromBoard(brd2) orelse return error.TestUnexpectedResult;
        sess2.history = null;
        board.driveGpioOutput(&brd2.pins, pins.power_kill_n, true);

        brd2.host_card.release();
        try brd2.host_card.loadBytes(saved_img);
        state2.sd.setCardPresent(true);
        state2.syncSdhiPresence();
        state2.syncInputsToGpio(&brd2.pins);

        var started2 = false;
        const m_reboot = try bootUntilReady(sess2, state2, &started2);
        try std.testing.expectEqual(@as(u8, 1), m_reboot.sd_mounted);
        try std.testing.expect(m_reboot.sd_photos_count >= 1);
        try std.testing.expect((m_reboot.sd_state_loaded_mask & 0x04) != 0); // /STATE/RECENT.BIN restored
        try std.testing.expect((m_reboot.sd_state_loaded_mask & 0x08) != 0); // /DCIM/RA8CAM JPG restored
        try std.testing.expect(m_reboot.recent_count >= 1);
    }
}

test "Test C: Settings Safe Eject powers down SD rails cleanly (0 faults) vs abrupt hot-eject fault" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const sess = opened.session();
    const brd = opened.board();
    const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
    sess.history = null;
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

    brd.host_card.release();
    try std.testing.expect(brd.host_card.img.resize(64 * 2048));
    _ = try ra8.components.sd_card.format.apply(&brd.host_card.img, .fat32, "EREADER");
    state.sd.setCardPresent(true);
    state.syncSdhiPresence();
    state.syncInputsToGpio(&brd.pins);

    var started = false;
    const m0 = try bootUntilReady(sess, state, &started);
    try std.testing.expectEqual(@as(u8, 1), m0.sd_mounted);
    try std.testing.expect(state.sd.sd_pwr_en and state.sd.sd_io_req);

    // Tap Settings (797, 430) -> Storage row (536, 548) -> Safe Eject pill (950, 158).
    try tapAndSettle(sess, mounted, state, &started, 797, 430, 1);
    try tapAndSettle(sess, mounted, state, &started, 536, 548, 1);
    try tapAndSettle(sess, mounted, state, &started, 950, 158, 2);

    const m_ej = try readMirror(sess);
    try std.testing.expectEqual(@as(u8, 0), m_ej.sd_mounted);
    try std.testing.expectEqual(@as(u8, 1), m_ej.sd_safe_ejected);
    try std.testing.expect(!state.sd.sd_pwr_en);
    try std.testing.expect(!state.sd.sd_io_req);

    // Now physically remove card: 0 unsafe hot-eject faults!
    var ctl: [64]u8 = undefined;
    _ = try mounted.control("sd.present", "0", &ctl);
    try std.testing.expect(!state.sd.unsafe_hot_eject_latched);
    try std.testing.expect(!ra8.session.custom_part.faultReport(brd).hasCritical());

    // Step CPU0 until it observes card removal, then re-insert card -> auto-mounts!
    var rm_r: usize = 0;
    while (rm_r < 12) : (rm_r += 1) {
        try stepCpu0(sess, &started, 2_500_000);
        if ((try readMirror(sess)).sd_present == 0) break;
    }
    try std.testing.expectEqual(@as(u8, 0), (try readMirror(sess)).sd_present);
    _ = try mounted.control("sd.present", "1", &ctl);
    var remount_r: usize = 0;
    while (remount_r < 20) : (remount_r += 1) {
        try stepCpu0(sess, &started, 2_500_000);
        if ((try readMirror(sess)).sd_mounted == 1) break;
    }
    try std.testing.expectEqual(@as(u8, 1), (try readMirror(sess)).sd_mounted);
    try std.testing.expect(state.sd.sd_pwr_en and state.sd.sd_io_req);

    // Abrupt unsafe hot-eject while rails are live -> latches SD_UNSAFE_HOT_EJECT + unmounts honestly!
    _ = try mounted.control("sd.present", "0", &ctl);
    try std.testing.expect(state.sd.unsafe_hot_eject_latched);
    try std.testing.expect(ra8.session.custom_part.faultReport(brd).hasCritical());
    var unm_r: usize = 0;
    while (unm_r < 15) : (unm_r += 1) {
        try stepCpu0(sess, &started, 2_500_000);
        if ((try readMirror(sess)).sd_mounted == 0) break;
    }
    const m_hot = try readMirror(sess);
    try std.testing.expectEqual(@as(u8, 0), m_hot.sd_present);
    try std.testing.expectEqual(@as(u8, 0), m_hot.sd_mounted);
    try std.testing.expectEqual(@as(u8, 0), m_hot.sd_stats_valid);
}

test "Test D: Live ESP32-C6 SCI0, FSC-BT1058 SCI5, and GPT10 frontlight hardware roundtrip" {
    var reg = try mcp_main.buildRegistry();
    const cpu0_elf = try e2e_boot.loadBootElf(
        std.testing.allocator,
        std.testing.io,
        e2e_boot.cpu0_elf_path,
        e2e_boot.cpu0_vector_vaddr,
        e2e_boot.cpu0_initial_sp,
    );
    defer std.testing.allocator.free(cpu0_elf.bytes);

    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = cpu0_elf.bytes, .history_frames = 0 },
        &reg,
        board.part_name,
    );
    defer opened.deinit();

    const sess = opened.session();
    const brd = opened.board();
    const state = board.EreaderState.fromBoard(brd) orelse return error.TestUnexpectedResult;
    const mounted = brd.custom_part orelse return error.TestUnexpectedResult;
    sess.history = null;
    board.driveGpioOutput(&brd.pins, pins.power_kill_n, true);

    var started = false;
    _ = try bootUntilReady(sess, state, &started);

    // 1. Power up ESP32-C6 (SCI0) + inject live 2.4 GHz Wi-Fi link telemetry (-54 dBm / -92 dBm => SNR 38 dB).
    var ctl: [64]u8 = undefined;
    board.driveGpioOutput(&brd.pins, pins.wifi_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.radio_reset_req_n, true);
    state.wifi.state = .connected;
    state.wifi.ipv4 = .{ 192, 0, 2, 42 };
    @memcpy(state.wifi.ssid_buf[0..6], "RA8Lab");
    state.wifi.ssid_len = 6;
    _ = try mounted.control("wifi.telemetry", "-54,-92,6,143", &ctl);

    // 2. Power up FSC-BT1058 (SCI5) per datasheet (PWR_EN=1, RESET_N=0 >=100 ms, SYS_CTRL=1 >20 ms, then RESET_N=1).
    board.driveGpioOutput(&brd.pins, pins.bt_pwr_en, true);
    board.driveGpioOutput(&brd.pins, pins.bt_sys_ctrl, true);
    state.bt.powered_since_ns = 0;
    state.bt.sys_ctrl_since_ns = 0;
    state.now_ns = @max(state.now_ns, 200_000_000);
    board.driveGpioOutput(&brd.pins, pins.bt_reset_n, true);
    _ = try mounted.control("bt.connect", "112233445566,FocalUtopia,LDAC,88", &ctl);
    _ = try mounted.control("bt.link", "-62,4,28,94,LDAC,990,88", &ctl);

    // 3. Tap Settings (797, 430) -> Display (536, 356) -> Warm slider (536, 190) -> Cool slider (788, 290).
    try tapAndSettle(sess, mounted, state, &started, 797, 430, 1);
    try tapAndSettle(sess, mounted, state, &started, 536, 356, 1);
    try tapAndSettle(sess, mounted, state, &started, 536, 190, 1);
    try tapAndSettle(sess, mounted, state, &started, 788, 290, 2);

    var radio_r: usize = 0;
    while (radio_r < 25) : (radio_r += 1) {
        try stepCpu0(sess, &started, 2_500_000);
        const m = try readMirror(sess);
        if (m.wifi_connected == 1 and m.bt_connected == 1 and m.fl_cool_lvl > 0 and m.fl_warm_lvl > 0) break;
    }

    const m = try readMirror(sess);
    try std.testing.expectEqual(@as(u8, 1), m.wifi_connected);
    try std.testing.expectEqual(@as(i8, -54), m.wifi_rssi_dbm);
    try std.testing.expectEqual(@as(i8, -92), m.wifi_noise_dbm);
    try std.testing.expectEqual(@as(u8, 38), m.wifi_snr_db);
    try std.testing.expectEqual(@as(u8, 6), m.wifi_channel);
    try std.testing.expectEqual(@as(u16, 143), m.wifi_rate_mbps);

    try std.testing.expectEqual(@as(u8, 1), m.bt_connected);
    try std.testing.expectEqual(@as(i8, -62), m.bt_rssi_dbm);
    try std.testing.expectEqual(@as(i8, 4), m.bt_tx_power_dbm);
    try std.testing.expectEqual(@as(u8, 28), m.bt_snr_db);
    try std.testing.expectEqual(@as(u8, 94), m.bt_lq_pct);
    try std.testing.expectEqual(@as(u16, 990), m.bt_bitrate_kbps);
    try std.testing.expectEqual(@as(u8, 88), m.bt_peer_batt_pct);

    try std.testing.expect(state.fl_drv.pwm_running);
    try std.testing.expectEqual(@as(u32, 25_000), state.fl_drv.pwm_freq_hz);
    try std.testing.expect(state.epd.frontlight.cool_permille > 0);
    try std.testing.expect(state.epd.frontlight.warm_permille > 0);
}

const TestJpegHuff = struct {
    counts: [17]u16 = @splat(0),
    symbols: [256]u8 = @splat(0),
    defined: bool = false,

    fn decode(self: *const TestJpegHuff, br: *TestJpegBits) !u8 {
        var code: i32 = 0;
        var first: i32 = 0;
        var index: usize = 0;
        for (1..17) |len| {
            code = (code << 1) | @as(i32, try br.readBit());
            const c: i32 = self.counts[len];
            if (code - c < first) return self.symbols[index + @as(usize, @intCast(code - first))];
            index += @as(usize, @intCast(c));
            first = (first + c) << 1;
        }
        return error.TestUnexpectedResult;
    }
};

const TestJpegBits = struct {
    src: []const u8,
    pos: usize,
    buf: u32 = 0,
    cnt: u6 = 0,

    fn fillByte(self: *TestJpegBits) !void {
        if (self.pos >= self.src.len) return error.TestUnexpectedResult;
        const b = self.src[self.pos];
        self.pos += 1;
        if (b == 0xFF) {
            if (self.pos >= self.src.len or self.src[self.pos] != 0x00) return error.TestUnexpectedResult;
            self.pos += 1;
        }
        self.buf = (self.buf << 8) | b;
        self.cnt += 8;
    }

    fn readBit(self: *TestJpegBits) !u1 {
        if (self.cnt == 0) try self.fillByte();
        self.cnt -= 1;
        return @truncate(self.buf >> @as(u5, @intCast(self.cnt)));
    }

    fn receiveExtend(self: *TestJpegBits, n: u5) !i32 {
        if (n == 0) return 0;
        while (self.cnt < n) try self.fillByte();
        self.cnt -= n;
        const v: i32 = @intCast((self.buf >> @as(u5, @intCast(self.cnt))) & ((@as(u32, 1) << n) - 1));
        return if (v < (@as(i32, 1) << (n - 1))) v - ((@as(i32, 1) << n) - 1) else v;
    }
};

fn decodeTestJpegBlock(br: *TestJpegBits, dc_h: *const TestJpegHuff, ac_h: *const TestJpegHuff, dc_pred: *i32) !struct { dc: i32, ac_nz: usize } {
    const ssss = try dc_h.decode(br);
    if (ssss > 11) return error.TestUnexpectedResult;
    const diff = try br.receiveExtend(@intCast(ssss));
    dc_pred.* += diff;
    var k: usize = 1;
    var ac_nz: usize = 0;
    while (k < 64) {
        const rs = try ac_h.decode(br);
        if (rs == 0) break;
        const r = rs >> 4;
        const s = rs & 0x0F;
        if (s == 0) {
            if (r == 15) {
                k += 16;
                continue;
            }
            break;
        }
        k += r;
        if (k >= 64 or s > 10) return error.TestUnexpectedResult;
        const ac = try br.receiveExtend(@intCast(s));
        if (ac != 0) ac_nz += 1;
        k += 1;
    }
    return .{ .dc = dc_pred.*, .ac_nz = ac_nz };
}

fn verifyColorJpegSof0AndChroma(jpg: []const u8, expected_w: u16, expected_h: u16) !void {
    try std.testing.expect(jpg.len > 600);
    try std.testing.expectEqual(@as(u8, 0xFF), jpg[0]);
    try std.testing.expectEqual(@as(u8, 0xD8), jpg[1]);
    try std.testing.expectEqual(@as(u8, 0xFF), jpg[jpg.len - 2]);
    try std.testing.expectEqual(@as(u8, 0xD9), jpg[jpg.len - 1]);

    var dc_huff: [4]TestJpegHuff = @splat(.{});
    var ac_huff: [4]TestJpegHuff = @splat(.{});
    var h_samp: [3]u8 = .{ 1, 1, 1 };
    var v_samp: [3]u8 = .{ 1, 1, 1 };
    var dc_tbl: [3]u8 = .{ 0, 1, 1 };
    var ac_tbl: [3]u8 = .{ 0, 1, 1 };
    var found_sof0 = false;
    var sos_data_pos: usize = 0;

    var pos: usize = 2;
    while (pos < jpg.len) {
        try std.testing.expectEqual(@as(u8, 0xFF), jpg[pos]);
        while (pos < jpg.len and jpg[pos] == 0xFF) : (pos += 1) {}
        if (pos >= jpg.len) break;
        const m = jpg[pos];
        pos += 1;
        if (m == 0xD9) break;
        const seg_len = std.mem.readInt(u16, jpg[pos..][0..2], .big);
        const seg = jpg[pos + 2 .. pos + seg_len];
        pos += seg_len;
        switch (m) {
            0xC0 => {
                found_sof0 = true;
                try std.testing.expectEqual(@as(u8, 8), seg[0]);
                try std.testing.expectEqual(expected_h, std.mem.readInt(u16, seg[1..3], .big));
                try std.testing.expectEqual(expected_w, std.mem.readInt(u16, seg[3..5], .big));
                try std.testing.expectEqual(@as(u8, 3), seg[5]);
                for (0..3) |ci| {
                    const samp = seg[6 + ci * 3 + 1];
                    h_samp[ci] = samp >> 4;
                    v_samp[ci] = samp & 0x0F;
                }
            },
            0xC4 => {
                var p: usize = 0;
                while (p < seg.len) {
                    const tc = seg[p] >> 4;
                    const th = seg[p] & 0x0F;
                    p += 1;
                    const dst = if (tc == 0) &dc_huff[th] else &ac_huff[th];
                    var total: usize = 0;
                    for (1..17) |l| {
                        dst.counts[l] = seg[p + l - 1];
                        total += dst.counts[l];
                    }
                    p += 16;
                    @memcpy(dst.symbols[0..total], seg[p .. p + total]);
                    dst.defined = true;
                    p += total;
                }
            },
            0xDA => {
                try std.testing.expectEqual(@as(u8, 3), seg[0]);
                for (0..3) |ci| {
                    dc_tbl[ci] = seg[1 + ci * 2 + 1] >> 4;
                    ac_tbl[ci] = seg[1 + ci * 2 + 1] & 0x0F;
                }
                sos_data_pos = pos;
                break;
            },
            else => {},
        }
    }

    try std.testing.expect(found_sof0);
    try std.testing.expect(sos_data_pos > 0 and sos_data_pos < jpg.len - 2);
    const mcu_w: usize = @as(usize, h_samp[0]) * 8;
    const mcu_h: usize = @as(usize, v_samp[0]) * 8;
    const mcus: usize = ((@as(usize, expected_w) + mcu_w - 1) / mcu_w) * ((@as(usize, expected_h) + mcu_h - 1) / mcu_h);
    var br = TestJpegBits{ .src = jpg, .pos = sos_data_pos };
    var dc_pred = [3]i32{ 0, 0, 0 };
    var max_abs_cb_dc: u32 = 0;
    var max_abs_cr_dc: u32 = 0;
    var cb_ac_nz: usize = 0;
    var cr_ac_nz: usize = 0;
    var y_min_dc: i32 = std.math.maxInt(i32);
    var y_max_dc: i32 = std.math.minInt(i32);
    for (0..mcus) |_| {
        for (0..3) |ci| {
            const blocks = @as(usize, h_samp[ci]) * @as(usize, v_samp[ci]);
            for (0..blocks) |_| {
                const res = try decodeTestJpegBlock(&br, &dc_huff[dc_tbl[ci]], &ac_huff[ac_tbl[ci]], &dc_pred[ci]);
                if (ci == 0) {
                    y_min_dc = @min(y_min_dc, res.dc);
                    y_max_dc = @max(y_max_dc, res.dc);
                } else if (ci == 1) {
                    max_abs_cb_dc = @max(max_abs_cb_dc, @abs(res.dc));
                    cb_ac_nz += res.ac_nz;
                } else {
                    max_abs_cr_dc = @max(max_abs_cr_dc, @abs(res.dc));
                    cr_ac_nz += res.ac_nz;
                }
            }
        }
    }
    try std.testing.expect(y_max_dc > y_min_dc);
    try std.testing.expect(max_abs_cb_dc > 0 or cb_ac_nz > 0);
    try std.testing.expect(max_abs_cr_dc > 0 or cr_ac_nz > 0);
}
