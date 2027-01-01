//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Cortex-M85 (CPU0) <-> Cortex-M33 (CPU1) shared-SRAM IPC mailbox, `fw_rpc`
//! SPSC ring layout, and Armv8-M PMSAv8 non-cacheable MPU region descriptors.
//!
//! Placed in upper on-chip SRAM (`0x2218_0000..0x2219_0000`, 64 KiB) strictly
//! disjoint from `SRAM_CPU0` (`0x2200_0000`), `NOINIT_CRASHLOG` (`0x220F_FF00`),
//! `.fwapp` sandbox SRAM (`0x2210_0000..0x2218_0000`), and `SRAM_CPU1` (`0x2219_0000`).

const std = @import("std");
const builtin = @import("builtin");
const memory_map = @import("memory_map.zig");
const hal_mmio = @import("hal_mmio.zig");

/// Cortex-M85 D-Cache line size and Armv8-M PMSAv8 MPU base/limit granularity.
pub const cacheline_bytes: u32 = 32;
pub const pmsav8_granularity_bytes: u32 = 32;

/// Mailbox magic (`"RA8I"` = `0x5241_3849`) and ABI version.
pub const mailbox_magic: u32 = 0x5241_3849;
pub const mailbox_version: u16 = 1;

/// Shared IPC SRAM region bounds (64 KiB directly below `SRAM_CPU1`).
pub const region_base: u32 = 0x2218_0000;
pub const region_size: u32 = 64 * 1024;
pub const region_end_exclusive: u32 = region_base + region_size;

pub const SubRegion = struct {
    name: []const u8,
    base: u32,
    size: u32,
    require_power_of_two: bool = false,

    pub fn endExclusive(self: SubRegion) u64 {
        return @as(u64, self.base) + @as(u64, self.size);
    }

    pub fn overlaps(a: SubRegion, b: SubRegion) bool {
        return @as(u64, a.base) < b.endExclusive() and @as(u64, b.base) < a.endExclusive();
    }
};

/// Dedicated cacheline-separated mailbox control block (`256 B` = 8 cachelines).
/// Line 0: M85 -> M33 state/magic/version/doorbell.
/// Line 1: M33 -> M85 ready/state/doorbell/fault flags.
pub const mailbox_header: SubRegion = .{
    .name = "IPC_MAILBOX_HEADER",
    .base = region_base + 0x0000,
    .size = 256,
};

/// Lock-free single-writer (CPU1 M33) / multi-reader (CPU0 M85) SeqLock audio snapshot (`512 B`).
pub const seqlock_audio_snapshot: SubRegion = .{
    .name = "IPC_SEQLOCK_AUDIO_SNAPSHOT",
    .base = region_base + 0x0100,
    .size = 512,
};

/// SPSC control block for `M85 -> M33` `fw_rpc` command ring (`128 B`: separate head/tail lines).
pub const rpc_cmd_ctrl: SubRegion = .{
    .name = "IPC_RPC_CMD_CTRL",
    .base = region_base + 0x0300,
    .size = 128,
};

/// SPSC control block for `M33 -> M85` `fw_rpc` event/response ring (`128 B`: separate head/tail lines).
pub const rpc_evt_ctrl: SubRegion = .{
    .name = "IPC_RPC_EVT_CTRL",
    .base = region_base + 0x0380,
    .size = 128,
};

/// Power-of-two `8 KiB` SPSC payload ring for `M85 -> M33` `fw_rpc` commands.
pub const rpc_m85_to_m33_ring: SubRegion = .{
    .name = "IPC_RPC_M85_TO_M33_RING",
    .base = region_base + 0x0400,
    .size = 8 * 1024,
    .require_power_of_two = true,
};

/// Power-of-two `8 KiB` SPSC payload ring for `M33 -> M85` `fw_rpc` responses & events.
pub const rpc_m33_to_m85_ring: SubRegion = .{
    .name = "IPC_RPC_M33_TO_M85_RING",
    .base = region_base + 0x2400,
    .size = 8 * 1024,
    .require_power_of_two = true,
};

/// Power-of-two `32 KiB` non-cacheable shared PCM staging ring (M85 storage/net -> M33 audio DSP).
pub const audio_pcm_staging_ring: SubRegion = .{
    .name = "IPC_AUDIO_PCM_STAGING_RING",
    .base = region_base + 0x4400,
    .size = 32 * 1024,
    .require_power_of_two = true,
};

/// Reserved expansion tail (`15 KiB`) to fill exact 64 KiB IPC window cleanly.
pub const reserved_tail: SubRegion = .{
    .name = "IPC_RESERVED_TAIL",
    .base = region_base + 0xC400,
    .size = 15 * 1024,
};

pub const subregions: [8]SubRegion = .{
    mailbox_header,
    seqlock_audio_snapshot,
    rpc_cmd_ctrl,
    rpc_evt_ctrl,
    rpc_m85_to_m33_ring,
    rpc_m33_to_m85_ring,
    audio_pcm_staging_ring,
    reserved_tail,
};

/// Cacheline-separated SPSC ring control block placed in `rpc_cmd_ctrl` / `rpc_evt_ctrl`.
/// Cacheline 0 (offset 0..31): producer-only writes (`head`, `dropped_frames`, `tx_seq_errors`).
/// Cacheline 1 (offset 32..63): consumer-only writes (`tail`, `seq_errors`).
/// Cacheline 2 (offset 64..95): boot-immutable configuration (`capacity`).
/// Cacheline 3 (offset 96..127): reserved expansion line.
pub const SpscRingCtrl = extern struct {
    head: u32 align(32) = 0,
    dropped_frames: u32 = 0,
    tx_seq_errors: u32 = 0,
    _pad0: [20]u8 = @splat(0),
    tail: u32 align(32) = 0,
    seq_errors: u32 = 0,
    _pad1: [24]u8 = @splat(0),
    capacity: u32 align(32) = 0,
    _pad2: [28]u8 = @splat(0),
    _reserved: [32]u8 align(32) = @splat(0),

    /// Combined producer + consumer sequence/index corruption count.
    pub fn totalSeqErrors(self: *const SpscRingCtrl) u32 {
        return @atomicLoad(u32, &self.tx_seq_errors, .monotonic) +%
            @atomicLoad(u32, &self.seq_errors, .monotonic);
    }
};

/// Cacheline-separated boot & doorbell mailbox header placed at `mailbox_header.base`.
/// ABI-stable little-endian audio state mirror at `mailbox_header.base + 0x80`
/// (cacheline 4, strictly inside the 256-byte `IPC_MAILBOX_HEADER` window).
/// Written by CPU1 (`AudioDaemon`) alongside `SharedSnapshot` (`0x2218_0100`)
/// for target-independent host/emulator inspection.
/// ABI-stable little-endian live hardware telemetry bridge at `mailbox_header.base + 0x40`
/// (cacheline 2, strictly inside the 256-byte `IPC_MAILBOX_HEADER` window).
/// Written exclusively by CPU0 after polling live RIIC2/RIIC1 sensors; read by CPU1 safety logic.
pub const telemetry_bridge_offset: u32 = 0x40;
pub const TelemetryIpcBridge = extern struct {
    magic: u32 = 0,
    seq: u32 = 0,
    soc_pct: u8 = 0xFF,
    pd_desktop_capable: u8 = 0,
    therm_alert_active: u8 = 0,
    charge_phase: u8 = 0xFF,
    amp_temp_dc: i16 = std.math.minInt(i16),
    battery_temp_dc: i16 = std.math.minInt(i16),
    epd_pmic_temp_dc: i16 = std.math.minInt(i16),
    pack_mv: u16 = 0,
    current_ma: i16 = 0,
    pd_mv: u16 = 0,
    pd_watts: u16 = 0,
    health_pct: u8 = 0xFF,
    valid_mask: u8 = 0,
    _pad: [4]u8 = @splat(0),
};

comptime {
    if (@sizeOf(TelemetryIpcBridge) != 32) @compileError("TelemetryIpcBridge must fit one 32B cacheline");
}

pub const hw_services_mirror_magic: u32 = 0x5241_3853;
pub const hw_services_mirror_offset: u32 = 0xC0;
pub const HwServicesIpcMirror = extern struct {
    magic: u32 = hw_services_mirror_magic,
    seq: u32 = 0,
    sd_present: u8 = 0,
    sd_mounted: u8 = 0,
    sd_stats_valid: u8 = 0,
    sd_safe_ejected: u8 = 0,
    sd_total_mib: u32 = 0,
    sd_free_mib: u32 = 0,
    sd_free_kb: u32 = 0,
    sd_photos_count: u16 = 0,
    sd_books_count: u16 = 0,
    sd_music_count: u16 = 0,
    sd_state_loaded_mask: u16 = 0,
    wifi_connected: u8 = 0,
    wifi_rssi_dbm: i8 = 0,
    wifi_noise_dbm: i8 = 0,
    wifi_snr_db: u8 = 0,
    wifi_channel: u8 = 0,
    wifi_valid: u8 = 0,
    wifi_rate_mbps: u16 = 0,
    bt_connected: u8 = 0,
    bt_rssi_dbm: i8 = 0,
    bt_tx_power_dbm: i8 = 0,
    bt_snr_db: u8 = 0,
    bt_lq_pct: u8 = 0,
    bt_peer_batt_pct: u8 = 0xFF,
    bt_bitrate_kbps: u16 = 0,
    bt_valid: u8 = 0,
    cam_backend_ready: u8 = 0,
    cam_has_preview: u8 = 0,
    cam_captures_saved: u8 = 0,
    cam_exposure_us: u32 = 0,
    cam_iso: u16 = 0,
    fl_cool_lvl: u8 = 0,
    fl_warm_lvl: u8 = 0,
    recent_count: u8 = 0,
    cam_aperture_tenths: u8 = 0,
    sd_saves_count: u16 = 0,
};

comptime {
    if (@sizeOf(HwServicesIpcMirror) != 64) @compileError("HwServicesIpcMirror must fit two 32B cachelines");
}

pub const audio_mirror_offset: u32 = 0x80;
pub const AudioIpcMirror = extern struct {
    magic: u32 = mailbox_magic,
    snapshot_seq: u32 = 0,
    playback_state: u8 = 0,
    output_route: u8 = 0,
    amp_mode: u8 = 0,
    eq_preset: u8 = 0,
    volume_half_db: i16 = -40,
    active_faults: u16 = 0,
    underrun_count: u32 = 0,
    frames_rendered: u32 = 0,
    rpc_peer_ready: u32 = 0,
    watchdog_faulted: u32 = 0,
};

pub const audio_signal_mirror_magic: u32 = 0x5241_3841;
pub const audio_signal_mirror_offset: u32 = 0xA0;
pub const audio_signal_mirror_addr: usize = region_base + audio_signal_mirror_offset;
pub const unmeasured_i16: i16 = std.math.minInt(i16);
pub const unmeasured_u16: u16 = std.math.maxInt(u16);

pub const AudioSignalFlags = struct {
    pub const valid: u16 = 1 << 0;
    pub const clock_locked_valid: u16 = 1 << 1;
    pub const clock_locked: u16 = 1 << 2;
    pub const dc_fault_active: u16 = 1 << 3;
    pub const mic_rx_active: u16 = 1 << 4;
};

pub const AudioSignalIpcMirror = extern struct {
    magic: u32 = audio_signal_mirror_magic,
    seq: u32 = 0,
    rms_dbfs_dc: i16 = unmeasured_i16,
    peak_dbfs_dc: i16 = unmeasured_i16,
    noise_floor_dbfs_dc: i16 = unmeasured_i16,
    snr_db_dc: u16 = unmeasured_u16,
    mic_peak_dbfs_dc: i16 = unmeasured_i16,
    flags: u16 = 0,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    tx_frames: u32 = 0,

    pub fn isValid(self: *const AudioSignalIpcMirror) bool {
        return self.magic == audio_signal_mirror_magic and (self.flags & AudioSignalFlags.valid) != 0;
    }

    pub fn clockLocked(self: *const AudioSignalIpcMirror) ?bool {
        if ((self.flags & AudioSignalFlags.clock_locked_valid) == 0) return null;
        return (self.flags & AudioSignalFlags.clock_locked) != 0;
    }

    pub fn micPeakDbfsDc(self: *const AudioSignalIpcMirror) ?i16 {
        if ((self.flags & AudioSignalFlags.mic_rx_active) == 0) return null;
        if (self.mic_peak_dbfs_dc == unmeasured_i16) return null;
        return self.mic_peak_dbfs_dc;
    }
};

comptime {
    if (@sizeOf(AudioSignalIpcMirror) != 32) {
        @compileError("AudioSignalIpcMirror must fit one exact 32-byte cacheline");
    }
    if (audio_signal_mirror_offset + @sizeOf(AudioSignalIpcMirror) > hw_services_mirror_offset) {
        @compileError("AudioSignalIpcMirror overlaps HwServicesIpcMirror");
    }
}

/// Shared-SRAM lock-free SPSC 32-bit PCM word staging ring control block at start of
/// `IPC_RESERVED_TAIL` (`0x2218_C400`, 64 B = 2 cachelines) paired with
/// `IPC_AUDIO_PCM_STAGING_RING` (`0x2218_4400`, 32 KiB = 8192 x `u32`).
pub const pcm_staging_magic: u32 = 0x5241_3850;
pub const pcm_staging_ring_base: usize = audio_pcm_staging_ring.base;
pub const pcm_staging_ring_words: u32 = audio_pcm_staging_ring.size / 4;
pub const pcm_staging_ring_mask: u32 = pcm_staging_ring_words - 1;
pub const pcm_staging_ctrl_addr: usize = reserved_tail.base;

pub const PcmStagingCtrl = extern struct {
    // Cacheline 0: written exclusively by CPU0 (Cortex-M85 producer).
    magic: u32 align(32) = pcm_staging_magic,
    head_words: u32 = 0,
    sample_rate_hz: u32 = 48_000,
    track_id: u32 = 0,
    generation: u32 = 0,
    bit_depth: u8 = 16,
    channels: u8 = 2,
    stream_active: u8 = 0,
    mic_capture_en: u8 = 0,
    fade_atten_q30: u32 = 0,
    /// Stream wire format: 0 = I2S PCM, 1 = DoP v1.1, 2 = Native DSD.
    audio_format: u8 = 0,
    /// DSD rate code when `audio_format != 0`: 1=DSD64, 2=DSD128, 3=DSD256, 4=DSD512.
    dsd_rate_code: u8 = 0,
    /// Incremented on seek to trigger CPU1 5 ms cosine fade-out/fade-in without pop.
    seek_fade_seq: u8 = 0,
    /// Playback speed percentage (0 or 100 = 1.00x; 75..200 = 0.75x..2.00x).
    speed_q8: u8 = 0,

    // Cacheline 1: written exclusively by CPU1 (Cortex-M33 consumer).
    tail_words: u32 align(32) = 0,
    consumed_generation: u32 = 0,
    ssie_tx_words: u32 = 0,
    ssie_rx_words: u32 = 0,
    underrun_count: u32 = 0,
    dc_fault_count: u32 = 0,
    _pad1: [8]u8 = @splat(0),
};

comptime {
    if (@sizeOf(PcmStagingCtrl) != 64) {
        @compileError("PcmStagingCtrl must be exactly 64 bytes (2 cachelines)");
    }
    if (@offsetOf(PcmStagingCtrl, "tail_words") != 32) {
        @compileError("PcmStagingCtrl consumer cacheline must start at offset 32");
    }
}

/// Shared-SRAM two-sided Dekker bus-ownership lock + hardware `ICCR2.(BBSY|ST|RS|SP)` guard
/// protecting `RIIC0` (`.i2c_sens`, shared by CPU0 sensors/ADC and CPU1 ES9039Q2M DAC).
/// Placed in the final 32-byte cacheline of non-cacheable `IPC_RESERVED_TAIL`
/// (`0x2218_FFE0`), disjoint from `PcmStagingCtrl` (`0x2218_C400..0x2218_C43F`).
pub const riic0_lock_magic: u32 = 0x5241_384C;
pub const riic0_lock_addr: usize = reserved_tail.base + reserved_tail.size - 32;

pub const Riic0BusLock = extern struct {
    magic: u32 = riic0_lock_magic,
    cpu0_want: u32 = 0,
    cpu1_want: u32 = 0,
    turn: u32 = 0,
    owner: u32 = 0,
    contention_count: u32 = 0,
    _pad: [8]u8 = @splat(0),

    pub const owner_none: u32 = 0;
    pub const owner_cpu0: u32 = 1;
    pub const owner_cpu1: u32 = 2;

    const riic0_busy_mask: u8 = hal_mmio.riic.iccr2_bbsy |
        hal_mmio.riic.iccr2_st |
        hal_mmio.riic.iccr2_rs |
        hal_mmio.riic.iccr2_sp;

    fn riic0HardwareBusy(mmio: hal_mmio.MmioBus, iccr2_addr: usize) bool {
        const sr_a = mmio.read8(iccr2_addr);
        mmio.barrier();
        const sr_b = mmio.read8(iccr2_addr);
        return ((sr_a | sr_b) & riic0_busy_mask) != 0;
    }

    /// Bounded non-blocking acquire for CPU0: checks cross-core Dekker flags
    /// (`cpu1_want`/`turn`) and live `RIIC0.ICCR2` bus-busy/start/stop bits.
    pub fn tryAcquireCpu0(self: *volatile Riic0BusLock, mmio: hal_mmio.MmioBus, max_spins: u32) bool {
        const riic0_base = hal_mmio.riic.base(0) orelse return false;
        const iccr2_addr = riic0_base + hal_mmio.riic.off_iccr2;

        if (self.magic == 0) {
            self.magic = riic0_lock_magic;
            mmio.barrier();
        }
        self.cpu0_want = 1;
        mmio.barrier();

        const spins = @max(max_spins, 1);
        for (0..spins) |_| {
            if (self.cpu1_want == 0) {
                if (riic0HardwareBusy(mmio, iccr2_addr)) {
                    self.cpu0_want = 0;
                    mmio.barrier();
                    self.contention_count +|= 1;
                    return false;
                }
                self.owner = owner_cpu0;
                mmio.barrier();
                return true;
            }
            if (self.turn != 0) {
                self.cpu0_want = 0;
                mmio.barrier();
                self.contention_count +|= 1;
                return false;
            }
        }
        self.cpu0_want = 0;
        mmio.barrier();
        self.contention_count +|= 1;
        return false;
    }

    pub fn releaseCpu0(self: *volatile Riic0BusLock, mmio: hal_mmio.MmioBus) void {
        mmio.barrier();
        self.owner = owner_none;
        self.turn = 1;
        self.cpu0_want = 0;
        mmio.barrier();
    }

    /// Bounded non-blocking acquire for CPU1: checks both cross-core Dekker flags
    /// (`cpu0_want`/`turn`) and live `RIIC0.ICCR2` bus-busy/start/stop bits.
    pub fn tryAcquireCpu1(self: *volatile Riic0BusLock, mmio: hal_mmio.MmioBus, max_spins: u32) bool {
        const riic0_base = hal_mmio.riic.base(0) orelse return false;
        const iccr2_addr = riic0_base + hal_mmio.riic.off_iccr2;

        if (self.magic == 0) {
            self.magic = riic0_lock_magic;
            mmio.barrier();
        }
        self.cpu1_want = 1;
        mmio.barrier();

        const spins = @max(max_spins, 1);
        for (0..spins) |_| {
            if (self.cpu0_want == 0) {
                if (riic0HardwareBusy(mmio, iccr2_addr)) {
                    self.cpu1_want = 0;
                    mmio.barrier();
                    self.contention_count +|= 1;
                    return false;
                }
                self.owner = owner_cpu1;
                mmio.barrier();
                return true;
            }
            if (self.turn == 0) {
                self.cpu1_want = 0;
                mmio.barrier();
                self.contention_count +|= 1;
                return false;
            }
        }
        self.cpu1_want = 0;
        mmio.barrier();
        self.contention_count +|= 1;
        return false;
    }

    pub fn releaseCpu1(self: *volatile Riic0BusLock, mmio: hal_mmio.MmioBus) void {
        mmio.barrier();
        self.owner = owner_none;
        self.turn = 0;
        self.cpu1_want = 0;
        mmio.barrier();
    }
};

comptime {
    if (@sizeOf(Riic0BusLock) != 32) {
        @compileError("Riic0BusLock must occupy one exact 32-byte cacheline");
    }
    if (riic0_lock_addr % 32 != 0) {
        @compileError("riic0_lock_addr must be 32-byte cacheline aligned");
    }
    if (riic0_lock_addr < pcm_staging_ctrl_addr + @sizeOf(PcmStagingCtrl)) {
        @compileError("Riic0BusLock overlaps PcmStagingCtrl");
    }
}

var host_riic0_lock: Riic0BusLock = .{};

pub fn riic0LockPtr() *volatile Riic0BusLock {
    if (builtin.os.tag == .freestanding) {
        return @ptrFromInt(riic0_lock_addr);
    }
    return &host_riic0_lock;
}

pub const MailboxHeader = extern struct {
    // Cacheline 0: written exclusively by CPU0 (Cortex-M85).
    magic: u32 align(32) = mailbox_magic,
    version: u16 = mailbox_version,
    cpu0_state: u16 = 0,
    cpu0_doorbell: u32 = 0,
    cpu0_heartbeat_ms: u32 = 0,
    _pad0: [16]u8 = @splat(0),

    // Cacheline 1: written exclusively by CPU1 (Cortex-M33).
    cpu1_magic_ack: u32 align(32) = 0,
    cpu1_ready: u16 = 0,
    cpu1_fault_code: u16 = 0,
    cpu1_doorbell: u32 = 0,
    cpu1_heartbeat_ms: u32 = 0,
    _pad1: [16]u8 = @splat(0),
};

/// Armv8-M PMSAv8 MPU shareability field (`RBAR.SH[4:3]`).
pub const Shareability = enum(u2) {
    non_shareable = 0b00,
    outer_shareable = 0b10,
    inner_shareable = 0b11,
};

/// Armv8-M PMSAv8 MPU access permissions (`RBAR.AP[2:1]`).
pub const AccessPerm = enum(u2) {
    rw_priv_only = 0b00,
    rw_any = 0b01,
    ro_priv_only = 0b10,
    ro_any = 0b11,
};

/// MAIR attribute value for Normal Memory, Outer & Inner Non-Cacheable (`0x44`).
pub const mair_normal_non_cacheable: u8 = 0x44;

/// Armv8-M PMSAv8 MPU region descriptor (32-byte base and limit granularity).
pub const Pmsav8Region = struct {
    region_index: u8,
    base: u32,
    size: u32,
    shareability: Shareability,
    access: AccessPerm,
    execute_never: bool,
    mair_attr_index: u3,
    enabled: bool = true,

    pub fn isValid(self: Pmsav8Region) bool {
        if (self.size == 0) return false;
        if (self.base % pmsav8_granularity_bytes != 0) return false;
        if (self.size % pmsav8_granularity_bytes != 0) return false;
        const end: u64 = @as(u64, self.base) + @as(u64, self.size);
        if (end > (@as(u64, 1) << 32)) return false;
        return true;
    }

    /// Encode Armv8-M `MPU_RBAR` (`BASE[31:5] | SH[4:3] | AP[2:1] | XN[0]`).
    pub fn rbar(self: Pmsav8Region) u32 {
        return (self.base & 0xFFFF_FFE0) |
            (@as(u32, @backingInt(self.shareability)) << 3) |
            (@as(u32, @backingInt(self.access)) << 1) |
            @as(u32, @intFromBool(self.execute_never));
    }

    /// Encode Armv8-M `MPU_RLAR` (`LIMIT[31:5] | AttrIndx[3:1] | EN[0]`).
    pub fn rlar(self: Pmsav8Region) u32 {
        const end: u64 = @as(u64, self.base) + @as(u64, self.size);
        const limit_inclusive: u32 = if (end == 0) 0 else @intCast(@min(end - 1, std.math.maxInt(u32)));
        return (limit_inclusive & 0xFFFF_FFE0) |
            (@as(u32, self.mair_attr_index) << 1) |
            @as(u32, @intFromBool(self.enabled));
    }
};

/// Return true if two enabled PMSAv8 MPU regions overlap in address space.
/// Armv8-M PMSAv8 forbids overlapping enabled regions (causes MemManage/UNPREDICTABLE).
pub fn regionsOverlap(a: Pmsav8Region, b: Pmsav8Region) bool {
    if (!a.enabled or !b.enabled) return false;
    const a_start: u64 = a.base;
    const a_end: u64 = a_start + @as(u64, a.size);
    const b_start: u64 = b.base;
    const b_end: u64 = b_start + @as(u64, b.size);
    return a_start < b_end and b_start < a_end;
}

/// CPU0 PMSAv8 Region 4: Mailbox header + audio mirror (`0x2218_0000..0x2218_00FF`, RW, XN).
pub const cpu0_ipc_mailbox_mpu_region: Pmsav8Region = .{
    .region_index = 4,
    .base = mailbox_header.base,
    .size = mailbox_header.size,
    .shareability = .outer_shareable,
    .access = .rw_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

/// CPU0 PMSAv8 Region 5: M33-owned SeqLock audio snapshot (`0x2218_0100..0x2218_02FF`, RO, XN).
pub const cpu0_snapshot_ro_mpu_region: Pmsav8Region = .{
    .region_index = 5,
    .base = seqlock_audio_snapshot.base,
    .size = seqlock_audio_snapshot.size,
    .shareability = .outer_shareable,
    .access = .ro_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

/// CPU0 PMSAv8 Region 6: RPC rings + PCM staging + reserved tail (`0x2218_0300..0x2218_FFFF`, RW, XN).
pub const cpu0_ipc_rings_mpu_region: Pmsav8Region = .{
    .region_index = 6,
    .base = seqlock_audio_snapshot.base + seqlock_audio_snapshot.size,
    .size = (region_base + region_size) - (seqlock_audio_snapshot.base + seqlock_audio_snapshot.size),
    .shareability = .outer_shareable,
    .access = .rw_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

/// Strictly non-overlapping 3-region PMSAv8 partition covering the full 64 KiB IPC SRAM on CPU0.
pub const cpu0_ipc_mpu_regions = [_]Pmsav8Region{
    cpu0_ipc_mailbox_mpu_region,
    cpu0_snapshot_ro_mpu_region,
    cpu0_ipc_rings_mpu_region,
};

/// Canonical PMSAv8 MPU descriptor for CPU1 (Cortex-M33) viewing the 64 KiB IPC SRAM (RW).
pub const cpu1_ipc_mpu_region: Pmsav8Region = .{
    .region_index = 4,
    .base = region_base,
    .size = region_size,
    .shareability = .outer_shareable,
    .access = .rw_priv_only,
    .execute_never = true,
    .mair_attr_index = 1,
    .enabled = true,
};

pub const LayoutError = error{
    NotCachelineAligned,
    NotPowerOfTwo,
    ZeroSize,
    OutOfParentBounds,
    SubRegionOverlap,
    ParentSizeMismatch,
    OverlapsOtherPhysicalRegion,
    InvalidMpuDescriptor,
    StructLayoutMismatch,
};

pub fn validateSubRegions(parent_base: u32, parent_size: u32, list: []const SubRegion) LayoutError!void {
    if (parent_size == 0) return error.ZeroSize;
    if (parent_base % pmsav8_granularity_bytes != 0 or parent_size % pmsav8_granularity_bytes != 0) {
        return error.NotCachelineAligned;
    }
    const parent_end: u64 = @as(u64, parent_base) + @as(u64, parent_size);
    if (parent_end > (@as(u64, 1) << 32)) return error.OutOfParentBounds;
    var total: u64 = 0;
    for (list, 0..) |r, i| {
        if (r.size == 0) return error.ZeroSize;
        if (r.base % cacheline_bytes != 0 or r.size % cacheline_bytes != 0) {
            return error.NotCachelineAligned;
        }
        if (r.require_power_of_two and !std.math.isPowerOfTwo(r.size)) {
            return error.NotPowerOfTwo;
        }
        if (@as(u64, r.base) < parent_base or r.endExclusive() > parent_end) {
            return error.OutOfParentBounds;
        }
        for (list[i + 1 ..]) |other| {
            if (r.overlaps(other)) return error.SubRegionOverlap;
        }
        total += r.size;
    }
    if (total != parent_size) return error.ParentSizeMismatch;
}

pub fn validateAll() LayoutError!void {
    try validateSubRegions(region_base, region_size, &subregions);

    // Ensure shared IPC region never overlaps any fixed physical region in memory_map.zig.
    const ipc_mem: memory_map.Region = .{
        .name = "SRAM_IPC_MAILBOX",
        .base = region_base,
        .size = region_size,
        .access = .rw,
        .kind = .internal_sram,
    };
    for (memory_map.physical_regions) |phys| {
        if (ipc_mem.overlaps(phys)) return error.OverlapsOtherPhysicalRegion;
    }

    // Verify extern struct ABI alignments & bounds.
    if (@sizeOf(SpscRingCtrl) != rpc_cmd_ctrl.size or @sizeOf(SpscRingCtrl) != rpc_evt_ctrl.size) {
        return error.StructLayoutMismatch;
    }
    if (@offsetOf(SpscRingCtrl, "head") != 0 or
        @offsetOf(SpscRingCtrl, "dropped_frames") >= cacheline_bytes or
        @offsetOf(SpscRingCtrl, "tx_seq_errors") >= cacheline_bytes or
        @offsetOf(SpscRingCtrl, "tail") != cacheline_bytes or
        @offsetOf(SpscRingCtrl, "seq_errors") < cacheline_bytes or
        @offsetOf(SpscRingCtrl, "seq_errors") >= 2 * cacheline_bytes or
        @offsetOf(SpscRingCtrl, "capacity") != 2 * cacheline_bytes)
    {
        return error.StructLayoutMismatch;
    }
    if (@sizeOf(MailboxHeader) > mailbox_header.size or
        @offsetOf(MailboxHeader, "cpu1_magic_ack") != cacheline_bytes)
    {
        return error.StructLayoutMismatch;
    }

    // Verify PMSAv8 MPU descriptors are strictly valid, non-executable, non-overlapping,
    // and partition the full 64 KiB IPC SRAM cleanly on CPU0.
    var cpu0_total: u64 = 0;
    for (cpu0_ipc_mpu_regions, 0..) |m, i| {
        if (!m.isValid() or !m.execute_never) return error.InvalidMpuDescriptor;
        cpu0_total += m.size;
        for (cpu0_ipc_mpu_regions[i + 1 ..]) |other| {
            if (m.region_index == other.region_index or regionsOverlap(m, other)) {
                return error.SubRegionOverlap;
            }
        }
    }
    if (cpu0_total != region_size) return error.ParentSizeMismatch;
    if (!cpu1_ipc_mpu_region.isValid() or !cpu1_ipc_mpu_region.execute_never) {
        return error.InvalidMpuDescriptor;
    }
}

comptime {
    validateAll() catch |err| @compileError("ipc_layout invariant failed: " ++ @errorName(err));
}

test "ipc layout comptime and runtime validation passes with exact non-overlapping PMSAv8 split" {
    try validateAll();
    // CPU0 3-way split: [0x2218_0000..0x2218_00FF] RW, [0x2218_0100..0x2218_02FF] RO, [0x2218_0300..0x2218_FFFF] RW.
    try std.testing.expectEqual(@as(u32, 0x2218_0011), cpu0_ipc_mailbox_mpu_region.rbar());
    try std.testing.expectEqual(@as(u32, 0x2218_00E3), cpu0_ipc_mailbox_mpu_region.rlar());
    try std.testing.expectEqual(@as(u32, 0x2218_0115), cpu0_snapshot_ro_mpu_region.rbar());
    try std.testing.expectEqual(@as(u32, 0x2218_02E3), cpu0_snapshot_ro_mpu_region.rlar());
    try std.testing.expectEqual(@as(u32, 0x2218_0311), cpu0_ipc_rings_mpu_region.rbar());
    try std.testing.expectEqual(@as(u32, 0x2218_FFE3), cpu0_ipc_rings_mpu_region.rlar());
    // Pairwise non-overlap across all 3 CPU0 regions.
    try std.testing.expect(!regionsOverlap(cpu0_ipc_mailbox_mpu_region, cpu0_snapshot_ro_mpu_region));
    try std.testing.expect(!regionsOverlap(cpu0_ipc_mailbox_mpu_region, cpu0_ipc_rings_mpu_region));
    try std.testing.expect(!regionsOverlap(cpu0_snapshot_ro_mpu_region, cpu0_ipc_rings_mpu_region));
    // CPU1 single RW region covers full 64 KiB IPC SRAM.
    try std.testing.expectEqual(@as(u32, 0x2218_0011), cpu1_ipc_mpu_region.rbar());
    try std.testing.expectEqual(@as(u32, 0x2218_FFE3), cpu1_ipc_mpu_region.rlar());
    // Overlap detector catches overlapping enabled descriptors cleanly.
    try std.testing.expect(regionsOverlap(cpu1_ipc_mpu_region, cpu0_snapshot_ro_mpu_region));
}

test "ipc negative checks reject unaligned, non-power-of-two, overlapping, and OOB subregions" {
    const unaligned = [_]SubRegion{.{ .name = "BAD", .base = region_base + 16, .size = region_size }};
    try std.testing.expectError(error.NotCachelineAligned, validateSubRegions(region_base, region_size, &unaligned));

    const bad_pow2 = [_]SubRegion{.{ .name = "BAD_RING", .base = region_base, .size = 96, .require_power_of_two = true }};
    try std.testing.expectError(error.NotPowerOfTwo, validateSubRegions(region_base, 96, &bad_pow2));

    const overlap = [_]SubRegion{
        .{ .name = "A", .base = region_base, .size = 64 },
        .{ .name = "B", .base = region_base + 32, .size = 64 },
    };
    try std.testing.expectError(error.SubRegionOverlap, validateSubRegions(region_base, 128, &overlap));

    const oob = [_]SubRegion{.{ .name = "OOB", .base = region_base + 64, .size = 64 }};
    try std.testing.expectError(error.OutOfParentBounds, validateSubRegions(region_base, 64, &oob));

    const bad_mpu: Pmsav8Region = .{
        .region_index = 4,
        .base = region_base + 4,
        .size = 64,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    };
    try std.testing.expect(!bad_mpu.isValid());
}

test "ipc_layout fault injection: zero size, parent mismatch, 4GiB wraparound, and safe rlar bounds" {
    const empty: [0]SubRegion = .{};
    try std.testing.expectError(error.ZeroSize, validateSubRegions(region_base, 0, &empty));
    try std.testing.expectError(error.OutOfParentBounds, validateSubRegions(0xFFFF_FFE0, 64, &empty));
    try std.testing.expectError(error.ParentSizeMismatch, validateSubRegions(region_base, 64, &empty));

    const zero_sub = [_]SubRegion{.{ .name = "Z", .base = region_base, .size = 0 }};
    try std.testing.expectError(error.ZeroSize, validateSubRegions(region_base, 64, &zero_sub));

    const underfilled = [_]SubRegion{.{ .name = "HALF", .base = region_base, .size = 32 }};
    try std.testing.expectError(error.ParentSizeMismatch, validateSubRegions(region_base, 64, &underfilled));

    // Invalid Pmsav8Region descriptors (zero size, 4 GiB wrap) are rejected by isValid and never panic in rlar().
    const zero_mpu: Pmsav8Region = .{
        .region_index = 4,
        .base = 0,
        .size = 0,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    };
    try std.testing.expect(!zero_mpu.isValid());
    try std.testing.expectEqual(@as(u32, 0x0000_0003), zero_mpu.rlar());

    const wrap_mpu: Pmsav8Region = .{
        .region_index = 4,
        .base = 0xFFFF_FFE0,
        .size = 64,
        .shareability = .outer_shareable,
        .access = .rw_priv_only,
        .execute_never = true,
        .mair_attr_index = 1,
    };
    try std.testing.expect(!wrap_mpu.isValid());
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFE3), wrap_mpu.rlar());
}

test "Riic0BusLock enforces two-sided CPU0/CPU1 Dekker mutual exclusion and ICCR2 busy check" {
    const MockBus = struct {
        iccr2: u8 = 0,
        barriers: u32 = 0,

        fn bus(self: *@This()) hal_mmio.MmioBus {
            return .{
                .ptr = self,
                .read8Fn = r8,
                .write8Fn = w8,
                .read16Fn = r16,
                .write16Fn = w16,
                .read32Fn = r32,
                .write32Fn = w32,
                .barrierFn = bar,
            };
        }
        fn r8(ptr: *anyopaque, addr: usize) u8 {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            if ((addr & 0xFF) == hal_mmio.riic.off_iccr2) return s.iccr2;
            return 0;
        }
        fn w8(_: *anyopaque, _: usize, _: u8) void {}
        fn r16(_: *anyopaque, _: usize) u16 {
            return 0;
        }
        fn w16(_: *anyopaque, _: usize, _: u16) void {}
        fn r32(_: *anyopaque, _: usize) u32 {
            return 0;
        }
        fn w32(_: *anyopaque, _: usize, _: u32) void {}
        fn bar(ptr: *anyopaque) void {
            const s: *@This() = @ptrCast(@alignCast(ptr));
            s.barriers +|= 1;
        }
    };

    var hw: MockBus = .{};
    var lock: Riic0BusLock = .{};

    // 1. CPU0 acquires -> CPU1 cannot enter regardless of turn; release hands turn to CPU1.
    try std.testing.expect(lock.tryAcquireCpu0(hw.bus(), 8));
    try std.testing.expectEqual(Riic0BusLock.owner_cpu0, lock.owner);
    try std.testing.expectEqual(@as(u32, 1), lock.cpu0_want);

    lock.turn = 0;
    try std.testing.expect(!lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);
    try std.testing.expectEqual(Riic0BusLock.owner_cpu0, lock.owner);

    lock.turn = 1;
    try std.testing.expect(!lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);
    try std.testing.expectEqual(Riic0BusLock.owner_cpu0, lock.owner);

    lock.releaseCpu0(hw.bus());
    try std.testing.expectEqual(Riic0BusLock.owner_none, lock.owner);
    try std.testing.expectEqual(@as(u32, 0), lock.cpu0_want);
    try std.testing.expectEqual(@as(u32, 1), lock.turn);

    // 2. CPU1 acquires -> CPU0 cannot enter regardless of turn; release hands turn to CPU0.
    try std.testing.expect(lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(Riic0BusLock.owner_cpu1, lock.owner);
    try std.testing.expectEqual(@as(u32, 1), lock.cpu1_want);

    lock.turn = 1;
    try std.testing.expect(!lock.tryAcquireCpu0(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu0_want);
    try std.testing.expectEqual(Riic0BusLock.owner_cpu1, lock.owner);

    lock.turn = 0;
    try std.testing.expect(!lock.tryAcquireCpu0(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu0_want);
    try std.testing.expectEqual(Riic0BusLock.owner_cpu1, lock.owner);

    lock.releaseCpu1(hw.bus());
    try std.testing.expectEqual(Riic0BusLock.owner_none, lock.owner);
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);
    try std.testing.expectEqual(@as(u32, 0), lock.turn);

    // 3. Hardware ICCR2 busy blocks both CPU0 and CPU1 without leaving want asserted.
    hw.iccr2 = hal_mmio.riic.iccr2_bbsy;
    try std.testing.expect(!lock.tryAcquireCpu0(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu0_want);
    try std.testing.expect(!lock.tryAcquireCpu1(hw.bus(), 8));
    try std.testing.expectEqual(@as(u32, 0), lock.cpu1_want);

    hw.iccr2 = 0;
    try std.testing.expect(lock.tryAcquireCpu0(hw.bus(), 8));
    lock.releaseCpu0(hw.bus());
    try std.testing.expect(hw.barriers > 0);
}
