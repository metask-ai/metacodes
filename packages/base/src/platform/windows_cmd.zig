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

    pub fn userLabel(self: ForbiddenCharCategory) []const u8 {
        return switch (self) {
            .nul_byte => "a NUL character",
            .line_break => "a line break",
            .double_quote => "a double quote (\")",
            .env_expansion => "an environment expansion character (% or !)",
            .shell_metacharacter => "a batch special character (&, |, <, >, or ^)",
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
    extended_path_prefix,
    reserved_device_name,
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
            .extended_path_prefix => std.fmt.bufPrint(buf, "Windows batch launch rejected: argv[0] uses an extended device path prefix", .{}) catch
                (std.fmt.bufPrint(buf, "argv[0]: extended prefix", .{}) catch null),
            .reserved_device_name => std.fmt.bufPrint(buf, "Windows batch launch rejected: argv[0] uses a reserved Windows device name", .{}) catch
                (std.fmt.bufPrint(buf, "argv[0]: reserved device", .{}) catch null),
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

    pub fn formatUserFailureDetail(self: BatchCmdRejection, buf: []u8) []const u8 {
        const fallback = "the Windows .cmd/.bat command was rejected for safety; run `node` (or the target `.exe`) directly instead";
        return switch (self) {
            .forbidden_char => |info| switch (info.source) {
                .argv => |idx| if (idx >= 1)
                    std.fmt.bufPrint(
                        buf,
                        "argument #{d} contains {s}, which cannot be passed safely through a Windows .cmd/.bat script; run `node` (or the target `.exe`) with the full `.js` script path instead, or connect over HTTP MCP for complex URLs",
                        .{ idx, info.category.userLabel() },
                    ) catch fallback
                else
                    std.fmt.bufPrint(
                        buf,
                        "the Windows .cmd/.bat script path contains {s}, which cmd.exe cannot run safely; move it to a path without special characters or run `node` (or the target `.exe`) with the full `.js` script path instead",
                        .{info.category.userLabel()},
                    ) catch fallback,
                .system_cmd => std.fmt.bufPrint(
                    buf,
                    "the Windows .cmd/.bat script path contains {s}, which cmd.exe cannot run safely; move it to a path without special characters or run `node` (or the target `.exe`) with the full `.js` script path instead",
                    .{info.category.userLabel()},
                ) catch fallback,
            },
            .command_line_too_long => |len| std.fmt.bufPrint(
                buf,
                "the Windows .cmd/.bat command line ({d} UTF-16 characters) exceeds the {d}-character Windows limit; shorten the arguments or run `node` (or the target `.exe`) directly instead of a .cmd/.bat wrapper",
                .{ len.utf16_units, len.max_utf16_units },
            ) catch fallback,
            .extended_path_prefix => std.fmt.bufPrint(
                buf,
                "Windows .cmd/.bat scripts cannot be started from an extended path prefix such as \\\\?\\ or \\??\\; configure a standard drive path (for example C:\\...) or run `node` (or the target `.exe`) directly",
                .{},
            ) catch fallback,
            .reserved_device_name => std.fmt.bufPrint(
                buf,
                "the Windows .cmd/.bat script uses a reserved Windows device name (such as CON or NUL) and cannot be executed; rename the script or run `node` (or the target `.exe`) with the full `.js` script path instead",
                .{},
            ) catch fallback,
            .not_absolute_path => std.fmt.bufPrint(
                buf,
                "the Windows .cmd/.bat script path must be a standard absolute drive or UNC path; configure an absolute path or run `node` (or the target `.exe`) directly",
                .{},
            ) catch fallback,
            .unsupported_extension => std.fmt.bufPrint(
                buf,
                "this Windows script wrapper cannot be started directly; use a .exe, .com, .cmd, or .bat command, or run `node` with the full `.js` script path",
                .{},
            ) catch fallback,
            .invalid_utf8 => |src| switch (src) {
                .argv => |idx| if (idx >= 1)
                    std.fmt.bufPrint(
                        buf,
                        "argument #{d} is not valid UTF-8 and cannot be passed to a Windows .cmd/.bat script; fix the encoding in the MCP server configuration",
                        .{idx},
                    ) catch fallback
                else
                    std.fmt.bufPrint(
                        buf,
                        "the Windows .cmd/.bat script path is not valid UTF-8; fix the path encoding in the MCP server configuration",
                        .{},
                    ) catch fallback,
                .system_cmd => std.fmt.bufPrint(
                    buf,
                    "the Windows .cmd/.bat script path is not valid UTF-8; fix the path encoding in the MCP server configuration",
                    .{},
                ) catch fallback,
            },
        };
    }
};

pub const BatchCmdError = error{
    NotAbsoluteBatchPath,
    UnsupportedBatchExtension,
    ExtendedBatchPathPrefix,
    ReservedBatchDeviceName,
    UnsafeWindowsBatchArg,
    BatchCommandLineTooLong,
    InvalidUtf8,
    OutOfMemory,
};

pub fn hasExtendedPathPrefix(path: []const u8) bool {
    if (path.len < 4) return false;
    const s0 = path[0] == '\\' or path[0] == '/';
    const s1 = path[1] == '\\' or path[1] == '/';
    const s3 = path[3] == '\\' or path[3] == '/';
    if (s0 and s1 and (path[2] == '?' or path[2] == '.') and s3) return true;
    if (s0 and path[1] == '?' and path[2] == '?' and s3) return true;
    return false;
}

const reserved_dos_device_names = [_][]const u8{
    "CON",
    "PRN",
    "AUX",
    "NUL",
    "CONIN$",
    "CONOUT$",
    "CLOCK$",
};
const reserved_dos_numbered_prefixes = [_][]const u8{ "COM", "LPT" };
const reserved_dos_numbered_suffixes = [_][]const u8{
    "0",
    "1",
    "2",
    "3",
    "4",
    "5",
    "6",
    "7",
    "8",
    "9",
    "\u{B9}",
    "\u{B2}",
    "\u{B3}",
};

pub fn hasReservedDeviceBasename(path: []const u8) bool {
    const after_sep = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |idx|
        path[idx + 1 ..]
    else if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':')
        path[2..]
    else
        path;
    const trimmed = std.mem.trimEnd(u8, after_sep, ". ");
    if (trimmed.len == 0) return false;
    const stem_end = std.mem.indexOfAny(u8, trimmed, ".:") orelse trimmed.len;
    const stem = std.mem.trimEnd(u8, trimmed[0..stem_end], ". ");
    if (stem.len == 0) return false;
    for (reserved_dos_device_names) |name| {
        if (std.ascii.eqlIgnoreCase(stem, name)) return true;
    }
    for (reserved_dos_numbered_prefixes) |prefix| {
        if (stem.len <= prefix.len or !std.ascii.eqlIgnoreCase(stem[0..prefix.len], prefix)) continue;
        for (reserved_dos_numbered_suffixes) |suffix| {
            if (std.mem.eql(u8, stem[prefix.len..], suffix)) return true;
        }
    }
    return false;
}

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
    if (hasExtendedPathPrefix(system_cmd_exe) or !exe_lookup.isAbsolutePath(.windows, system_cmd_exe)) {
        setRejection(out_rejection, .{ .not_absolute_path = .system_cmd });
        return error.NotAbsoluteBatchPath;
    }
    if (hasExtendedPathPrefix(script_abs_path)) {
        setRejection(out_rejection, .extended_path_prefix);
        return error.ExtendedBatchPathPrefix;
    }
    if (!exe_lookup.isAbsolutePath(.windows, script_abs_path)) {
        setRejection(out_rejection, .{ .not_absolute_path = .{ .argv = 0 } });
        return error.NotAbsoluteBatchPath;
    }
    if (classifyWindowsExecutable(script_abs_path) != .batch_wrapper) {
        setRejection(out_rejection, .unsupported_extension);
        return error.UnsupportedBatchExtension;
    }
    if (hasReservedDeviceBasename(script_abs_path)) {
        setRejection(out_rejection, .reserved_device_name);
        return error.ReservedBatchDeviceName;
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

fn isPathKey(entry: []const u8) ?usize {
    const eq = std.mem.indexOfScalarPos(u8, entry, 1, '=') orelse return null;
    if (std.ascii.eqlIgnoreCase(entry[0..eq], "PATH")) return eq;
    return null;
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

pub const SanitizedBatchEnv = struct {
    entries: []const [:0]const u8,
    stripped_path_segments: usize,
};

pub fn sanitizeBatchChildEnv(
    alloc: std.mem.Allocator,
    entries: []const [:0]const u8,
) error{OutOfMemory}!SanitizedBatchEnv {
    var first_path_key: ?[]const u8 = null;
    var kept_segments: std.ArrayList([]const u8) = .empty;
    defer kept_segments.deinit(alloc);
    var stripped_count: usize = 0;

    for (entries) |entry| {
        const eq = isPathKey(entry) orelse continue;
        if (first_path_key == null) first_path_key = entry[0..eq];
        var it = std.mem.splitScalar(u8, entry[eq + 1 ..], ';');
        while (it.next()) |raw_seg| {
            const trimmed_ws = std.mem.trim(u8, raw_seg, " \t");
            if (trimmed_ws.len == 0) continue;
            const unquoted = if (trimmed_ws.len >= 2 and trimmed_ws[0] == '"' and trimmed_ws[trimmed_ws.len - 1] == '"')
                std.mem.trim(u8, trimmed_ws[1 .. trimmed_ws.len - 1], " \t")
            else
                trimmed_ws;
            if (unquoted.len == 0) continue;
            if (!exe_lookup.isAbsolutePath(.windows, unquoted)) {
                stripped_count += 1;
                continue;
            }
            var duplicate = false;
            for (kept_segments.items) |prev| {
                if (std.ascii.eqlIgnoreCase(prev, unquoted)) {
                    duplicate = true;
                    break;
                }
            }
            if (!duplicate) try kept_segments.append(alloc, unquoted);
        }
    }

    var merged_path_entry: ?[:0]const u8 = null;
    errdefer if (merged_path_entry) |p| alloc.free(p);
    if (first_path_key) |key| {
        var path_buf: std.ArrayList(u8) = .empty;
        defer path_buf.deinit(alloc);
        try path_buf.appendSlice(alloc, key);
        try path_buf.append(alloc, '=');
        for (kept_segments.items, 0..) |seg, idx| {
            if (idx > 0) try path_buf.append(alloc, ';');
            try path_buf.appendSlice(alloc, seg);
        }
        merged_path_entry = try path_buf.toOwnedSliceSentinel(alloc, 0);
    }

    var out: std.ArrayList([:0]const u8) = .empty;
    errdefer out.deinit(alloc);
    var placed_no_cwd = false;
    var placed_path = false;
    for (entries) |entry| {
        if (isNoDefaultCwdKey(entry)) {
            if (!placed_no_cwd) {
                try out.append(alloc, NO_DEFAULT_CWD_ENV_ENTRY);
                placed_no_cwd = true;
            }
            continue;
        }
        if (isPathKey(entry) != null) {
            if (!placed_path) {
                if (merged_path_entry) |merged| try out.append(alloc, merged);
                placed_path = true;
            }
            continue;
        }
        try out.append(alloc, entry);
    }
    if (!placed_no_cwd) {
        try out.append(alloc, NO_DEFAULT_CWD_ENV_ENTRY);
    }
    return .{
        .entries = try out.toOwnedSlice(alloc),
        .stripped_path_segments = stripped_count,
    };
}

pub fn formatStrippedPathDiagnostic(stripped_count: usize, buf: []u8) ?[]const u8 {
    if (stripped_count == 0) return null;
    return std.fmt.bufPrint(
        buf,
        "stripped {d} non-absolute PATH segment(s) from Windows batch child environment",
        .{stripped_count},
    ) catch "stripped non-absolute PATH segment(s) from Windows batch child environment";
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

test "buildWindowsBatchCmdline rejects extended path prefixes and Win32 reserved DOS device basenames" {
    const a = testing.allocator;
    const sys_cmd = "C:\\Windows\\System32\\cmd.exe";
    const extended_scripts = [_][]const u8{
        "\\\\?\\C:\\npm\\npx.cmd",
        "//?/C:/npm/npx.cmd",
        "\\??\\C:\\npm\\npx.cmd",
        "\\\\.\\C:\\npm\\npx.cmd",
        "\\\\?\\UNC\\server\\share\\npx.bat",
    };
    for (extended_scripts) |script| {
        var rejection: BatchCmdRejection = .unsupported_extension;
        try testing.expectError(
            error.ExtendedBatchPathPrefix,
            buildWindowsBatchCmdlineChecked(a, sys_cmd, script, &.{}, &rejection),
        );
        try testing.expectEqual(BatchCmdRejection.extended_path_prefix, rejection);
        var user_buf: [512]u8 = undefined;
        const user_msg = rejection.formatUserFailureDetail(&user_buf);
        try testing.expect(std.mem.indexOf(u8, user_msg, "extended path prefix") != null);
        try testing.expect(std.mem.indexOf(u8, user_msg, "`node`") != null);
        try testing.expect(std.mem.indexOf(u8, user_msg, "npx.cmd") == null);
    }

    const reserved_scripts = [_][]const u8{
        "C:\\npm\\CON.cmd",
        "C:\\npm\\prn.bat",
        "C:\\npm\\Aux.cmd",
        "C:\\npm\\NUL.bat",
        "C:\\npm\\NUL .cmd",
        "C:\\npm\\CONIN$.cmd",
        "C:\\npm\\conout$.bat",
        "C:\\npm\\CLOCK$.cmd",
        "C:\\npm\\COM0.cmd",
        "C:\\npm\\com1.tar.cmd",
        "C:\\npm\\COM9.bat",
        "C:\\npm\\LPT0.cmd",
        "C:\\npm\\lpt5.bat",
        "C:\\npm\\LPT9.cmd.",
        "C:\\npm\\COM\u{B9}.cmd",
        "C:\\npm\\COM\u{B2}.bat",
        "C:\\npm\\LPT\u{B3}.cmd",
    };
    for (reserved_scripts) |script| {
        var rejection: BatchCmdRejection = .unsupported_extension;
        try testing.expectError(
            error.ReservedBatchDeviceName,
            buildWindowsBatchCmdlineChecked(a, sys_cmd, script, &.{}, &rejection),
        );
        try testing.expectEqual(BatchCmdRejection.reserved_device_name, rejection);
        var user_buf: [512]u8 = undefined;
        const user_msg = rejection.formatUserFailureDetail(&user_buf);
        try testing.expect(std.mem.indexOf(u8, user_msg, "reserved Windows device name") != null);
        try testing.expect(std.mem.indexOf(u8, user_msg, "`node`") != null);
    }

    const allowed_scripts = [_][]const u8{
        "C:\\npm\\console.cmd",
        "C:\\npm\\NULL.bat",
        "C:\\npm\\COM10.cmd",
        "C:\\npm\\LPT.bat",
        "C:\\npm\\.nul.cmd",
        "C:\\npm\\COM\u{B4}.cmd",
    };
    for (allowed_scripts) |script| {
        const wide = try buildWindowsBatchCmdline(a, sys_cmd, script, &.{});
        a.free(wide);
    }
}

test "sanitizeBatchChildEnv strips non-absolute PATH segments, ignores benign trailing semicolons, merges PATH casings, and logs count only" {
    const a = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const clean_trailing = try sanitizeBatchChildEnv(arena, &.{
        "=C:=C:\\Repo",
        "Path=C:\\Windows\\System32;C:\\Program Files\\nodejs;;",
        "TEMP=C:\\Temp",
    });
    try testing.expectEqual(@as(usize, 0), clean_trailing.stripped_path_segments);
    var diag_buf: [160]u8 = undefined;
    try testing.expect(formatStrippedPathDiagnostic(clean_trailing.stripped_path_segments, &diag_buf) == null);
    try testing.expectEqual(@as(usize, 4), clean_trailing.entries.len);
    try testing.expectEqualStrings("Path=C:\\Windows\\System32;C:\\Program Files\\nodejs", clean_trailing.entries[1]);
    try testing.expectEqualStrings("NoDefaultCurrentDirectoryInExePath=1", clean_trailing.entries[3]);

    const mixed = try sanitizeBatchChildEnv(arena, &.{
        "Path=.;..;.\\secret-rel-bin;bin;\"C:\\Program Files (x86)\\nodejs\";C:rel-token;",
        "PATH=C:;\\rooted;\\\\server\\;\\\\.\\pipe\\secret;C:\\Windows\\System32;C:\\Program Files (x86)\\nodejs;\".\\quoted-rel\"",
    });
    try testing.expectEqual(@as(usize, 10), mixed.stripped_path_segments);
    try testing.expectEqual(@as(usize, 2), mixed.entries.len);
    try testing.expectEqualStrings(
        "Path=C:\\Program Files (x86)\\nodejs;C:\\Windows\\System32",
        mixed.entries[0],
    );
    try testing.expectEqualStrings("NoDefaultCurrentDirectoryInExePath=1", mixed.entries[1]);

    const diag = formatStrippedPathDiagnostic(mixed.stripped_path_segments, &diag_buf) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(
        "stripped 10 non-absolute PATH segment(s) from Windows batch child environment",
        diag,
    );
    try testing.expect(std.mem.indexOf(u8, diag, "secret") == null);
    try testing.expect(std.mem.indexOf(u8, diag, "Program Files") == null);
}

test "BatchCmdRejection.formatUserFailureDetail gives plain-language reasons and remedies without leaking secret values" {
    const a = testing.allocator;
    const sys_cmd = "C:\\Windows\\System32\\cmd.exe";
    const script = "C:\\Program Files\\nodejs\\npx.cmd";
    var buf: [512]u8 = undefined;

    var char_rej: BatchCmdRejection = .unsupported_extension;
    try testing.expectError(
        error.UnsafeWindowsBatchArg,
        buildWindowsBatchCmdlineChecked(a, sys_cmd, script, &.{ "-y", "https://example.com/mcp?token=SECRET999&x=1" }, &char_rej),
    );
    const char_msg = char_rej.formatUserFailureDetail(&buf);
    try testing.expect(std.mem.indexOf(u8, char_msg, "argument #2") != null);
    try testing.expect(std.mem.indexOf(u8, char_msg, "batch special character") != null);
    try testing.expect(std.mem.indexOf(u8, char_msg, "`node`") != null);
    try testing.expect(std.mem.indexOf(u8, char_msg, "HTTP MCP") != null);
    try testing.expect(std.mem.indexOf(u8, char_msg, "SECRET999") == null);
    try testing.expect(std.mem.indexOf(u8, char_msg, "example.com") == null);

    const len_rej = BatchCmdRejection{ .command_line_too_long = .{ .utf16_units = 9000, .max_utf16_units = 8191 } };
    const len_msg = len_rej.formatUserFailureDetail(&buf);
    try testing.expect(std.mem.indexOf(u8, len_msg, "9000 UTF-16 characters") != null);
    try testing.expect(std.mem.indexOf(u8, len_msg, "8191-character") != null);
    try testing.expect(std.mem.indexOf(u8, len_msg, "`node`") != null);
}

test "buildWindowsBatchCmdlineChecked round-trips trailing-backslash and Unicode args through npx.cmd %* and Args.Iterator.Windows" {
    const a = testing.allocator;
    const sys_cmd = "C:\\Windows\\System32\\cmd.exe";
    const npm_dir = "C:\\Users\\runner\\AppData\\Roaming\\npm";
    const script = "C:\\Users\\runner\\AppData\\Roaming\\npm\\npx.cmd";
    const arg_pkg = "@scope/pkg@1.0.0";
    const arg_win_trailing = "C:\\Program Files (x86)\\My Repo\\";
    const arg_unicode = "C:\\Users\\张三\\项目 (1)";

    const cmd_wide = try buildWindowsBatchCmdlineChecked(
        a,
        sys_cmd,
        script,
        &.{ "-y", arg_pkg, arg_win_trailing, arg_unicode },
        null,
    );
    defer a.free(cmd_wide);

    const cmd_utf8 = try std.unicode.utf16LeToUtf8Alloc(a, cmd_wide);
    defer a.free(cmd_utf8);

    const switch_marker = " /d /v:off /s /c \"";
    const marker_pos = std.mem.indexOf(u8, cmd_utf8, switch_marker) orelse return error.MissingCmdSwitchMarker;
    const body_start = marker_pos + switch_marker.len;
    if (cmd_utf8.len <= body_start or cmd_utf8[cmd_utf8.len - 1] != '"') return error.MalformedCmdOuterQuotes;
    const inner_body = cmd_utf8[body_start .. cmd_utf8.len - 1];

    const quoted_script_prefix = "\"" ++ script ++ "\" ";
    try testing.expect(std.mem.startsWith(u8, inner_body, quoted_script_prefix));
    const pct_star = inner_body[quoted_script_prefix.len..];

    const node_cmdline_utf8 = try std.fmt.allocPrint(
        a,
        "\"node\"  \"{s}\\\\node_modules\\npm\\bin\\npx-cli.js\" {s}",
        .{ npm_dir, pct_star },
    );
    defer a.free(node_cmdline_utf8);

    const node_cmdline_w = try std.unicode.utf8ToUtf16LeAlloc(a, node_cmdline_utf8);
    defer a.free(node_cmdline_w);

    var win_it = try std.process.Args.Iterator.Windows.init(a, node_cmdline_w);
    defer win_it.deinit();

    const parsed0 = win_it.next() orelse return error.MissingArg0;
    try testing.expectEqualStrings("node", parsed0);
    const parsed1 = win_it.next() orelse return error.MissingArg1;
    try testing.expectEqualStrings("C:\\Users\\runner\\AppData\\Roaming\\npm\\\\node_modules\\npm\\bin\\npx-cli.js", parsed1);
    const parsed2 = win_it.next() orelse return error.MissingArg2;
    try testing.expectEqualStrings("-y", parsed2);
    const parsed3 = win_it.next() orelse return error.MissingArg3;
    try testing.expectEqualStrings(arg_pkg, parsed3);
    const parsed4 = win_it.next() orelse return error.MissingArg4;
    try testing.expectEqualStrings(arg_win_trailing, parsed4);
    const parsed5 = win_it.next() orelse return error.MissingArg5;
    try testing.expectEqualStrings(arg_unicode, parsed5);
    try testing.expect(win_it.next() == null);
}
