//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Zero-heap playback queue manipulation helpers for `src/apps/dap/app.zig`.

const std = @import("std");

pub fn xorshift32(state: *u32) u32 {
    var x = state.*;
    if (x == 0) x = 0x9E37_79B9;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.* = x;
    return x;
}

pub fn enqueuePlayNext(
    queue: []u32,
    natural_queue: []u32,
    queue_len: *usize,
    queue_index: *usize,
    track_id: u32,
) void {
    const max_len = queue.len;
    if (queue_len.* == 0) {
        queue[0] = track_id;
        natural_queue[0] = track_id;
        queue_len.* = 1;
        queue_index.* = 0;
        return;
    }
    const insert_at = queue_index.* + 1;
    if (insert_at >= max_len) return;
    const cur_tid = queue[queue_index.*];
    const new_len = @min(queue_len.* + 1, max_len);
    var i: usize = new_len - 1;
    while (i > insert_at) : (i -= 1) queue[i] = queue[i - 1];
    queue[insert_at] = track_id;
    var nat_insert: usize = queue_len.*;
    for (natural_queue[0..queue_len.*], 0..) |tid, idx| {
        if (tid == cur_tid) {
            nat_insert = idx + 1;
            break;
        }
    }
    nat_insert = @min(nat_insert, new_len - 1);
    var ni: usize = new_len - 1;
    while (ni > nat_insert) : (ni -= 1) natural_queue[ni] = natural_queue[ni - 1];
    natural_queue[nat_insert] = track_id;
    queue_len.* = new_len;
}

pub fn applyShuffleOrder(queue: []u32, queue_len: usize, queue_index: *usize, seed: *u32) void {
    if (queue_len <= 1) return;
    const cur_idx = @min(queue_index.*, queue_len - 1);
    if (cur_idx != 0) {
        const tmp = queue[0];
        queue[0] = queue[cur_idx];
        queue[cur_idx] = tmp;
    }
    queue_index.* = 0;
    if (queue_len <= 2) return;
    var i: usize = queue_len - 1;
    while (i > 1) : (i -= 1) {
        const span: u32 = @intCast(i);
        const j: usize = 1 + @as(usize, xorshift32(seed) % span);
        const tmp = queue[i];
        queue[i] = queue[j];
        queue[j] = tmp;
    }
}

pub fn restoreNaturalOrder(queue: []u32, natural_queue: []const u32, queue_len: usize, queue_index: *usize) void {
    if (queue_len == 0) return;
    const cur_tid = queue[@min(queue_index.*, queue_len - 1)];
    @memcpy(queue[0..queue_len], natural_queue[0..queue_len]);
    queue_index.* = 0;
    for (queue[0..queue_len], 0..) |tid, idx| {
        if (tid == cur_tid) {
            queue_index.* = idx;
            break;
        }
    }
}
