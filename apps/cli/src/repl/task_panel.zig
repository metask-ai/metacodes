const std = @import("std");
const Session = @import("../abi_session.zig").Session;
const Theme = @import("tui/theme.zig").Theme;
pub const widget = @import("tui/widget/task_list.zig");

pub const Task = struct {
    id: []const u8,
    subject: []const u8,
    active_form: ?[]const u8,
    status: enum { pending, in_progress, completed, deleted },
    completed_ms: i64,
    claim_seq: u64,
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    tasks: []const Task,

    pub fn read(gpa: std.mem.Allocator, session: *Session) (SessionError || error{InvalidResponse})!Snapshot {
        const bytes = try session.readTasks(gpa);
        defer gpa.free(bytes);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const body = std.json.parseFromSliceLeaky(struct { tasks: []const Task }, arena.allocator(), bytes, .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .@"error",
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
        return .{ .arena = arena, .tasks = body.tasks };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn draw(self: *const Snapshot, w: *std.Io.Writer, now: i64, max_lines: u16, cols: usize, th: Theme, unicode: bool) u16 {
        return widget.draw(w, self.tasks, now, max_lines, cols, th, unicode);
    }
};

const SessionError = @import("../abi_session.zig").Error;
