const std = @import("std");
const kernel = @import("metacodes-kernel");
const Conversation = kernel.conversation.Conversation;
const msg = kernel.message;
const json_mod = @import("metacodes-ai").json;
const model_error = @import("metacodes-ai").api.model_error;

pub const EXCERPT_MAX_BYTES: usize = 200;
const ELLIPSIS = "...";

const TOOL_STUB_FORMAT = "[The provider rejected the image this tool returned (HTTP 400: {s}), so you never saw it. Do not guess what it shows; continue without it or try a different file.]";
const USER_STUB_FORMAT = "[The provider rejected an image attached to this message (HTTP 400: {s}), and it was removed from the session. Its contents were never seen.]";
const HOST_MESSAGE_FORMAT = "The provider rejected an image ({s}). It has been removed from this session; send your message again to continue.";

pub const Excerpt = struct {
    buf: [EXCERPT_MAX_BYTES + ELLIPSIS.len]u8 = undefined,
    len: usize = 0,

    pub fn of(message: []const u8) Excerpt {
        var out = Excerpt{};
        if (message.len <= EXCERPT_MAX_BYTES) {
            @memcpy(out.buf[0..message.len], message);
            out.len = message.len;
            return out;
        }
        var cut = EXCERPT_MAX_BYTES;
        while (cut > 0 and (message[cut] & 0xC0) == 0x80) cut -= 1;
        @memcpy(out.buf[0..cut], message[0..cut]);
        @memcpy(out.buf[cut..][0..ELLIPSIS.len], ELLIPSIS);
        out.len = cut + ELLIPSIS.len;
        return out;
    }

    pub fn slice(self: *const Excerpt) []const u8 {
        return self.buf[0..self.len];
    }
};

pub const Removed = struct {
    tool_images: usize = 0,
    user_images: usize = 0,

    pub fn any(self: Removed) bool {
        return self.tool_images + self.user_images != 0;
    }
};

pub const Recovery = enum { retry, stop };

pub fn removeUndelivered(conversation: *Conversation, excerpt: []const u8) error{OutOfMemory}!Removed {
    const gpa = conversation.allocator;
    conversation.lockSnapshot();
    defer conversation.unlockSnapshot();
    var removed = Removed{};
    const active_start = conversation.activeStart();
    for (conversation.messages.items[active_start..], active_start..) |m, mi| {
        if (m.role != .user) continue;
        for (m.blocks, 0..) |b, bi| switch (b) {
            .tool_result => |tr| {
                if (tr.delivered or json_mod.extractImageResult(tr.content) == null) continue;
                conversation.replaceToolResultContentLocked(mi, bi, try std.fmt.allocPrint(gpa, TOOL_STUB_FORMAT, .{excerpt}));
                removed.tool_images += 1;
            },
            .image => {
                if (m.delivered) continue;
                const stub = try std.fmt.allocPrint(gpa, USER_STUB_FORMAT, .{excerpt});
                defer gpa.free(stub);
                if (conversation.replaceUserImageLocked(mi, bi, stub) != null) removed.user_images += 1;
            },
            else => {},
        };
    }
    return removed;
}

pub fn recover(conversation: *Conversation) error{OutOfMemory}!?Recovery {
    const message = model_error.rejectedImageMessage() orelse return null;
    const excerpt = Excerpt.of(message);
    const removed = try removeUndelivered(conversation, excerpt.slice());
    if (!removed.any()) return null;
    if (removed.tool_images != 0 and removed.user_images == 0) return .retry;
    var host_buf: [HOST_MESSAGE_FORMAT.len + EXCERPT_MAX_BYTES + ELLIPSIS.len]u8 = undefined;
    model_error.restateFailureMessage(std.fmt.bufPrint(&host_buf, HOST_MESSAGE_FORMAT, .{excerpt.slice()}) catch unreachable);
    return .stop;
}

const testing = std.testing;
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
const IMAGE_RESULT = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"" ++ PNG ++ "\"}";

fn failureDetail(capture: *const model_error.Capture) model_error.Detail {
    var detail: model_error.Detail = .{};
    capture.finish(&detail);
    return detail;
}

fn appendReadTurn(conversation: *Conversation, id: []const u8, content: []const u8) !void {
    const gpa = conversation.allocator;
    const use = try gpa.alloc(msg.Block, 1);
    use[0] = .{ .tool_use = .{ .id = try gpa.dupe(u8, id), .name = try gpa.dupe(u8, "Read"), .input = try gpa.dupe(u8, "{}") } };
    try conversation.append(.{ .role = .assistant, .blocks = use });
    const result = try gpa.alloc(msg.Block, 1);
    result[0] = .{ .tool_result = .{ .tool_use_id = try gpa.dupe(u8, id), .content = try gpa.dupe(u8, content), .is_error = false } };
    try conversation.append(.{ .role = .user, .blocks = result });
}

fn appendUserImage(conversation: *Conversation, text: []const u8) !void {
    const inputs = [_]msg.ImageInput{.{ .media_type = "image/png", .data = PNG }};
    var message = try msg.userMessageWithImages(conversation.allocator, text, &inputs);
    errdefer message.deinit(conversation.allocator);
    try conversation.append(message);
}

test "Excerpt keeps a short message and cuts a long one at a UTF-8 boundary" {
    try testing.expectEqualStrings("short", Excerpt.of("short").slice());
    const long = "a" ** (EXCERPT_MAX_BYTES - 1) ++ "\u{00e9}tail";
    const cut = Excerpt.of(long);
    try testing.expectEqualStrings("a" ** (EXCERPT_MAX_BYTES - 1) ++ ELLIPSIS, cut.slice());
    try testing.expect(std.unicode.utf8ValidateSlice(cut.slice()));
}

test "removeUndelivered replaces only undelivered images, keeps the tool pair and the text, and marks the history shrunk" {
    var c = Conversation.init(testing.allocator);
    defer c.deinit();
    try c.appendText(.user, "start");
    try appendReadTurn(&c, "t_seen", IMAGE_RESULT);
    c.markDelivered(.{ .image_placeholder_ids = &.{} });
    try appendReadTurn(&c, "t_new", IMAGE_RESULT);
    try appendReadTurn(&c, "t_text", "plain text result");
    try appendUserImage(&c, "and this one");
    const epoch = c.shrink_epoch;

    const removed = try removeUndelivered(&c, "bad image");
    try testing.expectEqual(@as(usize, 1), removed.tool_images);
    try testing.expectEqual(@as(usize, 1), removed.user_images);
    try testing.expect(c.shrink_epoch != epoch);

    const items = c.messages.items;
    try testing.expectEqualStrings(IMAGE_RESULT, items[2].blocks[0].tool_result.content);
    try testing.expectEqualStrings("t_new", items[4].blocks[0].tool_result.tool_use_id);
    try testing.expectEqualStrings(
        "[The provider rejected the image this tool returned (HTTP 400: bad image), so you never saw it. Do not guess what it shows; continue without it or try a different file.]",
        items[4].blocks[0].tool_result.content,
    );
    try testing.expectEqualStrings("t_new", items[3].blocks[0].tool_use.id);
    try testing.expectEqualStrings("plain text result", items[6].blocks[0].tool_result.content);
    try testing.expectEqualStrings("and this one", items[7].blocks[0].text);
    try testing.expectEqualStrings(
        "[The provider rejected an image attached to this message (HTTP 400: bad image), and it was removed from the session. Its contents were never seen.]",
        items[7].blocks[1].text,
    );
    try testing.expect(!(try removeUndelivered(&c, "bad image")).any());
}

test "recover retries a tool-only rejection, stops and restates the failure when a user image was removed, and ignores other failures" {
    var capture = model_error.Capture{};
    const scope = model_error.Scope.enter(&capture);
    defer scope.exit();
    const rejection = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"Unsupported image\"}}";

    var tool_only = Conversation.init(testing.allocator);
    defer tool_only.deinit();
    try tool_only.appendText(.user, "look");
    try appendReadTurn(&tool_only, "t1", IMAGE_RESULT);
    model_error.noteHttpFailure(400, "{\"error\":{\"message\":\"nope\"}}");
    try testing.expectEqual(@as(?Recovery, null), try recover(&tool_only));
    try testing.expectEqualStrings(IMAGE_RESULT, tool_only.messages.items[2].blocks[0].tool_result.content);
    model_error.noteHttpFailure(400, rejection);
    try testing.expectEqual(@as(?Recovery, .retry), try recover(&tool_only));
    const kept = failureDetail(&capture);
    try testing.expectEqualStrings("Unsupported image", kept.view().message);
    try testing.expectEqual(@as(?Recovery, null), try recover(&tool_only));

    var with_user = Conversation.init(testing.allocator);
    defer with_user.deinit();
    try appendUserImage(&with_user, "describe");
    model_error.noteHttpFailure(400, rejection);
    try testing.expectEqual(@as(?Recovery, .stop), try recover(&with_user));
    const restated = failureDetail(&capture);
    try testing.expectEqualStrings(
        "The provider rejected an image (Unsupported image). It has been removed from this session; send your message again to continue.",
        restated.view().message,
    );
}
