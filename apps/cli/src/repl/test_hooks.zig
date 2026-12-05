const std = @import("std");
const cmd_output = @import("cmd_output.zig");
const msg_queue_mod = @import("msg_queue.zig");
const render_region_mod = @import("tui/render_region.zig");
const session_theme = @import("tui/session_theme.zig");
const tui_term_root = @import("tui/term.zig");
const abi_panels = @import("abi_panels.zig");
const abi_session = @import("../abi_session.zig");
const util_time = @import("metacodes-base").util.time;

const ENV = "METACODES_TEST_HOOKS";

pub const Fixtures = struct {
    panels: *abi_panels.Panels,
    session: *abi_session.Session,
};

pub fn handle(app: anytype, allocator: std.mem.Allocator, msg_queue: *msg_queue_mod.MsgQueue, tty: bool, line: []const u8, fixtures: Fixtures) bool {
    if (std.c.getenv(ENV) == null) return false;
    const panels = fixtures.panels;
    if (std.mem.eql(u8, line, "/task-test") or std.mem.startsWith(u8, line, "/task-test:")) {
        const label = if (line.len > 11) line[11..] else "test task running";
        panels.addFixtureTask(label, .in_progress, util_time.nowMs()) catch cmd_output.print("[task-test] create failed\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/task-test-done") or std.mem.startsWith(u8, line, "/task-test-done:")) {
        const label = if (line.len > 16) line[16..] else "test task done";
        panels.addFixtureTask(label, .completed, util_time.nowMs()) catch cmd_output.print("[task-test-done] create failed\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/agent-test") or std.mem.startsWith(u8, line, "/agent-test:")) {
        const desc = if (line.len > 12) line[12..] else "inspect repo";
        panels.addFixtureJob(fixtureJob(desc, 1, 17300, "Read", "{\"file_path\":\"/Users/x/mod0.py\"}", .running)) catch cmd_output.print("[agent-test] push failed\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/agent-test-multi")) {
        panels.addFixtureJob(fixtureJob("Summarize mod0.py", 1, 17300, "Read", "{\"file_path\":\"/Users/x/mod0.py\"}", .running)) catch {};
        panels.addFixtureJob(fixtureJob("Summarize mod1.py", 0, 0, "", "", .running)) catch {};
        panels.addFixtureJob(fixtureJob("Summarize mod2.py", 3, 17700, "", "", .done)) catch {};
        panels.setFixtureOutput(
            \\⏺ 我来分析 mod0.py 的结构。
            \\  ⎿ Read: /Users/x/mod0.py
            \\⏺ 这是一个数据处理模块,核心是 transform 函数。
            \\  ⎿ Bash: rg -n transform src
            \\⏺ transform 在第 42 行,负责把原始记录归一化。
            \\
        ) catch {};
        return true;
    }
    if (std.mem.eql(u8, line, "/agent-churn-test") and tty) {
        var creg = render_region_mod.RenderRegion.init(allocator, 2, session_theme.theme, tui_term_root.detectFromEnv(1));
        defer creg.deinit();
        creg.panel_source = panels.source();
        var added: usize = 0;
        creg.enterGenerating(app, msg_queue);
        var i: usize = 0;
        while (i < 12) : (i += 1) {
            if (i % 3 == 0 and added < 4) {
                var nbuf: [32]u8 = undefined;
                const desc = std.fmt.bufPrint(&nbuf, "subagent task {d}", .{added}) catch "task";
                panels.addFixtureJob(fixtureJob(desc, @intCast(i), @intCast(i * 100), "Bash", "{\"command\":\"x\"}", .running)) catch {};
                added += 1;
            }
            creg.tickSpinner(app);
            if (i % 2 == 1) creg.writeGenText("⏺ main agent step\n");
        }
        creg.leaveGenerating(app);
        panels.clearFixtureJobs();
        cmd_output.print("\x1b[2m[agent-churn-test] done\x1b[0m\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/md-test")) {
        panels.addFixtureMessage(.user, "你是谁") catch {};
        panels.addFixtureMessage(.assistant, "我是 **MetaCode**,一个本地 `CLI` 编程助手。\n- 阅读代码\n- 调试 bug") catch {};
        cmd_output.print("\x1b[2m[md-test] injected 1 user + 1 assistant message (markdown)\x1b[0m\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/compact-stress-test")) {
        injectCompactStressHistory(fixtures.session, allocator) catch |err| {
            cmd_output.print("[compact-stress-test] inject failed: {s}\n", .{@errorName(err)});
            return true;
        };
        cmd_output.print("\x1b[2m[compact-stress-test] injected large history\x1b[0m\n", .{});
        return true;
    }
    return false;
}

fn fixtureJob(description: []const u8, tool_calls: u32, tokens: u64, tool: []const u8, tool_input: []const u8, status: @FieldType(abi_panels.Job, "status")) abi_panels.Job {
    return .{
        .kind = "agent",
        .id = "",
        .status = status,
        .description = description,
        .agent_type = "Explore",
        .foreground = true,
        .turns = 0,
        .tool_calls = tool_calls,
        .tokens = tokens,
        .started_ms = util_time.nowMs(),
        .current_tool = tool,
        .current_tool_input = tool_input,
    };
}

fn injectCompactStressHistory(session: *abi_session.Session, allocator: std.mem.Allocator) !void {
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const text = try allocator.alloc(u8, 12_000);
        defer allocator.free(text);
        @memset(text, 'x');
        try session.appendText(text);
    }
}
