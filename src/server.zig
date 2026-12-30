//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! The answering side of a session: a comptime table from method to handler.
//!
//! A handler is `fn (*Context, Args) Outcome(Reply)`, where `Args` and
//! `Reply` are codec messages. The server decodes the arguments, calls the
//! handler and encodes what it returns; the handler never sees bytes.
//!
//! Post-side-effect retry contract: if sending a handler's reply fails with
//! `error.LinkFull` or `error.NoSpace`, the encoded response is staged inside
//! the server (`hasStaged() == true`) without re-executing the handler. Event
//! loops driven by RX/doorbell wakeups MUST check `hasStaged()` and call
//! `flush()` (or `poll()`) whenever TX capacity frees up, because `wire.poll()`
//! may be `0` while a staged reply is waiting.

const std = @import("std");
const codec = @import("codec.zig");
const envelope = @import("envelope.zig");
const frame = @import("frame.zig");
const link = @import("link.zig");
const Transport = @import("transport.zig").Transport;
const Kind = envelope.Kind;

const Error = link.Error;

/// What one `poll` did.
pub const Step = enum { idle, greeted, answered };

/// A server over `routes`, a tuple of `.{ method, handler }` pairs, with
/// bodies of at most `max_body` bytes.
pub fn Server(comptime Context: type, comptime max_body: usize, comptime routes: anytype) type {
    for (routes, 0..) |a, i| {
        const method_a: u16 = a[0];
        for (routes, 0..) |b, j| {
            if (j > i) {
                const method_b: u16 = b[0];
                if (method_a == method_b) @compileError("duplicate route method id");
            }
        }
    }
    return struct {
        const Self = @This();
        pub const Env = envelope.Envelope(max_body);
        pub const InitError = error{
            /// Receive buffer is smaller than `Env.max_frame`.
            BufferTooSmall,
        };
        const max_response_frame = frame.maxSize(Env.Response);

        wire: Transport,
        inbox: link.Inbox,
        context: *Context,
        caps: u32,
        /// The client's capabilities, once its hello has been accepted.
        peer_caps: ?u32 = null,
        /// The decoded `Fault` frame that terminated this session, if any.
        last_fault: ?envelope.Fault = null,
        /// Zero-heap retry slot holding one post-side-effect response frame across
        /// transient `LinkFull`/`NoSpace` failures so replies are neither dropped
        /// nor re-executed.
        staged_tx: [max_response_frame]u8 = undefined,
        staged_len: usize = 0,

        /// Initialize `self` in place without constructing a by-value `Self`
        /// (and its `staged_tx` buffer) on the caller's stack. `rx` must be at
        /// least `Env.max_frame` bytes and outlive the server.
        pub fn initInPlace(
            self: *Self,
            wire: Transport,
            rx: []u8,
            context: *Context,
            caps: u32,
        ) InitError!void {
            if (rx.len < Env.max_frame) return error.BufferTooSmall;
            self.wire = wire;
            self.inbox = .{ .buf = rx };
            self.context = context;
            self.caps = caps;
            self.peer_caps = null;
            self.last_fault = null;
            self.staged_len = 0;
        }

        /// `rx` holds frames as they arrive, must be at least `Env.max_frame`
        /// bytes, and must outlive the server. Prefer `initInPlace` for large
        /// `max_body` on stack-constrained targets.
        pub fn init(wire: Transport, rx: []u8, context: *Context, caps: u32) InitError!Self {
            if (rx.len < Env.max_frame) return error.BufferTooSmall;
            return .{ .wire = wire, .inbox = .{ .buf = rx }, .context = context, .caps = caps };
        }

        /// True once the handshake has completed and no `Fault` has closed it.
        pub fn isReady(self: *const Self) bool {
            return self.peer_caps != null;
        }

        /// The decoded `Fault` frame that closed this session, if any.
        pub fn lastFault(self: *const Self) ?envelope.Fault {
            return self.last_fault;
        }

        /// True when a post-side-effect response is staged waiting for TX space.
        pub fn hasStaged(self: *const Self) bool {
            return self.staged_len != 0;
        }

        /// Flush a staged post-side-effect response without touching `inbox`.
        /// Returns `true` if a staged frame was sent, `false` if none was
        /// staged, or the transport error (keeping the frame staged).
        pub fn flush(self: *Self) Error!bool {
            if (self.staged_len == 0) return false;
            try self.wire.send(self.staged_tx[0..self.staged_len]);
            self.staged_len = 0;
            return true;
        }

        /// Take one frame off the transport and deal with it. `tx` must not
        /// overlap `rx`.
        pub fn poll(self: *Self, tx: []u8) Error!Step {
            if (link.slicesOverlap(self.inbox.buf, tx)) return error.BadMessage;
            if (try self.flush()) return .answered;
            const got = try self.inbox.next(self.wire) orelse return .idle;
            switch (got.kind) {
                Kind.hello => {
                    if (self.peer_caps != null or self.last_fault != null) return error.Unexpected;
                    const caps = try link.admit(self.wire, got.payload, tx);
                    const hello: envelope.Hello = .{ .caps = self.caps };
                    link.post(self.wire, envelope.Hello, Kind.hello, hello, tx) catch |err| {
                        if (err == error.LinkFull or err == error.NoSpace) self.inbox.unread();
                        return err;
                    };
                    self.peer_caps = caps;
                    return .greeted;
                },
                Kind.request => {
                    try self.serve(got.payload, tx);
                    return .answered;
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

        /// Push the message `payload` to the client under `topic`.
        pub fn emit(
            self: *Self,
            comptime T: type,
            topic: u16,
            payload: T,
            tx: []u8,
        ) Error!void {
            if (self.peer_caps == null) return error.NotReady;
            _ = try self.flush();
            try self.wire.send(try Env.frameEvent(topic, T, payload, tx));
        }

        fn serve(self: *Self, payload: []const u8, tx: []u8) Error!void {
            if (self.peer_caps == null) {
                const fault: envelope.Fault = .{ .code = .not_ready };
                link.post(self.wire, envelope.Fault, Kind.fault, fault, tx) catch |send_err| switch (send_err) {
                    error.LinkDown, error.BadMessage => return send_err,
                    else => {},
                };
                return error.NotReady;
            }
            const request = try codec.decode(Env.Request, payload);
            inline for (routes) |route| {
                if (request.method == route[0]) return self.run(route[1], request, tx);
            }
            return self.respondPreSideEffect(request.id, .{ .err = .unknown_method }, tx);
        }

        fn run(self: *Self, comptime handler: anytype, request: Env.Request, tx: []u8) Error!void {
            const signature = @typeInfo(@TypeOf(handler)).@"fn";
            if (signature.param_types.len != 2) @compileError("handler must take (*Context, Args)");
            const Args = signature.param_types[1] orelse @compileError("handler Args type must be concrete");
            const Ret = signature.return_type orelse @compileError("handler return type must be concrete");
            const Reply = @FieldType(Ret, "ok");

            const args = codec.decode(Args, request.args) catch
                return self.respondPreSideEffect(request.id, .{ .err = .bad_args }, tx);
            const reply = switch (handler(self.context, args)) {
                .ok => |reply| reply,
                .err => |code| {
                    const safe_code: envelope.Code = if (code.isValid()) code else .failed;
                    return self.respondPostSideEffect(request.id, .{ .err = safe_code }, tx);
                },
            };
            // A reply that breaks its own bounds or tag validity is the
            // handler's failure, and the caller is told so rather than left
            // waiting on a leaked Pending slot.
            const encoded = Env.frameResponseOk(request.id, Reply, reply, tx) catch |err| switch (err) {
                error.Oversize, error.BadTag => return self.respondPostSideEffect(request.id, .{ .err = .failed }, tx),
                error.NoSpace => {
                    const staged = Env.frameResponseOk(request.id, Reply, reply, &self.staged_tx) catch |stage_err| switch (stage_err) {
                        error.Oversize, error.BadTag => return self.respondPostSideEffect(request.id, .{ .err = .failed }, tx),
                        else => return stage_err,
                    };
                    self.staged_len = staged.len;
                    return error.NoSpace;
                },
                else => return err,
            };
            try self.sendOrStage(encoded);
        }

        fn respondPreSideEffect(self: *Self, id: u32, result: Env.Result, tx: []u8) Error!void {
            const response: Env.Response = .{ .id = id, .result = result };
            link.post(self.wire, Env.Response, Kind.response, response, tx) catch |err| {
                if (err == error.LinkFull or err == error.NoSpace) self.inbox.unread();
                return err;
            };
        }

        fn respondPostSideEffect(self: *Self, id: u32, result: Env.Result, tx: []u8) Error!void {
            const response: Env.Response = .{ .id = id, .result = result };
            const encoded = frame.encode(Env.Response, Kind.response, response, tx) catch |err| switch (err) {
                error.NoSpace => {
                    const staged = try frame.encode(Env.Response, Kind.response, response, &self.staged_tx);
                    self.staged_len = staged.len;
                    return error.NoSpace;
                },
                else => return err,
            };
            try self.sendOrStage(encoded);
        }

        fn sendOrStage(self: *Self, encoded: []const u8) Error!void {
            self.wire.send(encoded) catch |err| {
                if (err == error.LinkFull and encoded.len <= self.staged_tx.len) {
                    @memcpy(self.staged_tx[0..encoded.len], encoded);
                    self.staged_len = encoded.len;
                }
                return err;
            };
        }
    };
}
