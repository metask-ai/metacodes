const std = @import("std");
const cc = @import("cc");
const harness = @import("region_harness.zig");

const testing = std.testing;
const gpa = testing.allocator;

fn promptRow(t: *harness.Term) !usize {
    try t.sync();
    if (try t.screen.findRow("❯")) |row| return row;
    t.printDump();
    return error.TestExpectedEqual;
}

fn expectHeld(t: *harness.Term, before: usize, moment: []const u8) !usize {
    const now = try promptRow(t);
    if (now == before) return now;
    std.debug.print("{s}: the prompt moved from row {d} to row {d}\n", .{ moment, before, now });
    t.printDump();
    return error.TestExpectedEqual;
}

fn expectNotRisen(t: *harness.Term, before: usize, moment: []const u8) !usize {
    const now = try promptRow(t);
    if (now >= before) return now;
    std.debug.print("{s}: the prompt rose from row {d} to row {d}\n", .{ moment, before, now });
    t.printDump();
    return error.TestExpectedEqual;
}

fn expectGapBetweenSpinnerAndBox(t: *harness.Term, prompt: usize) !void {
    try t.sync();
    const thought = (try t.screen.findRow("Thought")) orelse {
        t.printDump();
        return error.TestExpectedEqual;
    };
    const spinner = try t.screen.lineAlloc(gpa, thought + 1);
    defer gpa.free(spinner);
    const blank_from = thought + 2;
    const border = prompt - 1;
    var ok = std.mem.indexOf(u8, spinner, "…") != null and border > blank_from;
    var row = blank_from;
    while (ok and row < border) : (row += 1) {
        const text = try t.screen.lineAlloc(gpa, row);
        defer gpa.free(text);
        ok = std.mem.trim(u8, text, " ").len == 0;
    }
    if (ok) return;
    std.debug.print("expected the spinner right under the folded thinking and blank rows down to the box\n", .{});
    t.printDump();
    return error.TestExpectedEqual;
}

test "the input box keeps its row while thinking folds, a tool card finishes and the reply ends" {
    const fixture = try harness.AppFixture.create(gpa);
    defer fixture.destroy();
    const app = fixture.app;
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 80 });
    defer t.destroy();

    t.region.emitScrollback("welcome\n");
    t.region.beginInput(.builtin);
    t.region.setInput("", 0);
    t.region.render(app);
    const idle = try promptRow(t);

    t.region.endInput();
    t.region.enterGenerating(app, null);
    t.region.emitScrollback("> go\n");
    t.region.writeGenThinking("one\ntwo\nthree\nfour\n", 1_000);
    const thinking = try expectNotRisen(t, idle, "thinking started");

    t.region.endGenThinking(6_000);
    t.region.redrawGen(app);
    const folded = try expectHeld(t, thinking, "thinking folded");
    try expectGapBetweenSpinnerAndBox(t, folded);

    t.region.addToolCard("t1", "Read", "{\"file_path\":\"a.txt\"}", 7_000);
    t.region.redrawGen(app);
    const carded = try expectNotRisen(t, folded, "tool card shown");

    t.region.clearToolCard("t1");
    t.region.writeGenText("result line\n");
    t.region.redrawGen(app);
    const finished = try expectHeld(t, carded, "tool card finished");

    t.region.leaveGenerating(app);
    t.region.beginInput(.builtin);
    t.region.setInput("", 0);
    t.region.render(app);
    _ = try expectHeld(t, finished, "reply ended");
}

test "text that fills the rows the box left above it moves the box down only past them" {
    const fixture = try harness.AppFixture.create(gpa);
    defer fixture.destroy();
    const app = fixture.app;
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 80 });
    defer t.destroy();

    t.region.enterGenerating(app, null);
    t.region.writeGenThinking("one\ntwo\nthree\n", 1_000);
    const thinking = try promptRow(t);
    t.region.endGenThinking(4_000);
    t.region.redrawGen(app);
    _ = try expectHeld(t, thinking, "thinking folded");

    t.region.writeGenText("first\nsecond\n");
    t.region.redrawGen(app);
    _ = try expectHeld(t, thinking, "two lines filled the blank rows");

    t.region.writeGenText("third\nfourth\n");
    t.region.redrawGen(app);
    const pushed = try promptRow(t);
    try testing.expect(pushed > thinking);
    try testing.expectEqual(@as(usize, 1), try t.screen.screenCount("first"));
}

fn printCommandOutput(t: *harness.Term, bytes: []const u8) !void {
    try t.sync();
    var rest = bytes;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
        try t.screen.feed(rest[0..nl]);
        try t.screen.feed("\r\n");
        rest = rest[nl + 1 ..];
    }
    try t.screen.feed(rest);
    cc.repl_cmd_output.print("{s}", .{bytes});
}

fn foldedReply(t: *harness.Term, app: *harness.App) !usize {
    t.region.enterGenerating(app, null);
    t.region.writeGenThinking("one\ntwo\nthree\nfour\n", 1_000);
    const thinking = try promptRow(t);
    t.region.endGenThinking(6_000);
    t.region.redrawGen(app);
    return expectHeld(t, thinking, "thinking folded");
}

fn drawInputBox(t: *harness.Term, app: *harness.App) void {
    t.region.beginInput(.builtin);
    t.region.setInput("", 0);
    t.region.render(app);
}

test "command output printed outside the renderer fills the blank rows before it moves the box" {
    const fixture = try harness.AppFixture.create(gpa);
    defer fixture.destroy();
    const app = fixture.app;
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 80 });
    defer t.destroy();
    cc.repl_loop.watchCommandOutput(&t.region);
    defer cc.repl_cmd_output.watch(null);

    const folded = try foldedReply(t, app);
    t.region.leaveGenerating(app);
    drawInputBox(t, app);
    _ = try expectHeld(t, folded, "reply ended");

    t.region.endInput();
    t.region.clear();
    try printCommandOutput(t, "> /cost\n");
    drawInputBox(t, app);
    _ = try expectHeld(t, folded, "one line of command output");

    t.region.endInput();
    t.region.clear();
    try printCommandOutput(t, "> /status\nmodel: x\nroute: y\nkey: z\nTotal: 5\n");
    drawInputBox(t, app);
    const prompt = try promptRow(t);
    const last = (try t.screen.findRow("Total: 5")) orelse return error.TestExpectedEqual;
    if (prompt != last + 2) {
        std.debug.print("expected the box right under the command output: prompt row {d}, last output row {d}\n", .{ prompt, last });
        t.printDump();
        return error.TestExpectedEqual;
    }
}

test "a line wider than the terminal takes as many blank rows as it wraps to" {
    const fixture = try harness.AppFixture.create(gpa);
    defer fixture.destroy();
    const app = fixture.app;
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 80, .autowrap = true });
    defer t.destroy();

    const folded = try foldedReply(t, app);
    t.region.writeGenText("w" ** 120 ++ "\n");
    t.region.redrawGen(app);
    _ = try expectHeld(t, folded, "a wrapped line filled the two blank rows");

    t.region.writeGenText("next\n");
    t.region.redrawGen(app);
    try testing.expectEqual(folded + 1, try promptRow(t));
}

test "at the bottom of a full screen the box keeps its row and no history line is printed twice" {
    const fixture = try harness.AppFixture.create(gpa);
    defer fixture.destroy();
    const app = fixture.app;
    const t = try harness.Term.create(gpa, .{ .rows = 12, .cols = 80 });
    defer t.destroy();

    for (0..20) |i| {
        var buf: [32]u8 = undefined;
        t.region.emitScrollback(try std.fmt.bufPrint(&buf, "history line {d}\n", .{i}));
    }
    drawInputBox(t, app);
    t.region.endInput();
    _ = try foldedReply(t, app);
    try t.sync();
    const seen = (try t.screen.historyCount("history line 19")) + (try t.screen.screenCount("history line 19"));
    try testing.expectEqual(@as(usize, 1), seen);
}

test "an overlay on the alternate screen keeps the blank rows and a dialog on the main screen drops them" {
    const fixture = try harness.AppFixture.create(gpa);
    defer fixture.destroy();
    const app = fixture.app;
    const t = try harness.Term.create(gpa, .{ .rows = 30, .cols = 80 });
    defer t.destroy();

    const folded = try foldedReply(t, app);
    t.region.enterExclusiveOverlay(.alternate);
    t.region.exitExclusiveOverlay(app);
    _ = try expectHeld(t, folded, "the transcript viewer closed");

    t.region.enterExclusiveOverlay(.main);
    t.region.exitExclusiveOverlay(app);
    try testing.expectEqual(folded - 2, try promptRow(t));
}
