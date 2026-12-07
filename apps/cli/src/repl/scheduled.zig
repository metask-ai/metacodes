const std = @import("std");
const sdk = @import("agentcore-sdk");
const Session = @import("../abi_session.zig").Session;
const wire = sdk.types;

pub const Job = struct {
    kind: enum { scheduled },
    id: []const u8,
    next_fire_unix: i64,
    recurring: ?[]const u8,
    dynamic_wakeup: ?bool = null,
};

pub const Listing = struct {
    revision: u64,
    changed: bool,
    scheduled: ?[]const Job = null,

    pub fn dynamicWakeup(self: Listing) Error!?Job {
        const jobs = self.scheduled orelse return error.WakeupIdentityUnavailable;
        var pending: ?Job = null;
        for (jobs) |job| {
            const dynamic = job.dynamic_wakeup orelse return error.WakeupIdentityUnavailable;
            if (!dynamic) continue;
            if (pending != null) return error.InvalidResponse;
            pending = job;
        }
        return pending;
    }
};

pub const Prompts = struct { prompts: []const []const u8 };
pub const Cancelled = struct { job: Job };
pub const Error = error{ OutOfMemory, Refused, Busy, InvalidResponse, WakeupIdentityUnavailable };

pub fn Response(comptime Body: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: Body,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub const Client = struct {
    session: *Session,
    last_status: u32 = wire.STATUS_OK,
    diagnostic: [512]u8 = undefined,
    diagnostic_len: usize = 0,

    pub fn lastRefusal(self: *const Client) []const u8 {
        return self.diagnostic[0..self.diagnostic_len];
    }

    pub fn list(self: *Client, gpa: std.mem.Allocator) Error!Response(Listing) {
        return self.call(Listing, gpa, self.session.api.jobs().list(), "{}");
    }

    pub fn hasDue(self: *Client, gpa: std.mem.Allocator, now_unix: i64) Error!bool {
        var listing = try self.list(gpa);
        defer listing.deinit();
        for (listing.value.scheduled orelse return false) |job| {
            if (job.next_fire_unix <= now_unix) return true;
        }
        return false;
    }

    pub fn listSince(self: *Client, gpa: std.mem.Allocator, revision: u64) Error!Response(Listing) {
        const encoded = try std.json.Stringify.valueAlloc(gpa, .{ .if_changed_from = revision }, .{});
        defer gpa.free(encoded);
        return self.call(Listing, gpa, self.session.api.jobs().list(), encoded);
    }

    pub fn takeDue(self: *Client, gpa: std.mem.Allocator, limit: usize) Error!Response(Prompts) {
        const encoded = try std.json.Stringify.valueAlloc(gpa, .{ .limit = limit }, .{});
        defer gpa.free(encoded);
        return self.call(Prompts, gpa, self.session.api.jobs().takeDue(), encoded);
    }

    pub fn cancel(self: *Client, gpa: std.mem.Allocator, id: []const u8) Error!Response(Cancelled) {
        const encoded = try std.json.Stringify.valueAlloc(gpa, .{ .kind = "scheduled", .id = id }, .{});
        defer gpa.free(encoded);
        return self.call(Cancelled, gpa, self.session.api.jobs().cancel(), encoded);
    }

    pub fn stop(self: *Client, gpa: std.mem.Allocator, id: []const u8) Error!void {
        const encoded = try std.json.Stringify.valueAlloc(gpa, .{ .kind = "scheduled", .id = id }, .{});
        defer gpa.free(encoded);
        var bytes = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&bytes);
        try self.send(self.session.api.jobs().cancel(), encoded, &bytes);
    }

    pub fn stopAll(self: *Client, gpa: std.mem.Allocator) Error!void {
        var listing = try self.list(gpa);
        defer listing.deinit();
        for (listing.value.scheduled orelse return error.InvalidResponse) |job| try self.stop(gpa, job.id);
    }

    fn call(self: *Client, comptime Body: type, gpa: std.mem.Allocator, slot: wire.SessionJsonRequestFnV1, encoded: []const u8) Error!Response(Body) {
        var bytes = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&bytes);
        try self.send(slot, encoded, &bytes);
        const payload = if (bytes.ptr) |p| p[0..@intCast(bytes.len)] else return error.InvalidResponse;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const value = std.json.parseFromSliceLeaky(Body, arena.allocator(), payload, .{
            .allocate = .alloc_always,
            .duplicate_field_behavior = .@"error",
            .ignore_unknown_fields = true,
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResponse,
        };
        return .{ .arena = arena, .value = value };
    }

    fn send(self: *Client, slot: wire.SessionJsonRequestFnV1, encoded: []const u8, bytes: *wire.OwnedBytesV1) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&diagnostic);
        const status = slot(self.session.handle, sdk.bytesView(encoded), bytes, &diagnostic);
        self.last_status = status;
        self.diagnostic_len = 0;
        if (status != wire.STATUS_OK) {
            const failure = if (diagnostic.len > 0) diagnostic else bytes.*;
            if (failure.ptr) |p| {
                self.diagnostic_len = @intCast(@min(failure.len, self.diagnostic.len));
                @memcpy(self.diagnostic[0..self.diagnostic_len], p[0..self.diagnostic_len]);
            }
            return switch (status) {
                wire.STATUS_BUSY => error.Busy,
                wire.STATUS_OUT_OF_MEMORY => error.OutOfMemory,
                else => error.Refused,
            };
        }
    }
};
