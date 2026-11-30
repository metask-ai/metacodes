const std = @import("std");
const harness = @import("region_harness.zig");

const testing = std.testing;
const gpa = testing.allocator;
const RenderRegion = harness.RenderRegion;

const Clock = struct {
    var now: i64 = 0;
    fn read() i64 {
        return now;
    }
};

const drag = [_]usize{ 97, 95, 93, 91, 89 };

fn settlingTerm(rows: usize, cols: usize) !*harness.Term {
    const t = try harness.Term.create(gpa, .{ .rows = rows, .cols = cols });
    t.region.clock_ms = Clock.read;
    Clock.now = 70_000;
    return t;
}

fn writeLines(t: *harness.Term, count: usize) !void {
    for (0..count) |i| {
        var buf: [128]u8 = undefined;
        const line = if (i % 3 == 0)
            try std.fmt.bufPrint(&buf, "{d:0>2}{s}\n", .{ i, "w" ** 97 })
        else
            try std.fmt.bufPrint(&buf, "line {d}\n", .{i});
        t.region.emitScrollback(line);
    }
    try t.sync();
}

fn regionRows(t: *harness.Term) !struct { screen: usize, history: usize } {
    try t.sync();
    return .{
        .screen = try t.screen.countRows(.screen, harness.isRegionRow),
        .history = try t.screen.countRows(.history, harness.isRegionRow),
    };
}

fn expectNoRegion(t: *harness.Term) !void {
    const seen = try regionRows(t);
    if (seen.screen == 0 and seen.history == 0) return;
    std.debug.print("region rows on screen {d}, in the scrollback {d}\n", .{ seen.screen, seen.history });
    t.printDump();
    return error.TestExpectedEqual;
}

fn expectOneBoxAt(t: *harness.Term, prompt_row: usize) !void {
    const seen = try regionRows(t);
    const prompts = try t.screen.countRows(.screen, harness.isPromptRow);
    const at = try t.screen.findRow("❯");
    if (prompts == 1 and at != null and at.? == prompt_row and seen.screen == 3 and seen.history == 0) return;
    std.debug.print("prompt rows {d} (at {?d}, expected {d}), region rows on screen {d}, in the scrollback {d}\n", .{
        prompts, at, prompt_row, seen.screen, seen.history,
    });
    t.printDump();
    return error.TestExpectedEqual;
}

test "a drag that narrows two columns between frames erases the box at once and draws it once where it was" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try settlingTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try writeLines(t, 10);
    r.beginInput(.builtin);
    defer r.endInput();
    r.setInput("", 0);
    r.render(fx.app);
    const prompt_row: usize = 9;
    try expectOneBoxAt(t, prompt_row);

    try t.resize(12, 99, true);
    r.render(fx.app);
    try expectNoRegion(t);
    for (drag) |cols| {
        Clock.now += 100;
        try t.resize(12, cols, true);
        r.render(fx.app);
        try expectNoRegion(t);
        try testing.expect(!r.takeResizeSettled());
        try testing.expectEqual(@as(i32, 200), r.resizeWaitMs(200));
    }

    Clock.now += RenderRegion.resize_settle_ms - 50;
    try testing.expectEqual(@as(i32, 50), r.resizeWaitMs(200));
    try testing.expect(!r.takeResizeSettled());
    Clock.now += 50;
    try testing.expectEqual(@as(i32, 0), r.resizeWaitMs(200));
    try testing.expect(r.takeResizeSettled());
    try testing.expectEqual(@as(i32, 200), r.resizeWaitMs(200));
    r.render(fx.app);
    try expectOneBoxAt(t, prompt_row);
}

test "a resize that keeps the width redraws the box at once" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try settlingTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try writeLines(t, 10);
    r.beginInput(.builtin);
    defer r.endInput();
    r.setInput("", 0);
    r.render(fx.app);
    try expectOneBoxAt(t, 9);

    try t.resize(10, 100, true);
    r.render(fx.app);
    try expectOneBoxAt(t, 7);
    try testing.expect(!r.takeResizeSettled());
}

test "a drag during a streaming reply keeps every line and leaves one region" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try settlingTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(gpa);

    r.enterGenerating(fx.app, null);
    r.tickSpinner(fx.app);
    for (0..10) |i| {
        var buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "reply {d}\n", .{i});
        r.writeGenText(line);
        try expected.appendSlice(gpa, line);
        r.tickSpinner(fx.app);
    }
    try t.sync();
    try testing.expectEqual(@as(usize, 1), try t.screen.countRows(.screen, harness.isPromptRow));

    try t.resize(12, 99, true);
    r.followResize();
    try expectNoRegion(t);
    for (drag, 0..) |cols, k| {
        Clock.now += 100;
        try t.resize(12, cols, true);
        r.followResize();
        var buf: [32]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "during the drag {d}\n", .{k});
        r.writeGenText(line);
        try expected.appendSlice(gpa, line);
        r.tickSpinner(fx.app);
        try expectNoRegion(t);
    }

    Clock.now += RenderRegion.resize_settle_ms;
    r.tickSpinner(fx.app);
    const seen = try regionRows(t);
    try testing.expectEqual(@as(usize, 1), try t.screen.countRows(.screen, harness.isPromptRow));
    try testing.expectEqual(@as(usize, 3), seen.screen);
    try testing.expectEqual(@as(usize, 0), seen.history);

    r.leaveGenerating(fx.app);
    const transcript = try t.transcriptAlloc(.{});
    defer gpa.free(transcript);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, expected.items, "\n"), transcript);
}
