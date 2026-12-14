const std = @import("std");
const model_name = @import("metacodes-base").api.model_name;
const builtin = @import("builtin");
const platform_term = @import("platform").terminal;
const terminal_prompt = @import("app/terminal_prompt.zig");
const pfs = @import("platform").fs;
const platform_net = @import("platform").net;
const app_mod = @import("metacodes-runner").app_root;
const startup = @import("metacodes-runner").startup;
const startup_args = startup.arguments;
const configuration = startup.configuration;
const routing = startup.routing;
const Config = startup_args.Config;
const startupFacts = startup.startupFacts;
const localSignInKey = routing.localSignInKey;
const presetFacts = routing.presetFacts;
const providerIsMetask = routing.providerIsMetask;
const applyAuthPrecedenceEnv = routing.applyAuthPrecedenceEnv;
const argsIter = startup_args.argsIter;
const applyStoredDefault = startup.applyStoredDefault;
pub const fetchMissingOpenRouterListing = startup.fetchMissingOpenRouterListing;
const localConfigAllowlist = configuration.localConfigAllowlist;
pub const storedDefaultOn = startup.storedDefaultOn;
const providerDisplayName = routing.providerDisplayName;
const nonEmptyEnv = routing.nonEmptyEnv;
pub const applyStartupOutcome = routing.applyStartupOutcome;
pub const applyProviderRoute = routing.applyProviderRoute;
pub const applyStartRoute = routing.applyStartRoute;
pub const StartKey = routing.StartKey;
pub const inferProviderKind = routing.inferProviderKind;
const invokedCommand = startup.invokedCommand;
pub const TeammateHost = startup.TeammateHost;
pub const interactiveRepl = startup.interactiveRepl;
const dumpWrite = startup.dumpWrite;
const leadingStateDir = startup_args.leadingStateDir;
const hostStateRoot = startup.hostStateRoot;
const loadLocalConfig = configuration.loadLocalConfig;
const hostRoot = configuration.hostRoot;
pub const selectedProfileIsMetask = configuration.selectedProfileIsMetask;
const buildProviderHost = configuration.buildProviderHost;
pub fn resolveProviderScopedCredential(allocator: std.mem.Allocator, config: Config, profile_name: []const u8) !configuration.ScopedCredential {
    return configuration.resolveProviderScopedCredential(allocator, config, profile_name, invokedCommand);
}
pub const providerSignInToken = configuration.providerSignInToken;
pub const resolveLearningTurn = startup.resolveLearningTurn;
pub const resolveVerifier = startup.resolveVerifier;
const http_surface = @import("metacodes-base").util.http_surface;
pub const WebEnv = http_surface.Env;
pub const resolveWebSurface = http_surface.resolve;
const repl = @import("repl/loop.zig");
const auth_sdk = @import("agentcore-sdk");
const sign_in = @import("repl/sign_in.zig");
const SignIns = sign_in.Read;
const SignInProvider = sign_in.Provider;
const StoredKey = sign_in.StoredKey;
const MetaskModel = sign_in.Model;
const LoginPoll = sign_in.Poll;
const Polled = sign_in.Polled;
const version_info = @import("metacodes-base").version_info;
const invocation = @import("metacodes-runner").app.invocation;
const teammate_route_mod = @import("metacodes-runner").app.teammate_route;
const login_status = @import("metacodes-runner").login_status;
pub const app_state_env = @import("metacodes-runner").app.state_env; // pub: component tests read the template and the parser
const state_env_mod = app_state_env;
pub const app_route_state = @import("metacodes-runner").app.route_state; // pub: component tests read the banner and the reminder
const route_state_mod = app_route_state;
const app_startup_order = @import("metacodes-runner").app.startup_order;
const startup_order = app_startup_order;
pub const app_presets = @import("metacodes-runner").app.presets;
pub const app_providers_cli = @import("app/providers_cli.zig");
const presets_mod = app_presets;
const build_options = @import("build_info");
pub const kernel_runtime = @import("kernel_runtime.zig");
pub const abi_session = @import("abi_session.zig");
pub const session_checkpoint = @import("session_checkpoint.zig");
pub const wire_line = @import("wire_line.zig");
pub const host_tools = @import("host_tools.zig");
pub const web_abi_host = @import("web/abi_host.zig");
pub const repl_abi_host = @import("repl/abi_host.zig");
pub const permission_rules = @import("permission_rules.zig");
pub const session_open = @import("session_open.zig");
pub const repl_run_inputs = @import("repl/run_inputs.zig");
pub const transcript = @import("transcript.zig");
pub const repl_foreground = @import("repl/foreground.zig");
pub const repl_skill_catalog = @import("skill_catalog.zig");
pub const teammates = @import("teammates.zig");
pub const tui_agent_tree = @import("repl/tui/widget/agent_tree.zig");
const runner_forward = @import("runner_forward.zig");
const tui_handoff = @import("tui_handoff.zig");
const host_shutdown = @import("host_shutdown.zig");
pub const permission_names = @import("permission_names.zig");
const kernel_auth = @import("kernel_auth.zig");
const key_sign_in = @import("metacodes-runner").key_sign_in;

const VERSION = @import("metacodes-base").version.semver;

pub const std_options = startup_args.std_options;

/// Panics go through the default handler (message, stack trace, abort), after
/// the TUI writes the reply text its merge window still holds (#328) and turns
/// off the terminal modes it turned on.
pub const panic = std.debug.FullPanic(panicAfterPendingOutput);

fn panicAfterPendingOutput(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    _ = tui_render_region.flushPendingOnPanic();
    @import("repl/input.zig").rescueTerminal();
    std.debug.defaultPanic(msg, first_trace_addr);
}

const compact_summary = @import("metacodes-internal").core.compact_summary;
const util_time = @import("metacodes-base").util.time;
const platform_fs = @import("platform").fs;
pub const repl_headless = @import("metacodes-runner").headless;
pub const repl_next_step = @import("metacodes-runner").next_step; // pub: the component test reads the route a /model pick moved to
pub const repl_loop = @import("repl/loop.zig");
pub const repl_cmd_output = @import("repl/cmd_output.zig");
pub const app_module = @import("metacodes-runner").app_root;
// Integration binds the MCP server here; all preparation and lifecycle
// ownership remain in teamwork_command (stdin/stdout belong to the callback).
pub const app_mcp_startup = @import("metacodes-runner").app.mcp_startup;
pub const app_install = @import("app/install.zig");
pub const app_update = @import("app/update.zig");
pub const app_uninstall = @import("app/uninstall.zig");
pub const app_release_source = @import("app/release_source.zig");
pub const app_archive_fixture = @import("app/archive_fixture.zig");
pub const tui_render_region = @import("repl/tui/render_region.zig");
pub const tui_backend = @import("repl/tui/tui_backend.zig");
pub const repl_msg_queue = @import("repl/msg_queue.zig");
pub const repl_history = @import("repl/history.zig");
pub const repl_user_echo = @import("repl/user_echo.zig");
pub const repl_replay = @import("repl/replay.zig");
pub const web_backend = @import("web/backend.zig");
pub const web_server = @import("web/server.zig");
pub const web_session = @import("web/session.zig");
pub const web_submission = @import("web/submission.zig");
pub const session_intent = @import("session_intent.zig"); // U11:UI 中立输入意图(issue #3)
pub const session_service = @import("session_service.zig"); // U11:canonical 会话命令面
pub const daemon_registry = @import("daemon/registry.zig"); // U10:SessionRegistry + SessionHost
pub const daemon_app_driver = @import("daemon/app_driver.zig"); // U10-D:真 App driver
pub const daemon_serve = @import("daemon/serve.zig"); // U10-D:serve(单 session daemon MVP)
pub const daemon_serve_multi = @import("daemon/serve_multi.zig"); // U10-C/#254:multi-session daemon (component tests drive it)
pub const daemon_uds = @import("daemon/uds.zig"); // U10-B:UDS+NDJSON 绑定(组件测试驱动 message op)
pub const tui_status_bar = @import("repl/tui/widget/status_bar.zig");
pub const tui_verbs = @import("repl/tui/verbs.zig");
pub const tui_ui_state = @import("repl/tui/ui_state.zig");
pub const tui_ui = @import("repl/tui/ui.zig");
pub const tui_event = @import("repl/tui/event.zig");
pub const tui_theme = @import("repl/tui/theme.zig");
pub const session_theme = @import("repl/tui/session_theme.zig");
pub const tui_term = @import("repl/tui/term.zig");
pub const tool_card = @import("repl/tui/widget/tool_card.zig");
pub const tui_test_capture = @import("repl/tui/test_capture.zig");
pub const repl_input = @import("repl/input.zig");
pub const tui_copy_select = @import("repl/tui/copy_select.zig");
pub const repl_complete = @import("repl/complete.zig");
pub const repl_model_picker = @import("metacodes-runner").model_picker;
pub const repl_model_picker_view = @import("repl/model_picker_view.zig");
pub const repl_picker_host = @import("repl/picker_host.zig");

pub fn parseArgsForTest(argv: []const [*:0]const u8, allocator: std.mem.Allocator) Config {
    return startup.parseArgsForTest(argv, allocator, printHelp);
}

/// Restore the durable global selection committed by a previous `global` scope
/// commit. Nothing is applied when no selection was ever committed, so the
/// historical path stays byte-identical for every installation that has not
/// used the picker.
///
/// A stored pin that no longer resolves is fatal on purpose. The alternative —
/// falling back to model-name inference — would silently run a different vendor
/// than the one the user chose, which is the exact substitution the offer model
/// exists to prevent.
pub fn applyPersistedGlobalSelection(config: *Config, allocator: std.mem.Allocator) bool {
    return applyStoredDefault(config, allocator, null);
}

/// Level 4 of the startup order, judged before it is applied (#485).
const StoredDefault = startup_order.StoredDefault;

test "compact summary module tests are reachable from root" {
    try std.testing.expect(compact_summary.defaultSystemPrompt().len > 0);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    tui_handoff.begin(allocator, collectArgv(init, allocator));
    forwardKernelCommand(init, allocator);
    @atomicStore(?*const fn () void, &app_mod.interrupt_listener, host_shutdown.request, .seq_cst);
    startup.initializeProcess(init, null, printHelp);
    defer startup.restoreProcess();
    @import("metacodes-runner").feedback.build = .{ .commit = build_options.commit, .dirty = build_options.dirty };
    startup.recordInvocation(init, allocator);
    const leading_state_dir = startup.begin(init, allocator);

    if (try maybeRunAuthCommand(init, allocator, leading_state_dir.consumed)) |code| {
        std.process.exit(code);
    }

    var terminal: Terminal = .{};
    try startup.start(init, leading_state_dir, terminal.frontend());
}

fn collectArgv(init: std.process.Init, allocator: std.mem.Allocator) []const [:0]const u8 {
    var argv: std.ArrayList([:0]const u8) = .empty;
    var args = argsIter(init);
    defer args.deinit();
    while (args.next()) |arg| argv.append(allocator, allocator.dupeZ(u8, arg) catch std.process.exit(2)) catch std.process.exit(2);
    return argv.items;
}

fn forwardKernelCommand(init: std.process.Init, allocator: std.mem.Allocator) void {
    var argv: std.ArrayList([:0]const u8) = .empty;
    var args = argsIter(init);
    defer args.deinit();
    while (args.next()) |arg| argv.append(allocator, allocator.dupeZ(u8, arg) catch return) catch return;
    const leading = leadingStateDir(init, allocator).consumed;
    const subcommand = runner_forward.forwardedCommand(argv.items, leading) orelse return;
    startup.recordInvocation(init, allocator);
    const command_name = startup.invokedCommand(allocator);
    if (runner_forward.opensRestoredSession(argv.items, leading)) runner_forward.reproduceThenOpen(allocator, argv.items, command_name);
    runner_forward.run(allocator, argv.items, subcommand, command_name);
}

const Terminal = struct {
    splash: repl.Splash = .not_started,
    theme_variant: ?tui_theme.Variant = null,

    fn frontend(self: *Terminal) startup.Frontend {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: startup.Frontend.VTable = .{
        .printHelp = printHelp,
        .refuse = refuse,
        .offerUpdate = offerUpdateThenHandOver,
        .startKernel = startKernel,
        .beforeApp = beforeApp,
        .afterApp = afterApp,
        .abandon = abandon,
        .host = host,
        .interact = interact,
    };

    fn of(ctx: *anyopaque) *Terminal {
        return @ptrCast(@alignCast(ctx));
    }

    fn refuse(_: *const Config) ?[]const u8 {
        return null;
    }

    fn startKernel(allocator: std.mem.Allocator, config: *const Config, quiet_stderr: bool) void {
        const preview_setting = configuration.resolvePreview(allocator, config.state_root, config.preview) catch config.preview;
        const web = config.web_port != null or config.serve_port != null or startup.interactiveRepl(config.*);
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        kernel_runtime.start(.{
            .state_dir = config.state_root,
            .sessions_dir = config.sessions_root,
            .release_layout = build_options.release_layout,
            .verbose = config.verbose,
            .quiet_stderr = quiet_stderr,
            .preview_bits = kernel_runtime.previewBits(preview_setting.features()),
            .builtin_tools = if (web) &host_tools.live else &.{},
            .enable_teams = web and config.agent_teams,
            .progress_updates = web and config.progress_updates,
            .telemetry_on = web,
            .kg_service_executable = if (web) (@import("platform").paths.selfExeRealPath(&exe_buf) orelse "") else "",
        }) catch std.process.exit(2);
    }

    // The startup splash plays while App.init runs (MCP connects, catalog
    // fetches), not after it. Only when init's logs cannot reach the
    // terminal: a frame redraws its rows relative to the cursor, and a line
    // written between frames would shift them. The REPL's terminal is settled
    // first, theme and keyboard protocol in one round trip (#327): its query
    // reads stdin, which is the splash's until it ends, and the protocol must
    // be known before the REPL first enters raw mode.
    fn beforeApp(ctx: *anyopaque, gpa: std.mem.Allocator, allocator: std.mem.Allocator, config: *const Config, quiet_stderr: bool) void {
        if (!startup.interactiveRepl(config.*)) return;
        const self = of(ctx);
        const variant = session_theme.resolveInteractiveTerminal(allocator, config.no_theme, config.state_root);
        self.theme_variant = variant;
        if (quiet_stderr or !platform_term.isatty(2)) self.splash = repl.startSplash(gpa, variant, config.state_root);
        // The footer's newline hint starts from what the terminal's settings
        // give: Shift+Enter once `/terminal-setup` (or a binding that sends the
        // same newline) is in effect, else Ctrl+J.
        @import("repl/input.zig").recordNewlineKey(@import("app/terminal_setup/setup.zig").newlineStateHere(gpa, config.state_root).key());
    }

    fn afterApp(ctx: *anyopaque, gpa: std.mem.Allocator, app: *app_mod.App, config: *const Config) void {
        if (of(ctx).theme_variant) |variant| session_theme.use(variant);
        if (startup.interactiveRepl(config.*)) @import("repl/tui/copy_select.zig").enable(gpa, app.stateRoot(), 2);
    }

    fn abandon(ctx: *anyopaque) void {
        repl.stopSplash(of(ctx).splash);
    }

    fn host(_: *anyopaque, app: *app_mod.App, gpa: std.mem.Allocator, config: *const Config, api_key: []const u8, running_version: []const u8) void {
        const log = @import("metacodes-base").util.log;
        if (app.transcript_conflict != null) {
            const drop_startup = config.serve_port != null and config.serve_sessions != null and config.serve_sessions.? == 0;
            if (!drop_startup) {
                var msg_buf: [256]u8 = undefined;
                std.debug.print("error: cannot open session {s}: {s}\n", .{
                    app.session_id.asSlice(),
                    app.describeTranscriptConflict(&msg_buf),
                });
                app.deinit();
                std.process.exit(1);
            }
        }
        if (app.transcript_format_unsupported) |msg| {
            const drop_startup = config.serve_port != null and config.serve_sessions != null and config.serve_sessions.? == 0;
            if (!drop_startup) {
                std.debug.print("error: cannot open session {s}: {s}\n", .{
                    app.session_id.asSlice(),
                    msg,
                });
                app.deinit();
                std.process.exit(1);
            }
        }
        if (app.transcript_meta_error) |err| {
            const drop_startup = config.serve_port != null and config.serve_sessions != null and config.serve_sessions.? == 0;
            if (!drop_startup) {
                std.debug.print("error: cannot open session {s}: {s}\n", .{
                    app.session_id.asSlice(),
                    repl.resumeLoadFailure(err),
                });
                app.deinit();
                std.process.exit(1);
            }
        }
        // U10-D:`serve [port]` daemon 模式 → 经 registry/host/app_driver 跑 session,SIGINT 优雅关停。
        // --sessions N(N ≥ 0)或 --uds → serveMulti(sessions under /s/<id>/*, created and
        // destroyed over HTTP, U10-C/#254)。
        if (config.serve_port) |port| {
            const surface = http_surface.fromConfig(config, port, running_version);
            if (config.serve_sessions != null or config.uds_path != null) {
                // serveMulti owns `app` from here: a session adopts it, or (N = 0) it is released at once.
                const code = daemon_serve_multi.serveMulti(app, config.*, api_key, surface, config.serve_sessions orelse 1, http_surface.sessionCap(config.*), config.uds_path) catch |err| blk: {
                    log.err("daemon", "serve-multi failed: {s}", .{@errorName(err)});
                    break :blk @as(u8, 1);
                };
                std.process.exit(code);
            }
            const code = @import("daemon/serve.zig").serve(app, gpa, surface) catch |err| blk: {
                log.err("daemon", "serve failed: {s}", .{@errorName(err)});
                break :blk 1;
            };
            // process.exit 跳过 defer app.deinit → MCP/LSP 子进程不 terminate/reap 变孤儿
            // (serve_multi 在 teardownSlot 自行 reap,此路径须显式)。serve 返回时 driver 已 join,安全。
            app.deinit();
            std.process.exit(code);
        }

        // Web 模式:`--web [port]` → 起 HTTP+SSE 服务器驱动 agent loop,不进 TUI REPL。
        if (config.web_port) |port| {
            const code = @import("web/session.zig").run(app, gpa, http_surface.fromConfig(config, port, running_version)) catch |err| blk: {
                log.err("web", "web session failed: {s}", .{@errorName(err)});
                break :blk 1;
            };
            // 同 serve:exit 前显式 deinit,reap MCP/LSP 子进程。run() 返回时连接线程已 drain,安全。
            app.deinit();
            std.process.exit(code);
        }
    }

    fn interact(ctx: *anyopaque, app: *app_mod.App, gpa: std.mem.Allocator, config: *const Config) !void {
        const self = of(ctx);
        // `--resume <id>`: the App was built as that session (above); load its
        // conversation before the first prompt, or stop before the TUI starts.
        const resumed: ?app_mod.App.ResumedConversation = if (config.resume_session != null)
            app.resumePersistedConversation() catch |err| {
                repl.stopSplash(self.splash);
                if (err == error.SessionAlreadyOpen) {
                    var msg_buf: [256]u8 = undefined;
                    std.debug.print("error: cannot resume session {s}: {s}\n", .{
                        app.session_id.asSlice(),
                        app.describeTranscriptConflict(&msg_buf),
                    });
                } else if (err == error.UnsupportedTranscriptFormat) {
                    std.debug.print("error: cannot resume session {s}: {s}\n", .{
                        app.session_id.asSlice(),
                        app.transcript_format_unsupported orelse repl.resumeLoadFailure(err),
                    });
                } else {
                    std.debug.print("error: cannot resume session {s}: {s}\n", .{ app.session_id.asSlice(), repl.resumeLoadFailure(err) });
                }
                app.deinit();
                std.process.exit(1);
            }
        else
            null;

        if (app.transcript_conflict != null) {
            repl.stopSplash(self.splash);
            var msg_buf: [256]u8 = undefined;
            std.debug.print("error: cannot open session {s}: {s}\n", .{
                app.session_id.asSlice(),
                app.describeTranscriptConflict(&msg_buf),
            });
            app.deinit();
            std.process.exit(1);
        }
        if (app.transcript_format_unsupported) |msg| {
            repl.stopSplash(self.splash);
            std.debug.print("error: cannot open session {s}: {s}\n", .{
                app.session_id.asSlice(),
                msg,
            });
            app.deinit();
            std.process.exit(1);
        }
        if (app.transcript_meta_error) |err| {
            repl.stopSplash(self.splash);
            std.debug.print("error: cannot open session {s}: {s}\n", .{
                app.session_id.asSlice(),
                repl.resumeLoadFailure(err),
            });
            app.deinit();
            std.process.exit(1);
        }
        // (stderr 日志 gate 已提前到 App.init 之前——见 interactive_tui;init 期日志同样不得上屏。)
        try repl.run(app, gpa, .{ .resumed = resumed, .splash = self.splash });
    }
};

const LoginMode = enum { browser, help, status, api_key, oauth_json };

fn metaskUsesDeviceFlow(mode: LoginMode) bool {
    return mode == .browser;
}

/// Whether argv[1] is `--help` or `-h`. parseArgsInto stops at that argument
/// too, so every later argument was already ignored.
const install_usage =
    \\usage: metacodes install --prefix <dir> [--state-dir <dir>] [--shared-state]
    \\                         [--sdk <agentcore-bundle-dir>]
    \\                         [--link <bin-dir> [--link-name <name>]] [--upgrade]
    \\                         [--allow-downgrade] [--force]
    \\                         [--release-base <url> | --checkout <dir>] [--verbose]
    \\
    \\Installs the release unit this executable belongs to at <dir> as one isolated
    \\install: its own state root (default <dir>/state), kernels, TinyKG and, with
    \\--sdk, the AgentCore SDK under <dir>/sdk/agentcore. --link writes a launcher
    \\into a directory on PATH. Ends with the installed `doctor --strict`.
    \\A release install prints only its version, how to run it, whether
    \\--shared-state moved earlier state, and on a failed self-check the file
    \\holding the doctor's report. An install from a
    \\checkout (--checkout) also prints the files, state root, update source,
    \\launcher and "doctor: ok"; --verbose prints all of that and the doctor's
    \\whole report.
    \\--shared-state uses the home .metacodes directory for fresh installs and
    \\upgrades from the relative state directory, moving that directory's
    \\contents there unless it already holds another set. --state-dir takes
    \\precedence.
    \\--upgrade replaces another version of this product's install (state kept),
    \\but never a newer one with an older one unless --allow-downgrade;
    \\--force also replaces foreign files and an existing launcher.
    \\--checkout records the checkout that built it, for `metacodes update`, which
    \\a stable release replaces with the CloudBase release. --release-base is
    \\checked but not recorded: `metacodes update` always reads CloudBase unless
    \\it is given --release-base itself.
    \\
;

fn runInstall(args: *std.process.Args.Iterator, allocator: std.mem.Allocator, io: std.Io) u8 {
    const install = @import("app/install.zig");
    var options: install.Options = .{ .prefix = "" };
    while (args.next()) |arg| {
        const value_of = struct {
            fn get(it: *std.process.Args.Iterator, name: []const u8) ?[]const u8 {
                const value = it.next() orelse {
                    std.debug.print("error: {s} needs a value\n{s}", .{ name, install_usage });
                    return null;
                };
                return value;
            }
        };
        if (std.mem.eql(u8, arg, "--prefix")) {
            options.prefix = absolutePath(allocator, value_of.get(args, arg) orelse return 2) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--state-dir")) {
            options.state_dir = absolutePath(allocator, value_of.get(args, arg) orelse return 2) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--shared-state")) {
            options.shared_state = true;
        } else if (std.mem.eql(u8, arg, "--sdk")) {
            options.sdk = absolutePath(allocator, value_of.get(args, arg) orelse return 2) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--link")) {
            options.link_dir = absolutePath(allocator, value_of.get(args, arg) orelse return 2) orelse return 2;
        } else if (std.mem.eql(u8, arg, "--link-name")) {
            options.link_name = allocator.dupe(u8, value_of.get(args, arg) orelse return 2) catch return 1;
        } else if (std.mem.eql(u8, arg, "--upgrade")) {
            options.upgrade = true;
        } else if (std.mem.eql(u8, arg, "--allow-downgrade")) {
            options.allow_downgrade = true;
        } else if (std.mem.eql(u8, arg, "--force")) {
            options.force = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--release-base") or std.mem.eql(u8, arg, "--checkout")) {
            if (options.update_source != .keep) {
                std.debug.print("error: --release-base and --checkout name one update source; give one\n{s}", .{install_usage});
                return 2;
            }
            const value = value_of.get(args, arg) orelse return 2;
            const release_source = @import("app/release_source.zig");
            const source = if (std.mem.eql(u8, arg, "--checkout"))
                release_source.parseCheckout(allocator, absolutePath(allocator, value) orelse return 2) catch |err| {
                    std.debug.print("error: --checkout {s}: {s}\n", .{ value, @errorName(err) });
                    return 2;
                }
            else
                release_source.parseBase(allocator, value) catch |err| {
                    std.debug.print("error: --release-base {s}: {s} (an https:// URL, http:// only to a loopback host, without user-info, query or fragment)\n", .{ value, @errorName(err) });
                    return 2;
                };
            options.update_source = .{ .set = source };
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            dumpWrite(install_usage);
            return 0;
        } else {
            std.debug.print("error: unknown install argument '{s}'\n{s}", .{ arg, install_usage });
            return 2;
        }
    }
    if (options.prefix.len == 0) {
        std.debug.print("error: --prefix is required\n{s}", .{install_usage});
        return 2;
    }
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = @import("platform").paths.selfExeRealPath(&exe_buf) orelse {
        std.debug.print("error: cannot locate this executable\n", .{});
        return 1;
    };
    const source_root = @import("metacodes-base").util.state_root.prefixOf(exe) orelse {
        std.debug.print("error: this executable is not inside a release unit (<root>/bin/metacodes)\n", .{});
        return 1;
    };
    // The template lists this version's built-in providers (#486).
    options.bundled_models = state_env_mod.bundled_models_toml;
    options.blocks_migration = @import("app/update.zig").blocksMigration;
    options.local_config_template = state_env_mod.renderBuiltinExample(allocator) catch {
        std.debug.print("error: out of memory\n", .{});
        return 1;
    };
    var log: std.Io.Writer.Allocating = .init(allocator);
    defer log.deinit();
    const outcome = install.run(allocator, io, source_root, options, &log.writer) catch |err| {
        dumpWrite(log.written());
        const hint: []const u8 = switch (err) {
            error.NotAReleaseUnit => "run `metacodes install` from an unpacked release archive, or stage one from source: `zig build kernels:stage --prefix <u>` then `zig build release:verify -Drelease-layout=true --prefix <u> $(python3 scripts/kernel_pins.py <u>)`",
            error.UnsupportedManifest => "the unit's manifest.json is not a metacodes-cli schema 2 release manifest",
            error.PrefixOccupied => "the prefix holds files that are not a metacodes install; choose another or pass --force",
            error.DifferentVersionInstalled => "another metacodes version is installed there; pass --upgrade to replace it (its state is kept), or choose another prefix",
            error.NewerVersionInstalled => "a newer metacodes version is installed there (above); pass --allow-downgrade to replace it with this older one (install.sh --allow-downgrade, install.ps1 -AllowDowngrade), or choose another prefix",
            error.DigestMismatch => "a file does not match the release manifest; the unit is damaged",
            error.InvalidSdkBundle => "--sdk must name an unpacked AgentCore bundle (its manifest.json says \"agentcore\")",
            error.LinkOccupied => "the launcher name is taken by something else; pass --link-name or --force",
            error.LinkOwnedByAnotherInstall => "that launcher belongs to another metacodes install (above). Update that install instead (a development install: scripts/install.sh --dev from its checkout; a release: --prefix <its prefix>), install this one beside it with --link-name <another name>, or pass --force to point the launcher here",
            error.NoHomeDirectory => "--shared-state needs an absolute home directory; set HOME (or USERPROFILE on Windows) or pass --state-dir",
            error.SelfCheckFailed => "the installed metacodes failed its self-check (details above); run the installer again, and if it fails again, report it with those details",
            error.ReplaceRefused => if (builtin.os.tag == .windows)
                "metacodes is still running from this install, so its files cannot be replaced; close every metacodes window and run the installer again, and if it still fails, restart Windows first"
            else
                "a file in the install folder could not be replaced; make sure you may write to it, then run the installer again",
            else => "",
        };
        std.debug.print("error: install failed ({s}){s}{s}\n", .{ @errorName(err), if (hint.len > 0) ": " else "", hint });
        return 1;
    };
    dumpWrite(log.written());
    var summary: std.Io.Writer.Allocating = .init(allocator);
    defer summary.deinit();
    if (outcome.detail == .brief) {
        summary.writer.print("metacodes {s} is installed.\n  run: {s}\n", .{ outcome.version, outcome.command() }) catch {};
        dumpWrite(summary.written());
        return 0;
    }
    summary.writer.print("metacodes {s} is installed at {s}\n  run: {s}\n", .{ outcome.version, outcome.prefix, outcome.launcher orelse outcome.executable }) catch {};
    summary.writer.print("  update: {s} update\n", .{outcome.launcher orelse outcome.executable}) catch {};
    if (outcome.launcher == null) summary.writer.print("  add {s}{c}bin to PATH, or reinstall with --link <dir on PATH>\n", .{ outcome.prefix, std.fs.path.sep }) catch {};
    if (outcome.sdk) |sdk| summary.writer.print("  SDK: {s}\n", .{sdk}) catch {};
    writeInstallNextStep(&summary.writer, outcome.state_root, std.fs.path.basename(outcome.launcher orelse outcome.executable)) catch {};
    dumpWrite(summary.written());
    return 0;
}

/// What to do after installing (#484, 第十节第 9 条), while this install's
/// state root has neither a Metask sign-in (`auth.json`) nor a `.env`: start
/// it and `/login`, or put a provider key in its own `.env`.
fn writeInstallNextStep(w: *std.Io.Writer, state_root: []const u8, command: []const u8) !void {
    if (state_root.len == 0) return;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    for ([_][]const u8{ "auth.json", state_env_mod.file_name }) |name| {
        const path = std.fmt.bufPrintZ(&path_buf, "{s}{c}{s}", .{ state_root, std.fs.path.sep, name }) catch return;
        if (pfs.exists(path.ptr)) return;
    }
    try w.print("  next: run `{s}` and type /login to sign in to Metask,\n", .{command});
    try w.print("        or put your provider key in {s}{c}{s} (template: {s}), then run it\n", .{
        state_root, std.fs.path.sep, state_env_mod.file_name, state_env_mod.example_file_name,
    });
}

const update_usage =
    \\usage: metacodes [--state-dir <dir>] update [--check] [--version X.Y.Z] [--release-base <url>]
    \\                 [--allow-downgrade] [--no-sdk] [--ignore-running] [--json]
    \\                 [--verbose]
    \\
    \\Brings this install up to date from CloudBase (https://metacode.metask-ai.com/metacodes):
    \\every install, a development (checkout) install included, moves to the latest
    \\published release, or to --version. A development install is replaced by that
    \\release; to return to a development build, run `sh <checkout>/scripts/install.sh --dev`.
    \\--release-base names another releases base for this run only, either GitHub's
    \\releases page or a CloudBase latest.txt layout; nothing is recorded, and the
    \\next update reads CloudBase again. A base serves both the archives and their
    \\sums: using one trusts it. There is no fallback to another base when CloudBase
    \\is unreachable or behind. Never moves an install backwards unless --allow-downgrade.
    \\Refuses while sessions run from the install (--ignore-running overrides
    \\that, except on Windows) and stops this install's TinyKG service.
    \\--pull is no longer supported: rebuild a checkout with its scripts/install.sh --dev.
    \\--check reports and changes nothing: exit 0 when there is nothing to do,
    \\3 when there is. --json prints the result as one JSON document.
    \\A release update prints the new version and how to run it, and the
    \\installer's output only when it fails.
    \\--verbose shows the downloads, the installer's doctor report and the TinyKG repin.
    \\
;

fn runUpdate(args: *std.process.Args.Iterator, init: std.process.Init, allocator: std.mem.Allocator) u8 {
    const update = @import("app/update.zig");
    var options: update.Options = .{ .prefix = "", .environ = init.environ_map };
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            options.check = true;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "--release-base")) {
            const value = args.next() orelse {
                std.debug.print("error: {s} needs a value\n{s}", .{ arg, update_usage });
                return 2;
            };
            if (std.mem.eql(u8, arg, "--version")) options.version = value else options.release_base = value;
        } else if (std.mem.eql(u8, arg, "--pull")) {
            options.pull = true;
        } else if (std.mem.eql(u8, arg, "--allow-downgrade")) {
            options.allow_downgrade = true;
        } else if (std.mem.eql(u8, arg, "--no-sdk")) {
            options.no_sdk = true;
        } else if (std.mem.eql(u8, arg, "--ignore-running")) {
            options.ignore_running = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            dumpWrite(update_usage);
            return 0;
        } else {
            std.debug.print("error: unknown update argument '{s}'\n{s}", .{ arg, update_usage });
            return 2;
        }
    }
    if (leadingStateDir(init, allocator).value) |dir| options.state_dir = absolutePath(allocator, dir) orelse return 2;
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = @import("platform").paths.selfExeRealPath(&exe_buf) orelse {
        std.debug.print("error: cannot locate this executable\n", .{});
        return 1;
    };
    options.prefix = @import("metacodes-base").util.state_root.prefixOf(exe) orelse {
        std.debug.print("error: this executable is not inside an install (<prefix>/bin/metacodes)\n", .{});
        return 1;
    };
    options.command = update.commandName(allocator, init.io, exe);

    var stderr_buf: [4096]u8 = undefined;
    // Streaming, not positional: stderr may be a file other writers share.
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &stderr_buf);
    const outcome = update.run(allocator, init.io, options, &stderr_writer.interface) catch |err| {
        stderr_writer.interface.flush() catch {};
        const usage_error = switch (err) {
            error.PullNotSupported, error.InvalidVersion, error.InvalidReleaseBase, error.IgnoreRunningUnsupported => true,
            else => false,
        };
        std.debug.print("error: update failed ({s}){s}{s}\n", .{ @errorName(err), if (updateHint(err).len > 0) ": " else "", updateHint(err) });
        if (json) {
            var doc: std.Io.Writer.Allocating = .init(allocator);
            std.json.Stringify.value(.{ .action = "refused", .@"error" = @errorName(err) }, .{}, &doc.writer) catch {};
            doc.writer.writeByte('\n') catch {};
            dumpWrite(doc.written());
        }
        return if (usage_error) 2 else 1;
    };
    stderr_writer.interface.flush() catch {};
    if (json) {
        var doc: std.Io.Writer.Allocating = .init(allocator);
        outcome.writeJson(&doc.writer) catch {};
        dumpWrite(doc.written());
    }
    if (outcome.checked_only and outcome.changes()) return 3;
    return 0;
}

const uninstall_usage =
    \\usage: metacodes uninstall
    \\
    \\Removes this install, including a state root inside its prefix. An outside
    \\state root is kept. Only this install's own launcher is removed. The command
    \\refuses while another session runs from the install, and stops this
    \\install's TinyKG service itself. With an outside state root, it also refuses
    \\while the old <prefix>/state still has files: move that state elsewhere or
    \\delete it first. On Windows, the files this command itself holds are removed
    \\by a cleanup process after it exits, which records the result in
    \\%TEMP%\metacodes-uninstall-<pid>.log.
    \\
;

fn runUninstall(args: *std.process.Args.Iterator, init: std.process.Init, allocator: std.mem.Allocator) u8 {
    const uninstall = @import("app/uninstall.zig");
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            dumpWrite(uninstall_usage);
            return 0;
        }
        std.debug.print("error: unknown uninstall argument '{s}'\n{s}", .{ arg, uninstall_usage });
        return 2;
    }
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe = @import("platform").paths.selfExeRealPath(&exe_buf) orelse {
        std.debug.print("error: cannot locate this executable\n", .{});
        return 1;
    };
    const prefix = @import("metacodes-base").util.state_root.prefixOf(exe) orelse {
        std.debug.print("error: this executable is not inside an install (<prefix>/bin/metacodes)\n", .{});
        return 1;
    };
    var log: std.Io.Writer.Allocating = .init(allocator);
    defer log.deinit();
    _ = uninstall.run(allocator, init.io, .{
        .prefix = prefix,
        .executable = exe,
        .launcher = @import("platform").paths.launcherEnv(),
    }, &log.writer) catch |err| {
        dumpWrite(log.written());
        const hint: []const u8 = switch (err) {
            error.UnsafePrefix => "refusing to remove a filesystem root",
            error.NotAnInstall => "no valid metacodes install record belongs to this executable",
            error.InvalidInstallRecord => "the install record is damaged; repair it with `metacodes update` first",
            error.ProcessesRunning => "stop the processes listed above and run uninstall again",
            error.ProcessScanFailed => "processes from this install could not be listed; nothing was removed",
            error.PreviousStateRemains => "the install's previous state directory still has files; nothing was removed",
            error.ServiceDidNotStop => "this install's TinyKG service did not stop; nothing was removed",
            error.CurrentDirectoryInside => "run uninstall from a directory outside the install; nothing was removed",
            error.RemovalIncomplete => "the files listed above could not be removed; close what uses them and run uninstall again",
            error.CleanupNotStarted => "the cleanup process for the files this command holds could not start; run uninstall again",
            else => "",
        };
        std.debug.print("error: uninstall failed ({s}){s}{s}\n", .{ @errorName(err), if (hint.len > 0) ": " else "", hint });
        return 1;
    };
    dumpWrite(log.written());
    return 0;
}

fn offerUpdateThenHandOver(init: std.process.Init, allocator: std.mem.Allocator, state_root: []const u8) void {
    const tui = tui_handoff.target(allocator);
    offerUpdate(init, allocator, state_root, tui != null);
    const newline_state = offerTerminalSetup(init, allocator, state_root, tui != null) orelse return;
    const path = tui orelse return;
    tui_handoff.handOver(allocator, path, startup.invokedCommand(allocator), newline_state.text());
}

fn offerTerminalSetup(init: std.process.Init, allocator: std.mem.Allocator, state_root: []const u8, handing_over: bool) ?@import("app/terminal_setup/newline.zig").State {
    const offer = @import("app/terminal_setup/offer.zig");
    const launch: offer.Launch = .{
        .start = .{
            .repl_session = true,
            .stdin_tty = platform_term.isatty(0),
            .stdout_tty = platform_term.isatty(1),
            .term = if (std.c.getenv("TERM")) |term| std.mem.span(term) else null,
        },
        .stderr_tty = platform_term.isatty(2),
        .ssh_session = terminal_prompt.sshSession(),
        .opted_out = std.c.getenv(offer.opt_out_env) != null,
    };
    if (!handing_over and !offer.wanted(launch)) return null;
    const session = offer.Session.here(allocator, init.io, state_root, startup.invokedCommand(allocator)) catch return .{ .backslash = null };
    return offer.atStart(allocator, launch, session, .{}).state;
}

fn offerUpdate(init: std.process.Init, allocator: std.mem.Allocator, state_root: []const u8, handing_over: bool) void {
    const update_notice = @import("app/update_notice.zig");
    if (state_root.len == 0 or !terminal_prompt.interactive()) return;
    if (std.c.getenv("METACODES_NO_PROBE") != null or std.c.getenv(update_notice.opt_out_env) != null) return;
    const found = update_notice.releaseInstall(allocator, init.io) orelse return;
    var cache = update_notice.readCache(allocator, init.io, state_root);
    if (update_notice.offered(found, cache)) |latest| {
        std.debug.print(
            "metacodes {s} is available (this install is {s}).\n  1. Update now\n  2. Skip\n  3. Skip until the next version\nChoice [2]: ",
            .{ latest, found.version },
        );
        var answer_buf: [16]u8 = undefined;
        const len = terminal_prompt.readLine(&answer_buf) catch 0;
        switch (update_notice.parseChoice(answer_buf[0..len])) {
            .update => if (installOfferedUpdate(init, allocator, found.prefix, state_root)) std.process.exit(0),
            .skip_version => {
                cache.skipped = latest;
                update_notice.writeCache(allocator, state_root, cache);
            },
            .skip => {},
        }
    }
    if (!update_notice.due(found, cache, util_time.nowUnix())) return;
    if (handing_over) update_notice.startCheckOutliving(found, state_root, cache) else update_notice.startCheck(found, state_root, cache);
}

fn installOfferedUpdate(init: std.process.Init, allocator: std.mem.Allocator, prefix: []const u8, state_root: []const u8) bool {
    const update = @import("app/update.zig");
    var stderr_buf: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(init.io, &stderr_buf);
    const outcome = update.run(allocator, init.io, .{ .prefix = prefix, .state_dir = state_root, .environ = init.environ_map }, &stderr_writer.interface) catch |err| {
        stderr_writer.interface.flush() catch {};
        std.debug.print("error: update failed ({s}){s}{s}\n", .{ @errorName(err), if (updateHint(err).len > 0) ": " else "", updateHint(err) });
        return false;
    };
    stderr_writer.interface.flush() catch {};
    if (!outcome.changes()) return false;
    std.debug.print("metacodes is now {s}; run `{s}` again to start it.\n", .{ outcome.to, invokedCommand(allocator) });
    return true;
}

fn updateHint(err: anyerror) []const u8 {
    return switch (err) {
        error.NotAnInstall => "this executable has no install record beside it (etc/metacodes/install.json); install with scripts/install.sh, or `metacodes install --prefix <dir>` from a release unit",
        error.InvalidInstallRecord => "the install record is unreadable; reinstall with scripts/install.sh over the same prefix (its state is kept)",
        error.InvalidUpdateSource => "the install record's update_source is not a valid source; reinstall with scripts/install.sh (or --dev from the checkout) to rewrite it",
        error.PullNotSupported => "--pull is no longer supported: metacodes update installs published releases from CloudBase; to rebuild a checkout, run `git -C <checkout> pull --ff-only` and then `sh <checkout>/scripts/install.sh --dev`",
        error.InvalidVersion => "--version takes a bare published release, X.Y.Z",
        error.InvalidReleaseBase => "--release-base must be an https:// URL (http:// only to a loopback host) without user-info, query or fragment",
        error.UpdateInProgress => "another `metacodes update` of this install is running",
        error.SessionsRunning => "processes still run from this install (above)",
        error.IgnoreRunningUnsupported => "on Windows a file in use cannot be replaced, so every process from the install must exit first",
        error.ServiceDidNotStop => "this install's TinyKG service did not stop; end it (`metacodes kgd`) and rerun",
        error.DowngradeRefused => "pass --allow-downgrade to move the install backwards",
        error.StagedUnitMismatch => "the downloaded release is not what its name says (above); nothing was changed",
        error.InstallFailed => "the installer failed (above); rerun `metacodes update` to finish",
        error.ProcessScanFailed => "cannot list the running processes, so the update cannot tell whether the install is in use",
        error.NoLatestTag => "the release base names no latest release (above): it has no latest.txt, and its /latest does not redirect to a release tag; nothing was changed. Pass --release-base https://github.com/metask-ai/metacodes/releases to update from GitHub Releases",
        error.MalformedLatestManifest => "the release base's latest.txt is not a format=1 manifest of a stable release whose files share one https download root (above); nothing was changed. Pass --release-base https://github.com/metask-ai/metacodes/releases to update from GitHub Releases",
        error.MissingOnMirror => "the release base does not have a file of this release and answered with a page or unreadable text instead (above, with its URL); nothing was changed. Wait for the CDN to catch up, or pass --release-base https://github.com/metask-ai/metacodes/releases",
        error.HttpStatus, error.ConnectFailed, error.TransferFailed => "the release could not be fetched (curl's message above); nothing was changed. Behind a proxy set https_proxy, or pass --release-base https://github.com/metask-ai/metacodes/releases",
        error.DigestMismatch => "a download does not match the release's SHA256SUMS; nothing was changed",
        error.NoCliAsset => "the release has no archive for this platform",
        error.AmbiguousSdk => "the release lists more than one AgentCore SDK for this platform; pass --no-sdk",
        error.MalformedSums, error.DuplicateSum => "the release's SHA256SUMS is malformed; nothing was changed",
        error.CurlUnavailable => "downloads go through curl, as scripts/install.sh's do, and none is on PATH",
        error.InvalidUrl => "curl refused a URL or a redirect to anything but https; nothing was changed",
        error.UnsafeMember, error.UnsupportedMember, error.DuplicateMember, error.NotOneRoot, error.EmptyArchive, error.TooManyMembers, error.TooLarge, error.CorruptArchive => "the release archive is malformed (above); nothing was changed",
        else => "",
    };
}

/// `path` made absolute against the cwd; null (after printing why) on failure.
fn absolutePath(allocator: std.mem.Allocator, path: []const u8) ?[]const u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path) catch null;
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd = platform_fs.getCwd(&cwd_buf) orelse {
        std.debug.print("error: cannot read the current directory to resolve {s}\n", .{path});
        return null;
    };
    return std.fs.path.join(allocator, &.{ cwd, path }) catch null;
}

const bench_moved =
    \\Bench is now its own program, metacodes-bench, and no longer part of metacodes.
    \\Install it with
    \\  python3 -m pip install "git+https://github.com/metask-ai/metacodes-bench.git"
    \\then run metacodes-bench (same actions and options as metacodes bench had).
    \\See https://github.com/metask-ai/metacodes-bench.
    \\
;

fn maybeRunAuthCommand(init: std.process.Init, allocator: std.mem.Allocator, leading: u8) !?u8 {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next(); // 跳过 argv[0](程序名)
    for (0..leading) |_| _ = args.next(); // a leading --state-dir, already applied
    const cmd = args.next() orelse return null;
    const subcommands = [_][]const u8{ "bench", "install", "logout", "login", "mcp", "providers", "terminal-setup", "uninstall", "update" };
    for (subcommands) |name| {
        if (std.mem.eql(u8, cmd, name)) break;
    } else return null;
    if (std.mem.eql(u8, cmd, "install")) return runInstall(&args, allocator, init.io);
    // `update` repairs an install whose state root may be broken, like `doctor`.
    if (std.mem.eql(u8, cmd, "update")) return runUpdate(&args, init, allocator);
    if (std.mem.eql(u8, cmd, "uninstall")) return runUninstall(&args, init, allocator);
    if (std.mem.eql(u8, cmd, "bench")) {
        std.debug.print("{s}", .{bench_moved});
        return 2;
    }
    const state_dir = hostStateRoot() catch return 2;
    const sessions_dir = startup.hostSessionsRoot() catch return 2;
    if (!std.mem.eql(u8, cmd, "login") and !printsOnlyHelp(allocator, init, leading, cmd)) {
        kernel_runtime.start(.{ .state_dir = state_dir, .sessions_dir = sessions_dir, .release_layout = build_options.release_layout }) catch return 2;
    }
    if (std.mem.eql(u8, cmd, "mcp")) return @import("app/mcp_cli.zig").run(&args, allocator, init.io, state_dir, invokedCommand(allocator));
    if (std.mem.eql(u8, cmd, "providers")) return @import("app/providers_cli.zig").run(&args, allocator, init.io, state_dir, invokedCommand(allocator));
    if (std.mem.eql(u8, cmd, "terminal-setup")) return @import("app/terminal_setup/cli.zig").run(&args, allocator, init.io, state_dir);
    if (std.mem.eql(u8, cmd, "logout")) {
        if (args.next()) |extra| {
            if (std.mem.eql(u8, extra, "--provider")) {
                const name = args.next() orelse {
                    std.debug.print("usage: metacodes logout --provider <id>\n", .{});
                    return 2;
                };
                if (args.next()) |more| {
                    std.debug.print("error: unknown logout argument '{s}'\n", .{more});
                    return 2;
                }
                return logoutThroughKernel(allocator, init.io, state_dir, name);
            }
            std.debug.print("error: unknown logout argument '{s}'\n", .{extra});
            return 2;
        }
        return logoutThroughKernel(allocator, init.io, state_dir, "metask");
    }
    if (!std.mem.eql(u8, cmd, "login")) return null;

    var mode: LoginMode = .browser;
    var value: ?[]const u8 = null;
    // `--provider <id>` stores the token against that provider's own OAuth
    // session instead of the Metask credential store, which is what keeps a
    // token for one vendor from ever satisfying another.
    var provider_name: ?[]const u8 = null;
    var open_browser = true;
    // Which grant obtains the first token for a non-Metask provider. Loopback
    // PKCE is the desktop default; a headless or SSH session has no browser to
    // open and no loopback address to be redirected to, so it asks for the
    // device-code flow explicitly.
    var login_method: LoginMethod = .loopback;
    // The registered OAuth client this installation presents. Not a secret,
    // but not something the profile can guess either.
    var client_id: ?[]const u8 = null;
    // The guided API-key setup (`ProviderProfile.api_key_setup`): which key
    // page, a key read from stdin instead of a hidden prompt, and storing it
    // without the check.
    var key_page: ?[]const u8 = null;
    var key_from_stdin = false;
    var check_key = true;
    var reauth = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--key-page")) {
            key_page = args.next() orelse {
                std.debug.print("usage: metacodes login --provider <id> --key-page <page>\n", .{});
                return 2;
            };
            continue;
        } else if (std.mem.eql(u8, arg, "--api-key-stdin")) {
            key_from_stdin = true;
            continue;
        } else if (std.mem.eql(u8, arg, "--no-check")) {
            check_key = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "status") or std.mem.eql(u8, arg, "--status")) {
            mode = .status;
        } else if (std.mem.eql(u8, arg, "--api-key")) {
            mode = .api_key;
            value = args.next() orelse {
                std.debug.print("usage: metacodes login --api-key <key>\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--oauth-token-json")) {
            mode = .oauth_json;
            value = args.next() orelse {
                std.debug.print("usage: metacodes login --oauth-token-json <file>\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--provider")) {
            provider_name = args.next() orelse {
                std.debug.print("usage: metacodes login --provider <id>\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--no-browser")) {
            open_browser = false;
        } else if (std.mem.eql(u8, arg, "--reauth")) {
            reauth = true;
        } else if (std.mem.eql(u8, arg, "--device-code")) {
            login_method = .device_code;
        } else if (std.mem.eql(u8, arg, "--client-id")) {
            client_id = args.next() orelse {
                std.debug.print("usage: metacodes login --provider <id> --client-id <client>\n", .{});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            mode = .help;
        } else {
            // auth 面同样 fail-closed(2026-08-17 复审 #1):`login --api-kye X`
            // 曾静默丢掉 typo 的 flag 和密钥,转进浏览器 OAuth 并无限挂起——
            // 非交互环境下这是最恶劣的失败形态。
            std.debug.print("error: unknown login/logout argument '{s}'\n", .{arg});
            return 2;
        }
    }
    // `--help` is a request for help wherever it appears, not an
    // argument-combination error.
    if (mode == .help) {
        printLoginHelp();
        return 0;
    }
    kernel_runtime.start(.{ .state_dir = state_dir, .release_layout = build_options.release_layout }) catch return 2;

    // `--client-id` and `--device-code` only mean something for a
    // provider-scoped login. Accepting them silently for the Metask flow would
    // run a login the user did not ask for while dropping the argument that
    // says what they wanted — the same fail-closed rule the unknown-argument
    // branch above exists for.
    if (provider_name == null) {
        if (key_page != null or key_from_stdin or !check_key) {
            std.debug.print("error: --key-page, --api-key-stdin and --no-check require --provider <id>\n", .{});
            return 2;
        }
        if (client_id != null) {
            std.debug.print("error: --client-id requires --provider <id>\n", .{});
            return 2;
        }
        if (login_method != .loopback) {
            std.debug.print("error: --device-code requires --provider <id>\n", .{});
            return 2;
        }
    }

    const signs_in_to_metask = mode == .browser and key_page == null and !key_from_stdin and check_key and
        (provider_name == null or providerIsMetask(allocator, provider_name.?));
    if (reauth and !signs_in_to_metask) {
        std.debug.print("error: --reauth goes with the Metask sign-in in the browser or with a code: login --reauth, or login --provider metask --reauth\n", .{});
        return 2;
    }
    if (signs_in_to_metask and !reauth and printedStoredMetaskSignIn(allocator)) return 0;

    if (provider_name) |name| {
        var sign_ins = readSignIns(allocator);
        defer if (sign_ins) |*held| held.deinit();
        const provider: ?SignInProvider = if (sign_ins) |*held| held.find(name) else null;
        // A provider whose own site hands out a key (OpenRouter's key grant)
        // signs in there unless a key is given: in the browser, or with
        // `--device-code` on another device.
        if (mode == .browser and key_page == null and !key_from_stdin and check_key and declaresKeyGrant(provider)) {
            if (client_id != null) {
                std.debug.print("error: that provider signs in without an OAuth client; drop --client-id\n", .{});
                return 2;
            }
            return runProviderKeyGrantLogin(allocator, init.io, state_dir, provider.?, .{
                .open_browser = open_browser,
                .other_device = login_method == .device_code,
            });
        }
        // A provider without an OAuth grant but with a page to create a key on
        // signs in with a pasted key (`ProviderProfile.api_key_setup`).
        if (takesPastedKey(provider, client_id, login_method) or key_page != null or key_from_stdin or !check_key) {
            if (mode == .oauth_json) {
                std.debug.print("error: --oauth-token-json is for providers that sign in with OAuth\n", .{});
                return 2;
            }
            return runProviderKeyLogin(allocator, init.io, state_dir, name, if (sign_ins) |*held| held else null, .{
                .key = if (mode == .api_key) value else null,
                .from_stdin = key_from_stdin,
                .page = key_page,
                .open_browser = open_browser,
                .check = check_key,
            });
        }
        // Metask's control plane uses its JSON device grant by default.  Keep
        // this special case before the generic profile flow: the latter sends
        // form-encoded RFC 8628 requests and would violate the Metask contract.
        if (std.ascii.eqlIgnoreCase(name, "metask") and metaskUsesDeviceFlow(mode)) {
            return runMetaskDeviceLogin(allocator, open_browser);
        }
        switch (mode) {
            // The non-interactive path stays supported: CI and headless
            // recovery need a way in that does not involve a browser or a
            // polling loop, and it is the only path when a token was minted
            // somewhere else entirely.
            .oauth_json => return storeProviderOAuthToken(allocator, name, value.?, client_id),
            .browser => return runProviderOAuthLogin(allocator, name, if (sign_ins) |*held| held else null, .{
                .method = login_method,
                .open_browser = open_browser,
                .client_id = client_id,
            }),
            .help => unreachable,
            .status => {
                std.debug.print("login status is not provider-scoped yet\n", .{});
                return 2;
            },
            .api_key => {
                std.debug.print(
                    "login --provider accepts the interactive flow or --oauth-token-json\n",
                    .{},
                );
                return 2;
            },
        }
    }

    switch (mode) {
        .browser => {
            // A model has to be chosen at a terminal: ask before the browser.
            requireInteractiveLogin() catch |err| {
                std.debug.print("Login setup needs an interactive terminal: {s}\n", .{@errorName(err)});
                return 1;
            };
            if (open_browser and terminal_prompt.sshSession()) {
                std.debug.print("This looks like an SSH session: signing in with a code you confirm on any device. (--no-browser keeps the browser sign-in.)\n", .{});
                return runMetaskDeviceLogin(allocator, false);
            }
            return runMetaskBrowserLogin(allocator, open_browser, reauth);
        },
        .help => unreachable,
        .status => {
            try login_status.print(allocator, state_dir);
            return 0;
        },
        .api_key => {
            const k = std.mem.trim(u8, value.?, " \t\r\n");
            if (k.len == 0) {
                std.debug.print("Refusing to store an empty API key.\n", .{});
                return 2;
            }
            return runMetaskKeyLogin(allocator, k);
        },
        .oauth_json => {
            const body = try readFileArg(allocator, value.?);
            defer {
                std.crypto.secureZero(u8, body);
                allocator.free(body);
            }
            return runMetaskTokenLogin(allocator, body);
        },
    }
}

fn printsOnlyHelp(allocator: std.mem.Allocator, init: std.process.Init, leading: u8, cmd: []const u8) bool {
    var args = argsIter(init);
    defer args.deinit();
    for (0..2 + @as(usize, leading)) |_| _ = args.next();
    var rest: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| rest.append(allocator, arg) catch return false;
    if (std.mem.eql(u8, cmd, "mcp")) return @import("app/mcp_cli.zig").printsOnlyHelp(allocator, rest.items);
    if (std.mem.eql(u8, cmd, "providers")) return @import("app/providers_cli.zig").printsOnlyHelp(rest.items);
    if (std.mem.eql(u8, cmd, "terminal-setup")) return (@import("app/terminal_setup/cli.zig").parse(allocator, rest.items) catch return false) != .run;
    return false;
}

fn printedStoredMetaskSignIn(allocator: std.mem.Allocator) bool {
    if (!kernel_auth.metaskSignedIn(allocator)) return false;
    const command = invokedCommand(allocator);
    std.debug.print("A Metask sign-in is already stored here; `{s} login status` shows what a start uses.\n", .{command});
    std.debug.print("The next start renews its access token with the stored refresh token when it has expired.\n", .{});
    std.debug.print("`{s} login --reauth` signs in again, also when the stored one no longer works: it ends the stored sign-in at Metask and moves other metacodes windows on this machine to the new one. `{s} logout` signs out.\n", .{ command, command });
    return true;
}

fn printLoginHelp() void {
    dumpWrite(
        \\Usage:
        \\  metacodes login
        \\  metacodes login --no-browser
        \\  metacodes login --reauth
        \\  metacodes login status
        \\  metacodes login --oauth-token-json <token-response.json>
        \\  metacodes login --provider <id> [--client-id <client>] [--device-code] [--no-browser]
        \\  metacodes login --provider <id> --oauth-token-json <token-response.json>
        \\  metacodes login --api-key <key>
        \\  metacodes login --provider <id> [--key-page <page>] [--no-browser]
        \\  metacodes login --provider <id> (--api-key <key> | --api-key-stdin) [--key-page <page>] [--no-check]
        \\  metacodes logout
        \\  metacodes logout --provider <id>
        \\
        \\Default login starts a local browser OAuth flow on /auth/metask/callback.
        \\Use --no-browser to print the URL without launching a browser. In an SSH
        \\session, where the browser cannot come back to this machine, it signs in
        \\with the device code instead (--no-browser keeps the browser sign-in, and
        \\prints the ssh -L forward it needs). It waits for the browser 10 minutes
        \\(METACODES_LOGIN_CALLBACK_TIMEOUT_MS; 0 waits without a limit). A browser
        \\on another computer ends on a page that does not load: paste that page's
        \\address at the prompt to finish the sign-in here (also for --provider
        \\sign-ins that wait for a localhost callback).
        \\
        \\`login --provider <id>` signs in to that provider and stores the token
        \\in its own OAuth session, never the Metask credential store. It uses a
        \\loopback-redirect PKCE flow by default; --device-code is the flow for a
        \\headless or SSH session that cannot open a browser. --client-id supplies
        \\the registered OAuth client when the profile declares none.
        \\`login --provider metask` signs in to Metask with a code confirmed on any
        \\device; at a terminal it then asks for the model and reasoning level, as
        \\the browser sign-in does.
        \\
        \\With a Metask sign-in stored, `login` and `login --provider metask` say so
        \\and change nothing. --reauth signs in again: that ends the stored sign-in
        \\at Metask, and other metacodes windows on this machine move to the new
        \\one, also when the stored one no longer works. Without a terminal it is
        \\the same: the command exits 0 and starts no new sign-in.
        \\
        \\A provider that signs in with an API key (the GLM Coding Plan) opens the
        \\page the key is created on, reads the pasted key without showing it,
        \\checks it with a request the provider does not bill, and stores it in
        \\<state root>/keys/<provider>.json (0600). --key-page picks the page
        \\(cn-personal, cn-team, global-personal, global-team), --no-check stores
        \\the key unchecked, and `logout --provider <id>` removes it.
        \\
        \\A provider whose site creates the key (OpenRouter) signs in there: the
        \\browser on this machine, or with --device-code on another device, whose
        \\page shows a code to paste back here (the way over SSH, which is taken
        \\unasked there unless --no-browser keeps the browser). The key is your
        \\own account's and is stored like a pasted one; `logout --provider <id>`
        \\removes it from this machine and names the page where you delete it.
        \\--api-key-stdin stores a key you created yourself instead.
        \\
        \\`login status` says which credential a plain start here uses and why:
        \\the step of the startup order that decides, and what each step holds
        \\(names, paths and expiry; never a key or a token).
        \\
        \\OAuth token JSON must match the token endpoint response:
        \\access_token, refresh_token, token_type=Bearer, expires_in, and for
        \\Metask gateway_url and models_url. It remains the path for recovery.
        \\The Metask sign-in is stored as the Metask session in
        \\<state root>/oauth/metask.json; its model and reasoning level, and a key
        \\from `login --api-key`, in <state root>/auth.json. Both are 0600
        \\(see `metacodes doctor`).
        \\
    );
}

/// What a sign-in says about the Metask session it replaced (#560).
fn printReplacedNote(replaced: auth_sdk.AuthReplaced) void {
    const Note = struct { text: []const u8, warn: bool };
    const note: Note = switch (replaced) {
        .nothing_replaced => return,
        .revoked => .{ .text = "Metask revoked the previous sign-in.", .warn = false },
        .failed => .{ .text = "Metask could not revoke the previous sign-in; it stays valid there until it expires.", .warn = true },
        .timed_out => .{ .text = "Metask did not answer the revocation of the previous sign-in in time; it may stay valid there until it expires.", .warn = true },
        .other_site => .{ .text = "The previous sign-in is from another Metask site, so it was not revoked; it stays valid there until it expires.", .warn = true },
    };
    std.debug.print("{s}{s}\n", .{ if (note.warn) "warning: " else "", note.text });
}

const ModelChoice = struct { model: MetaskModel, effort: ?sign_in.Effort };

/// The model and reasoning level, chosen line by line from `models`.
fn promptModelAndEffort(allocator: std.mem.Allocator, models: []const MetaskModel) !ModelChoice {
    try requireInteractiveLogin();
    if (models.len == 0) return error.NoModels;
    std.debug.print("\nSelect model:\n", .{});
    for (models, 0..) |entry, i| {
        std.debug.print("  {d}. {s}", .{ i + 1, entry.id });
        if (entry.max_input_tokens) |ctx| std.debug.print(" ctx={d}", .{ctx});
        if (entry.max_output_tokens) |out| std.debug.print(" out={d}", .{out});
        std.debug.print("\n", .{});
    }
    const model = models[try promptChoice(allocator, models.len)];
    const choices_buf = sign_in.effortChoices(model);
    const choices = choices_buf.slice();
    if (choices.len == 0) {
        return .{ .model = model, .effort = null };
    }
    if (choices.len == 1) {
        std.debug.print("\nReasoning effort: {s} (the only choice {s} offers)\n", .{ choices[0].label, model.id });
        return .{ .model = model, .effort = choices[0].effort };
    }
    std.debug.print("\nSelect reasoning effort:\n", .{});
    for (choices, 0..) |choice, i| {
        std.debug.print("  {d}. {s}\n", .{ i + 1, choice.label });
    }
    return .{ .model = model, .effort = choices[try promptChoice(allocator, choices.len)].effort };
}

const MetaskBegin = struct {
    method: []const u8,
    open_browser: bool = true,
    timeout_ms: ?u64 = null,
    paste_prompt: bool = false,
    list_models: bool = true,
};

const Wording = struct { prefix: []const u8, suffix: []const u8 = "" };

fn beginMetask(allocator: std.mem.Allocator, request: MetaskBegin, refused: Wording) ?kernel_auth.Login {
    const begun = kernel_auth.Login.begin(allocator, .{
        .provider = "metask",
        .method = request.method,
        .open_browser = request.open_browser,
        .timeout_ms = request.timeout_ms,
        .paste_prompt = request.paste_prompt,
        .progress = false,
        .list_models = request.list_models,
    }) catch |err| {
        std.debug.print("{s}{s}{s}\n", .{ refused.prefix, @errorName(err), refused.suffix });
        return null;
    };
    switch (begun) {
        .started => |login| return login,
        .refused => |refusal| {
            var answer = refusal;
            defer answer.deinit();
            std.debug.print("{s}{s}{s}\n", .{ refused.prefix, answer.diagnostic, refused.suffix });
            return null;
        },
    }
}

fn submitMetask(allocator: std.mem.Allocator, login: kernel_auth.Login, input: []const u8) bool {
    var submitted = login.submit(allocator, input) catch |err| {
        std.debug.print("The sign-in was not stored: {s}\n", .{@errorName(err)});
        return false;
    };
    defer submitted.deinit();
    if (submitted.ok()) return true;
    std.debug.print("The sign-in was not stored: {s}\n", .{submitted.diagnostic});
    return false;
}

fn failureIs(poll: LoginPoll, step: []const u8, failure: []const u8) bool {
    return std.mem.eql(u8, poll.failure_step orelse "", step) and std.mem.eql(u8, poll.failure orelse "", failure);
}

fn printListingFailure(poll: LoginPoll) u8 {
    const failure = poll.failure orelse poll.state;
    if (failureIs(poll, "token_response", "MetaskGatewayMissing") or failureIs(poll, "token_response", "MetaskGatewayNotOrigin")) {
        std.debug.print("The Metask token response names no gateway (gateway_url).\n", .{});
    } else if (failureIs(poll, "token_response", "MissingRefreshToken")) {
        std.debug.print("The sign-in was not stored: {s}\n", .{failure});
    } else if (std.mem.eql(u8, poll.failure_step orelse "", "token_response")) {
        std.debug.print("The Metask token response is not usable: {s}\n", .{failure});
    } else {
        std.debug.print("Signed in, but the models could not be listed ({s}); nothing was stored.\n", .{failure});
    }
    return 1;
}

const CompletionRefusal = struct { @"error": []const u8 = "", step: []const u8 = "" };

const Completion = struct {
    replaced: auth_sdk.AuthReplaced = .nothing_replaced,
    default_forgotten: bool = false,
    default_error: ?[]const u8 = null,
    default_unreadable: bool = false,
};

/// `metacodes login` in the browser or from `--oauth-token-json`, and
/// `metacodes login --provider metask` at a terminal (#527): the model and
/// reasoning level are chosen from the models the sign-in lists; then the
/// sign-in is stored as the Metask session with the choice, a stored `/model`
/// default is forgotten, and a Metask session it replaced revoked (#560).
/// Prints `done` (no full stop), the account it signed in as when the
/// server says, on success.
fn finishMetaskSignIn(allocator: std.mem.Allocator, login: kernel_auth.Login, settled: *const Polled, done: []const u8) u8 {
    const poll = settled.poll;
    if (!poll.is("awaiting_completion")) return printListingFailure(poll);
    const choice = promptModelAndEffort(allocator, poll.models orelse &.{}) catch |err| {
        std.debug.print("Login setup failed: {s}; nothing was stored.\n", .{@errorName(err)});
        return 1;
    };
    const effort_name: ?[]const u8 = if (choice.effort) |effort| effort.name() else null;
    var answer = login.complete(allocator, .{ .model = choice.model.id, .effort = effort_name }) catch |err| {
        std.debug.print("The sign-in was not stored: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer answer.deinit();
    if (!answer.ok()) {
        const refusal = answer.decode(CompletionRefusal) catch CompletionRefusal{ .@"error" = answer.diagnostic };
        if (std.mem.eql(u8, refusal.step, "auth_file_read")) {
            std.debug.print("Signed in, but the model choice was not stored: auth.json could not be read ({s}).\n", .{refusal.@"error"});
        } else if (std.mem.eql(u8, refusal.step, "auth_file_write")) {
            std.debug.print("Signed in, but the model choice was not stored: {s}\n", .{refusal.@"error"});
        } else {
            std.debug.print("The sign-in was not stored: {s}\n", .{refusal.@"error"});
        }
        return 1;
    }
    const completion = answer.decode(Completion) catch Completion{};
    if (choice.effort) |effort| {
        std.debug.print("{s}{s}{s}. Model {s}, reasoning {s}. Secrets were not printed.\n", .{
            done,
            if (poll.account != null) " as " else "",
            poll.account orelse "",
            choice.model.id,
            sign_in.effortLabel(choice.model.effort_vocabulary, effort),
        });
    } else if (sign_in.allowsDefaultEffort(choice.model)) {
        std.debug.print("{s}{s}{s}. Model {s}, reasoning default. Secrets were not printed.\n", .{
            done,
            if (poll.account != null) " as " else "",
            poll.account orelse "",
            choice.model.id,
        });
    } else {
        std.debug.print("{s}{s}{s}. Model {s}. Secrets were not printed.\n", .{
            done,
            if (poll.account != null) " as " else "",
            poll.account orelse "",
            choice.model.id,
        });
    }
    printReplacedNote(completion.replaced);
    if (completion.default_error) |why| {
        std.debug.print("warning: the stored default model could not be {s} ({s}); the next start may use it\n", .{ if (completion.default_unreadable) "read" else "cleared", why });
    } else if (completion.default_forgotten) {
        std.debug.print("Forgot the stored default model: new sessions start on Metask.\n", .{});
    }
    return 0;
}

fn runMetaskBrowserLogin(allocator: std.mem.Allocator, open_browser: bool, reauth: bool) u8 {
    const timeout_ms = terminal_prompt.loginWaitMs();
    const login = beginMetask(allocator, .{
        .method = "browser",
        .open_browser = open_browser,
        .timeout_ms = timeout_ms,
        .paste_prompt = true,
    }, .{ .prefix = "OAuth browser login failed: " }) orelse return 1;
    defer login.release();
    var stdin_paste: terminal_prompt.StdinPaste = .{};
    var watch: LoginWatch = .{ .paste = &stdin_paste };
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("OAuth browser login failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    if (std.mem.eql(u8, settled.poll.failure_step orelse "", "sign_in") or settled.poll.is("cancelled")) {
        const failure = settled.poll.failure orelse settled.poll.state;
        if (std.mem.eql(u8, failure, "CallbackTimedOut")) {
            var wait_buf: [48]u8 = undefined;
            std.debug.print("No answer from the browser in {s}; nothing was stored. Signing in on another computer? Run `metacodes login --provider metask{s}`.\n", .{ terminal_prompt.waitText(&wait_buf, timeout_ms orelse 0), if (reauth) " --reauth" else "" });
            return 1;
        }
        std.debug.print("OAuth browser login failed: {s}\n", .{failure});
        return 1;
    }
    return finishMetaskSignIn(allocator, login, &settled, "Signed in to Metask in the browser");
}

/// `metacodes login --provider metask`: the device code (#499, #527). At a
/// terminal the model and reasoning level are chosen next, as after the
/// browser sign-in, and the sign-in is stored the same way
/// (`finishMetaskSignIn`): without a model a start on it would run the
/// compiled default, which the gateway does not serve. Without a terminal (a
/// script that confirms the code elsewhere) only the session is stored, as
/// before, and the start that uses it names its model.
fn runMetaskDeviceLogin(allocator: std.mem.Allocator, open_browser: bool) u8 {
    const interactive = platform_term.isatty(0) and platform_term.isatty(2);
    const login = beginMetask(allocator, .{ .method = "device_code", .open_browser = open_browser, .list_models = interactive }, .{ .prefix = "error: Metask device login failed (", .suffix = ")" }) orelse return 1;
    defer login.release();
    var watch: LoginWatch = .{ .device_lines = true };
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("error: Metask device login failed ({s})\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    const poll = settled.poll;
    if (std.mem.eql(u8, poll.failure_step orelse "", "sign_in") or poll.is("cancelled")) {
        std.debug.print("error: Metask device login failed ({s})\n", .{poll.failure orelse poll.state});
        return 1;
    }
    if (interactive) {
        return finishMetaskSignIn(allocator, login, &settled, "Signed in to Metask with the device code");
    }
    if (!poll.is("awaiting_completion")) {
        const failure = poll.failure orelse poll.state;
        if (failureIs(poll, "token_response", "MetaskGatewayNotOrigin")) {
            std.debug.print("error: Metask gateway_url must be an http(s) origin (no /v1 path)\n", .{});
        } else if (failureIs(poll, "token_response", "MissingRefreshToken") or failureIs(poll, "token_response", "MetaskGatewayMissing")) {
            std.debug.print("error: Metask token response is missing refresh_token or gateway_url/models_url\n", .{});
        } else if (std.mem.eql(u8, poll.failure_step orelse "", "token_response")) {
            std.debug.print("error: Metask token response malformed ({s})\n", .{failure});
        } else {
            std.debug.print("error: Metask device login failed ({s})\n", .{failure});
        }
        return 1;
    }
    var answer = login.complete(allocator, .{ .model = @as(?[]const u8, null) }) catch |err| {
        std.debug.print("error: could not store the Metask OAuth session ({s})\n", .{@errorName(err)});
        return 2;
    };
    defer answer.deinit();
    if (!answer.ok()) {
        const refusal = answer.decode(CompletionRefusal) catch CompletionRefusal{ .@"error" = answer.diagnostic };
        std.debug.print("error: could not store the Metask OAuth session ({s})\n", .{refusal.@"error"});
        return 2;
    }
    const completion = answer.decode(Completion) catch Completion{};
    std.debug.print("Stored Metask OAuth session. No secret was printed.\n", .{});
    printReplacedNote(completion.replaced);
    std.debug.print("No model was chosen (not at a terminal): start with --model <id>, or choose one with /model.\n", .{});
    return 0;
}

fn runMetaskTokenLogin(allocator: std.mem.Allocator, token_json: []const u8) u8 {
    const login = beginMetask(allocator, .{ .method = "token_response" }, .{ .prefix = "The sign-in was not stored: " }) orelse return 1;
    defer login.release();
    if (!submitMetask(allocator, login, token_json)) return 1;
    var watch: LoginWatch = .{};
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("The sign-in was not stored: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    return finishMetaskSignIn(allocator, login, &settled, "Stored the Metask sign-in from the token response");
}

/// `metacodes login --api-key`: the key's model and reasoning level, from
/// the `/v1/models` its endpoint answers, stored with the key in auth.json.
fn runMetaskKeyLogin(allocator: std.mem.Allocator, key: []const u8) u8 {
    const login = beginMetask(allocator, .{ .method = "api_key" }, .{ .prefix = "Could not read existing credentials: " }) orelse return 1;
    defer login.release();
    var waiting = sign_in.poll(allocator, login) catch |err| {
        std.debug.print("Could not read existing credentials: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer waiting.deinit();
    if (std.mem.eql(u8, waiting.poll.failure_step orelse "", "credentials")) {
        std.debug.print("Could not read existing credentials: {s}\n", .{waiting.poll.failure.?});
        return 1;
    }
    requireInteractiveLogin() catch |err| {
        std.debug.print("Login setup failed after API key import: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (!submitMetask(allocator, login, key)) return 1;
    var watch: LoginWatch = .{};
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("Login setup failed after API key import: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    if (!settled.poll.is("awaiting_completion")) {
        std.debug.print("Login setup failed after API key import: {s}\n", .{settled.poll.failure orelse settled.poll.state});
        return 1;
    }
    const choice = promptModelAndEffort(allocator, settled.poll.models orelse &.{}) catch |err| {
        std.debug.print("Login setup failed after API key import: {s}\n", .{@errorName(err)});
        return 1;
    };
    const effort_name: ?[]const u8 = if (choice.effort) |effort| effort.name() else null;
    var answer = login.complete(allocator, .{ .model = choice.model.id, .effort = effort_name }) catch |err| {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer answer.deinit();
    if (!answer.ok()) {
        const refusal = answer.decode(CompletionRefusal) catch CompletionRefusal{ .@"error" = answer.diagnostic };
        if (std.mem.eql(u8, refusal.step, "auth_file_read")) {
            std.debug.print("Could not read existing credentials: {s}\n", .{refusal.@"error"});
        } else {
            std.debug.print("error: {s}\n", .{refusal.@"error"});
        }
        return 1;
    }
    if (effort_name != null) {
        std.debug.print("Stored Metask API key. Model and reasoning effort were selected. Token value was not printed.\n", .{});
    } else {
        std.debug.print("Stored Metask API key. Model was selected. Token value was not printed.\n", .{});
    }
    return 0;
}

fn readSignIns(gpa: std.mem.Allocator) ?SignIns {
    const held = sign_in.read(gpa) orelse return null;
    printHostNotices(held.notices);
    return held;
}

const LoginMethod = enum { loopback, device_code };

fn declaresKeyGrant(provider: ?SignInProvider) bool {
    const found = provider orelse return false;
    return found.key_grant != null;
}

/// Whether `name` is a provider whose login is a pasted key: it declares a
/// key page and no OAuth grant this login could run, the rule `/login`
/// follows (`prepareFlow`). OpenAI declares a grant but no client to present
/// with it, so it takes a key unless a client is configured for it. Asking
/// for the grant (`--client-id`, `--device-code`) keeps it for a provider
/// that has one, which then says what it lacks.
fn takesPastedKey(provider: ?SignInProvider, client_id: ?[]const u8, method: LoginMethod) bool {
    const found = provider orelse return false;
    if (found.key_setup == null) return false;
    if (!found.oauth) return true;
    if (client_id != null or method != .loopback) return false;
    return !found.offers("browser");
}

const LoginWatch = struct {
    paste: ?*terminal_prompt.StdinPaste = null,
    printed: usize = 0,
    awaiting_verdict: bool = false,
    device_lines: bool = false,
};

fn waitForLogin(gpa: std.mem.Allocator, login: kernel_auth.Login, watch: *LoginWatch) !Polled {
    while (true) {
        var polled = try sign_in.poll(gpa, login);
        const poll = polled.poll;
        if (watch.device_lines) if (poll.user_code) |code| {
            std.debug.print("METASK_VERIFICATION_URI={s}\n", .{poll.verification_uri orelse ""});
            std.debug.print("METASK_USER_CODE={s}\n", .{code});
            watch.device_lines = false;
        };
        if (poll.transcript.len > watch.printed) {
            std.debug.print("{s}", .{poll.transcript[watch.printed..]});
            watch.printed = poll.transcript.len;
        }
        if (watch.awaiting_verdict) if (poll.paste_refusal) |why| {
            std.debug.print("{s}\n", .{terminal_prompt.pasteRefusalText(why)});
            watch.awaiting_verdict = false;
        };
        if (!poll.is("running")) return polled;
        polled.deinit();
        if (poll.accepts_pasted_address) if (watch.paste) |paste| {
            var line_buf: [4096]u8 = undefined;
            if (paste.next(&line_buf)) |line| {
                var submitted = try login.submit(gpa, line);
                submitted.deinit();
                watch.awaiting_verdict = true;
            }
        };
        util_time.sleepMs(50);
    }
}

const KeyGrantRequest = struct {
    open_browser: bool = true,
    /// `--device-code`: the page is opened on another device and shows a
    /// code to paste here.
    other_device: bool = false,
};

/// `metacodes login --provider <id>` for a provider whose site creates a key
/// of the user's own account (OpenRouter): the browser here, or another
/// device and a pasted code. The key ends in the provider's key file, as a
/// pasted one does.
fn runProviderKeyGrantLogin(allocator: std.mem.Allocator, io: std.Io, state_dir: []const u8, provider: SignInProvider, request: KeyGrantRequest) u8 {
    const site = provider.key_grant.?;
    if (provider.key_setup == null) {
        std.debug.print("error: {s} declares no sign-in that creates a key\n", .{provider.label});
        return 2;
    }
    var other_device = request.other_device;
    // Over SSH a loopback redirect lands on this machine, and the browser
    // that would follow it is on another one.
    if (!other_device and request.open_browser and terminal_prompt.sshSession()) {
        std.debug.print("This looks like an SSH session: sign in on another device instead. (--no-browser keeps the browser sign-in.)\n", .{});
        other_device = true;
    }
    const previous = if (provider.key) |key| key.manage_url else null;
    var retry_buf: [160]u8 = undefined;
    const retry = std.fmt.bufPrint(&retry_buf, "`{s} login --provider {s}`", .{ invokedCommand(allocator), provider.id }) catch "the login";

    if (other_device) requireInteractiveLogin() catch {
        std.debug.print("error: no terminal to paste the code into; pass a key you created at {s}/keys with --api-key-stdin\n", .{site.origin});
        return 2;
    };
    const login = switch (kernel_auth.Login.begin(allocator, .{
        .provider = provider.id,
        .method = if (other_device) "device_code" else "browser",
        .open_browser = request.open_browser,
    }) catch |err| {
        std.debug.print("error: the sign-in could not start ({s})\n", .{@errorName(err)});
        return 1;
    }) {
        .started => |started| started,
        .refused => |refusal| {
            var answer = refusal;
            defer answer.deinit();
            std.debug.print("error: the sign-in could not start ({s})\n", .{answer.diagnostic});
            return 1;
        },
    };
    defer login.release();
    var watch: LoginWatch = .{};
    if (other_device) {
        var waiting = sign_in.poll(allocator, login) catch |err| {
            std.debug.print("error: the sign-in could not start ({s})\n", .{@errorName(err)});
            return 1;
        };
        defer waiting.deinit();
        std.debug.print("Open this URL on any device and approve the new API key:\n{s}\n\n", .{waiting.poll.verification_uri orelse ""});
        var code_buf: [key_buffer_len]u8 = undefined;
        defer std.crypto.secureZero(u8, &code_buf);
        var prompt_buf: [160]u8 = undefined;
        const prompt = std.fmt.bufPrint(&prompt_buf, "Paste the code {s} shows (it is not echoed) and press Enter: ", .{provider.label}) catch "Paste the code and press Enter: ";
        const code_len = readSecretLine(prompt, &code_buf) catch |err| {
            std.debug.print("\n", .{});
            if (err == error.Interrupted) {
                std.debug.print("Login interrupted; nothing was stored.\n", .{});
                return 130;
            }
            std.debug.print("error: the code could not be read ({s})\n", .{@errorName(err)});
            return 1;
        };
        std.debug.print("\n", .{});
        if (std.mem.trim(u8, code_buf[0..code_len], " \t\r\n").len == 0) {
            std.debug.print("No code was entered; nothing was stored.\n", .{});
            return 2;
        }
        var submitted = login.submit(allocator, code_buf[0..code_len]) catch |err| {
            std.debug.print("error: the sign-in could not start ({s})\n", .{@errorName(err)});
            return 1;
        };
        defer submitted.deinit();
        if (!submitted.ok()) {
            std.debug.print("error: the sign-in could not start ({s})\n", .{submitted.diagnostic});
            return 1;
        }
    }
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("error: the sign-in could not start ({s})\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    if (settled.poll.is("cancelled")) {
        std.debug.print("Login interrupted; nothing was stored.\n", .{});
        return 130;
    }
    if (!settled.poll.is("succeeded")) {
        var line_buf: [320]u8 = undefined;
        std.debug.print("{s}\n", .{sign_in.keyGrantFailureLine(&line_buf, settled.poll.failure orelse "", provider.label, retry)});
        return 1;
    }

    var after = readSignIns(allocator);
    defer if (after) |*value| value.deinit();
    const stored: ?StoredKey = if (after) |*value| (if (value.find(provider.id)) |found| found.key else null) else null;
    const meta: StoredKey = stored orelse .{};
    std.debug.print("Signed in to {s}", .{provider.label});
    var description_buffer: [512]u8 = undefined;
    var description = std.Io.File.stderr().writerStreaming(io, &description_buffer);
    sign_in.writeKeyDescription(&description.interface, meta) catch {};
    description.interface.flush() catch {};
    std.debug.print("\n", .{});
    sign_in.writeAfterSignIn(&description.interface, provider.label, site.origin, meta, previous, meta.manage_url) catch {};
    description.interface.flush() catch {};
    std.debug.print("The key is stored in {s}.\n", .{if (stored) |key| key.path else "the state root"});
    if (stored != null) key_sign_in.keepOpenRouterListing(allocator, io, state_dir, provider.id);
    _ = key_sign_in.warnShadowed(allocator, state_dir, provider.id);
    std.debug.print("No secret was printed.\n", .{});
    return 0;
}

const key_buffer_len = 512;

const KeyLoginRequest = struct {
    /// `--api-key <key>`.
    key: ?[]const u8 = null,
    /// `--api-key-stdin`: the key is the first line of stdin.
    from_stdin: bool = false,
    /// `--key-page <id>`.
    page: ?[]const u8 = null,
    open_browser: bool = true,
    check: bool = true,
};

/// `metacodes login --provider <id>` for a provider that signs in with an API
/// key: the user picks the plan, the page the key is created on opens, the
/// pasted key is read without echo, checked, and stored in the provider's own
/// key file.
fn runProviderKeyLogin(allocator: std.mem.Allocator, io: std.Io, state_dir: []const u8, name: []const u8, sign_ins: ?*const SignIns, request: KeyLoginRequest) u8 {
    const known = sign_ins orelse {
        std.debug.print("error: the provider registry is unavailable\n", .{});
        return 1;
    };
    const provider = known.find(name) orelse {
        std.debug.print("error: unknown provider '{s}'\n", .{name});
        return 2;
    };
    const setup = provider.key_setup orelse {
        std.debug.print("error: {s} declares no page to create an API key on; set its environment variable instead\n", .{provider.label});
        return 2;
    };
    if (request.key != null and request.from_stdin) {
        std.debug.print("error: pass the key with --api-key or --api-key-stdin, not both\n", .{});
        return 2;
    }
    const interactive = request.key == null and !request.from_stdin;

    var page = if (request.page) |id| setup.page(id) orelse {
        std.debug.print("error: unknown key page '{s}'; {s} has:", .{ id, provider.label });
        for (setup.pages) |candidate| std.debug.print(" {s}", .{candidate.id});
        std.debug.print("\n", .{});
        return 2;
    } else setup.page(setup.default_page.?).?;

    var key_buffer: [key_buffer_len]u8 = undefined;
    var key_len: usize = 0;
    // The whole buffer: a read that fails part way (too long, interrupted)
    // has written bytes past a `key_len` that is still 0.
    defer std.crypto.secureZero(u8, &key_buffer);

    if (interactive) {
        requireInteractiveLogin() catch {
            std.debug.print("error: no terminal to paste the key into; use --api-key-stdin\n", .{});
            return 2;
        };
        if (page.url != null) std.debug.print("Create an API key for {s}.\n", .{provider.label});
        if (setup.note) |note| std.debug.print("{s}\n", .{note});
        if (request.page == null and setup.pages.len > 1) {
            std.debug.print("\nWhich plan is the key for?\n", .{});
            var default_index: usize = 0;
            for (setup.pages, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate.id, page.id)) default_index = i;
                std.debug.print("  {d}. {s}\n", .{ i + 1, candidate.label });
            }
            std.debug.print("Choose [1-{d}] (Enter = {d}): ", .{ setup.pages.len, default_index + 1 });
            var line_buf: [32]u8 = undefined;
            const n = readLine(&line_buf) catch return 1;
            const answer = std.mem.trim(u8, line_buf[0..n], " \t\r\n");
            if (answer.len > 0) {
                const choice = std.fmt.parseInt(usize, answer, 10) catch 0;
                if (choice < 1 or choice > setup.pages.len) {
                    std.debug.print("error: no plan {s}\n", .{answer});
                    return 2;
                }
                page = setup.pages[choice - 1];
            }
        }
        var prompt_buf: [256]u8 = undefined;
        const prompt = if (page.url) |url| prompt: {
            std.debug.print("\nOpen this page and create a key:\n{s}\n\n", .{url});
            if (request.open_browser) sign_in.openKeyPage(allocator, url) catch {};
            break :prompt "Paste the key (it is not shown) and press Enter: ";
        } else
            // A provider the user configured: the key comes from whoever
            // runs it, and there is no page to open.
            std.fmt.bufPrint(&prompt_buf, "Paste the API key for {s} (it is not shown) and press Enter: ", .{provider.label}) catch "Paste the key (it is not shown) and press Enter: ";
        key_len = readSecretLine(prompt, &key_buffer) catch |err| {
            std.debug.print("\n", .{});
            if (err == error.Interrupted) {
                std.debug.print("Login interrupted; nothing was stored.\n", .{});
                return 130;
            }
            std.debug.print("error: the key could not be read ({s})\n", .{@errorName(err)});
            return 1;
        };
        std.debug.print("\n", .{});
    } else if (request.from_stdin) {
        key_len = readLine(&key_buffer) catch {
            std.debug.print("error: the key could not be read from stdin\n", .{});
            return 1;
        };
    } else {
        const given = request.key.?;
        if (given.len > key_buffer.len) {
            std.debug.print("error: that key is longer than any key this login accepts\n", .{});
            return 2;
        }
        @memcpy(key_buffer[0..given.len], given);
        key_len = given.len;
    }

    if (std.mem.trim(u8, key_buffer[0..key_len], " \t\r\n").len == 0) {
        std.debug.print("error: no key was entered; nothing was stored\n", .{});
        return 2;
    }
    const login = switch (kernel_auth.Login.begin(allocator, .{
        .provider = provider.id,
        .method = "api_key",
        .key_page = page.id,
        .check = request.check,
    }) catch |err| {
        std.debug.print("error: the key was not stored: {s}\n", .{@errorName(err)});
        return 1;
    }) {
        .started => |started| started,
        .refused => |refusal| {
            var answer = refusal;
            defer answer.deinit();
            std.debug.print("error: the key was not stored: {s}\n", .{answer.diagnostic});
            return 1;
        },
    };
    defer login.release();
    var submitted = login.submit(allocator, key_buffer[0..key_len]) catch |err| {
        std.debug.print("error: the key was not stored: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer submitted.deinit();
    if (!submitted.ok()) {
        std.debug.print("error: the key was not stored: {s}\n", .{submitted.diagnostic});
        return 1;
    }
    var watch: LoginWatch = .{};
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("error: the key was not stored: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    if (!settled.poll.is("succeeded")) {
        const failure = settled.poll.failure orelse settled.poll.state;
        if (std.mem.eql(u8, failure, "KeyRefused")) {
            std.debug.print(
                "{s} refused this key; nothing was stored. Check that it was copied whole and that it is a key for {s}.\n",
                .{ provider.label, page.label },
            );
        } else if (std.mem.eql(u8, failure, "KeyCheckFailed")) {
            std.debug.print(
                "The key could not be checked (network or provider error); nothing was stored. Retry, or store it unchecked with --no-check.\n",
                .{},
            );
        } else {
            std.debug.print("error: the key was not stored: {s}\n", .{failure});
        }
        return 1;
    }
    // What a provider whose site creates keys (OpenRouter) said about it.
    if (provider.key_grant) |site| {
        var after = readSignIns(allocator);
        defer if (after) |*value| value.deinit();
        const stored: ?StoredKey = if (after) |*value| (if (value.find(provider.id)) |found| found.key else null) else null;
        if (stored) |meta| {
            if (meta.described) {
                std.debug.print("Stored the key for {s}", .{provider.label});
                var description_buffer: [512]u8 = undefined;
                var description = std.Io.File.stderr().writerStreaming(io, &description_buffer);
                sign_in.writeKeyDescription(&description.interface, meta) catch {};
                description.interface.flush() catch {};
                std.debug.print("\n", .{});
                sign_in.writeAfterSignIn(&description.interface, provider.label, site.origin, meta, null, null) catch {};
                description.interface.flush() catch {};
            }
            if (request.check) key_sign_in.keepOpenRouterListing(allocator, io, state_dir, provider.id);
        }
    }
    // A key variable for this provider in the shell or in `.env` is read
    // before the stored key (`credential.resolve`): say so, by name, rather
    // than promise that new sessions use the key just stored.
    if (key_sign_in.warnShadowed(allocator, state_dir, provider.id)) {
        std.debug.print("No key was printed.\n", .{});
        return 0;
    }
    std.debug.print("New sessions on {s} use it (`metacodes --provider {s}`, or pick a {s} model in /model). No key was printed.\n", .{ provider.label, provider.id, provider.label });
    return 0;
}

/// Shared with `metacodes providers add` (`app/terminal_prompt.zig`).
const readSecretLine = terminal_prompt.readSecretLine;
const readLine = terminal_prompt.readLine;

/// `metacodes logout` (#499 part 2): remove both Metask sign-ins — the
/// browser one in auth.json and the device-code one in oauth/metask.json,
/// refresh token and all — and a stored default that is Metask's, and say
/// which were there. A key in `.env` or the shell is not a sign-in: it is
/// named, never removed.
fn logoutThroughKernel(allocator: std.mem.Allocator, io: std.Io, state_dir: []const u8, provider: []const u8) u8 {
    if (std.ascii.eqlIgnoreCase(provider, "metask") and state_dir.len == 0 and std.c.getenv("METACODES_AUTH_FILE") == null and std.c.getenv("METACODES_OAUTH_DIR") == null) {
        std.debug.print("No state root (set HOME or --state-dir); no credentials cleared.\n", .{});
        return 1;
    }
    const gateway_default = if (std.ascii.eqlIgnoreCase(provider, "metask")) startup.metaskGatewayDefault(allocator, io, state_dir) else null;
    var answer = kernel_auth.logout(allocator, provider) catch |err| {
        std.debug.print("Logout failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer answer.deinit();
    if (answer.lacksStateRoot()) {
        std.debug.print("No state root (set HOME or --state-dir); no credentials cleared.\n", .{});
        return 1;
    }
    if (!answer.ok()) {
        std.debug.print("Logout failed: {s}\n", .{answer.diagnostic});
        return 1;
    }
    const result = answer.result.?.value;
    printHostNotices(result.notices);
    return switch (result.outcome) {
        .unknown => @import("app/providers_cli.zig").logoutLeftover(allocator, state_dir, provider),
        .metask => |value| printMetaskLogout(allocator, state_dir, value, gateway_default),
        .provider => |value| printProviderLogout(value),
    };
}

fn printHostNotices(notices: auth_sdk.AuthHostNotices) void {
    if (notices.config_warning) |why| if (!configuration.startup_warning_reported) {
        configuration.startup_warning_reported = true;
        std.debug.print(
            "warning: part of <state root>/config.json did not apply ({s}); " ++
                "run `metacodes --check-providers` for details\n",
            .{why},
        );
    };
    if (notices.shadowed_notice) |notice| if (!configuration.shadowed_notice_reported) {
        configuration.shadowed_notice_reported = true;
        std.debug.print("warning: {s}\n", .{notice});
    };
}

fn printMetaskLogout(allocator: std.mem.Allocator, state_dir: []const u8, result: auth_sdk.AuthMetaskLogout, gateway_default: ?[]const u8) u8 {
    if (result.default_error) |why| std.debug.print("warning: the stored default could not be checked ({s})\n", .{why});
    const key_removed = result.removed.key;
    const session_removed = result.removed.session;
    const auth_file_removed = result.removed.auth_file;
    if (session_removed) std.debug.print("Removed the Metask sign-in and its refresh token ({s}).\n", .{result.session_path});
    printAuthRevocation(result.revocation, "Metask", true);
    if (auth_file_removed) std.debug.print("Removed {s} (an older browser sign-in, a key, or the model choice).\n", .{result.auth_file_path});
    if (key_removed) std.debug.print("Removed the stored key for Metask.\n", .{});
    if (!session_removed and !auth_file_removed and !key_removed) std.debug.print("No Metask sign-in was stored.\n", .{});
    const default_cleared = result.default_cleared or
        (if (gateway_default) |pin| startup.forgetStoredDefault(allocator, state_dir, pin) else false);
    if (default_cleared) std.debug.print("Forgot the default model, which was a Metask one.\n", .{});
    printRemainingMetaskKeys(allocator, state_dir);
    std.debug.print("Logged out. No secret was printed.\n", .{});
    return 0;
}

fn printAuthRevocation(revocation: auth_sdk.AuthRevocation, label: []const u8, metask: bool) void {
    const warning = if (metask) "warning: " else "";
    switch (revocation) {
        .revoked => std.debug.print("{s} revoked it too.\n", .{label}),
        .failed => std.debug.print("{s}{s} could not revoke it; it stays valid there until it expires.\n", .{ warning, label }),
        .timed_out => std.debug.print("{s}{s} did not answer the revocation in time; it may stay valid there until it expires.\n", .{ warning, label }),
        .nothing_stored, .not_offered => {},
    }
}

fn printProviderLogout(result: auth_sdk.AuthProviderLogout) u8 {
    const label = result.label;
    const key_removed = result.removed.key;
    const sign_in_removed = result.removed.sign_in;
    if (sign_in_removed) {
        std.debug.print("Signed out of {s}: removed the sign-in and its refresh token.\n", .{label});
        printAuthRevocation(result.revocation, label, false);
    }
    if (key_removed and result.key_grant) {
        std.debug.print("Removed the {s} key stored on this machine.\n", .{label});
        if (result.key_manage_url) |url| std.debug.print("It still works on {s} until you delete it there: {s}\n", .{ label, url });
    } else if (key_removed) {
        std.debug.print("Removed the stored key for {s}.\n", .{label});
    } else if (!sign_in_removed) {
        std.debug.print("{s} is stored for {s}.\n", .{ sign_in.nothingStoredText(result.accepts.key, result.accepts.sign_in), label });
    }
    return 0;
}

/// A `METASK_API_KEY` that signs a plain start in again, though nothing was
/// stored: in the shell, or in this install's `.env` (names only).
const metask_api_key_env = "METASK_API_KEY";

fn printRemainingMetaskKeys(allocator: std.mem.Allocator, state_dir: []const u8) void {
    if (nonEmptyEnv(metask_api_key_env) != null) {
        std.debug.print("METASK_API_KEY is still set in your shell; a start signs in with it until you unset it.\n", .{});
    }
    var local = state_env_mod.load(allocator, state_dir, .{
        .keys = &.{.{ .name = metask_api_key_env, .provider = "metask" }},
    }) catch return;
    defer local.deinit();
    if (local.get(metask_api_key_env) != null) {
        std.debug.print("METASK_API_KEY is still set in {s}; remove it there to stay signed out.\n", .{local.path});
    }
}

fn requireInteractiveLogin() !void {
    if (!platform_term.isatty(0) or !platform_term.isatty(2)) return error.InteractiveTerminalRequired;
}

fn promptChoice(allocator: std.mem.Allocator, count: usize) !usize {
    _ = allocator;
    while (true) {
        std.debug.print("Choose [1-{d}]: ", .{count});
        var buf: [64]u8 = undefined;
        const n = readLine(&buf) catch return error.InputFailed;
        const s = std.mem.trim(u8, buf[0..n], " \t\r\n");
        if (s.len == 0) return 0;
        const v = std.fmt.parseInt(usize, s, 10) catch {
            std.debug.print("Invalid choice.\n", .{});
            continue;
        };
        if (v >= 1 and v <= count) return v - 1;
        std.debug.print("Choice out of range.\n", .{});
    }
}

fn readFileArg(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = pfs.close(fd);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = pfs.read(fd, buf[0..buf.len]);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..@intCast(n)]);
    }
    return try out.toOwnedSlice(allocator);
}

/// Provider-scoped credential resolution (issue #16).
///
/// Only material the profile declares is eligible: its environment aliases and
/// an explicit `--api-key`. The Metask credential store is deliberately not
/// consulted, which is the whole point — an unrelated vendor key must never be
/// selected merely because it exists.
/// `metacodes login --provider <id> --oauth-token-json <file>`.
///
/// Imports a standard RFC 6749 token response into that provider's own OAuth
/// session. The refresh lifecycle then runs itself: the session refreshes
/// before expiry, performs one exchange no matter how many turns notice at
/// once, and persists a rotated refresh token atomically.
fn storeProviderOAuthToken(
    allocator: std.mem.Allocator,
    provider_name: []const u8,
    path: []const u8,
    explicit_client_id: ?[]const u8,
) u8 {
    const text = readFileArg(allocator, path) catch |err| {
        std.debug.print("error: could not read {s}: {s}\n", .{ path, @errorName(err) });
        return 2;
    };
    defer {
        std.crypto.secureZero(u8, text);
        allocator.free(text);
    }
    var answer = kernel_auth.importTokenResponse(allocator, provider_name, explicit_client_id, text) catch |err| {
        std.debug.print("error: the login could not be stored ({s})\n", .{@errorName(err)});
        return 2;
    };
    defer answer.deinit();
    const parsed = answer.result orelse {
        std.debug.print("error: the login could not be stored ({s})\n", .{answer.diagnostic});
        return 2;
    };
    const result = parsed.value;
    printHostNotices(result.notices);
    switch (result.outcome) {
        .stored => |replaced| {
            std.debug.print("Stored an OAuth login for provider '{s}'. No secret was printed.\n", .{result.provider});
            printReplacedNote(replaced);
            return 0;
        },
        .refused => |refusal| return reportImportRefusal(refusal, result.provider),
    }
}

fn reportImportRefusal(refusal: auth_sdk.AuthImportRefusal, provider: []const u8) u8 {
    switch (refusal.@"error") {
        .UnknownProvider => {
            std.debug.print("error: unknown provider '{s}'\n", .{provider});
            return 2;
        },
        .ProviderHasNoTokenEndpoint => {
            std.debug.print("error: provider '{s}' declares no OAuth token endpoint\n", .{provider});
            return 2;
        },
        .ProviderAcceptsNoOAuthKind => {
            std.debug.print(
                "error: provider '{s}' accepts no OAuth credential kind; " ++
                    "a stored login would never be consulted. Declare one under " ++
                    "credential_kinds (e.g. \"openai_oauth\") for a configured provider.\n",
                .{provider},
            );
            return 2;
        },
        else => return printImportRefusal(refusal.@"error", refusal.cause orelse "unknown"),
    }
}

const ImportRefusal = auth_sdk.AuthImportErrorKind;

fn printImportRefusal(refusal: ImportRefusal, cause: []const u8) u8 {
    switch (refusal) {
        .UnknownProvider, .ProviderHasNoTokenEndpoint, .ProviderAcceptsNoOAuthKind => unreachable,
        .InvalidTokenResponse => {
            std.debug.print("error: the token endpoint did not return a token response ({s})\n", .{cause});
            return 1;
        },
        .MissingRefreshToken => {
            std.debug.print("error: the token response carries no refresh_token; it could never be refreshed\n", .{});
            return 1;
        },
        .MetaskGatewayMissing => {
            std.debug.print("error: the Metask token response must include gateway_url and models_url\n", .{});
            return 1;
        },
        .MetaskGatewayNotOrigin => {
            std.debug.print("error: Metask gateway_url must be an http(s) origin (no /v1 path)\n", .{});
            return 1;
        },
        .StoreOpenFailed => {
            std.debug.print("error: could not open the OAuth store ({s})\n", .{cause});
            return 2;
        },
        .ClientRecordFailed => {
            std.debug.print("error: could not record the OAuth client ({s})\n", .{cause});
            return 2;
        },
        .TokenStoreFailed => {
            std.debug.print("error: could not store the token ({s})\n", .{cause});
            return 2;
        },
    }
}

pub const ProviderLoginOptions = struct {
    method: LoginMethod = .loopback,
    open_browser: bool = true,
    /// Overrides the profile's declared client, and supplies one when the
    /// profile declares none.
    client_id: ?[]const u8 = null,
};

/// `metacodes login --provider <id>` — the interactive path (issue #33).
///
/// Everything downstream of the first token already worked for any provider:
/// refresh, single flight, rotated-refresh persistence, turn-boundary refresh.
/// What was missing was a way to *get* that first token without producing a
/// token response by other means. This runs the RFC 6749 loopback-PKCE grant
/// (or the RFC 8628 device grant for a session with no browser) and then hands
/// the result to exactly the same durable import `--oauth-token-json` uses, so
/// both entry points converge on identical stored state.
fn runProviderOAuthLogin(
    allocator: std.mem.Allocator,
    provider_name: []const u8,
    sign_ins: ?*const SignIns,
    options: ProviderLoginOptions,
) u8 {
    const known = sign_ins orelse return 2;
    const provider = known.find(provider_name) orelse {
        std.debug.print("error: unknown provider '{s}'\n", .{provider_name});
        return 2;
    };
    const login = switch (kernel_auth.Login.begin(allocator, .{
        .provider = provider.id,
        .method = switch (options.method) {
            .loopback => "browser",
            .device_code => "device_code",
        },
        .open_browser = options.open_browser,
        .client_id = options.client_id,
        .paste_prompt = options.method == .loopback,
    }) catch |err| {
        std.debug.print("error: OAuth login failed ({s})\n", .{@errorName(err)});
        return 1;
    }) {
        .started => |started| started,
        .refused => |refusal| {
            var answer = refusal;
            defer answer.deinit();
            std.debug.print("error: OAuth login failed ({s})\n", .{answer.diagnostic});
            return 1;
        },
    };
    defer login.release();
    var stdin_paste: terminal_prompt.StdinPaste = .{};
    var watch: LoginWatch = .{ .paste = &stdin_paste };
    var settled = waitForLogin(allocator, login, &watch) catch |err| {
        std.debug.print("error: OAuth login failed ({s})\n", .{@errorName(err)});
        return 1;
    };
    defer settled.deinit();
    if (!settled.poll.is("succeeded")) return reportOAuthFailure(provider.id, options.method, settled.poll.failure orelse settled.poll.state, settled.poll.failure_cause);
    std.debug.print(
        "Stored an OAuth login for provider '{s}'. No secret was printed.\n",
        .{provider.id},
    );
    return 0;
}

fn reportOAuthFailure(provider: []const u8, method: LoginMethod, failure: []const u8, cause: ?[]const u8) u8 {
    if (std.mem.eql(u8, failure, "FlowUnavailable")) {
        std.debug.print(
            "error: provider '{s}' declares no {s} endpoint; " ++
                "use `metacodes login --provider {s} --oauth-token-json <file>`\n",
            .{
                provider,
                switch (method) {
                    .loopback => "OAuth authorization",
                    .device_code => "device authorization",
                },
                provider,
            },
        );
        return 2;
    }
    if (std.mem.eql(u8, failure, "ClientIdMissing")) {
        std.debug.print(
            "error: provider '{s}' declares no OAuth client id; " ++
                "pass --client-id <client> or set providers.{s}.oauth_client_id " ++
                "in <state root>/config.json\n" ++
                "(a provider defined under custom_providers can declare " ++
                "oauth.client_id instead; every one of these is used for refresh too)\n",
            .{ provider, provider },
        );
        return 2;
    }
    if (std.meta.stringToEnum(auth_sdk.AuthImportErrorKind, failure)) |kind| {
        if (kind != .UnknownProvider) return reportImportRefusal(.{ .@"error" = kind, .cause = cause }, provider);
    }
    std.debug.print("error: OAuth login failed ({s})\n", .{failure});
    return 1;
}

pub fn resolveProviderScopedSecret(
    allocator: std.mem.Allocator,
    config: Config,
    profile_name: []const u8,
) ![]u8 {
    return (try resolveProviderScopedCredential(allocator, config, profile_name)).secret;
}

fn printHelp() void {
    dumpWrite(
        \\metacodes — embeddable agent core and coding CLI
        \\Usage: metacodes [options]
        \\  teamwork run --request-file <file> --approve --budget-usd <cap> [options]
        \\  teamwork status <id> [--json] | teamwork resume <id> --approve
        \\                        Approved SWE loop with required sandbox; teamwork --help for options
        \\  --version             Print version and build identity and exit (--json: one JSON document)
        \\  doctor [--json | --plain] [--strict]
        \\                        Report where ripgrep and TinyKG resolve from and whether they match this build
        \\  terminal-setup [--dry-run | --restore] [--terminal <name>] [--keybindings <file>]
        \\                        Bind Shift+Enter to a newline in Apple Terminal or VS Code (and forks),
        \\                        after a backup; --restore undoes it (terminal-setup --help for more)
        \\  import <claude-code|codex|workbuddy|dsh> <session-file>
        \\                        Copy another agent's saved session into this directory's sessions, to
        \\                        continue with --resume; import --help for where each agent keeps them
        \\  mcp add <name> --url <url> | mcp add <name> -- <command> [<arg>...] | mcp remove <name>
        \\  | mcp list | mcp login <server> [--no-browser] | mcp logout <server>
        \\                        Install an MCP server in config.json (checked on the spot), list each
        \\                        server's state, OAuth login for HTTP ones; mcp --help for more
        \\  providers add <id> --base-url <url> --protocol <wire> [--model <id>]... [--probe] | providers probe <id>
        \\  | providers list | providers remove <id>
        \\                        A model API of your own (a relay, a gateway, a local server), in config.json;
        \\                        providers --help for more
        \\  update [--check] [--version X.Y.Z] [--release-base <url>] [--allow-downgrade]
        \\         [--no-sdk] [--ignore-running] [--json]
        \\                        Bring this install up to date: the latest CloudBase release (a development
        \\                        install is replaced by it; --release-base serves one run)
        \\  uninstall               Remove this install and its own launcher; an outside state root is kept
        \\  -p, --print <prompt>  Headless: run one prompt and exit (no REPL)
        \\  -                     Headless: read prompt from stdin
        \\  --json                Headless: emit NDJSON result event
        \\  --stream-json         Headless: also stream per-event NDJSON lines live (text/tool/usage/turn)
        \\  --web [port]          Serve a web UI (HTTP+SSE) instead of the TUI (default port 7777)
        \\  --web-bind <addr>     --web/serve: IPv4 or IPv6 literal to bind (default 127.0.0.1; env
        \\                        METACODES_WEB_BIND). A non-loopback address needs a token or
        \\                        --web-allow-unauth
        \\  --web-token <token>   --web/serve: require 'Authorization: Bearer <token>' on every route but
        \\                        GET /health (a GET may pass ?token=). Prefer env METACODES_WEB_TOKEN:
        \\                        the flag is visible in ps
        \\  --web-allow-unauth    --web/serve: allow a non-loopback --web-bind without a token
        \\  --resume <id>         Start the REPL in a stored session of this directory (an id or id prefix, as
        \\                        /resume takes; an interactive exit prints the command for the current one)
        \\  --resume-response <j> Resume a suspended session with a late tool response (@file to read from a file)
        \\  --model <model>       Model (default: claude-sonnet-4-20250514)
        \\  --model-display-name <name>  Stable actor-visible model identity
        \\  --reasoning-effort <e> none|minimal|low|medium|high|xhigh (alias: max, the Anthropic-route name of the top level)
        \\  --temperature <f>    Override sampling temperature (dialect-gated fields)
        \\  --top-p <f>          Override nucleus sampling top_p
        \\  --prompt-cache-key <k>  Kimi K2.6 cache hint (gated by dialect capability)
        \\  --parallel-tool-calls <bool>  Mistral explicit parallel tools (dialect-gated)
        \\  --response-format <json_object|json_schema>  Structured output (dialect-gated)
        \\  --api-key <key>       API key (overrides stored credentials by default)
        \\  --permission <mode>   default | acceptEdits | auto | dontAsk | bypassPermissions
        \\  --settings <path>     Extra settings JSON (CLI layer)
        \\  --allowedTools <list> Comma-separated allow rules, e.g. "Bash(git *),Read"
        \\  --disallowedTools <l> Comma-separated deny rules
        \\  --preview             Enable every preview feature: execute_code, teamwork, comment_guard, background_watchdog, monitor_events
        \\  --no-preview          Disable every preview feature, overriding config.json
        \\  --preview=<list>      Enable the listed preview features, e.g. --preview=execute_code,teamwork
        \\  --no-preview=<list>   Disable the listed preview features
        \\  --verification-checkpoint  Enable the experimental post-test checkpoint
        \\  --verification-final-gate  Enforce the session-end verification obligation
        \\  --verification-final-observe  Record (not enforce) the session-end verification obligation
        \\  --requirement-ledger  Enforce the requirement-ledger closure obligation
        \\  --requirement-ledger-observe  Record (not enforce) the requirement ledger
        \\  --delivery-cadence    Nudge a run that keeps exploring without writing any deliverable
        \\  --delivery-cadence-observe  Record (not enforce) the delivery-cadence obligation
        \\  --delivery-cadence-thresholds <a>,<b>  Exploration-call counts for the two nudges (default 40,80)
        \\  --host-check <cmd>    Check command the host runs itself for the check gate (pinned for the process)
        \\  --check-gate          After the model changes files and stops, run --host-check; continue on a clean failure
        \\  --check-gate-observe  Run --host-check at the same points and only record the verdict
        \\  --check-gate-max <n>  Continuations the check gate may grant per run (1..8, default 3)
        \\  --harnessmm / --no-harnessmm  Preview: guarded decision reuse and callback certificates (default off)
        \\  --rsi / --no-rsi     Preview: evolved skills and learned routers (default off)
        \\  --rsi-policy <file>  Frozen RSI policy (doc/SKILL_RSI_PROTOCOL.md)
        \\  --learning-turn       After a grounded host verdict, let the model record conditioned lessons
        \\                        for the next attempt (needs --check-gate[-observe], or in print mode
        \\                        METACODES_HOST_CHECK under METACODES_SELF_EVOLUTION with METACODES_TASK_HINT)
        \\  --learning-turn-observe  Only record whether a learning turn would have run
        \\  --verifier            After the pinned check passes, let an isolated read-only verifier audit
        \\                        the work against the task statement; a reproduced FAIL continues the run
        \\                        (needs --check-gate[-observe], or in print mode the self-evolution host check)
        \\  --verifier-observe    Run the isolated verifier at the same points and only record its verdict
        \\  --verifier-model <m>  Model or tier (low/mid/high) for the verifier (default: the session model)
        \\  --test-integrity      When the model stops with tests that existed before the run rewritten,
        \\                        deleted or disabled, ask once to restore them or quote the request
        \\  --test-integrity-observe  Only record and report changes to tests that existed before the run
        \\  --stall-gate          Stop a run whose tool rounds keep returning nothing new (default in
        \\                        the REPL and web sessions; off in print mode unless given)
        \\  --stall-gate-observe  Only record where the stall gate would have stopped the run
        \\  --no-stall-gate       Never stop a run for returning nothing new
        \\  --no-progress-updates  Do not ask the model for a progress note after silent tool rounds
        \\  --progress-updates-observe  Record (not enforce) the progress-update obligation
        \\  --max-tokens <n>      Override max output tokens per request
        \\  --session <id>        Explicit session id (resume a suspended session directory)
        \\  --suspendable         Headless: suspend on UI tools (write suspend.json) instead of failing
        \\  --image <path>        Headless: attach an image (png/jpg/jpeg/gif/webp; verified by file signature) to the prompt (repeatable, order kept)
        \\  --dump-prompt         Print the assembled system prompt and exit
        \\  --sections            With --dump-prompt: list the named prompt sections (id, order, class, digest)
        \\  --dump-plugins        Print the immutable plugin inventory JSON and exit
        \\  serve [port]          Daemon mode (HTTP; default port 7777; GET /health is an unauthenticated
        \\                        liveness probe; --web-bind/--web-token apply here too)
        \\  --sessions <n>        Daemon: multi-session mode (sessions under /s/<id>/, created and destroyed
        \\                        over POST /sessions/create and /sessions/<id>/destroy); n sessions (0 or
        \\                        more) are built at startup
        \\  --max-sessions <m>    Daemon: cap on live sessions in multi-session mode (default 32); a create
        \\                        beyond it is refused with 429
        \\  --uds <path>          Daemon: additional UDS+NDJSON binding (implies multi-session mode)
        \\  --add-dir <path>      Extra read/write directory (repeatable)
        \\  --plugin-dir <path>   Enable a manifest-based data plugin package (repeatable)
        \\  --process-plugin-dir <path>  Enable a pinned executable plugin package (repeatable)
        \\  --answers-file <path> Preset answers for permission .ask / AskUserQuestion (non-tty)
        \\  --base-url <url>      Override API endpoint (must end with /v1/messages)
        \\  --provider <id>       Provider profile id or alias (metask | openai | gemini | zai-coding-plan)
        \\  --channel <id>        Channel within the provider (e.g. cn-anthropic, global-openai)
        \\  --offer <offer-id>    Pin one exact model route (offer-...); see --provider output
        \\  --preset <name>       Use a preset from config.json "presets" (env METACODES_PRESET); --provider/--offer
        \\                        set it aside, --model/--channel/--reasoning-effort replace its field for this run
        \\  --check-providers     Validate provider configuration and list every route, then exit (no network)
        \\  --openai-protocol <p> OpenAI wire protocol: chat_completions (default; alias "chat") | responses (env METACODES_OPENAI_PROTOCOL)
        \\  --auth-precedence <p> api-key-first | oauth-first
        \\  --record <dir>        Record requests + SSE responses to dir (cassette)
        \\  --state-dir <dir>     State root for config, credentials, KG store, MCP config (leading
        \\                        argument to also apply to subcommands; else METACODES_HOME,
        \\                        <prefix>/etc/metacodes/install.json, ~/.metacodes)
        \\  --sessions-dir <dir>  Root directory for saved sessions (transcripts, locks, journals,
        \\                        spans, artifacts; else METACODES_SESSIONS_DIR, or the state root)
        \\  --no-theme            Disable colors
        \\  --zig-tui             Keep the built-in terminal interface instead of metacodes-tui beside this
        \\                        executable (env METACODES_TUI=zig); arguments metacodes-tui does not take
        \\                        start the built-in one as well
        \\  --verbose             Verbose output
        \\  --lsp                 Enable language server integration (default; overrides an earlier --no-lsp)
        \\  --no-lsp              Disable language server integration (Edit/Write diagnostics, CodeMap,
        \\                        FindSymbol, Read outline). Servers are only started for a language
        \\                        whose server is installed, inside a git project with a build marker.
        \\  --agent-teams         Enable teams/teammates (TeamCreate/SendMessage; delegate to parallel teammate agents)
        \\  --teammate-mode <m>   Teammate isolation: "process" gives each teammate its own git worktree (in the REPL a
        \\                        member session; headless -p starts a separate process) or "thread" (default, shared directory)
        \\  -h, --help            This help
        \\
    );
}

test "basic" {
    try std.testing.expect(true);
}

test "update names the installer that rewrites an invalid update source, without a release base to record" {
    const hint = updateHint(error.InvalidUpdateSource);
    try std.testing.expect(std.mem.indexOf(u8, hint, "scripts/install.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, hint, "--release-base") == null);
}

test "Metask login dispatch uses JSON device flow except token import" {
    try std.testing.expect(metaskUsesDeviceFlow(.browser));
    try std.testing.expect(!metaskUsesDeviceFlow(.help));
    try std.testing.expect(!metaskUsesDeviceFlow(.status));
    try std.testing.expect(!metaskUsesDeviceFlow(.api_key));
    try std.testing.expect(!metaskUsesDeviceFlow(.oauth_json));
}

test "install names the next step while the state root has neither a sign-in nor a .env (#484)" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try writeInstallNextStep(&out.writer, root, "metacodes-dev");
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
        try writeInstallNextStep(&quiet.writer, root, "metacodes");
        try std.testing.expectEqualStrings("", quiet.written());
        try tmp.dir.deleteFile(std.testing.io, name);
    }
}

test "--resume takes a session id for the REPL and fails closed without one or beside another mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = parseArgsForTest(&[_][*:0]const u8{ "metacodes", "--resume", "000001a16627", "--model", "m" }, a);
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
        const config = parseArgsForTest(argv, a);
        try std.testing.expectEqualStrings("missing session id for --resume", config.parse_error.?);
    }

    const Conflict = struct { argv: []const [*:0]const u8, flag: []const u8 };
    const conflicts = [_]Conflict{
        .{ .argv = &.{ "metacodes", "--resume", "x", "-p", "hi" }, .flag = "-p/--print or -" },
        .{ .argv = &.{ "metacodes", "--web", "--resume", "x" }, .flag = "--web" },
        .{ .argv = &.{ "metacodes", "serve", "--resume", "x" }, .flag = "serve" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--resume-response", "{}" }, .flag = "--resume-response" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--session", "y" }, .flag = "--session" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--agent-name", "w" }, .flag = "--teammate" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--dump-prompt" }, .flag = "--dump-prompt" },
        .{ .argv = &.{ "metacodes", "--resume", "x", "--dump-plugins" }, .flag = "--dump-plugins" },
    };
    for (conflicts) |c| {
        const config = parseArgsForTest(c.argv, a);
        const expected = try std.fmt.allocPrint(a, "--resume opens the interactive REPL and cannot be combined with {s}", .{c.flag});
        try std.testing.expectEqualStrings(expected, config.parse_error.?);
    }
}

test {
    _ = &@import("repl/teamwork.zig");
    _ = &@import("repl/teamwork_board.zig");
    _ = &@import("app/install.zig");
    _ = &@import("app/release_source.zig");
    _ = &@import("app/unit_archive.zig");
    _ = &@import("app/release_fetch.zig");
    _ = &@import("app/update.zig");
    _ = &@import("app/uninstall.zig");
    _ = &@import("app/update_notice.zig");
    _ = &@import("repl/feedback_flow.zig");
    _ = &@import("app/terminal_setup/jsonc.zig");
    _ = &@import("app/terminal_setup/files.zig");
    _ = &@import("app/terminal_setup/vscode.zig");
    _ = &@import("app/terminal_setup/apple_terminal.zig");
    _ = &@import("app/terminal_setup/newline.zig");
    _ = &@import("app/terminal_setup/offer.zig");
    _ = &@import("app/terminal_setup/plist_xml.zig");
    _ = &@import("app/terminal_setup/setup.zig");
    _ = &@import("app/terminal_setup/cli.zig");
    _ = &@import("app/terminal_setup/apple_live.zig");
    _ = &@import("session_service.zig");
    _ = &@import("kernel_runtime.zig");
    _ = &@import("abi_session.zig");
    _ = &@import("wire_line.zig");
    _ = &@import("web/abi_host.zig");
    _ = &@import("kernel_auth.zig");
    _ = &@import("runner_forward.zig");
    _ = &@import("tui_handoff.zig");
    _ = &@import("host_shutdown.zig");
    _ = &@import("permission_names.zig");
    _ = &@import("repl/loop.zig");
    _ = &@import("repl/replay.zig");
    _ = &@import("repl/input.zig");
    _ = &@import("repl/model_command.zig");
    _ = &@import("repl/model_picker_view.zig");
    _ = &@import("repl/picker_host.zig");
    _ = &@import("repl/msg_queue.zig");
    _ = &@import("repl/history.zig");
    _ = &@import("repl/user_echo.zig");
    _ = &@import("repl/cmd_output.zig");
    _ = &@import("repl/dialogs.zig");
    _ = &@import("repl/tui/dialog/pane.zig");
    _ = &@import("repl/multiline.zig");
    _ = &@import("repl/render.zig");
    _ = &@import("repl/complete.zig");
    _ = &@import("repl/paste.zig");
    _ = &@import("repl/transcript_viewer.zig");
    _ = &@import("repl/tui/ansi.zig");
    _ = &@import("repl/tui/term.zig");
    _ = &@import("repl/tui/overlay.zig");
    _ = &@import("repl/tui/screen_mirror.zig");
    _ = &@import("repl/tui/zero_width.zig");
    _ = &@import("repl/tui/copy_select.zig");
    _ = &@import("repl/tui/theme.zig");
    _ = &@import("repl/tui/bg_probe.zig");
    _ = &@import("repl/tui/splash.zig");
    _ = &@import("repl/tui/splash_player.zig");
    _ = &@import("repl/tui/layout.zig");
    _ = &@import("repl/tui/test_capture.zig");
    _ = &@import("repl/tui/render_region.zig");
    _ = &@import("repl/tui/resize_wake.zig");
    _ = &@import("repl/tui/tui_backend.zig");
    _ = &@import("repl/tui/ui_state.zig");
    _ = &@import("repl/tui/ui.zig");
    _ = &@import("repl/tui/event.zig");
    _ = &@import("repl/tui/dialog/permission.zig");
    _ = &@import("repl/tui/widget/tool_card.zig");
    _ = &@import("repl/tui/widget/agent_tree.zig");
    _ = &@import("repl/tui/widget/thinking.zig");
    _ = &@import("repl/tui/widget/pager.zig");
    _ = &@import("repl/tui/config.zig");
    _ = &@import("app/mcp_cli.zig");
    _ = &@import("app/terminal_prompt.zig");
    _ = &@import("app/providers_cli.zig");
    _ = &@import("web/backend.zig");
    _ = &@import("web/server.zig");
    _ = &@import("web/session.zig");
    _ = &@import("web/submission.zig");
    _ = &@import("daemon/registry.zig"); // U10:否则其 test 被 lazy analysis 跳过(Linus 抓的"测试从不跑")
    _ = &@import("daemon/app_driver.zig"); // U10-D:强制编译分析(否则死代码藏编译错)
    _ = &@import("daemon/serve.zig"); // U10-D
    _ = &@import("daemon/serve_multi.zig"); // U10-C:强制编译分析(否则死代码藏编译错)
    _ = &@import("daemon/uds.zig"); // U10-B:UDS+NDJSON 绑定
}
