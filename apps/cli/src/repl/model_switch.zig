const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const Session = abi_session.Session;
const wire = sdk.types;

pub const Error = error{ OutOfMemory, Refused, Busy, InvalidResult, NoRoute, EffortUnsupported };

pub const Offer = struct {
    provider: []const u8,
    model: []const u8,
    protocol: []const u8,
    endpoint: []const u8,
};

pub const Selection = struct {
    offer: Offer,
    effort: ?[]const u8 = null,
};

pub const Resolution = struct {
    arena: std.heap.ArenaAllocator,
    resolved: ?Selection,
    match_count: usize,

    pub fn deinit(self: *Resolution) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Validation = struct {
    arena: std.heap.ArenaAllocator,
    valid: bool,
    reason: ?[]const u8,
    requires_confirmation: bool,
    warnings: []const []const u8,

    pub fn deinit(self: *Validation) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const RouteSource = struct {
    ctx: *anyopaque,
    route: *const fn (ctx: *anyopaque, offer: Offer) ?abi_session.Route,
};

pub const Client = struct {
    gpa: std.mem.Allocator,
    session: *Session,
    provider: []u8,
    last_status: u32 = wire.STATUS_OK,
    diagnostic: [512]u8 = undefined,
    diagnostic_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, session: *Session, provider: []const u8) error{OutOfMemory}!Client {
        return .{ .gpa = gpa, .session = session, .provider = try gpa.dupe(u8, provider) };
    }

    pub fn deinit(self: *Client) void {
        self.gpa.free(self.provider);
        self.* = undefined;
    }

    pub fn lastRefusal(self: *const Client) []const u8 {
        return self.diagnostic[0..self.diagnostic_len];
    }

    pub fn resolve(self: *Client, gpa: std.mem.Allocator, input: []const u8, provider: ?[]const u8) Error!Resolution {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const request = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .input = input, .provider = provider }, .{ .emit_null_optional_fields = false });
        const root = try self.call(arena.allocator(), self.session.api.models().resolveSelection(), request);
        const matches = field(root, "matches") orelse return error.InvalidResult;
        if (matches != .array) return error.InvalidResult;
        const resolved = field(root, "resolved") orelse return error.InvalidResult;
        const selection: ?Selection = switch (resolved) {
            .null => null,
            .object => .{ .offer = try offerOf(resolved), .effort = optionalString(root, "effort") },
            else => return error.InvalidResult,
        };
        return .{ .arena = arena, .resolved = selection, .match_count = matches.array.items.len };
    }

    pub fn validate(self: *Client, gpa: std.mem.Allocator, selection: Selection) Error!Validation {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const scratch = arena.allocator();
        const request = try std.json.Stringify.valueAlloc(scratch, .{
            .provider = selection.offer.provider,
            .model = selection.offer.model,
            .effort = selection.effort,
        }, .{});
        const root = try self.call(scratch, self.session.api.models().validateSelection(), request);
        const valid = field(root, "valid") orelse return error.InvalidResult;
        const confirmation = field(root, "requires_confirmation") orelse return error.InvalidResult;
        if (valid != .bool or confirmation != .bool) return error.InvalidResult;
        var warnings: std.ArrayList([]const u8) = .empty;
        if (field(root, "warnings")) |list| if (list == .array) for (list.array.items) |item| {
            if (item == .string) try warnings.append(scratch, item.string);
        };
        return .{
            .arena = arena,
            .valid = valid.bool,
            .reason = optionalString(root, "reason"),
            .requires_confirmation = confirmation.bool,
            .warnings = warnings.items,
        };
    }

    pub fn commit(self: *Client, selection: Selection, routes: RouteSource) Error!void {
        if (std.mem.eql(u8, selection.offer.provider, self.provider)) {
            self.session.setModel(selection.offer.model) catch |err| return self.sessionRefusal(err);
        } else {
            const route = routes.route(routes.ctx, selection.offer) orelse return error.NoRoute;
            const provider = try self.gpa.dupe(u8, selection.offer.provider);
            errdefer self.gpa.free(provider);
            self.session.setRoute(route) catch |err| {
                const refused = self.sessionRefusal(err);
                if (std.mem.indexOf(u8, self.lastRefusal(), "effort_unsupported") != null) return error.EffortUnsupported;
                return refused;
            };
            self.gpa.free(self.provider);
            self.provider = provider;
        }
        if (selection.effort) |effort| try self.setEffort(effort);
    }

    pub fn setEffort(self: *Client, effort: ?[]const u8) Error!void {
        self.session.setReasoningEffort(effort) catch |err| return self.sessionRefusal(err);
    }

    fn sessionRefusal(self: *Client, err: abi_session.Error) Error {
        const text = self.session.lastRefusal();
        self.diagnostic_len = @min(text.len, self.diagnostic.len);
        @memcpy(self.diagnostic[0..self.diagnostic_len], text[0..self.diagnostic_len]);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Busy => error.Busy,
            else => error.Refused,
        };
    }

    fn call(self: *Client, arena: std.mem.Allocator, slot: wire.JsonRequestFnV1, request: []const u8) Error!std.json.Value {
        var result = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&result);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.session.api.bufferRelease()(&diagnostic);
        const status = slot(self.session.runtime, sdk.bytesView(request), &result, &diagnostic);
        self.last_status = status;
        self.diagnostic_len = 0;
        if (status != wire.STATUS_OK) {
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
        const bytes = if (result.ptr) |p| p[0..@intCast(result.len)] else return error.InvalidResult;
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidResult,
        };
        if (root != .object) return error.InvalidResult;
        return root;
    }
};

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn optionalString(value: std.json.Value, name: []const u8) ?[]const u8 {
    const found = field(value, name) orelse return null;
    return if (found == .string) found.string else null;
}

fn offerOf(value: std.json.Value) Error!Offer {
    return .{
        .provider = optionalString(value, "provider") orelse return error.InvalidResult,
        .model = optionalString(value, "model") orelse return error.InvalidResult,
        .protocol = optionalString(value, "protocol") orelse "",
        .endpoint = optionalString(value, "endpoint") orelse "",
    };
}
