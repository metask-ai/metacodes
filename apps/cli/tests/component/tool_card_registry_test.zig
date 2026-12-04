const std = @import("std");
const testing = std.testing;
const cc = @import("cc");
const core = @import("test_core");

const tool_card = cc.tool_card;
const capture = cc.tui_test_capture;
const theme_mod = cc.tui_theme;

test "registered tools are visible except for the exact opt-outs" {
    const a = testing.allocator;
    for (core.tools.registry) |entry| {
        const hidden = std.mem.eql(u8, entry.name, "AskUserQuestion") or
            std.mem.eql(u8, entry.name, "Skill") or
            std.mem.eql(u8, entry.name, "TaskGet") or
            std.mem.eql(u8, entry.name, "TaskList") or
            std.mem.eql(u8, entry.name, "TaskOutput") or
            std.mem.eql(u8, entry.name, "TaskBatch");
        const start_only = std.mem.eql(u8, entry.name, "Task");
        const result_only = std.mem.eql(u8, entry.name, "TaskCreate") or
            std.mem.eql(u8, entry.name, "TaskUpdate") or
            std.mem.eql(u8, entry.name, "TaskStop");
        try testing.expectEqual(!hidden and !result_only, tool_card.showStartCard(entry.name));
        try testing.expectEqual(if (hidden or start_only) tool_card.ResultRenderMode.hidden else .summary, tool_card.resultRenderMode(entry.name));
        const generic = tool_card.classifyCard(entry.name) == .generic_live;
        const content = if (generic) "{\"status\":\"ok\\u001b[2J\\u0007\"}" else "ok";
        const output = try tool_card.renderResult(a, theme_mod.monochrome, entry.name, "{}", content, .ok, 0, .{});
        defer a.free(output);
        try testing.expectEqual(hidden or start_only, output.len == 0);
        if (generic) {
            try capture.expectContains(output, "status: ok");
            try testing.expect(std.mem.indexOfScalar(u8, output, 0x1b) == null);
            try testing.expect(std.mem.indexOfScalar(u8, output, 0x07) == null);
            try testing.expect(std.mem.indexOf(u8, output, "{\"status\"") == null);
        }
    }
}
