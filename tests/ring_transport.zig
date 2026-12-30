//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! One ring: where its fields are, the order things happen in, and what it
//! refuses.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const Layout = rpc.ring.Layout;
const MockSignal = @import("mock_signal.zig").MockSignal;
const Entry = MockSignal.Entry;

const capacity = 8;

/// A transport that writes and reads the same ring, with a signal that
/// watches it.
const Loop = struct {
    mem: [Layout.header_bytes + capacity]u8 align(4) = undefined,
    signal: MockSignal = .{},
    link: rpc.RingTransport = undefined,

    fn init(self: *Loop) !void {
        const ring = try rpc.Ring.init(&self.mem);
        ring.writeHeader();
        self.signal.watch = &self.mem;
        self.link = rpc.RingTransport.init(ring, ring, self.signal.signal());
    }

    fn word(self: *Loop, offset: usize) u32 {
        return std.mem.readInt(u32, self.mem[offset..][0..4], .little);
    }

    fn setWord(self: *Loop, offset: usize, value: u32) void {
        std.mem.writeInt(u32, self.mem[offset..][0..4], value, .little);
    }

    fn data(self: *Loop) []u8 {
        return self.mem[Layout.header_bytes..];
    }
};

test "the layout keeps its numbers" {
    try testing.expectEqual(@as(usize, 32), Layout.line);
    try testing.expectEqual(@as(usize, 0), Layout.At.magic);
    try testing.expectEqual(@as(usize, 4), Layout.At.version);
    try testing.expectEqual(@as(usize, 8), Layout.At.capacity);
    try testing.expectEqual(@as(usize, 32), Layout.At.head);
    try testing.expectEqual(@as(usize, 64), Layout.At.tail);
    try testing.expectEqual(@as(usize, 96), Layout.header_bytes);
    try testing.expectEqual(@as(u32, 1), Layout.version);
}

test "a formatted ring starts with RA8B and is empty, at its memory's capacity" {
    var loop: Loop = .{};
    @memset(&loop.mem, 0xAA);
    try loop.init();
    try testing.expectEqualSlices(u8, "RA8B", loop.mem[0..4]);
    try testing.expectEqual(Layout.version, loop.word(Layout.At.version));
    try testing.expectEqual(@as(u32, capacity), loop.word(Layout.At.capacity));
    try testing.expectEqual(@as(u32, 0), loop.word(Layout.At.head));
    try testing.expectEqual(@as(u32, 0), loop.word(Layout.At.tail));
    for (loop.mem[12..Layout.header_bytes]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    try testing.expectEqual(@as(usize, 0), loop.link.transport().poll());
}

test "memory without room for a header and two bytes is not a ring" {
    var mem: [Layout.header_bytes + 2]u8 align(4) = undefined;
    try testing.expectError(error.RingTooSmall, rpc.Ring.init(mem[0 .. mem.len - 1]));
    try testing.expectError(error.RingTooSmall, rpc.Ring.init(mem[0..0]));
    _ = try rpc.Ring.init(&mem);
}

test "writing: the data, a barrier, the head, and then the doorbell" {
    var loop: Loop = .{};
    try loop.init();
    try loop.link.transport().send("abc");

    // Acquire barrier after loading indices, release barrier once data is in
    // place with head still unmoved, and doorbell after head advances.
    try testing.expectEqualSlices(Entry, &.{
        .{ .kind = .barrier, .head = 0, .tail = 0 },
        .{ .kind = .barrier, .head = 0, .tail = 0 },
        .{ .kind = .notify, .head = 3, .tail = 0 },
    }, loop.signal.entries());
    try testing.expectEqualSlices(u8, "abc", loop.data()[0..3]);
}

test "reading: the head, a barrier, the data, a barrier, and then the tail" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    try wire.send("abc");
    loop.signal.clear();

    var got: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, "abc", got[0..try wire.receive(&got)]);
    // Both barriers ran with the tail where it was; it moved only after the
    // second, once the bytes were out.
    try testing.expectEqualSlices(Entry, &.{
        .{ .kind = .barrier, .head = 3, .tail = 0 },
        .{ .kind = .barrier, .head = 3, .tail = 0 },
    }, loop.signal.entries());
    try testing.expectEqual(@as(u32, 3), loop.word(Layout.At.tail));
    // The one ring so far was the send's. Reading rings nothing.
    try testing.expectEqual(@as(usize, 1), loop.signal.notifies);
}

test "reading an empty ring moves nothing" {
    var loop: Loop = .{};
    try loop.init();
    var got: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try loop.link.transport().receive(&got));
    try testing.expectEqual(@as(u32, 0), loop.word(Layout.At.tail));
    try testing.expectEqual(@as(usize, 1), loop.signal.barriers);
}

test "bytes keep their order across the end of the data" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    var got: [8]u8 = undefined;
    try wire.send("abcdef");
    try testing.expectEqualSlices(u8, "abcdef", got[0..try wire.receive(&got)]);

    try wire.send("12345");
    try testing.expectEqual(@as(u32, 3), loop.word(Layout.At.head));
    try testing.expectEqualSlices(u8, "345", loop.data()[0..3]);
    try testing.expectEqualSlices(u8, "12", loop.data()[6..8]);
    try testing.expectEqual(@as(usize, 5), wire.poll());
    try testing.expectEqualSlices(u8, "12345", got[0..try wire.receive(&got)]);
    try testing.expectEqual(@as(u32, 3), loop.word(Layout.At.tail));
}

test "a receive too small for what is waiting keeps the rest" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    try wire.send("abcde");
    var got: [2]u8 = undefined;
    try testing.expectEqualSlices(u8, "ab", got[0..try wire.receive(&got)]);
    try testing.expectEqualSlices(u8, "cd", got[0..try wire.receive(&got)]);
    try testing.expectEqualSlices(u8, "e", got[0..try wire.receive(&got)]);
    try testing.expectEqual(@as(usize, 0), try wire.receive(&got));
}

test "a ring holds one byte less than its capacity" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    try testing.expectError(error.LinkFull, wire.send("12345678"));
    try wire.send("1234567");
    try testing.expectEqual(@as(usize, capacity - 1), wire.poll());
    try testing.expectError(error.LinkFull, wire.send("x"));
}

test "a send that does not fit writes nothing and rings nothing" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    try wire.send("abcd");
    const before = loop.mem;
    const rung = loop.signal.notifies;
    const barriers = loop.signal.barriers;

    try testing.expectError(error.LinkFull, wire.send("1234"));
    try testing.expectEqualSlices(u8, &before, &loop.mem);
    try testing.expectEqual(rung, loop.signal.notifies);
    try testing.expectEqual(barriers, loop.signal.barriers);
    try wire.send("123");
}

test "the doorbell rings once per send, wrapped or not, and never for nothing" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    var got: [8]u8 = undefined;
    try wire.send("abcdef");
    try testing.expectEqual(@as(usize, 1), loop.signal.notifies);
    _ = try wire.receive(&got);
    try wire.send("12345");
    try testing.expectEqual(@as(usize, 2), loop.signal.notifies);
    try wire.send("");
    try testing.expectEqual(@as(usize, 2), loop.signal.notifies);
}

test "a header that is not this layout is refused on every path" {
    for ([_]usize{ Layout.At.magic, Layout.At.version, Layout.At.capacity }) |field| {
        var loop: Loop = .{};
        try loop.init();
        const wire = loop.link.transport();
        try wire.send("abc");
        loop.setWord(field, loop.word(field) + 1);

        var got: [8]u8 = @splat(0x7E);
        try testing.expect(wire.poll() != 0);
        try testing.expectError(error.BadMessage, wire.receive(&got));
        for (got) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);
        try testing.expectError(error.BadMessage, wire.send("x"));
    }
}

test "an index at or past the capacity is refused, whichever index it is" {
    for ([_]usize{ Layout.At.head, Layout.At.tail }) |field| {
        for ([_]u32{ capacity, capacity + 1, std.math.maxInt(u32) }) |index| {
            var loop: Loop = .{};
            try loop.init();
            const wire = loop.link.transport();
            loop.setWord(field, index);
            const before = loop.mem;

            var got: [8]u8 = @splat(0x7E);
            try testing.expectError(error.BadMessage, wire.receive(&got));
            for (got) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);
            loop.link.reset();
            try testing.expectError(error.BadMessage, wire.send("x"));
            try testing.expectEqualSlices(u8, &before, &loop.mem);
        }
    }
}

test "a failure stays until the header is rewritten and the transport reset" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();
    loop.setWord(Layout.At.head, capacity);
    var got: [8]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&got));

    // Mending the header is not enough: the failure is the transport's now.
    loop.setWord(Layout.At.head, 0);
    try testing.expectError(error.BadMessage, wire.receive(&got));
    try testing.expectError(error.BadMessage, wire.send("x"));
    try testing.expect(wire.poll() != 0);
    try testing.expectEqual(@as(usize, 0), loop.signal.notifies);

    (try rpc.Ring.init(&loop.mem)).writeHeader();
    loop.link.reset();
    try testing.expectEqual(@as(usize, 0), wire.poll());
    try wire.send("ok");
    try testing.expectEqualSlices(u8, "ok", got[0..try wire.receive(&got)]);
}

test "every corrupted ring header field sticks as BadMessage until reset" {
    const CorruptCase = struct { offset: usize, value: u32 };
    const cases = [_]CorruptCase{
        .{ .offset = Layout.At.magic, .value = 0 },
        .{ .offset = Layout.At.version, .value = Layout.version + 1 },
        .{ .offset = Layout.At.capacity, .value = capacity + 1 },
        .{ .offset = Layout.At.head, .value = capacity },
        .{ .offset = Layout.At.tail, .value = capacity },
    };
    for (cases) |c| {
        var loop: Loop = .{};
        try loop.init();
        loop.setWord(c.offset, c.value);
        const wire = loop.link.transport();
        try testing.expect(wire.poll() != 0);
        var out: [4]u8 = undefined;
        try testing.expectError(error.BadMessage, wire.receive(&out));
        try testing.expectError(error.BadMessage, wire.send("a"));
        try testing.expectError(error.BadMessage, wire.send(""));

        const r = try rpc.Ring.init(&loop.mem);
        r.writeHeader();
        loop.link.reset();
        try wire.send("ok");
        try testing.expectEqualSlices(u8, "ok", out[0..try wire.receive(&out)]);
    }
}

test "exact capacity minus one fills ring cleanly and one extra byte returns LinkFull without partial write" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();

    // Zero-length write succeeds without notifying.
    try wire.send("");
    try testing.expectEqual(@as(usize, 0), loop.signal.notifies);

    const full_payload: [capacity - 1]u8 = .{ 1, 2, 3, 4, 5, 6, 7 };
    try wire.send(&full_payload);
    try testing.expectError(error.LinkFull, wire.send(&.{8}));

    var got: [capacity]u8 = undefined;
    try testing.expectEqualSlices(u8, &full_payload, got[0..try wire.receive(&got)]);
    try testing.expectEqual(@as(usize, 0), wire.poll());
}

test "direct Ring helpers guard out-of-range indices and u32 advance overflow" {
    var mem: [Layout.header_bytes + 8]u8 align(4) = undefined;
    const r = try rpc.Ring.init(&mem);
    r.writeHeader();

    // Out-of-range indices never underflow used()/free().
    try testing.expectEqual(@as(u32, 0), r.used(.{ .head = 8, .tail = 0 }));
    try testing.expectEqual(@as(u32, 0), r.used(.{ .head = 0, .tail = 99 }));
    try testing.expectEqual(@as(u32, 7), r.free(.{ .head = 99, .tail = 99 }));

    // u32::MAX advance wraps cleanly modulo capacity without u32 overflow.
    try testing.expectEqual(@as(u32, 6), r.advance(std.math.maxInt(u32), std.math.maxInt(u32)));

    // Out-of-range write/copy indices wrap modulo capacity and clamp oversized slices.
    const big = "0123456789ABCDEF";
    try testing.expectEqual(@as(usize, 8), r.write(99, big));
    var out: [16]u8 = @splat(0xEE);
    try testing.expectEqual(@as(usize, 8), r.copy(99, &out));
    try testing.expectEqualSlices(u8, big[0..8], out[0..8]);
    try testing.expectEqual(@as(u8, 0xEE), out[8]);
}

test "minimal 2-byte Ring capacity transfers multi-wrap stream one byte at a time" {
    var too_small: [Layout.header_bytes + 1]u8 align(4) = undefined;
    try testing.expectError(error.RingTooSmall, rpc.Ring.init(&too_small));

    var min_mem: [Layout.header_bytes + Layout.min_capacity]u8 align(4) = undefined;
    const r = try rpc.Ring.init(&min_mem);
    r.writeHeader();
    var sig: MockSignal = .{};
    var rt = rpc.RingTransport.init(r, r, sig.signal());
    const wire = rt.transport();

    const msg = "wrap-test";
    for (msg) |ch| {
        try wire.send(&.{ch});
        try testing.expectError(error.LinkFull, wire.send(&.{ch}));
        var got: [1]u8 = undefined;
        try testing.expectEqual(@as(usize, 1), try wire.receive(&got));
        try testing.expectEqual(ch, got[0]);
    }
}

test "zero-length receive returns 0 when healthy and fails closed as BadMessage when broken" {
    var loop: Loop = .{};
    try loop.init();
    const wire = loop.link.transport();

    var empty: [0]u8 = .{};
    try testing.expectEqual(@as(usize, 0), try wire.receive(&empty));

    // Corrupt incoming ring header and verify 0-length receive still detects and sticks BadMessage.
    loop.setWord(Layout.At.magic, 0xDEAD_BEEF);
    try testing.expectError(error.BadMessage, wire.receive(&empty));
    loop.setWord(Layout.At.magic, Layout.magic);
    try testing.expectError(error.BadMessage, wire.receive(&empty));
}

test "Ring.writeHeader clears dirty head, tail, and padding words before publishing magic" {
    var mem: [Layout.header_bytes + 16]u8 align(4) = @splat(0xFF);
    const r = try rpc.Ring.init(&mem);
    r.writeHeader();

    const idx = try r.load();
    try testing.expectEqual(@as(u32, 0), idx.head);
    try testing.expectEqual(@as(u32, 0), idx.tail);
    for (mem[12..Layout.header_bytes]) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "Ring.init rejects RingTooBig on 64-bit targets" {
    if (@sizeOf(usize) > 4) {
        var dummy: [4]u8 align(4) = undefined;
        const too_big_len: usize = @as(usize, Layout.header_bytes) + std.math.maxInt(u32) + 1;
        const huge: []align(4) u8 = dummy[0..].ptr[0..too_big_len];
        try testing.expectError(error.RingTooBig, rpc.Ring.init(huge));
    }
}

test "RingTransport.send empty slice as first operation detects and sticks BadMessage on corrupt ring" {
    var loop: Loop = .{};
    try loop.init();
    loop.setWord(Layout.At.magic, 0xBAD0_0000);
    const wire = loop.link.transport();

    try testing.expectError(error.BadMessage, wire.send(""));
    loop.setWord(Layout.At.magic, Layout.magic);
    try testing.expectError(error.BadMessage, wire.send(""));
    var out: [4]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&out));
}

test "RingTransport shadows locally owned out.head and in.tail to catch in-range peer corruption" {
    var out_mem: [Layout.header_bytes + capacity]u8 align(4) = undefined;
    var in_mem: [Layout.header_bytes + capacity]u8 align(4) = undefined;
    const out_ring = try rpc.Ring.init(&out_mem);
    const in_ring = try rpc.Ring.init(&in_mem);
    out_ring.writeHeader();
    in_ring.writeHeader();

    var sig: MockSignal = .{};
    var rt = rpc.RingTransport.init(out_ring, in_ring, sig.signal());
    const wire = rt.transport();

    // Establish local_out_head = 2 via a valid send.
    try wire.send("hi");
    // Peer corrupts our locally owned out.head to another in-range value (1 < capacity).
    out_ring.publishHead(1);
    try testing.expectError(error.BadMessage, wire.send("x"));
    try testing.expectError(error.BadMessage, wire.send(""));

    // Reset, reformat, and test local_in_tail corruption.
    out_ring.writeHeader();
    in_ring.writeHeader();
    rt.reset();

    // Simulate peer writing 3 bytes into in_ring, then we consume 2 (local_in_tail = 2).
    _ = in_ring.write(0, "abc");
    in_ring.publishHead(3);
    var dst: [2]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), try wire.receive(&dst));
    try testing.expectEqualStrings("ab", &dst);

    // Peer corrupts our locally owned in.tail to another in-range value (0 < capacity).
    in_ring.publishTail(0);
    try testing.expect(wire.poll() != 0);
    try testing.expectError(error.BadMessage, wire.receive(&dst));
}
