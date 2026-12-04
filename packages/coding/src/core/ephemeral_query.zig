const std = @import("std");
const ai = @import("metacodes-ai");
const kernel = @import("metacodes-kernel");
const guard = @import("metacodes-guard");
const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;
const host_injection_meter = @import("host_injection_meter.zig");
const subagent = @import("subagent.zig");

pub const Query = union(enum) {
    side_question: []const u8,
    recap,
};

pub const Error = error{ OutOfMemory, EmptyQuestion, NotEnoughConversation };

pub const Execution = struct {
    provider: ai.api.provider.Provider,
    anthropic_client: ?*ai.client.Client,
    tool_defs: []const ai.json.ToolDefinition,
    permission_ctx: *const guard.permission_root.PermissionContext,
    abort: ?*const AbortSignal,
    session_id: kernel.session_id.SessionId,
    preview: ai.preview.Features,
};

pub fn buildPrompt(allocator: std.mem.Allocator, conversation: *const kernel.conversation.Conversation, query: Query) Error![]u8 {
    switch (query) {
        .side_question => |question| if (question.len == 0) return error.EmptyQuestion,
        .recap => if (conversation.len() < 2) return error.NotEnoughConversation,
    }
    var flat: std.ArrayList(u8) = .empty;
    defer flat.deinit(allocator);
    for (conversation.messages.items) |message| {
        const role = switch (message.role) {
            .user => "User",
            .assistant => "Assistant",
        };
        for (message.blocks) |block| switch (block) {
            .text => |text| {
                const label = if (message.role == .user and host_injection_meter.isHostText(message, text)) "Host" else role;
                try flat.appendSlice(allocator, label);
                try flat.appendSlice(allocator, ": ");
                try flat.appendSlice(allocator, text);
                try flat.append(allocator, '\n');
            },
            else => {},
        };
    }
    return switch (query) {
        .side_question => |question| std.fmt.allocPrint(allocator, "Here is the current conversation so far:\n\n{s}\n\nSide question (answer concisely from context only, do not use tools): {s}", .{ flat.items, question }),
        .recap => std.fmt.allocPrint(allocator, "Summarize this session in ONE concise line (what was worked on, current state):\n\n{s}", .{flat.items}),
    };
}

pub fn run(allocator: std.mem.Allocator, prompt: []const u8, execution: Execution) ![]u8 {
    const result = try subagent.spawnAgent(
        allocator,
        execution.provider,
        execution.anthropic_client,
        execution.tool_defs,
        execution.permission_ctx,
        execution.abort,
        prompt,
        .{ .max_turns = 1, .agent_depth = 1, .session = execution.session_id, .preview = execution.preview },
    );
    defer result.deinit();
    return try allocator.dupe(u8, result.final_text);
}

test "ephemeral query: prompts preserve text bytes, Host labels and mixed text/image order" {
    const a = std.testing.allocator;
    var conversation = kernel.conversation.Conversation.init(a);
    defer conversation.deinit();
    try conversation.appendUserParts(&.{
        .{ .text = "检查" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
        .{ .text = "second line\ncontinued" },
    });
    try conversation.appendText(.assistant, "done");
    try conversation.appendHostText("injected");
    try conversation.appendText(.user, "[progress update]\nlegacy injection");
    const flat = "User: 检查\nUser: second line\ncontinued\nAssistant: done\nHost: injected\nHost: [progress update]\nlegacy injection\n";
    const side = try buildPrompt(a, &conversation, .{ .side_question = "why?" });
    defer a.free(side);
    try std.testing.expectEqualStrings("Here is the current conversation so far:\n\n" ++ flat ++ "\n\nSide question (answer concisely from context only, do not use tools): why?", side);
    const recap = try buildPrompt(a, &conversation, .recap);
    defer a.free(recap);
    try std.testing.expectEqualStrings("Summarize this session in ONE concise line (what was worked on, current state):\n\n" ++ flat, recap);
    try std.testing.expectEqual(@as(usize, 4), conversation.len());
    try std.testing.expectEqualStrings("检查", conversation.messages.items[0].blocks[0].text);
}

test "ephemeral query: empty questions and short recaps are typed refusals" {
    const a = std.testing.allocator;
    var conversation = kernel.conversation.Conversation.init(a);
    defer conversation.deinit();
    try std.testing.expectError(error.EmptyQuestion, buildPrompt(a, &conversation, .{ .side_question = "" }));
    try std.testing.expectError(error.NotEnoughConversation, buildPrompt(a, &conversation, .recap));
    try conversation.appendText(.user, "one message");
    try std.testing.expectError(error.NotEnoughConversation, buildPrompt(a, &conversation, .recap));
    const side = try buildPrompt(a, &conversation, .{ .side_question = "why?" });
    defer a.free(side);
    try std.testing.expectEqual(@as(usize, 1), conversation.len());
}
