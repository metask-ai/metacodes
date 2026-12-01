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

const query = "\x1b[6n";

fn kittyTerm(rows: usize, cols: usize) !*harness.Term {
    const t = try harness.Term.create(gpa, .{ .rows = rows, .cols = cols });
    t.region.clock_ms = Clock.read;
    t.region.reflow_lowers_cursor = true;
    Clock.now = 90_000;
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

fn expectOneBox(t: *harness.Term) !void {
    const seen = try regionRows(t);
    const prompts = try t.screen.countRows(.screen, harness.isPromptRow);
    if (prompts == 1 and seen.screen == 3 and seen.history == 0) return;
    std.debug.print("prompt rows {d}, region rows on screen {d}, in the scrollback {d}\n", .{ prompts, seen.screen, seen.history });
    t.printDump();
    return error.TestExpectedEqual;
}

fn reportedRow(t: *harness.Term) !u16 {
    try t.sync();
    return @intCast(t.screen.cursor().row + 1);
}

fn inputBoxAtTheBottom(fx: *harness.AppFixture, t: *harness.Term) !void {
    try writeLines(t, 10);
    t.region.beginInput(.builtin);
    t.region.setInput("", 0);
    t.region.render(fx.app);
    try expectOneBox(t);
}

test "kitty: a narrowing that pushes the box's rows into the scrollback leaves no old rule once the cursor report is in" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 96);
    try testing.expect(t.screen.cursor().row > (try t.screen.findRow("❯")).?);
    const before = t.written().len;
    r.render(fx.app);
    try t.sync();
    try testing.expectEqualStrings(query, t.written()[before..]);
    r.render(fx.app);
    try testing.expectEqualStrings(query, t.written()[before..]);
    try testing.expectEqual(@as(i32, RenderRegion.cursor_report_wait_ms), r.resizeWaitMs(1000));

    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    r.render(fx.app);
    try expectNoRegion(t);
    Clock.now += RenderRegion.resize_settle_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);
}

test "kitty: a window that only gets shorter is redrawn at once from where the box really is" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(9, 100);
    r.render(fx.app);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    r.render(fx.app);
    try expectOneBox(t);
    try testing.expect(!r.takeResizeSettled());
}

test "kitty: keys typed while the cursor report is on its way reach the box drawn after it" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 96);
    r.render(fx.app);
    r.setInput("typed during the resize", 23);
    r.render(fx.app);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    r.render(fx.app);
    Clock.now += RenderRegion.resize_settle_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);
    try testing.expect((try t.screen.findRow("❯ typed during the resize")) != null);
}

test "kitty: with no cursor report the box is erased by climbing, as before, once the wait runs out" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 96);
    r.render(fx.app);
    try t.sync();
    const asked = t.written().len;
    try testing.expect(std.mem.endsWith(u8, t.written(), query));
    Clock.now += RenderRegion.cursor_report_wait_ms - 1;
    try testing.expect(!r.takeCursorReportTimeout());
    try testing.expectEqual(@as(i32, 1), r.resizeWaitMs(1000));
    r.render(fx.app);
    try testing.expectEqual(asked, t.written().len);
    Clock.now += 1;
    try testing.expect(r.takeCursorReportTimeout());
    r.render(fx.app);
    try testing.expect(t.written().len > asked);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    try testing.expect(!r.takeCursorReport(1));
}

test "kitty: a question left unanswered for 2 s is given up, and the next cursor report passes on to the copy selection" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 96);
    r.render(fx.app);
    try t.sync();
    try testing.expect(std.mem.endsWith(u8, t.written(), query));
    Clock.now += RenderRegion.cursor_report_wait_ms;
    try testing.expect(r.takeCursorReportTimeout());
    r.render(fx.app);
    Clock.now += RenderRegion.cursor_report_lost_ms - RenderRegion.cursor_report_wait_ms;
    try testing.expect(!r.takeCursorReport(try reportedRow(t)));
}

test "kitty: a resize while an unanswered question is overdue erases at once without asking, and one after the question is given up asks again" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 104);
    r.render(fx.app);
    try t.sync();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, t.written(), query));
    Clock.now += RenderRegion.cursor_report_wait_ms;
    try testing.expect(r.takeCursorReportTimeout());
    r.render(fx.app);
    Clock.now += RenderRegion.resize_settle_ms - RenderRegion.cursor_report_wait_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);

    try t.resizeKitty(12, 106);
    const overdue = t.written().len;
    r.render(fx.app);
    try t.sync();
    try testing.expect(t.written().len > overdue);
    try testing.expect(std.mem.indexOf(u8, t.written()[overdue..], query) == null);
    try testing.expectEqual(@as(i32, RenderRegion.resize_settle_ms), r.resizeWaitMs(1000));

    Clock.now += RenderRegion.cursor_report_lost_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);
    try t.resizeKitty(12, 96);
    try testing.expect(t.screen.cursor().row > (try t.screen.findRow("❯")).?);
    const asked = t.written().len;
    r.render(fx.app);
    try t.sync();
    try testing.expectEqualStrings(query, t.written()[asked..]);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    try testing.expect(!r.takeCursorReport(1));
    r.render(fx.app);
    try expectNoRegion(t);
    Clock.now += RenderRegion.resize_settle_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);
}

test "kitty: an answer that comes after the wait settles its question, and the next resize asks again" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 104);
    r.render(fx.app);
    Clock.now += RenderRegion.cursor_report_wait_ms;
    try testing.expect(r.takeCursorReportTimeout());
    r.render(fx.app);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    Clock.now += RenderRegion.resize_settle_ms - RenderRegion.cursor_report_wait_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);

    try t.resizeKitty(12, 106);
    const asked = t.written().len;
    r.render(fx.app);
    try t.sync();
    try testing.expectEqualStrings(query, t.written()[asked..]);
}

test "kitty: only the report that answers the last question counts" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resizeKitty(12, 98);
    r.render(fx.app);
    const stale = try reportedRow(t);
    try t.resizeKitty(12, 96);
    r.render(fx.app);
    try t.sync();
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, t.written(), query));
    try testing.expect(r.takeCursorReport(stale));
    const asked = t.written().len;
    r.render(fx.app);
    try testing.expectEqual(asked, t.written().len);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    try testing.expect(!r.takeCursorReport(1));
    r.render(fx.app);
    try expectNoRegion(t);
    Clock.now += RenderRegion.resize_settle_ms;
    try testing.expect(r.takeResizeSettled());
    r.render(fx.app);
    try expectOneBox(t);
}

test "a terminal that keeps the cursor on its line is never asked where it is" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;
    r.reflow_lowers_cursor = false;
    try inputBoxAtTheBottom(fx, t);
    defer r.endInput();

    try t.resize(12, 96, true);
    r.render(fx.app);
    try t.sync();
    try testing.expect(std.mem.indexOf(u8, t.written(), query) == null);
    try expectNoRegion(t);
    try testing.expect(!r.takeCursorReport(1));
}

test "kitty: a narrowing during a streaming reply keeps every line and leaves one region" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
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

    try t.resizeKitty(12, 96);
    try testing.expect(t.screen.cursor().row > (try t.screen.findRow("❯")).?);
    r.followResize();
    r.writeGenText("written while the report is on its way\n");
    try expected.appendSlice(gpa, "written while the report is on its way\n");
    r.tickSpinner(fx.app);
    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    try expectNoRegion(t);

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

test "kitty: a frame painted before the resize wake is handled asks first instead of erasing" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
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

    try t.resizeKitty(12, 96);
    const before = t.written().len;
    r.writeGenText("streamed before the watcher woke\n");
    try expected.appendSlice(gpa, "streamed before the watcher woke\n");
    r.tickSpinner(fx.app);
    try t.sync();
    try testing.expectEqualStrings(query, t.written()[before..]);
    r.followResize();
    try t.sync();
    try testing.expectEqualStrings(query, t.written()[before..]);

    try testing.expect(r.takeCursorReport(try reportedRow(t)));
    try expectNoRegion(t);
    Clock.now += RenderRegion.resize_settle_ms;
    r.tickSpinner(fx.app);
    const seen = try regionRows(t);
    try testing.expectEqual(@as(usize, 3), seen.screen);
    try testing.expectEqual(@as(usize, 0), seen.history);

    r.leaveGenerating(fx.app);
    const transcript = try t.transcriptAlloc(.{});
    defer gpa.free(transcript);
    try testing.expectEqualStrings(std.mem.trimEnd(u8, expected.items, "\n"), transcript);
}

test "kitty: a write through emitTerminal while text waits for its frame gives up the question and keeps the order" {
    const fx = try harness.AppFixture.create(gpa);
    defer fx.destroy();
    const t = try kittyTerm(12, 100);
    defer t.destroy();
    const r = &t.region;

    r.enterGenerating(fx.app, null);
    r.tickSpinner(fx.app);
    for (0..10) |i| {
        var buf: [32]u8 = undefined;
        r.writeGenText(try std.fmt.bufPrint(&buf, "reply {d}\n", .{i}));
        r.tickSpinner(fx.app);
    }
    r.merge = .{ .now_ms = Clock.read, .timer = false };
    r.writeGenText("painted at once\n");
    r.writeGenText("waiting for its frame\n");
    try t.sync();
    try testing.expect((try t.screen.findRow("waiting for its frame")) == null);

    try t.resizeKitty(12, 96);
    const before = t.written().len;
    r.emitTerminal("written through emitTerminal\n");
    try t.sync();
    const out = t.written()[before..];
    try testing.expect(std.mem.indexOf(u8, out, query) == null);
    const text_at = std.mem.indexOf(u8, out, "waiting for its frame") orelse return error.TestExpectedEqual;
    const write_at = std.mem.indexOf(u8, out, "written through emitTerminal") orelse return error.TestExpectedEqual;
    try testing.expect(text_at < write_at);
    r.leaveGenerating(fx.app);
}
