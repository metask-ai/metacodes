const std = @import("std");
const sdk = @import("agentcore-sdk");
const app_mod = @import("metacodes-runner").app_root;
const cmd_output = @import("cmd_output.zig");
const session_theme = @import("tui/session_theme.zig");
const feedback = @import("metacodes-runner").feedback;
const feedback_bundle = @import("metacodes-runner").feedback_bundle;

const error_report_grace_ms: u64 = 3_000;
const max_error_reports: usize = 16;
const SessionId = @FieldType(app_mod.App, "session_id");

pub const Step = enum { idle, suggestion_text, bug_description, bug_attach, bug_confirm, bug_export };

pub const Flow = struct {
    gpa: std.mem.Allocator,
    step: Step = .idle,
    description: ?[]u8 = null,
    bundle: ?feedback_bundle.Bundle = null,
    report_json: ?[]u8 = null,
    key: feedback.IdempotencyKey = undefined,
    hinted_bug: bool = false,
    error_reports: std.AutoHashMapUnmanaged(u64, void) = .empty,
    error_session: ?SessionId = null,

    pub fn deinit(self: *Flow) void {
        self.reset();
        self.error_reports.deinit(self.gpa);
        feedback.awaitErrorReports(error_report_grace_ms);
    }

    pub fn active(self: *const Flow) bool {
        return self.step != .idle;
    }

    fn reset(self: *Flow) void {
        if (self.description) |text| self.gpa.free(text);
        if (self.bundle) |*bundle| bundle.deinit(self.gpa);
        if (self.report_json) |json| self.gpa.free(json);
        self.description = null;
        self.bundle = null;
        self.report_json = null;
        self.step = .idle;
    }

    pub fn cancel(self: *Flow) void {
        if (!self.active()) return;
        self.reset();
        cmd_output.print("{s}Feedback cancelled; nothing was sent.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
    }

    pub fn startSuggestion(self: *Flow, app: *app_mod.App, text: []const u8) void {
        self.reset();
        if (text.len > 0) return self.sendSuggestion(app, text);
        self.step = .suggestion_text;
        cmd_output.print("What would you like to tell us? Type it and press Enter (/cancel to stop).\n", .{});
    }

    pub fn startBug(self: *Flow, text: []const u8) void {
        self.reset();
        if (text.len > 0) return self.takeDescription(text);
        self.step = .bug_description;
        cmd_output.print("Describe the bug: what you did, what you expected and what happened instead (/cancel to stop).\n", .{});
    }

    pub fn answer(self: *Flow, app: *app_mod.App, line: []const u8) void {
        switch (self.step) {
            .idle => {},
            .suggestion_text => {
                self.step = .idle;
                self.sendSuggestion(app, line);
            },
            .bug_description => self.takeDescription(line),
            .bug_attach => if (yes(line)) self.preview(app) else self.sendBug(app, false),
            .bug_confirm => if (yes(line)) self.sendBug(app, true) else self.cancel(),
            .bug_export => if (yes(line)) self.exportZip(app) else {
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

    fn preview(self: *Flow, app: *app_mod.App) void {
        const dir = app.sessionDir() orelse {
            cmd_output.print("{s}This session has nothing saved yet; sending the report without it.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
            return self.sendBug(app, false);
        };
        var bundle = feedback_bundle.collect(self.gpa, dir) catch |err| {
            cmd_output.print("{s}The session files could not be read ({s}); sending the report without them.{s}\n", .{ session_theme.theme.warn, @errorName(err), session_theme.theme.reset });
            return self.sendBug(app, false);
        };
        if (bundle.files.len == 0) {
            bundle.deinit(self.gpa);
            cmd_output.print("{s}This session has nothing saved yet; sending the report without it.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
            return self.sendBug(app, false);
        }
        self.bundle = bundle;
        var text: std.Io.Writer.Allocating = .init(self.gpa);
        defer text.deinit();
        feedback_bundle.writePreview(&text.writer, &bundle) catch return self.fail("out of memory");
        cmd_output.print("These files will be uploaded to {s}, with the secrets found masked:\n{s}Upload them? [y/N]\n", .{ endpointLabel(), text.written() });
        self.step = .bug_confirm;
    }

    fn sendSuggestion(self: *Flow, app: *app_mod.App, text: []const u8) void {
        self.key = feedback.idempotencyKey();
        const json = feedback.reportJson(self.gpa, .{
            .kind = .suggestion,
            .description = text,
            .client = feedback.client(app.displayModel(), app.providerLabel()),
        }) catch return self.fail("out of memory");
        defer self.gpa.free(json);
        var outcome = self.submit(app, json, &.{});
        defer outcome.deinit(self.gpa);
        switch (outcome) {
            .accepted => |id| cmd_output.print("{s}Thanks! Sent as {s}.{s}\n", .{ session_theme.theme.success, id, session_theme.theme.reset }),
            else => printFailure(outcome),
        }
    }

    fn sendBug(self: *Flow, app: *app_mod.App, with_session: bool) void {
        self.key = feedback.idempotencyKey();
        const session_id: []const u8 = &app.session_id.bytes;
        self.report_json = feedback.reportJson(self.gpa, .{
            .kind = .bug,
            .description = self.description orelse "",
            .client = feedback.client(app.displayModel(), app.providerLabel()),
            .session_id = if (with_session) session_id else null,
        }) catch return self.fail("out of memory");
        if (!with_session) if (self.bundle) |*bundle| {
            bundle.deinit(self.gpa);
            self.bundle = null;
        };
        const attachments: []feedback.Attachment = if (self.bundle) |*bundle|
            feedback_bundle.bundleAttachments(bundle, self.gpa) catch return self.fail("out of memory")
        else
            &.{};
        defer if (attachments.len > 0) self.gpa.free(attachments);
        var outcome = self.submit(app, self.report_json.?, attachments);
        defer outcome.deinit(self.gpa);
        switch (outcome) {
            .accepted => |id| {
                cmd_output.print("{s}Thanks! Bug reported as {s}.{s}\n", .{ session_theme.theme.success, id, session_theme.theme.reset });
                self.reset();
            },
            else => {
                printFailure(outcome);
                cmd_output.print("Save the report as a zip file you can send us another way? [y/N]\n", .{});
                self.step = .bug_export;
            },
        }
    }

    fn exportZip(self: *Flow, app: *app_mod.App) void {
        defer self.reset();
        const attachments: []feedback.Attachment = if (self.bundle) |*bundle|
            feedback_bundle.bundleAttachments(bundle, self.gpa) catch return self.fail("out of memory")
        else
            &.{};
        defer if (attachments.len > 0) self.gpa.free(attachments);
        const path = feedback_bundle.exportZip(self.gpa, app.stateRoot(), self.key, self.report_json.?, attachments) catch |err| {
            cmd_output.print("{s}The zip could not be written: {s}{s}\n", .{ session_theme.theme.danger, @errorName(err), session_theme.theme.reset });
            return;
        };
        defer self.gpa.free(path);
        cmd_output.print("Saved the report to {s}\n", .{path});
    }

    fn submit(self: *Flow, app: *app_mod.App, report_json: []const u8, attachments: []const feedback.Attachment) feedback.Outcome {
        var sender = feedback.Sender.prepare(self.gpa, app.stateRoot()) catch return .{ .failed = "InvalidFeedbackUrl" };
        defer sender.deinit(self.gpa);
        cmd_output.print("{s}Sending…{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
        return feedback.submit(self.gpa, sender.endpoint, .{
            .report_json = report_json,
            .attachments = attachments,
            .idempotency_key = self.key,
            .bearer = sender.bearer,
        });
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
        cmd_output.print("{s}Feedback could not be prepared: {s}{s}\n", .{ session_theme.theme.danger, why, session_theme.theme.reset });
    }

    pub fn reportModelError(self: *Flow, app: *app_mod.App, session_id: []const u8, failure: ?sdk.protocol.ModelError) void {
        const session = SessionId.fromSlice(session_id) orelse app.session_id;
        const model_failure = failure orelse return self.reportDiagnostics(app, session, .{ .stop_reason = "api_error" });
        self.reportDiagnostics(app, session, .{
            .stop_reason = "api_error",
            .category = @tagName(model_failure.category),
            .retry = @tagName(model_failure.retry),
            .code = model_failure.code,
            .http_status = model_failure.http_status,
            .request_id = model_failure.request_id,
            .attempts = model_failure.attempts,
        });
    }

    fn reportDiagnostics(self: *Flow, app: *app_mod.App, session: SessionId, diagnostics: feedback.Diagnostics) void {
        self.enterSession(session);
        if (feedback.errorReportsEnabled()) send: {
            var sender = feedback.Sender.prepare(self.gpa, app.stateRoot()) catch break :send;
            defer sender.deinit(self.gpa);
            const json = feedback.reportJson(self.gpa, .{
                .kind = .@"error",
                .client = feedback.client(app.displayModel(), app.providerLabel()),
                .diagnostics = diagnostics,
            }) catch break :send;
            defer self.gpa.free(json);
            if (self.reported(json)) break :send;
            feedback.submitErrorInBackground(sender.endpoint, json, sender.bearer);
        }
        if (self.hinted_bug) return;
        self.hinted_bug = true;
        cmd_output.print("{s}To report this with the session attached, use /bug.{s}\n", .{ session_theme.theme.dim, session_theme.theme.reset });
    }
};

fn yes(line: []const u8) bool {
    const answer = std.mem.trim(u8, line, " \t");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

fn endpointLabel() []const u8 {
    const endpoint = feedback.Endpoint.fromEnv() catch return feedback.default_origin;
    return endpoint.origin;
}

fn printFailure(outcome: feedback.Outcome) void {
    const th = session_theme.theme;
    switch (outcome) {
        .accepted => {},
        .too_large => cmd_output.print("{s}The feedback service refused the report as too large (HTTP 413).{s}\n", .{ th.danger, th.reset }),
        .refused => |refusal| if (refusal.message.len > 0)
            cmd_output.print("{s}The feedback service refused the report (HTTP {d}: {s}).{s}\n", .{ th.danger, refusal.status, refusal.message, th.reset })
        else
            cmd_output.print("{s}The feedback service refused the report (HTTP {d}).{s}\n", .{ th.danger, refusal.status, th.reset }),
        .failed => |why| cmd_output.print("{s}The report could not be sent ({s}).{s}\n", .{ th.danger, why, th.reset }),
    }
}
