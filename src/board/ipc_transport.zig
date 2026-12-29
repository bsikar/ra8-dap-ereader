//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Lock-free, zero-heap SPSC byte-stream transport over the shared non-cacheable
//! IPC SRAM window (`0x2218_0000..0x2219_0000`) defined in `ipc_layout.zig`.
//!
//! Connects Cortex-M85 (`cpu0`, `fw_os_audio.AudioClient`) and Cortex-M33
//! (`cpu1`, `fw_os_audio.AudioDaemon`) via two independent 8 KiB rings:
//! - `M85 -> M33`: `rpc_cmd_ctrl` (`0x2218_0300`) + `rpc_m85_to_m33_ring` (`0x2218_0400`)
//! - `M33 -> M85`: `rpc_evt_ctrl` (`0x2218_0380`) + `rpc_m33_to_m85_ring` (`0x2218_2400`)
//!
//! Memory-ordering contract (enforced on both Armv8-M via `dsb sy` + atomics and on
//! host multi-threaded targets via Zig `.acquire`/`.release` atomics):
//! - Producer (`writeAll`): acquire `tail` (+ `dsb sy`) before writing payload bytes so
//!   consumer reads finish before slot reuse; `dsb sy` + release-store `head` (+ `dsb sy`)
//!   after writing payload bytes so payload is globally visible before `head` advances.
//! - Consumer (`read`): acquire `head` (+ `dsb sy`) before reading payload bytes;
//!   `dsb sy` + release-store `tail` (+ `dsb sy`) after copying payload bytes out.
//! - Error/drop counters live strictly on their single-writer cacheline (`dropped_frames`
//!   and `tx_seq_errors` on producer line 0; `seq_errors` on consumer line 1).

const std = @import("std");
const builtin = @import("builtin");
const ipc_layout = @import("ipc_layout.zig");

pub const ring_capacity: u32 = ipc_layout.rpc_m85_to_m33_ring.size;
pub const ring_mask: u32 = ring_capacity - 1;

pub const RingError = error{
    /// Insufficient contiguous ring capacity for the atomic write; nothing was written.
    Full,
    /// Control block capacity or head/tail distance failed bounds validation.
    Corrupted,
};

comptime {
    if (ipc_layout.rpc_m85_to_m33_ring.size != ipc_layout.rpc_m33_to_m85_ring.size) {
        @compileError("M85->M33 and M33->M85 RPC rings must have equal power-of-two capacity");
    }
    if (!std.math.isPowerOfTwo(ring_capacity)) {
        @compileError("RPC ring capacity must be power-of-two");
    }
}

/// Full system-scope data synchronization barrier on Armv8-M targets so writes to
/// non-cacheable shared SRAM drain across the bus matrix before publishing indices
/// or ringing an MMIO doorbell. On host targets, Zig `.acquire`/`.release` atomics
/// on `SpscRingCtrl` provide the full cross-thread happens-before ordering.
inline fn dsbSy() void {
    if (builtin.cpu.arch == .thumb) {
        asm volatile ("dsb sy" ::: .{ .memory = true });
    }
}

inline fn bumpSingleWriterCounter(slot: *u32) void {
    const cur = @atomicLoad(u32, slot, .monotonic);
    @atomicStore(u32, slot, cur +% 1, .monotonic);
}

/// Single-direction SPSC byte ring backed by cacheline-separated `SpscRingCtrl`
/// and a power-of-two byte buffer.
pub const SpscRing = struct {
    ctrl: *ipc_layout.SpscRingCtrl,
    buf: [*]volatile u8,
    cap: u32 = ring_capacity,

    pub fn initHardware(ctrl_addr: usize, buf_addr: usize) SpscRing {
        return .{
            .ctrl = @ptrFromInt(ctrl_addr),
            .buf = @ptrFromInt(buf_addr),
            .cap = ring_capacity,
        };
    }

    pub fn initSlice(ctrl: *ipc_layout.SpscRingCtrl, buf: []u8) SpscRing {
        return .{
            .ctrl = ctrl,
            .buf = buf.ptr,
            .cap = @intCast(buf.len),
        };
    }

    fn hasValidCap(self: *const SpscRing) bool {
        return self.cap > 0 and std.math.isPowerOfTwo(self.cap);
    }

    /// Reset producer/consumer indices (call once on cold boot before peers run).
    /// Clears `capacity` first, zeroes all indices/counters, then release-publishes
    /// `capacity` after a barrier so a peer observing `isInitialized()` sees clean state.
    pub fn reset(self: *const SpscRing) void {
        @atomicStore(u32, &self.ctrl.capacity, 0, .release);
        dsbSy();
        @atomicStore(u32, &self.ctrl.head, 0, .monotonic);
        @atomicStore(u32, &self.ctrl.dropped_frames, 0, .monotonic);
        @atomicStore(u32, &self.ctrl.tx_seq_errors, 0, .monotonic);
        @atomicStore(u32, &self.ctrl.tail, 0, .monotonic);
        @atomicStore(u32, &self.ctrl.seq_errors, 0, .monotonic);
        dsbSy();
        @atomicStore(u32, &self.ctrl.capacity, self.cap, .release);
        dsbSy();
    }

    /// True if `capacity` matches this ring and `head -% tail <= cap`.
    pub fn isInitialized(self: *const SpscRing) bool {
        if (!self.hasValidCap()) return false;
        const cap = @atomicLoad(u32, &self.ctrl.capacity, .acquire);
        if (cap != self.cap) return false;
        const head = @atomicLoad(u32, &self.ctrl.head, .acquire);
        const tail = @atomicLoad(u32, &self.ctrl.tail, .acquire);
        return (head -% tail) <= self.cap;
    }

    /// Return bytes available to read, or `error.Corrupted` if header/indices are out of bounds.
    pub fn available(self: *const SpscRing) RingError!usize {
        if (!self.hasValidCap()) return error.Corrupted;
        if (@atomicLoad(u32, &self.ctrl.capacity, .acquire) != self.cap) return error.Corrupted;
        const head = @atomicLoad(u32, &self.ctrl.head, .acquire);
        const tail = @atomicLoad(u32, &self.ctrl.tail, .acquire);
        const used: u32 = head -% tail;
        if (used > self.cap) return error.Corrupted;
        return @intCast(used);
    }

    /// Return free byte capacity, or `error.Corrupted` if header/indices are out of bounds.
    pub fn freeSpace(self: *const SpscRing) RingError!usize {
        const used = try self.available();
        return @as(usize, self.cap) - used;
    }

    /// Write all of `bytes`, or none and return `error.Full` / `error.Corrupted`.
    pub fn writeAll(self: *const SpscRing, bytes: []const u8) RingError!void {
        if (!self.hasValidCap()) return error.Corrupted;
        if (@atomicLoad(u32, &self.ctrl.capacity, .acquire) != self.cap) {
            bumpSingleWriterCounter(&self.ctrl.tx_seq_errors);
            return error.Corrupted;
        }
        const head = @atomicLoad(u32, &self.ctrl.head, .monotonic);
        const tail = @atomicLoad(u32, &self.ctrl.tail, .acquire);
        dsbSy();

        const used: u32 = head -% tail;
        if (used > self.cap) {
            bumpSingleWriterCounter(&self.ctrl.tx_seq_errors);
            return error.Corrupted;
        }
        if (bytes.len == 0) return;

        const free: usize = @as(usize, self.cap) - @as(usize, used);
        if (bytes.len > free) {
            bumpSingleWriterCounter(&self.ctrl.dropped_frames);
            return error.Full;
        }

        const mask: u32 = self.cap - 1;
        for (bytes, 0..) |b, i| {
            const idx: usize = @intCast((head +% @as(u32, @intCast(i))) & mask);
            self.buf[idx] = b;
        }
        dsbSy();
        @atomicStore(u32, &self.ctrl.head, head +% @as(u32, @intCast(bytes.len)), .release);
        dsbSy();
    }

    /// Read up to `into.len` bytes from the ring; returns count copied or `error.Corrupted`.
    pub fn read(self: *const SpscRing, into: []u8) RingError!usize {
        if (!self.hasValidCap()) return error.Corrupted;
        if (@atomicLoad(u32, &self.ctrl.capacity, .acquire) != self.cap) {
            bumpSingleWriterCounter(&self.ctrl.seq_errors);
            return error.Corrupted;
        }
        const head = @atomicLoad(u32, &self.ctrl.head, .acquire);
        dsbSy();
        const tail = @atomicLoad(u32, &self.ctrl.tail, .monotonic);

        const avail_u32: u32 = head -% tail;
        if (avail_u32 > self.cap) {
            bumpSingleWriterCounter(&self.ctrl.seq_errors);
            return error.Corrupted;
        }
        if (avail_u32 == 0 or into.len == 0) return 0;

        const to_read: usize = @min(into.len, @as(usize, avail_u32));
        const mask: u32 = self.cap - 1;
        for (0..to_read) |i| {
            const idx: usize = @intCast((tail +% @as(u32, @intCast(i))) & mask);
            into[i] = self.buf[idx];
        }
        dsbSy();
        @atomicStore(u32, &self.ctrl.tail, tail +% @as(u32, @intCast(to_read)), .release);
        dsbSy();
        return to_read;
    }
};

/// Bidirectional shared-SRAM RPC byte channel for either `cpu0` or `cpu1`.
/// Latches `broken` on ring header/index corruption (matching `fw_rpc.RingTransport`)
/// so `poll()` stays non-zero and `send()`/`receive()` surface `error.Corrupted`
/// until `resetBoth()` re-initializes the channel.
pub const SharedRpcChannel = struct {
    tx: SpscRing,
    rx: SpscRing,
    broken: bool = false,

    pub fn cpu0Hardware() SharedRpcChannel {
        return .{
            .tx = SpscRing.initHardware(ipc_layout.rpc_cmd_ctrl.base, ipc_layout.rpc_m85_to_m33_ring.base),
            .rx = SpscRing.initHardware(ipc_layout.rpc_evt_ctrl.base, ipc_layout.rpc_m33_to_m85_ring.base),
        };
    }

    pub fn cpu1Hardware() SharedRpcChannel {
        return .{
            .tx = SpscRing.initHardware(ipc_layout.rpc_evt_ctrl.base, ipc_layout.rpc_m33_to_m85_ring.base),
            .rx = SpscRing.initHardware(ipc_layout.rpc_cmd_ctrl.base, ipc_layout.rpc_m85_to_m33_ring.base),
        };
    }

    pub fn isInitialized(self: *const SharedRpcChannel) bool {
        return !self.broken and self.tx.isInitialized() and self.rx.isInitialized();
    }

    pub fn resetBoth(self: *SharedRpcChannel) void {
        self.tx.reset();
        self.rx.reset();
        self.broken = false;
    }

    pub fn send(self: *SharedRpcChannel, bytes: []const u8) RingError!void {
        if (self.broken) return error.Corrupted;
        self.tx.writeAll(bytes) catch |err| {
            if (err == error.Corrupted) self.broken = true;
            return err;
        };
    }

    pub fn receive(self: *SharedRpcChannel, into: []u8) RingError!usize {
        if (self.broken) return error.Corrupted;
        return self.rx.read(into) catch |err| {
            if (err == error.Corrupted) self.broken = true;
            return err;
        };
    }

    /// Returns waiting byte count, or `1` when broken/corrupted so callers
    /// invoke `receive()` and surface `error.Corrupted` instead of hanging.
    pub fn poll(self: *const SharedRpcChannel) usize {
        if (self.broken) return 1;
        return self.rx.available() catch 1;
    }
};

/// Host/test loopback pair backed by stack/static storage matching hardware ring layout.
pub const LoopbackPair = struct {
    cmd_ctrl: ipc_layout.SpscRingCtrl = .{},
    evt_ctrl: ipc_layout.SpscRingCtrl = .{},
    cmd_buf: [ring_capacity]u8 = @splat(0),
    evt_buf: [ring_capacity]u8 = @splat(0),

    pub fn init(self: *LoopbackPair) void {
        self.cmd_ctrl = .{ .capacity = ring_capacity };
        self.evt_ctrl = .{ .capacity = ring_capacity };
    }

    pub fn cpu0Channel(self: *LoopbackPair) SharedRpcChannel {
        return .{
            .tx = SpscRing.initSlice(&self.cmd_ctrl, &self.cmd_buf),
            .rx = SpscRing.initSlice(&self.evt_ctrl, &self.evt_buf),
        };
    }

    pub fn cpu1Channel(self: *LoopbackPair) SharedRpcChannel {
        return .{
            .tx = SpscRing.initSlice(&self.evt_ctrl, &self.evt_buf),
            .rx = SpscRing.initSlice(&self.cmd_ctrl, &self.cmd_buf),
        };
    }
};

test "SharedRpcChannel transfers bidirectional byte streams with wraparound and backpressure" {
    var pair: LoopbackPair = .{};
    pair.init();
    var c0 = pair.cpu0Channel();
    var c1 = pair.cpu1Channel();

    try std.testing.expect(c0.isInitialized());
    try std.testing.expect(c1.isInitialized());
    try std.testing.expectEqual(@as(usize, 0), c0.poll());
    try std.testing.expectEqual(@as(usize, 0), c1.poll());

    try c0.send("hello-cpu1");
    try std.testing.expectEqual(@as(usize, 10), c1.poll());

    var rx_buf: [32]u8 = undefined;
    const n1 = try c1.receive(&rx_buf);
    try std.testing.expectEqualStrings("hello-cpu1", rx_buf[0..n1]);
    try std.testing.expectEqual(@as(usize, 0), c1.poll());

    try c1.send("ack-cpu0");
    const n0 = try c0.receive(&rx_buf);
    try std.testing.expectEqualStrings("ack-cpu0", rx_buf[0..n0]);

    // Verify wraparound across 8 KiB ring boundary.
    var chunk: [256]u8 = undefined;
    for (&chunk, 0..) |*b, i| b.* = @truncate(i ^ 0x5A);
    var out: [256]u8 = undefined;
    for (0..40) |_| {
        try c0.send(&chunk);
        const got = try c1.receive(&out);
        try std.testing.expectEqual(@as(usize, 256), got);
        try std.testing.expectEqualSlices(u8, &chunk, &out);
    }

    // Backpressure: filling past capacity fails atomically without partial write.
    var big: [4096]u8 = @splat(0xAA);
    try c0.send(&big);
    try c0.send(&big);
    try std.testing.expectError(error.Full, c0.send("overflow"));
    try std.testing.expectEqual(@as(u32, 1), pair.cmd_ctrl.dropped_frames);
    try std.testing.expectEqual(@as(u32, 0), pair.cmd_ctrl.totalSeqErrors());
}

test "SpscRing and SharedRpcChannel propagate corruption, separate per-core counters, and recover on reset" {
    var pair: LoopbackPair = .{};
    pair.init();
    var c0 = pair.cpu0Channel();
    var c1 = pair.cpu1Channel();

    // 1. Corrupt head -% tail > cap on cmd ring -> both producer and consumer reject with error.Corrupted.
    pair.cmd_ctrl.head = ring_capacity + 17;
    pair.cmd_ctrl.tail = 0;

    try std.testing.expectError(error.Corrupted, c0.tx.available());
    try std.testing.expectError(error.Corrupted, c0.tx.freeSpace());
    try std.testing.expect(!c0.isInitialized());

    // poll() returns non-zero (1) on corruption so consumer invokes receive() and surfaces the error.
    try std.testing.expectEqual(@as(usize, 1), c1.poll());
    var rx_buf: [16]u8 = undefined;
    try std.testing.expectError(error.Corrupted, c1.receive(&rx_buf));
    try std.testing.expect(c1.broken);
    try std.testing.expectEqual(@as(u32, 1), pair.cmd_ctrl.seq_errors);
    try std.testing.expectEqual(@as(u32, 0), pair.cmd_ctrl.tx_seq_errors);

    // Producer records its error on its own cacheline counter (`tx_seq_errors`), never touching `seq_errors`.
    try std.testing.expectError(error.Corrupted, c0.send("x"));
    try std.testing.expect(c0.broken);
    try std.testing.expectEqual(@as(u32, 1), pair.cmd_ctrl.tx_seq_errors);
    try std.testing.expectEqual(@as(u32, 1), pair.cmd_ctrl.seq_errors);
    try std.testing.expectEqual(@as(u32, 2), pair.cmd_ctrl.totalSeqErrors());

    // Reset clears both rings, counters, and latched broken state.
    c0.resetBoth();
    c1.broken = false;
    try std.testing.expect(c0.isInitialized());
    try std.testing.expect(c1.isInitialized());
    try std.testing.expectEqual(@as(u32, 0), pair.cmd_ctrl.totalSeqErrors());
    try c0.send("ok");
    const got = try c1.receive(&rx_buf);
    try std.testing.expectEqualStrings("ok", rx_buf[0..got]);

    // 2. Corrupt capacity field -> rejected as error.Corrupted.
    pair.evt_ctrl.capacity = 0;
    try std.testing.expectEqual(@as(usize, 1), c0.poll());
    try std.testing.expectError(error.Corrupted, c0.receive(&rx_buf));
    try std.testing.expectEqual(@as(u32, 1), pair.evt_ctrl.seq_errors);
}

test "SharedRpcChannel multi-threaded acquire/release stress preserves every byte across host threads" {
    if (builtin.single_threaded) return;

    var pair: LoopbackPair = .{};
    pair.init();
    var c0 = pair.cpu0Channel();
    var c1 = pair.cpu1Channel();

    const total_bytes: usize = 64 * 1024;
    const WorkerCtx = struct {
        chan: *SharedRpcChannel,
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };
    var ctx = WorkerCtx{ .chan = &c1 };

    const worker = try std.Thread.spawn(.{}, struct {
        fn run(w: *WorkerCtx) void {
            var rx_buf: [137]u8 = undefined;
            var received: usize = 0;
            while (received < total_bytes) {
                const n = w.chan.receive(&rx_buf) catch {
                    w.failed.store(true, .release);
                    return;
                };
                if (n == 0) {
                    std.Thread.yield() catch {};
                    continue;
                }
                for (rx_buf[0..n]) |b| {
                    const expected: u8 = @truncate((received *% 31) ^ 0xA5);
                    if (b != expected) {
                        w.failed.store(true, .release);
                        return;
                    }
                    received += 1;
                }
            }
            // Echo completion sentinel back on reverse ring.
            while (true) {
                w.chan.send("DONE") catch |err| switch (err) {
                    error.Full => {
                        std.Thread.yield() catch {};
                        continue;
                    },
                    error.Corrupted => {
                        w.failed.store(true, .release);
                        return;
                    },
                };
                break;
            }
        }
    }.run, .{&ctx});

    var sent: usize = 0;
    var tx_buf: [97]u8 = undefined;
    while (sent < total_bytes) {
        const chunk_len = @min(tx_buf.len, total_bytes - sent);
        for (0..chunk_len) |i| {
            tx_buf[i] = @truncate(((sent + i) *% 31) ^ 0xA5);
        }
        c0.send(tx_buf[0..chunk_len]) catch |err| switch (err) {
            error.Full => {
                std.Thread.yield() catch {};
                continue;
            },
            error.Corrupted => return err,
        };
        sent += chunk_len;
    }

    worker.join();
    try std.testing.expect(!ctx.failed.load(.acquire));

    var ack: [8]u8 = undefined;
    const ack_n = try c0.receive(&ack);
    try std.testing.expectEqualStrings("DONE", ack[0..ack_n]);
    try std.testing.expectEqual(@as(u32, 0), pair.cmd_ctrl.totalSeqErrors());
    try std.testing.expectEqual(@as(u32, 0), pair.evt_ctrl.totalSeqErrors());
}
