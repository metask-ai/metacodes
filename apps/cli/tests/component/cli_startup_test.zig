const std = @import("std");
const startup = @import("metacodes-runner").startup;
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");

test "install names the next step while the state root has neither a sign-in nor a .env (#484)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const installation = startup.commands(std.testing.io).install;
    try cc.writeInstallNextStep(installation, &out.writer, root, "metacodes-dev");
    const env_path = try std.fs.path.join(a, &.{ root, ".env" });
    defer a.free(env_path);
    const expected = try std.fmt.allocPrint(a,
        \\  next: run `metacodes-dev` and type /login to sign in to Metask,
        \\        or put your provider key in {s} (template: .env.example), then run it
        \\
    , .{env_path});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());

    // Signed in, or configured: nothing to say.
    for ([_][]const u8{ "auth.json", ".env" }) |name| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "{}" });
        var quiet: std.Io.Writer.Allocating = .init(a);
        defer quiet.deinit();
        try cc.writeInstallNextStep(installation, &quiet.writer, root, "metacodes");
        try std.testing.expectEqualStrings("", quiet.written());
        try tmp.dir.deleteFile(std.testing.io, name);
    }
}

test "--resume takes a session id for the REPL and fails closed without one or beside another mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = cli_args.parse(&[_][*:0]const u8{ "metacodes", "--resume", "000001a16627", "--model", "m" }, a);
    try std.testing.expect(ok.parse_error == null);
    try std.testing.expectEqualStrings("000001a16627", ok.resume_session.?);
    try std.testing.expectEqualStrings("m", ok.model);
    // The id resolves against the stored sessions in main, before App.init.
    try std.testing.expect(ok.session_id == null);

    const missing = [_][]const [*:0]const u8{
        &.{ "metacodes", "--resume" },
        &.{ "metacodes", "--resume", "" },
        &.{ "metacodes", "--resume", "--model", "m" },
    };
    for (missing) |argv| {
        const config = cli_args.parse(argv, a);
        try std.testing.expectEqualStrings("missing session id for --resume", config.parse_error.?);
    }

    const Conflict = struct { argv: []const [*:0]const u8, flag: []const u8 };
    const conflicts = [_]Conflict{
        .{ .argv = &.{ "metacodes", "--resume", "x", "-p", "hi" }, .flag = "-p/--print or -" },
        .{ .argv = &.{ "metacodes", "--web", "--resume", "x" }, .flag = "--web" },
        .{ .argv = &.{ "metacodes", "serve", "--resume", "x" }, .flag = "serve" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--resume-response", "{}" }, .flag = "--resume-response" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--session", "0123456789abcdef01234567" }, .flag = "--session" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--agent-name", "w" }, .flag = "--agent-name" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--dump-prompt" }, .flag = "--dump-prompt" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--dump-plugins" }, .flag = "--dump-plugins" },
    };
    for (conflicts) |c| {
        const config = cli_args.parse(c.argv, a);
        const expected = try std.fmt.allocPrint(a, "--resume opens the interactive REPL and cannot be combined with {s}", .{c.flag});
        try std.testing.expectEqualStrings(expected, config.parse_error.?);
    }
}
