const std = @import("std");
const bash_readonly = @import("bash_readonly.zig");

pub fn isReadonly(command: []const u8) bool {
    if (command.len == 0 or command.len > bash_readonly.MAX_COMMAND_BYTES) return false;
    var values: [bash_readonly.MAX_COMMAND_BYTES]u8 = undefined;
    var lexer = Lexer{ .src = command, .out = &values };
    return classifyScript(&lexer) catch false;
}

fn classifyScript(lexer: *Lexer) Unsupported!bool {
    var words: [bash_readonly.MAX_WORDS]Word = undefined;
    var count: usize = 0;
    while (true) {
        const token = try lexer.next();
        switch (token) {
            .word => |w| {
                if (count == words.len) return false;
                words[count] = w;
                count += 1;
            },
            .redirect => {},
            .separator, .end => {
                if (count > 0 and !commandIsReadonly(words[0..count])) return false;
                count = 0;
                if (token == .end) return true;
            },
        }
    }
}

const Unsupported = error{Unsupported};

const Word = struct {
    value: []const u8,
    quoted: bool,

    fn isParameter(self: Word) bool {
        if (self.quoted or self.value.len < 2 or self.value[0] != '-') return false;
        const c = self.value[1];
        return std.ascii.isAlphabetic(c) or c == '_';
    }

    fn isEndOfParameters(self: Word) bool {
        return !self.quoted and std.mem.eql(u8, self.value, "--");
    }
};

const Token = union(enum) {
    word: Word,
    redirect,
    separator,
    end,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    out: []u8,
    out_len: usize = 0,

    fn next(self: *Lexer) Unsupported!Token {
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t')) self.pos += 1;
        if (self.pos >= self.src.len) return .end;
        const c = self.src[self.pos];
        switch (c) {
            '\n', ';' => {
                self.pos += 1;
                return .separator;
            },
            '&' => {
                if (!self.at(1, '&')) return error.Unsupported;
                self.pos += 2;
                return .separator;
            },
            '|' => {
                self.pos += if (self.at(1, '|')) 2 else 1;
                return .separator;
            },
            '>' => return self.redirect(),
            '1'...'6', '*' => if (self.at(1, '>')) {
                self.pos += 1;
                return self.redirect();
            },
            else => {},
        }
        return .{ .word = switch (c) {
            '\'' => try self.singleQuoted(),
            '"' => try self.doubleQuoted(),
            else => try self.bareword(),
        } };
    }

    fn at(self: *const Lexer, offset: usize, c: u8) bool {
        const i = self.pos + offset;
        return i < self.src.len and self.src[i] == c;
    }

    fn atDelimiter(self: *const Lexer) bool {
        if (self.pos >= self.src.len) return true;
        return switch (self.src[self.pos]) {
            ' ', '\t', '\n', ';', '|', '&', '>' => true,
            else => false,
        };
    }

    fn put(self: *Lexer, c: u8) Unsupported!void {
        if ((c < 0x20 and c != '\t') or c >= 0x7f) return error.Unsupported;
        if (self.out_len == self.out.len) return error.Unsupported;
        self.out[self.out_len] = c;
        self.out_len += 1;
    }

    fn finish(self: *Lexer, start: usize, quoted: bool) Unsupported!Word {
        if (!self.atDelimiter()) return error.Unsupported;
        const value = self.out[start..self.out_len];
        if (namesRemoteHost(value)) return error.Unsupported;
        return .{ .value = value, .quoted = quoted };
    }

    fn singleQuoted(self: *Lexer) Unsupported!Word {
        const start = self.out_len;
        self.pos += 1;
        while (true) {
            if (self.pos >= self.src.len) return error.Unsupported;
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '\'') {
                if (!self.at(0, '\'')) break;
                self.pos += 1;
            }
            try self.put(c);
        }
        return self.finish(start, true);
    }

    fn doubleQuoted(self: *Lexer) Unsupported!Word {
        const start = self.out_len;
        self.pos += 1;
        while (true) {
            if (self.pos >= self.src.len) return error.Unsupported;
            const c = self.src[self.pos];
            self.pos += 1;
            switch (c) {
                '$', '`' => return error.Unsupported,
                '"' => {
                    if (!self.at(0, '"')) break;
                    self.pos += 1;
                },
                else => {},
            }
            try self.put(c);
        }
        return self.finish(start, true);
    }

    fn bareword(self: *Lexer) Unsupported!Word {
        const start = self.out_len;
        while (!self.atDelimiter()) {
            const c = self.src[self.pos];
            switch (c) {
                '$', '@', '(', ')', '{', '}', '[', ']', '`', '#', '<', ',', '\'', '"' => return error.Unsupported,
                else => try self.put(c),
            }
            self.pos += 1;
        }
        const word = try self.finish(start, false);
        if (std.mem.eql(u8, word.value, "--%")) return error.Unsupported;
        if (word.isParameter()) {
            if (std.mem.indexOfScalar(u8, word.value, ':')) |colon| {
                if (namesRemoteHost(word.value[colon + 1 ..])) return error.Unsupported;
            }
        }
        return word;
    }

    fn redirect(self: *Lexer) Unsupported!Token {
        self.pos += 1;
        if (self.at(0, '&')) {
            self.pos += 1;
            if (!self.at(0, '1')) return error.Unsupported;
            self.pos += 1;
            if (!self.atDelimiter() or self.at(0, '>')) return error.Unsupported;
            return .redirect;
        }
        if (self.at(0, '>')) self.pos += 1;
        while (self.pos < self.src.len and (self.src[self.pos] == ' ' or self.src[self.pos] == '\t')) self.pos += 1;
        const target = "$null";
        if (self.src.len - self.pos < target.len or
            !std.ascii.eqlIgnoreCase(self.src[self.pos .. self.pos + target.len], target)) return error.Unsupported;
        self.pos += target.len;
        if (!self.atDelimiter() or self.at(0, '>')) return error.Unsupported;
        return .redirect;
    }
};

fn namesRemoteHost(value: []const u8) bool {
    return value.len >= 2 and (value[0] == '\\' or value[0] == '/') and (value[1] == '\\' or value[1] == '/');
}

const Param = struct {
    name: []const u8,
    value: bool = false,
    alias: bool = false,
};

const Cmdlet = struct {
    names: []const []const u8,
    params: []const Param,
};

const COMMON = [_]Param{
    .{ .name = "Verbose" },
    .{ .name = "vb", .alias = true },
    .{ .name = "Debug" },
    .{ .name = "db", .alias = true },
    .{ .name = "ErrorAction", .value = true },
    .{ .name = "ea", .value = true, .alias = true },
    .{ .name = "WarningAction", .value = true },
    .{ .name = "wa", .value = true, .alias = true },
    .{ .name = "InformationAction", .value = true },
    .{ .name = "infa", .value = true, .alias = true },
    .{ .name = "ProgressAction", .value = true },
    .{ .name = "proga", .value = true, .alias = true },
};

const PATHS = [_]Param{
    .{ .name = "Path", .value = true },
    .{ .name = "LiteralPath", .value = true },
    .{ .name = "PSPath", .value = true, .alias = true },
    .{ .name = "LP", .value = true, .alias = true },
};

const FILTERS = [_]Param{
    .{ .name = "Filter", .value = true },
    .{ .name = "Include", .value = true },
    .{ .name = "Exclude", .value = true },
};

const CMDLETS = [_]Cmdlet{
    .{ .names = &.{ "Get-ChildItem", "gci", "ls", "dir" }, .params = &(PATHS ++ FILTERS ++ [_]Param{
        .{ .name = "Recurse" },
        .{ .name = "s", .alias = true },
        .{ .name = "Depth", .value = true },
        .{ .name = "Force" },
        .{ .name = "Name" },
        .{ .name = "Attributes", .value = true },
        .{ .name = "FollowSymlink" },
        .{ .name = "Directory" },
        .{ .name = "ad", .alias = true },
        .{ .name = "d", .alias = true },
        .{ .name = "File" },
        .{ .name = "af", .alias = true },
        .{ .name = "Hidden" },
        .{ .name = "ah", .alias = true },
        .{ .name = "h", .alias = true },
        .{ .name = "ReadOnly" },
        .{ .name = "ar", .alias = true },
        .{ .name = "System" },
        .{ .name = "as", .alias = true },
    }) },
    .{ .names = &.{ "Get-Content", "gc", "cat", "type" }, .params = &(PATHS ++ FILTERS ++ [_]Param{
        .{ .name = "TotalCount", .value = true },
        .{ .name = "Head", .value = true, .alias = true },
        .{ .name = "First", .value = true, .alias = true },
        .{ .name = "Tail", .value = true },
        .{ .name = "Last", .value = true, .alias = true },
        .{ .name = "ReadCount", .value = true },
        .{ .name = "Raw" },
        .{ .name = "Encoding", .value = true },
        .{ .name = "Delimiter", .value = true },
        .{ .name = "Stream", .value = true },
        .{ .name = "Force" },
        .{ .name = "AsByteStream" },
    }) },
    .{ .names = &.{ "Select-String", "sls" }, .params = &(PATHS ++ [_]Param{
        .{ .name = "Pattern", .value = true },
        .{ .name = "SimpleMatch" },
        .{ .name = "CaseSensitive" },
        .{ .name = "NotMatch" },
        .{ .name = "AllMatches" },
        .{ .name = "List" },
        .{ .name = "Quiet" },
        .{ .name = "Raw" },
        .{ .name = "NoEmphasis" },
        .{ .name = "Context", .value = true },
        .{ .name = "Include", .value = true },
        .{ .name = "Exclude", .value = true },
        .{ .name = "Encoding", .value = true },
    }) },
    .{ .names = &.{ "Measure-Object", "measure" }, .params = &.{
        .{ .name = "Property", .value = true },
        .{ .name = "Line" },
        .{ .name = "Word" },
        .{ .name = "Character" },
        .{ .name = "IgnoreWhiteSpace" },
        .{ .name = "Sum" },
        .{ .name = "Average" },
        .{ .name = "Maximum" },
        .{ .name = "Minimum" },
        .{ .name = "StandardDeviation" },
        .{ .name = "AllStats" },
    } },
    .{ .names = &.{ "Select-Object", "select" }, .params = &.{
        .{ .name = "Property", .value = true },
        .{ .name = "ExcludeProperty", .value = true },
        .{ .name = "ExpandProperty", .value = true },
        .{ .name = "First", .value = true },
        .{ .name = "Last", .value = true },
        .{ .name = "Skip", .value = true },
        .{ .name = "SkipLast", .value = true },
        .{ .name = "Index", .value = true },
        .{ .name = "SkipIndex", .value = true },
        .{ .name = "Unique" },
        .{ .name = "CaseInsensitive" },
    } },
    .{ .names = &.{ "Get-Location", "gl", "pwd" }, .params = &.{
        .{ .name = "PSProvider", .value = true },
        .{ .name = "PSDrive", .value = true },
        .{ .name = "Stack" },
        .{ .name = "StackName", .value = true },
    } },
    .{ .names = &.{"Test-Path"}, .params = &(PATHS ++ FILTERS ++ [_]Param{
        .{ .name = "PathType", .value = true },
        .{ .name = "Type", .value = true, .alias = true },
        .{ .name = "IsValid" },
        .{ .name = "OlderThan", .value = true },
        .{ .name = "NewerThan", .value = true },
    }) },
    .{ .names = &.{ "Resolve-Path", "rvpa" }, .params = &(PATHS ++ [_]Param{
        .{ .name = "Relative" },
        .{ .name = "RelativeBasePath", .value = true },
    }) },
    .{ .names = &.{ "Get-Item", "gi" }, .params = &(PATHS ++ FILTERS ++ [_]Param{
        .{ .name = "Force" },
        .{ .name = "Stream", .value = true },
    }) },
};

const NATIVES = [_]struct { name: []const u8, native: bash_readonly.Native }{
    .{ .name = "rg", .native = .rg },
    .{ .name = "rg.exe", .native = .rg },
    .{ .name = "git", .native = .git },
    .{ .name = "git.exe", .native = .git },
};

fn isOneOfIgnoreCase(value: []const u8, set: []const []const u8) bool {
    for (set) |item| {
        if (std.ascii.eqlIgnoreCase(value, item)) return true;
    }
    return false;
}

fn commandIsReadonly(words: []const Word) bool {
    const head = words[0];
    if (head.quoted) return false;
    const args = words[1..];
    for (NATIVES) |entry| {
        if (std.ascii.eqlIgnoreCase(head.value, entry.name)) return nativeIsReadonly(entry.native, args);
    }
    for (CMDLETS) |cmdlet| {
        if (isOneOfIgnoreCase(head.value, cmdlet.names)) return cmdletIsReadonly(cmdlet.params, args);
    }
    return false;
}

fn nativeIsReadonly(native: bash_readonly.Native, args: []const Word) bool {
    var all: [bash_readonly.MAX_WORDS][]const u8 = undefined;
    var without_end_of_options: [bash_readonly.MAX_WORDS][]const u8 = undefined;
    var kept: usize = 0;
    for (args, 0..) |arg, i| {
        const v = arg.value;
        if (v.len == 0 or std.mem.indexOfScalar(u8, v, '"') != null) return false;
        if (std.mem.indexOfAny(u8, v, " \t") != null and v[v.len - 1] == '\\') return false;
        all[i] = v;
        if (std.mem.eql(u8, v, "--")) continue;
        without_end_of_options[kept] = v;
        kept += 1;
    }
    return bash_readonly.nativeIsReadonly(native, all[0..args.len]) and
        bash_readonly.nativeIsReadonly(native, without_end_of_options[0..kept]);
}

fn resolveParam(name: []const u8, params: []const Param) ?Param {
    for ([_][]const Param{ params, &COMMON }) |table| {
        for (table) |param| {
            if (std.ascii.eqlIgnoreCase(param.name, name)) return param;
        }
    }
    var found: ?Param = null;
    for ([_][]const Param{ params, &COMMON }) |table| {
        for (table) |param| {
            if (param.alias or param.name.len < name.len) continue;
            if (!std.ascii.eqlIgnoreCase(param.name[0..name.len], name)) continue;
            if (found != null) return null;
            found = param;
        }
    }
    return found;
}

fn cmdletIsReadonly(params: []const Param, args: []const Word) bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.isEndOfParameters()) return true;
        if (!arg.isParameter()) continue;
        const body = arg.value[1..];
        const colon = std.mem.indexOfScalar(u8, body, ':');
        const param = resolveParam(body[0 .. colon orelse body.len], params) orelse return false;
        if (colon) |c| {
            if (!param.value) return false;
            if (c + 1 < body.len) continue;
        } else if (!param.value) continue;
        i += 1;
        if (i >= args.len or args[i].isParameter() or args[i].isEndOfParameters()) return false;
    }
    return true;
}

const testing = std.testing;

test "searches and listings run without a prompt" {
    try testing.expect(isReadonly("Get-ChildItem -Recurse -Filter *.zig src"));
    try testing.expect(isReadonly("Get-ChildItem -Recurse src | Select-String -SimpleMatch -Pattern 'x'"));
    try testing.expect(isReadonly("rg -n x src"));
    try testing.expect(isReadonly("rg.exe --files -g '*.zig' src"));
    try testing.expect(isReadonly("git status; git log --oneline -5"));
    try testing.expect(isReadonly("gci -Recurse -Filter *.md docs | measure"));
    try testing.expect(isReadonly("ls src -Directory && dir -s -File"));
    try testing.expect(isReadonly("Get-Content README.md -TotalCount 20 | Select-Object -Skip 5 -First 3"));
    try testing.expect(isReadonly("cat -Path:README.md -Tail 5"));
    try testing.expect(isReadonly("sls -Pattern \"a b\" -Path src\\*.zig -Context 2"));
    try testing.expect(isReadonly("Test-Path -LiteralPath 'C:\\repo\\it''s.txt' -PathType Leaf"));
    try testing.expect(isReadonly("Resolve-Path ..\\x -Relative; Get-Location; pwd"));
    try testing.expect(isReadonly("Get-Item . -Force -ea SilentlyContinue"));
    try testing.expect(isReadonly("GET-CHILDITEM -RECURSE"));
    try testing.expect(isReadonly("rg -n x src 2>$null || git diff --stat"));
    try testing.expect(isReadonly("rg -n x src 2>&1 | Select-Object -First 10"));
    try testing.expect(isReadonly("Get-ChildItem -- -Recurse"));
}

test "writes, execution and unparsed syntax still ask" {
    try testing.expect(!isReadonly("Remove-Item x"));
    try testing.expect(!isReadonly("Set-Content f x"));
    try testing.expect(!isReadonly("Get-Content f | Out-File g"));
    try testing.expect(!isReadonly("Get-ChildItem > out.txt"));
    try testing.expect(!isReadonly("Get-ChildItem >> out.txt"));
    try testing.expect(!isReadonly("Get-ChildItem 2> err.txt"));
    try testing.expect(!isReadonly("Get-ChildItem *> $nullx"));
    try testing.expect(!isReadonly("Get-ChildItem 2>&2"));
    try testing.expect(!isReadonly("Get-ChildItem < in.txt"));
    try testing.expect(!isReadonly("Get-ChildItem | ForEach-Object { Remove-Item $_ }"));
    try testing.expect(!isReadonly("Get-ChildItem | % { $_ }"));
    try testing.expect(!isReadonly("iex 'Remove-Item x'"));
    try testing.expect(!isReadonly("Invoke-Expression 'rm x'"));
    try testing.expect(!isReadonly("Start-Process notepad"));
    try testing.expect(!isReadonly("& rg x"));
    try testing.expect(!isReadonly("rg x &"));
    try testing.expect(!isReadonly(". .\\profile.ps1"));
    try testing.expect(!isReadonly(".\\rg.exe x"));
    try testing.expect(!isReadonly("'rg' x"));
    try testing.expect(!isReadonly("powershell -EncodedCommand AAAA"));
    try testing.expect(!isReadonly("cmd /c dir"));
    try testing.expect(!isReadonly("Get-ChildItem; rm x"));
    try testing.expect(!isReadonly("Get-ChildItem\nRemove-Item x"));
}

test "expressions, variables and escapes are refused" {
    try testing.expect(!isReadonly("Get-Content $(Remove-Item x)"));
    try testing.expect(!isReadonly("Get-Content @(1)"));
    try testing.expect(!isReadonly("Get-Content @args"));
    try testing.expect(!isReadonly("$x = 1; Get-Location"));
    try testing.expect(!isReadonly("Get-Content $env:FILE"));
    try testing.expect(!isReadonly("Get-Content \"$(rm x)\""));
    try testing.expect(!isReadonly("Get-Content \"`$x\""));
    try testing.expect(!isReadonly("Get-Content (Remove-Item x)"));
    try testing.expect(!isReadonly("Get-Content [IO.File]::Delete('x')"));
    try testing.expect(!isReadonly("Get-Content x`; rm y"));
    try testing.expect(!isReadonly("Get-Content x # comment"));
    try testing.expect(!isReadonly("Get-Content 'unterminated"));
    try testing.expect(!isReadonly("Get-Content 'a'b"));
    try testing.expect(!isReadonly("Get-Content a'b'"));
    try testing.expect(!isReadonly("Get-Content x\r"));
    try testing.expect(!isReadonly("Get-Content \xe2\x80\x98x\xe2\x80\x99"));
    try testing.expect(!isReadonly("Get-ChildItem \xe2\x80\x93Recurse"));
    try testing.expect(!isReadonly("rg --% --pre x"));
    try testing.expect(!isReadonly(""));
}

test "parameters resolve like PowerShell, unknown or dangerous ones ask" {
    try testing.expect(!isReadonly("Get-Content f -Wait"));
    try testing.expect(!isReadonly("Get-ChildItem -OutVariable PSDefaultParameterValues"));
    try testing.expect(!isReadonly("Get-ChildItem -Recurse:x"));
    try testing.expect(!isReadonly("Get-ChildItem -Path"));
    try testing.expect(!isReadonly("Get-ChildItem -Path -Recurse"));
    try testing.expect(!isReadonly("Get-ChildItem -F x"));
    try testing.expect(!isReadonly("Get-ChildItem -Fil x"));
    try testing.expect(!isReadonly("Select-String -Pattern x -Path f -InputObject y"));
    try testing.expect(isReadonly("Get-ChildItem -Filt *.zig -Rec"));
    try testing.expect(isReadonly("Get-ChildItem -Path: src"));
    try testing.expect(isReadonly("Select-String '-Pattern' f"));
}

test "native rg and git keep their own checks" {
    try testing.expect(!isReadonly("rg --pre ./x foo"));
    try testing.expect(!isReadonly("rg -- --pre x"));
    try testing.expect(!isReadonly("rg x 'a\" --pre=evil \"b'"));
    try testing.expect(!isReadonly("rg x 'dir with space\\'"));
    try testing.expect(!isReadonly("rg '' --pre x"));
    try testing.expect(!isReadonly("rg x,--pre=evil src"));
    try testing.expect(!isReadonly("git push"));
    try testing.expect(!isReadonly("git -c core.pager=x log"));
    try testing.expect(!isReadonly("git log -- --output=x"));
    try testing.expect(!isReadonly("git '' status"));
    try testing.expect(isReadonly("git log -- src"));
    try testing.expect(isReadonly("Git.exe diff --stat"));
    try testing.expect(isReadonly("rg -n 'a b' 'C:\\dir with space'"));
}

test "paths naming a remote host ask" {
    try testing.expect(!isReadonly("Get-Content \\\\host\\share\\f"));
    try testing.expect(!isReadonly("Get-Content //host/share/f"));
    try testing.expect(!isReadonly("Get-Content -Path:\\\\host\\share\\f"));
    try testing.expect(!isReadonly("Get-Content '\\\\host\\share\\f'"));
    try testing.expect(!isReadonly("rg x \\\\host\\share"));
    try testing.expect(isReadonly("Get-Content C:\\repo\\f"));
    try testing.expect(isReadonly("rg -n https://example.com src"));
}
