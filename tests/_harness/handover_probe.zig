const std = @import("std");
const platform = @import("platform");
const process = platform.process;
const pfs = platform.fs;

const Mode = enum { handover, spawner, sleeper, relay };
const Ending = enum { exit, linger };

const SLEEP_MS: u64 = 120_000;
const POLL_MS: u64 = 20;
const READY_POLLS: usize = 1_000;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = try std.process.Args.iterateAllocator(init.minimal.args, arena);
    _ = args.next();
    const mode = std.meta.stringToEnum(Mode, args.next() orelse return error.MissingMode) orelse return error.UnknownMode;
    const dir = try arena.dupeZ(u8, args.next() orelse return error.MissingDirectory);
    const last = args.next() orelse return error.MissingArgument;
    var self_buf: [std.fs.max_path_bytes]u8 = undefined;
    const self = try arena.dupeZ(u8, platform.paths.selfExePath(&self_buf) orelse return error.NoSelfPath);
    switch (mode) {
        .handover => {
            _ = std.meta.stringToEnum(Ending, last) orelse return error.UnknownEnding;
            const argv = [_:null]?[*:0]const u8{ self, "spawner", dir, try arena.dupeZ(u8, last), null };
            return process.execReplacing(&argv);
        },
        .spawner => {
            const ending = std.meta.stringToEnum(Ending, last) orelse return error.UnknownEnding;
            const log_fd = pfs.open(platform.paths.null_device, .{ .ACCMODE = .WRONLY }, 0);
            if (log_fd < 0) return error.OpenNulFailed;
            const service = [_:null]?[*:0]const u8{ self, "sleeper", dir, "service", null };
            try process.spawnService(&service, log_fd);
            const child = [_:null]?[*:0]const u8{ self, "sleeper", dir, "child", null };
            _ = try process.spawnToFiles(&child, log_fd, log_fd, null);
            try awaitRecord(arena, dir, "service");
            try awaitRecord(arena, dir, "child");
            try record(arena, dir, "spawner");
            if (ending == .linger) platform.sync.sleepMs(SLEEP_MS);
        },
        .relay => {
            const left = try std.fmt.parseInt(usize, last, 10);
            if (!pfs.writeAll(1, try std.fmt.allocPrint(arena, "relay {d}\n", .{left}))) return error.OutputLost;
            if (left == 0) return;
            const argv = [_:null]?[*:0]const u8{ self, "relay", dir, try std.fmt.allocPrintSentinel(arena, "{d}", .{left - 1}, 0), null };
            return process.execReplacing(&argv);
        },
        .sleeper => {
            try record(arena, dir, last);
            platform.sync.sleepMs(SLEEP_MS);
        },
    }
}

fn record(arena: std.mem.Allocator, dir: []const u8, name: []const u8) !void {
    const partial = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.pid.partial", .{ dir, name }, 0);
    const final = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.pid", .{ dir, name }, 0);
    const fd = pfs.open(partial.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    if (fd < 0) return error.RecordOpenFailed;
    const written = pfs.writeAll(fd, try std.fmt.allocPrint(arena, "{d}", .{process.currentPid()}));
    pfs.close(fd);
    if (!written) return error.RecordWriteFailed;
    if (pfs.renameReplace(partial.ptr, final.ptr) != 0) return error.RecordRenameFailed;
}

fn awaitRecord(arena: std.mem.Allocator, dir: []const u8, name: []const u8) !void {
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.pid", .{ dir, name }, 0);
    var polls: usize = 0;
    while (!pfs.exists(path.ptr)) : (polls += 1) {
        if (polls == READY_POLLS) return error.RecordTimedOut;
        platform.sync.sleepMs(POLL_MS);
    }
}
