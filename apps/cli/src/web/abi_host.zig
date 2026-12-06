const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const wire_line = @import("../wire_line.zig");
const backend_mod = @import("backend.zig");
const WebBackend = backend_mod.WebBackend;
const ui_request = backend_mod.ui_request;
const PermissionChoice = backend_mod.PermissionChoice;
const log = @import("metacodes-base").util.log;
const EventJournal = @import("metacodes-base").util.event_journal.EventJournal;
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const SubmissionQueue = @import("submission.zig").SubmissionQueue;

pub const PermissionMemory = struct {
    ctx: *anyopaque,
    allow: *const fn (ctx: *anyopaque, tool: []const u8) void,
    deny: *const fn (ctx: *anyopaque, tool: []const u8) void,

    fn keep(self: PermissionMemory, request: *const sdk.UiRequest, answer: ui_request.UiResponse) void {
        const tool = switch (request.*) {
            .permission => |permission| permission.tool.name,
            .ask_question => return,
        };
        switch (answer) {
            .permission => |choice| switch (choice) {
                .allow_always => self.allow(self.ctx, tool),
                .deny_tool_session => self.deny(self.ctx, tool),
                .allow_once, .deny_once => {},
            },
            else => {},
        }
    }
};

pub const OwnedBackend = struct {
    gpa: std.mem.Allocator,
    backend: WebBackend,
    permission_memory: ?PermissionMemory = null,
    resource_ctx: *anyopaque,
    release_resource: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) void,
    retired: std.atomic.Value(bool) = .init(false),
    closed_abort: AbortSignal = AbortSignal.init(),
    inbox: ?*SubmissionQueue = null,

    const Resources = struct {
        journal: EventJournal,
        inbox: SubmissionQueue,
    };

    pub fn create(gpa: std.mem.Allocator) !*OwnedBackend {
        const resources = try gpa.create(Resources);
        resources.* = .{ .journal = EventJournal.init(gpa), .inbox = SubmissionQueue.init(gpa) };
        const self = try adopt(gpa, &resources.journal, resources, releaseResources);
        self.inbox = &resources.inbox;
        return self;
    }

    pub fn adopt(gpa: std.mem.Allocator, journal: *EventJournal, resource_ctx: *anyopaque, release_resource: *const fn (*anyopaque, std.mem.Allocator) void) !*OwnedBackend {
        const self = gpa.create(OwnedBackend) catch |err| {
            release_resource(resource_ctx, gpa);
            return err;
        };
        self.* = .{ .gpa = gpa, .backend = WebBackend.init(gpa, journal), .resource_ctx = resource_ctx, .release_resource = release_resource };
        return self;
    }

    pub fn callbacks(self: *OwnedBackend) abi_session.OwnedHost {
        var callbacks_host = host(&self.backend);
        callbacks_host.on_ui_request = ownedRequest;
        if (self.inbox != null) callbacks_host.on_pending_input = pendingInput;
        return .{ .callbacks = callbacks_host, .on_deferred_close = retire, .release = release };
    }

    fn retire(ctx: *anyopaque) void {
        const backend: *WebBackend = @ptrCast(@alignCast(ctx));
        const self: *OwnedBackend = @fieldParentPtr("backend", backend);
        self.retired.store(true, .release);
        _ = backend.mutex.lock();
        defer _ = backend.mutex.unlock();
        self.closed_abort.abort(.user_ctrl_c);
        backend.abort = &self.closed_abort;
        backend.usage_totals = null;
        _ = backend.cond.broadcast();
    }

    fn ownedRequest(ctx: *anyopaque, _: u64, request: *const sdk.UiRequest, gpa: std.mem.Allocator) abi_session.UiResult {
        const backend: *WebBackend = @ptrCast(@alignCast(ctx));
        const self: *OwnedBackend = @fieldParentPtr("backend", backend);
        if (self.retired.load(.acquire)) return .unavailable;
        return answerRequest(backend, request, gpa, self.permission_memory);
    }

    fn release(ctx: *anyopaque) void {
        const backend: *WebBackend = @ptrCast(@alignCast(ctx));
        const self: *OwnedBackend = @fieldParentPtr("backend", backend);
        const gpa = self.gpa;
        const resource_ctx = self.resource_ctx;
        const release_resource = self.release_resource;
        self.backend.deinit();
        gpa.destroy(self);
        release_resource(resource_ctx, gpa);
    }

    fn pendingInput(ctx: *anyopaque, run_id: u64) bool {
        const backend: *WebBackend = @ptrCast(@alignCast(ctx));
        const self: *OwnedBackend = @fieldParentPtr("backend", backend);
        if (self.retired.load(.acquire) or run_id == 0 or run_id != backend.runId()) return false;
        return if (self.inbox) |inbox| inbox.len() > 0 else false;
    }

    fn releaseResources(ctx: *anyopaque, gpa: std.mem.Allocator) void {
        const resources: *Resources = @ptrCast(@alignCast(ctx));
        resources.inbox.deinit();
        resources.journal.deinit();
        gpa.destroy(resources);
    }
};

pub fn host(backend: *WebBackend) abi_session.Host {
    return .{ .ctx = backend, .on_event = onEvent, .on_ui_request = onUiRequest };
}

fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, event_json: []const u8) void {
    const backend: *WebBackend = @ptrCast(@alignCast(ctx));
    if (event.* == .usage) {
        _ = backend.mutex.lock();
        defer _ = backend.mutex.unlock();
        if (backend.usage_totals) |totals| totals.apply(.{
            .input_tokens = event.usage.input_tokens,
            .output_tokens = event.usage.output_tokens,
            .cache_read_input_tokens = event.usage.cache_read_input_tokens,
            .cache_creation_input_tokens = event.usage.cache_creation_input_tokens,
        });
    }
    switch (event.*) {
        .model_error, .permission_provenance, .run_state, .prompt_manifest => return,
        else => {},
    }
    const line = wire_line.fromAbiEvent(backend.allocator, if (run_id == 0) null else run_id, event_json) catch {
        log.warn("web", "dropped ABI event .{s}", .{@tagName(event.*)});
        return;
    };
    defer backend.allocator.free(line);
    backend.journalLine(line);
}

fn onUiRequest(ctx: *anyopaque, _: u64, request: *const sdk.UiRequest, gpa: std.mem.Allocator) abi_session.UiResult {
    return answerRequest(@ptrCast(@alignCast(ctx)), request, gpa, null);
}

fn answerRequest(backend: *WebBackend, request: *const sdk.UiRequest, gpa: std.mem.Allocator, memory: ?PermissionMemory) abi_session.UiResult {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const internal = toInternal(arena, request) catch return .unavailable;
    var answer: ui_request.UiResponse = undefined;
    const outcome = backend.request(arena, &internal, &answer) catch |err| {
        if (err == error.UiRequestCancelled) return .cancelled;
        if (err == error.InputAborted) {
            if (backend.isAborted()) return .cancelled;
        }
        return .unavailable;
    };
    return switch (outcome) {
        .answered => answered: {
            const response = toAbiResponse(gpa, arena, request, answer) catch return .unavailable;
            if (memory) |kept| kept.keep(request, answer);
            break :answered .{ .answered = response };
        },
        .pending, .unavailable => .unavailable,
        .unrenderable => .unrenderable,
    };
}

fn toInternal(arena: std.mem.Allocator, request: *const sdk.UiRequest) !ui_request.UiRequest {
    return switch (request.*) {
        .permission => |permission| .{ .permission = .{ .tool = permission.tool.name, .args = permission.arguments_json } },
        .ask_question => |questions| blk: {
            const copied = try arena.alloc(ui_request.AskQuestion, questions.len);
            for (questions, copied) |question, *dest| {
                const options = try arena.alloc(ui_request.AskOption, question.options.len);
                for (question.options, options) |option, *slot| slot.* = .{ .label = option.label, .description = option.description, .preview = option.preview };
                dest.* = .{ .question = question.question, .header = question.header, .multi = question.multi, .options = options };
            }
            break :blk .{ .ask_question = copied };
        },
    };
}

pub fn abiChoice(request: sdk.PermissionRequest, choice: PermissionChoice) error{InvalidUiResponse}!sdk.protocol.PermissionChoice {
    const preferences: []const sdk.protocol.PermissionChoice = switch (choice) {
        .allow_once => &.{.allow_once},
        .allow_always => &.{ .allow_session, .allow_once },
        .deny_once => &.{.deny_once},
        .deny_tool_session => &.{ .deny_session, .deny_once },
    };
    for (preferences) |candidate| {
        if ((candidate == .allow_session or candidate == .deny_session) and request.candidate == null) continue;
        for (request.responses) |offered| if (candidate == offered) return candidate;
    }
    return error.InvalidUiResponse;
}

fn toAbiResponse(gpa: std.mem.Allocator, arena: std.mem.Allocator, request: *const sdk.UiRequest, answer: ui_request.UiResponse) ![]u8 {
    const response: sdk.UiResponse = switch (request.*) {
        .permission => |permission| switch (answer) {
            .permission => |choice| blk: {
                const decision = try abiChoice(permission, choice);
                const rule_id = switch (decision) {
                    .allow_session, .deny_session => (permission.candidate orelse return error.InvalidUiResponse).rule_id,
                    else => null,
                };
                break :blk .{ .permission = .{
                    .permission = decision,
                    .request_id = permission.request_id,
                    .policy_generation = permission.policy_generation,
                    .rule_id = rule_id,
                } };
            },
            else => return error.InvalidUiResponse,
        },
        .ask_question => |questions| switch (answer) {
            .answers => |texts| blk: {
                if (texts.len != questions.len) return error.InvalidUiResponse;
                const answers = try arena.alloc(sdk.protocol.Answer, texts.len);
                for (questions, texts, answers) |question, text, *dest| {
                    var values: std.ArrayList([]const u8) = .empty;
                    if (question.multi) {
                        var parts = std.mem.splitSequence(u8, text, ", ");
                        while (parts.next()) |part| try values.append(arena, part);
                    } else try values.append(arena, text);
                    dest.* = .{ .values = values.items };
                }
                break :blk .{ .answers = answers };
            },
            else => return error.InvalidUiResponse,
        },
    };
    return sdk.protocol.encodeUiResponse(gpa, request.*, response);
}
