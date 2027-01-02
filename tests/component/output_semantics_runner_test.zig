//! L2: a real `agent_loop.run` classifies its visible output.
//!
//! Requirement: `doc/history/inbound/AGENT_OUTPUT_SEMANTICS_ISSUE.md`. The gap it
//! records is that a consumer seeing only `text_chunk` + `stream_done` cannot
//! tell an intermediate note from the answer, cannot join a max-token
//! continuation back into one result, and cannot tell a rolled-back fragment
//! from real output. Each test below drives the loop through one of those exact
//! shapes and asserts the loop states the answer instead of the consumer
//! guessing it.

const std = @import("std");
const harness = @import("harness");
const cc = @import("test_runner");
const core = @import("test_core");

const output_semantics = core.output_semantics;
const Disposition = output_semantics.Disposition;

fn textSseAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    text: []const u8,
    stop_reason: []const u8,
) ![]u8 {
    var escaped: std.Io.Writer.Allocating = .init(allocator);
    defer escaped.deinit();
    try std.json.Stringify.encodeJsonString(text, .{}, &escaped.writer);
    const encoded = try escaped.toOwnedSlice();
    defer allocator.free(encoded);
    return std.fmt.allocPrint(
        allocator,
        "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"{s}\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"text\",\"text\":\"\"}}}}\n\n" ++
            "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"text_delta\",\"text\":{s}}}}}\n\n" ++
            "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
            "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"{s}\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
            "data: {{\"type\":\"message_stop\"}}\n\n",
        .{ id, encoded, stop_reason },
    );
}

/// Collects the segment protocol exactly as an out-of-process consumer would:
/// buffer `text_chunk` into the open segment, then act on the disposition.
const SegmentCapture = struct {
    allocator: std.mem.Allocator,
    open: ?u32 = null,
    buffer: std.ArrayList(u8) = .empty,
    closed: std.ArrayList(Closed) = .empty,
    unbalanced: bool = false,
    thinking_bytes: usize = 0,

    const Closed = struct {
        index: u32,
        turn: u32,
        group: u32,
        disposition: Disposition,
        bytes: u64,
        text: []u8,
    };

    fn deinit(self: *SegmentCapture) void {
        self.buffer.deinit(self.allocator);
        for (self.closed.items) |c| self.allocator.free(c.text);
        self.closed.deinit(self.allocator);
    }

    fn emit(ctx: *anyopaque, _: core.session_id.SessionId, ev: core.ui_event.CoreEvent) void {
        const self: *SegmentCapture = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .output_segment_begin => |b| {
                if (self.open != null) self.unbalanced = true;
                self.open = b.index;
                self.buffer.clearRetainingCapacity();
            },
            .text_chunk => |t| {
                if (self.open == null) {
                    self.unbalanced = true;
                    return;
                }
                self.buffer.appendSlice(self.allocator, t) catch {};
            },
            // Thinking is never part of a visible segment and must never reach
            // a result. Counted so the test can assert it stayed separate.
            .thinking_chunk => |t| self.thinking_bytes += t.len,
            .output_segment_end => |e| {
                if (self.open == null or self.open.? != e.index) self.unbalanced = true;
                self.open = null;
                const text = self.allocator.dupe(u8, self.buffer.items) catch return;
                self.closed.append(self.allocator, .{
                    .index = e.index,
                    .turn = e.turn,
                    .group = e.group,
                    .disposition = e.disposition,
                    .bytes = e.bytes,
                    .text = text,
                }) catch self.allocator.free(text);
                self.buffer.clearRetainingCapacity();
            },
            else => {},
        }
    }

    fn poll(_: *anyopaque, _: core.session_id.SessionId) ?core.ui_event.UiEvent {
        return null;
    }

    fn backend(self: *SegmentCapture) core.ui_backend.UiBackend {
        return .{ .ctx = @ptrCast(self), .emit = emit, .poll = poll, .supports_async_wait_notice = false };
    }

    /// The result an out-of-process consumer would assemble from the protocol
    /// alone, without reading the Conversation.
    fn assembledFinal(self: *const SegmentCapture, out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        for (self.closed.items) |c| {
            if (c.disposition.contributesToFinal()) try out.appendSlice(allocator, c.text);
            // A group that ends in anything else was never an answer.
            if (c.disposition == .commentary or c.disposition == .partial) out.clearRetainingCapacity();
        }
    }
};

const Scenario = struct {
    capture: SegmentCapture,
    ledger: output_semantics.Ledger,
    result: core.agent_loop.RunResult,

    fn deinit(self: *Scenario) void {
        self.capture.deinit();
        self.ledger.deinit();
    }
};

fn runCassette(
    allocator: std.mem.Allocator,
    responses: []const []const u8,
    root: []const u8,
    abort: ?*core.util_abort.AbortSignal,
    max_stream_turn_retries: u8,
) !Scenario {
    return runCassetteRouted(allocator, responses, root, abort, max_stream_turn_retries, null);
}

/// `required_first_tool` 非 null → 给该内置工具打 required_first 激活路由
/// (无参数对:任一次成功调用即满足),复现 required_first 门与输出段协议的交互。
fn runCassetteRouted(
    allocator: std.mem.Allocator,
    responses: []const []const u8,
    root: []const u8,
    abort: ?*core.util_abort.AbortSignal,
    max_stream_turn_retries: u8,
    required_first_tool: ?[]const u8,
) !Scenario {
    var server = try harness.MockServer.startCassette(responses, 0);
    defer server.stop();
    const url = try server.urlOwned(allocator);
    defer allocator.free(url);

    var io_runtime = @import("platform").signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    var client = core.client_mod.Client.initWithBaseUrl(allocator, io_runtime.io(), "key", "model", url);
    defer client.deinit();

    var conversation = core.conversation.Conversation.init(allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "do the work");

    var permission = core.permission.createContext(.bypass_permissions, allocator);
    permission.no_interactive_prompt = true;
    const defs = try core.tools.toToolDefinitions(allocator);
    defer allocator.free(defs);
    if (required_first_tool) |tool_name| {
        for (defs) |*d| {
            if (std.mem.eql(u8, d.name, tool_name)) d.model_activation = .{ .mode = .required_first };
        }
    }

    var capture = SegmentCapture{ .allocator = allocator };
    errdefer capture.deinit();
    var ledger = output_semantics.Ledger.init(allocator);
    errdefer ledger.deinit();
    const backend = capture.backend();

    const result = try core.agent_loop.run(
        &conversation,
        client.provider(),
        defs,
        &permission,
        .{
            .max_turns = 8,
            .abort = abort,
            .output_ledger = &ledger,
            .cwd_abs = root,
            .home_dir = root,
            .max_stream_turn_retries = max_stream_turn_retries,
            .auto_compact_threshold = std.math.maxInt(usize),
        },
        &backend,
        allocator,
    );
    return .{ .capture = capture, .ledger = ledger, .result = result };
}

fn tmpRoot(dir: *std.testing.TmpDir, buf: *[std.fs.max_path_bytes]u8) ![]const u8 {
    return harness.normalizeSlashes(buf[0..try dir.dir.realPath(std.testing.io, buf)]);
}

test "L2 输出语义:max_tokens 续写的多段合成一个 final" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const cut = try textSseAlloc(a, "m1", "first half ", "max_tokens");
    defer a.free(cut);
    const rest = try textSseAlloc(a, "m2", "second half", "end_turn");
    defer a.free(rest);

    var scenario = try runCassette(a, &.{ cut, rest }, root, null, 2);
    defer scenario.deinit();

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, scenario.result.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), scenario.capture.closed.items.len);

    const cut_seg = scenario.capture.closed.items[0];
    const final_seg = scenario.capture.closed.items[1];
    try std.testing.expectEqual(Disposition.continued, cut_seg.disposition);
    try std.testing.expectEqual(Disposition.final, final_seg.disposition);
    // One logical output ⇒ one group; `stream_done` fired twice and meant
    // nothing about completion.
    try std.testing.expectEqual(cut_seg.group, final_seg.group);

    try std.testing.expectEqualStrings("first half second half", scenario.ledger.finalText().?);

    var assembled: std.ArrayList(u8) = .empty;
    defer assembled.deinit(a);
    try scenario.capture.assembledFinal(&assembled, a);
    try std.testing.expectEqualStrings("first half second half", assembled.items);

    // issue #269: the seamless text is the only thing a result reader sees, so
    // the continuation is counted on the RunResult and carried to `--json`.
    try std.testing.expectEqual(@as(u32, 1), scenario.result.continuations);
    const usage = cc.app_module.UsageTotals{};
    const line = try cc.repl_headless.buildResultLine(a, scenario.ledger.finalText().?, "final", null, null, &.{}, scenario.result, &usage, "m");
    defer a.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("continuations").?.integer);
    try std.testing.expectEqualStrings("end_turn", parsed.value.object.get("stop_reason").?.string);
}

test "L2 输出语义:没有续写的 Run 结果行 continuations 为 0" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmpRoot(&tmp, &root_buf);

    const whole = try textSseAlloc(a, "m1", "whole answer", "end_turn");
    defer a.free(whole);
    var scenario = try runCassette(a, &.{whole}, root, null, 0);
    defer scenario.deinit();

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, scenario.result.stop_reason);
    try std.testing.expectEqual(@as(u32, 0), scenario.result.continuations);
    const usage = cc.app_module.UsageTotals{};
    const line = try cc.repl_headless.buildResultLine(a, "whole answer", "final", null, null, &.{}, scenario.result, &usage, "m");
    defer a.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("continuations").?.integer);
}

test "L2 输出语义:headless 结果行按 core 的定性给 text_kind" {
    const a = std.testing.allocator;
    var ledger = output_semantics.Ledger.init(a);
    defer ledger.deinit();

    // No output yet.
    try std.testing.expectEqualStrings("none", cc.repl_headless.projectRunText(&ledger).kind);

    ledger.record(.{ .index = 0, .turn = 1, .group = 0, .disposition = .partial, .bytes = 4 }, "frag");
    const partial = cc.repl_headless.projectRunText(&ledger);
    try std.testing.expectEqualStrings("partial", partial.kind);
    try std.testing.expectEqualStrings("frag", partial.text.?);

    ledger.record(.{ .index = 1, .turn = 2, .group = 1, .disposition = .final, .bytes = 6 }, "answer");
    const final = cc.repl_headless.projectRunText(&ledger);
    try std.testing.expectEqualStrings("final", final.kind);
    try std.testing.expectEqualStrings("answer", final.text.?);

    const usage = cc.app_module.UsageTotals{};
    const line = try cc.repl_headless.buildResultLine(
        a,
        final.text.?,
        final.kind,
        null,
        null,
        &.{},
        .{ .stop_reason = .end_turn, .turns = 2, .tool_calls = 0 },
        &usage,
        "m",
    );
    defer a.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, std.mem.trimEnd(u8, line, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("final", parsed.value.object.get("text_kind").?.string);
    try std.testing.expectEqualStrings("answer", parsed.value.object.get("text").?.string);
}
