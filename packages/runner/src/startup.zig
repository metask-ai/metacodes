const std = @import("std");
const model_name = @import("metacodes-internal").api.model_name;
const platform_term = @import("metacodes-internal").platform.terminal;
const platform_paths = @import("metacodes-internal").platform.paths;
const pfs = @import("metacodes-internal").platform.fs;
const types = @import("metacodes-internal").types;
const app_mod = @import("app.zig");
const client_mod = @import("metacodes-internal").client;
const auth = @import("metacodes-internal").core.auth;
const openrouter_login = @import("metacodes-internal").api.openrouter_login;
const openrouter_catalog = @import("metacodes-internal").api.openrouter_catalog;
const provider_oauth_mod = @import("metacodes-internal").provider.oauth;
const provider_ids_mod = @import("metacodes-internal").provider.ids;
const invocation = @import("metacodes-base").app.invocation;
const app_state_env = @import("app/state_env.zig");
const state_env_mod = app_state_env;
const app_route_state = @import("app/route_state.zig");
const route_state_mod = app_route_state;
const startup_view = @import("metacodes-base").app.startup_view;
const provider_keys = @import("metacodes-base").app.provider_keys;
const startup_order = @import("app/startup_order.zig");
const app_presets = @import("app/presets.zig");
const metask_session_list = @import("app/metask_session_list.zig");
const presets_mod = app_presets;
const fs_util = @import("metacodes-internal").util.fs;
const provider_offer = @import("metacodes-internal").provider.offer;
const provider_profile = @import("metacodes-internal").provider.profile;
const provider_registry = @import("metacodes-internal").provider.registry;
const provider_selection = @import("metacodes-internal").provider.selection;
const api_model_error = @import("metacodes-internal").api.model_error;
const requirement_ledger = @import("metacodes-internal").core.requirement_ledger;
const delivery_cadence = @import("metacodes-internal").core.delivery_cadence;
const progress_updates = @import("metacodes-internal").core.progress_updates;
const isolated_verifier = @import("metacodes-internal").core.isolated_verifier;
const learning_turn = @import("metacodes-internal").core.learning_turn;
const test_integrity = @import("metacodes-internal").core.test_integrity;
const stall_gate = @import("metacodes-internal").core.stall_gate;
const conversation = @import("metacodes-internal").core.conversation;
const message = @import("metacodes-internal").core.message;
const agent_loop = @import("metacodes-internal").core.agent_loop;
const harnessmm = @import("metacodes-internal").core.harnessmm;
const models_cache = @import("metacodes-internal").api.models_cache;
const metask_listing = @import("metacodes-internal").api.metask_listing;
const metask_oauth = @import("metacodes-internal").api.metask_oauth;
const http_proxy = @import("metacodes-internal").api.http_proxy;
const provider_host = @import("metacodes-internal").provider.host;
const swarm_context = @import("metacodes-internal").swarm.context;
const swarm_teammate_process = @import("metacodes-internal").swarm.teammate_process;
const launch = @import("metacodes-base").app.startup;
const state_recovery = @import("metacodes-base").app.state_recovery;
const abort = @import("metacodes-internal").util.abort;
const tool_result_metrics = @import("metacodes-internal").core.tool_result_metrics;
const transcript = @import("metacodes-internal").core.transcript;
const session_query = @import("metacodes-internal").core.session_query;
const session_migrate = @import("metacodes-internal").core.session_migrate;
const state_root_mod = @import("metacodes-base").util.state_root;
const next_step = @import("metacodes-base").next_step;
const teamwork_command = @import("metacodes-internal").teamwork.command;
const teamwork_mcp_server = @import("metacodes-internal").teamwork.mcp_server;
const permission = @import("metacodes-internal").permission_root;
const system_prompt = @import("metacodes-internal").core.system_prompt;
const prompt_sections = @import("metacodes-internal").core.prompt_sections;
const session_id = @import("metacodes-internal").core.session_id;
const writer_backend = @import("metacodes-internal").core.writer_backend;
const StoredDefault = startup_view.StoredDefault;
const web_surface = @import("web_surface.zig");
const sandbox_settings = @import("sandbox_settings.zig");
const teamwork_host = @import("teamwork_host.zig");
const headless = @import("headless.zig");
const build_options = @import("build_info");
const version_info = @import("metacodes-internal").version_info;
const VERSION = @import("metacodes-internal").version.semver;
const answer_queue = @import("metacodes-internal").core.answer_queue;
const recorder = @import("metacodes-internal").core.recorder;
const host_check = @import("metacodes-internal").core.host_check;
const teammate_route_mod = @import("app/teammate_route.zig");

pub const arguments = @import("arguments.zig");
pub const configuration = @import("configuration.zig");
pub const HelpPrinters = arguments.HelpPrinters;
const hostStateRoot = launch.hostStateRoot;
const hostSessionsRoot = launch.hostSessionsRoot;

pub fn configureNativeKernel(state_dir: []const u8) void {
    if (state_dir.len > 0) @import("metacodes-internal").core.context_caps.configureStateRoot(state_dir);
}

const invokedCommand = invocation.invokedCommand;
const dumpWrite = launch.dumpWrite;

pub fn commands(io: std.Io) launch.Commands {
    return .{
        .install = .{
            .defaults = configuration.installDefaults,
            .pending_setup = configuration.pendingLocalSetup,
            .has_sign_in = configuration.hasUsableSignIn,
        },
        .mcp = .{ .io = io, .check = configuration.checkMcp },
        .provider_keys = configuration.providerKeys,
        .accounts = .{
            .login_config = loginConfig,
            .prepare_logout = prepareLogout,
            .finish_metask_logout = finishMetaskLogout,
            .refresh_signed_in_models = configuration.refreshSignedInModels,
            .print_notices = configuration.printHostNotices,
        },
    };
}

pub inline fn start(init: std.process.Init, directories: launch.Directories, frontend: launch.Frontend) !void {
    const allocator = init.arena.allocator();
    keepRuntimeKeyFdFromChildren();
    directories.apply();
    const exit_code = switch (frontend.host) {
        .terminal => |ui| try ui.command(init, allocator, directories, commands(init.io)),
        .headless => |runner| runner.command(init, allocator, directories),
    };
    if (exit_code) |code| platform_term.exitProcess(code);

    var teamwork_host_config: types.Config = .{};
    const teamwork_request = try maybePrepareTeamwork(init, allocator, directories.consumed, &teamwork_host_config);
    var config = if (teamwork_request != null) teamwork_host_config else parseArgs(init, allocator, .{
        .short = frontend.printHelp,
        .all = frontend.printHelpAll,
    });

    if (config.parse_error) |parse_err| {
        std.debug.print("error: {s} (use --help to list supported flags)\n", .{parse_err});
        platform_term.exitProcess(2);
    }
    if (config.show_version) {
        // `--json` is the headless output flag; with `--version` it selects the
        // build identity document (doc/API.md, CLI surface).
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const info = version_info.BuildInfo.fromOptions(build_options);
        const render: *const fn (*std.Io.Writer, []const u8, version_info.BuildInfo) std.Io.Writer.Error!void =
            if (config.json_output)
                version_info.writeJson
            else if (config.verbose)
                version_info.writeText
            else
                version_info.writeShort;
        render(&out.writer, VERSION, info) catch |err| {
            std.debug.print("error: cannot render --version ({s})\n", .{@errorName(err)});
            platform_term.exitProcess(1);
        };
        dumpWrite(out.written());
        return;
    }
    // The web surface's bind address and token (#252/#253): environment
    // fallbacks and the non-loopback refusal, before anything starts.
    if (resolveWebSurface(&config, .{
        .bind = try platform_paths.envUtf8(allocator, "METACODES_WEB_BIND"),
        .token = try platform_paths.envUtf8(allocator, "METACODES_WEB_TOKEN"),
    }, allocator)) |refusal| {
        std.debug.print("error: {s}\n", .{refusal});
        platform_term.exitProcess(2);
    }
    // The learning turn's print-mode environment and its verdict-source rule.
    if (resolveLearningTurn(&config, .{
        .mode = try platform_paths.envUtf8(allocator, learning_turn.MODE_ENV),
        .host_check_armed = host_check.endOfRunArmedFromEnv(),
    }, allocator)) |refusal| {
        std.debug.print("error: {s} (use --help to list supported flags)\n", .{refusal});
        platform_term.exitProcess(2);
    }
    // The isolated verifier's print-mode environment and its pinned-check rule.
    if (resolveVerifier(&config, .{
        .mode = try platform_paths.envUtf8(allocator, isolated_verifier.MODE_ENV),
        .host_check_armed = host_check.endOfRunArmedFromEnv(),
    }, allocator)) |refusal| {
        std.debug.print("error: {s} (use --help to list supported flags)\n", .{refusal});
        platform_term.exitProcess(2);
    }
    directories.applyRemaining(config.state_dir, config.sessions_dir);

    // Process-mode teammates must bind the complete App initialization to
    // their parent's session. Adopting only after App.init would seed KG,
    // prompts, and provider-visible session state from a random
    // child id, then leave those snapshots stale after the writer switch.
    if (config.teammate_name.len > 0 and (config.teammate_parent_session.len == 0 or config.teammate_lease_id.len == 0)) {
        std.debug.print("error: --agent-name requires --parent-session-id and --teammate-lease-id\n", .{});
        platform_term.exitProcess(2);
    }
    if (config.teammate_name.len > 0 and config.teammate_parent_session.len > 0) {
        const parent = @import("metacodes-internal").core.session_id.SessionId.fromSlice(config.teammate_parent_session) orelse {
            std.debug.print("error: invalid --parent-session-id\n", .{});
            platform_term.exitProcess(2);
        };
        if (@import("metacodes-internal").core.session_id.SessionId.fromSlice(config.teammate_lease_id) == null) {
            std.debug.print("error: invalid --teammate-lease-id\n", .{});
            platform_term.exitProcess(2);
        }
        if (config.session_id) |explicit| {
            if (!std.mem.eql(u8, explicit, parent.asSlice())) {
                std.debug.print("error: --session and --parent-session-id must match for a teammate\n", .{});
                platform_term.exitProcess(2);
            }
        } else {
            config.session_id = allocator.dupe(u8, parent.asSlice()) catch {
                std.debug.print("error: out of memory while binding teammate session\n", .{});
                platform_term.exitProcess(2);
            };
        }
    }
    var teammate_key: ?[]u8 = null;
    defer if (teammate_key) |key| std.crypto.secureZero(u8, key);
    if ((config.teammate_key_fd != null) != (config.teammate_key_route != null)) {
        std.debug.print("error: a teammate key requires its descriptor and route together\n", .{});
        platform_term.exitProcess(2);
    }
    if (config.teammate_key_fd) |fd| {
        if (config.teammate_name.len == 0) {
            std.debug.print("error: --teammate-key-fd is only for a teammate process\n", .{});
            platform_term.exitProcess(2);
        }
        if (config.api_key != null or platform_paths.envIsPresent(auth.RUNTIME_API_KEY_FD_ENV)) {
            std.debug.print("error: --teammate-key-fd cannot be combined with --api-key or METACODES_API_KEY_FD\n", .{});
            platform_term.exitProcess(2);
        }
        teammate_key = teammate_route_mod.takeHandedKey(allocator, fd) catch |err| {
            std.debug.print("error: the key handed on --teammate-key-fd cannot be used: {s}\n", .{@errorName(err)});
            platform_term.exitProcess(2);
        };
        if (config.provider_profile == null or config.provider_channel == null) {
            std.debug.print("error: a teammate key requires a named provider and channel\n", .{});
            platform_term.exitProcess(2);
        }
    }

    // The state root, after `--version` (which needs no state) and before
    // anything that reads or writes some.
    config.state_root = hostStateRoot() catch platform_term.exitProcess(2);
    config.sessions_root = hostSessionsRoot() catch platform_term.exitProcess(2);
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
    var migration_notice: ?[]const u8 = null;
    var decided_sessions_root: ?[]const u8 = null;
    if (config.sessions_root.len > 0 and !std.mem.eql(u8, config.sessions_root, config.state_root)) {
        const migrates_legacy = blk: {
            const resolved_sessions = state_root_mod.resolveSessionsRoot() catch break :blk false;
            const resolved_state = state_root_mod.resolve() catch break :blk false;
            break :blk state_root_mod.legacyStateRootFor(resolved_state, resolved_sessions) != null;
        };
        if (migrates_legacy and config.state_root.len > 0) {
            var progress: MigrationProgress = .{ .started_ms = @import("metacodes-base").util.time.nowMs(), .tty = platform_term.isatty(2) };
            var mig = session_migrate.runStartupMigrationWith(allocator, config.state_root, config.sessions_root, .{
                .progress = progress.handle(),
                .once_per_process = true,
            }) catch null;
            progress.finish();
            defer if (mig) |*m| m.deinit(allocator);
            if (mig) |m| {
                if (m.used_fallback) {
                    _ = state_root_mod.fallbackSessionsRootToStateRoot() catch {};
                    config.sessions_root = config.state_root;
                } else {
                    state_root_mod.setLegacySessionsRoot(config.state_root) catch {};
                }
                decided_sessions_root = config.sessions_root;
                const warning: ?[:0]const u8 = if (m.used_fallback) if (m.warning) |w| allocator.dupeZ(u8, w) catch null else null else null;
                migration_notice = joinStartupNotices(allocator, warning, m.notice);
            }
        } else {
            @import("metacodes-internal").util.fs.mkdirParents(config.sessions_root) catch |err| {
                std.debug.print("warning: cannot create the sessions root {s} ({s}); sessions will not persist\n", .{ config.sessions_root, @errorName(err) });
            };
        }
    }
    const recovered_state = joinStartupNotices(allocator, recoverOrphanedState(allocator, init.io, config.state_root), migration_notice);
    const hands_recovered_over = recovered_state != null and !config.check_providers and frontend.host == .terminal and sessionMode(config) == .interactive;
    if (!hands_recovered_over) if (recovered_state) |text| std.debug.print("{s}\n", .{text});

    // 初始化日志：读 METACODES_LOG / METACODES_LOG_FILE 环境变量
    const log = @import("metacodes-internal").util.log;
    log.initFromEnv();
    if (config.verbose) log.enableVerbose();

    const command_line_base_url = config.base_url;
    // --- env fallback:base_url / record_dir(CLI flag 优先,env 兜底)---
    if (config.base_url == null) {
        if (switch (platform_paths.envInterned("METACODES_BASE_URL")) {
            .value => |v| v,
            .table_full => |last| last,
            .unset => null,
        }) |c| config.base_url = c;
    }
    applyAuthPrecedenceEnv(&config);
    if (config.record_dir == null) {
        if (try platform_paths.envOwned(allocator, "METACODES_RECORD_DIR")) |c| config.record_dir = c;
    }
    if (try platform_paths.envUtf8(allocator, "METACODES_LONG_HORIZON_ARM")) |value| {
        config.long_horizon_arm = types.LongHorizonArm.parse(value) orelse {
            std.debug.print("error: invalid METACODES_LONG_HORIZON_ARM '{s}'\n", .{value});
            platform_term.exitProcess(2);
        };
    }

    // `--check-providers` is a dry run: it validates the configuration and
    // prints the routes it produces before any credential is resolved or any
    // request URL is built, which is exactly when a bad definition should be
    // explained.
    if (config.check_providers) {
        platform_term.exitProcess(checkProviders(allocator));
    }

    const mode = sessionMode(config);
    const interactive_tui = mode == .interactive;
    const terminal: ?launch.Frontend.Terminal = switch (frontend.host) {
        .terminal => |ui| ui,
        .headless => |runner| blk: {
            if (teamwork_request == null and mode != null) {
                std.debug.print("error: {s}\n", .{runner.unsupportedSession(mode.?)});
                platform_term.exitProcess(2);
            }
            break :blk null;
        },
    };
    if (interactive_tui) if (terminal) |ui| {
        ui.offerUpdate(init, allocator, config.state_root, if (hands_recovered_over) recovered_state else null, decided_sessions_root, sandbox_settings.isTurnedOn(allocator, .here(allocator, config.settings_path)));
        if (hands_recovered_over) {
            std.debug.print("{s}\n", .{recovered_state.?});
        }
    };
    if (!interactive_tui) http_proxy.setStderrNoticeEnabled(true);

    var resumed_display_label: ?[]const u8 = null;
    if (config.resume_session) |resume_arg| {
        const term = platform_paths.envUtf8(allocator, "TERM") catch null;
        defer if (term) |t| allocator.free(t);
        const can_fullscreen = interactive_tui and platform_term.isatty(0) and !(if (term) |t| std.mem.eql(u8, t, "dumb") else false);
        const resolved = resolveResumeSession(allocator, config.sessions_root, resume_arg, can_fullscreen) catch platform_term.exitProcess(1);
        config.session_id = resolved.session_id;
        resumed_display_label = resolved.display_label;
    }

    // --- <state root>/.env (#486) ---
    // The install's local configuration, read once: a layer below the process
    // environment for the names it may set (packages/runner/src/app/state_env.zig), never
    // setenv. It outlives every App built from `config`: they borrow it.
    var local_config = loadLocalConfig(init.gpa, allocator, config.state_root);
    defer local_config.deinit();
    // The TUI gets its warning in the log, once it owns the terminal (below).
    const tui_owns_stderr = interactive_tui and !config.verbose and platform_term.isatty(2);
    if (!tui_owns_stderr) {
        warnLocalConfig(allocator, &local_config, .stderr);
        warnIgnoredConfig(allocator, config.state_root, .stderr);
    }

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
    const channel_named = config.provider_channel != null or config.provider_offer != null;
    const cli_reasoning_effort_explicit = config.reasoning_effort != null;
    const inputs = routing.prepareStartup(allocator, &config, &local_config, .run);
    const model_named = config.model_explicit;
    const model_from_env = inputs.model_from_env;
    var model_source: routing.ModelSource = if (model_named) .explicit else .unset;
    var retired_warns: routing.ModelWarnDedupe = .{};
    var startup_warned_model: ?[]const u8 = null;
    const preset_facts = inputs.presets;
    const local_metask_key = inputs.local_metask_key;
    var startup_facts = startupFacts(allocator, config, &local_config, local_metask_key, &preset_facts);
    const metask_legacy_requested = startup_facts.metask_key_requested or teammate_key != null;
    var startup_metask: ?provider_oauth_mod.Session = null;
    defer if (startup_metask) |*session| session.deinit();
    const metask_search: ?MetaskSearch = if (startup_facts.metask_session and !metask_legacy_requested) .{
        .io = init.io,
        .gpa = init.gpa,
        .session = &startup_metask,
        .allow_retired_fallback = config.base_url == null and !model_named,
        .model_override = model_named,
    } else null;
    const stops_unbound = !(config.dump_prompt or config.dump_plugins) and !(interactive_tui and platform_term.isatty(0));
    var stored_list: ?MetaskList = null;
    var retired_global_replacement: ?routing.RetiredReplacement = null;
    var retired_global_unreplaced: ?routing.RetiredUnreplaced = null;
    var stored_retired_metask_override = false;
    if (startup_facts.stored_default == .unresolved) if (lookUpStoredDefault(allocator, config, metask_search)) |stored| switch (stored.lookup) {
        .found => |list| stored_list = list,
        .retired_overridden => |list| {
            stored_list = list;
            stored_retired_metask_override = true;
        },
        .retired_replaced => |rep| {
            retired_global_replacement = rep;
            stored_list = rep.list;
            if (!interactive_tui and retired_warns.first(allocator, rep.old_model)) {
                std.debug.print("warning: model {s} is retired; switched to {s} for this run. Use /model, --model <id>, or --provider <id> --model <id> to choose another.\n", .{ rep.old_model, rep.new_model });
                startup_warned_model = rep.old_model;
            }
        },
        .retired_unreplaced => |unrep| {
            retired_global_unreplaced = unrep;
            stored_list = unrep.list;
            if (!interactive_tui and retired_warns.first(allocator, unrep.old_model)) {
                std.debug.print("warning: model {s} is retired; no same-family replacement is available. Use /model, --model <id>, or --provider <id> --model <id> to choose another.\n", .{unrep.old_model});
                startup_warned_model = unrep.old_model;
            }
        },
        .missing => |missing| {
            const unavailable: StoredDefault.Unavailable = .{ .pin = stored.pin, .why = missing.why, .sign_in_again = missing.sign_in_again };
            if (stops_unbound) failUnavailableDefault(allocator, unavailable, stored.config_path, metask_search != null, if (model_from_env) config.model else null);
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
                    platform_term.exitProcess(2);
                }
                config.provider_profile = chosen.name;
                if (!config.model_explicit) if (local_config.get(state_env_mod.model_variable)) |model| {
                    config.model = model;
                    config.model_explicit = true;
                    model_source = .explicit;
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
    if (preset_applied and model_source == .unset) model_source = .preset;
    const preset_unavailable: ?UnavailablePreset = switch (preset_outcome) {
        .unavailable => |unavailable| unavailable,
        else => null,
    };
    if (preset_unavailable) |unavailable| if (stops_unbound) failUnavailablePreset(allocator, unavailable);
    if (startup_decision == .directory_unchosen and stops_unbound) {
        std.debug.print("{s}", .{unchosenDirectoryError(allocator, &preset_facts)});
        platform_term.exitProcess(2);
    }
    if (metask_session_sign_in) {
        config.provider_profile = "metask";
        if (routing.applyStoredLoginSelectionSource(allocator, &config) catch |err| blk: {
            log.debug("auth", "stored model selection unavailable: {s}", .{@errorName(err)});
            break :blk false;
        }) model_source = .stored_login;
    }
    const headless_sign_in_unchosen = unchosen: {
        if (!(stops_unbound and !config.model_explicit and !preset_applied and !metask_legacy_requested and startup_facts.metask_session and
            std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask"))) break :unchosen false;
        if (routing.applyStoredLoginSelectionSource(allocator, &config) catch false) model_source = .stored_login;
        break :unchosen !config.model_explicit;
    };
    const requested_base_url = config.base_url;
    const infer_metask_gateway = requested_base_url == null and !metask_legacy_requested;
    if (infer_metask_gateway and std.ascii.eqlIgnoreCase(config.provider_profile orelse "", "metask")) {
        const session = try loadStartupMetask(&startup_metask, init.gpa, config.state_root);
        config.base_url = if (try startupMetaskGateway(allocator, session)) |gateway| try allocator.dupe(u8, gateway) else null;
    } else if (requested_base_url) |url| {
        const base = routing.providerBaseUrl(allocator, config.provider_profile, url);
        if (base.len != url.len) config.base_url = try allocator.dupe(u8, base);
    }
    // Whether level 4 decided the route: a stored Metask default then also
    // takes the browser sign-in's key (`browserSignInKey`).
    var stored_default_applied = false;
    var metask_start_listing: app_mod.App.MetaskStartListing = .not_needed;
    const start_key = routing.StartKey.at(startup_decision);
    var pending_model: ?provider_ids_mod.Slug = null;
    var pending_require_listed_model = false;
    var pending_stored_model: ?[]const u8 = null;
    var pending_stored_effort: ?types.ReasoningEffort = null;
    if (config.provider_profile) |profile_name| {
        const metask_model_waits_for_list = config.model_explicit and teammate_key == null and
            start_key == .from_config and std.ascii.eqlIgnoreCase(profile_name, "metask") and
            (startup_facts.metask_session or metask_legacy_requested);
        if (metask_model_waits_for_list) {
            pending_model = provider_ids_mod.Slug.lit("metask");
            config.resolved_provider_id = try allocator.dupe(u8, "metask");
        } else switch (routing.applyStartRoute(&config, allocator, profile_name, start_key)) {
            .bound => {},
            .model_unchosen => |provider| {
                pending_model = provider;
                config.resolved_provider_id = try allocator.dupe(u8, provider.slice());
            },
        }
    } else if (config.provider_offer != null) {
        // An offer id names its own provider; requiring `--provider` beside it
        // would make a copied offer id unusable on its own.
        applyProviderRoute(&config, allocator, null);
        model_source = .explicit;
    } else if (stored_default.consulted() and stored_retired_metask_override) {
        const list = stored_list.?;
        config.provider_profile = "metask";
        if (config.provider_channel == null) config.provider_channel = "default";
        if (requested_base_url) |base_url| {
            config.base_url = try allocator.dupe(u8, routing.providerBaseUrl(allocator, "metask", base_url));
        } else if (config.base_url == null) {
            config.base_url = list.gateway;
        }
        bindPendingModelMode(&config, allocator, start_key, .{ .gateway = list.gateway, .body = list.body, .wires = .messages_and_chat }, true, model_from_env);
        stored_default_applied = true;
        model_source = .explicit;
        if (list.live) {
            metask_start_listing = .{ .live = .{ .body = list.body, .at_ms = @import("metacodes-internal").util.time.nowMs(), .complete = list.complete, .previous_kept = list.previous_kept } };
        }
    } else if (stored_default.consulted() and model_named) {
        const metask_waits_for_list = teammate_key == null and start_key == .from_config and
            (startup_facts.metask_session or metask_legacy_requested);
        switch (routing.applyStoredSelectionWithModel(&config, allocator, stored_list, start_key, requested_base_url, metask_waits_for_list, model_from_env)) {
            .bound => {
                stored_default_applied = true;
                model_source = .explicit;
                if (stored_list) |list| if (list.live) {
                    metask_start_listing = .{ .live = .{ .body = list.body, .at_ms = @import("metacodes-internal").util.time.nowMs(), .complete = list.complete, .previous_kept = list.previous_kept } };
                };
            },
            .pending_metask => |pending| {
                if (infer_metask_gateway) {
                    const session = try loadStartupMetask(&startup_metask, init.gpa, config.state_root);
                    config.base_url = if (try startupMetaskGateway(allocator, session)) |gateway| try allocator.dupe(u8, gateway) else null;
                }
                pending_model = provider_ids_mod.Slug.lit("metask");
                pending_require_listed_model = true;
                pending_stored_model = pending.stored_model;
                pending_stored_effort = pending.stored_effort;
                stored_default_applied = true;
                model_source = .explicit;
            },
            .none => {
                config.provider_kind = inferProviderKind(config.model);
            },
        }
    } else if (stored_default.consulted() and retired_global_replacement != null) {
        if (retired_global_replacement) |rep| {
            config.provider_profile = "metask";
            config.model = rep.new_model;
            config.model_explicit = true;
            if (!cli_reasoning_effort_explicit) config.reasoning_effort = rep.effort;
            if (config.base_url == null) config.base_url = rep.list.gateway;
            bindPendingModel(&config, allocator, start_key, .{ .gateway = rep.list.gateway, .body = rep.list.body, .wires = .messages_and_chat });
            stored_default_applied = true;
            model_source = .stored_default;
            metask_start_listing = .{ .live = .{ .body = rep.list.body, .at_ms = @import("metacodes-internal").util.time.nowMs(), .complete = true, .previous_kept = rep.list.previous_kept } };
        }
    } else if (stored_default.consulted() and retired_global_unreplaced != null) {
        if (retired_global_unreplaced) |unrep| {
            config.provider_profile = "metask";
            config.model = unrep.old_model;
            config.model_explicit = true;
            if (!cli_reasoning_effort_explicit) config.reasoning_effort = unrep.effort;
            if (config.base_url == null) config.base_url = unrep.list.gateway;
            bindPendingModel(&config, allocator, start_key, null);
            stored_default_applied = true;
            model_source = .stored_default;
            metask_start_listing = .{ .live = .{ .body = unrep.list.body, .at_ms = @import("metacodes-internal").util.time.nowMs(), .complete = true, .previous_kept = unrep.list.previous_kept } };
        }
    } else if (stored_default.consulted() and applyStoredSelection(&config, allocator, stored_list)) {
        stored_default_applied = true;
        model_source = .stored_default;
    } else {
        config.provider_kind = inferProviderKind(config.model);
    }

    const saved_selection = stored_default_applied or preset_applied;
    if (stored_default_applied and !model_named and requested_base_url != null and selectedProfileIsMetask(config)) {
        if (requested_base_url) |base_url| {
            config.base_url = routing.providerBaseUrl(allocator, "metask", base_url);
            applyProviderRoute(&config, allocator, "metask");
        }
    } else if (pending_model == null and !(stored_default_applied and model_named) and infer_metask_gateway and startup_metask == null and std.ascii.eqlIgnoreCase(config.resolved_provider_id orelse "", "metask")) {
        const session = try loadStartupMetask(&startup_metask, init.gpa, config.state_root);
        if (session.tokens != null) if (try startupMetaskGateway(allocator, session)) |gateway| {
            config.base_url = gateway;
            applyProviderRoute(&config, allocator, "metask");
        };
    }

    // --- OpenAI wire 协议:CLI --openai-protocol 优先,env METACODES_OPENAI_PROTOCOL 兜底(同 auth_precedence 约定)。
    // 词表 responses | chat | chat_completions;词表外 fail-closed(不许静默落默认端点)。
    // **绝不从 base_url/model 推断**——协议选择是显式配置。
    if (try platform_paths.envUtf8(allocator, "METACODES_OPENAI_PROTOCOL")) |value| {
        const from_env = types.OpenAIProtocol.parse(value) orelse {
            std.debug.print("error: invalid METACODES_OPENAI_PROTOCOL '{s}'\n", .{value});
            platform_term.exitProcess(2);
        };
        if (!config.openai_protocol_explicit) {
            config.openai_protocol_explicit = true;
            config.openai_protocol = from_env;
        }
    }
    if (config.openai_protocol_explicit and config.openai_protocol == .responses) {
        const is_metask = if (config.provider_profile) |name|
            routing.providerIsMetask(allocator, name)
        else
            std.ascii.eqlIgnoreCase(config.resolved_provider_id orelse "", "metask");
        if (is_metask) {
            std.debug.print("error: Metask exposes the OpenAI chat/completions route, not Responses API\n", .{});
            platform_term.exitProcess(2);
        }
    }
    const protocol_notice: ?[]const u8 = if (pending_model == null) routing.applyExplicitOpenAiProtocol(&config, allocator, .{
        .requested_base_url = requested_base_url,
        .channel_named = channel_named,
    }) else null;
    routing.alignOpenAiEndpoint(&config, allocator);
    if (protocol_notice) |notice| if (!interactive_tui) std.debug.print("note: {s}\n", .{notice});

    if (teammate_key) |key| {
        try applyMetaskWire(&config, allocator);
        const actual = teammate_route_mod.startupKeyRoute(&config);
        if (actual == null or !std.mem.eql(u8, &actual.?, config.teammate_key_route.?)) {
            std.debug.print("error: the teammate route differs from the route that owns its key\n", .{});
            platform_term.exitProcess(2);
        }
        config.api_key = key;
    }

    // --- 预置应答队列(Stage 3):--answers-file 优先,METACODES_ANSWERS env 兜底 ---
    try loadAnswers(allocator, config.answers_file);

    // --- record/replay cassette 录制目录(Stage 7)---
    if (config.record_dir) |dir| recorder.setDir(dir);

    // 交互式 TUI 拥有终端:禁止日志写 stderr(fd 2),否则 err/warn 与渲染(render_region.flush 也走
    // std.debug.print→fd 2)字节级交错,把固定区写花、滚屏 desync。日志仍写文件(METACODES_LOG_FILE)。
    // **gate 必须查渲染所在的 fd 2**(不是 fd 1):`metacodes >file` 只重定向 stdout、TUI 仍渲染到 fd 2 的
    // 终端,此时也要抑制日志。verbose(用户显式要日志)/ fd 2 非 tty(无终端可写花)不关。
    // **必须在 App.init 之前**:init 期的 warn/err(如 KG 降级告警)否则抢在 gate 前直接打进终端,
    // 留在 TUI 上方成残行,且超宽行在 strict-autowrap 终端还会折行挤歪整屏。
    // 非 TUI 模式(teammate/serve/web/resume/headless/dump)无渲染流,保留 stderr 日志。
    const quiet_stderr = interactive_tui and !config.verbose and platform_term.isatty(2);
    if (quiet_stderr) log.setStderrEnabled(false);
    if (terminal) |ui| {
        const preview = @import("metacodes-internal").core.file_config.resolvePreview(allocator, config.state_root, config.preview) catch config.preview;
        const features = preview.features();
        var enabled: launch.Preview = .{};
        inline for (std.enums.values(types.PreviewFeature)) |feature| {
            @field(enabled, @tagName(feature)) = features.has(feature);
        }
        ui.startKernel(.{
            .state_dir = config.state_root,
            .sessions_dir = config.sessions_root,
            .verbose = config.verbose,
            .quiet_stderr = quiet_stderr,
            .preview = enabled,
            .session = if (mode != null) .{
                .enable_teams = config.agent_teams,
                .progress_updates = config.progress_updates,
            } else null,
        });
    } else {
        configureNativeKernel(config.state_root);
    }
    if (quiet_stderr) {
        warnLocalConfig(allocator, &local_config, .log);
        warnIgnoredConfig(allocator, config.state_root, .log);
    }
    // The REPL shows its prompt while MCP servers connect and TinyKG comes
    // up, and joins both before its first request. The REPL and serve
    // run on an AgentCore Session, which connects the configured MCP servers
    // itself; every other frontend waits for them in App.init.
    if (interactive_tui) config.kg_connect = .first_request;
    if (mode != null) config.mcp_connect = .disabled;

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
    // `-p`, `-`, `serve`, resumed suspensions, teammates and a REPL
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
    const runtime_key_named = start_key == .runtime_descriptor;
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
                config.base_url = if (requested_base_url) |url| routing.providerBaseUrl(allocator, "metask", url) else null;
                applyProviderRoute(&config, allocator, "metask");
                pending_model = null;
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
                std.debug.print("error: the Metask sign-in could not be renewed: Metask cannot be reached or did not answer. Check the connection and start again, or pass --provider <id> --model <id> to use another provider.\n", .{});
                platform_term.exitProcess(2);
            } else {
                std.debug.print("Metask OAuth refresh failed: {s}\n", .{@errorName(err)});
            }
            return err;
        };
        metask_oauth_selected = provider_secret != null and !browser_key;
        if (metask_oauth_selected) config.metask_session_gateway = try allocator.dupe(u8, session.tokens.?.gateway_url orelse "");
    } else if (resolves_credential and metask_scope and metask_legacy_explicit) {
        const scoped = configuration.resolveProviderScopedCredential(allocator, config, "metask", invokedCommand) catch |err| return err;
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
        if (configuration.resolveProviderScopedCredentialReporting(allocator, config, config.provider_profile.?, report, invokedCommand)) |scoped| {
            provider_secret = scoped.secret;
            credential_origin = scoped.origin;
            start_key_from_flag = scoped.origin == .flag;
        } else |err| {
            if (!may_open_unbound or err != error.MissingCredentials) {
                // Any other refusal (conflicting variables) still stops the
                // start, with the help it always printed.
                if (report == .quiet) {
                    if (configuration.resolveProviderScopedCredentialReporting(allocator, config, config.provider_profile.?, .print_help, invokedCommand)) |again| {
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
    if (teammate_key == null and pending_model == null) try applyMetaskWire(&config, allocator);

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
    if (metask_scope and !saved_selection and startup_decision != .directory_unchosen) {
        if (routing.applyStoredLoginSelectionSource(allocator, &config) catch |err| blk: {
            log.debug("auth", "stored model selection unavailable: {s}", .{@errorName(err)});
            break :blk false;
        }) model_source = .stored_login;
    }
    if (pending_model) |provider| if (unbound == null and !introspection_only) {
        const start_secret: ?[]const u8 = if (provider_secret) |secret| secret else if (resolved_credential) |credential| credential.bearer_token else null;
        const lists_at_start = !config.model_explicit or config.metask_oauth_selected or metask_legacy_explicit;
        if (start_secret != null and lists_at_start) {
            const start_deadline_ms = if (config.model_explicit) client_mod.STARTUP_PROBE_TIMEOUT_MS else metask_listing.LISTING_DEADLINE_MS;
            const listed = listMetaskAtStart(allocator, init.io, &config, if (startup_metask) |*session| session else null, start_secret.?, !config.model_explicit or !config.metask_oauth_selected, start_deadline_ms);
            metask_start_listing = listed.handed;
            if (headless_sign_in_unchosen) {
                chooseListedDefault(&config, allocator, listed);
                model_source = .listed_default;
            }
            const metask_gateway_owned = requested_base_url == null and
                routing.sessionGatewayMatches(if (startup_metask) |*session| session else null, listed.gateway) and
                (if (config.base_url) |base| routing.requestGatewayMatches(base, listed.gateway) else true);
            if (config.metask_oauth_selected and config.model_explicit and metask_gateway_owned) switch (listed.handed) {
                .live => |live| if (live.complete) {
                    if (model_source == .stored_login) {
                        switch (routing.evaluateMetaskModel(allocator, listed.gateway, live.body, listed.wires, config.model, config.reasoning_effort)) {
                            .listed => {},
                            .replaced => |rep| {
                                const old_model = config.model;
                                config.model = rep.model;
                                if (!cli_reasoning_effort_explicit) config.reasoning_effort = rep.effort;
                                if (!interactive_tui and retired_warns.first(allocator, old_model)) {
                                    std.debug.print("warning: model {s} is retired; switched to {s} for this run. Use /model, --model <id>, or --provider <id> --model <id> to choose another.\n", .{ old_model, rep.model });
                                    startup_warned_model = old_model;
                                }
                            },
                            .retired_no_replacement => {
                                if (!interactive_tui and retired_warns.first(allocator, config.model)) {
                                    std.debug.print("warning: model {s} is retired; no same-family replacement is available. Use /model, --model <id>, or --provider <id> --model <id> to choose another.\n", .{config.model});
                                    startup_warned_model = config.model;
                                }
                            },
                        }
                    } else if (model_source.isExplicit() and !pending_require_listed_model) {
                        switch (routing.evaluateMetaskModel(allocator, listed.gateway, live.body, listed.wires, config.model, null)) {
                            .listed => {},
                            .replaced, .retired_no_replacement => {
                                if (!interactive_tui and retired_warns.first(allocator, config.model)) {
                                    std.debug.print("warning: model {s} is not in Metask's current model list; continuing with it as requested.\n", .{config.model});
                                    startup_warned_model = config.model;
                                }
                            },
                        }
                    }
                },
                else => {},
            };
            switch (listed.handed) {
                .live => |live| bindPendingModelMode(&config, allocator, start_key, .{ .gateway = listed.gateway, .body = live.body, .wires = listed.wires }, pending_require_listed_model, model_from_env),
                .kept => |body| bindPendingModelMode(&config, allocator, start_key, .{ .gateway = listed.gateway, .body = body, .wires = listed.wires }, pending_require_listed_model, model_from_env),
                .failed => |why| if (config.model_explicit) {
                    log.info("catalog", "{s}: {s}", .{ metaskFailedListLogMessage(pending_require_listed_model), why });
                    bindPendingModelMode(&config, allocator, start_key, null, pending_require_listed_model, model_from_env);
                } else {
                    log.info("catalog", "no model is chosen and Metask's model list is not available: {s}", .{why});
                    if (!may_open_unbound) routing.failStartupRoute(allocator, .{ .model_unchosen = provider });
                    unbound = .{ .metask_model_unchosen = why };
                },
                .not_needed => unreachable,
            }
        } else if (config.model_explicit) {
            bindPendingModelMode(&config, allocator, start_key, null, pending_require_listed_model, model_from_env);
        }
        if (unbound == null and config.reasoning_effort == null) if (pending_stored_model) |stored_model| {
            if (std.mem.eql(u8, config.model, stored_model)) {
                config.reasoning_effort = pending_stored_effort;
            }
        };
        if (unbound == null and teammate_key == null) try applyMetaskWire(&config, allocator);
    };
    if (headless_sign_in_unchosen and !config.model_explicit) routing.failNoModelChosen();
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
    const response_format_notice: ?[]const u8 = if (unbound == null) try responseFormatNotice(allocator, config) else null;
    if (response_format_notice) |notice| if (!interactive_tui) std.debug.print("warning: {s}\n", .{notice});
    const models_toml_notice: ?[]const u8 = @import("metacodes-internal").api.model_context.legacyNoticeForStateRoot(allocator, config.state_root);
    if (models_toml_notice) |notice| if (!interactive_tui) std.debug.print("warning: {s}\n", .{notice});
    const metask_api_base_url_hint: ?[]const u8 = metaskApiBaseUrlNotice(allocator, config.state_root, requested_base_url);
    if (metask_api_base_url_hint) |notice| if (!interactive_tui) std.debug.print("warning: {s}\n", .{notice});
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
    // A teammate answers to its lead's session and is not told. A note,
    // never a refusal.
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
    const startup_notice: ?[]const u8 = joinNotices(allocator, &.{ preset_notice, skipped_default_notice, protocol_notice, response_format_notice, models_toml_notice, metask_api_base_url_hint, shadowed_local_notice, unchosen_local_notice });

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
        .metask_start_listing = metask_start_listing,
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
        .startup_warned_model = startup_warned_model,
        .metask_custom_base_url = requested_base_url != null,
        .check_retired_stored_global = stored_default_applied and !model_named and !interactive_tui and requested_base_url == null and retired_global_replacement == null and retired_global_unreplaced == null and selectedProfileIsMetask(config),
        .cli_reasoning_effort_explicit = cli_reasoning_effort_explicit,
        .model_named = model_named,
    };
    const interactive = if (interactive_tui) terminal else null;
    if (interactive) |ui| ui.beforeApp(ui.ctx, gpa, allocator, config.state_root, config.no_theme, quiet_stderr);
    const app = app: {
        errdefer if (interactive) |ui| ui.abandon(ui.ctx);
        break :app try app_mod.App.initWithOptions(gpa, init.io, config, api_key, init_options);
    };
    defer app.deinit();
    if (interactive) |ui| ui.afterApp(ui.ctx, gpa, app.stateRoot());
    if (terminal) |ui| @atomicStore(?*const fn () void, &app_mod.interrupt_listener, ui.interrupt, .seq_cst);
    app.installSigintHandler() catch |err| {
        if (interactive) |ui| ui.abandon(ui.ctx);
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
        platform_term.exitProcess(code);
    }

    if (terminal) |ui| {
        if (config.serve_port == null or config.serve_sessions != 0) {
            var buf: [@import("metacodes-internal").core.session_lock.MAX_CONFLICT_BYTES]u8 = undefined;
            if (sessionOpenFailure(app, &buf)) |reason| {
                ui.abandon(ui.ctx);
                if (resumed_display_label) |label| {
                    resumeFailure(app, label, reason);
                } else {
                    sessionFailure(app, "open", reason);
                }
            }
        }
        if (config.serve_port) |port| {
            if (app.sandboxPtr() != null) std.debug.print("{s}\n", .{sandbox_settings.not_used_here});
            platform_term.exitProcess(runService(ui, app, &config, api_key, port, init_options));
        }
    }

    // U8:`--resume-response <json>` → 恢复挂起的 session(read suspend.json→resumeRun),不进 REPL。
    if (config.resume_response) |resp| {
        const code = headless.resumeSuspended(app, gpa, resp, config.json_output) catch |err| blk: {
            std.debug.print("error: headless resume setup failed: {s}\n", .{headlessSetupFailure(err)});
            break :blk 1;
        };
        app.deinit(); // 同上:reap MCP/LSP 子进程(恢复运行已结束,quiescent)
        platform_term.exitProcess(code);
    }

    // Headless 模式：`-p "..."` / stdin pipe → 跑单次 prompt 后退出，不进 REPL。
    if (config.prompt) |p| {
        if (config.resume_session != null or (config.session_id != null and app.hasPersistedTranscript())) {
            _ = app.resumePersistedConversation() catch |err| {
                var buf: [256]u8 = undefined;
                const reason = switch (err) {
                    error.SessionAlreadyOpen => app.describeTranscriptConflict(&buf),
                    error.UnsupportedTranscriptFormat => app.transcript_format_unsupported orelse resumeLoadFailure(err),
                    else => resumeLoadFailure(err),
                };
                if (resumed_display_label) |label| {
                    resumeFailure(app, label, reason);
                } else {
                    sessionFailure(app, "resume", reason);
                }
            };
            if (resumed_display_label) |label| {
                if (session_query.formatResumingNotice(allocator, label)) |notice| {
                    std.debug.print("{s}\n", .{notice});
                } else |_| {
                    std.debug.print("Resuming: {s}\n", .{session_query.untitled_session_label});
                }
            }
        }
        var model_failure: ?api_model_error.Detail = null;
        const code = headless.run(app, gpa, p, config.images, config.json_output, &model_failure) catch |err| blk: {
            std.debug.print("error: headless setup failed: {s}\n", .{headlessSetupFailure(err)});
            break :blk 1;
        };
        if (model_failure) |*failure| printNextStep(app, allocator, failure);
        app.deinit(); // 同上:headless 一样跑 MCP/LSP,同款孤儿病(agent loop 已结束,quiescent)
        platform_term.exitProcess(code);
    }

    const ui = terminal orelse return error.NoPrompt;
    const resumed = if (config.resume_session != null)
        app.resumePersistedConversation() catch |err| {
            ui.abandon(ui.ctx);
            var buf: [@import("metacodes-internal").core.session_lock.MAX_CONFLICT_BYTES]u8 = undefined;
            const reason = switch (err) {
                error.SessionAlreadyOpen => app.describeTranscriptConflict(&buf),
                error.UnsupportedTranscriptFormat => app.transcript_format_unsupported orelse resumeLoadFailure(err),
                else => resumeLoadFailure(err),
            };
            if (resumed_display_label) |label| {
                resumeFailure(app, label, reason);
            } else {
                sessionFailure(app, "resume", reason);
            }
        }
    else
        null;
    try ui.interact(ui.ctx, app.terminalSession(), gpa, resumed);
}

fn sessionOpenFailure(app: *const app_mod.App, buf: []u8) ?[]const u8 {
    if (app.transcript_conflict != null) return app.describeTranscriptConflict(buf);
    if (app.transcript_format_unsupported) |msg| return msg;
    if (app.transcript_meta_error) |err| return resumeLoadFailure(err);
    return null;
}

fn sessionFailure(app: *app_mod.App, operation: []const u8, reason: []const u8) noreturn {
    std.debug.print("error: cannot {s} session {s}: {s}\n", .{ operation, app.session_id.asSlice(), reason });
    app.deinit();
    platform_term.exitProcess(1);
}

pub fn formatResumeFailure(allocator: std.mem.Allocator, display_label: []const u8, reason: []const u8) error{OutOfMemory}![]u8 {
    const clean = try session_query.sanitizeTerminalDisplay(allocator, display_label);
    defer allocator.free(clean);
    const shown = session_query.displayLabelOrUntitled(clean);
    return std.fmt.allocPrint(allocator, "error: cannot resume session '{s}': {s}", .{ shown, reason });
}

fn resumeFailure(app: *app_mod.App, display_label: []const u8, reason: []const u8) noreturn {
    if (formatResumeFailure(app.allocator, display_label, reason)) |line| {
        defer app.allocator.free(line);
        std.debug.print("{s}\n", .{line});
    } else |_| {
        std.debug.print("error: cannot resume session: {s}\n", .{reason});
    }
    app.deinit();
    platform_term.exitProcess(1);
}

fn resumeLoadFailure(err: anyerror) []const u8 {
    if (err == error.WithdrawnDocumentBlock) return "this session contains a PDF document block from the withdrawn " ++
        "first-class document input; it cannot be resumed faithfully by this build";
    if (err == error.SessionAlreadyOpen) return "session is already open in another process; close that process and retry";
    if (err == error.MigrationLockBusy) return session_migrate.moving_elsewhere;
    if (err == error.HandoffInProgress) return "session is being handed over to another application; try again in a moment";
    if (err == error.UnsupportedTranscriptFormat) return "saved session uses a newer format version than this build supports; upgrade before continuing";
    if (err == error.MetaTooLarge) return "saved session meta.json exceeds the 1 MiB safety limit and cannot be opened for writing";
    if (err == error.InvalidMeta) return "saved session meta.json is invalid or corrupted and cannot be opened for writing";
    if (err == error.AccessDenied) return "permission denied while opening the saved session";
    if (err == error.NoSpace) return "not enough disk space; free some space and try again";
    if (err == error.NoParentDir) return "the session directory does not exist";
    return @errorName(err);
}

fn headlessSetupFailure(err: anyerror) []const u8 {
    if (err == error.NoSpace) return "not enough disk space; free some space and try again";
    if (err == error.NoParentDir) return "the session directory does not exist";
    return @errorName(err);
}

fn runService(ui: launch.Frontend.Terminal, app: *app_mod.App, config: *const types.Config, api_key: []const u8, port: u16, init_options: app_mod.App.InitOptions) u8 {
    const log = @import("metacodes-base").util.log;
    var version_buffer: [version_info.MAX_VERSION_LEN]u8 = undefined;
    const version = version_info.fullVersion(&version_buffer, VERSION, version_info.BuildInfo.fromOptions(build_options));
    const surface = web_surface.fromConfig(config, port, version);
    if (config.serve_port != null and (config.serve_sessions != null or config.uds_path != null)) {
        const initial = config.serve_sessions orelse 1;
        const pool = app_mod.SessionFactory.takePool(std.heap.c_allocator, .{
            .config = config.*,
            .api_key = api_key,
            .metask_custom_base_url = init_options.metask_custom_base_url,
            .check_retired_stored_global = init_options.check_retired_stored_global,
            .cli_reasoning_effort_explicit = init_options.cli_reasoning_effort_explicit,
            .model_named = init_options.model_named,
        }, app, initial > 0) catch |err| {
            log.err("daemon", "serve-multi failed: {s}", .{@errorName(err)});
            return 1;
        };
        return ui.host(.{ .multi = .{
            .pool = pool,
            .initial = initial,
            .max_sessions = web_surface.sessionCap(config.*),
            .uds_path = config.uds_path,
        } }, surface) catch |err| {
            log.err("daemon", "serve-multi failed: {s}", .{@errorName(err)});
            return 1;
        };
    }

    defer app.deinit();
    return ui.host(.{ .daemon = app.sessionHost() }, surface) catch |err| {
        log.err("daemon", "serve failed: {s}", .{@errorName(err)});
        return 1;
    };
}

pub const teamwork_mcp_host: ?teamwork_command.McpHost = .{ .serveFn = serveTeamworkMcp };

fn serveTeamworkMcp(gpa: std.mem.Allocator, run: *@import("metacodes-internal").teamwork.runtime.Run) !void {
    var server = teamwork_mcp_server.Server.init(gpa, run);
    try server.serve();
}

pub const parseArgsForTest = arguments.parseArgsForTest;
const argsIter = launch.argsIter;

pub const routing = @import("routing.zig");
pub const MetaskSearch = routing.MetaskSearch;
pub const MetaskList = routing.MetaskList;
const MetaskSessionError = routing.MetaskSessionError;
pub fn lookUpStoredDefault(allocator: std.mem.Allocator, config: types.Config, metask: ?MetaskSearch) ?routing.StoredLookup {
    return routing.lookUpStoredDefault(allocator, config, metask, invokedCommand);
}
pub const keptMetaskList = routing.keptMetaskList;
fn prepareLogout(arena: std.mem.Allocator, io: std.Io, state_dir: []const u8, provider: []const u8) ?[]const u8 {
    if (!std.ascii.eqlIgnoreCase(provider, "metask")) return null;
    return routing.metaskGatewayDefault(arena, io, state_dir);
}

fn finishMetaskLogout(arena: std.mem.Allocator, state_dir: []const u8, gateway_default: ?[]const u8, default_cleared: bool) provider_keys.MetaskLogout {
    const variable = "METASK_API_KEY";
    var result: provider_keys.MetaskLogout = .{
        .default_cleared = default_cleared or (if (gateway_default) |pin| routing.forgetStoredDefault(arena, state_dir, pin) else false),
        .shell_key = routing.nonEmptyEnv(variable) != null,
    };
    var local = configuration.localVariable(arena, state_dir, variable) orelse return result;
    defer local.deinit();
    if (local.get(variable) != null) result.local_key_path = arena.dupe(u8, local.path) catch null;
    return result;
}

const UnavailablePreset = routing.UnavailablePreset;
const unavailableDefaultAlert = routing.unavailableDefaultAlert;
const unavailablePresetAlert = routing.unavailablePresetAlert;
const renewal_failed_alert = routing.renewal_failed_alert;
pub fn applyStoredDefault(config: *types.Config, allocator: std.mem.Allocator, metask: ?MetaskSearch) bool {
    return routing.applyStoredDefault(config, allocator, metask, invokedCommand);
}
fn metaskKeySource(oauth_first: bool, local_key: bool, login: startup_view.Login) ?startup_view.MetaskKey {
    if (platform_paths.envIsPresent(auth.RUNTIME_API_KEY_FD_ENV)) return .descriptor;
    if (login.unreadable) return .unreadable;
    if (oauth_first and login.browser) return .browser;
    if (login.shell_key) return .shell;
    if (local_key) return .local;
    if (login.stored_key) return .stored;
    if (login.browser) return .browser;
    return null;
}

fn loginConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, state_dir: []const u8) !provider_keys.LoginConfig {
    const Config = struct {
        arena: std.mem.Allocator,
        state_dir: []const u8,
        local: state_env_mod.Loaded,

        fn preview(ctx: *anyopaque, login: startup_view.Login) !startup_view.Preview {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return loginPreview(self.arena, self.state_dir, &self.local, login);
        }

        fn close(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.local.deinit();
        }
    };
    const config = try arena.create(Config);
    config.* = .{ .arena = arena, .state_dir = state_dir, .local = loadLocalConfig(gpa, arena, state_dir) };
    return .{ .ctx = config, .overrides = configuration.localOverrides(&config.local), .preview = Config.preview, .close = Config.close };
}

fn loginPreview(arena: std.mem.Allocator, state_dir: []const u8, local: *const state_env_mod.Loaded, login: startup_view.Login) !startup_view.Preview {
    var config: types.Config = .{ .state_root = state_dir };
    applyAuthPrecedenceEnv(&config);
    const inputs = routing.prepareStartup(arena, &config, local, .status);
    const presets = &inputs.presets;
    const oauth_first = config.auth_precedence == .oauth_first;
    const key = metaskKeySource(oauth_first, inputs.local_metask_key != null, login);
    var facts = routing.startupFactsWithSignIn(arena, config, local, inputs.local_metask_key, presets, invokedCommand, .{
        .key = key != null,
        .session = login.session,
    });
    var outlook: ?startup_view.PinOutlook = null;
    if (facts.stored_default == .unresolved) {
        const pin = facts.stored_default.unresolved;
        const result = routing.storedPinOutlook(arena, config, facts.metask_session and !facts.metask_key_requested, invokedCommand);
        outlook = result;
        if (result == .unavailable) facts.stored_default = .{ .unavailable = .{ .pin = pin, .why = "no model list on this machine has it" } };
    }
    const decision = startup_order.decide(facts);
    const preset = presets.decided(decision);
    const accepted = try arena.alloc([]const u8, local.accepted.len);
    for (local.accepted, accepted) |entry, *name| name.* = entry.name;
    const ignored = try arena.alloc([]const u8, local.ignored.len);
    for (local.ignored, ignored) |entry, *name| name.* = entry.name;

    return .{
        .facts = facts,
        .decision = decision,
        .pin_outlook = outlook,
        .preset = preset,
        .directory = presets.directory,
        .config_path = presets.config_path,
        .unreadable = presets.unreadable,
        .defined = presets.defined,
        .provider_profile = config.provider_profile,
        .chosen_provider = switch (decision) {
            .named => config.provider_profile,
            .preset, .directory_preset, .local_preset => if (preset) |found| found.provider else null,
            .stored_default => if (facts.stored_default == .usable) facts.stored_default.usable.provider else null,
            .local_provider => facts.local.provider.name,
            else => null,
        },
        .model = if (config.model_explicit) config.model else if (decision == .local_provider) local.get(state_env_mod.model_variable) else null,
        .oauth_first = oauth_first,
        .metask_key = key,
        .local_metask_key = inputs.local_metask_key != null,
        .file_has_metask_key = local.get("METASK_API_KEY") != null,
        .file_names_provider = local.get(state_env_mod.provider_variable) != null,
        .env_path = if (local.path.len > 0) local.path else ".env",
        .env_state = local.status,
        .accepted = accepted,
        .ignored = ignored,
    };
}

fn failUnavailableDefault(allocator: std.mem.Allocator, unavailable: StoredDefault.Unavailable, config_path: []const u8, metask_session: bool, env_model: ?[]const u8) noreturn {
    routing.failUnavailableDefault(allocator, unavailable, config_path, metask_session, env_model, invokedCommand);
}
fn failUnavailablePreset(allocator: std.mem.Allocator, unavailable: UnavailablePreset) noreturn {
    routing.failUnavailablePreset(allocator, unavailable, invokedCommand);
}
pub const MissingListing = routing.MissingListing;
pub const MISSING_LISTING_WAIT_MS = routing.MISSING_LISTING_WAIT_MS;
const presetFactsOutOfMemory = routing.presetFactsOutOfMemory;
const applyProviderRoute = routing.applyProviderRoute;
pub const applyStoredSelection = routing.applyStoredSelection;
pub fn fetchMissingOpenRouterListing(allocator: std.mem.Allocator, config: types.Config) MissingListing {
    return routing.fetchMissingOpenRouterListing(allocator, config, invokedCommand);
}
pub fn storedDefaultOn(
    arena: std.mem.Allocator,
    config: types.Config,
    metask_key_present: bool,
    registry: *const provider_registry.ProviderRegistry,
    selection: provider_selection.RuntimeSelection,
) StoredDefault {
    return routing.storedDefaultOn(arena, config, metask_key_present, registry, selection, invokedCommand);
}
pub const baseUrlFollowsFlag = routing.baseUrlFollowsFlag;
pub const applyAuthPrecedenceEnv = routing.applyAuthPrecedenceEnv;
const MigrationProgress = struct {
    started_ms: i64,
    tty: bool,
    last_print_ms: i64 = 0,
    printed: bool = false,

    const delay_ms: i64 = 1000;

    fn handle(self: *MigrationProgress) session_migrate.Progress {
        return .{ .context = self, .report = report };
    }

    fn report(context: *anyopaque, update: session_migrate.ProgressUpdate) void {
        const self: *MigrationProgress = @ptrCast(@alignCast(context));
        const now = @import("metacodes-base").util.time.nowMs();
        if (update.total == 0 or now - self.started_ms < delay_ms) return;
        const interval: i64 = if (self.tty) 100 else 2000;
        if (self.printed and update.done != update.total and now - self.last_print_ms < interval) return;
        const mib = update.bytes / (1024 * 1024);
        if (self.tty) {
            std.debug.print("\r" ++ session_migrate.PROGRESS_LABEL ++ " {d}/{d} ({d} MiB)", .{ update.done, update.total, mib });
        } else {
            std.debug.print(session_migrate.PROGRESS_LABEL ++ " {d}/{d} ({d} MiB)\n", .{ update.done, update.total, mib });
        }
        self.printed = true;
        self.last_print_ms = now;
    }

    fn finish(self: *MigrationProgress) void {
        if (self.printed and self.tty) std.debug.print("\n", .{});
    }
};

fn joinStartupNotices(arena: std.mem.Allocator, recovered: ?[:0]const u8, migration_notice: ?[]const u8) ?[:0]const u8 {
    const notice = migration_notice orelse return recovered;
    const head = recovered orelse return arena.dupeZ(u8, notice) catch recovered;
    return std.fmt.allocPrintSentinel(arena, "{s}\n{s}", .{ head, notice }, 0) catch recovered;
}

fn recoverOrphanedState(arena: std.mem.Allocator, io: std.Io, state_root: []const u8) ?[:0]const u8 {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const report = state_recovery.atStartup(arena, io, .{
        .exe_path = platform_paths.selfExeRealPath(&exe_buf),
        .home = platform_paths.homeDir(),
        .state_root = state_root,
        .bundled_models = state_env_mod.bundled_models_toml,
        .known_bundled_models = state_env_mod.known_bundled_models_toml,
    }) orelse return null;
    if (!report.worthSaying()) return null;
    const text = report.line(arena) catch return null;
    return arena.dupeZ(u8, text) catch null;
}

pub fn startupFacts(allocator: std.mem.Allocator, config: types.Config, local: *const state_env_mod.Loaded, local_metask_key: ?[]const u8, presets: *const presets_mod.Facts) startup_view.Facts {
    return routing.startupFacts(allocator, config, local, local_metask_key, presets, invokedCommand);
}
pub const presetFacts = routing.presetFacts;
const unchosenDirectoryError = routing.unchosenDirectoryError;
fn applyDecidedPreset(config: *types.Config, allocator: std.mem.Allocator, local: *const state_env_mod.Loaded, facts: *const presets_mod.Facts, decision: startup_view.Decision, metask: ?MetaskSearch) routing.PresetOutcome {
    return routing.applyDecidedPreset(config, allocator, local, facts, decision, metask, invokedCommand);
}
const browserSignInKey = routing.browserSignInKey;
const skippedDefaultNotice = routing.skippedDefaultNotice;
const loadStartupMetask = routing.loadStartupMetask;
fn applyMetaskWire(config: *types.Config, allocator: std.mem.Allocator) !void {
    return routing.applyMetaskWire(config, allocator, invokedCommand);
}
fn startupMetaskGateway(allocator: std.mem.Allocator, session: *const provider_oauth_mod.Session) !?[]const u8 {
    return routing.startupMetaskGateway(allocator, session, invokedCommand);
}
const providerKnown = routing.providerKnown;
pub const providerDisplayName = routing.providerDisplayName;
const subscriptionPlanName = routing.subscriptionPlanName;
pub const providerIsMetask = routing.providerIsMetask;
const shadowedLocalNotice = routing.shadowedLocalNotice;
pub const localSignInKey = routing.localSignInKey;
pub const nonEmptyEnv = routing.nonEmptyEnv;
pub const applyStartupOutcome = routing.applyStartupOutcome;
pub const inferProviderKind = routing.inferProviderKind;
const resolveMetaskBearer = routing.resolveMetaskBearer;
pub const checkProviders = routing.checkProviders;

/// `<state root>/.env` (#486), read once at startup. The provider runtime
/// that decides which names it may set is built only when there is a file
/// to judge, so a start without one does no extra work. `gpa` owns the
/// result (the read buffer goes back at once); `arena` the allowlist.
pub const loadLocalConfig = configuration.loadLocalConfig;
pub const localConfigAllowlist = configuration.localConfigAllowlist;
const warnLocalConfig = configuration.warnLocalConfig;
const warnIgnoredConfig = configuration.warnIgnoredConfig;
const printLocalConfigHint = configuration.printLocalConfigHint;
const joinNotices = configuration.joinNotices;

fn responseFormatNotice(allocator: std.mem.Allocator, config: types.Config) !?[]const u8 {
    const wire: []const u8 = switch (config.provider_kind) {
        .anthropic => "Anthropic Messages",
        .bedrock => "Bedrock Converse",
        .openai, .gemini => return null,
    };
    const format = config.response_format orelse return null;
    return try std.fmt.allocPrint(allocator, "--response-format {s} is not sent: {s} has no response_format field. Ask for JSON in the prompt, or use an OpenAI route (--openai-protocol).", .{ format, wire });
}
const unchosenLocalNotice = configuration.unchosenLocalNotice;

/// A preset this start was asked for that config.json does not define
/// (#489): `-p`, `serve` and the rest stop, listing the presets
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
        platform_term.exitProcess(2);
    }
    return std.fmt.allocPrint(allocator, "{s}\nStarted without it.", .{report}) catch report;
}

fn keepRuntimeKeyFdFromChildren() void {
    var fd_buf: [64]u8 = undefined;
    const raw = switch (platform_paths.envRaw(auth.RUNTIME_API_KEY_FD_ENV, &fd_buf)) {
        .value => |v| v,
        else => return,
    };
    const fd = std.fmt.parseInt(pfs.Fd, raw, 10) catch return;
    if (fd < 3) return;
    pfs.makeCloseOnExec(fd) catch {};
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

    fn enterWorktree(ctx: *anyopaque, cwd_abs: ?[]u8, project_dir: ?[]u8) anyerror!void {
        return of(ctx).app.enterTeammateWorktree(cwd_abs, project_dir);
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
        if (!app.toolSurfaceReady() and app.mcpStartupSettled()) try app.publishMcpServers();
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
            .mcp_sessions = &app.mcp_sessions.items,
            .mcp_unavailable = app.mcp_unavailable,
            .mcp_late = app.mcpLateProbe(),
            .tool_changes = app.toolChangesHook(),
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
    const advice = next_step.Advice.fromFailure(failure.view()) orelse return;
    const line = (app.nextStepFor(allocator, advice, .{ .print = invokedCommand(allocator) }) catch return) orelse return;
    std.debug.print("{s}\n", .{line});
}

fn sessionMode(config: types.Config) ?launch.SessionMode {
    if (config.serve_port != null) return .serve;
    if (config.resume_response != null or config.prompt != null or
        config.teammate_name.len > 0 or config.dump_prompt or config.dump_plugins) return null;
    return .interactive;
}

/// Whether this run ends in the interactive REPL (`repl.run`): no daemon,
/// web, headless, resumed-suspension, teammate or dump frontend was asked
/// for. Only that frontend shows a prompt before its MCP servers connect.
pub fn interactiveRepl(config: types.Config) bool {
    return sessionMode(config) == .interactive;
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
    platform_term.exitProcess(0);
}

/// `--dump-prompt --sections` (#184): the named sections the system prompt joins,
/// in render order, each with its id, order, class, origin, size and digest,
/// then the prompt digest checked against the prompt App actually built.
fn dumpPromptSectionsAndExit(app: *app_mod.App) noreturn {
    const cwd = @import("metacodes-internal").util.fs.getCwd(app.allocator) catch "";
    const listing = app.cliPromptInput(cwd).list(app.allocator) catch |err| {
        var buf: [96]u8 = undefined;
        dumpWrite(std.fmt.bufPrint(&buf, "prompt sections unavailable: {s}\n", .{@errorName(err)}) catch "prompt sections unavailable\n");
        platform_term.exitProcess(1);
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
    platform_term.exitProcess(if (matches) 0 else 1);
}

fn dumpPluginsAndExit(app: *app_mod.App) noreturn {
    const inventory = app.describePlugins(app.allocator) catch {
        dumpWrite("{\"error\":\"plugin inventory unavailable\"}\n");
        platform_term.exitProcess(1);
    };
    dumpWrite(inventory);
    dumpWrite("\n");
    platform_term.exitProcess(0);
}

const ResolvedResume = struct {
    session_id: []const u8,
    display_label: []const u8,
};

const pick_in_a_terminal = " Run --resume in a terminal to pick one.";

fn trimPickHint(formatted: []const u8, can_fullscreen: bool) []const u8 {
    if (can_fullscreen) return formatted;
    if (std.mem.endsWith(u8, formatted, pick_in_a_terminal)) {
        return formatted[0 .. formatted.len - pick_in_a_terminal.len];
    }
    return formatted;
}

fn resolveResumeSession(
    allocator: std.mem.Allocator,
    sessions_root_path: []const u8,
    resume_arg: types.ResumeArg,
    can_fullscreen: bool,
) error{ResumeTargetNotFound}!ResolvedResume {
    if (sessions_root_path.len == 0) {
        std.debug.print("error: --resume: there is no state root, so no stored sessions (set METASK_HOME, --sessions-dir, HOME, or --state-dir)\n", .{});
        return error.ResumeTargetNotFound;
    }
    const cwd = fs_util.getCwd(allocator) catch {
        std.debug.print("error: --resume: cannot read the current directory\n", .{});
        return error.ResumeTargetNotFound;
    };
    defer allocator.free(cwd);
    const legacy_root: ?transcript.StateRoot = if (state_root_mod.legacySessionsRoot()) |p| .{ .path = p } else null;
    const list = transcript.listSessionsMerged(cwd, .{ .path = sessions_root_path }, legacy_root, allocator) catch |err| {
        std.debug.print("error: --resume: cannot list the sessions of {s} ({s})\n", .{ cwd, @errorName(err) });
        return error.ResumeTargetNotFound;
    };
    defer transcript.freeSessionList(list, allocator);
    const query_text: []const u8 = switch (resume_arg) {
        .latest => "",
        .query => |q| q,
    };
    var resolved = session_query.resolve(allocator, list, .{
        .query = query_text,
        .latest = resume_arg == .latest,
    }) catch {
        std.debug.print("error: --resume: out of memory\n", .{});
        return error.ResumeTargetNotFound;
    };
    defer resolved.deinit(allocator);
    const matched = switch (resolved) {
        .one => |cand| cand,
        else => {
            const formatted = (session_query.formatResolveError(allocator, query_text, resolved) catch null) orelse "error: --resume: session resolution failed";
            std.debug.print("{s}\n", .{trimPickHint(formatted, can_fullscreen)});
            return error.ResumeTargetNotFound;
        },
    };
    const owned_id = allocator.dupe(u8, matched.entry.id) catch {
        std.debug.print("error: --resume: out of memory\n", .{});
        return error.ResumeTargetNotFound;
    };
    const clean_label = session_query.sanitizeTerminalDisplay(allocator, matched.display_label) catch {
        std.debug.print("error: --resume: out of memory\n", .{});
        return error.ResumeTargetNotFound;
    };
    const owned_label = if (clean_label.len > 0) clean_label else blk: {
        allocator.free(clean_label);
        break :blk allocator.dupe(u8, session_query.untitled_session_label) catch {
            std.debug.print("error: --resume: out of memory\n", .{});
            return error.ResumeTargetNotFound;
        };
    };
    return .{
        .session_id = owned_id,
        .display_label = owned_label,
    };
}

/// The state root this host resolved at startup ("" when there is none).
/// Host-only: apps/cli/src/main.zig hands it down; library code never reads it.
pub const hostRoot = configuration.hostRoot;

fn maybePrepareTeamwork(init: std.process.Init, arena: std.mem.Allocator, leading: usize, host_config: *types.Config) !?teamwork_command.Prepared {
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
        platform_term.exitProcess(2);
    };
    if (options.action == .help) {
        dumpWrite(teamwork_command.help);
        platform_term.exitProcess(0);
    }
    const state_root = hostStateRoot() catch platform_term.exitProcess(2);
    if (options.action == .status) {
        teamwork_command.status(arena, state_root, options.id.?) catch |err| {
            std.debug.print("error: teamwork status: {s}\n", .{@errorName(err)});
            platform_term.exitProcess(1);
        };
        platform_term.exitProcess(0);
    }
    const cwd = try @import("metacodes-internal").util.fs.getCwd(arena);
    refuseTeamworkUnderProjectRules(arena, state_root, cwd);
    options.host_config.preview = leading_preview.overlay(options.host_config.preview);
    if (options.approve) options.host_config.preview = try @import("metacodes-internal").core.file_config.resolvePreview(arena, state_root, options.host_config.preview);
    const prepared = teamwork_command.prepare(arena, options, state_root, cwd) catch |err| {
        std.debug.print("error: teamwork: {s}\n", .{@errorName(err)});
        platform_term.exitProcess(2);
    };
    refuseTeamworkUnderProjectRules(arena, state_root, prepared.workspace);
    if (options.action == .mcp and teamwork_mcp_host == null) {
        std.debug.print("error: teamwork: McpHostUnavailable\n", .{});
        platform_term.exitProcess(2);
    }
    const workspace_z = try arena.dupeZ(u8, prepared.workspace);
    if (@import("metacodes-internal").platform.fs.chdir(workspace_z) != 0) return error.WorkingDirectoryUnavailable;
    host_config.* = options.host_config;
    return prepared;
}

fn refuseTeamworkUnderProjectRules(arena: std.mem.Allocator, state_root: []const u8, dir: []const u8) void {
    const rules = @import("metacodes-internal").core.project_rule_activation;
    var found = rules.lookupActiveRules(arena, .{
        .session_dir = "",
        .state_root = if (state_root.len > 0) state_root else null,
        .project_root = dir,
        .cwd = dir,
        .legacy_root = @import("metacodes-internal").util.state_root.legacySessionsRoot(),
        .sessions_root = if (@import("metacodes-internal").util.state_root.resolveSessionsRoot()) |resolved| resolved.path else |_| null,
    }) catch |err| {
        std.debug.print("error: teamwork: cannot check the project rules: {s}\n", .{@errorName(err)});
        platform_term.exitProcess(1);
    };
    defer found.deinit(arena);
    switch (found) {
        .none => return,
        .found => |active| std.debug.print(rules.teamwork_refused_format ++ "\n", .{active.directory}),
        .unavailable => |path| std.debug.print(rules.lookup_unavailable_format ++ "\n", .{path}),
    }
    platform_term.exitProcess(1);
}

pub const selectedProfileIsMetask = configuration.selectedProfileIsMetask;

pub const buildProviderHost = configuration.buildProviderHost;

pub const ScopedCredential = configuration.ScopedCredential;
const CredentialReport = configuration.CredentialReport;

pub fn resolveProviderScopedCredential(
    allocator: std.mem.Allocator,
    config: types.Config,
    profile_name: []const u8,
) !ScopedCredential {
    return configuration.resolveProviderScopedCredential(allocator, config, profile_name, invokedCommand);
}

pub const providerSignInToken = configuration.providerSignInToken;
const providerSignInStored = configuration.providerSignInStored;

pub fn metaskFailedListLogMessage(require_listed_model: bool) []const u8 {
    return if (require_listed_model)
        "Metask's model list is not available; checking the requested model against the built-in catalog"
    else
        "Metask's model list is not available; the chosen model takes the compiled route";
}

fn bindPendingModel(config: *types.Config, allocator: std.mem.Allocator, start_key: routing.StartKey, listing: ?routing.StartListing) void {
    bindPendingModelMode(config, allocator, start_key, listing, false, false);
}

fn bindPendingModelMode(config: *types.Config, allocator: std.mem.Allocator, start_key: routing.StartKey, listing: ?routing.StartListing, strict: bool, model_from_env: bool) void {
    const result = if (strict)
        routing.applyListedStartRouteStrict(config, allocator, config.provider_profile, start_key, listing, model_from_env)
    else
        routing.applyListedStartRoute(config, allocator, config.provider_profile, start_key, listing);
    switch (result) {
        .bound => {},
        .model_unchosen => |provider| routing.failStartupRoute(allocator, .{ .model_unchosen = provider }),
    }
}

fn chooseListedDefault(config: *types.Config, allocator: std.mem.Allocator, listed: ListedAtStart) void {
    const body = switch (listed.handed) {
        .live => |live| live.body,
        .kept => |body| body,
        .failed, .not_needed => routing.failNoModelChosen(),
    };
    const probe = provider_host.Host.create(allocator) catch routing.failNoModelChosen();
    defer probe.destroy();
    probe.ingestMetask(listed.gateway, body, listed.wires) catch routing.failNoModelChosen();
    const profile = probe.metaskProfile() orelse routing.failNoModelChosen();
    const chosen = metaskDefaultModel(profile.channels) orelse routing.failNoModelChosen();
    config.model = allocator.dupe(u8, chosen) catch routing.failNoModelChosen();
    config.model_explicit = true;
    @import("metacodes-internal").util.log.info("catalog", "no model is chosen for the Metask sign-in: the start takes {s} from its list", .{config.model});
    std.debug.print("{s}", .{listedDefaultNotice(allocator, config.model) catch return});
}

fn listedDefaultNotice(allocator: std.mem.Allocator, model: []const u8) ![]const u8 {
    var shown: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < model.len) : (index += 1) {
        const byte = model[index];
        if (byte < 0x20 or byte == 0x7f) {
            try shown.appendSlice(allocator, "\u{FFFD}");
        } else if (byte == 0xc2 and index + 1 < model.len and model[index + 1] >= 0x80 and model[index + 1] < 0xa0) {
            try shown.appendSlice(allocator, "\u{FFFD}");
            index += 1;
        } else {
            try shown.append(allocator, byte);
        }
    }
    return std.fmt.allocPrint(allocator, "No model was chosen; started on {s}. /model chooses another.\n", .{shown.items});
}

const metask_default_model = "deepseek-v4-pro";
const metask_default_family = "deepseek";

fn metaskDefaultModel(channels: []const provider_profile.ChannelDescriptor) ?[]const u8 {
    var family: ?[]const u8 = null;
    for (channels) |channel| for (channel.models) |model| {
        const id = model.request_model_id;
        if (std.mem.eql(u8, id, metask_default_model)) return id;
        if (family == null and std.ascii.startsWithIgnoreCase(id, metask_default_family)) family = id;
    };
    return family;
}

const ListedAtStart = struct {
    handed: app_mod.App.MetaskStartListing,
    gateway: []const u8 = "",
    wires: provider_host.Host.MetaskWires = .messages_and_chat,
};

const listing_not_kept = "METACODES_NO_PROBE is set and no copy is kept on this machine";

fn listMetaskAtStart(
    allocator: std.mem.Allocator,
    io: std.Io,
    config: *const types.Config,
    session: ?*const provider_oauth_mod.Session,
    secret: []const u8,
    honors_no_probe: bool,
    deadline_ms: u32,
) ListedAtStart {
    var messages_buffer: [1024]u8 = undefined;
    const route: metask_listing.Route, const gateway: []const u8, const wires: provider_host.Host.MetaskWires = if (config.metask_oauth_selected) session_route: {
        const tokens = (session orelse return .{ .handed = .{ .failed = "the Metask session holds no token" } }).tokens orelse
            return .{ .handed = .{ .failed = "the Metask session holds no token" } };
        const requested = if (config.base_url) |base_url|
            metask_listing.requestGateway(&messages_buffer, base_url) orelse return .{ .handed = .{ .failed = "the Metask address is not valid" } }
        else
            (metask_oauth.modelGateway(tokens.gateway_url) catch null) orelse return .{ .handed = .{ .failed = "the Metask session names no model gateway" } };
        const gateway = allocator.dupe(u8, requested) catch return .{ .handed = .{ .failed = "out of memory" } };
        break :session_route .{ .{ .session = .{ .gateway = gateway, .bearer = secret } }, gateway, .messages_and_chat };
    } else key_route: {
        const messages_url = metask_listing.keyMessagesUrl(&messages_buffer, config.base_url) catch
            return .{ .handed = .{ .failed = "the Metask address is not valid" } };
        const origin = metask_listing.gatewayOrigin(messages_url) orelse
            return .{ .handed = .{ .failed = "the Metask address is not a Messages endpoint" } };
        const gateway = allocator.dupe(u8, origin) catch return .{ .handed = .{ .failed = "out of memory" } };
        break :key_route .{ .{ .key = .{ .messages_url = messages_url, .api_key = secret } }, gateway, .messages_and_chat };
    };
    var why: []const u8 = listing_not_kept;
    if (!honors_no_probe or !platform_paths.envIsPresent("METACODES_NO_PROBE")) switch (metask_listing.fetch(allocator, io, route, deadline_ms)) {
        .body => |body| if (listingIngests(allocator, gateway, body, wires)) {
            const previous_kept = metask_listing.kept(allocator, config.state_root, route);
            metask_listing.keep(allocator, config.state_root, route, body);
            return .{ .handed = .{ .live = .{ .body = body, .at_ms = @import("metacodes-internal").util.time.nowMs(), .complete = true, .previous_kept = previous_kept } }, .gateway = gateway, .wires = wires };
        } else {
            why = "its answer was not a model list";
        },
        .truncated => |body| if (listingIngests(allocator, gateway, body, wires)) {
            return .{ .handed = .{ .live = .{ .body = body, .at_ms = @import("metacodes-internal").util.time.nowMs(), .complete = false, .previous_kept = null } }, .gateway = gateway, .wires = wires };
        } else {
            why = "its answer was not a model list";
        },
        .refused => why = switch (route) {
            .session => "the Metask sign-in was refused",
            .key => "the Metask key was refused",
        },
        .failed => |reason| why = reason,
    };
    if (metask_listing.kept(allocator, config.state_root, route)) |body| if (listingIngests(allocator, gateway, body, wires)) {
        @import("metacodes-internal").util.log.warn("catalog", "Metask's model list is the one kept from an earlier answer ({s})", .{why});
        return .{ .handed = .{ .kept = body }, .gateway = gateway, .wires = wires };
    };
    return .{ .handed = .{ .failed = why } };
}

fn listingIngests(allocator: std.mem.Allocator, gateway: []const u8, body: []const u8, wires: provider_host.Host.MetaskWires) bool {
    const probe = provider_host.Host.create(allocator) catch return false;
    defer probe.destroy();
    probe.ingestMetask(gateway, body, wires) catch return false;
    return true;
}

fn isUsableConfiguredSession(config: types.Config, source: auth.CredentialSource) bool {
    return switch (source) {
        .cli_api_key, .fd_api_key, .env_api_key => true,
        .stored_api_key => config.model_explicit,
        .stored_oauth => false,
    };
}

const parseArgs = arguments.parseArgs;
pub const multiSessionCap = arguments.multiSessionCap;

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
pub const WebEnv = web_surface.Env;

/// #252/#253, after argument parsing and before anything starts: fill
/// `web_bind`/`web_token` from the environment where no flag set them (a flag
/// wins), validate them, and refuse a non-loopback bind without
/// authentication. Returns the message main prints before exiting 2 (owned by
/// `allocator`), or null to go on. Does nothing without serve: the
/// variables configure only that surface. No message quotes the token.
pub const resolveWebSurface = web_surface.resolve;

/// The HTTP surface `serve` starts with: the resolved bind address on
/// `port`, the token, the operator's `--web-allow-unauth`, and the text
/// `--version` prints for `GET /health`.
pub const webSurface = web_surface.fromConfig;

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

test "a Metask sign-in with no chosen model takes deepseek-v4-pro, else the first listed deepseek model in any case, else none" {
    const Case = struct { ids: []const []const u8, want: ?[]const u8 };
    const cases = [_]Case{
        .{ .ids = &.{ "glm-5", "deepseek-v3.2", "deepseek-v4-pro" }, .want = "deepseek-v4-pro" },
        .{ .ids = &.{ "glm-5", "deepseek-v3.2", "deepseek-r2" }, .want = "deepseek-v3.2" },
        .{ .ids = &.{ "glm-5", "DeepSeek-V3", "deepseek-r2" }, .want = "DeepSeek-V3" },
        .{ .ids = &.{ "DeepSeek-V4-Pro", "deepseek-v4-pro" }, .want = "deepseek-v4-pro" },
        .{ .ids = &.{ "glm-5", "glm-5-air", "seek-deep" }, .want = null },
        .{ .ids = &.{}, .want = null },
    };
    for (cases) |case| {
        var models: [3]provider_profile.ModelEntry = undefined;
        for (case.ids, 0..) |id, index| models[index] = .{ .request_model_id = id, .display_name = id };
        var channel: provider_profile.ChannelDescriptor = undefined;
        channel.models = models[0..case.ids.len];
        const chosen = metaskDefaultModel(&.{channel});
        if (case.want) |want| try std.testing.expectEqualStrings(want, chosen orelse "") else try std.testing.expect(chosen == null);
    }
}

test "isUsableConfiguredSession accepts stored_api_key with explicit model and null reasoning_effort" {
    const with_model = types.Config{ .model_explicit = true, .reasoning_effort = null };
    try std.testing.expect(isUsableConfiguredSession(with_model, .stored_api_key));
    const without_model = types.Config{ .model_explicit = false, .reasoning_effort = null };
    try std.testing.expect(!isUsableConfiguredSession(without_model, .stored_api_key));
}

test "the line a start on a listed DeepSeek model prints names the model with its control bytes replaced" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("No model was chosen; started on DeepSeek-V3. /model chooses another.\n", try listedDefaultNotice(arena, "DeepSeek-V3"));
    try std.testing.expectEqualStrings("No model was chosen; started on deepseek-\u{FFFD}[2J\u{FFFD}x. /model chooses another.\n", try listedDefaultNotice(arena, "deepseek-\x1b[2J\xc2\x9bx"));
}

test "formatResumeFailure strips terminal escape sequences and control characters from display labels" {
    const a = std.testing.allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "tests/fixtures/terminal_title_sanitize_vectors.json", a, .limited(64 * 1024));
    defer a.free(bytes);

    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();

    for (parsed.value.array.items) |vec_v| {
        const obj = vec_v.object;
        const input = obj.get("input").?.string;
        const expected = obj.get("expected").?.string;
        const line = try formatResumeFailure(a, input, "locked");
        defer a.free(line);
        try std.testing.expect(std.mem.indexOfScalar(u8, line, 0x1b) == null);
        try std.testing.expect(std.mem.indexOfScalar(u8, line, 0x07) == null);
        const want = try std.fmt.allocPrint(a, "error: cannot resume session '{s}': locked", .{expected});
        defer a.free(want);
        try std.testing.expectEqualStrings(want, line);
    }

    const empty_only = try formatResumeFailure(a, "\x1b]0;pwn\x07", "locked");
    defer a.free(empty_only);
    try std.testing.expectEqualStrings("error: cannot resume session '(untitled session)': locked", empty_only);
}

fn loadAnswers(allocator: std.mem.Allocator, answers_file: ?[]const u8) error{OutOfMemory}!void {
    const log = @import("metacodes-internal").util.log;
    if (answers_file) |p| {
        answer_queue.loadFromFile(allocator, p) catch |e|
            log.warn("answers", "load answers-file {s} failed: {s}", .{ p, @errorName(e) });
    } else if (try platform_paths.envUtf8(allocator, "METACODES_ANSWERS")) |answers_path| {
        defer allocator.free(answers_path);
        answer_queue.loadFromFile(allocator, answers_path) catch |e|
            log.warn("answers", "load METACODES_ANSWERS failed: {s}", .{@errorName(e)});
    }
}

test "METACODES_ANSWERS set while the process runs names a file under a non-ASCII directory" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "应答");
    try tmp.dir.writeFile(io, .{ .sub_path = "应答/answers.txt", .data = "y\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const path = try std.fs.path.join(a, &.{ root, "应答", "answers.txt" });
    defer a.free(path);
    answer_queue.resetForTest();
    defer answer_queue.resetForTest();
    defer platform_paths.setEnvUtf8("METACODES_ANSWERS", null) catch {};
    try platform_paths.setEnvUtf8("METACODES_ANSWERS", path);
    try loadAnswers(a, null);
    try std.testing.expect(answer_queue.wasLoaded());
    try std.testing.expectEqualStrings("y", answer_queue.pop().?);
}

test "resume and headless setup failure helpers explain full disk and missing directory" {
    try std.testing.expect(std.mem.indexOf(u8, resumeLoadFailure(error.NoSpace), "disk space") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumeLoadFailure(error.NoParentDir), "directory does not exist") != null);
    try std.testing.expect(std.mem.indexOf(u8, headlessSetupFailure(error.NoSpace), "disk space") != null);
    try std.testing.expect(std.mem.indexOf(u8, headlessSetupFailure(error.NoParentDir), "directory does not exist") != null);
    try std.testing.expectEqualStrings("OutOfMemory", headlessSetupFailure(error.OutOfMemory));
}

test "trimPickHint strips terminal picker advice when fullscreen is unavailable" {
    const raw = "error: --resume: no session matching 'abc' (2 sessions in this directory). Run --resume in a terminal to pick one.";
    try std.testing.expectEqualStrings(
        "error: --resume: no session matching 'abc' (2 sessions in this directory).",
        trimPickHint(raw, false),
    );
    try std.testing.expectEqualStrings(raw, trimPickHint(raw, true));
    const other = "error: --resume: no saved sessions in this directory.";
    try std.testing.expectEqualStrings(other, trimPickHint(other, false));
}

const metask_api_base_url_notice =
    "METASK_API_BASE_URL only identifies a Metask API address for request formatting and does not change where requests or credentials are sent. To route requests to another endpoint, set --base-url or METACODES_BASE_URL.";

fn metaskApiBaseUrlNotice(allocator: std.mem.Allocator, state_root: []const u8, requested_base_url: ?[]const u8) ?[]const u8 {
    if (requested_base_url != null) return null;
    const raw = (platform_paths.envUtf8(allocator, "METASK_API_BASE_URL") catch return null) orelse return null;
    defer allocator.free(raw);
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    if (!@import("metacodes-internal").api.model_context.shouldShowMetaskApiBaseUrlNotice(allocator, state_root)) return null;
    return metask_api_base_url_notice;
}

test "resumeLoadFailure explains permission denied when opening a saved session" {
    const msg = resumeLoadFailure(error.AccessDenied);
    try std.testing.expect(!std.mem.eql(u8, msg, "AccessDenied"));
    try std.testing.expect(std.mem.indexOf(u8, msg, "permission denied") != null);
}

test "metaskFailedListLogMessage distinguishes strict built-in catalog check from compiled fallback" {
    const strict_msg = metaskFailedListLogMessage(true);
    try std.testing.expect(std.mem.indexOf(u8, strict_msg, "takes the compiled route") == null);
    try std.testing.expect(std.mem.indexOf(u8, strict_msg, "built-in catalog") != null);
    const non_strict_msg = metaskFailedListLogMessage(false);
    try std.testing.expect(std.mem.indexOf(u8, non_strict_msg, "takes the compiled route") != null);
}

test "metaskApiBaseUrlNotice warns once only when METASK_API_BASE_URL is set without a target base URL" {
    const a = std.testing.allocator;
    const prev = try platform_paths.envUtf8(a, "METASK_API_BASE_URL");
    defer {
        platform_paths.setEnvUtf8("METASK_API_BASE_URL", prev) catch {};
        if (prev) |value| a.free(value);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    defer a.free(root);

    try platform_paths.setEnvUtf8("METASK_API_BASE_URL", null);
    try std.testing.expect(metaskApiBaseUrlNotice(a, root, null) == null);

    try platform_paths.setEnvUtf8("METASK_API_BASE_URL", "   ");
    try std.testing.expect(metaskApiBaseUrlNotice(a, root, null) == null);

    const secret_url = "https://private-relay.example.invalid/custom/path?token=leak";
    try platform_paths.setEnvUtf8("METASK_API_BASE_URL", secret_url);
    try std.testing.expect(metaskApiBaseUrlNotice(a, root, "https://explicit.example/v1") == null);

    const notice = metaskApiBaseUrlNotice(a, root, null) orelse return error.TestExpectedNotice;
    try std.testing.expect(std.mem.indexOf(u8, notice, "METASK_API_BASE_URL") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "--base-url") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "METACODES_BASE_URL") != null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "private-relay.example.invalid") == null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "/custom/path") == null);
    try std.testing.expect(std.mem.indexOf(u8, notice, "leak") == null);

    try std.testing.expect(metaskApiBaseUrlNotice(a, root, null) == null);
}
