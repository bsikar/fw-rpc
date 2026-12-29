//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! What a frame's kind means: the handshake, and the three kinds of traffic.
//!
//! Every number here is on the wire and is pinned. A new kind or code takes a
//! new number; an existing one never changes meaning.

const std = @import("std");
const codec = @import("codec.zig");
const frame = @import("frame.zig");

pub const Protocol = struct {
    /// The bytes `RA8R` at the start of every hello.
    pub const magic: u32 = 0x52384152;
    pub const version: u16 = 1;
};

/// The `kind` in the frame header. Zero is never sent.
pub const Kind = struct {
    pub const hello: u16 = 1;
    pub const request: u16 = 2;
    pub const response: u16 = 3;
    pub const event: u16 = 4;
    pub const fault: u16 = 5;
};

/// Why a call or a connection was refused.
///
/// Values below `first_app` belong to this library. A handler reports its own
/// failures with values from `first_app` up.
pub const Code = enum(u16) {
    unknown_method = 1,
    bad_args = 2,
    failed = 3,
    version_mismatch = 4,
    bad_magic = 5,
    not_ready = 6,
    _,

    pub const first_app: u16 = 0x0100;

    /// Zero is reserved and never a valid refusal code on the wire.
    pub fn isValid(self: Code) bool {
        return @backingInt(self) != 0;
    }
};

/// The first frame each side sends.
pub const Hello = struct {
    magic: u32 = Protocol.magic,
    version: u16 = Protocol.version,
    /// Capability bits. Their meaning belongs to the message set in use.
    caps: u32,

    pub fn check(self: Hello) error{ BadMagic, VersionMismatch }!void {
        if (self.magic != Protocol.magic) return error.BadMagic;
        if (self.version != Protocol.version) return error.VersionMismatch;
    }
};

/// A refusal that belongs to the connection rather than to one call.
pub const Fault = struct {
    code: Code,
    /// The version the sender speaks, so a mismatch names both sides.
    version: u16 = Protocol.version,
};

/// What a handler hands back: its reply, or the code to refuse with.
pub fn Outcome(comptime Reply: type) type {
    return union(enum) { ok: Reply, err: Code };
}

pub const ResultTag = enum(u8) { ok = 0, err = 1 };

/// The traffic messages, for bodies of at most `max_body` bytes.
///
/// `args`, `ok` and `payload` are a message already encoded by `codec`; the
/// envelope carries it as bytes and does not look inside.
pub fn Envelope(comptime max_body: usize) type {
    const max_request_overhead = @sizeOf(u32) + @sizeOf(u16) + @sizeOf(codec.Len);
    const max_frame_overhead = frame.Header.bytes + max_request_overhead;
    if (max_body > std.math.maxInt(u32) - max_request_overhead or
        max_body > std.math.maxInt(usize) - max_frame_overhead)
    {
        @compileError("Envelope max_body overflows wire frame length");
    }
    return struct {
        pub const Request = struct {
            id: u32,
            method: u16,
            args: []const u8,

            pub const max_len = .{ .args = max_body };
        };

        pub const Result = union(ResultTag) {
            ok: []const u8,
            err: Code,

            pub const max_len = .{ .ok = max_body };
        };

        pub const Response = struct { id: u32, result: Result };

        pub const Event = struct {
            topic: u16,
            payload: []const u8,

            pub const max_len = .{ .payload = max_body };
        };

        /// A buffer this long holds any frame either side can send.
        pub const max_frame = @max(
            frame.maxSize(Request),
            frame.maxSize(Response),
            frame.maxSize(Event),
            frame.maxSize(Hello),
            frame.maxSize(Fault),
        );

        /// Encode a `Request` frame directly into `tx` with no intermediate stack buffer.
        pub fn frameRequest(
            id: u32,
            method: u16,
            comptime Args: type,
            args: Args,
            tx: []u8,
        ) codec.Error![]u8 {
            const prefix = frame.Header.bytes + @sizeOf(u32) + @sizeOf(u16) + @sizeOf(codec.Len);
            const body_len = try codec.size(Args, args);
            if (body_len > max_body) return error.Oversize;
            const total = std.math.add(usize, prefix, body_len) catch return error.Oversize;
            const wire_len = std.math.cast(u32, total - frame.Header.bytes) orelse return error.Oversize;
            if (tx.len < total) return error.NoSpace;
            _ = try codec.encode(Args, args, tx[prefix..]);
            const header: frame.Header = .{ .length = wire_len, .kind = Kind.request };
            header.write(tx[0..frame.Header.bytes]);
            std.mem.writeInt(u32, tx[frame.Header.bytes..][0..4], id, .little);
            std.mem.writeInt(u16, tx[frame.Header.bytes + 4 ..][0..2], method, .little);
            std.mem.writeInt(codec.Len, tx[frame.Header.bytes + 6 ..][0..4], @intCast(body_len), .little);
            return tx[0..total];
        }

        /// Encode an `.ok` `Response` frame directly into `tx` with no intermediate stack buffer.
        pub fn frameResponseOk(
            id: u32,
            comptime Reply: type,
            reply: Reply,
            tx: []u8,
        ) codec.Error![]u8 {
            const prefix = frame.Header.bytes + @sizeOf(u32) + @sizeOf(ResultTag) + @sizeOf(codec.Len);
            const body_len = try codec.size(Reply, reply);
            if (body_len > max_body) return error.Oversize;
            const total = std.math.add(usize, prefix, body_len) catch return error.Oversize;
            const wire_len = std.math.cast(u32, total - frame.Header.bytes) orelse return error.Oversize;
            if (tx.len < total) return error.NoSpace;
            _ = try codec.encode(Reply, reply, tx[prefix..]);
            const header: frame.Header = .{ .length = wire_len, .kind = Kind.response };
            header.write(tx[0..frame.Header.bytes]);
            std.mem.writeInt(u32, tx[frame.Header.bytes..][0..4], id, .little);
            tx[frame.Header.bytes + 4] = @backingInt(ResultTag.ok);
            std.mem.writeInt(codec.Len, tx[frame.Header.bytes + 5 ..][0..4], @intCast(body_len), .little);
            return tx[0..total];
        }

        /// Encode an `Event` frame directly into `tx` with no intermediate stack buffer.
        pub fn frameEvent(
            topic: u16,
            comptime T: type,
            payload: T,
            tx: []u8,
        ) codec.Error![]u8 {
            const prefix = frame.Header.bytes + @sizeOf(u16) + @sizeOf(codec.Len);
            const body_len = try codec.size(T, payload);
            if (body_len > max_body) return error.Oversize;
            const total = std.math.add(usize, prefix, body_len) catch return error.Oversize;
            const wire_len = std.math.cast(u32, total - frame.Header.bytes) orelse return error.Oversize;
            if (tx.len < total) return error.NoSpace;
            _ = try codec.encode(T, payload, tx[prefix..]);
            const header: frame.Header = .{ .length = wire_len, .kind = Kind.event };
            header.write(tx[0..frame.Header.bytes]);
            std.mem.writeInt(u16, tx[frame.Header.bytes..][0..2], topic, .little);
            std.mem.writeInt(codec.Len, tx[frame.Header.bytes + 2 ..][0..4], @intCast(body_len), .little);
            return tx[0..total];
        }
    };
}
