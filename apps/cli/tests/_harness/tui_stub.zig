const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");

extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) c_uint;

const zig_interface = if (builtin.os.tag == .windows) "metacodes.exe" else "metacodes";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    var args_it = try std.process.Args.iterateAllocator(init.minimal.args, arena);
    defer args_it.deinit();
    _ = args_it.next();
    var args: std.ArrayList([:0]const u8) = .empty;
    while (args_it.next()) |arg| try args.append(arena, try arena.dupeZ(u8, arg));

    const env = init.environ_map;
    var line: std.ArrayList(u8) = .empty;
    try line.print(arena, "invoked={s} tui={s}", .{ env.get("METACODES_INVOKED_COMMAND") orelse "-", env.get("METACODES_TUI") orelse "-" });
    if (builtin.os.tag == .windows and env.get("METACODES_TUI_STUB_CP") != null) try line.print(arena, " cp={d}", .{GetConsoleOutputCP()});
    if (env.get("METACODES_TUI_STUB_NEWLINE") != null) try line.print(arena, " newline={s}", .{env.get("METACODES_TUI_NEWLINE") orelse "-"});
    if (env.get("METACODES_TUI_STUB_RECOVERED") != null) try line.print(arena, " recovered={s}", .{env.get("METACODES_RECOVERED_STATE") orelse "-"});
    for (args.items) |arg| try line.print(arena, " [{s}]", .{arg});
    try line.append(arena, '\n');
    if (env.get("METACODES_TUI_STUB_LOG")) |log_path| {
        var file = try std.Io.Dir.cwd().createFile(init.io, log_path, .{ .read = true, .truncate = false });
        defer file.close(init.io);
        const end = (try file.stat(init.io)).size;
        try file.writePositionalAll(init.io, line.items, end);
    }
    if (env.get("METACODES_TUI_STUB_EXIT")) |code| return std.fmt.parseInt(u8, code, 10) catch 1;

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self = platform.paths.selfExeRealPath(&exe_buf) orelse return error.NoSelfPath;
    const zig = try std.fs.path.joinZ(arena, &.{ std.fs.path.dirname(self) orelse ".", zig_interface });
    const argv = try arena.alloc(?[*:0]const u8, args.items.len + 2);
    argv[0] = zig.ptr;
    for (args.items, argv[1 .. args.items.len + 1]) |arg, *slot| slot.* = arg.ptr;
    argv[args.items.len + 1] = null;
    platform.paths.setEnv("METACODES_TUI", "zig");
    const err = platform.process.execReplacing(argv);
    std.debug.print("tui_stub: cannot start {s}: {s}\n", .{ zig, @errorName(err) });
    return 2;
}
