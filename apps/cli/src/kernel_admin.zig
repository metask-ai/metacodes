const std = @import("std");
const kernel_auth = @import("kernel_auth.zig");

pub fn Client(comptime Refusal: type) type {
    return struct {
        pub fn Reply(comptime T: type) type {
            return union(enum) {
                ok: T,
                refused: Refusal,
                failed: []const u8,
            };
        }

        pub fn answered(comptime T: type, sent: kernel_auth.Error!kernel_auth.Answer) Reply(T) {
            var answer = sent catch |err| return .{ .failed = @errorName(err) };
            if (answer.ok()) return if (answer.decode(T)) |value| .{ .ok = value } else |err| .{ .failed = @errorName(err) };
            if (answer.decode(Refusal)) |refusal| return .{ .refused = refusal } else |_| {}
            return .{ .failed = answer.diagnostic };
        }
    };
}

pub const ConfigFailure = enum { lock_busy, revision_conflict, write_failed, config_invalid };

pub fn writeCause(kind: ConfigFailure, cause: ?[]const u8) []const u8 {
    return cause orelse switch (kind) {
        .lock_busy => "LockBusy",
        .revision_conflict => "RevisionConflict",
        .write_failed => "WriteFailed",
        .config_invalid => "InvalidDocument",
    };
}

pub fn reportProviderConfigFailure(kind: ConfigFailure, path: []const u8, cause: ?[]const u8, command: []const u8) u8 {
    switch (kind) {
        .config_invalid => std.debug.print("error: {s} is not a JSON object with a custom_providers object; nothing was written. `{s} --check-providers` says more.\n", .{ path, command }),
        .lock_busy, .revision_conflict, .write_failed => std.debug.print("error: {s} was not written ({s})\n", .{ path, writeCause(kind, cause) }),
    }
    return 1;
}

pub fn editFailure(kind: ?ConfigFailure, cause: ?[]const u8) []const u8 {
    if (kind) |failure| switch (failure) {
        .lock_busy => return "another process is writing it; try again",
        .revision_conflict => return "it changed since it was read; try again",
        .config_invalid => return if (std.mem.eql(u8, cause orelse "", "InvalidJson"))
            "it is not valid JSON; fix it first"
        else
            "it (or its \"mcpServers\") is not a JSON object; fix it first",
        .write_failed => {},
    };
    const name = cause orelse "";
    if (std.mem.eql(u8, name, "PathTooLong")) return "its path is too long";
    if (std.mem.eql(u8, name, "ReadFailed")) return "it could not be read";
    if (std.mem.eql(u8, name, "OutOfMemory")) return "out of memory";
    return "it could not be written";
}
