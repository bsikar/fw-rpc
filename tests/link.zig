//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Frames coming off a transport that delivers them in pieces.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const messages = @import("messages.zig");
const Blob = messages.Blob;

comptime {
    _ = @import("messages.zig");
    _ = @import("mock_queue.zig");
    _ = @import("mock_signal.zig");
    _ = @import("service.zig");
    _ = @import("fuzz_corpus.zig");
}

const max_frame = rpc.frame.maxSize(Blob);

test "nothing on the wire is no frame" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var buf: [max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &buf };
    try testing.expectEqual(null, try inbox.next(loop.b()));
}

test "a frame arriving a byte at a time is held until it is whole" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var buf: [max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &buf };

    var out: [max_frame]u8 = undefined;
    const value: Blob = .{ .addr = 0x11223344, .data = "abc" };
    const bytes = try rpc.frame.encode(Blob, 9, value, &out);
    for (bytes[0 .. bytes.len - 1]) |byte| {
        try loop.a().send(&.{byte});
        try testing.expectEqual(null, try inbox.next(loop.b()));
    }
    try loop.a().send(bytes[bytes.len - 1 ..]);

    const got = (try inbox.next(loop.b())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 9), got.kind);
    try testing.expectEqualDeep(value, try rpc.codec.decode(Blob, got.payload));
    try testing.expectEqual(null, try inbox.next(loop.b()));
}

test "frames that arrive together come out one at a time, in order" {
    var wires: [2][128]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var buf: [2 * max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &buf };

    var out: [max_frame]u8 = undefined;
    for (1..4) |kind| {
        const value: Blob = .{ .addr = @intCast(kind), .data = "abcdefgh"[0..kind] };
        try rpc.link.post(loop.a(), Blob, @intCast(kind), value, &out);
    }
    for (1..4) |kind| {
        const got = (try inbox.next(loop.b())) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u16, @intCast(kind)), got.kind);
        try testing.expectEqual(kind, (try rpc.codec.decode(Blob, got.payload)).data.len);
    }
    try testing.expectEqual(null, try inbox.next(loop.b()));
}

test "a frame longer than the buffer is refused from its header, and stays refused" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var buf: [rpc.frame.Header.bytes + 4]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &buf };

    var header: [rpc.frame.Header.bytes]u8 = undefined;
    (rpc.frame.Header{ .length = 5, .kind = 1 }).write(&header);
    try loop.a().send(&header);
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
}

test "a frame that does not fit the wire is not sent in part" {
    var wires: [2][8]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var out: [max_frame]u8 = undefined;
    const value: Blob = .{ .addr = 1, .data = "abc" };
    try testing.expectError(error.LinkFull, rpc.link.post(loop.a(), Blob, 9, value, &out));
    try testing.expectEqual(@as(usize, 0), loop.b().poll());
}

test "Inbox refuses buffers shorter than a frame header with NoSpace" {
    var wires: [2][32]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var tiny: [rpc.frame.Header.bytes - 1]u8 = undefined;
    for (0..rpc.frame.Header.bytes) |len| {
        var inbox: rpc.link.Inbox = .{ .buf = tiny[0..len] };
        try testing.expectError(error.NoSpace, inbox.next(loop.b()));
    }
}

test "Inbox fails closed with BadMessage if a transport reports more bytes than buffer space" {
    const LyingTransport = struct {
        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &.{ .send = send, .receive = receive, .poll = poll } };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Transport.Error!void {}
        fn receive(_: *anyopaque, into: []u8) rpc.Transport.Error!usize {
            return into.len + 1;
        }
        fn poll(_: *anyopaque) usize {
            return 16;
        }
    };
    var bad: LyingTransport = .{};
    var buf: [rpc.frame.Header.bytes + 8]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &buf };
    try testing.expectError(error.BadMessage, inbox.next(bad.transport()));
}

test "Inbox accepts an exact-capacity frame and advances cleanly to the next" {
    var wires: [2][128]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var out: [max_frame]u8 = undefined;
    const exact_val: Blob = .{ .addr = 42, .data = "abcd" };
    const frame_bytes = try rpc.frame.encode(Blob, 3, exact_val, &out);
    try loop.a().send(frame_bytes);
    try loop.a().send(frame_bytes);

    var rx: [max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = rx[0..frame_bytes.len] };
    for (0..2) |_| {
        const got = (try inbox.next(loop.b())) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(u16, 3), got.kind);
        try testing.expectEqualDeep(exact_val, try rpc.codec.decode(Blob, got.payload));
    }
    try testing.expectEqual(null, try inbox.next(loop.b()));
}

test "link.refusal maps protocol fault codes and rejects malformed fault payloads" {
    var out: [rpc.codec.maxSize(rpc.Fault)]u8 = undefined;
    const cases = [_]struct { code: rpc.Code, err: rpc.Error }{
        .{ .code = .version_mismatch, .err = error.VersionMismatch },
        .{ .code = .bad_magic, .err = error.BadMagic },
        .{ .code = .not_ready, .err = error.NotReady },
        .{ .code = .failed, .err = error.Rejected },
        .{ .code = @fromBackingInt(@intCast(rpc.Code.first_app)), .err = error.Rejected },
    };
    for (cases) |c| {
        const enc = try rpc.codec.encode(rpc.Fault, .{ .code = c.code }, &out);
        try testing.expectEqual(c.err, rpc.link.refusal(enc));
    }
    try testing.expectEqual(error.Truncated, rpc.link.refusal(&.{ 0x01, 0x00 }));
    var extra: [rpc.codec.maxSize(rpc.Fault) + 1]u8 = @splat(0);
    _ = try rpc.codec.encode(rpc.Fault, .{ .code = .failed }, extra[0..rpc.codec.maxSize(rpc.Fault)]);
    try testing.expectEqual(error.Trailing, rpc.link.refusal(&extra));
}

test "inbox rejects corrupted cursor invariants with BadMessage instead of panicking" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var rx: [32]u8 = @splat(0);

    var bad_used: rpc.link.Inbox = .{ .buf = &rx, .have = 4, .used = 8 };
    try testing.expectError(error.BadMessage, bad_used.next(loop.b()));

    var bad_have: rpc.link.Inbox = .{ .buf = &rx, .have = rx.len + 1, .used = 0 };
    try testing.expectError(error.BadMessage, bad_have.next(loop.b()));
}

test "sticky oversize header in inbox does not drain subsequent transport bytes" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var rx: [rpc.frame.Header.bytes + 4]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &rx };

    // Send an oversize header claiming 100 payload bytes, followed by 8 trailing bytes.
    var header_bytes: [rpc.frame.Header.bytes]u8 = undefined;
    (rpc.frame.Header{ .length = 100, .kind = 1 }).write(&header_bytes);
    try loop.a().send(&header_bytes);
    try testing.expectError(error.Oversize, inbox.next(loop.b()));

    try loop.a().send("12345678");
    const queued_before = loop.b().poll();
    try testing.expectEqual(@as(usize, 8), queued_before);
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
    try testing.expectEqual(queued_before, loop.b().poll());
}
