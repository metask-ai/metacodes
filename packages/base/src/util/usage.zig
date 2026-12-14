const std = @import("std");
const pricing = @import("pricing.zig");

const UsageDelta = @import("token_counts.zig").UsageDelta;

pub const UsageTotals = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_input_tokens: u64 = 0,
    cache_creation_input_tokens: u64 = 0,

    pub fn apply(self: *UsageTotals, d: UsageDelta) void {
        self.input_tokens += d.input_tokens;
        self.output_tokens += d.output_tokens;
        self.cache_read_input_tokens += d.cache_read_input_tokens;
        self.cache_creation_input_tokens += d.cache_creation_input_tokens;
    }

    pub fn costUsd(self: *const UsageTotals, model: []const u8) f64 {
        return pricing.computeCost(
            pricing.effectiveRates(model),
            self.input_tokens,
            self.output_tokens,
            self.cache_read_input_tokens,
            self.cache_creation_input_tokens,
        );
    }
};

pub fn waitText(buffer: []u8, seconds: u64) []const u8 {
    if (seconds < 60) return "in under a minute";
    // Rounded up; `(seconds + 59) / 60` would overflow near the u64 limit.
    const minutes = seconds / 60 + @intFromBool(seconds % 60 != 0);
    if (minutes < 60) return std.fmt.bufPrint(buffer, "in about {d} min", .{minutes}) catch "later";
    const hours = minutes / 60;
    const rest = minutes % 60;
    if (rest == 0) return std.fmt.bufPrint(buffer, "in about {d} h", .{hours}) catch "later";
    return std.fmt.bufPrint(buffer, "in about {d} h {d} min", .{ hours, rest }) catch "later";
}

test "UsageTotals.apply 累加四项" {
    var t = UsageTotals{};
    t.apply(.{ .input_tokens = 10, .output_tokens = 5, .cache_read_input_tokens = 2, .cache_creation_input_tokens = 1 });
    t.apply(.{ .input_tokens = 3, .output_tokens = 4 });
    try std.testing.expectEqual(@as(u64, 13), t.input_tokens);
    try std.testing.expectEqual(@as(u64, 9), t.output_tokens);
    try std.testing.expectEqual(@as(u64, 2), t.cache_read_input_tokens);
}
