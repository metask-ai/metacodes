//! Native filesystem executor. The agent stays outside the OS sandbox; each
//! open (and Write's mkdir -p) and each ApplyPatch removal runs in a tiny confined process. SCM_RIGHTS
//! transfers that exact open file description back for existing fd-based
//! read_state, exact recovery, mutation observations, and rendering.
const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform");
const pfs = platform.fs;
const log = @import("metacodes-base").util.log;
const exec = @import("metacodes-guard").sandbox.exec;
const protocol = @import("metacodes-guard").sandbox.filesystem_helper;
const WriteScope = @import("metacodes-guard").sandbox.config.WriteScope;
const rule_spec = @import("metacodes-guard").permission.rule_spec;
const decision = @import("metacodes-guard").permission.decision;
const settings_mod = @import("metacodes-guard").permission.settings;
const common = @import("metacodes-guard").tools.common;
const path_mod = @import("metacodes-base").util.path;
const util_json = @import("metacodes-base").util.json;
const file_target = @import("../tools/file_target.zig");
const WriteBinding = @import("../tools/context.zig").WriteBinding;
const BoundPath = @import("../tools/context.zig").BoundPath;
const ToolContext = @import("../tools/context.zig").ToolContext;
const read_state = @import("../core/read_state.zig");

pub fn enabled(ctx: *const ToolContext) bool {
    return if (ctx.sandbox) |sb| sb.enabled else false;
}

/// Filesystem tools have no excluded-command or unsandboxed escape hatch.
/// An explicitly enabled sandbox must produce a wrapper on every platform.
pub fn wrap(ctx: *const ToolContext, command: []const u8) !exec.WrappedCommand {
    return wrapWithin(ctx, command, .workspace);
}

fn wrapWithin(ctx: *const ToolContext, command: []const u8, scope: WriteScope) !exec.WrappedCommand {
    var strict = (ctx.sandbox orelse return error.SandboxUnavailable).*;
    strict.fail_if_unavailable = true;
    strict.excluded_commands = &.{};
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (ctx.cwd_abs.len != 0) ctx.cwd_abs else pfs.getCwd(&cwd_buf) orelse return error.SandboxUnavailable;
    const result = exec.wrapCommand(ctx.allocator, command, .{
        .cwd = cwd,
        .home = ctx.home_dir,
        .sandbox = &strict,
        .additional_dirs = ctx.additional_dirs,
        .write_scope = scope,
    }) catch |err| {
        var why_arena = std.heap.ArenaAllocator.init(ctx.allocator);
        defer why_arena.deinit();
        if (exec.describeFailure(why_arena.allocator(), &strict, err)) |why| common.setErrorDetail(ctx.error_detail, ctx.allocator, "{s}", .{why});
        return err;
    };
    return switch (result) {
        .wrapped => |wrapped| wrapped,
        .unavailable, .passthrough => {
            common.setErrorDetail(ctx.error_detail, ctx.allocator, "{s}", .{exec.refusalReason()});
            return error.SandboxUnavailable;
        },
    };
}

/// Shell serialization is only for the existing sandbox wrapper's command
/// interface. Every argument is quoted independently, including executable
/// paths; request paths and flags travel over IPC, never in shell source.
pub fn wrapArgv(ctx: *const ToolContext, argv: []const ?[*:0]const u8) !?SearchCommand {
    return wrapArgvWithin(ctx, argv, .workspace);
}

pub fn wrapArgvWithin(ctx: *const ToolContext, argv: []const ?[*:0]const u8, scope: WriteScope) !?SearchCommand {
    if (!enabled(ctx)) return null;
    var command: std.ArrayList(u8) = .empty;
    defer command.deinit(ctx.allocator);
    try command.appendSlice(ctx.allocator, "exec");
    for (argv, 0..) |maybe, i| {
        const arg = maybe orelse break;
        const raw = std.mem.span(arg);
        // Development ripgrep can be a repo-relative bundled binary. The
        // sandbox changes cwd, so freeze its executable path before wrapping.
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const absolute = if (i == 0 and !std.fs.path.isAbsolute(raw))
            try std.fs.path.resolve(ctx.allocator, &.{ pfs.getCwd(&cwd_buf) orelse return error.SandboxUnavailable, raw })
        else
            null;
        defer if (absolute) |path| ctx.allocator.free(path);
        const value = absolute orelse raw;
        const quoted = try shellQuote(ctx.allocator, value);
        defer ctx.allocator.free(quoted);
        try command.append(ctx.allocator, ' ');
        try command.appendSlice(ctx.allocator, quoted);
    }
    var wrapped = try wrapWithin(ctx, command.items, scope);
    errdefer wrapped.deinit();
    const result = try ctx.allocator.alloc(?[*:0]const u8, wrapped.argv.len + 1);
    @memset(result, null);
    errdefer {
        for (result) |arg| if (arg) |z| ctx.allocator.free(std.mem.span(z));
        ctx.allocator.free(result);
    }
    for (wrapped.argv, 0..) |arg, i| result[i] = (try ctx.allocator.dupeZ(u8, arg)).ptr;
    return .{ .wrapped = wrapped, .argv = result, .allocator = ctx.allocator };
}

pub fn repositoryPrograms(ctx: *const ToolContext) error{OutOfMemory}!@import("metacodes-base").util.controller_git.RepositoryPrograms {
    if (!enabled(ctx)) return .configured;
    try exec.noteWritable(ctx.sandbox.?, ctx.cwd_abs, ctx.home_dir, ctx.additional_dirs);
    return .disabled;
}

pub fn wrapGit(ctx: *const ToolContext, repo: []const u8, writable: []const []const u8, argv: []const ?[*:0]const u8) !?SearchCommand {
    if (!enabled(ctx)) return null;
    const allocator = ctx.allocator;
    const git_dir = exec.repositoryGitDir(allocator, repo);
    defer if (git_dir) |dir| allocator.free(dir);
    const own: []const []const u8 = if (git_dir) |*dir| dir[0..1] else &.{};
    const dirs = try std.mem.concat(allocator, []const u8, &.{ ctx.additional_dirs, writable, own });
    defer allocator.free(dirs);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var settings = ctx.sandbox.?.*;
    const hidden = try arena.alloc([]const u8, settings.deny_read.len);
    for (hidden, settings.deny_read) |*slot, path| {
        const from_home = std.mem.eql(u8, path, "~") or std.mem.startsWith(u8, path, "~/");
        slot.* = if (from_home or std.fs.path.isAbsolute(path) or ctx.cwd_abs.len == 0) path else try std.fs.path.resolve(arena, &.{ ctx.cwd_abs, path });
    }
    settings.deny_read = hidden;
    var scoped = ctx.*;
    scoped.sandbox = &settings;
    scoped.cwd_abs = repo;
    scoped.additional_dirs = dirs;
    return wrapArgv(&scoped, argv);
}

pub const SearchCommand = struct {
    wrapped: exec.WrappedCommand,
    argv: []?[*:0]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *SearchCommand) void {
        for (self.argv) |arg| if (arg) |z| self.allocator.free(std.mem.span(z));
        self.allocator.free(self.argv);
        self.wrapped.deinit();
    }
};

/// Only a host environment override, or the installed copy beside the loaded
/// AgentCore library, beside the physical executable, or in
/// `<library dir>/../bin`, can select this security-sensitive executable.
/// No PATH/config.
pub fn helperPath(allocator: std.mem.Allocator) ![]u8 {
    const env = try platform.paths.environment(allocator);
    defer {
        for (env) |entry| allocator.free(entry);
        allocator.free(env);
    }
    for (env) |entry| {
        const prefix = "METACODES_SANDBOX_HELPER=";
        if (!std.mem.startsWith(u8, entry, prefix)) continue;
        const value = entry[prefix.len..];
        if (!std.fs.path.isAbsolute(value)) return error.SandboxHelperUnavailable;
        return allocator.dupe(u8, value);
    }
    var library_buf: [std.fs.max_path_bytes]u8 = undefined;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return installedHelper(
        allocator,
        platform.paths.selfLibraryRealPath(&library_buf),
        platform.paths.selfExeRealPath(&exe_buf),
    );
}

const HELPER_NAME = "metacodes-fs-helper";

fn installedHelper(allocator: std.mem.Allocator, library: ?[]const u8, executable: ?[]const u8) error{ OutOfMemory, SandboxHelperUnavailable }![]u8 {
    const library_dir = if (library) |path| std.fs.path.dirname(path) else null;
    const executable_dir = if (executable) |path| std.fs.path.dirname(path) else null;
    const bundle_root = if (library_dir) |dir| std.fs.path.dirname(dir) else null;
    const Place = struct { dir: ?[]const u8, sub_path: []const u8 };
    const places = [_]Place{
        .{ .dir = library_dir, .sub_path = HELPER_NAME },
        .{ .dir = executable_dir, .sub_path = HELPER_NAME },
        .{ .dir = bundle_root, .sub_path = "bin" ++ std.fs.path.sep_str ++ HELPER_NAME },
    };
    for (places) |place| {
        const dir = place.dir orelse continue;
        const candidate = try std.fs.path.joinZ(allocator, &.{ dir, place.sub_path });
        defer allocator.free(candidate);
        if (pfs.exists(candidate.ptr)) return allocator.dupe(u8, candidate);
    }
    return error.SandboxHelperUnavailable;
}

pub fn openForWrite(
    ctx: *const ToolContext,
    tool_name: []const u8,
    path: []const u8,
    flags: pfs.O,
    mode: c_uint,
    mkdir_parents: bool,
) anyerror!pfs.Fd {
    if (enabled(ctx)) return open(ctx, path, flags, mode, mkdir_parents);
    const allocator = ctx.allocator;
    const absolute = try absolutePath(ctx, allocator, path);
    defer allocator.free(absolute);
    if (flags.NOFOLLOW) {
        const absolute_z = try allocator.dupeZ(u8, absolute);
        defer allocator.free(absolute_z);
        if (pfs.pathKindNoFollow(absolute_z.ptr) == .other) return refuse(ctx, "writing '{s}' refused: it is a link or a directory, not a regular file.", path);
    }
    const before = try resolvePhysical(allocator, absolute, true);
    defer if (before) |physical| allocator.free(physical);
    try expectBound(ctx, path, absolute, true, before);
    const physical = before orelse return refuse(ctx, "writing '{s}' refused: the file system reports no drive, volume or device path for its target, or it is a symbolic link whose target does not exist.", path);
    if (ctx.write_binding == .none and !std.mem.eql(u8, physical, absolute)) try recheckPathRules(ctx, tool_name, path, physical);
    if (mkdir_parents) {
        const parents_on = if (pfs.volumeNameForm(physical) == .dos) physical else absolute;
        try @import("metacodes-base").util.fs.mkdirParentsOf(parents_on);
        const mkdir_errno = pfs.lastErrno();
        const after = try resolvePhysical(allocator, absolute, true);
        defer if (after) |again| allocator.free(again);
        if (after == null or !std.mem.eql(u8, after.?, physical)) return refuse(ctx, "writing '{s}' refused: a directory or link on its path changed while it was being opened.", path);
        if (!try parentExists(allocator, parents_on)) {
            if (pfs.errnoTag(mkdir_errno)) |tag| pfs.setErrno(tag);
            return error.MkdirFailed;
        }
    }
    const fd = pfs.openWithoutLinks(physical, pfs.nonBlocking(flags), mode) catch |err| switch (err) {
        error.PathChanged => return refuse(ctx, "writing '{s}' refused: a directory or link on its path changed while it was being opened.", path),
        error.OpenFailed => {
            const failed = pfs.lastErrno();
            defer if (pfs.errnoTag(failed)) |tag| pfs.setErrno(tag);
            const physical_z = try allocator.dupeZ(u8, physical);
            defer allocator.free(physical_z);
            if (pfs.specialFileAt(physical_z.ptr)) |kind| return refuseSpecial(ctx, path, kind);
            return error.OpenFailed;
        },
    };
    return switch (pfs.settleOpened(fd)) {
        .file => |file| file,
        .special => |kind| refuseSpecial(ctx, path, kind),
    };
}

pub fn openRead(ctx: *const ToolContext, path: []const u8) anyerror!pfs.Fd {
    if (enabled(ctx)) return open(ctx, path, .{ .ACCMODE = .RDONLY }, 0, false);
    const absolute = try absolutePath(ctx, ctx.allocator, path);
    defer ctx.allocator.free(absolute);
    return switch (try pfs.openForReading(absolute)) {
        .file => |fd| fd,
        .special => |kind| refuseSpecial(ctx, path, kind),
    };
}

pub fn openReadForWrite(ctx: *const ToolContext, path: []const u8) anyerror!pfs.Fd {
    if (enabled(ctx)) return requestWithPolicy(ctx, path, .{ .open = .{ .flags = .{ .ACCMODE = .RDONLY }, .mode = 0, .mkdir_parents = false } }, true);
    const absolute = try absolutePath(ctx, ctx.allocator, path);
    defer ctx.allocator.free(absolute);
    if (absolute.len >= std.fs.max_path_bytes) return refusePathTooLong(ctx, absolute, absolute.len, std.fs.max_path_bytes - 1);
    return switch (try pfs.openForReading(absolute)) {
        .file => |fd| blk: {
            if (pfs.fileInfo(fd)) |info| {
                if (info.is_dir) {
                    _ = pfs.close(fd);
                    return refuseDirectory(ctx, path, false);
                }
            } else |_| {}
            break :blk fd;
        },
        .special => |kind| refuseSpecial(ctx, path, kind),
    };
}

pub fn expectRegularOrMissing(ctx: *const ToolContext, path: []const u8) anyerror!void {
    if (enabled(ctx)) return;
    const absolute = try absolutePath(ctx, ctx.allocator, path);
    defer ctx.allocator.free(absolute);
    if (absolute.len >= std.fs.max_path_bytes) return refusePathTooLong(ctx, absolute, absolute.len, std.fs.max_path_bytes - 1);
    const absolute_z = try ctx.allocator.dupeZ(u8, absolute);
    defer ctx.allocator.free(absolute_z);
    if (pfs.statMode(absolute_z.ptr, true)) |mode| {
        if (pfs.isDirMode(mode)) return refuseDirectory(ctx, path, false);
    }
    if (pfs.specialFileAt(absolute_z.ptr)) |kind| return refuseSpecial(ctx, path, kind);
}

pub fn checkPathLength(ctx: *const ToolContext, path: []const u8) error{ OutOfMemory, WriteError, PathTooLong }!void {
    const absolute = absolutePath(ctx, ctx.allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.WriteError,
    };
    defer ctx.allocator.free(absolute);
    if (absolute.len >= std.fs.max_path_bytes) return refusePathTooLong(ctx, absolute, absolute.len, std.fs.max_path_bytes - 1);
}

pub const max_error_path_bytes: usize = 256;

pub fn truncatePathForError(path: []const u8, buf: *[max_error_path_bytes + 3]u8) []const u8 {
    if (path.len <= max_error_path_bytes) return path;
    @memcpy(buf[0..max_error_path_bytes], path[0..max_error_path_bytes]);
    @memcpy(buf[max_error_path_bytes .. max_error_path_bytes + 3], "...");
    return buf[0 .. max_error_path_bytes + 3];
}

fn replaceDetail(ctx: *const ToolContext, next: ?[]const u8) void {
    const slot = ctx.error_detail orelse {
        if (next) |bytes| ctx.allocator.free(bytes);
        return;
    };
    if (slot.*) |previous| ctx.allocator.free(previous);
    slot.* = next;
}

pub fn refuseDirectory(ctx: *const ToolContext, path: []const u8, is_read: bool) error{IsADirectory} {
    var trunc_buf: [max_error_path_bytes + 3]u8 = undefined;
    const shown = truncatePathForError(path, &trunc_buf);
    if (ctx.error_detail != null) {
        const msg = if (is_read)
            std.fmt.allocPrint(ctx.allocator, "'{s}' is a directory, not a file: list it, then Read a file in it.", .{shown}) catch null
        else
            std.fmt.allocPrint(ctx.allocator, "'{s}' is a directory, not a file: pass the path of a file in it.", .{shown}) catch null;
        replaceDetail(ctx, msg);
    }
    return error.IsADirectory;
}

pub fn refusePathTooLong(ctx: *const ToolContext, path: []const u8, len: usize, max: usize) error{PathTooLong} {
    var trunc_buf: [max_error_path_bytes + 3]u8 = undefined;
    const shown = truncatePathForError(path, &trunc_buf);
    if (ctx.error_detail != null) {
        const msg = std.fmt.allocPrint(
            ctx.allocator,
            "path is too long ({d} bytes, max {d}) for '{s}': shorten directory/file names or use a shallower directory.",
            .{ len, max, shown },
        ) catch null;
        replaceDetail(ctx, msg);
    }
    return error.PathTooLong;
}

pub fn refuseNameTooLong(ctx: *const ToolContext, path: []const u8) error{NameTooLong} {
    var trunc_buf: [max_error_path_bytes + 3]u8 = undefined;
    const shown = truncatePathForError(path, &trunc_buf);
    if (ctx.error_detail != null) {
        const msg = std.fmt.allocPrint(
            ctx.allocator,
            "a file or directory name in '{s}' is too long (ENAMETOOLONG): use a shorter name.",
            .{shown},
        ) catch null;
        replaceDetail(ctx, msg);
    }
    return error.NameTooLong;
}

pub fn formatWriteErrnoDetail(ctx: *const ToolContext, path: []const u8, errno_raw: c_int) bool {
    const tag = pfs.errnoTag(errno_raw) orelse return false;
    var trunc_buf: [max_error_path_bytes + 3]u8 = undefined;
    const shown = truncatePathForError(path, &trunc_buf);
    if (ctx.error_detail == null) return tag == .NOSPC or tag == dquot or tag == .NAMETOOLONG or tag == .ISDIR;
    const msg = if (tag == .NOSPC)
        std.fmt.allocPrint(ctx.allocator, "disk is full writing '{s}' (ENOSPC): free disk space or write to a different filesystem.", .{shown}) catch null
    else if (tag == dquot)
        std.fmt.allocPrint(ctx.allocator, "disk quota exceeded writing '{s}' (EDQUOT): free space or write to a different filesystem.", .{shown}) catch null
    else if (tag == .NAMETOOLONG)
        std.fmt.allocPrint(ctx.allocator, "a file or directory name in '{s}' is too long (ENAMETOOLONG): use a shorter name.", .{shown}) catch null
    else if (tag == .ISDIR)
        std.fmt.allocPrint(ctx.allocator, "'{s}' is a directory, not a file: pass the path of a file in it.", .{shown}) catch null
    else
        return false;
    replaceDetail(ctx, msg);
    return true;
}

fn isAllowlistedIoErrno(errno_raw: c_int) ?std.c.E {
    const tag = pfs.errnoTag(errno_raw) orelse return null;
    return if (tag == .NOSPC or tag == dquot or tag == .ISDIR or tag == .NAMETOOLONG) tag else null;
}

fn operationAllowedByPolicy(ctx: *const ToolContext, absolute: []const u8, is_write: bool) error{OutOfMemory}!bool {
    const sb = ctx.sandbox orelse return false;
    if (!sb.enabled) return true;
    var denied = try ReadDenied.init(ctx.allocator, ctx);
    defer denied.deinit();
    if (denied.covers(absolute)) return false;
    const abs_phys = try resolvePhysical(ctx.allocator, absolute, true);
    defer if (abs_phys) |phys| ctx.allocator.free(phys);
    if (abs_phys) |phys| {
        if (denied.covers(phys)) return false;
    }
    if (!is_write) return true;
    const target_phys = abs_phys orelse return false;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = if (ctx.cwd_abs.len != 0) ctx.cwd_abs else pfs.getCwd(&cwd_buf) orelse "";
    if (cwd.len > 0) {
        const cwd_phys = try resolvePhysical(ctx.allocator, cwd, true);
        defer if (cwd_phys) |rp| ctx.allocator.free(rp);
        if (ReadDenied.within(cwd, target_phys)) return true;
        if (cwd_phys) |rp| {
            if (ReadDenied.within(rp, target_phys)) return true;
        }
    }
    for (ctx.additional_dirs) |dir| {
        if (dir.len == 0) continue;
        const dir_phys = try resolvePhysical(ctx.allocator, dir, true);
        defer if (dir_phys) |rp| ctx.allocator.free(rp);
        if (ReadDenied.within(dir, target_phys)) return true;
        if (dir_phys) |rp| {
            if (ReadDenied.within(rp, target_phys)) return true;
        }
    }
    return false;
}

fn handleSandboxAccessDenied(
    ctx: *const ToolContext,
    absolute: []const u8,
    is_write: bool,
    raw_errno: c_int,
    refused_with: ?*c_int,
) anyerror {
    if (isAllowlistedIoErrno(raw_errno)) |tag| {
        if (try operationAllowedByPolicy(ctx, absolute, is_write)) {
            if (tag == .ISDIR) return refuseDirectory(ctx, absolute, !is_write);
            if (tag == .NAMETOOLONG) return refuseNameTooLong(ctx, absolute);
            if (formatWriteErrnoDetail(ctx, absolute, raw_errno)) return error.WriteError;
        }
        if (refused_with) |slot| slot.* = @intFromEnum(std.c.E.ACCES);
        pfs.setErrno(.ACCES);
    }
    return error.SandboxAccessDenied;
}

pub fn checkOpenError(ctx: *const ToolContext, path: []const u8, err: anyerror, is_read: bool) anyerror {
    if (err == error.NotRegularFile or err == error.IsADirectory or err == error.PathTooLong or err == error.NameTooLong) return err;
    if (err == error.SandboxAccessDenied) return err;
    if (pfs.lastErrnoIs(.NAMETOOLONG)) return refuseNameTooLong(ctx, path);
    if (pfs.lastErrnoIs(.ISDIR)) return refuseDirectory(ctx, path, is_read);
    return err;
}

pub fn refuseSpecial(ctx: *const ToolContext, path: []const u8, kind: pfs.SpecialFile) error{NotRegularFile} {
    if (ctx.error_detail != null) {
        const msg = std.fmt.allocPrint(
            ctx.allocator,
            "'{s}' is a {s}, not a regular file. File tools only read and write regular files; opening this one could wait forever or never reach an end.",
            .{ path, kind.label() },
        ) catch null;
        replaceDetail(ctx, msg);
    }
    return error.NotRegularFile;
}

pub fn openForReplace(
    ctx: *const ToolContext,
    tool_name: []const u8,
    path: []const u8,
    flags: pfs.O,
    mode: c_uint,
    mkdir_parents: bool,
) anyerror!pfs.Fd {
    var read_write = flags;
    read_write.ACCMODE = .RDWR;
    read_write.TRUNC = false;
    return openForWrite(ctx, tool_name, path, read_write, mode, mkdir_parents) catch |err| {
        if (err != error.OpenFailed and err != error.SandboxAccessDenied) return err;
        const mode_bits_may_refuse = pfs.lastErrnoIs(.ACCES) or (!enabled(ctx) and pfs.lastErrnoIs(.PERM));
        if (!mode_bits_may_refuse) return err;
        var write_only = read_write;
        write_only.ACCMODE = .WRONLY;
        return openForWrite(ctx, tool_name, path, write_only, mode, mkdir_parents);
    };
}

pub const WritePhase = enum { extend, overwrite, restore };

pub var write_faults_for_test: std.EnumSet(WritePhase) = .initEmpty();
pub var sync_failures_for_test: u8 = 0;
pub var sync_errno_for_test: std.c.E = .NOSPC;

pub fn replaceContents(ctx: *const ToolContext, path: []const u8, fd: pfs.Fd, content: []const u8) error{ OutOfMemory, WriteError }!void {
    const info = pfs.fileInfo(fd) catch return error.WriteError;
    const old_len = std.math.cast(usize, info.size) orelse return error.WriteError;
    const kept = @min(old_len, content.len);
    const original = try readFront(ctx.allocator, fd, kept);
    defer if (original) |bytes| ctx.allocator.free(bytes);

    if (content.len > old_len) {
        var appended: usize = 0;
        writeAt(fd, old_len, content[old_len..], .extend, &appended) catch {
            const errno_raw = pfs.lastErrno();
            const prefix = writeSpacePrefix(errno_raw);
            const suffix = writeSpaceSuffix(errno_raw);
            if (pfs.setSize(fd, old_len)) |_| {
                setWriteDetail(ctx, "{s}'{s}' failed (errno {d}, {s}) before any of its existing bytes changed; the file was left as it was.{s}", .{ prefix, path, errno_raw, pfs.errnoName(errno_raw), suffix });
            } else |_| {
                setWriteDetail(ctx, "{s}'{s}' failed (errno {d}, {s}) before any of its existing bytes changed, but the file could not be cut back to its old length, so it may end with part of the new content.{s}", .{ prefix, path, errno_raw, pfs.errnoName(errno_raw), suffix });
            }
            return error.WriteError;
        };
    }
    var overwritten: usize = 0;
    writeAt(fd, 0, content[0..kept], .overwrite, &overwritten) catch return restoreOriginal(ctx, path, fd, original, overwritten, old_len, pfs.lastErrno());
    if (old_len > 0) flush(fd) catch return restoreOriginal(ctx, path, fd, original, kept, old_len, pfs.lastErrno());
    if (content.len < old_len) {
        pfs.setSize(fd, content.len) catch return restoreOriginal(ctx, path, fd, original, kept, old_len, pfs.lastErrno());
        flush(fd) catch {
            const errno_raw = pfs.lastErrno();
            const prefix = writeSpacePrefix(errno_raw);
            const suffix = writeSpaceSuffix(errno_raw);
            setWriteDetail(ctx, "{s}'{s}': the new content was stored, but cutting the file to its new length could not be confirmed (errno {d}, {s}), so it may still end with part of its old content.{s}", .{ prefix, path, errno_raw, pfs.errnoName(errno_raw), suffix });
            return error.WriteError;
        };
    }
}

fn flush(fd: pfs.Fd) error{WriteError}!void {
    const errno_raw = syncErrno(fd) orelse return;
    const tag = pfs.errnoTag(errno_raw) orelse return;
    if (tag != .NOSPC and tag != .IO and tag != dquot) return;
    pfs.setErrno(tag);
    return error.WriteError;
}

const dquot: std.c.E = if (@hasField(std.c.E, "DQUOT")) .DQUOT else .NOSPC;

fn syncErrno(fd: pfs.Fd) ?c_int {
    if (builtin.is_test and sync_failures_for_test != 0) {
        const fail = sync_failures_for_test & 1 != 0;
        sync_failures_for_test >>= 1;
        if (fail) return @intFromEnum(sync_errno_for_test);
    }
    if (comptime builtin.os.tag == .windows) return null;
    while (std.c.fsync(fd) != 0) {
        if (!pfs.lastErrnoIs(.INTR)) return pfs.lastErrno();
    }
    return null;
}

fn readFront(allocator: std.mem.Allocator, fd: pfs.Fd, len: usize) error{OutOfMemory}!?[]u8 {
    const bytes = try allocator.alloc(u8, len);
    if (readExact(fd, bytes)) return bytes;
    allocator.free(bytes);
    return null;
}

fn readExact(fd: pfs.Fd, buf: []u8) bool {
    if (pfs.lseek(fd, 0, .set) != 0) return false;
    var filled: usize = 0;
    while (filled < buf.len) {
        const n = pfs.read(fd, buf[filled..]);
        if (n < 0 and builtin.os.tag != .windows and pfs.lastErrnoIs(.INTR)) continue;
        if (n <= 0) return false;
        filled += @intCast(n);
    }
    return true;
}

fn writeAt(fd: pfs.Fd, offset: usize, bytes: []const u8, phase: WritePhase, written: *usize) error{WriteError}!void {
    if (pfs.lseek(fd, @intCast(offset), .set) != @as(i64, @intCast(offset))) return error.WriteError;
    const limit = if (builtin.is_test and write_faults_for_test.contains(phase)) bytes.len / 2 else bytes.len;
    while (written.* < limit) {
        const n = pfs.write(fd, bytes[written.*..limit]);
        if (n < 0 and builtin.os.tag != .windows and pfs.lastErrnoIs(.INTR)) continue;
        if (n <= 0) return error.WriteError;
        written.* += @intCast(n);
    }
    if (limit < bytes.len) {
        pfs.setErrno(.NOSPC);
        return error.WriteError;
    }
}

fn writeSpacePrefix(errno_raw: c_int) []const u8 {
    const tag = pfs.errnoTag(errno_raw) orelse return "writing ";
    if (tag == .NOSPC) return "disk is full writing ";
    if (tag == dquot) return "disk quota exceeded writing ";
    return "writing ";
}

fn writeSpaceSuffix(errno_raw: c_int) []const u8 {
    const tag = pfs.errnoTag(errno_raw) orelse return "";
    if (tag == .NOSPC) return " Free disk space or write to a different filesystem.";
    if (tag == dquot) return " Free space or write to a different filesystem.";
    return "";
}

fn restoreOriginal(
    ctx: *const ToolContext,
    path: []const u8,
    fd: pfs.Fd,
    original: ?[]const u8,
    changed: usize,
    old_len: usize,
    errno_raw: c_int,
) error{ OutOfMemory, WriteError } {
    const errno_name = pfs.errnoName(errno_raw);
    const prefix = writeSpacePrefix(errno_raw);
    const suffix = writeSpaceSuffix(errno_raw);
    const bytes = original orelse {
        setWriteDetail(ctx, "{s}'{s}' failed partway (errno {d}, {s}) and its original content could not be read back, so the file may hold part of the new content.{s}", .{ prefix, path, errno_raw, errno_name, suffix });
        return error.WriteError;
    };
    var restored: usize = 0;
    if (writeAt(fd, 0, bytes[0..changed], .restore, &restored)) |_| {
        if (pfs.setSize(fd, old_len)) |_| {
            if (flush(fd)) |_| {
                setWriteDetail(ctx, "{s}'{s}' failed partway (errno {d}, {s}); its original content was written back, so the file is unchanged.{s}", .{ prefix, path, errno_raw, errno_name, suffix });
                return error.WriteError;
            } else |_| {}
        } else |_| {}
    } else |_| {}
    const backup = try saveOriginal(ctx, path, fd, bytes, old_len);
    defer if (backup) |saved| ctx.allocator.free(saved);
    if (backup) |saved| {
        setWriteDetail(ctx, "{s}'{s}' failed partway (errno {d}, {s}) and its original content could not be written back, so the file may hold part of the new content. The original content was saved to '{s}'.{s}", .{ prefix, path, errno_raw, errno_name, saved, suffix });
    } else {
        setWriteDetail(ctx, "{s}'{s}' failed partway (errno {d}, {s}) and its original content could neither be written back nor saved to the session directory, so the file may hold part of the new content.{s}", .{ prefix, path, errno_raw, errno_name, suffix });
    }
    return error.WriteError;
}

fn saveOriginal(ctx: *const ToolContext, path: []const u8, fd: pfs.Fd, front: []const u8, old_len: usize) error{OutOfMemory}!?[:0]u8 {
    if (ctx.artifact_root.len == 0) return null;
    const stamp: u64 = @truncate(@as(u128, @intCast(@import("metacodes-base").util.time.nowWallNs())));
    const backup = try std.fmt.allocPrintSentinel(ctx.allocator, "{s}/write-recovery/{x}-{s}", .{ ctx.artifact_root, stamp, std.fs.path.basename(path) }, 0);
    if (writeBackup(backup, fd, front, old_len)) return backup;
    ctx.allocator.free(backup);
    return null;
}

fn writeBackup(backup: [:0]const u8, fd: pfs.Fd, front: []const u8, old_len: usize) bool {
    @import("metacodes-base").util.fs.mkdirParentsOf(backup) catch return false;
    const out = pfs.openZ(backup, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600) catch return false;
    const complete = copyOriginal(out, fd, front, old_len);
    _ = pfs.close(out);
    if (!complete) pfs.unlinkPath(backup.ptr) catch {};
    return complete;
}

fn copyOriginal(out: pfs.Fd, fd: pfs.Fd, front: []const u8, old_len: usize) bool {
    if (!pfs.writeAll(out, front)) return false;
    if (old_len == front.len) return true;
    if (pfs.lseek(fd, @intCast(front.len), .set) != @as(i64, @intCast(front.len))) return false;
    var remaining = old_len - front.len;
    var chunk: [64 * 1024]u8 = undefined;
    while (remaining > 0) {
        const n = pfs.read(fd, chunk[0..@min(chunk.len, remaining)]);
        if (n <= 0) return false;
        const got: usize = @intCast(n);
        if (!pfs.writeAll(out, chunk[0..got])) return false;
        remaining -= got;
    }
    return true;
}

fn setWriteDetail(ctx: *const ToolContext, comptime fmt: []const u8, args: anytype) void {
    const slot = ctx.error_detail orelse return;
    if (slot.*) |previous| ctx.allocator.free(previous);
    slot.* = std.fmt.allocPrint(ctx.allocator, fmt, args) catch null;
}

pub const OpenedFile = struct {
    identity: ?pfs.FileIdentity = null,
    physical: ?[]u8 = null,

    pub fn deinit(self: *OpenedFile, allocator: std.mem.Allocator) void {
        if (self.physical) |path| allocator.free(path);
        self.physical = null;
    }
};

pub var file_identity_unavailable_for_test = false;

fn fileIdentity(fd: pfs.Fd) ?pfs.FileIdentity {
    if (builtin.is_test and file_identity_unavailable_for_test) return null;
    return pfs.regularFileIdentity(fd) catch null;
}

fn fdPhysical(allocator: std.mem.Allocator, fd: pfs.Fd) error{OutOfMemory}!?[]u8 {
    const buf = try allocator.alloc(u8, std.fs.max_path_bytes);
    defer allocator.free(buf);
    const path = pfs.fdFinalPath(fd, buf) orelse return null;
    return try allocator.dupe(u8, path);
}

pub fn describeOpened(ctx: *const ToolContext, fd: pfs.Fd) error{OutOfMemory}!OpenedFile {
    if (enabled(ctx)) return .{};
    return .{ .identity = fileIdentity(fd), .physical = try fdPhysical(ctx.allocator, fd) };
}

pub fn expectSameFile(ctx: *const ToolContext, path: []const u8, read: OpenedFile) anyerror!void {
    if (enabled(ctx)) return;
    const allocator = ctx.allocator;
    const absolute = try absolutePath(ctx, allocator, path);
    defer allocator.free(absolute);
    const physical = try resolvePhysical(allocator, absolute, true) orelse return;
    defer allocator.free(physical);
    const physical_z = try allocator.dupeZ(u8, physical);
    defer allocator.free(physical_z);
    const fd = switch (pfs.openForReading(physical_z) catch {
        const failed = pfs.lastErrno();
        if (pfs.lastErrnoIs(.NOENT)) return refuse(ctx, "editing '{s}' refused: the file it read is no longer at that path.", path);
        if (pfs.lastErrnoIs(.ACCES) or pfs.lastErrnoIs(.PERM)) return expectSamePhysical(ctx, path, read.physical, physical);
        if (ctx.error_detail != null) {
            const msg = std.fmt.allocPrint(
                ctx.allocator,
                "editing '{s}' failed while verifying the file before writing (errno {d}, {s}): check path, permissions, or filesystem state and retry.",
                .{ path, failed, pfs.errnoName(failed) },
            ) catch null;
            replaceDetail(ctx, msg);
        }
        return error.PermissionDenied;
    }) {
        .file => |file| file,
        .special => |kind| return refuseSpecial(ctx, path, kind),
    };
    defer _ = pfs.close(fd);
    if (read.identity) |read_identity| if (fileIdentity(fd)) |target| {
        if (read_identity.volume != target.volume or !std.mem.eql(u8, &read_identity.id, &target.id))
            return refuse(ctx, "editing '{s}' refused: the file it would write is not the file it read.", path);
        return;
    };
    const target_physical = try fdPhysical(allocator, fd);
    defer if (target_physical) |target| allocator.free(target);
    return expectSamePhysical(ctx, path, read.physical, target_physical);
}

fn expectSamePhysical(ctx: *const ToolContext, path: []const u8, read: ?[]const u8, target: ?[]const u8) error{PermissionDenied}!void {
    const read_path = read orelse return;
    const target_path = target orelse return;
    if (!std.mem.eql(u8, read_path, target_path))
        return refuse(ctx, "editing '{s}' refused: the file it would write is not the file it read.", path);
}

fn parentExists(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}!bool {
    const parent = std.fs.path.dirname(path) orelse return true;
    const parent_z = try allocator.dupeZ(u8, parent);
    defer allocator.free(parent_z);
    return pfs.exists(parent_z.ptr);
}

pub const Target = struct { path: []const u8, follow_final_link: bool };

pub fn bindWriteTarget(ctx: *const ToolContext, tool_name: []const u8, args: []const u8, gpa: std.mem.Allocator) error{OutOfMemory}!WriteBinding {
    if (enabled(ctx)) return .none;
    if (std.mem.eql(u8, tool_name, "ApplyPatch")) {
        const targets = (try @import("../tools/apply_patch.zig").plannedTargets(gpa, ctx, args)) orelse return .none;
        defer {
            for (targets) |target| gpa.free(target.path);
            gpa.free(targets);
        }
        return bindTargets(ctx, targets, gpa);
    }
    const key: []const u8 = if (std.mem.eql(u8, tool_name, "NotebookEdit"))
        "notebook_path"
    else if (file_target.Tool.fromName(tool_name)) |tool|
        tool.pathKey(common.extractJsonArg(args, "file_path") != null)
    else
        return .none;
    const raw = common.extractJsonArg(args, key) orelse return .none;
    const unescaped = util_json.unescapeString(raw, gpa) catch return error.OutOfMemory;
    defer gpa.free(unescaped);
    if (unescaped.len == 0) return .none;
    const normalized = path_mod.normalizeChecked(gpa, unescaped, .{
        .home = ctx.home_dir,
        .base_dir = ctx.cwd_abs,
        .resolve_relative = ctx.resolve_relative_paths,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .none,
    };
    defer gpa.free(normalized);
    return bindTargets(ctx, &.{.{ .path = normalized, .follow_final_link = true }}, gpa);
}

pub fn bindTargets(ctx: *const ToolContext, targets: []const Target, gpa: std.mem.Allocator) error{OutOfMemory}!WriteBinding {
    if (enabled(ctx)) return .none;
    var bound: std.ArrayList(BoundPath) = .empty;
    errdefer {
        for (bound.items) |item| {
            gpa.free(item.path);
            if (item.physical) |physical| gpa.free(physical);
        }
        bound.deinit(gpa);
    }
    for (targets) |target| {
        const absolute = absolutePath(ctx, gpa, target.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try gpa.dupe(u8, target.path),
        };
        errdefer gpa.free(absolute);
        var dangling_link = false;
        const physical = try resolvePhysicalNoting(gpa, absolute, target.follow_final_link, &dangling_link);
        errdefer if (physical) |resolved| gpa.free(resolved);
        try bound.append(gpa, .{ .path = absolute, .follow_final_link = target.follow_final_link, .physical = physical, .dangling_link = dangling_link });
    }
    return .{ .paths = try bound.toOwnedSlice(gpa) };
}

pub fn bindingCovers(ctx: *const ToolContext, binding: WriteBinding, targets: []const Target) error{OutOfMemory}!bool {
    for (targets) |target| {
        const absolute = absolutePath(ctx, ctx.allocator, target.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        defer ctx.allocator.free(absolute);
        if (binding.find(absolute, target.follow_final_link) == null) return false;
    }
    return true;
}

pub fn deleteBound(ctx: *const ToolContext, path: []const u8) anyerror!void {
    const allocator = ctx.allocator;
    const absolute = try absolutePath(ctx, allocator, path);
    defer allocator.free(absolute);
    const now = try resolvePhysical(allocator, absolute, false);
    defer if (now) |physical| allocator.free(physical);
    try expectBound(ctx, path, absolute, false, now);
    const physical = now orelse return refuse(ctx, "deleting '{s}' refused: the file system reports no path for its directory.", path);
    if (enabled(ctx)) {
        _ = try request(ctx, physical, .unlink);
        return;
    }
    const z = try allocator.dupeZ(u8, physical);
    defer allocator.free(z);
    try pfs.unlinkPath(z.ptr);
}

pub const MoveRelation = enum { distinct, same_entry, rename, link_to_source, other_name };

pub const Known = struct {
    arena: std.mem.Allocator,
    paths: std.StringHashMapUnmanaged(Standing) = .empty,

    const Standing = union(enum) {
        missing,
        unreadable,
        file: File,
    };
    const File = struct { identity: ?pfs.FileIdentity, physical: ?[]const u8, links: u64 };

    fn standing(self: *Known, ctx: *const ToolContext, path: []const u8) anyerror!Standing {
        const absolute = try absolutePath(ctx, self.arena, path);
        if (self.paths.get(absolute)) |found| return found;
        const found = try self.lookUp(ctx, path, absolute);
        try self.paths.put(self.arena, absolute, found);
        return found;
    }

    fn lookUp(self: *Known, ctx: *const ToolContext, path: []const u8, absolute: []const u8) anyerror!Standing {
        const fd = if (enabled(ctx)) open(ctx, absolute, .{ .ACCMODE = .RDONLY }, 0, false) catch |err| switch (err) {
            error.FileNotFound => return .missing,
            error.SandboxAccessDenied => return .unreadable,
            else => return err,
        } else switch (pfs.openForReading(absolute) catch return .missing) {
            .file => |fd| fd,
            .special => |kind| return refuseSpecial(ctx, path, kind),
        };
        defer pfs.close(fd);
        return .{ .file = .{
            .identity = fileIdentity(fd),
            .physical = try fdPhysical(self.arena, fd),
            .links = if (pfs.fileInfo(fd)) |info| info.link_count else |_| 1,
        } };
    }
};

pub fn moveRelation(ctx: *const ToolContext, known: *Known, from: []const u8, to: []const u8) anyerror!MoveRelation {
    const allocator = ctx.allocator;
    const abs_from = try absolutePath(ctx, allocator, from);
    defer allocator.free(abs_from);
    const abs_to = try absolutePath(ctx, allocator, to);
    defer allocator.free(abs_to);
    if (std.mem.eql(u8, abs_from, abs_to)) return .same_entry;
    const source = switch (try known.standing(ctx, from)) {
        .file => |file| file,
        .missing => return .distinct,
        .unreadable => return error.SandboxAccessDenied,
    };
    const target = switch (try known.standing(ctx, to)) {
        .file => |file| file,
        .missing => return .distinct,
        .unreadable => return error.SandboxAccessDenied,
    };
    if (!sameFile(source, target)) return .distinct;

    const to_z = try allocator.dupeZ(u8, abs_to);
    defer allocator.free(to_z);
    if (pfs.isSymlink(to_z.ptr)) return .link_to_source;
    const from_z = try allocator.dupeZ(u8, abs_from);
    defer allocator.free(from_z);
    if (pfs.isSymlink(from_z.ptr)) return .other_name;

    const links = source.links;
    const from_entry = try resolvePhysical(allocator, abs_from, false);
    defer if (from_entry) |entry| allocator.free(entry);
    const to_entry = try resolvePhysical(allocator, abs_to, false);
    defer if (to_entry) |entry| allocator.free(entry);
    const a = from_entry orelse return if (links <= 1) .rename else .other_name;
    const b = to_entry orelse return if (links <= 1) .rename else .other_name;
    if (std.mem.eql(u8, a, b)) return .same_entry;
    if (links <= 1) return if (std.mem.eql(u8, std.fs.path.basename(a), std.fs.path.basename(b))) .same_entry else .rename;
    if (std.ascii.eqlIgnoreCase(a, b)) return .rename;
    return .other_name;
}

pub fn sameTarget(ctx: *const ToolContext, known: *Known, a: []const u8, b: []const u8) anyerror!bool {
    if (std.mem.eql(u8, a, b)) return true;
    const relation = moveRelation(ctx, known, a, b) catch |err| if (err == error.SandboxAccessDenied) .distinct else return err;
    if (relation != .distinct) return true;
    const allocator = ctx.allocator;
    const abs_a = try absolutePath(ctx, allocator, a);
    defer allocator.free(abs_a);
    const abs_b = try absolutePath(ctx, allocator, b);
    defer allocator.free(abs_b);
    const entry_a = try resolvePhysical(allocator, abs_a, false);
    defer if (entry_a) |entry| allocator.free(entry);
    const entry_b = try resolvePhysical(allocator, abs_b, false);
    defer if (entry_b) |entry| allocator.free(entry);
    if (!std.ascii.eqlIgnoreCase(entry_a orelse abs_a, entry_b orelse abs_b)) return false;
    const a_z = try allocator.dupeZ(u8, abs_a);
    defer allocator.free(a_z);
    const b_z = try allocator.dupeZ(u8, abs_b);
    defer allocator.free(b_z);
    return !(pfs.exists(a_z.ptr) and pfs.exists(b_z.ptr));
}

pub fn sameDeletionEntry(ctx: *const ToolContext, known: *Known, a: []const u8, b: []const u8) anyerror!bool {
    if (std.mem.eql(u8, a, b)) return true;
    const allocator = ctx.allocator;
    const abs_a = try absolutePath(ctx, allocator, a);
    defer allocator.free(abs_a);
    const a_z = try allocator.dupeZ(u8, abs_a);
    defer allocator.free(a_z);
    if (!pfs.isSymlink(a_z.ptr)) return sameTarget(ctx, known, a, b);
    const abs_b = try absolutePath(ctx, allocator, b);
    defer allocator.free(abs_b);
    const b_z = try allocator.dupeZ(u8, abs_b);
    defer allocator.free(b_z);
    const left = pfs.statNoFollowByHandle(a_z.ptr) catch return false;
    const right = pfs.statNoFollowByHandle(b_z.ptr) catch return false;
    return right.kind == .symlink and left.device == right.device and left.inode == right.inode and left.created_ns == right.created_ns;
}

fn sameFile(a: Known.File, b: Known.File) bool {
    if (a.identity) |left| if (b.identity) |right| {
        return left.volume == right.volume and std.mem.eql(u8, &left.id, &right.id);
    };
    return std.mem.eql(u8, a.physical orelse return false, b.physical orelse return false);
}

pub fn permissionBits(ctx: *const ToolContext, path: []const u8) ?u32 {
    if (comptime builtin.os.tag == .windows) return null;
    if (enabled(ctx)) {
        const fd = open(ctx, path, .{ .ACCMODE = .RDONLY }, 0, false) catch return null;
        defer pfs.close(fd);
        const info = pfs.fileInfo(fd) catch return null;
        return info.mode & 0o7777;
    }
    const absolute = absolutePath(ctx, ctx.allocator, path) catch return null;
    defer ctx.allocator.free(absolute);
    const absolute_z = ctx.allocator.dupeZ(u8, absolute) catch return null;
    defer ctx.allocator.free(absolute_z);
    const bits = pfs.statMode(absolute_z.ptr, true) orelse return null;
    return bits & 0o7777;
}

pub var direct_rename_fails_for_test = false;
pub var second_rename_fails_for_test = false;

fn recordRenameRollbackFailure(ctx: *const ToolContext, from: []const u8, to: []const u8, step_z: [:0]const u8, cause: ?[]const u8) void {
    const slot = ctx.error_detail orelse {
        if (cause) |c| ctx.allocator.free(c);
        return;
    };
    if (slot.*) |rollback_detail| {
        ctx.allocator.free(rollback_detail);
        slot.* = null;
    }
    const combined = if (cause) |c|
        std.fmt.allocPrint(ctx.allocator, "{s} renaming '{s}' to '{s}' failed half way; the file is now at '{s}'.", .{ c, from, to, step_z }) catch null
    else
        std.fmt.allocPrint(ctx.allocator, "renaming '{s}' to '{s}' failed half way; the file is now at '{s}'.", .{ from, to, step_z }) catch null;
    if (cause) |c| ctx.allocator.free(c);
    slot.* = combined;
}

pub fn renameBound(ctx: *const ToolContext, from: []const u8, to: []const u8) anyerror!void {
    const allocator = ctx.allocator;
    const abs_from = try absolutePath(ctx, allocator, from);
    defer allocator.free(abs_from);
    const abs_to = try absolutePath(ctx, allocator, to);
    defer allocator.free(abs_to);
    const from_entry = try resolvePhysical(allocator, abs_from, false);
    defer if (from_entry) |entry| allocator.free(entry);
    try expectBound(ctx, from, abs_from, false, from_entry);
    const to_target = try resolvePhysical(allocator, abs_to, true);
    defer if (to_target) |target| allocator.free(target);
    try expectBound(ctx, to, abs_to, true, to_target);
    const to_entry = try resolvePhysical(allocator, abs_to, false);
    defer if (to_entry) |entry| allocator.free(entry);
    const old_z = try allocator.dupeZ(u8, from_entry orelse return refuse(ctx, "renaming '{s}' refused: the file system reports no path for its directory.", from));
    defer allocator.free(old_z);
    const new_z = try allocator.dupeZ(u8, to_entry orelse return refuse(ctx, "renaming to '{s}' refused: the file system reports no path for its directory.", to));
    defer allocator.free(new_z);

    if (!(builtin.is_test and direct_rename_fails_for_test)) {
        var direct_ok = true;
        renameEntry(ctx, old_z, new_z, .replacing) catch |err| switch (err) {
            error.WriteError => direct_ok = false,
            else => return err,
        };
        if (direct_ok) return;
    }

    var random: [8]u8 = undefined;
    if (!platform.rng.randomBytes(&random)) return error.WriteError;
    const parent = std.fs.path.dirname(old_z) orelse return error.WriteError;
    const step_z = try std.fmt.allocPrintSentinel(allocator, "{s}{c}.{s}.metacodes-rename-{x}", .{ parent, std.fs.path.sep, std.fs.path.basename(old_z), random[0..] }, 0);
    defer allocator.free(step_z);
    try renameEntry(ctx, old_z, step_z, .fresh);
    if (!(builtin.is_test and second_rename_fails_for_test)) {
        renameEntry(ctx, step_z, new_z, .fresh) catch |err| {
            const cause: ?[]const u8 = if (ctx.error_detail) |slot| blk: {
                const saved = slot.*;
                slot.* = null;
                break :blk saved;
            } else null;
            renameEntry(ctx, step_z, old_z, .fresh) catch {
                recordRenameRollbackFailure(ctx, from, to, step_z, cause);
                return err;
            };
            replaceDetail(ctx, cause);
            return err;
        };
        return;
    }
    const cause: ?[]const u8 = if (ctx.error_detail) |slot| blk: {
        const saved = slot.*;
        slot.* = null;
        break :blk saved;
    } else null;
    renameEntry(ctx, step_z, old_z, .fresh) catch {
        recordRenameRollbackFailure(ctx, from, to, step_z, cause);
        return error.WriteError;
    };
    replaceDetail(ctx, cause);
    return error.WriteError;
}

pub fn renameFreshBound(ctx: *const ToolContext, from: []const u8, to: []const u8) anyerror!void {
    return renameNonReplacingBound(ctx, from, to, .fresh);
}

pub fn renameNoOverwriteBound(ctx: *const ToolContext, from: []const u8, to: []const u8) anyerror!void {
    return renameNonReplacingBound(ctx, from, to, .strict_no_replace);
}

fn renameNonReplacingBound(ctx: *const ToolContext, from: []const u8, to: []const u8, how: RenameMode) anyerror!void {
    const allocator = ctx.allocator;
    const abs_from = try absolutePath(ctx, allocator, from);
    defer allocator.free(abs_from);
    const abs_to = try absolutePath(ctx, allocator, to);
    defer allocator.free(abs_to);
    const from_entry = try resolvePhysical(allocator, abs_from, false);
    defer if (from_entry) |entry| allocator.free(entry);
    try expectBound(ctx, from, abs_from, false, from_entry);
    const to_target = try resolvePhysical(allocator, abs_to, true);
    defer if (to_target) |target| allocator.free(target);
    try expectBound(ctx, to, abs_to, true, to_target);
    const to_entry = try resolvePhysical(allocator, abs_to, false);
    defer if (to_entry) |entry| allocator.free(entry);
    const old_z = try allocator.dupeZ(u8, from_entry orelse return error.WriteError);
    defer allocator.free(old_z);
    const new_z = try allocator.dupeZ(u8, to_entry orelse return error.WriteError);
    defer allocator.free(new_z);
    try renameEntry(ctx, old_z, new_z, how);
}

const RenameMode = enum { replacing, fresh, strict_no_replace };

fn renameEntry(ctx: *const ToolContext, from: [:0]const u8, to: [:0]const u8, how: RenameMode) anyerror!void {
    if (enabled(ctx)) {
        _ = request(ctx, from, .{ .rename = .{ .to = to, .replace = how == .replacing, .strict_no_replace = how == .strict_no_replace } }) catch |err| switch (err) {
            error.OutOfMemory, error.IsADirectory, error.NameTooLong, error.PathTooLong, error.PermissionDenied, error.WriteError => return err,
            else => return error.WriteError,
        };
        return;
    }
    const ok = switch (how) {
        .replacing => pfs.renameReplace(from.ptr, to.ptr) == 0,
        .fresh => pfs.renameFresh(from.ptr, to.ptr),
        .strict_no_replace => pfs.renameNoOverwrite(from.ptr, to.ptr),
    };
    if (ok) return;
    const errno_raw = pfs.lastErrno();
    const errno_tag = pfs.errnoTag(errno_raw);
    if (errno_tag == .NAMETOOLONG) return refuseNameTooLong(ctx, to);
    if (errno_tag == .ISDIR) return refuseDirectory(ctx, to, false);
    _ = formatWriteErrnoDetail(ctx, to, errno_raw);
    return error.WriteError;
}

pub fn spawnCwd(ctx: *const ToolContext) ?[]const u8 {
    return if (ctx.cwd_abs.len != 0) ctx.cwd_abs else null;
}

fn isSelfAnchoredFor(os_tag: std.Target.Os.Tag, path: []const u8) bool {
    if (os_tag == .windows) {
        return switch (std.fs.path.getWin32PathType(u8, path)) {
            .drive_absolute, .unc_absolute, .local_device, .root_local_device => true,
            .rooted, .relative, .drive_relative => false,
        };
    }
    return std.fs.path.isAbsolutePosix(path);
}

fn resolvePathFor(os_tag: std.Target.Os.Tag, cwd_abs: []const u8, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (cwd_abs.len != 0) {
        return if (os_tag == .windows)
            std.fs.path.resolveWindows(allocator, &.{ cwd_abs, path })
        else
            std.fs.path.resolvePosix(allocator, &.{ cwd_abs, path });
    }
    if (isSelfAnchoredFor(os_tag, path)) {
        return if (os_tag == .windows)
            std.fs.path.resolveWindows(allocator, &.{path})
        else
            std.fs.path.resolvePosix(allocator, &.{path});
    }
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = pfs.getCwd(&cwd_buf) orelse return error.WriteError;
    return if (os_tag == .windows)
        std.fs.path.resolveWindows(allocator, &.{ cwd, path })
    else
        std.fs.path.resolvePosix(allocator, &.{ cwd, path });
}

pub fn absolutePath(ctx: *const ToolContext, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return resolvePathFor(builtin.os.tag, ctx.cwd_abs, allocator, path);
}

fn resolvePhysical(allocator: std.mem.Allocator, absolute: []const u8, follow_final_link: bool) error{OutOfMemory}!?[]u8 {
    return resolvePhysicalNoting(allocator, absolute, follow_final_link, null);
}

fn resolvePhysicalNoting(allocator: std.mem.Allocator, absolute: []const u8, follow_final_link: bool, dangling_link: ?*bool) error{OutOfMemory}!?[]u8 {
    const parent = std.fs.path.dirname(absolute);
    const resolve_whole = follow_final_link or parent == null;
    const lookup = if (resolve_whole) absolute else parent.?;
    const saved = rule_spec.bound_paths;
    rule_spec.bound_paths = &.{};
    defer rule_spec.bound_paths = saved;
    const resolved = switch (try rule_spec.physicalTarget(allocator, lookup)) {
        .resolved => |resolved| resolved,
        .unresolved => return null,
        .dangling_link => {
            if (dangling_link) |noted| noted.* = true;
            return null;
        },
    };
    if (resolve_whole) return resolved;
    defer allocator.free(resolved);
    return try std.fs.path.join(allocator, &.{ resolved, std.fs.path.basename(absolute) });
}

fn expectBound(ctx: *const ToolContext, path: []const u8, absolute: []const u8, follow_final_link: bool, now: ?[]const u8) error{PermissionDenied}!void {
    if (ctx.write_binding == .none) return;
    const bound = ctx.write_binding.find(absolute, follow_final_link) orelse {
        log.warn("permission", "write binding has no entry for {s}", .{absolute});
        return refuse(ctx, "writing '{s}' refused: it is not among the paths checked for this call.", path);
    };
    if ((bound.physical == null) == (now == null)) {
        if (now == null or std.mem.eql(u8, bound.physical.?, now.?)) return;
    }
    return refuse(ctx, "writing '{s}' refused: its target changed after the permission check.", path);
}

fn recheckPathRules(ctx: *const ToolContext, tool_name: []const u8, path: []const u8, physical: []const u8) anyerror!void {
    const pctx = ctx.permission_ctx orelse return;
    const roots: decision.SessionRoots = .{ .sessions = pctx.sessions_root_abs, .state = pctx.state_root_abs };
    if (roots.protects(ctx.allocator, physical)) {
        return refuse(ctx, "writing '{s}' refused: it resolves to protected session metadata.", path);
    }
    const args = if (std.mem.eql(u8, tool_name, "NotebookEdit"))
        try std.json.Stringify.valueAlloc(ctx.allocator, .{ .notebook_path = physical }, .{})
    else
        try std.json.Stringify.valueAlloc(ctx.allocator, .{ .file_path = physical }, .{});
    defer ctx.allocator.free(args);
    const settings_deny = if (pctx.settings) |merged| settings_mod.evaluate(merged, &pctx.match_ctx, tool_name, args) == .deny else false;
    const rules_deny = if (pctx.rules) |rules| if (rules.match(tool_name, args)) |verdict| verdict == .deny else false else false;
    if (settings_deny or rules_deny) {
        return refuse(ctx, "writing '{s}' refused: it resolves to a path a permission deny rule covers.", path);
    }
}

fn refuse(ctx: *const ToolContext, comptime fmt: []const u8, path: []const u8) error{PermissionDenied} {
    if (ctx.error_detail != null) {
        const msg = std.fmt.allocPrint(ctx.allocator, fmt, .{path}) catch null;
        replaceDetail(ctx, msg);
    }
    return error.PermissionDenied;
}

pub fn open(ctx: *const ToolContext, path: []const u8, flags: pfs.O, mode: c_uint, mkdir_parents: bool) anyerror!pfs.Fd {
    if (!enabled(ctx)) {
        const absolute = try absolutePath(ctx, ctx.allocator, path);
        defer ctx.allocator.free(absolute);
        if (mkdir_parents) try @import("metacodes-base").util.fs.mkdirParentsOf(absolute);
        return pfs.openZ(absolute, flags, mode);
    }
    const fd = try request(ctx, path, .{ .open = .{ .flags = flags, .mode = mode, .mkdir_parents = mkdir_parents } });
    return fd orelse error.SandboxHelperProtocol;
}

pub var helper_for_test: ?*const fn (path: []const u8, operation: protocol.Operation) anyerror!?pfs.Fd = null;

fn requestWithPolicy(ctx: *const ToolContext, path: []const u8, operation: protocol.Operation, force_write_policy: bool) anyerror!pfs.Fd {
    const fd = try requestInternal(ctx, path, operation, force_write_policy);
    return fd orelse error.SandboxHelperProtocol;
}

fn request(ctx: *const ToolContext, path: []const u8, operation: protocol.Operation) anyerror!?pfs.Fd {
    return requestInternal(ctx, path, operation, false);
}

fn requestInternal(ctx: *const ToolContext, path: []const u8, operation: protocol.Operation, force_write_policy: bool) anyerror!?pfs.Fd {
    if (comptime !protocol.supported) return error.SandboxUnavailable;
    const is_write = force_write_policy or switch (operation) {
        .open => |op| op.flags.ACCMODE != .RDONLY,
        .unlink, .rename => true,
    };
    if (builtin.is_test) if (helper_for_test) |answer| {
        return answer(path, operation) catch |err| {
            if (err == error.SandboxAccessDenied) {
                var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
                const cwd = if (ctx.cwd_abs.len != 0) ctx.cwd_abs else pfs.getCwd(&cwd_buf) orelse "";
                const absolute = if (std.fs.path.isAbsolute(path) or cwd.len == 0)
                    try ctx.allocator.dupe(u8, path)
                else
                    try std.fs.path.resolve(ctx.allocator, &.{ cwd, path });
                defer ctx.allocator.free(absolute);
                return handleSandboxAccessDenied(ctx, absolute, is_write, pfs.lastErrno(), null);
            }
            return err;
        };
    };
    var refused_with: c_int = 0;
    defer if (refused_with != 0) if (pfs.errnoTag(refused_with)) |tag| pfs.setErrno(tag);
    const allocator = ctx.allocator;
    const helper = try helperPath(allocator);
    defer allocator.free(helper);
    const quoted = try shellQuote(allocator, helper);
    defer allocator.free(quoted);
    const command = try std.fmt.allocPrint(allocator, "exec {s}", .{quoted});
    defer allocator.free(command);
    var wrapped = try wrap(ctx, command);
    defer wrapped.deinit();
    const argv = try allocator.alloc(?[*:0]const u8, wrapped.argv.len + 1);
    @memset(argv, null);
    defer {
        for (argv) |arg| if (arg) |z| allocator.free(std.mem.span(z));
        allocator.free(argv);
    }
    for (wrapped.argv, 0..) |arg, i| argv[i] = (try allocator.dupeZ(u8, arg)).ptr;

    const absolute = if (ctx.cwd_abs.len != 0)
        try std.fs.path.resolve(allocator, &.{ ctx.cwd_abs, path })
    else if (isSelfAnchoredFor(builtin.os.tag, path))
        try std.fs.path.resolve(allocator, &.{path})
    else blk: {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = pfs.getCwd(&cwd_buf) orelse return error.SandboxUnavailable;
        break :blk try std.fs.path.resolve(allocator, &.{ cwd, path });
    };
    defer allocator.free(absolute);
    if (absolute.len >= std.fs.max_path_bytes) return refusePathTooLong(ctx, absolute, absolute.len, std.fs.max_path_bytes - 1);
    // Prepare all memory and environment before fork: the child only makes
    // async-signal-safe syscalls, even when called by an AgentCore host thread.
    const env = try platform.paths.environment(allocator);
    defer {
        for (env) |entry| allocator.free(entry);
        allocator.free(env);
    }
    const envp = try allocator.allocSentinel(?[*:0]const u8, env.len, null);
    defer allocator.free(envp);
    for (env, 0..) |entry, i| envp[i] = entry.ptr;

    platform.process.forkSerialLock();
    var locked = true;
    defer if (locked) platform.process.forkSerialUnlock();
    var pair: [2]c_int = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair) != 0) return error.SandboxHelperUnavailable;
    defer _ = std.c.close(pair[0]);
    var child_socket: ?c_int = pair[1];
    defer if (child_socket) |fd| {
        _ = std.c.close(fd);
    };
    // Protect callers with closed stdin/stdout/stderr from dup2 aliasing.
    for (&pair, 0..) |*fd, i| {
        if (fd.* < 3) {
            const raised = std.c.fcntl(fd.*, std.c.F.DUPFD, @as(c_int, 3));
            if (raised < 0) return error.SandboxHelperUnavailable;
            _ = std.c.close(fd.*);
            fd.* = raised;
            if (i == 1) child_socket = raised;
        }
        try pfs.makeCloseOnExec(fd.*);
        if (builtin.os.tag == .macos) {
            const yes: c_int = 1;
            if (std.c.setsockopt(fd.*, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &yes, @sizeOf(c_int)) != 0)
                return error.SandboxHelperUnavailable;
        }
    }
    var null_fd = pfs.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (null_fd < 0) return error.SandboxHelperUnavailable;
    defer _ = std.c.close(null_fd);
    // Lifting the sockets can leave a stdio slot free again. Keep the null
    // source above stdio too, so dup2(socket, 0) cannot replace that source.
    if (null_fd < 3) {
        const raised = std.c.fcntl(null_fd, std.c.F.DUPFD, @as(c_int, 3));
        if (raised < 0) return error.SandboxHelperUnavailable;
        _ = std.c.close(null_fd);
        null_fd = raised;
    }
    try pfs.makeCloseOnExec(null_fd);
    const pid = if (builtin.os.tag == .macos)
        try spawnDarwinHelper(argv, envp, pair[1], null_fd)
    else blk: {
        const child = std.c.fork();
        if (child < 0) return error.SandboxHelperUnavailable;
        if (child == 0) {
            _ = std.c.setpgid(0, 0);
            if (std.c.dup2(pair[1], 0) < 0 or std.c.dup2(null_fd, 1) < 0 or std.c.dup2(null_fd, 2) < 0) std.c._exit(127);
            // A sandbox must not inherit unsandboxed directory/file descriptors
            // from its host. Keep only the private socket and null output streams.
            if (std.os.linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0) != 0) std.c._exit(127);
            _ = std.c.execve(argv[0].?, @ptrCast(argv.ptr), envp.ptr);
            std.c._exit(127);
        }
        break :blk child;
    };
    _ = std.c.close(pair[1]);
    child_socket = null;
    platform.process.forkSerialUnlock();
    locked = false;
    // Always bound wrapper/helper lifetime, including protocol/startup failure.
    defer {
        _ = std.c.kill(-pid, std.c.SIG.KILL);
        _ = std.c.kill(pid, std.c.SIG.KILL);
        var status: c_int = 0;
        while (std.c.waitpid(pid, &status, 0) < 0 and pfs.lastErrnoIs(.INTR)) {}
    }
    try protocol.sendRequest(pair[0], .{ .path = absolute, .operation = operation });
    // Darwin has no MSG_CMSG_CLOEXEC. Serialize receive+fcntl against every
    // production fork so an authorized descriptor cannot leak to another tool.
    try protocol.wait(pair[0], std.c.POLL.IN);
    platform.process.forkSerialLock();
    defer platform.process.forkSerialUnlock();
    return protocol.receiveResponse(pair[0], operation) catch |err| {
        refused_with = pfs.lastErrno();
        if (err == error.SandboxAccessDenied) {
            return handleSandboxAccessDenied(ctx, absolute, is_write, refused_with, &refused_with);
        }
        return err;
    };
}

// Darwin has no closefrom. POSIX_SPAWN_CLOEXEC_DEFAULT closes unmentioned
// descriptors in the kernel, including descriptors above a lowered rlimit.
// The explicit dup2 actions retain only the private channel and null outputs.
// Opaque handles and flags follow the macOS SDK's spawn.h and sys/spawn.h.
const DarwinSpawn = struct {
    const Handle = ?*anyopaque;
    extern "c" fn posix_spawnattr_init(attr: *Handle) c_int;
    extern "c" fn posix_spawnattr_destroy(attr: *Handle) c_int;
    extern "c" fn posix_spawnattr_setflags(attr: *Handle, flags: c_short) c_int;
    extern "c" fn posix_spawnattr_setpgroup(attr: *Handle, group: std.c.pid_t) c_int;
    extern "c" fn posix_spawn_file_actions_init(actions: *Handle) c_int;
    extern "c" fn posix_spawn_file_actions_destroy(actions: *Handle) c_int;
    extern "c" fn posix_spawn_file_actions_adddup2(actions: *Handle, source: c_int, target: c_int) c_int;
    extern "c" fn posix_spawn(pid: *std.c.pid_t, path: [*:0]const u8, actions: *const Handle, attr: *const Handle, argv: [*]const ?[*:0]const u8, envp: [*]const ?[*:0]const u8) c_int;
};

fn spawnDarwinHelper(argv: []const ?[*:0]const u8, envp: []const ?[*:0]const u8, channel: c_int, null_fd: c_int) error{SandboxHelperUnavailable}!std.c.pid_t {
    var actions: DarwinSpawn.Handle = null;
    if (DarwinSpawn.posix_spawn_file_actions_init(&actions) != 0) return error.SandboxHelperUnavailable;
    defer _ = DarwinSpawn.posix_spawn_file_actions_destroy(&actions);
    var attr: DarwinSpawn.Handle = null;
    if (DarwinSpawn.posix_spawnattr_init(&attr) != 0) return error.SandboxHelperUnavailable;
    defer _ = DarwinSpawn.posix_spawnattr_destroy(&attr);
    const close_unmentioned_and_set_group: c_short = 0x4000 | 0x0002;
    if (DarwinSpawn.posix_spawnattr_setflags(&attr, close_unmentioned_and_set_group) != 0 or
        DarwinSpawn.posix_spawnattr_setpgroup(&attr, 0) != 0 or
        DarwinSpawn.posix_spawn_file_actions_adddup2(&actions, channel, 0) != 0 or
        DarwinSpawn.posix_spawn_file_actions_adddup2(&actions, null_fd, 1) != 0 or
        DarwinSpawn.posix_spawn_file_actions_adddup2(&actions, null_fd, 2) != 0)
        return error.SandboxHelperUnavailable;
    var pid: std.c.pid_t = undefined;
    if (DarwinSpawn.posix_spawn(&pid, argv[0].?, &actions, &attr, argv.ptr, envp.ptr) != 0) return error.SandboxHelperUnavailable;
    return pid;
}

test "native filesystem sandbox: Darwin helper spawn drops unmentioned host descriptors" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    platform.process.forkSerialLock();
    defer platform.process.forkSerialUnlock();
    const null_fd = pfs.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try std.testing.expect(null_fd >= 0);
    defer _ = std.c.close(null_fd);
    // Deliberately not CLOEXEC and high enough to avoid loader/shell fd reuse.
    const host_fd = std.c.fcntl(null_fd, std.c.F.DUPFD, @as(c_int, 200));
    try std.testing.expect(host_fd >= 200);
    defer _ = std.c.close(host_fd);
    var channel: [2]c_int = undefined;
    try std.testing.expect(std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &channel) == 0);
    defer _ = std.c.close(channel[0]);
    defer _ = std.c.close(channel[1]);
    try pfs.makeCloseOnExec(channel[0]);
    try pfs.makeCloseOnExec(channel[1]);
    var command_buffer: [128]u8 = undefined;
    const command = try std.fmt.bufPrintZ(&command_buffer, "test ! -e /dev/fd/{d}", .{host_fd});
    const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", command.ptr, null };
    const envp = [_]?[*:0]const u8{null};
    const pid = try spawnDarwinHelper(&argv, &envp, channel[1], null_fd);
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {
        if (!pfs.lastErrnoIs(.INTR)) return error.WaitFailed;
    }
    try std.testing.expectEqual(@as(c_int, 0), status);
}

fn shellQuote(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidSandboxPath;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (value) |byte| {
        if (byte == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, byte);
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

/// Staleness checks must use the same confined open path as the mutation.
pub fn statPath(ctx: *const ToolContext, path: []const u8) !read_state.StatInfo {
    if (!enabled(ctx)) {
        const absolute = try absolutePath(ctx, ctx.allocator, path);
        defer ctx.allocator.free(absolute);
        return read_state.statPath(absolute);
    }
    const fd = try open(ctx, path, .{ .ACCMODE = .RDONLY }, 0, false);
    defer _ = pfs.close(fd);
    return read_state.statFd(fd);
}

pub fn hashFileContent(ctx: *const ToolContext, path: []const u8) !u64 {
    if (!enabled(ctx)) {
        const absolute = try absolutePath(ctx, ctx.allocator, path);
        defer ctx.allocator.free(absolute);
        return read_state.hashFileContent(absolute);
    }
    const fd = try open(ctx, path, .{ .ACCMODE = .RDONLY }, 0, false);
    defer _ = pfs.close(fd);
    var hash = std.hash.Wyhash.init(0);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = try pfs.readZ(fd, &buf);
        if (n == 0) break;
        hash.update(buf[0..n]);
    }
    return hash.final();
}

/// What `denyRead` hides, for a path that can no longer be asked of the
/// sandbox: a file deleted or moved away since, so there is nothing at the
/// path for `open` to refuse. Both backends hide a denied path and all below
/// it (Seatbelt `subpath`; bubblewrap binds `/dev/null` over a file and a
/// tmpfs over a directory), each in its own resolution of the configured
/// path: `~` expanded, then the realpath from this process (Seatbelt) or the
/// path joined to the command's directory, physical when it exists
/// (bubblewrap). Build it when the command starts, as the backends resolve
/// theirs: a denied file the command deletes resolves no more.
///
/// It decides alone for paths that are gone, so it errs wide: it also keeps
/// the unresolved forms, and on macOS, whose volumes usually ignore case,
/// compares ASCII letters without it.
pub const ReadDenied = struct {
    allocator: std.mem.Allocator,
    prefixes: [][]u8 = &.{},

    pub fn init(allocator: std.mem.Allocator, ctx: *const ToolContext) error{OutOfMemory}!ReadDenied {
        const sb = ctx.sandbox orelse return .{ .allocator = allocator };
        if (!sb.enabled) return .{ .allocator = allocator };
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |p| allocator.free(p);
            list.deinit(allocator);
        }
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = if (ctx.cwd_abs.len != 0) ctx.cwd_abs else pfs.getCwd(&cwd_buf) orelse "";
        for (sb.deny_read) |raw| {
            const expanded = try expandHome(allocator, raw, ctx.home_dir);
            defer allocator.free(expanded);
            try appendPhysical(allocator, &list, expanded);
            if (!std.fs.path.isAbsolute(expanded) and cwd.len == 0) continue;
            const anchored = try std.fs.path.resolve(allocator, &.{ cwd, expanded });
            {
                errdefer allocator.free(anchored);
                try list.append(allocator, anchored);
            }
            try appendPhysical(allocator, &list, anchored);
        }
        return .{ .allocator = allocator, .prefixes = try list.toOwnedSlice(allocator) };
    }

    pub fn deinit(self: *ReadDenied) void {
        for (self.prefixes) |p| self.allocator.free(p);
        self.allocator.free(self.prefixes);
        self.* = undefined;
    }

    /// `path` (absolute) is a denied path or below one.
    pub fn covers(self: *const ReadDenied, path: []const u8) bool {
        for (self.prefixes) |prefix| if (within(prefix, path)) return true;
        return false;
    }

    fn within(prefix: []const u8, path: []const u8) bool {
        if (prefix.len == 0 or path.len < prefix.len) return false;
        const head = path[0..prefix.len];
        const same = if (builtin.os.tag == .macos) std.ascii.eqlIgnoreCase(head, prefix) else std.mem.eql(u8, head, prefix);
        if (!same) return false;
        return path.len == prefix.len or prefix[prefix.len - 1] == '/' or path[prefix.len] == '/';
    }

    fn expandHome(allocator: std.mem.Allocator, raw: []const u8, home: []const u8) error{OutOfMemory}![]u8 {
        if (home.len > 0) {
            if (std.mem.eql(u8, raw, "~")) return allocator.dupe(u8, home);
            if (std.mem.startsWith(u8, raw, "~/")) return std.fmt.allocPrint(allocator, "{s}/{s}", .{ home, raw[2..] });
        }
        return allocator.dupe(u8, raw);
    }

    fn appendPhysical(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), path: []const u8) error{OutOfMemory}!void {
        var zbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const z = std.fmt.bufPrintZ(&zbuf, "{s}", .{path}) catch return;
        var out: [std.fs.max_path_bytes + 1]u8 = undefined;
        const resolved = pfs.finalPath(z.ptr, &out) orelse return;
        const owned = try allocator.dupe(u8, std.mem.span(resolved));
        errdefer allocator.free(owned);
        try list.append(allocator, owned);
    }
};

test "ReadDenied covers a denied path and below it, in every form a backend resolves it to" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no sandbox backend
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    try tmp.dir.createDirPath(std.testing.io, "real");
    try tmp.dir.symLink(std.testing.io, "real", "link", .{ .is_directory = true });
    try tmp.dir.createDirPath(std.testing.io, "real2");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "real2/f.txt", .data = "" });
    try tmp.dir.symLink(std.testing.io, "real2", "link2", .{ .is_directory = true });
    var buf: [6][std.fs.max_path_bytes]u8 = undefined;
    const p = struct {
        fn at(b: *[std.fs.max_path_bytes]u8, base: []const u8, rel: []const u8) []const u8 {
            return std.fmt.bufPrint(b, "{s}/{s}", .{ base, rel }) catch unreachable;
        }
    }.at;

    const deny = [_][]const u8{
        p(&buf[0], root, "secret"), // absolute
        "~/token.env", // under home
        "rel.key", // relative to the command's directory
        p(&buf[1], root, "link"), // through a symlink: matched physically too
        // Relative and through a symlink: bubblewrap binds the physical path
        // under the command's directory, which is not this process's.
        "link2/f.txt",
    };
    var sb: @import("metacodes-guard").sandbox.config.SandboxSettings = .{ .enabled = true, .deny_read = &deny };
    var ctx = ToolContext.simple(allocator);
    ctx.cwd_abs = root;
    ctx.home_dir = root;
    ctx.sandbox = &sb;
    var denied = try ReadDenied.init(allocator, &ctx);
    defer denied.deinit();

    for ([_][]const u8{ "secret", "secret/a/b.txt", "token.env", "rel.key", "link/x", "real/x", "link2/f.txt", "real2/f.txt" }) |rel|
        try std.testing.expect(denied.covers(p(&buf[2], root, rel)));
    for ([_][]const u8{ "secretx", "secret.txt", "token.envx", "other/rel.key", "realx", "real2/g.txt" }) |rel|
        try std.testing.expect(!denied.covers(p(&buf[3], root, rel)));
    // Seatbelt matches on volumes that ignore case; the comparison does too.
    try std.testing.expectEqual(builtin.os.tag == .macos, denied.covers(p(&buf[4], root, "SECRET/a")));

    sb.enabled = false;
    var off = try ReadDenied.init(allocator, &ctx);
    defer off.deinit();
    try std.testing.expect(!off.covers(p(&buf[5], root, "secret")));
}

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    workspace: []u8,
    outside: []u8,

    fn init() !TestFixture {
        if (!protocol.supported or !exec.hostSupported()) return error.SkipZigTest;
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &root_buf);
        const root = try allocator.dupe(u8, root_buf[0..len]);
        errdefer allocator.free(root);
        const workspace = try std.fs.path.join(allocator, &.{ root, "workspace" });
        errdefer allocator.free(workspace);
        const outside = try std.fs.path.join(allocator, &.{ root, "outside" });
        errdefer allocator.free(outside);
        try @import("metacodes-base").util.fs.mkdirParents(workspace);
        try @import("metacodes-base").util.fs.mkdirParents(outside);
        return .{ .tmp = tmp, .root = root, .workspace = workspace, .outside = outside };
    }

    fn deinit(self: *TestFixture) void {
        const allocator = std.testing.allocator;
        allocator.free(self.root);
        allocator.free(self.workspace);
        allocator.free(self.outside);
        self.tmp.cleanup();
    }

    fn path(self: *const TestFixture, rel: []const u8) ![]u8 {
        return std.fs.path.join(std.testing.allocator, &.{ self.root, rel });
    }

    fn write(file_path: []const u8, bytes: []const u8) !void {
        const fd = try pfs.openZ(file_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
        defer _ = pfs.close(fd);
        try std.testing.expect(pfs.writeAll(fd, bytes));
    }

    fn expectBytes(file_path: []const u8, expected: []const u8) !void {
        const fd = try pfs.openZ(file_path, .{ .ACCMODE = .RDONLY }, 0);
        defer _ = pfs.close(fd);
        const bytes = try @import("metacodes-guard").tools.common.readAllFromFdCapped(fd, std.testing.allocator, 4096);
        defer std.testing.allocator.free(bytes);
        try std.testing.expectEqualStrings(expected, bytes);
    }

    fn context(self: *const TestFixture, sb: *const @import("metacodes-guard").sandbox.config.SandboxSettings) ToolContext {
        var ctx = ToolContext.simple(std.testing.allocator);
        ctx.cwd_abs = self.workspace;
        ctx.resolve_relative_paths = true;
        ctx.sandbox = sb;
        return ctx;
    }
};

fn expectDenied(result: anyerror![]u8) !void {
    if (result) |bytes| {
        std.testing.allocator.free(bytes);
        return error.ExpectedSandboxDenial;
    } else |err| switch (err) {
        error.SandboxAccessDenied, error.FileNotFound, error.SandboxOutlineUnavailable => {},
        else => return err,
    }
}

test "L2 native filesystem sandbox: Read denies text image outline and symlink without read_state" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .deny_read = &.{fixture.outside} };
    var ctx = fixture.context(&sb);
    var rs = read_state.ReadState.init(allocator);
    defer rs.deinit();
    ctx.read_state = &rs;
    const read = @import("../tools/read.zig");
    for ([_][]const u8{ "outside/secret.txt", "outside/secret.png", "outside/secret.zig" }) |rel| {
        const path = try fixture.path(rel);
        defer allocator.free(path);
        try TestFixture.write(path, "secret-native-sandbox-marker\n");
        const args = try std.fmt.allocPrint(allocator, "{{\"file_path\":\"{s}\",\"outline\":true}}", .{path});
        defer allocator.free(args);
        try expectDenied(read.execute(&ctx, args));
        try std.testing.expect(rs.get(path) == null);
    }
    const target = try fixture.path("outside/secret.txt");
    defer allocator.free(target);
    const link = try fixture.path("workspace/link.txt");
    defer allocator.free(link);
    const tz = try allocator.dupeZ(u8, target);
    defer allocator.free(tz);
    const lz = try allocator.dupeZ(u8, link);
    defer allocator.free(lz);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(tz, lz));
    try expectDenied(read.execute(&ctx, "{\"file_path\":\"link.txt\"}"));
    try std.testing.expect(rs.get(link) == null);
}

test "L2 native filesystem sandbox: Write Edit outside and symlink denied before truncate or mkdir" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{
        .enabled = true,
        .deny_write = &.{fixture.outside},
        .excluded_commands = &.{"exec"}, // shell exclusions must not exempt file tools
    };
    const ctx = fixture.context(&sb);
    const outside = try fixture.path("outside/keep.txt");
    defer allocator.free(outside);
    try TestFixture.write(outside, "unchanged\n");
    const link = try fixture.path("workspace/escape.txt");
    defer allocator.free(link);
    const tz = try allocator.dupeZ(u8, outside);
    defer allocator.free(tz);
    const lz = try allocator.dupeZ(u8, link);
    defer allocator.free(lz);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(tz, lz));
    for ([_][]const u8{ outside, link }) |path| {
        const write_args = try std.fmt.allocPrint(allocator, "{{\"file_path\":\"{s}\",\"content\":\"damaged\"}}", .{path});
        defer allocator.free(write_args);
        try expectDenied(@import("../tools/write.zig").execute(&ctx, write_args));
        const edit_args = try std.fmt.allocPrint(allocator, "{{\"file_path\":\"{s}\",\"old_string\":\"unchanged\",\"new_string\":\"damaged\"}}", .{path});
        defer allocator.free(edit_args);
        try expectDenied(@import("../tools/edit.zig").execute(&ctx, edit_args));
        try TestFixture.expectBytes(outside, "unchanged\n");
    }
    const absent = try fixture.path("outside/new-parent/sub/file.txt");
    defer allocator.free(absent);
    const args = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\",\"content\":\"no\"}}", .{absent});
    defer allocator.free(args);
    try expectDenied(@import("../tools/write.zig").execute(&ctx, args));
    const parent = try fixture.path("outside/new-parent");
    defer allocator.free(parent);
    const pz = try allocator.dupeZ(u8, parent);
    defer allocator.free(pz);
    try std.testing.expect(!pfs.exists(pz));
    const link_dir = try fixture.path("workspace/escape-dir");
    defer allocator.free(link_dir);
    const dz = try allocator.dupeZ(u8, fixture.outside);
    defer allocator.free(dz);
    const ldz = try allocator.dupeZ(u8, link_dir);
    defer allocator.free(ldz);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(dz, ldz));
    try expectDenied(@import("../tools/write.zig").execute(&ctx, "{\"path\":\"escape-dir/new-parent/sub/file.txt\",\"content\":\"damage\"}"));
    try std.testing.expect(!pfs.exists(pz));
}

test "L2 native filesystem sandbox: allowed Read Write Edit preserve receipts state and exact nofollow" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    var ctx = fixture.context(&sb);
    var rs = read_state.ReadState.init(allocator);
    defer rs.deinit();
    ctx.read_state = &rs;
    const changes = @import("metacodes-guard").core.file_change;
    var collector = @import("../core/tool_exec.zig").Collector{ .allocator = allocator, .ctx = &ctx, .tool = "Write", .tool_use_id = "sandbox-file", .agent_depth = 0 };
    defer collector.deinit();
    ctx.file_change_sink = collector.sink();
    var effect: @import("metacodes-guard").tools.observation.EffectSlot = .{};
    ctx.effect_slot = &effect;
    const path = try fixture.path("workspace/nested/file.txt");
    defer allocator.free(path);
    const wr = try @import("../tools/write.zig").execute(&ctx, "{\"path\":\"nested/file.txt\",\"content\":\"first\\n\"}");
    defer allocator.free(wr);
    try std.testing.expect(std.mem.indexOf(u8, wr, "\"success\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, wr, "structuredPatch") != null);
    try TestFixture.expectBytes(path, "first\n");
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, "first\n"), rs.get(path).?.content_hash);
    try std.testing.expect(effect.valid);
    try std.testing.expectEqual(@import("metacodes-guard").tools.observation.BeforeState.missing, effect.effect.?.file_mutation_v1.before_state);
    effect = .{}; // a new dispatch gets a fresh observation slot
    const rd = try @import("../tools/read.zig").execute(&ctx, "{\"path\":\"nested/file.txt\"}");
    defer allocator.free(rd);
    try std.testing.expect(std.mem.indexOf(u8, rd, "1\tfirst") != null);
    const ed = try @import("../tools/edit.zig").execute(&ctx, "{\"file_path\":\"nested/file.txt\",\"old_string\":\"first\",\"new_string\":\"second\"}");
    defer allocator.free(ed);
    try std.testing.expect(std.mem.indexOf(u8, ed, "gitDiff") != null);
    try TestFixture.expectBytes(path, "second\n");
    try std.testing.expectEqual(std.hash.Wyhash.hash(0, "second\n"), rs.get(path).?.content_hash);
    try std.testing.expectEqual(@as(usize, 2), collector.items.items.len);
    try std.testing.expectEqual(changes.Kind.created, collector.items.items[0].kind);
    try std.testing.expectEqual(changes.Status.applied, collector.items.items[1].status);
    try std.testing.expect(collector.items.items[1].diff_complete);
    try std.testing.expect(effect.effect != null);
    try std.testing.expect(effect.valid);
    try std.testing.expectEqual(@import("metacodes-guard").tools.observation.BeforeState.known, effect.effect.?.file_mutation_v1.before_state);
    try std.testing.expectEqual(@as(usize, 7), effect.effect.?.file_mutation_v1.after_bytes);

    ctx.project_write_exclusive_create = true;
    try expectDenied(@import("../tools/write.zig").execute(&ctx, "{\"path\":\"nested/file.txt\",\"content\":\"damage\"}"));
    try TestFixture.expectBytes(path, "second\n");
    ctx.project_write_exclusive_create = false;

    // Exact recovery must keep the no-follow RDWR fd and compare on it before
    // writing. A stale source and a symlink are both rejected unchanged.
    ctx.project_edit_mode = .whole_file_exact;
    try std.testing.expectError(error.ExactRecoverySourceChanged, @import("../tools/edit.zig").execute(&ctx, "{\"file_path\":\"nested/file.txt\",\"old_string\":\"wrong\",\"new_string\":\"damage\"}"));
    const exact = try @import("../tools/edit.zig").execute(&ctx, "{\"file_path\":\"nested/file.txt\",\"old_string\":\"second\\n\",\"new_string\":\"third\\n\"}");
    defer allocator.free(exact);
    try TestFixture.expectBytes(path, "third\n");
    const link = try fixture.path("workspace/exact-link.txt");
    defer allocator.free(link);
    const tz = try allocator.dupeZ(u8, path);
    defer allocator.free(tz);
    const lz = try allocator.dupeZ(u8, link);
    defer allocator.free(lz);
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(tz, lz));
    try expectDenied(@import("../tools/edit.zig").execute(&ctx, "{\"file_path\":\"exact-link.txt\",\"old_string\":\"third\\n\",\"new_string\":\"damage\"}"));
    try TestFixture.expectBytes(path, "third\n");
}

test "L2 native filesystem sandbox: NotebookEdit reads and mutations are confined" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const notebook = "{\"cells\":[{\"id\":\"one\",\"cell_type\":\"code\",\"source\":\"old\"}],\"metadata\":{}}";
    const inside = try fixture.path("workspace/book.ipynb");
    defer allocator.free(inside);
    const outside = try fixture.path("outside/book.ipynb");
    defer allocator.free(outside);
    try TestFixture.write(inside, notebook);
    try TestFixture.write(outside, notebook);
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .deny_write = &.{fixture.outside} };
    var ctx = fixture.context(&sb);
    const edit = @import("../tools/notebook_edit.zig");
    const allowed = try edit.execute(&ctx, "{\"notebook_path\":\"book.ipynb\",\"cell_id\":\"one\",\"new_source\":\"new\"}");
    defer allocator.free(allowed);
    try std.testing.expect(std.mem.indexOf(u8, allowed, "\"success\":true") != null);
    const args = try std.fmt.allocPrint(allocator, "{{\"notebook_path\":\"{s}\",\"cell_id\":\"one\",\"new_source\":\"damage\"}}", .{outside});
    defer allocator.free(args);
    try expectDenied(edit.execute(&ctx, args));
    try TestFixture.expectBytes(outside, notebook);
    const hidden = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .deny_read = &.{fixture.outside} };
    ctx.sandbox = &hidden;
    try expectDenied(edit.execute(&ctx, args));
    try TestFixture.expectBytes(outside, notebook);
}

test "L2 native filesystem sandbox: descriptor stays bound across path replacement" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .deny_write = &.{fixture.outside} };
    const ctx = fixture.context(&sb);
    const original = try fixture.path("workspace/original.txt");
    defer allocator.free(original);
    const moved = try fixture.path("workspace/moved.txt");
    defer allocator.free(moved);
    const outside = try fixture.path("outside/keep.txt");
    defer allocator.free(outside);
    try TestFixture.write(original, "first\n");
    try TestFixture.write(outside, "unchanged\n");
    const fd = try open(&ctx, original, .{ .ACCMODE = .RDWR, .NOFOLLOW = true }, 0, false);
    defer _ = pfs.close(fd);
    const oz = try allocator.dupeZ(u8, original);
    defer allocator.free(oz);
    const mz = try allocator.dupeZ(u8, moved);
    defer allocator.free(mz);
    const tz = try allocator.dupeZ(u8, outside);
    defer allocator.free(tz);
    try std.testing.expectEqual(@as(c_int, 0), pfs.renameReplace(oz, mz));
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(tz, oz));
    try std.testing.expect(pfs.writeAll(fd, "other\n"));
    try TestFixture.expectBytes(moved, "other\n");
    try TestFixture.expectBytes(outside, "unchanged\n");
    try std.testing.expect(std.c.fcntl(fd, std.c.F.GETFD) & std.c.FD_CLOEXEC != 0);
}

test "L2 native filesystem sandbox: closed stdin keeps helper stderr out of the protocol" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const real_helper = try helperPath(allocator);
    defer allocator.free(real_helper);
    const helper_quoted = try shellQuote(allocator, real_helper);
    defer allocator.free(helper_quoted);
    const wrapper = try fixture.path("workspace/diagnostic helper");
    defer allocator.free(wrapper);
    const wrapper_z = try allocator.dupeZ(u8, wrapper);
    defer allocator.free(wrapper_z);
    const marker = try fixture.path("workspace/wrapper-ran");
    defer allocator.free(marker);
    const marker_quoted = try shellQuote(allocator, marker);
    defer allocator.free(marker_quoted);
    const script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\nprintf 'wrapper-used\\n' > {s}\nprintf 'helper stderr diagnostic\\n' >&2\nexec {s}\n",
        .{ marker_quoted, helper_quoted },
    );
    defer allocator.free(script);
    try TestFixture.write(wrapper, script);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(wrapper_z, 0o755));
    const path = try fixture.path("workspace/read.txt");
    defer allocator.free(path);
    try TestFixture.write(path, "closed-stdin-readable\n");
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    var ctx = fixture.context(&sb);
    // The forked probe owns its allocations and environment; neither closing
    // stdin nor selecting the diagnostic wrapper changes the test runner.
    ctx.allocator = std.heap.page_allocator;
    platform.process.forkSerialLock();
    const pid = std.c.fork();
    platform.process.forkSerialUnlock();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        platform.paths.setEnv("METACODES_SANDBOX_HELPER", wrapper_z);
        _ = std.c.close(0);
        const result = @import("../tools/read.zig").execute(&ctx, "{\"path\":\"read.txt\"}") catch std.c._exit(1);
        const correct = std.mem.indexOf(u8, result, "1\tclosed-stdin-readable") != null;
        std.c._exit(if (correct) 0 else 2);
    }
    var reaped = false;
    defer if (!reaped) {
        _ = std.c.kill(pid, std.c.SIG.KILL);
        var status: c_int = 0;
        while (std.c.waitpid(pid, &status, 0) < 0 and pfs.lastErrnoIs(.INTR)) {}
    };
    const time = @import("metacodes-base").util.time;
    const deadline = time.nowMs() + 30_000;
    while (true) {
        var status: c_int = 0;
        const waited = std.c.waitpid(pid, &status, 1); // WNOHANG
        if (waited == pid) {
            reaped = true;
            try std.testing.expectEqual(@as(c_int, 0), status);
            break;
        }
        if (waited < 0 and !pfs.lastErrnoIs(.INTR)) return error.TestChildWaitFailed;
        if (time.nowMs() >= deadline) return error.TestChildTimeout;
        time.sleepMs(10);
    }
    try TestFixture.expectBytes(marker, "wrapper-used\n");
}

test "L2 native filesystem sandbox: missing or relative host helper fails closed before mkdir" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const original = try helperPath(allocator);
    defer allocator.free(original);
    const original_z = try allocator.dupeZ(u8, original);
    defer allocator.free(original_z);
    // The build provides this variable; restore it even on failed assertions.
    defer platform.paths.setEnv("METACODES_SANDBOX_HELPER", original_z);
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .fail_if_unavailable = false };
    const ctx = fixture.context(&sb);
    platform.paths.setEnv("METACODES_SANDBOX_HELPER", "./untrusted-project-helper");
    try std.testing.expectError(error.SandboxHelperUnavailable, @import("../tools/write.zig").execute(&ctx, "{\"path\":\"new/sub/file.txt\",\"content\":\"damage\"}"));
    const missing = try fixture.path("workspace/absent-helper");
    defer allocator.free(missing);
    const missing_z = try allocator.dupeZ(u8, missing);
    defer allocator.free(missing_z);
    platform.paths.setEnv("METACODES_SANDBOX_HELPER", missing_z);
    try std.testing.expectError(error.SandboxHelperProtocol, @import("../tools/write.zig").execute(&ctx, "{\"path\":\"new/sub/file.txt\",\"content\":\"damage\"}"));
    const parent = try fixture.path("workspace/new");
    defer allocator.free(parent);
    const pz = try allocator.dupeZ(u8, parent);
    defer allocator.free(pz);
    try std.testing.expect(!pfs.exists(pz));
}

test "native filesystem sandbox: the installed helper comes from the library's directory, then the executable's, then the bundle's bin" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    for ([_][]const u8{ "bundle/lib", "bundle/bin", "host" }) |dir| try tmp.dir.createDirPath(std.testing.io, dir);
    const library = try std.fs.path.join(allocator, &.{ root, "bundle", "lib", "agentcore" });
    defer allocator.free(library);
    const executable = try std.fs.path.join(allocator, &.{ root, "host", "python" });
    defer allocator.free(executable);

    try std.testing.expectError(error.SandboxHelperUnavailable, installedHelper(allocator, library, executable));
    try std.testing.expectError(error.SandboxHelperUnavailable, installedHelper(allocator, null, null));
    for ([_][2][]const u8{ .{ "bundle", "bin" }, .{ "host", "" }, .{ "bundle", "lib" } }) |place| {
        const expected = try std.fs.path.join(allocator, &.{ root, place[0], place[1], HELPER_NAME });
        defer allocator.free(expected);
        try TestFixture.write(expected, "helper");
        const found = try installedHelper(allocator, library, executable);
        defer allocator.free(found);
        try std.testing.expectEqualStrings(expected, found);
    }
    const beside_executable = try std.fs.path.join(allocator, &.{ root, "host", HELPER_NAME });
    defer allocator.free(beside_executable);
    const static_host = try installedHelper(allocator, null, executable);
    defer allocator.free(static_host);
    try std.testing.expectEqualStrings(beside_executable, static_host);
}

test "L2 native filesystem sandbox: a file is renamed only where the sandbox may write" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .deny_write = &.{fixture.outside} };
    const ctx = fixture.context(&sb);
    var paths: [4][]u8 = undefined;
    for (&paths, [_][]const u8{ "workspace/from.txt", "workspace/to.txt", "outside/from.txt", "outside/to.txt" }) |*slot, rel| slot.* = try fixture.path(rel);
    defer for (paths) |path| allocator.free(path);
    try TestFixture.write(paths[0], "inside\n");
    try TestFixture.write(paths[2], "outside\n");
    try renameBound(&ctx, paths[0], paths[1]);
    try TestFixture.expectBytes(paths[1], "inside\n");
    for ([_][2][]const u8{ .{ paths[2], paths[3] }, .{ paths[1], paths[3] }, .{ paths[2], paths[0] } }) |pair|
        try std.testing.expectError(error.WriteError, renameBound(&ctx, pair[0], pair[1]));
    try TestFixture.expectBytes(paths[1], "inside\n");
    try TestFixture.expectBytes(paths[2], "outside\n");
    for ([_][]const u8{ paths[0], paths[3] }) |path| {
        const z = try allocator.dupeZ(u8, path);
        defer allocator.free(z);
        try std.testing.expect(!pfs.exists(z.ptr));
    }
}

test "native filesystem sandbox: unsupported hosts refuse explicit sandbox settings" {
    if (comptime protocol.supported) return error.SkipZigTest;
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true, .fail_if_unavailable = false };
    var ctx = ToolContext.simple(std.testing.allocator);
    ctx.sandbox = &sb;
    try std.testing.expectError(error.SandboxUnavailable, open(&ctx, "unreachable", .{ .ACCMODE = .RDONLY }, 0, false));
    try std.testing.expectError(error.SandboxUnavailable, open(&ctx, "unreachable", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644, true));
    const argv = [_]?[*:0]const u8{ "unreachable", null };
    try std.testing.expectError(error.SandboxUnavailable, wrapArgv(&ctx, &argv));
}

const ElsewhereFixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    rs: read_state.ReadState,
    ctx: ToolContext,

    fn init(self: *ElsewhereFixture) !void {
        const allocator = std.testing.allocator;
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .rs = read_state.ReadState.init(allocator), .ctx = ToolContext.simple(allocator) };
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const process_dir = pfs.getCwd(&cwd_buf) orelse return error.SkipZigTest;
        try std.testing.expect(!std.mem.eql(u8, process_dir, self.root));
        self.ctx.cwd_abs = self.root;
        self.ctx.resolve_relative_paths = false;
        self.ctx.read_state = &self.rs;
    }

    fn deinit(self: *ElsewhereFixture) void {
        self.rs.deinit();
        self.tmp.cleanup();
    }

    fn create(self: *ElsewhereFixture, comptime suffix: []const u8, data: []const u8) ![]u8 {
        const allocator = std.testing.allocator;
        const name = try std.fmt.allocPrint(allocator, "only-in-cwd-abs-{s}" ++ suffix, .{std.fs.path.basename(self.root)});
        errdefer allocator.free(name);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const in_process_dir = try std.fs.path.joinZ(allocator, &.{ pfs.getCwd(&cwd_buf).?, name });
        defer allocator.free(in_process_dir);
        try std.testing.expect(!pfs.exists(in_process_dir.ptr));
        return name;
    }

    fn target(self: *const ElsewhereFixture, name: []const u8) ![]u8 {
        return std.fs.path.join(std.testing.allocator, &.{ self.root, name });
    }
};

fn runTool(comptime tool: type, ctx: *const ToolContext, args: anytype) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, args, .{});
    defer std.testing.allocator.free(json);
    return tool.execute(ctx, json);
}

test "unsandboxed Write checks that a relative path in cwd_abs was read before it overwrites it" {
    var fixture: ElsewhereFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const name = try fixture.create(".txt", "original\n");
    defer std.testing.allocator.free(name);
    const target = try fixture.target(name);
    defer std.testing.allocator.free(target);
    try std.testing.expectError(error.NotRead, runTool(@import("../tools/write.zig"), &fixture.ctx, .{ .file_path = name, .content = "overwritten\n" }));
    try TestFixture.expectBytes(target, "original\n");
}

test "unsandboxed Read and Edit read and write a relative path in cwd_abs" {
    var fixture: ElsewhereFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const name = try fixture.create(".txt", "original\n");
    defer std.testing.allocator.free(name);
    const target = try fixture.target(name);
    defer std.testing.allocator.free(target);
    const read = try runTool(@import("../tools/read.zig"), &fixture.ctx, .{ .file_path = name });
    defer std.testing.allocator.free(read);
    try std.testing.expect(std.mem.indexOf(u8, read, "original") != null);
    const edited = try runTool(@import("../tools/edit.zig"), &fixture.ctx, .{ .file_path = name, .old_string = "original", .new_string = "edited" });
    defer std.testing.allocator.free(edited);
    try TestFixture.expectBytes(target, "edited\n");
}

test "unsandboxed ApplyPatch reads and writes a relative path in cwd_abs" {
    var fixture: ElsewhereFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const name = try fixture.create(".txt", "original\n");
    defer std.testing.allocator.free(name);
    const target = try fixture.target(name);
    defer std.testing.allocator.free(target);
    const patch = try std.fmt.allocPrint(std.testing.allocator, "*** Begin Patch\n*** Update File: {s}\n@@\n-original\n+patched\n*** End Patch\n", .{name});
    defer std.testing.allocator.free(patch);
    const patched = try runTool(@import("../tools/apply_patch.zig"), &fixture.ctx, .{ .patch = patch });
    defer std.testing.allocator.free(patched);
    try TestFixture.expectBytes(target, "patched\n");
}

test "unsandboxed NotebookEdit reads and writes a relative path in cwd_abs" {
    var fixture: ElsewhereFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const name = try fixture.create(".ipynb", "{\"cells\":[{\"id\":\"one\",\"cell_type\":\"code\",\"source\":\"old\"}],\"metadata\":{}}");
    defer std.testing.allocator.free(name);
    const target = try fixture.target(name);
    defer std.testing.allocator.free(target);
    const notebook = try runTool(@import("../tools/notebook_edit.zig"), &fixture.ctx, .{ .notebook_path = name, .cell_id = "one", .new_source = "new" });
    defer std.testing.allocator.free(notebook);
    try std.testing.expect(std.mem.indexOf(u8, notebook, "\"success\":true") != null);
    const fd = try pfs.openZ(target, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(fd);
    const bytes = try @import("metacodes-guard").tools.common.readAllFromFdCapped(fd, std.testing.allocator, 4096);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"new\"") != null);
}

test "unsandboxed Glob lists cwd_abs, not the process directory" {
    var fixture: ElsewhereFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const name = try fixture.create(".txt", "original\n");
    defer std.testing.allocator.free(name);
    const listed = try runTool(@import("../tools/glob.zig"), &fixture.ctx, .{ .pattern = name });
    defer std.testing.allocator.free(listed);
    errdefer std.debug.print("Glob: {s}\n", .{listed});
    try std.testing.expect(std.mem.indexOf(u8, listed, name) != null);
    try std.testing.expect(std.mem.indexOf(u8, listed, "zig-cache") == null);
}

test "unsandboxed Grep searches cwd_abs, not the process directory" {
    var fixture: ElsewhereFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const token = std.fs.path.basename(fixture.root);
    const name = try fixture.create(".txt", token);
    defer std.testing.allocator.free(name);
    const found = try runTool(@import("../tools/grep.zig"), &fixture.ctx, .{ .pattern = token, .output_mode = "files_with_matches" });
    defer std.testing.allocator.free(found);
    errdefer std.debug.print("Grep: {s}\n", .{found});
    try std.testing.expect(std.mem.indexOf(u8, found, name) != null);
    try std.testing.expect(std.mem.indexOf(u8, found, "zig-cache") == null);
}

const IdentityFixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    detail: ?[]const u8 = null,
    ctx: ToolContext,

    fn init(self: *IdentityFixture) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .ctx = ToolContext.simple(std.testing.allocator) };
        errdefer self.tmp.cleanup();
        self.root = self.root_buf[0..try self.tmp.dir.realPath(std.testing.io, &self.root_buf)];
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "read.txt", .data = "read\n" });
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "write.txt", .data = "write\n" });
        self.ctx.cwd_abs = self.root;
        self.ctx.error_detail = &self.detail;
    }

    fn deinit(self: *IdentityFixture) void {
        self.clearDetail();
        file_identity_unavailable_for_test = false;
        self.tmp.cleanup();
    }

    fn clearDetail(self: *IdentityFixture) void {
        if (self.detail) |text| std.testing.allocator.free(text);
        self.detail = null;
    }

    fn opened(self: *IdentityFixture, name: []const u8) !OpenedFile {
        const path = try std.fs.path.join(std.testing.allocator, &.{ self.root, name });
        defer std.testing.allocator.free(path);
        const fd = try pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0);
        defer _ = pfs.close(fd);
        return describeOpened(&self.ctx, fd);
    }

    fn expectRefused(self: *IdentityFixture, name: []const u8, read: OpenedFile, reason: []const u8) !void {
        self.clearDetail();
        try std.testing.expectError(error.PermissionDenied, expectSameFile(&self.ctx, name, read));
        try std.testing.expect(std.mem.indexOf(u8, self.detail.?, reason) != null);
    }
};

test "Edit refuses to write a file whose identity differs from the one it read" {
    var fixture: IdentityFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var read = try fixture.opened("read.txt");
    defer read.deinit(std.testing.allocator);
    try std.testing.expect(read.identity != null);
    try expectSameFile(&fixture.ctx, "read.txt", read);
    try fixture.expectRefused("write.txt", read, "is not the file it read");
    const write_path = try std.fs.path.join(std.testing.allocator, &.{ fixture.root, "write.txt" });
    defer std.testing.allocator.free(write_path);
    try TestFixture.expectBytes(write_path, "write\n");
}

test "Edit compares physical paths when no file identity is available and allows the write when neither is known" {
    var fixture: IdentityFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    file_identity_unavailable_for_test = true;
    var read = try fixture.opened("read.txt");
    defer read.deinit(std.testing.allocator);
    try std.testing.expect(read.identity == null);
    if (read.physical == null) return error.SkipZigTest;
    try expectSameFile(&fixture.ctx, "read.txt", read);
    try fixture.expectRefused("write.txt", read, "is not the file it read");
    try expectSameFile(&fixture.ctx, "write.txt", .{});
}

test "Edit edits a file on a volume without file identities" {
    const allocator = std.testing.allocator;
    var fixture: IdentityFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    file_identity_unavailable_for_test = true;
    var rs = read_state.ReadState.init(allocator);
    defer rs.deinit();
    fixture.ctx.read_state = &rs;
    const read = try @import("../tools/read.zig").execute(&fixture.ctx, "{\"file_path\":\"read.txt\"}");
    defer allocator.free(read);
    const edited = try @import("../tools/edit.zig").execute(&fixture.ctx, "{\"file_path\":\"read.txt\",\"old_string\":\"read\",\"new_string\":\"edited\"}");
    defer allocator.free(edited);
    const target = try std.fs.path.join(allocator, &.{ fixture.root, "read.txt" });
    defer allocator.free(target);
    try TestFixture.expectBytes(target, "edited\n");
}

test "Edit refuses when the file it read is gone but not when it can no longer read the file" {
    var fixture: IdentityFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var read = try fixture.opened("read.txt");
    defer read.deinit(std.testing.allocator);
    try fixture.tmp.dir.deleteFile(std.testing.io, "read.txt");
    try fixture.expectRefused("read.txt", read, "is no longer at that path");

    if (builtin.os.tag == .windows) return;
    var writable = try fixture.opened("write.txt");
    defer writable.deinit(std.testing.allocator);
    const write_path = try std.fs.path.joinZ(std.testing.allocator, &.{ fixture.root, "write.txt" });
    defer std.testing.allocator.free(write_path);
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(write_path.ptr, 0o200));
    defer _ = pfs.chmod(write_path.ptr, 0o644);
    if (pfs.openZ(write_path, .{ .ACCMODE = .RDONLY }, 0)) |fd| {
        pfs.close(fd);
        return error.SkipZigTest;
    } else |_| {}
    try expectSameFile(&fixture.ctx, "write.txt", writable);
    try fixture.expectRefused("read.txt", writable, "is no longer at that path");
}

test "openForWrite on a FIFO returns an error at once instead of waiting for a reader" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const fifo = try std.fs.path.joinZ(a, &.{ root, "pipe.txt" });
    defer a.free(fifo);
    try std.testing.expectEqual(@as(c_int, 0), pfs.makeFifo(fifo.ptr, 0o600));
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx: ToolContext = .{ .allocator = a, .cwd_abs = root, .error_detail = &detail };
    try std.testing.expectError(error.NotRegularFile, openForWrite(&ctx, "Write", fifo, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644, false));
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "FIFO") != null);
}

test "expectSameFile reports actual errno when verification open fails with non-ENOENT error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: IdentityFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var read = try fixture.opened("read.txt");
    defer read.deinit(std.testing.allocator);
    fixture.clearDetail();
    try std.testing.expectError(error.PermissionDenied, expectSameFile(&fixture.ctx, "read.txt/child", read));
    try std.testing.expect(std.mem.indexOf(u8, fixture.detail.?, "failed while verifying the file before writing") != null);
    try std.testing.expect(std.mem.indexOf(u8, fixture.detail.?, "NOTDIR") != null);
}

test "sandboxed directory outside write scope stays SandboxAccessDenied while allowed directory reports IsADirectory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(std.testing.io, "workspace/inside_dir");
    try fixture.tmp.dir.createDirPath(std.testing.io, "outside/outside_dir");
    const inside_dir = try std.fs.path.join(a, &.{ fixture.workspace, "inside_dir" });
    defer a.free(inside_dir);
    const outside_dir = try std.fs.path.join(a, &.{ fixture.outside, "outside_dir" });
    defer a.free(outside_dir);
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    const Fake = struct {
        fn answer(_: []const u8, _: protocol.Operation) anyerror!?pfs.Fd {
            pfs.setErrno(.ISDIR);
            return error.SandboxAccessDenied;
        }
    };
    const prev = helper_for_test;
    helper_for_test = Fake.answer;
    defer helper_for_test = prev;
    {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = fixture.workspace, .sandbox = &sb, .error_detail = &detail };
        try std.testing.expectError(error.IsADirectory, openForWrite(&ctx, "Write", inside_dir, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644, false));
        try std.testing.expect(std.mem.indexOf(u8, detail.?, "is a directory, not a file") != null);
    }
    {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = fixture.workspace, .sandbox = &sb, .error_detail = &detail };
        try std.testing.expectError(error.SandboxAccessDenied, openForWrite(&ctx, "Write", outside_dir, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644, false));
        try std.testing.expect(detail == null);
    }
}

test "sandboxed non-allowlisted errno stays SandboxAccessDenied" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    const Fake = struct {
        fn answer(_: []const u8, _: protocol.Operation) anyerror!?pfs.Fd {
            pfs.setErrno(.IO);
            return error.SandboxAccessDenied;
        }
    };
    const prev = helper_for_test;
    helper_for_test = Fake.answer;
    defer helper_for_test = prev;
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx: ToolContext = .{ .allocator = a, .cwd_abs = fixture.workspace, .sandbox = &sb, .error_detail = &detail };
    try std.testing.expectError(error.SandboxAccessDenied, openForWrite(&ctx, "Write", "file.txt", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644, false));
    try std.testing.expect(detail == null);
}

test "sandboxed symlink escaping write scope and readable outside directory stay SandboxAccessDenied" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(std.testing.io, "outside/secret_dir");
    try fixture.tmp.dir.createDirPath(std.testing.io, "workspace/allowed_dir");
    const outside_dir = try std.fs.path.join(a, &.{ fixture.outside, "secret_dir" });
    defer a.free(outside_dir);
    try fixture.tmp.dir.symLink(std.testing.io, outside_dir, "workspace/escape_link", .{ .is_directory = true });
    const escape_link = try std.fs.path.join(a, &.{ fixture.workspace, "escape_link" });
    defer a.free(escape_link);
    const allowed_dir = try std.fs.path.join(a, &.{ fixture.workspace, "allowed_dir" });
    defer a.free(allowed_dir);
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    const Fake = struct {
        fn answer(_: []const u8, _: protocol.Operation) anyerror!?pfs.Fd {
            pfs.setErrno(.ISDIR);
            return error.SandboxAccessDenied;
        }
    };
    const prev = helper_for_test;
    helper_for_test = Fake.answer;
    defer helper_for_test = prev;
    for ([_][]const u8{ escape_link, outside_dir }) |target| {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = fixture.workspace, .sandbox = &sb, .error_detail = &detail };
        try std.testing.expectError(error.SandboxAccessDenied, openReadForWrite(&ctx, target));
        try std.testing.expect(detail == null);
    }
    {
        var detail: ?[]const u8 = null;
        defer if (detail) |d| a.free(d);
        const ctx: ToolContext = .{ .allocator = a, .cwd_abs = fixture.workspace, .sandbox = &sb, .error_detail = &detail };
        try std.testing.expectError(error.IsADirectory, openReadForWrite(&ctx, allowed_dir));
        const expected = try std.fmt.allocPrint(a, "'{s}' is a directory, not a file: pass the path of a file in it.", .{allowed_dir});
        defer a.free(expected);
        try std.testing.expectEqualStrings(expected, detail.?);
    }
}

test "renameBound rollback failure keeps both ENOSPC cause and temporary file path" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var fixture = try TestFixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/from.txt", .data = "old" });
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/to.txt", .data = "new" });
    const from_path = try std.fs.path.join(a, &.{ fixture.workspace, "from.txt" });
    defer a.free(from_path);
    const to_path = try std.fs.path.join(a, &.{ fixture.workspace, "to.txt" });
    defer a.free(to_path);
    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    const Fake = struct {
        var calls: usize = 0;
        fn answer(_: []const u8, op: protocol.Operation) anyerror!?pfs.Fd {
            if (op != .rename) return error.TestUnexpectedOperation;
            calls += 1;
            if (calls == 1) {
                pfs.setErrno(.EXIST);
                return error.SandboxAccessDenied;
            }
            if (calls == 2) return null;
            pfs.setErrno(.NOSPC);
            return error.SandboxAccessDenied;
        }
    };
    Fake.calls = 0;
    const prev = helper_for_test;
    helper_for_test = Fake.answer;
    defer helper_for_test = prev;
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx: ToolContext = .{ .allocator = a, .cwd_abs = fixture.workspace, .sandbox = &sb, .error_detail = &detail };
    try std.testing.expectError(error.WriteError, renameBound(&ctx, from_path, to_path));
    try std.testing.expect(detail != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "disk is full") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "ENOSPC") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail.?, "the file is now at '") != null);
}

test "absolute Read, Write, and Edit succeed when cwd_abs is empty and process cwd is deleted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var saved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved = pfs.getCwd(&saved_buf) orelse return error.SkipZigTest;
    const saved_z = try a.dupeZ(u8, saved);
    defer a.free(saved_z);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "dead_cwd");
    try tmp.dir.createDirPath(std.testing.io, "target");
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const dead_cwd = try std.fs.path.joinZ(a, &.{ root, "dead_cwd" });
    defer a.free(dead_cwd);
    const target_file = try std.fs.path.join(a, &.{ root, "target", "note.txt" });
    defer a.free(target_file);

    try std.testing.expectEqual(@as(c_int, 0), pfs.chdir(dead_cwd.ptr));
    defer _ = pfs.chdir(saved_z.ptr);
    try std.testing.expectEqual(@as(c_int, 0), pfs.rmdir(dead_cwd.ptr));

    var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (pfs.getCwd(&probe_buf) != null) return error.SkipZigTest;

    var rs = read_state.ReadState.init(a);
    defer rs.deinit();
    const ctx: ToolContext = .{ .allocator = a, .read_state = &rs };

    const resolved = try absolutePath(&ctx, a, target_file);
    defer a.free(resolved);
    try std.testing.expectEqualStrings(target_file, resolved);
    try std.testing.expectError(error.WriteError, absolutePath(&ctx, a, "relative.txt"));

    const write_args = try std.fmt.allocPrint(a, "{{\"file_path\":{f},\"content\":\"before\\n\"}}", .{std.json.fmt(target_file, .{})});
    defer a.free(write_args);
    const written = try @import("../tools/write.zig").execute(&ctx, write_args);
    defer a.free(written);

    const read_args = try std.fmt.allocPrint(a, "{{\"file_path\":{f}}}", .{std.json.fmt(target_file, .{})});
    defer a.free(read_args);
    const read_out = try @import("../tools/read.zig").execute(&ctx, read_args);
    defer a.free(read_out);
    try std.testing.expect(std.mem.indexOf(u8, read_out, "before") != null);

    const edit_args = try std.fmt.allocPrint(a, "{{\"file_path\":{f},\"old_string\":\"before\",\"new_string\":\"after\"}}", .{std.json.fmt(target_file, .{})});
    defer a.free(edit_args);
    const edited = try @import("../tools/edit.zig").execute(&ctx, edit_args);
    defer a.free(edited);

    try TestFixture.expectBytes(target_file, "after\n");
}

test "resolvePathFor keeps Windows cwd_abs drive for root-relative paths and only skips getCwd for self-anchored paths" {
    const a = std.testing.allocator;

    const rooted = try resolvePathFor(.windows, "D:\\workspace\\proj", a, "\\foo\\bar.txt");
    defer a.free(rooted);
    try std.testing.expectEqualStrings("D:\\foo\\bar.txt", rooted);

    const drive_abs = try resolvePathFor(.windows, "", a, "C:\\dir\\sub\\..\\file.txt");
    defer a.free(drive_abs);
    try std.testing.expectEqualStrings("C:\\dir\\file.txt", drive_abs);

    const unc_abs = try resolvePathFor(.windows, "", a, "\\\\server\\share\\a\\..\\b.txt");
    defer a.free(unc_abs);
    try std.testing.expectEqualStrings("\\\\server\\share\\b.txt", unc_abs);

    try std.testing.expect(!isSelfAnchoredFor(.windows, "\\foo"));
    try std.testing.expect(!isSelfAnchoredFor(.windows, "/foo"));
    try std.testing.expect(!isSelfAnchoredFor(.windows, "C:foo"));
    try std.testing.expect(!isSelfAnchoredFor(.windows, "foo\\bar"));
    try std.testing.expect(isSelfAnchoredFor(.windows, "C:\\foo"));
    try std.testing.expect(isSelfAnchoredFor(.windows, "\\\\server\\share\\foo"));
    try std.testing.expect(isSelfAnchoredFor(.windows, "\\\\?\\C:\\foo"));
    try std.testing.expect(isSelfAnchoredFor(.linux, "/tmp/foo"));
    try std.testing.expect(!isSelfAnchoredFor(.linux, "tmp/foo"));
}

test "openForReplace does not retry write-only when sandbox helper replies PERM, and does retry on ACCES" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    const a = std.testing.allocator;
    const AccMode = @FieldType(pfs.O, "ACCMODE");
    const MockHelper = struct {
        var reply_errno: std.c.E = .PERM;
        var open_requests: usize = 0;
        var modes: [4]AccMode = undefined;

        fn answer(path: []const u8, operation: protocol.Operation) anyerror!?pfs.Fd {
            const open_op = switch (operation) {
                .open => |op| op,
                .unlink, .rename => return error.TestUnexpectedOperation,
            };
            if (open_requests < modes.len) modes[open_requests] = open_op.flags.ACCMODE;
            open_requests += 1;

            var pair: [2]c_int = undefined;
            if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair) != 0) return error.SandboxHelperUnavailable;
            var closed = false;
            errdefer if (!closed) {
                _ = std.c.close(pair[0]);
                _ = std.c.close(pair[1]);
            };

            try protocol.sendRequest(pair[0], .{ .path = path, .operation = operation });

            var req_header: [protocol.header_size]u8 = undefined;
            var got: usize = 0;
            while (got < req_header.len) {
                const n = std.c.read(pair[1], req_header[got..].ptr, req_header.len - got);
                if (n < 0 and pfs.lastErrnoIs(.INTR)) continue;
                if (n <= 0) return error.SandboxHelperProtocol;
                got += @intCast(n);
            }
            if (std.mem.readInt(u32, req_header[0..4], .little) != protocol.magic) return error.SandboxHelperProtocol;
            if (std.mem.readInt(u32, req_header[4..8], .little) != path.len) return error.SandboxHelperProtocol;
            if ((std.mem.readInt(u32, req_header[8..12], .little) & 3) != @intFromEnum(open_op.flags.ACCMODE)) return error.SandboxHelperProtocol;

            var frame: [protocol.response_size]u8 = undefined;
            std.mem.writeInt(u32, frame[0..4], protocol.magic, .little);
            std.mem.writeInt(u32, frame[4..8], @intCast(@intFromEnum(reply_errno)), .little);
            var sent: usize = 0;
            while (sent < frame.len) {
                const n = std.c.send(pair[1], frame[sent..].ptr, frame.len - sent, if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0);
                if (n < 0 and pfs.lastErrnoIs(.INTR)) continue;
                if (n <= 0) return error.SandboxHelperProtocol;
                sent += @intCast(n);
            }

            const result = protocol.receiveResponse(pair[0], operation);
            const saved = pfs.lastErrno();
            _ = std.c.close(pair[0]);
            _ = std.c.close(pair[1]);
            closed = true;
            if (pfs.errnoTag(saved)) |tag| pfs.setErrno(tag);
            return result;
        }
    };

    const sb = @import("metacodes-guard").sandbox.config.SandboxSettings{ .enabled = true };
    var detail: ?[]const u8 = null;
    defer if (detail) |d| a.free(d);
    const ctx: ToolContext = .{ .allocator = a, .cwd_abs = "/tmp", .sandbox = &sb, .error_detail = &detail };
    const prev = helper_for_test;
    helper_for_test = MockHelper.answer;
    defer helper_for_test = prev;

    MockHelper.reply_errno = .PERM;
    MockHelper.open_requests = 0;
    pfs.setErrno(.SUCCESS);
    try std.testing.expectError(
        error.SandboxAccessDenied,
        openForReplace(&ctx, "Write", "/tmp/covered.txt", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o666, false),
    );
    try std.testing.expectEqual(@as(usize, 1), MockHelper.open_requests);
    try std.testing.expectEqual(AccMode.RDWR, MockHelper.modes[0]);
    try std.testing.expect(pfs.lastErrnoIs(.PERM));
    try std.testing.expect(!pfs.lastErrnoIs(.ACCES));

    MockHelper.reply_errno = .ACCES;
    MockHelper.open_requests = 0;
    pfs.setErrno(.SUCCESS);
    try std.testing.expectError(
        error.SandboxAccessDenied,
        openForReplace(&ctx, "Write", "/tmp/writeonly.txt", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o666, false),
    );
    try std.testing.expect(pfs.lastErrnoIs(.ACCES));
    try std.testing.expect(!pfs.lastErrnoIs(.PERM));
    try std.testing.expectEqual(@as(usize, 2), MockHelper.open_requests);
    try std.testing.expectEqual(AccMode.RDWR, MockHelper.modes[0]);
    try std.testing.expectEqual(AccMode.WRONLY, MockHelper.modes[1]);
}
