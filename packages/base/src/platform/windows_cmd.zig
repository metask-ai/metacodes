const std = @import("std");
const exe_lookup = @import("exe_lookup.zig");

pub const MAX_CMD_EXE_UTF16_UNITS: usize = 8191;
pub const NO_DEFAULT_CWD_ENV_NAME = "NoDefaultCurrentDirectoryInExePath";
pub const NO_DEFAULT_CWD_ENV_ENTRY: [:0]const u8 = "NoDefaultCurrentDirectoryInExePath=1";

pub const WindowsExeKind = enum {
    direct_pe,
    batch_wrapper,
    unsupported,
};

pub const ForbiddenCharCategory = enum {
    nul_byte,
    line_break,
    double_quote,
    env_expansion,
    shell_metacharacter,

    pub fn label(self: ForbiddenCharCategory) []const u8 {
        return switch (self) {
            .nul_byte => "NUL byte",
            .line_break => "line break",
            .double_quote => "double quote",
            .env_expansion => "environment expansion character",
            .shell_metacharacter => "shell metacharacter",
        };
    }

    fn shortLabel(self: ForbiddenCharCategory) []const u8 {
        return switch (self) {
            .nul_byte => "NUL byte",
            .line_break => "line break",
            .double_quote => "double quote",
            .env_expansion => "env expansion char",
            .shell_metacharacter => "shell metacharacter",
        };
    }
};

pub const ArgSource = union(enum) {
    system_cmd,
    argv: usize,
};

pub const BatchCmdRejection = union(enum) {
    not_absolute_path: ArgSource,
    unsupported_extension,
    forbidden_char: struct {
        source: ArgSource,
        category: ForbiddenCharCategory,
    },
    command_line_too_long: struct {
        utf16_units: usize,
        max_utf16_units: usize,
    },
    invalid_utf8: ArgSource,

    pub fn tryFormatDiagnostic(self: BatchCmdRejection, buf: []u8) ?[]const u8 {
        return switch (self) {
            .not_absolute_path => |src| switch (src) {
                .system_cmd => std.fmt.bufPrint(buf, "Windows batch launch rejected: cmd.exe path is not absolute", .{}) catch
                    (std.fmt.bufPrint(buf, "cmd.exe: non-absolute", .{}) catch null),
                .argv => |idx| std.fmt.bufPrint(buf, "Windows batch launch rejected: argv[{d}] is not an absolute path", .{idx}) catch
                    (std.fmt.bufPrint(buf, "argv[{d}]: non-absolute", .{idx}) catch null),
            },
            .unsupported_extension => std.fmt.bufPrint(buf, "Windows batch launch rejected: argv[0] is not a .cmd or .bat script", .{}) catch
                (std.fmt.bufPrint(buf, "argv[0]: bad extension", .{}) catch null),
            .forbidden_char => |info| switch (info.source) {
                .system_cmd => std.fmt.bufPrint(buf, "Windows batch launch rejected: cmd.exe path contains unsafe {s}", .{info.category.label()}) catch
                    (std.fmt.bufPrint(buf, "cmd.exe: {s}", .{info.category.shortLabel()}) catch null),
                .argv => |idx| std.fmt.bufPrint(buf, "Windows batch launch rejected: argv[{d}] contains unsafe {s}", .{ idx, info.category.label() }) catch
                    (std.fmt.bufPrint(buf, "argv[{d}]: {s}", .{ idx, info.category.shortLabel() }) catch null),
            },
            .command_line_too_long => |len| std.fmt.bufPrint(
                buf,
                "Windows batch launch rejected: command line length ({d} UTF-16 units) exceeds cmd.exe limit ({d})",
                .{ len.utf16_units, len.max_utf16_units },
            ) catch (std.fmt.bufPrint(buf, "cmdline > {d} UTF-16", .{len.max_utf16_units}) catch null),
            .invalid_utf8 => |src| switch (src) {
                .system_cmd => std.fmt.bufPrint(buf, "Windows batch launch rejected: cmd.exe path is not valid UTF-8", .{}) catch
                    (std.fmt.bufPrint(buf, "cmd.exe: invalid UTF-8", .{}) catch null),
                .argv => |idx| std.fmt.bufPrint(buf, "Windows batch launch rejected: argv[{d}] is not valid UTF-8", .{idx}) catch
                    (std.fmt.bufPrint(buf, "argv[{d}]: invalid UTF-8", .{idx}) catch null),
            },
        };
    }

    pub fn formatDiagnostic(self: BatchCmdRejection, buf: []u8) []const u8 {
        return self.tryFormatDiagnostic(buf) orelse "Windows batch launch rejected";
    }
};

pub const BatchCmdError = error{
    NotAbsoluteBatchPath,
    UnsupportedBatchExtension,
    UnsafeWindowsBatchArg,
    BatchCommandLineTooLong,
    InvalidUtf8,
    OutOfMemory,
};

pub fn classifyWindowsExecutable(path: []const u8) WindowsExeKind {
    const trimmed = if (std.mem.startsWith(u8, path, "\\\\?\\"))
        path
    else
        std.mem.trimEnd(u8, path, ". ");
    if (std.ascii.endsWithIgnoreCase(trimmed, ".exe") or
        std.ascii.endsWithIgnoreCase(trimmed, ".com")) return .direct_pe;
    if (std.ascii.endsWithIgnoreCase(trimmed, ".cmd") or
        std.ascii.endsWithIgnoreCase(trimmed, ".bat")) return .batch_wrapper;
    return .unsupported;
}

pub fn classifyForbiddenChar(c: u8) ?ForbiddenCharCategory {
    return switch (c) {
        0 => .nul_byte,
        '\r', '\n' => .line_break,
        '"' => .double_quote,
        '%', '!' => .env_expansion,
        '&', '|', '<', '>', '^' => .shell_metacharacter,
        else => null,
    };
}

fn setRejection(out: ?*BatchCmdRejection, value: BatchCmdRejection) void {
    if (out) |slot| slot.* = value;
}

fn appendBatchQuotedToken(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    token: []const u8,
    source: ArgSource,
    out_rejection: ?*BatchCmdRejection,
) BatchCmdError!void {
    for (token) |c| {
        if (classifyForbiddenChar(c)) |category| {
            setRejection(out_rejection, .{ .forbidden_char = .{
                .source = source,
                .category = category,
            } });
            return error.UnsafeWindowsBatchArg;
        }
    }
    if (!std.unicode.utf8ValidateSlice(token)) {
        setRejection(out_rejection, .{ .invalid_utf8 = source });
        return error.InvalidUtf8;
    }
    try out.append(alloc, '"');
    try out.appendSlice(alloc, token);
    var trailing_bs: usize = 0;
    var i: usize = token.len;
    while (i > 0 and token[i - 1] == '\\') : (i -= 1) trailing_bs += 1;
    if (trailing_bs > 0) try out.appendNTimes(alloc, '\\', trailing_bs);
    try out.append(alloc, '"');
}

pub fn buildWindowsBatchCmdlineChecked(
    alloc: std.mem.Allocator,
    system_cmd_exe: []const u8,
    script_abs_path: []const u8,
    args: []const []const u8,
    out_rejection: ?*BatchCmdRejection,
) BatchCmdError![:0]u16 {
    if (!exe_lookup.isAbsolutePath(.windows, system_cmd_exe)) {
        setRejection(out_rejection, .{ .not_absolute_path = .system_cmd });
        return error.NotAbsoluteBatchPath;
    }
    if (!exe_lookup.isAbsolutePath(.windows, script_abs_path)) {
        setRejection(out_rejection, .{ .not_absolute_path = .{ .argv = 0 } });
        return error.NotAbsoluteBatchPath;
    }
    if (classifyWindowsExecutable(script_abs_path) != .batch_wrapper) {
        setRejection(out_rejection, .unsupported_extension);
        return error.UnsupportedBatchExtension;
    }

    var u8buf: std.ArrayList(u8) = .empty;
    defer u8buf.deinit(alloc);

    try appendBatchQuotedToken(alloc, &u8buf, system_cmd_exe, .system_cmd, out_rejection);
    try u8buf.appendSlice(alloc, " /d /v:off /s /c \"");

    const norm_script = try alloc.dupe(u8, script_abs_path);
    defer alloc.free(norm_script);
    if (!std.mem.startsWith(u8, norm_script, "\\\\?\\")) {
        for (norm_script) |*c| {
            if (c.* == '/') c.* = '\\';
        }
    }
    try appendBatchQuotedToken(alloc, &u8buf, norm_script, .{ .argv = 0 }, out_rejection);

    for (args, 0..) |arg, index| {
        try u8buf.append(alloc, ' ');
        try appendBatchQuotedToken(alloc, &u8buf, arg, .{ .argv = index + 1 }, out_rejection);
    }
    try u8buf.append(alloc, '"');

    const wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, u8buf.items) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => blk: {
            setRejection(out_rejection, .{ .invalid_utf8 = .{ .argv = 0 } });
            break :blk error.InvalidUtf8;
        },
    };
    if (wide.len > MAX_CMD_EXE_UTF16_UNITS) {
        const actual_len = wide.len;
        alloc.free(wide);
        setRejection(out_rejection, .{ .command_line_too_long = .{
            .utf16_units = actual_len,
            .max_utf16_units = MAX_CMD_EXE_UTF16_UNITS,
        } });
        return error.BatchCommandLineTooLong;
    }
    return wide;
}

pub fn buildWindowsBatchCmdline(
    alloc: std.mem.Allocator,
    system_cmd_exe: []const u8,
    script_abs_path: []const u8,
    args: []const []const u8,
) BatchCmdError![:0]u16 {
    return buildWindowsBatchCmdlineChecked(alloc, system_cmd_exe, script_abs_path, args, null);
}

fn isNoDefaultCwdKey(entry: []const u8) bool {
    const eq = std.mem.indexOfScalarPos(u8, entry, 1, '=') orelse return false;
    return std.ascii.eqlIgnoreCase(entry[0..eq], NO_DEFAULT_CWD_ENV_NAME);
}

pub fn withNoDefaultCurrentDirEnv(
    alloc: std.mem.Allocator,
    entries: []const [:0]const u8,
) error{OutOfMemory}![]const [:0]const u8 {
    var out: std.ArrayList([:0]const u8) = .empty;
    errdefer out.deinit(alloc);
    var placed = false;
    for (entries) |entry| {
        if (isNoDefaultCwdKey(entry)) {
            if (!placed) {
                try out.append(alloc, NO_DEFAULT_CWD_ENV_ENTRY);
                placed = true;
            }
            continue;
        }
        try out.append(alloc, entry);
    }
    if (!placed) {
        try out.append(alloc, NO_DEFAULT_CWD_ENV_ENTRY);
    }
    return out.toOwnedSlice(alloc);
}

const testing = std.testing;

test "classifyWindowsExecutable classifies PE, batch wrappers with Win32 trailing dots/spaces, and unsupported scripts" {
    try testing.expectEqual(WindowsExeKind.direct_pe, classifyWindowsExecutable("C:\\Tools\\zls.exe"));
    try testing.expectEqual(WindowsExeKind.direct_pe, classifyWindowsExecutable("C:\\Tools\\ZLS.COM"));
    try testing.expectEqual(WindowsExeKind.direct_pe, classifyWindowsExecutable("C:\\Tools\\zls.exe. "));
    try testing.expectEqual(WindowsExeKind.direct_pe, classifyWindowsExecutable("\\\\?\\C:\\Tools\\zls.exe"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("\\\\?\\C:\\Tools\\zls.exe."));

    try testing.expectEqual(WindowsExeKind.batch_wrapper, classifyWindowsExecutable("C:\\Program Files\\nodejs\\npx.cmd"));
    try testing.expectEqual(WindowsExeKind.batch_wrapper, classifyWindowsExecutable("C:\\npm\\PYRIGHT.BAT"));
    try testing.expectEqual(WindowsExeKind.batch_wrapper, classifyWindowsExecutable("C:\\npm\\foo.cmd."));
    try testing.expectEqual(WindowsExeKind.batch_wrapper, classifyWindowsExecutable("C:\\npm\\FOO.BAT   "));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("\\\\?\\C:\\npm\\foo.cmd."));

    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("C:\\npm\\foo.vbs"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("C:\\npm\\foo.ps1"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("C:\\npm\\foo.js"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("C:\\npm\\foo.wsf"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("C:\\npm\\foo.msc"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable("C:\\npm\\typescript-language-server"));
    try testing.expectEqual(WindowsExeKind.unsupported, classifyWindowsExecutable(""));
}

test "buildWindowsBatchCmdline encodes complex valid arguments and doubles trailing backslashes" {
    const a = testing.allocator;
    const wide = try buildWindowsBatchCmdline(
        a,
        "C:\\Windows\\System32\\cmd.exe",
        "C:/Program Files (x86)/nodejs/npx.cmd",
        &.{
            "-y",
            "@modelcontextprotocol/server-filesystem@0.6.2",
            "C:\\Program Files (x86)\\My Repo\\",
            "",
            "http://127.0.0.1:8080/mcp",
            "C:\\Users\\张三\\项目 (1)",
        },
    );
    defer a.free(wide);
    const utf8 = try std.unicode.utf16LeToUtf8Alloc(a, wide);
    defer a.free(utf8);
    try testing.expectEqualStrings(
        "\"C:\\Windows\\System32\\cmd.exe\" /d /v:off /s /c " ++
            "\"\"C:\\Program Files (x86)\\nodejs\\npx.cmd\" " ++
            "\"-y\" " ++
            "\"@modelcontextprotocol/server-filesystem@0.6.2\" " ++
            "\"C:\\Program Files (x86)\\My Repo\\\\\" " ++
            "\"\" " ++
            "\"http://127.0.0.1:8080/mcp\" " ++
            "\"C:\\Users\\张三\\项目 (1)\"\"",
        utf8,
    );
}

test "buildWindowsBatchCmdline rejects every forbidden character and non-absolute or non-batch paths" {
    const a = testing.allocator;
    const sys_cmd = "C:\\Windows\\System32\\cmd.exe";
    const script = "C:\\Program Files\\nodejs\\npx.cmd";

    const bad_args = [_]struct {
        arg: []const u8,
        category: ForbiddenCharCategory,
    }{
        .{ .arg = "a\x00b", .category = .nul_byte },
        .{ .arg = "line1\r\nline2", .category = .line_break },
        .{ .arg = "line1\nline2", .category = .line_break },
        .{ .arg = "line1\rline2", .category = .line_break },
        .{ .arg = "foo\"bar", .category = .double_quote },
        .{ .arg = "foo\\\"bar", .category = .double_quote },
        .{ .arg = "%TEMP%", .category = .env_expansion },
        .{ .arg = "%CMDCMDLINE:~-1%", .category = .env_expansion },
        .{ .arg = "!TEMP!", .category = .env_expansion },
        .{ .arg = "& echo pwned > /private/tmp/sentinel.txt", .category = .shell_metacharacter },
        .{ .arg = "| more", .category = .shell_metacharacter },
        .{ .arg = "> /private/tmp/out.txt", .category = .shell_metacharacter },
        .{ .arg = "< /private/tmp/in.txt", .category = .shell_metacharacter },
        .{ .arg = "foo^bar", .category = .shell_metacharacter },
        .{ .arg = "https://example.com/mcp?a=1&b=2", .category = .shell_metacharacter },
    };
    for (bad_args) |case| {
        var rejection: BatchCmdRejection = .unsupported_extension;
        try testing.expectError(
            error.UnsafeWindowsBatchArg,
            buildWindowsBatchCmdlineChecked(a, sys_cmd, script, &.{ "-y", case.arg }, &rejection),
        );
        switch (rejection) {
            .forbidden_char => |info| {
                try testing.expectEqual(case.category, info.category);
                switch (info.source) {
                    .argv => |idx| try testing.expectEqual(@as(usize, 2), idx),
                    .system_cmd => return error.TestUnexpectedResult,
                }
            },
            else => return error.TestUnexpectedResult,
        }
    }

    var rel_rejection: BatchCmdRejection = .unsupported_extension;
    try testing.expectError(
        error.NotAbsoluteBatchPath,
        buildWindowsBatchCmdlineChecked(a, sys_cmd, ".\\npx.cmd", &.{}, &rel_rejection),
    );
    try testing.expectError(
        error.NotAbsoluteBatchPath,
        buildWindowsBatchCmdline(a, "cmd.exe", script, &.{}),
    );
    try testing.expectError(
        error.UnsupportedBatchExtension,
        buildWindowsBatchCmdline(a, sys_cmd, "C:\\Tools\\foo.vbs", &.{}),
    );

    var script_char_rejection: BatchCmdRejection = .unsupported_extension;
    try testing.expectError(
        error.UnsafeWindowsBatchArg,
        buildWindowsBatchCmdlineChecked(a, sys_cmd, "C:\\dir&evil\\npx.cmd", &.{}, &script_char_rejection),
    );
    switch (script_char_rejection) {
        .forbidden_char => |info| {
            try testing.expectEqual(ForbiddenCharCategory.shell_metacharacter, info.category);
            switch (info.source) {
                .argv => |idx| try testing.expectEqual(@as(usize, 0), idx),
                .system_cmd => return error.TestUnexpectedResult,
            }
        },
        else => return error.TestUnexpectedResult,
    }
}

test "BatchCmdRejection.formatDiagnostic names argument index and category without leaking secret argument text" {
    const a = testing.allocator;
    const sys_cmd = "C:\\Windows\\System32\\cmd.exe";
    const script = "C:\\Program Files\\nodejs\\npx.cmd";

    var rejection: BatchCmdRejection = .unsupported_extension;
    try testing.expectError(
        error.UnsafeWindowsBatchArg,
        buildWindowsBatchCmdlineChecked(
            a,
            sys_cmd,
            script,
            &.{"--api-key=sk-LIVE-SECRET-98765&evil"},
            &rejection,
        ),
    );
    var diag_buf: [256]u8 = undefined;
    const msg = rejection.formatDiagnostic(&diag_buf);
    try testing.expect(std.mem.indexOf(u8, msg, "argv[1]") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "shell metacharacter") != null);
    try testing.expect(std.mem.indexOf(u8, msg, "sk-LIVE-SECRET") == null);
    try testing.expect(std.mem.indexOf(u8, msg, "--api-key") == null);
    try testing.expect(std.mem.indexOf(u8, msg, "98765") == null);
    try testing.expect(std.mem.indexOf(u8, msg, "evil") == null);

    var short_buf: [32]u8 = undefined;
    const short_msg = rejection.formatDiagnostic(&short_buf);
    try testing.expect(std.mem.indexOf(u8, short_msg, "argv[1]") != null);
    try testing.expect(std.mem.indexOf(u8, short_msg, "shell metacharacter") != null);
    try testing.expect(std.mem.indexOf(u8, short_msg, "sk-LIVE-SECRET") == null);
    try testing.expect(std.mem.indexOf(u8, short_msg, "--api-key") == null);

    const secret_cases = [_]struct {
        arg: []const u8,
        expected_label: []const u8,
    }{
        .{ .arg = "Bearer-TOKEN-SECRET\x00tail", .expected_label = "NUL byte" },
        .{ .arg = "PASSWORD-TOP-SECRET\npayload", .expected_label = "line break" },
        .{ .arg = "TOKEN-XYZ-SECRET\"quote", .expected_label = "double quote" },
        .{ .arg = "KEY-ABC-SECRET%PATH%", .expected_label = "environment expansion character" },
    };
    for (secret_cases) |sc| {
        var r: BatchCmdRejection = .unsupported_extension;
        try testing.expectError(
            error.UnsafeWindowsBatchArg,
            buildWindowsBatchCmdlineChecked(a, sys_cmd, script, &.{ "-y", "pkg", sc.arg }, &r),
        );
        const formatted = r.formatDiagnostic(&diag_buf);
        try testing.expect(std.mem.indexOf(u8, formatted, "argv[3]") != null);
        try testing.expect(std.mem.indexOf(u8, formatted, sc.expected_label) != null);
        try testing.expect(std.mem.indexOf(u8, formatted, "SECRET") == null);
    }
}

test "buildWindowsBatchCmdline enforces the 8191 UTF-16 unit boundary" {
    const a = testing.allocator;
    const sys_cmd = "C:\\Windows\\System32\\cmd.exe";
    const script = "C:\\a.cmd";
    const empty_cmd = try buildWindowsBatchCmdline(a, sys_cmd, script, &.{});
    defer a.free(empty_cmd);

    const overhead_with_one_arg = empty_cmd.len + 3;
    const exact_arg_len = MAX_CMD_EXE_UTF16_UNITS - overhead_with_one_arg;
    const exact_arg = try a.alloc(u8, exact_arg_len);
    defer a.free(exact_arg);
    @memset(exact_arg, 'x');

    const at_limit = try buildWindowsBatchCmdline(a, sys_cmd, script, &.{exact_arg});
    defer a.free(at_limit);
    try testing.expectEqual(MAX_CMD_EXE_UTF16_UNITS, at_limit.len);

    const over_arg = try a.alloc(u8, exact_arg_len + 1);
    defer a.free(over_arg);
    @memset(over_arg, 'x');
    var rejection: BatchCmdRejection = .unsupported_extension;
    try testing.expectError(
        error.BatchCommandLineTooLong,
        buildWindowsBatchCmdlineChecked(a, sys_cmd, script, &.{over_arg}, &rejection),
    );
    switch (rejection) {
        .command_line_too_long => |info| {
            try testing.expectEqual(MAX_CMD_EXE_UTF16_UNITS + 1, info.utf16_units);
            try testing.expectEqual(MAX_CMD_EXE_UTF16_UNITS, info.max_utf16_units);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "withNoDefaultCurrentDirEnv injects or overrides NoDefaultCurrentDirectoryInExePath=1 case-insensitively" {
    const a = testing.allocator;
    const added = try withNoDefaultCurrentDirEnv(a, &.{ "=C:=C:\\Work", "PATH=C:\\Windows\\System32" });
    defer a.free(added);
    try testing.expectEqual(@as(usize, 3), added.len);
    try testing.expectEqualStrings("NoDefaultCurrentDirectoryInExePath=1", added[2]);

    const overridden = try withNoDefaultCurrentDirEnv(a, &.{
        "PATH=C:\\Windows\\System32",
        "nodefaultcurrentdirectoryinexepath=0",
        "NoDefaultCurrentDirectoryInExePath=",
        "TEMP=C:\\Temp",
    });
    defer a.free(overridden);
    try testing.expectEqual(@as(usize, 3), overridden.len);
    var hits: usize = 0;
    for (overridden) |entry| {
        if (std.ascii.startsWithIgnoreCase(entry, "NoDefaultCurrentDirectoryInExePath=")) {
            try testing.expectEqualStrings("NoDefaultCurrentDirectoryInExePath=1", entry);
            hits += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), hits);
}
