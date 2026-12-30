//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Bytes packed into fixed-size messages and unpacked again.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const MockQueue = @import("mock_queue.zig").MockQueue;

/// Six-byte messages: a two-byte length and room for four.
const message_bytes = 6;
const depth = 4;

/// One end of a link, with the queue it writes and the queue it reads.
const End = struct {
    store: [2][depth * message_bytes]u8 = undefined,
    out: MockQueue = undefined,
    in: MockQueue = undefined,
    scratch: [2][message_bytes]u8 = undefined,
    link: rpc.QueueTransport = undefined,

    fn init(self: *End) !void {
        self.out = MockQueue.init(&self.store[0], message_bytes);
        self.in = MockQueue.init(&self.store[1], message_bytes);
        self.link = try rpc.QueueTransport.init(
            self.out.queue(),
            self.in.queue(),
            &self.scratch[0],
            &self.scratch[1],
        );
    }

    /// The oldest message this end has sent.
    fn sent(self: *End) ![message_bytes]u8 {
        var message: [message_bytes]u8 = undefined;
        try testing.expect(try self.out.queue().receive(&message));
        return message;
    }
};

test "a write is cut into full messages, each with its used length in front" {
    var end: End = .{};
    try end.init();
    try end.link.transport().send("abcdefgh");
    try testing.expectEqual(@as(usize, 2), end.out.count);
    try testing.expectEqualSlices(u8, &.{ 4, 0, 'a', 'b', 'c', 'd' }, &try end.sent());
    try testing.expectEqualSlices(u8, &.{ 4, 0, 'e', 'f', 'g', 'h' }, &try end.sent());
}

test "the last message carries what is left and zeroes after it" {
    var end: End = .{};
    try end.init();
    @memset(&end.scratch[0], 0xAA);
    try end.link.transport().send("abcde");
    try testing.expectEqualSlices(u8, &.{ 4, 0, 'a', 'b', 'c', 'd' }, &try end.sent());
    try testing.expectEqualSlices(u8, &.{ 1, 0, 'e', 0, 0, 0 }, &try end.sent());
}

test "a write of nothing sends no message" {
    var end: End = .{};
    try end.init();
    try end.link.transport().send("");
    try testing.expectEqual(@as(usize, 0), end.out.count);
}

test "a write that needs more messages than are free sends none of them" {
    var end: End = .{};
    try end.init();
    const wire = end.link.transport();
    try wire.send("abcdefgh");
    try testing.expectError(error.LinkFull, wire.send("123456789"));
    try testing.expectEqual(@as(usize, 2), end.out.count);

    try wire.send("12345678");
    try testing.expectEqual(@as(usize, depth), end.out.count);
    try testing.expectError(error.LinkFull, wire.send("x"));
}

test "messages come back as the bytes that went in, padding left behind" {
    var end: End = .{};
    try end.init();
    try end.in.inject(&.{ 4, 0, 'a', 'b', 'c', 'd' });
    try end.in.inject(&.{ 1, 0, 'e', 0, 0, 0 });

    var got: [16]u8 = undefined;
    const wire = end.link.transport();
    try testing.expectEqualSlices(u8, "abcde", got[0..try wire.receive(&got)]);
    try testing.expectEqual(@as(usize, 0), try wire.receive(&got));
    try testing.expectEqual(@as(usize, 0), wire.poll());
}

test "a receive too small for a message keeps the rest for the next one" {
    var end: End = .{};
    try end.init();
    try end.in.inject(&.{ 4, 0, 'a', 'b', 'c', 'd' });
    try end.in.inject(&.{ 2, 0, 'e', 'f', 0, 0 });

    var got: [3]u8 = undefined;
    const wire = end.link.transport();
    try testing.expect(wire.poll() != 0);
    try testing.expectEqualSlices(u8, "abc", got[0..try wire.receive(&got)]);
    try testing.expectEqualSlices(u8, "def", got[0..try wire.receive(&got)]);
    try testing.expectEqual(@as(usize, 0), try wire.receive(&got));
}

test "a length longer than the message is an error and nothing of it is read" {
    var end: End = .{};
    try end.init();
    try end.in.inject(&.{ 5, 0, 'a', 'b', 'c', 'd' });
    var got: [8]u8 = @splat(0x7E);
    try testing.expectError(error.BadMessage, end.link.transport().receive(&got));
    for (got) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);
}

test "good bytes ahead of a bad message are delivered before the error" {
    var end: End = .{};
    try end.init();
    try end.in.inject(&.{ 2, 0, 'o', 'k', 0, 0 });
    try end.in.inject(&.{ 5, 0, 'a', 'b', 'c', 'd' });
    var got: [8]u8 = undefined;
    const wire = end.link.transport();
    try testing.expectEqualSlices(u8, "ok", got[0..try wire.receive(&got)]);
    try testing.expectError(error.BadMessage, wire.receive(&got));
}

test "a length of zero is an error too: no sender makes one" {
    var end: End = .{};
    try end.init();
    try end.in.inject(&.{ 0, 0, 0, 0, 0, 0 });
    var got: [8]u8 = undefined;
    try testing.expectError(error.BadMessage, end.link.transport().receive(&got));
}

test "after a bad message every call fails until the link is reset" {
    var end: End = .{};
    try end.init();
    const wire = end.link.transport();
    try end.in.inject(&.{ 0xFF, 0xFF, 0, 0, 0, 0 });
    try end.in.inject(&.{ 1, 0, 'a', 0, 0, 0 });

    var got: [8]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&got));
    try testing.expectError(error.BadMessage, wire.receive(&got));
    try testing.expectError(error.BadMessage, wire.send("x"));
    try testing.expect(wire.poll() != 0);
    try testing.expectEqual(@as(usize, 0), end.out.count);

    end.link.reset();
    try testing.expectEqual(@as(usize, 0), end.in.count);
    try testing.expectEqual(@as(usize, 0), wire.poll());
    try end.in.inject(&.{ 1, 0, 'b', 0, 0, 0 });
    try testing.expectEqualSlices(u8, "b", got[0..try wire.receive(&got)]);
    try wire.send("x");
}

test "a queue that refuses part of a write ends the stream" {
    var end: End = .{};
    try end.init();
    const wire = end.link.transport();
    end.out.sends_left = 1;
    try testing.expectError(error.LinkDown, wire.send("abcdefgh"));
    try testing.expectEqual(@as(usize, 1), end.out.count);
    end.out.sends_left = null;
    try testing.expectError(error.LinkDown, wire.send("x"));
}

test "a queue that is gone is a link that is down" {
    var end: End = .{};
    try end.init();
    end.in.down = true;
    try end.in.inject(&.{ 1, 0, 'a', 0, 0, 0 });
    var got: [8]u8 = undefined;
    try testing.expectError(error.LinkDown, end.link.transport().receive(&got));
}

test "a queue whose messages cannot be packed is refused at init" {
    var store: [64]u8 = undefined;
    var tiny = MockQueue.init(&store, 2);
    var fine = MockQueue.init(&store, message_bytes);
    var scratch: [2][message_bytes]u8 = undefined;
    const Link = rpc.QueueTransport;
    try testing.expectError(
        error.MessageTooSmall,
        Link.init(tiny.queue(), fine.queue(), &scratch[0], &scratch[1]),
    );
    try testing.expectError(
        error.BufferTooSmall,
        Link.init(fine.queue(), fine.queue(), scratch[0][0..5], &scratch[1]),
    );
    try testing.expectError(
        error.BufferTooSmall,
        Link.init(fine.queue(), fine.queue(), &scratch[0], scratch[1][0..5]),
    );
}

test "zero-length queue send is a clean no-op when healthy and fails when broken" {
    var end: End = .{};
    try end.init();
    const wire = end.link.transport();

    try wire.send("");
    try testing.expectEqual(@as(usize, 0), end.out.queue().waiting());

    // Inject a bad message with used == 0 into end.in; receive reports BadMessage and sticks.
    var bad_msg: [message_bytes]u8 = @splat(0);
    try end.in.queue().send(&bad_msg);
    var into: [4]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&into));
    try testing.expectError(error.BadMessage, wire.send(""));

    // Reset clears failure and drains queued bad messages.
    end.link.reset();
    try testing.expectEqual(@as(usize, 0), wire.poll());
    try wire.send("ab");
    try testing.expectEqual(@as(usize, 1), end.out.queue().waiting());
}

test "QueueTransport.init rejects MessageTooBig and accepts exact u16 room boundaries" {
    const DummyQueue = struct {
        fn make(msg_bytes: usize) rpc.Queue {
            return .{
                .ctx = @ptrFromInt(8),
                .vtable = &.{
                    .send = send,
                    .receive = receive,
                    .waiting = waiting,
                    .free = free,
                },
                .message_bytes = msg_bytes,
            };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Queue.Error!void {}
        fn receive(_: *anyopaque, _: []u8) rpc.Queue.Error!bool {
            return false;
        }
        fn waiting(_: *anyopaque) usize {
            return 0;
        }
        fn free(_: *anyopaque) usize {
            return 0;
        }
    };

    var tiny_buf: [8]u8 = undefined;
    try testing.expectError(error.MessageTooSmall, rpc.QueueTransport.init(DummyQueue.make(0), DummyQueue.make(4), &tiny_buf, &tiny_buf));
    try testing.expectError(error.MessageTooSmall, rpc.QueueTransport.init(DummyQueue.make(1), DummyQueue.make(4), &tiny_buf, &tiny_buf));
    try testing.expectError(error.MessageTooSmall, rpc.QueueTransport.init(DummyQueue.make(4), DummyQueue.make(2), &tiny_buf, &tiny_buf));

    const max_valid = rpc.QueueTransport.Used.bytes + std.math.maxInt(rpc.QueueTransport.Used.Int);
    var big_tx: [max_valid]u8 = undefined;
    var big_rx: [max_valid]u8 = undefined;
    try testing.expectError(
        error.MessageTooBig,
        rpc.QueueTransport.init(DummyQueue.make(max_valid + 1), DummyQueue.make(4), &big_tx, &tiny_buf),
    );
    try testing.expectError(
        error.MessageTooBig,
        rpc.QueueTransport.init(DummyQueue.make(4), DummyQueue.make(max_valid + 1), &tiny_buf, &big_rx),
    );
    _ = try rpc.QueueTransport.init(DummyQueue.make(max_valid), DummyQueue.make(3), &big_tx, &tiny_buf);
}

test "zero-length receive returns 0 when healthy and surfaces sticky error when broken" {
    var end: End = .{};
    try end.init();
    const wire = end.link.transport();

    var empty: [0]u8 = .{};
    try testing.expectEqual(@as(usize, 0), try wire.receive(&empty));

    // Corrupt stream via bad message, then verify zero-length receive still reports BadMessage.
    try end.in.inject(&.{ 0, 0, 0, 0, 0, 0 });
    var scratch: [4]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&scratch));
    try testing.expectError(error.BadMessage, wire.receive(&empty));
}

test "QueueTransport guards corrupted cursor invariants and saturating poll overflow" {
    var end: End = .{};
    try end.init();
    const wire = end.link.transport();

    // Corrupt internal cursor (at > end) -> poll nonzero, receive sticks BadMessage.
    end.link.at = 5;
    end.link.end = 2;
    try testing.expect(wire.poll() != 0);
    var out: [4]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&out));
    try testing.expectError(error.BadMessage, wire.send("x"));

    end.link.reset();
    // Corrupt end > rx_message.len -> also fails closed as BadMessage.
    end.link.end = message_bytes + 1;
    try testing.expect(wire.poll() != 0);
    try testing.expectError(error.BadMessage, wire.receive(&out));

    // Overflowing waiting() saturates in poll() instead of panicking.
    const MaxWaiting = struct {
        fn queue() rpc.Queue {
            return .{
                .ctx = @ptrFromInt(8),
                .vtable = &.{
                    .send = send,
                    .receive = receive,
                    .waiting = waiting,
                    .free = free,
                },
                .message_bytes = 6,
            };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Queue.Error!void {}
        fn receive(_: *anyopaque, _: []u8) rpc.Queue.Error!bool {
            return false;
        }
        fn waiting(_: *anyopaque) usize {
            return std.math.maxInt(usize);
        }
        fn free(_: *anyopaque) usize {
            return 0;
        }
    };
    var tx_buf: [6]u8 = undefined;
    var rx_buf: [6]u8 = undefined;
    var sat = try rpc.QueueTransport.init(MaxWaiting.queue(), MaxWaiting.queue(), &tx_buf, &rx_buf);
    try testing.expectEqual(std.math.maxInt(usize), sat.transport().poll());
}

test "QueueTransport.init rejects overlapping tx_message and rx_message buffers" {
    var store: [64]u8 = undefined;
    var q_out = MockQueue.init(&store, message_bytes);
    var q_in = MockQueue.init(&store, message_bytes);
    var shared: [message_bytes + 4]u8 = undefined;

    try testing.expectError(
        error.OverlappingBuffers,
        rpc.QueueTransport.init(q_out.queue(), q_in.queue(), shared[0..message_bytes], shared[0..message_bytes]),
    );
    try testing.expectError(
        error.OverlappingBuffers,
        rpc.QueueTransport.init(q_out.queue(), q_in.queue(), shared[0..message_bytes], shared[2 .. 2 + message_bytes]),
    );
}

test "QueueTransport supports asymmetric out and in message sizes" {
    var out_store: [4 * 5]u8 = undefined; // 2-byte prefix + 3-byte room
    var in_store: [4 * 10]u8 = undefined; // 2-byte prefix + 8-byte room
    var q_out = MockQueue.init(&out_store, 5);
    var q_in = MockQueue.init(&in_store, 10);
    var tx_buf: [5]u8 = undefined;
    var rx_buf: [10]u8 = undefined;

    var qt = try rpc.QueueTransport.init(q_out.queue(), q_in.queue(), &tx_buf, &rx_buf);
    const wire = qt.transport();

    // 7 bytes split across 3 outbound messages (3 + 3 + 1).
    try wire.send("abcdefg");
    try testing.expectEqual(@as(usize, 3), q_out.count);

    // 7 bytes arrive in a single 10-byte inbound message.
    try q_in.inject(&.{ 7, 0, '1', '2', '3', '4', '5', '6', '7', 0 });
    var got: [16]u8 = undefined;
    try testing.expectEqualStrings("1234567", got[0..try wire.receive(&got)]);
}

test "QueueTransport handles QueueDown on send, mid-receive, and during reset" {
    // 1. QueueDown on send sticks as LinkDown.
    {
        var end: End = .{};
        try end.init();
        end.out.down = true;
        try testing.expectError(error.LinkDown, end.link.transport().send("hi"));
        end.out.down = false;
        try testing.expectError(error.LinkDown, end.link.transport().send("hi"));
    }

    // 2. QueueDown mid-receive delivers buffered good bytes first, then reports sticky LinkDown.
    {
        var end: End = .{};
        try end.init();
        const wire = end.link.transport();
        try end.in.inject(&.{ 2, 0, 'o', 'k', 0, 0 });
        try end.in.inject(&.{ 2, 0, 'n', 'o', 0, 0 });

        var first: [1]u8 = undefined;
        try testing.expectEqualStrings("o", first[0..try wire.receive(&first)]);
        // Now mark inbound queue down; next receive still returns 'k' before failing on next pull.
        end.in.down = true;
        var rest: [4]u8 = undefined;
        try testing.expectEqualStrings("k", rest[0..try wire.receive(&rest)]);
        try testing.expectError(error.LinkDown, wire.receive(&rest));

        // 3. reset() while queue is still down terminates cleanly without panicking or looping.
        end.link.reset();
        try testing.expectError(error.LinkDown, wire.receive(&rest));
    }
}
