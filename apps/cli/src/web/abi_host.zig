const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const wire_line = @import("../wire_line.zig");
const backend_mod = @import("backend.zig");
const WebBackend = backend_mod.WebBackend;
const ui_request = backend_mod.ui_request;
const PermissionChoice = backend_mod.PermissionChoice;
const log = @import("metacodes-base").util.log;

pub fn host(backend: *WebBackend) abi_session.Host {
    return .{ .ctx = backend, .on_event = onEvent, .on_ui_request = onUiRequest };
}

fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, event_json: []const u8) void {
    const backend: *WebBackend = @ptrCast(@alignCast(ctx));
    if (event.* == .usage) if (backend.usage_totals) |totals| totals.apply(.{
        .input_tokens = event.usage.input_tokens,
        .output_tokens = event.usage.output_tokens,
        .cache_read_input_tokens = event.usage.cache_read_input_tokens,
        .cache_creation_input_tokens = event.usage.cache_creation_input_tokens,
    });
    switch (event.*) {
        .model_error, .permission_provenance, .run_state => return,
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
    const backend: *WebBackend = @ptrCast(@alignCast(ctx));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const internal = toInternal(arena, request) catch return .unavailable;
    var answer: ui_request.UiResponse = undefined;
    const outcome = backend.request(arena, &internal, &answer) catch |err| {
        if (err == error.UiRequestCancelled) return .cancelled;
        if (err == error.InputAborted) {
            if (backend.abort) |signal| if (signal.isAborted()) return .cancelled;
        }
        return .unavailable;
    };
    return switch (outcome) {
        .answered => .{ .answered = toAbiResponse(gpa, arena, request, answer) catch return .unavailable },
        .pending, .unavailable, .unrenderable => .unavailable,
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
