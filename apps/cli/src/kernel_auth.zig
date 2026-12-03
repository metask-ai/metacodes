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

pub fn status(gpa: std.mem.Allocator) Error!Answer {
    const kernel = try started();
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().status()(kernel.runtime, &out, &diagnostic);
    return finish(gpa, kernel.api, code, &out, &diagnostic);
}

pub fn metaskSessionStored(answer: *const Answer) bool {
    if (!answer.ok()) return false;
    const session = lookup(answer.value, &.{ "metask", "session" }) orelse return false;
    return session == .object;
}

pub fn metaskSignedIn(gpa: std.mem.Allocator) bool {
    var answer = status(gpa) catch return false;
    defer answer.deinit();
    return metaskSessionStored(&answer);
}

fn statusAnswer(code: u32, json: []const u8) !Answer {
    var answer: Answer = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .code = code };
    errdefer answer.deinit();
    answer.value = try std.json.parseFromSliceLeaky(std.json.Value, answer.arena.allocator(), json, .{});
    return answer;
}

test "a Metask session in the status is a stored sign-in" {
    var answer = try statusAnswer(sdk.types.STATUS_OK,
        \\{"state_root":"/s","metask":{"session":{"path":"/s/oauth/metask.json","gateway":"https://gw.example","expires_at":1},
        \\"auth_file":{"path":"/s/auth.json","state":"stored","model":"glm-5","effort":"low","api_key":false,"browser_sign_in":false},
        \\"api_key_env":false},"providers":[]}
    );
    defer answer.deinit();
    try std.testing.expect(metaskSessionStored(&answer));
}

test "no Metask session, a key alone in auth.json, or a refused status is no stored sign-in" {
    var key_only = try statusAnswer(sdk.types.STATUS_OK,
        \\{"state_root":"/s","metask":{"session":null,
        \\"auth_file":{"path":"/s/auth.json","state":"stored","model":"glm-5","effort":null,"api_key":true,"browser_sign_in":false},
        \\"api_key_env":true},"providers":[]}
    );
    defer key_only.deinit();
    try std.testing.expect(!metaskSessionStored(&key_only));

    var refused = try statusAnswer(sdk.types.STATUS_INVALID_STATE,
        \\{"metask":{"session":{"path":"/s/oauth/metask.json","gateway":"https://gw.example","expires_at":1}}}
    );
    defer refused.deinit();
    try std.testing.expect(!metaskSessionStored(&refused));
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
