const std = @import("std");
const sdk = @import("agentcore-sdk");
const secure = @import("metacodes-base").util.secure;
const wire = sdk.types;
const log = @import("metacodes-base").util.log;
const state_root = @import("metacodes-base").util.state_root;
const sync = @import("platform").sync;
const pfs = @import("platform").fs;
const ppaths = @import("platform").paths;
const checkpoint = @import("session_checkpoint.zig");

var deferred_mutex: sync.Mutex = .{};
var deferred_close: ?*Session = null;
var retrying_close: ?*Session = null;
var retrying: bool = false;

pub fn hasDeferredSessionId(runtime: *wire.RuntimeHandle, id: []const u8) bool {
    _ = deferred_mutex.lock();
    defer _ = deferred_mutex.unlock();
    for ([_]?*Session{ deferred_close, retrying_close }) |first| {
        var pending = first;
        while (pending) |session| : (pending = session.next_deferred) {
            if (session.runtime == runtime and std.mem.eql(u8, session.session_id, id)) return true;
        }
    }
    return false;
}

pub fn retryDeferredCloses() bool {
    _ = deferred_mutex.lock();
    if (retrying) {
        _ = deferred_mutex.unlock();
        return false;
    }
    retrying = true;
    var pending = deferred_close;
    retrying_close = pending;
    deferred_close = null;
    _ = deferred_mutex.unlock();
    defer {
        _ = deferred_mutex.lock();
        retrying = false;
        _ = deferred_mutex.unlock();
    }
    var complete = true;
    while (pending) |session| {
        pending = session.next_deferred;
        const closed = closed: {
            session.prepareClose() catch |err| {
                log.err("session", "deferred Session close refused: {s}: {s}", .{ @errorName(err), session.lastRefusal() });
                break :closed false;
            };
            break :closed true;
        };
        _ = deferred_mutex.lock();
        retrying_close = pending;
        if (closed) {
            session.next_deferred = null;
            session.deferred = false;
        } else {
            complete = false;
            session.next_deferred = deferred_close;
            deferred_close = session;
        }
        _ = deferred_mutex.unlock();
        if (closed) session.release();
    }
    return complete;
}

pub const Config = struct {
    provider_kind_code: u32,
    permission_mode_code: u32,
    shell_policy_code: u32 = wire.SHELL_UNRESTRICTED,
    api_key: []const u8,
    base_url: []const u8 = "",
    workspace_root: []const u8,
    workspace_home: []const u8,
    model: []const u8,
    allowed_tools: []const []const u8 = &.{},
    saved_session_id: []const u8 = "",
    new_session_id: []const u8 = "",
    run_policy_json: []const u8 = "{}",
    reload_hooks: bool = true,
    protocol_kind_code: u32 = wire.PROTOCOL_DEFAULT,
    run_control_flags: u32 = 0,
    run_journal_mode_code: u32 = wire.RUN_JOURNAL_EPHEMERAL,
    team: ?*const wire.TeamConfigV1 = null,
    reasoning_effort: ?[]const u8 = null,
    additional_directories: []const []const u8 = &.{},
    callback_flags: u64 = 0,
    persist_transcript: bool = true,
    auto_title_code: u32 = wire.AUTO_TITLE_DEFAULT,
    permission_rules: ?*const wire.PermissionRuleSetV1 = null,
    auth_scheme: AuthScheme = .{},
    dialect: ?Dialect = null,
    skill_catalog: ?*wire.SkillCatalogHandle = null,
    skill_policy: ?*const wire.SkillPolicyV1 = null,
    skill_policy_version: u64 = 0,
};

pub const Dialect = struct {
    route: ?[]const u8 = null,
    model: ?[]const u8 = null,
    request_profile: ?[]const u8 = null,
};

pub const AuthScheme = struct {
    buffer: [256]u8 = undefined,
    len: usize = 0,
    present: bool = false,

    pub fn of(written: ?[]const u8) error{AuthSchemeTooLong}!AuthScheme {
        const value = written orelse return .{};
        var result: AuthScheme = .{ .present = true, .len = value.len };
        if (value.len > result.buffer.len) return error.AuthSchemeTooLong;
        @memcpy(result.buffer[0..value.len], value);
        return result;
    }

    pub fn text(self: *const AuthScheme) ?[]const u8 {
        return if (self.present) self.buffer[0..self.len] else null;
    }
};

pub const Route = struct {
    provider_kind_code: u32,
    protocol_kind_code: u32 = wire.PROTOCOL_DEFAULT,
    base_url: []const u8 = "",
    api_key: []const u8,
    model: []const u8,
    auth_scheme: AuthScheme = .{},
    dialect: ?Dialect = null,
};

pub const UiResult = union(enum) {
    answered: []u8,
    cancelled,
    unavailable,
    unrenderable,

    pub fn writeResponse(self: UiResult, out: *wire.OwnedBytesV1) u32 {
        out.* = .{ .ptr = null, .len = 0 };
        return switch (self) {
            .answered => |bytes| blk: {
                out.* = .{ .ptr = bytes.ptr, .len = bytes.len };
                break :blk wire.UI_ANSWERED;
            },
            .cancelled => wire.UI_CANCELLED,
            .unavailable => wire.UI_UNAVAILABLE,
            .unrenderable => wire.UI_UNRENDERABLE,
        };
    }
};

pub const Host = struct {
    ctx: *anyopaque,
    on_event: *const fn (ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, event_json: []const u8) void,
    on_ui_request: *const fn (ctx: *anyopaque, run_id: u64, request: *const sdk.UiRequest, gpa: std.mem.Allocator) UiResult,
    on_pending_input: ?*const fn (ctx: *anyopaque, run_id: u64) bool = null,
};

pub const OwnedHost = struct {
    callbacks: Host,
    on_deferred_close: ?*const fn (ctx: *anyopaque) void = null,
    release: *const fn (ctx: *anyopaque) void,
    open_refusal: ?*Refusal = null,
};

pub const Refusal = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Refusal, reason: []const u8) void {
        self.len = @min(reason.len, self.buffer.len);
        @memcpy(self.buffer[0..self.len], reason[0..self.len]);
    }

    pub fn text(self: *const Refusal) []const u8 {
        return self.buffer[0..self.len];
    }
};

pub const ContextReading = struct {
    estimated_tokens: u64 = 0,
    window_tokens: u64 = 0,
    manual_compact_threshold: u64 = 0,
};

pub const Usage = @import("metacodes-base").util.usage.UsageTotals;

pub const Error = checkpoint.Error || error{ CheckpointPersistenceUnavailable, LegacyGoalImportUnavailable, ConstraintsUnavailable, SessionAlreadyOpen, UnsupportedTranscriptFormat };

pub const InputCounts = struct {
    accepted: u32 = 0,
    adopted: u32 = 0,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    api: sdk.Api,
    runtime: *wire.RuntimeHandle,
    handle: ?*wire.SessionHandle,
    host: OwnedHost,
    model: []u8 = &.{},
    session_id: []u8 = &.{},
    permission_mode: sdk.protocol.PermissionMode = .default,
    message_count: u64 = 0,
    context: ContextReading = .{},
    last_run_id: u64 = 0,
    last_compact_id: u64 = 0,
    usage: [4]std.atomic.Value(u64) = .{ .init(0), .init(0), .init(0), .init(0) },
    refusal: Refusal = .{},
    model_error_json: []u8 = &.{},
    abandoned_notice: []u8 = &.{},
    abandoned_notice_unread: bool = false,
    last_input_counts: InputCounts = .{},
    starting_inputs: []const []const u8 = &.{},
    input_failure: ?Error = null,
    directories_json: []u8 = &.{},
    run_policy_json: []u8 = &.{},
    workspace_root: []u8 = &.{},
    next_deferred: ?*Session = null,
    deferred: bool = false,
    checkpoint_digest: ?[32]u8 = null,
    keeps_superseded_checkpoint: bool = false,
    open_notice: ?[]const u8 = null,
    persistence: enum { opening, recording, checkpointed } = .opening,

    pub fn open(gpa: std.mem.Allocator, api: sdk.Api, runtime: *wire.RuntimeHandle, config: Config, host: OwnedHost) Error!*Session {
        const self = gpa.create(Session) catch |err| {
            host.release(host.callbacks.ctx);
            return err;
        };
        self.* = .{ .gpa = gpa, .api = api, .runtime = runtime, .handle = null, .host = host };
        errdefer self.close() catch |err| {
            log.err("session", "failed-open Session destroy refused: {s}: {s}", .{ @errorName(err), self.lastRefusal() });
            self.deferClose();
        };
        errdefer if (host.open_refusal) |out| out.set(self.lastRefusal());
        self.workspace_root = try gpa.dupe(u8, config.workspace_root);
        self.session_id = try gpa.dupe(u8, if (config.saved_session_id.len > 0) config.saved_session_id else config.new_session_id);

        const tools = try gpa.alloc(wire.BytesViewV1, config.allowed_tools.len);
        defer gpa.free(tools);
        for (config.allowed_tools, tools) |name, *slot| slot.* = sdk.bytesView(name);
        var host_config = std.mem.zeroes(wire.SessionHostConfigV1);
        host_config.struct_size = @sizeOf(wire.SessionHostConfigV1);
        host_config.provider_kind_code = config.provider_kind_code;
        host_config.permission_mode_code = config.permission_mode_code;
        host_config.shell_policy_code = config.shell_policy_code;
        host_config.api_key = sdk.bytesView(config.api_key);
        host_config.base_url = sdk.bytesView(config.base_url);
        host_config.workspace_root = sdk.bytesView(config.workspace_root);
        host_config.workspace_home = sdk.bytesView(config.workspace_home);
        host_config.protocol_kind_code = config.protocol_kind_code;
        host_config.run_journal_mode_code = config.run_journal_mode_code;
        host_config.team = config.team;
        host_config.permission_rules = config.permission_rules;
        host_config.skill_catalog = config.skill_catalog;
        host_config.skill_policy = if (config.skill_catalog != null) config.skill_policy else null;
        if (tools.len > 0) {
            host_config.allowed_tools = tools.ptr;
            host_config.allowed_tool_count = tools.len;
        }
        var create_config = std.mem.zeroes(wire.SessionCreateConfigV1);
        create_config.struct_size = @sizeOf(wire.SessionCreateConfigV1);
        create_config.host = &host_config;
        create_config.model = sdk.bytesView(config.model);
        create_config.persist_transcript = @intFromBool(config.persist_transcript);
        create_config.auto_title_code = config.auto_title_code;
        create_config.saved_session_id = sdk.bytesView(config.saved_session_id);
        create_config.new_session_id = sdk.bytesView(config.new_session_id);
        create_config.run_control_flags = config.run_control_flags;
        var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
        callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
        callbacks.ctx = self;
        callbacks.on_event = onEvent;
        callbacks.on_ui_request = onUiRequest;
        callbacks.release_response = releaseResponse;
        callbacks.flags = config.callback_flags;
        callbacks.on_pending_input = if (host.callbacks.on_pending_input != null) onPendingInput else null;

        var restored_checkpoint = false;
        var initial_goal: ?[]u8 = null;
        defer if (initial_goal) |bytes| gpa.free(bytes);
        if (config.saved_session_id.len > 0 and config.new_session_id.len > 0) return error.Refused;
        if (self.session_id.len > 0) {
            if (!checkpoint.validSessionId(self.session_id)) return error.Refused;
            const directory = try self.sessionDirectory();
            defer gpa.free(directory);
            var file = try checkpoint.File.init(gpa, directory);
            defer file.deinit();
            var saved = file.open() catch |err| switch (err) {
                error.NotFound => null,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.CheckpointIo,
            };
            if (saved) |*reader| {
                defer reader.deinit();
                if (config.saved_session_id.len == 0) return error.Refused;
                if (api.sessionControl().initialize() == null or config.run_control_flags != 0) return error.CheckpointPersistenceUnavailable;
                var report = std.mem.zeroes(wire.OwnedBytesV1);
                defer api.bufferRelease()(&report);
                var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
                const status = checkpoint.restoreFile(api, runtime, &host_config, &callbacks, reader, &self.handle, &report, &diagnostic);
                self.checkpoint_digest = reader.digest;
                if (status == wire.STATUS_CHECKPOINT_SUPERSEDED) {
                    api.bufferRelease()(&diagnostic);
                    reader.deinit();
                    self.keeps_superseded_checkpoint = true;
                    switch (try checkpoint.supersededGoal(gpa, api, runtime, &host_config, &file)) {
                        .none => {},
                        .unreadable => self.open_notice = "this conversation was continued elsewhere, so it was opened from disk; the goal saved with it could not be read and is not restored",
                        .kept => |json| {
                            initial_goal = json;
                            self.open_notice = "this conversation was continued elsewhere or saved by an older version, so it was opened from disk; its goal is paused and does not continue by itself";
                        },
                    }
                } else {
                    try self.settleLifecycle(status, &diagnostic);
                    try self.refresh();
                    if (!std.mem.eql(u8, self.session_id, config.saved_session_id)) return error.Refused;
                    restored_checkpoint = true;
                }
            } else {
                initial_goal = try checkpoint.legacyGoal(gpa, directory);
                if (initial_goal != null and config.saved_session_id.len == 0) return error.Refused;
            }
        }

        if (self.handle == null) {
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            if (initial_goal) |json| {
                const initialize = api.sessionControl().initialize() orelse return error.LegacyGoalImportUnavailable;
                var initial = std.mem.zeroes(wire.SessionInitializeConfigV1);
                initial.struct_size = @sizeOf(wire.SessionInitializeConfigV1);
                initial.create_config = &create_config;
                initial.initial_goal_json = sdk.bytesView(json);
                var report = std.mem.zeroes(wire.OwnedBytesV1);
                defer api.bufferRelease()(&report);
                const status = initialize(runtime, &initial, &callbacks, &self.handle, &report, &diagnostic);
                try self.settleLifecycle(status, &diagnostic);
            } else {
                const status = api.session().create()(runtime, &create_config, &callbacks, &self.handle, &diagnostic);
                try self.settle(status, &diagnostic);
            }
        }
        if (self.handle == null) return error.Refused;

        try self.setRunPolicy(config.run_policy_json);
        if (config.reasoning_effort) |effort| try self.setReasoningEffort(effort);
        try self.setAdditionalDirectories(config.additional_directories);
        if (config.reload_hooks) try self.jsonRequest(api.sessionControl().reloadHooks(), "{}");
        try self.refresh();
        self.persistence = if (restored_checkpoint or initial_goal != null or self.keeps_superseded_checkpoint) .checkpointed else .recording;
        if (self.keeps_superseded_checkpoint) self.saveCheckpoint() catch |err|
            log.warn("session", "the superseded checkpoint could not be replaced yet: {s}", .{@errorName(err)});
        return self;
    }

    pub fn close(self: *Session) Error!void {
        try self.prepareClose();
        self.release();
    }

    fn prepareClose(self: *Session) Error!void {
        if (self.persistence != .opening) {
            var goal = std.mem.zeroes(wire.OwnedBytesV1);
            defer self.api.bufferRelease()(&goal);
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            const status = self.api.goal().get()(self.handle, &goal, &diagnostic);
            if (status == wire.STATUS_INVALID_STATE) {
                self.api.bufferRelease()(&diagnostic);
                return self.destroyHandle();
            }
            try self.settleLifecycle(status, &diagnostic);
            const bytes = sdk.borrowedBytes(.{ .ptr = goal.ptr, .len = goal.len }) catch return error.Refused;
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const document = sdk.protocol.decodeGoalDocument(arena.allocator(), bytes) catch return error.Refused;
            if (document.goal != null or self.persistence == .checkpointed) try self.saveCheckpoint();
        }
        try self.destroyHandle();
    }

    pub fn sessionDirectory(self: *Session) Error![]u8 {
        if (!checkpoint.validSessionId(self.session_id)) return error.Refused;
        const project = try self.projectDirectory(self.gpa);
        defer self.gpa.free(project);
        const canonical_dir = try std.fs.path.join(self.gpa, &.{ project, self.session_id });
        errdefer self.gpa.free(canonical_dir);
        if (hasSessionPayload(canonical_dir)) return canonical_dir;
        const projects_dir = std.fs.path.dirname(project) orelse return canonical_dir;
        const sessions_root = std.fs.path.dirname(projects_dir) orelse return canonical_dir;
        const canon_hash = std.fs.path.basename(project);
        const deleted = isSessionMarkedDeleted(sessions_root, self.session_id);
        const hashes: ?ppaths.CwdHashes = if (deleted) null else try ppaths.sessionCwdHashes(self.gpa, self.workspace_root);
        const legacy_hashes: []const [16]u8 = if (hashes) |*h| h.legacySlice() else &.{};
        if (!deleted) {
            for (legacy_hashes) |h| {
                if (std.mem.eql(u8, h[0..], canon_hash)) continue;
                const candidate = try std.fmt.allocPrint(self.gpa, "{s}/projects/{s}/{s}", .{ sessions_root, h[0..], self.session_id });
                if (hasSessionPayload(candidate)) {
                    self.gpa.free(canonical_dir);
                    return candidate;
                }
                self.gpa.free(candidate);
            }
            if (state_root.legacySessionsRoot()) |lr| {
                if (lr.len > 0 and !std.mem.eql(u8, lr, sessions_root)) {
                    const canon_legacy = try std.fmt.allocPrint(self.gpa, "{s}/projects/{s}/{s}", .{ lr, canon_hash, self.session_id });
                    if (hasSessionPayload(canon_legacy)) {
                        self.gpa.free(canonical_dir);
                        return canon_legacy;
                    }
                    self.gpa.free(canon_legacy);
                    for (legacy_hashes) |h| {
                        if (std.mem.eql(u8, h[0..], canon_hash)) continue;
                        const legacy_candidate = try std.fmt.allocPrint(self.gpa, "{s}/projects/{s}/{s}", .{ lr, h[0..], self.session_id });
                        if (hasSessionPayload(legacy_candidate)) {
                            self.gpa.free(canonical_dir);
                            return legacy_candidate;
                        }
                        self.gpa.free(legacy_candidate);
                    }
                }
            }
        }
        if (isSessionDirectory(canonical_dir)) return canonical_dir;
        if (!deleted) {
            for (legacy_hashes) |h| {
                if (std.mem.eql(u8, h[0..], canon_hash)) continue;
                const candidate = try std.fmt.allocPrint(self.gpa, "{s}/projects/{s}/{s}", .{ sessions_root, h[0..], self.session_id });
                if (isSessionDirectory(candidate)) {
                    self.gpa.free(canonical_dir);
                    return candidate;
                }
                self.gpa.free(candidate);
            }
        }
        return canonical_dir;
    }

    fn hasSessionPayload(dir: []const u8) bool {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        for ([_][]const u8{ "meta.json", "transcript.jsonl", checkpoint.filename }) |name| {
            if (std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ dir, name })) |p| {
                if (pfs.exists(p.ptr)) return true;
            } else |_| {}
        }
        return false;
    }

    fn isSessionDirectory(dir: []const u8) bool {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const dir_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{dir}) catch return false;
        const st = pfs.statNoFollow(dir_z.ptr) catch return false;
        return st.kind == .directory;
    }

    fn isSessionMarkedDeleted(sessions_root: []const u8, sid: []const u8) bool {
        var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const marker_z = std.fmt.bufPrintZ(&path_buf, "{s}/.deleted-sessions/{s}", .{ sessions_root, sid }) catch return false;
        return pfs.exists(marker_z.ptr);
    }

    pub fn saveCheckpoint(self: *Session) Error!void {
        if (self.persistence == .opening) return error.Refused;
        const handle = self.handle orelse return error.Refused;
        const directory = try self.sessionDirectory();
        defer self.gpa.free(directory);
        var file = try checkpoint.File.init(self.gpa, directory);
        defer file.deinit();
        if (self.keeps_superseded_checkpoint) if (self.checkpoint_digest) |digest| {
            try file.keepSuperseded(digest);
            self.keeps_superseded_checkpoint = false;
        };
        self.checkpoint_digest = try file.save(self.api, handle, self.checkpoint_digest);
        self.persistence = .checkpointed;
    }

    fn release(self: *Session) void {
        const host = self.host;
        const gpa = self.gpa;
        self.releaseState();
        gpa.destroy(self);
        host.release(host.callbacks.ctx);
    }

    pub fn deferClose(self: *Session) void {
        if (self.host.on_deferred_close) |retire| retire(self.host.callbacks.ctx);
        _ = deferred_mutex.lock();
        defer _ = deferred_mutex.unlock();
        std.debug.assert(!self.deferred);
        self.deferred = true;
        self.next_deferred = deferred_close;
        deferred_close = self;
    }

    fn releaseState(self: *Session) void {
        self.gpa.free(self.model);
        self.gpa.free(self.session_id);
        self.gpa.free(self.model_error_json);
        self.gpa.free(self.abandoned_notice);
        self.gpa.free(self.directories_json);
        self.gpa.free(self.run_policy_json);
        self.gpa.free(self.workspace_root);
    }

    fn destroyHandle(self: *Session) Error!void {
        const handle = self.handle orelse return;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.session().destroy()(handle, &diagnostic);
        try self.settleLifecycle(status, &diagnostic);
        self.handle = null;
    }

    pub fn stopBackgroundWork(self: *Session) Error!void {
        const handle = self.handle orelse return error.Refused;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.jobs().stopAll()(handle, &diagnostic);
        try self.settleLifecycle(status, &diagnostic);
    }

    pub fn lastRefusal(self: *const Session) []const u8 {
        return self.refusal.text();
    }

    pub fn forgetRefusal(self: *Session) void {
        self.refusal = .{};
    }

    pub fn lastModelError(self: *const Session, arena: std.mem.Allocator) ?sdk.protocol.ModelError {
        if (self.model_error_json.len == 0) return null;
        const parsed = sdk.protocol.decodeCoreEvent(arena, self.model_error_json) catch return null;
        return switch (parsed.value) {
            .known => |event| if (event == .model_error) event.model_error else null,
            .unknown => null,
        };
    }

    pub fn usageTotals(self: *const Session) Usage {
        return .{
            .input_tokens = self.usage[0].load(.monotonic),
            .output_tokens = self.usage[1].load(.monotonic),
            .cache_read_input_tokens = self.usage[2].load(.monotonic),
            .cache_creation_input_tokens = self.usage[3].load(.monotonic),
        };
    }

    pub fn runText(self: *Session, run_id: u64, text: []const u8, options: wire.RunOptionsV1) Error!wire.RunResultV1 {
        return self.runInputs(run_id, &.{text}, options);
    }

    pub fn runInputs(self: *Session, run_id: u64, inputs: []const []const u8, options: wire.RunOptionsV1) Error!wire.RunResultV1 {
        return self.runInputsConstrained(run_id, inputs, options, null);
    }

    pub fn runInputsConstrained(self: *Session, run_id: u64, inputs: []const []const u8, options: wire.RunOptionsV1, constraints: ?*const wire.RunConstraintsV1) Error!wire.RunResultV1 {
        if (inputs.len == 0) {
            self.prepareRun();
            return error.Refused;
        }
        self.starting_inputs = inputs[1..];
        defer self.starting_inputs = &.{};
        var input = std.mem.zeroes(wire.RunInputV1);
        input.struct_size = @sizeOf(wire.RunInputV1);
        input.kind_code = wire.RUN_INPUT_TEXT;
        input.text = sdk.bytesView(inputs[0]);
        return self.runInputConstrained(run_id, input, options, constraints);
    }

    pub fn appendText(self: *Session, text: []const u8) Error!void {
        var input = std.mem.zeroes(wire.RunInputV1);
        input.struct_size = @sizeOf(wire.RunInputV1);
        input.kind_code = wire.RUN_INPUT_TEXT;
        input.text = sdk.bytesView(text);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().appendInput()(self.handle, &input, &diagnostic);
        try self.settle(status, &diagnostic);
        try self.refresh();
    }

    pub fn continueHistory(self: *Session, run_id: u64, options: wire.RunOptionsV1) Error!wire.RunResultV1 {
        return self.continueHistoryConstrained(run_id, options, null);
    }

    pub fn continueHistoryConstrained(self: *Session, run_id: u64, options: wire.RunOptionsV1, constraints: ?*const wire.RunConstraintsV1) Error!wire.RunResultV1 {
        var input = std.mem.zeroes(wire.RunInputV1);
        input.struct_size = @sizeOf(wire.RunInputV1);
        input.kind_code = wire.RUN_INPUT_CONTINUE_HISTORY;
        return self.runInputConstrained(run_id, input, options, constraints);
    }

    pub fn runInputConstrained(self: *Session, run_id: u64, input: wire.RunInputV1, options: wire.RunOptionsV1, constraints: ?*const wire.RunConstraintsV1) Error!wire.RunResultV1 {
        self.prepareRun();
        const constrained: ?wire.SessionRunInputConstrainedFnV1 = if (constraints != null)
            self.api.session().runInputConstrained() orelse return error.ConstraintsUnavailable
        else
            null;
        var result = std.mem.zeroes(wire.RunResultV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = if (constrained) |run|
            run(self.handle, run_id, &input, &options, constraints, &result, &diagnostic)
        else
            self.api.session().runInput()(self.handle, run_id, &input, &options, &result, &diagnostic);
        self.last_input_counts = .{ .accepted = result.input_accepted_count, .adopted = result.input_adopted_count };
        try self.settle(status, &diagnostic);
        if (self.input_failure) |err| return err;
        try self.refresh();
        return result;
    }

    fn prepareRun(self: *Session) void {
        self.input_failure = null;
        self.gpa.free(self.model_error_json);
        self.model_error_json = &.{};
        self.last_input_counts = .{};
    }

    pub fn submitInput(self: *Session, run_id: u64, input_id: u64, text: []const u8) Error!wire.InputReceiptV1 {
        var receipt = std.mem.zeroes(wire.InputReceiptV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.session().submitInput(self.handle, run_id, input_id, sdk.bytesView(text), &receipt, &diagnostic);
        try self.settle(status, &diagnostic);
        return receipt;
    }

    pub fn requestBackground(self: *Session, run_id: u64) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&diagnostic);
        const status = self.api.session().requestBackground()(self.handle, run_id, &diagnostic);
        if (status != wire.STATUS_OK) return error.Refused;
    }

    fn submitStartingInputs(self: *Session, run_id: u64) Error!void {
        const inputs = self.starting_inputs;
        self.starting_inputs = &.{};
        for (inputs, 1..) |text, input_id| {
            var receipt = std.mem.zeroes(wire.InputReceiptV1);
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            const status = self.api.session().submitInput(self.handle, run_id, input_id, sdk.bytesView(text), &receipt, &diagnostic);
            try self.settle(status, &diagnostic);
        }
    }

    pub fn abort(self: *Session, run_id: u64) void {
        const handle = self.handle orelse return;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        _ = self.api.session().abort()(handle, run_id, wire.ABORT_USER_REQUEST, &diagnostic);
        self.api.bufferRelease()(&diagnostic);
    }

    pub fn setModel(self: *Session, model: []const u8) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().setModel()(self.handle, sdk.bytesView(model), &diagnostic);
        try self.settle(status, &diagnostic);
        try self.refresh();
    }

    pub fn rollbackForRetry(self: *Session) Error!void {
        const slot = self.api.sessionControl().rollbackForRetry() orelse return error.Refused;
        const result = try self.jsonResponse(self.gpa, slot, "{}");
        self.gpa.free(result);
        try self.refresh();
    }

    pub fn setPermissionMode(self: *Session, code: u32) Error!void {
        return self.setPermissionModeReporting(code, &self.refusal);
    }

    pub fn setPermissionModeReporting(self: *Session, code: u32, refusal: *Refusal) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().updatePermissionMode()(self.handle, code, &diagnostic);
        try self.settleInto(status, &diagnostic, refusal);
        self.permission_mode = std.meta.stringToEnum(sdk.protocol.PermissionMode, @tagName(@as(wire.PermissionMode, @enumFromInt(code)))).?;
    }

    pub fn pollEvents(self: *Session) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().pollEvents()(self.handle, &diagnostic);
        try self.settle(status, &diagnostic);
    }

    pub fn rewindToUserMessage(self: *Session, position: u64) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().rewindToUserMessage()(self.handle, position, &diagnostic);
        try self.settle(status, &diagnostic);
        try self.refresh();
    }

    pub fn setRunPolicy(self: *Session, policy_json: []const u8) Error!void {
        const held = try self.gpa.dupe(u8, policy_json);
        errdefer self.gpa.free(held);
        try self.jsonRequest(self.api.sessionControl().setRunPolicy(), policy_json);
        self.gpa.free(self.run_policy_json);
        self.run_policy_json = held;
    }

    pub fn setReasoningEffort(self: *Session, effort: ?[]const u8) Error!void {
        const request = try std.json.Stringify.valueAlloc(self.gpa, .{ .reasoning_effort = effort }, .{});
        defer self.gpa.free(request);
        try self.jsonRequest(self.api.sessionControl().setReasoningEffort(), request);
    }

    pub fn updateCredential(self: *Session, credential: []const u8) Error!void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.session().updateCredential()(self.handle, sdk.bytesView(credential), &diagnostic);
        try self.settle(status, &diagnostic);
    }

    pub fn setRoute(self: *Session, route: Route) Error!void {
        const request = try std.json.Stringify.valueAlloc(self.gpa, .{
            .provider_kind_code = route.provider_kind_code,
            .protocol_kind_code = route.protocol_kind_code,
            .base_url = route.base_url,
            .api_key = route.api_key,
            .model = route.model,
            .auth_scheme = route.auth_scheme.text(),
            .dialect = route.dialect,
        }, .{ .emit_null_optional_fields = false });
        defer secure.free(self.gpa, request);
        try self.jsonRequest(self.api.sessionControl().setRoute(), request);
        try self.refresh();
    }

    pub fn setAdditionalDirectories(self: *Session, directories: []const []const u8) Error!void {
        const request = try std.json.Stringify.valueAlloc(self.gpa, .{ .directories = directories }, .{});
        defer self.gpa.free(request);
        const response = try self.jsonResponse(self.gpa, self.api.sessionControl().setAdditionalDirectories(), request);
        self.gpa.free(self.directories_json);
        self.directories_json = response;
    }

    pub fn abortCompact(self: *Session, operation_id: u64) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        _ = self.api.sessionControl().abortCompact()(self.handle, operation_id, &diagnostic);
        self.api.bufferRelease()(&diagnostic);
    }

    pub fn compact(self: *Session, operation_id: u64) Error!wire.CompactResultV1 {
        var result = std.mem.zeroes(wire.CompactResultV1);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().compact()(self.handle, operation_id, &result, &diagnostic);
        if (status == wire.STATUS_OK) self.refusal.set(if (diagnostic.ptr) |ptr| ptr[0..@intCast(diagnostic.len)] else "");
        try self.settle(status, &diagnostic);
        return result;
    }

    pub fn runShell(self: *Session, gpa: std.mem.Allocator, command: []const u8) Error![]u8 {
        const request = try std.json.Stringify.valueAlloc(gpa, .{ .command = command }, .{});
        defer gpa.free(request);
        const result = try self.jsonResponse(gpa, self.api.session().runShell(), request);
        self.message_count += 1;
        return result;
    }

    pub fn readJobs(self: *Session, gpa: std.mem.Allocator) Error![]u8 {
        if (self.handle == null) return error.Refused;
        return self.jsonResponse(gpa, self.api.jobs().list(), "{}");
    }

    pub fn describeJob(self: *Session, gpa: std.mem.Allocator, kind: []const u8, id: []const u8, max_output_bytes: u32) Error![]u8 {
        if (self.handle == null) return error.Refused;
        const request = try std.json.Stringify.valueAlloc(gpa, .{ .kind = kind, .id = id, .max_output_bytes = max_output_bytes }, .{});
        defer gpa.free(request);
        return self.jsonResponse(gpa, self.api.jobs().describe(), request);
    }

    pub fn cancelJob(self: *Session, gpa: std.mem.Allocator, kind: []const u8, id: []const u8) Error!void {
        if (self.handle == null) return error.Refused;
        const request = try std.json.Stringify.valueAlloc(gpa, .{ .kind = kind, .id = id }, .{});
        defer gpa.free(request);
        return self.jsonRequest(self.api.jobs().cancel(), request);
    }

    pub fn readTasks(self: *Session, gpa: std.mem.Allocator) Error![]u8 {
        if (self.handle == null) return error.Refused;
        return self.jsonResponse(gpa, self.api.jobs().listTasks(), "{}");
    }

    pub const SavedSessions = struct {
        sessions: []const Entry,

        pub const Entry = struct {
            session_id: []const u8,
            display_label: []const u8 = "",
            title: []const u8,
            title_guess: []const u8 = "",
            auto_title: []const u8 = "",
            custom_title: []const u8 = "",
            title_source: []const u8 = "",
            model: []const u8,
            created_at_ms: i64 = 0,
            last_modified_ns: i128 = 0,
            message_count: usize,
            byte_size: u64 = 0,
            archived: bool = false,
            format_version: u32 = 1,
            writer_product: []const u8 = "",
            creator_product: []const u8 = "",
            kernel_version: []const u8 = "",
            diverged: bool = false,
        };
    };

    pub const ListSessionsOptions = struct {
        query: []const u8 = "",
        match_mode: []const u8 = "picker",
        source: []const u8 = "all",
        sort: []const u8 = "updated_desc",
        include_archived: bool = false,
    };

    pub const ResolveSessionOptions = struct {
        query: []const u8 = "",
        latest: bool = false,
        include_archived: bool = false,
    };

    fn queryProject(
        self: *Session,
        gpa: std.mem.Allocator,
        cwd: []const u8,
        opts: ListSessionsOptions,
        comptime Response: type,
    ) Error!std.json.Parsed(Response) {
        const request = try std.json.Stringify.valueAlloc(gpa, .{
            .cwd = cwd,
            .query = opts.query,
            .match_mode = opts.match_mode,
            .source = opts.source,
            .sort = opts.sort,
            .include_archived = opts.include_archived,
        }, .{});
        defer gpa.free(request);
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.transcript().listSessions()(self.runtime, sdk.bytesView(request), &out, &diagnostic);
        try self.settle(status, &diagnostic);
        const bytes = if (out.ptr) |ptr| ptr[0..@intCast(out.len)] else return error.Refused;
        return std.json.parseFromSlice(Response, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
            if (err == error.OutOfMemory) error.OutOfMemory else error.Refused;
    }

    pub fn savedSessions(self: *Session, gpa: std.mem.Allocator, cwd: []const u8) Error!std.json.Parsed(SavedSessions) {
        return self.queryProject(gpa, cwd, .{}, SavedSessions);
    }

    pub fn savedSessionsFiltered(
        self: *Session,
        gpa: std.mem.Allocator,
        cwd: []const u8,
        opts: ListSessionsOptions,
    ) Error!std.json.Parsed(SavedSessions) {
        return self.queryProject(gpa, cwd, opts, SavedSessions);
    }

    pub fn resolveSavedSession(
        self: *Session,
        gpa: std.mem.Allocator,
        cwd: []const u8,
        opts: ResolveSessionOptions,
    ) Error!std.json.Parsed(SavedSessions.Entry) {
        const request = try std.json.Stringify.valueAlloc(gpa, .{
            .cwd = cwd,
            .query = opts.query,
            .latest = opts.latest,
            .include_archived = opts.include_archived,
        }, .{});
        defer gpa.free(request);
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.transcript().resolveSessionId()(self.runtime, sdk.bytesView(request), &out, &diagnostic);
        try self.settle(status, &diagnostic);
        const bytes = if (out.ptr) |ptr| ptr[0..@intCast(out.len)] else return error.Refused;
        return std.json.parseFromSlice(SavedSessions.Entry, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err|
            if (err == error.OutOfMemory) error.OutOfMemory else error.Refused;
    }

    pub fn projectDirectory(self: *Session, gpa: std.mem.Allocator) Error![]u8 {
        var parsed = try self.queryProject(gpa, self.workspace_root, .{}, struct { project_dir: []const u8 });
        defer parsed.deinit();
        return gpa.dupe(u8, parsed.value.project_dir);
    }

    pub fn pollTeamInput(self: *Session, gpa: std.mem.Allocator) Error!?[]u8 {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.team().poll()(self.handle, &out, &diagnostic);
        try self.settle(status, &diagnostic);
        const bytes = if (out.ptr) |ptr| ptr[0..@intCast(out.len)] else return error.Refused;
        var parsed = std.json.parseFromSlice(struct { input: ?[]const u8 }, gpa, bytes, .{}) catch return error.Refused;
        defer parsed.deinit();
        return if (parsed.value.input) |input| try gpa.dupe(u8, input) else null;
    }

    pub const Spawn = struct {
        name: []const u8,
        prompt: []const u8,
        agent_type: ?[]const u8 = null,
        effort: ?[]const u8 = null,
        model: ?[]const u8 = null,
    };

    pub const TakenSpawn = struct { spawn: ?Spawn = null };

    pub fn takeSpawn(self: *Session, gpa: std.mem.Allocator) Error!std.json.Parsed(TakenSpawn) {
        const bytes = try self.jsonResponse(gpa, self.api.team().takeSpawn(), "{}");
        defer gpa.free(bytes);
        return std.json.parseFromSlice(TakenSpawn, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch error.Refused;
    }

    pub fn deliverMessage(self: *Session, gpa: std.mem.Allocator, to: []const u8, text: []const u8, summary: []const u8) Error!void {
        const request = try std.json.Stringify.valueAlloc(gpa, .{ .to = to, .text = text, .summary = summary }, .{});
        defer gpa.free(request);
        try self.jsonRequest(self.api.team().deliverMessage(), request);
    }

    pub fn teamName(self: *Session, gpa: std.mem.Allocator) Error!?[]u8 {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        try self.settle(self.api.team().describe()(self.handle, &out, &diagnostic), &diagnostic);
        const bytes = if (out.ptr) |ptr| ptr[0..@intCast(out.len)] else return error.Refused;
        const parsed = std.json.parseFromSlice(struct { team: ?struct { name: []const u8 } }, gpa, bytes, .{ .ignore_unknown_fields = true }) catch return error.Refused;
        defer parsed.deinit();
        const team = parsed.value.team orelse return null;
        return try gpa.dupe(u8, team.name);
    }

    fn jsonResponse(self: *Session, gpa: std.mem.Allocator, slot: wire.SessionJsonRequestFnV1, request: []const u8) Error![]u8 {
        var result = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&result);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = slot(self.handle, sdk.bytesView(request), &result, &diagnostic);
        try self.settle(status, &diagnostic);
        const bytes = if (result.ptr) |ptr| ptr[0..@intCast(result.len)] else return error.Refused;
        return gpa.dupe(u8, bytes);
    }

    fn jsonRequest(self: *Session, slot: wire.SessionJsonRequestFnV1, request: []const u8) Error!void {
        var result = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&result);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = slot(self.handle, sdk.bytesView(request), &result, &diagnostic);
        try self.settle(status, &diagnostic);
    }

    pub fn refresh(self: *Session) Error!void {
        var out = std.mem.zeroes(wire.OwnedBytesV1);
        defer self.api.bufferRelease()(&out);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = self.api.sessionControl().describe()(self.handle, &out, &diagnostic);
        try self.settle(status, &diagnostic);
        const bytes = if (out.ptr) |ptr| ptr[0..@intCast(out.len)] else return error.Refused;
        var parsed = sdk.protocol.decodeSessionDescription(self.gpa, bytes) catch return error.Refused;
        defer parsed.deinit();
        const model = try self.gpa.dupe(u8, parsed.value.model);
        const session_id = self.gpa.dupe(u8, parsed.value.session_id) catch |err| {
            self.gpa.free(model);
            return err;
        };
        self.gpa.free(self.model);
        self.gpa.free(self.session_id);
        self.model = model;
        self.session_id = session_id;
        self.permission_mode = parsed.value.permission_mode;
        self.message_count = parsed.value.conversation.message_count;
        self.context = .{
            .estimated_tokens = parsed.value.context.estimated_tokens,
            .window_tokens = parsed.value.context.window_tokens,
            .manual_compact_threshold = parsed.value.context.manual_compact_threshold,
        };
        self.last_run_id = parsed.value.last_run_id;
        self.last_compact_id = parsed.value.last_compact_id;
        const notice = parsed.value.run_control.abandoned_notice orelse "";
        if (!std.mem.eql(u8, notice, self.abandoned_notice)) {
            const kept = try self.gpa.dupe(u8, notice);
            self.gpa.free(self.abandoned_notice);
            self.abandoned_notice = kept;
            self.abandoned_notice_unread = notice.len > 0;
        }
    }

    pub fn takeAbandonedNotice(self: *Session) ?[]const u8 {
        if (!self.abandoned_notice_unread) return null;
        self.abandoned_notice_unread = false;
        return self.abandoned_notice;
    }

    pub fn takeOpenNotice(self: *Session) ?[]const u8 {
        defer self.open_notice = null;
        return self.open_notice;
    }

    fn settle(self: *Session, status: u32, diagnostic: *wire.OwnedBytesV1) Error!void {
        return self.settleInto(status, diagnostic, &self.refusal);
    }

    fn settleInto(self: *Session, status: u32, diagnostic: *wire.OwnedBytesV1, refusal: *Refusal) Error!void {
        defer self.api.bufferRelease()(diagnostic);
        if (status == wire.STATUS_OK) return;
        refusal.set(if (diagnostic.ptr) |ptr| ptr[0..@intCast(diagnostic.len)] else "");
        if (status == wire.STATUS_LOGICAL_SESSION_CONFLICT or status == wire.STATUS_SESSION_HANDOFF_IN_PROGRESS) return error.SessionAlreadyOpen;
        if (status == wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED) return error.UnsupportedTranscriptFormat;
        return error.Refused;
    }

    fn settleLifecycle(self: *Session, status: u32, diagnostic: *wire.OwnedBytesV1) Error!void {
        self.settle(status, diagnostic) catch |err| {
            if (status == wire.STATUS_BUSY) return error.Busy;
            return err;
        };
    }

    fn fromCtx(ctx: ?*anyopaque) *Session {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn runId(run: ?*const wire.RunContextV1) u64 {
        return if (run) |context| context.run_id else 0;
    }

    fn onEvent(ctx: ?*anyopaque, run: ?*const wire.RunContextV1, event_json: wire.BytesViewV1) callconv(.c) u32 {
        const self = fromCtx(ctx);
        const bytes = sdk.borrowedBytes(event_json) catch return wire.EVENT_CONTINUE;
        var parsed = sdk.protocol.decodeCoreEvent(self.gpa, bytes) catch return wire.EVENT_CONTINUE;
        defer parsed.deinit();
        switch (parsed.value) {
            .known => |*event| {
                if (event.* == .run_state and event.run_state.phase == .starting) {
                    self.submitStartingInputs(runId(run)) catch |err| {
                        self.input_failure = err;
                        self.abort(runId(run));
                    };
                }
                if (event.* == .usage) {
                    const delta = event.usage;
                    _ = self.usage[0].fetchAdd(delta.input_tokens, .monotonic);
                    _ = self.usage[1].fetchAdd(delta.output_tokens, .monotonic);
                    _ = self.usage[2].fetchAdd(delta.cache_read_input_tokens, .monotonic);
                    _ = self.usage[3].fetchAdd(delta.cache_creation_input_tokens, .monotonic);
                }
                if (event.* == .model_error) if (self.gpa.dupe(u8, bytes)) |copy| {
                    self.gpa.free(self.model_error_json);
                    self.model_error_json = copy;
                } else |_| {};
                self.host.callbacks.on_event(self.host.callbacks.ctx, runId(run), event, bytes);
            },
            .unknown => {},
        }
        return wire.EVENT_CONTINUE;
    }

    fn onUiRequest(ctx: ?*anyopaque, run: ?*const wire.RunContextV1, request_json: wire.BytesViewV1, out_response: ?*wire.OwnedBytesV1) callconv(.c) u32 {
        const self = fromCtx(ctx);
        const out = out_response orelse return wire.UI_UNAVAILABLE;
        const bytes = sdk.borrowedBytes(request_json) catch return wire.UI_UNAVAILABLE;
        var parsed = sdk.protocol.decodeUiRequest(self.gpa, bytes) catch return wire.UI_UNAVAILABLE;
        defer parsed.deinit();
        const result = self.host.callbacks.on_ui_request(self.host.callbacks.ctx, runId(run), &parsed.value, self.gpa);
        return result.writeResponse(out);
    }

    fn onPendingInput(ctx: ?*anyopaque, run: ?*const wire.RunContextV1) callconv(.c) u32 {
        const self = fromCtx(ctx);
        const context = sdk.validateRunContext(run) catch return 2;
        if (context.session != self.handle) return 2;
        const probe = self.host.callbacks.on_pending_input orelse return 0;
        return @intFromBool(probe(self.host.callbacks.ctx, context.run_id));
    }

    fn releaseResponse(ctx: ?*anyopaque, response: ?*wire.OwnedBytesV1) callconv(.c) void {
        const self = fromCtx(ctx);
        const owned = response orelse return;
        if (owned.ptr) |ptr| self.gpa.free(ptr[0..@intCast(owned.len)]);
        owned.* = .{ .ptr = null, .len = 0 };
    }
};
