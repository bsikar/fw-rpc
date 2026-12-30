//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! A byte transport over two rings in shared memory, one each way.
//!
//! The order of every step is the contract with the other core:
//!
//! * writing: read `tail`, barrier, copy the data, barrier, publish `head`, notify;
//! * reading: read `head`, barrier, copy the data, barrier, publish `tail`.
//!
//! So data is in place before the index that reveals it, and a byte is not
//! given back to the writer until it has been copied out.
//!
//! A ring's header is partly written by the other core, so it is checked on
//! every use. In addition, this transport shadows the locally owned SPSC
//! indices (`out.head` and `in.tail`) so peer corruption of our own index is
//! detected even when it stays in range. A header or shadow check failure is
//! `BadMessage`, and from then on every call returns it until `reset`.

const std = @import("std");
const ring = @import("ring.zig");
const Ring = ring.Ring;
const Signal = @import("signal.zig").Signal;
const Transport = @import("transport.zig").Transport;

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start < (b_start +| b.len) and b_start < (a_start +| a.len);
}

pub const RingTransport = struct {
    /// The ring this end writes. It is the only producer.
    out: Ring,
    /// The ring this end reads. It is the only consumer.
    in: Ring,
    signal: Signal,
    /// Shadow of the locally owned `out.head` (set on first `send`, cleared on `reset`).
    local_out_head: ?u32 = null,
    /// Shadow of the locally owned `in.tail` (set on first `receive`, cleared on `reset`).
    local_in_tail: ?u32 = null,
    /// Set when a header fails its check. Every call after it returns the
    /// same error until `reset`.
    broken: ?Transport.Error = null,

    /// Create a transport over `out` and `in`. In dual-core use `out` and `in`
    /// must be disjoint; passing the exact same ring twice is permitted only
    /// for single-ring host loopback tests. Partial overlap is forbidden.
    pub fn init(out: Ring, in: Ring, signal: Signal) RingTransport {
        const same_ring = out.mem.ptr == in.mem.ptr and out.mem.len == in.mem.len;
        std.debug.assert(same_ring or !slicesOverlap(out.mem, in.mem));
        return .{ .out = out, .in = in, .signal = signal };
    }

    /// The transport points at this `RingTransport`, so it must not move.
    pub fn transport(self: *RingTransport) Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Clear the failure and local index shadows. The rings themselves are not
    /// touched: see the README for what both cores do before this is called.
    pub fn reset(self: *RingTransport) void {
        self.broken = null;
        self.local_out_head = null;
        self.local_in_tail = null;
    }

    const vtable: Transport.VTable = .{ .send = send, .receive = receive, .poll = poll };

    fn from(ctx: *anyopaque) *RingTransport {
        return @ptrCast(@alignCast(ctx));
    }

    fn fail(self: *RingTransport, err: Transport.Error) Transport.Error {
        self.broken = err;
        return err;
    }

    fn send(ctx: *anyopaque, bytes: []const u8) Transport.Error!void {
        const self = from(ctx);
        if (self.broken) |err| return err;

        const indices = self.out.load() catch |err| return self.fail(err);
        if (self.local_out_head) |expected_head| {
            if (indices.head != expected_head) return self.fail(error.BadMessage);
        } else {
            self.local_out_head = indices.head;
        }
        if (bytes.len > self.out.free(indices)) return error.LinkFull;
        if (bytes.len == 0) return;

        self.signal.barrier();
        _ = self.out.write(indices.head, bytes);
        self.signal.barrier();
        const next_head = self.out.advance(indices.head, @intCast(bytes.len));
        self.out.publishHead(next_head);
        self.local_out_head = next_head;
        self.signal.notify();
    }

    fn receive(ctx: *anyopaque, into: []u8) Transport.Error!usize {
        const self = from(ctx);
        if (self.broken) |err| return err;

        const loaded = self.in.load();
        self.signal.barrier();
        const indices = loaded catch |err| return self.fail(err);
        if (self.local_in_tail) |expected_tail| {
            if (indices.tail != expected_tail) return self.fail(error.BadMessage);
        } else {
            self.local_in_tail = indices.tail;
        }

        const count: u32 = @intCast(@min(into.len, self.in.used(indices)));
        if (count == 0) return 0;
        _ = self.in.copy(indices.tail, into[0..count]);
        self.signal.barrier();
        const next_tail = self.in.advance(indices.tail, count);
        self.in.publishTail(next_tail);
        self.local_in_tail = next_tail;
        return count;
    }

    /// Nonzero once broken, or if the header no longer checks, so the next
    /// receive reports the failure.
    fn poll(ctx: *anyopaque) usize {
        const self = from(ctx);
        if (self.broken != null) return 1;
        const indices = self.in.load() catch return 1;
        if (self.local_in_tail) |expected_tail| {
            if (indices.tail != expected_tail) return 1;
        }
        return self.in.used(indices);
    }
};
