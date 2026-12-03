const std = @import("std");
const sdk = @import("agentcore-sdk");
const kernel_runtime = @import("kernel_runtime.zig");

pub const Answer = struct {
    arena: std.heap.ArenaAllocator,
    code: u32,
    value: std.json.Value = .null,
    diagnostic: []const u8 = "",

    pub fn deinit(self: *Answer) void {
        self.arena.deinit();
    }

    pub fn ok(self: *const Answer) bool {
        return self.code == sdk.types.STATUS_OK;
    }

    pub fn lacksStateRoot(self: *const Answer) bool {
        return self.code == sdk.types.STATUS_INVALID_STATE;
    }

    pub fn string(self: *const Answer, path: []const []const u8) ?[]const u8 {
        const found = lookup(self.value, path) orelse return null;
        return if (found == .string) found.string else null;
    }

    pub fn flag(self: *const Answer, path: []const []const u8) bool {
        const found = lookup(self.value, path) orelse return false;
        return found == .bool and found.bool;
    }
};

fn lookup(root: std.json.Value, path: []const []const u8) ?std.json.Value {
    var current = root;
    for (path) |key| {
        if (current != .object) return null;
        current = current.object.get(key) orelse return null;
    }
    return current;
}

pub const Error = error{ RuntimeNotStarted, OutOfMemory };

fn started() Error!kernel_runtime.Started {
    return kernel_runtime.started() orelse error.RuntimeNotStarted;
}

fn finish(gpa: std.mem.Allocator, api: sdk.Api, code: u32, out: *sdk.types.OwnedBytesV1, diagnostic: *sdk.types.OwnedBytesV1) Error!Answer {
    defer api.bufferRelease()(out);
    defer api.bufferRelease()(diagnostic);
    var answer: Answer = .{ .arena = std.heap.ArenaAllocator.init(gpa), .code = code };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    if (diagnostic.ptr) |ptr| answer.diagnostic = try arena.dupe(u8, ptr[0..@intCast(diagnostic.len)]);
    if (out.ptr) |ptr| {
        answer.value = std.json.parseFromSliceLeaky(std.json.Value, arena, ptr[0..@intCast(out.len)], .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        };
    }
    return answer;
}

fn request(gpa: std.mem.Allocator, value: anytype) Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{}) catch error.OutOfMemory;
}

pub fn logout(gpa: std.mem.Allocator, provider: []const u8) Error!Answer {
    const kernel = try started();
    const body = try request(gpa, .{ .provider = provider });
    defer gpa.free(body);
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().logout()(kernel.runtime, sdk.bytesView(body), &out, &diagnostic);
    return finish(gpa, kernel.api, code, &out, &diagnostic);
}

pub fn importTokenResponse(gpa: std.mem.Allocator, provider: []const u8, client_id: ?[]const u8, token_response: []const u8) Error!Answer {
    const kernel = try started();
    const body = try request(gpa, .{ .provider = provider, .client_id = client_id });
    defer gpa.free(body);
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().importTokenResponse()(kernel.runtime, sdk.bytesView(body), sdk.bytesView(token_response), &out, &diagnostic);
    return finish(gpa, kernel.api, code, &out, &diagnostic);
}
