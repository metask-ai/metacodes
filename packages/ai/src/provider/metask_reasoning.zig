const std = @import("std");
const types = @import("../types.zig");

pub const WireProtocol = enum {
    anthropic_messages,
    openai_chat_completions,
    openai_responses,
};

pub const MAX_POSITIVE_EFFORTS: usize = 6;

pub const EffortsField = union(enum) {
    missing,
    empty,
    levels: Levels,

    pub const Levels = struct {
        buf: [MAX_POSITIVE_EFFORTS]types.ReasoningEffort = undefined,
        len: u8 = 0,

        pub fn slice(self: *const Levels) []const types.ReasoningEffort {
            return self.buf[0..self.len];
        }
    };
};

pub const RawReasoning = struct {
    present: bool = false,
    supported: ?bool = null,
    translated: ?bool = null,
    efforts: EffortsField = .missing,
    default_effort: ?types.ReasoningEffort = null,
    disable_supported: bool = false,
};

pub const UserChoice = union(enum) {
    default,
    off,
    on,
    level: types.ReasoningEffort,
};

pub const OptionItem = union(enum) {
    default,
    off,
    on,
    level: types.ReasoningEffort,

    pub fn eql(self: OptionItem, other: OptionItem) bool {
        return switch (self) {
            .default => other == .default,
            .off => other == .off,
            .on => other == .on,
            .level => |e| other == .level and other.level == e,
        };
    }
};

pub const RequestFields = union(enum) {
    omit,
    anthropic_messages: AnthropicMessages,
    openai_chat_completions: OpenAIChatCompletions,
    openai_responses: OpenAIResponses,

    pub const AnthropicMessages = union(enum) {
        disable,
        effort: types.ReasoningEffort,
    };

    pub const OpenAIChatCompletions = struct {
        reasoning_effort: types.ReasoningEffort,
    };

    pub const OpenAIResponses = struct {
        effort: types.ReasoningEffort,
    };
};

pub const Evaluation = struct {
    visible: bool = false,
    always_on_hint: bool = false,
    options_buf: [8]OptionItem = undefined,
    options_len: u8 = 0,
    current: ?OptionItem = null,
    effective_choice: ?UserChoice = null,
    request: RequestFields = .omit,

    pub fn options(self: *const Evaluation) []const OptionItem {
        return self.options_buf[0..self.options_len];
    }

    fn pushOption(self: *Evaluation, item: OptionItem) void {
        if (self.options_len >= self.options_buf.len) return;
        self.options_buf[self.options_len] = item;
        self.options_len += 1;
    }
};

pub const AppliedReasoning = union(enum) {
    default,
    level: types.ReasoningEffort,
};

pub const HeaderTranslation = struct {
    requested_buf: [16]u8 = undefined,
    requested_len: u8 = 0,
    applied: AppliedReasoning,

    pub fn requested(self: *const HeaderTranslation) []const u8 {
        return self.requested_buf[0..self.requested_len];
    }
};

pub fn parseRawReasoning(capabilities_obj: ?std.json.ObjectMap) RawReasoning {
    const caps = capabilities_obj orelse return .{};
    const reasoning_val = caps.get("reasoning") orelse return .{};
    if (reasoning_val != .object) return .{};
    const obj = reasoning_val.object;

    const disable_supported = blk: {
        const disable_val = obj.get("disable") orelse break :blk false;
        if (disable_val != .object) break :blk false;
        break :blk boolField(disable_val.object.get("supported")) == true;
    };

    const default_effort: ?types.ReasoningEffort = blk: {
        const val = obj.get("default_effort") orelse break :blk null;
        if (val != .string) break :blk null;
        break :blk parseCanonicalEffort(val.string);
    };

    const efforts: EffortsField = blk: {
        const val = obj.get("efforts") orelse break :blk .missing;
        if (val != .array) break :blk .missing;
        if (val.array.items.len == 0) break :blk .empty;
        var levels = EffortsField.Levels{};
        for (val.array.items) |entry| {
            if (entry != .string) continue;
            const effort = parseCanonicalEffort(entry.string) orelse continue;
            if (effort == .none) continue;
            var seen = false;
            for (levels.slice()) |kept| {
                if (kept == effort) {
                    seen = true;
                    break;
                }
            }
            if (!seen and levels.len < MAX_POSITIVE_EFFORTS) {
                levels.buf[levels.len] = effort;
                levels.len += 1;
            }
        }
        if (levels.len == 0) break :blk .missing;
        break :blk .{ .levels = levels };
    };

    return .{
        .present = true,
        .supported = boolField(obj.get("supported")),
        .translated = boolField(obj.get("translated")),
        .efforts = efforts,
        .default_effort = default_effort,
        .disable_supported = disable_supported,
    };
}

pub fn evaluate(raw: RawReasoning, remembered: ?UserChoice, wire: WireProtocol) Evaluation {
    if (!raw.present or raw.supported != true or raw.translated != true) return .{};

    var result = Evaluation{};
    switch (raw.efforts) {
        .levels => |lv| {
            if (raw.disable_supported) result.pushOption(.off);
            for (lv.slice()) |effort| result.pushOption(.{ .level = effort });
            result.visible = true;
        },
        .empty => {
            if (!raw.disable_supported) {
                return .{ .visible = false, .always_on_hint = true, .request = .omit };
            }
            result.pushOption(.off);
            result.pushOption(.on);
            result.visible = true;
        },
        .missing => {
            if (!raw.disable_supported) {
                return .{ .visible = false, .always_on_hint = true, .request = .omit };
            }
            result.pushOption(.default);
            result.pushOption(.off);
            result.visible = true;
        },
    }

    if (remembered) |choice| {
        switch (choice) {
            .default => {
                if (containsOption(result.options(), .default)) {
                    result.current = .default;
                }
            },
            .off => {
                if (containsOption(result.options(), .off)) {
                    result.effective_choice = .off;
                    result.current = .off;
                }
            },
            .on => {
                if (containsOption(result.options(), .on)) {
                    result.effective_choice = .on;
                    result.current = .on;
                }
            },
            .level => |effort| {
                const candidate: OptionItem = .{ .level = effort };
                if (containsOption(result.options(), candidate)) {
                    result.effective_choice = .{ .level = effort };
                    result.current = candidate;
                }
            },
        }
    }

    if (result.effective_choice == null and result.current == null) {
        if (raw.default_effort) |default_effort| {
            if (default_effort == .none and containsOption(result.options(), .off)) {
                result.current = .off;
            } else if (raw.efforts == .empty and default_effort == .medium and containsOption(result.options(), .on)) {
                result.current = .on;
            } else if (default_effort != .none and containsOption(result.options(), .{ .level = default_effort })) {
                result.current = .{ .level = default_effort };
            } else {
                result.current = .default;
            }
        } else {
            result.current = .default;
        }
    }

    const effective = result.effective_choice orelse return result;
    result.request = switch (effective) {
        .default => .omit,
        .off => requestFieldsFor(.none, wire),
        .on => requestFieldsFor(.medium, wire),
        .level => |effort| if (effort == .none) .omit else requestFieldsFor(effort, wire),
    };
    return result;
}

pub fn requestFieldsFor(effort: ?types.ReasoningEffort, wire: WireProtocol) RequestFields {
    const e = effort orelse return .omit;
    if (e == .none) {
        return switch (wire) {
            .anthropic_messages => .{ .anthropic_messages = .disable },
            .openai_chat_completions => .{ .openai_chat_completions = .{ .reasoning_effort = .none } },
            .openai_responses => .{ .openai_responses = .{ .effort = .none } },
        };
    }
    return requestForPositiveEffort(e, wire);
}

pub fn parseResponseHeader(raw_head_bytes: []const u8) ?HeaderTranslation {
    var lines = std.mem.splitScalar(u8, raw_head_bytes, '\n');
    _ = lines.next() orelse return null;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "x-metask-reasoning")) continue;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        return parseHeaderValue(value);
    }
    return null;
}

fn parseHeaderValue(value: []const u8) ?HeaderTranslation {
    var has_translated = false;
    var applied: ?AppliedReasoning = null;
    var requested_slice: ?[]const u8 = null;

    var parts = std.mem.splitScalar(u8, value, ';');
    while (parts.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        if (std.mem.indexOfScalar(u8, part, '=')) |eq| {
            const key = std.mem.trim(u8, part[0..eq], " \t");
            const val = stripOptionalQuotes(std.mem.trim(u8, part[eq + 1 ..], " \t"));
            if (std.ascii.eqlIgnoreCase(key, "applied")) {
                if (std.ascii.eqlIgnoreCase(val, "default")) {
                    applied = .default;
                } else if (parseCanonicalEffortIgnoreCase(val)) |effort| {
                    applied = .{ .level = effort };
                } else {
                    return null;
                }
            } else if (std.ascii.eqlIgnoreCase(key, "requested")) {
                requested_slice = val;
            }
        } else if (std.ascii.eqlIgnoreCase(part, "translated")) {
            has_translated = true;
        }
    }

    if (!has_translated) return null;
    const resolved_applied = applied orelse return null;
    var out = HeaderTranslation{ .applied = resolved_applied };
    if (requested_slice) |req| {
        if (req.len > 0 and isVisibleAscii(req)) {
            const n = @min(req.len, out.requested_buf.len);
            @memcpy(out.requested_buf[0..n], req[0..n]);
            out.requested_len = @intCast(n);
        }
    }
    return out;
}

fn requestForPositiveEffort(effort: types.ReasoningEffort, wire: WireProtocol) RequestFields {
    return switch (wire) {
        .anthropic_messages => .{ .anthropic_messages = .{ .effort = effort } },
        .openai_chat_completions => .{ .openai_chat_completions = .{ .reasoning_effort = effort } },
        .openai_responses => .{ .openai_responses = .{ .effort = effort } },
    };
}

fn containsOption(options: []const OptionItem, wanted: OptionItem) bool {
    for (options) |item| {
        if (item.eql(wanted)) return true;
    }
    return false;
}

fn boolField(value: ?std.json.Value) ?bool {
    return switch (value orelse return null) {
        .bool => |b| b,
        else => null,
    };
}

fn parseCanonicalEffort(s: []const u8) ?types.ReasoningEffort {
    inline for (std.enums.values(types.ReasoningEffort)) |effort| {
        if (std.mem.eql(u8, s, effort.name())) return effort;
    }
    return null;
}

fn parseCanonicalEffortIgnoreCase(s: []const u8) ?types.ReasoningEffort {
    inline for (std.enums.values(types.ReasoningEffort)) |effort| {
        if (std.ascii.eqlIgnoreCase(s, effort.name())) return effort;
    }
    return null;
}

fn stripOptionalQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') {
        return s[1 .. s.len - 1];
    }
    return s;
}

fn isVisibleAscii(s: []const u8) bool {
    for (s) |b| {
        if (b < 0x21 or b > 0x7e) return false;
    }
    return true;
}

fn parseCapsForTest(allocator: std.mem.Allocator, json_text: []const u8) !RawReasoning {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json_text, .{});
    defer parsed.deinit();
    const caps: ?std.json.ObjectMap = if (parsed.value == .object) blk: {
        const field = parsed.value.object.get("capabilities") orelse break :blk null;
        break :blk if (field == .object) field.object else null;
    } else null;
    return parseRawReasoning(caps);
}

fn expectOptions(expected: []const OptionItem, actual: []const OptionItem) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| {
        try std.testing.expect(e.eql(a));
    }
}

test "T1 hy4-flash: levels with disable and default high" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true,"status":"supported"}}}}
    );
    const unchosen = evaluate(raw, null, .anthropic_messages);
    try std.testing.expect(unchosen.visible);
    try std.testing.expect(!unchosen.always_on_hint);
    try expectOptions(&.{ .off, .{ .level = .low }, .{ .level = .high } }, unchosen.options());
    try std.testing.expect(unchosen.current.?.eql(.{ .level = .high }));
    try std.testing.expect(unchosen.effective_choice == null);
    try std.testing.expectEqual(RequestFields.omit, unchosen.request);

    const off_eval = evaluate(raw, .off, .anthropic_messages);
    try std.testing.expect(off_eval.current.?.eql(.off));
    try std.testing.expectEqual(RequestFields.AnthropicMessages.disable, off_eval.request.anthropic_messages);

    const high_eval = evaluate(raw, .{ .level = .high }, .anthropic_messages);
    try std.testing.expect(high_eval.current.?.eql(.{ .level = .high }));
    try std.testing.expectEqual(types.ReasoningEffort.high, high_eval.request.anthropic_messages.effort);
}

test "T2 DeepSeek-V4.1-Flash-1017: preserves max without collapsing to xhigh" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","high","max"],"default_effort":"high","disable":{"supported":true,"status":"supported"}}}}
    );
    const unchosen = evaluate(raw, null, .anthropic_messages);
    try std.testing.expect(unchosen.visible);
    try expectOptions(&.{ .off, .{ .level = .low }, .{ .level = .high }, .{ .level = .max } }, unchosen.options());
    try std.testing.expect(unchosen.current.?.eql(.{ .level = .high }));
    try std.testing.expectEqual(RequestFields.omit, unchosen.request);

    const max_eval = evaluate(raw, .{ .level = .max }, .anthropic_messages);
    try std.testing.expectEqual(types.ReasoningEffort.max, max_eval.request.anthropic_messages.effort);
}

test "T3 glm-5.3-flash: levels without disable falls back when remembered off" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","high","max"],"default_effort":"max","disable":{"supported":false,"status":"unsupported"}}}}
    );
    const unchosen = evaluate(raw, null, .anthropic_messages);
    try std.testing.expect(unchosen.visible);
    try expectOptions(&.{ .{ .level = .low }, .{ .level = .high }, .{ .level = .max } }, unchosen.options());
    try std.testing.expect(unchosen.current.?.eql(.{ .level = .max }));
    try std.testing.expectEqual(RequestFields.omit, unchosen.request);

    const carried_off = evaluate(raw, .off, .anthropic_messages);
    try std.testing.expect(carried_off.effective_choice == null);
    try std.testing.expect(carried_off.current.?.eql(.{ .level = .max }));
    try std.testing.expectEqual(RequestFields.omit, carried_off.request);
}

test "T4 mimo-v2.6-pro: empty efforts with disable offers off and on" {
    const raw_off_default = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"none","disable":{"supported":true,"status":"supported"}}}}
    );
    const unchosen = evaluate(raw_off_default, null, .anthropic_messages);
    try std.testing.expect(unchosen.visible);
    try expectOptions(&.{ .off, .on }, unchosen.options());
    try std.testing.expect(unchosen.current.?.eql(.off));
    try std.testing.expectEqual(RequestFields.omit, unchosen.request);

    const chosen_on = evaluate(raw_off_default, .on, .anthropic_messages);
    try std.testing.expect(chosen_on.current.?.eql(.on));
    try std.testing.expectEqual(types.ReasoningEffort.medium, chosen_on.request.anthropic_messages.effort);

    const chosen_off = evaluate(raw_off_default, .off, .anthropic_messages);
    try std.testing.expectEqual(RequestFields.AnthropicMessages.disable, chosen_off.request.anthropic_messages);

    const raw_on_default = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":true}}}}
    );
    const unchosen_on = evaluate(raw_on_default, null, .anthropic_messages);
    try std.testing.expect(unchosen_on.current.?.eql(.on));
    try std.testing.expectEqual(RequestFields.omit, unchosen_on.request);
}

test "T5 mimo-v2.6-flash: empty efforts without disable is hidden with always_on_hint" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":[],"default_effort":"medium","disable":{"supported":false}}}}
    );
    for ([_]?UserChoice{ null, .default, .off, .on, .{ .level = .high } }) |choice| {
        const eval = evaluate(raw, choice, .anthropic_messages);
        try std.testing.expect(!eval.visible);
        try std.testing.expect(eval.always_on_hint);
        try std.testing.expectEqual(@as(usize, 0), eval.options().len);
        try std.testing.expect(eval.current == null);
        try std.testing.expectEqual(RequestFields.omit, eval.request);
    }
}

test "T6 gemini-3.8-flash: missing reasoning object hides control and omits request fields" {
    const raw = try parseCapsForTest(std.testing.allocator, "{}");
    try std.testing.expect(!raw.present);
    const eval = evaluate(raw, .{ .level = .high }, .anthropic_messages);
    try std.testing.expect(!eval.visible);
    try std.testing.expect(!eval.always_on_hint);
    try std.testing.expectEqual(@as(usize, 0), eval.options().len);
    try std.testing.expect(eval.current == null);
    try std.testing.expectEqual(RequestFields.omit, eval.request);
}

test "T7 supported or translated false or missing hides control and omits request fields" {
    const cases = [_][]const u8{
        \\{"capabilities":{"reasoning":{"supported":true,"translated":false,"efforts":["low","high"],"disable":{"supported":true}}}}
        ,
        \\{"capabilities":{"reasoning":{"supported":true,"efforts":["low","high"],"disable":{"supported":true}}}}
        ,
        \\{"capabilities":{"reasoning":{"supported":false,"translated":true,"efforts":["low","high"],"disable":{"supported":true}}}}
        ,
        \\{"capabilities":{"reasoning":{"translated":true,"efforts":["low","high"],"disable":{"supported":true}}}}
        ,
        \\{"capabilities":{"reasoning":{"supported":"true","translated":"true","efforts":["low","high"],"disable":{"supported":true}}}}
    };
    for (cases) |json| {
        const raw = try parseCapsForTest(std.testing.allocator, json);
        const eval = evaluate(raw, .{ .level = .high }, .anthropic_messages);
        try std.testing.expect(!eval.visible);
        try std.testing.expect(!eval.always_on_hint);
        try std.testing.expectEqual(@as(usize, 0), eval.options().len);
        try std.testing.expectEqual(RequestFields.omit, eval.request);
    }
}

test "T8 missing efforts field with disable supported offers default and off" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"disable":{"supported":true}}}}
    );
    const unchosen = evaluate(raw, null, .anthropic_messages);
    try std.testing.expect(unchosen.visible);
    try expectOptions(&.{ .default, .off }, unchosen.options());
    try std.testing.expect(unchosen.current.?.eql(.default));
    try std.testing.expectEqual(RequestFields.omit, unchosen.request);

    const chosen_default = evaluate(raw, .default, .anthropic_messages);
    try std.testing.expect(chosen_default.current.?.eql(.default));
    try std.testing.expect(chosen_default.effective_choice == null);
    try std.testing.expectEqual(RequestFields.omit, chosen_default.request);

    const chosen_off = evaluate(raw, .off, .anthropic_messages);
    try std.testing.expect(chosen_off.current.?.eql(.off));
    try std.testing.expectEqual(RequestFields.AnthropicMessages.disable, chosen_off.request.anthropic_messages);

    const raw_default_none = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"default_effort":"none","disable":{"supported":true}}}}
    );
    const unchosen_none = evaluate(raw_default_none, null, .anthropic_messages);
    try std.testing.expect(unchosen_none.current.?.eql(.off));
    try std.testing.expectEqual(RequestFields.omit, unchosen_none.request);
}

test "T9 missing efforts field without disable is hidden with always_on_hint" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"disable":{"supported":false}}}}
    );
    const eval = evaluate(raw, .off, .anthropic_messages);
    try std.testing.expect(!eval.visible);
    try std.testing.expect(eval.always_on_hint);
    try std.testing.expectEqual(@as(usize, 0), eval.options().len);
    try std.testing.expectEqual(RequestFields.omit, eval.request);
}

test "T10 missing or unlisted default_effort displays default and omits until chosen" {
    const cases = [_][]const u8{
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"disable":{"supported":true}}}}
        ,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"medium","disable":{"supported":true}}}}
    };
    for (cases) |json| {
        const raw = try parseCapsForTest(std.testing.allocator, json);
        const unchosen = evaluate(raw, null, .anthropic_messages);
        try std.testing.expect(unchosen.visible);
        try expectOptions(&.{ .off, .{ .level = .low }, .{ .level = .high } }, unchosen.options());
        try std.testing.expect(unchosen.current.?.eql(.default));
        try std.testing.expectEqual(RequestFields.omit, unchosen.request);

        const chosen_low = evaluate(raw, .{ .level = .low }, .anthropic_messages);
        try std.testing.expect(chosen_low.current.?.eql(.{ .level = .low }));
        try std.testing.expectEqual(types.ReasoningEffort.low, chosen_low.request.anthropic_messages.effort);
    }
}

test "T11 full seven-effort vocabulary preserves order and distinguishes minimal xhigh max" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["minimal","low","medium","high","xhigh","max"],"default_effort":"minimal","disable":{"supported":true}}}}
    );
    const unchosen = evaluate(raw, null, .anthropic_messages);
    try std.testing.expect(unchosen.visible);
    try expectOptions(&.{
        .off,
        .{ .level = .minimal },
        .{ .level = .low },
        .{ .level = .medium },
        .{ .level = .high },
        .{ .level = .xhigh },
        .{ .level = .max },
    }, unchosen.options());
    try std.testing.expect(unchosen.current.?.eql(.{ .level = .minimal }));
    try std.testing.expectEqual(RequestFields.omit, unchosen.request);

    try std.testing.expectEqual(
        types.ReasoningEffort.minimal,
        evaluate(raw, .{ .level = .minimal }, .anthropic_messages).request.anthropic_messages.effort,
    );
    try std.testing.expectEqual(
        types.ReasoningEffort.xhigh,
        evaluate(raw, .{ .level = .xhigh }, .anthropic_messages).request.anthropic_messages.effort,
    );
    try std.testing.expectEqual(
        types.ReasoningEffort.max,
        evaluate(raw, .{ .level = .max }, .anthropic_messages).request.anthropic_messages.effort,
    );
}

test "T12 all three wire protocols map off and positive efforts per gateway spec" {
    const raw = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","high"],"default_effort":"high","disable":{"supported":true}}}}
    );

    try std.testing.expectEqual(
        RequestFields.AnthropicMessages.disable,
        evaluate(raw, .off, .anthropic_messages).request.anthropic_messages,
    );
    try std.testing.expectEqual(
        types.ReasoningEffort.high,
        evaluate(raw, .{ .level = .high }, .anthropic_messages).request.anthropic_messages.effort,
    );

    try std.testing.expectEqual(
        types.ReasoningEffort.none,
        evaluate(raw, .off, .openai_chat_completions).request.openai_chat_completions.reasoning_effort,
    );
    try std.testing.expectEqual(
        types.ReasoningEffort.high,
        evaluate(raw, .{ .level = .high }, .openai_chat_completions).request.openai_chat_completions.reasoning_effort,
    );

    try std.testing.expectEqual(
        types.ReasoningEffort.none,
        evaluate(raw, .off, .openai_responses).request.openai_responses.effort,
    );
    try std.testing.expectEqual(
        types.ReasoningEffort.high,
        evaluate(raw, .{ .level = .high }, .openai_responses).request.openai_responses.effort,
    );
}

test "parseRawReasoning ignores disable.status, deduplicates efforts, and degrades unknown-only arrays to missing" {
    const status_ignored = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["low","none","low","ultra","high"],"default_effort":"off","disable":{"supported":false,"status":"supported"}}}}
    );
    try std.testing.expect(!status_ignored.disable_supported);
    try std.testing.expect(status_ignored.default_effort == null);
    try std.testing.expectEqualSlices(types.ReasoningEffort, &.{ .low, .high }, status_ignored.efforts.levels.slice());

    const unknown_only = try parseCapsForTest(std.testing.allocator,
        \\{"capabilities":{"reasoning":{"supported":true,"translated":true,"efforts":["none","ultra"],"disable":{"supported":true}}}}
    );
    try std.testing.expectEqual(EffortsField.missing, unknown_only.efforts);
    const eval = evaluate(unknown_only, null, .anthropic_messages);
    try expectOptions(&.{ .default, .off }, eval.options());
}

test "parseResponseHeader parses valid X-Metask-Reasoning values and ignores malformed headers" {
    const high = parseResponseHeader(
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: text/event-stream\r\n" ++
            "X-Metask-Reasoning: translated; requested=medium; applied=high\r\n" ++
            "\r\n",
    ) orelse return error.ExpectedHeader;
    try std.testing.expectEqualStrings("medium", high.requested());
    try std.testing.expectEqual(types.ReasoningEffort.high, high.applied.level);

    const low = parseResponseHeader(
        "HTTP/1.1 200 OK\r\n" ++
            "x-metask-reasoning: TRANSLATED; REQUESTED=\"none\"; APPLIED=\"low\"\r\n" ++
            "\r\n",
    ) orelse return error.ExpectedHeader;
    try std.testing.expectEqualStrings("none", low.requested());
    try std.testing.expectEqual(types.ReasoningEffort.low, low.applied.level);

    const fallback_default = parseResponseHeader(
        "HTTP/1.1 200 OK\r\n" ++
            "X-Metask-Reasoning: translated; requested=none; applied=default\r\n" ++
            "\r\n",
    ) orelse return error.ExpectedHeader;
    try std.testing.expectEqualStrings("none", fallback_default.requested());
    try std.testing.expectEqual(AppliedReasoning.default, fallback_default.applied);

    const no_requested = parseResponseHeader(
        "HTTP/1.1 200 OK\r\n" ++
            "X-Metask-Reasoning: translated; applied=minimal\r\n" ++
            "\r\n",
    ) orelse return error.ExpectedHeader;
    try std.testing.expectEqualStrings("", no_requested.requested());
    try std.testing.expectEqual(types.ReasoningEffort.minimal, no_requested.applied.level);

    const long_requested = parseResponseHeader(
        "HTTP/1.1 200 OK\r\n" ++
            "X-Metask-Reasoning: translated; requested=abcdefghijklmnopqrst; applied=xhigh\r\n" ++
            "\r\n",
    ) orelse return error.ExpectedHeader;
    try std.testing.expectEqualStrings("abcdefghijklmnop", long_requested.requested());
    try std.testing.expectEqual(types.ReasoningEffort.xhigh, long_requested.applied.level);

    const dirty_requested = parseResponseHeader(
        "HTTP/1.1 200 OK\r\n" ++
            "X-Metask-Reasoning: translated; requested=bad\x07val; applied=max\r\n" ++
            "\r\n",
    ) orelse return error.ExpectedHeader;
    try std.testing.expectEqualStrings("", dirty_requested.requested());
    try std.testing.expectEqual(types.ReasoningEffort.max, dirty_requested.applied.level);

    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nX-Metask-Reasoning: garbage\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nX-Metask-Reasoning: requested=medium; applied=high\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nX-Metask-Reasoning: translated; requested=medium\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nX-Metask-Reasoning: translated; applied=ultra\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nX-Metask-Reasoning: translated; applied=off\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\nX-Metask-Reasoning: translated; applied=high\x1b\r\n\r\n") == null);
    try std.testing.expect(parseResponseHeader("HTTP/1.1 200 OK\r\n\r\nX-Metask-Reasoning: translated; applied=high\r\n") == null);
}
