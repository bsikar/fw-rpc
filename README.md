# fw_rpc

Freestanding zero-heap RPC core shared by [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware),
[bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator), and
[bsikar/ra8-ereader](https://github.com/bsikar/ra8-ereader): frame header, comptime struct codec,
polled request/response/event sessions, and transport-agnostic links (loopback, message queue,
and dual-core shared-memory rings). Message sets and OS/wire transports live with their owners.

## How to Use

Fetch and pin `v0.1.1` in `build.zig.zon` (`.fingerprint = 0x1b029be59dd8b316`, `.dependencies = .{}`):

```bash
zig fetch --save https://github.com/bsikar/fw-rpc/archive/refs/tags/v0.1.1.tar.gz
```

Wire the module in `build.zig` with empty dependency options so Zig `0.17.0` deduplicates the `fw_rpc` module cleanly:

```zig
const fw_rpc = b.dependency("fw_rpc", .{}).module("fw_rpc");
exe.root_module.addImport("fw_rpc", fw_rpc);
```

Minimal framing/codec and loopback `Client`/`Server` request-response example:

```zig
const std = @import("std");
const rpc = @import("fw_rpc");

const Add = struct { a: u32, b: u32 };
const Sum = struct { sum: u32 };
const Ctx = struct { calls: u32 = 0 };

fn handleAdd(ctx: *Ctx, args: Add) rpc.Outcome(Sum) {
    ctx.calls += 1;
    return .{ .ok = .{ .sum = args.a +% args.b } };
}

const routes = .{.{ @as(u16, 1), handleAdd }};

pub fn main() !void {
    // 1. Direct frame encode / decode
    var wire: [64]u8 = undefined;
    const raw = try rpc.frame.encode(Add, 1, .{ .a = 20, .b = 22 }, &wire);
    const decoded_frame = try rpc.frame.split(raw, 64);
    const decoded_args = try rpc.codec.decode(Add, decoded_frame.payload);

    // 2. Polled Client / Server handshake + RPC call over Loopback
    var wires: [2][256]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var client_rx: [128]u8 = undefined;
    var server_rx: [128]u8 = undefined;
    var tx: [128]u8 = undefined;
    var ctx: Ctx = .{};

    var client = rpc.Client(4, 64).init(loop.a(), &client_rx, 0x1);
    var server = rpc.Server(Ctx, 64, routes).init(loop.b(), &server_rx, &ctx, 0x2);

    try client.greet(&tx);
    _ = try server.poll(&tx);
    _ = try client.poll(&tx);

    _ = try client.call(Add, 1, decoded_args, 7, &tx);
    _ = try server.poll(&tx);
    const ev = (try client.poll(&tx)) orelse return error.MissingReply;
    const reply = try rpc.codec.decode(Sum, ev.response.result.ok);
    std.debug.assert(reply.sum == 42 and ctx.calls == 1);
}
```

## Frame & Comptime Payload Codec

Little-endian 6-byte header (`length: u32` payload bytes, `kind: u16`)
followed by `length` canonical payload bytes (no padding):

- Integers (8/16/32/64-bit LE), explicit-tag enums, length-prefixed slices
  (`u32` len + bytes, bounded by `pub const max_len`), and explicit-tag unions
  (`union(enum(u8))`).
- Decoded slices borrow directly from the input buffer (zero copy).
- Refusals: `NoSpace`, `Oversize` (checked from header length alone),
  `Truncated`, `BadTag`, `Trailing`. Failed encodes leave output untouched.

## Envelope Kinds & Handshake (`rpc.Kind`, `rpc.Code`)

| Kind | Name | Payload |
|-----:|------|---------|
| 1 | `hello` | `magic: u32` (`0x52384152` / `"RA8R"`), `version: u16` (`1`), `caps: u32` |
| 2 | `request` | `id: u32`, `method: u16`, `args: []const u8` |
| 3 | `response` | `id: u32`, `result`: tag `0=ok` bytes or `1=err` `u16` |
| 4 | `event` | `topic: u16`, `payload: []const u8` |
| 5 | `fault` | `code: u16`, `version: u16` |

Pinned refusal codes (`rpc.Code`): `1=unknown_method`, `2=bad_args`,
`3=failed`, `4=version_mismatch`, `5=bad_magic`, `6=not_ready` (handler errors
start at `0x0100`). Clients greet first; mismatched peers emit `fault` and
return `VersionMismatch`/`BadMagic` on both ends.

## Session API & Transports

Polled, non-blocking, zero-callback: `rpc.Client(max_inflight, max_body)`
tracks pending requests in a fixed waiter table (`TableFull`, `UnknownId`),
and `rpc.Server(Context, max_body, handlers)` dispatches comptime handler
tables and emits ordered `event` frames over any 3-function `rpc.Transport`
vtable (`send`, `receive`, `poll`):

- **`rpc.Loopback`:** Dual caller-owned byte rings for host tests.
- **`rpc.QueueTransport`:** Byte stream over fixed-size messages via an
  OS-agnostic `rpc.Queue` vtable (`send`, `receive`, `waiting`, `free`).
- **`rpc.RingTransport`:** Dual-core shared-memory SPSC rings with cache-line
  separated header (`magic=0x42384152` `"RA8B"`, `version=1`) and an injected
  `rpc.Signal` vtable (`barrier`, `notify`).

Sticky transport failures or session `Oversize` require stopping both sides,
flushing queues (`QueueTransport.reset()`) or rewriting both ring headers on
the formatting core before calling `RingTransport.reset()`, re-initializing
`Client`/`Server`, failing in-flight waiters, and re-running the handshake.

## Tests

Host tests cover codec/frame/envelope refusals, hand-authored hex golden
fixtures (`tests/fixtures/`), loopback/queue/ring sessions, IPC channel/mailbox
semantics, and seeded + `--fuzz` decoder/transport property suites:

```bash
zig build test --summary all
```

## Ecosystem

Part of the RA8 Zig stack alongside [bsikar/ra8-target-model](https://github.com/bsikar/ra8-target-model),
[bsikar/zig-mcp](https://github.com/bsikar/zig-mcp), [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware),
[bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator), and
[bsikar/ra8-ereader](https://github.com/bsikar/ra8-ereader).
