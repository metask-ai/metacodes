const std = @import("std");
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const command = @import("metacodes-teamwork").command;
const types = @import("metacodes-teamwork").types;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;

const SnapshotRequest = struct {
    run_id: []const u8,
};

pub fn snapshot(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(SnapshotRequest, arena, request_json, failure);
    const id = types.RunId.parse(request.run_id) catch
        return provider.invalid(failure, "invalid_run_id", &.{.{ .key = "run_id", .value = request.run_id }});
    const root = try auth.resolvedRoot(failure);
    const json = command.statusJson(arena, root, id) catch |err| return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.RunNotFound => provider.reject(failure, wire.STATUS_INVALID_ARGUMENT, "no teamwork run with this id under the state root", "run_not_found", &.{.{ .key = "run_id", .value = request.run_id }}),
        else => provider.reject(failure, wire.STATUS_CORE_ERROR, "the teamwork run's state cannot be read", "run_unreadable", &.{ .{ .key = "run_id", .value = request.run_id }, .{ .key = "cause", .value = @errorName(err) } }),
    };
    return allocator.dupe(u8, json) catch auth.outOfMemory(failure);
}
