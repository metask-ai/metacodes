const std = @import("std");
const sdk = @import("agentcore-sdk");
const cmd_output = @import("cmd_output.zig");
const session_theme = @import("tui/session_theme.zig");
const feedback = @import("feedback_draft.zig");
const SessionId = @import("metacodes-base").util.session_id.SessionId;

const max_error_reports: usize = 16;

pub const Context = struct {
    root: []const u8,
    labels: @import("metacodes-base").app.session_host.Interaction.ModelLabels,
    frontend: *@import("foreground.zig").Frontend,
};

pub const Step = enum { idle, suggestion_text, bug_description, bug_attach, bug_confirm, bug_export };

pub const Flow = struct {
    gpa: std.mem.Allocator,
    step: Step = .idle,
    description: ?[]u8 = null,
    draft: ?feedback.Draft = null,
    reports: feedback.Reports = .{},
    hinted_bug: bool = false,
    error_reports: std.AutoHashMapUnmanaged(u64, void) = .empty,
    error_session: ?SessionId = null,

    pub fn deinit(self: *Flow) void {
        self.reset();
        self.error_reports.deinit(self.gpa);
        self.reports.deinit(self.gpa);
    }

    pub fn active(self: *const Flow) bool {
        return self.step != .idle;
    }

    fn reset(self: *Flow) void {
        if (self.description) |text| self.gpa.free(text);
        if (self.draft) |draft| draft.close();
        self.description = null;
        self.draft = null;
        self.step = .idle;
    }

    pub fn cancel(self: *Flow) void {
        if (!self.active()) return;
        self.reset();
        cmd_output.print("{s}Feedback cancelled; nothing was sent.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
    }

    pub fn startSuggestion(self: *Flow, ctx: Context, text: []const u8) void {
        self.reset();
        if (text.len > 0) return self.prepare(ctx, .suggestion, text, false);
        self.step = .suggestion_text;
        cmd_output.print("What would you like to tell us? Type it and press Enter (/cancel to stop).\n", .{});
    }

    pub fn startBug(self: *Flow, text: []const u8) void {
        self.reset();
        if (text.len > 0) return self.takeDescription(text);
        self.step = .bug_description;
        cmd_output.print("Describe the bug: what you did, what you expected and what happened instead (/cancel to stop).\n", .{});
    }

    pub fn answer(self: *Flow, ctx: Context, line: []const u8) void {
        switch (self.step) {
            .idle => {},
            .suggestion_text => self.prepare(ctx, .suggestion, line, false),
            .bug_description => self.takeDescription(line),
            .bug_attach => self.prepare(ctx, .bug, self.description.?, yes(line)),
            .bug_confirm => if (yes(line)) self.send(.bug, true) else self.cancel(),
            .bug_export => if (yes(line)) self.exportZip() else {
                self.reset();
                cmd_output.print("{s}Not sent.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
            },
        }
    }

    fn takeDescription(self: *Flow, text: []const u8) void {
        self.description = self.gpa.dupe(u8, text) catch return self.fail("out of memory");
        self.step = .bug_attach;
        cmd_output.print("Attach this session (its transcript, metadata and request spans) so we can reproduce it? [y/N]\n", .{});
    }

    const Kind = enum { suggestion, bug };

    fn prepare(self: *Flow, ctx: Context, kind: Kind, description: []const u8, attach: bool) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const session = ctx.frontend.session();
        const dir = if (attach and ctx.frontend.standsIn() == .none) session.sessionDirectory() catch null else null;
        defer if (dir) |path| session.gpa.free(path);
        const json = std.json.Stringify.valueAlloc(arena, .{
            .kind = kind,
            .description = description,
            .model = ctx.labels.model,
            .provider = ctx.labels.provider,
            .session_id = if (attach) session.session_id else null,
            .session_dir = dir,
        }, .{}) catch return self.fail("out of memory");
        self.draft = feedback.Draft.open(self.gpa, ctx.root, json) catch |err| return self.fail(@errorName(err));
        if (attach) {
            const reply = self.draft.?.read(feedback.Preview, arena) catch |err| return self.fail(@errorName(err));
            if (reply.attached) {
                const preview = reply.text orelse return self.fail("missing session preview");
                const origin = reply.origin orelse return self.fail("missing feedback address");
                cmd_output.print("These files will be uploaded to {s}, with the secrets found masked:\n{s}Upload them? [y/N]\n", .{ origin, preview });
                self.step = .bug_confirm;
                return;
            }
            if (reply.reason) |reason| {
                cmd_output.print("{s}The session files could not be read ({s}); sending the report without them.{s}\n", .{ session_theme.theme.warn, reason, session_theme.theme.reset });
            } else cmd_output.print("{s}This session has nothing saved yet; sending the report without it.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
        }
        self.send(kind, attach);
    }

    fn send(self: *Flow, kind: Kind, confirm: bool) void {
        const draft = self.draft.?;
        if (confirm) draft.write("send\n") catch |err| return self.fail(@errorName(err));
        cmd_output.print("{s}Sending…{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const reply = draft.read(feedback.Reply, scratch.allocator()) catch |err| return self.fail(@errorName(err));
        const th = session_theme.theme;
        switch (reply.outcome orelse return self.fail("missing feedback result")) {
            .accepted => {
                const id = reply.id orelse return self.fail("missing feedback id");
                cmd_output.print("{s}Thanks! {s} as {s}.{s}\n", .{ th.success, if (kind == .bug) "Bug reported" else "Sent", id, th.reset });
                return self.reset();
            },
            .too_large => cmd_output.print("{s}The feedback service refused the report as too large (HTTP 413).{s}\n", .{ th.danger, th.reset }),
            .refused => if (reply.message.len > 0)
                cmd_output.print("{s}The feedback service refused the report (HTTP {d}: {s}).{s}\n", .{ th.danger, reply.status orelse 0, reply.message, th.reset })
            else
                cmd_output.print("{s}The feedback service refused the report (HTTP {d}).{s}\n", .{ th.danger, reply.status orelse 0, th.reset }),
            .failed => cmd_output.print("{s}The report could not be sent ({s}).{s}\n", .{ th.danger, reply.reason orelse "unknown", th.reset }),
        }
        if (kind != .bug) return self.reset();
        cmd_output.print("Save the report as a zip file you can send us another way? [y/N]\n", .{});
        self.step = .bug_export;
    }

    fn exportZip(self: *Flow) void {
        defer self.reset();
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const draft = self.draft.?;
        draft.write("export\n") catch |err| return self.fail(@errorName(err));
        const reply = draft.read(feedback.Reply, scratch.allocator()) catch |err| return self.fail(@errorName(err));
        const path = reply.path orelse {
            cmd_output.print("{s}The zip could not be written: {s}{s}\n", .{ session_theme.theme.danger, reply.reason orelse "missing zip path", session_theme.theme.reset });
            return;
        };
        cmd_output.print("Saved the report to {s}\n", .{path});
    }

    fn enterSession(self: *Flow, session: SessionId) void {
        if (self.error_session) |current| if (std.mem.eql(u8, current.asSlice(), session.asSlice())) return;
        self.error_session = session;
        self.error_reports.clearRetainingCapacity();
        self.hinted_bug = false;
    }

    fn reported(self: *Flow, report_json: []const u8) bool {
        if (self.error_reports.count() >= max_error_reports) return true;
        const seen = self.error_reports.getOrPut(self.gpa, std.hash.Wyhash.hash(0, report_json)) catch return true;
        return seen.found_existing;
    }

    fn fail(self: *Flow, why: []const u8) void {
        self.reset();
        if (std.mem.eql(u8, why, "MissingRunner")) {
            cmd_output.print("{s}Feedback needs {s} next to this executable. Reinstall both from the same release.{s}\n", .{ session_theme.theme.danger, @import("../runner_forward.zig").runner_file, session_theme.theme.reset });
            return;
        }
        cmd_output.print("{s}Feedback could not be prepared: {s}{s}\n", .{ session_theme.theme.danger, why, session_theme.theme.reset });
    }

    pub fn reportModelError(self: *Flow, ctx: Context, failure: ?sdk.protocol.ModelError) void {
        self.enterSession(SessionId.fromSlice(ctx.frontend.session().session_id) orelse SessionId.single);
        if (reportsEnabled()) send_report: {
            const json = std.json.Stringify.valueAlloc(self.gpa, .{
                .kind = "error",
                .model = ctx.labels.model,
                .provider = ctx.labels.provider,
                .diagnostics = .{
                    .stop_reason = "api_error",
                    .category = if (failure) |f| @tagName(f.category) else null,
                    .retry = if (failure) |f| @tagName(f.retry) else null,
                    .code = if (failure) |f| f.code else null,
                    .http_status = if (failure) |f| f.http_status else null,
                    .request_id = if (failure) |f| f.request_id else null,
                    .attempts = if (failure) |f| f.attempts else null,
                },
            }, .{ .emit_null_optional_fields = false }) catch break :send_report;
            defer self.gpa.free(json);
            if (!self.reported(json)) self.reports.start(self.gpa, ctx.root, json);
        }
        if (self.hinted_bug) return;
        self.hinted_bug = true;
        cmd_output.print("{s}To report this with the session attached, use /bug.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
    }
};

fn reportsEnabled() bool {
    const raw = std.c.getenv("METACODES_ERROR_REPORTS") orelse return true;
    for ([_][]const u8{ "off", "0", "false", "no" }) |off| {
        if (std.ascii.eqlIgnoreCase(std.mem.span(raw), off)) return false;
    }
    return true;
}

fn yes(line: []const u8) bool {
    const answer = std.mem.trim(u8, line, " \t");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}
