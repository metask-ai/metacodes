const std = @import("std");

pub const Mechanism = enum { filesystem_helper, wrapped_command, wrapped_shell };

pub const Route = union(enum) {
    confined: []const Mechanism,
    partly: struct { confined: []const Mechanism, beside: []const u8 },
    refused: anyerror,
    nested: []const u8,
    session_state: []const u8,
    host_service: []const u8,
};

pub const Entry = struct { tool: []const u8, route: Route };

pub const tools = [_]Entry{
    .{ .tool = "Read", .route = .{ .confined = &.{.filesystem_helper} } },
    .{ .tool = "Write", .route = .{ .confined = &.{.filesystem_helper} } },
    .{ .tool = "Edit", .route = .{ .confined = &.{.filesystem_helper} } },
    .{ .tool = "NotebookEdit", .route = .{ .confined = &.{.filesystem_helper} } },
    .{ .tool = "ApplyPatch", .route = .{ .confined = &.{.filesystem_helper} } },
    .{ .tool = "Glob", .route = .{ .confined = &.{.wrapped_command} } },
    .{ .tool = "Grep", .route = .{ .confined = &.{.wrapped_command} } },
    .{ .tool = "Bash", .route = .{ .confined = &.{.wrapped_shell} } },
    .{ .tool = "Monitor", .route = .{ .confined = &.{.wrapped_shell} } },
    .{ .tool = "EnterWorktree", .route = .{ .partly = .{ .confined = &.{.wrapped_command}, .beside = "path= enters a directory that exists" } } },
    .{ .tool = "ExitWorktree", .route = .{ .confined = &.{.wrapped_command} } },
    .{ .tool = "CodeMap", .route = .{ .refused = error.SandboxSymbolsUnavailable } },
    .{ .tool = "FindSymbol", .route = .{ .refused = error.SandboxSymbolsUnavailable } },

    .{ .tool = "Task", .route = .{ .nested = "a child loop whose environment carries the parent's sandbox" } },
    .{ .tool = "Agent", .route = .{ .nested = "a child loop whose environment carries the parent's sandbox" } },
    .{ .tool = "TaskBatch", .route = .{ .nested = "child loops whose environment carries the parent's sandbox" } },
    .{ .tool = "ExecuteCode", .route = .{ .nested = "an in-process VM without file or process APIs; its tool calls are dispatched again" } },
    .{ .tool = "CallTool", .route = .{ .nested = "dispatches the deferred tool it names" } },

    .{ .tool = "BashOutput", .route = .{ .session_state = "reads the output files of a session's job through the descriptor of their directory: the name the host chose, no links, regular files only" } },
    .{ .tool = "KillShell", .route = .{ .session_state = "stops a job the session started" } },
    .{ .tool = "ReadArtifact", .route = .{ .session_state = "reads a stored tool result by its digest, never by a path" } },
    .{ .tool = "TaskOutput", .route = .{ .session_state = "reads a child agent's record" } },
    .{ .tool = "TaskStop", .route = .{ .session_state = "stops a child agent or updates a task" } },
    .{ .tool = "TaskCreate", .route = .{ .session_state = "the session's task list" } },
    .{ .tool = "TaskGet", .route = .{ .session_state = "the session's task list" } },
    .{ .tool = "TaskList", .route = .{ .session_state = "the session's task list" } },
    .{ .tool = "TaskUpdate", .route = .{ .session_state = "the session's task list" } },
    .{ .tool = "CronCreate", .route = .{ .session_state = "the session's schedule" } },
    .{ .tool = "CronDelete", .route = .{ .session_state = "the session's schedule" } },
    .{ .tool = "CronList", .route = .{ .session_state = "the session's schedule" } },
    .{ .tool = "ScheduleWakeup", .route = .{ .session_state = "the session's schedule" } },
    .{ .tool = "ToolSearch", .route = .{ .session_state = "the session's tool list" } },
    .{ .tool = "AskUserQuestion", .route = .{ .session_state = "a question to the user" } },
    .{ .tool = "TeamCreate", .route = .{ .session_state = "the team's files in the state directory" } },
    .{ .tool = "TeamDelete", .route = .{ .session_state = "the team's files in the state directory" } },
    .{ .tool = "SendMessage", .route = .{ .session_state = "the team's files in the state directory" } },
    .{ .tool = "SpawnTeammate", .route = .{ .session_state = "a request the host answers with a session of its own" } },

    .{ .tool = "KgRemember", .route = .{ .host_service = "the bundled TinyKG program on the store in the state directory" } },
    .{ .tool = "KgRecall", .route = .{ .host_service = "the bundled TinyKG program on the store in the state directory" } },
    .{ .tool = "KgContext", .route = .{ .host_service = "the bundled TinyKG program on the store in the state directory" } },
    .{ .tool = "FormalAuditTask", .route = .{ .host_service = "the bundled rule kernel on records from the store" } },
    .{ .tool = "ListMcpResourcesTool", .route = .{ .host_service = "an MCP server the user configured" } },
    .{ .tool = "ReadMcpResourceTool", .route = .{ .host_service = "an MCP server the user configured" } },
    .{ .tool = "PushNotification", .route = .{ .host_service = "the desktop notification program with a fixed command line" } },
    .{ .tool = "WebFetch", .route = .{ .host_service = "curl with a fixed command line, for http and https addresses only" } },
    .{ .tool = "WebSearch", .route = .{ .host_service = "the session's search backend" } },
};

pub fn mechanisms(route: Route) []const Mechanism {
    return switch (route) {
        .confined => |used| used,
        .partly => |split| split.confined,
        else => &.{},
    };
}

pub fn find(name: []const u8) ?Route {
    for (tools) |entry| if (std.mem.eql(u8, entry.tool, name)) return entry.route;
    return null;
}

pub fn requireComplete(comptime registry: anytype) void {
    @setEvalBranchQuota(registry.len * tools.len * 64);
    for (registry) |tool| if (find(tool.name) == null)
        @compileError("tool '" ++ tool.name ++ "' says nowhere where it runs while the sandbox is on: add it to tools/sandbox_routes.zig");
    for (tools, 0..) |entry, i| {
        for (tools[0..i]) |earlier| if (std.mem.eql(u8, earlier.tool, entry.tool)) @compileError("'" ++ entry.tool ++ "' is listed twice in tools/sandbox_routes.zig");
        for (registry) |tool| {
            if (std.mem.eql(u8, tool.name, entry.tool)) break;
        } else @compileError("tools/sandbox_routes.zig lists '" ++ entry.tool ++ "', which is not a registered tool");
    }
}
