//! L2: permission memory belongs to the Session that answered the prompt.
//!
//! A Host shows the permission prompt through its UiRequester. "Allow always"
//! must then hold for the rest of that Session and nowhere else: not for a
//! second Session of the same Runtime and workspace, and not on disk. Before
//! the fix the library path also appended a whole-tool grant to
//! `<workspace>/.claude/settings.local.json`, a file no AgentSession reads but
//! the next CLI started in that workspace does.
//!
//! Cross-module: agent_session + agent_loop + permission (decision, prompt,
//! session_rules) + Write tool.

const std = @import("std");
const pfs = @import("platform").fs;
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const core = @import("test_core");

/// Answers every permission prompt with "allow always" and counts them.
const AllowAlways = struct {
    prompts: usize = 0,

    fn request(
        raw: *anyopaque,
        _: core.session_id.SessionId,
        _: std.mem.Allocator,
        req: *const core.ui_request.UiRequest,
        out: *core.ui_request.UiResponse,
    ) anyerror!core.ui_request.RequestOutcome {
        const self: *AllowAlways = @ptrCast(@alignCast(raw));
        switch (req.*) {
            .permission => |prompt| {
                try std.testing.expectEqualStrings("Write", prompt.tool);
                self.prompts += 1;
                out.* = .{ .permission = .allow_always };
                return .answered;
            },
            else => return error.UnexpectedUiRequest,
        }
    }

    fn requester(self: *AllowAlways) core.agent_session.UiRequester {
        return .{ .ctx = self, .requestFn = request };
    }
};

/// Forward-slash absolute path of a fresh subdirectory of `tmp` (it is spliced
/// into JSON string literals, where a Windows backslash is an escape).
fn subdir(tmp: *std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    try tmp.dir.createDirPath(std.testing.io, name);
    var sub = try tmp.dir.openDir(std.testing.io, name, .{});
    defer sub.close(std.testing.io);
    const len = try sub.realPath(std.testing.io, buffer);
    for (buffer[0..len]) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return buffer[0..len];
}

fn existsUnder(root: []const u8, relative: []const u8) !bool {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ root, relative });
    return pfs.exists(path.ptr);
}

const ppaths = @import("platform").paths;

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

test "L2 App answers allow_always into the project settings file its loader reads" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project = try subdir(&tmp, "project", &project_buf);
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try subdir(&tmp, "home", &home_buf);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var home_guard = try EnvGuard.set(std.testing.allocator, "HOME", (try allocator.dupeZ(u8, home)).ptr);
    defer home_guard.restore();
    var probe_guard = try EnvGuard.set(std.testing.allocator, "METACODES_NO_PROBE", "1");
    defer probe_guard.restore();

    const argv = [_][*:0]const u8{"metacodes"};
    const config = cli_args.parse(&argv, allocator);
    try std.testing.expect(config.parse_error == null);
    var io_rt = @import("platform").signal.threadedIo(allocator, .{});
    defer io_rt.deinit();
    const app = try App.init(allocator, io_rt.io(), config, "test-key");
    defer app.deinit();

    // The App opted in; point its project at the scratch directory instead of
    // the test process cwd before answering a prompt through the real path.
    try std.testing.expectEqual(core.permission.AlwaysAllowScope.settings_file, app.permission_ctx.always_allow);
    app.permission_ctx.match_ctx.project_root = project;
    var ui = AllowAlways{};
    app.permission_ctx.ui_requester = ui.requester();
    try std.testing.expect(try core.permission.promptUser(&app.permission_ctx, "Write", "{\"file_path\":\"x\"}"));
    try std.testing.expectEqual(@as(usize, 1), ui.prompts);
    try std.testing.expect(app.session_rules.isAllowed("Write"));
    try std.testing.expect(try existsUnder(project, ".claude/settings.local.json"));
}
