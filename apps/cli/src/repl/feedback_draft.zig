const std = @import("std");
const platform = @import("platform");
const process = platform.process;
const time = @import("metacodes-base").util.time;
const runner_file = @import("../runner_forward.zig").runner_file;

pub const Preview = struct {
    attached: bool,
    text: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    reason: ?[]const u8 = null,
};

pub const Reply = struct {
    outcome: ?enum { accepted, refused, too_large, failed } = null,
    id: ?[]const u8 = null,
    status: ?u16 = null,
    message: []const u8 = "",
    reason: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

pub const Draft = struct {
    child: process.PipeChild,

    pub fn open(gpa: std.mem.Allocator, root: []const u8, json: []const u8) !Draft {
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe = platform.paths.selfExeRealPath(&exe_buf) orelse return error.MissingRunner;
        const runner = try std.fs.path.joinZ(gpa, &.{ std.fs.path.dirname(exe) orelse return error.MissingRunner, runner_file });
        defer gpa.free(runner);
        if (!platform.fs.exists(runner)) return error.MissingRunner;
        const state = try gpa.dupeZ(u8, root);
        defer gpa.free(state);
        const args = [_]?[*:0]const u8{ runner.ptr, "--state-dir", state.ptr, "feedback", "--draft-stdio", null };
        const child = if (root.len != 0)
            try process.spawnPipes(&args, true, null)
        else
            try process.spawnPipes(&.{ runner.ptr, "feedback", "--draft-stdio", null }, true, null);
        const draft: Draft = .{ .child = child };
        errdefer draft.close();
        try draft.write(json);
        try draft.write("\n");
        return draft;
    }

    pub fn write(self: Draft, bytes: []const u8) !void {
        const deadline = time.nowMs() + 5_000;
        var rest = bytes;
        while (rest.len != 0) rest = rest[try self.child.writeWithDeadline(rest, deadline)..];
    }

    pub fn read(self: Draft, comptime Response: type, arena: std.mem.Allocator) !Response {
        var line: std.ArrayList(u8) = .empty;
        const deadline = time.nowMs() + 75_000;
        while (line.items.len < 512 * 1024) {
            const left = deadline - time.nowMs();
            if (left <= 0) return error.Timeout;
            if (!self.child.pollReadable(@intCast(@min(left, 500)))) continue;
            var buf: [4096]u8 = undefined;
            const n = self.child.read(&buf);
            if (n <= 0) return error.RunnerClosed;
            try line.appendSlice(arena, buf[0..@intCast(n)]);
            if (line.getLast() == '\n') return std.json.parseFromSliceLeaky(Response, arena, line.items, .{ .ignore_unknown_fields = true });
        }
        return error.ResponseTooLarge;
    }

    pub fn close(self: Draft) void {
        self.child.closeStdin();
        self.child.closeStdout();
        const deadline = time.nowMs() + 100;
        while (self.child.tryWait() == .running) {
            if (time.nowMs() >= deadline) return self.child.terminate();
            time.sleepMs(5);
        }
    }
};

pub const Reports = struct {
    children: std.ArrayList(process.PipeChild) = .empty,

    pub fn start(self: *Reports, gpa: std.mem.Allocator, root: []const u8, json: []const u8) void {
        self.reap();
        self.children.ensureUnusedCapacity(gpa, 1) catch return;
        const draft = Draft.open(gpa, root, json) catch return;
        draft.child.closeStdin();
        draft.child.closeStdout();
        self.children.appendAssumeCapacity(draft.child);
    }

    pub fn reap(self: *Reports) void {
        var i: usize = 0;
        while (i < self.children.items.len) {
            if (self.children.items[i].tryWait() == .exited) {
                _ = self.children.swapRemove(i);
            } else i += 1;
        }
    }

    pub fn deinit(self: *Reports, gpa: std.mem.Allocator) void {
        const deadline = time.nowMs() + 3_000;
        while (self.children.items.len > 0 and time.nowMs() < deadline) {
            self.reap();
            if (self.children.items.len > 0) time.sleepMs(50);
        }
        for (self.children.items) |child| child.terminate();
        self.children.deinit(gpa);
    }
};
