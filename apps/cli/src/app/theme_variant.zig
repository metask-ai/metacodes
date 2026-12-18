const std = @import("std");

pub const Variant = enum { auto, dark, light, monochrome };

pub fn parseVariant(s: []const u8) ?Variant {
    if (std.mem.eql(u8, s, "auto")) return .auto;
    if (std.mem.eql(u8, s, "dark")) return .dark;
    if (std.mem.eql(u8, s, "light")) return .light;
    if (std.mem.eql(u8, s, "mono") or std.mem.eql(u8, s, "monochrome")) return .monochrome;
    return null;
}

pub fn variantName(v: Variant) []const u8 {
    return @tagName(v);
}

const testing = std.testing;

test "parseVariant 支持别名" {
    try testing.expectEqual(Variant.dark, parseVariant("dark").?);
    try testing.expectEqual(Variant.light, parseVariant("light").?);
    try testing.expectEqual(Variant.monochrome, parseVariant("mono").?);
    try testing.expectEqual(Variant.monochrome, parseVariant("monochrome").?);
    try testing.expectEqual(Variant.auto, parseVariant("auto").?);
    try testing.expect(parseVariant("rainbow") == null);
}
