# fw_rpc

[![CI](https://img.shields.io/github/actions/workflow/status/bsikar/fw-rpc/ci.yml?branch=main&label=CI)](https://github.com/bsikar/fw-rpc/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Freestanding, zero-heap Zig RPC core shared by [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware), [bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator), and [bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader). Provides binary framing, a comptime struct codec, polled sessions, transport-agnostic links, and RA8 dual-core IPC bindings.

## Usage

```bash
zig fetch --save https://github.com/bsikar/fw-rpc/archive/refs/tags/v0.1.2.tar.gz
```

```zig
// build.zig
exe.root_module.addImport("fw_rpc", b.dependency("fw_rpc", .{}).module("fw_rpc"));
```

Minimal loopback `Client`/`Server` example (size `rx`/`tx` from `Envelope(max_body).max_frame`):

```zig
const rpc = @import("fw_rpc");
const Add = struct { a: u32, b: u32 };
const Sum = struct { sum: u32 };
const Ctx = struct {};
fn handleAdd(_: *Ctx, args: Add) rpc.Outcome(Sum) { return .{ .ok = .{ .sum = args.a +% args.b } }; }

pub fn run() !void {
    const Env = rpc.Envelope(64);
    var wires: [2][256]u8 = undefined;
    var bufs: [3][Env.max_frame]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var ctx: Ctx = .{};
    var client = try rpc.Client(4, 64).init(loop.a(), &bufs[0], 0x1);
    var server = try rpc.Server(Ctx, 64, .{.{ @as(u16, 1), handleAdd }}).init(loop.b(), &bufs[1], &ctx, 0x2);
    try client.greet(&bufs[2]);
    _ = try server.poll(&bufs[2]);
    _ = try client.poll(&bufs[2]);
    _ = try client.call(Add, 1, .{ .a = 20, .b = 22 }, 7, &bufs[2]);
    _ = try server.poll(&bufs[2]);
    const ev = (try client.poll(&bufs[2])) orelse return error.MissingReply;
    _ = try rpc.codec.decode(Sum, ev.response.result.ok); // .sum == 42
}
```

## Overview

- **Framing & codec (`rpc.frame`, `rpc.codec`):** 6-byte LE length/kind frames and zero-copy comptime struct encoding over reliable carriers (no built-in CRC).
- **Sessions (`rpc.Client`, `rpc.Server`):** Polled request/response/event sessions with fixed waiter tables, `Server.initInPlace()`, and staged TX retry (`hasStaged`, `flush`).
- **Transports (`rpc.Loopback`, `rpc.QueueTransport`, `rpc.RingTransport`):** Loopback rings for tests, OS-agnostic message queues, and dual-core shared-memory SPSC rings.
- **RA8 IPC (`rpc.ipc`):** Dual-core shared-SRAM validation, Armv8-M MPU checks, barriers, 4-deep IPC FIFO doorbells, and coordinated ring recovery.

See [docs/PROTOCOL.md](docs/PROTOCOL.md) for the wire layout, envelope/refusal codes, staging contract, and reset recipe.

## Build & Test (Zig 0.17.0)

```bash
zig fmt --check build.zig build.zig.zon src tests
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all && zig build check-freestanding
```

Part of the [RA8 ecosystem](https://github.com/search?q=user%3Absikar+topic%3Ara8&type=repositories).

## License

MIT. See [`LICENSE`](LICENSE).
