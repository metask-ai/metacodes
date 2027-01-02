//!
//! - `login <server> [--no-browser]` runs discovery, client registration and
//!   the authorization code flow for a configured HTTP or SSE server and
//!   stores the token under `<state root>/mcp-oauth/`; the next session uses
//!   it and refreshes it.
//! - `logout <server>` forgets the stored login.
//! - `list` shows every configured server, its transport and, for URL
//!   servers, how it authenticates.
//!
//! Servers are resolved exactly as a session resolves them, by the agent
//! kernel's `mcp` table from the current directory, so `login` names what
//! `/mcp` lists.

const std = @import("std");
const sdk = @import("agentcore-sdk");
const pfs = @import("platform").fs;
const probe = @import("metacodes-base").app.mcp_probe;
const util_time = @import("metacodes-base").util.time;
const terminal_prompt = @import("terminal_prompt.zig");
const kernel_admin = @import("../kernel_admin.zig");
const kernel_auth = @import("../kernel_auth.zig");

const USAGE =
    \\usage: metacodes mcp add <name> <url> [--type http|sse] [--header <name>=<value>]... [--force] [--no-check]
    \\       metacodes mcp add <name> [--env <name>=<value>]... [--force] [--no-check] -- <command> [<arg>...]
    \\       metacodes mcp add-json <name> '<json>' [--force] [--no-check]
    \\       metacodes mcp remove <name>
    \\       metacodes mcp login <server> [--no-browser]
    \\       metacodes mcp logout <server>
    \\       metacodes mcp list [--no-check]
    \\
;

const HELP = USAGE ++
    \\
    \\  add       Write a server into "mcpServers" of <state root>/config.json, the
    \\            configuration every session reads first. A URL (or --url) makes an
    \\            HTTP server (Streamable HTTP; --type sse for the older HTTP+SSE
    \\            transport); a command makes a stdio server. Claude Code's and Codex's
    \\            options work too (-t, -e, -H "Name: value", -s user,
    \\            --bearer-token-env-var, --client-id, --callback-port). A name that is
    \\            already configured is refused unless --force. Values may name
    \\            environment variables as ${VAR} or ${VAR:-default}, expanded when a
    \\            session starts, so a token need not be written into the file. The
    \\            server is then connected once to say whether it works (--no-check
    \\            skips that). New sessions connect it; in a running session, run
    \\            /mcp reconnect <name>.
    \\  add-json  The same, with the whole entry given as one JSON object.
    \\  remove    Take a server out of config.json (and forget its stored login).
    \\  login     OAuth login for an HTTP or SSE server; sessions send and refresh
    \\            the stored token. Over SSH it prints the ssh -L forward its
    \\            callback needs; a browser on another computer: paste the address
    \\            it ended on. Waits 10 minutes (METACODES_LOGIN_CALLBACK_TIMEOUT_MS;
    \\            0 waits without a limit).
    \\  logout    Forget a stored login.
    \\  list      Every configured server (from every source), its transport, how it
    \\            authenticates and, unless --no-check, whether it connects.
    \\
;

pub fn run(args: *std.process.Args.Iterator, gpa: std.mem.Allocator, checker: probe.Checker, state_root: []const u8, command: []const u8) u8 {
    const sub = args.next() orelse {
        std.debug.print("{s}", .{USAGE});
        return 2;
    };
    if (isHelp(sub)) {
        stdoutWrite(HELP);
        return 0;
    }
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const is_add = std.mem.eql(u8, sub, "add");
    const is_add_json = std.mem.eql(u8, sub, "add-json");
    const is_remove = std.mem.eql(u8, sub, "remove");
    if (is_add or is_add_json or is_remove) {
        var rest: std.ArrayList([]const u8) = .empty;
        while (args.next()) |arg| rest.append(arena, arg) catch return 1;
        const parsed = (if (is_remove)
            parseRemove(arena, rest.items)
        else if (is_add)
            parseAdd(arena, rest.items)
        else
            parseAddJson(arena, rest.items)) catch return 1;
        const request = switch (parsed) {
            .ok => |request| request,
            .help => {
                stdoutWrite(HELP);
                return 0;
            },
            .usage => |problem| {
                std.debug.print("error: {s}\n{s}", .{ problem, USAGE });
                return 2;
            },
        };
        if (state_root.len == 0) {
            std.debug.print("error: no state root; pass --state-dir or set METACODES_HOME\n", .{});
            return 1;
        }
        const here = Here.current(arena) catch return 1;
        if (is_remove) return remove(arena, here, state_root, request.name, command);
        return add(checker, arena, here, state_root, request, command);
    }
    if (std.mem.eql(u8, sub, "list")) {
        var check_servers = true;
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--no-check")) {
                check_servers = false;
            } else if (isHelp(arg)) {
                stdoutWrite(HELP);
                return 0;
            } else return unknownArgument(arg);
        }
        const here = Here.current(arena) catch return 1;
        return list(checker, arena, here, state_root, check_servers, command);
    }
    const is_login = std.mem.eql(u8, sub, "login");
    if (!is_login and !std.mem.eql(u8, sub, "logout")) {
        std.debug.print("error: unknown mcp subcommand '{s}'\n{s}", .{ sub, USAGE });
        return 2;
    }
    const name = args.next() orelse {
        std.debug.print("{s}", .{USAGE});
        return 2;
    };
    var open_browser = true;
    while (args.next()) |arg| {
        if (is_login and std.mem.eql(u8, arg, "--no-browser")) {
            open_browser = false;
        } else return unknownArgument(arg);
    }
    if (state_root.len == 0) {
        std.debug.print("error: no state root; pass --state-dir or set METACODES_HOME\n", .{});
        return 1;
    }
    const here = Here.current(arena) catch return 1;
    if (is_login) return login(arena, here, name, open_browser, command);
    return logout(arena, here, name, command);
}

pub fn printsOnlyHelp(arena: std.mem.Allocator, args: []const []const u8) bool {
    if (args.len == 0) return false;
    const sub = args[0];
    const rest = args[1..];
    if (isHelp(sub)) return true;
    if (std.mem.eql(u8, sub, "list")) {
        for (rest) |arg| {
            if (std.mem.eql(u8, arg, "--no-check")) continue;
            return isHelp(arg);
        }
        return false;
    }
    const parsed = if (std.mem.eql(u8, sub, "add"))
        parseAdd(arena, rest)
    else if (std.mem.eql(u8, sub, "add-json"))
        parseAddJson(arena, rest)
    else if (std.mem.eql(u8, sub, "remove"))
        parseRemove(arena, rest)
    else
        return false;
    return (parsed catch return false) == .help;
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

fn unknownArgument(arg: []const u8) u8 {
    std.debug.print("error: unknown mcp argument '{s}'\n{s}", .{ arg, USAGE });
    return 2;
}

const Here = struct {
    cwd: []const u8,
    workspace_root: []const u8,

    fn forCwd(arena: std.mem.Allocator, cwd: []const u8) Here {
        return .{ .cwd = cwd, .workspace_root = @import("metacodes-base").util.path.findRepoRoot(arena, cwd) catch cwd };
    }

    fn current(arena: std.mem.Allocator) error{OutOfMemory}!Here {
        var cwd_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = try arena.dupe(u8, pfs.getCwd(&cwd_buffer) orelse "");
        return forCwd(arena, cwd);
    }
};

// ── what the kernel's mcp table takes and answers ───────────────────────────

const StoredLogin = struct { issuer: []const u8, expires_at: ?i64 = null, refreshable: bool };

const Server = struct {
    name: []const u8,
    origin_label: []const u8,
    origin_path: []const u8,
    transport: []const u8,
    url: ?[]const u8 = null,
    command: ?[]const u8 = null,
    auth: []const u8,
    credentials: []const u8,
    login: ?StoredLogin = null,

    fn isStdio(self: Server) bool {
        return std.mem.eql(u8, self.transport, "stdio");
    }
};

const Pending = struct { name: []const u8, origin_path: []const u8, reason: []const u8 };
const Problem = struct { origin_path: []const u8, server: ?[]const u8 = null, message: []const u8 };

const Configuration = struct {
    servers: []const Server,
    disabled: []const []const u8,
    pending: []const Pending,
    problems: []const Problem,

    fn find(self: Configuration, name: []const u8) ?Server {
        for (self.servers) |server| if (std.mem.eql(u8, server.name, name)) return server;
        return null;
    }
};

const Place = struct { path: []const u8, label: []const u8 };

const Added = struct {
    replaced: bool,
    disabled: bool,
    shadows_legacy: bool,
    shadows: ?Place = null,
    problems: []const []const u8,
};

const Removed = struct { still_configured: ?Place = null, login_removed: bool };

const LoggedOut = struct { removed: bool };

const LoginResult = struct {
    login_path: []const u8,
    issuer: []const u8,
    scope: ?[]const u8 = null,
    verification: []const u8,
    status: ?u16 = null,
};

const LoginState = struct {
    state: []const u8,
    transcript: []const u8,
    accepts_pasted_address: bool,
    failure_text: ?[]const u8 = null,
    result: ?LoginResult = null,
};

const Refusal = sdk.McpRefusal;
const Reply = kernel_admin.Client(Refusal).Reply;
const answered = kernel_admin.Client(Refusal).answered;

const slots = struct {
    fn listConfiguration(api: sdk.Api) sdk.types.JsonRequestFnV1 {
        return api.mcp().listConfiguration();
    }
    fn editConfiguration(api: sdk.Api) sdk.types.JsonRequestFnV1 {
        return api.mcp().editConfiguration();
    }
    fn logout(api: sdk.Api) sdk.types.JsonRequestFnV1 {
        return api.mcp().logout();
    }
};

fn configuration(arena: std.mem.Allocator, here: Here) Reply(Configuration) {
    return answered(Configuration, kernel_auth.call(arena, slots.listConfiguration, .{ .workspace_root = here.workspace_root, .cwd = here.cwd }));
}

fn readFailure(why: []const u8) u8 {
    std.debug.print("error: could not read the MCP configuration ({s})\n", .{why});
    return 1;
}

// ── login and logout ─────────────────────────────────────────────────────────

fn login(arena: std.mem.Allocator, here: Here, name: []const u8, open_browser: bool, command: []const u8) u8 {
    const servers = switch (configuration(arena, here)) {
        .ok => |value| value,
        .refused => |refusal| return readFailure(@tagName(refusal.@"error")),
        .failed => |why| return readFailure(why),
    };
    const server = servers.find(name) orelse return noServer(name, command);
    if (server.isStdio()) return stdioServer(name);
    if (std.mem.eql(u8, server.credentials, "unusable")) {
        std.debug.print("error: the server's configured headers are unusable (McpBearerTokenUnset)\n", .{});
        return 1;
    }
    if (std.mem.eql(u8, server.credentials, "configured")) return sendsAuthorizationAlready(name);

    const kernel = kernel_auth.started() catch |err| return readFailure(@errorName(err));
    const body = kernel_auth.encode(arena, .{ .name = name, .workspace_root = here.workspace_root, .cwd = here.cwd, .open_browser = open_browser }) catch return 1;
    var handle: ?*sdk.types.McpLoginHandle = null;
    var out: kernel_auth.Out = .{};
    const code = kernel.api.mcp().beginLogin()(kernel.runtime, sdk.bytesView(body), &handle, &out.diagnostic);
    var begun = kernel_auth.finish(arena, kernel.api, code, &out) catch return 1;
    if (!begun.ok()) {
        const refusal = begun.decode(Refusal) catch {
            std.debug.print("error: login to '{s}' failed: {s}\n", .{ name, begun.diagnostic });
            return 1;
        };
        switch (refusal.@"error") {
            .unknown_server => {
                return noServer(name, command);
            },
            .stdio_server => {
                return stdioServer(name);
            },
            .sends_authorization => {
                return sendsAuthorizationAlready(name);
            },
            .lock_busy, .config_invalid, .write_failed, .invalid_name, .missing_entry, .invalid_entry, .configured_elsewhere, .server_exists, .legacy_entry, .server_not_found, .remove_failed => {
                std.debug.print("error: login to '{s}' failed: {s}\n", .{ name, begun.diagnostic });
                return 1;
            },
        }
    }
    defer kernel.api.mcp().releaseLogin()(handle);

    var paste: terminal_prompt.StdinPaste = .{};
    var shown: usize = 0;
    while (true) {
        var polled: kernel_auth.Out = .{};
        const poll_code = kernel.api.mcp().pollLogin()(handle, &polled.result, &polled.diagnostic);
        var answer = kernel_auth.finish(arena, kernel.api, poll_code, &polled) catch return 1;
        const state = answer.decode(LoginState) catch {
            std.debug.print("error: login to '{s}' failed: {s}\n", .{ name, answer.diagnostic });
            return 1;
        };
        if (state.transcript.len > shown) {
            std.debug.print("{s}", .{state.transcript[shown..]});
            shown = state.transcript.len;
        }
        if (std.mem.eql(u8, state.state, "succeeded")) {
            const result = state.result orelse return 1;
            stdoutWrite(loginReport(arena, name, result) catch return 1);
            return 0;
        }
        if (std.mem.eql(u8, state.state, "failed") or std.mem.eql(u8, state.state, "cancelled")) {
            std.debug.print("error: login to '{s}' failed: {s}\n", .{ name, state.failure_text orelse "login canceled" });
            return 1;
        }
        if (state.accepts_pasted_address) {
            var line: [4096]u8 = undefined;
            if (paste.next(&line)) |pasted| {
                var ignored: sdk.types.OwnedBytesV1 = .{ .ptr = null, .len = 0 };
                _ = kernel.api.mcp().submitLoginInput()(handle, sdk.bytesView(pasted), &ignored);
                kernel.api.bufferRelease()(&ignored);
                continue;
            }
        }
        util_time.sleepMs(50);
    }
}

fn noServer(name: []const u8, command: []const u8) u8 {
    std.debug.print("error: no MCP server named '{s}' is configured here (see `{s} mcp list`)\n", .{ name, command });
    return 1;
}

fn stdioServer(name: []const u8) u8 {
    std.debug.print("error: '{s}' is a stdio server; OAuth applies to HTTP and SSE servers\n", .{name});
    return 1;
}

fn sendsAuthorizationAlready(name: []const u8) u8 {
    std.debug.print("error: '{s}' already sends an Authorization header from its configuration; remove it (or bearerTokenEnvVar) to use an OAuth login\n", .{name});
    return 1;
}

fn loginReport(arena: std.mem.Allocator, name: []const u8, result: LoginResult) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("Logged in to MCP server '{s}' through {s}", .{ name, result.issuer });
    if (result.scope) |scope| {
        if (std.mem.trim(u8, scope, " ").len == 0)
            try w.writeAll(" (no scope granted)")
        else
            try w.print(" (scope: {s})", .{scope});
    }
    try w.writeAll(".\n");
    if (std.mem.eql(u8, result.verification, "accepted")) {
        try w.writeAll("The server accepted the token.\n");
    } else if (std.mem.eql(u8, result.verification, "unreachable_server")) {
        try w.writeAll("Warning: the server could not be reached to check the token; it was stored anyway.\n");
    } else {
        try w.print("Warning: the server answered HTTP {d} when the token was tried; it was stored anyway.\n", .{result.status orelse 0});
    }
    try w.print("Token stored in {s}; sessions started from now on use it, and a running session does after `/mcp reconnect {s}`.\n", .{ result.login_path, name });
    return out.written();
}

fn logout(arena: std.mem.Allocator, here: Here, name: []const u8, command: []const u8) u8 {
    const logged_out = switch (answered(LoggedOut, kernel_auth.call(arena, slots.logout, .{ .name = name, .workspace_root = here.workspace_root, .cwd = here.cwd }))) {
        .ok => |value| value,
        .refused => |refusal| {
            switch (refusal.@"error") {
                .unknown_server => {
                    return noServer(name, command);
                },
                .stdio_server => {
                    return stdioServer(name);
                },
                .lock_busy, .config_invalid, .write_failed, .invalid_name, .missing_entry, .invalid_entry, .configured_elsewhere, .server_exists, .legacy_entry, .server_not_found, .remove_failed, .sends_authorization => {
                    const cause = refusal.cause orelse "";
                    std.debug.print("error: could not remove {s}: {s}\n", .{ refusal.path orelse "", if (std.mem.eql(u8, cause, "McpOAuthPersistFailed")) "the token could not be stored" else cause });
                    return 1;
                },
            }
        },
        .failed => |why| return readFailure(why),
    };
    var buffer: [512]u8 = undefined;
    if (logged_out.removed) {
        stdoutWrite(std.fmt.bufPrint(&buffer, "Logged out of MCP server '{s}'.\n", .{name}) catch "Logged out.\n");
    } else {
        stdoutWrite(std.fmt.bufPrint(&buffer, "No stored login for MCP server '{s}'.\n", .{name}) catch "No stored login.\n");
    }
    return 0;
}

// ── list ─────────────────────────────────────────────────────────────────────

fn list(checker: probe.Checker, arena: std.mem.Allocator, here: Here, state_root: []const u8, check_servers: bool, command: []const u8) u8 {
    const servers = switch (configuration(arena, here)) {
        .ok => |value| value,
        .refused => |refusal| return readFailure(@tagName(refusal.@"error")),
        .failed => |why| return readFailure(why),
    };
    const checked: []const probe.Result = if (check_servers and servers.servers.len != 0) blk: {
        std.debug.print("Checking {d} MCP {s}…\n", .{ servers.servers.len, if (servers.servers.len == 1) "server" else "servers" });
        break :blk checkServers(arena, checker, here, state_root, .all);
    } else &.{};

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (servers.servers.len == 0) w.print("No MCP servers configured (`{s} mcp add` adds one).\n", .{command}) catch return 1;
    for (servers.servers) |server| {
        if (server.isStdio()) {
            w.print("{s}  stdio  {s}  ({s})\n", .{ server.name, server.command orelse "", server.origin_label }) catch return 1;
        } else {
            w.print("{s}  {s}  {s}  {s}  ({s})\n", .{ server.name, server.transport, server.url orelse "", authState(arena, server, command), server.origin_label }) catch return 1;
        }
        w.print("    configured in {s}\n", .{server.origin_path}) catch return 1;
        for (checked) |result| {
            if (!std.mem.eql(u8, result.name, server.name)) continue;
            w.writeAll("    status: ") catch return 1;
            writeOutcome(w, result, command) catch return 1;
            w.writeAll("\n") catch return 1;
        }
    }
    for (servers.pending) |pending| {
        if (std.mem.eql(u8, pending.reason, "needs_approval")) {
            w.print("{s}  awaiting approval: add \"{s}\" to \"enabledMcpjsonServers\" in {s}/config.json  ({s})\n", .{ pending.name, pending.name, state_root, pending.origin_path }) catch return 1;
        } else {
            w.print("{s}  rejected by disabledMcpjsonServers  ({s})\n", .{ pending.name, pending.origin_path }) catch return 1;
        }
    }
    for (servers.disabled) |name| w.print("{s}  disabled\n", .{name}) catch return 1;
    for (servers.problems) |problem| {
        const server = problem.server orelse "";
        w.print("problem: {s}{s}{s}: {s}\n", .{
            problem.origin_path,
            if (server.len != 0) " / " else "",
            server,
            problem.message,
        }) catch return 1;
    }
    stdoutWrite(out.written());
    return 0;
}

fn checkServers(arena: std.mem.Allocator, checker: probe.Checker, here: Here, state_root: []const u8, select: probe.Selection) []const probe.Result {
    return checker.check(arena, checker.io, .{
        .state_root = state_root,
        .cwd = here.cwd,
        .workspace_root = here.workspace_root,
        .select = select,
    }) catch &.{};
}

fn writeOutcome(w: *std.Io.Writer, result: probe.Result, command: []const u8) std.Io.Writer.Error!void {
    switch (result.outcome) {
        .not_checked => try w.writeAll("not checked"),
        .connected => |connected| try w.print("connected, {d} tools (MCP {s})", .{ connected.tool_count, connected.protocol_version }),
        .credentials_refused => try w.writeAll("the server refused the configured credentials (401/403)"),
        .login_required => try w.print("the server requires authorization (401/403); log in: {s} mcp login {s}", .{ command, result.name }),
        .failed => |detail| try w.print("could not connect: {s}", .{detail}),
    }
}

fn authState(arena: std.mem.Allocator, server: Server, command: []const u8) []const u8 {
    if (std.mem.eql(u8, server.credentials, "unusable")) return "headers: unusable";
    if (std.mem.eql(u8, server.credentials, "configured")) return "auth: configured";
    const not_logged_in = std.fmt.allocPrint(arena, "auth: not logged in (if the server requires it: {s} mcp login {s})", .{ command, server.name }) catch "auth: not logged in";
    const stored = server.login orelse return not_logged_in;
    if (stored.expires_at) |expires_at| {
        if (expires_at <= util_time.nowUnix() and !stored.refreshable)
            return std.fmt.allocPrint(arena, "auth: OAuth login expired (run `{s} mcp login {s}`)", .{ command, server.name }) catch "auth: OAuth login expired";
    }
    return std.fmt.allocPrint(arena, "auth: OAuth ({s})", .{stored.issuer}) catch "auth: OAuth";
}

fn stdoutWrite(bytes: []const u8) void {
    _ = pfs.writeAll(1, bytes);
}

// ── add and remove ───────────────────────────────────────────────────────────

fn configPath(arena: std.mem.Allocator, state_root: []const u8) ![]const u8 {
    return std.fs.path.join(arena, &.{ state_root, "config.json" });
}

fn editFailure(refusal: Refusal) []const u8 {
    const kind: ?kernel_admin.ConfigFailure = switch (refusal.@"error") {
        .lock_busy => .lock_busy,
        .write_failed => .write_failed,
        .config_invalid => .config_invalid,
        .invalid_name, .missing_entry, .invalid_entry, .configured_elsewhere, .server_exists, .legacy_entry, .server_not_found, .unknown_server, .stdio_server, .remove_failed, .sends_authorization => null,
    };
    return kernel_admin.editFailure(kind, refusal.cause);
}

fn add(checker: probe.Checker, arena: std.mem.Allocator, here: Here, state_root: []const u8, request: AddRequest, command: []const u8) u8 {
    const name = request.name;
    const path = configPath(arena, state_root) catch return 1;
    const entry_json = switch (request.spec) {
        .entry => |entry| entry.toJson(arena) catch return 1,
        .json => |json| json,
    };
    const entry = std.json.parseFromSliceLeaky(std.json.Value, arena, entry_json, .{}) catch return 1;
    const sent = kernel_auth.call(arena, slots.editConfiguration, .{
        .action = "add",
        .name = name,
        .entry = entry,
        .replace = request.force,
        .workspace_root = here.workspace_root,
        .cwd = here.cwd,
    });
    const added = switch (answered(Added, sent)) {
        .ok => |value| value,
        .refused => |refusal| {
            switch (refusal.@"error") {
                .invalid_entry => {
                    std.debug.print("error: no session could use this entry for '{s}'", .{name});
                    if (refusal.problem) |problem| std.debug.print("; {s}", .{problem});
                    std.debug.print("\n", .{});
                    return 2;
                },
                .configured_elsewhere => {
                    std.debug.print("error: an MCP server named '{s}' is already configured in {s} ({s}); pass --force to define it in {s} instead, which takes precedence\n", .{ name, refusal.path orelse "", refusal.label orelse "", path });
                    return 1;
                },
                .server_exists => {
                    std.debug.print("error: an MCP server named '{s}' is already configured in {s}{s}; pass --force to replace it\n", .{
                        name,
                        path,
                        if (refusal.legacy == null) "" else " (legacy \"mcp_servers\" array)",
                    });
                    return 1;
                },
                .lock_busy, .config_invalid, .write_failed, .invalid_name, .missing_entry, .legacy_entry, .server_not_found, .unknown_server, .stdio_server, .remove_failed, .sends_authorization => {
                    std.debug.print("error: could not update {s}: {s}\n", .{ path, editFailure(refusal) });
                    return 1;
                },
            }
        },
        .failed => |why| {
            std.debug.print("error: could not update {s}: {s}\n", .{ path, why });
            return 1;
        },
    };
    const server: ?Server = if (added.disabled) null else switch (configuration(arena, here)) {
        .ok => |servers| servers.find(name),
        else => null,
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    addReport(w, checker, arena, here, state_root, path, request, added, server, command) catch return 1;
    stdoutWrite(out.written());
    return 0;
}

fn addReport(
    w: *std.Io.Writer,
    checker: probe.Checker,
    arena: std.mem.Allocator,
    here: Here,
    state_root: []const u8,
    path: []const u8,
    request: AddRequest,
    added: Added,
    found: ?Server,
    command: []const u8,
) std.Io.Writer.Error!void {
    const name = request.name;
    try w.print("{s} MCP server '{s}' ", .{ if (added.replaced) "Replaced" else "Added", name });
    if (found) |server| {
        if (server.isStdio())
            try w.print("(stdio: {s})", .{server.command orelse ""})
        else
            try w.print("({s} {s})", .{ server.transport, server.url orelse "" });
    } else try w.writeAll("(disabled)");
    try w.print(" in {s}.\n", .{path});
    for (added.problems) |problem| try w.print("Note: {s}.\n", .{problem});
    if (added.shadows_legacy) try w.print("It takes precedence over the '{s}' entry of the legacy \"mcp_servers\" array there.\n", .{name});
    if (added.shadows) |other| try w.print("It takes precedence over '{s}' in {s} ({s}).\n", .{ name, other.path, other.label });
    const server = found orelse return;
    if (request.check) {
        std.debug.print("Checking '{s}'…\n", .{name});
        for (checkServers(arena, checker, here, state_root, .{ .one = name })) |result| {
            try w.writeAll("Checked: ");
            try writeOutcome(w, result, command);
            try w.writeAll(".\n");
        }
    } else if (!server.isStdio() and !std.mem.eql(u8, server.auth, "bearer_env") and !std.mem.eql(u8, server.auth, "header")) {
        try w.print("If the server requires authorization, log in next: {s} mcp login {s}\n", .{ command, name });
    }
    try w.print("New sessions connect it; in a running session, run /mcp reconnect {s}\n", .{name});
}

fn remove(arena: std.mem.Allocator, here: Here, state_root: []const u8, name: []const u8, command: []const u8) u8 {
    const path = configPath(arena, state_root) catch return 1;
    const sent = kernel_auth.call(arena, slots.editConfiguration, .{ .action = "remove", .name = name, .workspace_root = here.workspace_root, .cwd = here.cwd });
    const removed = switch (answered(Removed, sent)) {
        .ok => |value| value,
        .refused => |refusal| {
            switch (refusal.@"error") {
                .legacy_entry => {
                    std.debug.print("error: '{s}' is an entry of the legacy \"mcp_servers\" array in {s}; `mcp remove` edits only \"mcpServers\", so delete that entry by hand\n", .{ name, path });
                },
                .configured_elsewhere => {
                    std.debug.print("error: '{s}' is configured in {s} ({s}), which metacodes does not edit; to turn it off for metacodes, add \"{s}\": {{\"enabled\": false}} to \"mcpServers\" in {s}\n", .{ name, refusal.path orelse "", refusal.label orelse "", name, path });
                },
                .server_not_found => {
                    std.debug.print("error: no MCP server named '{s}' in {s} (see `{s} mcp list`)\n", .{ name, path, command });
                },
                .lock_busy, .config_invalid, .write_failed, .invalid_name, .missing_entry, .invalid_entry, .server_exists, .unknown_server, .stdio_server, .remove_failed, .sends_authorization => {
                    std.debug.print("error: could not update {s}: {s}\n", .{ path, editFailure(refusal) });
                },
            }
            return 1;
        },
        .failed => |why| {
            std.debug.print("error: could not update {s}: {s}\n", .{ path, why });
            return 1;
        },
    };

    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("Removed MCP server '{s}' from {s}.\n", .{ name, path }) catch return 1;
    if (removed.still_configured) |other| w.print("'{s}' is still configured in {s} ({s}), which applies from now on.\n", .{ name, other.path, other.label }) catch return 1;
    if (removed.login_removed) w.print("Its stored OAuth login is removed too.\n", .{}) catch return 1;
    w.writeAll("New sessions no longer connect it; a running session keeps it until it ends.\n") catch return 1;
    stdoutWrite(out.written());
    return 0;
}

// ── the entry `add` writes ───────────────────────────────────────────────────

const KeyValue = struct { name: []const u8, value: []const u8 };

const HttpWire = enum { streamable, legacy_sse };

pub const Entry = union(enum) {
    url: struct {
        url: []const u8,
        wire: HttpWire,
        headers: []const KeyValue = &.{},
        bearer_token_env_var: ?[]const u8 = null,
        oauth_client_id: ?[]const u8 = null,
        oauth_callback_port: ?u16 = null,
    },
    command: struct {
        command: []const u8,
        args: []const []const u8,
        env: []const KeyValue = &.{},
    },

    pub fn toJson(self: Entry, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        self.write(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn write(self: Entry, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var js: std.json.Stringify = .{ .writer = w };
        try js.beginObject();
        switch (self) {
            .url => |url| {
                try js.objectField("type");
                try js.write(switch (url.wire) {
                    .streamable => "http",
                    .legacy_sse => "sse",
                });
                try js.objectField("url");
                try js.write(url.url);
                try writePairs(&js, "headers", url.headers);
                if (url.bearer_token_env_var) |variable| {
                    try js.objectField("bearerTokenEnvVar");
                    try js.write(variable);
                }
                if (url.oauth_client_id != null or url.oauth_callback_port != null) {
                    try js.objectField("oauth");
                    try js.beginObject();
                    if (url.oauth_client_id) |client_id| {
                        try js.objectField("clientId");
                        try js.write(client_id);
                    }
                    if (url.oauth_callback_port) |port| {
                        try js.objectField("callbackPort");
                        try js.write(port);
                    }
                    try js.endObject();
                }
            },
            .command => |command| {
                try js.objectField("type");
                try js.write("stdio");
                try js.objectField("command");
                try js.write(command.command);
                if (command.args.len != 0) {
                    try js.objectField("args");
                    try js.write(command.args);
                }
                try writePairs(&js, "env", command.env);
            },
        }
        try js.endObject();
    }

    fn writePairs(js: *std.json.Stringify, key: []const u8, pairs: []const KeyValue) std.Io.Writer.Error!void {
        if (pairs.len == 0) return;
        try js.objectField(key);
        try js.beginObject();
        for (pairs) |pair| {
            try js.objectField(pair.name);
            try js.write(pair.value);
        }
        try js.endObject();
    }
};

fn validServerName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "_:@/.-", byte) == null) return false;
    }
    return true;
}

pub const Spec = union(enum) {
    entry: Entry,
    json: []const u8,
};

pub const AddRequest = struct {
    name: []const u8,
    spec: Spec,
    force: bool = false,
    check: bool = true,
};

pub const AddParse = union(enum) {
    ok: AddRequest,
    usage: []const u8,
    help,
};

pub fn parseAdd(arena: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}!AddParse {
    var request: AddRequest = .{ .name = "", .spec = undefined };
    var name: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var type_name: ?[]const u8 = null;
    var command: ?[]const []const u8 = null;
    var bearer: ?[]const u8 = null;
    var client_id: ?[]const u8 = null;
    var callback_port: ?u16 = null;
    var headers: std.ArrayList(KeyValue) = .empty;
    var env: std.ArrayList(KeyValue) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) {
            if (command != null) return .{ .usage = "two commands given" };
            command = args[index + 1 ..];
            break;
        }
        if (isHelp(arg)) return .help;
        if (std.mem.eql(u8, arg, "--force")) {
            request.force = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-check")) {
            request.check = false;
            continue;
        }
        if (try takeOption(arena, args, &index)) |option| switch (option) {
            .usage => |problem| return .{ .usage = problem },
            .value => |m| {
                switch (m.option) {
                    .url => {
                        if (url != null) return .{ .usage = "two URLs given" };
                        url = m.value;
                    },
                    .type => type_name = m.value,
                    .scope => if (try scopeProblem(arena, m.value)) |problem| return .{ .usage = problem },
                    .header => {
                        const pair = splitPair(m.value) orelse
                            return .{ .usage = try std.fmt.allocPrint(arena, "--header '{s}' is not <name>=<value> or \"<name>: <value>\"", .{m.value}) };
                        if (!validHeaderName(pair.name)) return .{ .usage = try std.fmt.allocPrint(arena, "'{s}' is not a valid header name", .{pair.name}) };
                        if (std.mem.indexOfAny(u8, pair.value, "\r\n\x00") != null) return .{ .usage = "a header value cannot contain a line break" };
                        for (headers.items) |other| if (std.ascii.eqlIgnoreCase(other.name, pair.name))
                            return .{ .usage = try std.fmt.allocPrint(arena, "header '{s}' given twice", .{pair.name}) };
                        try headers.append(arena, pair);
                    },
                    .env => {
                        const eq = std.mem.indexOfScalar(u8, m.value, '=') orelse
                            return .{ .usage = try std.fmt.allocPrint(arena, "--env '{s}' is not <name>=<value>", .{m.value}) };
                        const pair: KeyValue = .{ .name = m.value[0..eq], .value = m.value[eq + 1 ..] };
                        if (pair.name.len == 0) return .{ .usage = "--env needs a variable name before =" };
                        for (env.items) |other| if (std.mem.eql(u8, other.name, pair.name))
                            return .{ .usage = try std.fmt.allocPrint(arena, "variable '{s}' given twice", .{pair.name}) };
                        try env.append(arena, pair);
                    },
                    .bearer => bearer = m.value,
                    .client_id => client_id = m.value,
                    .callback_port => callback_port = std.fmt.parseInt(u16, m.value, 10) catch
                        return .{ .usage = try std.fmt.allocPrint(arena, "--callback-port '{s}' is not a port number", .{m.value}) },
                    .client_secret => return .{ .usage = "--client-secret is not stored: metacodes logs in as a public client with PKCE (give --client-id, or none for dynamic registration)" },
                }
                continue;
            },
        };
        if (arg.len > 1 and arg[0] == '-') return .{ .usage = try std.fmt.allocPrint(arena, "unknown option '{s}'", .{arg}) };
        if (name == null) {
            name = arg;
            continue;
        }
        if (url == null and command == null and std.mem.indexOf(u8, arg, "://") != null) {
            url = arg;
            continue;
        }
        if (url == null and command == null) {
            command = args[index..];
            break;
        }
        return .{ .usage = try std.fmt.allocPrint(arena, "unexpected argument '{s}'", .{arg}) };
    }

    request.name = name orelse return .{ .usage = "missing the server name" };
    if (!validServerName(request.name))
        return .{ .usage = try std.fmt.allocPrint(arena, "'{s}' is not a valid server name (letters, digits and _ - . : @ /)", .{request.name}) };
    if (url != null and command != null) return .{ .usage = "give either a URL or a command, not both" };
    if (url) |server_url| {
        const wire: HttpWire = if (type_name) |t|
            if (std.ascii.eqlIgnoreCase(t, "http") or std.ascii.eqlIgnoreCase(t, "streamable-http") or std.ascii.eqlIgnoreCase(t, "streamable_http"))
                .streamable
            else if (std.ascii.eqlIgnoreCase(t, "sse"))
                .legacy_sse
            else
                return .{ .usage = try std.fmt.allocPrint(arena, "transport '{s}' does not fit a URL (http or sse)", .{t}) }
        else
            .streamable;
        if (!validServerUrl(server_url))
            return .{ .usage = try std.fmt.allocPrint(arena, "'{s}' is not an http:// or https:// URL", .{server_url}) };
        if (env.items.len != 0) return .{ .usage = "--env sets a command server's environment; an HTTP server takes --header" };
        request.spec = .{ .entry = .{ .url = .{
            .url = server_url,
            .wire = wire,
            .headers = headers.items,
            .bearer_token_env_var = bearer,
            .oauth_client_id = client_id,
            .oauth_callback_port = callback_port,
        } } };
        return .{ .ok = request };
    }
    const argv = command orelse return .{ .usage = "give the server a URL (--url <url>), or its command (after --)" };
    if (argv.len == 0 or argv[0].len == 0) return .{ .usage = "a command must follow --" };
    if (type_name) |t| if (!std.ascii.eqlIgnoreCase(t, "stdio"))
        return .{ .usage = try std.fmt.allocPrint(arena, "transport '{s}' needs a URL; a command server is stdio", .{t}) };
    if (headers.items.len != 0) return .{ .usage = "--header is for an HTTP server (give a URL)" };
    if (bearer != null or client_id != null or callback_port != null) return .{ .usage = "--bearer-token-env-var, --client-id and --callback-port are for an HTTP server (give a URL)" };
    request.spec = .{ .entry = .{ .command = .{
        .command = argv[0],
        .args = argv[1..],
        .env = env.items,
    } } };
    return .{ .ok = request };
}

pub fn parseRemove(arena: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}!AddParse {
    var name: ?[]const u8 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (isHelp(arg)) return .help;
        if (try takeOption(arena, args, &index)) |option| switch (option) {
            .usage => |problem| return .{ .usage = problem },
            .value => |m| {
                if (m.option != .scope) return .{ .usage = try std.fmt.allocPrint(arena, "'{s}' is not a remove option", .{arg}) };
                if (try scopeProblem(arena, m.value)) |problem| return .{ .usage = problem };
                continue;
            },
        };
        if (arg.len > 1 and arg[0] == '-') return .{ .usage = try std.fmt.allocPrint(arena, "unknown option '{s}'", .{arg}) };
        if (name != null) return .{ .usage = "mcp remove takes one server name" };
        name = arg;
    }
    return .{ .ok = .{ .name = name orelse return .{ .usage = "mcp remove takes one server name" }, .spec = .{ .json = "" } } };
}

pub fn parseAddJson(arena: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}!AddParse {
    var request: AddRequest = .{ .name = "", .spec = undefined };
    var positional: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (isHelp(arg)) return .help;
        if (std.mem.eql(u8, arg, "--force")) {
            request.force = true;
        } else if (std.mem.eql(u8, arg, "--no-check")) {
            request.check = false;
        } else if (try takeOption(arena, args, &index)) |option| switch (option) {
            .usage => |problem| return .{ .usage = problem },
            .value => |m| {
                if (m.option != .scope) return .{ .usage = try std.fmt.allocPrint(arena, "add-json takes the whole entry as JSON; '{s}' is not an add-json option", .{arg}) };
                if (try scopeProblem(arena, m.value)) |problem| return .{ .usage = problem };
            },
        } else if (arg.len > 1 and arg[0] == '-' and arg[1] == '-') {
            return .{ .usage = try std.fmt.allocPrint(arena, "unknown option '{s}'", .{arg}) };
        } else try positional.append(arena, arg);
    }
    if (positional.items.len != 2) return .{ .usage = "add-json takes a server name and its entry as one JSON object" };
    request.name = positional.items[0];
    if (!validServerName(request.name))
        return .{ .usage = try std.fmt.allocPrint(arena, "'{s}' is not a valid server name (letters, digits and _ - . : @ /)", .{request.name}) };
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, positional.items[1], .{}) catch
        return .{ .usage = "the entry is not valid JSON" };
    if (value != .object) return .{ .usage = "the entry is not a JSON object" };
    request.spec = .{ .json = positional.items[1] };
    return .{ .ok = request };
}

const Option = enum { url, type, scope, header, env, bearer, client_id, callback_port, client_secret };

const OPTIONS = [_]struct { flags: []const []const u8, option: Option }{
    .{ .flags = &.{"--url"}, .option = .url },
    .{ .flags = &.{ "--type", "--transport", "-t" }, .option = .type },
    .{ .flags = &.{ "--scope", "-s" }, .option = .scope },
    .{ .flags = &.{ "--header", "-H" }, .option = .header },
    .{ .flags = &.{ "--env", "-e" }, .option = .env },
    .{ .flags = &.{ "--bearer-token-env-var", "--bearer_token_env_var" }, .option = .bearer },
    .{ .flags = &.{"--client-id"}, .option = .client_id },
    .{ .flags = &.{"--callback-port"}, .option = .callback_port },
    .{ .flags = &.{"--client-secret"}, .option = .client_secret },
};

const TakenOption = union(enum) {
    value: struct { option: Option, value: []const u8 },
    usage: []const u8,
};

fn takeOption(arena: std.mem.Allocator, args: []const []const u8, index: *usize) error{OutOfMemory}!?TakenOption {
    const arg = args[index.*];
    for (OPTIONS) |candidate| for (candidate.flags) |flag| {
        if (std.mem.eql(u8, arg, flag)) {
            if (index.* + 1 == args.len) return .{ .usage = try std.fmt.allocPrint(arena, "{s} needs a value", .{flag}) };
            index.* += 1;
            return .{ .value = .{ .option = candidate.option, .value = args[index.*] } };
        }
        if (std.mem.startsWith(u8, arg, flag) and arg.len > flag.len and arg[flag.len] == '=')
            return .{ .value = .{ .option = candidate.option, .value = arg[flag.len + 1 ..] } };
    };
    return null;
}

fn scopeProblem(arena: std.mem.Allocator, scope: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.mem.eql(u8, scope, "user") or std.mem.eql(u8, scope, "local")) return null;
    if (std.mem.eql(u8, scope, "project"))
        return "mcp add writes this install's config.json; a project server goes into .mcp.json in the project (metacodes reads it once approved)";
    return try std.fmt.allocPrint(arena, "unknown scope '{s}' (user, local or project)", .{scope});
}

fn splitPair(text: []const u8) ?KeyValue {
    const at = std.mem.indexOfAny(u8, text, "=:") orelse return null;
    return .{
        .name = std.mem.trim(u8, text[0..at], " "),
        .value = std.mem.trim(u8, text[at + 1 ..], " "),
    };
}

fn validHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return false;
    }
    return true;
}

fn validServerUrl(url: []const u8) bool {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return false;
    const scheme = url[0..scheme_end];
    if (!std.ascii.eqlIgnoreCase(scheme, "http") and !std.ascii.eqlIgnoreCase(scheme, "https")) return false;
    if (url.len == scheme_end + 3) return false;
    if (std.mem.indexOf(u8, url, "${") != null) return true;
    const uri = std.Uri.parse(url) catch return false;
    const host = uri.host orelse return false;
    return !host.isEmpty();
}

const testing = std.testing;

fn expectUsage(args: []const []const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    switch (try parseAdd(arena.allocator(), args)) {
        .ok, .help => return error.TestExpectedUsageError,
        .usage => |problem| {
            errdefer std.debug.print("usage problem: {s}\n", .{problem});
            try testing.expect(std.mem.indexOf(u8, problem, needle) != null);
        },
    }
}

test "parseAdd: an HTTP server with headers in either form, sse, --force and --no-check" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const http = (try parseAdd(a, &.{ "suno", "--url", "https://mcp.suno.example/mcp", "--header", "Authorization=Bearer ${SUNO_TOKEN}", "-H", "X-Org: acme=1" })).ok;
    try testing.expectEqualStrings("suno", http.name);
    try testing.expect(!http.force and http.check);
    const url = http.spec.entry.url;
    try testing.expectEqualStrings("https://mcp.suno.example/mcp", url.url);
    try testing.expectEqual(HttpWire.streamable, url.wire);
    try testing.expectEqual(@as(usize, 2), url.headers.len);
    try testing.expectEqualStrings("Bearer ${SUNO_TOKEN}", url.headers[0].value);
    try testing.expectEqualStrings("X-Org", url.headers[1].name);
    try testing.expectEqualStrings("acme=1", url.headers[1].value);
    const sse = (try parseAdd(a, &.{ "--force", "--no-check", "--type=sse", "--url=http://127.0.0.1:8080/sse", "linear" })).ok;
    try testing.expect(sse.force and !sse.check);
    try testing.expectEqualStrings("linear", sse.name);
    try testing.expectEqual(HttpWire.legacy_sse, sse.spec.entry.url.wire);
}

test "parseAdd: Claude Code's and Codex's spellings mean the same server" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const claude_http = (try parseAdd(a, &.{ "--transport", "http", "-s", "user", "suno", "https://mcp.suno.example/mcp", "--header", "X-Key: k" })).ok;
    try testing.expectEqualStrings("https://mcp.suno.example/mcp", claude_http.spec.entry.url.url);
    try testing.expectEqualStrings("k", claude_http.spec.entry.url.headers[0].value);
    try testing.expectEqual(HttpWire.legacy_sse, (try parseAdd(a, &.{ "-t", "SSE", "linear", "https://mcp.linear.example/sse" })).ok.spec.entry.url.wire);
    const claude_stdio = (try parseAdd(a, &.{ "fs", "-e", "ROOT=/srv", "npx", "-y", "@scope/server", "--force" })).ok;
    try testing.expectEqualStrings("npx", claude_stdio.spec.entry.command.command);
    try testing.expectEqual(@as(usize, 3), claude_stdio.spec.entry.command.args.len);
    try testing.expectEqualStrings("--force", claude_stdio.spec.entry.command.args[2]);
    try testing.expect(!claude_stdio.force);
    const codex = (try parseAdd(a, &.{ "docs", "--url", "https://docs.example/mcp", "--bearer-token-env-var", "DOCS_TOKEN" })).ok;
    try testing.expectEqualStrings("DOCS_TOKEN", codex.spec.entry.url.bearer_token_env_var.?);
    const oauth = (try parseAdd(a, &.{ "tracker", "https://t.example/mcp", "--client-id", "cli", "--callback-port=8765" })).ok;
    try testing.expectEqualStrings("cli", oauth.spec.entry.url.oauth_client_id.?);
    try testing.expectEqual(@as(?u16, 8765), oauth.spec.entry.url.oauth_callback_port);
    try testing.expect((try parseAdd(a, &.{ "suno", "--help" })) == .help);
}

test "mcp help is known before the kernel starts, the way run answers it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(printsOnlyHelp(a, &.{"--help"}));
    try testing.expect(printsOnlyHelp(a, &.{"-h"}));
    try testing.expect(printsOnlyHelp(a, &.{ "add", "--help" }));
    try testing.expect(printsOnlyHelp(a, &.{ "add-json", "--help" }));
    try testing.expect(printsOnlyHelp(a, &.{ "remove", "--help" }));
    try testing.expect(printsOnlyHelp(a, &.{ "list", "--no-check", "--help" }));
    try testing.expect(!printsOnlyHelp(a, &.{}));
    try testing.expect(!printsOnlyHelp(a, &.{"list"}));
    try testing.expect(!printsOnlyHelp(a, &.{ "list", "--bogus", "--help" }));
    try testing.expect(!printsOnlyHelp(a, &.{ "add", "fs", "--", "npx", "--help" }));
    try testing.expect(!printsOnlyHelp(a, &.{ "login", "--help" }));
}

test "parseAdd: a stdio server takes everything after -- as its command, --help included" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const request = (try parseAdd(arena.allocator(), &.{ "fs", "-e", "ROOT=/srv", "--", "npx", "-y", "@scope/server", "--url", "--help" })).ok;
    try testing.expectEqualStrings("npx", request.spec.entry.command.command);
    try testing.expectEqual(@as(usize, 4), request.spec.entry.command.args.len);
    try testing.expectEqualStrings("--help", request.spec.entry.command.args[3]);
    try testing.expectEqualStrings("ROOT", request.spec.entry.command.env[0].name);
}

test "parseAdd: what does not make one server is a usage error that says why" {
    try expectUsage(&.{}, "missing the server name");
    try expectUsage(&.{"suno"}, "give the server a URL");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--", "npx" }, "not both");
    try expectUsage(&.{ "suno", "https://x/mcp", "https://y/mcp" }, "unexpected argument 'https://y/mcp'");
    try expectUsage(&.{ "suno", "--url", "ftp://x/mcp" }, "not an http:// or https:// URL");
    try expectUsage(&.{ "suno", "--url", "https://" }, "not an http:// or https:// URL");
    try expectUsage(&.{ "suno", "--url" }, "--url needs a value");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--type", "stdio" }, "does not fit a URL");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--header", "NoSeparator" }, "is not <name>=<value>");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--header", "Bad Name=v" }, "not a valid header name");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "-H", "A=1", "-H", "a: 2" }, "given twice");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--env", "K=V" }, "--header");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--client-secret", "s" }, "public client");
    try expectUsage(&.{ "suno", "--url", "https://x/mcp", "--callback-port", "port" }, "not a port number");
    try expectUsage(&.{ "suno", "-s", "project", "--url", "https://x/mcp" }, ".mcp.json");
    try expectUsage(&.{ "fs", "--header", "A=1", "--", "npx" }, "--header is for an HTTP server");
    try expectUsage(&.{ "fs", "--bearer-token-env-var", "T", "--", "npx" }, "are for an HTTP server");
    try expectUsage(&.{ "fs", "--type", "http", "--", "npx" }, "needs a URL");
    try expectUsage(&.{ "fs", "--" }, "a command must follow --");
    try expectUsage(&.{ "bad name", "--", "npx" }, "not a valid server name");
    try expectUsage(&.{ "fs", "--verbose", "--", "npx" }, "unknown option '--verbose'");
}

test "parseAddJson and parseRemove: Claude Code's add-json and remove forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = (try parseAddJson(a, &.{ "suno", "{\"type\":\"http\",\"url\":\"https://x/mcp\",\"unknownKey\":1}", "-s", "user" })).ok;
    try testing.expectEqualStrings("suno", json.name);
    try testing.expect(std.mem.indexOf(u8, json.spec.json, "unknownKey") != null);
    try testing.expectEqualStrings("the entry is not valid JSON", (try parseAddJson(a, &.{ "suno", "{" })).usage);
    try testing.expectEqualStrings("the entry is not a JSON object", (try parseAddJson(a, &.{ "suno", "[]" })).usage);
    try testing.expect((try parseAddJson(a, &.{"suno"})) == .usage);
    try testing.expectEqualStrings("suno", (try parseRemove(a, &.{ "suno", "--scope", "local" })).ok.name);
    try testing.expect((try parseRemove(a, &.{ "a", "b" })) == .usage);
    try testing.expect((try parseRemove(a, &.{"--help"})) == .help);
}

test "a URL with ${VAR} placeholders is checked for its scheme only" {
    try testing.expect(validServerUrl("https://${HOST}/mcp"));
    try testing.expect(validServerUrl("HTTPS://mcp.example.com"));
    try testing.expect(!validServerUrl("${URL}"));
    try testing.expect(!validServerUrl("mcp.example.com/mcp"));
}

test "an http entry is Claude Code's shape, headers kept in order" {
    const json = try (Entry{ .url = .{
        .url = "https://mcp.example.com/mcp",
        .wire = .streamable,
        .headers = &.{ .{ .name = "Authorization", .value = "Bearer ${TOKEN}" }, .{ .name = "X-Org", .value = "a\"b" } },
    } }).toJson(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\{"type":"http","url":"https://mcp.example.com/mcp","headers":{"Authorization":"Bearer ${TOKEN}","X-Org":"a\"b"}}
    , json);
}

test "Codex's bearer variable and Claude Code's OAuth client settings use the keys the loader reads" {
    const json = try (Entry{ .url = .{
        .url = "https://x.example/mcp",
        .wire = .streamable,
        .bearer_token_env_var = "X_TOKEN",
        .oauth_client_id = "cli",
        .oauth_callback_port = 8765,
    } }).toJson(testing.allocator);
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\{"type":"http","url":"https://x.example/mcp","bearerTokenEnvVar":"X_TOKEN","oauth":{"clientId":"cli","callbackPort":8765}}
    , json);
}

test "an sse entry without headers and a stdio entry without args or env leave the empty keys out" {
    const sse = try (Entry{ .url = .{ .url = "http://127.0.0.1:9/sse", .wire = .legacy_sse, .headers = &.{} } }).toJson(testing.allocator);
    defer testing.allocator.free(sse);
    try testing.expectEqualStrings("{\"type\":\"sse\",\"url\":\"http://127.0.0.1:9/sse\"}", sse);
    const bare = try (Entry{ .command = .{ .command = "npx", .args = &.{}, .env = &.{} } }).toJson(testing.allocator);
    defer testing.allocator.free(bare);
    try testing.expectEqualStrings("{\"type\":\"stdio\",\"command\":\"npx\"}", bare);
    const full = try (Entry{ .command = .{
        .command = "npx",
        .args = &.{ "-y", "@scope/server" },
        .env = &.{.{ .name = "API_KEY", .value = "k" }},
    } }).toJson(testing.allocator);
    defer testing.allocator.free(full);
    try testing.expectEqualStrings("{\"type\":\"stdio\",\"command\":\"npx\",\"args\":[\"-y\",\"@scope/server\"],\"env\":{\"API_KEY\":\"k\"}}", full);
}

test "Here.forCwd stays on cwd outside a repository and resolves the repo root inside one" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fs_mod = @import("metacodes-base").util.fs;

    var root_buf: [512]u8 = undefined;
    const raw_root = fs_mod.testing.uniqueDir(&root_buf, "cc-zig-mcp-here");
    defer fs_mod.testing.rmrfBestEffort(raw_root);
    try fs_mod.mkdirParents(raw_root);

    var real_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const real_root_z = pfs.finalPath(raw_root.ptr, &real_buf) orelse return error.TestSetupFailed;
    const real_root = std.mem.span(real_root_z);

    const child_c_git = try std.fs.path.join(arena, &.{ real_root, "plain", "sub", "C", ".git" });
    try fs_mod.mkdirParents(child_c_git);
    const plain_sub = try std.fs.path.join(arena, &.{ real_root, "plain", "sub" });
    const outside_here = Here.forCwd(arena, plain_sub);
    try testing.expectEqualStrings(plain_sub, outside_here.cwd);
    try testing.expectEqualStrings(plain_sub, outside_here.workspace_root);

    const repo_git = try std.fs.path.join(arena, &.{ real_root, "repo", ".git" });
    try fs_mod.mkdirParents(repo_git);
    const repo_sub = try std.fs.path.join(arena, &.{ real_root, "repo", "sub" });
    try fs_mod.mkdirParents(repo_sub);
    const repo_root = try std.fs.path.join(arena, &.{ real_root, "repo" });
    const repo_here = Here.forCwd(arena, repo_sub);
    try testing.expectEqualStrings(repo_sub, repo_here.cwd);
    try testing.expectEqualStrings(repo_root, repo_here.workspace_root);
}
