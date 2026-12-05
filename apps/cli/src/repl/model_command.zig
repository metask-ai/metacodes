//! `/model` command helpers.
//!
//! This module keeps model grouping/capability logic pure enough to test. The
//! REPL layer is responsible for rendering and mutating App state.

const std = @import("std");
const model_name = @import("metacodes-base").api.model_name;
const types = @import("metacodes-internal").types;

pub const Capability = enum { web_search, server_tool, extended_thinking, prompt_cache, structured_output };

pub const unavailable_reason = "model not available for current provider";

pub const Candidate = struct {
    id: []const u8,
    provider: types.ProviderKind,
};

pub const Query = union(enum) {
    help,
    use_model: []const u8,
    unknown: []const u8,
};

pub fn parseQuery(rest_raw: []const u8) Query {
    const rest = std.mem.trim(u8, rest_raw, " \t\r\n");
    if (rest.len == 0 or std.mem.eql(u8, rest, "help") or std.mem.eql(u8, rest, "--help") or std.mem.eql(u8, rest, "-h")) return .help;
    if (takeWord(rest, "use")) |arg| return .{ .use_model = arg };
    if (takeWord(rest, "select")) |arg| return .{ .use_model = arg };
    if (looksLikeModelId(rest)) return .{ .use_model = rest };
    return .{ .unknown = rest };
}

fn takeWord(rest: []const u8, word: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest, word)) return null;
    if (rest.len == word.len) return "";
    if (rest[word.len] != ' ' and rest[word.len] != '\t') return null;
    return std.mem.trim(u8, rest[word.len + 1 ..], " \t\r\n");
}

pub fn providerForModel(model: []const u8) ?types.ProviderKind {
    if (model_name.startsWithIgnoreCase(model, "claude-")) return .anthropic;
    if (model_name.startsWithIgnoreCase(model, "gpt") or model_name.startsWithIgnoreCase(model, "o1") or model_name.startsWithIgnoreCase(model, "o3")) return .openai;
    if (model_name.startsWithIgnoreCase(model, "gemini")) return .gemini;
    return null;
}

pub fn resolveTier(tiers: anytype, requested: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, requested, " \t");
    const table = tiers orelse return trimmed;
    const spec = if (namesTier(trimmed, "low", "haiku"))
        &table.low
    else if (namesTier(trimmed, "mid", "sonnet"))
        &table.mid
    else if (namesTier(trimmed, "high", "opus"))
        &table.high
    else
        return trimmed;
    return spec.model orelse trimmed;
}

fn namesTier(name: []const u8, tier: []const u8, alias: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, tier) or std.ascii.eqlIgnoreCase(name, alias);
}

pub fn looksLikeModelId(model: []const u8) bool {
    return providerForModel(model) != null or std.mem.indexOfScalar(u8, model, '-') != null;
}

pub fn collectCandidates(
    allocator: std.mem.Allocator,
    current_provider: types.ProviderKind,
    catalog_entries: anytype,
) ![]Candidate {
    var out: std.ArrayList(Candidate) = .empty;
    errdefer out.deinit(allocator);

    for (catalog_entries) |e| {
        try appendIfMissing(allocator, &out, .{ .id = e.model_id, .provider = current_provider });
    }
    return try out.toOwnedSlice(allocator);
}

fn appendIfMissing(allocator: std.mem.Allocator, out: *std.ArrayList(Candidate), c: Candidate) !void {
    for (out.items) |existing| {
        if (std.mem.eql(u8, existing.id, c.id)) return;
    }
    try out.append(allocator, c);
}

pub fn groupForModel(model: []const u8) []const u8 {
    if (model_name.containsIgnoreCase(model, "opus")) return "opus";
    if (model_name.containsIgnoreCase(model, "sonnet")) return "sonnet";
    if (model_name.containsIgnoreCase(model, "haiku")) return "haiku";
    if (model_name.startsWithIgnoreCase(model, "gpt") or model_name.startsWithIgnoreCase(model, "o1") or model_name.startsWithIgnoreCase(model, "o3")) return "openai";
    if (model_name.startsWithIgnoreCase(model, "gemini")) return "gemini";
    if (model_name.startsWithIgnoreCase(model, "claude-")) return "claude";
    return "other";
}

pub fn supports(app: anytype, model: []const u8, cap: Capability) bool {
    return switch (app.config.provider_kind) {
        .anthropic => clientSupports(&app.api_client, model, cap),
        .openai => clientSupports(&app.openai_client.?, model, cap),
        .gemini => clientSupports(&app.gemini_client.?, model, cap),
        .bedrock => clientSupports(&app.bedrock_client.?, model, cap),
    };
}

fn clientSupports(client: anytype, model: []const u8, cap: Capability) bool {
    return switch (cap) {
        .web_search => client.supportsForModel(.web_search, model),
        .server_tool => client.supportsForModel(.server_tool, model),
        .extended_thinking => client.supportsForModel(.extended_thinking, model),
        .prompt_cache => client.supportsForModel(.prompt_cache, model),
        .structured_output => client.supportsForModel(.structured_output, model),
    };
}

pub fn isKnownCandidate(candidates: []const Candidate, model: []const u8) bool {
    for (candidates) |c| {
        if (model_name.eqlIgnoreCase(c.id, model)) return true;
    }
    return false;
}

pub fn canUseInCurrentProvider(current_provider: types.ProviderKind, candidates: []const Candidate, model: []const u8) bool {
    for (candidates) |c| {
        if (model_name.eqlIgnoreCase(c.id, model)) return c.provider == current_provider;
    }
    return providerForModel(model) == current_provider;
}

test "parseQuery takes help and a model to use, and no list, group or capability selector" {
    try std.testing.expect(parseQuery("") == .help);
    try std.testing.expect(parseQuery("help") == .help);
    try std.testing.expect(parseQuery("use claude-sonnet-4-20250514") == .use_model);
    try std.testing.expect(parseQuery("select o3") == .use_model);
    try std.testing.expect(parseQuery("claude-sonnet-4-20250514") == .use_model);
    try std.testing.expect(parseQuery("o3") == .use_model);
    for ([_][]const u8{ "list", "sonnet", "thinking", "group anthropic", "family opus", "provider openai", "capability thinking", "cap web" }) |selector| {
        try std.testing.expect(parseQuery(selector) == .unknown);
    }
}

test "collectCandidates lists each server catalog model once and nothing else, and the provider guard still takes the provider's own ids" {
    const Entry = struct { model_id: []const u8, max_tokens: ?u32, max_input_tokens: ?u32 };
    const entries = [_]Entry{
        .{ .model_id = "claude-custom-1", .max_tokens = 123, .max_input_tokens = 456 },
        .{ .model_id = "claude-sonnet-4-20250514", .max_tokens = 32_000, .max_input_tokens = null },
        .{ .model_id = "claude-sonnet-4-20250514", .max_tokens = 32_000, .max_input_tokens = null },
    };
    const list = try collectCandidates(std.testing.allocator, .anthropic, &entries);
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expect(isKnownCandidate(list, "claude-custom-1"));
    try std.testing.expect(isKnownCandidate(list, "claude-sonnet-4-20250514"));
    try std.testing.expect(!isKnownCandidate(list, "claude-opus-4-6"));
    try std.testing.expect(canUseInCurrentProvider(.anthropic, list, "claude-custom-1"));
    try std.testing.expect(canUseInCurrentProvider(.anthropic, list, "claude-opus-4-6"));
    try std.testing.expect(!canUseInCurrentProvider(.anthropic, list, "gpt-4o"));
}

test "provider checks follow the model id and tiers resolve through the table" {
    try std.testing.expect(providerForModel("gpt-4o").? == .openai);
    try std.testing.expect(providerForModel("claude-opus-4-6").? == .anthropic);
    try std.testing.expect(providerForModel("glm-5") == null);
    const Spec = struct { model: ?[]u8 = null };
    const Tiers = struct { low: Spec = .{}, mid: Spec = .{}, high: Spec = .{} };
    var high = "gpt-5.6-sol".*;
    const tiers: ?*const Tiers = &.{ .high = .{ .model = &high } };
    try std.testing.expectEqualStrings("gpt-5.6-sol", resolveTier(tiers, " high "));
    try std.testing.expectEqualStrings("gpt-5.6-sol", resolveTier(tiers, "opus"));
    try std.testing.expectEqualStrings("low", resolveTier(tiers, "low"));
    try std.testing.expectEqualStrings("mid", resolveTier(@as(?*const Tiers, null), "mid"));
    try std.testing.expectEqualStrings("gpt-4o", resolveTier(tiers, "gpt-4o"));
    try std.testing.expect(providerForModel("gemini-2.5-pro").? == .gemini);
    for ([_][]const u8{ @embedFile("model_command.zig"), @embedFile("../main.zig") }) |source| {
        for (model_name.case_sensitive_model_matches) |needle| try std.testing.expect(std.mem.indexOf(u8, source, needle) == null);
    }
}
