const std = @import("std");
const builtin = @import("builtin");
const types = @import("metacodes-internal").types;
const platform_term = @import("metacodes-internal").platform.terminal;
const auth = @import("metacodes-internal").core.auth;
const check_gate = @import("metacodes-internal").core.check_gate;
const session_id = @import("metacodes-internal").core.session_id;
const pfs = @import("metacodes-internal").platform.fs;
const platform_net = @import("metacodes-internal").platform.net;
const web_surface = @import("web_surface.zig");

pub const Config = types.Config;

const argsIter = @import("metacodes-base").app.startup.argsIter;

pub const HelpKind = enum {
    short,
    all,
};

pub const HelpPrinters = struct {
    short: *const fn () void,
    all: *const fn () void,

    pub fn print(self: HelpPrinters, kind: HelpKind) void {
        switch (kind) {
            .short => self.short(),
            .all => self.all(),
        }
    }
};

/// 测试钩子:暴露 parseArgs 给 L2(base_url_flag_test 等)。
/// 传入 argv(含 argv[0] 占位),返回解析后的 Config。
/// 注意:不要传 --help(会 std.process.exit 杀测试)。
pub fn parseArgsForTest(argv: []const [*:0]const u8, allocator: std.mem.Allocator, print_help: *const fn () void) types.Config {
    return parseArgsForTestWithStdin(argv, allocator, print_help, null);
}

pub fn parseArgsForTestWithStdin(
    argv: []const [*:0]const u8,
    allocator: std.mem.Allocator,
    print_help: *const fn () void,
    stdin_override: ?[]const u8,
) types.Config {
    var config = types.Config{ .managed_settings_path = "" };
    const help: HelpPrinters = .{ .short = print_help, .all = print_help };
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
        parseArgsIntoWithStdin(&config, &args, allocator, help, stdin_override);
    } else {
        var args = std.process.Args.iterate(.{ .vector = argv });
        parseArgsIntoWithStdin(&config, &args, allocator, help, stdin_override);
    }
    return config;
}

pub fn parseArgs(init: std.process.Init, allocator: std.mem.Allocator, help: HelpPrinters) types.Config {
    var config = types.Config{};
    var args = argsIter(init);
    defer args.deinit();
    parseArgsIntoWithStdin(&config, &args, allocator, help, null);
    return config;
}

pub const MAX_TIMEOUT_SECONDS: u64 = 365 * 24 * 3600;

pub const TimeoutParseError = error{
    Invalid,
    Zero,
    TooLarge,
};

pub fn parseTimeoutSeconds(value: []const u8) TimeoutParseError!u64 {
    if (!isAllDigits(value)) return error.Invalid;
    const seconds = std.fmt.parseInt(u64, value, 10) catch |err| switch (err) {
        error.Overflow => return error.TooLarge,
        error.InvalidCharacter => return error.Invalid,
    };
    if (seconds == 0) return error.Zero;
    if (seconds > MAX_TIMEOUT_SECONDS) return error.TooLarge;
    const ns = std.math.mul(u64, seconds, std.time.ns_per_s) catch return error.TooLarge;
    if (ns > std.math.maxInt(i64)) return error.TooLarge;
    _ = std.math.mul(u64, seconds, std.time.ms_per_s) catch return error.TooLarge;
    return seconds;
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

const terminal_refused_flags = [_][]const u8{
    "--prompt-cache-key",
    "--parallel-tool-calls",
    "--response-format",
    "--plugin-dir",
    "--session",
    "--record",
    "--agent-teams",
    "--teammate-mode",
    "--harnessmm",
    "--no-harnessmm",
    "--rsi",
    "--no-rsi",
    "--rsi-policy",
    "--delivery-cadence",
    "--delivery-cadence-observe",
    "--delivery-cadence-thresholds",
    "--no-progress-updates",
    "--progress-updates-observe",
    "--host-check",
    "--check-gate",
    "--check-gate-observe",
    "--check-gate-max",
    "--learning-turn",
    "--learning-turn-observe",
    "--verifier",
    "--verifier-observe",
    "--verifier-model",
    "--test-integrity",
    "--test-integrity-observe",
};

const teammate_only_flags = [_][]const u8{
    "--team-name",
    "--parent-session-id",
    "--teammate-lease-id",
    "--teammate-cwd",
};

const print_deferrable_flags = [_][]const u8{
    "--timeout",
    "--json",
    "--stream-json",
    "--model",
    "--model-display-name",
    "--reasoning-effort",
    "--thinking",
    "--temperature",
    "--top-p",
    "--prompt-cache-key",
    "--parallel-tool-calls",
    "--response-format",
    "--api-key",
    "--permission",
    "--permission-mode",
    "--settings",
    "--allowedTools",
    "--allowed-tools",
    "--disallowedTools",
    "--disallowed-tools",
    "--preview",
    "--no-preview",
    "--verification-checkpoint",
    "--verification-final-gate",
    "--verification-final-observe",
    "--requirement-ledger",
    "--requirement-ledger-observe",
    "--delivery-cadence",
    "--delivery-cadence-observe",
    "--no-progress-updates",
    "--progress-updates-observe",
    "--host-check",
    "--check-gate",
    "--check-gate-observe",
    "--learning-turn",
    "--harnessmm",
    "--no-harnessmm",
    "--rsi",
    "--no-rsi",
    "--rsi-policy",
    "--learning-turn-observe",
    "--verifier",
    "--verifier-observe",
    "--verifier-model",
    "--test-integrity",
    "--test-integrity-observe",
    "--stall-gate",
    "--stall-gate-observe",
    "--no-stall-gate",
    "--check-gate-max",
    "--delivery-cadence-thresholds",
    "--add-dir",
    "--image",
    "--plugin-dir",
    "--process-plugin-dir",
    "--answers-file",
    "--base-url",
    "--provider",
    "--channel",
    "--offer",
    "--preset",
    "--openai-protocol",
    "--auth-precedence",
    "--record",
    "--state-dir",
    "--sessions-dir",
    "--max-tokens",
    "--no-theme",
    "--verbose",
    "--lsp",
    "--no-lsp",
    "--agent-teams",
    "--teammate-mode",
    "--session",
    "--suspendable",
    "--resume",
};

fn isKnownFlagAfterPrint(arg: []const u8) bool {
    if (std.mem.eql(u8, arg, "--")) return true;
    if (listed(&print_deferrable_flags, arg) != null) return true;
    return std.mem.startsWith(u8, arg, "--timeout=") or
        std.mem.startsWith(u8, arg, "--preview=") or
        std.mem.startsWith(u8, arg, "--no-preview=") or
        std.mem.startsWith(u8, arg, "--state-dir=") or
        std.mem.startsWith(u8, arg, "--sessions-dir=") or
        std.mem.startsWith(u8, arg, "--resume=");
}

fn looksLikeOptionFlag(arg: []const u8) bool {
    if (std.mem.startsWith(u8, arg, "--")) {
        return arg.len > 2 and std.ascii.isAlphabetic(arg[2]) and std.mem.indexOfAny(u8, arg, " \t\r\n") == null;
    }
    return arg.len >= 2 and arg[0] == '-' and std.ascii.isAlphabetic(arg[1]) and std.mem.indexOfAny(u8, arg, " \t\r\n") == null;
}

fn listed(comptime flags: []const []const u8, arg: []const u8) ?[]const u8 {
    inline for (flags) |flag| {
        if (std.mem.eql(u8, arg, flag)) return flag;
    }
    return null;
}

fn nextArg(args: *std.process.Args.Iterator, peeked: *?[:0]const u8) ?[:0]const u8 {
    if (peeked.*) |arg| {
        peeked.* = null;
        return arg;
    }
    return args.next();
}

fn peekArg(args: *std.process.Args.Iterator, peeked: *?[:0]const u8) ?[:0]const u8 {
    if (peeked.* == null) peeked.* = args.next();
    return peeked.*;
}

fn parseArgsIntoWithStdin(
    config: *types.Config,
    args: *std.process.Args.Iterator,
    allocator: std.mem.Allocator,
    help: HelpPrinters,
    stdin_override: ?[]const u8,
) void {
    // argv[0] 是程序名,显式消费。旧实现靠"未匹配即忽略"让它混过循环——
    // 那个静默 else 同时也吞掉了所有拼错的 flag(评估 treatment 参数
    // 拼错 → 无声降级),所以这里改为显式跳过 + 尾部 fail-closed。
    var peeked: ?[:0]const u8 = null;
    _ = nextArg(args, &peeked);
    var lsp_flag: ?[]const u8 = null;
    var print_flag: ?[]const u8 = null;
    var terminal_refused: ?[]const u8 = null;
    var teammate_only: ?[]const u8 = null;
    while (nextArg(args, &peeked)) |arg| {
        if (terminal_refused == null) terminal_refused = listed(&terminal_refused_flags, arg);
        if (teammate_only == null) teammate_only = listed(&teammate_only_flags, arg);
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            help.print(.short);
            platform_term.exitProcess(0);
        } else if (std.mem.eql(u8, arg, "--help-all")) {
            help.print(.all);
            platform_term.exitProcess(0);
        } else if (std.mem.eql(u8, arg, "--version")) {
            config.show_version = true;
        } else if (std.mem.eql(u8, arg, "--model")) {
            const m = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --model", .{});
                return;
            };
            config.model = allocator.dupe(u8, m) catch m;
            config.model_explicit = true;
        } else if (std.mem.eql(u8, arg, "--model-display-name")) {
            const name = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --model-display-name", .{});
                return;
            };
            config.model_display_name = allocator.dupe(u8, name) catch name;
        } else if (std.mem.eql(u8, arg, "--reasoning-effort") or std.mem.eql(u8, arg, "--thinking")) {
            // 值域 fail-closed:拼错的档位静默落自适应 = 评估 treatment 无声降级。
            const e = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.reasoning_effort = types.ReasoningEffort.parse(e) orelse {
                setParseError(config, allocator, "invalid value '{s}' for {s}", .{ e, arg });
                return;
            };
        } else if (std.mem.eql(u8, arg, "--temperature")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --temperature", .{});
                return;
            };
            config.temperature = std.fmt.parseFloat(f32, s) catch {
                setParseError(config, allocator, "invalid value '{s}' for --temperature", .{s});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--top-p")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --top-p", .{});
                return;
            };
            config.top_p = std.fmt.parseFloat(f32, s) catch {
                setParseError(config, allocator, "invalid value '{s}' for --top-p", .{s});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--prompt-cache-key")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --prompt-cache-key", .{});
                return;
            };
            config.prompt_cache_key = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--parallel-tool-calls")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --parallel-tool-calls", .{});
                return;
            };
            if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "1")) {
                config.parallel_tool_calls = true;
            } else if (std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "0")) {
                config.parallel_tool_calls = false;
            } else {
                setParseError(config, allocator, "invalid value '{s}' for --parallel-tool-calls (true|false|1|0)", .{s});
                return;
            }
        } else if (std.mem.eql(u8, arg, "--response-format")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --response-format", .{});
                return;
            };
            if (std.mem.eql(u8, s, "json_object") or std.mem.eql(u8, s, "json_schema")) {
                config.response_format = allocator.dupe(u8, s) catch s;
            } else {
                setParseError(config, allocator, "invalid value '{s}' for --response-format (json_object|json_schema)", .{s});
                return;
            }
        } else if (std.mem.eql(u8, arg, "--api-key")) {
            const k = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --api-key", .{});
                return;
            };
            config.api_key = allocator.dupe(u8, k) catch k;
        } else if (std.mem.eql(u8, arg, "--permission") or std.mem.eql(u8, arg, "--permission-mode")) {
            // 词表外的 mode 曾静默落 .default(最严档)——评估 harness 传
            // bypassPermissions 拼错时,付费 arm 会在错误权限档下跑完全程。
            const m = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.permission_mode = @import("metacodes-internal").permission.mode.parseStrict(m) orelse {
                setParseError(config, allocator, "invalid permission mode '{s}'", .{m});
                return;
            };
            config.permission_mode_explicit = true;
        } else if (std.mem.eql(u8, arg, "--settings")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --settings", .{});
                return;
            };
            config.settings_path = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--allowedTools") or std.mem.eql(u8, arg, "--allowed-tools")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.allowed_tools = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--disallowedTools") or std.mem.eql(u8, arg, "--disallowed-tools")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.disallowed_tools = allocator.dupe(u8, s) catch s;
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
            const s = nextArg(args, &peeked) orelse {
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
            const path = nextArg(args, &peeked) orelse {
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
            const s = nextArg(args, &peeked) orelse {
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
            const s = nextArg(args, &peeked) orelse {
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
            const s = nextArg(args, &peeked) orelse {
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
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --add-dir", .{});
                return;
            };
            config.add_dirs = appendNulList(allocator, config.add_dirs, s);
        } else if (std.mem.eql(u8, arg, "--image")) {
            // headless 多模态输入(issue #10):可重复,顺序保留。路径在 headless.run
            // 读取校验(MIME 白名单/大小上限),这里只收集。
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --image", .{});
                return;
            };
            config.images = appendNulList(allocator, config.images, s);
        } else if (std.mem.eql(u8, arg, "--plugin-dir")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --plugin-dir", .{});
                return;
            };
            config.plugin_dirs = appendNulList(allocator, config.plugin_dirs, s);
        } else if (std.mem.eql(u8, arg, "--process-plugin-dir")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --process-plugin-dir", .{});
                return;
            };
            config.process_plugin_dirs = appendNulList(allocator, config.process_plugin_dirs, s);
        } else if (std.mem.eql(u8, arg, "--answers-file")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --answers-file", .{});
                return;
            };
            config.answers_file = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--base-url")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --base-url", .{});
                return;
            };
            config.base_url = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--check-providers")) {
            config.check_providers = true;
        } else if (std.mem.eql(u8, arg, "--provider")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --provider", .{});
                return;
            };
            config.provider_profile = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--channel")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --channel", .{});
                return;
            };
            config.provider_channel = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--offer")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --offer", .{});
                return;
            };
            config.provider_offer = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--preset")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --preset", .{});
                return;
            };
            config.preset = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--openai-protocol")) {
            // 值域 fail-closed:拼错的协议名静默落默认 = 请求打到错误端点还不知情。
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --openai-protocol", .{});
                return;
            };
            config.openai_protocol_explicit = true;
            config.openai_protocol = types.OpenAIProtocol.parse(v) orelse {
                setParseError(config, allocator, "invalid value '{s}' for --openai-protocol (chat|chat_completions|responses)", .{v});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--auth-precedence")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --auth-precedence", .{});
                return;
            };
            config.auth_precedence = auth.parsePrecedence(s) orelse {
                setParseError(config, allocator, "invalid value '{s}' for --auth-precedence (api-key-first|oauth-first)", .{s});
                return;
            };
            config.auth_precedence_explicit = true;
        } else if (std.mem.eql(u8, arg, "--record")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --record", .{});
                return;
            };
            config.record_dir = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--state-dir") or std.mem.startsWith(u8, arg, "--state-dir=")) {
            const value = if (arg.len > "--state-dir".len) arg["--state-dir=".len..] else nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --state-dir", .{});
                return;
            };
            if (value.len == 0) {
                setParseError(config, allocator, "empty value for --state-dir", .{});
                return;
            }
            config.state_dir = allocator.dupe(u8, value) catch value;
        } else if (std.mem.eql(u8, arg, "--sessions-dir") or std.mem.startsWith(u8, arg, "--sessions-dir=")) {
            const value = if (arg.len > "--sessions-dir".len) arg["--sessions-dir=".len..] else nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --sessions-dir", .{});
                return;
            };
            if (value.len == 0) {
                setParseError(config, allocator, "empty value for --sessions-dir", .{});
                return;
            }
            config.sessions_dir = allocator.dupe(u8, value) catch value;
        } else if (std.mem.eql(u8, arg, "--max-tokens")) {
            const s = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --max-tokens", .{});
                return;
            };
            config.max_tokens = std.fmt.parseInt(u32, s, 10) catch {
                setParseError(config, allocator, "invalid value '{s}' for --max-tokens", .{s});
                return;
            };
            if (config.max_tokens == 0) {
                config.max_tokens = null;
                setParseError(config, allocator, "invalid value '{s}' for --max-tokens: use 1 or more, or leave the flag out", .{s});
                return;
            }
        } else if (std.mem.eql(u8, arg, "--no-theme")) {
            config.no_theme = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            config.verbose = true;
        } else if (std.mem.eql(u8, arg, "--lsp")) {
            config.lsp_enabled = true;
            lsp_flag = "--lsp";
        } else if (std.mem.eql(u8, arg, "--no-lsp")) {
            config.lsp_enabled = false;
            lsp_flag = "--no-lsp";
        } else if (std.mem.eql(u8, arg, "--agent-teams")) {
            config.agent_teams = true; // SW2:开 teams/teammates(TeamCreate/SendMessage 等)
        } else if (std.mem.eql(u8, arg, "--agent-name")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --agent-name", .{});
                return;
            };
            config.agent_teams = true;
            config.teammate_name = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--team-name")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --team-name", .{});
                return;
            };
            config.teammate_team = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--parent-session-id")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --parent-session-id", .{});
                return;
            };
            config.teammate_parent_session = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-lease-id")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --teammate-lease-id", .{});
                return;
            };
            config.teammate_lease_id = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-cwd")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --teammate-cwd", .{});
                return;
            };
            config.teammate_cwd = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-key-fd")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --teammate-key-fd", .{});
                return;
            };
            config.teammate_key_fd = std.fmt.parseInt(c_int, v, 10) catch {
                setParseError(config, allocator, "invalid value '{s}' for --teammate-key-fd", .{v});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--teammate-key-route")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --teammate-key-route", .{});
                return;
            };
            config.teammate_key_route = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--teammate-mode")) {
            const v = nextArg(args, &peeked) orelse {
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
            if (peekArg(args, &peeked)) |next| {
                if (isKnownFlagAfterPrint(next)) {
                    print_flag = arg;
                } else {
                    const p = nextArg(args, &peeked).?;
                    config.prompt = allocator.dupe(u8, p) catch p;
                    print_flag = arg;
                }
            } else {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            }
        } else if (std.mem.eql(u8, arg, "--")) {
            if (print_flag != null and config.prompt == null) {
                const p = nextArg(args, &peeked) orelse {
                    setParseError(config, allocator, "missing value for {s}", .{print_flag.?});
                    return;
                };
                config.prompt = allocator.dupe(u8, p) catch p;
            } else {
                setParseError(config, allocator, "unknown flag '--'", .{});
                return;
            }
        } else if (std.mem.eql(u8, arg, "--timeout") or std.mem.startsWith(u8, arg, "--timeout=")) {
            const value = if (arg.len > "--timeout".len) arg["--timeout=".len..] else nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --timeout", .{});
                return;
            };
            config.timeout_seconds = parseTimeoutSeconds(value) catch |err| {
                switch (err) {
                    error.Zero => setParseError(config, allocator, "invalid value '{s}' for --timeout: use 1 or more seconds", .{value}),
                    error.TooLarge => setParseError(config, allocator, "invalid value '{s}' for --timeout: exceeds maximum of {d} seconds", .{ value, MAX_TIMEOUT_SECONDS }),
                    error.Invalid => setParseError(config, allocator, "invalid value '{s}' for --timeout (expected a positive integer number of seconds)", .{value}),
                }
                return;
            };
        } else if (std.mem.eql(u8, arg, "--json")) {
            config.json_output = true;
        } else if (std.mem.eql(u8, arg, "--stream-json")) {
            config.stream_json = true;
        } else if (std.mem.eql(u8, arg, "--web")) {
            setParseError(config, allocator, "--web was removed; use `metacodes serve [port]`, which serves the same HTTP routes", .{});
            return;
        } else if (std.mem.eql(u8, arg, "serve")) {
            // U10-D:`serve [port]` daemon 模式(位置子命令)。可选端口(下一个 arg 是数字才吃)。
            config.serve_port = 7777;
            if (peekArg(args, &peeked)) |maybe_port| {
                if (std.fmt.parseInt(u16, maybe_port, 10)) |p| {
                    config.serve_port = p;
                    _ = nextArg(args, &peeked);
                } else |_| if (isAllDigits(maybe_port)) {
                    setParseError(config, allocator, "invalid port '{s}' for serve (0-65535)", .{maybe_port});
                    return;
                }
            }
        } else if (std.mem.eql(u8, arg, "--sessions")) {
            // U10-C/#254:the multi-session daemon, with N sessions built at startup (N ≥ 0).
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --sessions", .{});
                return;
            };
            config.serve_sessions = std.fmt.parseInt(usize, v, 10) catch {
                setParseError(config, allocator, "invalid --sessions '{s}' (a session count, 0 or more)", .{v});
                return;
            };
        } else if (std.mem.eql(u8, arg, "--max-sessions")) {
            // #254:the multi-session daemon's cap on live sessions.
            const v = nextArg(args, &peeked) orelse {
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
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --uds", .{});
                return;
            };
            config.uds_path = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--web-bind")) {
            // #253: validated here, so a typo fails before anything starts.
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --web-bind", .{});
                return;
            };
            config.web_bind = platform_net.parseIpLiteral(v, 0) catch |err| {
                setParseError(config, allocator, "invalid --web-bind '{s}': {s}", .{ v, webBindHint(err) });
                return;
            };
        } else if (std.mem.eql(u8, arg, "--web-token")) {
            // #252. The value is never echoed, not even in an error.
            const v = nextArg(args, &peeked) orelse {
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
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --session", .{});
                return;
            };
            if (session_id.SessionId.fromSlice(v) == null) {
                setParseError(config, allocator, "invalid value '{s}' for --session (expected 24 lowercase hex characters)", .{v});
                return;
            }
            config.session_id = allocator.dupe(u8, v) catch v;
        } else if (std.mem.eql(u8, arg, "--suspendable")) {
            config.suspendable = true; // task#20:headless 遇 UI 工具挂起(写 suspend.json)而非 NotATty

        } else if (std.mem.eql(u8, arg, "--resume-response")) {
            const v = nextArg(args, &peeked) orelse {
                setParseError(config, allocator, "missing value for --resume-response", .{});
                return;
            };
            if (v.len > 0 and v[0] == '@') {
                config.resume_response = readFileAll(allocator, v[1..]) catch |e| {
                    setParseError(config, allocator, "could not read --resume-response file '{s}': {s}", .{ v[1..], @errorName(e) });
                    return;
                };
            } else {
                config.resume_response = allocator.dupe(u8, v) catch v;
            }
        } else if (std.mem.eql(u8, arg, "--resume") or std.mem.startsWith(u8, arg, "--resume=")) {
            if (std.mem.startsWith(u8, arg, "--resume=")) {
                const v = arg["--resume=".len..];
                if (v.len == 0) {
                    setParseError(config, allocator, "empty value for --resume", .{});
                    return;
                }
                config.resume_session = .{ .query = allocator.dupe(u8, v) catch v };
            } else if (peekArg(args, &peeked)) |next| {
                if (next.len == 0) {
                    _ = nextArg(args, &peeked);
                    setParseError(config, allocator, "empty value for --resume", .{});
                    return;
                }
                if (next[0] == '-') {
                    config.resume_session = .latest;
                } else {
                    const v = nextArg(args, &peeked).?;
                    config.resume_session = .{ .query = allocator.dupe(u8, v) catch v };
                }
            } else {
                config.resume_session = .latest;
            }
        } else if (std.mem.eql(u8, arg, "--dump-prompt")) {
            config.dump_prompt = true;
        } else if (std.mem.eql(u8, arg, "--sections")) {
            config.dump_prompt_sections = true;
        } else if (std.mem.eql(u8, arg, "--dump-plugins")) {
            config.dump_plugins = true;
        } else if (std.mem.eql(u8, arg, "-")) {
            // 从 stdin 读全部作为 prompt（headless pipe 模式）。读失败显式落
            // parse_error——静默 null 会掉进 TUI(或触发误导的 --image 组合报错)。
            config.prompt = if (stdin_override) |injected|
                allocator.dupe(u8, injected) catch injected
            else
                readAllStdin(allocator) catch {
                    // 与其它 setParseError 站点一致地立即返回:继续解析会让后续错误覆盖
                    // 本条(泄漏 allocPrint 串),第二个 `-` 还会对已失败的 stdin 重读。
                    setParseError(config, allocator, "failed to read stdin prompt for '-'", .{});
                    return;
                };
        } else {
            if (print_flag != null and config.prompt == null and !looksLikeOptionFlag(arg)) {
                config.prompt = allocator.dupe(u8, arg) catch arg;
            } else if (arg.len > 0 and arg[0] == '-') {
                setParseError(config, allocator, "unknown flag '{s}'", .{arg});
                return;
            } else {
                setParseError(config, allocator, "unexpected positional argument '{s}' (metacodes takes no positionals)", .{arg});
                return;
            }
        }
    }
    if (config.show_version) return;
    if (print_flag) |flag| {
        if (config.prompt == null and config.parse_error == null) {
            setParseError(config, allocator, "missing value for {s}", .{flag});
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
    if (config.resume_session != null and config.parse_error == null) {
        const other: ?[]const u8 = if (config.serve_port != null)
            "serve"
        else if (config.resume_response != null)
            "--resume-response"
        else if (config.session_id != null)
            "--session"
        else if (config.teammate_name.len > 0)
            "--agent-name"
        else if (config.dump_prompt)
            "--dump-prompt"
        else if (config.dump_plugins)
            "--dump-plugins"
        else
            null;
        if (other) |flag| setParseError(config, allocator, "--resume cannot be combined with {s}", .{flag});
    }
    const is_serve = config.serve_port != null;
    const is_headless = (config.prompt != null or config.resume_response != null) and !is_serve;
    const is_teammate = config.teammate_name.len > 0 and !is_serve;
    if (config.parse_error == null) {
        if (lsp_flag) |flag| {
            if (!is_headless and !is_teammate and !config.dump_prompt) {
                setParseError(config, allocator, "{s} requires -p/--print (headless mode)", .{flag});
            }
        }
    }
    if (config.parse_error == null and !is_headless) {
        const headless_only: ?[]const u8 = if (config.verification_checkpoint)
            "--verification-checkpoint"
        else if (config.verification_final_gate)
            "--verification-final-gate"
        else if (config.verification_final_observe)
            "--verification-final-observe"
        else if (config.requirement_ledger)
            "--requirement-ledger"
        else if (config.requirement_ledger_observe)
            "--requirement-ledger-observe"
        else if (config.stream_json)
            "--stream-json"
        else if (config.suspendable)
            "--suspendable"
        else if (config.answers_file != null)
            "--answers-file"
        else if (config.timeout_seconds != null)
            "--timeout"
        else
            null;
        if (headless_only) |flag| {
            setParseError(config, allocator, "{s} requires -p/--print (headless mode)", .{flag});
        } else if (config.model_display_name != null and !config.dump_prompt) {
            setParseError(config, allocator, "--model-display-name requires -p/--print (headless mode) or --dump-prompt", .{});
        } else if (config.process_plugin_dirs != null and !config.dump_plugins) {
            setParseError(config, allocator, "--process-plugin-dir requires -p/--print (headless mode) or --dump-plugins", .{});
        } else if (config.json_output and !config.dump_plugins and !config.check_providers) {
            setParseError(config, allocator, "--json requires -p/--print (headless mode), --version, --dump-plugins, or --check-providers", .{});
        }
    }
    if (config.parse_error == null and config.teammate_name.len == 0) {
        if (teammate_only) |flag| setParseError(config, allocator, "{s} is only for a teammate process, which --agent-name starts", .{flag});
    }
    const is_interactive = !is_serve and !is_headless and !is_teammate and !config.dump_prompt and !config.dump_plugins and !config.check_providers;
    if (config.parse_error == null and is_interactive) {
        if (terminal_refused) |flag| setParseError(config, allocator, "{s} is not taken by an interactive session; pass -p/--print to run headless", .{flag});
    }
    if (is_serve and config.parse_error == null) {
        const unsupported: ?[]const u8 = if (config.host_check_command != null)
            "--host-check"
        else if (config.check_gate)
            "--check-gate"
        else if (config.check_gate_observe)
            "--check-gate-observe"
        else if (config.check_gate_max != null)
            "--check-gate-max"
        else if (config.learning_turn)
            "--learning-turn"
        else if (config.learning_turn_observe)
            "--learning-turn-observe"
        else if (config.verifier)
            "--verifier"
        else if (config.verifier_observe)
            "--verifier-observe"
        else if (config.verifier_model != null)
            "--verifier-model"
        else if (config.test_integrity)
            "--test-integrity"
        else if (config.test_integrity_observe)
            "--test-integrity-observe"
        else if (config.delivery_cadence)
            "--delivery-cadence"
        else if (config.delivery_cadence_observe)
            "--delivery-cadence-observe"
        else if (config.delivery_cadence_first != null or config.delivery_cadence_second != null)
            "--delivery-cadence-thresholds"
        else
            null;
        if (unsupported) |flag| {
            setParseError(config, allocator, "{s} is not supported in serve mode", .{flag});
        }
    }
    // The gate without a command would arm a no-op; a lone command would run
    // nothing. Either half alone is a mistyped treatment, so fail closed.
    if ((config.check_gate or config.check_gate_observe) and config.host_check_command == null and config.parse_error == null) {
        setParseError(config, allocator, "--check-gate / --check-gate-observe requires --host-check <cmd>", .{});
    }
    if (config.check_gate_max != null and !config.check_gate and !config.check_gate_observe and config.parse_error == null) {
        setParseError(config, allocator, "--check-gate-max requires --check-gate or --check-gate-observe", .{});
    }
    // The --web-* flags shape the HTTP surface of serve; without it they
    // would configure nothing.
    if ((config.web_bind != null or config.web_token != null or config.web_allow_unauth) and
        config.serve_port == null and config.parse_error == null)
    {
        setParseError(config, allocator, "--web-bind / --web-token / --web-allow-unauth require serve", .{});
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
    return web_surface.sessionCap(config);
}

const webBindHint = web_surface.bindHint;
const webTokenHint = web_surface.tokenHint;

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

fn noopHelp() void {}

fn expectParseErrorContains(argv: []const [*:0]const u8, needle: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = parseArgsForTest(argv, arena.allocator(), noopHelp);
    const err = config.parse_error orelse {
        std.debug.print("expected parse error containing '{s}', got null\n", .{needle});
        return error.TestExpectedParseError;
    };
    if (std.mem.indexOf(u8, err, needle) == null) {
        std.debug.print("expected '{s}' in '{s}'\n", .{ needle, err });
        return error.TestUnexpectedParseError;
    }
}

fn expectParseOk(argv: []const [*:0]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = parseArgsForTest(argv, arena.allocator(), noopHelp);
    if (config.parse_error) |err| {
        std.debug.print("expected clean parse, got '{s}'\n", .{err});
        return error.TestUnexpectedParseError;
    }
}

test "deleted --teammate flag returns unknown-flag error" {
    try expectParseErrorContains(&.{ "metacodes", "--teammate" }, "unknown flag '--teammate'");
    try expectParseErrorContains(&.{ "metacodes", "--teammate", "--agent-name", "bob" }, "unknown flag '--teammate'");
}

test "missing or invalid values fail closed on all validated flags" {
    const missing_flags = [_][*:0]const u8{
        "--parallel-tool-calls",
        "--response-format",
        "--auth-precedence",
        "--model-display-name",
        "--prompt-cache-key",
        "--answers-file",
        "--record",
        "--agent-name",
        "--team-name",
        "--parent-session-id",
        "--teammate-lease-id",
        "--teammate-cwd",
        "-p",
        "--print",
        "--timeout",
        "--session",
        "--resume-response",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (missing_flags) |flag| {
        const expected = try std.fmt.allocPrint(a, "missing value for {s}", .{std.mem.span(flag)});
        try expectParseErrorContains(&.{ "metacodes", flag }, expected);
    }

    try expectParseErrorContains(&.{ "metacodes", "--parallel-tool-calls", "maybe" }, "invalid value 'maybe' for --parallel-tool-calls");
    try expectParseOk(&.{ "metacodes", "--parallel-tool-calls", "true", "-p", "hi" });
    try expectParseOk(&.{ "metacodes", "--parallel-tool-calls", "0", "-p", "hi" });

    try expectParseErrorContains(&.{ "metacodes", "--response-format", "xml" }, "invalid value 'xml' for --response-format");
    try expectParseOk(&.{ "metacodes", "--response-format", "json_object", "-p", "hi" });
    try expectParseOk(&.{ "metacodes", "--response-format", "json_schema", "-p", "hi" });

    try expectParseErrorContains(&.{ "metacodes", "--auth-precedence", "token-first" }, "invalid value 'token-first' for --auth-precedence");
    try expectParseOk(&.{ "metacodes", "--auth-precedence", "api-key-first" });
    try expectParseOk(&.{ "metacodes", "--auth-precedence", "oauth-first" });

    try expectParseErrorContains(&.{ "metacodes", "--session", "short" }, "invalid value 'short' for --session");
    try expectParseErrorContains(&.{ "metacodes", "--session", "ABCDEF0123456789abcdef01" }, "invalid value 'ABCDEF0123456789abcdef01' for --session");
    try expectParseErrorContains(&.{ "metacodes", "--session", "../../../../etc/passwd12" }, "invalid value '../../../../etc/passwd12' for --session");
    try expectParseOk(&.{ "metacodes", "--session", "0123456789abcdef01234567", "-p", "hi" });
}

test "flags the interactive terminal does not take stop an interactive start and are taken everywhere else" {
    const refused = [_][]const [*:0]const u8{
        &.{ "--prompt-cache-key", "k" },
        &.{ "--parallel-tool-calls", "true" },
        &.{ "--response-format", "json_object" },
        &.{ "--plugin-dir", "plugins" },
        &.{ "--session", "0123456789abcdef01234567" },
        &.{ "--record", "cassettes" },
        &.{"--agent-teams"},
        &.{ "--teammate-mode", "process" },
        &.{"--harnessmm"},
        &.{"--no-harnessmm"},
        &.{"--rsi"},
        &.{"--no-rsi"},
        &.{ "--rsi-policy", "policy.json" },
        &.{"--delivery-cadence"},
        &.{"--delivery-cadence-observe"},
        &.{ "--delivery-cadence-thresholds", "3,5" },
        &.{"--no-progress-updates"},
        &.{"--progress-updates-observe"},
        &.{ "--host-check", "true", "--check-gate" },
        &.{ "--host-check", "true", "--check-gate-observe" },
        &.{ "--host-check", "true", "--check-gate", "--check-gate-max", "2" },
        &.{"--learning-turn"},
        &.{"--learning-turn-observe"},
        &.{"--verifier"},
        &.{"--verifier-observe"},
        &.{ "--verifier-model", "m" },
        &.{"--test-integrity"},
        &.{"--test-integrity-observe"},
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (refused) |flag_args| {
        const want = try std.fmt.allocPrint(a, "{s} is not taken by an interactive session; pass -p/--print to run headless", .{std.mem.span(flag_args[0])});
        var interactive: std.ArrayList([*:0]const u8) = .empty;
        try interactive.appendSlice(a, &.{ "metacodes", "--model", "m" });
        try interactive.appendSlice(a, flag_args);
        try expectParseErrorContains(interactive.items, want);

        var print_mode: std.ArrayList([*:0]const u8) = .empty;
        try print_mode.appendSlice(a, &.{ "metacodes", "-p", "hi" });
        try print_mode.appendSlice(a, flag_args);
        try expectParseOk(print_mode.items);

        var dump: std.ArrayList([*:0]const u8) = .empty;
        try dump.appendSlice(a, &.{ "metacodes", "--dump-prompt" });
        try dump.appendSlice(a, flag_args);
        try expectParseOk(dump.items);
    }
    try expectParseOk(&.{ "metacodes", "serve", "--harnessmm", "--plugin-dir", "plugins", "--record", "cassettes", "--agent-teams" });
    try expectParseOk(&.{ "metacodes", "--agent-name", "bob", "--parent-session-id", "0123456789abcdef01234567", "--teammate-lease-id", "0123456789abcdef01234568", "--harnessmm" });
    try expectParseOk(&.{ "metacodes", "--check-providers", "--plugin-dir", "plugins" });
    try expectParseOk(&.{ "metacodes", "--dump-plugins", "--plugin-dir", "plugins" });
    try expectParseOk(&.{ "metacodes", "--resume-response", "{}", "--session", "0123456789abcdef01234567" });
    try expectParseErrorContains(&.{ "metacodes", "--harnessmm", "--rsi" }, "--harnessmm is not taken by an interactive session");
}

test "a teammate's own flags without --agent-name stop the start in every mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][*:0]const u8{ "--team-name", "--parent-session-id", "--teammate-lease-id", "--teammate-cwd" }) |flag| {
        const want = try std.fmt.allocPrint(a, "{s} is only for a teammate process, which --agent-name starts", .{std.mem.span(flag)});
        try expectParseErrorContains(&.{ "metacodes", flag, "v" }, want);
        try expectParseErrorContains(&.{ "metacodes", "-p", "hi", flag, "v" }, want);
        try expectParseErrorContains(&.{ "metacodes", "serve", flag, "v" }, want);
    }
}

test "headless-only flags are rejected in non-headless modes and accepted in allowed modes" {
    const pure_headless = [_][]const [*:0]const u8{
        &.{"--lsp"},
        &.{"--no-lsp"},
        &.{"--verification-checkpoint"},
        &.{"--verification-final-gate"},
        &.{"--verification-final-observe"},
        &.{"--requirement-ledger"},
        &.{"--requirement-ledger-observe"},
        &.{"--stream-json"},
        &.{"--suspendable"},
        &.{ "--answers-file", "answers.txt" },
        &.{ "--timeout", "60" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (pure_headless) |flag_args| {
        const flag_name = std.mem.span(flag_args[0]);
        var interactive: std.ArrayList([*:0]const u8) = .empty;
        try interactive.append(a, "metacodes");
        try interactive.appendSlice(a, flag_args);
        try expectParseErrorContains(interactive.items, flag_name);

        var serve: std.ArrayList([*:0]const u8) = .empty;
        try serve.appendSlice(a, &.{ "metacodes", "serve" });
        try serve.appendSlice(a, flag_args);
        try expectParseErrorContains(serve.items, flag_name);

        var print_mode: std.ArrayList([*:0]const u8) = .empty;
        try print_mode.appendSlice(a, &.{ "metacodes", "-p", "hi" });
        try print_mode.appendSlice(a, flag_args);
        try expectParseOk(print_mode.items);
    }

    try expectParseOk(&.{ "metacodes", "--dump-prompt", "--no-lsp", "--model-display-name", "m" });
    try expectParseOk(&.{ "metacodes", "--agent-name", "bob", "--team-name", "proj", "--no-lsp" });
    try expectParseErrorContains(&.{ "metacodes", "--model-display-name", "m" }, "--model-display-name requires -p/--print");
    try expectParseErrorContains(&.{ "metacodes", "serve", "--model-display-name", "m" }, "--model-display-name requires -p/--print");
    try expectParseOk(&.{ "metacodes", "-p", "hi", "--model-display-name", "m" });

    try expectParseErrorContains(&.{ "metacodes", "--process-plugin-dir", "p" }, "--process-plugin-dir requires -p/--print");
    try expectParseErrorContains(&.{ "metacodes", "serve", "--process-plugin-dir", "p" }, "--process-plugin-dir requires -p/--print");
    try expectParseOk(&.{ "metacodes", "-p", "hi", "--process-plugin-dir", "p" });
    try expectParseOk(&.{ "metacodes", "--dump-plugins", "--process-plugin-dir", "p" });

    try expectParseErrorContains(&.{ "metacodes", "--json" }, "--json requires -p/--print");
    try expectParseErrorContains(&.{ "metacodes", "serve", "--json" }, "--json requires -p/--print");
    try expectParseOk(&.{ "metacodes", "-p", "hi", "--json" });
    try expectParseOk(&.{ "metacodes", "--resume-response", "{}", "--json" });
    try expectParseOk(&.{ "metacodes", "--version", "--json" });
    try expectParseOk(&.{ "metacodes", "--dump-plugins", "--json" });
    try expectParseOk(&.{ "metacodes", "--check-providers", "--json" });
}

test "serve mode rejects all 14 unforwarded run-policy gate flags" {
    const cases = [_]struct { flag: []const u8, args: []const [*:0]const u8 }{
        .{ .flag = "--host-check", .args = &.{ "--host-check", "true" } },
        .{ .flag = "--check-gate", .args = &.{"--check-gate"} },
        .{ .flag = "--check-gate-observe", .args = &.{"--check-gate-observe"} },
        .{ .flag = "--check-gate-max", .args = &.{ "--check-gate-max", "2" } },
        .{ .flag = "--learning-turn", .args = &.{"--learning-turn"} },
        .{ .flag = "--learning-turn-observe", .args = &.{"--learning-turn-observe"} },
        .{ .flag = "--verifier", .args = &.{"--verifier"} },
        .{ .flag = "--verifier-observe", .args = &.{"--verifier-observe"} },
        .{ .flag = "--verifier-model", .args = &.{ "--verifier-model", "high" } },
        .{ .flag = "--test-integrity", .args = &.{"--test-integrity"} },
        .{ .flag = "--test-integrity-observe", .args = &.{"--test-integrity-observe"} },
        .{ .flag = "--delivery-cadence", .args = &.{"--delivery-cadence"} },
        .{ .flag = "--delivery-cadence-observe", .args = &.{"--delivery-cadence-observe"} },
        .{ .flag = "--delivery-cadence-thresholds", .args = &.{ "--delivery-cadence-thresholds", "10,20" } },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (cases) |c| {
        const expected = try std.fmt.allocPrint(a, "{s} is not supported in serve mode", .{c.flag});
        var argv: std.ArrayList([*:0]const u8) = .empty;
        try argv.appendSlice(a, &.{ "metacodes", "serve" });
        try argv.appendSlice(a, c.args);
        try expectParseErrorContains(argv.items, expected);
    }
}

test "--version probes accept valid headless and gate flags while rejecting unknown flags and bad values" {
    const probed = [_][*:0]const u8{
        "--verification-final-gate",
        "--requirement-ledger",
        "--test-integrity",
        "--delivery-cadence",
        "--stall-gate",
        "--preview=execute_code",
        "--preview=comment_guard",
        "--harnessmm",
        "--preview=teamwork",
        "--verification-checkpoint",
        "--verification-final-observe",
        "--requirement-ledger-observe",
        "--lsp",
        "--no-lsp",
        "--stream-json",
        "--suspendable",
        "--check-gate",
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (probed) |flag| {
        const before = [_][*:0]const u8{ "metacodes", flag, "--version" };
        const c1 = parseArgsForTest(&before, a, noopHelp);
        try std.testing.expect(c1.parse_error == null);
        try std.testing.expect(c1.show_version);

        const after = [_][*:0]const u8{ "metacodes", "--version", flag };
        const c2 = parseArgsForTest(&after, a, noopHelp);
        try std.testing.expect(c2.parse_error == null);
        try std.testing.expect(c2.show_version);
    }

    try expectParseErrorContains(&.{ "metacodes", "--not-a-real-bench-feature", "--version" }, "unknown flag '--not-a-real-bench-feature'");
    try expectParseErrorContains(&.{ "metacodes", "--version", "--not-a-real-bench-feature" }, "unknown flag '--not-a-real-bench-feature'");
    try expectParseErrorContains(&.{ "metacodes", "--preview=not_a_real_bench_feature", "--version" }, "not_a_real_bench_feature");
    try expectParseErrorContains(&.{ "metacodes", "--max-tokens", "bogus", "--version" }, "invalid value 'bogus' for --max-tokens");
    {
        const before = [_][*:0]const u8{ "metacodes", "--timeout", "60", "--version" };
        const c1 = parseArgsForTest(&before, a, noopHelp);
        try std.testing.expect(c1.parse_error == null);
        try std.testing.expect(c1.show_version);
        const after = [_][*:0]const u8{ "metacodes", "--version", "--timeout", "60" };
        const c2 = parseArgsForTest(&after, a, noopHelp);
        try std.testing.expect(c2.parse_error == null);
        try std.testing.expect(c2.show_version);
    }
    try expectParseErrorContains(&.{ "metacodes", "--timeout", "0", "--version" }, "invalid value '0' for --timeout");
    try expectParseErrorContains(&.{ "metacodes", "--timeout", "bogus", "--version" }, "invalid value 'bogus' for --timeout");
}

test "-p preserves dash-prefixed prompts with and without --timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_]struct { argv: []const [*:0]const u8, prompt: []const u8, timeout: ?u64 }{
        .{ .argv = &.{ "metacodes", "-p", "- list 3 items" }, .prompt = "- list 3 items", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "-1" }, .prompt = "-1", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "-" }, .prompt = "-", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "---" }, .prompt = "---", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--no-ff" }, .prompt = "--no-ff", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--version" }, .prompt = "--version", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "-h" }, .prompt = "-h", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--help" }, .prompt = "--help", .timeout = null },
        .{ .argv = &.{ "metacodes", "-p", "--timeout", "60", "- list 3 items" }, .prompt = "- list 3 items", .timeout = 60 },
        .{ .argv = &.{ "metacodes", "-p", "--timeout", "60", "--", "--timeout" }, .prompt = "--timeout", .timeout = 60 },
    };
    for (cases) |c| {
        const cfg = parseArgsForTest(c.argv, a, noopHelp);
        try std.testing.expect(cfg.parse_error == null);
        try std.testing.expect(!cfg.show_version);
        try std.testing.expectEqualStrings(c.prompt, cfg.prompt orelse "");
        try std.testing.expectEqual(c.timeout, cfg.timeout_seconds);
    }
    try expectParseErrorContains(&.{ "metacodes", "-p", "--timeout", "60", "--unknown-flag", "hi" }, "unknown flag '--unknown-flag'");
}
