//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! The calling side of a session: send requests, match responses to them.
//!
//! Nothing blocks. `call` sends and returns; `poll` hands back whatever has
//! arrived, one frame at a time, in whatever order the server answered.

const codec = @import("codec.zig");
const envelope = @import("envelope.zig");
const link = @import("link.zig");
const Pending = @import("pending.zig").Pending;
const Transport = @import("transport.zig").Transport;
const Kind = envelope.Kind;

const Error = link.Error;

/// A client with room for `capacity` calls in flight, each body at most
/// `max_body` bytes.
pub fn Client(comptime capacity: usize, comptime max_body: usize) type {
    return struct {
        const Self = @This();
        pub const Env = envelope.Envelope(max_body);
        pub const InitError = error{
            /// Receive buffer is smaller than `Env.max_frame`.
            BufferTooSmall,
        };

        /// One thing `poll` found. Slices point into the receive buffer and
        /// are valid until the next `poll`.
        pub const Incoming = union(enum) {
            /// The handshake finished; the server's capabilities.
            ready: u32,
            response: struct { id: u32, waiter: usize, result: Env.Result },
            event: Env.Event,
        };

        wire: Transport,
        inbox: link.Inbox,
        caps: u32,
        /// True once `greet` has successfully sent our hello frame.
        greeted: bool = false,
        /// The server's capabilities, once its hello has been accepted.
        peer_caps: ?u32 = null,
        /// The decoded `Fault` frame that terminated this session, if any.
        last_fault: ?envelope.Fault = null,
        pending: Pending(capacity) = .{},

        /// `rx` holds frames as they arrive, must be at least `Env.max_frame`
        /// bytes, and must outlive the client.
        pub fn init(wire: Transport, rx: []u8, caps: u32) InitError!Self {
            if (rx.len < Env.max_frame) return error.BufferTooSmall;
            return .{ .wire = wire, .inbox = .{ .buf = rx }, .caps = caps };
        }

        /// True once the handshake has completed and no `Fault` has closed it.
        pub fn isReady(self: *const Self) bool {
            return self.peer_caps != null;
        }

        /// Number of requests currently waiting for responses.
        pub fn pendingCount(self: *const Self) usize {
            return self.pending.count();
        }

        /// Drop an in-flight request slot by `id` (returns `true` if removed).
        pub fn cancel(self: *Self, id: u32) bool {
            return self.pending.remove(id);
        }

        /// The decoded `Fault` frame that closed this session, if any.
        pub fn lastFault(self: *const Self) ?envelope.Fault {
            return self.last_fault;
        }

        /// Open the session. The server's answer arrives through `poll`.
        pub fn greet(self: *Self, tx: []u8) Error!void {
            if (self.greeted or self.peer_caps != null or self.last_fault != null) return error.Unexpected;
            try link.post(self.wire, envelope.Hello, Kind.hello, .{ .caps = self.caps }, tx);
            self.greeted = true;
        }

        /// Send a request whose arguments are the message `args`.
        pub fn call(
            self: *Self,
            comptime Args: type,
            method: u16,
            args: Args,
            waiter: usize,
            tx: []u8,
        ) Error!u32 {
            if (self.peer_caps == null) return error.NotReady;
            const id = try self.pending.add(waiter);
            errdefer _ = self.pending.remove(id);

            try self.wire.send(try Env.frameRequest(id, method, Args, args, tx));
            return id;
        }

        /// Send a request whose arguments are already encoded, and return its
        /// id. `waiter` comes back with the response.
        ///
        /// A request that could not be sent holds no slot. `args` must not
        /// overlap `tx`.
        pub fn callBytes(
            self: *Self,
            method: u16,
            args: []const u8,
            waiter: usize,
            tx: []u8,
        ) Error!u32 {
            if (self.peer_caps == null) return error.NotReady;
            if (link.slicesOverlap(args, tx)) return error.BadMessage;
            const id = try self.pending.add(waiter);
            errdefer _ = self.pending.remove(id);

            const request: Env.Request = .{ .id = id, .method = method, .args = args };
            try link.post(self.wire, Env.Request, Kind.request, request, tx);
            return id;
        }

        /// Take one frame off the transport, or null if none is complete.
        ///
        /// `tx` is used only to tell a server its hello was not acceptable and
        /// must not overlap `rx`.
        pub fn poll(self: *Self, tx: []u8) Error!?Incoming {
            if (link.slicesOverlap(self.inbox.buf, tx)) return error.BadMessage;
            const got = try self.inbox.next(self.wire) orelse return null;
            switch (got.kind) {
                Kind.hello => {
                    if (!self.greeted or self.peer_caps != null or self.last_fault != null) return error.Unexpected;
                    const caps = try link.admit(self.wire, got.payload, tx);
                    self.peer_caps = caps;
                    return .{ .ready = caps };
                },
                Kind.response => {
                    if (self.peer_caps == null) return error.NotReady;
                    const response = try codec.decode(Env.Response, got.payload);
                    const waiter = try self.pending.take(response.id);
                    return .{ .response = .{
                        .id = response.id,
                        .waiter = waiter,
                        .result = response.result,
                    } };
                },
                Kind.event => {
                    if (self.peer_caps == null) return error.NotReady;
                    return .{ .event = try codec.decode(Env.Event, got.payload) };
                },
                Kind.fault => {
                    const fault = try codec.decode(envelope.Fault, got.payload);
                    self.last_fault = fault;
                    self.peer_caps = null;
                    return link.faultError(fault);
                },
                else => return error.Unexpected,
            }
        }
    };
}
