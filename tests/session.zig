//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! A client and a server over loopback: the handshake, calls, events, and
//! each way a session refuses.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const messages = @import("messages.zig");
const service = @import("service.zig");
const Env = service.Env;
const Method = service.Method;
const Rig = service.Rig;

const version_two: rpc.Hello = .{ .version = rpc.Protocol.version + 1, .caps = 0 };

/// The next frame the server put on the wire, read as the client would.
fn fromServer(rig: *Rig, buf: []u8) !rpc.frame.Frame {
    var inbox: rpc.link.Inbox = .{ .buf = buf };
    return (try inbox.next(rig.loop.a())) orelse return error.TestUnexpectedResult;
}

test "the handshake gives each side the other's capabilities" {
    var rig: Rig = undefined;
    rig.init();
    try testing.expectEqual(null, rig.client.peer_caps);
    try rig.open();
    try testing.expectEqual(service.caps.server, rig.client.peer_caps orelse return error.TestUnexpectedResult);
    try testing.expectEqual(service.caps.client, rig.server.peer_caps orelse return error.TestUnexpectedResult);
}

test "a call before the handshake is refused on both sides" {
    var rig: Rig = undefined;
    rig.init();
    const args: service.Add = .{ .a = 1, .b = 2 };
    try testing.expectError(
        error.NotReady,
        rig.client.call(service.Add, Method.add, args, 0, &rig.tx),
    );
    try testing.expectEqual(@as(usize, 0), rig.client.pending.count());
    const sum: service.Sum = .{ .sum = 0 };
    try testing.expectError(error.NotReady, rig.server.emit(service.Sum, 1, sum, &rig.tx));

    try rig.toServer(Env.Request, rpc.Kind.request, .{ .id = 1, .method = Method.add, .args = "" });
    try testing.expectError(error.NotReady, rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(u32, 0), rig.board.calls);
    try testing.expectError(error.NotReady, rig.client.poll(&rig.tx));
}

test "a call reaches its handler and the reply comes back to its waiter" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    const args: service.Add = .{ .a = 40, .b = 2 };
    const id = try rig.client.call(service.Add, Method.add, args, 77, &rig.tx);
    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));

    const response = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id, response.id);
    try testing.expectEqual(@as(usize, 77), response.waiter);
    const sum = try rpc.codec.decode(service.Sum, response.result.ok);
    try testing.expectEqual(@as(u32, 42), sum.sum);
    try testing.expectEqual(@as(usize, 0), rig.client.pending.count());
    try testing.expectEqual(null, try rig.client.poll(&rig.tx));
}

test "a slice goes out and comes back whole" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    _ = try rig.client.call(service.Text, Method.echo, .{ .text = "ra8 rpc!" }, 0, &rig.tx);
    _ = try rig.server.poll(&rig.tx);
    const response = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    const text = try rpc.codec.decode(service.Text, response.result.ok);
    try testing.expectEqualSlices(u8, "ra8 rpc!", text.text);
}

test "responses in the other order still find their own waiters" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    const args: service.Add = .{ .a = 1, .b = 1 };
    const first = try rig.client.call(service.Add, Method.add, args, 100, &rig.tx);
    const second = try rig.client.call(service.Add, Method.add, args, 200, &rig.tx);

    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = second, .result = .{ .ok = "b" } });
    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = first, .result = .{ .ok = "a" } });

    const early = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(@as(usize, 200), early.waiter);
    try testing.expectEqualSlices(u8, "b", early.result.ok);
    try testing.expectEqual(@as(usize, 1), rig.client.pending.count());

    const late = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(@as(usize, 100), late.waiter);
    try testing.expectEqualSlices(u8, "a", late.result.ok);
}

test "events arrive between responses, in the order they were sent" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    _ = try rig.client.call(service.Add, Method.add, .{ .a = 2, .b = 3 }, 5, &rig.tx);

    try rig.server.emit(service.Text, 9, .{ .text = "before" }, &rig.tx);
    _ = try rig.server.poll(&rig.tx);
    try rig.server.emit(service.Text, 9, .{ .text = "after" }, &rig.tx);

    const before = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).event;
    try testing.expectEqual(@as(u16, 9), before.topic);
    const text = try rpc.codec.decode(service.Text, before.payload);
    try testing.expectEqualSlices(u8, "before", text.text);

    try testing.expectEqual(@as(usize, 5), ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response.waiter);

    const after = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).event;
    const last = try rpc.codec.decode(service.Text, after.payload);
    try testing.expectEqualSlices(u8, "after", last.text);
    try testing.expectEqual(@as(usize, 0), rig.client.pending.count());
}

test "a full pending table refuses the call and sends nothing" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    const args: service.Add = .{ .a = 1, .b = 1 };
    for (0..service.capacity) |waiter| {
        _ = try rig.client.call(service.Add, Method.add, args, waiter, &rig.tx);
    }
    const queued = rig.loop.b().poll();
    try testing.expectError(
        error.TableFull,
        rig.client.call(service.Add, Method.add, args, 9, &rig.tx),
    );
    try testing.expectEqual(queued, rig.loop.b().poll());

    _ = try rig.server.poll(&rig.tx);
    _ = try rig.client.poll(&rig.tx);
    _ = try rig.client.call(service.Add, Method.add, args, 9, &rig.tx);
}

test "a request the wire cannot take holds no slot" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    const junk: [32]u8 = @splat(0);
    while (rig.loop.a().send(&junk)) |_| {} else |_| {}

    const args: service.Add = .{ .a = 1, .b = 1 };
    try testing.expectError(
        error.LinkFull,
        rig.client.call(service.Add, Method.add, args, 0, &rig.tx),
    );
    try testing.expectEqual(@as(usize, 0), rig.client.pending.count());
}

test "a response to an id nobody is waiting on is an error, not ignored" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    const args: service.Add = .{ .a = 1, .b = 1 };
    const id = try rig.client.call(service.Add, Method.add, args, 0, &rig.tx);

    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = id + 1, .result = .{ .ok = "" } });
    try testing.expectError(error.UnknownId, rig.client.poll(&rig.tx));
    try testing.expectEqual(@as(usize, 1), rig.client.pending.count());

    _ = try rig.server.poll(&rig.tx);
    try testing.expectEqual(id, ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response.id);
    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = id, .result = .{ .ok = "" } });
    try testing.expectError(error.UnknownId, rig.client.poll(&rig.tx));
}

test "an unknown method gets an error response and the server carries on" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    _ = try rig.client.call(messages.Empty, Method.missing, .{}, 1, &rig.tx);
    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));
    const missing = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(rpc.Code.unknown_method, missing.result.err);
    try testing.expectEqual(@as(u32, 0), rig.board.calls);

    _ = try rig.client.call(service.Add, Method.add, .{ .a = 1, .b = 2 }, 2, &rig.tx);
    _ = try rig.server.poll(&rig.tx);
    try testing.expectEqual(@as(usize, 2), ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response.waiter);
}

test "arguments that do not decode never reach the handler" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    _ = try rig.client.callBytes(Method.add, "\x01\x02\x03", 0, &rig.tx);
    _ = try rig.server.poll(&rig.tx);
    const response = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(rpc.Code.bad_args, response.result.err);
    try testing.expectEqual(@as(u32, 0), rig.board.calls);
}

test "a handler's own refusal and a handler's broken reply both come back as codes" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    _ = try rig.client.call(messages.Empty, Method.refuse, .{}, 0, &rig.tx);
    _ = try rig.server.poll(&rig.tx);
    const refused = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(service.busy, refused.result.err);

    _ = try rig.client.call(messages.Empty, Method.overrun, .{}, 0, &rig.tx);
    _ = try rig.server.poll(&rig.tx);
    const broken = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(rpc.Code.failed, broken.result.err);
}

test "a server refuses a client of another version, and the client hears why" {
    var rig: Rig = undefined;
    rig.init();
    try rig.toServer(rpc.Hello, rpc.Kind.hello, version_two);
    try testing.expectError(error.VersionMismatch, rig.server.poll(&rig.tx));
    try testing.expectEqual(null, rig.server.peer_caps);

    try testing.expectError(error.VersionMismatch, rig.client.poll(&rig.tx));
    try testing.expectEqual(null, rig.client.peer_caps);
}

test "the refusal is a fault frame naming the version the server speaks" {
    var rig: Rig = undefined;
    rig.init();
    try rig.toServer(rpc.Hello, rpc.Kind.hello, version_two);
    try testing.expectError(error.VersionMismatch, rig.server.poll(&rig.tx));

    var buf: [Env.max_frame]u8 = undefined;
    const got = try fromServer(&rig, &buf);
    try testing.expectEqual(rpc.Kind.fault, got.kind);
    const fault = try rpc.codec.decode(rpc.Fault, got.payload);
    try testing.expectEqual(rpc.Code.version_mismatch, fault.code);
    try testing.expectEqual(rpc.Protocol.version, fault.version);
}

test "a client refuses a server of another version, and the server hears why" {
    var rig: Rig = undefined;
    rig.init();
    try rig.client.greet(&rig.tx);
    var drain: [Env.max_frame]u8 = undefined;
    _ = try rig.loop.b().receive(&drain);
    try rig.toClient(rpc.Hello, rpc.Kind.hello, version_two);
    try testing.expectError(error.VersionMismatch, rig.client.poll(&rig.tx));
    try testing.expectEqual(null, rig.client.peer_caps);
    try testing.expectError(error.VersionMismatch, rig.server.poll(&rig.tx));
}

test "a hello with the wrong magic is refused as such" {
    var rig: Rig = undefined;
    rig.init();
    try rig.toServer(rpc.Hello, rpc.Kind.hello, .{ .magic = 0, .caps = 0 });
    try testing.expectError(error.BadMagic, rig.server.poll(&rig.tx));
    try testing.expectError(error.BadMagic, rig.client.poll(&rig.tx));
}

test "a frame of a kind a side has no use for is an error" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    try rig.toServer(Env.Event, rpc.Kind.event, .{ .topic = 1, .payload = "" });
    try testing.expectError(error.Unexpected, rig.server.poll(&rig.tx));
    try rig.toClient(Env.Request, rpc.Kind.request, .{ .id = 1, .method = 1, .args = "" });
    try testing.expectError(error.Unexpected, rig.client.poll(&rig.tx));
    try rig.toClient(messages.Empty, 0, .{});
    try testing.expectError(error.Unexpected, rig.client.poll(&rig.tx));
}

test "callBytes rolls back pending slot cleanly when transport write fails" {
    const FailWire = struct {
        const vtable: rpc.Transport.VTable = .{
            .send = send,
            .receive = receive,
            .poll = poll,
        };
        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &vtable };
        }
        fn send(_: *anyopaque, _: []const u8) rpc.Transport.Error!void {
            return error.LinkDown;
        }
        fn receive(_: *anyopaque, _: []u8) rpc.Transport.Error!usize {
            return 0;
        }
        fn poll(_: *anyopaque) usize {
            return 0;
        }
    };

    var wire: FailWire = .{};
    var rx: [64]u8 = undefined;
    var tx: [64]u8 = undefined;
    var client = try rpc.Client(2, 32).init(wire.transport(), &rx, 1);
    client.peer_caps = 1;

    try testing.expectError(error.LinkDown, client.callBytes(1, "abc", 7, &tx));
    try testing.expectEqual(@as(usize, 0), client.pending.count());
}

test "client refuses unsolicited events and responses before handshake completes" {
    var rig: Rig = undefined;
    rig.init();

    try rig.toClient(Env.Event, rpc.Kind.event, .{ .topic = 1, .payload = "early" });
    try testing.expectError(error.NotReady, rig.client.poll(&rig.tx));
    try testing.expectEqual(null, rig.client.peer_caps);

    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = 1, .result = .{ .ok = "" } });
    try testing.expectError(error.NotReady, rig.client.poll(&rig.tx));
    try testing.expectEqual(null, rig.client.peer_caps);
}

test "server does not mark peer_caps ready when sending its hello reply fails" {
    var rig: Rig = undefined;
    rig.init();
    try rig.toServer(rpc.Hello, rpc.Kind.hello, .{ .caps = service.caps.client });

    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try testing.expectEqual(null, rig.server.peer_caps);

    // Retrying with a full tx buffer consumes the unread Hello without client re-sending.
    try testing.expectEqual(rpc.Step.greeted, try rig.server.poll(&rig.tx));
    try testing.expectEqual(service.caps.client, rig.server.peer_caps orelse return error.TestUnexpectedResult);
    try testing.expectEqual(rpc.Step.idle, try rig.server.poll(&rig.tx));
}

test "client request id wraps across u32 max while skipping in-flight ids" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    rig.client.pending.next_id = std.math.maxInt(u32) - 1;
    const args: service.Add = .{ .a = 3, .b = 4 };
    const id_a = try rig.client.call(service.Add, Method.add, args, 10, &rig.tx);
    const id_b = try rig.client.call(service.Add, Method.add, args, 20, &rig.tx);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32) - 1), id_a);
    try testing.expectEqual(@as(u32, std.math.maxInt(u32)), id_b);

    // Free id_a while id_b (u32 max) remains in flight; next call wraps cleanly to 0.
    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = id_a, .result = .{ .ok = "" } });
    try testing.expectEqual(@as(usize, 10), ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response.waiter);

    const id_c = try rig.client.call(service.Add, Method.add, args, 30, &rig.tx);
    try testing.expectEqual(@as(u32, 0), id_c);

    // Answer id_c, force next_id back to u32 max (still in flight), and verify collision skip to 0.
    try rig.toClient(Env.Response, rpc.Kind.response, .{ .id = id_c, .result = .{ .ok = "" } });
    try testing.expectEqual(@as(usize, 30), ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response.waiter);

    rig.client.pending.next_id = std.math.maxInt(u32);
    const id_d = try rig.client.call(service.Add, Method.add, args, 40, &rig.tx);
    try testing.expectEqual(@as(u32, 0), id_d);
    try testing.expectEqual(@as(usize, 2), rig.client.pending.count());
}

test "malformed response union tag fails closed without freeing in-flight pending slot" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    const id = try rig.client.call(service.Add, Method.add, .{ .a = 1, .b = 2 }, 55, &rig.tx);

    // Craft a response frame with valid request id but bogus ResultTag = 0x7F.
    var raw: [rpc.frame.Header.bytes + 5]u8 = undefined;
    (rpc.frame.Header{ .length = 5, .kind = rpc.Kind.response }).write(raw[0..rpc.frame.Header.bytes]);
    std.mem.writeInt(u32, raw[rpc.frame.Header.bytes..][0..4], id, .little);
    raw[rpc.frame.Header.bytes + 4] = 0x7F;
    try rig.loop.b().send(&raw);

    try testing.expectError(error.BadTag, rig.client.poll(&rig.tx));
    try testing.expectEqual(@as(usize, 1), rig.client.pending.count());
}

test "mid-session re-handshake is rejected as Unexpected without clobbering state" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    const id = try rig.client.call(service.Add, Method.add, .{ .a = 4, .b = 6 }, 88, &rig.tx);

    // Client rejects both valid and corrupt mid-session Hello without clobbering state.
    try rig.toClient(rpc.Hello, rpc.Kind.hello, .{ .caps = 0xCAFE_BABE });
    try testing.expectError(error.Unexpected, rig.client.poll(&rig.tx));
    try rig.toClient(rpc.Hello, rpc.Kind.hello, .{ .magic = 0xDEAD_BEEF, .caps = 0 });
    try testing.expectError(error.Unexpected, rig.client.poll(&rig.tx));
    try testing.expectEqual(@as(?u32, service.caps.server), rig.client.peer_caps);
    try testing.expectEqual(@as(usize, 1), rig.client.pending.count());

    // Original call still completes normally once server answers it.
    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));
    const resp = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id, resp.id);
    try testing.expectEqual(@as(usize, 88), resp.waiter);
    try testing.expectEqual(@as(u32, 10), (try rpc.codec.decode(service.Sum, resp.result.ok)).sum);

    // Server also rejects mid-session Hello without mutating peer_caps.
    try rig.toServer(rpc.Hello, rpc.Kind.hello, .{ .caps = 0x1234_5678 });
    try testing.expectError(error.Unexpected, rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(?u32, service.caps.client), rig.server.peer_caps);
}

test "unexpected frame kinds and oversize or pre-handshake server emits fail closed" {
    var rig: Rig = undefined;
    rig.init();

    // Server cannot emit before handshake.
    try testing.expectError(error.NotReady, rig.server.emit(service.Text, 1, .{ .text = "early" }, &rig.tx));

    try rig.open();

    // Server rejects response, event, and unknown frame kinds as Unexpected.
    for ([_]u16{ rpc.Kind.response, rpc.Kind.event, 0, std.math.maxInt(u16) }) |bad_kind| {
        try rig.toServer(rpc.Hello, bad_kind, .{ .caps = 0 });
        try testing.expectError(error.Unexpected, rig.server.poll(&rig.tx));
    }

    // Client rejects request and unknown frame kinds as Unexpected.
    for ([_]u16{ rpc.Kind.request, 0, std.math.maxInt(u16) }) |bad_kind| {
        try rig.toClient(rpc.Hello, bad_kind, .{ .caps = 0 });
        try testing.expectError(error.Unexpected, rig.client.poll(&rig.tx));
    }

    // Server emit whose encoded payload exceeds max_body fails with Oversize without poisoning wire.
    const HugeMsg = struct {
        data: []const u8,
        pub const max_len = .{ .data = Env.Event.max_len.payload + 8 };
    };
    const huge: [Env.Event.max_len.payload + 1]u8 = @splat('Z');
    try testing.expectError(error.Oversize, rig.server.emit(HugeMsg, 7, .{ .data = &huge }, &rig.tx));
    try testing.expectEqual(@as(?service.Client.Incoming, null), try rig.client.poll(&rig.tx));
}

test "Client.call, Server.run, and Server.emit encode directly into tx without stack-sizing to max_len" {
    // 16 MiB max_len exceeds default OS thread stacks; any [codec.maxSize(T)]u8 stack
    // temporary would overflow immediately.
    const LargeCapMsg = struct {
        data: []const u8,
        pub const max_len = .{ .data = 16 * 1024 * 1024 };
    };
    const Ctx = struct {};
    const Handlers = struct {
        fn echo(_: *Ctx, args: LargeCapMsg) rpc.Outcome(LargeCapMsg) {
            return .{ .ok = args };
        }
    };
    const BigEnv = rpc.Envelope(64);
    const BigClient = rpc.Client(2, 64);
    const BigServer = rpc.Server(Ctx, 64, .{.{ @as(u16, 1), Handlers.echo }});

    var wires: [2][256]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var client_rx: [BigEnv.max_frame]u8 = undefined;
    var server_rx: [BigEnv.max_frame]u8 = undefined;
    var tx: [BigEnv.max_frame]u8 = undefined;
    var ctx: Ctx = .{};

    var client = try BigClient.init(loop.a(), &client_rx, 1);
    var server = try BigServer.init(loop.b(), &server_rx, &ctx, 2);
    try client.greet(&tx);
    try testing.expectEqual(rpc.Step.greeted, try server.poll(&tx));
    try testing.expectEqual(@as(u32, 2), ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).ready);

    const id = try client.call(LargeCapMsg, 1, .{ .data = "lean" }, 9, &tx);
    try testing.expectEqual(rpc.Step.answered, try server.poll(&tx));
    const resp = ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id, resp.id);
    try testing.expectEqualStrings("lean", (try rpc.codec.decode(LargeCapMsg, resp.result.ok)).data);

    try server.emit(LargeCapMsg, 3, .{ .data = "evt" }, &tx);
    const ev = ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).event;
    try testing.expectEqual(@as(u16, 3), ev.topic);
    try testing.expectEqualStrings("evt", (try rpc.codec.decode(LargeCapMsg, ev.payload)).data);
}

test "server recovers cleanly from transient LinkFull on Hello without client re-greeting" {
    // 8-byte server->client wire cannot fit the 16-byte Hello reply until drained.
    const SmallRig = struct {
        a_to_b: [64]u8 = undefined,
        b_to_a: [16]u8 = undefined,
        loop: rpc.Loopback = undefined,
        board: service.Board = .{},
        c_rx: [Env.max_frame]u8 = undefined,
        s_rx: [Env.max_frame]u8 = undefined,
        tx: [Env.max_frame]u8 = undefined,
        client: service.Client = undefined,
        server: service.Server = undefined,
    };
    var rig: SmallRig = .{};
    rig.loop = rpc.Loopback.init(&rig.a_to_b, &rig.b_to_a);
    rig.client = try service.Client.init(rig.loop.a(), &rig.c_rx, service.caps.client);
    rig.server = try service.Server.init(rig.loop.b(), &rig.s_rx, &rig.board, service.caps.server);

    try rig.client.greet(&rig.tx);
    // Occupy 4 bytes in server->client wire so 16-byte Hello reply hits LinkFull.
    try rig.loop.b().send("fill");
    try testing.expectError(error.LinkFull, rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(?u32, null), rig.server.peer_caps);

    // Drain the blocking bytes and retry server.poll() WITHOUT client re-sending Hello.
    var junk: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try rig.loop.a().receive(&junk));
    try testing.expectEqual(rpc.Step.greeted, try rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(?u32, service.caps.client), rig.server.peer_caps);
    const ready = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).ready;
    try testing.expectEqual(service.caps.server, ready);
}

test "server stages post-side-effect reply across transient LinkFull without re-running handler or leaking waiter" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    const id = try rig.client.call(service.Add, Method.add, .{ .a = 19, .b = 23 }, 77, &rig.tx);

    // Fill server->client wire completely so the response send fails with LinkFull.
    const filler: [16]u8 = @splat(0xEE);
    var filled: usize = 0;
    while (rig.loop.b().send(&filler)) |_| {
        filled += filler.len;
    } else |_| {}
    while (rig.loop.b().send("x")) |_| {
        filled += 1;
    } else |_| {}

    try testing.expectError(error.LinkFull, rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(u32, 1), rig.board.calls);

    // Retrying while still full must NOT re-execute the handler and emit must not overtake.
    try testing.expectError(error.LinkFull, rig.server.poll(&rig.tx));
    try testing.expectError(error.LinkFull, rig.server.emit(service.Sum, 5, .{ .sum = 9 }, &rig.tx));
    try testing.expectEqual(@as(u32, 1), rig.board.calls);

    // Drain filler bytes so wire has space; next poll flushes the staged response.
    var drain: [64]u8 = undefined;
    while (try rig.loop.a().receive(&drain) != 0) {}

    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(u32, 1), rig.board.calls);

    const resp = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id, resp.id);
    try testing.expectEqual(@as(usize, 77), resp.waiter);
    try testing.expectEqual(@as(u32, 42), (try rpc.codec.decode(service.Sum, resp.result.ok)).sum);
    try testing.expectEqual(@as(usize, 0), rig.client.pending.count());
}

test "server preserves pre-side-effect unknown_method/bad_args and post-side-effect NoSpace replies" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    // Pre-side-effect unknown_method with tiny tx rolls back unread() and succeeds on retry.
    const id_missing = try rig.client.call(messages.Empty, Method.missing, .{}, 1, &rig.tx);
    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));
    const r1 = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id_missing, r1.id);
    try testing.expectEqual(rpc.Code.unknown_method, r1.result.err);

    // Pre-side-effect bad_args with tiny tx rolls back unread() and succeeds on retry.
    const id_bad = try rig.client.callBytes(Method.add, &.{0x01}, 2, &rig.tx);
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));
    const r2 = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id_bad, r2.id);
    try testing.expectEqual(rpc.Code.bad_args, r2.result.err);

    // Post-side-effect ok reply with tiny tx stages in server and flushes on next poll without re-running handler.
    const id_ok = try rig.client.call(service.Add, Method.add, .{ .a = 3, .b = 4 }, 3, &rig.tx);
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try testing.expectEqual(@as(u32, 1), rig.board.calls);
    try testing.expectEqual(rpc.Step.answered, try rig.server.poll(&rig.tx));
    try testing.expectEqual(@as(u32, 1), rig.board.calls);
    const r3 = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id_ok, r3.id);
    try testing.expectEqual(@as(u32, 7), (try rpc.codec.decode(service.Sum, r3.result.ok)).sum);

    // Server.emit flushes a staged response first so response precedes event on the wire.
    const id_ord = try rig.client.call(service.Add, Method.add, .{ .a = 10, .b = 20 }, 4, &rig.tx);
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try rig.server.emit(service.Sum, 9, .{ .sum = 99 }, &rig.tx);
    const first_in = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id_ord, first_in.id);
    const second_in = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).event;
    try testing.expectEqual(@as(u16, 9), second_in.topic);
}

test "Client.greet rejects duplicate greets, retries after failed send, and rejects unsolicited Hello" {
    var rig: Rig = undefined;
    rig.init();

    // Unsolicited server Hello before client.greet() is refused as Unexpected.
    try rig.toClient(rpc.Hello, rpc.Kind.hello, .{ .caps = service.caps.server });
    try testing.expectError(error.Unexpected, rig.client.poll(&rig.tx));
    try testing.expectEqual(@as(?u32, null), rig.client.peer_caps);

    // Failed greet (NoSpace) leaves greeted == false so retry succeeds.
    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, rig.client.greet(&tiny_tx));
    try testing.expect(!rig.client.greeted);

    try rig.client.greet(&rig.tx);
    try testing.expect(rig.client.greeted);
    // Second greet before or after handshake is refused as Unexpected.
    try testing.expectError(error.Unexpected, rig.client.greet(&rig.tx));

    try testing.expectEqual(rpc.Step.greeted, try rig.server.poll(&rig.tx));
    _ = (try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult;
    try testing.expectError(error.Unexpected, rig.client.greet(&rig.tx));
}

test "wire zero Code is rejected on client and handler zero Code maps to failed" {
    const ZeroSvc = struct {
        fn badErr(_: *@This(), _: messages.Empty) rpc.Outcome(messages.Empty) {
            return .{ .err = @fromBackingInt(0) };
        }
    };
    const ZeroServer = rpc.Server(ZeroSvc, 32, .{.{ @as(u16, 1), ZeroSvc.badErr }});
    var wires: [2][256]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var c_rx: [Env.max_frame]u8 = undefined;
    var s_rx: [Env.max_frame]u8 = undefined;
    var tx: [Env.max_frame]u8 = undefined;
    var svc: ZeroSvc = .{};
    var client = try rpc.Client(2, 32).init(loop.a(), &c_rx, 1);
    var server = try ZeroServer.init(loop.b(), &s_rx, &svc, 2);

    try client.greet(&tx);
    try testing.expectEqual(rpc.Step.greeted, try server.poll(&tx));
    _ = (try client.poll(&tx)) orelse return error.TestUnexpectedResult;

    // Handler returning raw 0 code must answer .failed so client is never left waiting.
    const id = try client.call(messages.Empty, 1, .{}, 11, &tx);
    try testing.expectEqual(rpc.Step.answered, try server.poll(&tx));
    const resp = ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id, resp.id);
    try testing.expectEqual(rpc.Code.failed, resp.result.err);

    // Raw wire Response with err code == 0 is rejected as BadTag without releasing pending slot.
    const id2 = try client.call(messages.Empty, 1, .{}, 22, &tx);
    var raw_resp: [rpc.frame.Header.bytes + 7]u8 = undefined;
    (rpc.frame.Header{ .length = 7, .kind = rpc.Kind.response }).write(raw_resp[0..rpc.frame.Header.bytes]);
    std.mem.writeInt(u32, raw_resp[rpc.frame.Header.bytes..][0..4], id2, .little);
    raw_resp[rpc.frame.Header.bytes + 4] = 1; // ResultTag.err
    std.mem.writeInt(u16, raw_resp[rpc.frame.Header.bytes + 5 ..][0..2], 0, .little);
    try loop.b().send(&raw_resp);
    try testing.expectError(error.BadTag, client.poll(&tx));
    try testing.expectEqual(@as(usize, 1), client.pending.count());

    // Raw wire Fault with code == 0 is rejected as BadTag.
    var raw_fault: [rpc.frame.Header.bytes + 4]u8 = undefined;
    (rpc.frame.Header{ .length = 4, .kind = rpc.Kind.fault }).write(raw_fault[0..rpc.frame.Header.bytes]);
    std.mem.writeInt(u16, raw_fault[rpc.frame.Header.bytes..][0..2], 0, .little);
    std.mem.writeInt(u16, raw_fault[rpc.frame.Header.bytes + 2 ..][0..2], rpc.Protocol.version, .little);
    try loop.b().send(&raw_fault);
    try testing.expectError(error.BadTag, client.poll(&tx));
}

test "zero-capacity Client and empty-route Server handshake, emit events, and refuse calls cleanly" {
    const EmptyServer = rpc.Server(service.Board, 32, .{});
    const EventOnlyClient = rpc.Client(0, 32);
    var wires: [2][256]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var board: service.Board = .{};
    var c_rx: [Env.max_frame]u8 = undefined;
    var s_rx: [Env.max_frame]u8 = undefined;
    var tx: [Env.max_frame]u8 = undefined;

    var client = try EventOnlyClient.init(loop.a(), &c_rx, 1);
    var server = try EmptyServer.init(loop.b(), &s_rx, &board, 2);

    try client.greet(&tx);
    try testing.expectEqual(rpc.Step.greeted, try server.poll(&tx));
    try testing.expectEqual(@as(u32, 2), ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).ready);

    // Event-only client refuses calls with TableFull, yet receives server events cleanly.
    try testing.expectError(error.TableFull, client.call(messages.Empty, 1, .{}, 0, &tx));
    try testing.expectError(error.TableFull, client.callBytes(1, "", 0, &tx));
    try server.emit(service.Sum, 4, .{ .sum = 123 }, &tx);
    const ev = ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).event;
    try testing.expectEqual(@as(u16, 4), ev.topic);
    try testing.expectEqual(@as(u32, 123), (try rpc.codec.decode(service.Sum, ev.payload)).sum);

    // Empty-route server answers any request with unknown_method.
    try rpc.link.post(loop.a(), Env.Request, rpc.Kind.request, .{ .id = 5, .method = 1, .args = "" }, &tx);
    try testing.expectEqual(rpc.Step.answered, try server.poll(&tx));
    var inbox: rpc.link.Inbox = .{ .buf = &c_rx };
    const got = (try inbox.next(loop.a())) orelse return error.TestUnexpectedResult;
    const dec = try rpc.codec.decode(Env.Response, got.payload);
    try testing.expectEqual(@as(u32, 5), dec.id);
    try testing.expectEqual(rpc.Code.unknown_method, dec.result.err);
}

test "Server.run maps handler .ok BadTag encoding failure to .err = .failed without leaking Pending slot" {
    const BadReply = struct { code: rpc.Code };
    const BadTagSvc = struct {
        calls: u32 = 0,
        fn badOk(self: *@This(), _: messages.Empty) rpc.Outcome(BadReply) {
            self.calls += 1;
            return .{ .ok = .{ .code = @fromBackingInt(0) } };
        }
    };
    const BadTagServer = rpc.Server(BadTagSvc, 32, .{.{ @as(u16, 1), BadTagSvc.badOk }});
    var wires: [2][256]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var c_rx: [Env.max_frame]u8 = undefined;
    var s_rx: [Env.max_frame]u8 = undefined;
    var tx: [Env.max_frame]u8 = undefined;
    var svc: BadTagSvc = .{};
    var client = try rpc.Client(2, 32).init(loop.a(), &c_rx, 1);
    var server: BadTagServer = undefined;
    try server.initInPlace(loop.b(), &s_rx, &svc, 2);

    try client.greet(&tx);
    try testing.expectEqual(rpc.Step.greeted, try server.poll(&tx));
    _ = (try client.poll(&tx)) orelse return error.TestUnexpectedResult;

    // Normal tx: server responds with .err = .failed and client frees its Pending slot.
    const id1 = try client.call(messages.Empty, 1, .{}, 10, &tx);
    try testing.expectEqual(rpc.Step.answered, try server.poll(&tx));
    const r1 = ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id1, r1.id);
    try testing.expectEqual(rpc.Code.failed, r1.result.err);
    try testing.expectEqual(@as(usize, 0), client.pendingCount());

    // Tiny tx: server stages the fallback .err = .failed reply and flushes cleanly via flush().
    const id2 = try client.call(messages.Empty, 1, .{}, 20, &tx);
    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, server.poll(&tiny_tx));
    try testing.expect(server.hasStaged());
    try testing.expect(try server.flush());
    try testing.expect(!server.hasStaged());
    try testing.expect(!(try server.flush()));
    const r2 = ((try client.poll(&tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id2, r2.id);
    try testing.expectEqual(rpc.Code.failed, r2.result.err);
    try testing.expectEqual(@as(usize, 0), client.pendingCount());
    try testing.expectEqual(@as(u32, 2), svc.calls);
}

test "Server stages .err and oversize-fallback .failed replies and exposes hasStaged/flush" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    // 1. Handler .err reply under NoSpace stages and flushes via flush().
    const id_err = try rig.client.call(messages.Empty, Method.refuse, .{}, 1, &rig.tx);
    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try testing.expect(rig.server.hasStaged());
    try testing.expectEqual(@as(u32, 1), rig.board.calls);
    try testing.expect(try rig.server.flush());
    try testing.expect(!rig.server.hasStaged());
    const r_err = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id_err, r_err.id);
    try testing.expectEqual(service.busy, r_err.result.err);

    // 2. Handler oversize .ok reply fallback (.failed) under LinkFull stages and flushes via flush().
    const id_over = try rig.client.call(messages.Empty, Method.overrun, .{}, 2, &rig.tx);
    const filler: [16]u8 = @splat(0xEE);
    while (rig.loop.b().send(&filler)) |_| {} else |_| {}
    while (rig.loop.b().send("x")) |_| {} else |_| {}

    try testing.expectError(error.LinkFull, rig.server.poll(&rig.tx));
    try testing.expect(rig.server.hasStaged());
    try testing.expectError(error.LinkFull, rig.server.flush());
    try testing.expect(rig.server.hasStaged());

    var drain: [64]u8 = undefined;
    while (try rig.loop.a().receive(&drain) != 0) {}
    try testing.expect(try rig.server.flush());
    try testing.expect(!rig.server.hasStaged());
    const r_over = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id_over, r_over.id);
    try testing.expectEqual(rpc.Code.failed, r_over.result.err);
}

test "Server.emit failing after flushing staged_tx does not re-stage or duplicate response" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    const id = try rig.client.call(service.Add, Method.add, .{ .a = 2, .b = 3 }, 5, &rig.tx);
    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, rig.server.poll(&tiny_tx));
    try testing.expect(rig.server.hasStaged());

    // emit() flushes staged_tx successfully, then fails encoding event into tiny_tx -> NoSpace.
    // staged_tx must remain cleared so response is delivered exactly once.
    try testing.expectError(error.NoSpace, rig.server.emit(service.Sum, 7, .{ .sum = 9 }, &tiny_tx));
    try testing.expect(!rig.server.hasStaged());

    const resp = ((try rig.client.poll(&rig.tx)) orelse return error.TestUnexpectedResult).response;
    try testing.expectEqual(id, resp.id);
    try testing.expectEqual(@as(u32, 5), (try rpc.codec.decode(service.Sum, resp.result.ok)).sum);
    try testing.expectEqual(@as(?service.Client.Incoming, null), try rig.client.poll(&rig.tx));
}

test "pre-handshake Server.serve propagates LinkDown and BadMessage from fault reply" {
    const FaultWire = struct {
        send_err: rpc.Transport.Error,
        in_bytes: []const u8,
        pos: usize = 0,
        fn transport(self: *@This()) rpc.Transport {
            return .{ .ctx = self, .vtable = &.{ .send = send, .receive = receive, .poll = poll } };
        }
        fn send(ctx: *anyopaque, _: []const u8) rpc.Transport.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.send_err;
        }
        fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const rem = self.in_bytes.len - self.pos;
            const n = @min(into.len, rem);
            @memcpy(into[0..n], self.in_bytes[self.pos .. self.pos + n]);
            self.pos += n;
            return n;
        }
        fn poll(ctx: *anyopaque) usize {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.in_bytes.len - self.pos;
        }
    };

    var req_buf: [Env.max_frame]u8 = undefined;
    const req_frame = try rpc.frame.encode(Env.Request, rpc.Kind.request, .{ .id = 1, .method = Method.add, .args = "" }, &req_buf);
    var s_rx: [Env.max_frame]u8 = undefined;
    var tx: [Env.max_frame]u8 = undefined;
    var board: service.Board = .{};

    for ([_]rpc.Transport.Error{ error.LinkDown, error.BadMessage }) |fatal| {
        var wire: FaultWire = .{ .send_err = fatal, .in_bytes = req_frame };
        var server = try service.Server.init(wire.transport(), &s_rx, &board, 1);
        try testing.expectError(fatal, server.poll(&tx));
    }
}

test "Client.call and callBytes roll back Pending slot on encode errors (Oversize, NoSpace, BadTag)" {
    var rig: Rig = undefined;
    rig.init();
    try rig.open();

    // Oversize via call()
    const Huge = struct {
        data: []const u8,
        pub const max_len = .{ .data = Env.Request.max_len.args + 8 };
    };
    const big_slice: [Env.Request.max_len.args + 1]u8 = @splat('A');
    try testing.expectError(error.Oversize, rig.client.call(Huge, Method.echo, .{ .data = &big_slice }, 1, &rig.tx));
    try testing.expectEqual(@as(usize, 0), rig.client.pendingCount());

    // NoSpace via call()
    var tiny_tx: [4]u8 = undefined;
    try testing.expectError(error.NoSpace, rig.client.call(service.Add, Method.add, .{ .a = 1, .b = 2 }, 2, &tiny_tx));
    try testing.expectEqual(@as(usize, 0), rig.client.pendingCount());

    // BadTag via call()
    const CodeArg = struct { code: rpc.Code };
    try testing.expectError(error.BadTag, rig.client.call(CodeArg, Method.add, .{ .code = @fromBackingInt(0) }, 3, &rig.tx));
    try testing.expectEqual(@as(usize, 0), rig.client.pendingCount());

    // Oversize & NoSpace via callBytes()
    try testing.expectError(error.Oversize, rig.client.callBytes(Method.echo, &big_slice, 4, &rig.tx));
    try testing.expectEqual(@as(usize, 0), rig.client.pendingCount());
    try testing.expectError(error.NoSpace, rig.client.callBytes(Method.echo, "hi", 5, &tiny_tx));
    try testing.expectEqual(@as(usize, 0), rig.client.pendingCount());
}

test "Kind.fault invalidates peer_caps, preserves Fault.version, and blocks further traffic" {
    // Client receives Fault on open session.
    {
        var rig: Rig = undefined;
        rig.init();
        try rig.open();
        try testing.expect(rig.client.isReady());
        try testing.expectEqual(@as(?rpc.Fault, null), rig.client.lastFault());

        try rig.toClient(rpc.Fault, rpc.Kind.fault, .{ .code = .version_mismatch, .version = 7 });
        try testing.expectError(error.VersionMismatch, rig.client.poll(&rig.tx));
        try testing.expect(!rig.client.isReady());
        try testing.expectEqual(@as(?u32, null), rig.client.peer_caps);
        const f = rig.client.lastFault() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(rpc.Code.version_mismatch, f.code);
        try testing.expectEqual(@as(u16, 7), f.version);

        // Further calls fail with NotReady and re-greet fails with Unexpected.
        try testing.expectError(error.NotReady, rig.client.call(service.Add, Method.add, .{ .a = 1, .b = 2 }, 0, &rig.tx));
        try testing.expectError(error.Unexpected, rig.client.greet(&rig.tx));
    }

    // Server receives Fault on open session.
    {
        var rig: Rig = undefined;
        rig.init();
        try rig.open();
        try testing.expect(rig.server.isReady());

        try rig.toServer(rpc.Fault, rpc.Kind.fault, .{ .code = .bad_magic, .version = 9 });
        try testing.expectError(error.BadMagic, rig.server.poll(&rig.tx));
        try testing.expect(!rig.server.isReady());
        const f = rig.server.lastFault() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(rpc.Code.bad_magic, f.code);
        try testing.expectEqual(@as(u16, 9), f.version);

        try testing.expectError(error.NotReady, rig.server.emit(service.Sum, 1, .{ .sum = 1 }, &rig.tx));
        try rig.toServer(rpc.Hello, rpc.Kind.hello, .{ .caps = service.caps.client });
        try testing.expectError(error.Unexpected, rig.server.poll(&rig.tx));
    }
}

test "Client.init and Server.init/initInPlace reject undersized rx buffers and sessions reject aliased rx/tx" {
    var wires: [2][128]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var board: service.Board = .{};
    var small_rx: [Env.max_frame - 1]u8 = undefined;
    var exact_rx: [Env.max_frame]u8 = undefined;

    try testing.expectError(error.BufferTooSmall, service.Client.init(loop.a(), &small_rx, 1));
    try testing.expectError(error.BufferTooSmall, service.Server.init(loop.b(), &small_rx, &board, 2));
    var srv: service.Server = undefined;
    try testing.expectError(error.BufferTooSmall, srv.initInPlace(loop.b(), &small_rx, &board, 2));

    _ = try service.Client.init(loop.a(), &exact_rx, 1);
    try srv.initInPlace(loop.b(), &exact_rx, &board, 2);

    // Aliased rx/tx in poll() and args/tx in callBytes() are refused as BadMessage.
    var rig: Rig = undefined;
    rig.init();
    try rig.open();
    try testing.expectError(error.BadMessage, rig.server.poll(&rig.server_rx));
    try testing.expectError(error.BadMessage, rig.client.poll(&rig.client_rx));
    try testing.expectError(error.BadMessage, rig.client.callBytes(Method.echo, rig.tx[0..4], 1, &rig.tx));

    // Client.cancel helper releases an in-flight slot cleanly.
    const id = try rig.client.call(service.Add, Method.add, .{ .a = 1, .b = 2 }, 9, &rig.tx);
    try testing.expectEqual(@as(usize, 1), rig.client.pendingCount());
    try testing.expect(rig.client.cancel(id));
    try testing.expectEqual(@as(usize, 0), rig.client.pendingCount());
    try testing.expect(!rig.client.cancel(id));
}
