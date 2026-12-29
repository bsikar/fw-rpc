//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! The numbers the envelope puts on the wire, pinned.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const messages = @import("messages.zig");
const Env = messages.Env;

comptime {
    _ = @import("messages.zig");
    _ = @import("mock_queue.zig");
    _ = @import("mock_signal.zig");
    _ = @import("service.zig");
    _ = @import("fuzz_corpus.zig");
}

test "the frame kinds keep their numbers" {
    try testing.expectEqual(@as(u16, 1), rpc.Kind.hello);
    try testing.expectEqual(@as(u16, 2), rpc.Kind.request);
    try testing.expectEqual(@as(u16, 3), rpc.Kind.response);
    try testing.expectEqual(@as(u16, 4), rpc.Kind.event);
    try testing.expectEqual(@as(u16, 5), rpc.Kind.fault);
}

test "the refusal codes keep their numbers" {
    const Code = rpc.Code;
    try testing.expectEqual(@as(u16, 1), @backingInt(Code.unknown_method));
    try testing.expectEqual(@as(u16, 2), @backingInt(Code.bad_args));
    try testing.expectEqual(@as(u16, 3), @backingInt(Code.failed));
    try testing.expectEqual(@as(u16, 4), @backingInt(Code.version_mismatch));
    try testing.expectEqual(@as(u16, 5), @backingInt(Code.bad_magic));
    try testing.expectEqual(@as(u16, 6), @backingInt(Code.not_ready));
    try testing.expectEqual(@as(u16, 0x0100), Code.first_app);
}

test "the magic is the bytes RA8R and the version is one" {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, rpc.Protocol.magic, .little);
    try testing.expectEqualSlices(u8, "RA8R", &bytes);
    try testing.expectEqual(@as(u16, 1), rpc.Protocol.version);
}

test "a hello is accepted only with this magic and this version" {
    try (rpc.Hello{ .caps = 0 }).check();
    const magic: rpc.Hello = .{ .magic = rpc.Protocol.magic + 1, .caps = 0 };
    try testing.expectError(error.BadMagic, magic.check());
    const version: rpc.Hello = .{ .version = rpc.Protocol.version + 1, .caps = 0 };
    try testing.expectError(error.VersionMismatch, version.check());
}

test "the largest frame is a request with a full body" {
    const header = rpc.frame.Header.bytes;
    try testing.expectEqual(@as(usize, header + 4 + 2 + 4 + 32), Env.max_frame);
    try testing.expectEqual(@as(usize, 4 + 1 + 4 + 32), rpc.codec.maxSize(Env.Response));
    try testing.expectEqual(@as(usize, 2 + 4 + 32), rpc.codec.maxSize(Env.Event));
}

test "a response result is one byte of tag, zero for ok and one for err" {
    var out: [rpc.codec.maxSize(Env.Response)]u8 = undefined;
    const ok = try rpc.codec.encode(Env.Response, .{ .id = 0, .result = .{ .ok = "" } }, &out);
    try testing.expectEqual(@as(u8, 0), ok[4]);
    const err: Env.Response = .{ .id = 0, .result = .{ .err = .failed } };
    try testing.expectEqual(@as(u8, 1), (try rpc.codec.encode(Env.Response, err, &out))[4]);
}

test "direct envelope frame helpers match frame.encode byte for byte" {
    const Msg = struct {
        tag: u16,
        data: []const u8,
        pub const max_len = .{ .data = 16 };
    };
    const sample: Msg = .{ .tag = 0x1234, .data = "hello" };
    var body_buf: [rpc.codec.maxSize(Msg)]u8 = undefined;
    const body = try rpc.codec.encode(Msg, sample, &body_buf);

    var want: [Env.max_frame]u8 = undefined;
    var got: [Env.max_frame]u8 = undefined;

    const req_want = try rpc.frame.encode(Env.Request, rpc.Kind.request, .{ .id = 9, .method = 7, .args = body }, &want);
    const req_got = try Env.frameRequest(9, 7, Msg, sample, &got);
    try testing.expectEqualSlices(u8, req_want, req_got);

    const resp_want = try rpc.frame.encode(Env.Response, rpc.Kind.response, .{ .id = 9, .result = .{ .ok = body } }, &want);
    const resp_got = try Env.frameResponseOk(9, Msg, sample, &got);
    try testing.expectEqualSlices(u8, resp_want, resp_got);

    const ev_want = try rpc.frame.encode(Env.Event, rpc.Kind.event, .{ .topic = 5, .payload = body }, &want);
    const ev_got = try Env.frameEvent(5, Msg, sample, &got);
    try testing.expectEqualSlices(u8, ev_want, ev_got);

    var tiny: [8]u8 = undefined;
    try testing.expectError(error.NoSpace, Env.frameRequest(1, 2, Msg, sample, &tiny));
    try testing.expectError(error.NoSpace, Env.frameResponseOk(1, Msg, sample, &tiny));
    try testing.expectError(error.NoSpace, Env.frameEvent(1, Msg, sample, &tiny));
}

test "raw zero refusal code is rejected on both encode and decode without modifying output" {
    const raw_zero: rpc.Code = @fromBackingInt(0);
    var out: [32]u8 = @splat(0x7E);
    try testing.expect(!raw_zero.isValid());
    try testing.expect(rpc.Code.unknown_method.isValid());
    try testing.expect(@as(rpc.Code, @fromBackingInt(rpc.Code.first_app)).isValid());

    try testing.expectError(error.BadTag, rpc.codec.encode(rpc.Fault, .{ .code = raw_zero }, &out));
    for (out) |b| try testing.expectEqual(@as(u8, 0x7E), b);

    const bad_resp: Env.Response = .{ .id = 1, .result = .{ .err = raw_zero } };
    try testing.expectError(error.BadTag, rpc.codec.encode(Env.Response, bad_resp, &out));
    for (out) |b| try testing.expectEqual(@as(u8, 0x7E), b);

    // Wire Fault with code == 0, version == 1 -> BadTag.
    try testing.expectError(error.BadTag, rpc.codec.decode(rpc.Fault, &.{ 0x00, 0x00, 0x01, 0x00 }));
    // Wire Response with id == 1, tag == err(1), code == 0 -> BadTag.
    try testing.expectError(
        error.BadTag,
        rpc.codec.decode(Env.Response, &.{ 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00 }),
    );
}

test "Envelope(0) allows empty bodies, rejects non-empty bodies, and preserves tx on error" {
    const ZeroEnv = rpc.Envelope(0);
    const OneByte = struct { x: u8 };
    var tx: [ZeroEnv.max_frame]u8 = @splat(0xA5);

    const req = try ZeroEnv.frameRequest(1, 2, messages.Empty, .{}, &tx);
    const req_f = try rpc.frame.split(req, ZeroEnv.max_frame);
    const dec_req = try rpc.codec.decode(ZeroEnv.Request, req_f.payload);
    try testing.expectEqual(@as(u32, 1), dec_req.id);
    try testing.expectEqual(@as(usize, 0), dec_req.args.len);

    const resp = try ZeroEnv.frameResponseOk(1, messages.Empty, .{}, &tx);
    const resp_f = try rpc.frame.split(resp, ZeroEnv.max_frame);
    const dec_resp = try rpc.codec.decode(ZeroEnv.Response, resp_f.payload);
    try testing.expectEqual(@as(usize, 0), dec_resp.result.ok.len);

    const ev = try ZeroEnv.frameEvent(9, messages.Empty, .{}, &tx);
    const ev_f = try rpc.frame.split(ev, ZeroEnv.max_frame);
    const dec_ev = try rpc.codec.decode(ZeroEnv.Event, ev_f.payload);
    try testing.expectEqual(@as(usize, 0), dec_ev.payload.len);

    @memset(&tx, 0xA5);
    try testing.expectError(error.Oversize, ZeroEnv.frameRequest(1, 2, OneByte, .{ .x = 1 }, &tx));
    try testing.expectError(error.Oversize, ZeroEnv.frameResponseOk(1, OneByte, .{ .x = 1 }, &tx));
    try testing.expectError(error.Oversize, ZeroEnv.frameEvent(1, OneByte, .{ .x = 1 }, &tx));
    for (tx) |b| try testing.expectEqual(@as(u8, 0xA5), b);
}

test "Hello.check reports BadMagic before VersionMismatch when both are wrong" {
    const both_bad: rpc.Hello = .{ .magic = 0x1234_5678, .version = 99, .caps = 0 };
    try testing.expectError(error.BadMagic, both_bad.check());
}
