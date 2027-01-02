const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;

pub const omitted_over_deep_json = std.fmt.comptimePrint(
    "{{\"_omitted\":\"Original tool arguments were omitted because they exceeded the maximum JSON nesting depth ({d} levels).\"}}",
    .{json_depth.max_depth},
);

pub fn isOverDeep(raw: []const u8) bool {
    return json_depth.exceeds(raw, json_depth.max_depth);
}

pub fn sanitizeObject(raw: []const u8) []const u8 {
    return if (isOverDeep(raw)) omitted_over_deep_json else raw;
}
