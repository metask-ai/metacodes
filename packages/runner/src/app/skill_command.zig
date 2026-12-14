const std = @import("std");
const App = @import("../app.zig").App;
const adapter = @import("metacodes-internal").skills.cli_adapter;
const Command = @This();

name: []const u8,
rest: []const u8,

pub fn parse(line: []const u8) ?Command {
    if (line.len < 2 or line[0] != '/') return null;
    const rest = line[1..];
    return switch (adapter.parseSlashSyntax(rest)) {
        .command => |name| .{ .name = name, .rest = rest },
        .not_a_command => null,
    };
}

pub const Status = enum { unknown, disabled, unavailable, ready };

pub fn status(self: Command, app: *const App) Status {
    const runtime = &app.skill_runtime;
    const exists = runtime.findRecord(self.name) != null;
    if (!exists and runtime.findIssue(self.name) == null) return .unknown;
    if (!runtime.overrideState(self.name).userInvocable()) return .disabled;
    return if (exists) .ready else .unavailable;
}

pub const Action = union(enum) {
    catalog: ?[]const u8,
    invalid_arguments: anyerror,
    handled,
    disabled,
    unknown,
    missing_from_catalog,
};

pub fn dispatch(self: Command, app: *App, arena: *std.heap.ArenaAllocator, in_catalog: bool) !Action {
    if (in_catalog and app.skill_runtime.overrideState(self.name).userInvocable()) {
        const raw = std.mem.trim(u8, self.rest[self.name.len..], " \t");
        const values = adapter.parseSlashValues(arena.allocator(), raw) catch |err| return .{ .invalid_arguments = err };
        return .{ .catalog = if (values.len == 0) null else try std.json.Stringify.valueAlloc(arena.allocator(), .{ .values = values }, .{}) };
    }
    return switch (try adapter.handleSlash(app, arena.child_allocator, self.rest)) {
        .handled => .handled,
        .disabled => .disabled,
        .unknown_command => .unknown,
        .run => .missing_from_catalog,
        .not_a_command => unreachable,
    };
}
