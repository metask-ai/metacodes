const std = @import("std");
const abi_session = @import("abi_session.zig");
const secure = @import("metacodes-base").util.secure;
const Session = abi_session.Session;

pub const Error = error{ OutOfMemory, Refused, Busy };

pub const Target = struct {
    route: abi_session.Route,
    effort: ?[]const u8,
};

pub fn apply(session: *Session, target: Target) Error!void {
    session.setReasoningEffort(null) catch |err| return narrow(err);
    session.setRoute(target.route) catch |err| return narrow(err);
    session.setReasoningEffort(target.effort) catch |err| return narrow(err);
}

fn narrow(err: abi_session.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => error.Busy,
        else => error.Refused,
    };
}

pub const Synced = struct {
    gpa: std.mem.Allocator,
    provider_kind_code: u32 = 0,
    protocol_kind_code: u32 = 0,
    base_url: []u8 = &.{},
    api_key: []u8 = &.{},
    model: []u8 = &.{},
    effort: ?[]u8 = null,
    shape: []u8 = &.{},

    pub fn matches(self: *const Synced, target: Target) bool {
        const route = target.route;
        return self.provider_kind_code == route.provider_kind_code and
            self.protocol_kind_code == route.protocol_kind_code and
            std.mem.eql(u8, self.base_url, route.base_url) and
            std.mem.eql(u8, self.api_key, route.api_key) and
            std.mem.eql(u8, self.model, route.model) and
            optionalEql(self.effort, target.effort) and
            sameShape(self.shape, route);
    }

    pub fn sameEndpoint(self: *const Synced, route: abi_session.Route) bool {
        return self.provider_kind_code == route.provider_kind_code and
            self.protocol_kind_code == route.protocol_kind_code and
            std.mem.eql(u8, self.base_url, route.base_url);
    }

    pub fn sameConnection(self: *const Synced, route: abi_session.Route) bool {
        return self.sameEndpoint(route) and std.mem.eql(u8, self.api_key, route.api_key) and sameShape(self.shape, route);
    }

    pub fn onlyCredentialDiffers(self: *const Synced, target: Target) bool {
        return self.sameEndpoint(target.route) and
            std.mem.eql(u8, self.model, target.route.model) and
            optionalEql(self.effort, target.effort) and
            sameShape(self.shape, target.route) and
            !std.mem.eql(u8, self.api_key, target.route.api_key);
    }

    pub fn forget(self: *Synced) void {
        self.release();
        self.* = .{ .gpa = self.gpa };
    }

    pub fn store(self: *Synced, target: Target) error{OutOfMemory}!void {
        const route = target.route;
        const base_url = try self.gpa.dupe(u8, route.base_url);
        errdefer self.gpa.free(base_url);
        const api_key = try self.gpa.dupe(u8, route.api_key);
        errdefer secure.free(self.gpa, api_key);
        const model = try self.gpa.dupe(u8, route.model);
        errdefer self.gpa.free(model);
        const effort = if (target.effort) |value| try self.gpa.dupe(u8, value) else null;
        errdefer if (effort) |value| self.gpa.free(value);
        var shape_buffer: [shape_capacity]u8 = undefined;
        const shape = try self.gpa.dupe(u8, shapeOf(route, &shape_buffer) orelse return error.OutOfMemory);
        self.release();
        self.* = .{
            .gpa = self.gpa,
            .provider_kind_code = route.provider_kind_code,
            .protocol_kind_code = route.protocol_kind_code,
            .base_url = base_url,
            .api_key = api_key,
            .model = model,
            .effort = effort,
            .shape = shape,
        };
    }

    pub fn storeEffort(self: *Synced, effort: ?[]const u8) error{OutOfMemory}!void {
        const stored = if (effort) |value| try self.gpa.dupe(u8, value) else null;
        if (self.effort) |value| self.gpa.free(value);
        self.effort = stored;
    }

    pub fn storeCredential(self: *Synced, credential: []const u8) error{OutOfMemory}!void {
        const api_key = try self.gpa.dupe(u8, credential);
        secure.free(self.gpa, self.api_key);
        self.api_key = api_key;
    }

    pub fn deinit(self: *Synced) void {
        self.release();
        self.* = undefined;
    }

    fn release(self: *Synced) void {
        self.gpa.free(self.base_url);
        secure.free(self.gpa, self.api_key);
        self.gpa.free(self.model);
        if (self.effort) |value| self.gpa.free(value);
        self.gpa.free(self.shape);
    }
};

const shape_capacity = 1024;

fn shapeOf(route: abi_session.Route, buffer: *[shape_capacity]u8) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    std.json.Stringify.value(.{ .auth_scheme = route.auth_scheme.text(), .dialect = route.dialect }, .{}, &writer) catch return null;
    return writer.buffered();
}

fn sameShape(stored: []const u8, route: abi_session.Route) bool {
    var buffer: [shape_capacity]u8 = undefined;
    const shape = shapeOf(route, &buffer) orelse return false;
    return std.mem.eql(u8, stored, shape);
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}
