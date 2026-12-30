# Changelog

All notable changes to `fw-rpc` are documented in this file.

## [Unreleased]

### Fixed
- `Ring.load()` now validates `magic` and emits a full memory barrier before reading `version`, `capacity`, `head`, and `tail`; `Ring.writeHeader()` clears `magic` and fences before zeroing the header; unified barrier fallback uses `@atomicRmw(..., .seq_cst)`.
- `ipc.verifyNonCacheableMpu*()` guards `MPU_RNR` iteration with a `PRIMASK` IRQ-disabled critical section on Cortex-M freestanding targets and rejects privileged-only `AP == 0b00` by default (opt-in via `MpuOptions.allow_privileged_only`).
- `ipc.validateSharedWindowIn()` and `ipc.carvePair()` enforce 32-byte (`Layout.line`) physical alignment on shared-SRAM base and midpoint addresses.
- `ipc.Channel.formatRings()` uses `dataSyncBarrier()` (`dsb sy`) before MMIO FIFO reset; `resetAfterReformat()` permits an early peer `Hello` (`in.head > 0`) without wedging recovery or dropping its fresh doorbell.
- `ipc.Channel` removes the stale `bound` move hazard and rejects overlapping rings in `Channel.init()`.
- `Server.run()` converts handler `.ok` `error.BadTag` encoding failures into `.err = .failed` responses instead of leaking client `Pending` slots.
- Added buffer-aliasing checks in `QueueTransport.init`, `RingTransport.init`, `Channel.init`, `Client.poll`/`callBytes`, `Server.poll`, and `codec.put`.
- Receiving a valid `Kind.fault` frame now clears `peer_caps` and records `lastFault()` (preserving `Fault.version`); `Client.init` and `Server.init`/`initInPlace` reject undersized `rx` buffers (`< Env.max_frame`).
- `RingTransport` shadows locally owned SPSC indices (`out.head`, `in.tail`) to detect in-range peer corruption; `Ring.write`/`copy` return copied byte counts.
- `codec` invokes `isValid()` on union tag enums and rejects unused/misspelled `max_len` entries at comptime.

### Added
- `Server.hasStaged()`, `Server.flush()`, `Server.initInPlace()`, `Server.isReady()`, `Server.lastFault()`.
- `Client.isReady()`, `Client.pendingCount()`, `Client.cancel()`, `Client.lastFault()`.
- `QueueTransport.Used` nested inside `QueueTransport` (replacing unreachable top-level `Used`).
- Non-lazy freestanding ARM/ARM64 probe in `build.zig`, SHA-pinned/SHA-256-verified CI workflow with `ReleaseSafe` tests and `.zig-test-contract.json` enforcement.

### Changed
- Removed dead `ipc.ChannelReg.iset` constant and dropped `tests/` from `build.zig.zon` `.paths`.
- Updated `README.md` with `rpc.ipc` docs, `Env.max_frame` sizing, `response` `[]const u8` wire layout, `Server` staging retry contract, reset barrier/doorbell recipe, Zig `0.17.0` test prerequisite, and 12-repo RA8 Ecosystem table.

## [0.1.2] - 2026-12-20

- Dual-core barrier hardening, `LinkFull`/`NoSpace` post-side-effect response staging, codec/session guards, and adversarial fuzzing.
