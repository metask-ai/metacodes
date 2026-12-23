//! The file a built-in file-mutating tool call acts on, derived exactly as the
//! tool derives it. Write and Edit read their path argument through `rawPath`,
//! and AgentCore's per-file Permission grant (`file_target`) keys on `resolve`,
//! so a grant always names the file the tool would write.
//!
//! `rawPath` keeps the tools' own reading: `common.extractJsonArg` reads the
//! top-level member structurally (#494), so a nested object or an escaped key
//! no longer supplies the path. A caller that also parses the JSON still
//! compares the two readings before trusting either (see
//! `agentcore/session_permission.deriveFileTarget`).

const std = @import("std");
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const util_json = @import("metacodes-base").util.json;
const tool_error = @import("../core/tool_error.zig");

pub const Tool = enum {
    write,
    edit,

    pub fn fromName(name: []const u8) ?Tool {
        if (std.mem.eql(u8, name, "Write")) return .write;
        if (std.mem.eql(u8, name, "Edit")) return .edit;
        return null;
    }

    /// The top-level argument a JSON parser must find for the call to be
    /// unambiguous: Write reads `file_path` and falls back to the historical
    /// `path`; Edit reads only `file_path`.
    pub fn pathKey(self: Tool, has_file_path: bool) []const u8 {
        return switch (self) {
            .write => if (has_file_path) "file_path" else "path",
            .edit => "file_path",
        };
    }
};

/// The still JSON-escaped path argument exactly as the tool reads it.
pub fn rawPath(tool: Tool, input: []const u8) ?[]const u8 {
    return switch (tool) {
        .write => common.extractJsonArg(input, "file_path") orelse
            common.extractJsonArg(input, "path"),
        .edit => common.extractJsonArg(input, "file_path"),
    };
}

/// `rawPath` JSON-unescaped, as the tool decodes it before normalizing. Null
/// when the argument is missing or empty, which the tool refuses before
/// touching the filesystem.
pub fn unescapedPath(
    allocator: std.mem.Allocator,
    tool: Tool,
    input: []const u8,
) error{OutOfMemory}!?[]u8 {
    const raw = rawPath(tool, input) orelse return null;
    const unescaped = try util_json.unescapeString(raw, allocator);
    if (unescaped.len == 0) {
        allocator.free(unescaped);
        return null;
    }
    return unescaped;
}

const path_tools = [_][]const u8{ "Read", "Write", "Edit", "NotebookEdit", "Glob", "Grep", "CodeMap", "FindSymbol", "EnterWorktree" };
const path_keys = [_][]const u8{ "file_path", "path", "notebook_path" };

pub fn unsupportedPathRefusal(allocator: std.mem.Allocator, tool_name: []const u8, input: []const u8) error{OutOfMemory}!?[]u8 {
    return unsupportedPathRefusalFor(allocator, tool_name, input, @import("builtin").os.tag == .windows);
}

pub fn unsupportedPathRefusalFor(allocator: std.mem.Allocator, tool_name: []const u8, input: []const u8, windows: bool) error{OutOfMemory}!?[]u8 {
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

pub const Context = struct {
    home: []const u8,
    base_dir: []const u8,
    resolve_relative: bool,
};

/// The normalized path the tool would open, or null whenever the tool itself
/// would refuse the argument (missing, empty, traversal, `~` without a home,
/// embedded NUL, too long).
pub fn resolve(
    allocator: std.mem.Allocator,
    tool: Tool,
    input: []const u8,
    context: Context,
) error{OutOfMemory}!?[]u8 {
    const unescaped = (try unescapedPath(allocator, tool, input)) orelse return null;
    defer allocator.free(unescaped);
    return path_mod.normalizeChecked(allocator, unescaped, .{
        .home = context.home,
        .base_dir = context.base_dir,
        .resolve_relative = context.resolve_relative,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

const testing = std.testing;

test "Write falls back to path and Edit reads only file_path" {
    try testing.expectEqualStrings("/w/a", rawPath(.write, "{\"path\":\"/w/a\",\"content\":\"x\"}").?);
    try testing.expectEqualStrings("/w/b", rawPath(.write, "{\"path\":\"/w/a\",\"file_path\":\"/w/b\"}").?);
    try testing.expect(rawPath(.edit, "{\"path\":\"/w/a\",\"old_string\":\"x\",\"new_string\":\"y\"}") == null);
    try testing.expectEqualStrings("file_path", Tool.write.pathKey(true));
    try testing.expectEqualStrings("path", Tool.write.pathKey(false));
    try testing.expectEqualStrings("file_path", Tool.edit.pathKey(false));
}

test "resolve normalizes like the tools and refuses what they refuse" {
    const context = Context{ .home = "/home/u", .base_dir = "/w", .resolve_relative = true };
    const cases = [_]struct { input: []const u8, expected: ?[]const u8 }{
        .{ .input = "{\"file_path\":\"/w/src/a.txt\",\"content\":\"1\"}", .expected = "/w/src/a.txt" },
        .{ .input = "{\"file_path\":\"src/./a.txt\",\"content\":\"2\"}", .expected = "/w/src/a.txt" },
        .{ .input = "{\"file_path\":\"~/notes.md\",\"content\":\"3\"}", .expected = "/home/u/notes.md" },
        .{ .input = "{\"file_path\":\"\",\"content\":\"4\"}", .expected = null },
        .{ .input = "{\"content\":\"5\"}", .expected = null },
        .{ .input = "{\"file_path\":\"/w/a\\u0000b\",\"content\":\"6\"}", .expected = null },
    };
    for (cases) |case| {
        const got = try resolve(testing.allocator, .write, case.input, context);
        defer if (got) |path| testing.allocator.free(path);
        if (case.expected) |expected| {
            try testing.expectEqualStrings(expected, got orelse return error.TestExpectedEqual);
        } else try testing.expect(got == null);
    }
}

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
        const content = (try unsupportedPathRefusalFor(a, case.tool, case.input, true)) orelse return error.TestExpectedRefusal;
        defer a.free(content);
        try testing.expect(std.mem.indexOf(u8, content, "network share or device path") != null);
        try testing.expect(std.mem.indexOf(u8, content, "mapped") != null);
        try testing.expect(std.mem.indexOf(u8, content, "relative") != null);
        try testing.expect((try unsupportedPathRefusalFor(a, case.tool, case.input, false)) == null);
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
        try testing.expect((try unsupportedPathRefusalFor(a, case.tool, case.input, true)) == null);
    }
}
