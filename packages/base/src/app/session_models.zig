const std = @import("std");
const model_name = @import("../api/model_name.zig");

pub const ProviderKind = enum { anthropic, openai, gemini, bedrock };

pub const Candidate = struct {
    id: []const u8,
    provider: ProviderKind,
};

pub fn providerForModel(model: []const u8) ?ProviderKind {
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

pub fn collectCandidates(
    allocator: std.mem.Allocator,
    current_provider: ProviderKind,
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

pub fn isKnownCandidate(candidates: []const Candidate, model: []const u8) bool {
    for (candidates) |c| {
        if (model_name.eqlIgnoreCase(c.id, model)) return true;
    }
    return false;
}

pub fn canUseInCurrentProvider(current_provider: ProviderKind, candidates: []const Candidate, model: []const u8) bool {
    for (candidates) |c| {
        if (model_name.eqlIgnoreCase(c.id, model)) return c.provider == current_provider;
    }
    return providerForModel(model) == current_provider;
}
