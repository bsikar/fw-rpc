//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Every test message against its checked-in frame, in both directions.

const std = @import("std");
const testing = std.testing;

const rpc = @import("fw_rpc");
const messages = @import("messages.zig");

comptime {
    _ = @import("messages.zig");
    _ = @import("mock_queue.zig");
    _ = @import("mock_signal.zig");
    _ = @import("service.zig");
    _ = @import("fuzz_corpus.zig");
}

test "every message encodes to its golden frame, byte for byte" {
    inline for (messages.cases) |case| {
        const T = @TypeOf(case.value);
        var out: [rpc.frame.maxSize(T)]u8 = undefined;
        const frame = try rpc.frame.encode(T, case.kind, case.value, &out);
        try testing.expectEqualSlices(u8, case.golden, frame);
    }
}

test "every golden frame decodes to its message" {
    inline for (messages.cases) |case| {
        const T = @TypeOf(case.value);
        const frame = try rpc.frame.split(case.golden, rpc.codec.maxSize(T));
        try testing.expectEqual(case.kind, frame.kind);
        try testing.expectEqual(@as(usize, 0), frame.rest.len);
        try testing.expectEqualDeep(case.value, try rpc.codec.decode(T, frame.payload));
    }
}

test "a decoded golden frame encodes back to the same bytes" {
    inline for (messages.cases) |case| {
        const T = @TypeOf(case.value);
        const frame = try rpc.frame.split(case.golden, rpc.codec.maxSize(T));
        const value = try rpc.codec.decode(T, frame.payload);

        var out: [rpc.frame.maxSize(T)]u8 = undefined;
        const again = try rpc.frame.encode(T, frame.kind, value, &out);
        try testing.expectEqualSlices(u8, case.golden, again);
    }
}

test "no fixture has gone missing" {
    try testing.expectEqual(@as(usize, 15), messages.cases.len);
}

test "golden hex fixture parser handles Windows CRLF and tab separators identically" {
    const lf = "00 00 00 00\n01 00\n";
    const crlf = "00\t00 00 00\r\n01 00\r\n";
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    const pa = try messages.parseHexBytes(lf, &a);
    const pb = try messages.parseHexBytes(crlf, &b);
    try testing.expectEqualSlices(u8, pa, pb);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x00, 0x00, 0x00, 0x01, 0x00 }, pb);
    try testing.expectError(error.BadHex, messages.parseHexBytes("ZZ", &a));
}
