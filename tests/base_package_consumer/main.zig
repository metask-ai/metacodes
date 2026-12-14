const std = @import("std");
const base = @import("metacodes-base");
const platform = @import("platform");

const message = "base package consumer logged through util.log";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = try std.process.Args.iterateAllocator(init.minimal.args, arena);
    defer args.deinit();
    _ = args.next();
    const work_dir = args.next() orelse return error.MissingWorkDir;

    const log_path = try std.fs.path.joinZ(arena, &.{ work_dir, "consumer.log" });
    platform.paths.setEnv("METACODES_LOG", "info");
    platform.paths.setEnv("METACODES_LOG_FILE", log_path);
    base.util.log.setStderrEnabled(false);
    base.util.log.info("consumer", message, .{});

    const fd = try platform.fs.openZ(log_path, .{ .ACCMODE = .RDONLY }, 0);
    defer platform.fs.close(fd);
    var buf: [4096]u8 = undefined;
    var len: usize = 0;
    while (len < buf.len) {
        const n = try platform.fs.readZ(fd, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    if (std.mem.indexOf(u8, buf[0..len], message) == null) return error.LogLineMissing;

    const advice: base.next_step.Advice = .{ .reason = .usage_limit, .forbidden = false, .retry_after_ms = 61000 };
    const line = try advice.render(arena, .{ .route = .metask, .env_path = "", .metask_site_url = "" }, .interactive) orelse return error.MissingNextStep;
    if (std.mem.indexOf(u8, line, "in about 2 min") == null) return error.MissingResetTime;

    var highlights = try base.highlight.hl_adapter.highlightFileByName(arena, "pub const answer = 42;\n", "zig");
    defer highlights.deinit();
    if (highlights.spansForLine(1).len == 0) return error.HighlightSpansMissing;
}
