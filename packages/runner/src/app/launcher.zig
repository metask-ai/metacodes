const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

/// The executable a launcher written by `launcherBody` runs, or null when
/// `body` is anything else (another script, a binary). Any form
/// `launcherBody` has written reads back: the marker line and the `exec`
/// line are all it looks at.
pub fn launcherTarget(arena: std.mem.Allocator, body: []const u8) !?[]const u8 {
    var target: std.ArrayList(u8) = .empty;
    if (is_windows) {
        if (!std.mem.startsWith(u8, body, "@\"")) return null;
        const end = std.mem.lastIndexOf(u8, body, "\" %*") orelse return null;
        if (end < 2) return null;
        var i: usize = 2;
        while (i < end) : (i += 1) {
            try target.append(arena, body[i]);
            if (body[i] == '%' and i + 1 < end and body[i + 1] == '%') i += 1;
        }
        return target.items;
    }
    if (std.mem.indexOf(u8, body, "\n# metacodes launcher written by `metacodes install`\n") == null) return null;
    const start = (std.mem.indexOf(u8, body, "\nexec '") orelse return null) + "\nexec '".len;
    var i = start;
    while (true) {
        const close = std.mem.indexOfScalarPos(u8, body, i, '\'') orelse return null;
        try target.appendSlice(arena, body[i..close]);
        // `'\''` is a closed quote, an escaped quote, and a reopened one.
        if (std.mem.startsWith(u8, body[close..], "'\\''")) {
            try target.append(arena, '\'');
            i = close + 4;
            continue;
        }
        break;
    }
    return target.items;
}

/// The launcher script for `executable`, quoted so that no character of the
/// path is interpreted by the shell (POSIX) or by cmd's `%` expansion.
///
/// The POSIX script exports its own path (`$0`) as `METACODES_LAUNCHER`
/// first: `exec` hands the executable its own path as argv[0], the same for
/// every install, so this is how a run learns that the user typed
/// `metacodes-dev` and names that command in its messages
/// (app/invocation.zig, #482). Argv[0] itself is left alone, so `ps` still
/// shows the install's path, which `install.sh --uninstall` looks for.
pub fn launcherBody(arena: std.mem.Allocator, executable: []const u8) ![]const u8 {
    var quoted: std.ArrayList(u8) = .empty;
    if (is_windows) {
        for (executable) |c| {
            if (c == '%') try quoted.append(arena, '%');
            try quoted.append(arena, c);
        }
        return std.fmt.allocPrint(arena, "@\"{s}\" %*\r\n", .{quoted.items});
    }
    try quoted.append(arena, '\'');
    for (executable) |c| {
        if (c == '\'') try quoted.appendSlice(arena, "'\\''") else try quoted.append(arena, c);
    }
    try quoted.append(arena, '\'');
    return std.fmt.allocPrint(
        arena,
        "#!/bin/sh\n# metacodes launcher written by `metacodes install`\nexport {s}=\"$0\"\nexec {s} \"$@\"\n",
        .{ @import("metacodes-internal").platform.paths.launcher_env_name, quoted.items },
    );
}
