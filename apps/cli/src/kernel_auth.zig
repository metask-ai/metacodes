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

    pub fn decode(self: *Answer, comptime T: type) error{ OutOfMemory, UnexpectedResult }!T {
        return std.json.parseFromValueLeaky(T, self.arena.allocator(), self.value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnexpectedResult,
        };
    }
};

pub const Error = error{ RuntimeNotStarted, UnexpectedResult } || sdk.DecodeError;

pub fn started() Error!kernel_runtime.Started {
    return kernel_runtime.started() orelse error.RuntimeNotStarted;
}

pub const Out = struct {
    result: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 },
    diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 },
};

pub fn finish(gpa: std.mem.Allocator, api: sdk.Api, code: u32, out: *Out) Error!Answer {
    defer api.bufferRelease()(&out.result);
    defer api.bufferRelease()(&out.diagnostic);
    var answer: Answer = .{ .arena = std.heap.ArenaAllocator.init(gpa), .code = code };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    if (out.diagnostic.ptr) |ptr| answer.diagnostic = try arena.dupe(u8, ptr[0..@intCast(out.diagnostic.len)]);
    if (out.result.ptr) |ptr| {
        answer.value = std.json.parseFromSliceLeaky(std.json.Value, arena, ptr[0..@intCast(out.result.len)], .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => .null,
        };
    }
    return answer;
}

pub fn encode(gpa: std.mem.Allocator, value: anytype) Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{}) catch error.OutOfMemory;
}

pub fn query(gpa: std.mem.Allocator, comptime slot: anytype) Error!Answer {
    const kernel = try started();
    var out: Out = .{};
    const code = slot(kernel.api)(kernel.runtime, &out.result, &out.diagnostic);
    return finish(gpa, kernel.api, code, &out);
}

pub fn call(gpa: std.mem.Allocator, comptime slot: anytype, body: anytype) Error!Answer {
    const kernel = try started();
    const bytes = try encode(gpa, body);
    defer gpa.free(bytes);
    var out: Out = .{};
    const code = slot(kernel.api)(kernel.runtime, sdk.bytesView(bytes), &out.result, &out.diagnostic);
    return finish(gpa, kernel.api, code, &out);
}

pub fn callKeyed(gpa: std.mem.Allocator, comptime slot: anytype, body: anytype, api_key: []const u8) Error!Answer {
    const kernel = try started();
    const bytes = try encode(gpa, body);
    defer gpa.free(bytes);
    var out: Out = .{};
    const code = slot(kernel.api)(kernel.runtime, sdk.bytesView(bytes), sdk.bytesView(api_key), &out.result, &out.diagnostic);
    return finish(gpa, kernel.api, code, &out);
}

pub fn status(gpa: std.mem.Allocator) Error!Answer {
    return query(gpa, struct {
        fn slot(api: sdk.Api) sdk.types.AuthStatusFnV1 {
            return api.auth().status();
        }
    }.slot);
}

pub fn metaskSessionStored(answer: *const Answer) bool {
    if (!answer.ok() or answer.value != .object) return false;
    const metask = answer.value.object.get("metask") orelse return false;
    if (metask != .object) return false;
    const session = metask.object.get("session") orelse return false;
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

pub fn TypedAnswer(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        code: u32,
        result: ?std.json.Parsed(T) = null,
        diagnostic: []const u8 = "",

        pub fn deinit(self: *@This()) void {
            if (self.result) |result| result.deinit();
            self.arena.deinit();
        }

        pub fn ok(self: *const @This()) bool {
            return self.code == sdk.types.STATUS_OK;
        }

        pub fn lacksStateRoot(self: *const @This()) bool {
            return self.code == sdk.types.STATUS_INVALID_STATE;
        }
    };
}

fn finishTyped(comptime T: type, comptime decode: anytype, gpa: std.mem.Allocator, api: sdk.Api, code: u32, out: *sdk.types.OwnedBytesV1, diagnostic: *sdk.types.OwnedBytesV1) Error!TypedAnswer(T) {
    defer api.bufferRelease()(out);
    defer api.bufferRelease()(diagnostic);
    var answer: TypedAnswer(T) = .{ .arena = std.heap.ArenaAllocator.init(gpa), .code = code };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    if (diagnostic.ptr) |ptr| answer.diagnostic = try arena.dupe(u8, ptr[0..@intCast(diagnostic.len)]);
    if (out.ptr) |ptr| {
        answer.result = try decode(gpa, ptr[0..@intCast(out.len)]);
    }
    if (code == sdk.types.STATUS_OK and answer.result == null) return error.InvalidPayload;
    return answer;
}

pub fn logout(gpa: std.mem.Allocator, provider: []const u8) Error!TypedAnswer(sdk.AuthLogoutResult) {
    const kernel = try started();
    const body = try encode(gpa, .{ .provider = provider });
    defer gpa.free(body);
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().logout()(kernel.runtime, sdk.bytesView(body), &out, &diagnostic);
    return finishTyped(sdk.AuthLogoutResult, sdk.decodeAuthLogoutResult, gpa, kernel.api, code, &out, &diagnostic);
}

pub fn importTokenResponse(gpa: std.mem.Allocator, provider: []const u8, client_id: ?[]const u8, token_response: []const u8) Error!TypedAnswer(sdk.AuthImportResult) {
    const kernel = try started();
    const body = try encode(gpa, .{ .provider = provider, .client_id = client_id });
    defer gpa.free(body);
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().importTokenResponse()(kernel.runtime, sdk.bytesView(body), sdk.bytesView(token_response), &out, &diagnostic);
    var answer = try finishTyped(sdk.AuthImportResult, sdk.decodeAuthImportResult, gpa, kernel.api, code, &out, &diagnostic);
    errdefer answer.deinit();
    if (answer.result) |result| {
        if (answer.ok() != (result.value.outcome == .stored)) return error.InvalidPayload;
    }
    return answer;
}

pub const Login = struct {
    api: sdk.Api,
    handle: *sdk.types.LoginHandle,

    pub const Begun = union(enum) { started: Login, refused: Answer };

    pub fn begin(gpa: std.mem.Allocator, body: anytype) Error!Begun {
        const kernel = try started();
        const bytes = try encode(gpa, body);
        defer gpa.free(bytes);
        var handle: ?*sdk.types.LoginHandle = null;
        var out: Out = .{};
        const code = kernel.api.auth().beginLogin()(kernel.runtime, sdk.bytesView(bytes), &handle, &out.diagnostic);
        if (handle) |login| if (code == sdk.types.STATUS_OK) return .{ .started = .{ .api = kernel.api, .handle = login } };
        return .{ .refused = try finish(gpa, kernel.api, code, &out) };
    }

    pub fn poll(self: Login, gpa: std.mem.Allocator) Error!Answer {
        var out: Out = .{};
        const code = self.api.auth().pollLogin()(self.handle, &out.result, &out.diagnostic);
        return finish(gpa, self.api, code, &out);
    }

    pub fn submit(self: Login, gpa: std.mem.Allocator, input: []const u8) Error!Answer {
        var out: Out = .{};
        const code = self.api.auth().submitLoginInput()(self.handle, sdk.bytesView(input), &out.diagnostic);
        return finish(gpa, self.api, code, &out);
    }

    pub fn complete(self: Login, gpa: std.mem.Allocator, body: anytype) Error!Answer {
        const bytes = try encode(gpa, body);
        defer gpa.free(bytes);
        return self.completeJson(gpa, bytes);
    }

    pub fn completeJson(self: Login, gpa: std.mem.Allocator, bytes: []const u8) Error!Answer {
        var out: Out = .{};
        const code = self.api.auth().completeLogin()(self.handle, sdk.bytesView(bytes), &out.result, &out.diagnostic);
        return finish(gpa, self.api, code, &out);
    }

    pub fn cancel(self: Login) void {
        var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
        _ = self.api.auth().cancelLogin()(self.handle, &diagnostic);
        self.api.bufferRelease()(&diagnostic);
    }

    pub fn release(self: Login) void {
        self.api.auth().releaseLogin()(self.handle);
    }
};
