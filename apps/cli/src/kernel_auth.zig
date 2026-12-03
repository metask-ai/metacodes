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

    pub fn decode(self: *Answer, comptime T: type) error{ OutOfMemory, UnexpectedResult }!T {
        return std.json.parseFromValueLeaky(T, self.arena.allocator(), self.value, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.UnexpectedResult,
        };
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

pub fn logout(gpa: std.mem.Allocator, provider: []const u8) Error!Answer {
    return call(gpa, struct {
        fn slot(api: sdk.Api) sdk.types.AuthLogoutFnV1 {
            return api.auth().logout();
        }
    }.slot, .{ .provider = provider });
}

pub fn importTokenResponse(gpa: std.mem.Allocator, provider: []const u8, client_id: ?[]const u8, token_response: []const u8) Error!Answer {
    const kernel = try started();
    const body = try encode(gpa, .{ .provider = provider, .client_id = client_id });
    defer gpa.free(body);
    var out: Out = .{};
    const code = kernel.api.auth().importTokenResponse()(kernel.runtime, sdk.bytesView(body), sdk.bytesView(token_response), &out.result, &out.diagnostic);
    return finish(gpa, kernel.api, code, &out);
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
