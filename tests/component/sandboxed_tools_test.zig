const std = @import("std");
const cc = @import("test_core");
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const Bench = @import("sandbox_bench.zig").Bench;

const io = std.testing.io;

test "L2 sandboxed tools: ApplyPatch removes files only where the sandbox may write" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("outside/keep.txt", "keep\n");
    const keep = try b.path("outside/keep.txt");

    try std.testing.expectError(error.SandboxAccessDenied, b.patch(try std.fmt.allocPrint(b.arena(), "*** Delete File: {s}", .{keep})));
    try b.expectFile("outside/keep.txt", "keep\n");
    try b.expectStatuses(&.{.no_change});
    try b.expectDetail(&.{ keep, "Restored original bytes" });

    try b.tmp.dir.symLink(io, "../outside", "ws/door", .{ .is_directory = true });
    try std.testing.expectError(error.SandboxAccessDenied, b.patch("*** Delete File: door/keep.txt"));
    try b.expectFile("outside/keep.txt", "keep\n");

    try std.testing.expectError(error.SandboxAccessDenied, b.patch(try std.fmt.allocPrint(b.arena(), "*** Update File: {s}\n*** Move to: moved.txt\n@@\n-keep\n+kept", .{keep})));
    try b.expectFile("outside/keep.txt", "keep\n");
    try std.testing.expect(!try b.exists("ws/moved.txt"));
    try b.expectStatuses(&.{.no_change});
    try b.expectDetail(&.{ keep, try b.path("ws/moved.txt"), "Restored original bytes" });
}

test "L2 sandboxed tools: ApplyPatch removes files, links and read-only files in the workspace" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("outside/target.txt", "target\n");
    try b.put("ws/plain.txt", "plain\n");
    try b.put("ws/locked.txt", "locked\n");
    try b.put("ws/from.txt", "from\n");
    try b.tmp.dir.symLink(io, "../outside/target.txt", "ws/link.txt", .{});
    const locked = try b.arena().dupeZ(u8, try b.path("ws/locked.txt"));
    try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(locked.ptr, 0o444));

    _ = try b.patch("*** Delete File: plain.txt\n*** Delete File: locked.txt\n*** Delete File: link.txt\n*** Update File: from.txt\n*** Move to: deep/to.txt\n@@\n-from\n+to");
    for ([_][]const u8{ "ws/plain.txt", "ws/locked.txt", "ws/link.txt", "ws/from.txt" }) |rel| try std.testing.expect(!try b.exists(rel));
    try b.expectFile("outside/target.txt", "target\n");
    try b.expectFile("ws/deep/to.txt", "to\n");
    try b.expectStatuses(&.{ .applied, .applied, .applied, .applied });
}

test "L2 sandboxed tools: ApplyPatch refuses a directory and a missing file before it changes anything" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.createDirPath(io, "ws/dir");
    try std.testing.expectError(error.SandboxAccessDenied, b.patch("*** Add File: new.txt\n+x\n*** Delete File: dir"));
    try std.testing.expect(try b.exists("ws/dir"));
    try std.testing.expect(!try b.exists("ws/new.txt"));
    try b.expectStatuses(&.{.rejected});
    try std.testing.expectError(error.FileNotFound, b.patch("*** Add File: new.txt\n+x\n*** Delete File: absent.txt"));
    try b.expectDetail(&.{ "absent.txt", "not found" });
    try std.testing.expect(!try b.exists("ws/new.txt"));
}

test "L2 sandboxed tools: ApplyPatch reads its sources through the sandbox" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("hidden/note.txt", "private words\n");
    const note = try b.path("hidden/note.txt");
    const bodies = [_][]const u8{
        try std.fmt.allocPrint(b.arena(), "*** Update File: {s}\n*** Move to: copy.txt\n@@\n+more", .{note}),
        try std.fmt.allocPrint(b.arena(), "*** Update File: {s}\n@@\n+more", .{note}),
        try std.fmt.allocPrint(b.arena(), "*** Delete File: {s}", .{note}),
    };
    for (bodies) |body| {
        if (b.patch(body)) |_| return error.ExpectedRefusal else |err| switch (err) {
            error.SandboxAccessDenied, error.FileNotFound => {},
            else => return err,
        }
        try b.expectDetail(&.{note});
        try b.expectFile("hidden/note.txt", "private words\n");
        try std.testing.expect(!try b.exists("ws/copy.txt"));
        try b.expectStatuses(&.{});
    }
}

test "L2 sandboxed tools: an ApplyPatch stopped by the sandbox restores prior changes and names uncertainty" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("outside/keep.txt", "keep\n");
    const keep = try b.path("outside/keep.txt");
    const deny_fresh = try b.path("outside/fresh.txt");
    try std.testing.expectError(error.SandboxAccessDenied, b.patch(try std.fmt.allocPrint(b.arena(), "*** Add File: one.txt\n+1\n*** Delete File: {s}\n*** Add File: two.txt\n+2", .{keep})));
    try std.testing.expect(!try b.exists("ws/one.txt"));
    try b.expectFile("outside/keep.txt", "keep\n");
    try std.testing.expect(!try b.exists("ws/two.txt"));
    try b.expectStatuses(&.{ .no_change, .no_change, .rejected });
    try b.expectDetail(&.{ "Restored original bytes", "ws/one.txt", keep, "Not attempted:", "ws/two.txt" });

    if (b.patch(try std.fmt.allocPrint(b.arena(), "*** Add File: three.txt\n+3\n*** Add File: {s}\n+x", .{deny_fresh}))) |_| return error.ExpectedRefusal else |_| {}
    try std.testing.expect(!try b.exists("outside/fresh.txt"));
    try std.testing.expect(!try b.exists("ws/three.txt"));
    try b.expectStatuses(&.{ .no_change, .no_change });
    try b.expectDetail(&.{ deny_fresh, "Restored original bytes", "ws/three.txt" });
}

test "L2 sandboxed tools: ApplyPatch changes nothing when the sandbox helper cannot run" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("ws/keep.txt", "keep\n");
    const helper = try b.arena().dupeZ(u8, std.mem.span(std.c.getenv("METACODES_SANDBOX_HELPER") orelse return error.SkipZigTest));
    defer ppaths.setEnv("METACODES_SANDBOX_HELPER", helper.ptr);
    ppaths.setEnv("METACODES_SANDBOX_HELPER", (try b.arena().dupeZ(u8, try b.path("absent-helper"))).ptr);
    if (b.patch("*** Delete File: keep.txt")) |_| return error.ExpectedRefusal else |_| {}
    try b.expectFile("ws/keep.txt", "keep\n");
}

test "L2 sandboxed tools: ApplyPatch keeps its results when the sandbox is off" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    b.settings.enabled = false;
    try b.put("outside/gone.txt", "gone\n");
    try b.put("hidden/note.txt", "note\n");
    _ = try b.patch(try std.fmt.allocPrint(b.arena(), "*** Delete File: {s}\n*** Update File: {s}\n@@\n-note\n+noted", .{ try b.path("outside/gone.txt"), try b.path("hidden/note.txt") }));
    try std.testing.expect(!try b.exists("outside/gone.txt"));
    try b.expectFile("hidden/note.txt", "noted\n");
    try std.testing.expectError(error.FileNotFound, b.patch("*** Delete File: absent.txt"));
    try b.expectDetail(&.{"apply_patch: cannot delete 'absent.txt' (not found)"});
}

test "L2 sandboxed tools: a FIFO is refused at once by every file tool" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    for ([_][]const u8{ "ws/pipe.txt", "ws/pipe.ipynb" }) |rel| {
        const fifo = try b.arena().dupeZ(u8, try b.path(rel));
        try std.testing.expectEqual(@as(c_int, 0), pfs.makeFifo(fifo.ptr, 0o600));
    }
    const text = try b.path("ws/pipe.txt");
    try std.testing.expectError(error.SandboxAccessDenied, b.call("Read", .{ .file_path = text }));
    try std.testing.expectError(error.SandboxAccessDenied, b.call("Write", .{ .file_path = text, .content = "x\n" }));
    try std.testing.expectError(error.SandboxAccessDenied, b.call("Edit", .{ .file_path = text, .old_string = "a", .new_string = "b" }));
    try std.testing.expectError(error.SandboxAccessDenied, b.call("NotebookEdit", .{ .notebook_path = try b.path("ws/pipe.ipynb"), .cell_id = "c1", .new_source = "y" }));
    try std.testing.expectError(error.SandboxAccessDenied, b.patch("*** Update File: pipe.txt\n@@\n-a\n+b"));
}

test "L2 sandboxed tools: a file that was only partly read is not replaced as a whole" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    var seen = cc.core_read_state.ReadState.init(std.testing.allocator);
    defer seen.deinit();
    b.ctx.read_state = &seen;
    try b.put("ws/long.txt", "one\ntwo\nthree\n");
    try b.put("ws/from.txt", "from\n");
    const long = try b.path("ws/long.txt");
    _ = try b.call("Read", .{ .file_path = long, .offset = 1, .limit = 1 });
    try std.testing.expectError(error.PartiallyRead, b.call("Write", .{ .file_path = long, .content = "short\n" }));
    try std.testing.expectError(error.MoveTargetExists, b.patch("*** Update File: from.txt\n*** Move to: long.txt\n@@\n-from\n+to"));
    try b.expectFile("ws/long.txt", "one\ntwo\nthree\n");
    try b.expectFile("ws/from.txt", "from\n");
    _ = try b.call("Read", .{ .file_path = long });
    _ = try b.patch("*** Update File: from.txt\n*** Move to: long.txt\n@@\n-from\n+to");
    try b.expectFile("ws/long.txt", "to\n");
    try std.testing.expect(!try b.exists("ws/from.txt"));
}

test "L2 sandboxed tools: a file denyRead covers is not written by a file tool either, and keeps its content" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    const text = "private words\nold\n";
    try b.put("ws/blind.txt", text);
    try b.put("ws/blind.ipynb", text);
    try b.put("ws/from.txt", "from\n");
    const blind = try b.path("ws/blind.txt");
    const book = try b.path("ws/blind.ipynb");
    b.settings.deny_read = try b.arena().dupe([]const u8, &.{ blind, book });
    try std.testing.expectError(error.SandboxAccessDenied, b.call("Read", .{ .file_path = blind }));
    try std.testing.expectError(error.SandboxAccessDenied, b.call("Write", .{ .file_path = blind, .content = "new\n" }));
    try std.testing.expectError(error.SandboxAccessDenied, b.call("Edit", .{ .file_path = blind, .old_string = "old", .new_string = "new" }));
    try std.testing.expectError(error.SandboxAccessDenied, b.call("NotebookEdit", .{ .notebook_path = book, .cell_id = "c1", .new_source = "new" }));
    try std.testing.expectError(error.SandboxAccessDenied, b.patch("*** Update File: blind.txt\n@@\n-old\n+new"));
    try b.expectDetail(&.{ "cannot update 'blind.txt' in the sandbox", "does not let this session read it", "No file was changed" });
    try std.testing.expectError(error.SandboxAccessDenied, b.patch("*** Update File: from.txt\n*** Move to: blind.txt\n@@\n-from\n+new"));
    try b.expectDetail(&.{ "cannot move onto 'blind.txt' in the sandbox", "does not let this session read it", "No file was changed" });
    try b.expectFile("ws/blind.txt", text);
    try b.expectFile("ws/blind.ipynb", text);
    try b.expectFile("ws/from.txt", "from\n");
}

test "L2 sandboxed tools: a covered file keeps its content whatever its permission bits, and nothing is left beside it" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.createDirPath(io, "ws/priv");
    b.settings.deny_read = try b.arena().dupe([]const u8, &.{try b.path("ws/priv/kept.txt")});
    for ([_]c_uint{ 0o644, 0o200 }) |mode| {
        try b.put("ws/priv/kept.txt", "private words\n");
        const kept = try b.arena().dupeZ(u8, try b.path("ws/priv/kept.txt"));
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(kept.ptr, mode));
        try std.testing.expectError(error.SandboxAccessDenied, b.call("Write", .{ .file_path = kept, .content = "new\n" }));
        try std.testing.expectError(error.SandboxAccessDenied, b.call("Edit", .{ .file_path = kept, .old_string = "private", .new_string = "new" }));
        try std.testing.expectError(error.SandboxAccessDenied, b.patch("*** Add File: priv/kept.txt\n+new"));
        try std.testing.expectEqual(@as(?u32, mode), if (pfs.statMode(kept.ptr, true)) |bits| bits & 0o7777 else null);
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(kept.ptr, 0o644));
        try b.expectFile("ws/priv/kept.txt", "private words\n");
        try b.expectNames("ws/priv", &.{"kept.txt"});
    }
}

test "L2 sandboxed tools: a new file below a denyRead directory is written whole or not left behind" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.tmp.dir.createDirPath(io, "ws/priv");
    b.settings.deny_read = try b.arena().dupe([]const u8, &.{ try b.path("ws/priv"), try b.path("ws/named.txt") });
    const made = try b.path("ws/priv/made.txt");
    const named = try b.path("ws/named.txt");
    if (@import("builtin").os.tag != .macos) {
        if (b.call("Write", .{ .file_path = made, .content = "made\n" })) |_| return error.ExpectedRefusal else |_| {}
        if (b.patch("*** Add File: priv/added.txt\n+added")) |_| return error.ExpectedRefusal else |_| {}
        return b.expectNames("ws/priv", &.{});
    }
    _ = try b.call("Write", .{ .file_path = made, .content = "made\n" });
    _ = try b.call("Write", .{ .file_path = named, .content = "named\n" });
    _ = try b.patch("*** Add File: priv/added.txt\n+added");
    for ([_][]const u8{ made, named }) |path| try std.testing.expectError(error.SandboxAccessDenied, b.call("Write", .{ .file_path = path, .content = "again\n" }));
    try b.expectFile("ws/priv/made.txt", "made\n");
    try b.expectFile("ws/named.txt", "named\n");
    try b.expectFile("ws/priv/added.txt", "added\n");
    try b.expectNames("ws/priv", &.{ "added.txt", "made.txt" });
}

test "L2 sandboxed tools: a file whose permission bits allow only writing is still written" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("ws/drop.txt", "what was there\n");
    const drop = try b.path("ws/drop.txt");
    const drop_z = try b.arena().dupeZ(u8, drop);
    for ([_][]const u8{ "longer than what was there\n", "short\n" }) |text| {
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(drop_z.ptr, 0o200));
        _ = try b.call("Write", .{ .file_path = drop, .content = text });
        try std.testing.expectEqual(@as(c_int, 0), pfs.chmod(drop_z.ptr, 0o600));
        try b.expectFile("ws/drop.txt", text);
    }
}

test "L2 sandboxed tools: CodeMap and FindSymbol are refused while the sandbox is on" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.put("hidden/k.zig", "pub fn hiddenName() void {}\n");
    try b.put("ws/k.zig", "pub fn visibleName() void {}\n");
    const service = try cc.lsp.service.Service.create(std.testing.allocator, try b.path("ws"), null);
    defer service.shutdown();
    b.ctx.lsp = service;
    for ([_][]const u8{ "hidden", "ws" }) |dir| {
        const file = try std.fs.path.join(b.arena(), &.{ try b.path(dir), "k.zig" });
        for ([_][]const u8{ "hiddenName", "visibleName", "absentName" }) |name| {
            try std.testing.expectError(error.SandboxSymbolsUnavailable, b.call("FindSymbol", .{ .name = name, .path = try b.path(dir) }));
            try b.expectDetail(&.{ "FindSymbol", "sandbox" });
        }
        try std.testing.expectError(error.SandboxSymbolsUnavailable, b.call("CodeMap", .{ .path = file }));
        try b.expectDetail(&.{ "CodeMap", "sandbox" });
    }
    b.settings.enabled = false;
    try b.put("ws/k.unregistered", "text\n");
    _ = try b.call("CodeMap", .{ .path = try b.path("ws/k.unregistered") });
    _ = try b.call("FindSymbol", .{ .name = "absentName", .path = try b.path("ws") });
}
