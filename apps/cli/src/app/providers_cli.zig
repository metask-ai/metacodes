//! `metacodes providers …`: model APIs of the user's own — a relay, a company
//! gateway, a server on this machine (Ollama, vLLM) — defined in
//! `<state root>/config.json` under `custom_providers.<id>` without writing
//! the JSON by hand. The agent kernel owns the schema and every check; this is
//! the command line in front of its `provider` table.
//!
//! - `add <id> --base-url <url> --protocol <wire> …` writes one definition;
//!   with no arguments at a terminal it asks for each part instead. The
//!   document is checked the way `--check-providers` checks it before a byte
//!   is written.
//! - `probe <id> | --base-url <url> --protocol <wire>` asks the endpoint which
//!   models it serves and stores nothing.
//! - `list` shows the definitions and where each one's key comes from, and
//!   the ids that have only a stored key or login left.
//! - `remove <id>` removes the definition, its settings (`providers.<id>`),
//!   its stored key and login, and a stored default that was one of its
//!   models.
//!
//! A session reads `custom_providers` once, when it starts, so every change
//! here applies from the next start, and each command says so. The id is
//! permanent once written — offers, a stored default and session records name
//! it — while `add <id> --replace` changes anything else.

const std = @import("std");
const sdk = @import("agentcore-sdk");
const pfs = @import("platform").fs;
const state_env = @import("metacodes-runner").app.state_env;
const prompt = @import("terminal_prompt.zig");
const App = @import("metacodes-runner").app_root.App;
const Slug = @import("metacodes-runner").model_picker.Slug;
const kernel_admin = @import("../kernel_admin.zig");
const kernel_auth = @import("../kernel_auth.zig");

const USAGE =
    \\usage: metacodes providers add <id> --base-url <url> --protocol <wire> [--protocol <wire>[=<url>]]...
    \\                           [--model <model>]... [--probe] [--display-name <name>]
    \\                           [--key-env <VAR>] [--auth bearer|header:<name>[:<prefix>]]
    \\                           [--dialect <vendor>] [--subscription-plan] [--replace]
    \\       metacodes providers add                 (at a terminal: asks for each part)
    \\       metacodes providers probe <id>
    \\       metacodes providers probe --base-url <url> --protocol <wire> [--auth ...] [--key-env <VAR> | --api-key-stdin]
    \\       metacodes providers list
    \\       metacodes providers remove <id>
    \\
;

const HELP = USAGE ++
    \\
    \\A provider of your own: a relay, a company gateway, a server on this machine
    \\(Ollama, vLLM). `add` writes it to <state root>/config.json under
    \\custom_providers.<id>, after checking the whole file the way
    \\`metacodes --check-providers` does; it applies from the next start.
    \\
    \\  <id>            Lowercase letters, digits, '-', '_', '.'. Permanent: to rename
    \\                  one, add a new one and remove the old.
    \\  --base-url      Where the API is: https, or plain http to this machine only
    \\                  (127.0.0.1, localhost, ::1). No user name or password in it.
    \\  --protocol      openai_chat, openai_responses, anthropic_messages,
    \\                  gemini_generate_content or bedrock_converse. Repeat it for a
    \\                  relay that serves several: one provider, one channel each.
    \\                  wire=<url> gives that one its own address. Anthropic and Gemini
    \\                  addresses work with or without their /v1 or /v1beta.
    \\  --model         A model to offer; repeat it.
    \\  --probe         Ask the endpoint which models it serves. At a terminal you pick
    \\                  from the list (and paste the key; Enter, for a server on this
    \\                  machine that needs none, stores the placeholder `none`);
    \\                  elsewhere give --model and the probe checks the ids.
    \\  --display-name  What /model calls it (the id otherwise).
    \\  --key-env       The variable its key is read from, in your shell or in
    \\                  <state root>/.env. Or store the key with
    \\                  `metacodes login --provider <id>` (<state root>/keys/<id>.json).
    \\  --auth          How the key is sent: bearer (the default; gemini_generate_content
    \\                  alone defaults to x-goog-api-key), header:<name> such as
    \\                  header:x-api-key, or header:<name>:<prefix>.
    \\  --dialect       Whose models these are when their names do not say: openai,
    \\                  claude, gemini, glm, kimi, deepseek, qwen, minimax, mistral,
    \\                  openrouter.
    \\  --subscription-plan
    \\                  A coding plan licensed for interactive use (Bailian's, Ark's):
    \\                  a -p, serve or CI start on it prints a warning.
    \\  --replace       Change one that exists: only what you give changes, and what was
    \\                  written by hand (prices, limits, controls) stays.
    \\
    \\`probe` lists what the endpoint serves and stores nothing. `list` shows each
    \\definition and where its key comes from. `remove` removes the definition, its
    \\settings, its stored key and login, and a default model that was one of its.
    \\
;

const MAX_KEY_LEN = 512;
const MAX_PRINTED_MODELS = 400;

pub const no_key_placeholder = @import("metacodes-runner").startup.no_key_placeholder;

pub fn run(args: *std.process.Args.Iterator, gpa: std.mem.Allocator, io: std.Io, state_root: []const u8, command: []const u8) u8 {
    _ = io;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rest: std.ArrayList([]const u8) = .empty;
    const sub = args.next() orelse {
        std.debug.print("{s}", .{USAGE});
        return 2;
    };
    while (args.next()) |arg| rest.append(arena, arena.dupe(u8, arg) catch return outOfMemory()) catch return outOfMemory();
    if (asksForHelp(sub, rest.items)) {
        stdoutWrite(HELP);
        return 0;
    }
    if (state_root.len == 0) {
        std.debug.print("error: no state root; pass --state-dir or set METACODES_HOME\n", .{});
        return 1;
    }
    const cli = Cli{ .arena = arena, .state_root = state_root, .command = command };
    if (std.mem.eql(u8, sub, "add")) return cli.add(rest.items);
    if (std.mem.eql(u8, sub, "probe")) return cli.probe(rest.items);
    if (std.mem.eql(u8, sub, "list")) {
        if (rest.items.len > 0) return unknownArgument(rest.items[0]);
        return cli.list();
    }
    if (std.mem.eql(u8, sub, "remove")) {
        if (rest.items.len != 1) {
            std.debug.print("usage: metacodes providers remove <id>\n", .{});
            return 2;
        }
        return cli.remove(rest.items[0]);
    }
    std.debug.print("error: unknown providers subcommand '{s}'\n{s}", .{ sub, USAGE });
    return 2;
}

pub fn printsOnlyHelp(args: []const []const u8) bool {
    if (args.len == 0) return false;
    return asksForHelp(args[0], args[1..]);
}

fn asksForHelp(sub: []const u8, rest: []const []const u8) bool {
    if (isHelpFlag(sub) or std.mem.eql(u8, sub, "help")) return true;
    for (rest) |arg| if (isHelpFlag(arg)) return true;
    return false;
}

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

// ── what the kernel's provider table takes and answers ───────────────────────

const ChannelRequest = struct { protocol: []const u8, base_url: ?[]const u8 = null };

const ModelRequest = struct {
    id: []const u8,
    display_name: ?[]const u8 = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

const AddRequest = struct {
    id: []const u8,
    replace: bool = false,
    dry_run: bool = false,
    display_name: ?[]const u8 = null,
    subscription_plan: bool = false,
    auth: ?[]const u8 = null,
    key_env: ?[]const u8 = null,
    dialect: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    channels: []const ChannelRequest = &.{},
    models: []const ModelRequest = &.{},
};

const ProbeRequest = struct {
    provider: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    channels: []const ChannelRequest = &.{},
    auth: ?[]const u8 = null,
};

const Auth = struct {
    scheme: []const u8,
    header: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
};

const Channel = struct { id: []const u8, protocol: []const u8, base_url: []const u8 };

const ProbeTarget = struct { protocol: []const u8, base_url: []const u8 };

const Inferred = struct { model: []const u8, dialect: ?[]const u8 = null };

const DryRun = struct {
    existing: bool,
    stored_key: bool,
    auth: Auth,
    probe_target: ?ProbeTarget = null,
    max_models: usize,
    inferred_dialects: []const Inferred = &.{},
};

const Added = struct {
    replaced: bool,
    config_path: []const u8,
    channels: []const Channel,
    models: usize,
    key_error: ?[]const u8 = null,
    key_path: ?[]const u8 = null,
    had_stored_key: bool,
};

const KeyEnv = struct { name: []const u8, kind: []const u8, set: bool };
const Route = struct { protocol: []const u8 };
const ListedChannel = struct { id: []const u8, base_url: []const u8, routes: []const Route };
const ListedName = struct { id: []const u8 };

const KeyShadow = struct { name: []const u8, local: bool };

pub fn keyShadow(env: []const KeyEnv, fallback: anytype) ?KeyShadow {
    for (env) |alias| if (alias.set) return .{ .name = alias.name, .local = false };
    if (fallback) |local| {
        for (env) |alias| if (local.get(alias.name) != null) return .{ .name = alias.name, .local = true };
    }
    return null;
}

pub fn storedKeyShadowNotice(gpa: std.mem.Allocator, id: []const u8, state_root: []const u8, fallback: anytype, buffer: []u8) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const profile = describe(arena.allocator(), id) orelse return "Could not check whether an environment variable overrides the stored key.";
    const shadow = keyShadow(profile.key.env, fallback) orelse return null;
    if (shadow.local) {
        const path = if (state_root.len == 0) ".env" else std.fs.path.join(arena.allocator(), &.{ state_root, state_env.file_name }) catch ".env";
        return std.fmt.bufPrint(buffer, "{s} in {s} is used before the stored key: remove it from that file to use the key you just stored.", .{ shadow.name, path }) catch null;
    }
    return std.fmt.bufPrint(buffer, "{s} is set in your shell and is used before the stored key: unset it to use the key you just stored.", .{shadow.name}) catch null;
}

pub const KeySources = struct {
    id: []const u8,
    display_name: []const u8,
    key: struct { env: []const KeyEnv },
};

pub fn keySources(arena: std.mem.Allocator) ?[]const KeySources {
    const Sources = struct { providers: []const KeySources };
    return switch (answered(Sources, kernel_auth.query(arena, slots.list))) {
        .ok => |listing| listing.providers,
        else => null,
    };
}

const Provider = struct {
    id: []const u8,
    display_name: []const u8,
    custom: bool,
    enabled: bool,
    subscription_plan: bool,
    channels: []const ListedChannel,
    models: []const ListedName,
    key: struct { env: []const KeyEnv, stored_path: ?[]const u8 = null },
};

const Leftover = struct { id: []const u8, key_path: ?[]const u8 = null, login_path: ?[]const u8 = null };

const Listing = struct {
    config_path: []const u8,
    custom_providers_error: ?[]const u8 = null,
    providers: []const Provider,
    leftovers: []const Leftover,
};

const Description = struct { provider: Provider };

const Listed = struct {
    id: []const u8,
    name: ?[]const u8 = null,
    context_window: ?u32 = null,
    max_output_tokens: ?u32 = null,
};

const ProbeResult = struct {
    label: []const u8,
    protocol: []const u8,
    url: ?[]const u8 = null,
    outcome: []const u8,
    status: ?u16 = null,
    cause: ?[]const u8 = null,
    models: []const Listed,
    dropped: usize,
};

const Probed = struct { auth: Auth, key_from: ?[]const u8 = null, results: []const ProbeResult };

const Gone = struct { path: ?[]const u8 = null, removed: bool, left: bool };

const Removed = struct {
    config_path: []const u8,
    config_revision: ?u64 = null,
    definition: bool,
    settings: bool,
    default_forgotten: bool,
    key: Gone,
    login: Gone,
};

const Refusal = sdk.ProviderRefusal;
const Reply = kernel_admin.Client(Refusal).Reply;
const answered = kernel_admin.Client(Refusal).answered;

const slots = struct {
    fn list(api: sdk.Api) sdk.types.JsonQueryFnV1 {
        return api.provider().list();
    }
    fn describe(api: sdk.Api) sdk.types.JsonRequestFnV1 {
        return api.provider().describe();
    }
    fn addCustom(api: sdk.Api) sdk.types.JsonKeyedRequestFnV1 {
        return api.provider().addCustom();
    }
    fn removeCustom(api: sdk.Api) sdk.types.JsonRequestFnV1 {
        return api.provider().removeCustom();
    }
    fn probe(api: sdk.Api) sdk.types.JsonKeyedRequestFnV1 {
        return api.provider().probe();
    }
};

fn addCustom(arena: std.mem.Allocator, request: AddRequest, key: []const u8) Reply(Added) {
    return answered(Added, kernel_auth.callKeyed(arena, slots.addCustom, request, key));
}

fn dryRun(arena: std.mem.Allocator, request: AddRequest) Reply(DryRun) {
    var dry = request;
    dry.dry_run = true;
    return answered(DryRun, kernel_auth.callKeyed(arena, slots.addCustom, dry, ""));
}

fn describe(arena: std.mem.Allocator, id: []const u8) ?Provider {
    return switch (answered(Description, kernel_auth.call(arena, slots.describe, .{ .provider = id }))) {
        .ok => |found| found.provider,
        else => null,
    };
}

// ── the parts of a definition, from arguments or answers ─────────────────────

const Wire = enum { openai_chat, openai_responses, anthropic_messages, gemini_generate_content, bedrock_converse };

const DIALECTS = [_][]const u8{ "openai", "claude", "gemini", "glm", "kimi", "deepseek", "qwen", "minimax", "mistral", "openrouter" };

const ChannelArg = struct { wire: Wire, base_url: ?[]const u8 = null };

const AddArgs = struct {
    id: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    base_url: ?[]const u8 = null,
    channels: std.ArrayList(ChannelArg) = .empty,
    dialect: ?[]const u8 = null,
    key_env: ?[]const u8 = null,
    auth: ?[]const u8 = null,
    models: std.ArrayList([]const u8) = .empty,
    probe: bool = false,
    replace: bool = false,
    subscription_plan: bool = false,
    existing: bool = false,
    pasted_key: ?[]const u8 = null,
    no_key: bool = false,
    key_answered: bool = false,

    fn request(self: *const AddArgs, arena: std.mem.Allocator) error{OutOfMemory}!AddRequest {
        return .{
            .id = self.id.?,
            .replace = self.replace,
            .display_name = self.display_name,
            .subscription_plan = self.subscription_plan,
            .auth = self.auth,
            .key_env = self.key_env,
            .dialect = self.dialect,
            .base_url = self.base_url,
            .channels = try channelRequests(arena, self.channels.items),
        };
    }
};

fn channelRequests(arena: std.mem.Allocator, channels: []const ChannelArg) error{OutOfMemory}![]const ChannelRequest {
    const out = try arena.alloc(ChannelRequest, channels.len);
    for (channels, out) |channel, *slot| slot.* = .{ .protocol = @tagName(channel.wire), .base_url = channel.base_url };
    return out;
}

const WIRE_HELP = [_]struct { wire: Wire, label: []const u8 }{
    .{ .wire = .openai_chat, .label = "OpenAI Chat Completions: most relays, Ollama, vLLM" },
    .{ .wire = .openai_responses, .label = "OpenAI Responses" },
    .{ .wire = .anthropic_messages, .label = "Anthropic Messages" },
    .{ .wire = .gemini_generate_content, .label = "Google Gemini API" },
    .{ .wire = .bedrock_converse, .label = "Amazon Bedrock Converse" },
};

fn parseChannelArg(text: []const u8) ?ChannelArg {
    const split = std.mem.indexOfScalar(u8, text, '=');
    const wire = std.meta.stringToEnum(Wire, if (split) |at| text[0..at] else text) orelse return null;
    return .{ .wire = wire, .base_url = if (split) |at| text[at + 1 ..] else null };
}

fn isDialect(text: []const u8) bool {
    for (DIALECTS) |name| if (std.mem.eql(u8, name, text)) return true;
    return false;
}

fn isAuth(text: []const u8) bool {
    if (std.mem.eql(u8, text, "bearer")) return true;
    const rest = if (std.mem.startsWith(u8, text, "header:")) text["header:".len..] else return false;
    const name = rest[0 .. std.mem.indexOfScalar(u8, rest, ':') orelse rest.len];
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null;
        if (!ok) return false;
    }
    return true;
}

fn authArgument(arena: std.mem.Allocator, auth: Auth) []const u8 {
    if (!std.mem.eql(u8, auth.scheme, "header")) return "bearer";
    const header = auth.header orelse return "bearer";
    if (auth.prefix) |prefix| return std.fmt.allocPrint(arena, "header:{s}:{s}", .{ header, prefix }) catch "bearer";
    return std.fmt.allocPrint(arena, "header:{s}", .{header}) catch "bearer";
}

fn authText(arena: std.mem.Allocator, auth: Auth) []const u8 {
    if (std.mem.eql(u8, auth.scheme, "bearer")) return "bearer token";
    if (std.mem.eql(u8, auth.scheme, "signed")) return "a signed request";
    const header = auth.header orelse return "a header";
    return std.fmt.allocPrint(arena, "{s} header", .{header}) catch "a header";
}

fn keyEnvWhy(arena: std.mem.Allocator, refusal: Refusal) []const u8 {
    const problem = refusal.problem orelse "";
    if (std.mem.eql(u8, problem, "length")) return "a variable name of 1 to 64 characters";
    if (std.mem.eql(u8, problem, "characters")) return "letters, digits and '_', not starting with a digit";
    if (std.mem.eql(u8, problem, "request_address")) return "a name ending in _URL is never read from .env";
    if (std.mem.eql(u8, problem, "reserved")) return "METACODES_* and METASK_* belong to metacodes itself";
    return std.fmt.allocPrint(arena, "{s} already reads it; a key there would go to {s} too. Pick a name of its own, such as {s}", .{
        refusal.provider orelse "another provider", refusal.id orelse "it", refusal.suggestion orelse "MY_PROVIDER_API_KEY",
    }) catch "another provider reads it";
}

fn baseUrlWhy(problem: []const u8) []const u8 {
    if (std.mem.eql(u8, problem, "too_long")) return "longer than any endpoint address needs";
    if (std.mem.eql(u8, problem, "insecure")) return "plain http goes only to this machine (127.0.0.1, localhost, ::1); use https";
    if (std.mem.eql(u8, problem, "credential")) return "it carries a user name or password; give the key with --key-env or `login --provider` instead";
    if (std.mem.eql(u8, problem, "encoded")) return "it carries %-escapes; write the address plainly";
    if (std.mem.eql(u8, problem, "malformed")) return "not an http(s) address with a host";
    return problem;
}

// ── the commands ─────────────────────────────────────────────────────────────

const Cli = struct {
    arena: std.mem.Allocator,
    state_root: []const u8,
    command: []const u8,

    // ── add ──────────────────────────────────────────────────────────────

    fn add(self: Cli, argv: []const []const u8) u8 {
        var args: AddArgs = .{};
        if (argv.len == 0) {
            if (!prompt.interactive()) {
                std.debug.print("error: `providers add` needs <id>, --base-url and --protocol when there is no terminal to ask at\n{s}", .{USAGE});
                return 2;
            }
            return self.addInteractive();
        }
        if (parseAddArgs(self.arena, argv, &args)) |code| return code;
        return self.finishAdd(&args);
    }

    fn finishAdd(self: Cli, args: *AddArgs) u8 {
        const arena = self.arena;
        const id = args.id orelse {
            std.debug.print("error: name the provider: metacodes providers add <id> …\n", .{});
            return 2;
        };
        const base = args.request(arena) catch return outOfMemory();
        const dry = switch (dryRun(arena, base)) {
            .ok => |value| value,
            .refused => |refusal| return self.addRefused(refusal, id),
            .failed => |why| return kernelFailure(why),
        };

        var listed: ?[]const Listed = null;
        if (args.probe) {
            const target = dry.probe_target orelse {
                std.debug.print("error: no channel here has a model listing to ask (bedrock_converse has none); give the models with --model\n", .{});
                return 2;
            };
            if (args.models.items.len == 0 and !prompt.interactive()) {
                std.debug.print("error: --probe without a terminal cannot ask which models to add; name them with --model (`{s} providers probe` lists them)\n", .{self.command});
                return 2;
            }
            const key = self.probeKey(args, id, dry) catch |err| return keyReadFailure(err);
            const target_channels = [_]ChannelRequest{.{ .protocol = target.protocol, .base_url = target.base_url }};
            const request: ProbeRequest = .{
                .provider = if (key != null and key.?.secret == null) id else null,
                .channels = &target_channels,
                .auth = authArgument(arena, dry.auth),
            };
            const secret = if (key) |found| found.secret orelse "" else "";
            const probed = switch (answered(Probed, kernel_auth.callKeyed(arena, slots.probe, request, secret))) {
                .ok => |value| value,
                .refused => |refusal| return kernelFailure(@tagName(refusal.@"error")),
                .failed => |why| return kernelFailure(why),
            };
            const result = probed.results[0];
            if (std.mem.eql(u8, result.outcome, "listed")) {
                listed = result.models;
                std.debug.print("{s} lists {d} model(s).\n", .{ result.url.?, result.models.len + result.dropped });
            } else if (std.mem.eql(u8, result.outcome, "refused")) {
                const url = result.url.?;
                const status = result.status orelse 0;
                if (args.no_key) {
                    std.debug.print("error: {s} answered {d}: it wants a real key (it refused the placeholder `{s}`); nothing was written. Paste its key, or give it with --key-env <VAR>.\n", .{ url, status, no_key_placeholder });
                } else if (key != null) {
                    std.debug.print("error: {s} answered {d}: it refused the key; nothing was written. Check the key, and how it is sent ({s}; --auth changes it).\n", .{ url, status, authText(arena, dry.auth) });
                } else {
                    std.debug.print("error: {s} answered {d}: it wants a key; nothing was written. Give it with --key-env <VAR>, or run this at a terminal to paste it.\n", .{ url, status });
                }
                return 1;
            } else {
                const why = probeFailure(arena, result);
                if (args.models.items.len == 0) {
                    std.debug.print("error: {s}; nothing was written. Name the models with --model instead.\n", .{why});
                    return 1;
                }
                std.debug.print("warning: {s}; the --model ids are written as given\n", .{why});
            }
        }

        var models: std.ArrayList(ModelRequest) = .empty;
        if (args.models.items.len == 0 and listed != null) {
            const picked = pickModels(arena, listed.?, dry.max_models) orelse return 130;
            for (picked) |entry| models.append(arena, draftOf(entry)) catch return outOfMemory();
        }
        for (args.models.items) |model_id| {
            const trimmed = std.mem.trim(u8, model_id, " \t");
            if (trimmed.len == 0) continue;
            const seen = for (models.items) |model| {
                if (std.mem.eql(u8, model.id, trimmed)) break true;
            } else false;
            if (seen) continue;
            const entry = if (listed) |found| findListed(found, trimmed) else null;
            if (listed != null and entry == null) std.debug.print("warning: the endpoint does not list {s}; it is written as given\n", .{trimmed});
            models.append(arena, if (entry) |found| draftOf(found) else .{ .id = trimmed }) catch return outOfMemory();
        }
        if (!dry.existing and models.items.len == 0) {
            std.debug.print("error: name at least one model with --model, or ask the endpoint with --probe\n", .{});
            return 2;
        }
        var request = base;
        request.models = models.items;
        const key: []const u8 = if (args.no_key) no_key_placeholder else if (listed != null) args.pasted_key orelse "" else "";
        const added = switch (addCustom(arena, request, key)) {
            .ok => |value| value,
            .refused => |refusal| return self.addRefused(refusal, id),
            .failed => |why| return kernelFailure(why),
        };

        const verb: []const u8 = if (added.replaced) "Changed" else "Added";
        std.debug.print("{s} {s} in {s}", .{ verb, id, added.config_path });
        if (!added.replaced) std.debug.print(": {d} channel(s), {d} model(s)", .{ added.channels.len, added.models });
        std.debug.print(".\n", .{});
        for (added.channels) |channel| {
            std.debug.print("  {s}  {s}  {s}\n", .{ channel.id, channel.protocol, channel.base_url });
        }

        const key_path = added.key_path orelse "keys/<id>.json";
        var keyless = false;
        if (args.no_key) {
            if (added.key_error) |err| {
                std.debug.print("warning: the placeholder key was not stored ({s}); store `{s}` with `{s} login --provider {s}`\n", .{ err, no_key_placeholder, self.command, id });
                return 1;
            }
            std.debug.print("Stored the placeholder `{s}` as its key in {s}: metacodes sends a key with every request, and a server that needs none ignores it.\n", .{ no_key_placeholder, key_path });
        } else if (args.pasted_key != null) {
            if (listed == null) {
                std.debug.print("The pasted key was not stored: the endpoint did not confirm it. Store it with `{s} login --provider {s}`.\n", .{ self.command, id });
            } else if (added.key_error) |err| {
                std.debug.print("warning: the key was not stored ({s}); store it with `{s} login --provider {s}`\n", .{ err, self.command, id });
                return 1;
            } else {
                std.debug.print("Stored its key in {s}.\n", .{key_path});
            }
        } else if (args.key_env) |name| {
            std.debug.print("Its key is read from {s}: in your shell, or in {s}.\n", .{ name, self.envPath() });
        } else if (!added.replaced and !added.had_stored_key) {
            keyless = true;
            std.debug.print("It has no key yet: `{s} login --provider {s}` stores one (or add --key-env <VAR> with --replace). For a server on this machine that needs none, paste `{s}`.\n", .{ self.command, id, no_key_placeholder });
        }
        std.debug.print("This takes effect at the next start{s}: `{s} --provider {s}`, or choose it in /model. `{s} --check-providers` lists its routes without a request.\n", .{ if (keyless) ", once it has a key" else "", self.command, id, self.command });
        return 0;
    }

    fn addRefused(self: Cli, refusal: Refusal, id: []const u8) u8 {
        const arena = self.arena;
        const path = refusal.path orelse "config.json";
        switch (refusal.@"error") {
            .invalid_id => {
                std.debug.print("error: '{s}' cannot be an id: lowercase letters, digits, '-', '_' and '.', starting with a letter or digit, at most 64\n", .{id});
                return 2;
            },
            .builtin_id => {
                std.debug.print("error: '{s}' is {s}, a provider metacodes ships; a provider of your own needs another id\n", .{ id, refusal.builtin orelse id });
                return 2;
            },
            .config_unreadable => {
                std.debug.print("error: {s} cannot be read ({s}); nothing was written\n", .{ path, refusal.cause orelse "unreadable" });
                return 1;
            },
            .config_invalid => {
                return reportConfigFailure(refusal, self.command);
            },
            .exists => {
                std.debug.print("error: {s} already defines '{s}'. Change it with `{s} providers add {s} --replace …` (its id stays), or remove it first.\n", .{ path, id, self.command, id });
                return 2;
            },
            .not_found => {
                std.debug.print("error: there is no '{s}' in {s} to replace; leave out --replace to add it\n", .{ id, path });
                return 2;
            },
            .nothing_to_replace => {
                std.debug.print("error: --replace changes what you give with it (--display-name, --model, --protocol, …); nothing was given\n", .{});
                return 2;
            },
            .key_env => {
                std.debug.print("error: --key-env {s}: {s}\n", .{ refusal.name orelse "", keyEnvWhy(arena, withId(refusal, id)) });
                return 2;
            },
            .duplicate_protocol => {
                std.debug.print("error: --protocol {s} is given twice\n", .{refusal.protocol orelse ""});
                return 2;
            },
            .missing_address => {
                const wire = refusal.protocol orelse "";
                std.debug.print("error: --protocol {s} needs an address: --base-url <url>, or --protocol {s}=<url>\n", .{ wire, wire });
                return 2;
            },
            .invalid_base_url => {
                std.debug.print("error: {s} cannot be an endpoint: {s}. Nothing was written.\n", .{ refusal.base_url orelse "", baseUrlWhy(refusal.problem orelse "") });
                return 2;
            },
            .missing_protocol => {
                std.debug.print("error: --base-url needs --protocol <wire> to say what it speaks: {s}\n", .{wireNames()});
                return 2;
            },
            .no_channels => {
                std.debug.print("error: give its address and protocol: --base-url <url> --protocol <wire> ({s})\n", .{wireNames()});
                return 2;
            },
            .key_would_move => {
                std.debug.print("error: a key is stored for '{s}' ({s}), and it would now go to {s}. Forget it first with `{s} logout --provider {s}`, then replace the address; nothing was written.\n", .{
                    id, refusal.key_path orelse "keys/<id>.json", refusal.origin orelse "", self.command, id,
                });
                return 2;
            },
            .no_models => {
                std.debug.print("error: name at least one model with --model, or ask the endpoint with --probe\n", .{});
                return 2;
            },
            .definition_unreadable => {
                std.debug.print("error: its definition in {s} cannot be read; nothing was written\n", .{path});
                return 1;
            },
            .rejected => {
                reportRejected(path, refusal);
                return 1;
            },
            .write_failed, .lock_busy, .revision_conflict => {
                return reportConfigFailure(refusal, self.command);
            },
            .too_many_channels => {
                std.debug.print("error: a provider supports at most {d} channels; remove extra --protocol entries\n", .{sdk.protocol.MAX_PROVIDER_CHANNELS});
                return 1;
            },
            .too_many_models => {
                std.debug.print("error: a provider supports at most {d} models; remove extra --model entries or use fewer --probe results\n", .{sdk.protocol.MAX_PROVIDER_MODELS});
                return 2;
            },
            .unknown_provider, .invalid_display_name, .unknown_dialect, .invalid_auth, .unknown_protocol, .not_defined, .not_configured, .config_unavailable, .missing_model, .unknown_model, .invalid_effort, .selection_rejected => return kernelFailure(@tagName(refusal.@"error")),
        }
    }

    fn probeKey(self: Cli, args: *AddArgs, id: []const u8, dry: DryRun) !?ResolvedKey {
        if (args.pasted_key) |key| return .{ .secret = key, .from = "the pasted key" };
        if (args.no_key) return placeholderKey();
        if (args.key_env) |name| {
            if (self.variable(name)) |found| return found;
            std.debug.print("warning: {s} is not set in your shell or in {s}; the probe goes without a key\n", .{ name, self.envPath() });
            return null;
        }
        if (dry.existing) if (describe(self.arena, id)) |profile| if (self.profileKey(profile)) |found| return found;
        if (args.key_answered or !prompt.interactive()) return null;
        var buffer: [MAX_KEY_LEN]u8 = undefined;
        defer std.crypto.secureZero(u8, &buffer);
        const len = prompt.readSecretLine("Paste the API key (it is not shown; Enter if it needs none): ", &buffer) catch |err| {
            std.debug.print("\n", .{});
            return err;
        };
        std.debug.print("\n", .{});
        const key = std.mem.trim(u8, buffer[0..len], " \t\r\n");
        if (key.len == 0) {
            args.no_key = true;
            std.debug.print("No key, then: the placeholder `{s}` stands in for one (a server that needs none ignores it).\n", .{no_key_placeholder});
            return placeholderKey();
        }
        const owned = try self.arena.dupe(u8, key);
        args.pasted_key = owned;
        return .{ .secret = owned, .from = "the pasted key" };
    }

    fn placeholderKey() ResolvedKey {
        return .{ .secret = no_key_placeholder, .from = "the placeholder " ++ no_key_placeholder };
    }

    // ── probe ────────────────────────────────────────────────────────────

    fn probe(self: Cli, argv: []const []const u8) u8 {
        const arena = self.arena;
        var id: ?[]const u8 = null;
        var base_url: ?[]const u8 = null;
        var channel_args: std.ArrayList(ChannelArg) = .empty;
        var auth: ?[]const u8 = null;
        var key_env: ?[]const u8 = null;
        var key_from_stdin = false;
        var index: usize = 0;
        while (index < argv.len) : (index += 1) {
            const arg = argv[index];
            if (std.mem.eql(u8, arg, "--base-url")) {
                base_url = valueOf(argv, &index) orelse return missingValue(arg);
            } else if (std.mem.eql(u8, arg, "--protocol")) {
                const value = valueOf(argv, &index) orelse return missingValue(arg);
                channel_args.append(arena, parseChannelArg(value) orelse return unknownWire(value)) catch return outOfMemory();
            } else if (std.mem.eql(u8, arg, "--auth")) {
                const value = valueOf(argv, &index) orelse return missingValue(arg);
                if (!isAuth(value)) return badAuth(value);
                auth = value;
            } else if (std.mem.eql(u8, arg, "--key-env")) {
                key_env = valueOf(argv, &index) orelse return missingValue(arg);
            } else if (std.mem.eql(u8, arg, "--api-key-stdin")) {
                key_from_stdin = true;
            } else if (std.mem.startsWith(u8, arg, "-")) {
                return unknownArgument(arg);
            } else if (id == null) {
                id = arg;
            } else return unknownArgument(arg);
        }
        if (key_env != null and key_from_stdin) {
            std.debug.print("error: give the key with --key-env or --api-key-stdin, not both\n", .{});
            return 2;
        }

        var key: ?ResolvedKey = null;
        if (key_from_stdin) {
            var buffer: [MAX_KEY_LEN]u8 = undefined;
            defer std.crypto.secureZero(u8, &buffer);
            const len = prompt.readLine(&buffer) catch {
                std.debug.print("error: the key could not be read from stdin\n", .{});
                return 1;
            };
            const trimmed = std.mem.trim(u8, buffer[0..len], " \t\r\n");
            if (trimmed.len == 0) {
                std.debug.print("error: stdin held no key\n", .{});
                return 2;
            }
            key = .{ .secret = arena.dupe(u8, trimmed) catch return outOfMemory(), .from = "the key from stdin" };
        } else if (key_env) |name| {
            key = self.variable(name) orelse {
                std.debug.print("error: {s} is not set in your shell or in {s}\n", .{ name, self.envPath() });
                return 2;
            };
        }

        var request: ProbeRequest = .{ .auth = auth };
        if (id) |name| {
            if (base_url != null or channel_args.items.len > 0) {
                std.debug.print("error: probe either a provider by id or an address with --base-url and --protocol, not both\n", .{});
                return 2;
            }
            request.provider = name;
            if (key == null) {
                const profile = describe(arena, name) orelse return self.unknownProvider(name);
                key = self.profileKey(profile);
            }
        } else {
            if (channel_args.items.len == 0 or (base_url == null and channel_args.items[0].base_url == null)) {
                std.debug.print("error: probe <id>, or --base-url <url> --protocol <wire> ({s})\n", .{wireNames()});
                return 2;
            }
            request.base_url = base_url;
            request.channels = channelRequests(arena, channel_args.items) catch return outOfMemory();
        }

        const secret = if (key) |found| found.secret orelse "" else "";
        const probed = switch (answered(Probed, kernel_auth.callKeyed(arena, slots.probe, request, secret))) {
            .ok => |value| value,
            .refused => |refusal| return self.probeRefused(refusal),
            .failed => |why| return kernelFailure(why),
        };

        var out: std.Io.Writer.Allocating = .init(arena);
        var any_listed = false;
        for (probed.results) |result| {
            const url = result.url orelse {
                out.writer.print("{s}: {s} has no model listing to ask\n", .{ result.label, result.protocol }) catch {};
                continue;
            };
            if (std.mem.eql(u8, result.outcome, "listed")) {
                any_listed = true;
                out.writer.print("{s}: GET {s} lists {d} model(s)\n", .{ result.label, url, result.models.len + result.dropped }) catch {};
                writeListing(&out.writer, result.models, result.dropped);
            } else if (std.mem.eql(u8, result.outcome, "refused")) {
                out.writer.print("{s}: GET {s} answered {d}: {s}\n", .{
                    result.label,
                    url,
                    result.status orelse 0,
                    if (key != null) "the key was refused" else "it wants a key (--key-env <VAR>, --api-key-stdin, or `login --provider <id>`)",
                }) catch {};
            } else out.writer.print("{s}: {s}\n", .{ result.label, probeFailure(arena, result) }) catch {};
        }
        if (key) |found| out.writer.print("Asked with {s}, sent as a {s}.\n", .{ found.from, authText(arena, probed.auth) }) catch {} else out.writer.print("Asked without a key.\n", .{}) catch {};
        out.writer.print("Nothing was stored. A listing is a convenience: a model it leaves out still works when added with --model.\n", .{}) catch {};
        stdoutWrite(out.written());
        return if (any_listed) 0 else 1;
    }

    fn probeRefused(self: Cli, refusal: Refusal) u8 {
        switch (refusal.@"error") {
            .builtin_id => {
                std.debug.print("error: {s} is a provider metacodes ships, and its models come with it (see /model); probe asks the providers you added\n", .{refusal.builtin orelse ""});
                return 2;
            },
            .unknown_provider => {
                return self.unknownProvider(refusal.provider orelse "");
            },
            .missing_address => {
                std.debug.print("error: --protocol {s} needs an address\n", .{refusal.protocol orelse ""});
                return 2;
            },
            .invalid_base_url => {
                std.debug.print("error: {s} cannot be an endpoint: {s}\n", .{ refusal.base_url orelse "", baseUrlWhy(refusal.problem orelse "") });
                return 2;
            },
            .revision_conflict, .lock_busy, .write_failed, .config_unreadable, .invalid_id, .no_models, .definition_unreadable, .rejected, .config_invalid, .exists, .not_found, .nothing_to_replace, .invalid_display_name, .unknown_dialect, .invalid_auth, .key_env, .unknown_protocol, .duplicate_protocol, .missing_protocol, .no_channels, .too_many_channels, .key_would_move, .too_many_models, .not_defined, .not_configured, .config_unavailable, .missing_model, .unknown_model, .invalid_effort, .selection_rejected => {
                return kernelFailure(@tagName(refusal.@"error"));
            },
        }
    }

    fn unknownProvider(self: Cli, name: []const u8) u8 {
        std.debug.print("error: no provider '{s}' is configured. `{s} providers list` shows them; `{s} --check-providers` says why one does not load.\n", .{ name, self.command, self.command });
        return 1;
    }

    // ── list ─────────────────────────────────────────────────────────────

    fn list(self: Cli) u8 {
        const listing = switch (answered(Listing, kernel_auth.query(self.arena, slots.list))) {
            .ok => |value| value,
            .refused => |refusal| {
                switch (refusal.@"error") {
                    .config_unreadable => {
                        std.debug.print("error: {s} cannot be read ({s})\n", .{ refusal.path orelse "config.json", refusal.cause orelse "unreadable" });
                        return 1;
                    },
                    .revision_conflict, .lock_busy, .write_failed, .unknown_provider, .invalid_id, .builtin_id, .no_models, .definition_unreadable, .rejected, .config_invalid, .exists, .not_found, .nothing_to_replace, .invalid_display_name, .unknown_dialect, .invalid_auth, .key_env, .unknown_protocol, .duplicate_protocol, .missing_address, .invalid_base_url, .missing_protocol, .no_channels, .too_many_channels, .key_would_move, .too_many_models, .not_defined, .not_configured, .config_unavailable, .missing_model, .unknown_model, .invalid_effort, .selection_rejected => {
                        return kernelFailure(@tagName(refusal.@"error"));
                    },
                }
            },
            .failed => |why| return kernelFailure(why),
        };
        if (listing.custom_providers_error) |err| {
            std.debug.print("custom_providers in {s} does not load ({s}): `{s} --check-providers` says more.\n", .{ listing.config_path, err, self.command });
            return 1;
        }

        var out: std.Io.Writer.Allocating = .init(self.arena);
        const w = &out.writer;
        var count: usize = 0;
        for (listing.providers) |provider| {
            if (!provider.custom) continue;
            count += 1;
            w.print("{s}", .{provider.id}) catch {};
            if (!std.mem.eql(u8, provider.display_name, provider.id)) w.print("  {s}", .{provider.display_name}) catch {};
            if (provider.subscription_plan) w.print("  (subscription plan)", .{}) catch {};
            if (!provider.enabled) w.print("  (disabled)", .{}) catch {};
            w.print("\n", .{}) catch {};
            for (provider.channels) |channel| {
                const protocol = if (channel.routes.len > 0) channel.routes[0].protocol else "";
                w.print("  {s}  {s}  {s}\n", .{ channel.id, protocol, channel.base_url }) catch {};
            }
            w.print("  models:", .{}) catch {};
            for (provider.models, 0..) |model, i| {
                if (i == 12) {
                    w.print(" … ({d} in all)", .{provider.models.len}) catch {};
                    break;
                }
                w.print("{s} {s}", .{ if (i == 0) "" else ",", model.id }) catch {};
            }
            w.print("\n  key:    {s}\n", .{self.keyDescription(provider)}) catch {};
        }
        if (count == 0) {
            w.print("No providers of your own in {s}. Add one: {s} providers add <id> --base-url <url> --protocol <wire> --model <model>\n", .{ listing.config_path, self.command }) catch {};
        } else {
            w.print("{d} provider(s) of your own in {s}. A change applies at the next start; `{s} --check-providers` lists every route.\n", .{ count, listing.config_path, self.command }) catch {};
        }
        writeLeftovers(w, listing.leftovers, self.command);
        stdoutWrite(out.written());
        return 0;
    }

    fn keyDescription(self: Cli, provider: Provider) []const u8 {
        const arena = self.arena;
        var parts: std.ArrayList(u8) = .empty;
        var used = false;
        for (provider.key.env) |alias| {
            const where: []const u8 = if (alias.set)
                "set in the shell"
            else if (self.fileVariable(alias.name) != null)
                std.fmt.allocPrint(arena, "set in {s}", .{self.envPath()}) catch "set in .env"
            else
                "not set";
            const set = !std.mem.eql(u8, where, "not set");
            parts.print(arena, "{s}{s} ({s}{s})", .{ if (parts.items.len > 0) "; " else "", alias.name, where, if (set and !used) ", used" else "" }) catch {};
            if (set) used = true;
        }
        if (provider.key.stored_path) |path| {
            parts.print(arena, "{s}stored in {s}{s}", .{ if (parts.items.len > 0) "; " else "", path, if (used) " (not used while a variable is set)" else ", used" }) catch {};
            used = true;
        }
        if (parts.items.len == 0) return std.fmt.allocPrint(arena, "none (`{s} login --provider {s}` stores one; for a server that needs none, paste `{s}`)", .{ self.command, provider.id, no_key_placeholder }) catch "none";
        return parts.items;
    }

    // ── remove ───────────────────────────────────────────────────────────

    fn remove(self: Cli, id: []const u8) u8 {
        const removed = switch (answered(Removed, kernel_auth.call(self.arena, slots.removeCustom, .{ .provider = id }))) {
            .ok => |value| value,
            .refused => |refusal| {
                switch (refusal.@"error") {
                    .invalid_id => {
                        std.debug.print("error: '{s}' is not a provider id\n", .{id});
                        return 2;
                    },
                    .builtin_id => {
                        std.debug.print("error: {s} is a provider metacodes ships and cannot be removed. `{s} logout --provider {s}` forgets its key.\n", .{ refusal.builtin orelse id, self.command, id });
                        return 2;
                    },
                    .not_configured => {
                        std.debug.print("No provider '{s}' is configured here; nothing to remove.\n", .{id});
                    },
                    .rejected => {
                        std.debug.print("error: the configuration was not written: without '{s}' part of it would not load. `{s} --check-providers` shows the file as it is now.\n", .{ id, self.command });
                    },
                    .lock_busy, .revision_conflict, .write_failed => {
                        return reportConfigFailure(refusal, self.command);
                    },
                    .config_unreadable, .unknown_provider, .no_models, .definition_unreadable, .config_invalid, .exists, .not_found, .nothing_to_replace, .invalid_display_name, .unknown_dialect, .invalid_auth, .key_env, .unknown_protocol, .duplicate_protocol, .missing_address, .invalid_base_url, .missing_protocol, .no_channels, .too_many_channels, .key_would_move, .too_many_models, .not_defined, .config_unavailable, .missing_model, .unknown_model, .invalid_effort, .selection_rejected => {
                        std.debug.print("error: nothing was removed (ConfigUnavailable)\n", .{});
                    },
                }
                return 1;
            },
            .failed => |why| {
                std.debug.print("error: nothing was removed ({s})\n", .{why});
                return 1;
            },
        };
        const key_path = removed.key.path orelse "keys/<id>.json";
        if (removed.definition) std.debug.print("Removed {s} from {s}.\n", .{ id, removed.config_path });
        if (removed.settings) std.debug.print("Removed its settings (providers.{s}).\n", .{id});
        if (removed.default_forgotten) std.debug.print("Forgot the default model, which was one of its.\n", .{});
        if (removed.key.removed) std.debug.print("Removed its stored key ({s}).\n", .{key_path});
        if (removed.key.left) std.debug.print("warning: its stored key could not be removed: {s}\n", .{key_path});
        if (removed.login.removed) std.debug.print("Removed its stored login (oauth/{s}.json); it was not revoked at the server.\n", .{id});
        if (removed.login.left) std.debug.print("warning: its stored login (oauth/{s}.json) could not be removed\n", .{id});
        std.debug.print("This takes effect at the next start; a session running now keeps it until then.\n", .{});
        return if (removed.key.left or removed.login.left) 1 else 0;
    }

    // ── interactive add ──────────────────────────────────────────────────

    fn addInteractive(self: Cli) u8 {
        const arena = self.arena;
        var args: AddArgs = .{};
        std.debug.print("A provider of your own: a relay, a gateway, a server on this machine. Nothing is written until the end; Ctrl+C stops.\n\n", .{});
        while (true) {
            const answer = ask(arena, "Id (lowercase, e.g. my-relay): ") orelse return 130;
            if (answer.len == 0) continue;
            switch (dryRun(arena, .{ .id = answer })) {
                .refused => |refusal| {
                    switch (refusal.@"error") {
                        .invalid_id => {
                            std.debug.print("  lowercase letters, digits, '-', '_' and '.', starting with a letter or digit\n", .{});
                            continue;
                        },
                        .builtin_id => {
                            std.debug.print("  that is {s}, which metacodes ships; pick another\n", .{refusal.builtin orelse answer});
                            continue;
                        },
                        .exists => {
                            args.existing = true;
                        },
                        .revision_conflict, .lock_busy, .write_failed, .config_unreadable, .unknown_provider, .no_models, .definition_unreadable, .rejected, .config_invalid, .not_found, .nothing_to_replace, .invalid_display_name, .unknown_dialect, .invalid_auth, .key_env, .unknown_protocol, .duplicate_protocol, .missing_address, .invalid_base_url, .missing_protocol, .no_channels, .too_many_channels, .key_would_move, .too_many_models, .not_defined, .not_configured, .config_unavailable, .missing_model, .unknown_model, .invalid_effort, .selection_rejected => {
                            args.existing = false;
                        },
                    }
                },
                else => {},
            }
            args.id = answer;
            break;
        }
        const id = args.id.?;
        const name = ask(arena, std.fmt.allocPrint(arena, "Display name (Enter: {s}): ", .{id}) catch return outOfMemory()) orelse return 130;
        if (name.len > 0) args.display_name = name;
        while (true) {
            const answer = ask(arena, "Base URL (https://…, or http://127.0.0.1:<port>/… on this machine): ") orelse return 130;
            if (answer.len == 0) continue;
            const channels = [_]ChannelRequest{.{ .protocol = "openai_chat", .base_url = answer }};
            if (self.refusedWhy(&args, &channels, null, .invalid_base_url)) |refusal| {
                std.debug.print("  {s}\n", .{baseUrlWhy(refusal.problem orelse "")});
                continue;
            }
            args.base_url = answer;
            break;
        }
        std.debug.print("Protocol:\n", .{});
        for (WIRE_HELP, 1..) |entry, n| std.debug.print("  {d}. {s:<24} {s}\n", .{ n, @tagName(entry.wire), entry.label });
        while (args.channels.items.len == 0) {
            const answer = ask(arena, "Choose (several: 1,3): ") orelse return 130;
            var parts = std.mem.tokenizeAny(u8, answer, ", ");
            var ok = true;
            while (parts.next()) |part| {
                const n = std.fmt.parseInt(usize, part, 10) catch 0;
                if (n < 1 or n > WIRE_HELP.len) {
                    ok = false;
                    break;
                }
                const wire = WIRE_HELP[n - 1].wire;
                const seen = for (args.channels.items) |channel| {
                    if (channel.wire == wire) break true;
                } else false;
                if (!seen) args.channels.append(arena, .{ .wire = wire }) catch return outOfMemory();
            }
            if (!ok) args.channels.clearRetainingCapacity();
        }
        std.debug.print("Key:\n  1. paste it now (stored in {s}/keys/{s}.json)\n  2. read it from a variable (in your shell, or in {s})\n  3. none (a server on this machine that needs none; the placeholder `{s}` is stored in its place)\n", .{ self.state_root, id, self.envPath(), no_key_placeholder });
        var key_choice: usize = 0;
        while (key_choice == 0) {
            const answer = ask(arena, "Choose [1-3]: ") orelse return 130;
            key_choice = std.fmt.parseInt(usize, answer, 10) catch 0;
            if (key_choice > 3) key_choice = 0;
        }
        switch (key_choice) {
            1 => {
                var buffer: [MAX_KEY_LEN]u8 = undefined;
                defer std.crypto.secureZero(u8, &buffer);
                const len = prompt.readSecretLine("Paste the API key (it is not shown) and press Enter: ", &buffer) catch |err| {
                    std.debug.print("\n", .{});
                    return keyReadFailure(err);
                };
                std.debug.print("\n", .{});
                const key = std.mem.trim(u8, buffer[0..len], " \t\r\n");
                if (key.len > 0) args.pasted_key = arena.dupe(u8, key) catch return outOfMemory();
            },
            2 => while (true) {
                const suggested = suggestedKeyEnv(arena, id);
                const answer = ask(arena, std.fmt.allocPrint(arena, "Variable name (Enter: {s}): ", .{suggested}) catch return outOfMemory()) orelse return 130;
                const chosen = if (answer.len == 0) suggested else answer;
                if (self.refusedWhy(&args, &.{}, chosen, .key_env)) |refusal| {
                    std.debug.print("  {s}\n", .{keyEnvWhy(arena, withId(refusal, id))});
                    continue;
                }
                args.key_env = chosen;
                break;
            },
            else => args.no_key = true,
        }
        args.key_answered = true;
        const probe_answer = ask(arena, "Ask the endpoint which models it serves? [Y/n]: ") orelse return 130;
        args.probe = probe_answer.len == 0 or std.ascii.toLower(probe_answer[0]) == 'y';
        if (!args.probe or args.channels.items[0].wire == .bedrock_converse) {
            args.probe = false;
            while (args.models.items.len == 0) {
                const answer = ask(arena, "Model ids, separated by commas: ") orelse return 130;
                var parts = std.mem.tokenizeAny(u8, answer, ", ");
                while (parts.next()) |part| args.models.append(arena, part) catch return outOfMemory();
            }
            const inferred = self.inferredDialects(&args) catch return outOfMemory();
            std.debug.print("Dialect (whose models they are), inferred from the names:", .{});
            for (args.models.items) |model| {
                std.debug.print(" {s} → {s};", .{ model, dialectOf(inferred, model) orelse "the protocol's own" });
            }
            std.debug.print("\n", .{});
            while (true) {
                const answer = ask(arena, "Enter keeps that, or name one for all (openai, claude, gemini, glm, kimi, deepseek, qwen, minimax, mistral, openrouter): ") orelse return 130;
                if (answer.len == 0) break;
                if (!isDialect(answer)) {
                    std.debug.print("  not one of those\n", .{});
                    continue;
                }
                args.dialect = answer;
                break;
            }
        }
        return self.finishAdd(&args);
    }

    fn refusedWhy(self: Cli, args: *const AddArgs, channels: []const ChannelRequest, key_env: ?[]const u8, kind: sdk.ProviderRefusalKind) ?Refusal {
        const request: AddRequest = .{ .id = args.id.?, .replace = args.existing, .channels = channels, .key_env = key_env };
        return switch (dryRun(self.arena, request)) {
            .refused => |refusal| if (refusal.@"error" == kind) refusal else null,
            else => null,
        };
    }

    fn inferredDialects(self: Cli, args: *const AddArgs) error{OutOfMemory}![]const Inferred {
        var request = try args.request(self.arena);
        request.replace = args.existing;
        const models = try self.arena.alloc(ModelRequest, args.models.items.len);
        for (args.models.items, models) |model, *slot| slot.* = .{ .id = model };
        request.models = models;
        return switch (dryRun(self.arena, request)) {
            .ok => |dry| dry.inferred_dialects,
            else => &.{},
        };
    }

    // ── keys ─────────────────────────────────────────────────────────────

    fn profileKey(self: Cli, provider: Provider) ?ResolvedKey {
        for (provider.key.env) |alias| {
            if (!std.mem.eql(u8, alias.kind, "api_key")) continue;
            if (self.variable(alias.name)) |found| return found;
        }
        const path = provider.key.stored_path orelse return null;
        return .{ .secret = null, .from = std.fmt.allocPrint(self.arena, "the key stored in {s}", .{path}) catch "the stored key" };
    }

    fn variable(self: Cli, name: []const u8) ?ResolvedKey {
        if (processEnv(self.arena, name)) |value| return .{ .secret = value, .from = std.fmt.allocPrint(self.arena, "{s} from the shell", .{name}) catch name };
        if (self.fileVariable(name)) |value| return .{ .secret = value, .from = std.fmt.allocPrint(self.arena, "{s} from {s}", .{ name, self.envPath() }) catch name };
        return null;
    }

    fn fileVariable(self: Cli, name: []const u8) ?[]const u8 {
        const keys = [_]state_env.Allowlist.Key{.{ .name = name, .provider = "custom" }};
        var loaded = state_env.load(self.arena, self.state_root, .{ .keys = &keys }) catch return null;
        defer loaded.deinit();
        const value = loaded.get(name) orelse return null;
        if (value.len == 0) return null;
        return self.arena.dupe(u8, value) catch null;
    }

    fn envPath(self: Cli) []const u8 {
        return std.fs.path.join(self.arena, &.{ self.state_root, state_env.file_name }) catch ".env";
    }
};

fn withId(refusal: Refusal, id: []const u8) Refusal {
    var named = refusal;
    named.id = id;
    return named;
}

fn reportConfigFailure(refusal: Refusal, command: []const u8) u8 {
    const kind: kernel_admin.ConfigFailure = switch (refusal.@"error") {
        .lock_busy => .lock_busy,
        .revision_conflict => .revision_conflict,
        .config_invalid => .config_invalid,
        else => .write_failed,
    };
    return kernel_admin.reportProviderConfigFailure(kind, refusal.path orelse "config.json", refusal.cause, command);
}

fn reportRejected(path: []const u8, refusal: Refusal) void {
    const stage = refusal.stage orelse {
        std.debug.print("error: {s} was not written: the result did not check out\n", .{path});
        return;
    };
    const cause = refusal.cause orelse "Rejected";
    std.debug.print("error: {s} was not written: with this change its {s} would not load ({s}{s}). `metacodes --check-providers` shows the file as it is now.\n", .{
        path,
        stage,
        cause,
        if (std.mem.eql(u8, cause, "DuplicateProviderId")) ": another provider has that id" else "",
    });
}

fn dialectOf(inferred: []const Inferred, model: []const u8) ?[]const u8 {
    for (inferred) |entry| if (std.mem.eql(u8, entry.model, model)) return entry.dialect;
    return null;
}

fn suggestedKeyEnv(arena: std.mem.Allocator, id: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (id) |c| out.append(arena, if (std.ascii.isAlphanumeric(c)) std.ascii.toUpper(c) else '_') catch return "MY_PROVIDER_API_KEY";
    out.appendSlice(arena, "_API_KEY") catch return "MY_PROVIDER_API_KEY";
    return out.items;
}

pub const Removal = struct {
    definition: bool = false,
    settings: bool = false,
    default_forgotten: bool = false,
    key: bool = false,
    key_left: bool = false,
    login: bool = false,
    login_left: bool = false,
};

pub const RemoveError = error{ NotConfigured, Rejected, ConfigUnavailable, RuntimeNotStarted, OutOfMemory, LockBusy, RevisionConflict, WriteFailed };

fn removeDefinition(arena: std.mem.Allocator, id: Slug) RemoveError!?Removed {
    return switch (answered(Removed, kernel_auth.call(arena, slots.removeCustom, .{ .provider = id.slice(), .require_definition = true }))) {
        .ok => |removed| removed,
        .refused => |refusal| switch (refusal.@"error") {
            .not_defined => null,
            .builtin_id => null,
            .not_configured => error.NotConfigured,
            .rejected => error.Rejected,
            .lock_busy => error.LockBusy,
            .revision_conflict => error.RevisionConflict,
            .write_failed => error.WriteFailed,
            .config_unreadable, .unknown_provider, .invalid_id, .no_models, .definition_unreadable, .config_invalid, .exists, .not_found, .nothing_to_replace, .invalid_display_name, .unknown_dialect, .invalid_auth, .key_env, .unknown_protocol, .duplicate_protocol, .missing_address, .invalid_base_url, .missing_protocol, .no_channels, .too_many_channels, .key_would_move, .too_many_models, .config_unavailable, .missing_model, .unknown_model, .invalid_effort, .selection_rejected => error.ConfigUnavailable,
        },
        .failed => |why| if (std.mem.eql(u8, why, "RuntimeNotStarted"))
            error.RuntimeNotStarted
        else if (std.mem.eql(u8, why, "OutOfMemory"))
            error.OutOfMemory
        else
            error.ConfigUnavailable,
    };
}

/// `/providers remove <id>`. A built-in provider loses its settings
/// (`providers.<id>`). One the user defined goes the way `metacodes
/// providers remove` takes it: its definition, settings, stored key and
/// login, and a default on one of its models — so it does not come back at
/// the next start. Its routes stay in this session's catalog until then: the
/// host reads definitions once, when it starts.
pub fn removeFromSession(app: *App, id: Slug) !Removal {
    var arena_state = std.heap.ArenaAllocator.init(app.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const removed = try removeDefinition(arena, id) orelse {
        try app.removeProviderSettings(id);
        return .{ .settings = true };
    };
    if (removed.config_revision) |revision| try app.reapplyProviderConfigurationAt(revision);
    if (removed.default_forgotten) (try app.providerHost()).kernel.forgetGlobalSelection();
    return .{
        .definition = removed.definition,
        .settings = removed.settings,
        .default_forgotten = removed.default_forgotten,
        .key = removed.key.removed,
        .key_left = removed.key.left,
        .login = removed.login.removed,
        .login_left = removed.login.left,
    };
}

pub fn logoutLeftover(gpa: std.mem.Allocator, state_root: []const u8, name: []const u8) u8 {
    _ = state_root;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const forgotten = switch (answered(Removed, kernel_auth.call(arena, slots.removeCustom, .{ .provider = name, .credentials_only = true }))) {
        .ok => |value| value,
        .refused => return unknownProviderName(name),
        .failed => |why| {
            std.debug.print("error: {s}\n", .{why});
            return 1;
        },
    };
    const key_path = forgotten.key.path orelse "";
    const login_path = forgotten.login.path orelse "";
    if (forgotten.key.removed) std.debug.print("Removed the stored key for {s} ({s}).\n", .{ name, key_path });
    if (forgotten.key.left) std.debug.print("warning: the stored key for {s} could not be removed: {s}\n", .{ name, key_path });
    if (forgotten.login.removed) std.debug.print("Removed the stored login for {s} ({s}); {s} is not defined here, so it was not revoked at the server.\n", .{ name, login_path, name });
    if (forgotten.login.left) std.debug.print("warning: the stored login for {s} could not be removed: {s}\n", .{ name, login_path });
    return if (forgotten.key.left or forgotten.login.left) 1 else 0;
}

fn unknownProviderName(name: []const u8) u8 {
    std.debug.print("error: unknown provider '{s}'\n", .{name});
    return 2;
}

fn writeLeftovers(w: *std.Io.Writer, left: []const Leftover, command: []const u8) void {
    for (left) |entry| {
        w.print("{s}  (no definition left)\n", .{entry.id}) catch {};
        if (entry.key_path) |path| w.print("  key:    stored in {s}\n", .{path}) catch {};
        if (entry.login_path) |path| w.print("  login:  stored in {s}\n", .{path}) catch {};
    }
    if (left.len > 0) w.print("{d} id(s) with only a stored key or login left; `{s} providers remove <id>` removes it.\n", .{ left.len, command }) catch {};
}

const ResolvedKey = struct {
    secret: ?[]const u8,
    from: []const u8,
};

fn processEnv(arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const name_z = arena.dupeZ(u8, name) catch return null;
    const raw = std.c.getenv(name_z) orelse return null;
    const value = std.mem.span(raw);
    if (value.len == 0) return null;
    return value;
}

fn draftOf(entry: Listed) ModelRequest {
    return .{
        .id = entry.id,
        .display_name = entry.name,
        .context_window = entry.context_window,
        .max_output_tokens = entry.max_output_tokens,
    };
}

fn findListed(models: []const Listed, id: []const u8) ?Listed {
    for (models) |entry| if (std.mem.eql(u8, entry.id, id)) return entry;
    return null;
}

fn probeFailure(arena: std.mem.Allocator, result: ProbeResult) []const u8 {
    const url = result.url orelse return "this protocol has no model listing to ask";
    const status = result.status orelse 0;
    const cause = result.cause orelse "";
    if (std.mem.eql(u8, result.outcome, "refused") or (std.mem.eql(u8, result.outcome, "status") and (status < 300 or status >= 400)))
        return std.fmt.allocPrint(arena, "{s} answered {d}", .{ url, status }) catch "failed";
    if (std.mem.eql(u8, result.outcome, "status"))
        return std.fmt.allocPrint(arena, "{s} answered {d}, a redirect, which is not followed with a key", .{ url, status }) catch "redirected";
    if (std.mem.eql(u8, result.outcome, "unreadable")) {
        const how: []const u8 = if (std.mem.eql(u8, cause, "NotJson"))
            "not with JSON"
        else if (std.mem.eql(u8, cause, "NotAListing"))
            "with neither a \"data\" array nor a \"models\" object"
        else
            "with more than could be read";
        return std.fmt.allocPrint(arena, "{s} answered, but {s}", .{ url, how }) catch "unreadable";
    }
    if (std.mem.eql(u8, result.outcome, "failed"))
        return std.fmt.allocPrint(arena, "{s} could not be reached ({s})", .{ url, cause }) catch "unreachable";
    return "";
}

fn writeListing(w: *std.Io.Writer, models: []const Listed, dropped: usize) void {
    var widest: usize = 0;
    for (models[0..@min(models.len, MAX_PRINTED_MODELS)]) |entry| widest = @max(widest, entry.id.len);
    for (models, 0..) |entry, i| {
        if (i == MAX_PRINTED_MODELS) {
            w.print("  … and {d} more\n", .{models.len - MAX_PRINTED_MODELS}) catch {};
            break;
        }
        w.print("  {s}", .{entry.id}) catch {};
        for (entry.id.len..widest) |_| w.writeByte(' ') catch {};
        if (entry.name) |name| w.print("  {s}", .{name}) catch {};
        if (entry.context_window) |window| w.print("  ctx {d}", .{window}) catch {};
        if (entry.max_output_tokens) |tokens| w.print("  out {d}", .{tokens}) catch {};
        w.print("\n", .{}) catch {};
    }
    if (dropped > 0) w.print("  … and {d} more past what is read\n", .{dropped}) catch {};
}

fn pickModels(arena: std.mem.Allocator, models: []const Listed, max_models: usize) ?[]const Listed {
    if (models.len == 0) {
        std.debug.print("The endpoint lists no models.\n", .{});
        return null;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    for (models, 1..) |entry, n| {
        if (n > MAX_PRINTED_MODELS) break;
        out.writer.print("  {d:>3}. {s}", .{ n, entry.id }) catch {};
        if (entry.name) |name| out.writer.print("  {s}", .{name}) catch {};
        if (entry.context_window) |window| out.writer.print("  ctx {d}", .{window}) catch {};
        out.writer.print("\n", .{}) catch {};
    }
    std.debug.print("{s}", .{out.written()});
    const all_fit = models.len <= max_models;
    while (true) {
        const question = if (all_fit)
            std.fmt.allocPrint(arena, "Add which? Numbers and ranges (1,3,5-7), or Enter for all {d}: ", .{models.len}) catch return null
        else
            std.fmt.allocPrint(arena, "Add which? Numbers and ranges (1,3,5-7), at most {d}: ", .{max_models}) catch return null;
        const answer = ask(arena, question) orelse return null;
        if (answer.len == 0) {
            if (all_fit) return models;
            continue;
        }
        if (selection(arena, answer, models)) |picked| {
            if (picked.len > 0 and picked.len <= max_models) return picked;
        }
        std.debug.print("  numbers from 1 to {d}, such as 1,3,5-7\n", .{models.len});
    }
}

fn selection(arena: std.mem.Allocator, text: []const u8, models: []const Listed) ?[]const Listed {
    var picked: std.ArrayList(Listed) = .empty;
    var taken = std.DynamicBitSetUnmanaged.initEmpty(arena, models.len) catch return null;
    var parts = std.mem.tokenizeAny(u8, text, ", ");
    while (parts.next()) |part| {
        const dash = std.mem.indexOfScalar(u8, part, '-');
        const first = std.fmt.parseInt(usize, if (dash) |at| part[0..at] else part, 10) catch return null;
        const last = if (dash) |at| std.fmt.parseInt(usize, part[at + 1 ..], 10) catch return null else first;
        if (first < 1 or last > models.len or first > last) return null;
        for (first..last + 1) |n| {
            if (taken.isSet(n - 1)) continue;
            taken.set(n - 1);
            picked.append(arena, models[n - 1]) catch return null;
        }
    }
    return picked.items;
}

fn ask(arena: std.mem.Allocator, question: []const u8) ?[]const u8 {
    std.debug.print("{s}", .{question});
    var buffer: [1024]u8 = undefined;
    const len = prompt.readLine(&buffer) catch return null;
    if (len == 0 and !prompt.interactive()) return null;
    return arena.dupe(u8, std.mem.trim(u8, buffer[0..len], " \t\r\n")) catch null;
}

// ── arguments ────────────────────────────────────────────────────────────────

fn parseAddArgs(arena: std.mem.Allocator, argv: []const []const u8, args: *AddArgs) ?u8 {
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--base-url")) {
            args.base_url = valueOf(argv, &index) orelse return missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--protocol")) {
            const value = valueOf(argv, &index) orelse return missingValue(arg);
            const channel = parseChannelArg(value) orelse return unknownWire(value);
            args.channels.append(arena, channel) catch return outOfMemory();
        } else if (std.mem.eql(u8, arg, "--model")) {
            const value = valueOf(argv, &index) orelse return missingValue(arg);
            args.models.append(arena, value) catch return outOfMemory();
        } else if (std.mem.eql(u8, arg, "--display-name")) {
            const value = std.mem.trim(u8, valueOf(argv, &index) orelse return missingValue(arg), " \t");
            if (value.len == 0 or value.len > 128) {
                std.debug.print("error: --display-name takes 1 to 128 characters\n", .{});
                return 2;
            }
            args.display_name = value;
        } else if (std.mem.eql(u8, arg, "--dialect")) {
            const value = valueOf(argv, &index) orelse return missingValue(arg);
            if (!isDialect(value)) {
                std.debug.print("error: --dialect {s}: one of openai, claude, gemini, glm, kimi, deepseek, qwen, minimax, mistral, openrouter\n", .{value});
                return 2;
            }
            args.dialect = value;
        } else if (std.mem.eql(u8, arg, "--key-env")) {
            args.key_env = valueOf(argv, &index) orelse return missingValue(arg);
        } else if (std.mem.eql(u8, arg, "--auth")) {
            const value = valueOf(argv, &index) orelse return missingValue(arg);
            if (!isAuth(value)) return badAuth(value);
            args.auth = value;
        } else if (std.mem.eql(u8, arg, "--probe")) {
            args.probe = true;
        } else if (std.mem.eql(u8, arg, "--replace")) {
            args.replace = true;
        } else if (std.mem.eql(u8, arg, "--subscription-plan")) {
            args.subscription_plan = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return unknownArgument(arg);
        } else if (args.id == null) {
            args.id = arg;
        } else return unknownArgument(arg);
    }
    return null;
}

fn valueOf(argv: []const []const u8, index: *usize) ?[]const u8 {
    if (index.* + 1 >= argv.len) return null;
    index.* += 1;
    return argv[index.*];
}

fn wireNames() []const u8 {
    return "openai_chat, openai_responses, anthropic_messages, gemini_generate_content, bedrock_converse";
}

fn missingValue(flag: []const u8) u8 {
    std.debug.print("error: {s} needs a value\n{s}", .{ flag, USAGE });
    return 2;
}

fn unknownWire(text: []const u8) u8 {
    std.debug.print("error: --protocol {s}: one of {s} (optionally =<url>)\n", .{ text, wireNames() });
    return 2;
}

fn badAuth(text: []const u8) u8 {
    std.debug.print("error: --auth {s}: bearer, header:<name> (such as header:x-api-key), or header:<name>:<prefix>\n", .{text});
    return 2;
}

fn unknownArgument(arg: []const u8) u8 {
    std.debug.print("error: unknown providers argument '{s}'\n{s}", .{ arg, USAGE });
    return 2;
}

fn keyReadFailure(err: anyerror) u8 {
    if (err == error.Interrupted) {
        std.debug.print("Interrupted; nothing was written.\n", .{});
        return 130;
    }
    std.debug.print("error: the key could not be read ({s})\n", .{@errorName(err)});
    return 1;
}

fn kernelFailure(why: []const u8) u8 {
    std.debug.print("error: {s}\n", .{why});
    return 1;
}

fn outOfMemory() u8 {
    std.debug.print("error: out of memory\n", .{});
    return 1;
}

fn stdoutWrite(bytes: []const u8) void {
    _ = pfs.writeAll(1, bytes);
}

const testing = std.testing;

test "protocol, auth and dialect arguments are checked before the kernel sees them" {
    try testing.expectEqual(Wire.openai_chat, parseChannelArg("openai_chat").?.wire);
    const own = parseChannelArg("anthropic_messages=https://relay.example.com/apps/anthropic").?;
    try testing.expectEqual(Wire.anthropic_messages, own.wire);
    try testing.expectEqualStrings("https://relay.example.com/apps/anthropic", own.base_url.?);
    try testing.expect(parseChannelArg("grpc") == null);

    try testing.expect(isAuth("bearer"));
    try testing.expect(isAuth("header:x-api-key"));
    try testing.expect(isAuth("header:X-Relay-Token:Token "));
    try testing.expect(!isAuth("header:"));
    try testing.expect(!isAuth("header:bad name"));
    try testing.expect(!isAuth("query:key"));

    try testing.expect(isDialect("glm") and !isDialect("anthropic"));

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("MY_RELAY_API_KEY", suggestedKeyEnv(arena, "my-relay"));
    try testing.expectEqualStrings("header:X-Relay-Token:Token ", authArgument(arena, .{ .scheme = "header", .header = "X-Relay-Token", .prefix = "Token " }));
    try testing.expectEqualStrings("header:x-api-key", authArgument(arena, .{ .scheme = "header", .header = "x-api-key" }));
    try testing.expectEqualStrings("bearer", authArgument(arena, .{ .scheme = "bearer" }));
}

test "providers help is known before the kernel starts, the way run answers it" {
    try testing.expect(printsOnlyHelp(&.{"--help"}));
    try testing.expect(printsOnlyHelp(&.{"help"}));
    try testing.expect(printsOnlyHelp(&.{ "add", "relay", "--base-url", "https://relay.example", "-h" }));
    try testing.expect(!printsOnlyHelp(&.{}));
    try testing.expect(!printsOnlyHelp(&.{"list"}));
    try testing.expect(!printsOnlyHelp(&.{ "remove", "help" }));
}

test "a pick reads numbers and ranges, each model once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const models = [_]Listed{ .{ .id = "a" }, .{ .id = "b" }, .{ .id = "c" }, .{ .id = "d" } };
    const picked = selection(arena, "3, 1-2,2", &models).?;
    try testing.expectEqual(@as(usize, 3), picked.len);
    try testing.expectEqualStrings("c", picked[0].id);
    try testing.expectEqualStrings("a", picked[1].id);
    try testing.expectEqualStrings("b", picked[2].id);
    try testing.expect(selection(arena, "5", &models) == null);
    try testing.expect(selection(arena, "2-1", &models) == null);
    try testing.expect(selection(arena, "x", &models) == null);
}
