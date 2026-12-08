const std = @import("std");
const builtin = @import("builtin");

pub const ToolchainHomes = struct {
    cargo: []const u8,
    rustup: []const u8,
};

pub const Environment = struct {
    home: ?[]const u8,
    cargo_home: ?[]const u8,
    rustup_home: ?[]const u8,
};

pub fn resolve(
    arena: std.mem.Allocator,
    environment: Environment,
    account_home: ?[]const u8,
) error{OutOfMemory}!?ToolchainHomes {
    const cargo = nonEmpty(environment.cargo_home);
    const rustup = nonEmpty(environment.rustup_home);
    if (cargo != null and rustup != null) return .{ .cargo = cargo.?, .rustup = rustup.? };
    const user_home = nonEmpty(environment.home) orelse nonEmpty(account_home) orelse return null;
    return .{
        .cargo = cargo orelse try std.fs.path.join(arena, &.{ user_home, ".cargo" }),
        .rustup = rustup orelse try std.fs.path.join(arena, &.{ user_home, ".rustup" }),
    };
}

pub fn accountHome(io: std.Io, arena: std.mem.Allocator) ?[]const u8 {
    if (builtin.os.tag == .windows) return null;
    if (builtin.link_libc) {
        const entry = std.c.getpwuid(std.c.getuid()) orelse return null;
        const dir = entry.dir orelse return null;
        return arena.dupe(u8, std.mem.span(dir)) catch null;
    }
    if (builtin.os.tag != .linux) return null;
    const passwd = std.Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", arena, .limited(4 * 1024 * 1024)) catch return null;
    return passwdHome(passwd, std.os.linux.getuid());
}

fn passwdHome(passwd: []const u8, uid: u32) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        const id = fields.next() orelse continue;
        if ((std.fmt.parseInt(u32, id, 10) catch continue) != uid) continue;
        _ = fields.next() orelse continue;
        _ = fields.next() orelse continue;
        return nonEmpty(fields.next());
    }
    return null;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const present = value orelse return null;
    return if (present.len == 0) null else present;
}

test "explicit CARGO_HOME and RUSTUP_HOME are kept as they are" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const homes = (try resolve(arena_state.allocator(), .{ .home = "/home/me", .cargo_home = "/opt/cargo", .rustup_home = "/opt/rustup" }, null)).?;
    try std.testing.expectEqualStrings("/opt/cargo", homes.cargo);
    try std.testing.expectEqualStrings("/opt/rustup", homes.rustup);
}

test "unset or empty CARGO_HOME and RUSTUP_HOME resolve under the real HOME, not the account entry" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const homes = (try resolve(arena_state.allocator(), .{ .home = "/home/me", .cargo_home = null, .rustup_home = "" }, "/home/account")).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(arena_state.allocator(), &.{ "/home/me", ".cargo" }), homes.cargo);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena_state.allocator(), &.{ "/home/me", ".rustup" }), homes.rustup);
}

test "with HOME unset too, both resolve under the account's home directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const homes = (try resolve(arena_state.allocator(), .{ .home = null, .cargo_home = "/opt/cargo", .rustup_home = null }, "/home/account")).?;
    try std.testing.expectEqualStrings("/opt/cargo", homes.cargo);
    try std.testing.expectEqualStrings(try std.fs.path.join(arena_state.allocator(), &.{ "/home/account", ".rustup" }), homes.rustup);
}

test "nothing to resolve from is reported, not guessed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expect((try resolve(arena_state.allocator(), .{ .home = "", .cargo_home = null, .rustup_home = null }, null)) == null);
}

test "the account entry of the running uid gives its home directory" {
    const passwd = "root:x:0:0:root:/root:/bin/sh\n# comment\nbroken\nrunner:x:1001:118::/home/runner:/bin/bash\nempty:x:1002:1002:::/bin/sh\n";
    try std.testing.expectEqualStrings("/home/runner", passwdHome(passwd, 1001).?);
    try std.testing.expectEqualStrings("/root", passwdHome(passwd, 0).?);
    try std.testing.expect(passwdHome(passwd, 1002) == null);
    try std.testing.expect(passwdHome(passwd, 4242) == null);
}

test "the running account has a home directory on POSIX hosts" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const home = accountHome(std.testing.io, arena_state.allocator()) orelse return error.TestExpectedAccountHome;
    try std.testing.expect(std.fs.path.isAbsolute(home));
}
