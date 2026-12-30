# fw_rpc

[![CI](https://img.shields.io/github/actions/workflow/status/bsikar/fw-rpc/ci.yml?branch=main&label=CI)](https://github.com/bsikar/fw-rpc/actions/workflows/ci.yml)
![Zig 0.17.0](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Freestanding zero-heap RPC core shared by [bsikar/ra8-firmware](https://github.com/bsikar/ra8-firmware),
[bsikar/ra8-emulator](https://github.com/bsikar/ra8-emulator), and
[bsikar/ra8-dap-ereader](https://github.com/bsikar/ra8-dap-ereader): frame header, comptime struct codec,
polled request/response/event sessions, transport-agnostic links (loopback, message queue,
and dual-core shared-memory rings), and RA8 dual-core IPC hardware bindings (`rpc.ipc`).
Message sets and OS/wire transports live with their owners.

## How to Use

Fetch and pin `v0.1.2` in `build.zig.zon`:

```bash
zig fetch --save https://github.com/bsikar/fw-rpc/archive/refs/tags/v0.1.2.tar.gz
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
    // Size rx/tx from Env.max_frame (80 B for max_body = 64).
    // Client.init/Server.init reject rx.len < Env.max_frame with BufferTooSmall,
    // and link.Inbox derives max_payload from rx.len - 6.
    const Env = rpc.Envelope(64);
    var wires: [2][256]u8 = undefined;
    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
    var client_rx: [Env.max_frame]u8 = undefined;
    var server_rx: [Env.max_frame]u8 = undefined;
    var tx: [Env.max_frame]u8 = undefined;
    var ctx: Ctx = .{};

    var client = try rpc.Client(4, 64).init(loop.a(), &client_rx, 0x1);
    var server = try rpc.Server(Ctx, 64, routes).init(loop.b(), &server_rx, &ctx, 0x2);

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

- Fixed-width integers (8/16/32/64-bit signed or unsigned LE), fixed-width
  explicit-tag enums (8/16/32/64-bit backing integer, with optional `isValid()`
  validation), length-prefixed slices (`u32` LE len + bytes, bounded by
  `pub const max_len`; unused/misspelled entries in `max_len` are a compile
  error), and explicit-tag unions (any 8/16/32/64-bit enum tag, including
  `isValid()` checks, `void` payloads, and nested tagged unions). Always use an
  explicit backing width (`enum(u8)`, `union(enum(u8))`, etc.) rather than an
  implicit tag enum.
- Decoded slices borrow directly from the input buffer (zero copy).
- Refusals: `NoSpace`, `Oversize` (checked from header length alone),
  `Truncated`, `BadTag`, `Trailing`. Failed encodes leave output untouched.
- **No CRC / reliable-carrier assumption:** Frames carry only `length` and
  `kind` with no built-in checksum or retransmission. `fw_rpc` assumes an
  ordered, reliable, integrity-checked carrier (shared SRAM, RTOS queues,
  TCP/WebSocket, USB bulk); lossy or noisy links (e.g. raw UART/RF) must wrap
  frames in their own link-layer framing and CRC.

## Envelope Kinds & Handshake (`rpc.Kind`, `rpc.Code`)

| Kind | Name | Payload |
|-----:|------|---------|
| 1 | `hello` | `magic: u32` (`0x52384152` / `"RA8R"`), `version: u16` (`1`), `caps: u32` |
| 2 | `request` | `id: u32`, `method: u16`, `args: []const u8` |
| 3 | `response` | `id: u32`, `result`: tag `0=ok` `[]const u8` (`u32` LE length + bytes) or `1=err` `u16` (`rpc.Code`) |
| 4 | `event` | `topic: u16`, `payload: []const u8` |
| 5 | `fault` | `code: u16`, `version: u16` |

Pinned refusal codes (`rpc.Code`): `1=unknown_method`, `2=bad_args`,
`3=failed`, `4=version_mismatch`, `5=bad_magic`, `6=not_ready` (handler errors
start at `0x0100`). Code `0` is reserved and rejected on both encode and decode
(`Code.isValid()`); if a handler returns raw `0` or an `.ok` reply that fails
encoding with `Oversize` or `BadTag`, `Server` coerces it to `.err = .failed`
so the client's `Pending` slot is never leaked. Clients greet first; mismatched
peers emit `fault` (`VersionMismatch`, `BadMagic`, `NotReady`, or `Rejected`
for other codes). Receiving a valid `fault` invalidates session readiness
(`peer_caps = null`) and records the decoded `Fault` (including peer `version`)
in `lastFault()`.

## Session API, Transports & Dual-Core IPC

Polled, non-blocking, zero-callback: `rpc.Client(max_inflight, max_body)`
tracks pending requests in a fixed waiter table (`TableFull`, `UnknownId`,
`isReady()`, `pendingCount()`, `cancel()`, `lastFault()`), and
`rpc.Server(Context, max_body, handlers)` dispatches comptime handler tables
and emits ordered `event` frames over any 3-function `rpc.Transport` vtable
(`send`, `receive`, `poll`):

- **Server staging & stack discipline:** `Server.initInPlace()` initializes a
  `Server` directly in static/caller storage without copying `staged_tx` through
  the stack. If sending a post-side-effect response hits `LinkFull` or
  `NoSpace`, `Server` stages the encoded frame (`hasStaged() == true`) without
  re-running the handler. RX- or doorbell-driven event loops **must** check
  `server.hasStaged()` and call `server.flush()` (or `server.poll(&tx)`) when
  TX space frees up, because `wire.poll()` may be `0` while a staged reply is
  waiting.
- **`rpc.Loopback`:** Dual caller-owned byte rings for host tests.
- **`rpc.QueueTransport`:** Byte stream over fixed-size messages via an
  OS-agnostic `rpc.Queue` vtable (`send`, `receive`, `waiting`, `free`), with
  message prefix constants under `rpc.QueueTransport.Used`.
- **`rpc.RingTransport`:** Dual-core shared-memory SPSC rings with 32-byte
  cache-line-separated header (`Layout.line = 32`, `magic=0x42384152` `"RA8B"`,
  `version=1`), local SPSC index shadowing, and an injected `rpc.Signal` vtable
  (`barrier`, `notify`). Targets with 64-byte cache lines (e.g. AArch64) should
  map shared rings as Normal Non-cacheable or pad externally.
- **`rpc.ipc`:** Bare-metal / emulator dual-core IPC binding (with `presets.ek_ra8d2`):
  32-byte-aligned shared-SRAM validation (`validateSharedWindowIn`,
  `sharedSliceIn`, `carvePair`), Armv8-M MPU non-cacheable verification under a
  `PRIMASK` critical section (`verifyNonCacheableMpu`, `verifyNonCacheableMpuIn`,
  `verifyNonCacheableMpuWithOptions` rejecting `AP == 0b00` by default),
  hardware memory/sync barriers (`memoryBarrier`, `dataSyncBarrier`,
  `instructionBarrier`), non-blocking 4-deep IPC FIFO doorbells (`IpcSignal`),
  and `ipc.Channel` coordinated recovery (`formatRings`, `resetAfterReformat`).

### Recovery & Reset Recipe

Sticky transport failures or session `Oversize` / `Fault` require stopping both
sides before resetting:

1. **Queue links:** Flush both queues (`QueueTransport.reset()`), re-initialize
   `Client`/`Server`, fail in-flight waiters, and re-run the handshake.
2. **Shared-memory rings (`RingTransport` / `rpc.ipc.Channel`):** Hold the peer
   core, rewrite both ring headers via `Ring.writeHeader()` (or
   `Channel.formatRings(true)`), emit a full data synchronization barrier
   (`dsb sy` / `ipc.dataSyncBarrier()`) before resetting IPC FIFO channels so
   shared-SRAM header writes complete ahead of MMIO writes, drain stale
   doorbells (`IpcSignal.drainDoorbell()`), call `RingTransport.reset()` (or
   `Channel.resetAfterReformat()`, which tolerates an early peer `Hello` without
   dropping its fresh doorbell), re-initialize `Client`/`Server`, fail
   in-flight waiters, and re-run the handshake.

## Tests

Requires **Zig `0.17.0`**. Host tests cover codec/frame/envelope refusals,
hand-authored hex golden fixtures (`tests/fixtures/`), loopback/queue/ring
sessions, IPC channel/mailbox semantics, and seeded + `--fuzz`
decoder/transport property suites:

```bash
zig fmt --check build.zig build.zig.zon src tests
zig build test --summary all
zig build test -Doptimize=ReleaseSafe --summary all
zig build check-freestanding
```

## RA8 Ecosystem

| Repository | Description |
| :--- | :--- |
| [`bsikar/ra8-firmware`](https://github.com/bsikar/ra8-firmware) | Pure-Zig bare-metal firmware for Renesas RA MCUs (`EK-RA8D2`, `FPB-RA8E1`, `FPB-RA4T1`, `RA8P1`): register-level HAL, first-party RTOS/USB/TCP-IP/BLE/TLS stacks, EIL & HIL |
| [`bsikar/ra8-emulator`](https://github.com/bsikar/ra8-emulator) | Cortex-M85/M55/M33 emulator & time-travel debugger in Zig (Ethos-U55 NPU, GDB/DAP, WebSocket RPC, MCP) |
| [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware) | Rev 1.1 RA8P1 6" E-Ink e-reader, audiophile DAP & 12 MP camera open-hardware design (23 KiCad sheets, 16-layer PCB, `ngspice` sims, CNC enclosure) |
| [`bsikar/ra8-dap-ereader`](https://github.com/bsikar/ra8-dap-ereader) | Dual-core RA8P1 e-reader & audiophile DAP product firmware, board BSP, first-party `fw_os` apps, and 25-IC `ra8-emulator` virtual twin |
| [`bsikar/ra8-espresso`](https://github.com/bsikar/ra8-espresso) | Dual-core RA8D2 Gaggia Classic E24 espresso controller firmware, pure-Zig physics plant model, and automated `ra8-emulator` fault-injection twin |
| [`bsikar/ra8-ci`](https://github.com/bsikar/ra8-ci) | Self-hosted multi-tier GitHub Actions scale-set plane (Azure, GCP Spot, Proxmox, Hyper-V), shared Zig cache, telemetry dashboard & leased HIL bench |
| [`bsikar/ra8-vscode`](https://github.com/bsikar/ra8-vscode) | Lean VS Code companion extension for `ra8-emulator` (DAP debugger, live GLCDC/e-paper board panel, target UART) |
| [`bsikar/ra8-target-model`](https://github.com/bsikar/ra8-target-model) | Pure-Zig zero-dependency Renesas RA (RA8/RA4) target memory map, bus, device & seam symbol model |
| [`bsikar/fw-rpc`](https://github.com/bsikar/fw-rpc) | Freestanding zero-heap Zig RPC core shared by `ra8-firmware`, `ra8-emulator`, and `ra8-dap-ereader` |
| [`bsikar/zig-mcp`](https://github.com/bsikar/zig-mcp) | Zero-dependency pure-Zig Model Context Protocol (MCP 2025-11-25) server SDK (stdio & Streamable HTTP/SSE) |
| [`bsikar/fw-pdf`](https://github.com/bsikar/fw-pdf) | Standalone freestanding zero-heap Zig PDF 1.7/2.0 & DjVu rendering engine |
| [`bsikar/fw-translate`](https://github.com/bsikar/fw-translate) | Standalone freestanding zero-heap Zig offline manga/comic translation runtime (Cortex-M85 / Ethos-U55) & model/eval tools |

## License

MIT. See [`LICENSE`](LICENSE).
