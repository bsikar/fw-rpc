# fw_rpc Protocol & Transport Reference

## Frame & Comptime Payload Codec

Little-endian 6-byte header (`length: u32` payload bytes, `kind: u16`) followed by `length` canonical payload bytes with no padding:

- Fixed-width integers (8/16/32/64-bit signed or unsigned LE), fixed-width explicit-tag enums (8/16/32/64-bit backing integer, with optional `isValid()` validation), length-prefixed slices (`u32` LE len + bytes, bounded by `pub const max_len`; unused or misspelled entries in `max_len` are a compile error), and explicit-tag unions (any 8/16/32/64-bit enum tag, including `isValid()` checks, `void` payloads, and nested tagged unions). Always use an explicit backing width (`enum(u8)`, `union(enum(u8))`, etc.) rather than an implicit tag enum.
- Decoded slices borrow directly from the input buffer (zero copy).
- Refusals: `NoSpace`, `Oversize` (checked from header length alone), `Truncated`, `BadTag`, `Trailing`. Failed encodes leave output untouched.
- **No CRC / reliable-carrier assumption:** Frames carry only `length` and `kind` with no built-in checksum or retransmission. `fw_rpc` assumes an ordered, reliable, integrity-checked carrier (shared SRAM, RTOS queues, TCP/WebSocket, USB bulk); lossy or noisy links (e.g. raw UART/RF) must wrap frames in their own link-layer framing and CRC.

## Envelope Kinds & Handshake (`rpc.Kind`, `rpc.Code`)

| Kind | Name | Payload |
|-----:|------|---------|
| 1 | `hello` | `magic: u32` (`0x52384152` / `"RA8R"`), `version: u16` (`1`), `caps: u32` |
| 2 | `request` | `id: u32`, `method: u16`, `args: []const u8` |
| 3 | `response` | `id: u32`, `result`: tag `0=ok` `[]const u8` (`u32` LE length + bytes) or `1=err` `u16` (`rpc.Code`) |
| 4 | `event` | `topic: u16`, `payload: []const u8` |
| 5 | `fault` | `code: u16`, `version: u16` |

Pinned refusal codes (`rpc.Code`): `1=unknown_method`, `2=bad_args`, `3=failed`, `4=version_mismatch`, `5=bad_magic`, `6=not_ready` (handler errors start at `0x0100`). Code `0` is reserved and rejected on both encode and decode (`Code.isValid()`); if a handler returns raw `0` or an `.ok` reply that fails encoding with `Oversize` or `BadTag`, `Server` coerces it to `.err = .failed` so the client's `Pending` slot is never leaked. Clients greet first; mismatched peers emit `fault` (`VersionMismatch`, `BadMagic`, `NotReady`, or `Rejected` for other codes). Receiving a valid `fault` invalidates session readiness (`peer_caps = null`) and records the decoded `Fault` (including peer `version`) in `lastFault()`.

## Session API, Transports & Dual-Core IPC

Polled, non-blocking, zero-callback: `rpc.Client(max_inflight, max_body)` tracks pending requests in a fixed waiter table (`TableFull`, `UnknownId`, `isReady()`, `pendingCount()`, `cancel()`, `lastFault()`), and `rpc.Server(Context, max_body, handlers)` dispatches comptime handler tables and emits ordered `event` frames over any 3-function `rpc.Transport` vtable (`send`, `receive`, `poll`).

Size `rx` and `tx` buffers from `Envelope(max_body).max_frame` (`80` B for `max_body = 64`). `Client.init` and `Server.init` reject `rx.len < Env.max_frame` with `BufferTooSmall`, and `link.Inbox` derives `max_payload` from `rx.len - 6`.

- **Server staging & stack discipline:** `Server.initInPlace()` initializes a `Server` directly in static/caller storage without copying `staged_tx` through the stack. If sending a post-side-effect response hits `LinkFull` or `NoSpace`, `Server` stages the encoded frame (`hasStaged() == true`) without re-running the handler. RX- or doorbell-driven event loops **must** check `server.hasStaged()` and call `server.flush()` (or `server.poll(&tx)`) when TX space frees up, because `wire.poll()` may be `0` while a staged reply is waiting.
- **`rpc.Loopback`:** Dual caller-owned byte rings for host tests.
- **`rpc.QueueTransport`:** Byte stream over fixed-size messages via an OS-agnostic `rpc.Queue` vtable (`send`, `receive`, `waiting`, `free`), with message prefix constants under `rpc.QueueTransport.Used`.
- **`rpc.RingTransport`:** Dual-core shared-memory SPSC rings with 32-byte cache-line-separated header (`Layout.line = 32`, `magic=0x42384152` `"RA8B"`, `version=1`), local SPSC index shadowing, and an injected `rpc.Signal` vtable (`barrier`, `notify`). Targets with 64-byte cache lines (e.g. AArch64) should map shared rings as Normal Non-cacheable or pad externally.
- **`rpc.ipc`:** Bare-metal / emulator dual-core IPC binding (with `presets.ek_ra8d2`): 32-byte-aligned shared-SRAM validation (`validateSharedWindowIn`, `sharedSliceIn`, `carvePair`), Armv8-M MPU non-cacheable verification under a `PRIMASK` critical section (`verifyNonCacheableMpu`, `verifyNonCacheableMpuIn`, `verifyNonCacheableMpuWithOptions` rejecting `AP == 0b00` by default), hardware memory/sync barriers (`memoryBarrier`, `dataSyncBarrier`, `instructionBarrier`), non-blocking 4-deep IPC FIFO doorbells (`IpcSignal`), and `ipc.Channel` coordinated recovery (`formatRings`, `resetAfterReformat`).

## Recovery & Reset Recipe

Sticky transport failures or session `Oversize` / `Fault` require stopping both sides before resetting:

1. **Queue links:** Flush both queues (`QueueTransport.reset()`), re-initialize `Client`/`Server`, fail in-flight waiters, and re-run the handshake.
2. **Shared-memory rings (`RingTransport` / `rpc.ipc.Channel`):** Hold the peer core, rewrite both ring headers via `Ring.writeHeader()` (or `Channel.formatRings(true)`), emit a full data synchronization barrier (`dsb sy` / `ipc.dataSyncBarrier()`) before resetting IPC FIFO channels so shared-SRAM header writes complete ahead of MMIO writes, drain stale doorbells (`IpcSignal.drainDoorbell()`), call `RingTransport.reset()` (or `Channel.resetAfterReformat()`, which tolerates an early peer `Hello` without dropping its fresh doorbell), re-initialize `Client`/`Server`, fail in-flight waiters, and re-run the handshake.
