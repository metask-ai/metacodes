const std = @import("std");
const files = @import("files.zig");
const setup = @import("setup.zig");
const vscode = @import("vscode.zig");

pub const Answer = enum { yes, later, never };

pub const Entry = struct {
    answer: Answer,
    asked: u32 = 1,
    version: []const u8 = "",
};

pub const Record = struct {
    schema: u32 = 1,
    hosts: std.json.ArrayHashMap(Entry) = .{},
};

pub const max_asks = 2;

pub const Loaded = union(enum) {
    record: Record,
    unreadable,

    pub fn entry(self: Loaded, host: []const u8) ?Entry {
        return switch (self) {
            .record => |record| record.hosts.map.get(host),
            .unreadable => null,
        };
    }

    pub fn due(self: Loaded, host: []const u8) bool {
        if (self == .unreadable) return false;
        const known = self.entry(host) orelse return true;
        return switch (known.answer) {
            .yes, .never => false,
            .later => known.asked < max_asks,
        };
    }
};

pub fn path(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "terminal-setup", "offer.json" });
}

pub fn load(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}!Loaded {
    if (state_root.len == 0) return .unreadable;
    const bytes = files.read(arena, try path(arena, state_root)) catch |err| switch (err) {
        error.NotFound => return .{ .record = .{} },
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    const record = std.json.parseFromSliceLeaky(Record, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    return .{ .record = record };
}

pub const PutError = error{ OutOfMemory, RecordUnreadable, WriteFailed };

pub fn put(arena: std.mem.Allocator, state_root: []const u8, host: []const u8, entry: Entry) PutError!void {
    var record = switch (try load(arena, state_root)) {
        .record => |record| record,
        .unreadable => return error.RecordUnreadable,
    };
    try record.hosts.map.put(arena, host, entry);
    const body = try std.json.Stringify.valueAlloc(arena, record, .{ .whitespace = .indent_2 });
    files.writeAtomic(try path(arena, state_root), body, true) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.WriteFailed,
    };
}

pub const Forgot = enum { forgotten, nothing_recorded, still_there };

pub fn forget(arena: std.mem.Allocator, state_root: []const u8) error{OutOfMemory}!Forgot {
    if (state_root.len == 0) return .nothing_recorded;
    const file = try path(arena, state_root);
    if (!files.exists(file)) return .nothing_recorded;
    files.remove(file);
    return if (files.exists(file)) .still_there else .forgotten;
}

pub fn hostKey(arena: std.mem.Allocator, env: setup.Env) error{OutOfMemory}!?[]const u8 {
    return switch (setup.detect(env)) {
        .apple_terminal => "apple-terminal",
        .vscode => blk: {
            var key: std.ArrayList(u8) = .empty;
            try key.appendSlice(arena, "vscode:");
            var word_open = false;
            for (vscode.product(arena, env).data_folder) |c| {
                if (std.ascii.isAlphanumeric(c)) {
                    try key.append(arena, std.ascii.toLower(c));
                    word_open = true;
                } else if (word_open) {
                    try key.append(arena, '-');
                    word_open = false;
                }
            }
            break :blk std.mem.trimEnd(u8, key.items, "-");
        },
        .vscode_remote, .native, .tmux, .other => null,
    };
}

pub const Start = struct {
    repl_session: bool,
    stdin_tty: bool,
    stdout_tty: bool,
    term: ?[]const u8,
};

pub fn interactiveStart(start: Start) bool {
    if (!start.repl_session or !start.stdin_tty or !start.stdout_tty) return false;
    const term = start.term orelse return true;
    return !std.mem.eql(u8, term, "dumb");
}

const testing = std.testing;

const Scratch = struct {
    arena_state: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    state_root: []const u8,

    fn init() !*Scratch {
        const s = try testing.allocator.create(Scratch);
        s.* = .{ .arena_state = std.heap.ArenaAllocator.init(testing.allocator), .tmp = testing.tmpDir(.{}), .state_root = undefined };
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = buf[0..try s.tmp.dir.realPath(testing.io, &buf)];
        s.state_root = try std.fs.path.join(s.arena_state.allocator(), &.{ root, "state" });
        return s;
    }

    fn deinit(s: *Scratch) void {
        s.tmp.cleanup();
        s.arena_state.deinit();
        testing.allocator.destroy(s);
    }
};

test "offer: an answer is kept per terminal, in the file the design names, and read back" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try testing.expect((try load(arena, s.state_root)).due("apple-terminal"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .yes, .asked = 1, .version = "0.18.2" });
    try put(arena, s.state_root, "vscode:cursor", .{ .answer = .never, .asked = 1, .version = "0.18.2" });
    const written = try files.read(arena, try std.fs.path.join(arena, &.{ s.state_root, "terminal-setup", "offer.json" }));
    try testing.expectEqualStrings(
        \\{
        \\  "schema": 1,
        \\  "hosts": {
        \\    "apple-terminal": {
        \\      "answer": "yes",
        \\      "asked": 1,
        \\      "version": "0.18.2"
        \\    },
        \\    "vscode:cursor": {
        \\      "answer": "never",
        \\      "asked": 1,
        \\      "version": "0.18.2"
        \\    }
        \\  }
        \\}
    , written);
    const loaded = try load(arena, s.state_root);
    try testing.expect(!loaded.due("apple-terminal"));
    try testing.expect(!loaded.due("vscode:cursor"));
    try testing.expect(loaded.due("vscode:code"));
    try testing.expectEqual(Answer.never, loaded.entry("vscode:cursor").?.answer);
    try testing.expectEqualStrings("0.18.2", loaded.entry("apple-terminal").?.version);
}

test "offer: later is asked once more, and no further" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .later, .asked = 1 });
    try testing.expect((try load(arena, s.state_root)).due("apple-terminal"));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .later, .asked = 2 });
    const loaded = try load(arena, s.state_root);
    try testing.expect(!loaded.due("apple-terminal"));
    try testing.expectEqual(@as(u32, 2), loaded.entry("apple-terminal").?.asked);
}

test "offer: a record that cannot be read counts as asked and is not written over" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try s.tmp.dir.createDirPath(testing.io, "state/terminal-setup");
    for ([_][]const u8{ "{nope", "{\"hosts\": {\"apple-terminal\": {\"answer\": \"perhaps\"}}}" }) |garbage| {
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "state/terminal-setup/offer.json", .data = garbage });
        const loaded = try load(arena, s.state_root);
        try testing.expect(loaded == .unreadable);
        try testing.expect(!loaded.due("apple-terminal"));
        try testing.expect(!loaded.due("vscode:code"));
        try testing.expectError(error.RecordUnreadable, put(arena, s.state_root, "apple-terminal", .{ .answer = .yes }));
        try testing.expectEqualStrings(garbage, try files.read(arena, try path(arena, s.state_root)));
    }
    try testing.expect(!(try load(arena, "")).due("apple-terminal"));
}

test "offer: forget removes the answers and says when there were none" {
    const s = try Scratch.init();
    defer s.deinit();
    const arena = s.arena_state.allocator();
    try testing.expectEqual(Forgot.nothing_recorded, try forget(arena, s.state_root));
    try testing.expectEqual(Forgot.nothing_recorded, try forget(arena, ""));
    try put(arena, s.state_root, "apple-terminal", .{ .answer = .never });
    try testing.expectEqual(Forgot.forgotten, try forget(arena, s.state_root));
    try testing.expect(!files.exists(try path(arena, s.state_root)));
    try testing.expect((try load(arena, s.state_root)).due("apple-terminal"));
}

test "hostKey: Apple Terminal, each VS Code build by its folder, and nothing for the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("apple-terminal", (try hostKey(arena, .{ .terminal = .{ .term_program = "Apple_Terminal" } })).?);
    try testing.expectEqualStrings("vscode:code", (try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" } })).?);
    try testing.expectEqualStrings("vscode:cursor", (try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" }, .cursor_trace_id = true })).?);
    try testing.expectEqualStrings("vscode:code-insiders", (try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" }, .term_program_version = "1.99.0-insider" })).?);
    try testing.expect(try hostKey(arena, .{ .terminal = .{ .term_program = "vscode" }, .remote_session = true }) == null);
    try testing.expect(try hostKey(arena, .{ .terminal = .{ .term_program = "Apple_Terminal", .tmux = true } }) == null);
    try testing.expect(try hostKey(arena, .{ .terminal = .{ .term_program = "iTerm.app" } }) == null);
    try testing.expect(try hostKey(arena, .{}) == null);
}

test "interactiveStart: a REPL session on a terminal that is not dumb" {
    const tty: Start = .{ .repl_session = true, .stdin_tty = true, .stdout_tty = true, .term = "xterm-256color" };
    try testing.expect(interactiveStart(tty));
    var start = tty;
    start.term = null;
    try testing.expect(interactiveStart(start));
    start.term = "dumb";
    try testing.expect(!interactiveStart(start));
    start = tty;
    start.repl_session = false;
    try testing.expect(!interactiveStart(start));
    start = tty;
    start.stdin_tty = false;
    try testing.expect(!interactiveStart(start));
    start = tty;
    start.stdout_tty = false;
    try testing.expect(!interactiveStart(start));
}
