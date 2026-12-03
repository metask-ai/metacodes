const std = @import("std");
const pfs = @import("platform").fs;
const core = @import("test_core");

const permission = core.permission;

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
};

fn subdir(tmp: *std.testing.TmpDir, name: []const u8, buffer: []u8) ![]const u8 {
    try tmp.dir.createDirPath(std.testing.io, name);
    var sub = try tmp.dir.openDir(std.testing.io, name, .{});
    defer sub.close(std.testing.io);
    const len = try sub.realPath(std.testing.io, buffer);
    return buffer[0..len];
}

fn writeArgs(a: std.mem.Allocator, project: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const path = try std.fmt.allocPrint(a, "{s}/out.txt", .{project});
    defer a.free(path);
    try out.writer.writeAll("{\"file_path\":");
    try std.json.Stringify.value(path, .{}, &out.writer);
    try out.writer.writeAll(",\"content\":\"x\"}");
    return out.toOwnedSlice();
}

fn decisionAtStart(project: []const u8, home: []const u8) !permission.PermissionResult {
    const a = std.testing.allocator;
    var merged = try core.permission_loader.load(a, .{ .project_root = project, .home = home });
    defer merged.deinit();
    var ctx = permission.createContext(.default, a);
    ctx.settings = &merged;
    ctx.match_ctx = .{ .cwd = project, .project_root = project, .home = home, .alloc = a };
    const args = try writeArgs(a, project);
    defer a.free(args);
    return permission.checkPermission(&ctx, "Write", args);
}

test "L2 allow always in a project is written where the next start reads it, and that start runs the tool unasked" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var project_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project = try subdir(&tmp, "project", &project_buf);
    var home_buf: [std.fs.max_path_bytes]u8 = undefined;
    const home = try subdir(&tmp, "home", &home_buf);

    try std.testing.expectEqual(permission.PermissionResult.ask, try decisionAtStart(project, home));

    var ui = AllowAlways{};
    var ctx = permission.createContext(.default, std.testing.allocator);
    ctx.always_allow = .settings_file;
    ctx.no_interactive_prompt = true;
    ctx.ui_requester = .{ .ctx = &ui, .requestFn = AllowAlways.request };
    ctx.match_ctx = .{ .cwd = project, .project_root = project, .home = home };
    const args = try writeArgs(std.testing.allocator, project);
    defer std.testing.allocator.free(args);
    try std.testing.expect(try permission.promptUser(&ctx, "Write", args));
    try std.testing.expectEqual(@as(usize, 1), ui.prompts);

    var local_buf: [std.fs.max_path_bytes]u8 = undefined;
    const local = try std.fmt.bufPrintZ(&local_buf, "{s}/.claude/settings.local.json", .{project});
    try std.testing.expect(pfs.exists(local.ptr));
    var user_buf: [std.fs.max_path_bytes]u8 = undefined;
    const user = try std.fmt.bufPrintZ(&user_buf, "{s}/.claude/settings.json", .{home});
    try std.testing.expect(!pfs.exists(user.ptr));

    try std.testing.expectEqual(permission.PermissionResult.allow, try decisionAtStart(project, home));

    var other_buf: [std.fs.max_path_bytes]u8 = undefined;
    const other = try subdir(&tmp, "other-project", &other_buf);
    try std.testing.expectEqual(permission.PermissionResult.ask, try decisionAtStart(other, home));
}
