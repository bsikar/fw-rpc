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
}
