//! SPDX-License-Identifier: MIT
//! Copyright (c) 2026 Brighton Sikarskie
//!
//! Build graph for `fw_rpc`. The library is a pure target-agnostic Zig module
//! with zero dependencies and no C ABI. Consumers import the `fw_rpc` module
//! with empty dependency arguments (`b.dependency("fw_rpc", .{})`).

const std = @import("std");

pub fn build(b: *std.Build) void {
    const module = b.addModule("fw_rpc", .{
        .root_source_file = b.path("src/fw_rpc.zig"),
    });
    if (b.dep_prefix.len != 0) return;

    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const lib_module = b.createModule(.{
        .root_source_file = b.path("src/fw_rpc.zig"),
        .target = target,
        .optimize = optimize,
    });
    const lib = b.addLibrary(.{
        .name = "fw_rpc",
        .linkage = .static,
        .root_module = lib_module,
    });
    lib.link_function_sections = true;
    lib.link_data_sections = true;
    lib.bundle_compiler_rt = lib.root_module.resolved_target.?.result.os.tag != .freestanding;
    b.installArtifact(lib);

    const test_step = b.step("test", "Run Zig fw_rpc tests");

    const unit_module = b.createModule(.{
        .root_source_file = b.path("src/fw_rpc.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = unit_module })).step);

    // One root per concern, so a failure names the layer it belongs to.
    const roots = [_][]const u8{
        "tests/codec.zig",
        "tests/frame.zig",
        "tests/golden.zig",
        "tests/envelope.zig",
        "tests/link.zig",
        "tests/session.zig",
        "tests/queue_transport.zig",
        "tests/queue_session.zig",
        "tests/queue_fuzz.zig",
        "tests/ring_transport.zig",
        "tests/ring_session.zig",
        "tests/ring_fuzz.zig",
        "tests/ipc_mailbox.zig",
        "tests/fuzz.zig",
    };
    for (roots) |root| {
        const test_module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = target,
            .optimize = optimize,
        });
        test_module.addImport("fw_rpc", module);
        const tests = b.addTest(.{ .root_module = test_module });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }

    const freestanding_step = b.step("check-freestanding", "Verify freestanding ARM and ARM64 compilation");
    const probe = b.addWriteFiles().add("freestanding_probe.zig",
        \\const rpc = @import("fw_rpc");
        \\
        \\const Tag = enum(u8) {
        \\    none = 0,
        \\    num = 1,
        \\    bytes = 2,
        \\
        \\    pub fn isValid(self: Tag) bool {
        \\        return self != .none;
        \\    }
        \\};
        \\
        \\const Choice = union(Tag) {
        \\    none: void,
        \\    num: u32,
        \\    bytes: []const u8,
        \\
        \\    pub const max_len = .{ .bytes = 16 };
        \\};
        \\
        \\const Msg = struct {
        \\    id: u32,
        \\    choice: Choice,
        \\};
        \\
        \\const Ctx = struct {
        \\    calls: u32 = 0,
        \\};
        \\
        \\fn handleEcho(ctx: *Ctx, args: Msg) rpc.Outcome(Msg) {
        \\    ctx.calls +%= 1;
        \\    return .{ .ok = args };
        \\}
        \\
        \\const routes = .{.{ @as(u16, 1), handleEcho }};
        \\const Env = rpc.Envelope(64);
        \\const ProbeClient = rpc.Client(2, 64);
        \\const ProbeServer = rpc.Server(Ctx, 64, routes);
        \\
        \\const DummyQueue = struct {
        \\    fn queue(self: *@This()) rpc.Queue {
        \\        return .{
        \\            .ctx = self,
        \\            .vtable = &.{
        \\                .send = send,
        \\                .receive = receive,
        \\                .waiting = waiting,
        \\                .free = free,
        \\            },
        \\            .message_bytes = 16,
        \\        };
        \\    }
        \\    fn send(_: *anyopaque, _: []const u8) rpc.Queue.Error!void {}
        \\    fn receive(_: *anyopaque, _: []u8) rpc.Queue.Error!bool {
        \\        return false;
        \\    }
        \\    fn waiting(_: *anyopaque) usize {
        \\        return 0;
        \\    }
        \\    fn free(_: *anyopaque) usize {
        \\        return 4;
        \\    }
        \\};
        \\
        \\export fn fw_rpc_barriers_and_ipc_probe(addr: usize, len: usize) u32 {
        \\    rpc.ipc.memoryBarrier();
        \\    rpc.ipc.dataSyncBarrier();
        \\    rpc.ipc.instructionBarrier();
        \\
        \\    var out_count: u32 = 0;
        \\    rpc.ipc.verifyNonCacheableMpu(rpc.ipc.mmio, addr, len) catch {
        \\        out_count +%= 1;
        \\    };
        \\    rpc.ipc.verifyNonCacheableMpuWithOptions(
        \\        rpc.ipc.mmio,
        \\        rpc.ipc.presets.ek_ra8d2.shared_sram,
        \\        addr,
        \\        len,
        \\        .{ .allow_privileged_only = true },
        \\    ) catch {
        \\        out_count +%= 2;
        \\    };
        \\    if (rpc.ipc.sharedSlice(addr, len)) |slice| {
        \\        if (rpc.ipc.carvePair(slice)) |pair| {
        \\            const sig = rpc.ipc.IpcSignal.init(.cpu0, .pair0, rpc.ipc.mmio);
        \\            if (rpc.ipc.Channel.init(pair.tx, pair.rx, sig)) |ch_val| {
        \\                var ch = ch_val;
        \\                ch.formatRings(true) catch {};
        \\                ch.resetAfterReformat() catch {};
        \\                const wire = ch.transport();
        \\                wire.send("ab") catch {};
        \\                var rx_buf: [8]u8 = undefined;
        \\                _ = wire.receive(&rx_buf) catch 0;
        \\                out_count +%= @truncate(wire.poll());
        \\                if (ch.ipc.hasDoorbell()) out_count +%= ch.ipc.drainDoorbell();
        \\                ch.ipc.resetChannels();
        \\            } else |_| {}
        \\        } else |_| {}
        \\    } else |_| {}
        \\    return out_count;
        \\}
        \\
        \\export fn fw_rpc_session_and_codec_probe() u32 {
        \\    var wires: [2][128]u8 = undefined;
        \\    var loop = rpc.Loopback.init(&wires[0], &wires[1]);
        \\    var c_rx: [Env.max_frame]u8 = undefined;
        \\    var s_rx: [Env.max_frame]u8 = undefined;
        \\    var tx: [Env.max_frame]u8 = undefined;
        \\    var ctx: Ctx = .{};
        \\
        \\    var client = ProbeClient.init(loop.a(), &c_rx, 1) catch return 1;
        \\    var server: ProbeServer = undefined;
        \\    server.initInPlace(loop.b(), &s_rx, &ctx, 2) catch return 2;
        \\
        \\    client.greet(&tx) catch return 3;
        \\    _ = server.poll(&tx) catch return 4;
        \\    _ = client.poll(&tx) catch return 5;
        \\
        \\    const sample: Msg = .{ .id = 7, .choice = .{ .bytes = "ok" } };
        \\    const req_id = client.call(Msg, 1, sample, 42, &tx) catch return 6;
        \\    _ = server.poll(&tx) catch return 7;
        \\    if (server.hasStaged()) _ = server.flush() catch {};
        \\    server.emit(Msg, 3, sample, &tx) catch {};
        \\    _ = client.poll(&tx) catch {};
        \\    _ = client.cancel(req_id);
        \\    _ = client.callBytes(1, "", 0, &tx) catch 0;
        \\    _ = client.isReady();
        \\    _ = client.pendingCount();
        \\    _ = server.isReady();
        \\
        \\    var q: DummyQueue = .{};
        \\    var q_tx: [16]u8 = undefined;
        \\    var q_rx: [16]u8 = undefined;
        \\    if (rpc.QueueTransport.init(q.queue(), q.queue(), &q_tx, &q_rx)) |qt_val| {
        \\        var qt = qt_val;
        \\        const qw = qt.transport();
        \\        qw.send("hi") catch {};
        \\        var dst: [8]u8 = undefined;
        \\        _ = qw.receive(&dst) catch 0;
        \\        _ = qw.poll();
        \\        qt.reset();
        \\    } else |_| {}
        \\
        \\    var raw: [rpc.frame.maxSize(Msg)]u8 = undefined;
        \\    const framed = rpc.frame.encode(Msg, 1, sample, &raw) catch return 8;
        \\    const split = rpc.frame.split(framed, rpc.codec.maxSize(Msg)) catch return 9;
        \\    const decoded = rpc.codec.decode(Msg, split.payload) catch return 10;
        \\    return ctx.calls +% decoded.id;
        \\}
        \\
    );

    const FreestandingTarget = struct {
        name: []const u8,
        query: std.Target.Query,
    };
    const freestanding_targets = [_]FreestandingTarget{
        .{
            .name = "fw_rpc_freestanding_cortex_m85",
            .query = .{
                .cpu_arch = .thumb,
                .os_tag = .freestanding,
                .abi = .eabihf,
                .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },
            },
        },
        .{
            .name = "fw_rpc_freestanding_cortex_m33",
            .query = .{
                .cpu_arch = .thumb,
                .os_tag = .freestanding,
                .abi = .eabihf,
                .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
            },
        },
        .{
            .name = "fw_rpc_freestanding_aarch64",
            .query = .{
                .cpu_arch = .aarch64,
                .os_tag = .freestanding,
                .abi = .none,
            },
        },
    };
    for (freestanding_targets) |entry| {
        const fs_mod = b.createModule(.{
            .root_source_file = probe,
            .target = b.resolveTargetQuery(entry.query),
            .optimize = .ReleaseSmall,
        });
        fs_mod.addImport("fw_rpc", module);
        const obj = b.addObject(.{
            .name = entry.name,
            .root_module = fs_mod,
        });
        freestanding_step.dependOn(&obj.step);
    }
}
