const std = @import("std");

pub const Sizing = struct {
    model: []const u8,
    context_window: u32,
};

pub const Queued = struct {
    sized_for: Sizing,
    previous_route: bool = false,
};

pub const Plan = union(enum) {
    clear,
    keep: u32,
    replace: Replace,

    pub const Replace = struct {
        sized_for: Sizing,
        current_context_window: u32,
    };
};

pub fn needsCompact(sized_for: Sizing, next: Sizing, leaves_route: bool) bool {
    return (leaves_route or !std.mem.eql(u8, sized_for.model, next.model)) and sized_for.context_window > next.context_window;
}

pub fn plan(queued: ?Queued, current: Sizing, next: Sizing, route_changes: bool) Plan {
    const sized_for = if (queued) |q| q.sized_for else current;
    const queued_route = if (queued) |q| q.previous_route else false;
    if (!needsCompact(sized_for, next, route_changes or queued_route)) return .clear;
    if (queued != null and (queued_route or !route_changes)) return .{ .keep = next.context_window };
    return .{ .replace = .{
        .sized_for = sized_for,
        .current_context_window = next.context_window,
    } };
}

const Switch = struct {
    model: []const u8,
    window: u32,
    route: bool = false,
};

const Expected = struct {
    model: []const u8,
    previous_window: u32,
    current_window: u32,
    previous_route: bool,
};

const Pending = struct {
    sized_for: Sizing,
    current_context_window: u32,
    previous_route: bool,
};

fn replay(start: Sizing, switches: []const Switch) ?Pending {
    var current = start;
    var pending: ?Pending = null;
    for (switches) |s| {
        const next: Sizing = .{ .model = s.model, .context_window = s.window };
        const queued: ?Queued = if (pending) |p| .{ .sized_for = p.sized_for, .previous_route = p.previous_route } else null;
        switch (plan(queued, current, next, s.route)) {
            .clear => pending = null,
            .keep => |window| pending.?.current_context_window = window,
            .replace => |r| pending = .{
                .sized_for = r.sized_for,
                .current_context_window = r.current_context_window,
                .previous_route = s.route,
            },
        }
        current = next;
    }
    return pending;
}

test "model switch plan: every order of set_model and set_route sizes the compaction for the earliest model" {
    const wide: Sizing = .{ .model = "wide", .context_window = 400_000 };
    const cases = [_]struct {
        name: []const u8,
        switches: []const Switch,
        expected: ?Expected,
    }{
        .{ .name = "set_model to a narrower model", .switches = &.{
            .{ .model = "narrow", .window = 100_000 },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 100_000, .previous_route = false } },
        .{ .name = "set_model to a wider model", .switches = &.{
            .{ .model = "huge", .window = 1_000_000 },
        }, .expected = null },
        .{ .name = "set_model to an equally wide model", .switches = &.{
            .{ .model = "other", .window = 400_000 },
        }, .expected = null },
        .{ .name = "same model, same route, narrower window", .switches = &.{
            .{ .model = "wide", .window = 100_000 },
        }, .expected = null },
        .{ .name = "set_route to a narrower model", .switches = &.{
            .{ .model = "narrow", .window = 100_000, .route = true },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 100_000, .previous_route = true } },
        .{ .name = "set_route keeping the model name, narrower window", .switches = &.{
            .{ .model = "wide", .window = 100_000, .route = true },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 100_000, .previous_route = true } },
        .{ .name = "set_route to a wider model", .switches = &.{
            .{ .model = "huge", .window = 1_000_000, .route = true },
        }, .expected = null },
        .{ .name = "set_model twice to the same narrower model", .switches = &.{
            .{ .model = "narrow", .window = 100_000 },
            .{ .model = "narrow", .window = 100_000 },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 100_000, .previous_route = false } },
        .{ .name = "set_model narrow, middle, wide", .switches = &.{
            .{ .model = "narrow", .window = 100_000 },
            .{ .model = "middle", .window = 300_000 },
            .{ .model = "wide", .window = 400_000 },
        }, .expected = null },
        .{ .name = "set_model narrow then middle", .switches = &.{
            .{ .model = "narrow", .window = 100_000 },
            .{ .model = "middle", .window = 300_000 },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 300_000, .previous_route = false } },
        .{ .name = "set_model wider, then narrower than the wider one", .switches = &.{
            .{ .model = "huge", .window = 1_000_000 },
            .{ .model = "middle", .window = 300_000 },
        }, .expected = .{ .model = "huge", .previous_window = 1_000_000, .current_window = 300_000, .previous_route = false } },
        .{ .name = "set_model then set_route captures the earliest model's route", .switches = &.{
            .{ .model = "narrow", .window = 100_000 },
            .{ .model = "middle", .window = 300_000, .route = true },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 300_000, .previous_route = true } },
        .{ .name = "set_route then set_model keeps the earliest route", .switches = &.{
            .{ .model = "narrow", .window = 100_000, .route = true },
            .{ .model = "middle", .window = 300_000 },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 300_000, .previous_route = true } },
        .{ .name = "set_route then set_model back to the earliest model name", .switches = &.{
            .{ .model = "narrow", .window = 100_000, .route = true },
            .{ .model = "wide", .window = 200_000 },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 200_000, .previous_route = true } },
        .{ .name = "set_route twice keeps the earliest route", .switches = &.{
            .{ .model = "narrow", .window = 100_000, .route = true },
            .{ .model = "middle", .window = 300_000, .route = true },
        }, .expected = .{ .model = "wide", .previous_window = 400_000, .current_window = 300_000, .previous_route = true } },
        .{ .name = "set_route then a model at least as wide as the earliest clears", .switches = &.{
            .{ .model = "narrow", .window = 100_000, .route = true },
            .{ .model = "huge", .window = 400_000 },
        }, .expected = null },
        .{ .name = "set_model then set_route back to the earliest window clears", .switches = &.{
            .{ .model = "narrow", .window = 100_000 },
            .{ .model = "wide", .window = 400_000, .route = true },
        }, .expected = null },
    };

    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        const got = replay(wide, case.switches);
        const expected = case.expected orelse {
            try std.testing.expect(got == null);
            continue;
        };
        const pending = got orelse return error.NoCompactionQueued;
        try std.testing.expectEqualStrings(expected.model, pending.sized_for.model);
        try std.testing.expectEqual(expected.previous_window, pending.sized_for.context_window);
        try std.testing.expectEqual(expected.current_window, pending.current_context_window);
        try std.testing.expectEqual(expected.previous_route, pending.previous_route);
    }
}

test "model switch needsCompact: a different model or route with a narrower window" {
    const wide: Sizing = .{ .model = "wide", .context_window = 400_000 };
    try std.testing.expect(needsCompact(wide, .{ .model = "narrow", .context_window = 100_000 }, false));
    try std.testing.expect(needsCompact(wide, .{ .model = "wide", .context_window = 100_000 }, true));
    try std.testing.expect(!needsCompact(wide, .{ .model = "wide", .context_window = 100_000 }, false));
    try std.testing.expect(!needsCompact(wide, .{ .model = "huge", .context_window = 1_000_000 }, true));
    try std.testing.expect(!needsCompact(wide, .{ .model = "other", .context_window = 400_000 }, true));
}
