const std = @import("std");
const sdk = @import("agentcore-sdk");
const wire = sdk.types;

pub const Error = error{ OutOfMemory, Busy, Refused, InvalidResponse };

pub const ServerState = enum { connecting, connected, failed, needs_auth, not_loaded };

pub const Server = struct {
    name: []const u8,
    origin: []const u8 = "",
    state: ServerState,
    detail: ?[]const u8 = null,
    tool_count: u64 = 0,
};

pub const Pending = struct { name: []const u8, reason: []const u8 = "" };

pub const Problem = struct { server: ?[]const u8 = null, message: []const u8 };

pub const Configured = struct {
    state: enum { connecting, ready },
    total: u64,
    settled: u64,
    failed: u64,
    needs_auth: u64,
    servers: []const Server,
    pending: []const Pending = &.{},
    problems: []const Problem = &.{},
};

pub const Progress = struct {
    total: u64,
    settled: u64,
    failed: u64,
    needs_auth: u64,
    ready: bool,
    failure_fingerprint: u64 = 0,

    pub fn connecting(self: Progress) bool {
        return self.settled < self.total;
    }
};

pub const Status = struct {
    arena: std.heap.ArenaAllocator,
    configured: Configured,

    pub fn ready(self: *const Status) bool {
        return self.configured.state == .ready;
    }

    pub fn progress(self: *const Status) Progress {
        var failures = std.hash.Wyhash.init(0);
        for (self.configured.servers) |server| {
            if (server.state != .failed and server.state != .needs_auth) continue;
            std.hash.autoHashStrat(&failures, .{ server.name, server.state, server.detail }, .Deep);
        }
        return .{
            .total = self.configured.total,
            .settled = self.configured.settled,
            .failed = self.configured.failed,
            .needs_auth = self.configured.needs_auth,
            .ready = self.ready(),
            .failure_fingerprint = failures.final(),
        };
    }

    pub fn deinit(self: *Status) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Client = struct {
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    workspace_root: []const u8,
    cwd: ?[]const u8 = null,
    diagnostic: [512]u8 = undefined,
    diagnostic_len: usize = 0,

    pub fn lastRefusal(self: *const Client) []const u8 {
        return self.diagnostic[0..self.diagnostic_len];
    }

    pub fn connect(self: *Client, gpa: std.mem.Allocator, server: ?[]const u8) Error!void {
        self.diagnostic_len = 0;
        const request = try std.json.Stringify.valueAlloc(gpa, .{
            .workspace_root = self.workspace_root,
            .cwd = self.cwd,
            .server = server,
        }, .{ .emit_null_optional_fields = false });
        defer gpa.free(request);
        var result = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&result);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try self.check(self.api.mcp().connectConfigured()(self.runtime, sdk.bytesView(request), &result, &diagnostic), diagnostic);
    }

    pub fn follow(self: *Client, gpa: std.mem.Allocator, additional_directories: []const []const u8) Error!void {
        self.diagnostic_len = 0;
        const request = try std.json.Stringify.valueAlloc(gpa, .{
            .workspace_root = self.workspace_root,
            .cwd = self.cwd,
            .mode = "auto",
            .additional_directories = additional_directories,
            .reconnect_command = "/mcp reconnect",
        }, .{ .emit_null_optional_fields = false });
        defer gpa.free(request);
        var result = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&result);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try self.check(self.api.mcp().connectConfigured()(self.runtime, sdk.bytesView(request), &result, &diagnostic), diagnostic);
    }

    pub fn progress(self: *Client, gpa: std.mem.Allocator) ?Progress {
        var status = self.read(gpa) catch return null;
        defer status.deinit();
        return status.progress();
    }

    pub fn settled(self: *Client, gpa: std.mem.Allocator) bool {
        const current = self.progress(gpa) orelse return true;
        return current.ready;
    }

    pub fn read(self: *Client, gpa: std.mem.Allocator) Error!Status {
        var result = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&result);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        try self.check(self.api.mcp().describe()(self.runtime, &result, &diagnostic), diagnostic);
        const bytes = if (result.ptr) |p| p[0..@intCast(result.len)] else return error.InvalidResponse;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(struct { configured: Configured }, arena.allocator(), bytes, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
        return .{ .arena = arena, .configured = parsed.configured };
    }

    fn check(self: *Client, status: u32, diagnostic: wire.OwnedBytesV1) Error!void {
        self.diagnostic_len = 0;
        if (status == wire.STATUS_OK) return;
        if (diagnostic.ptr) |p| {
            self.diagnostic_len = @intCast(@min(diagnostic.len, self.diagnostic.len));
            @memcpy(self.diagnostic[0..self.diagnostic_len], p[0..self.diagnostic_len]);
        }
        return switch (status) {
            wire.STATUS_BUSY => error.Busy,
            wire.STATUS_OUT_OF_MEMORY => error.OutOfMemory,
            else => error.Refused,
        };
    }
};
