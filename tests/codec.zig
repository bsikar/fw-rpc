//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! The struct codec: sizes, and every way an encode or a decode is refused.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const codec = rpc.codec;
const messages = @import("messages.zig");
const Blob = messages.Blob;
const Mixed = messages.Mixed;

const header_bytes = rpc.frame.Header.bytes;

/// A length prefix, as the wire carries it.
fn prefix(len: u32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, len, .little);
    return bytes;
}

test "the comptime maximum is the widest encoding of each message" {
    try testing.expectEqual(@as(usize, 0), codec.maxSize(messages.Empty));
    try testing.expectEqual(@as(usize, 30), codec.maxSize(messages.Ints));
    try testing.expectEqual(@as(usize, 3), codec.maxSize(messages.Tagged));
    try testing.expectEqual(@as(usize, 4 + 4 + 16), codec.maxSize(Blob));
    try testing.expectEqual(@as(usize, 1 + 4 + 8 + 2 + 4 + 32), codec.maxSize(Mixed));
}

test "size is the exact length of the encoding" {
    inline for (messages.cases) |case| {
        const T = @TypeOf(case.value);
        const payload = case.golden[header_bytes..];
        try testing.expectEqual(payload.len, try codec.size(T, case.value));
    }
}

test "a value at its bounds fills a maximum buffer exactly" {
    const value: Blob = .{ .addr = 1, .data = &@as([Blob.max_len.data]u8, @splat(0xAB)) };
    var out: [codec.maxSize(Blob)]u8 = undefined;
    try testing.expectEqual(out.len, (try codec.encode(Blob, value, &out)).len);
}

test "a buffer one byte short is refused and left alone" {
    inline for (messages.cases) |case| {
        const T = @TypeOf(case.value);
        if (codec.maxSize(T) == 0) continue;
        const need = try codec.size(T, case.value);

        var out: [64]u8 = @splat(0x7E);
        try testing.expectError(error.NoSpace, codec.encode(T, case.value, out[0 .. need - 1]));
        for (out) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);
    }
}

test "a slice past its bound is refused on encode and the buffer left alone" {
    const value: Blob = .{ .addr = 1, .data = &@as([Blob.max_len.data + 1]u8, @splat(0xAB)) };
    var out: [64]u8 = @splat(0x7E);
    try testing.expectError(error.Oversize, codec.encode(Blob, value, &out));
    try testing.expectError(error.Oversize, codec.size(Blob, value));
    for (out) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);
}

test "a length past the bound is oversize even when the bytes are all there" {
    const len = Blob.max_len.data + 1;
    const in = prefix(0) ++ prefix(len) ++ @as([len]u8, @splat(0xAB));
    try testing.expectError(error.Oversize, codec.decode(Blob, &in));
}

test "a length past the end of the input is truncated" {
    const in = prefix(0) ++ prefix(5) ++ @as([4]u8, @splat(0xAB));
    try testing.expectError(error.Truncated, codec.decode(Blob, &in));
}

test "a length of all ones is oversize, not an overflow" {
    const in = prefix(0) ++ prefix(0xFFFF_FFFF) ++ @as([4]u8, @splat(0xAB));
    try testing.expectError(error.Oversize, codec.decode(Blob, &in));
}

test "every strict prefix of a valid payload is truncated" {
    inline for (messages.cases) |case| {
        const payload = case.golden[header_bytes..];
        for (0..payload.len) |len| {
            const got = codec.decode(@TypeOf(case.value), payload[0..len]);
            try testing.expectError(error.Truncated, got);
        }
    }
}

test "a byte after the last field is trailing" {
    inline for (messages.cases) |case| {
        var in: [64]u8 = undefined;
        const payload = case.golden[header_bytes..];
        @memcpy(in[0..payload.len], payload);
        in[payload.len] = 0;
        const got = codec.decode(@TypeOf(case.value), in[0 .. payload.len + 1]);
        try testing.expectError(error.Trailing, got);
    }
}

test "an enum tag the type does not name is refused, at either width" {
    const Tagged = messages.Tagged;
    _ = try codec.decode(Tagged, &.{ 0x07, 0x5A, 0xA5 });
    try testing.expectError(error.BadTag, codec.decode(Tagged, &.{ 0x02, 0x5A, 0xA5 }));
    try testing.expectError(error.BadTag, codec.decode(Tagged, &.{ 0x07, 0xA5, 0x5A }));
}

test "a union is as wide as its tag and its widest field" {
    try testing.expectEqual(@as(usize, 2 + 1 + 4 + 8), codec.maxSize(messages.Reply));
}

test "a union tag the union does not name is refused" {
    const Reply = messages.Reply;
    _ = try codec.decode(Reply, &.{ 1, 0, 0x00 });
    try testing.expectError(error.BadTag, codec.decode(Reply, &.{ 1, 0, 0x02 }));
    try testing.expectError(error.BadTag, codec.decode(Reply, &.{ 1, 0, 0xFF }));
}

test "a union field's own rules still hold behind the tag" {
    const Reply = messages.Reply;
    const long = prefix(9) ++ @as([9]u8, @splat(0xAB));
    try testing.expectError(error.Oversize, codec.decode(Reply, &([_]u8{ 1, 0, 4 } ++ long)));
    try testing.expectError(error.Truncated, codec.decode(Reply, &.{ 1, 0, 1, 0xEF }));
    try testing.expectError(error.Trailing, codec.decode(Reply, &.{ 1, 0, 0, 0 }));

    const value: Reply = .{ .seq = 1, .body = .{ .text = "nine long" } };
    var out: [32]u8 = @splat(0x7E);
    try testing.expectError(error.Oversize, codec.encode(Reply, value, &out));
    for (out) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);
}

test "decoded slices point into the input rather than a copy" {
    const in = prefix(9) ++ prefix(3) ++ [_]u8{ 1, 2, 3 };
    const value = try codec.decode(Blob, &in);
    try testing.expectEqual(@as(u32, 9), value.addr);
    try testing.expectEqual(@intFromPtr(&in[8]), @intFromPtr(value.data.ptr));
    try testing.expectEqual(@as(usize, 3), value.data.len);
}

test "extreme u32 slice length prefixes fail as Oversize before Truncated" {
    const huge = prefix(1) ++ prefix(std.math.maxInt(u32));
    try testing.expectError(error.Oversize, codec.decode(Blob, &huge));

    const over_by_one = prefix(1) ++ prefix(Blob.max_len.data + 1);
    try testing.expectError(error.Oversize, codec.decode(Blob, &over_by_one));

    const exact_trunc = prefix(1) ++ prefix(Blob.max_len.data) ++ [_]u8{0xAA};
    try testing.expectError(error.Truncated, codec.decode(Blob, &exact_trunc));
}

test "trailing garbage after a complete value is rejected with Trailing" {
    var out: [codec.maxSize(Blob) + 4]u8 = undefined;
    const encoded = try codec.encode(Blob, .{ .addr = 7, .data = "hi" }, &out);
    out[encoded.len] = 0x00;
    try testing.expectError(error.Trailing, codec.decode(Blob, out[0 .. encoded.len + 1]));
}

test "signed integer extremes and nested tagged unions round-trip canonically" {
    const Signed = struct { a: i8, b: i16, c: i32, d: i64 };
    const InnerTag = enum(u8) { empty = 0, bytes = 1 };
    const Inner = union(InnerTag) {
        empty: void,
        bytes: []const u8,
        pub const max_len = .{ .bytes = 8 };
    };
    const OuterTag = enum(u16) { none = 0, nested = 2 };
    const Outer = union(OuterTag) { none: void, nested: Inner };
    const Envelope = struct { outer: Outer };

    const extreme: Signed = .{
        .a = std.math.minInt(i8),
        .b = std.math.maxInt(i16),
        .c = std.math.minInt(i32),
        .d = std.math.minInt(i64),
    };
    var buf: [codec.maxSize(Signed)]u8 = undefined;
    const wire = try codec.encode(Signed, extreme, &buf);
    try testing.expectEqualDeep(extreme, try codec.decode(Signed, wire));

    var ubuf: [codec.maxSize(Envelope)]u8 = undefined;
    const msg: Envelope = .{ .outer = .{ .nested = .{ .bytes = "ok!" } } };
    const uwire = try codec.encode(Envelope, msg, &ubuf);
    try testing.expectEqualDeep(msg, try codec.decode(Envelope, uwire));

    // Corrupt inner union tag -> BadTag.
    var bad: [codec.maxSize(Envelope)]u8 = undefined;
    @memcpy(bad[0..uwire.len], uwire);
    bad[2] = 0x7F;
    try testing.expectError(error.BadTag, codec.decode(Envelope, bad[0..uwire.len]));
}

test "zero max_len slice accepts empty slice and rejects non-empty on encode and decode" {
    const ZeroSlice = struct {
        data: []const u8,
        pub const max_len = .{ .data = 0 };
    };
    var buf: [codec.maxSize(ZeroSlice)]u8 = undefined;
    const wire = try codec.encode(ZeroSlice, .{ .data = "" }, &buf);
    const decoded = try codec.decode(ZeroSlice, wire);
    try testing.expectEqual(@as(usize, 0), decoded.data.len);
    try testing.expectError(error.Oversize, codec.encode(ZeroSlice, .{ .data = "a" }, &buf));

    const over = prefix(1) ++ [_]u8{'a'};
    try testing.expectError(error.Oversize, codec.decode(ZeroSlice, &over));
}

test "signed-tag enums and signed-tag unions round-trip canonically and reject invalid tags" {
    const Signed8 = enum(i8) { neg_min = -128, neg_one = -1, zero = 0, pos = 42 };
    const Signed16 = enum(i16) { low = -32768, mid = -7, high = 1024 };
    const Signed32 = enum(i32) { min = std.math.minInt(i32), max = std.math.maxInt(i32) };
    const Signed64 = enum(i64) { neg = -0x0102_0304_0506_0708, pos = 0x1122_3344_5566_7788 };
    const SignedEnums = struct { a: Signed8, b: Signed16, c: Signed32, d: Signed64 };

    const sample: SignedEnums = .{ .a = .neg_min, .b = .mid, .c = .min, .d = .neg };
    var buf: [codec.maxSize(SignedEnums)]u8 = undefined;
    const wire = try codec.encode(SignedEnums, sample, &buf);
    try testing.expectEqualDeep(sample, try codec.decode(SignedEnums, wire));

    // Reject an unnamed negative i8 tag (-2 = 0xFE).
    var bad = buf;
    bad[0] = 0xFE;
    try testing.expectError(error.BadTag, codec.decode(SignedEnums, bad[0..wire.len]));

    // Signed-tag union with negative and positive variants.
    const UTag = enum(i16) { empty = -10, num = -1, bytes = 7 };
    const UBody = union(UTag) {
        empty: void,
        num: i32,
        bytes: []const u8,
        pub const max_len = .{ .bytes = 12 };
    };
    const UMsg = struct { u: UBody };

    const variants = [_]UMsg{
        .{ .u = .empty },
        .{ .u = .{ .num = std.math.minInt(i32) } },
        .{ .u = .{ .bytes = "signed!" } },
    };
    for (variants) |v| {
        var ubuf: [codec.maxSize(UMsg)]u8 = undefined;
        const uwire = try codec.encode(UMsg, v, &ubuf);
        try testing.expectEqualDeep(v, try codec.decode(UMsg, uwire));
        for (0..uwire.len) |cut| {
            try testing.expectError(error.Truncated, codec.decode(UMsg, uwire[0..cut]));
        }
    }
    // Tag 0 is unnamed in UTag -> BadTag.
    try testing.expectError(error.BadTag, codec.decode(UMsg, &.{ 0, 0 }));
    // Tag -2 (0xFE, 0xFF) is unnamed in UTag -> BadTag.
    try testing.expectError(error.BadTag, codec.decode(UMsg, &.{ 0xFE, 0xFF }));
}

test "deeply nested unions and multi-slice structs enforce bounds and leave output untouched on error" {
    const LeafTag = enum(u8) { none = 0, data = 5 };
    const Leaf = union(LeafTag) {
        none: void,
        data: []const u8,
        pub const max_len = .{ .data = 6 };
    };
    const MidTag = enum(u16) { leaf = 0x0102, raw = 0x0304 };
    const Mid = union(MidTag) { leaf: Leaf, raw: u64 };
    const TopTag = enum(u32) { empty = 0, mid = 0xCAFE_BABE };
    const Top = union(TopTag) { empty: void, mid: Mid };
    const Deep = struct {
        head: []const u8,
        top: Top,
        tail: []const u8,
        pub const max_len = .{ .head = 4, .tail = 4 };
    };

    const valid: Deep = .{
        .head = "abcd",
        .top = .{ .mid = .{ .leaf = .{ .data = "123456" } } },
        .tail = "wxyz",
    };
    var out: [codec.maxSize(Deep)]u8 = @splat(0x5A);
    const wire = try codec.encode(Deep, valid, &out);
    try testing.expectEqualDeep(valid, try codec.decode(Deep, wire));

    // Every strict prefix is Truncated; one extra byte is Trailing.
    for (0..wire.len) |cut| {
        try testing.expectError(error.Truncated, codec.decode(Deep, wire[0..cut]));
    }
    var with_extra: [codec.maxSize(Deep) + 1]u8 = @splat(0);
    @memcpy(with_extra[0..wire.len], wire);
    try testing.expectError(error.Trailing, codec.decode(Deep, with_extra[0 .. wire.len + 1]));

    // Second slice oversize leaves output canary untouched.
    var canary: [codec.maxSize(Deep)]u8 = @splat(0xA5);
    const bad_tail: Deep = .{ .head = "ok", .top = .empty, .tail = "12345" };
    try testing.expectError(error.Oversize, codec.encode(Deep, bad_tail, &canary));
    for (canary) |b| try testing.expectEqual(@as(u8, 0xA5), b);

    // Leaf slice oversize leaves output canary untouched.
    const bad_leaf: Deep = .{
        .head = "ok",
        .top = .{ .mid = .{ .leaf = .{ .data = "1234567" } } },
        .tail = "ok",
    };
    try testing.expectError(error.Oversize, codec.encode(Deep, bad_leaf, &canary));
    for (canary) |b| try testing.expectEqual(@as(u8, 0xA5), b);

    // Corrupting top, mid, or leaf tags each yields BadTag.
    var bad_top = out;
    bad_top[4 + 4] ^= 0x01;
    try testing.expectError(error.BadTag, codec.decode(Deep, bad_top[0..wire.len]));
    var bad_mid = out;
    bad_mid[4 + 4 + 4] ^= 0x01;
    try testing.expectError(error.BadTag, codec.decode(Deep, bad_mid[0..wire.len]));
    var bad_leaf_tag = out;
    bad_leaf_tag[4 + 4 + 4 + 2] ^= 0x01;
    try testing.expectError(error.BadTag, codec.decode(Deep, bad_leaf_tag[0..wire.len]));
}

test "adversarial PRNG: codec round-trip, canary preservation, and canonical mutation invariant" {
    const Tag = enum(i8) { none = -1, num = 0, blob = 9 };
    const Choice = union(Tag) {
        none: void,
        num: i64,
        blob: []const u8,
        pub const max_len = .{ .blob = 16 };
    };
    const FuzzMsg = struct {
        a: u8,
        b: i16,
        c: u32,
        choice: Choice,
        extra: []const u8,
        pub const max_len = .{ .extra = 12 };
    };

    var prng = std.Random.DefaultPrng.init(0xC0DE_C0DE_5EED_0001);
    const rand = prng.random();
    var blob_backing: [16]u8 = undefined;
    var extra_backing: [12]u8 = undefined;
    var enc_buf: [codec.maxSize(FuzzMsg)]u8 = undefined;
    var reenc_buf: [codec.maxSize(FuzzMsg)]u8 = undefined;
    var mut_buf: [codec.maxSize(FuzzMsg) + 8]u8 = undefined;

    for (0..4_000) |_| {
        const extra_len = rand.uintAtMost(usize, extra_backing.len);
        rand.bytes(extra_backing[0..extra_len]);
        const choice: Choice = switch (rand.uintLessThan(u8, 3)) {
            0 => .none,
            1 => .{ .num = rand.int(i64) },
            else => blk: {
                const blen = rand.uintAtMost(usize, blob_backing.len);
                rand.bytes(blob_backing[0..blen]);
                break :blk .{ .blob = blob_backing[0..blen] };
            },
        };
        const msg: FuzzMsg = .{
            .a = rand.int(u8),
            .b = rand.int(i16),
            .c = rand.int(u32),
            .choice = choice,
            .extra = extra_backing[0..extra_len],
        };

        const wire = try codec.encode(FuzzMsg, msg, &enc_buf);
        try testing.expectEqual(wire.len, try codec.size(FuzzMsg, msg));
        try testing.expectEqualDeep(msg, try codec.decode(FuzzMsg, wire));

        // Undersized output buffer fails with NoSpace and preserves canary bytes.
        const short_len = rand.uintLessThan(usize, wire.len);
        var canary: [codec.maxSize(FuzzMsg)]u8 = @splat(0x7E);
        try testing.expectError(error.NoSpace, codec.encode(FuzzMsg, msg, canary[0..short_len]));
        for (canary) |byte| try testing.expectEqual(@as(u8, 0x7E), byte);

        // Mutated wire bytes must either fail cleanly or decode & re-encode identically.
        @memcpy(mut_buf[0..wire.len], wire);
        var mut_len = wire.len;
        switch (rand.uintLessThan(u8, 4)) {
            0 => mut_len = rand.uintAtMost(usize, mut_len),
            1 => mut_buf[rand.uintLessThan(usize, mut_len)] ^= @as(u8, 1) << rand.int(u3),
            2 => mut_buf[rand.uintLessThan(usize, mut_len)] = rand.int(u8),
            else => {
                const add = rand.intRangeAtMost(usize, 1, 8);
                rand.bytes(mut_buf[mut_len..][0..add]);
                mut_len += add;
            },
        }
        if (codec.decode(FuzzMsg, mut_buf[0..mut_len])) |decoded| {
            const again = try codec.encode(FuzzMsg, decoded, &reenc_buf);
            try testing.expectEqualSlices(u8, mut_buf[0..mut_len], again);
        } else |err| {
            try testing.expect(
                err == error.Truncated or err == error.Oversize or err == error.BadTag or err == error.Trailing,
            );
        }
    }
}

test "union tag enum with isValid rejects invalid tags on encode and decode" {
    const ValidatedTag = enum(u8) {
        invalid = 0,
        num = 1,
        bytes = 2,

        pub fn isValid(self: @This()) bool {
            return self != .invalid;
        }
    };
    const ValidatedUnion = union(ValidatedTag) {
        invalid: void,
        num: u16,
        bytes: []const u8,

        pub const max_len = .{ .bytes = 8 };
    };
    const Msg = struct { u: ValidatedUnion };

    var out: [codec.maxSize(Msg)]u8 = @splat(0x7E);
    try testing.expectError(error.BadTag, codec.encode(Msg, .{ .u = .invalid }, &out));
    for (out) |b| try testing.expectEqual(@as(u8, 0x7E), b);

    // Valid variant encodes and decodes cleanly.
    const raw = try codec.encode(Msg, .{ .u = .{ .num = 0x1234 } }, &out);
    const decoded = try codec.decode(Msg, raw);
    try testing.expectEqual(@as(u16, 0x1234), decoded.u.num);

    // Wire tag 0 (invalid per isValid()) is rejected as BadTag.
    try testing.expectError(error.BadTag, codec.decode(Msg, &.{0x00}));
}
