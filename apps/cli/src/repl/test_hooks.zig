const std = @import("std");
const app_mod = @import("metacodes-runner").app_root;
const cmd_output = @import("cmd_output.zig");
const msg_queue_mod = @import("msg_queue.zig");
const render_region_mod = @import("tui/render_region.zig");
const session_theme = @import("tui/session_theme.zig");
const tui_term_root = @import("tui/term.zig");

const ENV = "METACODES_TEST_HOOKS";

pub fn handle(app: *app_mod.App, allocator: std.mem.Allocator, msg_queue: *msg_queue_mod.MsgQueue, tty: bool, line: []const u8) bool {
    if (std.c.getenv(ENV) == null) return false;
    if (std.mem.eql(u8, line, "/task-test") or std.mem.startsWith(u8, line, "/task-test:")) {
        const label = if (line.len > 11) line[11..] else "test task running";
        const t = app.tasks.create(label, "test", label) catch {
            cmd_output.print("[task-test] create failed\n", .{});
            return true;
        };
        app.tasks.updateStatus(t.id, .in_progress) catch {};
        return true;
    }
    if (std.mem.eql(u8, line, "/task-test-done") or std.mem.startsWith(u8, line, "/task-test-done:")) {
        const label = if (line.len > 16) line[16..] else "test task done";
        const t = app.tasks.create(label, "test", label) catch {
            cmd_output.print("[task-test-done] create failed\n", .{});
            return true;
        };
        app.tasks.updateStatus(t.id, .completed) catch {};
        return true;
    }
    if (std.mem.eql(u8, line, "/agent-test") or std.mem.startsWith(u8, line, "/agent-test:")) {
        const desc = if (line.len > 12) line[12..] else "inspect repo";
        if (app.agent_jobs) |*aj| {
            aj.pushTestEntryFull(app.session_id, "Explore", desc, 1, 17300, "Read", "{\"file_path\":\"/Users/x/mod0.py\"}", .running) catch {
                cmd_output.print("[agent-test] push failed\n", .{});
            };
        }
        return true;
    }
    if (std.mem.eql(u8, line, "/agent-test-multi")) {
        if (app.agent_jobs) |*aj| {
            aj.pushTestEntryFull(app.session_id, "Explore", "Summarize mod0.py", 1, 17300, "Read", "{\"file_path\":\"/Users/x/mod0.py\"}", .running) catch {};
            aj.pushTestEntryFull(app.session_id, "Explore", "Summarize mod1.py", 0, 0, "", "", .running) catch {};
            aj.pushTestEntryFull(app.session_id, "Explore", "Summarize mod2.py", 3, 17700, "", "", .done) catch {};
            if (aj.entries.items.len > 0) {
                const e0 = aj.entries.items[0];
                e0.output_buf.appendSlice(aj.allocator,
                    \\⏺ 我来分析 mod0.py 的结构。
                    \\  ⎿ Read: /Users/x/mod0.py
                    \\⏺ 这是一个数据处理模块,核心是 transform 函数。
                    \\  ⎿ Bash: rg -n transform src
                    \\⏺ transform 在第 42 行,负责把原始记录归一化。
                    \\
                ) catch {};
            }
        }
        return true;
    }
    if (std.mem.eql(u8, line, "/agent-churn-test") and tty) {
        if (app.agent_jobs) |*aj| {
            var creg = render_region_mod.RenderRegion.init(allocator, 2, session_theme.theme, tui_term_root.detectFromEnv(1));
            defer creg.deinit();
            creg.enterGenerating(app, msg_queue);
            var i: usize = 0;
            while (i < 12) : (i += 1) {
                if (i % 3 == 0 and aj.entries.items.len < 4) {
                    var nbuf: [32]u8 = undefined;
                    const desc = std.fmt.bufPrint(&nbuf, "subagent task {d}", .{aj.entries.items.len}) catch "task";
                    aj.pushTestEntryFull(app.session_id, "Explore", desc, @intCast(i), @intCast(i * 100), "Bash", "{\"command\":\"x\"}", .running) catch {};
                }
                creg.tickSpinner(app);
                if (i % 2 == 1) creg.writeGenText("⏺ main agent step\n");
            }
            creg.leaveGenerating(app);
            aj.clearTestEntries();
        }
        cmd_output.print("\x1b[2m[agent-churn-test] done\x1b[0m\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/md-test")) {
        app.conversation.appendText(.user, "你是谁") catch {};
        app.conversation.appendText(.assistant, "我是 **MetaCode**,一个本地 `CLI` 编程助手。\n- 阅读代码\n- 调试 bug") catch {};
        cmd_output.print("\x1b[2m[md-test] injected 1 user + 1 assistant message (markdown)\x1b[0m\n", .{});
        return true;
    }
    if (std.mem.eql(u8, line, "/compact-stress-test")) {
        injectCompactStressHistory(app, allocator) catch |err| {
            cmd_output.print("[compact-stress-test] inject failed: {s}\n", .{@errorName(err)});
            return true;
        };
        cmd_output.print("\x1b[2m[compact-stress-test] injected large history\x1b[0m\n", .{});
        return true;
    }
    return false;
}

fn injectCompactStressHistory(app: *app_mod.App, allocator: std.mem.Allocator) !void {
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const text = try allocator.alloc(u8, 12_000);
        defer allocator.free(text);
        @memset(text, 'x');
        try app.conversation.appendText(if (i % 2 == 0) .user else .assistant, text);
    }
}
