const std = @import("std");

pub fn build(b: *std.Build) void {
    const hl = b.createModule(.{ .root_source_file = b.dependency("hl", .{}).path("src/lib.zig") });
    const platform = b.addModule("platform", .{ .root_source_file = b.path("src/platform/platform.zig") });
    _ = b.addModule("metacodes-base", .{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{
            .{ .name = "hl", .module = hl },
            .{ .name = "platform", .module = platform },
        },
    });
}
