const std = @import("std");
const session_mod = @import("../abi_session.zig");
pub const widget = @import("tui/widget/footer.zig");
pub const Error = session_mod.Error || error{InvalidResponse};

pub fn readAgents(gpa: std.mem.Allocator, session: *session_mod.Session) Error!widget.Agents {
    const bytes = try session.readJobs(gpa);
    defer gpa.free(bytes);
    const parsed = std.json.parseFromSlice(struct {
        agent: []const struct { status: enum { running, done, failed, killed } },
    }, gpa, bytes, .{ .ignore_unknown_fields = true, .duplicate_field_behavior = .@"error" }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
    defer parsed.deinit();
    var counts: widget.Agents = .{ .running = 0, .total = parsed.value.agent.len };
    for (parsed.value.agent) |agent| {
        if (agent.status == .running) counts.running += 1;
    }
    return counts;
}

pub const Snapshot = struct {
    mode: @import("agentcore-sdk").protocol.PermissionMode,
    agents: widget.Agents,

    pub fn read(gpa: std.mem.Allocator, session: *session_mod.Session) Error!Snapshot {
        return .{ .mode = session.permission_mode, .agents = try readAgents(gpa, session) };
    }
};
