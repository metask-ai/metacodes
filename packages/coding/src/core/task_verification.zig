const std = @import("std");
const tool_exec = @import("tool_exec.zig");
const verification_progress = @import("verification_progress.zig");
const util_json = @import("metacodes-base").util.json;
const file_change = @import("metacodes-guard").core.file_change;

pub const MAX_COMMAND_BYTES = 4096;
const LINE_PREFIX = "[verification] ";
const MAX_TRACKED_RUNS = 64;
const MAX_OUTPUT_BYTES = 600;

pub const Verification = struct {
    criteria: []const u8,
    command: []const u8,
};

pub const Parsed = std.json.Parsed(Verification);

pub const ArgumentError = error{
    OutOfMemory,
    VerificationMalformed,
    VerificationIncomplete,
    VerificationHidesExitCode,
    VerificationChecksNothing,
};

pub fn explain(err: ArgumentError) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.VerificationMalformed => "verification must be an object with two strings: {\"criteria\":\"what is checked and what counts as passing\",\"command\":\"shell command that exits 0 only when the criteria hold\"}",
        error.VerificationIncomplete => "verification needs a non-empty criteria and a non-empty command of at most 4096 bytes",
        error.VerificationHidesExitCode => "the verification command must report the check's own exit code, so it cannot contain an unquoted ';', '|', '||', '&' or line break. Join steps with '&&', or put the check in a script file and run that",
        error.VerificationChecksNothing => "the verification command only prints text or always succeeds. Use a command that exits non-zero when the criteria do not hold",
    };
}

pub fn fromArguments(allocator: std.mem.Allocator, args: []const u8) ArgumentError!?Parsed {
    const raw = util_json.topLevelField(args, "verification") orelse return null;
    if (std.mem.eql(u8, raw, "null")) return null;
    var parsed = try parse(allocator, raw);
    errdefer parsed.deinit();
    parsed.value = .{
        .criteria = std.mem.trim(u8, parsed.value.criteria, " \t\r\n"),
        .command = std.mem.trim(u8, parsed.value.command, " \t\r\n"),
    };
    try validate(parsed.value);
    return parsed;
}

fn parse(allocator: std.mem.Allocator, raw: []const u8) ArgumentError!Parsed {
    return std.json.parseFromSlice(Verification, allocator, raw, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.VerificationMalformed,
    };
}

fn validate(verification: Verification) ArgumentError!void {
    if (verification.criteria.len == 0 or verification.command.len == 0 or
        verification.command.len > MAX_COMMAND_BYTES) return error.VerificationIncomplete;
    if (verification_progress.hidesExitCode(verification.command, ";|\n")) return error.VerificationHidesExitCode;
    if (alwaysSucceeds(verification.command)) return error.VerificationChecksNothing;
}

fn alwaysSucceeds(command: []const u8) bool {
    if (std.mem.indexOf(u8, command, "&&") != null) return false;
    var words = std.mem.tokenizeAny(u8, command, " \t");
    const head = words.next() orelse return true;
    for ([_][]const u8{ "echo", "printf", "true", ":" }) |name| {
        if (std.mem.eql(u8, head, name)) return true;
    }
    return false;
}

pub const TaskText = struct {
    body: []const u8,
    encoded: ?[]const u8,

    pub fn split(text: []const u8) TaskText {
        const line_start = if (std.mem.lastIndexOfScalar(u8, text, '\n')) |newline| newline + 1 else 0;
        const line = text[line_start..];
        if (!std.mem.startsWith(u8, line, LINE_PREFIX)) return .{ .body = text, .encoded = null };
        return .{ .body = text[0..line_start -| 1], .encoded = line[LINE_PREFIX.len..] };
    }

    pub fn verification(self: TaskText, allocator: std.mem.Allocator) ArgumentError!?Parsed {
        const parsed = try parse(allocator, self.encoded orelse return null);
        errdefer parsed.deinit();
        try validate(parsed.value);
        return parsed;
    }
};

pub fn encode(allocator: std.mem.Allocator, verification: Verification) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(allocator, verification, .{});
}

pub fn joinText(allocator: std.mem.Allocator, body: []const u8, encoded: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(allocator, "{s}\n" ++ LINE_PREFIX ++ "{s}", .{ body, encoded });
}

pub const Exit = struct {
    code: i64,
    output: []const u8,
};

pub const RunState = union(enum) {
    running: []const u8,
    exited: Exit,

    fn deinit(self: RunState, gpa: std.mem.Allocator) void {
        switch (self) {
            .running => |job_id| gpa.free(job_id),
            .exited => |exit| gpa.free(exit.output),
        }
    }
};

pub const RunLedger = struct {
    runs: std.ArrayList(Run) = .empty,
    checks: std.StringHashMapUnmanaged(void) = .empty,

    const Run = struct {
        command: []const u8,
        state: RunState,

        fn deinit(self: Run, gpa: std.mem.Allocator) void {
            gpa.free(self.command);
            self.state.deinit(gpa);
        }
    };

    pub fn deinit(self: *RunLedger, gpa: std.mem.Allocator) void {
        self.forgetAll(gpa);
        self.runs.deinit(gpa);
        var commands = self.checks.keyIterator();
        while (commands.next()) |command| gpa.free(command.*);
        self.checks.deinit(gpa);
    }

    pub fn declareCheck(self: *RunLedger, gpa: std.mem.Allocator, command: []const u8) error{OutOfMemory}!void {
        if (self.checks.contains(command)) return;
        const owned = try gpa.dupe(u8, command);
        errdefer gpa.free(owned);
        try self.checks.put(gpa, owned, {});
    }

    pub fn latest(self: *const RunLedger, command: []const u8) ?RunState {
        const index = self.indexOfCommand(command) orelse return null;
        return self.runs.items[index].state;
    }

    pub fn observeCompletedSlot(self: *RunLedger, gpa: std.mem.Allocator, slot: tool_exec.Slot) void {
        if (self.editsWork(gpa, slot)) self.forgetAll(gpa);
    }

    pub fn observeTurn(self: *RunLedger, gpa: std.mem.Allocator, slots: []const tool_exec.Slot) void {
        var edits: usize = 0;
        var editor: ?usize = null;
        for (slots, 0..) |slot, index| {
            if (!self.editsWork(gpa, slot)) continue;
            edits += 1;
            editor = index;
        }
        if (edits > 0) self.forgetAll(gpa);
        if (edits > 1) return;
        for (slots, 0..) |slot, index| {
            const edited_by_another = if (editor) |editing| editing != index else false;
            if (edited_by_another or slot.decision != .run or slot.pending) continue;
            if (std.mem.eql(u8, slot.name, "Bash")) {
                self.observeCommand(gpa, slot);
            } else if (std.mem.eql(u8, slot.name, "BashOutput")) {
                self.observeJob(gpa, slot.content orelse continue);
            }
        }
    }

    fn editsWork(self: *const RunLedger, gpa: std.mem.Allocator, slot: tool_exec.Slot) bool {
        return changedFiles(slot) and !self.runsCheck(gpa, slot);
    }

    fn runsCheck(self: *const RunLedger, gpa: std.mem.Allocator, slot: tool_exec.Slot) bool {
        if (std.mem.eql(u8, slot.name, "BashOutput")) {
            const job_id = util_json.topLevelStringField(slot.content orelse return false, "job_id") orelse return false;
            const index = self.indexOfJob(job_id) orelse return false;
            return self.checks.contains(self.runs.items[index].command);
        }
        if (!std.mem.eql(u8, slot.name, "Bash")) return false;
        const command = (commandOf(gpa, slot) catch return false) orelse return false;
        defer gpa.free(command);
        return self.checks.contains(command);
    }

    fn observeCommand(self: *RunLedger, gpa: std.mem.Allocator, slot: tool_exec.Slot) void {
        const command = (commandOf(gpa, slot) catch return self.forgetAll(gpa)) orelse return;
        defer gpa.free(command);
        self.forgetCommand(gpa, command);
        const content = slot.content orelse return;
        const state = runState(gpa, content) catch return orelse return;
        self.remember(gpa, command, state) catch state.deinit(gpa);
    }

    fn observeJob(self: *RunLedger, gpa: std.mem.Allocator, content: []const u8) void {
        const job_id = util_json.topLevelStringField(content, "job_id") orelse return;
        const status = util_json.topLevelStringField(content, "status") orelse return;
        if (std.mem.eql(u8, status, "running")) return;
        const index = self.indexOfJob(job_id) orelse return;
        const exit = exitOf(gpa, content) catch null;
        if (exit == null or !std.mem.eql(u8, status, "exited")) {
            if (exit) |unused| gpa.free(unused.output);
            return self.forgetAt(gpa, index);
        }
        const run = &self.runs.items[index];
        run.state.deinit(gpa);
        run.state = .{ .exited = exit.? };
    }

    fn remember(self: *RunLedger, gpa: std.mem.Allocator, command: []const u8, state: RunState) !void {
        if (command.len > MAX_COMMAND_BYTES) return error.CommandTooLong;
        const owned = try gpa.dupe(u8, command);
        errdefer gpa.free(owned);
        try self.runs.ensureUnusedCapacity(gpa, 1);
        if (self.runs.items.len == MAX_TRACKED_RUNS) self.forgetAt(gpa, 0);
        self.runs.appendAssumeCapacity(.{ .command = owned, .state = state });
    }

    fn indexOfCommand(self: *const RunLedger, command: []const u8) ?usize {
        for (self.runs.items, 0..) |run, index| {
            if (std.mem.eql(u8, run.command, command)) return index;
        }
        return null;
    }

    fn indexOfJob(self: *const RunLedger, job_id: []const u8) ?usize {
        for (self.runs.items, 0..) |run, index| switch (run.state) {
            .running => |running| if (std.mem.eql(u8, running, job_id)) return index,
            .exited => {},
        };
        return null;
    }

    fn forgetCommand(self: *RunLedger, gpa: std.mem.Allocator, command: []const u8) void {
        if (self.indexOfCommand(command)) |index| self.forgetAt(gpa, index);
    }

    fn forgetAt(self: *RunLedger, gpa: std.mem.Allocator, index: usize) void {
        self.runs.orderedRemove(index).deinit(gpa);
    }

    fn forgetAll(self: *RunLedger, gpa: std.mem.Allocator) void {
        for (self.runs.items) |run| run.deinit(gpa);
        self.runs.clearRetainingCapacity();
    }
};

fn commandOf(gpa: std.mem.Allocator, slot: tool_exec.Slot) !?[]u8 {
    const raw = util_json.topLevelStringField(slot.input, "command") orelse return null;
    const unescaped = try util_json.unescapeString(raw, gpa);
    defer gpa.free(unescaped);
    return try gpa.dupe(u8, std.mem.trim(u8, unescaped, " \t\r\n"));
}

fn changedFiles(slot: tool_exec.Slot) bool {
    if (verification_progress.isRealizedMutation(slot.effect, slot.effect_valid)) return true;
    for (slot.file_changes orelse return false) |record| {
        if (record.status.changedDisk()) return true;
    }
    return false;
}

fn runState(gpa: std.mem.Allocator, content: []const u8) !?RunState {
    if (try exitOf(gpa, content)) |exit| return .{ .exited = exit };
    const job_id = util_json.topLevelStringField(content, "job_id") orelse return null;
    return .{ .running = try gpa.dupe(u8, job_id) };
}

fn exitOf(gpa: std.mem.Allocator, content: []const u8) !?Exit {
    const raw_code = util_json.topLevelField(content, "exit_code") orelse return null;
    const code = std.fmt.parseInt(i64, raw_code, 10) catch return null;
    const stdout = try util_json.unescapeString(util_json.topLevelStringField(content, "stdout") orelse "", gpa);
    defer gpa.free(stdout);
    return .{ .code = code, .output = try gpa.dupe(u8, tail(stdout)) };
}

pub fn sanitizeOutput(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == 0x1B and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and (text[i] < 0x40 or text[i] > 0x7E)) i += 1;
            if (i < text.len) i += 1;
            continue;
        }
        if (b == 0x1B) {
            i += 1;
            continue;
        }
        if ((b < 0x20 and b != '\n' and b != '\t') or b == 0x7F) {
            try out.append(gpa, ' ');
        } else {
            try out.append(gpa, b);
        }
        i += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn tail(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len <= MAX_OUTPUT_BYTES) return trimmed;
    var start = trimmed.len - MAX_OUTPUT_BYTES;
    while (start < trimmed.len and trimmed[start] & 0xC0 == 0x80) start += 1;
    return trimmed[start..];
}

const testing = std.testing;

fn bashSlot(input: []const u8, content: []const u8) tool_exec.Slot {
    return .{ .decision = .run, .name = "Bash", .id = "b", .input = input, .content = @constCast(content) };
}

fn jobSlot(content: []const u8) tool_exec.Slot {
    return .{ .decision = .run, .name = "BashOutput", .id = "o", .input = "{}", .content = @constCast(content) };
}

fn editSlot() tool_exec.Slot {
    return .{ .decision = .run, .name = "Edit", .id = "e", .input = "{}", .effect = .{ .file_mutation_v2 = .{
        .mutation = .{
            .path_sha256 = [_]u8{'0'} ** 64,
            .before_state = .known,
            .before_sha256 = [_]u8{'1'} ** 64,
            .before_bytes = 1,
            .after_bytes = 1,
            .after_sha256 = [_]u8{'2'} ** 64,
            .change = .changed,
        },
        .reobservation = .{
            .state = .matched,
            .observed_sha256 = [_]u8{'1'} ** 64,
            .observed_bytes = 2,
        },
    } } };
}

test "verification arguments reject commands whose exit code proves nothing" {
    const cases = [_]struct { args: []const u8, expected: ArgumentError }{
        .{ .args = "{\"verification\":\"run the tests\"}", .expected = error.VerificationMalformed },
        .{ .args = "{\"verification\":{\"criteria\":\"tests pass\"}}", .expected = error.VerificationMalformed },
        .{ .args = "{\"verification\":{\"criteria\":\" \",\"command\":\"make test\"}}", .expected = error.VerificationIncomplete },
        .{ .args = "{\"verification\":{\"criteria\":\"c\",\"command\":\"make test | tail -5\"}}", .expected = error.VerificationHidesExitCode },
        .{ .args = "{\"verification\":{\"criteria\":\"c\",\"command\":\"make test || true\"}}", .expected = error.VerificationHidesExitCode },
        .{ .args = "{\"verification\":{\"criteria\":\"c\",\"command\":\"make test\\necho ok\"}}", .expected = error.VerificationHidesExitCode },
        .{ .args = "{\"verification\":{\"criteria\":\"c\",\"command\":\"echo passed\"}}", .expected = error.VerificationChecksNothing },
    };
    for (cases) |case| try testing.expectError(case.expected, fromArguments(testing.allocator, case.args));
    try testing.expect(try fromArguments(testing.allocator, "{\"verification\":null}") == null);
    var accepted = (try fromArguments(testing.allocator, "{\"verification\":{\"criteria\":\"c\",\"command\":\" cd app && grep -q 'a|b' out.txt 2>&1 \"}}")).?;
    defer accepted.deinit();
    try testing.expectEqualStrings("cd app && grep -q 'a|b' out.txt 2>&1", accepted.value.command);
}

test "task text keeps the body and the verification apart" {
    const encoded = try encode(testing.allocator, .{ .criteria = "two\nlines", .command = "test -s \"a b\"" });
    defer testing.allocator.free(encoded);
    const text = try joinText(testing.allocator, "subject\ndescription", encoded);
    defer testing.allocator.free(text);
    const split = TaskText.split(text);
    try testing.expectEqualStrings("subject\ndescription", split.body);
    var parsed = (try split.verification(testing.allocator)).?;
    defer parsed.deinit();
    try testing.expectEqualStrings("two\nlines", parsed.value.criteria);
    try testing.expectEqualStrings("test -s \"a b\"", parsed.value.command);
    try testing.expect(TaskText.split("subject\ndescription").encoded == null);
}

test "the last run of a command decides, and a file change voids earlier runs" {
    var ledger = RunLedger{};
    defer ledger.deinit(testing.allocator);
    const passed = bashSlot("{\"command\":\"make test\"}", "{\"stdout\":\"ok\\n\",\"stderr\":\"\",\"exit_code\":0}");
    const failed = bashSlot("{\"command\":\"make test\"}", "{\"stdout\":\"\",\"stderr\":\"\",\"exit_code\":2}");

    ledger.observeTurn(testing.allocator, &.{passed});
    try testing.expectEqual(@as(i64, 0), ledger.latest("make test").?.exited.code);
    try testing.expectEqualStrings("ok", ledger.latest("make test").?.exited.output);
    ledger.observeTurn(testing.allocator, &.{failed});
    try testing.expectEqual(@as(i64, 2), ledger.latest("make test").?.exited.code);

    ledger.observeTurn(testing.allocator, &.{passed});
    ledger.observeTurn(testing.allocator, &.{editSlot()});
    try testing.expect(ledger.latest("make test") == null);
    ledger.observeTurn(testing.allocator, &.{ editSlot(), passed });
    try testing.expect(ledger.latest("make test") == null);
}

test "files written by a declared check void no check, but other changes still do" {
    const gpa = testing.allocator;
    const record = [_]file_change.Record{.{
        .locator = .{ .workspace_path = "build/out.bin" },
        .kind = .created,
        .status = .applied,
        .tool = "Bash",
        .tool_use_id = "b",
        .agent_depth = 0,
        .before_bytes = 0,
        .after_bytes = 1,
    }};
    var build = bashSlot("{\"command\":\"make build\"}", "{\"stdout\":\"\",\"stderr\":\"\",\"exit_code\":0}");
    build.file_changes = @constCast(&record);
    var package = bashSlot("{\"command\":\"make package\"}", "{\"stdout\":\"\",\"stderr\":\"\",\"exit_code\":0}");
    package.file_changes = @constCast(&record);
    const lint = bashSlot("{\"command\":\"make lint\"}", "{\"stdout\":\"\",\"stderr\":\"\",\"exit_code\":0}");

    var ledger = RunLedger{};
    defer ledger.deinit(gpa);
    ledger.observeTurn(gpa, &.{ build, lint, package });
    try testing.expect(ledger.latest("make lint") == null);

    for ([_][]const u8{ "make build", "make package" }) |command| try ledger.declareCheck(gpa, command);
    ledger.observeTurn(gpa, &.{ build, lint, package });
    ledger.observeTurn(gpa, &.{build});
    for ([_][]const u8{ "make build", "make lint", "make package" }) |command| {
        try testing.expectEqual(@as(i64, 0), ledger.latest(command).?.exited.code);
    }
    ledger.observeTurn(gpa, &.{ build, editSlot() });
    try testing.expect(ledger.latest("make lint") == null);
    try testing.expect(ledger.latest("make build") == null);
}

test "a background run counts once its exit is read, unless a file changed meanwhile" {
    var ledger = RunLedger{};
    defer ledger.deinit(testing.allocator);
    const started = bashSlot("{\"command\":\"make bench\"}", "{\"auto_backgrounded\":true,\"job_id\":\"j1\"}");
    const running = jobSlot("{\"job_id\":\"j1\",\"status\":\"running\",\"stdout\":\"\"}");
    const exited = jobSlot("{\"job_id\":\"j1\",\"status\":\"exited\",\"exit_code\":0,\"stdout\":\"4.2 MB\"}");

    ledger.observeTurn(testing.allocator, &.{started});
    ledger.observeTurn(testing.allocator, &.{running});
    try testing.expectEqualStrings("j1", ledger.latest("make bench").?.running);
    ledger.observeTurn(testing.allocator, &.{exited});
    try testing.expectEqualStrings("4.2 MB", ledger.latest("make bench").?.exited.output);

    ledger.observeTurn(testing.allocator, &.{started});
    ledger.observeTurn(testing.allocator, &.{editSlot()});
    ledger.observeTurn(testing.allocator, &.{exited});
    try testing.expect(ledger.latest("make bench") == null);
}

test "a Windows negative background exit is recorded as a failed verification" {
    var ledger = RunLedger{};
    defer ledger.deinit(testing.allocator);
    const started = bashSlot("{\"command\":\"make check\"}", "{\"auto_backgrounded\":true,\"job_id\":\"j1\"}");
    const exited = jobSlot("{\"job_id\":\"j1\",\"status\":\"exited\",\"exit_code\":-1,\"stdout\":\"failed\"}");
    ledger.observeTurn(testing.allocator, &.{started});
    ledger.observeTurn(testing.allocator, &.{exited});
    const result = ledger.latest("make check").?.exited;
    try testing.expectEqual(@as(i64, -1), result.code);
    try testing.expectEqualStrings("failed", result.output);
}

test "observeCompletedSlot invalidates stale verification runs inside the same batch" {
    var ledger = RunLedger{};
    defer ledger.deinit(testing.allocator);
    const passed = bashSlot("{\"command\":\"make test\"}", "{\"stdout\":\"ok\\n\",\"stderr\":\"\",\"exit_code\":0}");
    ledger.observeTurn(testing.allocator, &.{passed});
    try testing.expect(ledger.latest("make test") != null);
    ledger.observeCompletedSlot(testing.allocator, editSlot());
    try testing.expect(ledger.latest("make test") == null);
}

test "sanitizeOutput strips ANSI escapes and control bytes while keeping text and newlines" {
    const cleaned = try sanitizeOutput(testing.allocator, "\x1b[31mFAIL\x1b[0m\r\nline\x00two\tok\x7f");
    defer testing.allocator.free(cleaned);
    try testing.expectEqualStrings("FAIL \nline two\tok ", cleaned);
}
