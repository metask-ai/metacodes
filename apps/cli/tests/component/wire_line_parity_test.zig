const std = @import("std");
const abi = @import("agentcore-abi");
const cc = @import("cc");
const internal = @import("metacodes-internal");
const wire = internal.core.protocol.wire;
const CoreEvent = internal.core.protocol.ui_event.CoreEvent;

fn viaAbi(a: std.mem.Allocator, run_id: u64, event: CoreEvent) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const public_event = (try abi.protocol_v1.event(arena_state.allocator(), event)) orelse return error.NotProjected;
    const json = try std.json.Stringify.valueAlloc(a, public_event, .{});
    defer a.free(json);
    return cc.wire_line.fromAbiEvent(a, run_id, json);
}

test "L2 wire lines: every event the ABI and the wire share reaches a web or daemon client as the same bytes" {
    const a = std.testing.allocator;
    var objective = "ship the switch".*;
    const goal: internal.core.goal.Goal = .{ .id = "0123456789abcdef01234567".*, .objective = &objective, .status = .active, .token_budget = 1000, .tokens_used = 10, .time_used_ms = 20, .created_at_ms = 1, .updated_at_ms = 2 };
    const samples = [_]CoreEvent{
        .{ .text_chunk = "hello \"world\"\n" },
        .{ .thinking_chunk = "pondering" },
        .{ .tool_start = .{ .id = "t1", .name = "Bash", .input = "{\"command\":\"ls\"}" } },
        .{ .tool_result = .{ .id = "t1", .name = "Bash", .input = "{}", .content = "a\nb", .is_error = false, .elapsed_ms = 12 } },
        .{ .tool_progress = .{ .id = "t1", .text = "50%" } },
        .{ .progress = .{ .turn = 2, .tool_name = "Read", .tool_input = "{}", .tool_calls = 3 } },
        .{ .retry_notice = .{ .attempt = 1, .max = 3, .delay_ms = 500 } },
        .{ .context_warning = .{ .current_tokens = 1, .warning_threshold = 2, .auto_compact_threshold = 3, .blocking_limit = 4, .level = "warning" } },
        .{ .auto_compact = .{ .dropped = 4, .kept = 2, .before_tokens = 100, .after_tokens = 40 } },
        .{ .input_adopted = .{ .input_id = 1, .sequence = 1, .turn = 1 } },
        .{ .thinking_discarded = .{ .index = 0, .turn = 1, .group = 0, .bytes = 9 } },
        .{ .output_segment_begin = .{ .index = 0, .turn = 1, .group = 0 } },
        .{ .output_segment_end = .{ .index = 0, .turn = 1, .group = 0, .disposition = .commentary, .bytes = 5 } },
        .{ .goal_updated = &goal },
        .{ .usage = .{ .input_tokens = 7, .output_tokens = 3, .cache_read_input_tokens = 1, .cache_creation_input_tokens = 2 } },
    };
    var differs: usize = 0;
    for (samples) |event| {
        const expected = try wire.writeRunEvent(a, .{ .run_id = 5 }, event);
        defer a.free(expected);
        const actual = try viaAbi(a, 5, event);
        defer a.free(actual);
        if (!std.mem.eql(u8, expected, actual)) {
            std.debug.print("\n{s}\n  wire: {s}\n  abi:  {s}\n", .{ @tagName(event), expected, actual });
            differs += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), differs);
}

test "L2 web wire lines: local configuration and session events match native bytes inside and outside a run" {
    const shared = @import("metacodes-base").wire_v1;
    const a = std.testing.allocator;
    const events = [_]shared.JournalEvent{
        .{ .session_lifecycle = .{ .created = "session" } },
        .{ .config_changed = .{ .model = "m\"1" } },
        .{ .config_changed = .{ .reasoning = null } },
        .{ .config_changed = .{ .mode = .accept_edits } },
        .{ .config_changed = .{ .dirs = "目录/\xff" } },
        .{ .config_changed = .{ .route = .{ .provider_id = "p", .channel_id = "c", .protocol = "test", .request_model_id = "m", .offer_id = "o", .scope = "session" } } },
        .{ .text_chunk = "a\nb" },
        .stream_done,
        .{ .session_lifecycle = .{ .closed = "session" } },
    };
    for (events) |event| {
        const native: CoreEvent = switch (event) {
            inline else => |value, tag| @unionInit(CoreEvent, @tagName(tag), value),
        };
        for ([_]?wire.RunContext{ null, .{ .run_id = 3 }, .{ .run_id = 7, .trace_id = "trace" } }) |context| {
            const expected = if (context) |run| try wire.writeRunEvent(a, run, native) else try wire.writeEvent(a, native);
            defer a.free(expected);
            const actual = try shared.writeJournalEvent(a, context, event);
            defer a.free(actual);
            try std.testing.expectEqualStrings(expected, actual);
        }
    }
}
