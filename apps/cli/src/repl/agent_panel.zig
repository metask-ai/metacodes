const std = @import("std");
const sdk = @import("agentcore-sdk");
const Session = @import("../abi_session.zig").Session;
pub const widget = @import("tui/widget/agent_list.zig");
pub const Error = @import("../abi_session.zig").Error || error{InvalidResponse};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    session_id: [24]u8,
    jobs: []const sdk.protocol.AgentJob,

    pub fn read(gpa: std.mem.Allocator, session: *Session, identity: [24]u8) Error!Snapshot {
        const bytes = try session.readJobs(gpa);
        defer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const body = std.json.parseFromSliceLeaky(struct { agent: []const sdk.protocol.AgentJob }, arena.allocator(), bytes, .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .@"error",
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
        var identities = std.StringHashMap(void).init(gpa);
        defer identities.deinit();
        for (body.agent) |job| {
            if (!std.mem.eql(u8, job.kind, "agent") or job.id.len == 0) return error.InvalidResponse;
            if ((try identities.getOrPut(job.id)).found_existing) return error.InvalidResponse;
        }
        return .{ .arena = arena, .session_id = identity, .jobs = body.agent };
    }

    pub fn render(self: *const Snapshot, gpa: std.mem.Allocator, theme: @import("tui/theme.zig").Theme, now_ms: i64) ![]u8 {
        return widget.render(gpa, theme, self.jobs, now_ms);
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};
