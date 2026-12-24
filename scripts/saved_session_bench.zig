const std = @import("std");
const mc = @import("metacodes-core");

const MESSAGE_COUNTS = [_]usize{ 1000, 5000, 20000 };
const ROUNDS: usize = 5;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var args = try std.process.Args.iterateAllocator(init.minimal.args, gpa);
    defer args.deinit();
    _ = args.next();
    const root = args.next() orelse {
        std.debug.print("usage: saved-session-bench <an empty directory>\n", .{});
        return error.MissingDirectory;
    };
    std.debug.print("messages      bytes   read whole   digest alone\n", .{});
    for (MESSAGE_COUNTS) |count| {
        var conversation = mc.conversation.Conversation.init(gpa);
        defer conversation.deinit();
        for (0..count) |index| {
            const text = try std.fmt.allocPrint(arena, "message {d}: {s}", .{ index, "the quick brown fox jumps over the lazy dog; " ** 12 });
            try conversation.appendText(if (index % 2 == 0) .user else .assistant, text);
        }
        var writer = try mc.transcript.Writer.init(gpa, "/saved-session-bench", .{ .path = root }, "model", mc.transcript.genSessionId());
        defer writer.deinit();
        if (writer.flushWithOutcome(&conversation) != .written) return error.NotWritten;
        const path = try std.fs.path.join(arena, &.{ writer.dir, "transcript.jsonl" });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(256 * 1024 * 1024));
        var whole: u64 = std.math.maxInt(u64);
        var digest: u64 = std.math.maxInt(u64);
        for (0..ROUNDS) |_| {
            var seen = mc.conversation.Conversation.init(gpa);
            defer seen.deinit();
            var started = mc.util_time.nowNs();
            const content = try mc.transcript.viewTranscript(&seen, writer.dir, gpa);
            whole = @min(whole, @as(u64, @intCast(mc.util_time.nowNs() - started)));
            started = mc.util_time.nowNs();
            const again = mc.content_id.Transcript.of(bytes).with(0, null);
            digest = @min(digest, @as(u64, @intCast(mc.util_time.nowNs() - started)));
            if (!content.eql(again)) return error.ContentIdsDiffer;
        }
        std.debug.print("{d:>8} {d:>10} {d:>9.1} ms {d:>11.1} ms\n", .{
            count,
            bytes.len,
            @as(f64, @floatFromInt(whole)) / std.time.ns_per_ms,
            @as(f64, @floatFromInt(digest)) / std.time.ns_per_ms,
        });
    }
}
