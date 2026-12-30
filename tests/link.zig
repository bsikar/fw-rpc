//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Frames coming off a transport that delivers them in pieces.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const messages = @import("messages.zig");
const Blob = messages.Blob;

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

test "Inbox drains an already-buffered complete frame before reading a broken transport" {
    const CoalescedThenDown = struct {
        payload: []const u8,
        delivered: bool = false,
        receives: usize = 0,

        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &.{ .send = send, .receive = receive, .poll = poll } };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Transport.Error!void {}
        fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.receives += 1;
            if (!self.delivered) {
                self.delivered = true;
                @memcpy(into[0..self.payload.len], self.payload);
                return self.payload.len;
            }
            return error.LinkDown;
        }
        fn poll(_: *anyopaque) usize {
            return 1;
        }
    };

    var wire_bytes: [2 * max_frame]u8 = undefined;
    const f1 = try rpc.frame.encode(Blob, 11, .{ .addr = 1, .data = "one" }, &wire_bytes);
    const f2 = try rpc.frame.encode(Blob, 22, .{ .addr = 2, .data = "two" }, wire_bytes[f1.len..]);
    const combined = wire_bytes[0 .. f1.len + f2.len];

    var src: CoalescedThenDown = .{ .payload = combined };
    var rx: [2 * max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &rx };

    const first = (try inbox.next(src.transport())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 11), first.kind);
    try testing.expectEqualDeep(Blob{ .addr = 1, .data = "one" }, try rpc.codec.decode(Blob, first.payload));
    try testing.expectEqual(@as(usize, 1), src.receives);

    // Frame 2 is already buffered in rx: must be returned without touching the broken transport.
    const second = (try inbox.next(src.transport())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 22), second.kind);
    try testing.expectEqualDeep(Blob{ .addr = 2, .data = "two" }, try rpc.codec.decode(Blob, second.payload));
    try testing.expectEqual(@as(usize, 1), src.receives);

    // Once buffered frames are drained, the transport error surfaces.
    try testing.expectError(error.LinkDown, inbox.next(src.transport()));
    try testing.expectEqual(@as(usize, 2), src.receives);
}

test "Inbox.next drains chunked transport in one call and exits cleanly if receive returns zero" {
    const ChunkSource = struct {
        data: []const u8,
        pos: usize = 0,
        chunk: usize = 1,
        stall_once: bool = false,
        receives: usize = 0,

        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &.{ .send = send, .receive = receive, .poll = poll } };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Transport.Error!void {}
        fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.receives += 1;
            if (self.stall_once) {
                self.stall_once = false;
                return 0;
            }
            const rem = self.data.len - self.pos;
            const take = @min(into.len, @min(rem, self.chunk));
            @memcpy(into[0..take], self.data[self.pos .. self.pos + take]);
            self.pos += take;
            return take;
        }
        fn poll(ctx: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.data.len - self.pos;
        }
    };

    var encoded: [max_frame]u8 = undefined;
    const val: Blob = .{ .addr = 0xCAFE, .data = "chunked!" };
    const wire = try rpc.frame.encode(Blob, 7, val, &encoded);

    // 1-byte chunked transport completes in a single Inbox.next() call.
    var src: ChunkSource = .{ .data = wire, .chunk = 1 };
    var rx: [max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &rx };
    const got = (try inbox.next(src.transport())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 7), got.kind);
    try testing.expectEqualDeep(val, try rpc.codec.decode(Blob, got.payload));
    try testing.expectEqual(wire.len, src.receives);

    // Zero-byte receive despite poll() != 0 returns null without infinite looping.
    var stalling: ChunkSource = .{ .data = wire, .chunk = 2, .stall_once = true };
    var inbox2: rpc.link.Inbox = .{ .buf = &rx };
    try testing.expectEqual(@as(?rpc.frame.Frame, null), try inbox2.next(stalling.transport()));
    try testing.expectEqual(@as(usize, 1), stalling.receives);
    const got2 = (try inbox2.next(stalling.transport())) orelse return error.TestUnexpectedResult;
    try testing.expectEqualDeep(val, try rpc.codec.decode(Blob, got2.payload));
}

test "Inbox.unread replays the last frame without re-reading the transport" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var out: [max_frame]u8 = undefined;
    const val: Blob = .{ .addr = 99, .data = "replay" };
    try rpc.link.post(loop.a(), Blob, 5, val, &out);

    var rx: [max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &rx };
    const first = (try inbox.next(loop.b())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 5), first.kind);
    inbox.unread();

    const again = (try inbox.next(loop.b())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 5), again.kind);
    try testing.expectEqualDeep(val, try rpc.codec.decode(Blob, again.payload));
    try testing.expectEqual(@as(?rpc.frame.Frame, null), try inbox.next(loop.b()));
}

test "link.admit preserves BadMagic and VersionMismatch even when fault send hits NoSpace or LinkFull" {
    var wires: [2][4]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var payload: [rpc.codec.maxSize(rpc.Hello)]u8 = undefined;

    const bad_magic = try rpc.codec.encode(rpc.Hello, .{ .magic = 0, .caps = 0 }, &payload);
    var tiny_tx: [2]u8 = undefined;
    try testing.expectError(error.BadMagic, rpc.link.admit(loop.a(), bad_magic, &tiny_tx));

    var full_tx: [rpc.frame.maxSize(rpc.Fault)]u8 = undefined;
    const bad_ver = try rpc.codec.encode(rpc.Hello, .{ .version = rpc.Protocol.version + 1, .caps = 0 }, &payload);
    // Outgoing loopback wire is only 4 bytes wide -> Fault send fails with LinkFull,
    // yet admit must still report VersionMismatch instead of masking it.
    try testing.expectError(error.VersionMismatch, rpc.link.admit(loop.a(), bad_ver, &full_tx));
}

test "Inbox delivers valid frame before sticking on an immediately following oversize header" {
    var wires: [2][64]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var out: [max_frame]u8 = undefined;
    const valid = try rpc.frame.encode(Blob, 3, .{ .addr = 1, .data = "ok" }, &out);
    var over_hdr: [rpc.frame.Header.bytes]u8 = undefined;
    (rpc.frame.Header{ .length = 999, .kind = 4 }).write(&over_hdr);

    try loop.a().send(valid);
    try loop.a().send(&over_hdr);
    try loop.a().send("tail");

    var rx: [max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &rx };
    const got = (try inbox.next(loop.b())) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u16, 3), got.kind);
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
    const remaining = loop.b().poll();
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
    try testing.expectEqual(remaining, loop.b().poll());
}

test "link.admit propagates LinkDown and BadMessage on fault send while preserving handshake error on LinkFull/NoSpace" {
    const FaultWire = struct {
        err: rpc.Transport.Error,
        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &.{ .send = send, .receive = receive, .poll = poll } };
        }
        fn send(ctx: *anyopaque, _: []const u8) rpc.Transport.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.err;
        }
        fn receive(_: *anyopaque, _: []u8) rpc.Transport.Error!usize {
            return 0;
        }
        fn poll(_: *anyopaque) usize {
            return 0;
        }
    };

    var payload_buf: [rpc.codec.maxSize(rpc.Hello)]u8 = undefined;
    const bad_ver = try rpc.codec.encode(rpc.Hello, .{ .version = rpc.Protocol.version + 1, .caps = 0 }, &payload_buf);
    var tx: [32]u8 = undefined;

    var down_wire: FaultWire = .{ .err = error.LinkDown };
    try testing.expectError(error.LinkDown, rpc.link.admit(down_wire.transport(), bad_ver, &tx));

    var bad_wire: FaultWire = .{ .err = error.BadMessage };
    try testing.expectError(error.BadMessage, rpc.link.admit(bad_wire.transport(), bad_ver, &tx));

    var full_wire: FaultWire = .{ .err = error.LinkFull };
    try testing.expectError(error.VersionMismatch, rpc.link.admit(full_wire.transport(), bad_ver, &tx));

    var tiny_tx: [2]u8 = undefined;
    try testing.expectError(error.VersionMismatch, rpc.link.admit(full_wire.transport(), bad_ver, &tiny_tx));
}
