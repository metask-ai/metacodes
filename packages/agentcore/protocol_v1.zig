//! Stable AgentCore ABI v1 wire adapter.
//!
//! Internal CoreEvent/UiRequest types may evolve with the execution engine and
//! Host integrations. This module is the explicit boundary that decides which
//! values cross `metask_agentcore_get_api(1)`. The public DTOs live in the
//! source-free SDK and are imported here as the single wire-schema truth.

const std = @import("std");
const core = @import("core_imports.zig");
const public = @import("metask_agentcore_protocol");
const wire = @import("metask_agentcore_types");

fn repairUtf8(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(input)) return allocator.dupe(u8, input);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, input.len);
    var i: usize = 0;
    while (i < input.len) {
        const byte = input[i];
        if (byte < 0x80) {
            try out.append(allocator, byte);
            i += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        if (width > 1 and width <= input.len - i and
            std.unicode.utf8ValidateSlice(input[i .. i + width]))
        {
            try out.appendSlice(allocator, input[i .. i + width]);
            i += width;
        } else {
            try out.appendSlice(allocator, "\xEF\xBF\xBD");
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

const InternalEvent = core.protocol.ui_event.CoreEvent;
const InternalUiRequest = core.protocol.ui_request.UiRequest;
const InternalUiResponse = core.protocol.ui_request.UiResponse;
const internal_file_reference = core.file_reference;
const internal_file_change = core.file_change;

fn eventSample(comptime T: type, arena: std.mem.Allocator) error{OutOfMemory}!T {
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => true,
        .int => 1,
        .float => 1.25,
        .@"enum" => |info| @enumFromInt(info.fields[0].value),
        .optional => |info| try eventSample(info.child, arena),
        .array => |info| blk: {
            if (info.child == u8) break :blk [_]u8{'a'} ** info.len;
            var result: T = undefined;
            for (&result) |*value| value.* = try eventSample(info.child, arena);
            break :blk result;
        },
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.fields) |field| @field(result, field.name) = try eventSample(field.type, arena);
            break :blk result;
        },
        .@"union" => |info| @unionInit(T, info.fields[0].name, try eventSample(info.fields[0].type, arena)),
        .pointer => |info| switch (info.size) {
            .slice => blk: {
                if (info.child == u8) break :blk try arena.dupe(u8, "sample \"field\"\n");
                const items = try arena.alloc(info.child, 1);
                items[0] = try eventSample(info.child, arena);
                break :blk items;
            },
            .one => blk: {
                const item = try arena.create(info.child);
                item.* = try eventSample(info.child, arena);
                break :blk item;
            },
            else => @compileError("unsupported event sample pointer"),
        },
        else => @compileError("unsupported event sample field"),
    };
}

test "event projection: both flags project every core event with the wire payload bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (std.meta.fields(InternalEvent)) |field| {
        const native: InternalEvent = if (comptime std.mem.eql(u8, field.name, "config_changed"))
            .{ .config_changed = .{ .mode = .accept_edits } }
        else
            @unionInit(InternalEvent, field.name, try eventSample(field.type, arena));
        const projected = (try eventWithFlags(arena, native, wire.CALLBACK_FLAGS_ALL)) orelse {
            std.debug.print("event projection omitted {s}\n", .{field.name});
            return error.MissingEventProjection;
        };
        const encoded = try std.json.Stringify.valueAlloc(arena, projected, .{});
        const line = try core.protocol.wire.writeEvent(arena, native);
        const data_start = (std.mem.indexOf(u8, line, ",\"data\":") orelse return error.MissingWireData) + 8;
        const data = line[data_start .. line.len - 1];
        if (comptime std.mem.eql(u8, field.name, "stream_done")) {
            try std.testing.expectEqualStrings("{\"stream_done\":{}}", encoded);
            try std.testing.expectEqualStrings("null", data);
        } else {
            const expected = try std.fmt.allocPrint(arena, "{{\"{s}\":{s}}}", .{ field.name, data });
            std.testing.expectEqualStrings(expected, encoded) catch |err| {
                std.debug.print("event payload differs: {s}\n", .{field.name});
                return err;
            };
        }
        const default = try event(arena, native);
        if (default) |legacy| {
            const previous = try std.json.Stringify.valueAlloc(arena, legacy, .{});
            try std.testing.expectEqualStrings(previous, encoded);
        } else {
            const selected = if (comptime std.mem.startsWith(u8, field.name, "diag_")) wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS else wire.CALLBACK_FLAG_EXTENDED_EVENTS;
            try std.testing.expect((try eventWithFlags(arena, native, selected)) != null);
            try std.testing.expect((try eventWithFlags(arena, native, wire.CALLBACK_FLAGS_ALL ^ selected)) == null);
            var decoded = try public.decodeCoreEvent(arena, encoded);
            defer decoded.deinit();
            try std.testing.expect(decoded.value == .known);
            try std.testing.expectEqualStrings(field.name, @tagName(decoded.value.known));
        }
    }
}

test "event projection: configuration axes owned by the host stay outside kernel observations" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (std.meta.fields(core.protocol.ui_event.ConfigChange)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "mode")) {
            const value: InternalEvent = .{ .config_changed = @unionInit(core.protocol.ui_event.ConfigChange, field.name, try eventSample(field.type, arena)) };
            try std.testing.expect((try eventWithFlags(arena, value, wire.CALLBACK_FLAGS_ALL)) == null);
        }
    }
}

test "event projection: every nested agent, task and session lifecycle matches wire data" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (.{ "agent_lifecycle", "tasks_changed", "session_lifecycle" }) |name| {
        const Payload = @FieldType(InternalEvent, name);
        inline for (std.meta.fields(Payload)) |field| {
            const nested = @unionInit(Payload, field.name, try eventSample(field.type, arena));
            const native: InternalEvent = @unionInit(InternalEvent, name, nested);
            const projected = (try eventWithFlags(arena, native, wire.CALLBACK_FLAGS_ALL)).?;
            const encoded = try std.json.Stringify.valueAlloc(arena, projected, .{});
            const line = try core.protocol.wire.writeEvent(arena, native);
            const data_start = std.mem.indexOf(u8, line, ",\"data\":").? + 8;
            const expected = try std.fmt.allocPrint(arena, "{{\"{s}\":{s}}}", .{ name, line[data_start .. line.len - 1] });
            try std.testing.expectEqualStrings(expected, encoded);
        }
    }
}

// The event adapter borrows the reference slice for the duration of the
// synchronous callback. Keep the zero-copy cast, but make its safety claim
// executable: a change to either side's DTO layout must fail compilation at
// this ABI boundary instead of silently reinterpreting bytes.
comptime {
    if (@sizeOf(internal_file_reference.FileReference) != @sizeOf(public.FileReference) or
        @offsetOf(internal_file_reference.FileReference, "locator") != @offsetOf(public.FileReference, "locator") or
        @offsetOf(internal_file_reference.FileReference, "title") != @offsetOf(public.FileReference, "title") or
        @offsetOf(internal_file_reference.FileReference, "kind") != @offsetOf(public.FileReference, "kind") or
        @offsetOf(internal_file_reference.FileReference, "range") != @offsetOf(public.FileReference, "range"))
        @compileError("AgentCore FileReference internal/public layout drift; update the explicit ABI adapter");
    if (@sizeOf(internal_file_reference.Locator) != @sizeOf(public.FileReferenceLocator) or
        @sizeOf(internal_file_reference.Range) != @sizeOf(public.FileReferenceRange) or
        @sizeOf(internal_file_reference.Position) != @sizeOf(public.FileReferencePosition))
        @compileError("AgentCore file-reference nested DTO layout drift");
    if (@sizeOf(internal_file_change.Kind) != @sizeOf(public.FileChangeKind) or
        @intFromEnum(internal_file_change.Kind.created) != @intFromEnum(public.FileChangeKind.created) or
        @intFromEnum(internal_file_change.Kind.modified) != @intFromEnum(public.FileChangeKind.modified) or
        @intFromEnum(internal_file_change.Kind.deleted) != @intFromEnum(public.FileChangeKind.deleted) or
        @intFromEnum(internal_file_change.Kind.moved) != @intFromEnum(public.FileChangeKind.moved))
        @compileError("AgentCore file-change kind DTO layout drift");
    if (@sizeOf(internal_file_change.Status) != @sizeOf(public.FileChangeStatus) or
        @intFromEnum(internal_file_change.Status.applied) != @intFromEnum(public.FileChangeStatus.applied) or
        @intFromEnum(internal_file_change.Status.no_change) != @intFromEnum(public.FileChangeStatus.no_change) or
        @intFromEnum(internal_file_change.Status.failed) != @intFromEnum(public.FileChangeStatus.failed) or
        @intFromEnum(internal_file_change.Status.rejected) != @intFromEnum(public.FileChangeStatus.rejected) or
        @intFromEnum(internal_file_change.Status.partial) != @intFromEnum(public.FileChangeStatus.partial))
        @compileError("AgentCore file-change status DTO layout drift");
    if (@sizeOf(internal_file_change.Record) != @sizeOf(public.FileChangeRecord) or
        @offsetOf(internal_file_change.Record, "locator") != @offsetOf(public.FileChangeRecord, "locator") or
        @offsetOf(internal_file_change.Record, "from_locator") != @offsetOf(public.FileChangeRecord, "from_locator") or
        @offsetOf(internal_file_change.Record, "kind") != @offsetOf(public.FileChangeRecord, "kind") or
        @offsetOf(internal_file_change.Record, "status") != @offsetOf(public.FileChangeRecord, "status") or
        @offsetOf(internal_file_change.Record, "tool") != @offsetOf(public.FileChangeRecord, "tool") or
        @offsetOf(internal_file_change.Record, "tool_use_id") != @offsetOf(public.FileChangeRecord, "tool_use_id") or
        @offsetOf(internal_file_change.Record, "agent_depth") != @offsetOf(public.FileChangeRecord, "agent_depth") or
        @offsetOf(internal_file_change.Record, "before_bytes") != @offsetOf(public.FileChangeRecord, "before_bytes") or
        @offsetOf(internal_file_change.Record, "after_bytes") != @offsetOf(public.FileChangeRecord, "after_bytes") or
        @offsetOf(internal_file_change.Record, "unified_diff") != @offsetOf(public.FileChangeRecord, "unified_diff") or
        @offsetOf(internal_file_change.Record, "diff_complete") != @offsetOf(public.FileChangeRecord, "diff_complete"))
        @compileError("AgentCore FileChangeRecord internal/public layout drift; update the explicit ABI adapter");
}

/// Map an internal event to the frozen ABI v1 event set. Returning null is an
/// explicit decision that an internal-only event does not cross this ABI.
/// The exhaustive switch makes future CoreEvent additions a compile failure
/// here instead of an accidental public wire change. Most events borrow the
/// internal value; `arena` holds what a projection must build (the prompt
/// manifest's hex digests) until the synchronous callback returns.
pub fn event(arena: std.mem.Allocator, value: InternalEvent) error{OutOfMemory}!?public.CoreEvent {
    return eventWithFlags(arena, value, 0);
}

pub fn eventWithFlags(arena: std.mem.Allocator, value: InternalEvent, flags: u64) error{OutOfMemory}!?public.CoreEvent {
    return switch (value) {
        .text_chunk => |v| .{ .text_chunk = v },
        .thinking_chunk => |v| .{ .thinking_chunk = v },
        .tool_start => |v| .{ .tool_start = .{ .id = v.id, .name = v.name, .input = v.input } },
        .tool_progress => |v| .{ .tool_progress = .{ .id = v.id, .text = v.text } },
        .progress => |v| .{ .progress = .{
            .turn = v.turn,
            .tool_name = v.tool_name,
            .tool_input = v.tool_input,
            .tool_calls = v.tool_calls,
        } },
        .tool_result => |v| .{
            .tool_result = .{
                .id = v.id,
                .name = v.name,
                .input = v.input,
                .content = v.content,
                .is_error = v.is_error,
                .elapsed_ms = v.elapsed_ms,
                // Internal and public DTOs intentionally have identical frozen
                // field layouts but live in separate modules. The slice is
                // borrowed for the synchronous event call; no allocation or UI
                // policy is introduced at this ABI adapter boundary.
                .file_refs = if (v.file_refs) |refs| @ptrCast(refs) else null,
            },
        },
        .file_changes => |v| .{
            .file_changes = .{
                .id = v.id,
                .name = v.name,
                // The Core owns these records until the synchronous callback
                // returns. The compile-time assertions above make this borrowed
                // zero-copy projection fail closed on any DTO layout drift.
                .changes = @ptrCast(v.changes),
                .overflow = v.overflow,
                .lost = v.lost,
            },
        },
        .usage => |v| .{ .usage = .{
            .input_tokens = v.input_tokens,
            .output_tokens = v.output_tokens,
            .cache_read_input_tokens = v.cache_read_input_tokens,
            .cache_creation_input_tokens = v.cache_creation_input_tokens,
        } },
        .context_warning => |v| .{ .context_warning = .{
            .current_tokens = v.current_tokens,
            .warning_threshold = v.warning_threshold,
            .auto_compact_threshold = v.auto_compact_threshold,
            .blocking_limit = v.blocking_limit,
            .level = v.level,
        } },
        .auto_compact => |v| .{ .auto_compact = .{
            .dropped = v.dropped,
            .kept = v.kept,
            .before_tokens = v.before_tokens,
            .after_tokens = v.after_tokens,
            .cause = v.cause,
        } },
        .retry_notice => |v| .{ .retry_notice = .{
            .attempt = v.attempt,
            .next_attempt = v.next_attempt,
            .max = v.max,
            .delay_ms = v.delay_ms,
            .outage_elapsed_ms = v.outage_elapsed_ms,
            .retracted_visible_output = v.retracted_visible_output,
            .reason = projectRetryReason(v.reason),
        } },
        .wait_notice => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) .{ .wait_notice = .{
            .seq = v.seq,
            .active = v.active,
            .kind = projectWaitNoticeKind(v.kind),
            .elapsed_ms = v.elapsed_ms,
            .remaining_delay_ms = v.remaining_delay_ms,
            .attempt = v.attempt,
            .max = v.max,
            .reason = if (v.reason) |r| projectRetryReason(r) else null,
            .leave_recovery_note = v.leave_recovery_note,
            .outage_elapsed_ms = v.outage_elapsed_ms,
        } } else null,
        .retry_attempt => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) .{ .retry_attempt = .{
            .attempt = v.attempt,
            .max = v.max,
            .outage_elapsed_ms = v.outage_elapsed_ms,
            .reason = projectRetryReason(v.reason),
        } } else null,
        .input_adopted => |v| .{ .input_adopted = .{
            .input_id = v.input_id,
            .sequence = v.sequence,
            .turn = v.turn,
        } },
        .output_segment_begin => |v| .{ .output_segment_begin = .{
            .index = v.index,
            .turn = v.turn,
            .group = v.group,
        } },
        .output_segment_end => |v| .{ .output_segment_end = .{
            .index = v.index,
            .turn = v.turn,
            .group = v.group,
            .disposition = switch (v.disposition) {
                .commentary => .commentary,
                .final => .final,
                .continued => .continued,
                .partial => .partial,
                .discarded => .discarded,
            },
            .bytes = v.bytes,
        } },
        .thinking_discarded => |v| .{ .thinking_discarded = .{
            .index = v.index,
            .turn = v.turn,
            .group = v.group,
            .bytes = v.bytes,
        } },
        .stream_done => .stream_done,
        .notification => |notice| .{ .notification = .{ .message = notice.message } },
        .prompt_manifest => |manifest| .{ .prompt_manifest = try promptManifest(arena, manifest) },
        .goal_updated => |goal| .{ .goal_updated = .{
            .id = &goal.id,
            .objective = goal.objective,
            .status = switch (goal.status) {
                .active => .active,
                .paused => .paused,
                .blocked => .blocked,
                .usage_limited => .usage_limited,
                .budget_limited => .budget_limited,
                .complete => .complete,
            },
            .token_budget = goal.token_budget,
            .tokens_used = goal.tokens_used,
            .time_used_ms = goal.time_used_ms,
            .created_at_ms = goal.created_at_ms,
            .updated_at_ms = goal.updated_at_ms,
        } },

        .diag_turn_begin => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_turn_begin, v) else null,
        .diag_turn_end => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_turn_end, v) else null,
        .diag_model_request => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_model_request, v) else null,
        .diag_compact_request => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_compact_request, v) else null,
        .diag_compact_begin => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_compact_begin, v) else null,
        .diag_compact_end => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_compact_end, v) else null,
        .diag_tool_stage => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_tool_stage, v) else null,
        .diag_breaker_tripped => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_breaker_tripped, v) else null,
        .diag_cache_break => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_cache_break, v) else null,
        .diag_continuation => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_continuation, v) else null,
        .diag_run_end => |v| if ((flags & wire.CALLBACK_FLAG_DIAGNOSTIC_EVENTS) != 0) copyEventPayload(.diag_run_end, v) else null,
        .context_projection => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) copyEventPayload(.context_projection, v) else null,
        .policy_decision => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) copyEventPayload(.policy_decision, v) else null,
        .environment_fault => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) copyEventPayload(.environment_fault, v) else null,
        .ui_request_pending => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) copyEventPayload(.ui_request_pending, v) else null,
        .set_current_tool => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) copyEventPayload(.set_current_tool, v) else null,
        .stream_begin => if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) .{ .stream_begin = null } else null,
        .clear_current_tool => if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) .{ .clear_current_tool = null } else null,
        .ui_request_resolved => if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) .{ .ui_request_resolved = null } else null,
        .config_changed => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) == 0) null else switch (v) {
            .mode => |mode| .{ .config_changed = .{ .mode = @tagName(mode) } },
            else => null,
        },
        .session_lifecycle => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) == 0) null else .{ .session_lifecycle = switch (v) {
            .created => |id| .{ .created = id },
            .closed => |id| .{ .closed = id },
        } },
        .agent_lifecycle => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) == 0) null else .{ .agent_lifecycle = switch (v) {
            .spawned => |agent| .{ .spawned = .{ .id = agent.id, .agent_type = agent.agent_type, .desc = agent.desc, .foreground = agent.foreground } },
            .status => |agent| .{ .status = .{ .id = agent.id, .state = agent.state, .turns = agent.turns, .tool_calls = agent.tool_calls } },
            .done => |agent| .{ .done = .{ .id = agent.id, .state = agent.state, .turns = agent.turns, .tool_calls = agent.tool_calls, .tokens = agent.tokens } },
        } },
        .tasks_changed => |v| if ((flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) == 0) null else .{ .tasks_changed = switch (v) {
            .invalidated => .invalidated,
            .task => |task| .{ .task = .{ .id = task.id, .state = task.state, .claimed_by = task.claimed_by } },
        } },
    };
}

fn projectWaitNoticeKind(kind: core.protocol.ui_event.WaitNoticeKind) public.WaitNoticeKind {
    return switch (kind) {
        .waiting_head => .waiting_head,
        .retrying_head_timeout => .retrying_head_timeout,
        .waiting_body => .waiting_body,
        .@"unreachable" => .@"unreachable",
        .connection_dropped => .connection_dropped,
        .service_busy => .service_busy,
    };
}

fn projectRetryReason(reason: core.protocol.ui_event.RetryReason) public.RetryReason {
    return switch (reason) {
        .connection_failed => .connection_failed,
        .dns_failed => .dns_failed,
        .head_timeout => .head_timeout,
        .tls_failed => .tls_failed,
        .rate_limited => .rate_limited,
        .overloaded => .overloaded,
        .server_error => .server_error,
        .stream_interrupted => .stream_interrupted,
    };
}

fn copyEventPayload(comptime tag: std.meta.Tag(public.CoreEvent), value: anytype) public.CoreEvent {
    const Payload = @FieldType(public.CoreEvent, @tagName(tag));
    comptime {
        if (std.meta.fields(Payload).len != std.meta.fields(@TypeOf(value)).len)
            @compileError("event payload fields changed; update the public projection");
    }
    var payload: Payload = undefined;
    inline for (std.meta.fields(Payload)) |field| @field(payload, field.name) = @field(value, field.name);
    return @unionInit(public.CoreEvent, @tagName(tag), payload);
}

fn promptManifest(arena: std.mem.Allocator, manifest: core.prompt_sections.Manifest) error{OutOfMemory}!public.PromptManifest {
    const sections = try arena.alloc(public.PromptManifestSection, manifest.entries.len);
    for (manifest.entries, sections) |entry, *section| section.* = .{
        .id = entry.id,
        .order = entry.order,
        .origin = switch (entry.origin) {
            .kernel => .kernel,
            .host => .host,
        },
        .class = switch (entry.class) {
            .locked => .locked,
            .replaceable => .replaceable,
            .removable => .removable,
            .generated => .generated,
        },
        .sha256 = try arena.dupe(u8, &std.fmt.bytesToHex(entry.sha256, .lower)),
    };
    return .{
        .sha256 = try arena.dupe(u8, &std.fmt.bytesToHex(manifest.sha256, .lower)),
        .sections = sections,
    };
}

fn writeJsonString(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    value: []const u8,
) !void {
    // Normalize bytes before handing them to the JSON writer. Zig 0.16's
    // `encodeJsonString` escapes JSON syntax but preserves malformed UTF-8;
    // passing a byte slice through `Stringify.value` can also serialize it as
    // an array of integers. The ABI contract requires a valid JSON string.
    const repaired = repairUtf8(allocator, value) catch return error.OutOfMemory;
    defer allocator.free(repaired);
    std.json.Stringify.encodeJsonString(repaired, .{}, writer) catch return error.OutOfMemory;
}

fn writeAskQuestion(
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    question: public.AskQuestion,
) !void {
    try writer.writeAll("{\"question\":");
    try writeJsonString(allocator, writer, question.question);
    try writer.writeAll(",\"header\":");
    try writeJsonString(allocator, writer, question.header);
    try writer.writeAll(",\"multi\":");
    try writer.writeAll(if (question.multi) "true" else "false");
    try writer.writeAll(",\"options\":[");
    for (question.options, 0..) |option, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"label\":");
        try writeJsonString(allocator, writer, option.label);
        try writer.writeAll(",\"description\":");
        try writeJsonString(allocator, writer, option.description);
        try writer.writeAll(",\"preview\":");
        try writeJsonString(allocator, writer, option.preview);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
}

/// Serialize the internal UI request through the public ABI v1 DTO rather than
/// relying on the internal union's incidental JSON representation.
pub fn encodeUiRequest(allocator: std.mem.Allocator, request: *const InternalUiRequest) ![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const mapped: public.UiRequest = switch (request.*) {
        .ask_question => |questions| blk: {
            const out = try a.alloc(public.AskQuestion, questions.len);
            for (questions, out) |question, *dest| {
                if (question.options.len == 0) return error.InvalidUiRequest;
                const options = try a.alloc(public.AskOption, question.options.len);
                for (question.options, options) |option, *option_dest| {
                    option_dest.* = .{
                        .label = option.label,
                        .description = option.description,
                        .preview = option.preview,
                    };
                }
                dest.* = .{
                    .question = question.question,
                    .header = question.header,
                    .multi = question.multi,
                    .options = options,
                };
            }
            break :blk .{ .ask_question = out };
        },
        // Revision 6 Permission is encoded by session_permission.zig because
        // it requires Session/Run/request/generation identities unavailable
        // in this presentation-only Core request.
        .permission, .custom => return error.UnsupportedUiRequest,
    };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try output.writer.writeAll("{\"ask_question\":[");
    for (mapped.ask_question, 0..) |question, index| {
        if (index != 0) try output.writer.writeByte(',');
        try writeAskQuestion(allocator, &output.writer, question);
    }
    try output.writer.writeAll("]}");
    return output.toOwnedSlice() catch return error.OutOfMemory;
}

/// Validate Host response JSON with the public SDK schema, enforce request /
/// response pairing, then copy owned data into the core response allocator.
pub fn decodeUiResponse(
    allocator: std.mem.Allocator,
    request: *const InternalUiRequest,
    encoded: []const u8,
    out: *InternalUiResponse,
) !void {
    var parsed = try public.decodeUiResponse(allocator, encoded);
    defer parsed.deinit();

    switch (request.*) {
        .ask_question => |questions| switch (parsed.value) {
            .answers => |answers| {
                if (answers.len != questions.len) return error.InvalidUiResponse;
                const copied = try allocator.alloc([]const u8, answers.len);
                var copied_count: usize = 0;
                errdefer {
                    for (copied[0..copied_count]) |answer| allocator.free(@constCast(answer));
                    allocator.free(copied);
                }
                for (questions, answers, copied) |question, answer, *dest| {
                    if (question.options.len == 0) return error.InvalidUiResponse;
                    if (question.multi) {
                        if (answer.values.len == 0 or answer.values.len > public.MAX_ANSWER_VALUES_PER_QUESTION_V1)
                            return error.InvalidUiResponse;
                    } else if (answer.values.len != 1) {
                        return error.InvalidUiResponse;
                    }
                    dest.* = try std.mem.join(allocator, ", ", answer.values);
                    copied_count += 1;
                }
                out.* = .{ .answers = copied };
            },
            else => return error.InvalidUiResponse,
        },
        .permission, .custom => return error.UnsupportedUiRequest,
    }
}

test "internal-only events are explicitly excluded from ABI v1" {
    try std.testing.expect((try event(std.testing.allocator, .stream_begin)) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .set_current_tool = .{ .name = "Read" } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .clear_current_tool)) == null);
    const trace_id = [_]u8{0} ** 12;
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_turn_begin = .{ .trace_id = trace_id, .depth = 0, .turn = 1 } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_turn_end = .{ .trace_id = trace_id, .depth = 0, .turn = 1, .tool_calls = 0 } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_model_request = .{ .trace_id = trace_id, .depth = 0, .turn = 1, .attempt = 1, .elapsed_ms = 2, .outcome = "ok" } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_compact_request = .{ .trace_id = trace_id, .depth = 0, .turn = 1, .elapsed_ms = 2, .outcome = "success", .cause = "threshold" } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_tool_stage = .{ .trace_id = trace_id, .depth = 0, .turn = 1, .tool_calls = 2, .elapsed_ms = 3 } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_breaker_tripped = .{ .trace_id = trace_id, .depth = 0, .same_err_count = 1 } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_cache_break = .{ .trace_id = trace_id, .depth = 0, .cache_read = 1, .cache_creation = 2 } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_continuation = .{ .trace_id = trace_id, .depth = 0, .n = 1, .max = 2 } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .context_projection = .{
        .kind = "large_tool_result_truncation",
        .changed_items = 1,
        .bytes_before = 1024,
        .bytes_after = 512,
        .active_messages = 3,
        .cause = "threshold",
    } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .policy_decision = .{ .trace_id = trace_id, .depth = 0, .id = "tool-id", .tool = "Bash", .decision = "deny", .source = "settings", .allowed = false } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .diag_run_end = .{ .trace_id = trace_id, .depth = 0, .turns = 1, .tool_calls = 0, .stop_reason_name = "end_turn" } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .config_changed = .{ .model = "x" } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .session_lifecycle = .{ .created = "s" } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .agent_lifecycle = .{ .status = .{
        .id = "a",
        .state = "running",
        .turns = 1,
        .tool_calls = 2,
    } } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .tasks_changed = .{ .invalidated = {} } })) == null);
    try std.testing.expect((try event(std.testing.allocator, .{ .ui_request_pending = .{ .tool_use_id = "t", .request_json = "{}" } })) == null);
}

test "custom UI requests are not part of ABI v1" {
    const custom = InternalUiRequest{ .custom = .{ .kind = "example", .payload_json = "{}" } };
    try std.testing.expectError(error.UnsupportedUiRequest, encodeUiRequest(std.testing.allocator, &custom));
    var out: InternalUiResponse = undefined;
    try std.testing.expectError(
        error.UnsupportedUiRequest,
        decodeUiResponse(std.testing.allocator, &custom, "{\"answers\":[]}", &out),
    );
}

test "AskQuestion response validation preserves value boundaries until core projection" {
    const options = [_]core.tool_context.AskOption{.{
        .label = "Known",
        .description = "Catalog option",
    }};
    const multi_questions = [_]core.tool_context.AskQuestion{.{
        .question = "Choose or explain",
        .header = "Choice",
        .multi = true,
        .options = &options,
    }};
    const multi_request = InternalUiRequest{ .ask_question = &multi_questions };
    var out: InternalUiResponse = undefined;
    try decodeUiResponse(
        std.testing.allocator,
        &multi_request,
        "{\"answers\":[{\"values\":[\"Known\",\"free text\"]}]}",
        &out,
    );
    switch (out) {
        .answers => |answers| {
            defer {
                for (answers) |answer| std.testing.allocator.free(@constCast(answer));
                std.testing.allocator.free(@constCast(answers));
            }
            try std.testing.expectEqualStrings("Known, free text", answers[0]);
        },
        else => return error.UnexpectedUiResponse,
    }

    try std.testing.expectError(
        error.InvalidUiResponse,
        decodeUiResponse(
            std.testing.allocator,
            &multi_request,
            "{\"answers\":[{\"values\":[]}]}",
            &out,
        ),
    );

    const single_questions = [_]core.tool_context.AskQuestion{.{
        .question = "One",
        .header = "One",
        .multi = false,
        .options = &options,
    }};
    const single_request = InternalUiRequest{ .ask_question = &single_questions };
    try std.testing.expectError(
        error.InvalidUiResponse,
        decodeUiResponse(
            std.testing.allocator,
            &single_request,
            "{\"answers\":[{\"values\":[\"one\",\"two\"]}]}",
            &out,
        ),
    );

    const no_options_questions = [_]core.tool_context.AskQuestion{.{
        .question = "Impossible",
        .header = "None",
        .multi = true,
        .options = &.{},
    }};
    const no_options_request = InternalUiRequest{ .ask_question = &no_options_questions };
    try std.testing.expectError(
        error.InvalidUiResponse,
        decodeUiResponse(
            std.testing.allocator,
            &no_options_request,
            "{\"answers\":[{\"values\":[\"free text\"]}]}",
            &out,
        ),
    );
    try std.testing.expectError(
        error.InvalidUiRequest,
        encodeUiRequest(std.testing.allocator, &no_options_request),
    );
}

test "AskQuestion encoding repairs malformed UTF-8 at the ABI boundary" {
    const malformed_question = [_]u8{ 'w', 0xE2, 0x28, 0xA1 };
    const malformed_label = [_]u8{ 'l', 0x80 };
    const malformed_description = [_]u8{ 'd', 0xC3 };
    const options = [_]core.tool_context.AskOption{.{
        .label = malformed_label[0..],
        .description = malformed_description[0..],
    }};
    const questions = [_]core.tool_context.AskQuestion{.{
        .question = malformed_question[0..],
        .header = "Header",
        .multi = false,
        .options = options[0..],
    }};
    const request = InternalUiRequest{ .ask_question = questions[0..] };
    const encoded = try encodeUiRequest(std.testing.allocator, &request);
    defer std.testing.allocator.free(encoded);

    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, encoded, "\xEF\xBF\xBD"));
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        encoded,
        .{},
    );
    defer parsed.deinit();

    var decoded = try public.decodeUiRequest(std.testing.allocator, encoded);
    defer decoded.deinit();
    switch (decoded.value) {
        .ask_question => |decoded_questions| {
            try std.testing.expectEqualStrings("w�(�", decoded_questions[0].question);
            try std.testing.expectEqualStrings("l�", decoded_questions[0].options[0].label);
            try std.testing.expectEqualStrings("d�", decoded_questions[0].options[0].description);
        },
        else => return error.UnexpectedUiResponse,
    }
}
