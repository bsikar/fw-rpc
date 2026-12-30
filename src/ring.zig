//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! One single-producer, single-consumer byte ring in memory two cores share.
//!
//! The producer owns `head` and the consumer owns `tail`; each writes only
//! its own. An index counts bytes from the start of the data and is always
//! less than the capacity. The ring is empty when the two are equal, so one
//! byte is always left unused and a ring holds `capacity - 1` bytes.
//!
//! `Layout.line` is 32 bytes (matching Cortex-M85/M33 D-cache lines); targets
//! with wider cache lines (e.g. 64-byte AArch64) should map shared rings as
//! Normal Non-cacheable or pad externally. `writeHeader()` and `load()` enforce
//! header publication ordering via `memoryBarrier()`, while data-vs-index
//! ordering belongs to `ring_transport.zig`.

const std = @import("std");
const builtin = @import("builtin");

/// Compiler + hardware full memory barrier that cannot be reordered across
/// header or payload memory accesses even when inlined or devirtualized.
pub inline fn memoryBarrier() void {
    switch (builtin.cpu.arch) {
        .thumb, .thumbeb, .arm, .armeb => asm volatile ("dmb sy" ::: .{ .memory = true }),
        .aarch64, .aarch64_be => asm volatile ("dmb sy" ::: .{ .memory = true }),
        .x86_64 => asm volatile ("mfence" ::: .{ .memory = true }),
        .riscv32, .riscv64 => asm volatile ("fence iorw, iorw" ::: .{ .memory = true }),
        else => {
            const Fallback = struct {
                var sink: u32 = 0;
            };
            _ = @atomicRmw(u32, &Fallback.sink, .Xchg, 0, .seq_cst);
            asm volatile ("" ::: .{ .memory = true });
        },
    }
}

/// Where everything is. On the wire between two cores, so pinned.
pub const Layout = struct {
    /// The bytes `RA8B` at the start of every ring.
    pub const magic: u32 = 0x42384152;
    pub const version: u32 = 1;

    /// One cache line (32 bytes, Cortex-M85/M33). `head` and `tail` each get a
    /// line to themselves, so the two cores never write the same one.
    pub const line = 32;

    /// Byte offsets of the header's fields. Each is a little-endian `u32`.
    pub const At = struct {
        pub const magic = 0;
        pub const version = 4;
        pub const capacity = 8;
        pub const head = line;
        pub const tail = 2 * line;
    };

    /// The data starts here, three lines in.
    pub const header_bytes = 3 * line;
    /// The smallest ring that can hold a byte.
    pub const min_capacity = 2;
};

/// A snapshot of the two indices, already checked to be in range.
pub const Indices = struct { head: u32, tail: u32 };

pub const Ring = struct {
    /// Header and data. Caller-owned, shared with the other core.
    mem: []align(4) u8,

    pub const InitError = error{
        /// No room for the header and two bytes of data.
        RingTooSmall,
        /// More data than a `u32` index can address.
        RingTooBig,
    };

    /// Use `mem` as a ring. Nothing is written; see `writeHeader`.
    pub fn init(mem: []align(4) u8) InitError!Ring {
        if (mem.len < Layout.header_bytes + Layout.min_capacity) return error.RingTooSmall;
        if (mem.len - Layout.header_bytes > std.math.maxInt(u32)) return error.RingTooBig;
        return .{ .mem = mem };
    }

    /// Write a fresh header: an empty ring of this memory's capacity. One
    /// core does this, with the other stopped, before either uses the ring.
    pub fn writeHeader(self: Ring) void {
        // Clear magic first and fence so a concurrent reader polling `load()`
        // rejects the ring before remaining header words are zeroed/rewritten.
        self.word(Layout.At.magic).* = 0;
        memoryBarrier();
        var off: usize = @sizeOf(u32);
        while (off < Layout.header_bytes) : (off += @sizeOf(u32)) {
            self.word(off).* = 0;
        }
        self.word(Layout.At.capacity).* = std.mem.nativeToLittle(u32, self.capacity());
        self.word(Layout.At.version).* = std.mem.nativeToLittle(u32, Layout.version);
        memoryBarrier();
        self.word(Layout.At.magic).* = std.mem.nativeToLittle(u32, Layout.magic);
    }

    /// Data bytes in the ring. One of them is never used.
    pub fn capacity(self: Ring) u32 {
        return @intCast(self.mem.len - Layout.header_bytes);
    }

    /// Read the header. `magic` is checked first followed by a full acquire
    /// barrier before reading `version`, `capacity`, `head`, and `tail`.
    /// A wrong magic, version or capacity, or an index past the data, is
    /// `BadMessage`.
    pub fn load(self: Ring) error{BadMessage}!Indices {
        if (self.read(Layout.At.magic) != Layout.magic) return error.BadMessage;
        memoryBarrier();
        if (self.read(Layout.At.version) != Layout.version) return error.BadMessage;
        if (self.read(Layout.At.capacity) != self.capacity()) return error.BadMessage;
        const indices: Indices = .{
            .head = self.read(Layout.At.head),
            .tail = self.read(Layout.At.tail),
        };
        if (indices.head >= self.capacity()) return error.BadMessage;
        if (indices.tail >= self.capacity()) return error.BadMessage;
        return indices;
    }

    /// Bytes written and not yet read. Returns `0` if either index is out of
    /// range (`>= capacity()`).
    pub fn used(self: Ring, indices: Indices) u32 {
        const cap = self.capacity();
        if (indices.head >= cap or indices.tail >= cap) return 0;
        if (indices.head >= indices.tail) return indices.head - indices.tail;
        return cap - indices.tail + indices.head;
    }

    /// Bytes that can be written before the ring is full.
    pub fn free(self: Ring, indices: Indices) u32 {
        return (self.capacity() - 1) -| self.used(indices);
    }

    /// The index `count` bytes after `index`, modulo capacity.
    pub fn advance(self: Ring, index: u32, count: u32) u32 {
        const sum: u64 = @as(u64, index) + count;
        return @intCast(sum % self.capacity());
    }

    /// Copy up to `capacity()` bytes of `bytes` into the data starting at
    /// `index`, wrapping at the end, and return the byte count written.
    pub fn write(self: Ring, index: u32, bytes: []const u8) usize {
        if (bytes.len == 0) return 0;
        const data = self.mem[Layout.header_bytes..];
        const start: usize = @as(usize, index) % data.len;
        const count = @min(bytes.len, data.len);
        const first = @min(count, data.len - start);
        @memcpy(data[start..][0..first], bytes[0..first]);
        @memcpy(data[0 .. count - first], bytes[first..count]);
        return count;
    }

    /// Copy up to `capacity()` bytes of data starting at `index` into `into`,
    /// wrapping at the end, and return the byte count copied.
    pub fn copy(self: Ring, index: u32, into: []u8) usize {
        if (into.len == 0) return 0;
        const data = self.mem[Layout.header_bytes..];
        const start: usize = @as(usize, index) % data.len;
        const count = @min(into.len, data.len);
        const first = @min(count, data.len - start);
        @memcpy(into[0..first], data[start..][0..first]);
        @memcpy(into[first..count], data[0 .. count - first]);
        return count;
    }

    pub fn publishHead(self: Ring, head: u32) void {
        self.word(Layout.At.head).* = std.mem.nativeToLittle(u32, head);
    }

    pub fn publishTail(self: Ring, tail: u32) void {
        self.word(Layout.At.tail).* = std.mem.nativeToLittle(u32, tail);
    }

    fn read(self: Ring, offset: usize) u32 {
        return std.mem.littleToNative(u32, self.word(offset).*);
    }

    /// One header field as a single aligned word: the other core must never
    /// see half of an index, so it is loaded and stored whole.
    fn word(self: Ring, offset: usize) *volatile u32 {
        return @ptrCast(@alignCast(self.mem[offset..][0..@sizeOf(u32)]));
    }
};
