//! Parser for the Metask `/v1/models` response.
//!
//! The gateway intentionally leaves some limits/capabilities out for models
//! that cannot state them.  This parser preserves that distinction as null /
//! `offer.Tri.unknown` instead of inventing conservative-but-wrong support.
//!
//! The gateway at `www.metask-ai.com` (#527) also lists image and video
//! models, and says per endpoint what each one serves
//! (`capabilities.endpoints.<endpoint>.supported`). Each model keeps what the
//! gateway says about `/v1/messages` and `/v1/chat/completions`; the provider
//! host offers it only on the routes it is served on. The
//! levels a model reasons at are a list there
//! (`capabilities.reasoning.efforts`), read in the gateway's own words.

const std = @import("std");
const offer = @import("offer.zig");
const metask_reasoning = @import("metask_reasoning.zig");

pub const RawReasoning = metask_reasoning.RawReasoning;

pub const Model = struct {
    id: []const u8,
    display_name: []const u8,
    max_input_tokens: ?u32,
    max_tokens: ?u32,
    reasoning: offer.Tri,
    vision: offer.Tri,
    messages: offer.Tri = .unknown,
    chat_completions: offer.Tri = .unknown,
    efforts: []const []const u8 = &.{},
    default_effort: ?[]const u8 = null,
    thinking_off_or_on: bool = false,
    raw_reasoning: RawReasoning = .{},
};

pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    models: std.ArrayList(Model),

    pub fn deinit(self: *Catalog) void {
        self.models.deinit(self.arena.allocator());
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn parseModels(allocator: std.mem.Allocator, body: []const u8) !Catalog {
    var result = Catalog{ .arena = std.heap.ArenaAllocator.init(allocator), .models = .empty };
    errdefer result.deinit();
    const arena = result.arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch return error.InvalidJson;
    if (root != .object) return error.InvalidJson;
    const list = root.object.get("data") orelse return error.InvalidJson;
    if (list != .array) return error.InvalidJson;
    for (list.array.items) |item| {
        if (item != .object) continue;
        const id = jsonString(item.object.get("id")) orelse continue;
        const display = jsonString(item.object.get("display_name")) orelse id;
        const thinking = capability(item, "thinking");
        const caps_obj: ?std.json.ObjectMap = if (item.object.get("capabilities")) |c| (if (c == .object) c.object else null) else null;
        const raw_reasoning = metask_reasoning.parseRawReasoning(caps_obj);
        const eval = metask_reasoning.evaluate(raw_reasoning, null, .anthropic_messages);
        const efforts = try evaluatedEfforts(arena, eval);
        try result.models.append(arena, .{
            .id = id,
            .display_name = display,
            .max_input_tokens = positiveU32(item.object.get("max_input_tokens")),
            .max_tokens = positiveU32(item.object.get("max_tokens")),
            .reasoning = if (thinking != .unknown) thinking else capability(item, "reasoning"),
            .vision = capability(item, "image_input"),
            .messages = endpoint(item, "messages"),
            .chat_completions = endpoint(item, "chat_completions"),
            .efforts = efforts,
            .default_effort = evaluatedDefault(eval),
            .thinking_off_or_on = eval.visible and raw_reasoning.efforts == .empty and raw_reasoning.disable_supported,
            .raw_reasoning = raw_reasoning,
        });
    }
    return result;
}

/// `capabilities.endpoints.<name>.supported`: whether the gateway serves
/// the model on that endpoint.
fn endpoint(model: std.json.Value, name: []const u8) offer.Tri {
    const caps = model.object.get("capabilities") orelse return .unknown;
    if (caps != .object) return .unknown;
    const endpoints = caps.object.get("endpoints") orelse return .unknown;
    if (endpoints != .object) return .unknown;
    const served = endpoints.object.get(name) orelse return .unknown;
    if (served != .object) return .unknown;
    const supported = served.object.get("supported") orelse return .unknown;
    return switch (supported) {
        .bool => |yes| if (yes) .supported else .unsupported,
        else => .unknown,
    };
}

fn evaluatedEfforts(arena: std.mem.Allocator, eval: metask_reasoning.Evaluation) ![]const []const u8 {
    if (!eval.visible) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (eval.options()) |item| {
        const word: []const u8 = switch (item) {
            .default => continue,
            .off => "none",
            .on => "medium",
            .level => |effort| effort.name(),
        };
        try out.append(arena, word);
    }
    return out.toOwnedSlice(arena);
}

fn evaluatedDefault(eval: metask_reasoning.Evaluation) ?[]const u8 {
    if (!eval.visible) return null;
    const current = eval.current orelse return null;
    return switch (current) {
        .default => null,
        .off => "none",
        .on => "medium",
        .level => |effort| effort.name(),
    };
}

fn jsonString(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    };
}

fn positiveU32(value: ?std.json.Value) ?u32 {
    const n: i64 = switch (value orelse return null) {
        .integer => |v| v,
        else => return null,
    };
    if (n <= 0) return null;
    // The host limit type is u32; an out-of-range provider value is unknown,
    // not a license to silently clamp it to a made-up maximum.
    return std.math.cast(u32, n);
}

fn capability(model: std.json.Value, name: []const u8) offer.Tri {
    const caps = model.object.get("capabilities") orelse return .unknown;
    if (caps != .object) return .unknown;
    const cap = caps.object.get(name) orelse return .unknown;
    if (cap != .object) return .unknown;
    const supported = cap.object.get("supported") orelse return .unknown;
    return switch (supported) {
        .bool => |yes| if (yes) .supported else .unsupported,
        else => .unknown,
    };
}

test "Metask model catalog maps limits and capabilities without guessing unknowns" {
    var parsed = try parseModels(std.testing.allocator, "{\"object\":\"list\",\"data\":[{" ++
        "\"id\":\"m1\",\"display_name\":\"Model One\",\"max_input_tokens\":128000,\"max_tokens\":4096," ++
        "\"capabilities\":{\"thinking\":{\"supported\":true},\"image_input\":{\"supported\":false}}},{" ++
        "\"id\":\"m2\"}]}");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.models.items.len);
    try std.testing.expectEqualStrings("Model One", parsed.models.items[0].display_name);
    try std.testing.expectEqual(@as(?u32, 128000), parsed.models.items[0].max_input_tokens);
    try std.testing.expectEqual(offer.Tri.supported, parsed.models.items[0].reasoning);
    try std.testing.expectEqual(offer.Tri.unsupported, parsed.models.items[0].vision);
    try std.testing.expectEqual(offer.Tri.unknown, parsed.models.items[1].vision);
}

test "the www gateway's catalog: each model keeps what its endpoints say, levels read in its words" {
    var parsed = try parseModels(std.testing.allocator,
        \\{"object":"list","data":[
        \\ {"id":"glm-5.3","max_input_tokens":200000,"capabilities":{"endpoints":{"messages":{"supported":true},"chat_completions":{"supported":true}},
        \\   "reasoning":{"supported":true,"disable":{"supported":false},"efforts":["low","medium","high","max"],"translated":true}}},
        \\ {"id":"seedance-2.0","capabilities":{"endpoints":{"messages":{"supported":false},"videos":{"supported":true}},
        \\   "reasoning":{"supported":false,"efforts":[]}}},
        \\ {"id":"hy4","capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"supported":true,"translated":true,"disable":{"supported":true},"efforts":["low","high","high","ultra"],"default_effort":"high"}}},
        \\ {"id":"says-nothing"}
        \\]}
    );
    defer parsed.deinit();
    const models = parsed.models.items;
    try std.testing.expectEqual(@as(usize, 4), models.len);
    try std.testing.expectEqualStrings("glm-5.3", models[0].id);
    try std.testing.expectEqualStrings("seedance-2.0", models[1].id);
    try std.testing.expectEqualStrings("hy4", models[2].id);
    try std.testing.expectEqualStrings("says-nothing", models[3].id);
    try std.testing.expectEqual(offer.Tri.supported, models[0].messages);
    try std.testing.expectEqual(offer.Tri.supported, models[0].chat_completions);
    try std.testing.expectEqual(offer.Tri.unsupported, models[1].messages);
    try std.testing.expectEqual(offer.Tri.unknown, models[1].chat_completions);
    try std.testing.expectEqual(offer.Tri.supported, models[2].messages);
    try std.testing.expectEqual(offer.Tri.unknown, models[2].chat_completions);
    try std.testing.expectEqual(offer.Tri.unknown, models[3].messages);
    try std.testing.expectEqual(offer.Tri.unknown, models[3].chat_completions);
    // `reasoning.supported`, without a `thinking` field.
    try std.testing.expectEqual(offer.Tri.supported, models[0].reasoning);
    try std.testing.expectEqual(@as(usize, 4), models[0].efforts.len);
    try std.testing.expectEqualStrings("low", models[0].efforts[0]);
    try std.testing.expectEqualStrings("max", models[0].efforts[3]);
    // `none` first when thinking can be switched off; a repeat and a word
    // metacodes cannot send are dropped.
    try std.testing.expectEqual(@as(usize, 3), models[2].efforts.len);
    try std.testing.expectEqualStrings("none", models[2].efforts[0]);
    try std.testing.expectEqualStrings("low", models[2].efforts[1]);
    try std.testing.expectEqualStrings("high", models[2].efforts[2]);
    try std.testing.expectEqualStrings("high", models[2].default_effort.?);
    try std.testing.expectEqual(offer.Tri.unknown, models[3].reasoning);
    try std.testing.expectEqual(@as(usize, 0), models[3].efforts.len);
}

test "the www gateway's catalog: a model served only on Chat Completions is kept and says so" {
    var parsed = try parseModels(std.testing.allocator,
        \\{"object":"list","data":[
        \\ {"id":"chat-only-model","max_input_tokens":204800,"capabilities":{"endpoints":{"messages":{"supported":false},"responses":{"supported":false},"chat_completions":{"supported":true}}}}
        \\]}
    );
    defer parsed.deinit();
    const models = parsed.models.items;
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("chat-only-model", models[0].id);
    try std.testing.expectEqual(offer.Tri.unsupported, models[0].messages);
    try std.testing.expectEqual(offer.Tri.supported, models[0].chat_completions);
    try std.testing.expectEqual(@as(?u32, 204800), models[0].max_input_tokens);
}

test "the www gateway's catalog: a model that names no level but switches thinking off and on is marked so" {
    var parsed = try parseModels(std.testing.allocator,
        \\{"object":"list","data":[
        \\ {"id":"mimo-v2.6-pro","capabilities":{"endpoints":{"messages":{"supported":true}},
        \\   "reasoning":{"disable":{"supported":true},"efforts":[],"default_effort":"none","supported":true,"translated":true}}},
        \\ {"id":"mimo-v2.6-pro-on","capabilities":{"reasoning":{"disable":{"supported":true},"efforts":[],"default_effort":"medium","supported":true,"translated":true}}},
        \\ {"id":"glm-5.3-flash","capabilities":{"reasoning":{"disable":{"supported":false},"efforts":["low","high","max"],"default_effort":"max","supported":true,"translated":true}}},
        \\ {"id":"levels-and-off","capabilities":{"reasoning":{"disable":{"supported":true},"efforts":["low","high"],"supported":true,"translated":true}}},
        \\ {"id":"missing-efforts-can-disable","capabilities":{"reasoning":{"disable":{"supported":true},"supported":true,"translated":true}}},
        \\ {"id":"mimo-v2.6-flash","capabilities":{"reasoning":{"disable":{"supported":false},"efforts":[],"default_effort":"medium","supported":true,"translated":true}}},
        \\ {"id":"untranslated","capabilities":{"reasoning":{"disable":{"supported":true},"efforts":[],"supported":true,"translated":false}}},
        \\ {"id":"untranslated-levels","capabilities":{"reasoning":{"disable":{"supported":true},"efforts":["low","high"],"supported":true}}}
        \\]}
    );
    defer parsed.deinit();
    const models = parsed.models.items;
    try std.testing.expectEqual(@as(usize, 8), models.len);
    try std.testing.expect(models[0].thinking_off_or_on);
    try std.testing.expectEqual(@as(usize, 2), models[0].efforts.len);
    try std.testing.expectEqualStrings("none", models[0].efforts[0]);
    try std.testing.expectEqualStrings("medium", models[0].efforts[1]);
    try std.testing.expectEqualStrings("none", models[0].default_effort.?);

    try std.testing.expect(models[1].thinking_off_or_on);
    try std.testing.expectEqualStrings("medium", models[1].default_effort.?);

    try std.testing.expect(!models[2].thinking_off_or_on);
    try std.testing.expectEqualStrings("max", models[2].default_effort.?);

    try std.testing.expect(!models[3].thinking_off_or_on);
    try std.testing.expectEqual(@as(usize, 3), models[3].efforts.len);
    try std.testing.expect(models[3].default_effort == null);

    try std.testing.expect(!models[4].thinking_off_or_on);
    try std.testing.expectEqual(@as(usize, 1), models[4].efforts.len);
    try std.testing.expectEqualStrings("none", models[4].efforts[0]);
    try std.testing.expect(models[4].default_effort == null);

    for (models[5..8]) |model| {
        try std.testing.expect(!model.thinking_off_or_on);
        try std.testing.expectEqual(@as(usize, 0), model.efforts.len);
        try std.testing.expect(model.default_effort == null);
    }
}
