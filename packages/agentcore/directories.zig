const std = @import("std");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const core = @import("core_imports.zig");
const state_root = core.state_root;
const session_migrate = core.session_migrate;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

pub fn describe(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try provider.parse(struct {}, arena_state.allocator(), request_json, failure);
    const buffers = arena_state.allocator().create(state_root.Directories.Buffers) catch return auth.outOfMemory(failure);
    const found = state_root.describeDirectories(buffers);
    const unmoved = legacySessions(&found, session_migrate.UNMOVED_BUDGET_MS);
    var out = Writer.init();
    defer out.deinit();
    write(&out, &found, unmoved, sessionsInUse(&found)) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn legacySessions(found: *const state_root.Directories, budget_ms: u64) session_migrate.Unmoved {
    const legacy = found.legacy_state orelse return .none;
    const shared = found.shared catch return .unknown;
    return session_migrate.unmovedSessions(legacy, shared.path, budget_ms);
}

fn sessionsInUse(found: *const state_root.Directories) session_migrate.SessionsInUse {
    const configured = found.metacodes catch return .unknown;
    return session_migrate.sessionsInUse(configured.path, found.legacy_state);
}

fn write(out: *Writer, found: *const state_root.Directories, unmoved: session_migrate.Unmoved, in_use: session_migrate.SessionsInUse) !void {
    try out.raw("{\"shared_sessions_root\":");
    try writeDirectory(out, found.shared);
    try out.raw(",\"metacodes_sessions_root\":");
    try writeDirectory(out, found.metacodes);
    const used = in_use.describe();
    try out.raw(",\"metacodes_sessions_in_use\":{\"state\":");
    try out.string(used.state);
    inline for (.{ "path", "basis", "reason" }) |name| {
        try out.raw(",\"" ++ name ++ "\":");
        try out.optionalString(@field(used, name));
    }
    try out.raw("}");
    try out.raw(",\"unmoved_legacy_sessions\":");
    try out.string(@tagName(unmoved));
    try out.raw("}");
}

fn writeDirectory(out: *Writer, directory: state_root.Error!state_root.SessionsDirectory) !void {
    const resolved: ?state_root.SessionsDirectory, const failed: ?[]const u8 = if (directory) |known| .{ known, null } else |err| .{ null, @errorName(err) };
    try out.raw("{\"path\":");
    try out.optionalString(if (resolved) |known| known.path else null);
    try out.raw(",\"source\":");
    try out.optionalString(if (resolved) |known| @tagName(known.origin) else null);
    try out.raw(",\"error\":");
    try out.optionalString(failed);
    try out.raw("}");
}

test "a directory that cannot be resolved carries only its own reason" {
    var out = Writer.init();
    defer out.deinit();
    try write(&out, &.{
        .shared = .{ .path = "/m/sessions", .origin = .metask_home },
        .metacodes = error.StateRootNotAbsolute,
        .legacy_state = null,
    }, .unknown, .unknown);
    const encoded = try out.finish();
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"shared_sessions_root\":{\"path\":\"/m/sessions\",\"source\":\"metask_home\",\"error\":null}," ++
            "\"metacodes_sessions_root\":{\"path\":null,\"source\":null,\"error\":\"StateRootNotAbsolute\"}," ++
            "\"metacodes_sessions_in_use\":{\"state\":\"unknown\",\"path\":null,\"basis\":null,\"reason\":null},\"unmoved_legacy_sessions\":\"unknown\"}",
        encoded,
    );
}
