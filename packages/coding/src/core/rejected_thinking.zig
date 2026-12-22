const std = @import("std");
const kernel = @import("metacodes-kernel");
const Conversation = kernel.conversation.Conversation;
const msg = kernel.message;
const ai = @import("metacodes-ai");
const model_error = ai.api.model_error;
const reasoning_item = ai.api.request.reasoning_item;

pub fn recover(conversation: *Conversation) error{OutOfMemory}!usize {
    if (!model_error.failureRejectsThinking()) return 0;
    return removeSigned(conversation);
}

pub fn removeSigned(conversation: *Conversation) error{OutOfMemory}!usize {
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
        const drop = countSigned(m.blocks);
        if (drop == 0 or drop == m.blocks.len) continue;
        const kept = try gpa.alloc(msg.Block, m.blocks.len - drop);
        errdefer gpa.free(kept);
        const extras = try gpa.alloc(msg.BlockExtra, keptExtras(m.*));
        errdefer comptime unreachable;
        var next: usize = 0;
        var next_extra: usize = 0;
        for (m.blocks, 0..) |block, index| {
            const signed = isSigned(block);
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

fn isSigned(block: msg.Block) bool {
    return block == .reasoning_item and reasoning_item.wireOf(block.reasoning_item.json).carriesClaudeSignature();
}

fn keptExtras(m: msg.Message) usize {
    var n: usize = 0;
    for (m.block_extras) |entry| {
        if (entry.block_index < m.blocks.len and !isSigned(m.blocks[entry.block_index])) n += 1;
    }
    return n;
}

fn countSigned(blocks: []const msg.Block) usize {
    var n: usize = 0;
    for (blocks) |block| n += @intFromBool(isSigned(block));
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
    try testing.expectEqual(@as(usize, 0), try recover(&c));
    model_error.noteHttpFailure(400, "{\"error\":{\"message\":\"max_tokens is too large\"}}");
    try testing.expectEqual(@as(usize, 0), try recover(&c));
    model_error.noteHttpFailure(500, "{\"error\":{\"message\":\"Invalid `signature` in `thinking` block\"}}");
    try testing.expectEqual(@as(usize, 0), try recover(&c));
    model_error.noteHttpFailure(400, "{\"message\":\"The model returned the following errors: messages.1.content.0: Invalid `signature` in `thinking` block\"}");
    try testing.expectEqual(@as(usize, 1), try recover(&c));
    try testing.expectEqual(@as(usize, 0), try recover(&c));
}
