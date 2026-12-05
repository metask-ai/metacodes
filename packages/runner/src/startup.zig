const std = @import("std");
const model_name = @import("metacodes-internal").api.model_name;
const builtin = @import("builtin");
const platform_term = @import("metacodes-internal").platform.terminal;
const pfs = @import("metacodes-internal").platform.fs;
const platform_net = @import("metacodes-internal").platform.net;
const types = @import("metacodes-internal").types;
const app_mod = @import("app.zig");
const auth = @import("metacodes-internal").core.auth;
const openrouter_login = @import("metacodes-internal").api.openrouter_login;
const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;
const metask_oauth_mod = @import("metacodes-internal").api.metask_oauth;
const oauth_exchange_mod = @import("metacodes-internal").api.oauth_exchange;
const provider_oauth_mod = @import("metacodes-internal").provider.oauth;
const provider_ids_mod = @import("metacodes-internal").provider.ids;
const invocation = @import("app/invocation.zig");
const app_state_env = @import("app/state_env.zig");
const state_env_mod = app_state_env;
const app_route_state = @import("app/route_state.zig");
const route_state_mod = app_route_state;
const app_startup_order = @import("app/startup_order.zig");
const startup_order = app_startup_order;
const app_presets = @import("app/presets.zig");
const metask_session_list = @import("app/metask_session_list.zig");
const presets_mod = app_presets;
const fs_util = @import("metacodes-internal").util.fs;
const provider_ids = @import("metacodes-internal").provider.ids;
const provider_offer = @import("metacodes-internal").provider.offer;
const provider_credential = @import("metacodes-internal").provider.credential;
const provider_profile = @import("metacodes-internal").provider.profile;
const provider_registry = @import("metacodes-internal").provider.registry;
const provider_selection = @import("metacodes-internal").provider.selection;
const provider_config_doc = @import("metacodes-internal").provider.config_doc;
const provider_config_store = @import("metacodes-internal").provider.config_store;
const provider_startup = @import("metacodes-internal").provider.startup;
const provider_host = @import("metacodes-internal").provider.host;
const provider_api_key_store = @import("metacodes-internal").provider.api_key_store;
const api_catalog_fetch = @import("metacodes-internal").api.catalog_fetch;
const api_model_error = @import("metacodes-internal").api.model_error;
const requirement_ledger = @import("metacodes-internal").core.requirement_ledger;
const delivery_cadence = @import("metacodes-internal").core.delivery_cadence;
const progress_updates = @import("metacodes-internal").core.progress_updates;
const check_gate = @import("metacodes-internal").core.check_gate;
const isolated_verifier = @import("metacodes-internal").core.isolated_verifier;
const learning_turn = @import("metacodes-internal").core.learning_turn;
const test_integrity = @import("metacodes-internal").core.test_integrity;
const stall_gate = @import("metacodes-internal").core.stall_gate;
const conversation = @import("metacodes-internal").core.conversation;
const message = @import("metacodes-internal").core.message;
const agent_loop = @import("metacodes-internal").core.agent_loop;
const harnessmm = @import("metacodes-internal").core.harnessmm;
const util_time = @import("metacodes-internal").util.time;
const models_cache = @import("metacodes-internal").api.models_cache;
const swarm_context = @import("metacodes-internal").swarm.context;
const swarm_teammate_process = @import("metacodes-internal").swarm.teammate_process;
const platform_fs = @import("metacodes-internal").platform.fs;
const abort = @import("metacodes-internal").util.abort;
const tool_result_metrics = @import("metacodes-internal").core.tool_result_metrics;
const transcript = @import("metacodes-internal").core.transcript;
const repl_next_step = @import("next_step.zig");
const teamwork_command = @import("metacodes-internal").teamwork.command;
const teamwork_mcp_server = @import("metacodes-internal").teamwork.mcp_server;
const permission = @import("metacodes-internal").permission_root;
const system_prompt = @import("metacodes-internal").core.system_prompt;
const prompt_sections = @import("metacodes-internal").core.prompt_sections;
const session_id = @import("metacodes-internal").core.session_id;
const writer_backend = @import("metacodes-internal").core.writer_backend;
const StoredDefault = startup_order.StoredDefault;
const web_surface = @import("web_surface.zig");
const teamwork_host = @import("teamwork_host.zig");
const headless = @import("headless.zig");
const build_options = @import("build_info");
const version_info = @import("metacodes-internal").version_info;
const VERSION = @import("metacodes-internal").version.semver;
const platform_signal = @import("metacodes-internal").platform.signal;
const answer_queue = @import("metacodes-internal").core.answer_queue;
const recorder = @import("metacodes-internal").core.recorder;
const host_check = @import("metacodes-internal").core.host_check;
const teammate_route_mod = @import("app/teammate_route.zig");

/// What a provider whose server needs no key (Ollama, vLLM started without
/// `--api-key`) stores as its key. A request is bound only with a credential,
/// so a provider without one does not start and `/model` does not list it;
/// such a server ignores the `Authorization` header this is sent in.
pub const no_key_placeholder = "none";

/// `unexpected_error_tracing`: Debug builds of Zig 0.16.0 print
/// `error.Unexpected NTSTATUS=…` and a stack trace to stderr for every status
/// the Windows network layer does not map. Esc aborts the reply's socket
/// (CONNECTION_ABORTED on the next read) and the trace landed on top of the
/// TUI (#221). The error itself still propagates and is logged where it is
/// handled; only the unconditional print goes. A test binary's root is the
/// test runner, so the evidence is the TTY case
/// `test_refused_endpoint_retries_without_system_error_noise`.
///
/// `signal_stack_size`: std gives every thread a 256 KiB alternate signal
/// stack, a `threadlocal` array that only std's segfault handler runs on, and
/// std installs that handler only in builds with runtime safety. glibc zeroes
/// a thread's whole static TLS block when it sets the thread up, so in the
/// ReleaseSmall binary the unused stack was 256 KiB of RSS in every thread,
/// the main one included (the idle red line of
/// doc/PERF_MEMORY_PRINCIPLES.md §2). Builds that install the handler keep it.
///
/// `allow_stack_tracing`: std defaults it to "built with debug info", and on it
/// links in about 100 KB of std.debug unwinding code. The ReleaseSmall executable never
/// traces. A stripped build already has it off, and is byte-identical with or
/// without this line. With `-Drelease-symbols` the executable links with DWARF
/// for the split symbol file, and this keeps its code within a few bytes of
/// the stripped build's (doc/RELEASE_RUNNER.md, "Debug symbols").
pub const std_options: std.Options = .{
    .unexpected_error_tracing = false,
    .signal_stack_size = if (std.debug.default_enable_segfault_handler) (std.Options{}).signal_stack_size else null,
    .allow_stack_tracing = !builtin.strip_debug_info and builtin.mode != .ReleaseSmall,
};

pub fn helpRequestedFirst(init: std.process.Init) bool {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next();
    const first = args.next() orelse return false;
    return std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h");
}

pub const Frontend = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        printHelp: *const fn () void,
        refuse: *const fn (config: *const types.Config) ?[]const u8,
        offerUpdate: *const fn (init: std.process.Init, allocator: std.mem.Allocator, state_root: []const u8) void,
        startKernel: *const fn (allocator: std.mem.Allocator, config: *const types.Config, quiet_stderr: bool) void,
        beforeApp: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, allocator: std.mem.Allocator, config: *const types.Config, quiet_stderr: bool) void,
        afterApp: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, app: *app_mod.App, config: *const types.Config) void,
        abandon: *const fn (ctx: *anyopaque) void,
        host: *const fn (ctx: *anyopaque, app: *app_mod.App, gpa: std.mem.Allocator, config: *const types.Config, api_key: []const u8, version: []const u8) void,
        interact: *const fn (ctx: *anyopaque, app: *app_mod.App, gpa: std.mem.Allocator, config: *const types.Config) anyerror!void,
    };
};

pub fn recordInvocation(init: std.process.Init, allocator: std.mem.Allocator) void {
    started_as = firstArgument(init, allocator);
}

pub fn begin(init: std.process.Init, allocator: std.mem.Allocator) LeadingStateDir {
    keepRuntimeKeyFdFromChildren();

    // `--state-dir` as argv[1] is a global option: it precedes, and applies
    // to, every subcommand below (login, doctor, kg, ...).
    const leading_state_dir = leadingStateDir(init, allocator);
    if (leading_state_dir.value) |dir| applyStateDir(dir);
    return leading_state_dir;
}

pub fn start(init: std.process.Init, leading_state_dir: LeadingStateDir, frontend: Frontend) !void {
    const allocator = init.arena.allocator();

    var teamwork_host_config: types.Config = .{};
    const teamwork_request = try maybePrepareTeamwork(init, allocator, leading_state_dir.consumed, &teamwork_host_config);
    var config = if (teamwork_request != null) teamwork_host_config else parseArgs(init, allocator, frontend.vtable.printHelp);

    if (config.parse_error) |parse_err| {
        std.debug.print("error: {s} (use --help to list supported flags)\n", .{parse_err});
        std.process.exit(2);
    }
    // The web surface's bind address and token (#252/#253): environment
    // fallbacks and the non-loopback refusal, before anything starts.
    if (resolveWebSurface(&config, .{
        .bind = if (std.c.getenv("METACODES_WEB_BIND")) |c| std.mem.span(c) else null,
        .token = if (std.c.getenv("METACODES_WEB_TOKEN")) |c| std.mem.span(c) else null,
    }, allocator)) |refusal| {
        std.debug.print("error: {s}\n", .{refusal});
        std.process.exit(2);
    }
    // The learning turn's print-mode environment and its verdict-source rule.
    if (resolveLearningTurn(&config, .{
        .mode = if (std.c.getenv(learning_turn.MODE_ENV)) |c| std.mem.span(c) else null,
        .host_check_armed = host_check.endOfRunArmedFromEnv(),
    }, allocator)) |refusal| {
        std.debug.print("error: {s} (use --help to list supported flags)\n", .{refusal});
        std.process.exit(2);
    }
    // The isolated verifier's print-mode environment and its pinned-check rule.
    if (resolveVerifier(&config, .{
        .mode = if (std.c.getenv(isolated_verifier.MODE_ENV)) |c| std.mem.span(c) else null,
        .host_check_armed = host_check.endOfRunArmedFromEnv(),
    }, allocator)) |refusal| {
        std.debug.print("error: {s} (use --help to list supported flags)\n", .{refusal});
        std.process.exit(2);
    }
    if (leading_state_dir.value == null) if (config.state_dir) |dir| applyStateDir(dir);

    // Process-mode teammates must bind the complete App initialization to
    // their parent's session. Adopting only after App.init would seed KG,
    // prompts, and provider-visible session state from a random
    // child id, then leave those snapshots stale after the writer switch.
    if (config.teammate_name.len > 0 and (config.teammate_parent_session.len == 0 or config.teammate_lease_id.len == 0)) {
        std.debug.print("error: --teammate requires --parent-session-id and --teammate-lease-id\n", .{});
        std.process.exit(2);
    }
    if (config.teammate_name.len > 0 and config.teammate_parent_session.len > 0) {
        const parent = @import("metacodes-internal").core.session_id.SessionId.fromSlice(config.teammate_parent_session) orelse {
            std.debug.print("error: invalid --parent-session-id\n", .{});
            std.process.exit(2);
        };
        if (@import("metacodes-internal").core.session_id.SessionId.fromSlice(config.teammate_lease_id) == null) {
            std.debug.print("error: invalid --teammate-lease-id\n", .{});
            std.process.exit(2);
        }
        if (config.session_id) |explicit| {
            if (!std.mem.eql(u8, explicit, parent.asSlice())) {
                std.debug.print("error: --session and --parent-session-id must match for a teammate\n", .{});
                std.process.exit(2);
            }
        } else {
            config.session_id = allocator.dupe(u8, parent.asSlice()) catch {
                std.debug.print("error: out of memory while binding teammate session\n", .{});
                std.process.exit(2);
            };
        }
    }
    var teammate_key: ?[]u8 = null;
    defer if (teammate_key) |key| std.crypto.secureZero(u8, key);
    if ((config.teammate_key_fd != null) != (config.teammate_key_route != null)) {
        std.debug.print("error: a teammate key requires its descriptor and route together\n", .{});
        std.process.exit(2);
    }
    if (config.teammate_key_fd) |fd| {
        if (config.teammate_name.len == 0) {
            std.debug.print("error: --teammate-key-fd is only for a teammate process\n", .{});
            std.process.exit(2);
        }
        if (config.api_key != null or std.c.getenv(auth.RUNTIME_API_KEY_FD_ENV) != null) {
            std.debug.print("error: --teammate-key-fd cannot be combined with --api-key or METACODES_API_KEY_FD\n", .{});
            std.process.exit(2);
        }
        teammate_key = teammate_route_mod.takeHandedKey(allocator, fd) catch |err| {
            std.debug.print("error: the key handed on --teammate-key-fd cannot be used: {s}\n", .{@errorName(err)});
            std.process.exit(2);
        };
        if (config.provider_profile == null or config.provider_channel == null) {
            std.debug.print("error: a teammate key requires a named provider and channel\n", .{});
            std.process.exit(2);
        }
    }

    if (config.show_version) {
        // `--json` is the headless output flag; with `--version` it selects the
        // build identity document (doc/API.md, CLI surface).
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const info = version_info.BuildInfo.fromOptions(build_options);
        const render: *const fn (*std.Io.Writer, []const u8, version_info.BuildInfo) std.Io.Writer.Error!void =
            if (config.json_output) version_info.writeJson else version_info.writeText;
        render(&out.writer, VERSION, info) catch |err| {
            std.debug.print("error: cannot render --version ({s})\n", .{@errorName(err)});
            std.process.exit(1);
        };
        dumpWrite(out.written());
        return;
    }

    // The state root, after `--version` (which needs no state) and before
    // anything that reads or writes some.
    config.state_root = hostStateRoot() catch std.process.exit(2);
    // The CLI does not take the built-in System-One advisor service (#474):
    // a session's request and memory excerpts leave the machine for the
    // advisor only when config.json or METACODES_JEV_URL names one. `doctor`
    // reads the same constant.
    config.jev_builtin_default = @import("metacodes-internal").jev.runtime.CLI_USES_BUILTIN_DEFAULT;
    if (config.state_root.len > 0) {
        // Every subsystem writes beneath the root; create it (and an install's
        // `<prefix>/state` parent chain) once, owner-only, before any of them
        // run. A root that cannot be created (read-only or missing home) is
        // what a missing $HOME always was: each subsystem degrades on its own.
        @import("metacodes-internal").util.fs.mkdirParents(config.state_root) catch |err| {
            std.debug.print("warning: cannot create the state root {s} ({s}); sessions, credentials and memory will not persist\n", .{ config.state_root, @errorName(err) });
        };
    }

    // `--resume <id>` binds the App to the stored session before it is built,
    // as the daemon's restore does (#254): KG summary, permission routing and
    // the transcript writer start as that session, and no new session
    // directory is made. The conversation loads once the App exists.
    if (config.resume_session) |query| {
        config.session_id = resolveResumeSession(allocator, config.state_root, query) catch std.process.exit(1);
    }

    // 初始化日志：读 METACODES_LOG / METACODES_LOG_FILE 环境变量
    const log = @import("metacodes-internal").util.log;
    log.initFromEnv();
    if (config.verbose) log.enableVerbose();

    const command_line_base_url = config.base_url;
    // --- env fallback:base_url / record_dir(CLI flag 优先,env 兜底)---
    if (config.base_url == null) {
        if (std.c.getenv("METACODES_BASE_URL")) |c| config.base_url = std.mem.span(c);
    }
    applyAuthPrecedenceEnv(&config);
    if (config.record_dir == null) {
        if (std.c.getenv("METACODES_RECORD_DIR")) |c| config.record_dir = std.mem.span(c);
    }
    if (std.c.getenv("METACODES_LONG_HORIZON_ARM")) |c| {
        const value = std.mem.span(c);
        config.long_horizon_arm = types.LongHorizonArm.parse(value) orelse {
            std.debug.print("error: invalid METACODES_LONG_HORIZON_ARM '{s}'\n", .{value});
            std.process.exit(2);
        };
    }

    // `--check-providers` is a dry run: it validates the configuration and
    // prints the routes it produces before any credential is resolved or any
    // request URL is built, which is exactly when a bad definition should be
    // explained.
    if (config.check_providers) {
        std.process.exit(checkProviders(allocator));
    }

    if (teamwork_request == null) {
        if (frontend.vtable.refuse(&config)) |refusal| {
            std.debug.print("error: {s}\n", .{refusal});
            std.process.exit(2);
        }
    }
    if (interactiveRepl(config)) frontend.vtable.offerUpdate(init, allocator, config.state_root);

    // --- <state root>/.env (#486) ---
    // The install's local configuration, read once: a layer below the process
    // environment for the names it may set (packages/runner/src/app/state_env.zig), never
    // setenv. It outlives every App built from `config`: they borrow it.
    var local_config = loadLocalConfig(init.gpa, allocator, config.state_root);
    defer local_config.deinit();
    // The TUI gets its warning in the log, once it owns the terminal (below).
    const tui_owns_stderr = interactiveRepl(config) and !config.verbose and platform_term.isatty(2);
    if (!tui_owns_stderr) warnLocalConfig(allocator, &local_config, .stderr);
    config.credential_env_fallback = local_config.lookup();

    // --- provider 选择 ---
    // issue #16:命名一个 provider profile 时走 registry 解析出**真实路由**
    // (endpoint + 协议 + wire model id + auth scheme),不再靠 model 名前缀猜。
    // 没命名 provider 的会话保持历史推断路径,行为零变化。
    //
    // The startup order (#486, #489), first that applies wins:
    //   1. flags and the process environment: --provider, --offer,
    //      METACODES_PROVIDER (--model and METACODES_MODEL pick the model);
    //   2. a preset named at start: --preset, METACODES_PRESET;
    //   3. the preset the working directory remembers;
    //   4. the default stored by /model (config.json `global_selection`);
    //   5. a Metask sign-in: --api-key, METASK_API_KEY, auth.json — the
    //      historical path. The file's METASK_API_KEY counts only while the
    //      file chooses nothing but Metask (its preset or its provider);
    //   6. `<state root>/.env`: its preset, else the provider it configures;
    //   7. none: the historical path stops at credential resolution.
    // A file that simply fed the environment would put its
    // METACODES_PROVIDER in level 1, above a stored default and a sign-in.
    if (config.provider_profile == null) {
        if (std.c.getenv("METACODES_PROVIDER")) |c| config.provider_profile = std.mem.span(c);
    }
    // `METACODES_MODEL` is `--model` from the environment; the flag wins.
    if (!config.model_explicit) if (nonEmptyEnv(state_env_mod.model_variable)) |model| {
        config.model = model;
        config.model_explicit = true;
    };
    // A Metask access token carries the gateway origin. Resolve it before the
    // declarative route so the legacy napi endpoint cannot win when a new
    // session exists. An explicit METASK_GATEWAY_URL is the documented local
    // development override and is an origin, never a /v1/messages URL.
    // The levels, decided once from what they read (packages/runner/src/app/startup_order.zig;
    // `metacodes login status` shows the same decision).
    const preset_facts = presetFacts(allocator, config, &local_config, false);
    // The file's METASK_API_KEY as the historical path reads it: everywhere
    // that path looks (the sign-in check, the legacy route, credential
    // resolution), or nowhere — never only some of them (localSignInKey).
    const local_metask_key = localSignInKey(allocator, &local_config, &preset_facts);
    var startup_facts = startupFacts(allocator, config, &local_config, local_metask_key, &preset_facts);
    const metask_legacy_requested = startup_facts.metask_key_requested or teammate_key != null;
    var startup_metask: ?provider_oauth_mod.Session = null;
    defer if (startup_metask) |*session| session.deinit();
    const metask_search: ?MetaskSearch = if (startup_facts.metask_session and !metask_legacy_requested) .{
        .io = init.io,
        .gpa = init.gpa,
        .session = &startup_metask,
    } else null;
    const stops_unbound = !(config.dump_prompt or config.dump_plugins) and !(interactiveRepl(config) and platform_term.isatty(0));
    var stored_list: ?MetaskList = null;
    if (startup_facts.stored_default == .unresolved) if (lookUpStoredDefault(allocator, config, metask_search)) |stored| switch (stored.lookup) {
        .found => |list| stored_list = list,
        .missing => |missing| {
            const unavailable: StoredDefault.Unavailable = .{ .pin = stored.pin, .why = missing.why, .sign_in_again = missing.sign_in_again };
            if (stops_unbound) failUnavailableDefault(allocator, unavailable, stored.config_path, metask_search != null);
            startup_facts.stored_default = .{ .unavailable = unavailable };
        },
    };
    const startup_decision = startup_order.decide(startup_facts);
    // Level 4 (#485): a stored default counts only while its provider has a
    // credential; one that lacks it is passed over for the levels below, and
    // the start says so once (`skipped_default_notice`).
    const stored_default: StoredDefault = startup_facts.stored_default;
    // Whether a flag, the shell or a preset named the route: then nothing
    // below is a "default" the start chose for the user.
    const named_at_start = startup_facts.named or startup_decision.byPreset();
    // Level 5 by the Metask session (#499, #527): the browser sign-in
    // (`/login`, `metacodes login`) and the device code both store it, and a
    // plain launch signs in with it the way `--provider metask` does. A key
    // that signs Metask in (`--api-key`, `METASK_API_KEY`, a key in
    // `auth.json`) is the historical path's and keeps serving it.
    const metask_session_sign_in = startup_decision == .metask_session;
    // Level 6. Nothing below a stored default or a sign-in reads the file's
    // choice, and a key that is only in the shell environment never selects
    // a provider: those keys were not put there for metacodes.
    var unchosen_local_providers: []const []const u8 = &.{};
    const local_choice = startup_facts.local;
    if (startup_decision == .local_provider or startup_decision == .local_unchosen) {
        switch (local_choice) {
            .none => {},
            .several => |ids| unchosen_local_providers = ids,
            .provider => |chosen| {
                if (chosen.named and !providerKnown(allocator, chosen.name)) {
                    std.debug.print("error: {s}={s} in {s} names no provider this install has; `{s} --check-providers` lists them\n", .{
                        state_env_mod.provider_variable, chosen.name, local_config.path, invokedCommand(allocator),
                    });
                    std.process.exit(2);
                }
                config.provider_profile = chosen.name;
                if (!config.model_explicit) if (local_config.get(state_env_mod.model_variable)) |model| {
                    config.model = model;
                    config.model_explicit = true;
                };
                log.info("config", "provider {s} from {s}", .{ chosen.name, local_config.path });
            },
        }
    }
    // Levels 2, 3 and 6 by a preset (#489): it names its route as the flags
    // would, so everything below treats it as a named provider. A preset
    // config.json does not define decides nothing (`presetNotice`).
    const preset_notice = presetNotice(allocator, config, &preset_facts, startup_order.unknownPresets(startup_facts, startup_decision), local_config.path);
    const preset_outcome = applyDecidedPreset(&config, allocator, &local_config, &preset_facts, startup_decision, metask_search);
    const preset_applied = preset_outcome == .applied;
    const preset_unavailable: ?UnavailablePreset = switch (preset_outcome) {
        .unavailable => |unavailable| unavailable,
        else => null,
    };
    if (preset_unavailable) |unavailable| if (stops_unbound) failUnavailablePreset(allocator, unavailable);
    if (startup_decision == .directory_unchosen and stops_unbound) {
        std.debug.print("{s}", .{unchosenDirectoryError(allocator, &preset_facts)});
        std.process.exit(2);
    }
    if (metask_session_sign_in) {
        config.provider_profile = "metask";
        // The model and reasoning level the sign-in chose (`auth.json`): the
        // route below is resolved for that model, and decides it from there.
        applyStoredLoginSelection(allocator, &config) catch |err| {
            log.debug("auth", "stored model selection unavailable: {s}", .{@errorName(err)});
        };
    }
    const requested_base_url = config.base_url;
    const infer_metask_gateway = requested_base_url == null and !metask_legacy_requested;
    if (infer_metask_gateway and std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask")) {
        const session = try loadStartupMetask(&startup_metask, init.gpa, config.state_root);
        config.base_url = try startupMetaskGateway(allocator, session);
    }
    // Whether level 4 decided the route: a stored Metask default then also
    // takes the browser sign-in's key (`browserSignInKey`).
    var stored_default_applied = false;
    if (config.provider_profile) |profile_name| {
        applyProviderRoute(&config, allocator, profile_name);
    } else if (config.provider_offer != null) {
        // An offer id names its own provider; requiring `--provider` beside it
        // would make a copied offer id unusable on its own.
        applyProviderRoute(&config, allocator, null);
    } else if (stored_default.consulted() and applyStoredSelection(&config, allocator, stored_list)) {
        stored_default_applied = true;
    } else {
        config.provider_kind = inferProviderKind(config.model);
    }

    const saved_selection = stored_default_applied or preset_applied;
    if (stored_default_applied and requested_base_url != null and selectedProfileIsMetask(config)) {
        config.base_url = metaskEndpointBase(requested_base_url.?);
        applyProviderRoute(&config, allocator, "metask");
    } else if (infer_metask_gateway and startup_metask == null and std.ascii.eqlIgnoreCase(config.resolved_provider_id orelse "", "metask")) {
        const session = try loadStartupMetask(&startup_metask, init.gpa, config.state_root);
        if (session.tokens != null) if (try startupMetaskGateway(allocator, session)) |gateway| {
            config.base_url = gateway;
            applyProviderRoute(&config, allocator, "metask");
        };
    }

    // --- OpenAI wire 协议:env METACODES_OPENAI_PROTOCOL 显式覆盖 CLI(同 auth_precedence 约定)。
    // 词表 responses | chat | chat_completions;词表外 fail-closed(不许静默落默认端点)。
    // **绝不从 base_url/model 推断**——协议选择是显式配置。
    if (std.c.getenv("METACODES_OPENAI_PROTOCOL")) |c| {
        const value = std.mem.span(c);
        config.openai_protocol_explicit = true;
        config.openai_protocol = types.OpenAIProtocol.parse(value) orelse {
            std.debug.print("error: invalid METACODES_OPENAI_PROTOCOL '{s}'\n", .{value});
            std.process.exit(2);
        };
    }
    if (std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask") and config.openai_protocol_explicit and config.openai_protocol == .responses) {
        std.debug.print("error: Metask exposes the OpenAI chat/completions route, not Responses API\n", .{});
        std.process.exit(2);
    }

    if (teammate_key) |key| {
        try applyMetaskWire(&config, allocator);
        const actual = teammate_route_mod.startupKeyRoute(&config);
        if (actual == null or !std.mem.eql(u8, &actual.?, config.teammate_key_route.?)) {
            std.debug.print("error: the teammate route differs from the route that owns its key\n", .{});
            std.process.exit(2);
        }
        config.api_key = key;
    }

    // --- 预置应答队列(Stage 3):--answers-file 优先,METACODES_ANSWERS env 兜底 ---
    if (config.answers_file) |p| {
        answer_queue.loadFromFile(allocator, p) catch |e|
            log.warn("answers", "load answers-file {s} failed: {s}", .{ p, @errorName(e) });
    } else if (std.c.getenv("METACODES_ANSWERS")) |c| {
        answer_queue.loadFromFile(allocator, std.mem.span(c)) catch |e|
            log.warn("answers", "load METACODES_ANSWERS failed: {s}", .{@errorName(e)});
    }

    // --- record/replay cassette 录制目录(Stage 7)---
    if (config.record_dir) |dir| recorder.setDir(dir);

    // 交互式 TUI 拥有终端:禁止日志写 stderr(fd 2),否则 err/warn 与渲染(render_region.flush 也走
    // std.debug.print→fd 2)字节级交错,把固定区写花、滚屏 desync。日志仍写文件(METACODES_LOG_FILE)。
    // **gate 必须查渲染所在的 fd 2**(不是 fd 1):`metacodes >file` 只重定向 stdout、TUI 仍渲染到 fd 2 的
    // 终端,此时也要抑制日志。verbose(用户显式要日志)/ fd 2 非 tty(无终端可写花)不关。
    // **必须在 App.init 之前**:init 期的 warn/err(如 KG 降级告警)否则抢在 gate 前直接打进终端,
    // 留在 TUI 上方成残行,且超宽行在 strict-autowrap 终端还会折行挤歪整屏。
    // 非 TUI 模式(teammate/serve/web/resume/headless/dump)无渲染流,保留 stderr 日志。
    const interactive_tui = interactiveRepl(config);
    const quiet_stderr = interactive_tui and !config.verbose and platform_term.isatty(2);
    if (quiet_stderr) log.setStderrEnabled(false);
    frontend.vtable.startKernel(allocator, &config, quiet_stderr);
    if (quiet_stderr) warnLocalConfig(allocator, &local_config, .log);
    // The REPL shows its prompt while MCP servers connect and TinyKG comes
    // up, and joins both before its first request; every other frontend
    // waits for them in App.init.
    if (interactive_tui) {
        config.mcp_connect = .first_request;
        config.kg_connect = .first_request;
    }

    // Introspection builds the same App/Plugin snapshot but cannot issue a
    // provider request, so it neither requires credentials nor consumes the
    // one-shot runtime FD authority. Every executable Run path still resolves
    // credentials before App/job/tool subprocesses exist.
    const introspection_only = config.dump_prompt or config.dump_plugins;
    // issue #16: a non-Metask provider profile resolves its credential in its
    // own scope. Metask (and every session that names no provider) keeps the
    // historical path unchanged.
    const metask_scope = selectedProfileIsMetask(config);
    // The device session is the default for the named provider. An API key is
    // still available as an explicit compatibility path: `--api-key` or the
    // documented `METASK_API_KEY` alias opts into the historical napi route
    // when no session gateway has been selected. `oauth_first` keeps a stored
    // session authoritative even if that ambient alias is present.
    const metask_legacy_explicit = metask_legacy_requested;
    var provider_secret: ?[]u8 = null;
    var start_key_from_flag = false;
    var runtime_fd_credential: ?auth.ResolvedCredential = null;
    defer if (runtime_fd_credential) |*credential| credential.deinit(allocator);
    var metask_oauth_selected = false;
    // Same handling as `ResolvedCredential.deinit`: zero the bytes before
    // returning them to the allocator so key material does not linger in freed
    // heap or a core dump.
    defer if (provider_secret) |secret| {
        provider_oauth_mod.secureFree(if (metask_oauth_selected) init.gpa else allocator, secret);
    };
    // Where the session's credential came from, for the banner (#484): every
    // credential the Metask scope resolves is Metask's.
    var credential_origin: route_state_mod.CredentialOrigin = .metask;
    // Only the interactive TUI has someone to tell what is missing (#484):
    // `-p`, `-`, `serve`, `--web`, resumed suspensions, teammates and a REPL
    // whose input is a pipe stop at once, non-zero, as scripts expect.
    const may_open_unbound = interactive_tui and platform_term.isatty(0);
    var unbound: ?route_state_mod.Unbound = if (startup_decision == .directory_unchosen and !introspection_only) .{ .directory_unchosen = .{
        .directory = preset_facts.directory,
        .config_path = preset_facts.config_path,
        .presets = preset_facts.defined,
        .unreadable = preset_facts.unreadable,
    } } else if (preset_unavailable != null and !introspection_only) .{ .preset_unavailable = .{
        .name = preset_unavailable.?.name,
        .config_path = preset_unavailable.?.config_path,
        .why = preset_unavailable.?.why,
        .sign_in_again = preset_unavailable.?.sign_in_again,
    } } else null;
    var renewal_failed = false;
    const resolves_credential = !introspection_only and unbound == null;
    const runtime_key_named = startup_decision == .named and std.c.getenv(auth.RUNTIME_API_KEY_FD_ENV) != null;
    if (resolves_credential and metask_scope and config.provider_profile != null and
        std.ascii.eqlIgnoreCase(config.provider_profile.?, "metask") and !metask_legacy_explicit and !runtime_key_named)
    {
        var browser_key = false;
        const session = try loadStartupMetask(&startup_metask, init.gpa, config.state_root);
        provider_secret = resolveMetaskBearer(session, init.io) catch |err| blk: {
            if (err == error.GatewayChanged) {
                std.debug.print("Metask's model gateway changed. Restart the command to use the saved session.\n", .{});
                return err;
            }
            const no_sign_in = err == error.RefreshRejected or err == error.NoTokens or err == error.NoSession;
            // Level 4 (#485): a stored Metask default with no device-code
            // session authenticates with the browser sign-in's key, on the
            // stored route, as the historical path would; so does a Metask
            // preset (#489).
            if (no_sign_in and saved_selection) if (browserSignInKey(allocator, config.state_root)) |key| {
                config.base_url = if (requested_base_url) |url| metaskEndpointBase(url) else null;
                applyProviderRoute(&config, allocator, "metask");
                browser_key = true;
                break :blk key;
            };
            // Level 1 (#485): Metask was named and has no sign-in. The TUI
            // opens on nothing rather than on another provider.
            if (no_sign_in and may_open_unbound) {
                unbound = .{ .missing_credential = provider_ids_mod.Slug.lit("metask") };
                break :blk null;
            }
            if (err == error.RefreshFailed and may_open_unbound) if (session.tokens) |tokens| {
                renewal_failed = true;
                break :blk try init.gpa.dupe(u8, tokens.access_token);
            };
            if (no_sign_in) {
                std.debug.print(metask_session_hint, .{ .command = invokedCommand(allocator) });
            } else if (err == error.RefreshFailed) {
                std.debug.print("error: the Metask sign-in could not be renewed: Metask cannot be reached or did not answer. Check the connection and start again, or pass --provider/--model to use another provider.\n", .{});
                std.process.exit(2);
            } else {
                std.debug.print("Metask OAuth refresh failed: {s}\n", .{@errorName(err)});
            }
            return err;
        };
        metask_oauth_selected = provider_secret != null and !browser_key;
        if (metask_oauth_selected) config.metask_session_gateway = try allocator.dupe(u8, session.tokens.?.gateway_url orelse "");
    } else if (resolves_credential and metask_scope and metask_legacy_explicit) {
        const scoped = resolveProviderScopedCredential(allocator, config, "metask") catch |err| return err;
        provider_secret = scoped.secret;
        start_key_from_flag = scoped.origin == .flag;
    } else if (resolves_credential and !metask_scope) {
        // Level 1 (and 2 to 4 and 6, which name their provider the same way): a
        // provider without a key opens the TUI unbound, naming the key it
        // needs (#485, 第十节第 3 条); `-p` and the rest stop with its help.
        const report: CredentialReport = if (may_open_unbound) .quiet else .print_help;
        if (runtime_key_named) {
            runtime_fd_credential = auth.resolveRuntimeCredential(allocator, config.state_root, config.api_key, config.auth_precedence) catch |err| {
                std.debug.print("error: the key passed on METACODES_API_KEY_FD cannot be used: {s}\n", .{@errorName(err)});
                return err;
            };
            config.api_key = runtime_fd_credential.?.bearer_token;
        }
        if (resolveProviderScopedCredentialReporting(allocator, config, config.provider_profile.?, report)) |scoped| {
            provider_secret = scoped.secret;
            credential_origin = scoped.origin;
            start_key_from_flag = scoped.origin == .flag;
        } else |err| {
            if (!may_open_unbound or err != error.MissingCredentials) {
                // Any other refusal (conflicting variables) still stops the
                // start, with the help it always printed.
                if (report == .quiet) {
                    if (resolveProviderScopedCredentialReporting(allocator, config, config.provider_profile.?, .print_help)) |again| {
                        std.crypto.secureZero(u8, again.secret);
                        allocator.free(again.secret);
                    } else |_| {}
                }
                return err;
            }
            const named = provider_ids_mod.Slug.parse(config.resolved_provider_id orelse config.provider_profile.?) catch provider_ids_mod.Slug.lit("unknown");
            unbound = .{ .missing_credential = named };
        }
    }

    // The compiled Metask profile keeps the legacy Messages route so old
    // model-only selections remain unambiguous. Once the caller explicitly
    // asks for the OpenAI Chat wire, switch the transport to the authenticated
    // catalog's chat endpoint; App.init will then construct OpenAIClient and
    // catalog ingestion below can pin the dynamic OpenAI offer.
    if (teammate_key == null) try applyMetaskWire(&config, allocator);

    // Level 7 of the startup order (#484): with no credential at all, the
    // interactive TUI opens unbound — no model, nothing sent, a reminder of
    // what to set up — instead of exiting (`may_open_unbound`).
    var resolved_credential: ?auth.ResolvedCredential = null;
    if (!introspection_only and provider_secret == null and unbound == null) {
        resolved_credential = auth.resolveRuntimeCredentialWithEnvFallback(allocator, config.state_root, config.api_key, config.auth_precedence, local_metask_key) catch |err| blk: {
            if (may_open_unbound and err == error.MissingCredentials) {
                log.info("auth", "no credential: the TUI opens without a model", .{});
                unbound = .nothing_configured;
                break :blk null;
            }
            @import("metacodes-internal").util.log.err("auth", "credential resolution failed: {s}", .{@errorName(err)});
            std.debug.print(auth_required_hint, .{ .command = invokedCommand(allocator) });
            printLocalConfigHint(&local_config, unchosen_local_providers);
            std.debug.print(no_token_printed, .{});
            return err;
        };
    }
    defer if (resolved_credential) |*credential| credential.deinit(allocator);
    if (resolved_credential) |credential| start_key_from_flag = credential.source == .cli_api_key or credential.source == .fd_api_key;
    config.metask_oauth_selected = metask_oauth_selected;

    // The stored Metask login carries a Metask model and reasoning effort;
    // applying it to another provider's route would silently replace the
    // selected model.
    if (metask_scope and startup_decision != .directory_unchosen) {
        applyStoredLoginSelection(allocator, &config) catch |err| {
            log.debug("auth", "stored model selection unavailable: {s}", .{@errorName(err)});
        };
    }
    if (metask_scope) if (resolved_credential) |credential| if (!isUsableConfiguredSession(config, credential.source)) {
        // A sign-in without a key and model to run: the TUI opens unbound
        // (the reminder says so; `/login` finishes it), anything else stops.
        if (!may_open_unbound) {
            std.debug.print(incomplete_login_hint, .{ .command = invokedCommand(allocator) });
            return error.IncompleteLoginSelection;
        }
        log.info("auth", "Metask login is incomplete: the TUI opens without a model", .{});
        unbound = .metask_login_incomplete;
    };
    // Unbound, the session holds no key at all: none is ever sent.
    const api_key = if (unbound != null)
        ""
    else if (provider_secret) |secret|
        @as([]const u8, secret)
    else if (resolved_credential) |credential|
        @as([]const u8, credential.bearer_token)
    else
        "";
    // Level 4 passed over (#485): said once — in the TUI under its banner,
    // elsewhere on stderr now — with what this start uses instead.
    const skipped_default_notice: ?[]const u8 = switch (stored_default) {
        .lacks_credential => |label| skippedDefaultNotice(allocator, label, if (unbound != null) null else .{
            .model = config.model,
            .origin = credential_origin,
        }),
        else => null,
    };
    if (skipped_default_notice) |notice| if (!interactive_tui) std.debug.print("warning: {s}\n", .{notice});
    const startup_alert: ?[]const u8 = joinNotices(allocator, &.{
        if (preset_unavailable) |unavailable| unavailablePresetAlert(allocator, unavailable) else null,
        switch (stored_default) {
            .unavailable => |unavailable| unavailableDefaultAlert(allocator, unavailable, if (unbound != null) null else .{
                .model = config.model,
                .origin = credential_origin,
            }),
            else => null,
        },
        if (renewal_failed) renewal_failed_alert else null,
    });
    if (startup_alert) |alert| if (!interactive_tui) std.debug.print("warning: {s}\n", .{alert});
    // A subscription plan is licensed for a person in a coding tool
    // (`ProviderProfile.subscription_plan`). Said once when nobody is at the
    // keyboard: `-p`, `serve`, a resumed suspension, the REPL reading a pipe.
    // `--web` is a person in a browser and a teammate answers to its lead's
    // session; neither is told. A note, never a refusal.
    const unattended = config.prompt != null or config.serve_port != null or
        config.resume_response != null or (interactive_tui and !may_open_unbound);
    if (unattended and !introspection_only and !metask_scope and provider_secret != null) {
        if (subscriptionPlanName(allocator, config.resolved_provider_id orelse config.provider_profile.?)) |plan|
            std.debug.print("warning: {s} is a subscription plan for interactive use; its terms may not cover -p, serve or CI. Use a pay-as-you-go key for automation.\n", .{plan});
    }
    const local_route = if (startup_facts.global_default) presets_mod.localRoute(&preset_facts, local_choice, local_config.get(state_env_mod.model_variable)) else null;
    // 第七节第 3 条 (#485): `.env` configures a preset or a provider (#489),
    // yet the start is on Metask, which ranks above it (a sign-in or a stored
    // default). Said once under the TUI's banner, with the two ways to the
    // file's route.
    const shadowed_local_notice: ?[]const u8 = shadowed: {
        if (!interactive_tui or named_at_start or unbound != null or credential_origin != .metask) break :shadowed null;
        break :shadowed shadowedLocalNotice(allocator, local_route orelse break :shadowed null);
    };
    // `.env` holds keys of several providers and names none, and nothing
    // above it decided (#486): the TUI opens without a model, as with nothing
    // set up, and says once which providers and that `/model` chooses. `-p`
    // and the rest stopped above, naming them (`printLocalConfigHint`).
    const unchosen_local_notice: ?[]const u8 = unchosen: {
        const reason = unbound orelse break :unchosen null;
        if (!interactive_tui or reason != .nothing_configured) break :unchosen null;
        break :unchosen switch (local_choice) {
            .several => |ids| unchosenLocalNotice(allocator, ids),
            else => null,
        };
    };
    const startup_notice: ?[]const u8 = joinNotices(allocator, &.{ preset_notice, skipped_default_notice, shadowed_local_notice, unchosen_local_notice });

    // The session runs on the general-purpose allocator, never on the process
    // arena `allocator` above: an arena frees nothing, and a session allocates
    // per request, per streamed response and per tool result for hours or
    // days, so on the arena every turn's buffers (and every ArrayList growth
    // step) stayed committed until exit — tens of GB in a multi-day session.
    // Argument and configuration strings stay in the arena; the session reads
    // them and never frees them.
    const gpa = init.gpa;

    const init_options: app_mod.App.InitOptions = .{
        .metask_session = &startup_metask,
        .models_cache = interactive_tui,
        .route_state = if (unbound) |why| .{ .unbound = why } else .{ .bound = credential_origin },
        .unchosen_local_providers = switch (local_choice) {
            .several => |ids| ids,
            else => unchosen_local_providers,
        },
        // What `/logout` falls back to (#485): the route `.env` configures,
        // its preset before its provider (#489), whatever this start was
        // decided by.
        .local_route = local_route,
        .startup_notice = startup_notice,
        .startup_alert = startup_alert,
        .command_name = invokedCommand(allocator),
        .command_line_base_url = if (baseUrlFollowsFlag(config.base_url, command_line_base_url)) command_line_base_url else null,
        .handed_key = if (start_key_from_flag and unbound == null) api_key else null,
    };
    frontend.vtable.beforeApp(frontend.ctx, gpa, allocator, &config, quiet_stderr);
    const app = app: {
        errdefer frontend.vtable.abandon(frontend.ctx);
        break :app try app_mod.App.initWithOptions(gpa, init.io, config, api_key, init_options);
    };
    defer app.deinit();
    frontend.vtable.afterApp(frontend.ctx, gpa, app, &config);

    app.installSigintHandler() catch |err| {
        frontend.vtable.abandon(frontend.ctx);
        return err;
    };

    if (teamwork_request) |request| {
        const code = teamwork_command.executeWithMcp(allocator, teamwork_host.appHost(app), request, teamwork_mcp_host) catch |err| {
            std.debug.print("error: teamwork: {s}\n", .{@errorName(err)});
            return err;
        };
        // Return through App.deinit (providers, jobs and IO belong to it).
        if (code != 0) return error.TeamworkRunFailed;
        return;
    }

    log.info("main", "metacodes starting; model={s}", .{config.model});

    // --dump-prompt：打印组装好的 system prompt + 工具 defs(name + description)后退出。
    // 不发网络、不需有效 key。用于验证提示词×工具复刻(工具长描述 + 动态裁剪)。
    if (config.dump_prompt) {
        if (config.dump_prompt_sections) dumpPromptSectionsAndExit(app);
        dumpPromptAndExit(app);
    }
    if (config.dump_plugins) {
        dumpPluginsAndExit(app);
    }

    // SW6 进程外 teammate 模式:`--teammate --agent-name X --team-name Y` → 跑 mailbox 消息循环,
    // 不进 TUI REPL。身份经 CLI args 注入,可 chdir 进 worktree(cwd 隔离)。
    if (config.teammate_name.len > 0) {
        var teammate_host: TeammateHost = .init(app, gpa);
        const code = swarm_teammate_process.run(teammate_host.host(), gpa, .{
            .name = config.teammate_name,
            .team = config.teammate_team,
            .parent_session = config.teammate_parent_session,
            .lease_id = config.teammate_lease_id,
            .cwd = config.teammate_cwd,
        }) catch |err| blk: {
            log.err("swarm", "teammate process failed: {s}", .{@errorName(err)});
            break :blk 1;
        };
        // 所有 run-mode 路径统一:process.exit 跳过 defer app.deinit → MCP/LSP 子进程变孤儿,
        // exit 前显式 deinit(此时 mailbox 循环已退出,App quiescent)。
        app.deinit();
        std.process.exit(code);
    }

    // `GET /health` reports exactly what `--version` prints (#251). The
    // buffer lives in this frame, which every serving path below leaves only
    // through std.process.exit.
    var version_buffer: [version_info.MAX_VERSION_LEN]u8 = undefined;
    const running_version = version_info.fullVersion(&version_buffer, VERSION, version_info.BuildInfo.fromOptions(build_options));

    frontend.vtable.host(frontend.ctx, app, gpa, &config, api_key, running_version);

    // U8:`--resume-response <json>` → 恢复挂起的 session(read suspend.json→resumeRun),不进 REPL。
    if (config.resume_response) |resp| {
        const code = headless.resumeSuspended(app, gpa, resp, config.json_output) catch |err| blk: {
            std.debug.print("error: headless resume setup failed: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
        app.deinit(); // 同上:reap MCP/LSP 子进程(恢复运行已结束,quiescent)
        std.process.exit(code);
    }

    // Headless 模式：`-p "..."` / stdin pipe → 跑单次 prompt 后退出，不进 REPL。
    if (config.prompt) |p| {
        var model_failure: ?api_model_error.Detail = null;
        const code = headless.run(app, gpa, p, config.images, config.json_output, &model_failure) catch |err| blk: {
            std.debug.print("error: headless setup failed: {s}\n", .{@errorName(err)});
            break :blk 1;
        };
        if (model_failure) |*failure| printNextStep(app, allocator, failure);
        app.deinit(); // 同上:headless 一样跑 MCP/LSP,同款孤儿病(agent loop 已结束,quiescent)
        std.process.exit(code);
    }

    try frontend.vtable.interact(frontend.ctx, app, gpa, &config);
}

pub const teamwork_mcp_host: ?teamwork_command.McpHost = .{ .serveFn = serveTeamworkMcp };

fn serveTeamworkMcp(gpa: std.mem.Allocator, run: *@import("metacodes-internal").teamwork.runtime.Run) !void {
    var server = teamwork_mcp_server.Server.init(gpa, run);
    try server.serve();
}

/// 测试钩子:暴露 parseArgs 给 L2(base_url_flag_test 等)。
/// 传入 argv(含 argv[0] 占位),返回解析后的 Config。
/// 注意:不要传 --help(会 std.process.exit 杀测试)。
pub fn parseArgsForTest(argv: []const [*:0]const u8, allocator: std.mem.Allocator, print_help: *const fn () void) types.Config {
    var config = types.Config{};
    if (builtin.os.tag == .windows) {
        // Windows 的 Args.Vector 是整条 WTF-16 命令行(非 argv 数组):用平台层
        // buildWindowsCmdline 拼接(引号规则与 CommandLineToArgvW 往返一致),
        // 再走 allocator 版迭代器。parseArgsInto 对存入 Config 的字符串都 dupe,
        // 迭代器 deinit 后不悬垂。
        const opt_argv = allocator.alloc(?[*:0]const u8, argv.len) catch @panic("OOM");
        defer allocator.free(opt_argv);
        for (argv, opt_argv) |src, *dst| dst.* = src;
        const cmdline_w = @import("metacodes-internal").platform.process.buildWindowsCmdline(allocator, opt_argv) catch @panic("OOM");
        defer allocator.free(cmdline_w);
        var args = std.process.Args.iterateAllocator(.{ .vector = cmdline_w }, allocator) catch
            @panic("args iterate failed");
        defer args.deinit();
        parseArgsInto(&config, &args, allocator, print_help);
    } else {
        var args = std.process.Args.iterate(.{ .vector = argv });
        parseArgsInto(&config, &args, allocator, print_help);
    }
    return config;
}

/// 可移植 argv 迭代器。POSIX:`iterate`(vector,零分配);Windows:`iterateAllocator`——
/// `std.process.Args.iterate` 在 Windows 是 @compileError(须 allocator 版解析 WTF-8 命令行)。
/// 返回迭代器的 deinit 在 POSIX 无操作、Windows 释放内部缓冲 → 调用方一律 `defer it.deinit()`。
pub fn argsIter(init: std.process.Init) std.process.Args.Iterator {
    if (builtin.os.tag == .windows) {
        return std.process.Args.iterateAllocator(init.minimal.args, init.gpa) catch |e|
            std.debug.panic("args init failed: {s}", .{@errorName(e)});
    }
    return std.process.Args.iterate(init.minimal.args);
}

/// 据 model 名前缀推断 provider 协议(纯函数,无 env)。gpt*/o1*/o3* → openai,gemini* → gemini,
/// 其余 anthropic。env METACODES_PROVIDER 在 main 里显式覆盖此推断。
/// Resolve `--provider/--channel/--offer` into a concrete route and apply it.
///
/// The registry owns endpoint construction, protocol choice, wire model id, and
/// the auth scheme, so nothing downstream has to re-derive them. A provider,
/// channel, offer, or `--base-url` the profile rejects exits before any request
/// is built rather than silently degrading to another endpoint.
fn applyProviderRoute(
    config: *types.Config,
    allocator: std.mem.Allocator,
    profile_name: ?[]const u8,
) void {
    const startup = @import("metacodes-internal").provider.startup;
    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        std.process.exit(2);
    };
    defer host.destroy();
    const registry = &host.registry;

    const outcome = startup.resolve(allocator, registry, .{
        .provider = profile_name,
        .channel = config.provider_channel,
        .offer_id = config.provider_offer,
        .model = if (config.model_explicit) config.model else null,
        .base_url = config.base_url,
    }) catch {
        std.debug.print("error: out of memory while resolving the provider route\n", .{});
        std.process.exit(2);
    };

    applyStartupOutcome(config, allocator, outcome);
}

pub const MetaskSearch = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    session: *?provider_oauth_mod.Session,
};

pub const MetaskList = struct {
    gateway: []const u8,
    body: []const u8,
};

pub const PinMissing = struct {
    why: []const u8,
    sign_in_again: ?startup_order.SignIn = null,
};

pub const PinLookup = union(enum) {
    found: ?MetaskList,
    missing: PinMissing,
};

pub const StoredLookup = struct {
    pin: []const u8,
    config_path: []const u8,
    lookup: PinLookup,
};

pub fn applyStoredDefault(config: *types.Config, allocator: std.mem.Allocator, metask: ?MetaskSearch) bool {
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const stored = lookUpStoredDefault(scratch, config.*, metask) orelse return applyStoredSelection(config, allocator, null);
    return switch (stored.lookup) {
        .found => |list| applyStoredSelection(config, allocator, list),
        .missing => |missing| failUnavailableDefault(scratch, .{ .pin = stored.pin, .why = missing.why, .sign_in_again = missing.sign_in_again }, stored.config_path, metask != null),
    };
}

pub fn lookUpStoredDefault(allocator: std.mem.Allocator, config: types.Config, metask: ?MetaskSearch) ?StoredLookup {
    var store = provider_config_store.Store.initHome(allocator, config.state_root) catch return null;
    defer store.deinit();
    var document = store.load() catch return null;
    defer document.deinit();
    const selection = document.global_selection orelse return null;
    return .{
        .pin = storedPin(allocator, selection.target) catch "it",
        .config_path = allocator.dupe(u8, store.path) catch "config.json",
        .lookup = lookUpPin(allocator, config, selection, metask),
    };
}

pub const PinOutlook = union(enum) {
    kept: []const u8,
    looks_up: LookUp,
    unavailable,

    pub const LookUp = struct { metask: bool, openrouter: bool };
};

pub fn storedPinOutlook(arena: std.mem.Allocator, config: types.Config, metask_session: bool) PinOutlook {
    var store = provider_config_store.Store.initHome(arena, config.state_root) catch return .unavailable;
    defer store.deinit();
    var document = store.load() catch return .unavailable;
    defer document.deinit();
    const selection = document.global_selection orelse return .unavailable;
    const host = buildProviderHost(arena) orelse return .unavailable;
    defer host.destroy();
    if (metask_session) if (keptMetaskList(arena, config.state_root)) |list| {
        host.ingestMetask(list.gateway, list.body, .messages_and_chat) catch {};
        if (routeLabel(arena, host, selection)) |label| return .{ .kept = label };
    };
    const openrouter = std.c.getenv("METACODES_NO_PROBE") == null and
        openrouter_catalog.keptAge(arena, config.state_root) == .none and openRouterKeyPresent(arena, config);
    if (!metask_session and !openrouter) return .unavailable;
    return .{ .looks_up = .{ .metask = metask_session, .openrouter = openrouter } };
}

fn keptMetaskList(arena: std.mem.Allocator, state_root: []const u8) ?MetaskList {
    var session = provider_oauth_mod.Session.initHome(arena, state_root, provider_ids_mod.Slug.lit("metask")) catch return null;
    defer session.deinit();
    if (!(session.load() catch false)) return null;
    const tokens = session.tokens orelse return null;
    const stored_gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse return null;
    const gateway = arena.dupe(u8, stored_gateway) catch return null;
    const url = metask_session_list.modelsUrl(arena, gateway) catch return null;
    return .{ .gateway = gateway, .body = metask_session_list.kept(arena, state_root, url) orelse return null };
}

fn routeLabel(arena: std.mem.Allocator, host: *provider_host.Host, selection: provider_selection.RuntimeSelection) ?[]const u8 {
    const outcome = provider_startup.resolveSelection(arena, &host.registry, selection) catch return null;
    const route = switch (outcome) {
        .route => |value| value,
        .failure => return null,
    };
    const provider_name = if (host.registry.findById(route.provider_id)) |profile| profile.display_name else route.provider_id.slice();
    return std.fmt.allocPrint(arena, "{s} · {s}", .{ provider_name, route.request_model_id }) catch null;
}

fn openRouterKeyPresent(arena: std.mem.Allocator, config: types.Config) bool {
    const credential = resolveProviderScopedCredentialReporting(arena, config, "openrouter", .keys_only) catch return false;
    std.crypto.secureZero(u8, credential.secret);
    arena.free(credential.secret);
    return true;
}

pub fn metaskGatewayDefault(allocator: std.mem.Allocator, io: std.Io, state_root: []const u8) ?[]const u8 {
    var store = provider_config_store.Store.initHome(allocator, state_root) catch return null;
    defer store.deinit();
    var document = store.load() catch return null;
    defer document.deinit();
    const selection = document.global_selection orelse return null;
    const host = buildProviderHost(allocator) orelse return null;
    defer host.destroy();
    if (!unresolvedIn(allocator, host, selection)) return null;
    if (keptMetaskList(allocator, state_root)) |list| if (host.ingestMetask(list.gateway, list.body, .messages_and_chat)) |_| {
        if (!unresolvedIn(allocator, host, selection)) return storedPin(allocator, selection.target) catch null;
    } else |_| {};
    var session: ?provider_oauth_mod.Session = null;
    defer if (session) |*value| value.deinit();
    return switch (lookInMetask(allocator, host, state_root, selection, .{ .io = io, .gpa = allocator, .session = &session })) {
        .found => storedPin(allocator, selection.target) catch null,
        .missing, .no_session => null,
    };
}

pub fn forgetStoredDefault(allocator: std.mem.Allocator, state_root: []const u8, pin: []const u8) bool {
    var store = provider_config_store.Store.initHome(allocator, state_root) catch return false;
    defer store.deinit();
    var document = store.load() catch return false;
    defer document.deinit();
    const selection = document.global_selection orelse return false;
    if (!std.mem.eql(u8, storedPin(allocator, selection.target) catch return false, pin)) return false;
    const outcome = provider_config_store.clearGlobalSelection(&store, null) catch return false;
    return outcome.cleared;
}

pub fn applyStoredSelection(config: *types.Config, allocator: std.mem.Allocator, list: ?MetaskList) bool {
    var store = provider_config_store.Store.initHome(allocator, config.state_root) catch return false;
    defer store.deinit();

    var document = store.load() catch |err| {
        // Unreadable is not "absent": say so rather than quietly ignoring a
        // selection that may well be in there.
        std.debug.print(
            "warning: <state root>/config.json could not be read ({s}); " ++
                "any stored provider selection is being ignored\n",
            .{@errorName(err)},
        );
        return false;
    };
    defer document.deinit();
    const selection = document.global_selection orelse return false;

    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        std.process.exit(2);
    };
    defer host.destroy();
    if (list) |found| host.ingestMetask(found.gateway, found.body, .messages_and_chat) catch {};
    if (unresolvedIn(allocator, host, selection)) _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
    applyStartupOutcome(config, allocator, resolveStoredSelection(allocator, host, selection));
    return true;
}

pub fn lookUpPin(allocator: std.mem.Allocator, config: types.Config, selection: provider_selection.RuntimeSelection, metask: ?MetaskSearch) PinLookup {
    const host = buildProviderHost(allocator) orelse return .{ .found = null };
    defer host.destroy();
    if (!unresolvedIn(allocator, host, selection)) return .{ .found = null };
    var looked: std.ArrayList([]const u8) = .empty;
    var sign_in_again: ?startup_order.SignIn = null;
    if (metask) |search| switch (lookInMetask(allocator, host, config.state_root, selection, search)) {
        .found => |list| return .{ .found = list },
        .missing => |missing| {
            looked.append(allocator, missing.why) catch {};
            sign_in_again = missing.sign_in_again;
        },
        .no_session => {},
    };
    switch (fetchMissingOpenRouterListing(allocator, config)) {
        .skipped => {},
        .kept => {
            _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
            if (!unresolvedIn(allocator, host, selection)) return .{ .found = null };
            looked.append(allocator, "OpenRouter's model list does not have it") catch {};
        },
        .failed => |failure| if (failure == .refused) {
            looked.append(allocator, "OpenRouter refused its key when its model list was requested") catch {};
            sign_in_again = sign_in_again orelse .openrouter;
        } else {
            looked.append(allocator, std.fmt.allocPrint(allocator, "OpenRouter's model list could not be downloaded ({s})", .{missingListingWords(failure)}) catch "OpenRouter's model list could not be downloaded") catch {};
        },
        .timed_out => looked.append(allocator, std.fmt.comptimePrint("OpenRouter's model list could not be downloaded (no answer within {d} s)", .{MISSING_LISTING_WAIT_MS / 1000})) catch {},
    }
    if (looked.items.len == 0) return .{ .missing = .{ .why = "no model list on this machine has it" } };
    return .{ .missing = .{ .why = std.mem.join(allocator, "; ", looked.items) catch looked.items[0], .sign_in_again = sign_in_again } };
}

fn unresolvedIn(allocator: std.mem.Allocator, host: *provider_host.Host, selection: provider_selection.RuntimeSelection) bool {
    const outcome = provider_startup.resolveSelection(allocator, &host.registry, selection) catch return false;
    switch (outcome) {
        .route => |route| {
            var owned = route;
            owned.deinit();
            return false;
        },
        .failure => |failure| return failure == .unresolved_selection,
    }
}

const MetaskLookup = union(enum) {
    found: MetaskList,
    missing: PinMissing,
    no_session,
};

fn lookInMetask(allocator: std.mem.Allocator, host: *provider_host.Host, state_root: []const u8, selection: provider_selection.RuntimeSelection, search: MetaskSearch) MetaskLookup {
    const session = loadStartupMetask(search.session, search.gpa, state_root) catch return .no_session;
    const tokens = session.tokens orelse return .no_session;
    const stored_gateway = (metask_oauth_mod.modelGateway(tokens.gateway_url) catch null) orelse
        return .{ .missing = .{ .why = "the Metask session names no model gateway", .sign_in_again = .metask } };
    const gateway = allocator.dupe(u8, stored_gateway) catch return .{ .missing = .{ .why = "out of memory" } };
    const url = metask_session_list.modelsUrl(allocator, gateway) catch return .{ .missing = .{ .why = "out of memory" } };
    const unfetched: PinMissing = switch (fetchCurrentMetaskList(allocator, session, search.io, url)) {
        .body => |body| listed: {
            host.ingestMetask(gateway, body, .messages_and_chat) catch break :listed .{ .why = "its answer was not a model list" };
            if (unresolvedIn(allocator, host, selection)) return .{ .missing = .{ .why = "Metask's model list does not have it" } };
            return .{ .found = .{ .gateway = gateway, .body = body } };
        },
        .failed => |missing| missing,
    };
    const kept = metask_session_list.kept(allocator, state_root, url) orelse return .{ .missing = .{
        .why = std.fmt.allocPrint(allocator, "Metask's model list could not be fetched ({s}), and none is kept on this machine", .{unfetched.why}) catch unfetched.why,
        .sign_in_again = unfetched.sign_in_again,
    } };
    const kept_lacks = if (host.ingestMetask(gateway, kept, .messages_and_chat)) |_| unresolvedIn(allocator, host, selection) else |_| true;
    if (!kept_lacks) return .{ .found = .{ .gateway = gateway, .body = kept } };
    return .{ .missing = .{
        .why = std.fmt.allocPrint(allocator, "Metask's model list could not be fetched ({s}), and the copy kept on this machine does not have it", .{unfetched.why}) catch unfetched.why,
        .sign_in_again = unfetched.sign_in_again,
    } };
}

const MetaskListFetch = union(enum) {
    body: []u8,
    failed: PinMissing,
};

fn fetchCurrentMetaskList(allocator: std.mem.Allocator, session: *provider_oauth_mod.Session, io: std.Io, url: []const u8) MetaskListFetch {
    const bearer = resolveMetaskBearer(session, io) catch |err| return .{ .failed = sessionMiss(err) };
    defer provider_oauth_mod.secureFree(session.allocator, bearer);
    var fetched = fetchMetaskListing(allocator, io, url, bearer);
    if (fetched == .refused) {
        var site_buf: [1024]u8 = undefined;
        const token_url = metask_oauth_mod.tokenUrl(metask_oauth_mod.siteUrl(), &site_buf) catch
            return .{ .failed = .{ .why = "the Metask sign-in was refused", .sign_in_again = .metask } };
        var exchange = oauth_exchange_mod.MetaskHttpExchange{ .allocator = session.allocator, .io = io, .token_url = token_url };
        const renewed = session.refreshIfStale(util_time.nowUnix(), exchange.exchange(), bearer) catch |err| return .{ .failed = sessionMiss(err) };
        defer provider_oauth_mod.secureFree(session.allocator, renewed);
        fetched = fetchMetaskListing(allocator, io, url, renewed);
    }
    return switch (fetched) {
        .body => |body| .{ .body = body },
        .refused => .{ .failed = .{ .why = "the Metask sign-in was refused", .sign_in_again = .metask } },
        .failed => |reason| .{ .failed = .{ .why = reason } },
    };
}

const MetaskListingFetch = union(enum) {
    body: []u8,
    refused,
    failed: []const u8,
};

fn fetchMetaskListing(allocator: std.mem.Allocator, io: std.Io, url: []const u8, bearer: []const u8) MetaskListingFetch {
    const fetched = api_catalog_fetch.fetchModelPages(allocator, io, .{
        .url = url,
        .bearer = bearer,
        .timeout_ms = models_cache.STARTUP_WAIT_MS,
    }) catch |err| return switch (err) {
        error.Unauthorized => .refused,
        error.RateLimited => .{ .failed = "rate limited" },
        error.TimedOut => .{ .failed = std.fmt.comptimePrint("no answer within {d} s", .{models_cache.STARTUP_WAIT_MS / 1000}) },
        error.HttpError => .{ .failed = "server error" },
        error.TooLarge => .{ .failed = "the list is too large" },
        else => .{ .failed = "no connection" },
    };
    return .{ .body = fetched.body };
}

fn sessionMiss(err: MetaskSessionError) PinMissing {
    return switch (err) {
        error.NoSession, error.NoTokens => .{ .why = "the Metask session holds no token", .sign_in_again = .metask },
        error.RefreshRejected => .{ .why = "the Metask sign-in has expired", .sign_in_again = .metask },
        error.GatewayChanged => .{ .why = "Metask's model gateway changed; start again to use the saved session" },
        error.RefreshFailed => .{ .why = "no connection while renewing the Metask session" },
        error.MalformedTokenResponse => .{ .why = "Metask's answer to renewing the session was not understood" },
        error.OutOfMemory, error.PersistFailed, error.NoHome, error.PathTooLong => .{ .why = "the renewed Metask session could not be saved" },
    };
}

fn failUnavailableDefault(allocator: std.mem.Allocator, unavailable: StoredDefault.Unavailable, config_path: []const u8, metask_session: bool) noreturn {
    const command = invokedCommand(allocator);
    std.debug.print("error: the default model stored with /model ({s}) cannot be used: {s}.\n", .{ unavailable.pin, unavailable.why });
    if (unavailable.sign_in_again) |sign_in| {
        std.debug.print("Sign in again with `{s} login{s}`, pass --provider/--model to choose another route, or remove \"global_selection\" from {s}\n", .{ command, sign_in.loginArguments(), config_path });
    } else if (metask_session) {
        std.debug.print("Pass --provider/--model to choose another route (`{s} --provider metask` starts on your Metask sign-in without it), choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{ command, command, config_path });
    } else {
        std.debug.print("Pass --provider/--model to choose another route, choose another default with /model in `{s}`, or remove \"global_selection\" from {s}\n", .{ command, config_path });
    }
    std.process.exit(2);
}

fn unavailableDefaultAlert(arena: std.mem.Allocator, unavailable: StoredDefault.Unavailable, instead: ?StartRoute) ?[]const u8 {
    const next = if (unavailable.sign_in_again) |sign_in|
        std.fmt.allocPrint(arena, "sign in again with {s}, or choose another default with /model", .{sign_in.slashCommand()}) catch return null
    else
        "choose another default with /model";
    const route = instead orelse return std.fmt.allocPrint(arena, "The default model stored with /model ({s}) cannot be used: {s}; {s}.", .{ unavailable.pin, unavailable.why, next }) catch null;
    var buf: [256]u8 = undefined;
    const line = route_state_mod.modelLine(&buf, .{ .bound = route.origin }, route.model);
    return std.fmt.allocPrint(arena, "The default model stored with /model ({s}) cannot be used: {s}. This session uses {s}; {s}.", .{ unavailable.pin, unavailable.why, line, next }) catch null;
}

const renewal_failed_alert = "The Metask sign-in could not be renewed: Metask cannot be reached or did not answer. Requests fail until it can be renewed.";

fn resolveStoredSelection(
    allocator: std.mem.Allocator,
    host: *provider_host.Host,
    selection: provider_selection.RuntimeSelection,
) provider_startup.Outcome {
    return provider_startup.resolveSelection(allocator, &host.registry, selection) catch {
        std.debug.print("error: out of memory while resolving the stored provider selection\n", .{});
        std.process.exit(2);
    };
}

pub const MissingListing = union(enum) {
    skipped,
    kept,
    failed: openrouter_catalog.Failure,
    timed_out,
};

pub const MISSING_LISTING_WAIT_MS: u64 = 30_000;

pub fn fetchMissingOpenRouterListing(allocator: std.mem.Allocator, config: types.Config) MissingListing {
    if (std.c.getenv("METACODES_NO_PROBE") != null) return .skipped;
    if (openrouter_catalog.keptAge(allocator, config.state_root) != .none) return .skipped;
    const credential = resolveProviderScopedCredentialReporting(allocator, config, "openrouter", .keys_only) catch return .skipped;
    defer {
        std.crypto.secureZero(u8, credential.secret);
        allocator.free(credential.secret);
    }
    std.debug.print("Downloading OpenRouter's model list for the stored default model…\n", .{});
    const refresh = openrouter_catalog.Refresh.start(credential.secret, config.state_root, .{}) catch return .{ .failed = .other };
    defer refresh.release();
    var waited_ms: u64 = 0;
    while (!refresh.finished()) {
        if (waited_ms >= MISSING_LISTING_WAIT_MS) {
            refresh.supersede();
            return .timed_out;
        }
        util_time.sleepMs(100);
        waited_ms += 100;
    }
    return if (refresh.kept()) .kept else .{ .failed = refresh.failureReason() };
}

fn missingListingWords(failure: openrouter_catalog.Failure) []const u8 {
    return switch (failure) {
        .connection => "no connection",
        .interrupted => "answer cut off",
        .refused => "key refused",
        .busy => "rate limited",
        .server_error => "server error",
        .not_a_list => "not a model list",
        .too_large => "list too large",
        .other => "unexpected error",
    };
}

/// `<state root>/.env` (#486), read once at startup. The provider runtime
/// that decides which names it may set is built only when there is a file
/// to judge, so a start without one does no extra work. `gpa` owns the
/// result (the read buffer goes back at once); `arena` the allowlist.
pub fn loadLocalConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, state_root: []const u8) state_env_mod.Loaded {
    const allowlist: state_env_mod.Allowlist = if (state_env_mod.exists(state_root)) localConfigAllowlist(arena) else .{};
    return state_env_mod.load(gpa, state_root, allowlist) catch {
        std.debug.print("error: out of memory while reading {s}{c}{s}\n", .{ state_root, std.fs.path.sep, state_env_mod.file_name });
        std.process.exit(2);
    };
}

/// The names `<state root>/.env` may set, from the provider runtime a
/// session builds (`buildProviderHost`) and the config.json it read.
pub fn localConfigAllowlist(arena: std.mem.Allocator) state_env_mod.Allowlist {
    const host = buildProviderHost(arena) orelse return .{};
    defer host.destroy();
    var store = provider_config_store.Store.initHome(arena, hostRoot()) catch
        return state_env_mod.allowlistFrom(arena, host.registry.profiles.items, null, null) catch .{};
    defer store.deinit();
    const text: ?[]u8 = store.readText() catch null;
    defer if (text) |bytes| arena.free(bytes);
    var document: ?provider_config_doc.Document = store.load() catch null;
    defer if (document) |*value| value.deinit();
    return state_env_mod.allowlistFrom(arena, host.registry.profiles.items, if (document) |*value| value else null, text) catch .{};
}

/// Says once what of `<state root>/.env` is not read: a file that cannot be,
/// and the names it sets that are ignored (never a value). To the log only
/// while the TUI owns the terminal; `metacodes doctor` shows the same.
fn warnLocalConfig(allocator: std.mem.Allocator, local: *const state_env_mod.Loaded, to: enum { stderr, log }) void {
    const log = @import("metacodes-internal").util.log;
    const quiet = to == .log;
    const problem: ?[]const u8 = switch (local.status) {
        .unreadable => "cannot be read",
        .not_a_file => "is not a regular file",
        .too_large => "is larger than " ++ std.fmt.comptimePrint("{d}", .{state_env_mod.max_file_bytes / 1024}) ++ " KiB",
        .absent, .read, .no_state_root => null,
    };
    if (problem) |what| {
        if (quiet)
            log.warn("config", "{s} {s}; nothing in it is read", .{ local.path, what })
        else
            std.debug.print("warning: {s} {s}; nothing in it is read\n", .{ local.path, what });
    }
    const summary = (local.ignoredSummary(allocator) catch null) orelse return;
    defer allocator.free(summary);
    if (quiet) log.warn("config", "{s}", .{summary}) else std.debug.print("warning: {s}\n", .{summary});
}

/// Level 7's other way in, after the sign-in hint: where this install's
/// `.env` is, the template beside it when an install wrote one, and which
/// providers' keys the file holds when it names none of them.
fn printLocalConfigHint(local: *const state_env_mod.Loaded, unchosen: []const []const u8) void {
    if (local.path.len == 0) return;
    var template_buf: [std.fs.max_path_bytes + 16]u8 = undefined;
    std.debug.print(local_config_hint, .{
        .path = local.path,
        .template = localTemplateNote(local.path, &template_buf),
        .guide = state_env_mod.guide_url,
    });
    if (unchosen.len == 0) return;
    std.debug.print("{s} holds keys for several providers (", .{local.path});
    for (unchosen, 0..) |id, index| std.debug.print("{s}{s}", .{ if (index == 0) "" else ", ", id });
    std.debug.print(") and names none: add {s}=<id> to choose one.\n", .{state_env_mod.provider_variable});
}

/// The notices said once under the banner, one per line; null when none
/// is set. In `arena` (a notice alone is returned as it is).
fn joinNotices(arena: std.mem.Allocator, notices: []const ?[]const u8) ?[]const u8 {
    var first: ?[]const u8 = null;
    var out: std.Io.Writer.Allocating = .init(arena);
    var count: usize = 0;
    for (notices) |maybe| {
        const notice = maybe orelse continue;
        if (count == 0) first = notice;
        if (count > 0) out.writer.writeByte('\n') catch return first;
        out.writer.writeAll(notice) catch return first;
        count += 1;
    }
    return if (count <= 1) first else out.written();
}

/// What the TUI says once under its banner when `.env` holds keys of
/// several providers and names none (#486): which ones, by display name, and
/// that `/model` chooses (`route_state.writeUnchosenLocalNotice`). In `arena`.
fn unchosenLocalNotice(arena: std.mem.Allocator, ids: []const []const u8) ?[]const u8 {
    if (ids.len == 0) return null;
    const names = arena.alloc([]const u8, ids.len) catch return null;
    const host = buildProviderHost(arena);
    defer if (host) |built| built.destroy();
    for (ids, names) |id, *name| {
        const profile = if (host) |built| built.registry.find(id) else null;
        name.* = if (profile) |found| (arena.dupe(u8, found.display_name) catch id) else id;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    route_state_mod.writeUnchosenLocalNotice(&out.writer, names) catch return null;
    return out.written();
}

/// ` (template: <dir>/.env.example)` when that file exists, else "".
fn localTemplateNote(env_path: []const u8, buf: []u8) []const u8 {
    const dir = std.fs.path.dirname(env_path) orelse return "";
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const template = std.fmt.bufPrintZ(&path_buf, "{s}{c}{s}", .{ dir, std.fs.path.sep, state_env_mod.example_file_name }) catch return "";
    if (!pfs.exists(template.ptr)) return "";
    return std.fmt.bufPrint(buf, " (template: {s})", .{template}) catch "";
}

/// Whether the default stored by `/model` can serve this start: its route
/// resolves and its provider has a credential (`storedDefaultOn`). Nothing is
/// printed and nothing sent; the strings live in `arena`.
fn storedDefault(arena: std.mem.Allocator, config: types.Config, metask_key_present: bool) StoredDefault {
    var store = provider_config_store.Store.initHome(arena, hostRoot()) catch return .none;
    defer store.deinit();
    var document = store.load() catch return .unreadable;
    defer document.deinit();
    const selection = document.global_selection orelse return .none;
    const host = buildProviderHost(arena) orelse return .{ .usable = .{} };
    defer host.destroy();
    return storedDefaultOn(arena, config, metask_key_present, &host.registry, selection);
}

/// `storedDefault` once the stored selection is read, judged against
/// `registry`. A Metask default needs a Metask device-code session or a Metask
/// key (`metask_key_present`, the historical path's own sign-in): that is what
/// a named Metask route authenticates with. Another provider's needs a key, or
/// its own sign-in, which counts by being stored (`providerSignInStored`), the
/// way the Metask session does: refreshing it here would send a request from
/// `login status` and pass the default over whenever the refresh failed. A
/// start refreshes it when it uses it. Pub for the component test that gives
/// the provider a token endpoint of its own.
pub fn storedDefaultOn(
    arena: std.mem.Allocator,
    config: types.Config,
    metask_key_present: bool,
    registry: *const provider_registry.ProviderRegistry,
    selection: provider_selection.RuntimeSelection,
) StoredDefault {
    const outcome = provider_startup.resolveSelection(arena, registry, selection) catch return .{ .usable = .{} };
    const route = switch (outcome) {
        .failure => |failure| return switch (failure) {
            .unresolved_selection => |target| .{ .unresolved = storedPin(arena, target) catch return .{ .usable = .{} } },
            else => .{ .usable = .{} },
        },
        .route => |value| value,
    };
    const provider_name = if (registry.findById(route.provider_id)) |profile| profile.display_name else route.provider_id.slice();
    const label = std.fmt.allocPrint(arena, "{s} · {s}", .{ provider_name, route.request_model_id }) catch return .{ .usable = .{} };
    const usable: StoredDefault.Usable = .{
        .label = label,
        .provider = arena.dupe(u8, route.provider_id.slice()) catch null,
    };
    if (route.provider_id.eqlText("metask")) {
        if (metask_key_present) return .{ .usable = usable };
        // The browser sign-in's key serves a stored Metask default too
        // (`browserSignInKey`), the way it serves the historical path.
        if (browserSignInKey(arena, config.state_root)) |key| {
            std.crypto.secureZero(u8, key);
            arena.free(key);
            return .{ .usable = usable };
        }
        var session = provider_oauth_mod.Session.initHome(arena, config.state_root, provider_ids_mod.Slug.lit("metask")) catch
            return .{ .lacks_credential = label };
        defer session.deinit();
        return if (session.load() catch false) .{ .usable = usable } else .{ .lacks_credential = label };
    }
    const profile = registry.findById(route.provider_id) orelse return .{ .usable = usable };
    if (resolveProfileCredential(arena, config, profile, .keys_only)) |found| {
        std.crypto.secureZero(u8, found.secret);
        arena.free(found.secret);
        return .{ .usable = usable };
    } else |err| if (err != error.MissingCredentials) return .{ .usable = usable };
    return if (providerSignInStored(arena, config.state_root, profile)) .{ .usable = usable } else .{ .lacks_credential = label };
}

pub fn baseUrlFollowsFlag(final: ?[]const u8, flag: ?[]const u8) bool {
    const url = final orelse return false;
    const base = metaskEndpointBase(flag orelse return false);
    if (base.len == 0 or !std.mem.startsWith(u8, url, base)) return false;
    return url.len == base.len or url[base.len] == '/';
}

test "baseUrlFollowsFlag: an endpoint built from --base-url follows it, another provider's endpoint does not" {
    try std.testing.expect(baseUrlFollowsFlag("https://relay.example/v1", "https://relay.example/v1"));
    try std.testing.expect(baseUrlFollowsFlag("https://relay.example/v1/messages", "https://relay.example/v1/"));
    try std.testing.expect(baseUrlFollowsFlag("https://relay.example", "https://relay.example/v1/messages"));
    try std.testing.expect(!baseUrlFollowsFlag("https://api.provider-p.example/v1/messages", "https://relay.example"));
    try std.testing.expect(!baseUrlFollowsFlag("https://relay.example.evil/v1", "https://relay.example"));
    try std.testing.expect(!baseUrlFollowsFlag(null, "https://relay.example"));
    try std.testing.expect(!baseUrlFollowsFlag("https://relay.example", null));
}

fn keepRuntimeKeyFdFromChildren() void {
    const raw = std.c.getenv(auth.RUNTIME_API_KEY_FD_ENV) orelse return;
    const fd = std.fmt.parseInt(pfs.Fd, std.mem.span(raw), 10) catch return;
    if (fd < 3) return;
    pfs.makeCloseOnExec(fd) catch {};
}

fn storedPin(arena: std.mem.Allocator, target: provider_selection.SelectionTarget) ![]const u8 {
    return switch (target) {
        .pinned_offer => |pin| std.fmt.allocPrint(arena, "offer {s}", .{&pin.offer_id.render()}),
        .auto_route => |route| std.fmt.allocPrint(arena, "'{s}'", .{route.selector.slice()}),
    };
}

/// `METACODES_AUTH_PRECEDENCE`, which overrides `--auth-precedence`. A start
/// applies it before the startup order; `login status` (#537) does too, so
/// both judge an empty `METASK_API_KEY` the same way under `oauth-first`.
pub fn applyAuthPrecedenceEnv(config: *types.Config) void {
    if (std.c.getenv("METACODES_AUTH_PRECEDENCE")) |c| {
        if (auth.parsePrecedence(std.mem.span(c))) |p| config.auth_precedence = p;
    }
}

/// What the startup order reads (`startup_order.Facts`), for `config` as the
/// start holds it once its flags and the environment are applied (level 1),
/// `local`, the install's `.env`, and `presets`, what `presetFacts` read.
/// Reads files, sends nothing, changes nothing: a start applies the
/// decision, `login status` shows it.
pub fn startupFacts(allocator: std.mem.Allocator, config: types.Config, local: *const state_env_mod.Loaded, local_metask_key: ?[]const u8, presets: *const presets_mod.Facts) startup_order.Facts {
    const named = config.provider_profile != null or config.provider_offer != null;
    // A level above the stored default decides: the default is not judged.
    const above_default = named or presets.named == .found or presets.directory_preset == .found;
    const metask_key_requested = config.api_key != null or
        (config.auth_precedence == .api_key_first and (std.c.getenv("METASK_API_KEY") != null or local_metask_key != null));
    return .{
        .named = named,
        .preset = presets.named,
        .directory_preset = presets.directory_preset,
        .stored_default = if (above_default or !presets.global_default) .none else storedDefault(allocator, config, metask_key_requested),
        .metask_key = metaskSignInPresent(allocator, config, local_metask_key),
        .metask_key_requested = metask_key_requested,
        .metask_session = metaskSessionStored(allocator, config.state_root),
        .local_preset = presets.local_preset,
        .local = local.choice(),
        .global_default = presets.global_default,
        .metask_key_handed = config.api_key != null or std.c.getenv(auth.RUNTIME_API_KEY_FD_ENV) != null,
    };
}

/// Levels 2, 3 and 6 of the startup order (#489): the preset `--preset` (or
/// `METACODES_PRESET` in the shell) names, the one the working directory
/// remembers, and `METACODES_PRESET` in `local`, each judged against
/// config.json (`packages/runner/src/app/presets.zig`). `with_routes` names each found
/// preset's route (`login status`), which builds the provider runtime once
/// more. Reads files, sends nothing; everything is in `arena`.
pub fn presetFacts(arena: std.mem.Allocator, config: types.Config, local: *const state_env_mod.Loaded, with_routes: bool) presets_mod.Facts {
    var inputs: presets_mod.Inputs = .{
        .flag = config.preset,
        .local = local.get(state_env_mod.preset_variable),
        .cwd = @import("metacodes-internal").util.fs.getCwd(arena) catch null,
    };
    var store = provider_config_store.Store.initHome(arena, hostRoot()) catch
        return presets_mod.gather(arena, inputs) catch presetFactsOutOfMemory();
    defer store.deinit();
    inputs.config_path = store.path;
    var loaded = store.load();
    defer if (loaded) |*document| document.deinit() else |_| {};
    if (loaded) |*document| {
        inputs.document = .{ .read = document };
    } else |err| {
        inputs.document = .{ .unreadable = @errorName(err) };
        if (store.readText() catch null) |text| {
            defer arena.free(text);
            inputs.unreadable_global_default = provider_config_doc.globalDefaultIn(arena, text);
        }
    }
    const host: ?*provider_host.Host = if (with_routes and inputs.document == .read) buildProviderHost(arena) else null;
    defer if (host) |value| value.destroy();
    if (host) |value| inputs.registry = &value.registry;
    var facts = presets_mod.gather(arena, inputs) catch presetFactsOutOfMemory();
    facts.config_path = arena.dupe(u8, store.path) catch presetFactsOutOfMemory();
    return facts;
}

fn presetFactsOutOfMemory() noreturn {
    std.debug.print("error: out of memory while reading the presets\n", .{});
    std.process.exit(2);
}

/// A preset this start was asked for that config.json does not define
/// (#489): `-p`, `serve`, `--web` and the rest stop, listing the presets
/// there; the interactive TUI starts as if it had not been named and says so
/// once under its banner (the returned notice).
fn presetNotice(
    allocator: std.mem.Allocator,
    config: types.Config,
    facts: *const presets_mod.Facts,
    unknown: startup_order.Unknown,
    env_path: []const u8,
) ?[]const u8 {
    const report = (presets_mod.unknownReport(allocator, facts, unknown, env_path) catch presetFactsOutOfMemory()) orelse return null;
    if (!(interactiveRepl(config) and platform_term.isatty(0))) {
        std.debug.print("error: {s}\n", .{report});
        std.process.exit(2);
    }
    return std.fmt.allocPrint(allocator, "{s}\nStarted without it.", .{report}) catch report;
}

fn unchosenDirectoryError(arena: std.mem.Allocator, facts: *const presets_mod.Facts) []const u8 {
    const directory = if (facts.directory.len > 0) facts.directory else "the working directory";
    const config_path = if (facts.config_path.len > 0) facts.config_path else "config.json";
    if (facts.unreadable) |why| return std.fmt.allocPrint(arena, "error: {s} cannot be read ({s}), so no preset can be looked up, and it sets \"global_default\": false, so nothing is chosen for this directory.\n" ++
        "Name one for this run with --provider <id> or --offer <id>, or correct {s}.\n", .{ config_path, why, config_path }) catch
        "error: nothing is chosen for this directory (global_default is false in config.json)\n";
    const listed = if (facts.defined.len == 0) "" else std.fmt.allocPrint(arena, " (presets: {s})", .{std.mem.join(arena, ", ", facts.defined) catch ""}) catch "";
    return std.fmt.allocPrint(arena, "error: {s} remembers no preset, and {s} sets \"global_default\": false, so nothing is chosen for this directory.\n" ++
        "Name one for this run with --preset <name>{s}, --provider <id> or --offer <id>, or remember a preset for it under directory_presets.\n", .{ directory, config_path, listed }) catch
        "error: nothing is chosen for this directory (global_default is false in config.json)\n";
}

/// Levels 2, 3 and 6 (#489): the preset that decided names the route the
/// way `--provider`, `--channel`, `--model` (or `--offer`) and
/// `--reasoning-effort` would; a flag the start was given keeps its field.
fn applyDecidedPreset(
    config: *types.Config,
    allocator: std.mem.Allocator,
    local: *const state_env_mod.Loaded,
    facts: *const presets_mod.Facts,
    decision: startup_order.Decision,
    metask: ?MetaskSearch,
) PresetOutcome {
    const found = facts.decided(decision) orelse return .none;
    const selection = facts.selection(found.name) orelse return .none;
    // `.env`'s METACODES_MODEL is `--model` for the file's own choice.
    if (decision == .local_preset and !config.model_explicit) if (local.get(state_env_mod.model_variable)) |model| {
        config.model = model;
        config.model_explicit = true;
    };
    const host = buildProviderHost(allocator) orelse {
        std.debug.print("error: provider registry initialization failed\n", .{});
        std.process.exit(2);
    };
    defer host.destroy();
    var outcome = presets_mod.apply(allocator, &host.registry, selection.*, config) catch presetFactsOutOfMemory();
    if (presetUnresolved(outcome)) switch (lookUpPin(allocator, config.*, selection.*, metask)) {
        .found => |list| {
            if (list) |listed| {
                host.ingestMetask(listed.gateway, listed.body, .messages_and_chat) catch {};
            } else {
                _ = openrouter_catalog.adoptKept(host, allocator, config.state_root);
            }
            outcome = presets_mod.apply(allocator, &host.registry, selection.*, config) catch presetFactsOutOfMemory();
        },
        .missing => |missing| return .{ .unavailable = .{
            .name = found.name,
            .config_path = facts.config_path,
            .pin = storedPin(allocator, selection.target) catch "it",
            .why = missing.why,
            .sign_in_again = missing.sign_in_again,
        } },
    };
    switch (outcome) {
        .refused => |why| {
            std.debug.print("error: {s}\n", .{why.message(allocator, found.name, facts.config_path) catch "the preset cannot be applied"});
            std.process.exit(2);
        },
        .applied => |applied| @import("metacodes-internal").util.log.info("config", "preset {s}: provider {s}", .{ found.name, applied.provider }),
    }
    return .applied;
}

const PresetOutcome = union(enum) {
    none,
    applied,
    unavailable: UnavailablePreset,
};

pub const UnavailablePreset = struct {
    name: []const u8,
    config_path: []const u8,
    pin: []const u8,
    why: []const u8,
    sign_in_again: ?startup_order.SignIn = null,
};

fn presetUnresolved(outcome: anytype) bool {
    return switch (outcome) {
        .refused => |why| switch (why) {
            .unresolved => |failure| failure == .unresolved_selection,
            else => false,
        },
        .applied => false,
    };
}

fn failUnavailablePreset(allocator: std.mem.Allocator, unavailable: UnavailablePreset) noreturn {
    std.debug.print("error: the preset {s} in {s} names {s}, which cannot be used: {s}.\n", .{ unavailable.name, unavailable.config_path, unavailable.pin, unavailable.why });
    if (unavailable.sign_in_again) |sign_in| {
        std.debug.print("Sign in again with `{s} login{s}`, edit or remove the preset there, or pass --provider/--model\n", .{ invokedCommand(allocator), sign_in.loginArguments() });
    } else {
        std.debug.print("Edit or remove the preset there, or pass --provider/--model\n", .{});
    }
    std.process.exit(2);
}

fn unavailablePresetAlert(arena: std.mem.Allocator, unavailable: UnavailablePreset) ?[]const u8 {
    const sign_in = if (unavailable.sign_in_again) |provider|
        std.fmt.allocPrint(arena, "sign in again with {s}, ", .{provider.slashCommand()}) catch return null
    else
        "";
    return std.fmt.allocPrint(arena, "The preset {s} ({s}) cannot be used: {s}; {s}choose a model with /model, or edit the preset in {s}.", .{
        unavailable.name, unavailable.pin, unavailable.why, sign_in, unavailable.config_path,
    }) catch null;
}

/// The API key a browser sign-in (`metacodes login`, `/login`) stored in
/// `auth.json`, owned by `arena`; null when there is none. It authenticates a
/// stored Metask default as it authenticates the historical path (#485):
/// a `/model` "every future session" pick of a Metask route, made while
/// signed in in the browser, must not need the device-code session that a
/// named Metask route otherwise reads.
fn browserSignInKey(arena: std.mem.Allocator, state_root: []const u8) ?[]u8 {
    var stored = auth.loadDefault(arena, state_root) catch return null;
    defer stored.deinit(arena);
    // The key as it is sent: blanks around it in the file are not part of it.
    const key = std.mem.trim(u8, stored.api_key orelse return null, " \t\r\n");
    if (key.len == 0) return null;
    return arena.dupe(u8, key) catch null;
}

/// What this start uses instead of a passed-over default, for the notice.
const StartRoute = struct {
    model: []const u8,
    origin: route_state_mod.CredentialOrigin,
};

/// `The default model, DeepSeek · deepseek-v4-pro, has no key or sign-in;
/// this session uses glm-5 · Metask.` (#485, 第四节第 2 级). `instead` is
/// null when nothing else is set up either. In `arena`.
fn skippedDefaultNotice(arena: std.mem.Allocator, label: []const u8, instead: ?StartRoute) ?[]const u8 {
    const route = instead orelse return std.fmt.allocPrint(arena, "The default model, {s}, has no key or sign-in, and nothing else is set up.", .{label}) catch null;
    var buf: [256]u8 = undefined;
    const line = route_state_mod.modelLine(&buf, .{ .bound = route.origin }, route.model);
    return std.fmt.allocPrint(arena, "The default model, {s}, has no key or sign-in; this session uses {s}.", .{ label, line }) catch null;
}

/// Level 5 of the startup order: a Metask sign-in the historical path would
/// use — `--api-key`, a runtime key descriptor, `METASK_API_KEY` (the
/// environment's, or `file_key` from `.env`), or a login stored in
/// `auth.json`. A stored login that cannot be read counts, so the run says
/// why rather than quietly using another provider. The Metask session
/// (`metaskSessionStored`) is level 5 too, after these (#499, #527).
fn metaskSignInPresent(allocator: std.mem.Allocator, config: types.Config, file_key: ?[]const u8) bool {
    if (config.api_key != null) return true;
    if (std.c.getenv(auth.RUNTIME_API_KEY_FD_ENV) != null) return true;
    if (file_key != null or nonEmptyEnv(auth.METASK_API_KEY_ENV) != null) return true;
    const path = auth.authFilePath(allocator, config.state_root) catch return false;
    defer allocator.free(path);
    var stored = auth.loadFromPath(allocator, path) catch |err| return err != error.NotFound;
    defer stored.deinit(allocator);
    return stored.api_key != null or stored.oauth != null;
}

fn loadStartupMetask(slot: *?provider_oauth_mod.Session, allocator: std.mem.Allocator, state_root: []const u8) !*provider_oauth_mod.Session {
    if (slot.* == null) {
        var session = try provider_oauth_mod.Session.initHome(allocator, state_root, provider_ids_mod.Slug.lit("metask"));
        errdefer session.deinit();
        _ = try session.load();
        slot.* = session;
    }
    return &slot.*.?;
}

fn metaskEndpointBase(endpoint: []const u8) []const u8 {
    const url = std.mem.trimEnd(u8, endpoint, "/");
    for ([_][]const u8{ "/v1/messages", "/v1/chat/completions" }) |suffix| {
        if (std.mem.endsWith(u8, url, suffix)) return url[0 .. url.len - suffix.len];
    }
    return url;
}

fn applyMetaskWire(config: *types.Config, allocator: std.mem.Allocator) !void {
    const name = config.provider_profile orelse return;
    if (!std.ascii.eqlIgnoreCase(name, "metask") or !config.openai_protocol_explicit) return;
    const current = config.base_url orelse {
        std.debug.print("error: Metask gateway route has no endpoint; run `{s} login --provider metask`\n", .{invokedCommand(allocator)});
        std.process.exit(2);
    };
    const origin = app_mod.MetaskKeyRoute.gatewayOriginOf(current) orelse current;
    config.base_url = try std.fmt.allocPrint(allocator, "{s}/v1/chat/completions", .{origin});
    allocator.free(current);
    config.provider_kind = .openai;
}

fn startupMetaskGateway(allocator: std.mem.Allocator, session: *const provider_oauth_mod.Session) !?[]const u8 {
    const stored = if (session.tokens) |tokens| tokens.gateway_url orelse "" else null;
    return metask_oauth_mod.modelGateway(stored) catch |err| {
        std.debug.print("error: Metask requires a valid gateway origin from the stored session or METASK_GATEWAY_URL; run `{s} login --provider metask`\n", .{invokedCommand(allocator)});
        return err;
    };
}

/// Whether `<state root>/oauth/metask.json` holds a Metask session a start
/// can use (#499, #527): what the browser sign-in and the device code store.
fn metaskSessionStored(allocator: std.mem.Allocator, state_root: []const u8) bool {
    var session = provider_oauth_mod.Session.initHome(allocator, state_root, provider_ids_mod.Slug.lit("metask")) catch return false;
    defer session.deinit();
    return session.load() catch false;
}

/// Whether the registry this run builds knows `name` as a provider id or
/// alias. Unknown here means route resolution would refuse it too.
fn providerKnown(allocator: std.mem.Allocator, name: []const u8) bool {
    const host = buildProviderHost(allocator) orelse return true;
    defer host.destroy();
    return host.registry.find(name) != null;
}

/// `name`'s display name in the registry this run builds (`name` itself when
/// it names no provider there); in `arena`.
pub fn providerDisplayName(arena: std.mem.Allocator, name: []const u8) []const u8 {
    const host = buildProviderHost(arena) orelse return name;
    defer host.destroy();
    const profile = host.registry.find(name) orelse return name;
    return arena.dupe(u8, profile.display_name) catch name;
}

/// `name`'s display name when it is a subscription plan in the registry this
/// run builds (`ProviderProfile.subscription_plan`), else null; in `arena`.
fn subscriptionPlanName(arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    const host = buildProviderHost(arena) orelse return null;
    defer host.destroy();
    const profile = host.registry.find(name) orelse return null;
    if (!profile.subscription_plan) return null;
    return arena.dupe(u8, profile.display_name) catch null;
}

/// Whether `name` (a provider id or alias, as `--provider` takes it) is
/// Metask in the registry this run builds.
pub fn providerIsMetask(allocator: std.mem.Allocator, name: []const u8) bool {
    const host = buildProviderHost(allocator) orelse return std.ascii.eqlIgnoreCase(name, "metask");
    defer host.destroy();
    const profile = host.registry.find(name) orelse return false;
    return profile.id.eqlText("metask");
}

fn shadowedLocalNotice(arena: std.mem.Allocator, local: presets_mod.LocalRoute) ?[]const u8 {
    switch (local) {
        .provider => |chosen| {
            if (providerIsMetask(arena, chosen.name)) return null;
            const name = providerDisplayName(arena, chosen.name);
            return std.fmt.allocPrint(arena, ".env configures {s}; the default is Metask. To use {s}: /model, or /logout", .{ name, name }) catch null;
        },
        .preset => |preset| {
            const route_label: []const u8 = label: {
                const host = buildProviderHost(arena) orelse break :label "";
                defer host.destroy();
                const resolved = (presets_mod.resolveLocal(arena, &host.registry, local) catch null) orelse break :label "";
                const route = resolved.route;
                if (route.provider_id.eqlText("metask")) return null;
                const provider_name = if (host.registry.findById(route.provider_id)) |profile| profile.display_name else route.provider_id.slice();
                break :label std.fmt.allocPrint(arena, " ({s} · {s})", .{ provider_name, route.request_model_id }) catch "";
            };
            return std.fmt.allocPrint(arena, ".env configures the preset {s}{s}; the default is Metask. To use it: /model, or /logout", .{ preset.name, route_label }) catch null;
        },
    }
}

/// `METASK_API_KEY` in `<state root>/.env`, for the historical path: it
/// counts as the environment variable only while the file chooses nothing
/// but Metask (#486, #748): its METACODES_PRESET when config.json defines it,
/// else its METACODES_PROVIDER. A file that says METACODES_PROVIDER=deepseek,
/// or names a DeepSeek preset, chose DeepSeek; a Metask key beside it is there
/// for when Metask is chosen (`--provider metask`, `/model`), and must not
/// sign the start in, take the legacy route, or outrank auth.json.
pub fn localSignInKey(allocator: std.mem.Allocator, local: *const state_env_mod.Loaded, presets: *const presets_mod.Facts) ?[]const u8 {
    const key = local.get(auth.METASK_API_KEY_ENV) orelse return null;
    switch (presets.local_preset) {
        .none => {},
        .found => |found| return if (localPresetOnMetask(allocator, presets, found.name)) key else null,
        .unknown => if (local.get(state_env_mod.provider_variable) == null) return null,
    }
    const named = local.get(state_env_mod.provider_variable) orelse return key;
    return if (providerIsMetask(allocator, named)) key else null;
}

fn localPresetOnMetask(allocator: std.mem.Allocator, presets: *const presets_mod.Facts, name: []const u8) bool {
    const selection = presets.selection(name) orelse return false;
    const host = buildProviderHost(allocator) orelse return false;
    defer host.destroy();
    const resolved = (presets_mod.resolveLocal(allocator, &host.registry, .{ .preset = .{ .name = name, .selection = selection.* } }) catch return false) orelse return false;
    return resolved.route.provider_id.eqlText("metask");
}

/// An environment variable's value, with an empty one treated as unset.
pub fn nonEmptyEnv(name: [*:0]const u8) ?[]const u8 {
    const raw = std.c.getenv(name) orelse return null;
    const value = std.mem.span(raw);
    return if (value.len == 0) null else value;
}

pub fn applyStartupOutcome(
    config: *types.Config,
    allocator: std.mem.Allocator,
    outcome: provider_startup.Outcome,
) void {
    switch (outcome) {
        .failure => |failure| {
            const text = failure.message(allocator) catch "provider route resolution failed";
            std.debug.print("error: {s}\n", .{text});
            std.process.exit(2);
        },
        .route => |resolved| {
            var route = resolved;
            config.provider_kind = route.transport;
            if (!config.openai_protocol_explicit) config.openai_protocol = route.openai_protocol;
            // Ownership of the two strings transfers into Config; the display
            // name is not consumed here.
            config.base_url = route.endpoint_url;
            if (route.web_search_url) |url| {
                if (allocator.dupe(u8, route.request_model_id)) |model| {
                    config.web_search = .{ .url = url, .model = model };
                } else |_| allocator.free(url);
            }
            config.model = route.request_model_id;
            // The route *is* the model decision, so a stored Metask selection
            // must not overwrite it later in startup.
            config.model_explicit = true;
            config.auth_scheme = route.auth_scheme;
            config.dialect = route.dialect;
            const rendered = route.offer_id.render();
            config.selected_offer_id = allocator.dupe(u8, &rendered) catch null;
            config.resolved_provider_id = allocator.dupe(u8, route.provider_id.slice()) catch null;
            config.resolved_channel_id = route.channel_id;
            // A stored selection names no provider on the command line, so the
            // credential scope has to come from the route itself. Without this
            // the session would fall back to the Metask credential path for a
            // route that is not Metask.
            if (config.provider_profile == null) {
                config.provider_profile = config.resolved_provider_id;
            }
            // Setup/doctor visibility: the selected region, protocol, and
            // endpoint are shown before any request is sent. The endpoint is a
            // channel base URL and carries no credential; the credential itself
            // is never printed or logged.
            @import("metacodes-internal").util.log.info(
                "provider",
                "route provider={s} channel={s} protocol={s} region={s} model={s} endpoint={s} offer={s}",
                .{
                    route.provider_id.slice(),
                    route.channel_id.slice(),
                    route.protocol_id,
                    route.region orelse "-",
                    route.request_model_id,
                    route.endpoint_url,
                    &rendered,
                },
            );
            if (config.verbose) {
                std.debug.print(
                    "provider route: {s}/{s} [{s}] region={s} model={s}\n  endpoint {s}\n  offer    {s}\n",
                    .{
                        route.provider_id.slice(),
                        route.channel_id.slice(),
                        route.protocol_id,
                        route.region orelse "-",
                        route.request_model_id,
                        route.endpoint_url,
                        &rendered,
                    },
                );
            }
            // Only `endpoint_url` and `request_model_id` transfer into Config;
            // everything else this route owns is consumed by the summary above
            // and freed here.
            allocator.free(route.display_name);
            if (route.region) |value| allocator.free(value);
            if (route.plan) |value| allocator.free(value);
        },
    }
}

pub fn inferProviderKind(model: []const u8) types.ProviderKind {
    if (model_name.startsWithIgnoreCase(model, "gpt") or
        model_name.startsWithIgnoreCase(model, "o1") or
        model_name.startsWithIgnoreCase(model, "o3"))
    {
        return .openai;
    }
    if (model_name.startsWithIgnoreCase(model, "gemini")) return .gemini;
    return .anthropic;
}

test "inferProviderKind:model 前缀选 provider 协议" {
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("gpt-4o"));
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("gpt-4o-mini"));
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("o1-preview"));
    try std.testing.expectEqual(types.ProviderKind.openai, inferProviderKind("o3-mini"));
    try std.testing.expectEqual(types.ProviderKind.gemini, inferProviderKind("gemini-2.5-flash"));
    try std.testing.expectEqual(types.ProviderKind.gemini, inferProviderKind("gemini-2.5-pro"));
    try std.testing.expectEqual(types.ProviderKind.anthropic, inferProviderKind("claude-sonnet-4-20250514"));
    try std.testing.expectEqual(types.ProviderKind.anthropic, inferProviderKind("claude-opus-4-1"));
}

/// Argv[0], recorded by `main` for `invokedCommand`.
var started_as: ?[]const u8 = null;

var forwarded_as: ?[]const u8 = null;

pub fn recordForwardedCommand(allocator: std.mem.Allocator) void {
    const paths = @import("metacodes-internal").platform.paths;
    const name = allocator.dupe(u8, paths.invokedCommandEnv() orelse return) catch return;
    const accepted = invocation.nameOf(name) orelse return;
    if (accepted.len == name.len) forwarded_as = name;
}

/// Argv[0], copied into `allocator`: on Windows the iterator owns its strings.
fn firstArgument(init: std.process.Init, allocator: std.mem.Allocator) ?[]const u8 {
    var args = argsIter(init);
    defer args.deinit();
    const first = args.next() orelse return null;
    return allocator.dupe(u8, first) catch null;
}

/// The command the user ran (`metacodes-dev` for a side-by-side development
/// install), for the hints that tell them what to run next: a hint naming
/// another install's command signs in that install, not this one (#482).
/// Resolved only when a hint is printed; `scratch` holds the launcher while
/// it is checked.
pub fn invokedCommand(scratch: std.mem.Allocator) []const u8 {
    if (forwarded_as) |name| return name;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    return invocation.commandName(scratch, .{
        .launcher = @import("metacodes-internal").platform.paths.launcherEnv(),
        .argv0 = started_as,
        .self_exe = @import("metacodes-internal").platform.paths.selfExeRealPath(&exe_buf),
    });
}

/// What a run prints when it finds no credential: the ways to sign in, as
/// commands of the install that printed it (`command`), the default sign-in
/// that a plain launch reads first. `printLocalConfigHint` and
/// `no_token_printed` follow it.
const auth_required_hint =
    \\Authentication required.
    \\Use one of:
    \\  {[command]s} login
    \\  {[command]s} login --oauth-token-json <token-response.json>
    \\  {[command]s} login --provider <id>
    \\  {[command]s} login --provider <id> --oauth-token-json <token-response.json>
    \\  {[command]s} login --api-key <key>
    \\  export METASK_API_KEY=...
    \\
;

/// The other way in after the sign-ins (#486): a provider key in this
/// install's own `<state root>/.env`.
const local_config_hint =
    \\Or use your own provider key: put it in {[path]s}{[template]s}, then start again.
    \\  How to: {[guide]s}
    \\
;

const no_token_printed = "\nNo token value was printed.\n";

/// What a run prints when the stored Metask login has no model selection.
const incomplete_login_hint =
    \\Metask login is incomplete.
    \\Run `{[command]s} login` in a terminal and select a model and reasoning effort.
    \\Use --model and --reasoning-effort only when intentionally overriding the saved selection.
    \\
;

/// What a `--provider metask` run prints when no usable Metask session is stored.
const metask_session_hint = "Metask session is unavailable or expired; run `{[command]s} login --provider metask` to log in again.\n";

pub const TeammateHost = struct {
    app: *app_mod.App,
    gpa: std.mem.Allocator,
    sink: writer_backend.WriterBackend,

    pub fn init(app: *app_mod.App, gpa: std.mem.Allocator) TeammateHost {
        // teammate 权限:绝不读 fd 0(headless 进程 fd 0 可能是 pipe/tty,行为不定)。fail-closed。
        app.permission_ctx.no_interactive_prompt = true;
        // 无 TUI:WriterBackend null-sink 吞流式输出(同 headless.zig),usage 仍累计。
        return .{ .app = app, .gpa = gpa, .sink = .initNullWithUsage(&app.usage) };
    }

    pub fn host(self: *TeammateHost) swarm_teammate_process.Host {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: swarm_teammate_process.Host.VTable = .{
        .adoptSessionIdentity = adoptSessionIdentity,
        .enterWorktree = enterWorktree,
        .stateRoot = stateRoot,
        .isAborted = isAborted,
        .appendUserText = appendUserText,
        .runTurn = runTurn,
    };

    fn of(ctx: *anyopaque) *TeammateHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn adoptSessionIdentity(ctx: *anyopaque, session: session_id.SessionId) anyerror!void {
        return of(ctx).app.adoptSessionIdentity(session);
    }

    fn enterWorktree(ctx: *anyopaque, cwd_abs: ?[]u8, project_dir: ?[]u8) void {
        const self = of(ctx);
        if (cwd_abs) |new_cwd| {
            if (self.app.cwd_abs) |old| self.gpa.free(old);
            self.app.cwd_abs = new_cwd;
        }
        if (project_dir) |new_root| {
            if (self.app.project_dir) |old| self.gpa.free(old);
            self.app.project_dir = new_root;
        }
    }

    fn stateRoot(ctx: *anyopaque) []const u8 {
        return of(ctx).app.stateRoot();
    }

    fn isAborted(ctx: *anyopaque) bool {
        return of(ctx).app.abort.isAborted();
    }

    fn appendUserText(ctx: *anyopaque, text: []const u8) anyerror!void {
        return of(ctx).app.conversation.appendText(.user, text);
    }

    fn runTurn(ctx: *anyopaque, turn: swarm_teammate_process.Host.Turn) anyerror!agent_loop.StopReason {
        const self = of(ctx);
        const app = self.app;
        const backend = self.sink.backend();
        const result = try agent_loop.run(
            &app.conversation,
            app.provider(),
            app.tool_defs,
            &app.permission_ctx,
            loopOptions(app, turn.swarm, turn.session, turn.agent_ident, turn.agent_id),
            &backend,
            self.gpa,
        );
        return result.stop_reason;
    }

    pub fn loopOptions(app: *app_mod.App, sw: *swarm_context.SwarmContext, parent_session: session_id.SessionId, agent_ident: session_id.SessionId, agent_id: []const u8) agent_loop.Options {
        return .{
            .session = parent_session,
            .abort = &app.abort,
            .api_client = app.anthropicClientOrNull(),
            .tool_defs = app.tool_defs,
            .system_prompt = app.system_prompt,
            .preview = app.config.preview.features(),
            .swarm = sw,
            .tasks = &app.tasks,
            .kg = if (app.kg) |*k| k else null,
            .kg_projects_dir = app.kg_projects_dir,
            .dyn_registry = &app.dyn_registry,
            .agents = &app.agents,
            .parent_model = app.activeModel(),
            .project_dir = app.project_dir_or_empty(),
            // task#12(Linus review 第五处):进程外 teammate 的 Bash 也须套 sandbox。此前只传
            // cwd_abs/home_dir/additional_dirs,漏 .sandbox → ctx.sandbox=null → wrapCommand 被跳过,
            // Bash 脱管("共享 App 就以为共享沙箱"的假设缺口)。App 已从 settings 载 sandbox,直接接上。
            .sandbox = app.sandboxPtr(),
            .cwd_abs = app.cwdAbs(),
            .additional_dirs = app.additionalDirs(),
            .home_dir = app.homeDir(),
            .state_root = app.stateRoot(),
            .artifact_root = app.sessionDir() orelse "",
            .tool_result_metrics = &app.tool_result_metrics,
            // agent_ident 仍是进程自己的 24-hex session id，用于通用
            // agent-loop 身份。TinyKG 租约单独使用 name@team，保证宿主自领与
            // 模型后续 TaskUpdate/TaskStop 共用完全相同的 holder 字符串。
            .agent_ident = agent_ident,
            .kg_agent_ident = agent_id,
            .colorize = false,
        };
    }
};

/// `-p`: after the raw error the run printed, one line saying what to do when
/// a retry cannot help — a rejected sign-in or key, or no balance left — with
/// this install's command for `/login` and `--provider` for `/model`
/// (next_step.zig). Nothing for any other failure; the exit code stays.
fn printNextStep(app: *app_mod.App, allocator: std.mem.Allocator, failure: *const api_model_error.Detail) void {
    if (!repl_next_step.applies(failure)) return;
    const line = (repl_next_step.forFailure(allocator, app, failure, .{ .print = invokedCommand(allocator) }) catch return) orelse return;
    std.debug.print("{s}\n", .{line});
}

/// Whether this run ends in the interactive REPL (`repl.run`): no daemon,
/// web, headless, resumed-suspension, teammate or dump frontend was asked
/// for. Only that frontend shows a prompt before its MCP servers connect.
pub fn interactiveRepl(config: types.Config) bool {
    return config.serve_port == null and config.web_port == null and
        config.resume_response == null and config.prompt == null and
        config.teammate_name.len == 0 and !config.dump_prompt and !config.dump_plugins;
}

/// Write pipeable command output directly to stdout, without routing it through
/// stderr-oriented diagnostics or a buffered logger.
pub fn dumpWrite(bytes: []const u8) void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const n = pfs.write(1, bytes[pos..][0 .. bytes.len - pos]);
        if (n <= 0) break;
        pos += @as(usize, @intCast(n));
    }
}

fn dumpPromptAndExit(app: *app_mod.App) noreturn {
    dumpWrite("========== SYSTEM PROMPT ==========\n");
    if (app.system_prompt) |sp| {
        dumpWrite(sp);
    } else {
        dumpWrite("(null - build failed)");
    }
    dumpWrite("\n\n========== TOOL DEFINITIONS ==========\n");
    for (app.tool_defs) |d| {
        dumpWrite("\n----- ");
        dumpWrite(d.name);
        dumpWrite(" -----\n");
        dumpWrite(d.description);
        dumpWrite("\n");
    }
    dumpWrite("\n");
    std.process.exit(0);
}

/// `--dump-prompt --sections` (#184): the named sections the system prompt joins,
/// in render order, each with its id, order, class, origin, size and digest,
/// then the prompt digest checked against the prompt App actually built.
fn dumpPromptSectionsAndExit(app: *app_mod.App) noreturn {
    const cwd = @import("metacodes-internal").util.fs.getCwd(app.allocator) catch "";
    const listing = app.cliPromptInput(cwd).list(app.allocator) catch |err| {
        var buf: [96]u8 = undefined;
        dumpWrite(std.fmt.bufPrint(&buf, "prompt sections unavailable: {s}\n", .{@errorName(err)}) catch "prompt sections unavailable\n");
        std.process.exit(1);
    };
    var line: [256]u8 = undefined;
    dumpWrite("========== SYSTEM PROMPT SECTIONS ==========\n");
    for (listing.sections) |section| {
        dumpWrite(std.fmt.bufPrint(&line, "\n----- [{d}] {s} ({s}, {s}) {d} bytes sha256={s} -----\n", .{
            section.order,
            section.id,
            @tagName(section.class),
            @tagName(section.origin),
            section.text.len,
            &std.fmt.bytesToHex(prompt_sections.sha256(section.text), .lower),
        }) catch "\n----- (section header too long) -----\n");
        dumpWrite(if (section.text.len == 0) "(empty)" else section.text);
        dumpWrite("\n");
    }
    const built = if (app.system_prompt) |text| prompt_sections.sha256(text) else null;
    const matches = if (built) |digest| std.mem.eql(u8, &digest, &listing.sha256) else false;
    dumpWrite(std.fmt.bufPrint(&line, "\n========== PROMPT sha256={s} ({s}) ==========\n", .{
        &std.fmt.bytesToHex(listing.sha256, .lower),
        if (matches) "matches the built prompt" else "differs from the built prompt",
    }) catch "\n");
    std.process.exit(if (matches) 0 else 1);
}

fn dumpPluginsAndExit(app: *app_mod.App) noreturn {
    const inventory = app.describePlugins(app.allocator) catch {
        dumpWrite("{\"error\":\"plugin inventory unavailable\"}\n");
        std.process.exit(1);
    };
    dumpWrite(inventory);
    dumpWrite("\n");
    std.process.exit(0);
}

pub const LeadingStateDir = struct { consumed: u8 = 0, value: ?[]const u8 = null };

/// `--state-dir <dir>` / `--state-dir=<dir>` in argv[1]. Exits 2 on a missing value.
pub fn leadingStateDir(init: std.process.Init, allocator: std.mem.Allocator) LeadingStateDir {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next();
    const first = args.next() orelse return .{};
    if (std.mem.startsWith(u8, first, "--state-dir=")) {
        const value = first["--state-dir=".len..];
        if (value.len == 0) stateDirUsage();
        return .{ .consumed = 1, .value = allocator.dupe(u8, value) catch stateDirUsage() };
    }
    if (!std.mem.eql(u8, first, "--state-dir")) return .{};
    const value = args.next() orelse stateDirUsage();
    if (value.len == 0) stateDirUsage();
    return .{ .consumed = 2, .value = allocator.dupe(u8, value) catch stateDirUsage() };
}

fn stateDirUsage() noreturn {
    std.debug.print("error: --state-dir needs a directory (metacodes --state-dir <dir> [command ...])\n", .{});
    std.process.exit(2);
}

/// Records `--state-dir`, made absolute against the cwd so a relative root
/// cannot drift when a tool or teammate later changes directory.
fn applyStateDir(dir: []const u8) void {
    const state_root = @import("metacodes-internal").util.state_root;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    var join_buf: [std.fs.max_path_bytes]u8 = undefined;
    const absolute = if (std.fs.path.isAbsolute(dir)) dir else blk: {
        const cwd = platform_fs.getCwd(&cwd_buf) orelse {
            std.debug.print("error: --state-dir {s}: cannot read the current directory\n", .{dir});
            std.process.exit(2);
        };
        var fba = std.heap.FixedBufferAllocator.init(&join_buf);
        break :blk std.fs.path.join(fba.allocator(), &.{ cwd, dir }) catch {
            std.debug.print("error: --state-dir {s}: path too long\n", .{dir});
            std.process.exit(2);
        };
    };
    state_root.setFlagOverride(absolute) catch |err| {
        std.debug.print("error: --state-dir {s}: {s}\n", .{ dir, @errorName(err) });
        std.process.exit(2);
    };
}

/// The host's one resolution of the state root (util/state_root.zig), handed
/// down explicitly from here. A configured root that does not resolve
/// (relative METACODES_HOME, broken install.json) stops the process with the
/// exit code 2 instead of falling back to another install's state; no
/// root at all (no $HOME) is "" and subsystems degrade as before.
pub fn hostStateRoot() error{StateRootRejected}![]const u8 {
    const state_root = @import("metacodes-internal").util.state_root;
    const resolved = state_root.resolve() catch |err| {
        switch (err) {
            error.StateRootNotAbsolute => std.debug.print("error: the state root must be an absolute path (--state-dir / {s})\n", .{state_root.env_variable}),
            error.InstallManifestInvalid, error.InstallManifestUnreadable => std.debug.print(
                "error: this install's {s} is {s}; fix it, or override with --state-dir / {s}\n",
                .{ state_root.manifest_relative_path, if (err == error.InstallManifestInvalid) "invalid" else "unreadable", state_root.env_variable },
            ),
            error.NoStateRoot => return "",
            error.PathTooLong => std.debug.print("error: the state root path is too long\n", .{}),
        }
        return error.StateRootRejected;
    };
    return resolved.path;
}

/// The id of the stored session of the working directory that `--resume
/// <query>` names, by the rule `/resume <id>` uses (`transcript.findSession`).
/// Says why on stderr when there is none.
fn resolveResumeSession(allocator: std.mem.Allocator, state_root: []const u8, query: []const u8) error{ResumeTargetNotFound}![]const u8 {
    if (state_root.len == 0) {
        std.debug.print("error: --resume: there is no state root, so no stored sessions (set HOME or --state-dir)\n", .{});
        return error.ResumeTargetNotFound;
    }
    const cwd = fs_util.getCwd(allocator) catch {
        std.debug.print("error: --resume: cannot read the current directory\n", .{});
        return error.ResumeTargetNotFound;
    };
    defer allocator.free(cwd);
    const list = transcript.listSessions(cwd, .{ .path = state_root }, allocator) catch |err| {
        std.debug.print("error: --resume: cannot list the sessions of {s} ({s})\n", .{ cwd, @errorName(err) });
        return error.ResumeTargetNotFound;
    };
    defer transcript.freeSessionList(list, allocator);
    const entry = transcript.findSession(list, query) orelse {
        std.debug.print("error: no session matching '{s}' in {s} (/resume lists them)\n", .{ query, cwd });
        return error.ResumeTargetNotFound;
    };
    return allocator.dupe(u8, entry.id) catch {
        std.debug.print("error: --resume: out of memory\n", .{});
        return error.ResumeTargetNotFound;
    };
}

/// The state root this host resolved at startup ("" when there is none).
/// Host-only: apps/cli/src/main.zig hands it down; library code never reads it.
pub fn hostRoot() []const u8 {
    const resolved = @import("metacodes-internal").util.state_root.resolve() catch return "";
    return resolved.path;
}

fn maybePrepareTeamwork(init: std.process.Init, arena: std.mem.Allocator, leading: u8, host_config: *types.Config) !?teamwork_command.Prepared {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next();
    for (0..leading) |_| _ = args.next();
    var name = args.next() orelse return null;
    var leading_preview: types.PreviewSetting = .inherit;
    while (leading_preview.applyArg(name) catch return null) {
        name = args.next() orelse return null;
    }
    if (!std.mem.eql(u8, name, "teamwork")) return null;
    var options = teamwork_command.parse(arena, &args) catch |err| {
        std.debug.print("error: teamwork: {s}\n{s}", .{ @errorName(err), teamwork_command.help });
        std.process.exit(2);
    };
    if (options.action == .help) {
        dumpWrite(teamwork_command.help);
        std.process.exit(0);
    }
    const state_root = hostStateRoot() catch std.process.exit(2);
    if (options.action == .status) {
        teamwork_command.status(arena, state_root, options.id.?) catch |err| {
            std.debug.print("error: teamwork status: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.process.exit(0);
    }
    const cwd = try @import("metacodes-internal").util.fs.getCwd(arena);
    options.host_config.preview = leading_preview.overlay(options.host_config.preview);
    if (options.approve) options.host_config.preview = try @import("metacodes-internal").core.file_config.resolvePreview(arena, state_root, options.host_config.preview);
    const prepared = teamwork_command.prepare(arena, options, state_root, cwd) catch |err| {
        std.debug.print("error: teamwork: {s}\n", .{@errorName(err)});
        std.process.exit(2);
    };
    if (options.action == .mcp and teamwork_mcp_host == null) {
        std.debug.print("error: teamwork: McpHostUnavailable\n", .{});
        std.process.exit(2);
    }
    const workspace_z = try arena.dupeZ(u8, prepared.workspace);
    if (@import("metacodes-internal").platform.fs.chdir(workspace_z) != 0) return error.WorkingDirectoryUnavailable;
    host_config.* = options.host_config;
    return prepared;
}

fn applyStoredLoginSelection(allocator: std.mem.Allocator, config: *types.Config) !void {
    var stored = auth.loadDefault(allocator, config.state_root) catch |err| switch (err) {
        error.NotFound, error.NoHome => return,
        else => return err,
    };
    defer stored.deinit(allocator);
    if (!config.model_explicit) {
        if (stored.selected_model) |m| {
            config.model = try allocator.dupe(u8, m);
            config.model_explicit = true;
        }
    }
    if (config.reasoning_effort == null) {
        config.reasoning_effort = stored.reasoning_effort;
    }
}

/// True when the selected provider profile is Metask (or none was named).
/// Every other named profile is resolved in its own scope, so a Metask token
/// can never authenticate it.
pub fn selectedProfileIsMetask(config: types.Config) bool {
    // Naming no provider keeps the historical path.
    if (config.provider_profile == null) return true;
    // A named provider always has a resolved id by this point: route
    // resolution runs first and exits on failure. Deliberately not a second
    // registry lookup — a lookup that failed here would silently re-enter the
    // Metask credential path for a non-Metask provider, which is precisely the
    // cross-provider leak this scoping exists to prevent.
    const resolved = config.resolved_provider_id orelse return false;
    return std.mem.eql(u8, resolved, "metask");
}

const MetaskSessionError = provider_oauth_mod.OAuthError || error{NoSession};

fn resolveMetaskBearer(session: *provider_oauth_mod.Session, io: std.Io) MetaskSessionError![]u8 {
    if (session.tokens == null) return error.NoSession;
    return oauth_exchange_mod.metaskAccessToken(session, io, @import("metacodes-internal").util.time.nowUnix(), oauth_exchange_mod.EXCHANGE_TIMEOUT_MS);
}

/// Set once the configuration warning has been shown.
pub var startup_warning_reported: bool = false;

/// Build the provider runtime the way a session does: built-in profiles, the
/// user's `custom_providers`, any configured catalogs, the credential pool, and
/// the disabled set.
///
/// One construction path for startup route resolution, credential scoping, and
/// `--check-providers`, because three of them assembling *different subsets*
/// is how `--provider openrouter` came to fail for a provider the dry run
/// happily listed. The caller destroys it.
pub fn buildProviderHost(allocator: std.mem.Allocator) ?*provider_host.Host {
    const host = provider_host.Host.create(allocator) catch return null;
    // `METACODES_OPENROUTER_URL` (development, tests) moves every OpenRouter
    // address, its requests included.
    openrouter_login.applyOriginOverride(host);
    // OpenRouter's models: the listing the last sign-in or refresh kept,
    // whatever its age (no request here).
    _ = openrouter_catalog.adoptKept(host, allocator, hostRoot());
    var store = provider_config_store.Store.initHome(allocator, hostRoot()) catch return host;
    defer store.deinit();
    host.adoptDurableState(&store);
    if (host.startup_warning) |why| {
        // Once per process. Startup builds this runtime more than once — route
        // resolution and credential scoping each need one — and repeating the
        // same warning reads as more than one problem.
        if (!startup_warning_reported) {
            startup_warning_reported = true;
            // Without this, a `custom_providers` section that failed to parse
            // surfaces as `unknown provider 'my-relay'` with nothing connecting
            // the two — which is the report this warning exists to prevent.
            std.debug.print(
                "warning: part of <state root>/config.json did not apply ({s}); " ++
                    "run `metacodes --check-providers` for details\n",
                .{why},
            );
        }
    }
    var shadowed_buf: [256]u8 = undefined;
    if (host.shadowedNotice(&shadowed_buf)) |notice| {
        if (!shadowed_notice_reported) {
            shadowed_notice_reported = true;
            std.debug.print("warning: {s}\n", .{notice});
        }
    }
    return host;
}

/// Set once the notice about a configuration entry that names a built-in
/// provider has been shown.
pub var shadowed_notice_reported: bool = false;

/// `--check-providers`: validate the configuration and print every route it
/// produces, without any network I/O. This is the dry run — it answers "would
/// this definition work?" before a request is ever built.
pub fn checkProviders(allocator: std.mem.Allocator) u8 {
    // Built the same way a session builds it, so the dry run cannot describe a
    // different set of routes than the one a session will actually get.
    const host = provider_host.Host.create(allocator) catch {
        std.debug.print("error: provider registry initialization failed\n", .{});
        return 2;
    };
    defer host.destroy();

    var status: u8 = 0;
    var store = provider_config_store.Store.initHome(allocator, hostRoot()) catch null;
    defer if (store) |*value| value.deinit();

    if (store) |*value| {
        if (value.readText()) |text| {
            defer allocator.free(text);
            // Reported individually rather than swallowed: the whole point of a
            // dry run is to say which definition is wrong.
            host.adoptCustomProviders(text) catch |err| {
                std.debug.print("custom_providers: INVALID ({s})\n", .{@errorName(err)});
                status = 2;
            };
            host.ingestConfiguredCatalogs(text) catch |err| {
                std.debug.print("provider_catalogs: NOT INGESTED ({s})\n", .{@errorName(err)});
                status = 2;
            };
            var shadowed_buf: [256]u8 = undefined;
            if (host.shadowedNotice(&shadowed_buf)) |notice| std.debug.print("note: {s}\n", .{notice});
            if (value.load()) |loaded| {
                var document = loaded;
                defer document.deinit();
                host.applyProviderConfiguration(&document) catch |err| {
                    std.debug.print("providers: NOT APPLIED ({s})\n", .{@errorName(err)});
                    status = 2;
                };
            } else |err| {
                std.debug.print("config: unparseable ({s})\n", .{@errorName(err)});
                status = 2;
            }
        } else |err| {
            std.debug.print("config: unreadable ({s})\n", .{@errorName(err)});
            status = 2;
        }
    }

    const catalog = host.kernel.catalogSnapshot();
    for (catalog.items()) |item| {
        const rendered = item.offer_id.render();
        std.debug.print("{s}/{s} [{s}] model={s}\n  endpoint {s}\n  offer    {s}\n", .{
            item.provider_id.slice(),
            item.channel_id.slice(),
            item.protocol,
            item.request_model_id,
            item.endpoint_ref,
            &rendered,
        });
        if (item.limits.context_window) |window| {
            std.debug.print("  context  {d}\n", .{window});
        } else {
            std.debug.print("  context  unknown (admission fails closed)\n", .{});
        }
        if (item.quote.priced()) |price| {
            std.debug.print("  price    {s} {s}{s}\n", .{
                price.currency.slice(),
                switch (price.billing_unit) {
                    .per_million_tokens => "per 1M tokens",
                    .per_thousand_tokens => "per 1K tokens",
                    .per_token => "per token",
                    .per_request => "per request",
                    .provider_defined => "provider-defined unit",
                },
                if (price.estimated) " (estimated)" else "",
            });
        } else {
            std.debug.print("  price    unknown\n", .{});
        }
    }
    std.debug.print("{d} route(s); no request was made.\n", .{catalog.items().len});
    return status;
}

/// A provider-scoped credential and where it came from (the banner says it).
pub const ScopedCredential = struct {
    /// Owned by the caller's allocator; zero it before freeing.
    secret: []u8,
    origin: route_state_mod.CredentialOrigin,
};

/// `resolveProviderScopedSecret`, with the credential's origin.
pub fn resolveProviderScopedCredential(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile_name: []const u8,
) !ScopedCredential {
    return resolveProviderScopedCredentialReporting(allocator, config, profile_name, .print_help);
}

/// What a provider-scoped resolution says when it fails, and how far it goes.
/// `print_help` (`-p`, the CLI) prints the provider's credential help;
/// `quiet` (the TUI's reminder) leaves saying it to the caller. Both end
/// with the provider's own sign-in, refreshed when it is due. `keys_only` (a
/// dry check: the startup order, `login status`) is quiet and stops at the
/// keys, so it never refreshes a sign-in and sends nothing.
const CredentialReport = enum { print_help, quiet, keys_only };

fn resolveProviderScopedCredentialReporting(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile_name: []const u8,
    report: CredentialReport,
) !ScopedCredential {
    const host = buildProviderHost(allocator) orelse return error.UnknownProviderProfile;
    defer host.destroy();
    const profile = host.registry.find(profile_name) orelse return error.UnknownProviderProfile;
    return resolveProfileCredential(allocator, config, profile, report);
}

/// `resolveProviderScopedCredentialReporting` for a profile already found.
fn resolveProfileCredential(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile: *const provider_profile.ProviderProfile,
    report: CredentialReport,
) !ScopedCredential {
    const credential_mod = provider_credential;
    const provider_ids_local = provider_ids;

    // The key `login --provider` stored for this provider, in its own file.
    var stored_key = provider_api_key_store.load(allocator, config.state_root, profile.id) catch |err| blk: {
        if (report == .print_help) std.debug.print("warning: the stored key for '{s}' cannot be used ({s}); run `{s} login --provider {s}` again\n", .{ profile.id.slice(), @errorName(err), invokedCommand(allocator), profile.id.slice() });
        break :blk null;
    };
    defer if (stored_key) |*key| key.deinit();

    var reference_buffer: [provider_ids_local.MAX_SLUG_LEN]u8 = undefined;
    const resolved = credential_mod.resolve(.{
        .provider_id = profile.id,
        .accepted_kinds = profile.accepted_credential_kinds,
        .env_aliases = profile.env_aliases,
        .cli_api_key = config.api_key,
        .stored_api_key = if (stored_key) |*key| key.entry() else null,
        .env = credential_mod.EnvLookup.process(),
        // `<state root>/.env` (#486), below the process environment.
        .env_fallback = config.credential_env_fallback orelse credential_mod.EnvLookup.empty(),
    }, &reference_buffer) catch |err| {
        // Below every key in the credential order: the provider's own OAuth
        // sign-in (`login --provider`, `/login <provider>`), refreshed first
        // when it expires within two minutes or already has.
        if (err == error.MissingCredentials and report != .keys_only) {
            if (providerSignInToken(allocator, config.state_root, profile)) |found| {
                if (found) |token| return .{ .secret = token, .origin = .sign_in };
            } else |sign_in_err| {
                if (report == .print_help) std.debug.print(
                    "error: the {s} sign-in could not be used ({s}); sign in again: {s} login --provider {s}\n",
                    .{ profile.display_name, @errorName(sign_in_err), invokedCommand(allocator), profile.id.slice() },
                );
                return error.MissingCredentials;
            }
        }
        if (report != .print_help) return err;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const local_path: []const u8 = if (config.state_root.len == 0) "" else std.fmt.bufPrint(&path_buf, "{s}{c}{s}", .{
            config.state_root, std.fs.path.sep, state_env_mod.file_name,
        }) catch "";
        printProviderCredentialHelp(profile.*, err, invokedCommand(allocator), local_path);
        return err;
    };
    const origin: route_state_mod.CredentialOrigin = switch (resolved.ref.source) {
        .cli, .runtime_fd => .flag,
        .stored => .saved_key,
        // The process environment wins over `.env` (#486): an alias it does
        // not set came from the file.
        .env => if (resolved.alias_used) |name| (if (credential_mod.EnvLookup.process().get(name) != null) .environment else .local_config) else .unknown,
        .interactive, .unknown => .unknown,
    };
    return .{ .secret = try allocator.dupe(u8, resolved.secret), .origin = origin };
}

/// The access token of `profile`'s own OAuth sign-in
/// (`<state root>/oauth/<provider>.json`), refreshed first when it expires
/// within `provider_oauth_mod.REFRESH_MARGIN_SECONDS` (two minutes) or already
/// has, the way a session's turn boundary refreshes it
/// (`App.oauthAccessToken`). Owned; zero it before freeing. Null when the
/// profile declares no OAuth lifecycle, when there is no state root, and
/// when no sign-in is stored. Metask's is its own path
/// (`resolveMetaskBearer`).
pub fn providerSignInToken(
    allocator: std.mem.Allocator,
    state_root: []const u8,
    profile: *const provider_profile.ProviderProfile,
) !?[]u8 {
    if (!signInDeclared(profile)) return null;
    const token_url = profile.oauth_token_url.?;
    var session = provider_oauth_mod.Session.initHome(allocator, state_root, profile.id) catch |err| switch (err) {
        // No state root (no `HOME`, `--state-dir` or `METACODES_HOME`): no
        // sign-in can be stored, so there is none, and the credential help
        // the caller prints for a missing key stands.
        error.NoHome => return null,
        else => return err,
    };
    defer session.deinit();
    if (!(try session.load())) return null;
    var io_runtime = @import("metacodes-internal").platform.signal.threadedIo(allocator, .{});
    defer io_runtime.deinit();
    // The refresh grant presents the client the sign-in recorded.
    var exchange = oauth_exchange_mod.HttpExchange{
        .allocator = allocator,
        .io = io_runtime.io(),
        .endpoint = .{ .token_url = token_url, .client_id = session.clientIdFor(profile.oauth_client_id) },
    };
    return try session.accessToken(@import("metacodes-internal").util.time.nowUnix(), exchange.exchange());
}

/// Whether a start reads `profile`'s own OAuth sign-in at all: it declares a
/// token endpoint and accepts a credential kind an OAuth token serves.
/// Metask's sign-in is its own path (`resolveMetaskBearer`).
fn signInDeclared(profile: *const provider_profile.ProviderProfile) bool {
    if (profile.id.eqlText("metask") or profile.oauth_token_url == null) return false;
    for (profile.accepted_credential_kinds) |kind| {
        if (provider_oauth_mod.servesKind(kind)) return true;
    }
    return false;
}

/// Whether `profile`'s own OAuth sign-in is stored, judged from the file
/// alone: nothing is refreshed and nothing sent, so one at or past its expiry
/// counts too (a start refreshes it, `providerSignInToken`). False wherever
/// that finds none: no sign-in declared, none stored, one that does not
/// parse, no state root.
fn providerSignInStored(
    allocator: std.mem.Allocator,
    state_root: []const u8,
    profile: *const provider_profile.ProviderProfile,
) bool {
    if (!signInDeclared(profile)) return false;
    var session = provider_oauth_mod.Session.initHome(allocator, state_root, profile.id) catch return false;
    defer session.deinit();
    return session.load() catch false;
}

/// `command` is the command the user ran (`invokedCommand`); `local_path`
/// this install's `<state root>/.env` ("" when it has no state root).
fn printProviderCredentialHelp(
    profile: @import("metacodes-internal").provider.profile.ProviderProfile,
    err: anyerror,
    command: []const u8,
    local_path: []const u8,
) void {
    switch (err) {
        error.AmbiguousCredentialAliases => {
            std.debug.print(
                "Conflicting credentials for provider '{s}'.\n" ++
                    "Several accepted environment variables hold different values; unset all but one.\n",
                .{profile.id.slice()},
            );
            if (local_path.len > 0) std.debug.print(
                "When the environment sets none of them, the ones in {s} are read instead and must agree too.\n",
                .{local_path},
            );
            std.debug.print("No token value was printed.\n", .{});
        },
        else => {
            std.debug.print(
                "Authentication required for provider '{s}'.\n",
                .{profile.id.slice()},
            );
            if (profile.api_key_setup) |setup| {
                // A provider the user defined has no page: its key comes from
                // whoever runs it (`KeyPage.url`).
                const opens_page = for (setup.pages) |page| {
                    if (page.url != null) break true;
                } else false;
                if (opens_page) {
                    std.debug.print("  {s} login --provider {s}   (opens the page the key is created on, then stores it)\n", .{ command, profile.id.slice() });
                } else {
                    std.debug.print("  {s} login --provider {s}   (stores a key you paste; for a server that needs none, paste `{s}`)\n", .{ command, profile.id.slice(), no_key_placeholder });
                }
                if (setup.note) |note| std.debug.print("  {s}\n", .{note});
            } else if (profile.declaresInteractiveOAuth() and profile.oauth_client_id != null) {
                std.debug.print("  {s} login --provider {s}   (signs in in the browser, then stores the sign-in)\n", .{ command, profile.id.slice() });
            }
            for (profile.accepted_credential_kinds) |kind| {
                if (profile.canonicalEnvAlias(kind)) |canonical| {
                    std.debug.print("  export {s}=...\n", .{canonical});
                    if (local_path.len > 0) std.debug.print("    or {s}=... in {s} (read when metacodes starts)\n", .{ canonical, local_path });
                }
            }
            // A provider that signs in only (`chatgpt-codex`) takes no key.
            if (profile.takesApiKey()) std.debug.print("  {s} --api-key <key> --provider {s} ...\n", .{ command, profile.id.slice() });
            std.debug.print("No token value was printed.\n", .{});
        },
    }
}

fn isUsableConfiguredSession(config: types.Config, source: auth.CredentialSource) bool {
    return switch (source) {
        .cli_api_key, .fd_api_key, .env_api_key => true,
        .stored_api_key => config.model_explicit and config.reasoning_effort != null,
        .stored_oauth => false,
    };
}

fn parseArgs(init: std.process.Init, allocator: std.mem.Allocator, print_help: *const fn () void) types.Config {
    var config = types.Config{};
    var args = argsIter(init);
    defer args.deinit();
    parseArgsInto(&config, &args, allocator, print_help);
    return config;
}

/// 共享解析逻辑(parseArgs 生产路径 + parseArgsForTest 测试路径都走它)。
fn isAllDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// 参数错误统一落 config.parse_error(完整人话消息);main 打印后 exit 2。
fn setParseError(
    config: *types.Config,
    allocator: std.mem.Allocator,
    comptime fmt: []const u8,
    fmt_args: anytype,
) void {
    config.parse_error = std.fmt.allocPrint(allocator, fmt, fmt_args) catch "argument parse error";
}

fn parseArgsInto(config: *types.Config, args: *std.process.Args.Iterator, allocator: std.mem.Allocator, print_help: *const fn () void) void {
    // argv[0] 是程序名,显式消费。旧实现靠"未匹配即忽略"让它混过循环——
    // 那个静默 else 同时也吞掉了所有拼错的 flag(评估 treatment 参数
    // 拼错 → 无声降级),所以这里改为显式跳过 + 尾部 fail-closed。
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            print_help();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--version")) {
            config.show_version = true;
        } else if (std.mem.eql(u8, arg, "--model")) {
            if (args.next()) |m| {
                config.model = allocator.dupe(u8, m) catch m;
                config.model_explicit = true;
            }
        } else if (std.mem.eql(u8, arg, "--model-display-name")) {
            if (args.next()) |name| {
                config.model_display_name = allocator.dupe(u8, name) catch name;
            }
        } else if (std.mem.eql(u8, arg, "--reasoning-effort") or std.mem.eql(u8, arg, "--thinking")) {
            // 值域 fail-closed:拼错的档位静默落自适应 = 评估 treatment 无声降级。
            const e = args.next() orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.reasoning_effort = types.ReasoningEffort.parse(e) orelse {
                setParseError(config, allocator, "invalid value '{s}' for {s}", .{ e, arg });
                return;
            };
        } else if (std.mem.eql(u8, arg, "--temperature")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --temperature", .{});
                return;
            };
            config.temperature = std.fmt.parseFloat(f32, s) catch {
                setParseError(config, allocator, "invalid value '{s}' for --temperature", .{s});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--top-p")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --top-p", .{});
                return;
            };
            config.top_p = std.fmt.parseFloat(f32, s) catch {
                setParseError(config, allocator, "invalid value '{s}' for --top-p", .{s});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--prompt-cache-key")) {
            if (args.next()) |s| config.prompt_cache_key = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--parallel-tool-calls")) {
            if (args.next()) |s| {
                if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1")) config.parallel_tool_calls = true else if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "0")) config.parallel_tool_calls = false;
            }
        } else if (std.mem.eql(u8, arg, "--response-format")) {
            if (args.next()) |s| {
                if (std.mem.eql(u8, s, "json_object") or std.mem.eql(u8, s, "json_schema")) {
                    config.response_format = allocator.dupe(u8, s) catch s;
                }
            }
        } else if (std.mem.eql(u8, arg, "--api-key")) {
            if (args.next()) |k| config.api_key = allocator.dupe(u8, k) catch k;
        } else if (std.mem.eql(u8, arg, "--permission") or std.mem.eql(u8, arg, "--permission-mode")) {
            // 词表外的 mode 曾静默落 .default(最严档)——评估 harness 传
            // bypassPermissions 拼错时,付费 arm 会在错误权限档下跑完全程。
            const m = args.next() orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.permission_mode = @import("metacodes-internal").permission.mode.parseStrict(m) orelse {
                setParseError(config, allocator, "invalid permission mode '{s}'", .{m});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--settings")) {
            if (args.next()) |s| config.settings_path = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--allowedTools") or std.mem.eql(u8, arg, "--allowed-tools")) {
            if (args.next()) |s| config.allowed_tools = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--disallowedTools") or std.mem.eql(u8, arg, "--disallowed-tools")) {
            if (args.next()) |s| config.disallowed_tools = allocator.dupe(u8, s) catch s;
        } else if (config.preview.applyArg(arg) catch {
            setParseError(config, allocator, "unknown preview feature in '{s}'", .{arg});
            return;
        }) {} else if (std.mem.eql(u8, arg, "--verification-checkpoint")) {
            config.verification_checkpoint = true;
        } else if (std.mem.eql(u8, arg, "--verification-final-gate")) {
            config.verification_final_gate = true;
        } else if (std.mem.eql(u8, arg, "--verification-final-observe")) {
            config.verification_final_observe = true;
        } else if (std.mem.eql(u8, arg, "--requirement-ledger")) {
            config.requirement_ledger = true;
        } else if (std.mem.eql(u8, arg, "--requirement-ledger-observe")) {
            config.requirement_ledger_observe = true;
        } else if (std.mem.eql(u8, arg, "--delivery-cadence")) {
            config.delivery_cadence = true;
        } else if (std.mem.eql(u8, arg, "--delivery-cadence-observe")) {
            config.delivery_cadence_observe = true;
        } else if (std.mem.eql(u8, arg, "--no-progress-updates")) {
            config.progress_updates = false;
        } else if (std.mem.eql(u8, arg, "--progress-updates-observe")) {
            config.progress_updates_observe = true;
        } else if (std.mem.eql(u8, arg, "--host-check")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --host-check", .{});
                return;
            };
            if (std.mem.trim(u8, s, " \t\r\n").len == 0 or s.len > check_gate.MAX_COMMAND_BYTES) {
                setParseError(config, allocator, "invalid value for --host-check (need a non-empty command of at most {d} bytes)", .{check_gate.MAX_COMMAND_BYTES});
                return;
            }
            config.host_check_command = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--check-gate")) {
            config.check_gate = true;
        } else if (std.mem.eql(u8, arg, "--check-gate-observe")) {
            config.check_gate_observe = true;
        } else if (std.mem.eql(u8, arg, "--learning-turn")) {
            config.learning_turn = true;
        } else if (std.mem.eql(u8, arg, "--harnessmm")) {
            config.harnessmm = true;
        } else if (std.mem.eql(u8, arg, "--no-harnessmm")) {
            config.harnessmm = false;
        } else if (std.mem.eql(u8, arg, "--rsi")) {
            config.rsi = true;
        } else if (std.mem.eql(u8, arg, "--no-rsi")) {
            config.rsi = false;
        } else if (std.mem.eql(u8, arg, "--rsi-policy")) {
            const path = args.next() orelse {
                setParseError(config, allocator, "missing value for --rsi-policy", .{});
                return;
            };
            if (path.len == 0 or std.mem.startsWith(u8, path, "--")) {
                setParseError(config, allocator, "invalid value for --rsi-policy", .{});
                return;
            }
            config.rsi_policy_path = allocator.dupe(u8, path) catch path;
        } else if (std.mem.eql(u8, arg, "--learning-turn-observe")) {
            config.learning_turn_observe = true;
        } else if (std.mem.eql(u8, arg, "--verifier")) {
            config.verifier = true;
        } else if (std.mem.eql(u8, arg, "--verifier-observe")) {
            config.verifier_observe = true;
        } else if (std.mem.eql(u8, arg, "--verifier-model")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --verifier-model", .{});
                return;
            };
            if (std.mem.trim(u8, s, " \t\r\n").len == 0 or std.mem.eql(u8, s, "inherit")) {
                setParseError(config, allocator, "invalid value '{s}' for --verifier-model (expected a model or tier name)", .{s});
                return;
            }
            config.verifier_model = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--test-integrity")) {
            config.test_integrity = true;
        } else if (std.mem.eql(u8, arg, "--test-integrity-observe")) {
            config.test_integrity_observe = true;
        } else if (std.mem.eql(u8, arg, "--stall-gate")) {
            config.stall_gate = .enforce;
        } else if (std.mem.eql(u8, arg, "--stall-gate-observe")) {
            config.stall_gate = .observe;
        } else if (std.mem.eql(u8, arg, "--no-stall-gate")) {
            config.stall_gate = .off;
        } else if (std.mem.eql(u8, arg, "--check-gate-max")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --check-gate-max", .{});
                return;
            };
            const n = std.fmt.parseInt(u8, s, 10) catch 0;
            if (n == 0 or n > check_gate.HARD_MAX_CONTINUATIONS) {
                setParseError(config, allocator, "invalid value '{s}' for --check-gate-max (expected 1..{d})", .{ s, check_gate.HARD_MAX_CONTINUATIONS });
                return;
            }
            config.check_gate_max = n;
        } else if (std.mem.eql(u8, arg, "--delivery-cadence-thresholds")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --delivery-cadence-thresholds", .{});
                return;
            };
            const comma = std.mem.indexOfScalar(u8, s, ',') orelse {
                setParseError(config, allocator, "invalid value '{s}' for --delivery-cadence-thresholds (expected <first>,<second>)", .{s});
                return;
            };
            const first = std.fmt.parseInt(u32, s[0..comma], 10) catch 0;
            const second = std.fmt.parseInt(u32, s[comma + 1 ..], 10) catch 0;
            if (first == 0 or second <= first) {
                setParseError(config, allocator, "invalid value '{s}' for --delivery-cadence-thresholds (need 0 < first < second)", .{s});
                return;
            }
            config.delivery_cadence_first = first;
            config.delivery_cadence_second = second;
        } else if (std.mem.eql(u8, arg, "--add-dir")) {
            if (args.next()) |s| config.add_dirs = appendNulList(allocator, config.add_dirs, s);
        } else if (std.mem.eql(u8, arg, "--image")) {
            // headless 多模态输入(issue #10):可重复,顺序保留。路径在 headless.run
            // 读取校验(MIME 白名单/大小上限),这里只收集。
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --image", .{});
                return;
            };
            config.images = appendNulList(allocator, config.images, s);
        } else if (std.mem.eql(u8, arg, "--plugin-dir")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --plugin-dir", .{});
                return;
            };
            config.plugin_dirs = appendNulList(allocator, config.plugin_dirs, s);
        } else if (std.mem.eql(u8, arg, "--process-plugin-dir")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --process-plugin-dir", .{});
                return;
            };
            config.process_plugin_dirs = appendNulList(allocator, config.process_plugin_dirs, s);
        } else if (std.mem.eql(u8, arg, "--answers-file")) {
            if (args.next()) |s| config.answers_file = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--base-url")) {
            if (args.next()) |s| config.base_url = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--check-providers")) {
            config.check_providers = true;
        } else if (std.mem.eql(u8, arg, "--provider")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --provider", .{});
                return;
            };
            config.provider_profile = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--channel")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --channel", .{});
                return;
            };
            config.provider_channel = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--offer")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --offer", .{});
                return;
            };
            config.provider_offer = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--preset")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --preset", .{});
                return;
            };
            config.preset = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--openai-protocol")) {
            // 值域 fail-closed:拼错的协议名静默落默认 = 请求打到错误端点还不知情。
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --openai-protocol", .{});
                return;
            };
            config.openai_protocol_explicit = true;
            config.openai_protocol = types.OpenAIProtocol.parse(v) orelse {
                setParseError(config, allocator, "invalid value '{s}' for --openai-protocol (chat|chat_completions|responses)", .{v});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--auth-precedence")) {
            if (args.next()) |s| {
                if (auth.parsePrecedence(s)) |p| config.auth_precedence = p;
            }
        } else if (std.mem.eql(u8, arg, "--record")) {
            if (args.next()) |s| config.record_dir = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--state-dir") or std.mem.startsWith(u8, arg, "--state-dir=")) {
            const value = if (arg.len > "--state-dir".len) arg["--state-dir=".len..] else args.next() orelse {
                setParseError(config, allocator, "missing value for --state-dir", .{});
                return;
            };
            if (value.len == 0) {
                setParseError(config, allocator, "empty value for --state-dir", .{});
                return;
            }
            config.state_dir = allocator.dupe(u8, value) catch value;
        } else if (std.mem.eql(u8, arg, "--max-tokens")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --max-tokens", .{});
                return;
            };
            config.max_tokens = std.fmt.parseInt(u32, s, 10) catch {
                setParseError(config, allocator, "invalid value '{s}' for --max-tokens", .{s});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--no-theme")) {
            config.no_theme = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            config.verbose = true;
        } else if (std.mem.eql(u8, arg, "--lsp")) {
            config.lsp_enabled = true; // 默认已开;保留显式开启(可覆盖前面的 --no-lsp)
        } else if (std.mem.eql(u8, arg, "--no-lsp")) {
            // 默认开之后的逃生口(对齐 --no-theme/--no-browser 的否定式)。后写覆盖先写。
            config.lsp_enabled = false;
        } else if (std.mem.eql(u8, arg, "--agent-teams")) {
            config.agent_teams = true; // SW2:开 teams/teammates(TeamCreate/SendMessage 等)
        } else if (std.mem.eql(u8, arg, "--teammate")) {
            config.agent_teams = true; // SW6:进程外 teammate 模式(隐含 teams 开)
        } else if (std.mem.eql(u8, arg, "--agent-name")) {
            if (args.next()) |v| config.teammate_name = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--team-name")) {
            if (args.next()) |v| config.teammate_team = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--parent-session-id")) {
            if (args.next()) |v| config.teammate_parent_session = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-lease-id")) {
            if (args.next()) |v| config.teammate_lease_id = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-cwd")) {
            if (args.next()) |v| config.teammate_cwd = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-key-fd")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --teammate-key-fd", .{});
                return;
            };
            config.teammate_key_fd = std.fmt.parseInt(c_int, v, 10) catch {
                setParseError(config, allocator, "invalid value '{s}' for --teammate-key-fd", .{v});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--teammate-key-route")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --teammate-key-route", .{});
                return;
            };
            config.teammate_key_route = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-mode")) {
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --teammate-mode", .{});
                return;
            };
            if (std.mem.eql(u8, v, "process")) {
                config.teammate_out_of_process = true;
            } else if (std.mem.eql(u8, v, "thread") or std.mem.eql(u8, v, "in-process")) {
                // "thread" 是 --help 文档化的进程内档名;in-process 作别名。
                config.teammate_out_of_process = false;
            } else {
                setParseError(config, allocator, "invalid value '{s}' for --teammate-mode (process|thread)", .{v});
                return;
            }
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print")) {
            if (args.next()) |p| config.prompt = allocator.dupe(u8, p) catch p;
        } else if (std.mem.eql(u8, arg, "--json")) {
            config.json_output = true;
        } else if (std.mem.eql(u8, arg, "--stream-json")) {
            config.stream_json = true;
        } else if (std.mem.eql(u8, arg, "--web")) {
            // 可选端口参数:下一个 arg 是数字才吃掉(否则它是别的 flag,留给循环)。
            // Iterator 无 peek → 值拷贝试探(POSIX iterator 是纯索引 struct,拷贝安全)。
            config.web_port = 7777;
            var probe = args.*;
            if (probe.next()) |maybe_port| {
                if (std.fmt.parseInt(u16, maybe_port, 10)) |p| {
                    config.web_port = p;
                    _ = args.next();
                } else |_| if (isAllDigits(maybe_port)) {
                    // 纯数字但超出 u16:这是写错的端口,不是别的 flag——
                    // 落到终结 else 会误报 "unknown argument",在此给准确错误。
                    setParseError(config, allocator, "invalid port '{s}' for --web (0-65535)", .{maybe_port});
                    return;
                }
            }
        } else if (std.mem.eql(u8, arg, "serve")) {
            // U10-D:`serve [port]` daemon 模式(位置子命令)。可选端口(下一个 arg 是数字才吃)。
            config.serve_port = 7777;
            var probe = args.*;
            if (probe.next()) |maybe_port| {
                if (std.fmt.parseInt(u16, maybe_port, 10)) |p| {
                    config.serve_port = p;
                    _ = args.next();
                } else |_| if (isAllDigits(maybe_port)) {
                    setParseError(config, allocator, "invalid port '{s}' for serve (0-65535)", .{maybe_port});
                    return;
                }
            }
        } else if (std.mem.eql(u8, arg, "--sessions")) {
            // U10-C/#254:the multi-session daemon, with N sessions built at startup (N ≥ 0).
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --sessions", .{});
                return;
            };
            config.serve_sessions = std.fmt.parseInt(usize, v, 10) catch {
                setParseError(config, allocator, "invalid --sessions '{s}' (a session count, 0 or more)", .{v});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--max-sessions")) {
            // #254:the multi-session daemon's cap on live sessions.
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --max-sessions", .{});
                return;
            };
            const max = std.fmt.parseInt(usize, v, 10) catch 0;
            if (max == 0) {
                setParseError(config, allocator, "invalid --max-sessions '{s}' (a session count, 1 or more)", .{v});
                return;
            }
            config.serve_max_sessions = max;
        } else if (std.mem.eql(u8, arg, "--uds")) {
            // U10-B:daemon 附加 UDS+NDJSON 绑定(路径)。设置即启用(强制走 serveMulti)。
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --uds", .{});
                return;
            };
            config.uds_path = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--web-bind")) {
            // #253: validated here, so a typo fails before anything starts.
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --web-bind", .{});
                return;
            };
            config.web_bind = platform_net.parseIpLiteral(v, 0) catch |err| {
                setParseError(config, allocator, "invalid --web-bind '{s}': {s}", .{ v, webBindHint(err) });
                return;
            };
        } else if (std.mem.eql(u8, arg, "--web-token")) {
            // #252. The value is never echoed, not even in an error.
            const v = args.next() orelse {
                setParseError(config, allocator, "missing value for --web-token", .{});
                return;
            };
            web_surface.validateToken(v) catch |err| {
                setParseError(config, allocator, "invalid --web-token: {s}", .{webTokenHint(err)});
                return;
            };
            config.web_token = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--web-allow-unauth")) {
            config.web_allow_unauth = true;
        } else if (std.mem.eql(u8, arg, "--session")) {
            // task#20:显式 session id(subprocess resume 复用挂起 session 目录)。
            if (args.next()) |v| config.session_id = allocator.dupe(u8, v) catch null;
        } else if (std.mem.eql(u8, arg, "--suspendable")) {
            config.suspendable = true; // task#20:headless 遇 UI 工具挂起(写 suspend.json)而非 NotATty

        } else if (std.mem.eql(u8, arg, "--resume-response")) {
            // U8:值 = 迟来结果 JSON;`@path` 前缀从文件读(大结果/含引号免 shell 转义)。
            if (args.next()) |v| {
                if (v.len > 0 and v[0] == '@') {
                    config.resume_response = readFileAll(allocator, v[1..]) catch |e| blk: {
                        std.debug.print("error: could not read the --resume-response file: {s}\n", .{@errorName(e)});
                        break :blk null;
                    };
                } else {
                    config.resume_response = allocator.dupe(u8, v) catch v;
                }
            }
        } else if (std.mem.eql(u8, arg, "--resume")) {
            // A flag in the id's place means the id was left out.
            const v = args.next() orelse "";
            if (v.len == 0 or v[0] == '-') {
                setParseError(config, allocator, "missing session id for --resume", .{});
                return;
            }
            config.resume_session = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--dump-prompt")) {
            config.dump_prompt = true;
        } else if (std.mem.eql(u8, arg, "--sections")) {
            config.dump_prompt_sections = true;
        } else if (std.mem.eql(u8, arg, "--dump-plugins")) {
            config.dump_plugins = true;
        } else if (std.mem.eql(u8, arg, "-")) {
            // 从 stdin 读全部作为 prompt（headless pipe 模式）。读失败显式落
            // parse_error——静默 null 会掉进 TUI(或触发误导的 --image 组合报错)。
            config.prompt = readAllStdin(allocator) catch {
                // 与其它 setParseError 站点一致地立即返回:继续解析会让后续错误覆盖
                // 本条(泄漏 allocPrint 串),第二个 `-` 还会对已失败的 stdin 重读。
                setParseError(config, allocator, "failed to read stdin prompt for '-'", .{});
                return;
            };
        } else {
            // 未识别参数一律 fail-closed:记录后停止解析,由 main 报错退出。
            // 绝不静默忽略——flag 面是外部契约(评估 harness 靠它传 treatment)。
            if (arg.len > 0 and arg[0] == '-') {
                setParseError(config, allocator, "unknown flag '{s}'", .{arg});
            } else {
                setParseError(config, allocator, "unexpected positional argument '{s}' (metacodes takes no positionals)", .{arg});
            }
            return;
        }
    }
    // `--image` 只在 headless prompt 模式(-p/--print/stdin `-`)消费;其它任何模式
    // (TUI/serve/web/dump)静默忽略违背 issue #10"图绝不静默丢"铁律与 flag 面
    // fail-closed 契约。统一在 parse 尾部拒绝(parseArgsForTest 可测)。
    if (config.images != null and config.prompt == null and config.parse_error == null) {
        setParseError(config, allocator, "--image requires -p/--print (headless prompt mode)", .{});
    }
    if (config.dump_prompt_sections and !config.dump_prompt and config.parse_error == null) {
        setParseError(config, allocator, "--sections requires --dump-prompt", .{});
    }
    // `--resume` opens a session in the interactive REPL; every other mode
    // would ignore it, and `--session` names a different session identity.
    if (config.resume_session != null and config.parse_error == null) {
        const other: ?[]const u8 = if (config.prompt != null)
            "-p/--print or -"
        else if (config.web_port != null)
            "--web"
        else if (config.serve_port != null)
            "serve"
        else if (config.resume_response != null)
            "--resume-response"
        else if (config.session_id != null)
            "--session"
        else if (config.teammate_name.len > 0)
            "--teammate"
        else if (config.dump_prompt)
            "--dump-prompt"
        else if (config.dump_plugins)
            "--dump-plugins"
        else
            null;
        if (other) |flag| setParseError(config, allocator, "--resume opens the interactive REPL and cannot be combined with {s}", .{flag});
    }
    // The gate without a command would arm a no-op; a lone command would run
    // nothing. Either half alone is a mistyped treatment, so fail closed.
    if ((config.check_gate or config.check_gate_observe) and config.host_check_command == null and config.parse_error == null) {
        setParseError(config, allocator, "--check-gate / --check-gate-observe requires --host-check <cmd>", .{});
    }
    if (config.check_gate_max != null and !config.check_gate and !config.check_gate_observe and config.parse_error == null) {
        setParseError(config, allocator, "--check-gate-max requires --check-gate or --check-gate-observe", .{});
    }
    // The --web-* flags shape the HTTP surface of --web and serve; without
    // either they would configure nothing.
    if ((config.web_bind != null or config.web_token != null or config.web_allow_unauth) and
        config.web_port == null and config.serve_port == null and config.parse_error == null)
    {
        setParseError(config, allocator, "--web-bind / --web-token / --web-allow-unauth require --web or serve", .{});
    }
    // The daemon flags shape `serve`; anywhere else they would configure nothing.
    if ((config.serve_sessions != null or config.serve_max_sessions != null or config.uds_path != null) and
        config.serve_port == null and config.parse_error == null)
    {
        setParseError(config, allocator, "--sessions / --max-sessions / --uds require serve", .{});
    }
    // The cap belongs to the multi-session daemon, which --sessions or --uds selects.
    if (config.serve_max_sessions != null and config.serve_sessions == null and config.uds_path == null and config.parse_error == null) {
        setParseError(config, allocator, "--max-sessions requires --sessions or --uds (the multi-session daemon)", .{});
    }
    if (config.serve_sessions) |initial| if (initial > multiSessionCap(config.*) and config.parse_error == null) {
        setParseError(config, allocator, "--sessions {d} exceeds --max-sessions {d}", .{ initial, multiSessionCap(config.*) });
    };
}

/// The multi-session daemon's live-session cap: `--max-sessions`, else the default.
pub fn multiSessionCap(config: types.Config) usize {
    return config.serve_max_sessions orelse web_surface.DEFAULT_MAX_SESSIONS;
}

fn webBindHint(err: platform_net.AddressError) []const u8 {
    return switch (err) {
        error.InvalidAddress => "expected an IPv4 or IPv6 literal such as 127.0.0.1, 0.0.0.0, ::1 or :: (host names are not resolved)",
        error.ScopedAddress => "IPv6 zone ids (%interface) are not supported",
        error.Ipv4Mapped => "write the IPv4 address itself, not ::ffff:a.b.c.d",
    };
}

fn webTokenHint(err: web_surface.TokenError) []const u8 {
    return switch (err) {
        error.EmptyToken => "the token is empty",
        error.TokenTooLong => std.fmt.comptimePrint("the token is longer than {d} bytes", .{web_surface.MAX_TOKEN_LEN}),
        error.TokenCharset => "the token may only contain visible ASCII characters (no spaces or control bytes)",
    };
}

/// The learning-turn settings main reads from the environment; tests pass them in.
pub const LearningTurnEnv = struct {
    /// METACODES_LEARNING_TURN (`enforce` or `observe`), honoured in print mode.
    mode: ?[]const u8 = null,
    /// The end-of-run verdict source is armed: METACODES_SELF_EVOLUTION on,
    /// METACODES_HOST_CHECK pinnable and METACODES_TASK_HINT set
    /// (`host_check.endOfRunArmedFromEnv`).
    host_check_armed: bool = false,
};

/// After argument parsing: fill the learning-turn mode from
/// METACODES_LEARNING_TURN where no flag set it (print mode only; a flag
/// wins), then refuse a learning turn with no verdict source — the rule
/// `--check-gate` without `--host-check` follows. The in-run source is the
/// check gate (REPL and print mode); the end-of-run source is the
/// self-evolution host check (print mode only). Returns the message main
/// prints before exiting 2 (owned by `allocator`), or null to go on.
pub fn resolveLearningTurn(config: *types.Config, env: LearningTurnEnv, allocator: std.mem.Allocator) ?[]const u8 {
    const print_mode = config.prompt != null;
    if (!config.learning_turn and !config.learning_turn_observe and print_mode) if (env.mode) |text| {
        const mode = std.meta.stringToEnum(learning_turn.Mode, text) orelse
            return std.fmt.allocPrint(allocator, "invalid {s} '{s}' (expected enforce or observe)", .{ learning_turn.MODE_ENV, text }) catch "invalid " ++ learning_turn.MODE_ENV;
        switch (mode) {
            .enforce => config.learning_turn = true,
            .observe => config.learning_turn_observe = true,
        }
    };
    if (!config.learning_turn and !config.learning_turn_observe) return null;
    const in_run = (config.check_gate or config.check_gate_observe) and config.host_check_command != null;
    if (in_run or (print_mode and env.host_check_armed)) return null;
    return std.fmt.allocPrint(allocator, "--learning-turn / --learning-turn-observe needs a verdict source: " ++
        "--check-gate or --check-gate-observe with --host-check <cmd>, or in print mode " ++
        "METACODES_HOST_CHECK with METACODES_SELF_EVOLUTION=1 and METACODES_TASK_HINT", .{}) catch "--learning-turn needs a verdict source";
}

/// The verifier settings main reads from the environment; tests pass them in.
pub const VerifierEnv = struct {
    /// METACODES_VERIFIER (`enforce` or `observe`), honoured in print mode.
    mode: ?[]const u8 = null,
    /// The end-of-run host check is armed (`host_check.endOfRunArmedFromEnv`).
    host_check_armed: bool = false,
};

/// After argument parsing: fill the verifier mode from METACODES_VERIFIER
/// where no flag set it (print mode only; a flag wins), then refuse a
/// verifier with no pinned check to follow (verifier-only mode is out of
/// scope, design §11), `--verifier-model` without a verifier, and a verifier
/// beside the learning turn (its `contested` grounding is not implemented
/// yet, design §3.4). Returns the message main prints before exiting 2, or
/// null to go on.
pub fn resolveVerifier(config: *types.Config, env: VerifierEnv, allocator: std.mem.Allocator) ?[]const u8 {
    const print_mode = config.prompt != null;
    if (!config.verifier and !config.verifier_observe and print_mode) if (env.mode) |text| {
        const mode = std.meta.stringToEnum(isolated_verifier.Mode, text) orelse
            return std.fmt.allocPrint(allocator, "invalid {s} '{s}' (expected enforce or observe)", .{ isolated_verifier.MODE_ENV, text }) catch "invalid " ++ isolated_verifier.MODE_ENV;
        switch (mode) {
            .enforce => config.verifier = true,
            .observe => config.verifier_observe = true,
        }
    };
    if (!config.verifier and !config.verifier_observe) {
        if (config.verifier_model != null) return "--verifier-model requires --verifier or --verifier-observe";
        return null;
    }
    if (config.learning_turn or config.learning_turn_observe)
        return "--verifier / --verifier-observe cannot be combined with --learning-turn yet (doc/ISOLATED_VERIFIER_DESIGN.md §3.4)";
    const in_run = (config.check_gate or config.check_gate_observe) and config.host_check_command != null;
    if (in_run or (print_mode and env.host_check_armed)) return null;
    return std.fmt.allocPrint(allocator, "--verifier / --verifier-observe needs a pinned check to follow: " ++
        "--check-gate or --check-gate-observe with --host-check <cmd>, or in print mode " ++
        "METACODES_HOST_CHECK with METACODES_SELF_EVOLUTION=1 and METACODES_TASK_HINT", .{}) catch "--verifier needs a pinned check";
}

/// The web-surface settings main reads from the environment; tests pass them in.
pub const WebEnv = struct {
    /// METACODES_WEB_BIND.
    bind: ?[]const u8 = null,
    /// METACODES_WEB_TOKEN.
    token: ?[]const u8 = null,
};

/// #252/#253, after argument parsing and before anything starts: fill
/// `web_bind`/`web_token` from the environment where no flag set them (a flag
/// wins), validate them, and refuse a non-loopback bind without
/// authentication. Returns the message main prints before exiting 2 (owned by
/// `allocator`), or null to go on. Does nothing without --web or serve: the
/// variables configure only that surface. No message quotes the token.
pub fn resolveWebSurface(config: *types.Config, env: WebEnv, allocator: std.mem.Allocator) ?[]const u8 {
    if (config.web_port == null and config.serve_port == null) return null;
    if (config.web_bind == null) {
        if (env.bind) |text| {
            config.web_bind = platform_net.parseIpLiteral(text, 0) catch |err|
                return std.fmt.allocPrint(allocator, "invalid METACODES_WEB_BIND '{s}': {s}", .{ text, webBindHint(err) }) catch "invalid METACODES_WEB_BIND";
        }
    }
    if (config.web_token == null) {
        if (env.token) |token| {
            web_surface.validateToken(token) catch |err|
                return std.fmt.allocPrint(allocator, "invalid METACODES_WEB_TOKEN: {s}", .{webTokenHint(err)}) catch "invalid METACODES_WEB_TOKEN";
            config.web_token = token;
        }
    }
    const address = config.web_bind orelse platform_net.loopback(0);
    web_surface.checkExposure(address, config.web_token, config.web_allow_unauth) catch {
        // `{f}` prints host:port; the port is not chosen yet, so drop it.
        var buffer: [64]u8 = undefined;
        const host_port = std.fmt.bufPrint(&buffer, "{f}", .{address}) catch "the requested address";
        const host = host_port[0 .. std.mem.lastIndexOfScalar(u8, host_port, ':') orelse host_port.len];
        return std.fmt.allocPrint(allocator, "refusing to serve on {s} without authentication: set METACODES_WEB_TOKEN " ++
            "(preferred; a --web-token value is visible in ps) or pass --web-token, or pass --web-allow-unauth " ++
            "to let anyone who can reach the port use this session", .{host}) catch "refusing to serve on a non-loopback address without authentication";
    };
    return null;
}

/// The HTTP surface `--web`/`serve` start with: the resolved bind address on
/// `port`, the token, the operator's `--web-allow-unauth`, and the text
/// `--version` prints for `GET /health`.
pub fn webSurface(config: *const types.Config, port: u16, version: []const u8) web_surface.Surface {
    var address = config.web_bind orelse platform_net.loopback(port);
    address.setPort(port);
    return .{
        .address = address,
        .token = config.web_token,
        .allow_unauth = config.web_allow_unauth,
        .version = version,
    };
}

/// 读 stdin 全部内容（headless `-` 模式）。EOF 即停;读错误显式报错(不把
/// EINTR/EIO 截断的部分输入当完整 prompt)。
fn readAllStdin(allocator: std.mem.Allocator) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(0, chunk[0..chunk.len]);
        if (n < 0) return error.StdinReadFailed;
        if (n == 0) break;
        try buf.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
    return buf.toOwnedSlice(allocator);
}

/// U8:读整个文件(--resume-response @path 用)。owned by allocator。
fn readFileAll(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var pbuf: [4096]u8 = undefined;
    if (path.len >= pbuf.len) return error.PathTooLong;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const fd = pfs.open(@ptrCast(&pbuf), .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.FileNotFound;
    defer _ = pfs.close(fd);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, chunk[0..chunk.len]);
        if (n <= 0) break;
        try buf.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
    return buf.toOwnedSlice(allocator);
}

/// 累加一个 \x00 分隔的列表(--add-dir / --plugin-dir 可重复)。返回新分配的串,
/// 旧串泄漏到 session arena。
fn appendNulList(allocator: std.mem.Allocator, prev: ?[]const u8, item: []const u8) ?[]const u8 {
    if (prev) |p| {
        return std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ p, item }) catch p;
    }
    return allocator.dupe(u8, item) catch item;
}

test "the red lines for a pin no model list has say why, what the session uses instead and what to do" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const pin = "offer offer-46ba33844a6b37c91ac2c46a2039a211";
    try std.testing.expectEqualStrings(
        "The default model stored with /model (offer offer-46ba33844a6b37c91ac2c46a2039a211) cannot be used: no model list on this machine has it; choose another default with /model.",
        unavailableDefaultAlert(a, .{ .pin = pin, .why = "no model list on this machine has it" }, null) orelse return error.NoAlert,
    );
    try std.testing.expectEqualStrings(
        "The default model stored with /model (offer offer-46ba33844a6b37c91ac2c46a2039a211) cannot be used: Metask's model list could not be fetched (the Metask sign-in has expired), and none is kept on this machine. This session uses deepseek-v4-pro · from .env; sign in again with /login, or choose another default with /model.",
        unavailableDefaultAlert(a, .{
            .pin = pin,
            .why = "Metask's model list could not be fetched (the Metask sign-in has expired), and none is kept on this machine",
            .sign_in_again = .metask,
        }, .{ .model = "deepseek-v4-pro", .origin = .local_config }) orelse return error.NoAlert,
    );
    try std.testing.expectEqualStrings(
        "The preset work (offer offer-46ba33844a6b37c91ac2c46a2039a211) cannot be used: OpenRouter refused its key when its model list was requested; sign in again with /login openrouter, choose a model with /model, or edit the preset in /Users/you/.metacodes/config.json.",
        unavailablePresetAlert(a, .{
            .name = "work",
            .config_path = "/Users/you/.metacodes/config.json",
            .pin = pin,
            .why = "OpenRouter refused its key when its model list was requested",
            .sign_in_again = .openrouter,
        }) orelse return error.NoAlert,
    );
}

test "a stored Metask default takes the browser sign-in's key without the blanks around it (#485)" {
    // The variable would point the read at the developer's own auth.json.
    if (std.c.getenv(auth.AUTH_FILE_ENV) != null) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const path = try std.fs.path.joinZ(a, &.{ root, "auth.json" });

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\"  sk-browser-key\\n\"}" });
    _ = pfs.chmod(path.ptr, 0o600);
    try std.testing.expectEqualStrings("sk-browser-key", browserSignInKey(a, root) orelse return error.NoKey);

    // Blanks only: no key.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"api_key\":\" \\t \"}" });
    _ = pfs.chmod(path.ptr, 0o600);
    try std.testing.expect(browserSignInKey(a, root) == null);
}

test "the sign-in hints name the command that was run, the default sign-in first (#482)" {
    const a = std.testing.allocator;
    const cases = [_]struct { argv0: []const u8, command: []const u8 }{
        .{ .argv0 = "metacodes", .command = "metacodes" },
        .{ .argv0 = "metacodes-dev", .command = "metacodes-dev" },
        .{ .argv0 = "/Users/someone/.local/bin/metacodes-dev", .command = "metacodes-dev" },
    };
    for (cases) |case| {
        const command = invocation.commandName(a, .{ .argv0 = case.argv0 });
        try std.testing.expectEqualStrings(case.command, command);
        const login = try std.fmt.allocPrint(a, "  {s} login", .{command});
        defer a.free(login);

        const hint = try std.fmt.allocPrint(a, auth_required_hint, .{ .command = command });
        defer a.free(hint);
        // Every sign-in line but the environment variable runs this command,
        // and the first is the bare `login` a plain launch reads.
        var lines = std.mem.splitScalar(u8, hint, '\n');
        var sign_ins: usize = 0;
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "  ")) continue;
            if (std.mem.eql(u8, line, "  export METASK_API_KEY=...")) continue;
            try std.testing.expect(std.mem.startsWith(u8, line, login));
            if (sign_ins == 0) try std.testing.expectEqualStrings(login, line);
            sign_ins += 1;
        }
        try std.testing.expectEqual(@as(usize, 5), sign_ins);

        const incomplete = try std.fmt.allocPrint(a, incomplete_login_hint, .{ .command = command });
        defer a.free(incomplete);
        const run_login = try std.fmt.allocPrint(a, "Run `{s} login` in a terminal", .{command});
        defer a.free(run_login);
        try std.testing.expect(std.mem.indexOf(u8, incomplete, run_login) != null);
        try std.testing.expect(std.mem.indexOf(u8, incomplete, "select a model and reasoning effort") != null);
        try std.testing.expect(std.mem.indexOf(u8, incomplete, "API key") == null);

        const session = try std.fmt.allocPrint(a, metask_session_hint, .{ .command = command });
        defer a.free(session);
        const run_metask = try std.fmt.allocPrint(a, "run `{s} login --provider metask` to log in again", .{command});
        defer a.free(run_metask);
        try std.testing.expect(std.mem.indexOf(u8, session, run_metask) != null);
    }

    const dev = try std.fmt.allocPrint(a, auth_required_hint ++ no_token_printed, .{ .command = "metacodes-dev" });
    defer a.free(dev);
    try std.testing.expectEqualStrings(
        \\Authentication required.
        \\Use one of:
        \\  metacodes-dev login
        \\  metacodes-dev login --oauth-token-json <token-response.json>
        \\  metacodes-dev login --provider <id>
        \\  metacodes-dev login --provider <id> --oauth-token-json <token-response.json>
        \\  metacodes-dev login --api-key <key>
        \\  export METASK_API_KEY=...
        \\
        \\No token value was printed.
        \\
    , dev);
}

pub fn initializeProcess(init: std.process.Init, release_layout: ?bool, print_help: *const fn () void) void {
    @import("metacodes-internal").platform.signal.ignoreBrokenPipe();
    platform_term.initConsoleUtf8();
    if (release_layout) |release| {
        @import("metacodes-internal").util.toolchain.setLayout(if (release) .release else .development);
    }
    if (helpRequestedFirst(init)) {
        print_help();
        std.process.exit(0);
    }
}

pub fn restoreProcess() void {
    platform_term.restoreConsoleCp();
}
