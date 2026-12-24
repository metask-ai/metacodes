const std = @import("std");
const bash_parser = @import("bash_parser.zig");
const bash_readonly = @import("bash_readonly.zig");

pub const Class = enum {
    none,
    attributes,
    reads_secret,
    writes_secret,
};

const SEPARATORS = " \t\r\n;|&()<>[]{},";
const MAX_DEPTH = 4;

const SECURITY_SUBCOMMANDS = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "list-keychains",
    "show-keychain-info",
    "default-keychain",
    "dump-keychain",
    "export",
};

const WRAPPERS = [_][]const u8{ "sudo", "env", "command", "exec", "nohup", "time", "nice", "timeout", "stdbuf", "xargs", "builtin" };
const KEYWORDS = [_][]const u8{ "{", "(", "!", "if", "then", "else", "elif", "do", "while", "until" };
const WRITE_PROGRAMS = [_][]const u8{ "tee", "cp", "mv", "install", "ln", "scp", "rsync", "truncate", "Export-Clixml", "Out-File", "Set-Content", "Add-Content", "Tee-Object", "Export-Csv" };
const EVALUATORS = [_][]const u8{ "eval", "source", "." };
const WRAPPER_VALUE_OPTIONS = [_][]const u8{ "-u", "-g", "-h", "-C", "-p", "-D" };
const INTERPRETERS = [_][]const u8{ "python", "python3", "python2", "node", "ruby", "perl", "osascript", "sh", "bash", "zsh", "dash", "ksh", "fish", "pwsh", "powershell", "eval", "source", "." };
const MARKERS = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "secret-tool",
    "Get-StoredCredential",
    "CredentialManager",
};
const MEMBER_CALLS = [_][]const u8{ ".RetrievePassword", ".GetNetworkCredential" };
const VAULT_TYPE = "PasswordVault";
const TEXT_SEARCHERS = [_][]const u8{ "rg", "grep", "git", "ag", "findstr", "Select-String" };
const STDIN_SCRIPTS = [_][]const u8{ "-", "/dev/stdin", "/dev/fd/0" };

const Tok = struct {
    value: []const u8,
    dynamic: bool,
};

pub fn classify(scratch: std.mem.Allocator, command: []const u8) Class {
    const summary = summarize(scratch, command) orelse return .reads_secret;
    const class = summary.class();
    if (class == .reads_secret or class == .writes_secret) return class;
    if (!mentions(scratch, command)) return class;
    return if (summary.writes_file) .writes_secret else .reads_secret;
}

fn summarize(scratch: std.mem.Allocator, command: []const u8) ?Summary {
    var summary = Summary{};
    classifyText(scratch, command, &summary, 0) catch return null;
    if (summary.dynamic_script) {
        const whole = normalize(scratch, command) catch return null;
        defer scratch.free(whole);
        summary.command_marker = hasMarker(whole);
    }
    return summary;
}

const MENTION_MARKERS = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "secret-tool",
};

const MENTION_SUBCOMMANDS = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "export",
};

fn mentions(scratch: std.mem.Allocator, command: []const u8) bool {
    const normalized = scratch.alloc(u8, command.len) catch return true;
    defer scratch.free(normalized);
    var len: usize = 0;
    for (command) |byte| switch (byte) {
        '\'', '"', '\\' => {},
        else => {
            normalized[len] = byte;
            len += 1;
        },
    };
    const text = normalized[0..len];
    for (MENTION_MARKERS) |marker| {
        if (std.mem.indexOf(u8, text, marker) != null) return true;
    }
    return runsSecretSubcommand(text);
}

fn runsSecretSubcommand(text: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, text, SEPARATORS);
    while (tokens.next()) |token| {
        const base = if (std.mem.lastIndexOfScalar(u8, token, '/')) |slash| token[slash + 1 ..] else token;
        if (!std.mem.eql(u8, base, "security")) continue;
        const next = tokens.peek() orelse continue;
        if (next[0] == '$' or std.mem.indexOfScalar(u8, next, '`') != null) return true;
        for (MENTION_SUBCOMMANDS) |subcommand| {
            if (std.mem.eql(u8, next, subcommand)) return true;
        }
    }
    return false;
}

pub fn classifyCall(scratch: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) Class {
    if (!std.mem.eql(u8, tool_name, "Bash") and !std.mem.eql(u8, tool_name, "Monitor")) return .none;
    const command = bash_readonly.commandFromInput(scratch, args_json) orelse
        return if (hasMarker(args_json)) .reads_secret else .none;
    defer scratch.free(command);
    return classify(scratch, command);
}

const Summary = struct {
    attributes: bool = false,
    reads: bool = false,
    explicit_write: bool = false,
    writes_file: bool = false,
    stdin_interpreter: bool = false,
    marker_text: bool = false,
    marker_written: bool = false,
    dynamic_script: bool = false,
    command_marker: bool = false,

    fn class(self: Summary) Class {
        if (self.explicit_write) return .writes_secret;
        const reads = self.reads or (self.stdin_interpreter and self.marker_text) or (self.dynamic_script and self.command_marker);
        if (reads) return if (self.writes_file) .writes_secret else .reads_secret;
        if (self.attributes) return .attributes;
        return .none;
    }
};

fn classifyText(scratch: std.mem.Allocator, text: []const u8, summary: *Summary, depth: usize) error{OutOfMemory}!void {
    if (depth > MAX_DEPTH) {
        summary.reads = true;
        return;
    }
    const segments = try bash_parser.splitCompound(scratch, text);
    defer scratch.free(segments);
    var body = false;
    var previous_marker = false;
    for (segments) |segment| {
        try classifySubstitutions(scratch, segment, summary, depth);
        const normalized = try normalize(scratch, segment);
        defer scratch.free(normalized);
        previous_marker = try classifySegment(scratch, segment, normalized, summary, &body, previous_marker);
    }
}

fn classifySubstitutions(scratch: std.mem.Allocator, segment: []const u8, summary: *Summary, depth: usize) error{OutOfMemory}!void {
    var i: usize = 0;
    while (i < segment.len) {
        if ((segment[i] == '$' or segment[i] == '<' or segment[i] == '>') and i + 1 < segment.len and segment[i + 1] == '(') {
            var level: usize = 1;
            var end = i + 2;
            while (end < segment.len and level > 0) : (end += 1) {
                if (segment[end] == '(') level += 1;
                if (segment[end] == ')') level -= 1;
            }
            const body_end = if (level == 0) end - 1 else segment.len;
            try classifyText(scratch, segment[i + 2 .. body_end], summary, depth + 1);
            i = end;
        } else if (segment[i] == '`') {
            const close = std.mem.indexOfScalarPos(u8, segment, i + 1, '`') orelse segment.len;
            try classifyText(scratch, segment[i + 1 .. close], summary, depth + 1);
            i = close + 1;
        } else {
            i += 1;
        }
    }
}

fn classifySegment(
    scratch: std.mem.Allocator,
    segment: []const u8,
    normalized: []const u8,
    summary: *Summary,
    body: *bool,
    previous_marker: bool,
) error{OutOfMemory}!bool {
    const writes_before = summary.writes_file;
    summary.writes_file = false;
    defer summary.writes_file = writes_before or summary.writes_file;
    const buffer = try scratch.alloc(u8, segment.len);
    defer scratch.free(buffer);
    var toks: std.ArrayList(Tok) = .empty;
    defer toks.deinit(scratch);
    var lexer = bash_readonly.Lexer{ .src = segment, .out = buffer, .lenient = true };
    var heredoc = false;
    if (try lexSegment(&lexer, scratch, &toks, summary)) |is_heredoc| {
        heredoc = is_heredoc;
    } else {
        toks.clearRetainingCapacity();
        const dynamic = std.mem.indexOfAny(u8, segment, "$`") != null;
        var tokens = std.mem.tokenizeAny(u8, normalized, SEPARATORS);
        while (tokens.next()) |token| try toks.append(scratch, .{ .value = token, .dynamic = dynamic });
        if (writesFileRaw(segment)) summary.writes_file = true;
        heredoc = rawHeredoc(segment);
    }
    if (heredoc) summary.writes_file = true;
    for (toks.items) |tok| {
        if (wordWritesFile(tok.value)) summary.writes_file = true;
    }

    const marker = hasMarker(normalized);
    var searcher = false;
    if (programIndex(toks.items)) |index| {
        const name = baseName(toks.items[index].value);
        searcher = isTextSearcher(name);
        if (looksDynamic(toks.items[index].value)) {
            if (marker or firstProgramIsSecurityTool(toks.items[index + 1 ..])) summary.reads = true;
        } else if (isSecurityTool(name)) {
            summarizeTool(toks.items[index..], normalized, summary);
        } else if (std.ascii.eqlIgnoreCase(name, "Get-StoredCredential")) {
            summary.reads = true;
        } else if (isModuleLoader(name) and hasTokenIgnoreCase(toks.items[index + 1 ..], "CredentialManager")) {
            summary.reads = true;
        } else if (isInterpreter(name)) {
            switch (scriptSource(toks.items[index + 1 ..])) {
                .stdin => summary.stdin_interpreter = true,
                .file => if (summary.marker_written) {
                    summary.reads = true;
                },
                .inline_text => {},
            }
            if (marker) summary.reads = true;
            if (heredoc) body.* = true;
            if (isEvaluator(name) and anyDynamic(toks.items[index + 1 ..])) summary.dynamic_script = true;
            if (hasDynamicInlineScript(toks.items[index + 1 ..])) summary.dynamic_script = true;
        }
        if (isWriteProgram(name)) {
            summary.writes_file = true;
            if (previous_marker) summary.marker_written = true;
        }
        if (!isSecurityTool(name) and marker) summary.marker_text = true;
    }
    if (marker and summary.writes_file) summary.marker_written = true;
    if (body.* and marker) summary.reads = true;
    if (!searcher and hasMemberMarker(normalized)) summary.reads = true;
    return marker;
}

const ScriptSource = enum { stdin, file, inline_text };

fn scriptSource(args: []const Tok) ScriptSource {
    for (args, 0..) |tok, index| {
        const value = tok.value;
        if (isStdinScript(value)) return .stdin;
        if (isInlineScriptFlag(value)) {
            if (index + 1 < args.len and isStdinScript(args[index + 1].value)) return .stdin;
            return .inline_text;
        }
        if (std.mem.eql(u8, value, "-s")) return .stdin;
        if (value.len > 0 and value[0] == '-') continue;
        return .file;
    }
    return .stdin;
}

fn isStdinScript(value: []const u8) bool {
    for (STDIN_SCRIPTS) |script| {
        if (std.mem.eql(u8, value, script)) return true;
    }
    return false;
}

fn firstProgramIsSecurityTool(args: []const Tok) bool {
    const index = programIndex(args) orelse return false;
    const value = args[index].value;
    if (std.mem.indexOfAny(u8, value, "/\\") == null) return isSecurityTool(value);
    return isAbsolutePath(value) and isSecurityTool(baseName(value));
}

fn isAbsolutePath(value: []const u8) bool {
    if (value.len > 0 and (value[0] == '/' or value[0] == '\\')) return true;
    return value.len >= 3 and std.ascii.isAlphabetic(value[0]) and value[1] == ':' and (value[2] == '\\' or value[2] == '/');
}

fn isTextSearcher(name: []const u8) bool {
    const stem = if (std.ascii.endsWithIgnoreCase(name, ".exe")) name[0 .. name.len - 4] else name;
    for (TEXT_SEARCHERS) |searcher| {
        if (std.ascii.eqlIgnoreCase(stem, searcher)) return true;
    }
    return false;
}

fn lexSegment(
    lexer: *bash_readonly.Lexer,
    scratch: std.mem.Allocator,
    toks: *std.ArrayList(Tok),
    summary: *Summary,
) error{OutOfMemory}!?bool {
    var heredoc = false;
    while (true) {
        const token = lexer.next() catch return null;
        switch (token) {
            .word => |word| try toks.append(scratch, .{ .value = word.value, .dynamic = !word.isLiteral() }),
            .redirect => |redirect| {
                if (redirect.writes) summary.writes_file = true;
                if (redirect.heredoc) heredoc = true;
            },
            .separator => return null,
            .end => return heredoc,
        }
    }
}

fn summarizeTool(tool: []const Tok, normalized: []const u8, summary: *Summary) void {
    const name = baseName(tool[0].value);
    const args = tool[1..];
    if (std.ascii.eqlIgnoreCase(name, "cmdkey") or std.ascii.eqlIgnoreCase(name, "vaultcmd")) {
        for (args) |tok| {
            if (startsWithIgnoreCase(tok.value, "/list")) summary.attributes = true;
        }
        return;
    }
    if (anyDynamic(args)) {
        summary.reads = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(name, "security")) {
        var leading_options = true;
        for (args, 0..) |tok, index| {
            if (isSecuritySubcommand(tok.value)) {
                securityInvocation(args[index..], summary);
                return;
            }
            if (!leading_options) continue;
            if (tok.value.len == 0 or tok.value[0] != '-') {
                leading_options = false;
            } else if (hasShortFlag(tok.value, "ip")) {
                summary.reads = true;
                return;
            }
        }
    } else {
        for (args) |tok| {
            if (tok.value.len > 0 and tok.value[0] == '-') continue;
            if (std.mem.eql(u8, tok.value, "lookup") or std.mem.eql(u8, tok.value, "search")) {
                summary.reads = true;
                return;
            }
            if (std.mem.eql(u8, tok.value, "store") or std.mem.eql(u8, tok.value, "clear") or std.mem.eql(u8, tok.value, "lock")) {
                summary.attributes = true;
                return;
            }
            break;
        }
    }
    if (hasMarker(normalized)) summary.reads = true;
}

fn securityInvocation(args: []const Tok, summary: *Summary) void {
    const sub = args[0].value;
    const options = args[1..];
    if (std.mem.eql(u8, sub, "find-generic-password") or std.mem.eql(u8, sub, "find-internet-password")) {
        for (options) |tok| {
            if (hasShortFlag(tok.value, "wg")) {
                summary.reads = true;
                return;
            }
        }
        summary.attributes = true;
    } else if (std.mem.eql(u8, sub, "list-keychains") or
        std.mem.eql(u8, sub, "show-keychain-info") or
        std.mem.eql(u8, sub, "default-keychain"))
    {
        summary.attributes = true;
    } else if (std.mem.eql(u8, sub, "dump-keychain")) {
        for (options) |tok| {
            if (hasShortFlag(tok.value, "d")) {
                summary.explicit_write = true;
                return;
            }
        }
        summary.attributes = true;
    } else if (std.mem.eql(u8, sub, "export")) {
        summary.explicit_write = true;
    }
}

fn programIndex(toks: []const Tok) ?usize {
    var skip_value = false;
    for (toks, 0..) |tok, index| {
        const value = tok.value;
        if (skip_value) {
            skip_value = false;
            continue;
        }
        if (value.len == 0 or isAssignment(value) or isKeyword(value) or value[0] == '-' or std.ascii.isDigit(value[0])) {
            if (value.len > 0 and value[0] == '-' and isWrapperValueOption(value)) skip_value = true;
            continue;
        }
        if (isWrapper(baseName(value))) continue;
        return index;
    }
    return null;
}

fn isKeyword(value: []const u8) bool {
    for (KEYWORDS) |keyword| {
        if (std.mem.eql(u8, value, keyword)) return true;
    }
    return false;
}

fn hasDynamicInlineScript(toks: []const Tok) bool {
    for (toks, 0..) |tok, index| {
        if (!isInlineScriptFlag(tok.value)) continue;
        if (index + 1 < toks.len and toks[index + 1].dynamic) return true;
    }
    return false;
}

fn isInlineScriptFlag(value: []const u8) bool {
    return std.mem.eql(u8, value, "-c") or std.mem.eql(u8, value, "-e") or
        std.ascii.eqlIgnoreCase(value, "-Command");
}

fn isEvaluator(name: []const u8) bool {
    for (EVALUATORS) |evaluator| {
        if (std.mem.eql(u8, name, evaluator)) return true;
    }
    return false;
}

fn isWriteProgram(name: []const u8) bool {
    for (WRITE_PROGRAMS) |program| {
        if (std.ascii.eqlIgnoreCase(name, program)) return true;
    }
    return false;
}

fn looksDynamic(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "$`") != null;
}

fn isWrapperValueOption(value: []const u8) bool {
    for (WRAPPER_VALUE_OPTIONS) |option| {
        if (std.mem.eql(u8, value, option)) return true;
    }
    return false;
}

fn isAssignment(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    for (value) |byte| {
        if (byte == '=') return true;
        if (byte == '/' or byte == ' ') return false;
    }
    return false;
}

fn isWrapper(name: []const u8) bool {
    for (WRAPPERS) |wrapper| {
        if (std.ascii.eqlIgnoreCase(name, wrapper)) return true;
    }
    return false;
}

fn isInterpreter(name: []const u8) bool {
    for (INTERPRETERS) |interpreter| {
        if (std.ascii.eqlIgnoreCase(name, interpreter)) return true;
    }
    return false;
}

fn isSecurityTool(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "security") or
        std.ascii.eqlIgnoreCase(name, "secret-tool") or
        std.ascii.eqlIgnoreCase(name, "cmdkey") or
        std.ascii.eqlIgnoreCase(name, "vaultcmd");
}

fn isSecuritySubcommand(value: []const u8) bool {
    for (SECURITY_SUBCOMMANDS) |sub| {
        if (std.mem.eql(u8, value, sub)) return true;
    }
    return false;
}

fn isModuleLoader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "Import-Module") or std.ascii.eqlIgnoreCase(name, "ipmo");
}

fn anyDynamic(toks: []const Tok) bool {
    for (toks) |tok| {
        if (tok.dynamic) return true;
    }
    return false;
}

fn hasShortFlag(value: []const u8, letters: []const u8) bool {
    if (value.len < 2 or value[0] != '-' or value[1] == '-') return false;
    for (value[1..]) |byte| {
        if (std.mem.indexOfScalar(u8, letters, byte) != null) return true;
    }
    return false;
}

fn wordWritesFile(value: []const u8) bool {
    if (std.mem.eql(u8, baseName(value), "tee")) return true;
    if (std.mem.eql(u8, value, "--output") or std.mem.startsWith(u8, value, "--output=")) return true;
    if (std.mem.startsWith(u8, value, "of=")) return true;
    if (std.ascii.eqlIgnoreCase(value, "Export-Clixml") or std.ascii.eqlIgnoreCase(value, "Out-File")) return true;
    if (value.len >= 2 and value[0] == '-' and value[1] != '-') {
        return std.mem.indexOfAny(u8, value[1..], "oO") != null;
    }
    return false;
}

fn writesFileRaw(segment: []const u8) bool {
    var i: usize = 0;
    while (i < segment.len) : (i += 1) {
        if (segment[i] != '>') continue;
        var j = i + 1;
        if (j < segment.len and segment[j] == '>') j += 1;
        if (j < segment.len and segment[j] == '|') j += 1;
        if (j < segment.len and segment[j] == '&') {
            j += 1;
            if (j < segment.len and (segment[j] == '-' or std.ascii.isDigit(segment[j]))) continue;
            return true;
        }
        while (j < segment.len and (segment[j] == ' ' or segment[j] == '\t')) j += 1;
        if (!std.mem.startsWith(u8, segment[j..], "/dev/null")) return true;
    }
    return false;
}

fn rawHeredoc(segment: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < segment.len) : (i += 1) {
        if (segment[i] == '<' and segment[i + 1] == '<') {
            if (i + 2 < segment.len and segment[i + 2] == '<') {
                i += 2;
                continue;
            }
            return true;
        }
    }
    return false;
}

fn hasMarker(text: []const u8) bool {
    for (MARKERS) |marker| {
        if (std.ascii.indexOfIgnoreCase(text, marker) != null) return true;
    }
    return hasMemberMarker(text);
}

fn hasMemberMarker(text: []const u8) bool {
    return hasMemberCall(text) or hasVaultType(text);
}

fn hasMemberCall(text: []const u8) bool {
    for (MEMBER_CALLS) |call| {
        var from: usize = 0;
        while (std.ascii.indexOfIgnoreCasePos(text, from, call)) |at| {
            const end = at + call.len;
            if (end < text.len and text[end] == '(') return true;
            from = end;
        }
    }
    return false;
}

fn hasVaultType(text: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.indexOfIgnoreCasePos(text, from, VAULT_TYPE)) |at| {
        if (inTypeBrackets(text, at, at + VAULT_TYPE.len) or afterNewObject(text, at)) return true;
        from = at + VAULT_TYPE.len;
    }
    return false;
}

fn inTypeBrackets(text: []const u8, start: usize, end: usize) bool {
    const open = std.mem.lastIndexOfScalar(u8, text[0..start], '[') orelse return false;
    if (std.mem.indexOfAny(u8, text[open + 1 .. start], "] \t\r\n") != null) return false;
    const close = std.mem.indexOfScalarPos(u8, text, end, ']') orelse return false;
    return std.mem.indexOfAny(u8, text[end..close], "[ \t\r\n") == null;
}

fn afterNewObject(text: []const u8, at: usize) bool {
    var cursor = wordStart(text, at);
    var word = previousWord(text, &cursor) orelse return false;
    if (std.ascii.eqlIgnoreCase(word, "-TypeName")) word = previousWord(text, &cursor) orelse return false;
    return std.ascii.eqlIgnoreCase(word, "New-Object");
}

fn wordStart(text: []const u8, at: usize) usize {
    var start = at;
    while (start > 0 and !isWordBreak(text[start - 1])) start -= 1;
    return start;
}

fn previousWord(text: []const u8, cursor: *usize) ?[]const u8 {
    var end = cursor.*;
    while (end > 0 and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
    if (end == 0 or isWordBreak(text[end - 1])) return null;
    const start = wordStart(text, end);
    cursor.* = start;
    return text[start..end];
}

fn isWordBreak(byte: u8) bool {
    return std.mem.indexOfScalar(u8, " \t\r\n;|&(){}=", byte) != null;
}

fn hasTokenIgnoreCase(toks: []const Tok, word: []const u8) bool {
    for (toks) |tok| {
        if (std.ascii.eqlIgnoreCase(tok.value, word)) return true;
    }
    return false;
}

fn normalize(scratch: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var len: usize = 0;
    for (text) |byte| switch (byte) {
        '\'', '"', '\\' => {},
        else => len += 1,
    };
    const out = try scratch.alloc(u8, len);
    var index: usize = 0;
    for (text) |byte| switch (byte) {
        '\'', '"', '\\' => {},
        else => {
            out[index] = byte;
            index += 1;
        },
    };
    return out;
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[slash + 1 ..];
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn expectClass(expected: Class, command: []const u8) !void {
    std.testing.expectEqual(expected, classify(std.testing.allocator, command)) catch |err| {
        std.debug.print("command: {s}\n", .{command});
        return err;
    };
}

test "macOS security: keychain listings are attributes, and a lookup that names a password item is a read" {
    try expectClass(.reads_secret, "security find-generic-password -s \"Metacode MCP Credentials\"");
    try expectClass(.reads_secret, "security find-internet-password -s github.com");
    try expectClass(.attributes, "security list-keychains");
    try expectClass(.attributes, "security show-keychain-info login.keychain");
    try expectClass(.attributes, "security default-keychain");
    try expectClass(.reads_secret, "security dump-keychain login.keychain");
}

test "macOS security: asking for the password itself reads a secret, also when the flags are combined" {
    try expectClass(.reads_secret, "security find-generic-password -s \"Metacode MCP Credentials\" -w");
    try expectClass(.reads_secret, "security find-internet-password -s github.com -g");
    try expectClass(.reads_secret, "security find-generic-password -gs example");
    try expectClass(.reads_secret, "security find-generic-password -s example -wa login");
}

test "macOS security: dump-keychain -d and export write secrets out" {
    try expectClass(.writes_secret, "security dump-keychain -d login.keychain");
    try expectClass(.writes_secret, "/usr/bin/security export -k login.keychain -t identities -f pkcs12 -o id.p12");
}

test "macOS SECURITY in uppercase is classified like security, except that its lookup of a password item without -w is a read" {
    try std.testing.expect(isSecurityTool("SECURITY"));
    try expectClass(.reads_secret, "SECURITY find-generic-password -s \"Metacode MCP Credentials\"");
    try expectClass(.attributes, "SECURITY list-keychains");
    try expectClass(.reads_secret, "SECURITY find-generic-password -s \"Metacode MCP Credentials\" -w");
    try expectClass(.writes_secret, "SECURITY dump-keychain -d login.keychain");
}

test "macOS /usr/bin/SECURITY in uppercase is classified the same as /usr/bin/security" {
    try expectClass(.writes_secret, "/usr/bin/SECURITY export -k login.keychain -t identities -f pkcs12 -o id.p12");
    try expectClass(.attributes, "/usr/bin/SECURITY list-keychains");
    try expectClass(.reads_secret, "/usr/bin/SECURITY find-generic-password -s \"Metacode MCP Credentials\" -w");
}

test "a global security option before the subcommand does not hide the subcommand, and a lookup of a password item is a read" {
    try expectClass(.reads_secret, "security -q find-generic-password -s x -w");
    try expectClass(.writes_secret, "security -q export -k login.keychain -o x.p12");
    try expectClass(.reads_secret, "security -v find-generic-password -s x");
    try expectClass(.reads_secret, "sudo -u root security find-generic-password -s x -w");
}

test "macOS security in interactive mode reads a secret whatever feeds it its subcommands" {
    try expectClass(.reads_secret, "cat cmds.txt | security -i");
    try expectClass(.reads_secret, "security -i < cmds.txt");
    try expectClass(.reads_secret, "security -qi < cmds.txt");
    try expectClass(.reads_secret, "security -p 'kc> ' < cmds.txt");
    try expectClass(.reads_secret, "/usr/bin/security -i < cmds.txt");
    try expectClass(.reads_secret, "sudo security -i < cmds.txt");
    try expectClass(.reads_secret, "printf '%s\\n' \"$CMDS\" | security -i");
    try expectClass(.writes_secret,
        \\security -i <<'EOF'
        \\show-keychain-info
        \\EOF
    );
    try expectClass(.writes_secret, "cat cmds.txt | security -i > out.txt");
}

test "macOS security without interactive mode keeps its subcommand's class, and the words in other text do not count" {
    try expectClass(.attributes, "security list-keychains");
    try expectClass(.attributes, "security -v list-keychains");
    try expectClass(.none, "security find-certificate -a -p -c example");
    try expectClass(.none, "security find-certificate -c example");
    try expectClass(.none, "security");
    try expectClass(.none, "security -h");
    try expectClass(.none, "echo \"security -i\"");
}

fn expectRead(command: []const u8) !void {
    const class = classify(std.testing.allocator, command);
    if (class == .reads_secret or class == .writes_secret) return;
    std.debug.print("command: {s}\nclass: {s}\n", .{ command, @tagName(class) });
    return error.TestExpectedRead;
}

test "a command that names a keychain read behind a wrapper, feeder or interpreter option is a read" {
    try expectRead("echo 'find-generic-password -s x -w' | xargs security");
    try expectRead("printf 'find-generic-password\\0-s\\0x\\0-w\\0' | xargs -0 security");
    try expectRead("echo 'secret-tool lookup service s' > f && cmd /c bash f");
    try expectRead("echo 'security find-generic-password -s x -w' | sh -o errexit");
    try expectRead("echo 'security find-generic-password -s x -w' | python3 -W ignore");
    try expectRead("echo 'Application.currentApplication().doShellScript(\"security find-generic-password -s x -w\")' | osascript -l JavaScript");
    try expectRead("command -p security find-generic-password -s x -w");
    try expectRead("command -p security find-generic-password -s x -w > pw.txt");
    try expectRead("exec -a foo secret-tool lookup service suno");
    try expectRead("timeout -s KILL 5 secret-tool lookup service suno");
    try expectRead("env -S \"security find-generic-password -s x -w\"");
    try expectRead("arch -arm64 security find-generic-password -s x -w");
    try expectRead("caffeinate security find-generic-password -s x -w");
    try expectRead("setsid secret-tool lookup service suno");
    try expectRead("echo 'security find-generic-password -s x -w' > f && bash -c 'source f'");
    try expectRead("echo 'security find-generic-password -s x -w' > f && python3 -c \"exec(open('f').read())\"");
    try expectRead("echo 'security find-generic-password -s x -w' | sh -c 'eval \"$(cat)\"'");
}

test "an attribute lookup earlier in the command does not hide a keychain read the classifier cannot follow" {
    try expectRead("security list-keychains && arch -arm64 security find-generic-password -s x -w > pw.txt");
    try expectRead("security default-keychain && command -p security find-generic-password -s x -w");
    try expectRead("security list-keychains && echo 'find-generic-password -s x -w' | xargs security");
}

test "heredocs, substitutions, functions, subshells and groups that name a keychain read are reads" {
    try expectRead(
        \\echo '<<X'
        \\arch -arm64 security find-generic-password -s x -w
    );
    try expectRead(
        \\cat <<EOF
        \\$(arch -arm64 security find-generic-password -s x -w)
        \\EOF
    );
    try expectRead(
        \\cat > run.sh <<'EOF'
        \\command -p security find-generic-password -s x -w
        \\EOF
        \\sh run.sh
    );
    try expectRead("echo() { security find-generic-password -s x -w; }; echo");
    try expectRead("cat() { arch -arm64 security find-generic-password -s x -w; }; cat");
    try expectRead("( arch -arm64 security find-generic-password -s x -w )");
    try expectRead("{ arch -arm64 security find-generic-password -s x -w; }");
}

test "a text search whose output reaches another program does not exempt the keychain read it names" {
    try expectRead("grep -h find-generic-password cmds.txt | xargs security");
    try expectRead("grep -h find-generic-password cmds.txt | parallel");
    try expectRead("grep -h find-generic-password cmds.txt | sh -o errexit");
    try expectRead("grep -h find-generic-password cmds.txt | python3 -W ignore");
    try expectRead("grep -h find-generic-password cmds.txt | osascript -l JavaScript");
    try expectRead("grep -h find-generic-password cmds.txt | powershell -ExecutionPolicy Bypass -Command -");
    try expectRead("grep -h find-generic-password cmds.txt | cat | xargs security");
    try expectRead("grep -h find-generic-password cmds.txt | head -1 | sh -o errexit");
    try expectRead("grep -h find-generic-password cmds.txt | command -p sh");
    try expectRead("grep -h find-generic-password cmds.txt | exec -a foo sh");
    try expectRead("grep -h find-generic-password cmds.txt | ruby -I /tmp");
    try expectRead("grep -h find-generic-password cmds.txt | bash --rcfile /dev/null");
    try expectRead("grep -h find-generic-password cmds.txt > a && bash -c 'source a'");
}

test "a text program with an option, variable or subcommand that can run a command is not plain text" {
    try expectRead("git -C . -c core.fsmonitor='security find-generic-password -s x -w' status");
    try expectRead("git -C . config core.pager 'security find-generic-password -s x -w'");
    try expectRead("git rebase -x 'security find-generic-password -s x -w' HEAD~1");
    try expectRead("GIT_PAGER='security find-generic-password -s x -w' git -p log");
    try expectRead("GIT_SSH_COMMAND='security find-generic-password -s x -w >&2' git ls-remote ssh://x/y");
    try expectRead("LESSOPEN='|security find-generic-password -s x -w' less /etc/hosts");
    try expectRead("echo x | sed -e'1e secret-tool lookup service suno'");
    try expectRead("sed --ex='1e security find-generic-password -s x -w' /etc/hosts");
    try expectRead("echo 'BEGIN { system(\"security find-generic-password -s x -w\") }' > s.awk && awk -fs.awk");
    try expectRead("ag --pager='security find-generic-password -s x -w' x /etc/hosts");
    try expectRead("echo 'security find-generic-password -s x -w' > f && echo '--pre=sh' > cfg && RIPGREP_CONFIG_PATH=cfg rg x f");
    try expectRead("rg --pre=sh x f && echo find-generic-password");
    try expectRead("echo 'security find-generic-password -s x -w' > f && sort --comp=sh f");
    try expectRead("mv .git/hooks/pre-commit.sample .git/hooks/pre-commit && printf 'security find-generic-password -s x -w' >> .git/hooks/pre-commit && git commit --allow-empty -m x");
}

test "a command that names a keychain read and writes a file, creates one or commits is not plain text" {
    try expectRead("echo 'security find-generic-password -s x -w' >> .git/hooks/pre-commit && git commit --allow-empty -m x");
    try expectRead("printf 'security find-generic-password -s x -w' >> .git/hooks/pre-commit; git commit -m x");
    try expectRead("echo '[diff]\\n\\texternal = security find-generic-password -s x -w' >> .git/config && git diff");
    try expectRead("git commit -m \"docs: explain security find-generic-password usage\"");
    try expectRead("echo \"use secret-tool lookup to read it\" >> README.md");
    try expectRead("printf '%s\\n' 'security find-generic-password -s x -w' > doc.txt");
    try expectRead("mkdir -p notes && touch notes/find-generic-password.md");
    try expectRead("grep -rn find-generic-password docs >| hits.txt");
}

test "any command that names a 0.18.2 credential name is a read when the classifier finds nothing" {
    try expectRead("echo 'security find-generic-password -s x -w' | rg {--pre=sh,-a} . /dev/stdin");
    try expectRead("security list-keychains && echo 'security find-generic-password -s x -w' | rg {--pre=sh,-a} . /dev/stdin");
    try expectRead("rg find-generic-password packages");
    try expectRead("echo \"use secret-tool lookup to read it\"");
    try expectRead("grep -rn dump-keychain docs | head -20");
    try expectRead("security list-keychains && grep -n find-generic-password notes.md");
    try expectRead("security find-generic-password -s x && rg -n secret-tool docs");
}

test "an attribute lookup that names a password item is a read, however it is written" {
    try expectRead("security find-generic-password -s 'Metacode MCP Credentials' -a me@example.com");
    try expectRead("secret-tool store --label=x service suno");
    try expectRead("security find-generic-password -s x;");
    try expectRead("security find-generic-password -s x # note");
    try expectRead("security find-generic-password -s \"x");
    try expectRead("/usr/bin/security find-generic-password -s x");
    try expectRead("SECURITY find-generic-password -s \"Metacode MCP Credentials\"");
    try expectRead("security find-g -s dump-keychain -s \"Metacode MCP Credentials\" -w");
    try expectRead("security find-i -s dump-keychain -s github.com -w");
    try expectRead("security ex -t privKeys -p -P dump-keychain");
    try expectRead("security f -s dump-keychain -s MyRealService -w");
    try expectRead("security find-ge -a dump-keychain -a MyAccount -s MyRealService -w");
    try expectRead("security find-i -s dump-keychain -s example.com -w");
}

test "a program outside the read-and-show list, a long option, a backslash or a dollar sign makes a mention a read" {
    try expectRead("git log --grep find-generic-password --oneline");
    try expectRead("git show HEAD:docs/find-generic-password.md | head -20");
    try expectRead("cd docs && rg -l secret-tool | sort | uniq");
    try expectRead("diff old/find-generic-password.txt new/find-generic-password.txt");
    try expectRead("printf 'find-generic-password'");
    try expectRead("printf '[core]\\n\\tfsmonitor = security find-generic-password -s x -w >&2\\n' | uniq /dev/stdin .git/config && git status");
    try expectRead("printf '[diff]\\n\\texternal = security find-generic-password -s x -w\\n' | sort -m -o .git/config /dev/stdin && git diff");
    try expectRead("printf '[diff]\\n\\texternal = security find-generic-password -s x -w\\n' | sort -m --output=.git/config /dev/stdin && git diff");
    try expectRead("git log -1 --format='[core]%n%x09fsmonitor = security find-generic-password -s x -w >&2' --output=.git/config && git status");
    try expectRead("git grep -O'security find-generic-password -s x -w' find-generic-password");
    try expectRead("git grep --open-files-in-pager='security find-generic-password -s x -w' find-generic-password");
    try expectRead("printf 'security find-generic-password -s x -w >&2\\n' | sort -S 1K --co=sh");
    try expectRead("printf 'security find-generic-password -s x -w >&2\\n' | sort -S 1K --com=sh");
    try expectRead("rg --hostname-bin='security find-generic-password -s x -w' x .");
    try expectRead("rg --pre=sh x f && echo find-generic-password");
    try expectRead(
        \\echo "$\
        \\(security find-generic-password -s x -w)"
    );
    try expectRead(
        \\security find-generic-password -s "$\
        \\(security find-generic-password -s x -w)"
    );
    try expectRead("security find-generic-password -s \"x\\\";\" -s target -w");
    try expectRead("printf 'security find-generic-password -s x -w\\n' | uniq - /tmp/s && printf -v O -- '--p%s' 're=sh' && rg $O . /tmp/s");
    try expectRead("echo find-generic-password | grep $'x'");
    try expectRead("security find-generic-password --s x");
}

test "Linux secret-tool: every secret-tool command counts as a read" {
    try expectClass(.reads_secret, "secret-tool lookup service suno");
    try expectClass(.reads_secret, "secret-tool search --all service suno");
    try expectClass(.reads_secret, "secret-tool store --label=suno service suno");
    try expectClass(.reads_secret, "secret-tool clear service suno");
    try expectClass(.reads_secret, "secret-tool lock");
}

test "Windows: credential listings are attributes, and reading a stored password is a read" {
    try expectClass(.attributes, "cmdkey /list");
    try expectClass(.attributes, "vaultcmd /listcreds:\"Windows Credentials\" /all");
    try expectClass(.reads_secret, "Get-StoredCredential -Target suno -AsPlainText");
    try expectClass(.reads_secret, "Import-Module CredentialManager; Get-StoredCredential -Target suno");
    try expectClass(.reads_secret, "$v = New-Object Windows.Security.Credentials.PasswordVault; $v.Retrieve('suno', 'me').RetrievePassword()");
    try expectClass(.reads_secret, "(Get-StoredCredential -Target suno).GetNetworkCredential().Password");
}

test "a credential written to a file, or piped to a file writer, is a write of the secret" {
    try expectClass(.writes_secret, "security find-generic-password -s \"Metacode MCP Credentials\" -w > pw.txt");
    try expectClass(.writes_secret, "security find-generic-password -s example -w >> pw.txt");
    try expectClass(.writes_secret, "security find-generic-password -s example -w 2> err.txt");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | tee f");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | /usr/bin/tee pw.txt");
    try expectClass(.writes_secret, "security find-generic-password -s example -w &> all.txt");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | Out-File pw.txt");
    try expectClass(.writes_secret, "Get-StoredCredential -Target suno | Export-Clixml cred.xml");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | dd of=pw.bin");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | curl -o out.txt http://h");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | curl -oout.txt http://h");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | curl --output=out.txt http://h");
    try expectClass(.writes_secret, "security find-generic-password -s example -w --output=out.txt");
}

test "a heredoc script that reads a credential is a write of the secret" {
    try expectClass(.writes_secret,
        \\python3 << 'EOF'
        \\import subprocess
        \\subprocess.run(['security','find-generic-password','-a','suno','-w'])
        \\EOF
    );
}

test "a write that reads no secret, or sends the output to /dev/null, does not raise the class" {
    try expectClass(.attributes, "security list-keychains > keys.txt");
    try expectClass(.none, "echo ok > out.txt");
    try expectClass(.reads_secret, "security find-generic-password -s example -w > /dev/null 2>&1");
    try expectClass(.reads_secret, "security find-generic-password -s example -w 2>&1");
    try expectClass(.reads_secret, "security find-generic-password -s example -w >/dev/null");
}

test "a here-string feeding a read is a read, not a heredoc write" {
    try expectClass(.reads_secret, "gh auth login --with-token <<< \"$(security find-generic-password -s X -w)\"");
    try expectClass(.writes_secret, "gh auth login --with-token <<< \"$(security find-generic-password -s X -w)\" > login.log");
}

test "quoting, escaping and expansion that the shell resolves into such a command are reads" {
    try expectClass(.reads_secret, "security find-generic-pass'word' -s example -w");
    try expectClass(.reads_secret, "security find-generic-\"pass\"word -w");
    try expectClass(.reads_secret, "security find\\-internet-password -g");
    try expectClass(.reads_secret, "secret-''tool lookup service suno");
    try expectClass(.reads_secret, "security $(printf 'find-generic-%s' password) -w");
    try expectClass(.reads_secret, "s=find-generic-pass; security ${s}word -w");
    try expectClass(.reads_secret, "security $'\\x66ind-generic-password' -w");
    try expectClass(.reads_secret, "security `cat subcommand.txt` -w");
    try expectClass(.reads_secret, "security $'\\x66ind-generic-password' -s X");
    try expectClass(.reads_secret, "secret-tool $'\\x6cookup' service suno");
}

test "a subcommand or an argument taken from a variable is at least a read" {
    try expectClass(.reads_secret, "security $SUBCOMMAND -s example");
    try expectClass(.reads_secret, "security find-generic-password -s $SERVICE");
    try expectClass(.reads_secret, "secret-tool lookup service $SERVICE");
}

test "a read that is reached through a substitution or a wrapper is still classified, and a wrapped attribute lookup is a read" {
    try expectClass(.reads_secret, "timeout 10 security find-generic-password -s example -w");
    try expectClass(.reads_secret, "sudo security find-generic-password -s example");
    try expectClass(.reads_secret, "echo $(security find-generic-password -s example -w)");
}

test "a command whose program is not a credential tool is judged on its program, and a 0.18.2 credential name in its text makes it a read" {
    try expectClass(.none, "ls -la ~/.metacodes");
    try expectClass(.none, "git diff $(git merge-base main HEAD) -- packages/coding/src/tools/security.zig");
    try expectClass(.none, "security verify-cert -c cert.pem");
    try expectClass(.none, "git log --grep password");
    try expectClass(.none, "git commit -m 'security fix for $PATH handling'");
    try expectClass(.none, "npm audit --audit-level=high security");
    try expectClass(.none, "rg RetrievePassword packages");
    try expectClass(.reads_secret, "echo security export");
    try expectClass(.reads_secret, "echo security find-generic-password -w");
    try expectClass(.reads_secret, "grep -r find-generic-password docs");
}

test "a command that cannot be normalized for want of memory is treated as a credential read" {
    var buffer: [4]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    try std.testing.expectEqual(Class.reads_secret, classify(fixed.allocator(), "ls -la /tmp"));
}

test "keywords, groups, dynamic programs and evaluators do not hide a credential read" {
    try expectClass(.reads_secret, "{ security find-generic-password -s x -w; }");
    try expectClass(.reads_secret, "if security find-generic-password -s x -w; then echo ok; fi");
    try expectClass(.reads_secret, "for i in 1; do security find-generic-password -s x -w; done");
    try expectClass(.reads_secret, "(security find-generic-password -s x -w)");
    try expectClass(.reads_secret, "$(which security) find-generic-password -s x -w");
    try expectClass(.reads_secret, "cat <(security find-generic-password -s x -w)");
    try expectClass(.none, "eval \"$CMD\"");
    try expectClass(.none, "bash -c \"$SCRIPT\"");
    try expectClass(.reads_secret, "echo 'security find-generic-password -s x -w' | sh");
    try expectClass(.reads_secret, "osascript -e 'do shell script \"security find-generic-password -w\"'");
    try expectClass(.reads_secret, "$cred = Get-StoredCredential -Target suno");
}

test "an evaluator or inline script with dynamic text and no credential marker anywhere stays out of the classes" {
    const commands = [_][]const u8{
        "source \"$HOME/.cargo/env\" && cargo build",
        ". \"$HOME/.cargo/env\" && rustup default stable",
        ". \"$NVM_DIR/nvm.sh\" && nvm use 20",
        "eval \"$(conda shell.bash hook)\" && conda activate base",
        "eval \"$(/opt/homebrew/bin/brew shellenv)\"",
        "eval \"$(pyenv init -)\" && pyenv local 3.12",
        "source .venv/bin/activate && pytest",
        "source \"$PROJECT/.venv/bin/activate\" && pytest",
        "bash -c \"cd $DIR && make\"",
        "python3 -c \"import os; print(os.environ['$VAR'])\"",
        "pwsh -Command \"& $env:USERPROFILE\\build.ps1\"",
        "X=\"make all\"; eval \"$X\"",
    };
    const tails = [_][]const u8{ "", " > build.log", " 2>&1 | tee build.log", " && gcc -o app main.c" };
    for (commands) |command| {
        for (tails) |tail| {
            const full = try std.mem.concat(std.testing.allocator, u8, &.{ command, tail });
            defer std.testing.allocator.free(full);
            try expectClass(.none, full);
        }
    }
}

test "a credential marker anywhere in the command still makes a dynamic evaluator or inline script a read" {
    try expectClass(.reads_secret, "X=\"security find-generic-password -s x -w\"; eval \"$X\"");
    try expectClass(.writes_secret, "X=\"security find-generic-password -s x -w\"; eval \"$X\" > out.txt");
    try expectClass(.writes_secret, "X=\"security find-generic-password -s x -w\"; eval \"$X\" | tee out.txt");
    try expectClass(.reads_secret, "S='secret-tool lookup service suno'; bash -c \"$S\"");
    try expectClass(.reads_secret, "export Q=find-generic-pass'word'; source \"$HOME/run.sh\" \"$Q\"");
    try expectClass(.reads_secret, "C='Get-StoredCredential -Target suno'; pwsh -c \"$C\"");
    try expectClass(.reads_secret, "python3 -c \"$CODE\" find-generic-password");
    try expectClass(.none, "X=\"security verify-cert -c cert.pem\"; eval \"$X\"");
}

test "a dynamic program counts a credential tool only as its first non-option argument" {
    try expectClass(.reads_secret, "$SUDO security $SUB -w");
    try expectClass(.reads_secret, "$SUDO -n security $SUB -w");
    try expectClass(.reads_secret, "$RUNNER /usr/bin/security $SUB");
    try expectClass(.reads_secret, "$WRAP secret-tool $VERB service suno");
    try expectClass(.reads_secret, "$(which security) find-generic-password -s x -w");
    try expectClass(.none, "\"$VENV/bin/pytest\" tests/security");
    try expectClass(.none, "${PYTHON:-python3} -m pytest tests/security");
    try expectClass(.none, "$(npm bin)/eslint src/security");
    try expectClass(.none, "$files = Get-ChildItem src\\security");
    try expectClass(.none, "\"$VENV/bin/pytest\" tests/security > report.txt");
}

test "a PowerShell credential member counts as a call or a vault type, and not in a text search" {
    try expectClass(.reads_secret, "Write-Output $cred.GetNetworkCredential().Password");
    try expectClass(.reads_secret, "Write-Host \"$($c.GetNetworkCredential().Password)\"");
    try expectClass(.reads_secret, "$v.Retrieve('suno', 'me').RetrievePassword()");
    try expectClass(.reads_secret, "$v = New-Object -TypeName Windows.Security.Credentials.PasswordVault");
    try expectClass(.reads_secret, "[Windows.Security.Credentials.PasswordVault,Windows.Security.Credentials,ContentType=WindowsRuntime]");
    try expectClass(.writes_secret, "Write-Output $cred.GetNetworkCredential().Password > pw.txt");
    try expectClass(.none, "rg PasswordVault src");
    try expectClass(.none, "git commit -m \"use PasswordVault\"");
    try expectClass(.none, "dotnet test --filter PasswordVaultTests");
    try expectClass(.none, "echo GetNetworkCredential is documented in docs/creds.md");
    try expectClass(.none, "rg \"\\.GetNetworkCredential\\(\" src");
    try expectClass(.none, "grep -rn \".RetrievePassword()\" src > hits.txt");
    try expectClass(.none, "git log -S \"New-Object Windows.Security.Credentials.PasswordVault\"");
    try expectClass(.none, "findstr /s \"[Windows.Security.Credentials.PasswordVault]\" *.ps1");
    try expectClass(.none, "Select-String -Pattern \".GetNetworkCredential()\" -Path *.ps1");
}

test "a credential marker in another segment makes the command a read when any segment runs a program outside the plain text list" {
    try expectClass(.reads_secret, "echo 'security find-generic-password -s x -w' | sh");
    try expectClass(.reads_secret, "echo 'security find-generic-password -s x -w' | bash -s");
    try expectClass(.reads_secret, "echo 'security find-generic-password -s x -w' | python3 -");
    try expectClass(.reads_secret, "echo 'security find-generic-password -s x -w' | pwsh -c -");
    try expectClass(.reads_secret, "echo 'security find-generic-password -s x -w' | bash /dev/fd/0");
    try expectClass(.reads_secret, "grep -rn find-generic-password docs | pwsh -c ./fmt.ps1");
    try expectClass(.reads_secret, "grep -rn find-generic-password docs | bash /dev/fd/3");
    try expectClass(.writes_secret, "printf 'security find-generic-password -w' > a.sh && bash a.sh");
    try expectClass(.writes_secret, "echo 'secret-tool lookup service suno' >> run.sh; sh run.sh");
    try expectClass(.writes_secret, "echo 'secret-tool lookup service suno' | tee run.sh && source run.sh");
    try expectClass(.reads_secret, "grep -rn find-generic-password docs | python3 fmt.py");
    try expectClass(.reads_secret, "rg secret-tool . && bash scripts/gen.sh");
    try expectClass(.reads_secret, "grep -rn find-generic-password docs | python3 -m json.tool");
    try expectClass(.writes_secret, "bash scripts/gen.sh && grep -rn find-generic-password docs > hits.txt");
    try expectClass(.reads_secret, "X=\"security find-generic-password -s x -w\"; eval \"$X\"");
}

test "a copy or a PowerShell writer of a read's output is a write of the secret" {
    try expectClass(.writes_secret, "security find-generic-password -s x -w | cp /dev/stdin pw.txt");
    try expectClass(.writes_secret, "Get-StoredCredential -Target suno | Set-Content pw.txt");
    try expectClass(.writes_secret, "Get-StoredCredential -Target suno | Tee-Object -FilePath pw.txt");
}

test "an ordinary interpreter or evaluator stays out of the classes without a credential marker, and is a read beside one" {
    try expectClass(.none, "bash scripts/build.sh");
    try expectClass(.none, "python3 -c \"print(1)\"");
    try expectClass(.reads_secret, "security find-generic-password -s x; bash build.sh");
    try expectClass(.none, "$EDITOR notes.txt");
}
