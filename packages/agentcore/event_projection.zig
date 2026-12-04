//! AgentCore-only fork event projection and A1 final-text reconstruction.
//!
//! The child still runs at its true agent depth. This adapter decides which
//! semantic events reach the outer ABI Run and independently reconstructs the
//! final answer from closed response segments and public tool boundaries.

const std = @import("std");
const sync = @import("platform").sync;
const core = @import("core_imports.zig");

const CoreEvent = core.protocol.ui_event.CoreEvent;
const UiBackend = core.protocol.ui_backend.UiBackend;
const UiEvent = core.protocol.ui_event.UiEvent;
const SessionId = core.session_id.SessionId;

pub const Mode = enum {
    external_run_root,
    model_tool,
};

/// Whether the model's tool call `name`/`input` is the call the permission
/// path asks about: the call itself, or the tool a `CallTool` call names
/// (agent_loop admits `CallTool` as its target).
pub fn isToolCall(
    allocator: std.mem.Allocator,
    id: []const u8,
    name: []const u8,
    input: []const u8,
    asked_name: []const u8,
    asked_input: []const u8,
) error{OutOfMemory}!bool {
    var call_name = name;
    var call_input = input;
    if (core.call_tool.resolve(.{ .id = id, .name = name, .input = input })) |resolution| switch (resolution) {
        .call => |unwrapped| {
            call_name = unwrapped.name;
            call_input = unwrapped.input;
        },
        .invalid => return false,
    };
    if (!std.mem.eql(u8, call_name, asked_name)) return false;
    return core.tool_args.sameArgs(allocator, call_input, asked_input);
}

pub const Projector = struct {
    const ToolAttempt = struct {
        id: []u8,
        name: []u8,
        input: []u8,

        fn deinit(self: ToolAttempt, allocator: std.mem.Allocator) void {
            allocator.free(self.id);
            allocator.free(self.name);
            allocator.free(self.input);
        }
    };

    allocator: std.mem.Allocator,
    mode: Mode,
    downstream: *const UiBackend,
    mutex: sync.Mutex = .{},
    current_segment: std.ArrayList(u8) = .empty,
    closed_segments: std.ArrayList(u8) = .empty,
    tool_attempts: std.ArrayList(ToolAttempt) = .empty,
    reconstruction_error: ?anyerror = null,

    pub fn init(
        allocator: std.mem.Allocator,
        mode: Mode,
        downstream: *const UiBackend,
    ) Projector {
        return .{
            .allocator = allocator,
            .mode = mode,
            .downstream = downstream,
        };
    }

    pub fn deinit(self: *Projector) void {
        self.mutex.lock();
        self.current_segment.deinit(self.allocator);
        self.closed_segments.deinit(self.allocator);
        for (self.tool_attempts.items) |attempt| attempt.deinit(self.allocator);
        self.tool_attempts.deinit(self.allocator);
        self.mutex.unlock();
        self.* = undefined;
    }

    pub fn backend(self: *Projector) UiBackend {
        return .{
            .ctx = self,
            .emit = emit,
            .poll = poll,
        };
    }

    /// Copy the last answer-group's closed segments — the segments the agent
    /// loop classified as part of the completed result (`final` / `continued`).
    /// Commentary written before a tool call, output from an interrupted Run,
    /// and text from a rolled-back stream are all deliberately excluded, as is
    /// any text in a still-open segment.
    pub fn appendFinalText(
        self: *Projector,
        out: *std.ArrayList(u8),
    ) error{OutOfMemory}!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.reconstruction_error != null) return error.OutOfMemory;
        try out.appendSlice(self.allocator, self.closed_segments.items);
    }

    /// Resolve the exact child model tool-call identity observed immediately
    /// before Permission evaluation. Duplicate name+input attempts are
    /// intentionally ambiguous and therefore fail closed.
    pub fn copyToolCallId(
        self: *Projector,
        allocator: std.mem.Allocator,
        tool_name: []const u8,
        input: []const u8,
    ) error{ OutOfMemory, InvalidIdentity }![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.reconstruction_error != null) return error.OutOfMemory;
        var found: ?[]const u8 = null;
        for (self.tool_attempts.items) |attempt| {
            // The attempt keeps the model's bytes; the permission path asks
            // with the admitted canonical spelling (#494).
            if (!try isToolCall(allocator, attempt.id, attempt.name, attempt.input, tool_name, input)) continue;
            if (found != null) return error.InvalidIdentity;
            found = attempt.id;
        }
        return allocator.dupe(u8, found orelse return error.InvalidIdentity);
    }

    fn emit(raw: *anyopaque, session: SessionId, event: CoreEvent) void {
        const self: *Projector = @ptrCast(@alignCast(raw));
        self.mutex.lock();
        defer self.mutex.unlock();

        self.observe(event);
        if (self.shouldForward(event)) {
            self.downstream.emitEvent(session, event);
        }
    }

    fn poll(raw: *anyopaque, session: SessionId) ?UiEvent {
        const self: *Projector = @ptrCast(@alignCast(raw));
        return self.downstream.pollEvent(session);
    }

    fn observe(self: *Projector, event: CoreEvent) void {
        if (self.reconstruction_error != null) return;
        switch (event) {
            .text_chunk => |bytes| {
                self.current_segment.appendSlice(self.allocator, bytes) catch {
                    self.reconstruction_error = error.OutOfMemory;
                };
            },
            // `stream_done` is NOT a completion signal: the loop emits one per
            // provider stream, including for a turn it then rolls back and
            // retries. Closing on it appended the rolled-back text *and* the
            // retry's text, so the reconstructed answer contained a stale
            // duplicate. Close on the loop's own classification instead — it is
            // the only place that knows which segments are part of the answer.
            .output_segment_end => |segment| {
                if (segment.disposition.contributesToFinal()) {
                    self.closed_segments.appendSlice(
                        self.allocator,
                        self.current_segment.items,
                    ) catch {
                        self.reconstruction_error = error.OutOfMemory;
                        return;
                    };
                }
                // commentary / partial / discarded are never the answer.
                self.current_segment.clearRetainingCapacity();
            },
            .tool_start => |tool| {
                // A boundary invalidates both earlier closed responses and any
                // currently open segment. Consecutive boundaries are idempotent.
                self.closed_segments.clearRetainingCapacity();
                self.current_segment.clearRetainingCapacity();
                self.rememberToolAttempt(tool.id, tool.name, tool.input);
            },
            .tool_result => |tool| {
                self.closed_segments.clearRetainingCapacity();
                self.current_segment.clearRetainingCapacity();
                self.forgetToolAttempt(tool.id);
            },
            else => {},
        }
    }

    fn rememberToolAttempt(
        self: *Projector,
        id: []const u8,
        name: []const u8,
        input: []const u8,
    ) void {
        if (self.reconstruction_error != null) return;
        const owned_id = self.allocator.dupe(u8, id) catch {
            self.reconstruction_error = error.OutOfMemory;
            return;
        };
        const owned_name = self.allocator.dupe(u8, name) catch {
            self.allocator.free(owned_id);
            self.reconstruction_error = error.OutOfMemory;
            return;
        };
        const owned_input = self.allocator.dupe(u8, input) catch {
            self.allocator.free(owned_name);
            self.allocator.free(owned_id);
            self.reconstruction_error = error.OutOfMemory;
            return;
        };
        self.tool_attempts.append(self.allocator, .{
            .id = owned_id,
            .name = owned_name,
            .input = owned_input,
        }) catch {
            self.allocator.free(owned_input);
            self.allocator.free(owned_name);
            self.allocator.free(owned_id);
            self.reconstruction_error = error.OutOfMemory;
        };
    }

    fn forgetToolAttempt(self: *Projector, id: []const u8) void {
        var i: usize = 0;
        while (i < self.tool_attempts.items.len) {
            if (!std.mem.eql(u8, self.tool_attempts.items[i].id, id)) {
                i += 1;
                continue;
            }
            const removed = self.tool_attempts.swapRemove(i);
            removed.deinit(self.allocator);
        }
    }

    fn shouldForward(self: *const Projector, event: CoreEvent) bool {
        return switch (self.mode) {
            .external_run_root => true,
            .model_tool => switch (event) {
                // Permission provenance is finalized by the outer AgentCore
                // facade from this internal boundary.  It remains hidden from
                // the public protocol after the facade has consumed it.
                .text_chunk, .stream_done, .usage, .policy_decision => true,
                else => false,
            },
        };
    }
};

const EventProbe = struct {
    text: usize = 0,
    stream_done: usize = 0,
    tool_start: usize = 0,
    tool_progress: usize = 0,
    tool_result: usize = 0,
    usage: usize = 0,

    fn backend(self: *EventProbe) UiBackend {
        return .{ .ctx = self, .emit = emit, .poll = poll };
    }

    fn emit(raw: *anyopaque, _: SessionId, event: CoreEvent) void {
        const self: *EventProbe = @ptrCast(@alignCast(raw));
        switch (event) {
            .text_chunk => self.text += 1,
            .stream_done => self.stream_done += 1,
            .tool_start => self.tool_start += 1,
            .tool_progress => self.tool_progress += 1,
            .tool_result => self.tool_result += 1,
            .usage => self.usage += 1,
            else => {},
        }
    }

    fn poll(_: *anyopaque, _: SessionId) ?UiEvent {
        return null;
    }
};

fn feedFixture(backend: *const UiBackend) void {
    backend.emitEvent(.single, .{ .text_chunk = "answer" });
    backend.emitEvent(.single, .stream_done);
    backend.emitEvent(.single, .{ .tool_start = .{
        .id = "tool-1",
        .name = "Read",
        .input = "{}",
    } });
    backend.emitEvent(.single, .{ .tool_progress = .{
        .id = "tool-1",
        .text = "working",
    } });
    backend.emitEvent(.single, .{ .tool_result = .{
        .id = "tool-1",
        .name = "Read",
        .input = "{}",
        .content = "ok",
        .is_error = false,
    } });
    backend.emitEvent(.single, .{ .usage = .{
        .input_tokens = 3,
        .output_tokens = 2,
    } });
}

/// Emit one visible segment exactly as `agent_loop` does: open, stream text,
/// then close with the disposition the loop decided.
fn feedSegment(
    backend: *const UiBackend,
    index: u32,
    turn: u32,
    group: u32,
    text: []const u8,
    disposition: core.output_semantics.Disposition,
) void {
    backend.emitEvent(.single, .{ .output_segment_begin = .{ .index = index, .turn = turn, .group = group } });
    if (text.len > 0) backend.emitEvent(.single, .{ .text_chunk = text });
    backend.emitEvent(.single, .stream_done);
    backend.emitEvent(.single, .{ .output_segment_end = .{
        .index = index,
        .turn = turn,
        .group = group,
        .disposition = disposition,
        .bytes = text.len,
    } });
}

test "A1 joins continuation segments and ignores an unclosed tail" {
    var probe = EventProbe{};
    const downstream = probe.backend();
    var projector = Projector.init(
        std.testing.allocator,
        .external_run_root,
        &downstream,
    );
    defer projector.deinit();
    const backend = projector.backend();

    // max_tokens continuation: one logical answer split across two streams.
    feedSegment(&backend, 0, 1, 0, "head", .continued);
    feedSegment(&backend, 1, 1, 0, "tail", .final);
    // A segment that is still open is provisional and must not be counted.
    backend.emitEvent(.single, .{ .output_segment_begin = .{ .index = 2, .turn = 2, .group = 1 } });
    backend.emitEvent(.single, .{ .text_chunk = "provisional" });

    var final = std.ArrayList(u8).empty;
    defer final.deinit(std.testing.allocator);
    try projector.appendFinalText(&final);
    try std.testing.expectEqualStrings("headtail", final.items);
}

test "A1 a rolled-back stream does not duplicate text into the answer" {
    // Regression: `stream_done` fires for a turn the loop then discards and
    // re-issues. Closing on it appended the rolled-back bytes *and* the retry's,
    // so the reported answer was "half-writclean answer". Only the loop's own
    // classification distinguishes them.
    var probe = EventProbe{};
    const downstream = probe.backend();
    var projector = Projector.init(std.testing.allocator, .external_run_root, &downstream);
    defer projector.deinit();
    const backend = projector.backend();

    feedSegment(&backend, 0, 1, 0, "half-writ", .discarded);
    feedSegment(&backend, 1, 1, 0, "clean answer", .final);

    var final = std.ArrayList(u8).empty;
    defer final.deinit(std.testing.allocator);
    try projector.appendFinalText(&final);
    try std.testing.expectEqualStrings("clean answer", final.items);
}

test "A1 an interrupted Run reports no completed answer" {
    var probe = EventProbe{};
    const downstream = probe.backend();
    var projector = Projector.init(std.testing.allocator, .external_run_root, &downstream);
    defer projector.deinit();
    const backend = projector.backend();

    feedSegment(&backend, 0, 1, 0, "partly written", .partial);

    var final = std.ArrayList(u8).empty;
    defer final.deinit(std.testing.allocator);
    try projector.appendFinalText(&final);
    try std.testing.expectEqualStrings("", final.items);
}

test "A1 tool boundaries discard closed and unclosed segments" {
    var probe = EventProbe{};
    const downstream = probe.backend();
    var projector = Projector.init(
        std.testing.allocator,
        .external_run_root,
        &downstream,
    );
    defer projector.deinit();
    const backend = projector.backend();

    // Text written before a tool call is commentary — the loop closes the
    // segment that way before it emits tool_start.
    feedSegment(&backend, 0, 1, 0, "old-closed", .commentary);
    backend.emitEvent(.single, .{ .output_segment_begin = .{ .index = 1, .turn = 1, .group = 1 } });
    backend.emitEvent(.single, .{ .text_chunk = "old-open" });
    backend.emitEvent(.single, .{ .tool_start = .{
        .id = "tool-1",
        .name = "Read",
        .input = "{}",
    } });
    feedSegment(&backend, 2, 2, 1, "between-boundaries", .commentary);
    backend.emitEvent(.single, .{ .tool_result = .{
        .id = "tool-1",
        .name = "Read",
        .input = "{}",
        .content = "ok",
        .is_error = false,
    } });
    backend.emitEvent(.single, .{ .tool_progress = .{
        .id = "tool-1",
        .text = "not-a-boundary",
    } });
    feedSegment(&backend, 3, 3, 2, "final-1", .continued);
    feedSegment(&backend, 4, 3, 2, "final-2", .final);

    var final = std.ArrayList(u8).empty;
    defer final.deinit(std.testing.allocator);
    try projector.appendFinalText(&final);
    try std.testing.expectEqualStrings("final-1final-2", final.items);
}

test "fork projector resolves one live tool-call identity and forgets it at result" {
    var probe = EventProbe{};
    const downstream = probe.backend();
    var projector = Projector.init(
        std.testing.allocator,
        .model_tool,
        &downstream,
    );
    defer projector.deinit();
    const backend = projector.backend();

    backend.emitEvent(.single, .{ .tool_start = .{
        .id = "child-call-1",
        .name = "Bash",
        .input = "{\"command\":\"git status\"}",
    } });
    const id = try projector.copyToolCallId(
        std.testing.allocator,
        "Bash",
        "{\"command\":\"git status\"}",
    );
    defer std.testing.allocator.free(id);
    try std.testing.expectEqualStrings("child-call-1", id);

    backend.emitEvent(.single, .{ .tool_start = .{
        .id = "child-call-2",
        .name = "Bash",
        .input = "{\"command\":\"git status\"}",
    } });
    try std.testing.expectError(
        error.InvalidIdentity,
        projector.copyToolCallId(
            std.testing.allocator,
            "Bash",
            "{\"command\":\"git status\"}",
        ),
    );
    backend.emitEvent(.single, .{ .tool_result = .{
        .id = "child-call-2",
        .name = "Bash",
        .input = "{\"command\":\"git status\"}",
        .content = "denied",
        .is_error = true,
    } });
    const remaining = try projector.copyToolCallId(
        std.testing.allocator,
        "Bash",
        "{\"command\":\"git status\"}",
    );
    defer std.testing.allocator.free(remaining);
    try std.testing.expectEqualStrings("child-call-1", remaining);
    backend.emitEvent(.single, .{ .tool_result = .{
        .id = "child-call-1",
        .name = "Bash",
        .input = "{\"command\":\"git status\"}",
        .content = "ok",
        .is_error = false,
    } });
    try std.testing.expectError(
        error.InvalidIdentity,
        projector.copyToolCallId(
            std.testing.allocator,
            "Bash",
            "{\"command\":\"git status\"}",
        ),
    );
}

test "run-root and model-tool projections expose different public surfaces" {
    var root_probe = EventProbe{};
    const root_downstream = root_probe.backend();
    var root = Projector.init(
        std.testing.allocator,
        .external_run_root,
        &root_downstream,
    );
    defer root.deinit();
    const root_backend = root.backend();
    feedFixture(&root_backend);
    try std.testing.expectEqual(@as(usize, 1), root_probe.text);
    try std.testing.expectEqual(@as(usize, 1), root_probe.stream_done);
    try std.testing.expectEqual(@as(usize, 1), root_probe.tool_start);
    try std.testing.expectEqual(@as(usize, 1), root_probe.tool_progress);
    try std.testing.expectEqual(@as(usize, 1), root_probe.tool_result);
    try std.testing.expectEqual(@as(usize, 1), root_probe.usage);

    var model_probe = EventProbe{};
    const model_downstream = model_probe.backend();
    var model = Projector.init(
        std.testing.allocator,
        .model_tool,
        &model_downstream,
    );
    defer model.deinit();
    const model_backend = model.backend();
    feedFixture(&model_backend);
    try std.testing.expectEqual(@as(usize, 1), model_probe.text);
    try std.testing.expectEqual(@as(usize, 1), model_probe.stream_done);
    try std.testing.expectEqual(@as(usize, 0), model_probe.tool_start);
    try std.testing.expectEqual(@as(usize, 0), model_probe.tool_progress);
    try std.testing.expectEqual(@as(usize, 0), model_probe.tool_result);
    try std.testing.expectEqual(@as(usize, 1), model_probe.usage);
}

test "model-tool hides internal boundaries without losing them for A1 reconstruction" {
    var probe = EventProbe{};
    const downstream = probe.backend();
    var projector = Projector.init(
        std.testing.allocator,
        .model_tool,
        &downstream,
    );
    defer projector.deinit();
    const backend = projector.backend();

    feedSegment(&backend, 0, 1, 0, "pre-tool", .commentary);
    backend.emitEvent(.single, .{ .tool_start = .{
        .id = "tool-1",
        .name = "Read",
        .input = "{}",
    } });
    backend.emitEvent(.single, .{ .tool_result = .{
        .id = "tool-1",
        .name = "Read",
        .input = "{}",
        .content = "ok",
        .is_error = false,
    } });
    feedSegment(&backend, 1, 2, 1, "final", .final);

    var final = std.ArrayList(u8).empty;
    defer final.deinit(std.testing.allocator);
    try projector.appendFinalText(&final);
    try std.testing.expectEqualStrings("final", final.items);
    // model_tool forwards only the public subset: text and stream_done reach
    // the downstream, the segment protocol and tool boundaries do not.
    try std.testing.expectEqual(@as(usize, 2), probe.text);
    try std.testing.expectEqual(@as(usize, 2), probe.stream_done);
    try std.testing.expectEqual(@as(usize, 0), probe.tool_start);
    try std.testing.expectEqual(@as(usize, 0), probe.tool_result);
}
