const std = @import("std");

pub const ReasoningEffort = enum {
    none,
    minimal,
    low,
    medium,
    high,
    xhigh,
    /// Above `xhigh`. OpenAI's GPT-6 family accepts both as distinct levels;
    /// a route whose top level is called "max" (GLM, Kimi, Anthropic) sends
    /// `xhigh` and `max` the same way.
    max,

    pub fn parse(s: []const u8) ?ReasoningEffort {
        if (std.ascii.eqlIgnoreCase(s, "none") or std.ascii.eqlIgnoreCase(s, "off")) return .none;
        if (std.ascii.eqlIgnoreCase(s, "minimal")) return .minimal;
        if (std.ascii.eqlIgnoreCase(s, "low")) return .low;
        if (std.ascii.eqlIgnoreCase(s, "medium") or std.ascii.eqlIgnoreCase(s, "med")) return .medium;
        if (std.ascii.eqlIgnoreCase(s, "high")) return .high;
        if (std.ascii.eqlIgnoreCase(s, "xhigh")) return .xhigh;
        if (std.ascii.eqlIgnoreCase(s, "max")) return .max;
        return null;
    }

    pub fn name(self: ReasoningEffort) []const u8 {
        return switch (self) {
            .none => "none",
            .minimal => "minimal",
            .low => "low",
            .medium => "medium",
            .high => "high",
            .xhigh => "xhigh",
            .max => "max",
        };
    }

    pub fn active(self: ReasoningEffort) bool {
        return self != .none;
    }
};

/// 顶档(内部 `.xhigh`)在某条路由上的叫法,或只能开关的路由叫 on / off。neutral = 目录没说、或用 OpenAI 词汇 xhigh。
pub const EffortVocabulary = enum { neutral, max, on_off };

/// 给人看的档位标签:顶档按路由词汇,其余档位各家叫法一致;只能开关的路由叫 on / off。
pub fn effortLabel(vocabulary: EffortVocabulary, effort: ReasoningEffort) []const u8 {
    return switch (vocabulary) {
        .on_off => if (effort.active()) "on" else "off",
        .max => if (effort == .xhigh) "max" else effort.name(),
        .neutral => effort.name(),
    };
}

test "ReasoningEffort.active treats minimal and all positive efforts as active and only none as inactive" {
    try std.testing.expect(!ReasoningEffort.none.active());
    inline for (.{
        ReasoningEffort.minimal,
        ReasoningEffort.low,
        ReasoningEffort.medium,
        ReasoningEffort.high,
        ReasoningEffort.xhigh,
        ReasoningEffort.max,
    }) |effort| {
        try std.testing.expect(effort.active());
        try std.testing.expectEqualStrings("on", effortLabel(.on_off, effort));
    }
    try std.testing.expectEqualStrings("off", effortLabel(.on_off, .none));
}
