const std = @import("std");
const kernel = @import("metacodes-kernel");
const Conversation = kernel.conversation.Conversation;
const SignedReplays = kernel.conversation.SignedReplays;
const msg = kernel.message;
const ai = @import("metacodes-ai");
const model_error = ai.api.model_error;
const ReplayedReasoning = model_error.ReplayedReasoning;
const types = ai.types;
const reasoning_item = ai.api.request.reasoning_item;

pub fn recover(conversation: *Conversation, route: SignedReplays.Route) error{OutOfMemory}!usize {
    if (!model_error.failureRejectsThinking()) return 0;
    const removed = try removeSigned(conversation);
    if (removed > 0) conversation.signed_replays.noteRefused(route);
    return removed;
}

pub fn confirmRefused(conversation: *Conversation, route: SignedReplays.Route, kind: ReplayedReasoning) error{OutOfMemory}!usize {
    const removed = try removeReplayed(conversation, kind);
    if (removed > 0) conversation.signed_replays.noteRefused(route);
    return removed;
}

pub fn withholdReplayed(allocator: std.mem.Allocator, messages: []types.ApiMessage) error{OutOfMemory}!void {
    try withhold(allocator, messages, .signed_thinking);
    try withhold(allocator, messages, .encrypted_reasoning);
}

pub fn withholdSigned(allocator: std.mem.Allocator, messages: []types.ApiMessage) error{OutOfMemory}!void {
    return withhold(allocator, messages, .signed_thinking);
}

fn withhold(allocator: std.mem.Allocator, messages: []types.ApiMessage, kind: ReplayedReasoning) error{OutOfMemory}!void {
    for (messages) |*m| {
        var signed: usize = 0;
        for (m.content) |part| signed += @intFromBool(isReplayedPart(part, kind));
        if (signed == 0) continue;
        const kept = try allocator.alloc(types.ApiContent, m.content.len - signed);
        var next: usize = 0;
        for (m.content) |part| {
            if (isReplayedPart(part, kind)) continue;
            kept[next] = part;
            next += 1;
        }
        allocator.free(m.content);
        m.content = kept;
    }
}

fn isReplayedPart(part: types.ApiContent, kind: ReplayedReasoning) bool {
    return part == .reasoning_item and carries(part.reasoning_item.json, kind);
}

fn carries(json: []const u8, kind: ReplayedReasoning) bool {
    const wire = reasoning_item.wireOf(json);
    return switch (kind) {
        .none => false,
        .signed_thinking => wire.carriesClaudeSignature(),
        .encrypted_reasoning => wire == .openai_responses,
    };
}

pub fn removeSigned(conversation: *Conversation) error{OutOfMemory}!usize {
    return removeReplayed(conversation, .signed_thinking);
}

fn removeReplayed(conversation: *Conversation, kind: ReplayedReasoning) error{OutOfMemory}!usize {
    const gpa = conversation.allocator;
    conversation.lockSnapshot();
    defer conversation.unlockSnapshot();
    var removed: usize = 0;
    defer if (removed > 0) {
        conversation.usage_anchor = null;
        conversation.shrink_epoch +%= 1;
        conversation.mutation_version +%= 1;
    };
    for (conversation.messages.items) |*m| {
        const drop = countReplayed(m.blocks, kind);
        if (drop == 0 or drop == m.blocks.len) continue;
        const kept = try gpa.alloc(msg.Block, m.blocks.len - drop);
        errdefer gpa.free(kept);
        const extras = try gpa.alloc(msg.BlockExtra, keptExtras(m.*, kind));
        errdefer comptime unreachable;
        var next: usize = 0;
        var next_extra: usize = 0;
        for (m.blocks, 0..) |block, index| {
            const signed = isReplayed(block, kind);
            for (m.block_extras) |entry| {
                if (entry.block_index != index) continue;
                if (signed) {
                    gpa.free(entry.extra_json);
                } else {
                    extras[next_extra] = .{ .block_index = next, .extra_json = entry.extra_json };
                    next_extra += 1;
                }
            }
            if (signed) {
                block.deinit(gpa);
            } else {
                kept[next] = block;
                next += 1;
            }
        }
        gpa.free(m.blocks);
        m.blocks = kept;
        if (m.block_extras.len > 0) gpa.free(m.block_extras);
        if (extras.len == 0) gpa.free(extras);
        m.block_extras = if (extras.len == 0) &.{} else extras;
        removed += drop;
    }
    return removed;
}

fn isReplayed(block: msg.Block, kind: ReplayedReasoning) bool {
    return block == .reasoning_item and carries(block.reasoning_item.json, kind);
}

fn keptExtras(m: msg.Message, kind: ReplayedReasoning) usize {
    var n: usize = 0;
    for (m.block_extras) |entry| {
        if (entry.block_index < m.blocks.len and !isReplayed(m.blocks[entry.block_index], kind)) n += 1;
    }
    return n;
}

fn countReplayed(blocks: []const msg.Block, kind: ReplayedReasoning) usize {
    var n: usize = 0;
    for (blocks) |block| n += @intFromBool(isReplayed(block, kind));
    return n;
}

const testing = std.testing;
const SIGNED = "{\"anthropic_messages\":{\"prefix\":\"p\",\"content\":[{\"type\":\"thinking\",\"thinking\":\"\",\"signature\":\"s\"}]}}";
const RESPONSES = "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"x\"}";

fn appendAssistant(conversation: *Conversation, jsons: []const []const u8, text: ?[]const u8) !void {
    const gpa = conversation.allocator;
    var blocks: std.ArrayList(msg.Block) = .empty;
    defer blocks.deinit(gpa);
    errdefer for (blocks.items) |block| block.deinit(gpa);
    for (jsons) |json| {
        const block = try (msg.Block{ .reasoning_item = .{ .model = "m", .json = json } }).dupe(gpa);
        blocks.append(gpa, block) catch |err| {
            block.deinit(gpa);
            return err;
        };
    }
    if (text) |value| {
        const block = try (msg.Block{ .text = value }).dupe(gpa);
        blocks.append(gpa, block) catch |err| {
            block.deinit(gpa);
            return err;
        };
    }
    const owned = try gpa.dupe(msg.Block, blocks.items);
    blocks.clearRetainingCapacity();
    conversation.append(.{ .role = .assistant, .blocks = owned }) catch |err| {
        for (owned) |block| block.deinit(gpa);
        gpa.free(owned);
        return err;
    };
}

fn setExtras(conversation: *Conversation, message_index: usize, indices: []const usize) !void {
    const gpa = conversation.allocator;
    const extras = try gpa.alloc(msg.BlockExtra, indices.len);
    for (indices, extras) |block_index, *entry| entry.* = .{ .block_index = block_index, .extra_json = try std.fmt.allocPrint(gpa, "\"x\":{d}", .{block_index}) };
    conversation.messages.items[message_index].block_extras = extras;
}

test "removeSigned drops every signed wire's items, keeps the rest in order and marks the history shrunk" {
    var c = Conversation.init(testing.allocator);
    defer c.deinit();
    try c.appendText(.user, "go");
    try appendAssistant(&c, &.{ SIGNED, RESPONSES, "{\"openrouter_chat\":{}}", "{\"reasoningContent\":{}}" }, "answer");
    try setExtras(&c, 1, &.{ 0, 1, 4 });
    try appendAssistant(&c, &.{SIGNED}, "second");
    try setExtras(&c, 2, &.{0});
    c.setUsageAnchor(1000);
    const epoch = c.shrink_epoch;

    try testing.expectEqual(@as(usize, 4), try removeSigned(&c));
    const first = c.messages.items[1];
    try testing.expectEqual(@as(usize, 2), first.blocks.len);
    try testing.expectEqualStrings(RESPONSES, first.blocks[0].reasoning_item.json);
    try testing.expectEqualStrings("answer", first.blocks[1].text);
    try testing.expectEqual(@as(usize, 2), first.block_extras.len);
    try testing.expectEqualStrings("\"x\":1", first.blockExtraJson(0).?);
    try testing.expectEqualStrings("\"x\":4", first.blockExtraJson(1).?);
    try testing.expectEqual(@as(usize, 0), c.messages.items[2].block_extras.len);
    try testing.expect(c.shrink_epoch != epoch);
    try testing.expect(c.usageAnchor() == null);

    const settled = c.shrink_epoch;
    try testing.expectEqual(@as(usize, 0), try removeSigned(&c));
    try testing.expectEqual(settled, c.shrink_epoch);
}

fn removeUnderPressure(allocator: std.mem.Allocator) !void {
    var c = Conversation.init(allocator);
    defer c.deinit();
    try appendAssistant(&c, &.{SIGNED}, "one");
    try appendAssistant(&c, &.{SIGNED}, "two");
    _ = try removeSigned(&c);
}

test "removeSigned leaves a whole conversation behind when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, removeUnderPressure, .{});
}

test "recover acts on a refused signature only" {
    var capture = model_error.Capture{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();
    var c = Conversation.init(testing.allocator);
    defer c.deinit();
    try appendAssistant(&c, &.{SIGNED}, "one");
    try testing.expectEqual(@as(usize, 0), try recover(&c, .of("e", "m")));
    model_error.noteHttpFailure(400, "{\"error\":{\"message\":\"max_tokens is too large\"}}");
    try testing.expectEqual(@as(usize, 0), try recover(&c, .of("e", "m")));
    model_error.noteHttpFailure(500, "{\"error\":{\"message\":\"Invalid `signature` in `thinking` block\"}}");
    try testing.expectEqual(@as(usize, 0), try recover(&c, .of("e", "m")));
    model_error.noteHttpFailure(400, "{\"message\":\"The model returned the following errors: messages.1.content.0: Invalid `signature` in `thinking` block\"}");
    try testing.expectEqual(@as(usize, 1), try recover(&c, .of("e", "m")));
    try testing.expectEqual(@as(usize, 0), try recover(&c, .of("e", "m")));
}

test "recover counts a refusal against its route only once something was removed" {
    var capture = model_error.Capture{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();
    var c = Conversation.init(testing.allocator);
    defer c.deinit();
    model_error.noteHttpFailure(400, "{\"error\":{\"message\":\"Invalid `signature` in `thinking` block\"}}");
    for (0..3) |_| try testing.expectEqual(@as(usize, 0), try recover(&c, .of("e", "m")));
    try testing.expect(!c.signed_replays.stopped(.of("e", "m")));
    for (0..2) |_| {
        try testing.expect(!c.signed_replays.stopped(.of("e", "m")));
        try appendAssistant(&c, &.{SIGNED}, "one");
        try testing.expectEqual(@as(usize, 1), try recover(&c, .of("e", "m")));
    }
    try testing.expect(c.signed_replays.stopped(.of("e", "m")));

    var copy = try c.cloneInto(testing.allocator);
    defer copy.deinit();
    try testing.expect(copy.signed_replays.stopped(.of("e", "m")));
    var preview = try c.cloneForCompactPreview(testing.allocator, 1);
    defer preview.deinit();
    try testing.expect(c.replaceWithOwnedIfSuffixUnchanged(&preview.suffix, &preview.conversation));
    try testing.expect(c.signed_replays.stopped(.of("e", "m")));
}

fn withholdUnderPressure(allocator: std.mem.Allocator) !void {
    const answer = [_]types.ApiContent{
        .{ .reasoning_item = .{ .model = "m", .json = SIGNED } },
        .{ .reasoning_item = .{ .model = "m", .json = RESPONSES } },
        .{ .text = "answer" },
    };
    var messages: [2]types.ApiMessage = undefined;
    messages[0] = .{ .role = .assistant, .content = try allocator.dupe(types.ApiContent, &answer) };
    defer allocator.free(messages[0].content);
    messages[1] = .{ .role = .assistant, .content = try allocator.dupe(types.ApiContent, &answer) };
    defer allocator.free(messages[1].content);
    try withholdSigned(allocator, &messages);
    for (messages) |m| {
        try testing.expectEqual(@as(usize, 2), m.content.len);
        try testing.expectEqualStrings(RESPONSES, m.content[0].reasoning_item.json);
        try testing.expectEqualStrings("answer", m.content[1].text);
    }
}

test "withholdSigned leaves the signed items out of the request alone, and frees everything when an allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, withholdUnderPressure, .{});
}

test "confirmRefused drops the kind that was refused only, and counts it against the route once" {
    var c = Conversation.init(testing.allocator);
    defer c.deinit();
    try appendAssistant(&c, &.{ SIGNED, RESPONSES }, "answer");
    try testing.expectEqual(@as(usize, 1), try confirmRefused(&c, .of("e", "m"), .encrypted_reasoning));
    try testing.expectEqual(@as(usize, 2), c.messages.items[0].blocks.len);
    try testing.expectEqualStrings(SIGNED, c.messages.items[0].blocks[0].reasoning_item.json);
    try testing.expectEqual(@as(usize, 0), try confirmRefused(&c, .of("e", "m"), .encrypted_reasoning));
    try testing.expect(!c.signed_replays.stopped(.of("e", "m")));
    try testing.expectEqual(@as(usize, 1), try confirmRefused(&c, .of("e", "m"), .signed_thinking));
    try testing.expect(c.signed_replays.stopped(.of("e", "m")));
}
