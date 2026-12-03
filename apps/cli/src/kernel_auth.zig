const std = @import("std");
const sdk = @import("agentcore-sdk");
const kernel_runtime = @import("kernel_runtime.zig");

pub fn Answer(comptime T: type) type {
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

pub const Error = error{RuntimeNotStarted} || sdk.DecodeError;

fn started() Error!kernel_runtime.Started {
    return kernel_runtime.started() orelse error.RuntimeNotStarted;
}

fn finish(comptime T: type, comptime decode: anytype, gpa: std.mem.Allocator, api: sdk.Api, code: u32, out: *sdk.types.OwnedBytesV1, diagnostic: *sdk.types.OwnedBytesV1) Error!Answer(T) {
    defer api.bufferRelease()(out);
    defer api.bufferRelease()(diagnostic);
    var answer: Answer(T) = .{ .arena = std.heap.ArenaAllocator.init(gpa), .code = code };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    if (diagnostic.ptr) |ptr| answer.diagnostic = try arena.dupe(u8, ptr[0..@intCast(diagnostic.len)]);
    if (out.ptr) |ptr| {
        answer.result = try decode(gpa, ptr[0..@intCast(out.len)]);
    }
    if (code == sdk.types.STATUS_OK and answer.result == null) return error.InvalidPayload;
    return answer;
}

fn request(gpa: std.mem.Allocator, value: anytype) Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{}) catch error.OutOfMemory;
}

pub fn logout(gpa: std.mem.Allocator, provider: []const u8) Error!Answer(sdk.AuthLogoutResult) {
    const kernel = try started();
    const body = try request(gpa, .{ .provider = provider });
    defer gpa.free(body);
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().logout()(kernel.runtime, sdk.bytesView(body), &out, &diagnostic);
    return finish(sdk.AuthLogoutResult, sdk.decodeAuthLogoutResult, gpa, kernel.api, code, &out, &diagnostic);
}

pub fn importTokenResponse(gpa: std.mem.Allocator, provider: []const u8, client_id: ?[]const u8, token_response: []const u8) Error!Answer(sdk.AuthImportResult) {
    const kernel = try started();
    const body = try request(gpa, .{ .provider = provider, .client_id = client_id });
    defer gpa.free(body);
    var out: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    var diagnostic: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
    const code = kernel.api.auth().importTokenResponse()(kernel.runtime, sdk.bytesView(body), sdk.bytesView(token_response), &out, &diagnostic);
    var answer = try finish(sdk.AuthImportResult, sdk.decodeAuthImportResult, gpa, kernel.api, code, &out, &diagnostic);
    errdefer answer.deinit();
    if (answer.result) |result| {
        if (answer.ok() != (result.value.outcome == .stored)) return error.InvalidPayload;
    }
    return answer;
}
