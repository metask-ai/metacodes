const std = @import("std");
const sync = @import("platform").sync;
const startup = @import("startup.zig");
const DynRegistry = @import("../tools/dynamic.zig").DynRegistry;
const RESIDENT_MCP_TOOL_LIMIT = @import("../tools/dynamic.zig").RESIDENT_MCP_TOOL_LIMIT;
const McpClient = @import("client.zig").McpClient;
const mcp_config = @import("config.zig");
const mcp_session = @import("../core/mcp_session.zig");

pub const Servers = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    command_name: []const u8,
    status: startup.Status = .{},
    startup: *startup.Startup = undefined,
    publish_mutex: sync.Mutex = .{},
    registry: DynRegistry,
    sessions: std.ArrayList(mcp_session.McpSessionEntry) = .empty,
    sessions_view: []mcp_session.McpSessionEntry = &.{},
    report: startup.Report = .{},
    unavailable: []const mcp_session.McpUnavailable = &.{},

    pub fn begin(gpa: std.mem.Allocator, inputs: startup.Startup.Inputs, command_name: []const u8) !*Servers {
        const self = try gpa.create(Servers);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .command_name = command_name,
            .registry = DynRegistry.init(gpa),
        };
        errdefer {
            self.registry.deinit();
            self.arena.deinit();
        }
        self.command_name = try self.arena.allocator().dupe(u8, command_name);
        self.startup = try startup.Startup.begin(self.arena.allocator(), &self.status, inputs);
        return self;
    }

    pub fn deinit(self: *Servers) void {
        if (!self.isPublished()) self.startup.cancelAndJoin();
        for (self.sessions.items) |*entry| {
            entry.session.deinit();
            entry.client.close();
            self.gpa.destroy(entry.client);
            self.gpa.free(entry.name);
        }
        self.sessions.deinit(self.gpa);
        self.registry.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    pub fn isPublished(self: *const Servers) bool {
        return self.status.published.load(.acquire);
    }

    pub fn settled(self: *const Servers) bool {
        return self.startup.settled();
    }
    pub fn publish(self: *Servers) void {
        self.publish_mutex.lock();
        defer self.publish_mutex.unlock();
        if (self.isPublished()) return;
        self.startup.join();
        const a = self.arena.allocator();
        var statuses = std.ArrayList(startup.ServerStatus).initCapacity(a, self.startup.jobs.len) catch null;
        const registrar = startup.Registrar{ .ctx = self, .register_fn = register };
        for (self.startup.jobs) |*job| {
            const connected = job.result == .connected;
            const status = switch (job.result) {
                .pending, .kept => continue,
                .failed, .connected => startup.settleJob(a, job, self.command_name, registrar),
            };
            if (connected and status.state != .connected) _ = self.status.failed.fetchAdd(1, .release);
            if (statuses) |*list| list.appendAssumeCapacity(status);
        }
        self.report = .{
            .servers = if (statuses) |list| list.items else &.{},
            .pending = self.startup.pending,
            .disabled = self.startup.disabled,
            .problems = self.startup.problems,
        };
        self.unavailable = startup.unavailableServers(a, self.report.servers);
        self.registry.makeMcpResident(RESIDENT_MCP_TOOL_LIMIT) catch |err| {
            @import("metacodes-base").util.log.warn("mcp", "configured MCP tools stay deferred: {s}", .{@errorName(err)});
        };
        self.sessions_view = self.sessions.items;
        self.status.published.store(true, .release);
    }

    fn register(raw: *anyopaque, server: mcp_config.Server, client: *McpClient, tools_json: []const u8) anyerror!usize {
        const self: *Servers = @ptrCast(@alignCast(raw));
        return startup.registerServer(self.gpa, &self.registry, &self.sessions, server, client, tools_json);
    }
    pub fn writeDescription(self: *const Servers, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const snapshot = self.status.snapshot();
        try w.print("{{\"state\":\"{s}\",\"total\":{d},\"settled\":{d},\"failed\":{d},\"needs_auth\":{d},\"servers\":[", .{
            if (snapshot.published) "ready" else "connecting",
            snapshot.total,
            snapshot.settled,
            snapshot.failed,
            snapshot.needs_auth,
        });
        if (snapshot.published) {
            for (self.report.servers, 0..) |server, index| {
                if (index != 0) try w.writeByte(',');
                try writeServer(w, server.name, @tagName(server.origin), @tagName(server.state), server.detail, server.tool_count);
            }
        } else {
            var first = true;
            for (self.startup.jobs) |*job| {
                if (job.result == .kept) continue;
                if (!first) try w.writeByte(',');
                first = false;
                if (!job.isSettled()) {
                    try writeServer(w, job.server.name, @tagName(job.server.origin), "connecting", "", 0);
                    continue;
                }
                switch (job.result) {
                    .failed => |err| try writeServer(w, job.server.name, @tagName(job.server.origin), if (err == error.McpAuthRequired) "needs_auth" else "failed", startup.failureDetail(err, job), 0),
                    else => try writeServer(w, job.server.name, @tagName(job.server.origin), "connecting", "", 0),
                }
            }
        }
        try w.writeAll("],\"pending\":[");
        for (self.startup.pending, 0..) |pending, index| {
            if (index != 0) try w.writeByte(',');
            try w.writeAll("{\"name\":");
            try std.json.Stringify.value(pending.name, .{}, w);
            try w.print(",\"reason\":\"{s}\"}}", .{@tagName(pending.reason)});
        }
        try w.writeAll("],\"disabled\":");
        try std.json.Stringify.value(self.startup.disabled, .{}, w);
        try w.writeAll(",\"problems\":[");
        for (self.startup.problems, 0..) |problem, index| {
            if (index != 0) try w.writeByte(',');
            try w.writeAll("{\"server\":");
            try std.json.Stringify.value(problem.server, .{}, w);
            try w.writeAll(",\"message\":");
            try std.json.Stringify.value(problem.message, .{}, w);
            try w.writeByte('}');
        }
        try w.writeAll("]}");
    }

    fn writeServer(w: *std.Io.Writer, name: []const u8, origin: []const u8, state: []const u8, detail: []const u8, tool_count: usize) std.Io.Writer.Error!void {
        try w.writeAll("{\"name\":");
        try std.json.Stringify.value(name, .{}, w);
        try w.print(",\"origin\":\"{s}\",\"state\":\"{s}\",\"detail\":", .{ origin, state });
        try std.json.Stringify.value(detail, .{}, w);
        try w.print(",\"tool_count\":{d}}}", .{tool_count});
    }
};
