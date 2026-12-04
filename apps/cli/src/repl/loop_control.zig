const std = @import("std");

pub const Command = union(enum) {
    status,
    off,
    on: u32,
    invalid,
};

pub fn parse(rest_raw: []const u8) Command {
    const rest = std.mem.trim(u8, rest_raw, " \t");
    if (rest.len == 0 or std.mem.eql(u8, rest, "status")) return .status;
    if (std.mem.eql(u8, rest, "off") or std.mem.eql(u8, rest, "stop")) return .off;
    if (std.mem.eql(u8, rest, "on") or std.mem.startsWith(u8, rest, "on ")) {
        const n_raw = if (rest.len > 2) std.mem.trim(u8, rest[2..], " \t") else "";
        const n = if (n_raw.len == 0) @as(u32, 10) else std.fmt.parseInt(u32, n_raw, 10) catch return .invalid;
        if (n == 0) return .invalid;
        return .{ .on = n };
    }
    return .invalid;
}

pub const Gate = struct {
    remaining: u32,
    queued_count: usize,
    goal_active: bool,
    aborted: bool,
    wakeup_pending: bool,

    pub fn ready(self: Gate) bool {
        return self.remaining > 0 and self.queued_count == 0 and self.goal_active and !self.aborted and !self.wakeup_pending;
    }
};
