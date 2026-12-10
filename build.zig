// SPDX-License-Identifier: GPL-2.0-or-later
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Drop debug information (default: all builds but Debug)") orelse (optimize != .debug);

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = strip,
    });
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", @import("build.zig.zon").version);
    mod.addOptions("build_options", opts);

    const exe = b.addExecutable(.{ .name = "dkfreeze", .root_module = mod });
    if (target.result.abi.isMusl()) exe.linkage = .static;
    b.installArtifact(exe);

    const tests = b.step("test", "Run the tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
}
