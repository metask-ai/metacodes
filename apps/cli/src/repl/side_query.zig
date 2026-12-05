const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const transcript = @import("transcript.zig");

pub const Query = union(enum) {
    side_question: []const u8,
    recap,
};

pub const Error = abi_session.Error || error{ EmptyQuestion, NotEnoughConversation, NoAnswer };

pub fn buildPrompt(gpa: std.mem.Allocator, messages: []const transcript.Message, query: Query) Error![]u8 {
    switch (query) {
        .side_question => |question| if (question.len == 0) return error.EmptyQuestion,
        .recap => if (messages.len < 2) return error.NotEnoughConversation,
    }
    var flat: std.ArrayList(u8) = .empty;
    defer flat.deinit(gpa);
    for (messages) |message| {
        const role = switch (message.role) {
            .user => "User",
            .assistant => "Assistant",
        };
        for (message.blocks) |block| switch (block) {
            .text => |text| {
                try flat.appendSlice(gpa, if (text.host_injected) "Host" else role);
                try flat.appendSlice(gpa, ": ");
                try flat.appendSlice(gpa, text.text);
                try flat.append(gpa, '\n');
            },
            else => {},
        };
    }
    return switch (query) {
        .side_question => |question| std.fmt.allocPrint(gpa, "Here is the current conversation so far:\n\n{s}\n\nSide question (answer concisely from context only, do not use tools): {s}", .{ flat.items, question }),
        .recap => std.fmt.allocPrint(gpa, "Summarize this session in ONE concise line (what was worked on, current state):\n\n{s}", .{flat.items}),
    };
}

pub fn ask(gpa: std.mem.Allocator, api: sdk.Api, runtime: *sdk.types.RuntimeHandle, config: abi_session.Config, prompt: []const u8) Error![]u8 {
    const collector = try gpa.create(Collector);
    collector.* = .{ .gpa = gpa };
    var ephemeral = config;
    ephemeral.saved_session_id = "";
    ephemeral.new_session_id = "";
    ephemeral.persist_transcript = false;
    ephemeral.run_journal_mode_code = sdk.types.RUN_JOURNAL_EPHEMERAL;
    ephemeral.run_control_flags = 0;
    const session = try abi_session.Session.open(gpa, api, runtime, ephemeral, .{
        .callbacks = .{ .ctx = collector, .on_event = Collector.onEvent, .on_ui_request = Collector.onUiRequest },
        .release = Collector.release,
    });
    defer session.close() catch session.deferClose();
    var options = std.mem.zeroes(sdk.types.RunOptionsV1);
    options.struct_size = @sizeOf(sdk.types.RunOptionsV1);
    options.max_turns = 1;
    _ = try session.runText(1, prompt, options);
    const answer = std.mem.trim(u8, collector.text.items, " \t\r\n");
    if (answer.len == 0) return error.NoAnswer;
    return gpa.dupe(u8, answer);
}

const Collector = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,

    fn onEvent(ctx: *anyopaque, run_id: u64, event: *const sdk.CoreEvent, event_json: []const u8) void {
        _ = run_id;
        _ = event_json;
        const self: *Collector = @ptrCast(@alignCast(ctx));
        switch (event.*) {
            .text_chunk => |chunk| self.text.appendSlice(self.gpa, chunk) catch {},
            else => {},
        }
    }

    fn onUiRequest(ctx: *anyopaque, run_id: u64, request: *const sdk.UiRequest, gpa: std.mem.Allocator) abi_session.UiResult {
        _ = ctx;
        _ = run_id;
        _ = request;
        _ = gpa;
        return .cancelled;
    }

    fn release(ctx: *anyopaque) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.text.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};
