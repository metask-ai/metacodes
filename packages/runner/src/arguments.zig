const std = @import("std");
const builtin = @import("builtin");
const types = @import("metacodes-internal").types;
const auth = @import("metacodes-internal").core.auth;
const check_gate = @import("metacodes-internal").core.check_gate;
const pfs = @import("metacodes-internal").platform.fs;
const platform_net = @import("metacodes-internal").platform.net;
const web_surface = @import("web_surface.zig");

pub const Config = types.Config;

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

pub const LeadingStateDir = struct {
    consumed: u8 = 0,
    value: ?[]const u8 = null,
    sessions_dir: ?[]const u8 = null,
};

pub fn leadingStateDir(init: std.process.Init, allocator: std.mem.Allocator) LeadingStateDir {
    var args = argsIter(init);
    defer args.deinit();
    _ = args.next();
    var result: LeadingStateDir = .{};
    while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--state-dir=")) {
            const value = arg["--state-dir=".len..];
            if (value.len == 0) stateDirUsage();
            result.consumed += 1;
            result.value = allocator.dupe(u8, value) catch stateDirUsage();
        } else if (std.mem.eql(u8, arg, "--state-dir")) {
            const value = args.next() orelse stateDirUsage();
            if (value.len == 0) stateDirUsage();
            result.consumed += 2;
            result.value = allocator.dupe(u8, value) catch stateDirUsage();
        } else if (std.mem.startsWith(u8, arg, "--sessions-dir=")) {
            const value = arg["--sessions-dir=".len..];
            if (value.len == 0) sessionsDirUsage();
            result.consumed += 1;
            result.sessions_dir = allocator.dupe(u8, value) catch sessionsDirUsage();
        } else if (std.mem.eql(u8, arg, "--sessions-dir")) {
            const value = args.next() orelse sessionsDirUsage();
            if (value.len == 0) sessionsDirUsage();
            result.consumed += 2;
            result.sessions_dir = allocator.dupe(u8, value) catch sessionsDirUsage();
        } else {
            break;
        }
    }
    return result;
}

fn stateDirUsage() noreturn {
    std.debug.print("error: --state-dir needs a directory (metacodes --state-dir <dir> [command ...])\n", .{});
    std.process.exit(2);
}

fn sessionsDirUsage() noreturn {
    std.debug.print("error: --sessions-dir needs a directory (metacodes --sessions-dir <dir> [command ...])\n", .{});
    std.process.exit(2);
}

pub fn parseArgs(init: std.process.Init, allocator: std.mem.Allocator, print_help: *const fn () void) types.Config {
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
            const m = args.next() orelse {
                setParseError(config, allocator, "missing value for --model", .{});
                return;
            };
            config.model = allocator.dupe(u8, m) catch m;
            config.model_explicit = true;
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
            const k = args.next() orelse {
                setParseError(config, allocator, "missing value for --api-key", .{});
                return;
            };
            config.api_key = allocator.dupe(u8, k) catch k;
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
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --settings", .{});
                return;
            };
            config.settings_path = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--allowedTools") or std.mem.eql(u8, arg, "--allowed-tools")) {
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for {s}", .{arg});
                return;
            };
            config.allowed_tools = allocator.dupe(u8, s) catch s;
        } else if (std.mem.eql(u8, arg, "--disallowedTools") or std.mem.eql(u8, arg, "--disallowed-tools")) {
            const s = args.next() orelse {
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
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --add-dir", .{});
                return;
            };
            config.add_dirs = appendNulList(allocator, config.add_dirs, s);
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
            const s = args.next() orelse {
                setParseError(config, allocator, "missing value for --base-url", .{});
                return;
            };
            config.base_url = allocator.dupe(u8, s) catch s;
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
        } else if (std.mem.eql(u8, arg, "--sessions-dir") or std.mem.startsWith(u8, arg, "--sessions-dir=")) {
            const value = if (arg.len > "--sessions-dir".len) arg["--sessions-dir=".len..] else args.next() orelse {
                setParseError(config, allocator, "missing value for --sessions-dir", .{});
                return;
            };
            if (value.len == 0) {
                setParseError(config, allocator, "empty value for --sessions-dir", .{});
                return;
            }
            config.sessions_dir = allocator.dupe(u8, value) catch value;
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
