const std = @import("std");
const builtin = @import("builtin");

extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) c_uint;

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
    if (env.get("METACODES_TUI_STUB_SESSIONS_ROOT") != null) try line.print(arena, " sessions_root={s}", .{env.get("METACODES_TUI_SESSIONS_ROOT") orelse "-"});
    if (env.get("METACODES_TUI_STUB_SANDBOX") != null) try line.print(arena, " sandbox_unused={s}", .{env.get("METACODES_TUI_SANDBOX_UNUSED") orelse "-"});
    for (args.items) |arg| try line.print(arena, " [{s}]", .{arg});
    try line.append(arena, '\n');
    if (env.get("METACODES_TUI_STUB_LOG")) |log_path| {
        var file = try std.Io.Dir.cwd().createFile(init.io, log_path, .{ .read = true, .truncate = false });
        defer file.close(init.io);
        const end = (try file.stat(init.io)).size;
        try file.writePositionalAll(init.io, line.items, end);
    }
    const code = env.get("METACODES_TUI_STUB_EXIT") orelse return 0;
    return std.fmt.parseInt(u8, code, 10) catch 1;
}
