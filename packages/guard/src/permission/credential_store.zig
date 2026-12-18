const std = @import("std");
const bash_parser = @import("bash_parser.zig");
const bash_readonly = @import("bash_readonly.zig");

pub const Class = enum {
    none,
    attributes,
    reads_secret,
    writes_secret,
};

const MARKERS = [_][]const u8{
    "find-generic-password",
    "find-internet-password",
    "dump-keychain",
    "secret-tool",
    "Get-StoredCredential",
    "CredentialManager",
    "PasswordVault",
    "RetrievePassword",
    "GetNetworkCredential",
};

const SEPARATORS = " \t\r\n;|&()<>[]{},";

pub fn classify(scratch: std.mem.Allocator, command: []const u8) Class {
    const segments = bash_parser.splitCompound(scratch, command) catch return .reads_secret;
    defer scratch.free(segments);
    var summary = Summary{};
    for (segments) |segment| {
        const normalized = normalize(scratch, segment) catch return .reads_secret;
        defer scratch.free(normalized);
        summarizeSegment(scratch, segment, normalized, &summary) catch return .reads_secret;
    }
    return summary.class();
}

const Summary = struct {
    attributes: bool = false,
    reads: bool = false,
    explicit_write: bool = false,
    writes_file: bool = false,

    fn class(self: Summary) Class {
        if (self.explicit_write) return .writes_secret;
        if (self.reads) return if (self.writes_file) .writes_secret else .reads_secret;
        if (self.attributes) return .attributes;
        return .none;
    }
};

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

fn summarizeSegment(
    scratch: std.mem.Allocator,
    segment: []const u8,
    normalized: []const u8,
    summary: *Summary,
) error{OutOfMemory}!void {
    const buffer = try scratch.alloc(u8, segment.len);
    defer scratch.free(buffer);
    var words: std.ArrayList(bash_readonly.Word) = .empty;
    defer words.deinit(scratch);
    var lexer = bash_readonly.Lexer{ .src = segment, .out = buffer, .lenient = true };
    if (!lexSegment(&lexer, scratch, &words, summary)) {
        if (hasWord(normalized, "security") or hasWord(normalized, "secret-tool")) summary.reads = true;
        if (writesFileRaw(segment, normalized)) summary.writes_file = true;
        if (hasMarker(normalized)) summary.reads = true;
        return;
    }

    if (invocationIndex(words.items)) |index| {
        summarizeInvocation(words.items[index..], summary);
    } else if (hasMarker(normalized)) {
        summary.reads = true;
    }
    for (words.items) |word| {
        if (wordWritesFile(word.value)) summary.writes_file = true;
    }
}

fn lexSegment(
    lexer: *bash_readonly.Lexer,
    scratch: std.mem.Allocator,
    words: *std.ArrayList(bash_readonly.Word),
    summary: *Summary,
) bool {
    while (true) {
        const token = lexer.next() catch return false;
        switch (token) {
            .word => |word| {
                words.append(scratch, word) catch return false;
            },
            .redirect => |redirect| {
                if (redirect.writes or redirect.heredoc) summary.writes_file = true;
            },
            .separator => return false,
            .end => return true,
        }
    }
}

fn invocationIndex(words: []const bash_readonly.Word) ?usize {
    for (words, 0..) |word, index| {
        const base = baseName(word.value);
        if (std.ascii.eqlIgnoreCase(base, "security") or
            std.ascii.eqlIgnoreCase(base, "secret-tool") or
            std.ascii.eqlIgnoreCase(base, "cmdkey") or
            std.ascii.eqlIgnoreCase(base, "vaultcmd")) return index;
    }
    return null;
}

fn summarizeInvocation(invocation: []const bash_readonly.Word, summary: *Summary) void {
    const tool = baseName(invocation[0].value);
    const args = invocation[1..];
    if (std.ascii.eqlIgnoreCase(tool, "security")) {
        if (anyDynamic(args)) summary.reads = true;
        securityInvocation(args, summary);
    } else if (std.ascii.eqlIgnoreCase(tool, "secret-tool")) {
        if (anyDynamic(args)) summary.reads = true;
        secretToolInvocation(args, summary);
    } else {
        for (args) |word| {
            if (startsWithIgnoreCase(word.value, "/list")) summary.attributes = true;
        }
    }
}

fn securityInvocation(args: []const bash_readonly.Word, summary: *Summary) void {
    if (args.len == 0) return;
    const sub = args[0].value;
    const options = args[1..];
    if (std.mem.eql(u8, sub, "find-generic-password") or std.mem.eql(u8, sub, "find-internet-password")) {
        for (options) |word| {
            if (hasShortFlag(word.value, "wg")) {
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
        for (options) |word| {
            if (hasShortFlag(word.value, "d")) {
                summary.explicit_write = true;
                return;
            }
        }
        summary.attributes = true;
    } else if (std.mem.eql(u8, sub, "export")) {
        summary.explicit_write = true;
    }
}

fn secretToolInvocation(args: []const bash_readonly.Word, summary: *Summary) void {
    for (args) |word| {
        if (word.value.len > 0 and word.value[0] == '-') continue;
        if (std.mem.eql(u8, word.value, "lookup") or std.mem.eql(u8, word.value, "search")) {
            summary.reads = true;
        } else if (std.mem.eql(u8, word.value, "store") or
            std.mem.eql(u8, word.value, "clear") or
            std.mem.eql(u8, word.value, "lock"))
        {
            summary.attributes = true;
        }
        return;
    }
}

fn anyDynamic(words: []const bash_readonly.Word) bool {
    for (words) |word| {
        if (!word.isLiteral()) return true;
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
    if (std.mem.eql(u8, value, "tee")) return true;
    if (std.mem.eql(u8, value, "-o") or std.mem.eql(u8, value, "--output")) return true;
    if (std.mem.startsWith(u8, value, "--output=") or std.mem.startsWith(u8, value, "of=")) return true;
    return std.ascii.eqlIgnoreCase(value, "Export-Clixml") or std.ascii.eqlIgnoreCase(value, "Out-File");
}

fn writesFileRaw(segment: []const u8, normalized: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, normalized, SEPARATORS);
    while (tokens.next()) |token| {
        if (wordWritesFile(token)) return true;
    }
    var i: usize = 0;
    while (i < segment.len) : (i += 1) {
        if (segment[i] == '<' and i + 1 < segment.len and segment[i + 1] == '<') {
            if (i + 2 < segment.len and segment[i + 2] == '<') {
                i += 2;
                continue;
            }
            return true;
        }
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

fn hasMarker(text: []const u8) bool {
    for (MARKERS) |marker| {
        if (std.ascii.indexOfIgnoreCase(text, marker) != null) return true;
    }
    return false;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, text, SEPARATORS);
    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, word)) return true;
    }
    return false;
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfAny(u8, path, "/\\") orelse return path;
    return path[slash + 1 ..];
}

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

pub fn classifyCall(scratch: std.mem.Allocator, tool_name: []const u8, args_json: []const u8) Class {
    if (!std.mem.eql(u8, tool_name, "Bash") and !std.mem.eql(u8, tool_name, "Monitor")) return .none;
    const command = bash_readonly.commandFromInput(scratch, args_json) orelse return classify(scratch, args_json);
    defer scratch.free(command);
    return classify(scratch, command);
}

fn expectClass(expected: Class, command: []const u8) !void {
    std.testing.expectEqual(expected, classify(std.testing.allocator, command)) catch |err| {
        std.debug.print("command: {s}\n", .{command});
        return err;
    };
}

test "macOS security: attribute lookups and keychain listings are attributes" {
    try expectClass(.attributes, "security find-generic-password -s \"Metacode MCP Credentials\"");
    try expectClass(.attributes, "security find-internet-password -s github.com");
    try expectClass(.attributes, "security list-keychains");
    try expectClass(.attributes, "security show-keychain-info login.keychain");
    try expectClass(.attributes, "security default-keychain");
    try expectClass(.attributes, "security dump-keychain login.keychain");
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

test "Linux secret-tool: lookup and search read secrets, store clear and lock are attributes" {
    try expectClass(.reads_secret, "secret-tool lookup service suno");
    try expectClass(.reads_secret, "secret-tool search --all service suno");
    try expectClass(.attributes, "secret-tool store --label=suno service suno");
    try expectClass(.attributes, "secret-tool clear service suno");
    try expectClass(.attributes, "secret-tool lock");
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
    try expectClass(.writes_secret, "security find-generic-password -s example -w &> all.txt");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | Out-File pw.txt");
    try expectClass(.writes_secret, "Get-StoredCredential -Target suno | Export-Clixml cred.xml");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | dd of=pw.bin");
    try expectClass(.writes_secret, "security find-generic-password -s example -w | curl -o out.txt http://h");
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

test "a read that is reached through a substitution or a wrapper is still classified" {
    try expectClass(.reads_secret, "timeout 10 security find-generic-password -s example -w");
    try expectClass(.attributes, "sudo security find-generic-password -s example");
}

test "a process that reads from a credential store is judged on its own words, not on a stray path" {
    try expectClass(.none, "ls -la ~/.metacodes");
    try expectClass(.none, "git diff $(git merge-base main HEAD) -- packages/coding/src/tools/security.zig");
    try expectClass(.none, "security verify-cert -c cert.pem");
    try expectClass(.none, "git log --grep password");
    try expectClass(.none, "git commit -m 'security fix for $PATH handling'");
    try expectClass(.none, "npm audit --audit-level=high security");
}

test "a command that cannot be normalized for want of memory is treated as a credential read" {
    var buffer: [4]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    try std.testing.expectEqual(Class.reads_secret, classify(fixed.allocator(), "ls -la /tmp"));
}
