const std = @import("std");
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const util_json = @import("metacodes-base").util.json;
const tool_error = @import("../core/tool_error.zig");

const path_tools = [_][]const u8{ "Read", "Write", "Edit", "NotebookEdit", "Glob", "Grep", "CodeMap", "FindSymbol", "EnterWorktree" };
const path_keys = [_][]const u8{ "file_path", "path", "notebook_path" };

pub fn refusal(allocator: std.mem.Allocator, tool_name: []const u8, input: []const u8) !?[]u8 {
    return refusalFor(allocator, tool_name, input, @import("builtin").os.tag == .windows);
}

pub fn refusalFor(allocator: std.mem.Allocator, tool_name: []const u8, input: []const u8, windows: bool) !?[]u8 {
    if (!windows) return null;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refused = try unsupportedPath(arena, tool_name, input, windows) orelse return null;
    return try tool_error.errorToJson(
        "UnsupportedNetworkPath",
        "{s} does not support the network share or device path '{s}' here. Use the drive letter the share is mapped to (for example Z:\\folder\\file) instead; if the file is under the current working directory, use a path relative to it.",
        .{ tool_name, refused },
        allocator,
    );
}

fn unsupportedPath(arena: std.mem.Allocator, tool_name: []const u8, input: []const u8, windows: bool) error{OutOfMemory}!?[]const u8 {
    if (std.mem.eql(u8, tool_name, "ApplyPatch")) return @import("apply_patch.zig").firstUnsupportedPath(arena, input, windows);
    for (path_tools) |name| {
        if (std.mem.eql(u8, tool_name, name)) break;
    } else return null;
    for (path_keys) |key| {
        const raw = common.extractJsonArg(input, key) orelse continue;
        const unescaped = util_json.unescapeString(raw, arena) catch return error.OutOfMemory;
        if (path_mod.toolPathForm(unescaped, windows) == .network_or_device) return unescaped;
    }
    return null;
}

const testing = std.testing;

test "a share or device path in a file tool's arguments is refused on Windows with the next step, and other paths pass" {
    const a = testing.allocator;
    const refused = [_]struct { tool: []const u8, input: []const u8 }{
        .{ .tool = "Write", .input = "{\"file_path\":\"\\\\\\\\server\\\\share\\\\x.txt\",\"content\":\"y\"}" },
        .{ .tool = "Write", .input = "{\"path\":\"//server/share/x.txt\",\"content\":\"y\"}" },
        .{ .tool = "Read", .input = "{\"file_path\":\"\\\\\\\\.\\\\C:\\\\x.txt\"}" },
        .{ .tool = "Edit", .input = "{\"file_path\":\"\\\\\\\\?\\\\UNC\\\\server\\\\share\\\\x.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
        .{ .tool = "Grep", .input = "{\"pattern\":\"x\",\"path\":\"//server/share\"}" },
        .{ .tool = "Glob", .input = "{\"pattern\":\"*.md\",\"path\":\"\\\\\\\\server\\\\share\"}" },
        .{ .tool = "NotebookEdit", .input = "{\"notebook_path\":\"\\\\\\\\server\\\\share\\\\n.ipynb\",\"new_source\":\"x\"}" },
        .{ .tool = "ApplyPatch", .input = "{\"patch\":\"*** Begin Patch\\n*** Add File: \\\\\\\\server\\\\share\\\\z.txt\\n+z\\n*** End Patch\\n\"}" },
    };
    for (refused) |case| {
        errdefer std.debug.print("tool={s} input={s}\n", .{ case.tool, case.input });
        const content = (try refusalFor(a, case.tool, case.input, true)) orelse return error.TestExpectedRefusal;
        defer a.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "network share or device path") != null);
        try testing.expect(std.mem.indexOf(u8, content, "mapped") != null);
        try testing.expect(std.mem.indexOf(u8, content, "relative") != null);
        try testing.expect((try refusalFor(a, case.tool, case.input, false)) == null);
    }
    const passed = [_]struct { tool: []const u8, input: []const u8 }{
        .{ .tool = "Write", .input = "{\"file_path\":\"\\\\\\\\?\\\\C:\\\\work\\\\x.txt\",\"content\":\"y\"}" },
        .{ .tool = "Write", .input = "{\"file_path\":\"C:\\\\work\\\\x.txt\",\"content\":\"y\"}" },
        .{ .tool = "Read", .input = "{\"file_path\":\"src/x.txt\"}" },
        .{ .tool = "Grep", .input = "{\"pattern\":\"x\"}" },
        .{ .tool = "Bash", .input = "{\"command\":\"dir \\\\\\\\server\\\\share\"}" },
        .{ .tool = "mcp__files__read", .input = "{\"path\":\"\\\\\\\\server\\\\share\\\\x\"}" },
        .{ .tool = "ApplyPatch", .input = "{\"patch\":\"*** Begin Patch\\n*** Add File: notes/z.txt\\n+z\\n*** End Patch\\n\"}" },
    };
    for (passed) |case| {
        errdefer std.debug.print("tool={s} input={s}\n", .{ case.tool, case.input });
        try testing.expect((try refusalFor(a, case.tool, case.input, true)) == null);
    }
}
