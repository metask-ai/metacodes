const std = @import("std");
const sdk = @import("agentcore-sdk");
const abi_session = @import("../abi_session.zig");
const transcript = @import("../transcript.zig");

pub const Query = union(enum) {
    side_question: []const u8,
    recap,
};

pub const Error = error{ OutOfMemory, EmptyQuestion, NotEnoughConversation };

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
