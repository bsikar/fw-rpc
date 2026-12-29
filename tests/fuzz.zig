//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Malformed frames at the decoder: nothing it is fed may be read out of
//! bounds, and nothing it accepts may be anything but the canonical encoding.
//!
//! The same input is then put on the wire of a live session, once towards the
//! server and once towards the client. Whatever either side makes of it, what
//! it sends back must be whole frames of its own kinds, and a client must not
//! hand a response to a call that was not waiting for it.
//!
//! Two drivers share these properties. The seeded loops run on every
//! `zig build test` and are reproducible; the `std.testing.fuzz` entry is the
//! same checks under `zig build test --fuzz`, seeded with the golden frames.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const messages = @import("messages.zig");
const service = @import("service.zig");
const fuzz_corpus = @import("fuzz_corpus.zig");
const Env = service.Env;
const Kind = rpc.Kind;

comptime {
    _ = @import("messages.zig");
    _ = @import("mock_queue.zig");
    _ = @import("mock_signal.zig");
    _ = @import("service.zig");
    _ = @import("fuzz_corpus.zig");
}

const Limits = struct {
    /// The largest payload any test message can have.
    const max_payload = blk: {
        var max: usize = 0;
        for (messages.cases) |case| max = @max(max, rpc.codec.maxSize(@TypeOf(case.value)));
        break :blk max;
    };
    /// Room for the longest golden frame and a tail of junk after it.
    const input = 2 * (rpc.frame.Header.bytes + max_payload);
    const rounds_per_seed = 20_000;
    const session_rounds_per_seed = 2_000;
    /// More polls than one input can hold frames.
    const polls = input / rpc.frame.Header.bytes + 1;
    const random_rounds = 50_000;
};

const corpus = blk: {
    var frames: [messages.cases.len][]const u8 = undefined;
    for (messages.cases, &frames) |case, *frame| frame.* = case.golden;
    break :blk frames;
};

/// How far an input got.
const Outcome = enum { rejected, framed, decoded };

/// The property: `in` is refused, or it is a frame lying wholly inside `in`
/// whose payload, for every message type that accepts it, is exactly what
/// that message encodes back to.
fn check(in: []const u8) !Outcome {
    const frame = rpc.frame.split(in, Limits.max_payload) catch return .rejected;
    const header = rpc.frame.Header.bytes;
    try testing.expectEqual(in.len, header + frame.payload.len + frame.rest.len);
    try testing.expectEqual(@intFromPtr(in.ptr) + header, @intFromPtr(frame.payload.ptr));

    var outcome: Outcome = .framed;
    inline for (messages.cases) |case| {
        if (try canonical(@TypeOf(case.value), frame.payload)) outcome = .decoded;
    }
    return outcome;
}

fn canonical(comptime T: type, payload: []const u8) !bool {
    const value = rpc.codec.decode(T, payload) catch return false;
    var out: [rpc.codec.maxSize(T)]u8 = undefined;
    try testing.expectEqualSlices(u8, payload, try rpc.codec.encode(T, value, &out));
    return true;
}

/// Read everything waiting on `wire` and require it to be whole frames, each
/// one of `kinds` and each decoding as what its kind says it is.
fn wellFormed(wire: rpc.Transport, comptime kinds: []const u16) !void {
    var buf: [Env.max_frame]u8 = undefined;
    var inbox: rpc.link.Inbox = .{ .buf = &buf };
    while (try inbox.next(wire)) |got| {
        try testing.expect(std.mem.indexOfScalar(u16, kinds, got.kind) != null);
        switch (got.kind) {
            Kind.hello => _ = try rpc.codec.decode(rpc.Hello, got.payload),
            Kind.fault => _ = try rpc.codec.decode(rpc.Fault, got.payload),
            Kind.request => _ = try rpc.codec.decode(Env.Request, got.payload),
            Kind.response => _ = try rpc.codec.decode(Env.Response, got.payload),
            else => return error.TestUnexpectedResult,
        }
    }
    // Nothing left over: no frame was sent in part.
    try testing.expectEqual(inbox.used, inbox.have);
}

/// `in` on the wire towards an open server. True if it answered a request.
fn serverHolds(in: []const u8) !bool {
    var rig: service.Rig = undefined;
    rig.init();
    try rig.open();
    try rig.loop.a().send(in);

    var answered = false;
    for (0..Limits.polls) |_| switch (rig.server.poll(&rig.tx) catch break) {
        .idle => break,
        .greeted => {},
        .answered => answered = true,
    };
    try wellFormed(rig.loop.a(), &.{ Kind.hello, Kind.response, Kind.fault });
    return answered;
}

/// `in` on the wire towards a client with one call in flight. True if the
/// client took a response for it.
fn clientHolds(in: []const u8) !bool {
    var rig: service.Rig = undefined;
    rig.init();
    try rig.open();
    // The id the golden response frame answers, so an undamaged one lands.
    rig.client.pending.next_id = 7;
    const args: service.Add = .{ .a = 1, .b = 2 };
    const id = try rig.client.call(service.Add, service.Method.add, args, 7, &rig.tx);
    try rig.loop.b().send(in);

    var answered = false;
    for (0..Limits.polls) |_| {
        const incoming = (rig.client.poll(&rig.tx) catch break) orelse break;
        switch (incoming) {
            .ready, .event => {},
            .response => |response| {
                try testing.expect(!answered);
                try testing.expectEqual(id, response.id);
                try testing.expectEqual(@as(usize, 7), response.waiter);
                answered = true;
            },
        }
    }
    try testing.expectEqual(@intFromBool(!answered), rig.client.pending.count());
    try wellFormed(rig.loop.b(), &.{ Kind.request, Kind.fault });
    return answered;
}

/// Damage a copy of `seed` one to three times: cut it short, flip a bit,
/// overwrite a byte, or append junk.
fn mutate(random: std.Random, seed: []const u8, buf: *[Limits.input]u8) []const u8 {
    @memcpy(buf[0..seed.len], seed);
    var len = seed.len;
    for (0..random.intRangeAtMost(u8, 1, 3)) |_| switch (random.uintLessThan(u8, 4)) {
        0 => len = random.uintAtMost(usize, len),
        1 => if (len > 0) {
            buf[random.uintLessThan(usize, len)] ^= @as(u8, 1) << random.int(u3);
        },
        2 => if (len > 0) {
            buf[random.uintLessThan(usize, len)] = random.int(u8);
        },
        else => {
            const extra = random.uintAtMost(usize, buf.len - len);
            random.bytes(buf[len..][0..extra]);
            len += extra;
        },
    };
    return buf[0..len];
}

test "every golden frame passes the property untouched" {
    for (corpus) |frame| try testing.expectEqual(Outcome.decoded, try check(frame));
}

test "damaged golden frames are refused or decode canonically" {
    var prng = std.Random.DefaultPrng.init(0x5241_3846_5735_3138);
    var seen = std.EnumArray(Outcome, usize).initFill(0);
    var buf: [Limits.input]u8 = undefined;
    for (corpus) |seed| {
        for (0..Limits.rounds_per_seed) |_| {
            seen.getPtr(try check(mutate(prng.random(), seed, &buf))).* += 1;
        }
    }
    // A run that only ever rejected, or only ever accepted, tested one side.
    for (seen.values) |count| try testing.expect(count > 0);
}

test "random bytes are refused or decode canonically" {
    var prng = std.Random.DefaultPrng.init(0x0518);
    var buf: [Limits.input]u8 = undefined;
    for (0..Limits.random_rounds) |_| {
        const in = buf[0..prng.random().uintAtMost(usize, buf.len)];
        prng.random().bytes(in);
        _ = try check(in);
    }
}

test "a live session fed damaged frames sends only whole frames of its own" {
    var prng = std.Random.DefaultPrng.init(0x5241_3846_5735_3137);
    var buf: [Limits.input]u8 = undefined;
    var served: usize = 0;
    var answered: usize = 0;
    for (corpus) |seed| {
        for (0..Limits.session_rounds_per_seed) |_| {
            const in = mutate(prng.random(), seed, &buf);
            served += @intFromBool(try serverHolds(in));
            answered += @intFromBool(try clientHolds(in));
        }
    }
    // Some damaged input must still have got through as real traffic, or the
    // loop only ever exercised the refusals.
    try testing.expect(served > 0);
    try testing.expect(answered > 0);
}

test "fuzz: frames are refused or decode canonically, alone and in a session" {
    const one = struct {
        fn one(_: void, smith: *testing.Smith) anyerror!void {
            var buf: [Limits.input + 1]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            _ = try check(input);
            if (input.len > Limits.input) return;
            _ = try serverHolds(input);
            _ = try clientHolds(input);
        }
    }.one;
    const seeds = comptime fuzz_corpus.all(&corpus);
    try testing.fuzz({}, one, .{ .corpus = &seeds });
}

test "adversarial: Inbox reassembles multi-frame streams identically across 1-byte and random chunk splits" {
    const ChunkTransport = struct {
        data: []const u8,
        pos: usize = 0,
        chunk: usize = 1,

        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &.{
                .send = send,
                .receive = receive,
                .poll = poll,
            } };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Transport.Error!void {}
        fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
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

    var stream: [512]u8 = undefined;
    var stream_len: usize = 0;
    for (corpus[0..6]) |f| {
        @memcpy(stream[stream_len..][0..f.len], f);
        stream_len += f.len;
    }

    for ([_]usize{ 1, 2, 3, 5, 7, 13, 64 }) |chunk_sz| {
        var src = ChunkTransport{ .data = stream[0..stream_len], .chunk = chunk_sz };
        var rx: [Limits.input]u8 = undefined;
        var inbox = rpc.link.Inbox{ .buf = &rx };

        var idx: usize = 0;
        var guard: usize = 0;
        while (idx < 6 and guard < 1024) : (guard += 1) {
            if (try inbox.next(src.transport())) |got| {
                const want = try rpc.frame.split(corpus[idx], Limits.input);
                try testing.expectEqual(want.kind, got.kind);
                try testing.expectEqualSlices(u8, want.payload, got.payload);
                idx += 1;
            }
        }
        try testing.expectEqual(@as(usize, 6), idx);
    }
}

test "adversarial: u32 max header length fails closed as Oversize and stays sticky in Inbox" {
    var ab: [64]u8 = undefined;
    var ba: [64]u8 = undefined;
    var loop = rpc.Loopback.init(&ab, &ba);
    const max_hdr = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x00, 0xAA, 0xBB };
    try loop.a().send(&max_hdr);

    var rx: [32]u8 = undefined;
    var inbox = rpc.link.Inbox{ .buf = &rx };
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
    try testing.expectError(error.Oversize, inbox.next(loop.b()));
}

test "adversarial: corrupted shared-memory Ring headers stick as BadMessage until reset" {
    const mock_signal = @import("mock_signal.zig");
    var a_to_b: [rpc.ring.Layout.header_bytes + 32]u8 align(4) = undefined;
    var b_to_a: [rpc.ring.Layout.header_bytes + 32]u8 align(4) = undefined;
    const out_ring = try rpc.ring.Ring.init(&a_to_b);
    const in_ring = try rpc.ring.Ring.init(&b_to_a);
    out_ring.writeHeader();
    in_ring.writeHeader();

    var sig: mock_signal.MockSignal = .{};
    var rt = rpc.RingTransport.init(out_ring, in_ring, sig.signal());
    const wire = rt.transport();

    // Corrupt head == capacity (out of bounds) in incoming ring header.
    in_ring.publishHead(in_ring.capacity());
    try testing.expect(wire.poll() != 0);
    var dst: [16]u8 = undefined;
    try testing.expectError(error.BadMessage, wire.receive(&dst));
    // Sticky even after repairing header without calling reset().
    in_ring.writeHeader();
    try testing.expectError(error.BadMessage, wire.receive(&dst));
    try testing.expectError(error.BadMessage, wire.send("hi"));

    // Clean recovery only after explicit reset().
    rt.reset();
    try wire.send("hi");
}

test "adversarial PRNG: pre-handshake server and client hold invariants under damaged and random frames" {
    var prng = std.Random.DefaultPrng.init(0x5241_3850_5245_4853);
    const rand = prng.random();
    var buf: [Limits.input]u8 = undefined;
    var server_greeted: usize = 0;
    var client_ready: usize = 0;

    for (0..3_000) |round| {
        const seed = corpus[round % corpus.len];
        const in = if (rand.boolean()) mutate(rand, seed, &buf) else blk: {
            const len = rand.uintAtMost(usize, buf.len);
            rand.bytes(buf[0..len]);
            break :blk buf[0..len];
        };

        // Pre-handshake server fed hostile input.
        {
            var rig: service.Rig = undefined;
            rig.init();
            try rig.loop.a().send(in);
            for (0..Limits.polls) |_| switch (rig.server.poll(&rig.tx) catch break) {
                .idle => break,
                .greeted => server_greeted += 1,
                .answered => {},
            };
            try wellFormed(rig.loop.a(), &.{ Kind.hello, Kind.response, Kind.fault });
        }

        // Un-greeted client fed hostile input: must NEVER become ready.
        {
            var rig: service.Rig = undefined;
            rig.init();
            try rig.loop.b().send(in);
            for (0..Limits.polls) |_| {
                const inc = (rig.client.poll(&rig.tx) catch break) orelse break;
                try testing.expect(inc != .ready);
            }
            try testing.expectEqual(@as(?u32, null), rig.client.peer_caps);
            try wellFormed(rig.loop.b(), &.{Kind.fault});
        }

        // Greeted (awaiting server Hello) client fed hostile input.
        {
            var rig: service.Rig = undefined;
            rig.init();
            try rig.client.greet(&rig.tx);
            var drain: [Env.max_frame]u8 = undefined;
            _ = try rig.loop.b().receive(&drain);
            try rig.loop.b().send(in);
            for (0..Limits.polls) |_| {
                const inc = (rig.client.poll(&rig.tx) catch break) orelse break;
                if (inc == .ready) client_ready += 1;
            }
            try wellFormed(rig.loop.b(), &.{Kind.fault});
        }
    }
    try testing.expect(server_greeted > 0);
    try testing.expect(client_ready > 0);
}

test "adversarial PRNG: stateful session with transient LinkFull backpressure never leaks waiters or duplicates side effects" {
    var prng = std.Random.DefaultPrng.init(0x5241_3853_4553_5301);
    const rand = prng.random();

    const SmallWireRig = struct {
        a_to_b: [48]u8 = undefined,
        b_to_a: [48]u8 = undefined,
        loop: rpc.Loopback = undefined,
        board: service.Board = .{},
        c_rx: [Env.max_frame]u8 = undefined,
        s_rx: [Env.max_frame]u8 = undefined,
        tx: [Env.max_frame]u8 = undefined,
        client: service.Client = undefined,
        server: service.Server = undefined,
    };

    var rig: SmallWireRig = .{};
    rig.loop = rpc.Loopback.init(&rig.a_to_b, &rig.b_to_a);
    rig.client = service.Client.init(rig.loop.a(), &rig.c_rx, service.caps.client);
    rig.server = service.Server.init(rig.loop.b(), &rig.s_rx, &rig.board, service.caps.server);

    try rig.client.greet(&rig.tx);
    try testing.expectEqual(rpc.Step.greeted, try rig.server.poll(&rig.tx));
    _ = (try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult;

    var sent_calls: u32 = 0;
    var received_replies: u32 = 0;
    var link_full_hits: u32 = 0;
    var events_emitted: u32 = 0;
    var events_received: u32 = 0;

    for (0..2_000) |_| {
        switch (rand.uintLessThan(u8, 4)) {
            0 => {
                // Client attempts a call.
                const a = rand.int(u32);
                const b = rand.int(u32);
                if (rig.client.call(service.Add, service.Method.add, .{ .a = a, .b = b }, @as(usize, a +% b), &rig.tx)) |_| {
                    sent_calls += 1;
                } else |err| {
                    try testing.expect(err == error.TableFull or err == error.LinkFull);
                    if (err == error.LinkFull) link_full_hits += 1;
                }
            },
            1 => {
                // Server polls (may hit LinkFull and stage the reply!).
                if (rig.server.poll(&rig.tx)) |_| {} else |err| {
                    try testing.expectEqual(error.LinkFull, err);
                    link_full_hits += 1;
                }
            },
            2 => {
                // Server attempts to emit an event.
                if (rig.server.emit(service.Sum, 1, .{ .sum = events_emitted }, &rig.tx)) |_| {
                    events_emitted += 1;
                } else |err| {
                    try testing.expectEqual(error.LinkFull, err);
                    link_full_hits += 1;
                }
            },
            else => {
                // Client polls responses and events.
                if (try rig.client.poll(&rig.tx)) |inc| switch (inc) {
                    .response => |resp| {
                        const sum = try rpc.codec.decode(service.Sum, resp.result.ok);
                        try testing.expectEqual(@as(u32, @truncate(resp.waiter)), sum.sum);
                        received_replies += 1;
                    },
                    .event => events_received += 1,
                    .ready => return error.TestUnexpectedResult,
                };
            },
        }
    }

    // Drain everything remaining; every single call and event must complete cleanly.
    for (0..256) |_| {
        _ = rig.server.poll(&rig.tx) catch |err| {
            try testing.expectEqual(error.LinkFull, err);
        };
        while (try rig.client.poll(&rig.tx)) |inc| switch (inc) {
            .response => |resp| {
                const sum = try rpc.codec.decode(service.Sum, resp.result.ok);
                try testing.expectEqual(@as(u32, @truncate(resp.waiter)), sum.sum);
                received_replies += 1;
            },
            .event => events_received += 1,
            .ready => return error.TestUnexpectedResult,
        };
    }

    try testing.expectEqual(@as(usize, 0), rig.client.pending.count());
    try testing.expectEqual(sent_calls, received_replies);
    try testing.expectEqual(sent_calls, rig.board.calls);
    try testing.expectEqual(events_emitted, events_received);
    try testing.expect(sent_calls > 100);
    try testing.expect(link_full_hits > 0);
}
