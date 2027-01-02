const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const wire = @import("metask_agentcore_types");
const auth = @import("auth.zig");
const provider = @import("provider.zig");
const host_path = @import("host_path.zig");
const platform = @import("platform");
const core_auth = @import("metacodes-ai").core.auth;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const mcp_config = @import("metacodes-coding").mcp.config;
const config_edit = @import("metacodes-coding").mcp.config_edit;
const mcp_oauth = @import("metacodes-coding").mcp.oauth;

pub const RefusalKind = enum {
    lock_busy,
    config_invalid,
    write_failed,
    invalid_name,
    missing_entry,
    invalid_entry,
    configured_elsewhere,
    server_exists,
    legacy_entry,
    server_not_found,
    unknown_server,
    stdio_server,
    remove_failed,
    sends_authorization,
};

comptime {
    const Kind = @import("metask_agentcore_protocol").McpRefusalKind;
    for (std.meta.fields(RefusalKind)) |field| {
        if (!@hasField(Kind, field.name)) @compileError("kernel refusal missing from SDK: " ++ field.name);
    }
    for (std.meta.fields(Kind)) |field| {
        if (!@hasField(RefusalKind, field.name)) @compileError("SDK refusal missing from kernel: " ++ field.name);
    }
}

const allocator = std.heap.c_allocator;
const Failure = auth.Failure;
const Error = auth.Error;
const Writer = auth.Writer;

pub const TRANSCRIPT_CAPACITY: usize = 2048;

const WorkspaceRequest = struct {
    workspace_root: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

const Action = enum { add, remove };

const EditRequest = struct {
    action: Action,
    name: []const u8,
    entry: ?std.json.Value = null,
    replace: bool = false,
    workspace_root: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

const ServerRequest = struct {
    name: []const u8,
    workspace_root: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
};

const LoginRequest = struct {
    name: []const u8,
    workspace_root: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    open_browser: bool = true,
};

fn resolveServers(arena: std.mem.Allocator, root: []const u8, workspace_root: ?[]const u8, cwd: ?[]const u8) !mcp_config.Resolved {
    const workspace = workspace_root orelse "";
    return mcp_config.load(arena, .{
        .state_root = root,
        .home = platform.paths.homeDir() orelse "",
        .cwd = cwd orelse workspace,
        .workspace_root = workspace,
        .codex_home = platform.paths.codexHomeEnv() orelse "",
        .env = try mcp_config.Environment.fromProcess(arena),
    });
}

fn resolved(arena: std.mem.Allocator, root: []const u8, workspace_root: ?[]const u8, cwd: ?[]const u8, failure: *Failure) Error!mcp_config.Resolved {
    const plain_workspace_root = try host_path.optionalFromJson(arena, failure, "workspace_root", workspace_root);
    const plain_cwd = try host_path.optionalFromJson(arena, failure, "cwd", cwd);
    return resolveServers(arena, root, plain_workspace_root, plain_cwd) catch auth.outOfMemory(failure);
}

fn configPath(arena: std.mem.Allocator, root: []const u8, failure: *Failure) Error![]const u8 {
    return std.fs.path.join(arena, &.{ root, "config.json" }) catch auth.outOfMemory(failure);
}

fn findServer(servers: mcp_config.Resolved, name: []const u8) ?mcp_config.Server {
    for (servers.servers) |server| if (std.mem.eql(u8, server.name, name)) return server;
    return null;
}

fn loginPath(arena: std.mem.Allocator, root: []const u8, server: mcp_config.Server) ?[]const u8 {
    const http = switch (server.transport) {
        .http => |http| http,
        .stdio => return null,
    };
    const path = mcp_oauth.storePath(allocator, root, server.name, http.url) catch return null;
    defer allocator.free(path);
    return arena.dupe(u8, path) catch null;
}

fn exists(arena: std.mem.Allocator, path: ?[]const u8) bool {
    const value = path orelse return false;
    return platform.fs.exists(arena.dupeZ(u8, value) catch return false);
}

fn sendsAuthorization(headers: []const mcp_config.KeyValue) bool {
    for (headers) |header| if (std.ascii.eqlIgnoreCase(header.name, "authorization")) return true;
    return false;
}

pub fn listConfiguration(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(WorkspaceRequest, arena, request_json, failure);
    const root = try auth.resolvedRoot(failure);
    const servers = try resolved(arena, root, request.workspace_root, request.cwd, failure);
    var out = Writer.init();
    defer out.deinit();
    writeConfiguration(&out, arena, root, try configPath(arena, root, failure), servers) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeConfiguration(out: *Writer, arena: std.mem.Allocator, root: []const u8, path: []const u8, servers: mcp_config.Resolved) !void {
    const environment = try mcp_config.Environment.fromProcess(arena);
    try out.raw("{\"config_path\":");
    try out.string(path);
    try out.raw(",\"servers\":[");
    for (servers.servers, 0..) |server, index| {
        if (index > 0) try out.raw(",");
        try writeServer(out, arena, root, server, environment);
    }
    try out.raw("],\"disabled\":[");
    for (servers.disabled, 0..) |name, index| {
        if (index > 0) try out.raw(",");
        try out.string(name);
    }
    try out.raw("],\"pending\":[");
    for (servers.pending, 0..) |pending, index| {
        if (index > 0) try out.raw(",");
        try out.raw("{\"name\":");
        try out.string(pending.name);
        try out.raw(",\"origin_path\":");
        try out.string(pending.origin_path);
        try out.raw(",\"reason\":");
        try out.string(@tagName(pending.reason));
        try out.raw("}");
    }
    try out.raw("],\"problems\":[");
    for (servers.problems, 0..) |problem, index| {
        if (index > 0) try out.raw(",");
        try writeProblem(out, problem);
    }
    try out.raw("]}");
}

fn writeProblem(out: *Writer, problem: mcp_config.Problem) !void {
    try out.raw("{\"origin\":");
    try out.string(@tagName(problem.origin));
    try out.raw(",\"origin_path\":");
    try out.string(problem.origin_path);
    try out.raw(",\"server\":");
    try out.optionalString(if (problem.server.len == 0) null else problem.server);
    try out.raw(",\"message\":");
    try out.string(problem.message);
    try out.raw("}");
}

fn writeStrings(out: *Writer, values: []const []const u8) !void {
    try out.raw("[");
    for (values, 0..) |value, index| {
        if (index > 0) try out.raw(",");
        try out.string(value);
    }
    try out.raw("]");
}

fn writeServer(out: *Writer, arena: std.mem.Allocator, root: []const u8, server: mcp_config.Server, environment: mcp_config.Environment) !void {
    try out.raw("{\"name\":");
    try out.string(server.name);
    try out.raw(",\"origin\":");
    try out.string(@tagName(server.origin));
    try out.raw(",\"origin_label\":");
    try out.string(server.origin.label());
    try out.raw(",\"origin_path\":");
    try out.string(server.origin_path);
    try out.raw(",\"startup_timeout_ms\":");
    try out.number(server.startup_timeout_ms);
    try out.raw(",\"tool_timeout_ms\":");
    try out.optionalNumber(server.tool_timeout_ms);
    try out.raw(",\"enabled_tools\":");
    if (server.enabled_tools) |tools| try writeStrings(out, tools) else try out.raw("null");
    try out.raw(",\"disabled_tools\":");
    try writeStrings(out, server.disabled_tools);
    switch (server.transport) {
        .stdio => |stdio| {
            try out.raw(",\"transport\":\"stdio\",\"url\":null,\"command\":");
            try out.string(stdio.command);
            try out.raw(",\"args\":");
            try writeStrings(out, stdio.args);
            try out.raw(",\"auth\":\"none\",\"login_path\":null,\"credentials\":\"none\",\"login\":null");
        },
        .http => |http| {
            try out.raw(",\"transport\":");
            try out.string(switch (http.wire) {
                .streamable => "http",
                .legacy_sse => "sse",
            });
            try out.raw(",\"url\":");
            try out.string(http.url);
            try out.raw(",\"command\":null,\"args\":[],\"auth\":");
            const login_at = loginPath(arena, root, server);
            const kind: []const u8 = if (http.bearer_token_env_var != null)
                "bearer_env"
            else if (sendsAuthorization(http.headers) or sendsAuthorization(http.env_headers))
                "header"
            else if (exists(arena, login_at))
                "oauth"
            else
                "none";
            try out.string(kind);
            try out.raw(",\"login_path\":");
            try out.optionalString(if (exists(arena, login_at)) login_at else null);
            try out.raw(",\"credentials\":");
            try out.string(credentialsOf(http, environment));
            try out.raw(",\"login\":");
            try writeStoredLogin(out, login_at, http.url);
        },
    }
    try out.raw("}");
}

fn credentialsOf(http: mcp_config.Http, environment: mcp_config.Environment) []const u8 {
    if (http.bearer_token_env_var) |variable| {
        const token = environment.get(variable) orelse return "unusable";
        return if (token.len == 0) "unusable" else "configured";
    }
    if (sendsAuthorization(http.headers)) return "configured";
    for (http.env_headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
        const value = environment.get(header.value) orelse continue;
        if (value.len > 0) return "configured";
    }
    return "none";
}

fn writeStoredLogin(out: *Writer, path: ?[]const u8, url: []const u8) !void {
    const at = path orelse return out.raw("null");
    var record = (mcp_oauth.loadRecord(allocator, at, url) catch null) orelse return out.raw("null");
    defer record.deinit(allocator);
    try out.raw("{\"issuer\":");
    try out.string(record.issuer);
    try out.raw(",\"expires_at\":");
    try out.optionalNumber(record.expires_at);
    try out.raw(",\"refreshable\":");
    try out.boolean(record.refresh_token != null);
    try out.raw("}");
}

const Reading = struct {
    server: ?mcp_config.Server = null,
    disabled: bool = false,
    problems: []const []const u8 = &.{},
};

fn readEntry(arena: std.mem.Allocator, path: []const u8, name: []const u8, entry_json: []const u8) !Reading {
    var document: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &document.writer };
    try js.beginObject();
    try js.objectField(config_edit.SERVERS_KEY);
    try js.beginObject();
    try js.objectField(name);
    try js.print("{s}", .{entry_json});
    try js.endObject();
    try js.endObject();
    const outcome = try mcp_config.resolve(arena, .{
        .metacodes_config = .{ .path = path, .bytes = document.written() },
    }, .{ .cwd = "", .workspace_root = "", .env = try mcp_config.Environment.fromProcess(arena) });
    var reading: Reading = .{};
    for (outcome.servers) |server| {
        if (std.mem.eql(u8, server.name, name)) reading.server = server;
    }
    for (outcome.disabled) |disabled| {
        if (std.mem.eql(u8, disabled, name)) reading.disabled = true;
    }
    var problems: std.ArrayList([]const u8) = .empty;
    for (outcome.problems) |problem| {
        if (problem.server.len == 0 or std.mem.eql(u8, problem.server, name)) try problems.append(arena, problem.message);
    }
    reading.problems = problems.items;
    return reading;
}

const Elsewhere = struct { path: []const u8, label: []const u8 };

fn configuredElsewhere(servers: mcp_config.Resolved, name: []const u8) ?Elsewhere {
    for (servers.servers) |server| {
        if (!std.mem.eql(u8, server.name, name)) continue;
        return switch (server.origin) {
            .metacodes, .metacodes_legacy => null,
            else => .{ .path = server.origin_path, .label = server.origin.label() },
        };
    }
    for (servers.pending) |pending| {
        if (std.mem.eql(u8, pending.name, name)) return .{ .path = pending.origin_path, .label = "Claude Code project, awaiting approval" };
    }
    return null;
}

fn editFailure(failure: *Failure, err: config_edit.EditError, path: []const u8) Error {
    return switch (err) {
        error.OutOfMemory => auth.outOfMemory(failure),
        error.LockBusy => reject(failure, wire.STATUS_BUSY, "another writer holds config.json", .lock_busy, &.{.{ .key = "path", .value = path }}),
        error.InvalidJson, error.NotAnObject => reject(failure, wire.STATUS_INVALID_STATE, "config.json or its mcpServers is not a JSON object", .config_invalid, &.{ .{ .key = "path", .value = path }, .{ .key = "cause", .value = @errorName(err) } }),
        else => reject(failure, wire.STATUS_CORE_ERROR, "config.json was not written", .write_failed, &.{ .{ .key = "path", .value = path }, .{ .key = "cause", .value = @errorName(err) } }),
    };
}

pub fn editConfiguration(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(EditRequest, arena, request_json, failure);
    if (!mcp_config.validServerName(request.name)) return invalid(failure, .invalid_name, &.{.{ .key = "name", .value = request.name }});
    const root = try auth.resolvedRoot(failure);
    const path = try configPath(arena, root, failure);
    const before = try resolved(arena, root, request.workspace_root, request.cwd, failure);
    var out = Writer.init();
    defer out.deinit();
    switch (request.action) {
        .add => {
            const entry = request.entry orelse return invalid(failure, .missing_entry, &.{});
            if (entry != .object) return invalid(failure, .missing_entry, &.{});
            const entry_json = json_depth.writeAlloc(arena, entry, .{}) catch |err| switch (err) {
                error.JsonNestingTooDeep => return invalid(failure, .invalid_entry, &.{ .{ .key = "name", .value = request.name }, .{ .key = "problem", .value = "entry JSON is nested too deeply" } }),
                error.OutOfMemory => return auth.outOfMemory(failure),
            };
            const reading = readEntry(arena, path, request.name, entry_json) catch return auth.outOfMemory(failure);
            if (reading.server == null and !reading.disabled) {
                const problem: ?[]const u8 = if (reading.problems.len > 0) (std.mem.join(arena, "; ", reading.problems) catch return auth.outOfMemory(failure)) else null;
                return invalid(failure, .invalid_entry, &.{ .{ .key = "name", .value = request.name }, .{ .key = "problem", .value = problem } });
            }
            const elsewhere = configuredElsewhere(before, request.name);
            if (elsewhere) |other| if (!request.replace)
                return invalid(failure, .configured_elsewhere, &.{ .{ .key = "name", .value = request.name }, .{ .key = "path", .value = other.path }, .{ .key = "label", .value = other.label } });
            const outcome = config_edit.change(allocator, path, request.name, .{ .put = .{ .entry_json = entry_json, .replace = request.replace } }) catch |err| return editFailure(failure, err, path);
            if (!outcome.written)
                return invalid(failure, .server_exists, &.{ .{ .key = "name", .value = request.name }, .{ .key = "path", .value = path }, .{ .key = "legacy", .value = if (outcome.before.servers) null else "mcp_servers" } });
            writeAdded(&out, request.name, path, reading, outcome, elsewhere) catch return auth.outOfMemory(failure);
        },
        .remove => {
            const removed_url: ?[]const u8 = for (before.servers) |server| {
                if (!std.mem.eql(u8, server.name, request.name) or server.origin != .metacodes) continue;
                break switch (server.transport) {
                    .http => |http| http.url,
                    .stdio => null,
                };
            } else null;
            const outcome = config_edit.change(allocator, path, request.name, .remove) catch |err| return editFailure(failure, err, path);
            if (!outcome.written) {
                if (outcome.before.legacy) return invalid(failure, .legacy_entry, &.{ .{ .key = "name", .value = request.name }, .{ .key = "path", .value = path } });
                if (configuredElsewhere(before, request.name)) |other|
                    return invalid(failure, .configured_elsewhere, &.{ .{ .key = "name", .value = request.name }, .{ .key = "path", .value = other.path }, .{ .key = "label", .value = other.label } });
                return invalid(failure, .server_not_found, &.{ .{ .key = "name", .value = request.name }, .{ .key = "path", .value = path } });
            }
            const after = try resolved(arena, root, request.workspace_root, request.cwd, failure);
            const still = findServer(after, request.name);
            var login_removed = false;
            if (removed_url) |url| {
                const kept = if (still) |server| switch (server.transport) {
                    .http => |http| std.mem.eql(u8, http.url, url),
                    .stdio => false,
                } else false;
                if (!kept) {
                    const login_at = mcp_oauth.storePath(allocator, root, request.name, url) catch return auth.outOfMemory(failure);
                    defer allocator.free(login_at);
                    login_removed = mcp_oauth.removeRecord(allocator, login_at) catch false;
                }
            }
            writeRemoved(&out, request.name, path, still, login_removed) catch return auth.outOfMemory(failure);
        },
    }
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeAdded(out: *Writer, name: []const u8, path: []const u8, reading: Reading, outcome: config_edit.Outcome, elsewhere: ?Elsewhere) !void {
    try out.raw("{\"action\":\"add\",\"name\":");
    try out.string(name);
    try out.raw(",\"config_path\":");
    try out.string(path);
    try out.raw(",\"replaced\":");
    try out.boolean(outcome.before.servers);
    try out.raw(",\"disabled\":");
    try out.boolean(reading.server == null);
    try out.raw(",\"transport\":");
    try out.optionalString(if (reading.server) |server| switch (server.transport) {
        .stdio => "stdio",
        .http => |http| switch (http.wire) {
            .streamable => "http",
            .legacy_sse => "sse",
        },
    } else null);
    try out.raw(",\"shadows_legacy\":");
    try out.boolean(outcome.before.legacy);
    try out.raw(",\"shadows\":");
    if (elsewhere) |other| {
        try out.raw("{\"path\":");
        try out.string(other.path);
        try out.raw(",\"label\":");
        try out.string(other.label);
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"problems\":");
    try writeStrings(out, reading.problems);
    try out.raw("}");
}

fn writeRemoved(out: *Writer, name: []const u8, path: []const u8, still: ?mcp_config.Server, login_removed: bool) !void {
    try out.raw("{\"action\":\"remove\",\"name\":");
    try out.string(name);
    try out.raw(",\"config_path\":");
    try out.string(path);
    try out.raw(",\"still_configured\":");
    if (still) |server| {
        try out.raw("{\"path\":");
        try out.string(server.origin_path);
        try out.raw(",\"label\":");
        try out.string(server.origin.label());
        try out.raw("}");
    } else try out.raw("null");
    try out.raw(",\"login_removed\":");
    try out.boolean(login_removed);
    try out.raw("}");
}

pub fn logout(request_json: []const u8, failure: *Failure) Error![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(ServerRequest, arena, request_json, failure);
    const root = try auth.resolvedRoot(failure);
    const servers = try resolved(arena, root, request.workspace_root, request.cwd, failure);
    const server = findServer(servers, request.name) orelse
        return invalid(failure, .unknown_server, &.{.{ .key = "name", .value = request.name }});
    const path = loginPath(arena, root, server) orelse
        return invalid(failure, .stdio_server, &.{.{ .key = "name", .value = request.name }});
    const removed = mcp_oauth.removeRecord(allocator, path) catch |err|
        return reject(failure, wire.STATUS_CORE_ERROR, "the stored login could not be removed", .remove_failed, &.{ .{ .key = "path", .value = path }, .{ .key = "cause", .value = @errorName(err) } });
    var out = Writer.init();
    defer out.deinit();
    writeLogout(&out, request.name, path, removed) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writeLogout(out: *Writer, name: []const u8, path: []const u8, removed: bool) !void {
    try out.raw("{\"name\":");
    try out.string(name);
    try out.raw(",\"login_path\":");
    try out.string(path);
    try out.raw(",\"removed\":");
    try out.boolean(removed);
    try out.raw("}");
}

const State = enum(u8) { running, succeeded, failed, cancelled };

pub const McpLogin = struct {
    owned: std.heap.ArenaAllocator,
    root: []const u8,
    server: mcp_oauth.Server,
    open_browser: bool,
    timeout_ms: ?u64,
    abort_signal: AbortSignal = AbortSignal.init(),
    paste_box: core_auth.PasteBox = .{},
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(@intFromEnum(State.running)),
    thread: ?std.Thread = null,
    transcript_mutex: platform.sync.Mutex = .{},
    transcript: [TRANSCRIPT_CAPACITY]u8 = undefined,
    transcript_len: usize = 0,
    failure_name: []const u8 = "",
    failure_text: []const u8 = "",
    result: ?mcp_oauth.LoginResult = null,

    fn currentState(self: *const McpLogin) State {
        return @enumFromInt(self.state.load(.acquire));
    }

    fn notify(self: *McpLogin) mcp_oauth.Notify {
        return .{ .ctx = self, .write = appendTranscript };
    }

    fn appendTranscript(ctx: *anyopaque, text: []const u8) void {
        const self: *McpLogin = @ptrCast(@alignCast(ctx));
        _ = self.transcript_mutex.lock();
        defer _ = self.transcript_mutex.unlock();
        const len = @min(self.transcript.len - self.transcript_len, text.len);
        @memcpy(self.transcript[self.transcript_len..][0..len], text[0..len]);
        self.transcript_len += len;
    }

    fn pasteSource(self: *McpLogin) core_auth.PasteSource {
        return .{ .ctx = self, .take = takePaste, .refused = refusedPaste, .prompt = core_auth.PASTE_PROMPT };
    }

    fn takePaste(ctx: *anyopaque, out: []u8) ?[]const u8 {
        const self: *McpLogin = @ptrCast(@alignCast(ctx));
        const box = self.paste_box.source();
        return box.take(box.ctx, out);
    }

    fn refusedPaste(ctx: *anyopaque, why: core_auth.PasteRefusal) void {
        const self: *McpLogin = @ptrCast(@alignCast(ctx));
        const box = self.paste_box.source();
        box.refused(box.ctx, why);
        self.notify().say(core_auth.pasteRefusalText(why));
        self.notify().say("\n");
    }

    fn timedOutText(self: *McpLogin) []const u8 {
        const ms = self.timeout_ms orelse return mcp_oauth.describe(error.CallbackTimedOut);
        var buffer: [48]u8 = undefined;
        return std.fmt.allocPrint(self.owned.allocator(), "no answer from the browser in {s}; nothing was stored", .{waitText(&buffer, ms)}) catch mcp_oauth.describe(error.CallbackTimedOut);
    }

    fn run(self: *McpLogin) void {
        const outcome = mcp_oauth.login(allocator, auth.processIo(), self.root, self.server, .{
            .open_browser = self.open_browser,
            .notify = self.notify(),
            .abort = &self.abort_signal,
            .timeout_ms = self.timeout_ms,
            .paste = self.pasteSource(),
        });
        if (outcome) |result| {
            self.result = result;
            self.state.store(@intFromEnum(State.succeeded), .release);
        } else |err| {
            if (err == error.Aborted or self.abort_signal.isAborted()) {
                self.state.store(@intFromEnum(State.cancelled), .release);
                return;
            }
            self.failure_name = @errorName(err);
            self.failure_text = if (err == error.CallbackTimedOut) self.timedOutText() else mcp_oauth.describe(err);
            self.state.store(@intFromEnum(State.failed), .release);
        }
    }
};

fn waitText(buffer: []u8, ms: u64) []const u8 {
    const minute = std.time.ms_per_min;
    if (ms >= minute and ms % minute == 0) {
        const minutes = ms / minute;
        return std.fmt.bufPrint(buffer, "{d} minute{s}", .{ minutes, if (minutes == 1) "" else "s" }) catch "time";
    }
    if (ms % std.time.ms_per_s == 0) {
        const seconds = ms / std.time.ms_per_s;
        return std.fmt.bufPrint(buffer, "{d} second{s}", .{ seconds, if (seconds == 1) "" else "s" }) catch "time";
    }
    return std.fmt.bufPrint(buffer, "{d} ms", .{ms}) catch "time";
}

fn owned(login: *McpLogin, text: []const u8, failure: *Failure) Error![]const u8 {
    return login.owned.allocator().dupe(u8, text) catch auth.outOfMemory(failure);
}

pub fn beginLogin(request_json: []const u8, failure: *Failure) Error!*McpLogin {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try provider.parse(LoginRequest, arena, request_json, failure);
    const root = try auth.resolvedRoot(failure);
    const servers = try resolved(arena, root, request.workspace_root, request.cwd, failure);
    const server = findServer(servers, request.name) orelse
        return invalid(failure, .unknown_server, &.{.{ .key = "name", .value = request.name }});
    const http = switch (server.transport) {
        .http => |http| http,
        .stdio => return invalid(failure, .stdio_server, &.{.{ .key = "name", .value = request.name }}),
    };
    const environment = mcp_config.Environment.fromProcess(arena) catch return auth.outOfMemory(failure);
    if (!std.mem.eql(u8, credentialsOf(http, environment), "none"))
        return invalid(failure, .sends_authorization, &.{.{ .key = "name", .value = request.name }});

    const login = allocator.create(McpLogin) catch return auth.outOfMemory(failure);
    login.* = .{
        .owned = std.heap.ArenaAllocator.init(allocator),
        .root = "",
        .server = undefined,
        .open_browser = request.open_browser,
        .timeout_ms = core_auth.loginCallbackTimeoutMs(),
    };
    errdefer {
        login.owned.deinit();
        allocator.destroy(login);
    }
    const keep = login.owned.allocator();
    var headers: std.ArrayList(std.http.Header) = .empty;
    for (http.headers) |header| headers.append(keep, .{ .name = try owned(login, header.name, failure), .value = try owned(login, header.value, failure) }) catch return auth.outOfMemory(failure);
    for (http.env_headers) |header| {
        const value = environment.get(header.value) orelse continue;
        if (value.len == 0) continue;
        headers.append(keep, .{ .name = try owned(login, header.name, failure), .value = try owned(login, value, failure) }) catch return auth.outOfMemory(failure);
    }
    login.root = try owned(login, root, failure);
    login.server = .{
        .name = try owned(login, server.name, failure),
        .target = .{ .url = try owned(login, http.url, failure), .wire = http.wire, .headers = headers.items },
        .settings = .{
            .client_id = if (http.oauth.client_id) |value| try owned(login, value, failure) else null,
            .callback_port = http.oauth.callback_port,
            .scopes = if (http.oauth.scopes) |value| try owned(login, value, failure) else null,
            .auth_server_metadata_url = if (http.oauth.auth_server_metadata_url) |value| try owned(login, value, failure) else null,
        },
    };
    login.thread = platform.thread.spawn(.full, McpLogin.run, .{login}) catch
        return auth.refuse(failure, wire.STATUS_INTERNAL_ERROR, "the login thread could not start");
    return login;
}

pub fn pollLogin(login: *McpLogin, failure: *Failure) Error![]u8 {
    var out = Writer.init();
    defer out.deinit();
    writePoll(&out, login) catch return auth.outOfMemory(failure);
    return out.finish() catch auth.outOfMemory(failure);
}

fn writePoll(out: *Writer, login: *McpLogin) !void {
    const state = login.currentState();
    try out.raw("{\"name\":");
    try out.string(login.server.name);
    try out.raw(",\"state\":");
    try out.string(@tagName(state));
    var transcript: [TRANSCRIPT_CAPACITY]u8 = undefined;
    const len = blk: {
        _ = login.transcript_mutex.lock();
        defer _ = login.transcript_mutex.unlock();
        @memcpy(transcript[0..login.transcript_len], login.transcript[0..login.transcript_len]);
        break :blk login.transcript_len;
    };
    try out.raw(",\"transcript\":");
    try out.string(transcript[0..len]);
    try out.raw(",\"accepts_pasted_address\":");
    try out.boolean(state == .running);
    try out.raw(",\"paste_refusal\":");
    try out.optionalString(if (login.paste_box.refusal()) |why| @tagName(why) else null);
    try out.raw(",\"failure\":");
    try out.optionalString(if (state == .failed) login.failure_name else null);
    try out.raw(",\"failure_text\":");
    try out.optionalString(if (state == .failed) login.failure_text else null);
    try out.raw(",\"result\":");
    if (state == .succeeded) if (login.result) |result| {
        try out.raw("{\"login_path\":");
        try out.string(result.path);
        try out.raw(",\"issuer\":");
        try out.string(result.issuer);
        try out.raw(",\"scope\":");
        try out.optionalString(result.scope);
        try out.raw(",\"expires_at\":");
        try out.optionalNumber(result.expires_at);
        try out.raw(",\"verification\":");
        try out.string(@tagName(result.verification));
        try out.raw(",\"status\":");
        try out.optionalNumber(switch (result.verification) {
            .unexpected_status => |status| @as(?u16, status),
            else => null,
        });
        try out.raw("}");
    } else try out.raw("null") else try out.raw("null");
    try out.raw("}");
}

pub fn submitLoginInput(login: *McpLogin, input: []const u8, failure: *Failure) Error!void {
    if (login.currentState() != .running) return auth.refuse(failure, wire.STATUS_INVALID_STATE, "the login takes no pasted address now");
    login.paste_box.submit(input);
}

pub fn cancelLogin(login: *McpLogin) void {
    login.abort_signal.abort(.user_interrupt);
}

pub fn releaseLogin(login: *McpLogin) void {
    login.abort_signal.abort(.user_interrupt);
    if (login.thread) |thread| thread.join();
    if (login.result) |*result| result.deinit(allocator);
    login.owned.deinit();
    allocator.destroy(login);
}

fn reject(failure: *Failure, code: u32, message: []const u8, kind: RefusalKind, fields: []const provider.Field) Error {
    return provider.reject(failure, code, message, @tagName(kind), fields);
}

fn invalid(failure: *Failure, kind: RefusalKind, fields: []const provider.Field) Error {
    return reject(failure, wire.STATUS_INVALID_ARGUMENT, @tagName(kind), kind, fields);
}

test "editConfiguration refuses a request with a 300-level entry" {
    const a = std.testing.allocator;
    const req = try json_depth.nested(a, "{\"action\":\"add\",\"name\":\"srv\",\"entry\":{\"command\":\"echo\",\"x\":", 300, "}}");
    defer a.free(req);
    var failure: Failure = .{ .status = 0, .message = "" };
    try std.testing.expectError(error.Refused, editConfiguration(req, &failure));
    defer if (failure.result) |bytes| allocator.free(bytes);
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, failure.status);
}
