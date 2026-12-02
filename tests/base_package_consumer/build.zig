const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const base = b.dependency("metacodes_base", .{});
    const mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "metacodes-base", .module = base.module("metacodes-base") },
            .{ .name = "platform", .module = base.module("platform") },
        },
    });
    const exe = b.addExecutable(.{ .name = "base-package-consumer", .root_module = mod });
    const run = b.addRunArtifact(exe);
    _ = run.addOutputDirectoryArg("work");
    b.step("run", "Run the base package consumer").dependOn(&run.step);
}
