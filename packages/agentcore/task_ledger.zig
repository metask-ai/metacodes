const std = @import("std");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const AgentSession = @import("metacodes-session").core.agent_session.AgentSession;

pub fn list(session: *AgentSession, request_json: []const u8, failure: *auth.Failure) auth.Error![]u8 {
    const a = std.heap.c_allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try provider.parse(struct {}, arena.allocator(), request_json, failure);
    var snapshot = session.tasks.snapshotLedger(a) catch return auth.outOfMemory(failure);
    defer snapshot.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    std.json.Stringify.value(.{ .tasks = snapshot.tasks }, .{}, &out.writer) catch return auth.outOfMemory(failure);
    return out.toOwnedSlice() catch auth.outOfMemory(failure);
}
