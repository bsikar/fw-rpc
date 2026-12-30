//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Hardware and emulator binding for `RingTransport` over a shared-SRAM window
//! and an IPC FIFO doorbell peripheral, with EK-RA8D2 presets under `presets`.
//!
//! Design constraints enforced by this module:
//! 1. `memoryBarrier()` emits a real hardware full memory barrier (`dmb sy` on
//!    Arm/AArch64, `mfence` on x86_64, `fence iorw, iorw` on RISC-V) inside
//!    `asm volatile` with a memory clobber so devirtualized calls never reorder
//!    data copies across `head` / `tail` stores.
//! 2. `verifyNonCacheableMpu()` checks the Armv8-M MPU map under a `PRIMASK`
//!    IRQ-disabled critical section on Cortex-M targets before trusting a
//!    shared-SRAM ring when the M85 D-cache is enabled, ensuring the ring sits
//!    in an enabled, unprivileged+privileged writable (`AP == 0b01`), Normal
//!    Non-cacheable region (`MAIR == 0x44`).
//! 3. `formatRings()` and `resetAfterReformat()` enforce coordinated recovery:
//!    both ring headers must be rewritten by `Ring.writeHeader()` while the
//!    peer is held, followed by `dsb sy` before resetting IPC FIFOs; peers
//!    calling `resetAfterReformat()` tolerate an early peer `Hello` (`in.head > 0`)
//!    without dropping its fresh doorbell.
//!
//! IPC FIFO writes (`notify`) are strictly non-blocking hints: when all four
//! FIFO stages are full, new doorbells coalesce without error or data loss
//! because every payload byte remains in the shared-SRAM ring.

const std = @import("std");
const builtin = @import("builtin");

const ring_mod = @import("ring.zig");
const Ring = ring_mod.Ring;
const Layout = ring_mod.Layout;
const RingTransport = @import("ring_transport.zig").RingTransport;
const Signal = @import("signal.zig").Signal;
const Transport = @import("transport.zig").Transport;

/// Contiguous shared-SRAM window `[base, base + size)`.
pub const Window = struct {
    base: usize,
    size: usize,
};

/// Board-specific IPC peripheral bases and shared-SRAM window bounds.
pub const BoardPreset = struct {
    ipc_base: usize,
    ipc_ns_base: usize,
    shared_sram: Window,
};

/// Named board presets; custom boards pass their own `Window` and `ipc_base`.
pub const presets = struct {
    /// EK-RA8D2 dual-core IPC peripheral and 576 KiB shared SRAM window.
    pub const ek_ra8d2: BoardPreset = .{
        .ipc_base = 0x4002_0000,
        .ipc_ns_base = 0x5002_0000,
        .shared_sram = .{ .base = 0x2210_0000, .size = 0x0009_0000 },
    };
};

/// Default secure IPC peripheral base (`presets.ek_ra8d2.ipc_base`).
pub const base_addr: usize = presets.ek_ra8d2.ipc_base;
/// Default non-secure IPC peripheral base (`presets.ek_ra8d2.ipc_ns_base`).
pub const ns_base_addr: usize = presets.ek_ra8d2.ipc_ns_base;

/// Default shared SRAM window base (`presets.ek_ra8d2.shared_sram.base`).
pub const shared_sram_base: usize = presets.ek_ra8d2.shared_sram.base;
/// Default shared SRAM window byte span (`presets.ek_ra8d2.shared_sram.size`).
pub const shared_sram_size: usize = presets.ek_ra8d2.shared_sram.size;

/// Normal inner/outer non-cacheable Armv8-M MAIR byte (`0x44`).
pub const normal_non_cacheable_attr: u8 = 0x44;

/// Armv8-M MPU MMIO register addresses (Cortex-M85 TRM / Armv8-M ARM).
pub const MpuAddr = struct {
    pub const type_reg: usize = 0xE000_ED90;
    pub const ctrl: usize = 0xE000_ED94;
    pub const rnr: usize = 0xE000_ED98;
    pub const rbar: usize = 0xE000_ED9C;
    pub const rlar: usize = 0xE000_EDA0;
    pub const mair0: usize = 0xE000_EDC0;
    pub const mair1: usize = 0xE000_EDC4;
};

/// IPC FIFO channel register geometry (4 channels, 4-word depth each).
pub const ChannelGeom = struct {
    pub const first_offset: usize = 0x0C0;
    pub const stride: usize = 0x020;
    pub const count: u8 = 4;
    pub const fifo_depth: u32 = 4;
};

/// In-channel register offsets for each IPC FIFO channel window.
pub const ChannelReg = struct {
    pub const sta: usize = 0x00;
    pub const txd: usize = 0x08;
    pub const rxd: usize = 0x0C;
    pub const clr: usize = 0x10;
};

/// Bit masks for IPC channel status (`STA`) and clear (`CLR`) registers.
pub const Bits = struct {
    pub const irq_mask: u32 = 0x0000_00FF;
    pub const sta_rdy: u32 = 0x0001_0000;
    pub const sta_full: u32 = 0x0002_0000;
    pub const sta_rerr: u32 = 0x0100_0000;
    pub const sta_ferr: u32 = 0x0200_0000;
    pub const clr_rst: u32 = 0x0001_0000;
    pub const clr_rclr: u32 = 0x0100_0000;
    pub const clr_fclr: u32 = 0x0200_0000;
    pub const clr_all: u32 = irq_mask | clr_rst | clr_rclr | clr_fclr;
};

/// Local CPU core identifier for dual-core IPC channel pairing.
pub const Core = enum(u1) {
    cpu0 = 0,
    cpu1 = 1,
};

/// Logical bidirectional channel pair (`0` -> ch0/ch2, `1` -> ch1/ch3).
pub const Pair = enum(u1) {
    pair0 = 0,
    pair1 = 1,
};

pub const MpuError = error{
    MpuDisabled,
    NoRegions,
    UnalignedAddress,
    OutsideSharedSram,
    WindowTooSmall,
    CacheableOrUnmapped,
    ReadOnly,
    PrivilegedOnly,
};

/// Policy knobs for `verifyNonCacheableMpuWithOptions`.
pub const MpuOptions = struct {
    /// Reject privileged-only `AP == 0b00` by default so unprivileged thread
    /// mode never hits a `MemManage` fault on shared SRAM. Set `true` only
    /// when every accessor runs in privileged mode.
    allow_privileged_only: bool = false,
};

pub const ResetError = error{
    PeerNotHeld,
    HeadersNotRewritten,
};

/// Abstract 32-bit register bus so hardware MMIO and host mocks share one path.
pub const Bus = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read32: *const fn (ctx: *anyopaque, addr: usize) u32,
        write32: *const fn (ctx: *anyopaque, addr: usize, value: u32) void,
    };

    pub fn read32(self: Bus, addr: usize) u32 {
        return self.vtable.read32(self.ctx, addr);
    }

    pub fn write32(self: Bus, addr: usize, value: u32) void {
        self.vtable.write32(self.ctx, addr, value);
    }
};

var mmio_dummy: u8 = 0;

const mmio_vtable: Bus.VTable = .{
    .read32 = mmioRead32,
    .write32 = mmioWrite32,
};

/// Real volatile MMIO bus for Cortex-M85 and Cortex-M33 firmware targets.
pub const mmio: Bus = .{
    .ctx = @ptrCast(&mmio_dummy),
    .vtable = &mmio_vtable,
};

fn mmioRead32(_: *anyopaque, addr: usize) u32 {
    const ptr: *const volatile u32 = @ptrFromInt(addr);
    return ptr.*;
}

fn mmioWrite32(_: *anyopaque, addr: usize, value: u32) void {
    const ptr: *volatile u32 = @ptrFromInt(addr);
    ptr.* = value;
}

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const b_start = @intFromPtr(b.ptr);
    return a_start < (b_start +| b.len) and b_start < (a_start +| a.len);
}

inline fn enterIrqCritical() u32 {
    if (comptime builtin.os.tag == .freestanding and
        (builtin.cpu.arch == .thumb or builtin.cpu.arch == .thumbeb))
    {
        const primask = asm volatile ("mrs %[ret], primask"
            : [ret] "=r" (-> u32),
        );
        asm volatile ("cpsid i" ::: .{ .memory = true });
        return primask;
    }
    return 0;
}

inline fn exitIrqCritical(saved_primask: u32) void {
    if (comptime builtin.os.tag == .freestanding and
        (builtin.cpu.arch == .thumb or builtin.cpu.arch == .thumbeb))
    {
        asm volatile ("msr primask, %[val]"
            :
            : [val] "r" (saved_primask),
            : .{ .memory = true });
    }
}

/// Compiler + hardware full memory barrier that cannot be reordered across
/// payload copies even if the `Signal` vtable call is devirtualized.
pub inline fn memoryBarrier() void {
    ring_mod.memoryBarrier();
}

/// Full data synchronization barrier (`dsb sy` on Arm/AArch64) so shared-SRAM
/// stores complete before peripheral MMIO writes (such as IPC doorbells) or
/// MPU register selection takes effect.
pub inline fn dataSyncBarrier() void {
    switch (builtin.cpu.arch) {
        .thumb, .thumbeb, .arm, .armeb => asm volatile ("dsb sy" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dsb sy" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("mfence" ::: .{ .memory = true }),
        .riscv32, .riscv64 => asm volatile ("fence iorw, iorw" ::: .{ .memory = true }),
        else => memoryBarrier(),
    }
}

/// Instruction synchronization barrier (`isb` on Arm/AArch64) after system
/// control register updates such as `MPU_RNR`.
pub inline fn instructionBarrier() void {
    switch (builtin.cpu.arch) {
        .thumb, .thumbeb, .arm, .armeb => asm volatile ("isb" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("isb" ::: .{ .memory = true }),
        else => asm volatile ("" ::: .{ .memory = true }),
    }
}

/// Outbound IPC FIFO channel for `(core, pair)` (CPU0 -> ch2/ch3, CPU1 -> ch0/ch1).
pub fn sendChannel(core: Core, pair: Pair) u2 {
    return switch (core) {
        .cpu0 => 2 + @as(u2, @backingInt(pair)),
        .cpu1 => @as(u2, @backingInt(pair)),
    };
}

/// Inbound IPC FIFO channel for `(core, pair)` (CPU0 <- ch0/ch1, CPU1 <- ch2/ch3).
pub fn recvChannel(core: Core, pair: Pair) u2 {
    return switch (core) {
        .cpu0 => @as(u2, @backingInt(pair)),
        .cpu1 => 2 + @as(u2, @backingInt(pair)),
    };
}

/// MMIO address of one channel's register inside the IPC peripheral window.
pub fn channelRegAddr(ipc_base: usize, channel: u2, reg_offset: usize) usize {
    return ipc_base + ChannelGeom.first_offset + (@as(usize, channel) * ChannelGeom.stride) + reg_offset;
}

/// Check that `[addr, addr + len)` is 32-byte (`Layout.line`) aligned and fits
/// inside `window`.
pub fn validateSharedWindowIn(window: Window, addr: usize, len: usize) MpuError!void {
    if (addr == 0) return error.OutsideSharedSram;
    if ((addr & (Layout.line - 1)) != 0) return error.UnalignedAddress;
    if (len < Layout.header_bytes + Layout.min_capacity) return error.WindowTooSmall;
    const end = std.math.add(usize, addr, len) catch return error.OutsideSharedSram;
    const win_end = std.math.add(usize, window.base, window.size) catch return error.OutsideSharedSram;
    if (addr < window.base or end > win_end) return error.OutsideSharedSram;
}

/// Check that `[addr, addr + len)` fits inside the default EK-RA8D2 shared SRAM window.
pub fn validateSharedWindow(addr: usize, len: usize) MpuError!void {
    return validateSharedWindowIn(presets.ek_ra8d2.shared_sram, addr, len);
}

/// Cast a validated address range inside `window` into a 32-byte-aligned slice.
pub fn sharedSliceIn(window: Window, addr: usize, len: usize) MpuError![]align(Layout.line) u8 {
    try validateSharedWindowIn(window, addr, len);
    const ptr: [*]align(Layout.line) u8 = @ptrFromInt(addr);
    return ptr[0..len];
}

/// Cast a validated address range inside the default EK-RA8D2 window into a slice.
pub fn sharedSlice(addr: usize, len: usize) MpuError![]align(Layout.line) u8 {
    return sharedSliceIn(presets.ek_ra8d2.shared_sram, addr, len);
}

/// Split one contiguous shared buffer into two physically 32-byte-line-aligned
/// ring slices (`tx` then `rx`) so producer and consumer cache lines stay disjoint.
pub fn carvePair(mem: []align(4) u8) Ring.InitError!struct { tx: []align(Layout.line) u8, rx: []align(Layout.line) u8 } {
    const base = @intFromPtr(mem.ptr);
    const aligned_base = std.mem.alignForward(usize, base, Layout.line);
    if (aligned_base < base) return error.RingTooSmall;
    const lead = aligned_base - base;
    if (lead >= mem.len) return error.RingTooSmall;

    const avail = mem.len - lead;
    const min_ring = Layout.header_bytes + Layout.min_capacity;
    if (avail < 2 * min_ring) return error.RingTooSmall;
    const mid = std.mem.alignBackward(usize, avail / 2, Layout.line);
    if (mid < min_ring or avail - mid < min_ring) return error.RingTooSmall;
    const max_ring: u64 = @as(u64, Layout.header_bytes) + std.math.maxInt(u32);
    if (@as(u64, mid) > max_ring or @as(u64, avail - mid) > max_ring) return error.RingTooBig;

    const first: [*]align(Layout.line) u8 = @alignCast(mem[lead..].ptr);
    const second: [*]align(Layout.line) u8 = @alignCast(mem[lead + mid ..].ptr);
    return .{
        .tx = first[0..mid],
        .rx = second[0 .. avail - mid],
    };
}

/// Verify via the Armv8-M MPU registers that `[addr, addr + len)` is covered
/// by an enabled, writable, Normal Non-cacheable (`MAIR == 0x44`) MPU region.
/// Device memory (`0x00..0x0F`) is rejected because `Ring` relies on unaligned
/// byte copies across shared Normal memory. On freestanding Cortex-M targets,
/// `MPU_RNR` iteration runs inside a `PRIMASK` IRQ-disabled critical section.
pub fn verifyNonCacheableMpuWithOptions(
    bus: Bus,
    window: Window,
    addr: usize,
    len: usize,
    options: MpuOptions,
) MpuError!void {
    try validateSharedWindowIn(window, addr, len);

    const saved_primask = enterIrqCritical();
    defer exitIrqCritical(saved_primask);

    const dregion = (bus.read32(MpuAddr.type_reg) >> 8) & 0xFF;
    if (dregion == 0) return error.NoRegions;
    if ((bus.read32(MpuAddr.ctrl) & 1) == 0) return error.MpuDisabled;

    const end_incl = addr + len - 1;
    const mair0 = bus.read32(MpuAddr.mair0);
    const mair1 = bus.read32(MpuAddr.mair1);
    const saved_rnr = bus.read32(MpuAddr.rnr);
    defer {
        bus.write32(MpuAddr.rnr, saved_rnr);
        dataSyncBarrier();
        instructionBarrier();
    }

    var matched_rbar: u32 = 0;
    var matched_rlar: u32 = 0;
    var match_count: u32 = 0;

    var idx: u32 = 0;
    while (idx < dregion) : (idx += 1) {
        bus.write32(MpuAddr.rnr, idx);
        dataSyncBarrier();
        instructionBarrier();
        const rbar = bus.read32(MpuAddr.rbar);
        const rlar = bus.read32(MpuAddr.rlar);
        if ((rlar & 1) == 0) continue;

        const r_base: usize = rbar & ~@as(usize, 0x1F);
        const r_limit: usize = (rlar | 0x1F);
        if (r_limit < r_base) continue;

        // Check if this enabled region overlaps [addr, end_incl] at all.
        if (end_incl < r_base or addr > r_limit) continue;
        // Partial overlap or multiple overlapping PMSAv8 regions cause faults/incoherency.
        if (addr < r_base or end_incl > r_limit) return error.CacheableOrUnmapped;
        match_count += 1;
        if (match_count > 1) return error.CacheableOrUnmapped;
        matched_rbar = rbar;
        matched_rlar = rlar;
    }

    if (match_count != 1) return error.CacheableOrUnmapped;

    // Armv8-M RBAR.SH[4:3] (bits 4:3): 0b01 is UNPREDICTABLE/reserved.
    const sh = (matched_rbar >> 3) & 0x3;
    if (sh == 0b01) return error.CacheableOrUnmapped;

    // Armv8-M RBAR.AP[2:1] (bits 2:1): 0b00=RW priv, 0b01=RW all,
    // 0b10=RO priv, 0b11=RO all.
    const ap = (matched_rbar >> 1) & 0x3;
    if (ap >= 2) return error.ReadOnly;
    if (ap == 0 and !options.allow_privileged_only) return error.PrivilegedOnly;

    const attr_idx: u5 = @intCast((matched_rlar >> 1) & 0x7);
    const attr = mairByte(mair0, mair1, attr_idx);
    if (attr != normal_non_cacheable_attr) return error.CacheableOrUnmapped;
}

/// Verify MPU coverage for `[addr, addr + len)` inside `window` with default
/// strict options (requiring `AP == 0b01`, Normal Non-cacheable `MAIR == 0x44`).
pub fn verifyNonCacheableMpuIn(bus: Bus, window: Window, addr: usize, len: usize) MpuError!void {
    return verifyNonCacheableMpuWithOptions(bus, window, addr, len, .{});
}

/// Verify MPU coverage for `[addr, addr + len)` inside the default EK-RA8D2 window.
pub fn verifyNonCacheableMpu(bus: Bus, addr: usize, len: usize) MpuError!void {
    return verifyNonCacheableMpuWithOptions(bus, presets.ek_ra8d2.shared_sram, addr, len, .{});
}

fn mairByte(mair0: u32, mair1: u32, attr_idx: u5) u8 {
    if (attr_idx < 4) {
        const shift: u5 = attr_idx * 8;
        return @truncate(mair0 >> shift);
    }
    const shift: u5 = (attr_idx - 4) * 8;
    return @truncate(mair1 >> shift);
}

/// `Signal` implementation backed by `memoryBarrier()` and one IPC FIFO pair.
pub const IpcSignal = struct {
    bus: Bus,
    ipc_base: usize = base_addr,
    tx_channel: u2,
    rx_channel: u2,
    doorbell_word: u32 = 1,
    doorbells_sent: u32 = 0,
    doorbells_coalesced: u32 = 0,
    barrier_hook: ?*const fn (ctx: ?*anyopaque) void = null,
    hook_ctx: ?*anyopaque = null,

    pub fn init(core: Core, pair: Pair, bus: Bus) IpcSignal {
        return .{
            .bus = bus,
            .tx_channel = sendChannel(core, pair),
            .rx_channel = recvChannel(core, pair),
        };
    }

    pub fn withBase(self: IpcSignal, base: usize) IpcSignal {
        var copy = self;
        copy.ipc_base = base;
        return copy;
    }

    /// Return the `rpc.Signal` interface pointing at `self` (must not move).
    pub fn signal(self: *IpcSignal) Signal {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Non-zero when the receive IPC FIFO currently holds at least one doorbell.
    pub fn hasDoorbell(self: *const IpcSignal) bool {
        const sta = self.bus.read32(channelRegAddr(self.ipc_base, self.rx_channel, ChannelReg.sta));
        return (sta & Bits.sta_rdy) != 0;
    }

    /// Drain all queued doorbell words (bounded to FIFO depth) and clear flags.
    pub fn drainDoorbell(self: *const IpcSignal) u32 {
        const sta_addr = channelRegAddr(self.ipc_base, self.rx_channel, ChannelReg.sta);
        const rxd_addr = channelRegAddr(self.ipc_base, self.rx_channel, ChannelReg.rxd);
        const clr_addr = channelRegAddr(self.ipc_base, self.rx_channel, ChannelReg.clr);
        var drained: u32 = 0;
        while (drained < ChannelGeom.fifo_depth) {
            if ((self.bus.read32(sta_addr) & Bits.sta_rdy) == 0) break;
            _ = self.bus.read32(rxd_addr);
            drained += 1;
        }
        const sta = self.bus.read32(sta_addr);
        const err_clear = (sta & Bits.irq_mask) | (if ((sta & Bits.sta_rerr) != 0) Bits.clr_rclr else 0);
        if (err_clear != 0) self.bus.write32(clr_addr, err_clear);
        return drained;
    }

    /// Reset TX and RX FIFO stages and sticky status latches.
    pub fn resetChannels(self: *const IpcSignal) void {
        self.bus.write32(channelRegAddr(self.ipc_base, self.tx_channel, ChannelReg.clr), Bits.clr_all);
        self.bus.write32(channelRegAddr(self.ipc_base, self.rx_channel, ChannelReg.clr), Bits.clr_all);
    }

    const vtable: Signal.VTable = .{
        .barrier = barrierCb,
        .notify = notifyCb,
    };

    fn from(ctx: *anyopaque) *IpcSignal {
        return @ptrCast(@alignCast(ctx));
    }

    fn barrierCb(ctx: *anyopaque) void {
        memoryBarrier();
        const self = from(ctx);
        if (self.barrier_hook) |hook| hook(self.hook_ctx);
    }

    fn notifyCb(ctx: *anyopaque) void {
        const self = from(ctx);
        // Ensure prior SRAM head publication has drained before ringing the
        // Device MMIO IPC doorbell so the peer cannot wake on stale head.
        dataSyncBarrier();
        const sta_addr = channelRegAddr(self.ipc_base, self.tx_channel, ChannelReg.sta);
        const txd_addr = channelRegAddr(self.ipc_base, self.tx_channel, ChannelReg.txd);
        const clr_addr = channelRegAddr(self.ipc_base, self.tx_channel, ChannelReg.clr);

        const sta = self.bus.read32(sta_addr);
        if ((sta & Bits.sta_ferr) != 0) {
            self.bus.write32(clr_addr, Bits.clr_fclr);
        }
        if ((sta & Bits.sta_full) != 0) {
            self.doorbells_coalesced +%= 1;
            return;
        }
        self.bus.write32(txd_addr, self.doorbell_word);
        self.doorbells_sent +%= 1;
    }
};

/// One bidirectional `RingTransport` endpoint bound to two disjoint rings
/// in shared SRAM and one `IpcSignal` doorbell pair.
pub const Channel = struct {
    pub const InitError = Ring.InitError || error{
        /// `out_mem` and `in_mem` overlap in memory.
        OverlappingRings,
    };

    out_ring: Ring,
    in_ring: Ring,
    ipc: IpcSignal,
    link: RingTransport,

    pub fn init(out_mem: []align(4) u8, in_mem: []align(4) u8, ipc: IpcSignal) InitError!Channel {
        if (slicesOverlap(out_mem, in_mem)) return error.OverlappingRings;
        const out_ring = try Ring.init(out_mem);
        const in_ring = try Ring.init(in_mem);
        const placeholder: Signal = .{
            .ctx = @ptrCast(&mmio_dummy),
            .vtable = &IpcSignal.vtable,
        };
        return .{
            .out_ring = out_ring,
            .in_ring = in_ring,
            .ipc = ipc,
            .link = RingTransport.init(out_ring, in_ring, placeholder),
        };
    }

    /// Refresh the internal `RingTransport` signal binding to `&self.ipc`.
    /// Called automatically by `transport()` and `resetAfterReformat()`, so
    /// moving `Channel` before obtaining a `Transport` never dangles `Signal.ctx`.
    /// Once `transport()` is returned, `self` must remain pinned for the
    /// lifetime of that `Transport`.
    pub fn bind(self: *Channel) void {
        self.link.signal = self.ipc.signal();
    }

    pub fn transport(self: *Channel) Transport {
        self.link.signal = self.ipc.signal();
        return self.link.transport();
    }

    /// Reformat both ring headers while the peer is held, flush with `dsb sy`,
    /// and reset IPC FIFOs.
    pub fn formatRings(self: *const Channel, peer_held: bool) ResetError!void {
        if (!peer_held) return error.PeerNotHeld;
        self.out_ring.writeHeader();
        self.in_ring.writeHeader();
        dataSyncBarrier();
        self.ipc.resetChannels();
    }

    /// Clear `RingTransport` failure state ONLY after both headers were
    /// freshly rewritten (`out.head == 0`, `out.tail == 0`, `in.tail == 0`).
    /// Permits `in.head > 0` so an early peer `Hello` sent after reformat
    /// neither wedges recovery nor loses its doorbell.
    pub fn resetAfterReformat(self: *Channel) ResetError!void {
        const out_idx = self.out_ring.load() catch return error.HeadersNotRewritten;
        const in_idx = self.in_ring.load() catch return error.HeadersNotRewritten;
        if (out_idx.head != 0 or out_idx.tail != 0 or in_idx.tail != 0) {
            return error.HeadersNotRewritten;
        }
        if (in_idx.head == 0) {
            _ = self.ipc.drainDoorbell();
        }
        self.link.signal = self.ipc.signal();
        self.link.reset();
    }
};

test {
    _ = ipc_unit_tests;
}

const ipc_unit_tests = struct {
    const testing = std.testing;
    const ipc = @import("ipc.zig");

    const FakeFifo = struct {
        words: [ipc.ChannelGeom.fifo_depth]u32 = @splat(0),
        rd: usize = 0,
        count: usize = 0,
        rerr: bool = false,
        ferr: bool = false,
        irq: u32 = 0,
        writes: u32 = 0,

        fn sta(self: *const FakeFifo) u32 {
            var val: u32 = self.irq & ipc.Bits.irq_mask;
            if (self.count > 0) val |= ipc.Bits.sta_rdy;
            if (self.count >= ipc.ChannelGeom.fifo_depth) val |= ipc.Bits.sta_full;
            if (self.rerr) val |= ipc.Bits.sta_rerr;
            if (self.ferr) val |= ipc.Bits.sta_ferr;
            return val;
        }

        fn writeTxd(self: *FakeFifo, word: u32) void {
            self.writes += 1;
            if (self.count >= ipc.ChannelGeom.fifo_depth) {
                self.ferr = true;
                return;
            }
            const wr = (self.rd + self.count) % ipc.ChannelGeom.fifo_depth;
            self.words[wr] = word;
            self.count += 1;
        }

        fn readRxd(self: *FakeFifo) u32 {
            if (self.count == 0) {
                self.rerr = true;
                return 0;
            }
            const out = self.words[self.rd];
            self.rd = (self.rd + 1) % ipc.ChannelGeom.fifo_depth;
            self.count -= 1;
            return out;
        }

        fn writeClr(self: *FakeFifo, mask: u32) void {
            if ((mask & ipc.Bits.clr_rst) != 0) {
                self.rd = 0;
                self.count = 0;
            }
            if ((mask & ipc.Bits.clr_rclr) != 0) self.rerr = false;
            if ((mask & ipc.Bits.clr_fclr) != 0) self.ferr = false;
            self.irq &= ~(mask & ipc.Bits.irq_mask);
        }
    };

    const FakeHardware = struct {
        ipc_base: usize = ipc.base_addr,
        channels: [ipc.ChannelGeom.count]FakeFifo = @splat(.{}),
        mpu_type: u32 = 16 << 8,
        mpu_ctrl: u32 = 1 | (1 << 2),
        mpu_rnr: u32 = 0,
        mpu_rbar: [16]u32 = @splat(0),
        mpu_rlar: [16]u32 = @splat(0),
        mpu_mair0: u32 = 0x0004_44FF,
        mpu_mair1: u32 = 0,

        fn initBootMpu(self: *FakeHardware) void {
            // Region 0..3: cacheable/device boot windows.
            // Region 4: shared SRAM2+3 (0x2210_0000..0x2219_FFFF), AP=0b01 RW-all/XN, attrIdx 1 (0x44).
            self.mpu_rbar[4] = 0x2210_0000 | 0x03;
            self.mpu_rlar[4] = (0x2219_FFE0) | 1 | (1 << 1);
        }

        fn bus(self: *FakeHardware) ipc.Bus {
            return .{ .ctx = self, .vtable = &vtable };
        }

        const vtable: ipc.Bus.VTable = .{
            .read32 = read32,
            .write32 = write32,
        };

        fn from(ctx: *anyopaque) *FakeHardware {
            return @ptrCast(@alignCast(ctx));
        }

        fn read32(ctx: *anyopaque, addr: usize) u32 {
            const self = from(ctx);
            if (addr == ipc.MpuAddr.type_reg) return self.mpu_type;
            if (addr == ipc.MpuAddr.ctrl) return self.mpu_ctrl;
            if (addr == ipc.MpuAddr.rnr) return self.mpu_rnr;
            if (addr == ipc.MpuAddr.rbar) return self.mpu_rbar[@min(self.mpu_rnr, self.mpu_rbar.len - 1)];
            if (addr == ipc.MpuAddr.rlar) return self.mpu_rlar[@min(self.mpu_rnr, self.mpu_rlar.len - 1)];
            if (addr == ipc.MpuAddr.mair0) return self.mpu_mair0;
            if (addr == ipc.MpuAddr.mair1) return self.mpu_mair1;

            for (0..ipc.ChannelGeom.count) |ch| {
                const c: u2 = @intCast(ch);
                if (addr == ipc.channelRegAddr(self.ipc_base, c, ipc.ChannelReg.sta)) return self.channels[ch].sta();
                if (addr == ipc.channelRegAddr(self.ipc_base, c, ipc.ChannelReg.rxd)) return self.channels[ch].readRxd();
            }
            return 0;
        }

        fn write32(ctx: *anyopaque, addr: usize, value: u32) void {
            const self = from(ctx);
            if (addr == ipc.MpuAddr.rnr) {
                self.mpu_rnr = value;
                return;
            }
            if (addr == ipc.MpuAddr.rbar) {
                self.mpu_rbar[@min(self.mpu_rnr, self.mpu_rbar.len - 1)] = value;
                return;
            }
            if (addr == ipc.MpuAddr.rlar) {
                self.mpu_rlar[@min(self.mpu_rnr, self.mpu_rlar.len - 1)] = value;
                return;
            }
            for (0..ipc.ChannelGeom.count) |ch| {
                const c: u2 = @intCast(ch);
                if (addr == ipc.channelRegAddr(self.ipc_base, c, ipc.ChannelReg.txd)) {
                    self.channels[ch].writeTxd(value);
                    return;
                }
                if (addr == ipc.channelRegAddr(self.ipc_base, c, ipc.ChannelReg.clr)) {
                    self.channels[ch].writeClr(value);
                    return;
                }
            }
        }
    };

    const BarrierTrace = struct {
        mem: []const u8,
        heads: [16]u32 = undefined,
        tails: [16]u32 = undefined,
        count: usize = 0,

        fn hook(ctx: ?*anyopaque) void {
            const raw = ctx orelse return;
            const self: *BarrierTrace = @ptrCast(@alignCast(raw));
            if (self.count < self.heads.len) {
                self.heads[self.count] = std.mem.readInt(u32, self.mem[Layout.At.head..][0..4], .little);
                self.tails[self.count] = std.mem.readInt(u32, self.mem[Layout.At.tail..][0..4], .little);
            }
            self.count += 1;
        }
    };

    test "core and pair routing matches RA8D2 IPC0/IPC1 channel convention" {
        try testing.expectEqual(@as(u2, 2), ipc.sendChannel(.cpu0, .pair0));
        try testing.expectEqual(@as(u2, 0), ipc.recvChannel(.cpu0, .pair0));
        try testing.expectEqual(@as(u2, 3), ipc.sendChannel(.cpu0, .pair1));
        try testing.expectEqual(@as(u2, 1), ipc.recvChannel(.cpu0, .pair1));

        try testing.expectEqual(@as(u2, 0), ipc.sendChannel(.cpu1, .pair0));
        try testing.expectEqual(@as(u2, 2), ipc.recvChannel(.cpu1, .pair0));
        try testing.expectEqual(@as(u2, 1), ipc.sendChannel(.cpu1, .pair1));
        try testing.expectEqual(@as(u2, 3), ipc.recvChannel(.cpu1, .pair1));

        try testing.expectEqual(@as(usize, 0x4002_00C0), ipc.channelRegAddr(ipc.base_addr, 0, ipc.ChannelReg.sta));
        try testing.expectEqual(@as(usize, 0x4002_0108), ipc.channelRegAddr(ipc.base_addr, 2, ipc.ChannelReg.txd));
    }

    test "barrier orders stores before index updates and notify coalesces when FIFO is full" {
        var hw: FakeHardware = .{};
        var tx_mem: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var rx_mem: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var trace: BarrierTrace = .{ .mem = &tx_mem };

        var sig = ipc.IpcSignal.init(.cpu0, .pair0, hw.bus());
        sig.barrier_hook = BarrierTrace.hook;
        sig.hook_ctx = &trace;

        var ch = try ipc.Channel.init(&tx_mem, &rx_mem, sig);
        ch.bind();
        try ch.formatRings(true);

        for (0..6) |_| try ch.transport().send("ok");
        try testing.expectEqual(@as(u32, 4), sig_sent(&ch));
        try testing.expectEqual(@as(u32, 2), ch.ipc.doorbells_coalesced);
        try testing.expectEqual(@as(u32, 4), hw.channels[2].count);
        try testing.expect(!hw.channels[2].ferr);

        try testing.expectEqual(@as(usize, 12), trace.count);
        try testing.expectEqual(@as(u32, 0), trace.heads[0]);
        try testing.expectEqual(@as(u32, 0), trace.heads[1]);
        try testing.expectEqual(@as(u32, 2), trace.heads[2]);
        try testing.expectEqual(@as(u32, 2), trace.heads[3]);

        const peer_sig = ipc.IpcSignal.init(.cpu1, .pair0, hw.bus());
        var peer_ch = try ipc.Channel.init(&rx_mem, &tx_mem, peer_sig);
        peer_ch.bind();
        try testing.expect(peer_ch.ipc.hasDoorbell());
        try testing.expectEqual(@as(u32, 4), peer_ch.ipc.drainDoorbell());
        try testing.expect(!peer_ch.ipc.hasDoorbell());

        var buf: [16]u8 = undefined;
        const n = try peer_ch.transport().receive(&buf);
        try testing.expectEqual(@as(usize, 12), n);
        try testing.expectEqualStrings("okokokokokok", buf[0..n]);
    }

    fn sig_sent(ch: *const ipc.Channel) u32 {
        return ch.ipc.doorbells_sent;
    }

    test "notify clears pre-existing FERR and drainDoorbell clears RERR and IRQ bits" {
        var hw: FakeHardware = .{};
        hw.channels[3].ferr = true;
        hw.channels[1].rerr = true;
        hw.channels[1].irq = 0x5;

        var sig = ipc.IpcSignal.init(.cpu0, .pair1, hw.bus());
        sig.signal().notify();
        try testing.expect(!hw.channels[3].ferr);
        try testing.expectEqual(@as(u32, 1), sig.doorbells_sent);

        hw.channels[1].writeTxd(99);
        try testing.expectEqual(@as(u32, 1), sig.drainDoorbell());
        try testing.expect(!hw.channels[1].rerr);
        try testing.expectEqual(@as(u32, 0), hw.channels[1].irq);
    }

    test "shared SRAM window bounds and carvePair enforce 32-byte physical cache-line alignment" {
        try ipc.validateSharedWindow(ipc.shared_sram_base, 512);
        try ipc.validateSharedWindow(ipc.shared_sram_base + ipc.shared_sram_size - 512, 512);

        // Non-32-byte alignments (including 4-byte-aligned +4 / +28) are rejected.
        try testing.expectError(error.UnalignedAddress, ipc.validateSharedWindow(ipc.shared_sram_base + 2, 512));
        try testing.expectError(error.UnalignedAddress, ipc.validateSharedWindow(ipc.shared_sram_base + 4, 512));
        try testing.expectError(error.UnalignedAddress, ipc.validateSharedWindow(ipc.shared_sram_base + 28, 512));
        try testing.expectError(error.WindowTooSmall, ipc.validateSharedWindow(ipc.shared_sram_base, 16));
        try testing.expectError(error.OutsideSharedSram, ipc.validateSharedWindow(0x220F_FFE0, 512));
        try testing.expectError(
            error.OutsideSharedSram,
            ipc.validateSharedWindow(ipc.shared_sram_base + ipc.shared_sram_size - 64, 512),
        );
        try testing.expectError(
            error.OutsideSharedSram,
            ipc.validateSharedWindow((std.math.maxInt(usize) - 31), 512),
        );

        var raw: [512]u8 align(Layout.line) = undefined;
        const split = try ipc.carvePair(&raw);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(split.tx.ptr) % Layout.line);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(split.rx.ptr) % Layout.line);
        try testing.expect(@intFromPtr(split.rx.ptr) - @intFromPtr(split.tx.ptr) == 256);
        try testing.expect(@intFromPtr(split.tx.ptr) + split.tx.len == @intFromPtr(split.rx.ptr));

        // Even when given a 4-byte-aligned subslice not starting on a 32-byte line,
        // carvePair aligns both physical tx and rx starts to 32-byte boundaries.
        const unaligned_sub: []align(4) u8 = @alignCast(raw[4..]);
        const split_unaligned = try ipc.carvePair(unaligned_sub);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(split_unaligned.tx.ptr) % Layout.line);
        try testing.expectEqual(@as(usize, 0), @intFromPtr(split_unaligned.rx.ptr) % Layout.line);
        try testing.expectEqual(@intFromPtr(split_unaligned.tx.ptr) + split_unaligned.tx.len, @intFromPtr(split_unaligned.rx.ptr));
    }

    test "verifyNonCacheableMpu accepts MAIR 0x44 AP=0b01 and rejects cacheable, RO, and privileged-only AP=0b00" {
        var hw: FakeHardware = .{};
        hw.initBootMpu();
        try ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096);

        // Privileged-only AP = 0b00 must be rejected by default and accepted only when explicitly opted in.
        hw.mpu_rbar[4] = 0x2210_0000 | (0 << 1) | 1;
        try testing.expectError(error.PrivilegedOnly, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));
        try ipc.verifyNonCacheableMpuWithOptions(
            hw.bus(),
            ipc.presets.ek_ra8d2.shared_sram,
            ipc.shared_sram_base,
            4096,
            .{ .allow_privileged_only = true },
        );

        // Cacheable WB/WA attribute (AttrIdx 0 = 0xFF) must be rejected.
        hw.initBootMpu();
        hw.mpu_rlar[4] = (0x2219_FFE0) | 1 | (0 << 1);
        try testing.expectError(error.CacheableOrUnmapped, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));

        // Read-only permission (AP = 0b10) must be rejected.
        hw.mpu_rbar[4] = 0x2210_0000 | (2 << 1);
        hw.mpu_rlar[4] = (0x2219_FFE0) | 1 | (1 << 1);
        try testing.expectError(error.ReadOnly, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));

        // Disabled MPU must be rejected.
        hw.initBootMpu();
        hw.mpu_ctrl = 0;
        try testing.expectError(error.MpuDisabled, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));

        // Zero regions must be rejected.
        hw.mpu_ctrl = 1;
        hw.mpu_type = 0;
        try testing.expectError(error.NoRegions, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));

        // Overlapping MPU region covering the shared window must be rejected and MPU_RNR restored.
        hw = .{};
        hw.initBootMpu();
        hw.mpu_rnr = 3;
        try ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096);
        try testing.expectEqual(@as(u32, 3), hw.mpu_rnr);

        hw.mpu_rbar[5] = 0x2210_0000 | 0x03;
        hw.mpu_rlar[5] = (0x2210_FFE0) | 1 | (1 << 1);
        try testing.expectError(error.CacheableOrUnmapped, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));
        try testing.expectEqual(@as(u32, 3), hw.mpu_rnr);
    }

    test "verifyNonCacheableMpu handles 16-region Cortex-M85 tables, MAIR1 indices, partial overlaps, AP=3, and inverted regions" {
        var hw: FakeHardware = .{};
        hw.mpu_type = 16 << 8;
        // Put normal non-cacheable 0x44 into MAIR1 AttrIdx 6 (byte 2 of MAIR1).
        hw.mpu_mair0 = 0xFFFF_FFFF;
        hw.mpu_mair1 = 0x0044_0000;
        // Region 0: inverted disabled-like range (r_limit < r_base) must be skipped.
        hw.mpu_rbar[0] = 0x2218_0000 | 0x03;
        hw.mpu_rlar[0] = 0x2210_0000 | 1 | (6 << 1);
        // Region 15 (highest Cortex-M85 slot): valid full coverage with AttrIdx 6 (MAIR1).
        hw.mpu_rbar[15] = 0x2210_0000 | 0x03;
        hw.mpu_rlar[15] = 0x2219_FFE0 | 1 | (6 << 1);
        hw.mpu_rnr = 11;
        try ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096);
        try testing.expectEqual(@as(u32, 11), hw.mpu_rnr);

        // AttrIdx 7 in MAIR1 is 0x00 (Device) -> must fail as CacheableOrUnmapped.
        hw.mpu_rlar[15] = 0x2219_FFE0 | 1 | (7 << 1);
        try testing.expectError(error.CacheableOrUnmapped, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));
        try testing.expectEqual(@as(u32, 11), hw.mpu_rnr);

        // AP = 0b11 (RO all) -> ReadOnly.
        hw.mpu_rbar[15] = 0x2210_0000 | (3 << 1);
        hw.mpu_rlar[15] = 0x2219_FFE0 | 1 | (6 << 1);
        try testing.expectError(error.ReadOnly, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));
        try testing.expectEqual(@as(u32, 11), hw.mpu_rnr);

        // Partial overlap (region starts inside window) -> CacheableOrUnmapped.
        hw.mpu_rbar[15] = 0x2210_0800 | 0x03;
        hw.mpu_rlar[15] = 0x2219_FFE0 | 1 | (6 << 1);
        try testing.expectError(error.CacheableOrUnmapped, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));
        try testing.expectEqual(@as(u32, 11), hw.mpu_rnr);
    }

    test "carvePair rejects buffers too small for two 32-byte-aligned rings" {
        var tiny: [2 * (Layout.header_bytes + Layout.min_capacity) - 1]u8 align(Layout.line) = undefined;
        try testing.expectError(error.RingTooSmall, ipc.carvePair(&tiny));

        // Exactly 2 * min_ring (196 bytes) aligns raw_mid=98 down to 96 < 98 -> RingTooSmall.
        var unaligned_half: [2 * (Layout.header_bytes + Layout.min_capacity)]u8 align(Layout.line) = undefined;
        try testing.expectError(error.RingTooSmall, ipc.carvePair(&unaligned_half));
    }

    test "Channel.init rejects overlapping rings and moving a bound Channel refreshes Signal.ctx safely" {
        var hw: FakeHardware = .{};
        var shared: [Layout.header_bytes + 96]u8 align(Layout.line) = undefined;
        const sig = ipc.IpcSignal.init(.cpu0, .pair0, hw.bus());

        // Identical or partially overlapping slices must be rejected.
        try testing.expectError(error.OverlappingRings, ipc.Channel.init(&shared, &shared, sig));
        const sub_a: []align(4) u8 = shared[0 .. Layout.header_bytes + 32];
        const sub_b: []align(4) u8 = @alignCast(shared[16 .. Layout.header_bytes + 48]);
        try testing.expectError(error.OverlappingRings, ipc.Channel.init(sub_a, sub_b, sig));

        // Moving a Channel after bind() must NOT leave a dangling Signal.ctx.
        var out_mem: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var in_mem: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var ch1 = try ipc.Channel.init(&out_mem, &in_mem, sig);
        ch1.bind();
        try ch1.formatRings(true);

        var ch2 = ch1;
        // Overwrite ch1's counters to prove ch2.transport() targets ch2.ipc, not ch1.ipc.
        ch1.ipc.doorbells_sent = 999;
        try ch2.transport().send("moved");
        try testing.expectEqual(@as(u32, 1), ch2.ipc.doorbells_sent);
        try testing.expectEqual(@as(u32, 999), ch1.ipc.doorbells_sent);
    }

    test "Channel.resetAfterReformat checks out.head, out.tail, in.tail and tolerates early peer Hello" {
        var hw: FakeHardware = .{};
        var a_to_b: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var b_to_a: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var ch_a = try ipc.Channel.init(&a_to_b, &b_to_a, ipc.IpcSignal.init(.cpu0, .pair0, hw.bus()));
        var ch_b = try ipc.Channel.init(&b_to_a, &a_to_b, ipc.IpcSignal.init(.cpu1, .pair0, hw.bus()));

        try testing.expectError(error.PeerNotHeld, ch_a.formatRings(false));
        try ch_a.formatRings(true);
        try ch_a.resetAfterReformat();

        // Non-zero out.head, out.tail, or in.tail must be refused as HeadersNotRewritten.
        ch_a.out_ring.publishHead(1);
        try testing.expectError(error.HeadersNotRewritten, ch_a.resetAfterReformat());
        try ch_a.formatRings(true);

        ch_a.out_ring.publishTail(1);
        try testing.expectError(error.HeadersNotRewritten, ch_a.resetAfterReformat());
        try ch_a.formatRings(true);

        ch_a.in_ring.publishTail(1);
        try testing.expectError(error.HeadersNotRewritten, ch_a.resetAfterReformat());
        try ch_a.formatRings(true);

        // Early peer Hello race: ch_a resets and sends BEFORE ch_b calls resetAfterReformat().
        // ch_b must still succeed, preserve the fresh doorbell, and read the early message intact.
        try ch_a.resetAfterReformat();
        try ch_a.transport().send("early-hello");
        try testing.expect(ch_b.ipc.hasDoorbell());

        try ch_b.resetAfterReformat();
        try testing.expect(ch_b.ipc.hasDoorbell());
        var got: [16]u8 = undefined;
        const n = try ch_b.transport().receive(&got);
        try testing.expectEqualStrings("early-hello", got[0..n]);
    }

    test "Channel.transport auto-binds safely without explicit bind" {
        var hw: FakeHardware = .{};
        var a_to_b: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        var b_to_a: [Layout.header_bytes + 64]u8 align(Layout.line) = undefined;
        const sig_a = ipc.IpcSignal.init(.cpu0, .pair0, hw.bus());
        const sig_b = ipc.IpcSignal.init(.cpu1, .pair0, hw.bus());
        var ch_a = try ipc.Channel.init(&a_to_b, &b_to_a, sig_a);
        var ch_b = try ipc.Channel.init(&b_to_a, &a_to_b, sig_b);
        try ch_a.formatRings(true);

        try ch_a.transport().send("ping");
        try testing.expectEqual(@as(u32, 1), ch_a.ipc.doorbells_sent);

        var rx: [8]u8 = undefined;
        const n = try ch_b.transport().receive(&rx);
        try testing.expectEqualStrings("ping", rx[0..n]);
    }

    test "parameterized window validation, MPU verification, and IpcSignal.withBase traffic work on non-EK-RA8D2 layouts" {
        const custom_win: ipc.Window = .{ .base = 0x3000_0000, .size = 0x1_0000 };
        try ipc.validateSharedWindowIn(custom_win, 0x3000_0000, 512);
        try testing.expectError(error.OutsideSharedSram, ipc.validateSharedWindowIn(custom_win, ipc.shared_sram_base, 512));
        try testing.expectError(error.OutsideSharedSram, ipc.validateSharedWindowIn(.{ .base = std.math.maxInt(usize) - 1023, .size = 2048 }, std.math.maxInt(usize) - 1023, 128));

        var hw: FakeHardware = .{ .ipc_base = ipc.ns_base_addr };
        hw.mpu_rbar[4] = 0x3000_0000 | 0x03;
        hw.mpu_rlar[4] = 0x3000_FFE0 | 1 | (1 << 1);
        try ipc.verifyNonCacheableMpuIn(hw.bus(), custom_win, 0x3000_0000, 4096);
        try testing.expectError(error.OutsideSharedSram, ipc.verifyNonCacheableMpu(hw.bus(), 0x3000_0000, 4096));

        // Exercise real doorbell send/hasDoorbell/drainDoorbell over ns_base_addr.
        var sig_tx = ipc.IpcSignal.init(.cpu0, .pair0, hw.bus()).withBase(ipc.ns_base_addr);
        const sig_rx = ipc.IpcSignal.init(.cpu1, .pair0, hw.bus()).withBase(ipc.ns_base_addr);
        try testing.expectEqual(ipc.ns_base_addr, sig_tx.ipc_base);
        sig_tx.signal().notify();
        try testing.expectEqual(@as(u32, 1), sig_tx.doorbells_sent);
        try testing.expect(sig_rx.hasDoorbell());
        try testing.expectEqual(@as(u32, 1), sig_rx.drainDoorbell());
        try testing.expect(!sig_rx.hasDoorbell());

        ipc.memoryBarrier();
        ipc.dataSyncBarrier();
        ipc.instructionBarrier();
    }

    test "validateSharedWindowIn and sharedSliceIn reject null address 0" {
        const zero_win: ipc.Window = .{ .base = 0, .size = 4096 };
        try testing.expectError(error.OutsideSharedSram, ipc.validateSharedWindowIn(zero_win, 0, 512));
        try testing.expectError(error.OutsideSharedSram, ipc.sharedSliceIn(zero_win, 0, 512));
        try ipc.validateSharedWindowIn(zero_win, 256, 512);
    }

    test "verifyNonCacheableMpu rejects reserved RBAR.SH == 0b01 and accepts valid shareability encodings" {
        var hw: FakeHardware = .{};
        hw.initBootMpu();

        // SH = 0b01 (reserved/UNPREDICTABLE in Armv8-M) -> CacheableOrUnmapped.
        hw.mpu_rbar[4] = 0x2210_0000 | (0b01 << 3) | 0x03;
        try testing.expectError(error.CacheableOrUnmapped, ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096));

        // SH = 0b00 (Non-shareable), 0b10 (Outer Shareable), 0b11 (Inner Shareable) all succeed.
        for ([_]u32{ 0b00, 0b10, 0b11 }) |sh| {
            hw.mpu_rbar[4] = 0x2210_0000 | (sh << 3) | 0x03;
            try ipc.verifyNonCacheableMpu(hw.bus(), ipc.shared_sram_base, 4096);
        }
    }

    test "IpcSignal counters wrap cleanly and drainDoorbell is bounded even if STA.RDY stays stuck" {
        const StuckRdy = struct {
            reads: u32 = 0,
            fn bus(self: *@This()) ipc.Bus {
                return .{ .ctx = self, .vtable = &.{ .read32 = r32, .write32 = w32 } };
            }
            fn r32(ctx: *anyopaque, addr: usize) u32 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (addr == ipc.channelRegAddr(ipc.base_addr, 0, ipc.ChannelReg.rxd)) self.reads += 1;
                return ipc.Bits.sta_rdy;
            }
            fn w32(_: *anyopaque, _: usize, _: u32) void {}
        };
        var stuck: StuckRdy = .{};
        const stuck_sig = ipc.IpcSignal.init(.cpu0, .pair0, stuck.bus());
        try testing.expectEqual(ipc.ChannelGeom.fifo_depth, stuck_sig.drainDoorbell());
        try testing.expectEqual(ipc.ChannelGeom.fifo_depth, stuck.reads);

        var hw: FakeHardware = .{};
        var sig = ipc.IpcSignal.init(.cpu0, .pair0, hw.bus());
        sig.doorbells_sent = std.math.maxInt(u32);
        sig.doorbells_coalesced = std.math.maxInt(u32);
        sig.signal().notify();
        try testing.expectEqual(@as(u32, 0), sig.doorbells_sent);
        for (0..3) |_| sig.signal().notify();
        // FIFO is now full; next notify coalesces and wraps cleanly to 0.
        sig.signal().notify();
        try testing.expectEqual(@as(u32, 0), sig.doorbells_coalesced);
    }

    test "adversarial PRNG: verifyNonCacheableMpu matches reference Armv8-M oracle across 16 regions and restores MPU_RNR" {
        var prng = std.Random.DefaultPrng.init(0xA8D2_4D50_555F_0001);
        const rand = prng.random();
        const win_addr: usize = ipc.shared_sram_base + 0x1000;
        const win_len: usize = 0x2000;
        const win_end: usize = win_addr + win_len - 1;

        var accepted: usize = 0;
        var rejected: usize = 0;

        for (0..500) |_| {
            var hw: FakeHardware = .{};
            const dregion: u32 = rand.intRangeAtMost(u32, 0, 16);
            hw.mpu_type = dregion << 8;
            hw.mpu_ctrl = if (rand.uintLessThan(u8, 10) == 0) 0 else 1;
            const initial_rnr: u32 = rand.uintLessThan(u32, 16);
            hw.mpu_rnr = initial_rnr;

            const attrs = [_]u8{ 0x44, 0xFF, 0x00, 0x04 };
            hw.mpu_mair0 = 0;
            hw.mpu_mair1 = 0;
            for (0..8) |a_idx| {
                const byte: u32 = attrs[rand.uintLessThan(usize, attrs.len)];
                if (a_idx < 4) {
                    hw.mpu_mair0 |= byte << @intCast(a_idx * 8);
                } else {
                    hw.mpu_mair1 |= byte << @intCast((a_idx - 4) * 8);
                }
            }

            const make_valid = rand.uintLessThan(u8, 3) == 0 and dregion > 0 and hw.mpu_ctrl == 1;
            const valid_slot = if (dregion > 0) rand.uintLessThan(u32, dregion) else 0;
            for (0..16) |r| {
                if (make_valid and r == valid_slot) {
                    const sh: u32 = switch (rand.uintLessThan(u8, 3)) {
                        0 => 0b00,
                        1 => 0b10,
                        else => 0b11,
                    };
                    const ap: u32 = 0b01;
                    const a_idx: u32 = rand.uintLessThan(u32, 8);
                    if (a_idx < 4) {
                        const shf: u5 = @intCast(a_idx * 8);
                        hw.mpu_mair0 = (hw.mpu_mair0 & ~(@as(u32, 0xFF) << shf)) | (@as(u32, 0x44) << shf);
                    } else {
                        const shf: u5 = @intCast((a_idx - 4) * 8);
                        hw.mpu_mair1 = (hw.mpu_mair1 & ~(@as(u32, 0xFF) << shf)) | (@as(u32, 0x44) << shf);
                    }
                    hw.mpu_rbar[r] = @as(u32, @intCast(ipc.shared_sram_base)) | (sh << 3) | (ap << 1) | 1;
                    hw.mpu_rlar[r] = @as(u32, @intCast(ipc.shared_sram_base + 0x7FE0)) | (a_idx << 1) | 1;
                } else if (!make_valid) {
                    const en: u32 = rand.uintLessThan(u32, 2);
                    const base_off: u32 = rand.uintLessThan(u32, 16) * 0x800;
                    const lim_off: u32 = rand.uintLessThan(u32, 16) * 0x800;
                    const sh: u32 = rand.uintLessThan(u32, 4);
                    const ap: u32 = rand.uintLessThan(u32, 4);
                    const a_idx: u32 = rand.uintLessThan(u32, 8);
                    hw.mpu_rbar[r] = (@as(u32, @intCast(ipc.shared_sram_base)) + base_off) | (sh << 3) | (ap << 1) | 1;
                    hw.mpu_rlar[r] = (@as(u32, @intCast(ipc.shared_sram_base)) + lim_off) | (a_idx << 1) | en;
                }
            }

            // Independent reference oracle.
            const expected: ipc.MpuError!void = oracle: {
                if (dregion == 0) break :oracle error.NoRegions;
                if ((hw.mpu_ctrl & 1) == 0) break :oracle error.MpuDisabled;
                var matches: u32 = 0;
                var m_rbar: u32 = 0;
                var m_rlar: u32 = 0;
                for (0..dregion) |r| {
                    const rbar = hw.mpu_rbar[r];
                    const rlar = hw.mpu_rlar[r];
                    if ((rlar & 1) == 0) continue;
                    const rb: usize = rbar & ~@as(usize, 0x1F);
                    const rl: usize = rlar | 0x1F;
                    if (rl < rb) continue;
                    if (win_end < rb or win_addr > rl) continue;
                    if (win_addr < rb or win_end > rl) break :oracle error.CacheableOrUnmapped;
                    matches += 1;
                    if (matches > 1) break :oracle error.CacheableOrUnmapped;
                    m_rbar = rbar;
                    m_rlar = rlar;
                }
                if (matches != 1) break :oracle error.CacheableOrUnmapped;
                if (((m_rbar >> 3) & 0x3) == 0b01) break :oracle error.CacheableOrUnmapped;
                const m_ap = (m_rbar >> 1) & 0x3;
                if (m_ap >= 2) break :oracle error.ReadOnly;
                if (m_ap == 0) break :oracle error.PrivilegedOnly;
                const ai: u5 = @intCast((m_rlar >> 1) & 0x7);
                const attr: u8 = if (ai < 4)
                    @truncate(hw.mpu_mair0 >> (ai * 8))
                else
                    @truncate(hw.mpu_mair1 >> ((ai - 4) * 8));
                if (attr != ipc.normal_non_cacheable_attr) break :oracle error.CacheableOrUnmapped;
            };

            const actual = ipc.verifyNonCacheableMpu(hw.bus(), win_addr, win_len);
            try testing.expectEqual(initial_rnr, hw.mpu_rnr);
            if (expected) |_| {
                try actual;
                accepted += 1;
            } else |want_err| {
                try testing.expectError(want_err, actual);
                rejected += 1;
            }
        }
        try testing.expect(accepted > 0 and rejected > 0);
    }
};
