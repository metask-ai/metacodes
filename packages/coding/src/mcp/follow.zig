const std = @import("std");
const mcp_config = @import("config.zig");
const startup = @import("startup.zig");
const watch = @import("watch.zig");

pub const Key = [32]u8;

pub const Known = struct {
    name: []const u8,
    key: Key,
    connected: bool,
    status: ?startup.ServerStatus,
    login: ?watch.Observation,
    tools_changed: bool = false,
};

pub const Input = struct {
    known: []const Known,
    servers: []const mcp_config.Server,
    working_roots: []const []const u8,
    reconnect_command: []const u8 = "",
    state_root: []const u8,
};

pub const Connect = union(enum) {
    added,
    changed,
    logged_in: watch.Observation,
};

pub const Decision = union(enum) {
    connect: Connect,
    relist,
    keep,
    not_loaded: []const u8,
};

pub const Plan = struct {
    decisions: std.StringHashMapUnmanaged(Decision) = .empty,
    events: std.ArrayList([]const u8) = .empty,
    removed: std.ArrayList([]const u8) = .empty,

    pub fn empty(self: *const Plan) bool {
        if (self.removed.items.len != 0 or self.events.items.len != 0) return false;
        var it = self.decisions.valueIterator();
        while (it.next()) |decision| switch (decision.*) {
            .connect, .relist => return false,
            .keep, .not_loaded => {},
        };
        return true;
    }
};

pub fn decide(arena: std.mem.Allocator, input: Input) !Plan {
    var plan: Plan = .{};
    for (input.servers) |server| {
        const key = try configKey(arena, server);
        const decision: Decision = if (find(input.known, server.name)) |known| decision: {
            if (!std.mem.eql(u8, &known.key, &key)) {
                if (watch.withinAny(server.origin_path, input.working_roots)) {
                    try plan.events.append(arena, try heldEvent(arena, server, "changed", input.reconnect_command));
                    break :decision .keep;
                }
                break :decision .{ .connect = .changed };
            }
            if (known.connected) break :decision if (known.tools_changed) .relist else .keep;
            if (loggedIn(arena, known, server, input.state_root)) |seen| break :decision .{ .connect = .{ .logged_in = seen } };
            break :decision .keep;
        } else decision: {
            if (watch.withinAny(server.origin_path, input.working_roots)) {
                try plan.events.append(arena, try heldEvent(arena, server, "added", input.reconnect_command));
                break :decision .{ .not_loaded = if (input.reconnect_command.len != 0)
                    try std.fmt.allocPrint(arena, "added during this session inside the working directories; `{s} {s}` connects it", .{ input.reconnect_command, server.name })
                else
                    "added during this session inside the working directories; reconnecting it explicitly connects it" };
            }
            break :decision .{ .connect = .added };
        };
        try plan.decisions.put(arena, server.name, decision);
    }
    for (input.known) |known| {
        if (!plan.decisions.contains(known.name)) try plan.removed.append(arena, known.name);
    }
    return plan;
}

pub fn configKey(arena: std.mem.Allocator, server: mcp_config.Server) !Key {
    const encoded = try std.json.Stringify.valueAlloc(arena, server, .{});
    var digest: Key = undefined;
    std.crypto.hash.sha2.Sha256.hash(encoded, &digest, .{});
    return digest;
}

pub fn loginObservation(arena: std.mem.Allocator, server: mcp_config.Server, state_root: []const u8) ?watch.Observation {
    const http = switch (server.transport) {
        .http => |http| http,
        .stdio => return null,
    };
    const path = @import("oauth.zig").storePath(arena, state_root, server.name, http.url) catch return null;
    return watch.observe(path);
}

fn find(known: []const Known, name: []const u8) ?Known {
    for (known) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

fn loggedIn(arena: std.mem.Allocator, known: Known, server: mcp_config.Server, state_root: []const u8) ?watch.Observation {
    const status = known.status orelse return null;
    if (status.state != .needs_auth) return null;
    const seen = loginObservation(arena, server, state_root) orelse return null;
    if (!seen.present) return null;
    if (known.login) |before| if (before.eql(seen)) return null;
    return seen;
}

fn heldEvent(arena: std.mem.Allocator, server: mcp_config.Server, change: []const u8, reconnect_command: []const u8) ![]const u8 {
    const remedy = if (reconnect_command.len == 0) "" else try std.fmt.allocPrint(arena, "; the user loads it with `{s} {s}`", .{ reconnect_command, server.name });
    return std.fmt.allocPrint(arena, "'{s}' was {s} in {s}, inside this session's working directories, so it was not connected automatically{s}.", .{ server.name, change, server.origin_path, remedy });
}

const testing = std.testing;

fn testServer(name: []const u8, origin_path: []const u8, url: []const u8) mcp_config.Server {
    return .{
        .name = name,
        .transport = .{ .http = .{ .url = url, .headers = &.{}, .bearer_token_env_var = null, .env_headers = &.{}, .wire = .streamable } },
        .startup_timeout_ms = 1000,
        .tool_timeout_ms = null,
        .enabled_tools = null,
        .disabled_tools = &.{},
        .origin = .metacodes,
        .origin_path = origin_path,
    };
}

fn testKnown(arena: std.mem.Allocator, server: mcp_config.Server, connected: bool) !Known {
    return .{
        .name = server.name,
        .key = try configKey(arena, server),
        .connected = connected,
        .status = .{ .name = server.name, .origin = server.origin, .origin_path = server.origin_path, .state = if (connected) .connected else .needs_auth },
        .login = null,
    };
}

test "each change to the configuration or a login gets one decision and the same notice for every host" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const state_root = root_buffer[0..try tmp.dir.realPath(testing.io, &root_buffer)];

    const outside = "/home/u/.metacodes/config.json";
    const inside = "/work/.mcp.json";
    const same = testServer("same", outside, "https://same.example/mcp");
    const out_changed_before = testServer("out_changed", outside, "https://old.example/mcp");
    const in_changed_before = testServer("in_changed", inside, "https://old.example/mcp");
    const removed = testServer("removed", outside, "https://removed.example/mcp");
    const login = testServer("login", outside, "https://login.example/mcp");

    const login_path = try @import("oauth.zig").storePath(arena, state_root, login.name, login.transport.http.url);
    try tmp.dir.createDirPath(testing.io, "mcp-oauth");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = login_path[state_root.len + 1 ..], .data = "{}" });

    const known = [_]Known{
        try testKnown(arena, same, true),
        try testKnown(arena, out_changed_before, true),
        try testKnown(arena, in_changed_before, true),
        try testKnown(arena, removed, true),
        try testKnown(arena, login, false),
    };
    const servers = [_]mcp_config.Server{
        same,
        testServer("out_changed", outside, "https://new.example/mcp"),
        testServer("in_changed", inside, "https://new.example/mcp"),
        testServer("out_added", outside, "https://added.example/mcp"),
        testServer("in_added", inside, "https://added.example/mcp"),
        login,
    };
    const plan = try decide(arena, .{
        .known = &known,
        .servers = &servers,
        .working_roots = &.{"/work"},
        .reconnect_command = "/mcp reconnect",
        .state_root = state_root,
    });

    try testing.expect(plan.decisions.get("same").? == .keep);
    try testing.expect(plan.decisions.get("out_changed").?.connect == .changed);
    try testing.expect(plan.decisions.get("in_changed").? == .keep);
    try testing.expect(plan.decisions.get("out_added").?.connect == .added);
    try testing.expectEqualStrings("added during this session inside the working directories; `/mcp reconnect in_added` connects it", plan.decisions.get("in_added").?.not_loaded);
    try testing.expect(plan.decisions.get("login").?.connect == .logged_in);
    try testing.expectEqual(@as(usize, 1), plan.removed.items.len);
    try testing.expectEqualStrings("removed", plan.removed.items[0]);
    try testing.expectEqual(@as(usize, 2), plan.events.items.len);
    try testing.expectEqualStrings("'in_changed' was changed in /work/.mcp.json, inside this session's working directories, so it was not connected automatically; the user loads it with `/mcp reconnect in_changed`.", plan.events.items[0]);
    try testing.expectEqualStrings("'in_added' was added in /work/.mcp.json, inside this session's working directories, so it was not connected automatically; the user loads it with `/mcp reconnect in_added`.", plan.events.items[1]);

    var seen_login = known;
    seen_login[4].login = plan.decisions.get("login").?.connect.logged_in;
    const again = try decide(arena, .{ .known = &seen_login, .servers = &servers, .working_roots = &.{"/work"}, .state_root = state_root });
    try testing.expect(again.decisions.get("login").? == .keep);
    try testing.expectEqualStrings("'in_added' was added in /work/.mcp.json, inside this session's working directories, so it was not connected automatically.", again.events.items[1]);
}
