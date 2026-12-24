const std = @import("std");
const builtin = @import("builtin");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const core = @import("core_imports.zig");
const sync = @import("platform").sync;

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;
const CopyProgress = core.session_migrate.CopyProgress;

pub const MAX_COPY_ID_BYTES: usize = 64;

pub const TestCopyHook = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque) void,
};

var test_copy_hook: if (builtin.is_test) ?TestCopyHook else void = if (builtin.is_test) null else {};

pub fn setTestCopyHook(hook: ?TestCopyHook) void {
    if (comptime !builtin.is_test) @compileError("test copy hooks are unavailable in production builds");
    test_copy_hook = hook;
}

pub const ActiveCopies = struct {
    mutex: sync.Mutex = .{},
    first: ?*Active = null,

    pub const Active = struct {
        copies: *ActiveCopies,
        id: []const u8,
        progress: ?CopyProgress = null,
        next: ?*Active = null,

        pub fn observer(self: *Active) core.session_migrate.CopyObserver {
            return .{ .context = self, .report = report };
        }

        fn report(context: *anyopaque, progress: CopyProgress) void {
            const self: *Active = @ptrCast(@alignCast(context));
            {
                self.copies.mutex.lock();
                defer self.copies.mutex.unlock();
                self.progress = progress;
            }
            if (comptime builtin.is_test) if (test_copy_hook) |hook| hook.runFn(hook.ctx);
        }
    };

    pub fn begin(self: *ActiveCopies, active: *Active) error{CopyIdInUse}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.find(active.id) != null) return error.CopyIdInUse;
        active.next = self.first;
        self.first = active;
    }

    pub fn end(self: *ActiveCopies, active: *Active) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        var link = &self.first;
        while (link.*) |known| : (link = &known.next) if (known == active) {
            link.* = known.next;
            return;
        };
    }

    const State = union(enum) { none, running: ?CopyProgress };

    fn state(self: *ActiveCopies, id: []const u8) State {
        self.mutex.lock();
        defer self.mutex.unlock();
        const active = self.find(id) orelse return .none;
        return .{ .running = active.progress };
    }

    fn find(self: *const ActiveCopies, id: []const u8) ?*Active {
        var next = self.first;
        while (next) |active| : (next = active.next) if (std.mem.eql(u8, active.id, id)) return active;
        return null;
    }
};

pub fn isCopyId(id: []const u8) bool {
    if (id.len == 0 or id.len > MAX_COPY_ID_BYTES) return false;
    for (id) |byte| if (byte == ' ' or !std.ascii.isPrint(byte)) return false;
    return true;
}

pub fn invalidCopyId(failure: *Failure, id: []const u8) Error {
    return provider.invalid(failure, "invalid_copy_id", &.{.{ .key = "copy_id", .value = id }});
}

const ProgressRequest = struct { copy_id: []const u8 };

pub fn importProgress(copies: *ActiveCopies, request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const request = try provider.parse(ProgressRequest, arena_state.allocator(), request_json, failure);
    if (!isCopyId(request.copy_id)) return invalidCopyId(failure, request.copy_id);
    var out = Writer.init();
    defer out.deinit();
    writeState(&out, copies.state(request.copy_id)) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeState(out: *Writer, state: ActiveCopies.State) !void {
    const known = switch (state) {
        .none => return out.raw("{\"state\":\"none\"}"),
        .running => |known| known,
    };
    try out.raw("{\"state\":\"running\",\"files_done\":");
    try out.number(if (known) |copied| copied.files_done else 0);
    try out.raw(",\"files_total\":");
    try out.optionalNumber(if (known) |copied| copied.files_total else null);
    try out.raw(",\"bytes_done\":");
    try out.number(if (known) |copied| copied.bytes_done else 0);
    try out.raw(",\"bytes_total\":");
    try out.optionalNumber(if (known) |copied| copied.bytes_total else null);
    try out.raw("}");
}

test "a copy is listed under its id until it ends, and an unknown total is null, never zero" {
    var copies: ActiveCopies = .{};
    var first: ActiveCopies.Active = .{ .copies = &copies, .id = "first" };
    var second: ActiveCopies.Active = .{ .copies = &copies, .id = "second" };
    var again: ActiveCopies.Active = .{ .copies = &copies, .id = "first" };
    try copies.begin(&first);
    try copies.begin(&second);
    try std.testing.expectError(error.CopyIdInUse, copies.begin(&again));
    var failure: Failure = .{ .status = 0, .message = "" };
    const observer = first.observer();
    const Step = struct { reported: ?CopyProgress, expected: []const u8 };
    for ([_]Step{
        .{ .reported = null, .expected = "{\"state\":\"running\",\"files_done\":0,\"files_total\":null,\"bytes_done\":0,\"bytes_total\":null}" },
        .{ .reported = .{ .files_done = 1, .files_total = 3, .bytes_done = 7, .bytes_total = null }, .expected = "{\"state\":\"running\",\"files_done\":1,\"files_total\":3,\"bytes_done\":7,\"bytes_total\":null}" },
        .{ .reported = .{ .files_done = 3, .files_total = 3, .bytes_done = 9, .bytes_total = 9 }, .expected = "{\"state\":\"running\",\"files_done\":3,\"files_total\":3,\"bytes_done\":9,\"bytes_total\":9}" },
    }) |step| {
        if (step.reported) |reported| observer.report(observer.context, reported);
        const answer = try importProgress(&copies, "{\"copy_id\":\"first\"}", &failure);
        defer allocator.free(answer);
        try std.testing.expectEqualStrings(step.expected, answer);
    }
    copies.end(&first);
    const ended = try importProgress(&copies, "{\"copy_id\":\"first\"}", &failure);
    defer allocator.free(ended);
    try std.testing.expectEqualStrings("{\"state\":\"none\"}", ended);
    try copies.begin(&again);
    copies.end(&second);
    copies.end(&again);
    try std.testing.expect(copies.first == null);
    try std.testing.expect(isCopyId("0196b2c0-a1f2") and !isCopyId("") and !isCopyId("two words") and !isCopyId("x" ** 65));
}
