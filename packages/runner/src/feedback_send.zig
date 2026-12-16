const std = @import("std");
const session_bundle = @import("metacodes-internal").core.session_bundle;
const feedback = @import("feedback.zig");
const feedback_bundle = @import("feedback_bundle.zig");
const launch = @import("metacodes-base").app.startup;

pub const usage =
    \\usage: metacodes feedback send --kind <suggestion|bug|error> [report options]
    \\       metacodes feedback send --automatic --diagnostics <json> [--model <label>] [--provider <label>]
    \\       metacodes feedback export --key <key> --kind <suggestion|bug|error> [report options]
    \\
    \\Report options:
    \\  --description <text>       what the user wrote (required for suggestion and bug)
    \\  --model <label>            the model label in use
    \\  --provider <label>         the provider label in use
    \\  --diagnostics <json>       a JSON object of model-failure diagnostics
    \\  --session-id <id>          the session the files belong to (with --files)
    \\  --files <dir>              upload the session files this directory holds,
    \\                             already masked (transcript->export_session writes them)
    \\  --key <key>                the report's Idempotency-Key (32 hex digits); new when omitted
    \\
    \\send uploads one report and prints one JSON line:
    \\{"key","outcome":"accepted","id"} | {"key","outcome":"too_large"} |
    \\{"key","outcome":"refused","status","message"} | {"key","outcome":"failed","reason"} |
    \\{"outcome":"disabled"}.
    \\--automatic is the background report of a model failure: kind error, no
    \\description and no files, off when METACODES_ERROR_REPORTS=off.
    \\export writes the same report as a zip instead and prints {"key","path"}.
    \\
;

const Options = struct {
    kind: ?feedback.Kind = null,
    automatic: bool = false,
    description: []const u8 = "",
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    diagnostics: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    files: ?[]const u8 = null,
    key: ?feedback.IdempotencyKey = null,
};

const Line = struct {
    key: ?[]const u8 = null,
    outcome: ?[]const u8 = null,
    id: ?[]const u8 = null,
    status: ?u16 = null,
    message: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

const Draft = struct {
    kind: feedback.Kind,
    description: []const u8 = "",
    model: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    session_dir: ?[]const u8 = null,
    diagnostics: ?feedback.Diagnostics = null,
};

const Preview = struct {
    attached: bool,
    origin: ?[]const u8 = null,
    text: ?[]const u8 = null,
    reason: ?[]const u8 = null,
};

fn previewSession(arena: std.mem.Allocator, dir: ?[]const u8) ![]const feedback.Attachment {
    const no_files = Preview{ .attached = false };
    const path = dir orelse {
        try writeLine(arena, no_files);
        return &.{};
    };
    const bundle = feedback_bundle.collect(arena, path) catch |err| {
        try writeLine(arena, Preview{ .attached = false, .reason = @errorName(err) });
        return &.{};
    };
    if (bundle.files.len == 0) {
        try writeLine(arena, no_files);
        return &.{};
    }
    const attachments = try feedback_bundle.bundleAttachments(&bundle, arena);
    var text: std.Io.Writer.Allocating = .init(arena);
    try feedback_bundle.writePreview(&text.writer, &bundle);
    const endpoint = feedback.Endpoint.fromEnv() catch feedback.Endpoint{ .origin = feedback.default_origin };
    try writeLine(arena, Preview{ .attached = true, .origin = endpoint.origin, .text = text.written() });
    return attachments;
}

pub fn runDraft(arena: std.mem.Allocator, io: std.Io, state_root: []const u8) !u8 {
    var buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buf);
    const reader = &stdin.interface;
    var line: std.Io.Writer.Allocating = .init(arena);
    _ = try reader.streamDelimiterLimit(&line.writer, '\n', .limited(16 << 20));
    if (try reader.takeByte() != '\n') return error.InvalidDraft;
    const draft = try std.json.parseFromSliceLeaky(Draft, arena, line.written(), .{});
    const automatic = draft.kind == .@"error";
    if (automatic) {
        if (!feedback.errorReportsEnabled()) return 0;
        if (draft.description.len != 0 or draft.session_id != null or draft.session_dir != null or draft.diagnostics == null)
            return error.InvalidDraft;
    } else if (draft.diagnostics != null or draft.description.len == 0) return error.InvalidDraft;

    var attachments: []const feedback.Attachment = &.{};
    if (draft.session_id != null) {
        if (draft.kind != .bug) return error.InvalidDraft;
        attachments = try previewSession(arena, draft.session_dir);
        if (!try confirmed(reader, "send\n")) return 0;
    } else if (draft.session_dir != null) return error.InvalidDraft;

    const key = feedback.idempotencyKey();
    const report = try feedback.reportJson(arena, .{
        .kind = draft.kind,
        .description = draft.description,
        .client = feedback.client(draft.model, draft.provider),
        .diagnostics = draft.diagnostics,
        .session_id = if (attachments.len != 0) draft.session_id else null,
    });
    var outcome = submit(arena, state_root, automatic, key, report, attachments) catch feedback.Outcome{ .failed = "InvalidFeedbackUrl" };
    defer outcome.deinit(arena);
    if (automatic) return 0;
    if (emit(arena, outcomeLine(&key, outcome)) != 0) return 1;
    if (draft.kind != .bug or outcome == .accepted or !try confirmed(reader, "export\n")) return 0;
    if (state_root.len == 0) return emit(arena, .{ .reason = "MissingStateRoot" });
    const path = feedback_bundle.exportZip(arena, state_root, key, report, attachments) catch |err|
        return emit(arena, .{ .reason = @errorName(err) });
    return emit(arena, .{ .key = &key, .path = path });
}

fn confirmed(reader: *std.Io.Reader, expected: []const u8) !bool {
    const command = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
        error.EndOfStream => return false,
        else => return err,
    };
    return std.mem.eql(u8, command, expected);
}

pub const Action = enum { send, @"export" };

pub fn run(action: Action, args: anytype, gpa: std.mem.Allocator, io: std.Io, state_root: []const u8) u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options = parse(args) catch |err| {
        if (err == error.HelpRequested) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        std.debug.print("error: {s}\n{s}", .{ describe(err), usage });
        return 2;
    };
    if (action == .@"export" and options.key == null) {
        std.debug.print("error: export needs the --key the report was sent with\n{s}", .{usage});
        return 2;
    }
    if (options.automatic and !feedback.errorReportsEnabled()) return emit(arena, .{ .outcome = "disabled" });
    const key = options.key orelse feedback.idempotencyKey();
    const report_json = reportJson(arena, options) catch |err| {
        std.debug.print("error: {s}\n", .{describe(err)});
        return 2;
    };
    const attachments: []const feedback.Attachment = if (options.files) |dir| readFiles(arena, io, dir) catch |err| {
        std.debug.print("error: the session files in {s} cannot be read ({s})\n", .{ dir, @errorName(err) });
        return 1;
    } else &.{};
    return switch (action) {
        .send => send(arena, state_root, options, key, report_json, attachments),
        .@"export" => exportZip(arena, state_root, key, report_json, attachments),
    };
}

fn send(arena: std.mem.Allocator, state_root: []const u8, options: Options, key: feedback.IdempotencyKey, report_json: []const u8, attachments: []const feedback.Attachment) u8 {
    var outcome = submit(arena, state_root, options.automatic, key, report_json, attachments) catch {
        std.debug.print("error: {s} must be an https:// origin (http:// only to this machine)\n", .{feedback.origin_env});
        return 2;
    };
    defer outcome.deinit(arena);
    return emit(arena, outcomeLine(&key, outcome));
}

fn submit(arena: std.mem.Allocator, state_root: []const u8, automatic: bool, key: feedback.IdempotencyKey, report_json: []const u8, attachments: []const feedback.Attachment) !feedback.Outcome {
    var sender = try feedback.Sender.prepare(arena, state_root);
    defer sender.deinit(arena);
    return feedback.submit(arena, sender.endpoint, .{
        .report_json = report_json,
        .attachments = attachments,
        .idempotency_key = key,
        .bearer = sender.bearer,
        .timeout_ms = if (automatic) feedback.error_report_timeout_ms else feedback.submit_timeout_ms,
    });
}

fn outcomeLine(key: []const u8, outcome: feedback.Outcome) Line {
    return switch (outcome) {
        .accepted => |id| .{ .key = key, .outcome = "accepted", .id = id },
        .too_large => .{ .key = key, .outcome = "too_large" },
        .refused => |refusal| .{ .key = key, .outcome = "refused", .status = refusal.status, .message = refusal.message },
        .failed => |reason| .{ .key = key, .outcome = "failed", .reason = reason },
    };
}

fn exportZip(arena: std.mem.Allocator, state_root: []const u8, key: feedback.IdempotencyKey, report_json: []const u8, attachments: []const feedback.Attachment) u8 {
    if (state_root.len == 0) {
        std.debug.print("error: there is no state root to save the zip under (set HOME or --state-dir)\n", .{});
        return 1;
    }
    const path = feedback_bundle.exportZip(arena, state_root, key, report_json, attachments) catch |err| {
        std.debug.print("error: the zip could not be written ({s})\n", .{@errorName(err)});
        return 1;
    };
    return emit(arena, .{ .key = &key, .path = path });
}

fn emit(arena: std.mem.Allocator, line: Line) u8 {
    writeLine(arena, line) catch return 1;
    return 0;
}

fn writeLine(arena: std.mem.Allocator, line: anytype) !void {
    const json = try std.json.Stringify.valueAlloc(arena, line, .{ .emit_null_optional_fields = false });
    launch.dumpWrite(json);
    launch.dumpWrite("\n");
}

const ParseError = error{
    HelpRequested,
    UnknownArgument,
    MissingValue,
    UnknownKind,
    MissingKind,
    InvalidKey,
    FilesWithoutSession,
    SessionWithoutFiles,
    AutomaticCarriesContent,
};

fn parse(args: anytype) ParseError!Options {
    var options: Options = .{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return error.HelpRequested;
        if (std.mem.eql(u8, arg, "--automatic")) {
            options.automatic = true;
            continue;
        }
        const value = args.next() orelse return error.MissingValue;
        if (std.mem.eql(u8, arg, "--kind")) {
            options.kind = std.meta.stringToEnum(feedback.Kind, value) orelse return error.UnknownKind;
        } else if (std.mem.eql(u8, arg, "--description")) {
            options.description = value;
        } else if (std.mem.eql(u8, arg, "--model")) {
            options.model = value;
        } else if (std.mem.eql(u8, arg, "--provider")) {
            options.provider = value;
        } else if (std.mem.eql(u8, arg, "--diagnostics")) {
            options.diagnostics = value;
        } else if (std.mem.eql(u8, arg, "--session-id")) {
            options.session_id = value;
        } else if (std.mem.eql(u8, arg, "--files")) {
            options.files = value;
        } else if (std.mem.eql(u8, arg, "--key")) {
            options.key = parseKey(value) orelse return error.InvalidKey;
        } else {
            return error.UnknownArgument;
        }
    }
    if (options.automatic) {
        if (options.kind != null and options.kind.? != .@"error") return error.AutomaticCarriesContent;
        if (options.description.len > 0 or options.files != null or options.session_id != null) return error.AutomaticCarriesContent;
        options.kind = .@"error";
    }
    if (options.kind == null) return error.MissingKind;
    if (options.files != null and options.session_id == null) return error.FilesWithoutSession;
    if (options.session_id != null and options.files == null) return error.SessionWithoutFiles;
    return options;
}

fn parseKey(text: []const u8) ?feedback.IdempotencyKey {
    if (text.len != @sizeOf(feedback.IdempotencyKey)) return null;
    for (text) |byte| if (!(std.ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f'))) return null;
    return text[0..@sizeOf(feedback.IdempotencyKey)].*;
}

fn reportJson(arena: std.mem.Allocator, options: Options) ![]u8 {
    const diagnostics: ?feedback.Diagnostics = if (options.diagnostics) |json|
        std.json.parseFromSliceLeaky(feedback.Diagnostics, arena, json, .{ .ignore_unknown_fields = true }) catch return error.InvalidDiagnostics
    else
        null;
    return feedback.reportJson(arena, .{
        .kind = options.kind.?,
        .description = options.description,
        .client = feedback.client(options.model, options.provider),
        .diagnostics = diagnostics,
        .session_id = options.session_id,
    });
}

fn readFiles(arena: std.mem.Allocator, io: std.Io, dir: []const u8) ![]feedback.Attachment {
    var attachments: std.ArrayList(feedback.Attachment) = .empty;
    for (session_bundle.session_files) |name| {
        const path = try std.fs.path.join(arena, &.{ dir, name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(session_bundle.max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try attachments.append(arena, .{ .name = name, .bytes = bytes });
    }
    if (attachments.items.len == 0) return error.NoSessionFiles;
    return attachments.items;
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownArgument => "unknown argument",
        error.MissingValue => "an option is missing its value",
        error.UnknownKind => "--kind is suggestion, bug or error",
        error.MissingKind => "--kind is required",
        error.InvalidKey => "--key is 32 lowercase hex digits",
        error.FilesWithoutSession => "--files needs the --session-id they belong to",
        error.SessionWithoutFiles => "--session-id goes with the --files of that session",
        error.AutomaticCarriesContent => "--automatic sends kind error with no description, session or files",
        error.InvalidDiagnostics => "--diagnostics is not a JSON object of diagnostics",
        else => @errorName(err),
    };
}

const testing = std.testing;

const ArgList = struct {
    items: []const []const u8,
    index: usize = 0,

    fn next(self: *ArgList) ?[]const u8 {
        if (self.index >= self.items.len) return null;
        defer self.index += 1;
        return self.items[self.index];
    }
};

fn parseList(items: []const []const u8) ParseError!Options {
    var list: ArgList = .{ .items = items };
    return parse(&list);
}

test "an automatic report is kind error and never carries a description or session files" {
    const automatic = try parseList(&.{ "--automatic", "--diagnostics", "{\"stop_reason\":\"api_error\"}" });
    try testing.expectEqual(feedback.Kind.@"error", automatic.kind.?);
    try testing.expectError(error.AutomaticCarriesContent, parseList(&.{ "--automatic", "--description", "x" }));
    try testing.expectError(error.AutomaticCarriesContent, parseList(&.{ "--automatic", "--session-id", "s", "--files", "/d" }));
    try testing.expectError(error.AutomaticCarriesContent, parseList(&.{ "--automatic", "--kind", "bug" }));
}

test "session files and their session id go together" {
    try testing.expectError(error.FilesWithoutSession, parseList(&.{ "--kind", "bug", "--files", "/d" }));
    try testing.expectError(error.SessionWithoutFiles, parseList(&.{ "--kind", "bug", "--session-id", "s" }));
    const attached = try parseList(&.{ "--kind", "suggestion", "--description", "d", "--session-id", "s", "--files", "/d" });
    try testing.expectEqualStrings("/d", attached.files.?);
    try testing.expectError(error.MissingKind, parseList(&.{ "--description", "d" }));
    try testing.expectError(error.InvalidKey, parseList(&.{ "--kind", "bug", "--key", "ABC" }));
}

test "the report carries the diagnostics it was given and the session it attaches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json = try reportJson(arena, try parseList(&.{
        "--kind",        "error",
        "--diagnostics", "{\"stop_reason\":\"api_error\",\"category\":\"rate_limited\",\"http_status\":429,\"message\":\"dropped\"}",
        "--session-id",  "019abc",
        "--files",       "/d",
        "--model",       "glm",
    }));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    try testing.expectEqualStrings("error", parsed.object.get("kind").?.string);
    try testing.expectEqualStrings("019abc", parsed.object.get("session_id").?.string);
    try testing.expectEqualStrings("glm", parsed.object.get("client").?.object.get("model").?.string);
    const diagnostics = parsed.object.get("diagnostics").?.object;
    try testing.expectEqual(@as(i64, 429), diagnostics.get("http_status").?.integer);
    try testing.expect(diagnostics.get("message") == null);
    try testing.expectError(error.InvalidDiagnostics, reportJson(arena, try parseList(&.{ "--kind", "error", "--diagnostics", "[1]" })));
}

test "only the session files in the directory are attached, in their fixed order" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "spans.jsonl", .data = "{}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "transcript.jsonl", .data = "{\"role\":\"user\"}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "other.txt", .data = "no" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const files = try readFiles(arena_state.allocator(), testing.io, root);
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("transcript.jsonl", files[0].name);
    try testing.expectEqualStrings("spans.jsonl", files[1].name);
    try tmp.dir.createDirPath(testing.io, "empty");
    const empty = try std.fs.path.join(arena_state.allocator(), &.{ root, "empty" });
    try testing.expectError(error.NoSessionFiles, readFiles(arena_state.allocator(), testing.io, empty));
}
