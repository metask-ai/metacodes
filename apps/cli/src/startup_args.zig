const std = @import("std");
const builtin = @import("builtin");

pub const std_options: std.Options = .{
    .unexpected_error_tracing = false,
    .signal_stack_size = if (std.debug.default_enable_segfault_handler) (std.Options{}).signal_stack_size else null,
    .allow_stack_tracing = !builtin.strip_debug_info and builtin.mode != .ReleaseSmall,
};

pub fn argsIter(init: std.process.Init) std.process.Args.Iterator {
    if (builtin.os.tag == .windows) {
        return std.process.Args.iterateAllocator(init.minimal.args, init.gpa) catch |err|
            std.debug.panic("args init failed: {s}", .{@errorName(err)});
    }
    return std.process.Args.iterate(init.minimal.args);
}

pub fn helpRequestedFirst(init: std.process.Init) bool {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next();
    const first = args.next() orelse return false;
    return std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h");
}

pub const LeadingStateDir = struct { consumed: u8 = 0, value: ?[]const u8 = null };

pub fn leadingStateDir(init: std.process.Init, allocator: std.mem.Allocator) LeadingStateDir {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next();
    const first = args.next() orelse return .{};
    if (std.mem.startsWith(u8, first, "--state-dir=")) {
        const value = first["--state-dir=".len..];
        if (value.len == 0) stateDirUsage();
        return .{ .consumed = 1, .value = allocator.dupe(u8, value) catch stateDirUsage() };
    }
    if (!std.mem.eql(u8, first, "--state-dir")) return .{};
    const value = args.next() orelse stateDirUsage();
    if (value.len == 0) stateDirUsage();
    return .{ .consumed = 2, .value = allocator.dupe(u8, value) catch stateDirUsage() };
}

fn stateDirUsage() noreturn {
    std.debug.print("error: --state-dir needs a directory (metacodes --state-dir <dir> [command ...])\n", .{});
    std.process.exit(2);
}
