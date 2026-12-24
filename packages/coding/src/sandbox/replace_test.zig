const std = @import("std");
const builtin = @import("builtin");
const pfs = @import("platform").fs;
const common = @import("metacodes-guard").tools.common;
const filesystem = @import("filesystem.zig");
const protocol = @import("metacodes-guard").sandbox.filesystem_helper;
const ToolContext = @import("../tools/context.zig").ToolContext;

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    session: []u8 = &.{},
    detail: ?[]const u8 = null,
    ctx: ToolContext,

    fn init(self: *Fixture) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}), .ctx = ToolContext.simple(testing.allocator) };
        errdefer self.tmp.cleanup();
        self.root = self.root_buf[0..try self.tmp.dir.realPath(testing.io, &self.root_buf)];
        try self.tmp.dir.createDirPath(testing.io, "session");
        self.session = try std.fs.path.join(testing.allocator, &.{ self.root, "session" });
        self.ctx.cwd_abs = self.root;
        self.ctx.resolve_relative_paths = true;
        self.ctx.artifact_root = self.session;
        self.ctx.error_detail = &self.detail;
    }

    fn deinit(self: *Fixture) void {
        filesystem.write_faults_for_test = .initEmpty();
        filesystem.sync_failures_for_test = 0;
        filesystem.sync_errno_for_test = .NOSPC;
        if (self.detail) |text| testing.allocator.free(text);
        testing.allocator.free(self.session);
        self.tmp.cleanup();
    }

    fn path(self: *const Fixture, name: []const u8) ![:0]u8 {
        return std.fs.path.joinZ(testing.allocator, &.{ self.root, name });
    }

    fn create(self: *Fixture, name: []const u8, bytes: []const u8) !Victim {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = bytes });
        const full = try self.path(name);
        errdefer testing.allocator.free(full);
        var link: ?[:0]u8 = null;
        if (builtin.os.tag != .windows) {
            try testing.expectEqual(@as(c_int, 0), pfs.chmod(full.ptr, 0o640));
            const link_name = try std.fmt.allocPrint(testing.allocator, "{s}.link", .{name});
            defer testing.allocator.free(link_name);
            link = try self.path(link_name);
            try testing.expectEqual(@as(c_int, 0), std.c.link(full.ptr, link.?.ptr));
        }
        return .{ .path = full, .link = link, .bytes = bytes, .info = try infoOf(full) };
    }

    fn run(self: *Fixture, comptime tool: type, args: anytype) ![]u8 {
        if (self.detail) |text| testing.allocator.free(text);
        self.detail = null;
        const json = try std.json.Stringify.valueAlloc(testing.allocator, args, .{});
        defer testing.allocator.free(json);
        return tool.execute(&self.ctx, json);
    }

    fn expectDetail(self: *const Fixture, needle: []const u8) !void {
        const text = self.detail orelse return error.TestExpectedDetail;
        errdefer std.debug.print("detail: {s}\n", .{text});
        try testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }

    fn backupPath(self: *const Fixture) ![]const u8 {
        const text = self.detail orelse return error.TestExpectedDetail;
        const marker = "The original content was saved to '";
        const start = (std.mem.indexOf(u8, text, marker) orelse return error.TestExpectedBackup) + marker.len;
        const end = std.mem.indexOfScalarPos(u8, text, start, '\'') orelse return error.TestExpectedBackup;
        const saved = text[start..end];
        try testing.expect(std.mem.startsWith(u8, saved, self.session));
        return saved;
    }
};

const Victim = struct {
    path: [:0]u8,
    link: ?[:0]u8,
    bytes: []const u8,
    info: pfs.FileInfo,

    fn deinit(self: *Victim) void {
        testing.allocator.free(self.path);
        if (self.link) |link| testing.allocator.free(link);
    }

    fn expectUnchanged(self: *const Victim) !void {
        try expectContent(self.path, self.bytes);
        const now = try infoOf(self.path);
        try testing.expectEqual(self.info.inode, now.inode);
        try testing.expectEqual(self.info.device, now.device);
        try testing.expectEqual(self.info.mode, now.mode);
        try testing.expectEqual(self.info.link_count, now.link_count);
        if (self.link) |link| try expectContent(link, self.bytes);
    }

    fn expectReplaced(self: *const Victim, bytes: []const u8) !void {
        try expectContent(self.path, bytes);
        const now = try infoOf(self.path);
        try testing.expectEqual(self.info.inode, now.inode);
        try testing.expectEqual(self.info.mode, now.mode);
        try testing.expectEqual(self.info.link_count, now.link_count);
        if (self.link) |link| try expectContent(link, bytes);
    }
};

fn infoOf(path: []const u8) !pfs.FileInfo {
    const fd = try pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(fd);
    return pfs.fileInfo(fd);
}

fn expectContent(path: []const u8, expected: []const u8) !void {
    const fd = try pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(fd);
    const bytes = try common.readAllFromFdCapped(fd, testing.allocator, 1 << 20);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

fn lines(comptime prefix: []const u8, comptime word: []const u8, comptime count: usize) []const u8 {
    @setEvalBranchQuota(200_000);
    comptime var out: []const u8 = "";
    inline for (0..count) |i| out = out ++ std.fmt.comptimePrint("{s}{s} line {d:0>4}\n", .{ prefix, word, i });
    return out;
}

const original_text = lines("", "original", 40);
const longer_text = lines("", "replacement that is longer", 90);
const shorter_text = lines("", "short", 10);
const grow_patch = "*** Begin Patch\n*** Update File: patch.txt\n@@\n-original line 0003\n" ++ lines("+", "added", 60) ++ "*** End Patch\n";

fn notebook(comptime source: []const u8) []const u8 {
    return "{\"cells\":[{\"id\":\"one\",\"cell_type\":\"code\",\"metadata\":{},\"outputs\":[],\"execution_count\":null,\"source\":\"" ++ source ++ "\"}],\"metadata\":{},\"nbformat\":4,\"nbformat_minor\":5}";
}

test "a write that grows a file leaves it untouched when the file cannot grow" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    filesystem.write_faults_for_test = .initOne(.extend);

    var write_victim = try fixture.create("write.txt", original_text);
    defer write_victim.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "write.txt", .content = longer_text }));
    try write_victim.expectUnchanged();
    try fixture.expectDetail("the file was left as it was");

    var edit_victim = try fixture.create("edit.txt", original_text);
    defer edit_victim.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/edit.zig"), .{ .file_path = "edit.txt", .old_string = "original line 0003\n", .new_string = longer_text }));
    try edit_victim.expectUnchanged();
    try fixture.expectDetail("the file was left as it was");

    var patch_victim = try fixture.create("patch.txt", original_text);
    defer patch_victim.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/apply_patch.zig"), .{ .patch = grow_patch }));
    try patch_victim.expectUnchanged();
    try fixture.expectDetail("the file was left as it was");

    var notebook_victim = try fixture.create("book.ipynb", notebook("old"));
    defer notebook_victim.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/notebook_edit.zig"), .{ .notebook_path = "book.ipynb", .cell_id = "one", .new_source = longer_text }));
    try notebook_victim.expectUnchanged();
    try fixture.expectDetail("the file was left as it was");
}

test "a write that fails while overwriting puts the original content back" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    filesystem.write_faults_for_test = .initOne(.overwrite);

    var grow = try fixture.create("grow.txt", original_text);
    defer grow.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/edit.zig"), .{ .file_path = "grow.txt", .old_string = "original line 0003\n", .new_string = longer_text }));
    try grow.expectUnchanged();
    try fixture.expectDetail("its original content was written back, so the file is unchanged");

    var shrink = try fixture.create("shrink.txt", original_text);
    defer shrink.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "shrink.txt", .content = shorter_text }));
    try shrink.expectUnchanged();
    try fixture.expectDetail("its original content was written back, so the file is unchanged");

    var same = try fixture.create("same.txt", original_text);
    defer same.deinit();
    const same_size = comptime lines("", "ORIGINAL", 40);
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "same.txt", .content = same_size }));
    try same.expectUnchanged();
    try fixture.expectDetail("its original content was written back, so the file is unchanged");
}

test "a write whose original cannot be written back saves it in the session directory" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    filesystem.write_faults_for_test = .initMany(&.{ .overwrite, .restore });

    var grow = try fixture.create("grow.txt", original_text);
    defer grow.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/edit.zig"), .{ .file_path = "grow.txt", .old_string = "original line 0003\n", .new_string = longer_text }));
    try fixture.expectDetail("could not be written back");
    try expectContent(try fixture.backupPath(), original_text);

    var shrink = try fixture.create("shrink.txt", original_text);
    defer shrink.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "shrink.txt", .content = shorter_text }));
    try expectContent(try fixture.backupPath(), original_text);

    fixture.ctx.artifact_root = "";
    var nowhere = try fixture.create("nowhere.txt", original_text);
    defer nowhere.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "nowhere.txt", .content = longer_text }));
    try fixture.expectDetail("could neither be written back nor saved to the session directory");
}

test "a write whose fsync reports lost data puts the original content back" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    inline for (.{ std.c.E.NOSPC, std.c.E.IO }) |code| {
        filesystem.sync_errno_for_test = code;

        filesystem.sync_failures_for_test = 0b1;
        var same = try fixture.create("same-" ++ @tagName(code) ++ ".txt", original_text);
        defer same.deinit();
        try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "same-" ++ @tagName(code) ++ ".txt", .content = comptime lines("", "ORIGINAL", 40) }));
        try same.expectUnchanged();
        try fixture.expectDetail("its original content was written back, so the file is unchanged");

        filesystem.sync_failures_for_test = 0b1;
        var grow = try fixture.create("grow-" ++ @tagName(code) ++ ".txt", original_text);
        defer grow.deinit();
        try testing.expectError(error.WriteError, fixture.run(@import("../tools/edit.zig"), .{ .file_path = "grow-" ++ @tagName(code) ++ ".txt", .old_string = "original line 0003\n", .new_string = longer_text }));
        try grow.expectUnchanged();
        try fixture.expectDetail("its original content was written back, so the file is unchanged");

        filesystem.sync_failures_for_test = 0b1;
        var shrink = try fixture.create("shrink-" ++ @tagName(code) ++ ".txt", original_text);
        defer shrink.deinit();
        try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "shrink-" ++ @tagName(code) ++ ".txt", .content = shorter_text }));
        try shrink.expectUnchanged();
        try fixture.expectDetail("its original content was written back, so the file is unchanged");
    }

    filesystem.sync_errno_for_test = .NOSPC;
    filesystem.sync_failures_for_test = 0b10;
    var cut = try fixture.create("cut.txt", original_text);
    defer cut.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "cut.txt", .content = shorter_text }));
    try expectContent(cut.path, shorter_text);
    try fixture.expectDetail("cutting the file to its new length could not be confirmed");

    filesystem.sync_failures_for_test = 0b11;
    var unconfirmed = try fixture.create("unconfirmed.txt", original_text);
    defer unconfirmed.deinit();
    try testing.expectError(error.WriteError, fixture.run(@import("../tools/write.zig"), .{ .file_path = "unconfirmed.txt", .content = comptime lines("", "ORIGINAL", 40) }));
    try fixture.expectDetail("could not be written back");
    try expectContent(try fixture.backupPath(), original_text);
}

test "a write whose fsync is not supported by the file system succeeds" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    inline for (.{ "INVAL", "NOTSUP", "OPNOTSUPP" }) |name| {
        if (comptime @hasField(std.c.E, name)) {
            filesystem.sync_errno_for_test = @field(std.c.E, name);
            filesystem.sync_failures_for_test = 0b11;
            var victim = try fixture.create("unsupported-" ++ name ++ ".txt", original_text);
            defer victim.deinit();
            const written = try fixture.run(@import("../tools/write.zig"), .{ .file_path = "unsupported-" ++ name ++ ".txt", .content = shorter_text });
            testing.allocator.free(written);
            try victim.expectReplaced(shorter_text);
        }
    }

    filesystem.sync_errno_for_test = .NOSPC;
    filesystem.sync_failures_for_test = 0b1;
    const created = try fixture.run(@import("../tools/write.zig"), .{ .file_path = "created.txt", .content = shorter_text });
    testing.allocator.free(created);
    try testing.expectEqual(@as(u8, 0b1), filesystem.sync_failures_for_test);
    const created_path = try fixture.path("created.txt");
    defer testing.allocator.free(created_path);
    try expectContent(created_path, shorter_text);
}

test "a write keeps the file identity, mode and hard links in Write, Edit, ApplyPatch and NotebookEdit" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var grow = try fixture.create("grow.txt", original_text);
    defer grow.deinit();
    const grown = try fixture.run(@import("../tools/write.zig"), .{ .file_path = "grow.txt", .content = longer_text });
    testing.allocator.free(grown);
    try grow.expectReplaced(longer_text);

    var shrink = try fixture.create("shrink.txt", original_text);
    defer shrink.deinit();
    const shrunk = try fixture.run(@import("../tools/write.zig"), .{ .file_path = "shrink.txt", .content = shorter_text });
    testing.allocator.free(shrunk);
    try shrink.expectReplaced(shorter_text);

    var edit = try fixture.create("edit.txt", original_text);
    defer edit.deinit();
    const edited = try fixture.run(@import("../tools/edit.zig"), .{ .file_path = "edit.txt", .old_string = "original line 0003\n", .new_string = "" });
    testing.allocator.free(edited);
    var expected_edit: std.ArrayList(u8) = .empty;
    defer expected_edit.deinit(testing.allocator);
    const cut = std.mem.indexOf(u8, original_text, "original line 0003\n").?;
    try expected_edit.appendSlice(testing.allocator, original_text[0..cut]);
    try expected_edit.appendSlice(testing.allocator, original_text[cut + "original line 0003\n".len ..]);
    try edit.expectReplaced(expected_edit.items);

    var patch = try fixture.create("patch.txt", original_text);
    defer patch.deinit();
    const patched = try fixture.run(@import("../tools/apply_patch.zig"), .{ .patch = "*** Begin Patch\n*** Update File: patch.txt\n@@\n-original line 0003\n+patched line\n*** End Patch\n" });
    testing.allocator.free(patched);
    try expectContentContains(patch.path, "patched line\n");
    try patch.expectReplaced(try readOwned(patch.path));

    var book = try fixture.create("book.ipynb", notebook("old"));
    defer book.deinit();
    const booked = try fixture.run(@import("../tools/notebook_edit.zig"), .{ .notebook_path = "book.ipynb", .cell_id = "one", .new_source = "new" });
    testing.allocator.free(booked);
    try expectContentContains(book.path, "\"new\"");
    try book.expectReplaced(try readOwned(book.path));

    const created = try fixture.run(@import("../tools/write.zig"), .{ .file_path = "fresh/new.txt", .content = shorter_text });
    testing.allocator.free(created);
    const fresh = try fixture.path("fresh/new.txt");
    defer testing.allocator.free(fresh);
    try expectContent(fresh, shorter_text);
}

var read_owned_buf: [1 << 16]u8 = undefined;

fn readOwned(path: []const u8) ![]const u8 {
    const fd = try pfs.openZ(path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = pfs.close(fd);
    var filled: usize = 0;
    while (true) {
        const n = pfs.read(fd, read_owned_buf[filled..]);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        filled += @intCast(n);
    }
    return read_owned_buf[0..filled];
}

fn expectContentContains(path: []const u8, needle: []const u8) !void {
    try testing.expect(std.mem.indexOf(u8, try readOwned(path), needle) != null);
}

test "a write that grows a file past the file-size limit leaves it untouched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    var write_victim = try fixture.create("write.txt", original_text);
    defer write_victim.deinit();
    try expectFailsUnderSizeLimit(&fixture, @import("../tools/write.zig"), .{ .file_path = "write.txt", .content = longer_text });
    try write_victim.expectUnchanged();

    var edit_victim = try fixture.create("edit.txt", original_text);
    defer edit_victim.deinit();
    try expectFailsUnderSizeLimit(&fixture, @import("../tools/edit.zig"), .{ .file_path = "edit.txt", .old_string = "original line 0003\n", .new_string = longer_text });
    try edit_victim.expectUnchanged();

    var patch_victim = try fixture.create("patch.txt", original_text);
    defer patch_victim.deinit();
    try expectFailsUnderSizeLimit(&fixture, @import("../tools/apply_patch.zig"), .{ .patch = grow_patch });
    try patch_victim.expectUnchanged();
}

fn expectFailsUnderSizeLimit(fixture: *Fixture, comptime tool: type, args: anytype) !void {
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var previous_action: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.XFSZ, &ignore, &previous_action);
    defer std.posix.sigaction(std.posix.SIG.XFSZ, &previous_action, null);
    const previous_limit = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = original_text.len + 64, .max = previous_limit.max });
    const outcome = fixture.run(tool, args);
    std.posix.setrlimit(.FSIZE, previous_limit) catch return error.TestCouldNotRestoreFileSizeLimit;
    if (outcome) |result| {
        testing.allocator.free(result);
        return error.TestExpectedWriteError;
    } else |err| try testing.expectEqual(error.WriteError, err);
}

const UnreadableFiles = struct {
    const covered = "covered";

    fn answer(path: []const u8, operation: protocol.Operation) anyerror!?pfs.Fd {
        const wanted = switch (operation) {
            .open => |wanted| wanted,
            .unlink, .rename => return error.TestUnexpectedOperation,
        };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
        const hidden = std.mem.indexOf(u8, path, covered) != null and pfs.exists(z.ptr);
        if (hidden and wanted.flags.ACCMODE != .WRONLY) {
            pfs.setErrno(.PERM);
            return error.SandboxAccessDenied;
        }
        const fd = pfs.open(z.ptr, wanted.flags, wanted.mode);
        if (fd >= 0) return fd;
        return if (pfs.lastErrnoIs(.NOENT)) error.FileNotFound else error.SandboxAccessDenied;
    }
};

test "a file the sandbox does not let the session read is not changed, and a new one is still created" {
    if (comptime !protocol.supported) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const settings: @import("metacodes-guard").sandbox.config.SandboxSettings = .{ .enabled = true };
    fixture.ctx.sandbox = &settings;
    filesystem.helper_for_test = UnreadableFiles.answer;
    defer filesystem.helper_for_test = null;
    const write = @import("../tools/write.zig");

    for ([_]c_uint{ 0o644, 0o200 }) |mode| {
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "covered.txt", .data = original_text });
        const covered = try fixture.path("covered.txt");
        defer testing.allocator.free(covered);
        try testing.expectEqual(@as(c_int, 0), pfs.chmod(covered.ptr, mode));
        const opened = filesystem.openForReplace(&fixture.ctx, "Write", covered, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o666, true);
        if (opened) |fd| pfs.close(fd) else |_| {}
        try testing.expectError(error.SandboxAccessDenied, opened);
        try testing.expectError(error.SandboxAccessDenied, fixture.run(write, .{ .file_path = "covered.txt", .content = shorter_text }));
        try testing.expectEqual(@as(?u32, mode), if (pfs.statMode(covered.ptr, true)) |bits| bits & 0o7777 else null);
        try testing.expectEqual(@as(c_int, 0), pfs.chmod(covered.ptr, 0o644));
        try expectContent(covered, original_text);
    }

    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "drop.txt", .data = original_text });
    const drop = try fixture.path("drop.txt");
    defer testing.allocator.free(drop);
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(drop.ptr, 0o200));
    testing.allocator.free(try fixture.run(write, .{ .file_path = "drop.txt", .content = shorter_text }));
    try testing.expectEqual(@as(c_int, 0), pfs.chmod(drop.ptr, 0o644));
    try expectContent(drop, shorter_text);

    try fixture.tmp.dir.createDirPath(testing.io, "covered");
    testing.allocator.free(try fixture.run(write, .{ .file_path = "covered/new.txt", .content = longer_text }));
    testing.allocator.free(try fixture.run(@import("../tools/apply_patch.zig"), .{ .patch = "*** Begin Patch\n*** Add File: covered/added.txt\n+added\n*** End Patch\n" }));
    for ([_]struct { []const u8, []const u8 }{ .{ "covered/new.txt", longer_text }, .{ "covered/added.txt", "added\n" } }) |made| {
        const path = try fixture.path(made[0]);
        defer testing.allocator.free(path);
        try expectContent(path, made[1]);
        try testing.expectError(error.SandboxAccessDenied, fixture.run(write, .{ .file_path = made[0], .content = shorter_text }));
        try expectContent(path, made[1]);
    }
}
