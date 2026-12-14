const std = @import("std");
const sdk = @import("agentcore-sdk");
const kernel_auth = @import("../kernel_auth.zig");
const AbiSession = @import("../abi_session.zig").Session;
const Frontend = @import("foreground.zig").Frontend;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const cmd_output = @import("cmd_output.zig");
const teamwork_board = @import("teamwork_board.zig");
const session_theme = @import("tui/session_theme.zig");
const theme = &session_theme.theme;

pub const LineReader = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque) ?[]u8,

    fn read(self: LineReader) ?[]u8 {
        return self.readFn(self.ctx);
    }
};

pub const usage =
    \\Usage: /teamwork [skip-interview] [seats=<role>:<harness>[:<model>],...] <request>
    \\       /teamwork status [<run id>]
    \\
;

const Host = struct {
    state_root: []const u8,
    abort: *AbortSignal,
    reader: LineReader,
};

const Job = struct {
    id: []u8,
    owner: [24]u8,

    fn running(self: Job, frontend: *Frontend) !bool {
        const session = frontend.sessionById(self.owner) orelse return false;
        const bytes = try session.readJobs(frontend.gpa);
        defer frontend.gpa.free(bytes);
        const Run = struct { run_id: []const u8, running: bool };
        const parsed = try std.json.parseFromSlice(struct {
            teamwork: struct { runs: []const Run },
        }, frontend.gpa, bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        for (parsed.value.teamwork.runs) |run| {
            if (std.mem.eql(u8, run.run_id, self.id)) return run.running;
        }
        return false;
    }
};

pub const Session = struct {
    job: ?Job = null,
    board: teamwork_board.Board = .init(std.heap.c_allocator),

    pub fn finish(self: *Session, frontend: *Frontend) void {
        const job = self.job orelse return;
        defer frontend.gpa.free(job.id);
        if (job.running(frontend) catch true) cmd_output.print("Teamwork run {s} was cancelled with this session. Continue it with: metacodes --preview teamwork resume {s} --approve (under the same permission mode and sandbox settings)\n", .{ job.id, job.id });
    }

    pub fn poll(self: *Session, frontend: *Frontend) void {
        const job = self.job orelse return;
        const session = frontend.sessionById(job.owner) orelse return;
        if (self.board.hasTerminalSnapshot()) return;
        var diagnostic = std.mem.zeroes(sdk.types.OwnedBytesV1);
        defer session.api.bufferRelease()(&diagnostic);
        const status = session.api.sessionControl().pollEvents()(session.handle, &diagnostic);
        if (status != sdk.types.STATUS_OK and status != sdk.types.STATUS_BUSY) {
            @import("metacodes-base").util.log.warn("teamwork", "cannot poll team progress ({d})", .{status});
        }
    }

    pub fn handle(self: *Session, frontend: *Frontend, preview: anytype, host: Host, args: []const u8) void {
        self.poll(frontend);
        if (std.mem.eql(u8, args, "status") or std.mem.startsWith(u8, args, "status ")) {
            self.showStatus(frontend, std.mem.trim(u8, args["status".len..], " \t"));
            return;
        }
        if (!preview.teamwork) {
            cmd_output.print("{s}/teamwork is a preview feature and it is off. Start metacodes with --preview=teamwork (or --preview), or set \"preview\": {{\"teamwork\": true}} in config.json.{s}\n", .{ theme.danger, theme.reset });
            return;
        }
        if (std.mem.trim(u8, args, " \t\r\n").len == 0) {
            cmd_output.print("{s}", .{usage});
            return;
        }
        self.begin(frontend, host, args) catch |err| {
            if (err != error.RefusalPrinted) cmd_output.print("{s}/teamwork failed: {s}{s}\n", .{ theme.danger, @errorName(err), theme.reset });
        };
    }

    fn begin(self: *Session, frontend: *Frontend, host: Host, args: []const u8) !void {
        const gpa = frontend.gpa;
        if (self.job) |job| {
            if (try job.running(frontend)) {
                cmd_output.print("{s}Teamwork run {s} is still running. Check it with /teamwork status.{s}\n", .{ theme.warn, job.id, theme.reset });
                return;
            }
            self.poll(frontend);
            gpa.free(job.id);
            self.job = null;
        }
        self.board.clear();
        defer self.clearUnstarted();
        defer host.abort.reset();
        const session = frontend.session();
        const api = session.api.teamwork();
        cmd_output.print("Preparing the teamwork run; unless the request says [skip-interview], the interviewer drafts the task first…\n", .{});
        var prepared = try call(gpa, session, api.prepare(), .{ .request = args });
        defer prepared.deinit();
        const proposal = try prepared.decode(struct { run_id: []const u8, terms: []const u8, skip_interview: bool });
        const id = proposal.run_id;
        var drafted = try interview(gpa, session, host.abort, id, proposal.skip_interview);
        defer drafted.deinit();
        const result = try drafted.decode(struct { outcome: enum { drafted, aborted, interview_failed, budget_exhausted }, proposal: ?[]const u8 });
        switch (result.outcome) {
            .drafted => {},
            .aborted => return ended(host, "The interview was cancelled.", id),
            .interview_failed => return ended(host, "The interviewer did not produce a draft.", id),
            .budget_exhausted => return ended(host, "The budget ran out during the interview.", id),
        }
        var edit: ?[]u8 = null;
        defer if (edit) |text| gpa.free(text);
        const approved = decide(gpa, host.reader, proposal.terms, result.proposal orelse return error.InvalidResponse, &edit);
        const saved_id = try gpa.dupe(u8, id);
        defer if (self.job == null) gpa.free(saved_id);
        var started = try call(gpa, session, api.start(), .{ .run_id = id, .decision = if (approved) "approve" else "reject", .text = edit });
        defer started.deinit();
        const outcome = try started.decode(struct { outcome: enum { rejected, started } });
        if (outcome.outcome == .rejected) return ended(host, "Rejected.", id);
        self.job = .{ .id = saved_id, .owner = session.session_id[0..24].* };
        self.poll(frontend);
        cmd_output.print("Teamwork run {s} has started in the background. Ask about its progress at any time: /teamwork status\n", .{id});
    }

    fn clearUnstarted(self: *Session) void {
        if (self.job == null) self.board.clear();
    }

    fn showStatus(self: *Session, frontend: *Frontend, explicit: []const u8) void {
        const id = if (explicit.len != 0) explicit else if (self.job) |job| job.id else {
            cmd_output.print("No teamwork run in this session. {s}", .{usage});
            return;
        };
        const local = explicit.len == 0;
        const finished = local and !(self.job.?.running(frontend) catch true);
        if (finished) {
            self.poll(frontend);
            if (!self.board.hasTerminalSnapshot()) self.board.clear();
        }
        const shown = local and showProgress(frontend.gpa, &self.board);
        if (shown and !finished) return;
        printStoredStatus(frontend.gpa, id, !shown, finished) catch |err| {
            cmd_output.end();
            cmd_output.print("{s}/teamwork status {s}: {s}{s}\n", .{ theme.danger, id, @errorName(err), theme.reset });
        };
    }
};

fn call(gpa: std.mem.Allocator, session: *AbiSession, slot: sdk.types.SessionJsonRequestFnV1, body: anytype) !kernel_auth.Answer {
    const bytes = try kernel_auth.encode(gpa, body);
    defer gpa.free(bytes);
    var out: kernel_auth.Out = .{};
    const code = slot(session.handle, sdk.bytesView(bytes), &out.result, &out.diagnostic);
    var answer = try kernel_auth.finish(gpa, session.api, code, &out);
    if (answer.ok()) return answer;
    defer answer.deinit();
    const refusal = answer.decode(struct { @"error": []const u8, cause: ?[]const u8 = null }) catch {
        cmd_output.print("{s}/teamwork failed: {s}{s}\n", .{ theme.danger, answer.diagnostic, theme.reset });
        return error.RefusalPrinted;
    };
    cmd_output.print("{s}/teamwork failed: {s}{s}\n", .{ theme.danger, refusal.cause orelse refusal.@"error", theme.reset });
    return error.RefusalPrinted;
}

fn interview(gpa: std.mem.Allocator, session: *AbiSession, abort: *AbortSignal, id: []const u8, skip: bool) !kernel_auth.Answer {
    const body = .{ .run_id = id };
    const slot = session.api.teamwork().interview();
    if (skip) return call(gpa, session, slot, body);
    const bytes = try kernel_auth.encode(gpa, body);
    defer gpa.free(bytes);
    var done = std.atomic.Value(bool).init(false);
    const watcher = try @import("platform").thread.spawn(.waiter, watchInterrupt, .{ session, bytes, abort, &done });
    defer {
        done.store(true, .release);
        watcher.join();
        abort.reset();
    }
    return call(gpa, session, slot, body);
}

fn watchInterrupt(session: *AbiSession, bytes: []const u8, abort: *AbortSignal, done: *std.atomic.Value(bool)) void {
    while (!done.load(.acquire)) {
        if (abort.isAborted()) {
            var out: kernel_auth.Out = .{};
            const code = session.api.teamwork().abortInterview()(session.handle, sdk.bytesView(bytes), &out.result, &out.diagnostic);
            session.api.bufferRelease()(&out.result);
            session.api.bufferRelease()(&out.diagnostic);
            if (code != sdk.types.STATUS_INVALID_STATE) return;
        }
        @import("metacodes-base").util.time.sleepMs(20);
    }
}

fn ended(host: Host, what: []const u8, id: []const u8) void {
    cmd_output.print("{s} Nothing was started. Any interview spend is recorded in {s}/teamwork/{s}/budget.jsonl.\n", .{ what, host.state_root, id });
}

fn printStoredStatus(gpa: std.mem.Allocator, id: []const u8, print: bool, hint: bool) !void {
    const kernel = try kernel_auth.started();
    const request = try kernel_auth.encode(gpa, .{ .run_id = id });
    defer gpa.free(request);
    var out: kernel_auth.Out = .{};
    const code = kernel.api.teamwork().snapshot()(kernel.runtime, sdk.bytesView(request), &out.result, &out.diagnostic);
    if (code != sdk.types.STATUS_OK) {
        var answer = try kernel_auth.finish(gpa, kernel.api, code, &out);
        defer answer.deinit();
        const refusal = answer.decode(struct { @"error": []const u8, cause: ?[]const u8 = null }) catch |err| {
            cmd_output.end();
            cmd_output.print("{s}/teamwork status {s}: {s}{s}\n", .{ theme.danger, id, if (answer.diagnostic.len != 0) answer.diagnostic else @errorName(err), theme.reset });
            return;
        };
        if (std.mem.eql(u8, refusal.@"error", "invalid_run_id")) {
            cmd_output.print("{s}Invalid run id: {s}{s}\n", .{ theme.danger, id, theme.reset });
            return;
        }
        const reason = if (std.mem.eql(u8, refusal.@"error", "run_not_found")) "RunNotFound" else refusal.cause orelse refusal.@"error";
        cmd_output.end();
        cmd_output.print("{s}/teamwork status {s}: {s}{s}\n", .{ theme.danger, id, reason, theme.reset });
        return;
    }
    defer kernel.api.bufferRelease()(&out.result);
    defer kernel.api.bufferRelease()(&out.diagnostic);
    const ptr = out.result.ptr orelse return error.InvalidResponse;
    const bytes = ptr[0..@intCast(out.result.len)];
    if (print) {
        cmd_output.end();
        try cmd_output.stdoutLine(bytes);
    }
    if (hint) {
        const saved = try std.json.parseFromSlice(Saved, gpa, bytes, .{ .ignore_unknown_fields = true });
        defer saved.deinit();
        if (saved.value.resumable()) cmd_output.print("The run paused at its ${d} cap; the worktree is kept. Approve a higher cap and continue with: metacodes --preview teamwork resume {s} --approve --budget-usd <dollars>\n", .{ saved.value.budget.cap_usd, id });
    }
}

const Saved = struct {
    state: []const u8,
    detail: std.json.Value,
    budget: struct { cap_usd: f64 },

    fn resumable(self: Saved) bool {
        if (!std.mem.eql(u8, self.state, "budget_exhausted") or self.detail != .object) return false;
        const point = self.detail.object.get("resume") orelse return false;
        return point == .string and point.string.len != 0;
    }
};

fn showProgress(allocator: std.mem.Allocator, board: *teamwork_board.Board) bool {
    const text = (board.render(allocator, session_theme.theme, null, false) catch return false) orelse return false;
    defer allocator.free(text);
    cmd_output.print("{s}", .{text});
    return true;
}

fn decide(gpa: std.mem.Allocator, reader: LineReader, terms: []const u8, proposal: []const u8, edit: *?[]u8) bool {
    while (true) {
        cmd_output.print("\n{s}Proposed task{s}\n\n{s}\n\n{s}\n", .{ theme.dim, theme.reset, edit.* orelse proposal, terms });
        while (true) {
            cmd_output.print("Approve and start? [y]es / [e]dit / [n]o: ", .{});
            cmd_output.end();
            const line = reader.read() orelse return false;
            defer gpa.free(line);
            const answer = std.mem.trim(u8, line, " \t\r\n");
            if (eqlAny(answer, &.{ "y", "yes", "approve" })) return true;
            if (eqlAny(answer, &.{ "n", "no", "reject" })) return false;
            if (eqlAny(answer, &.{ "e", "edit" })) {
                cmd_output.print("Type the task statement to approve instead:\n", .{});
                cmd_output.end();
                const text = reader.read() orelse return false;
                if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
                    gpa.free(text);
                } else {
                    if (edit.*) |old| gpa.free(old);
                    edit.* = text;
                }
                break;
            }
        }
    }
}

fn eqlAny(text: []const u8, options: []const []const u8) bool {
    for (options) |option| if (std.ascii.eqlIgnoreCase(text, option)) return true;
    return false;
}

test "teamwork REPL: an interview that starts no run leaves no progress panel behind" {
    const gpa = std.testing.allocator;
    var session: Session = .{ .board = .init(gpa) };
    defer session.board.deinit();
    const bytes = try std.json.Stringify.valueAlloc(gpa, sdk.CoreEvent{ .teamwork_snapshot = .{
        .run_id = "run-1",
        .goal = "add a feature",
        .phase = "interviewing",
        .done = 0,
        .total = 1,
        .seats = &.{},
        .budget = .{ .cap_usd = 2, .spent_usd = 0.25 },
        .audit = .{ .used = 0, .max = 1, .last = null },
        .candidates = &.{},
    } }, .{});
    defer gpa.free(bytes);
    try session.board.observe(bytes);
    session.clearUnstarted();
    try std.testing.expect(session.board.held == null);
}

test "teamwork REPL: only a budget pause with a saved resume point offers a higher cap" {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(Saved, gpa,
        \\{"state":"budget_exhausted","detail":{"resume":"implementing"},"budget":{"cap_usd":2}}
    , .{});
    defer parsed.deinit();
    var saved = parsed.value;
    try std.testing.expect(saved.resumable());
    saved.state = "failed";
    try std.testing.expect(!saved.resumable());
    saved.state = "budget_exhausted";
    saved.detail = .null;
    try std.testing.expect(!saved.resumable());
}
