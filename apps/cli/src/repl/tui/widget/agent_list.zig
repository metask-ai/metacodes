const std = @import("std");
const Theme = @import("../theme.zig").Theme;
const tool_card = @import("tool_card.zig");
const TerminalEnv = @import("../term.zig").TerminalEnv;
pub const Job = @import("agentcore-sdk").protocol.AgentJob;

pub const MAX_SHOWN: usize = 3;

pub const BACKGROUND_HINT_MS: i64 = 2000;

pub fn render(alloc: std.mem.Allocator, th: Theme, jobs: []const Job, now_ms: i64) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (jobs.len == 0) return try out.toOwnedSlice(alloc);

    var running: usize = 0;
    var running_type: ?[]const u8 = null;
    var homogeneous = true;
    for (jobs) |j| {
        if (j.status != .running) continue;
        running += 1;
        if (running_type) |t| {
            if (!std.mem.eql(u8, t, j.agent_type)) homogeneous = false;
        } else {
            running_type = j.agent_type;
        }
    }

    try out.appendSlice(alloc, th.accent);
    try out.appendSlice(alloc, th.icon_act);
    try out.appendSlice(alloc, th.reset);
    try out.append(alloc, ' ');
    if (running > 0) {
        if (homogeneous and running_type != null and running_type.?.len > 0) {
            try out.print(alloc, "Running {d} {s} agent{s}…", .{ running, running_type.?, plural(running) });
        } else {
            try out.print(alloc, "Running {d} agent{s}…", .{ running, plural(running) });
        }
    } else {
        try out.print(alloc, "{d} subagent{s} finished", .{ jobs.len, plural(jobs.len) });
    }
    try out.append(alloc, '\n');

    const shown = @min(jobs.len, MAX_SHOWN);
    for (jobs[0..shown], 0..) |j, idx| {
        const is_last = (idx == shown - 1) and (jobs.len <= MAX_SHOWN);
        try renderJobLine(alloc, th, j, is_last, &out);
    }

    if (jobs.len > MAX_SHOWN) {
        const more = jobs.len - MAX_SHOWN;
        try out.appendSlice(alloc, "   ");
        try out.appendSlice(alloc, th.dim);
        try out.print(alloc, "… +{d} more", .{more});
        try out.appendSlice(alloc, th.reset);
        try out.append(alloc, '\n');
    }

    if (running > 0) {
        var min_start: i64 = std.math.maxInt(i64);
        for (jobs) |j| {
            if (j.status == .running and j.started_ms != 0 and j.started_ms < min_start) min_start = j.started_ms;
        }
        if (min_start != std.math.maxInt(i64) and now_ms - min_start >= BACKGROUND_HINT_MS) {
            try out.appendSlice(alloc, "     ");
            try out.appendSlice(alloc, th.dim);
            try out.appendSlice(alloc, backgroundHint());
            try out.appendSlice(alloc, th.reset);
            try out.append(alloc, '\n');
        }
    }

    return try out.toOwnedSlice(alloc);
}

fn backgroundHint() []const u8 {
    return if (TerminalEnv.fromProcess().insideTmux()) "(ctrl+b ctrl+b to run in background)" else "(ctrl+b to run in background)";
}

fn fmtTokens(alloc: std.mem.Allocator, n: u64) ![]u8 {
    if (n < 1000) return std.fmt.allocPrint(alloc, "{d}", .{n});
    const k = @as(f64, @floatFromInt(n)) / 1000.0;
    return std.fmt.allocPrint(alloc, "{d:.1}k", .{k});
}

fn renderJobLine(alloc: std.mem.Allocator, th: Theme, j: Job, is_last: bool, out: *std.ArrayList(u8)) !void {
    const branch = if (is_last) th.tree_end else th.tree_branch;
    try out.appendSlice(alloc, "   ");
    try out.appendSlice(alloc, th.dim);
    try out.appendSlice(alloc, branch);
    try out.appendSlice(alloc, th.reset);
    try out.append(alloc, ' ');
    const sc = switch (j.status) {
        .running => th.accent,
        .done => th.success,
        .failed => th.danger,
        .killed => th.warn,
    };
    try out.appendSlice(alloc, sc);
    try out.appendSlice(alloc, j.description);
    try out.appendSlice(alloc, th.reset);
    try out.appendSlice(alloc, th.dim);
    try out.print(alloc, " · {d} tool use{s}", .{ j.tool_calls, plural(j.tool_calls) });
    if (j.tool_calls > 0 and j.tokens > 0) {
        const tk = try fmtTokens(alloc, j.tokens);
        defer alloc.free(tk);
        try out.print(alloc, " · {s} tokens", .{tk});
    }
    try out.appendSlice(alloc, th.reset);
    try out.append(alloc, '\n');

    try out.appendSlice(alloc, "   ");
    try out.appendSlice(alloc, th.dim);
    if (is_last) {
        try out.appendSlice(alloc, " ");
    } else {
        try out.appendSlice(alloc, th.tree_pipe);
    }
    try out.appendSlice(alloc, "  ");
    try out.appendSlice(alloc, th.gutter);
    try out.append(alloc, ' ');
    if (j.status == .running) {
        if (j.current_tool) |name| {
            if (name.len == 0) {
                try out.appendSlice(alloc, "Initializing…");
            } else if (j.current_tool_input) |input| {
                const label = tool_card.actionLabelColon(alloc, name, input) catch null;
                if (label) |l| {
                    defer alloc.free(l);
                    try out.appendSlice(alloc, l);
                } else {
                    try out.appendSlice(alloc, name);
                }
            } else try out.appendSlice(alloc, name);
        } else {
            try out.appendSlice(alloc, "Working…");
        }
    } else {
        try out.appendSlice(alloc, "Done");
    }
    try out.appendSlice(alloc, th.reset);
    try out.append(alloc, '\n');
}

fn plural(n: anytype) []const u8 {
    return if (n == 1) "" else "s";
}
