const std = @import("std");
const sdk = @import("agentcore-sdk");

pub const schema_version = @import("metacodes-base").wire_v1.SCHEMA_VERSION;

pub const Error = error{ OutOfMemory, InvalidEvent };

pub fn fromAbiEvent(gpa: std.mem.Allocator, run_id: ?u64, event_json: []const u8) Error![]u8 {
    const event = try split(event_json);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    w.print("{{\"v\":{d},\"type\":\"{s}\"", .{ schema_version, event.tag }) catch return error.OutOfMemory;
    if (run_id) |id| w.print(",\"run_id\":{d}", .{id}) catch return error.OutOfMemory;
    w.print(",\"data\":{s}}}", .{if (carriesNoPayload(event.tag)) "null" else event.payload}) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn carriesNoPayload(tag: []const u8) bool {
    inline for (@typeInfo(sdk.CoreEvent).@"union".fields) |field| {
        if (field.type == void and std.mem.eql(u8, tag, field.name)) return true;
    }
    return false;
}

const Split = struct { tag: []const u8, payload: []const u8 };

fn split(event_json: []const u8) Error!Split {
    const json = std.mem.trim(u8, event_json, " \t\r\n");
    if (json.len < 6 or json[0] != '{' or json[1] != '"' or json[json.len - 1] != '}') return error.InvalidEvent;
    const tag_end = std.mem.indexOfScalarPos(u8, json, 2, '"') orelse return error.InvalidEvent;
    const tag = json[2..tag_end];
    for (tag) |c| if (!(std.ascii.isLower(c) or c == '_')) return error.InvalidEvent;
    if (tag_end + 1 >= json.len or json[tag_end + 1] != ':') return error.InvalidEvent;
    const payload = json[tag_end + 2 .. json.len - 1];
    if (payload.len == 0) return error.InvalidEvent;
    return .{ .tag = tag, .payload = payload };
}

test "an ABI event becomes a wire v1 line with its tag, run id and payload unchanged" {
    const a = std.testing.allocator;
    const line = try fromAbiEvent(a, 7, "{\"tool_progress\":{\"id\":\"t1\",\"text\":\"half\"}}");
    defer a.free(line);
    try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"tool_progress\",\"run_id\":7,\"data\":{\"id\":\"t1\",\"text\":\"half\"}}", line);
    const outside = try fromAbiEvent(a, null, "{\"text_chunk\":\"hi\"}");
    defer a.free(outside);
    try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"text_chunk\",\"data\":\"hi\"}", outside);
    const done = try fromAbiEvent(a, 3, "{\"stream_done\":{}}");
    defer a.free(done);
    try std.testing.expectEqualStrings("{\"v\":1,\"type\":\"stream_done\",\"run_id\":3,\"data\":null}", done);
    try std.testing.expectError(error.InvalidEvent, fromAbiEvent(a, 1, "[]"));
    try std.testing.expectError(error.InvalidEvent, fromAbiEvent(a, 1, "{\"Bad\":1}"));
}
