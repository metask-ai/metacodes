//! Tool hook 系统:PreToolUse + PostToolUse + 生命周期 Stop/PreCompact/PostCompact(对齐 Claude Code hooks)。
//!
//! settings.json:
//!   "hooks": {
//!     "PreToolUse":  [ { "matcher": "Bash",       "hooks": [ {"type":"command","command":"./check.sh"} ] } ],
//!     "PostToolUse": [ { "matcher": "Write|Edit", "hooks": [ {"type":"command","command":"./lint.sh"}  ] } ],
//!     "Stop":        [ { "hooks": [ {"type":"command","command":"./extract_memory.sh"} ] } ],
//!     "PreCompact":  [ { "hooks": [ {"type":"command","command":"./snapshot.sh"} ] } ],
//!     "PostCompact": [ { "hooks": [ {"type":"command","command":"./reinject.sh"} ] } ]
//!   }
//!
//! **生命周期 hook**(无 tool matcher,全触发,非阻塞——block 仅 advisory):
//!   - **Stop**(顶层 agent 自然 end_turn 结束):stdin `{hook_event_name,stop_reason,last_message,num_messages,
//!     stop_hook_active}`——记忆提取挂载点(hook 自行读 last_message/transcript 写 KG)。subagent(depth!=0)不触发。
//!     **唯一能 gate 控制流的生命周期 hook**(对齐 Claude Code):exit 2 或 stdout `{"decision":"block","reason":…}`
//!     → 不停,把 `Stop hook feedback:\n<reason>`(reason 缺省取 exit 2 的 stderr)追加为 user 消息续跑;
//!     `stop_hook_active=true` 告诉脚本"这次停止是被你拦回来后的"。Claude Code 宿主侧不设上限,metacodes
//!     每 run 至多 `check_gate.MAX_STOP_HOOK_BLOCKS` 次(CheckGate.lean stop_blocks_bounded)。
//!   - **PreCompact**(自动压缩前):stdin `{hook_event_name,trigger,active_messages,tokens}`——side-effect(存盘/快照)。
//!   - **PostCompact**(压缩成功后):stdin `{hook_event_name,trigger,summary}`;stdout `additionalContext` 拼进
//!     投影摘要 → 模型下轮读得到(条目 I 挂载点:重注入 active skill/plan/MCP)。
//!
//! **PreToolUse**(工具执行前,匹配 matcher 的 hook 被 spawn):
//!   - stdin 喂 `{"hook_event_name":"PreToolUse","tool_name","tool_input"}`(一行 JSON)
//!   - 决策:exit 2 → block;stdout `{"decision":"block"|"deny"}` 或 `{"permissionDecision":"deny"}` → block
//!     (按字段值精确判,不扫全文子串);其它/exit≠0,2 → proceed(非阻塞,进后续权限链;落到 PowerShell 兜底或按 PowerShell 猜测运行时除外,那时 → block);没拿到完整裁决(超时、总预算耗尽、shell 起不来、PowerShell 解析失败、`shell`/`args` 无效、输出超 1MB 被截断、被中止)→ block(Claude Code 超时放行,这里不放行)
//!   - 改写:stdout `{"updatedInput":{...}}` → 用它替换工具输入(链式,多 hook 后者覆盖前者)
//!
//! **PostToolUse**(工具执行后,仅真跑过的工具):
//!   - stdin 增加 `"tool_response":<结果>`;stdout `{"additionalContext":"..."}` → 拼进本轮 user 消息注入下轮
//!   - block 决策在此仅 advisory(工具已执行完,不回滚)
//!
//! matcher 语法:工具名精确,或 `A|B|C` 多选,或 `*`/空 = 所有工具。
//! 决策接入:PreToolUse block 走 agent_loop 6a(权限链最前,deny-first)。
//!
//! 安全:hook 是用户配置的本地命令,运行时信任(同 settings)。
//! **超时**:每个 hook stdout 读 poll 有界 HOOK_TIMEOUT_MS(5s),从 hook 命令开始运行时计时(不含 shell 启动),超时 killpg 整组:PreToolUse 拦下这次调用,其它事件当非阻塞错误。
//! 单条命令可写 `"timeout": <秒>`(对齐 Claude Code,上限 MAX_HOOK_TIMEOUT_S)覆盖 5s;事件总预算随之放宽为
//! max(HOOK_TOTAL_BUDGET_MS, Σ 本事件各命令超时)——跑测试套件的 Stop hook 才跑得完。
//!
//! **诚实登记——未做**:①PreToolUse 不支持 `permissionDecision:"allow"` 覆盖放行(只能 block 或落后续链);
//! ②PostToolUse block 不回喂模型 blocking error(只 advisory additionalContext);③`continue:false` 停整轮未建模;
//! ④UserPromptSubmit/SessionStart/SubagentStop/Notification 等事件仍未做(cc 有 ~30);⑤配置加载见 app.loadHooks。
//!
//! **坏配置可见**:解析仍跳过坏掉的部分(加载语义不变),但每一处跳过都记一条 `Problem`
//! (非法 JSON、`hooks` 非对象、未分发/拼错的事件名、entry/hook 形状、非 command 的 `type`、
//! 缺 `command`、越界 `timeout`、写在 metacodes 不读 hook 的 settings 文件里)——格式错的 hook
//! 不会报错,只会永不触发,所以要在作者看得见的地方说出来:`/hooks` 列出,启动横幅与 `/doctor` 计数。

const std = @import("std");
const json_depth = @import("metacodes-base").util.json_depth;
const builtin = @import("builtin");
const platform = @import("platform");
const process = platform.process;
const shell_mod = @import("../core/shell.zig");
const log = @import("metacodes-base").util.log;
const util_json = @import("metacodes-base").util.json;
const util_time = @import("metacodes-base").util.time;

/// hook 子进程超时(ms)。超时 → killpg;PreToolUse 按 block,其它事件当非阻塞错误。防挂死 agent loop。
const HOOK_TIMEOUT_MS: i64 = 5000;

/// 单次 hook 事件(一条工具/一个生命周期点)的**总预算**:N 个匹配 hook 串行跑,无总预算时
/// 最坏 5N 秒钉死 agent_loop 主线程。预算耗尽 → 剩余 hook 跳过 + warn(PreToolUse 按 block;
/// 已产出的 block/updatedInput 保留)。
const HOOK_TOTAL_BUDGET_MS: i64 = 15_000;

/// 单条命令 `"timeout"`(秒)的上限:再长的 hook 应改成异步/后台,而不是钉住 agent loop。
pub const MAX_HOOK_TIMEOUT_S: u32 = 600;

/// Stop hook block 理由的字节上限(拼进模型可见的 feedback 消息)。
const MAX_REASON_BYTES: usize = 4096;

const AbortSignal = @import("metacodes-base").util.abort.AbortSignal;

/// 把 AbortSignal 包成 platform/process 的 opaque 回调(同 tools/common.zig AbortBridge)。
const AbortBridge = struct {
    fn poll(ctx: ?*const anyopaque) bool {
        const a: *const AbortSignal = @ptrCast(@alignCast(ctx.?));
        return a.isAborted();
    }
};

const HookLimit = union(enum) {
    until_exit,
    after_start: struct { run_ms: i64, start_within_ms: i64 },
};

/// 事件级预算:deadline 制。remaining()<=0 时调用方跳过剩余 hook。
const Budget = union(enum) {
    until_exit,
    deadline_ms: i64,
    fn start() Budget {
        return .{ .deadline_ms = util_time.nowMs() + HOOK_TOTAL_BUDGET_MS };
    }
    /// 显式 `timeout` 放宽总预算:max(默认总预算, Σ 将要运行的命令各自超时)。
    /// `tool_name` = null 表示生命周期事件(全部 entry 都跑)。
    fn startFor(entries: []const HookEntry, tool_name: ?[]const u8) Budget {
        var total: i64 = 0;
        for (entries) |entry| {
            if (tool_name) |name| if (!matcherMatches(entry.matcher, name)) continue;
            for (entry.commands) |hook| total += hook.timeoutMs();
        }
        return .{ .deadline_ms = util_time.nowMs() + @max(HOOK_TOTAL_BUDGET_MS, total) };
    }
    /// 单 hook 可用超时 = min(该命令上限, 预算余量)。null = 预算耗尽。
    fn hookLimit(self: *const Budget, command_timeout_ms: i64) ?HookLimit {
        return switch (self.*) {
            .until_exit => .until_exit,
            .deadline_ms => |deadline| {
                const remaining = deadline - util_time.nowMs();
                if (remaining <= 0) return null;
                return .{ .after_start = .{ .run_ms = @min(command_timeout_ms, remaining), .start_within_ms = remaining } };
            },
        };
    }
};

pub const HookDecision = enum {
    /// hook 放行(exit 0 且无 block 决策)— 继续后续权限链
    proceed,
    /// hook 阻止(exit 2 或 stdout decision=block)— 直接 deny
    block,
};

pub const HookShell = enum { bash, powershell };

pub const HookForm = union(enum) {
    shell: ?HookShell,
    exec: []const []const u8,
    unrunnable,
};

pub const HookCommand = struct {
    command: []const u8,
    timeout_ms: u32 = 0,
    form: HookForm = .{ .shell = null },

    pub fn timeoutMs(self: HookCommand) i64 {
        return if (self.timeout_ms > 0) self.timeout_ms else HOOK_TIMEOUT_MS;
    }
};

pub const HookEntry = struct {
    /// matcher 字符串:"Bash" / "Write|Edit" / "*" / ""(后两者 = 所有)
    matcher: []const u8,
    /// 该 matcher 下的 command 列表
    commands: []const HookCommand,
};

pub const HookSet = struct {
    pre_tool_use: []const HookEntry,
    post_tool_use: []const HookEntry = &.{},
    /// 生命周期 hook(无 tool matcher):Stop(turn 结束)/PreCompact(压缩前)/PostCompact(压缩后)。
    /// 配置结构同 Pre/PostToolUse(`[{hooks:[{command}]}]`),matcher 缺省即"*"(全触发)。
    stop: []const HookEntry = &.{},
    pre_compact: []const HookEntry = &.{},
    post_compact: []const HookEntry = &.{},
    allocator: std.mem.Allocator,

    pub fn deinit(self: *HookSet) void {
        freeEntries(self.allocator, self.pre_tool_use);
        freeEntries(self.allocator, self.post_tool_use);
        freeEntries(self.allocator, self.stop);
        freeEntries(self.allocator, self.pre_compact);
        freeEntries(self.allocator, self.post_compact);
    }

    pub fn isEmpty(self: *const HookSet) bool {
        return self.pre_tool_use.len == 0 and self.post_tool_use.len == 0 and
            self.stop.len == 0 and self.pre_compact.len == 0 and self.post_compact.len == 0;
    }
    pub fn entries(self: *const HookSet, event: Event) []const HookEntry {
        return switch (event) {
            .PreToolUse => self.pre_tool_use,
            .PostToolUse => self.post_tool_use,
            .Stop => self.stop,
            .PreCompact => self.pre_compact,
            .PostCompact => self.post_compact,
        };
    }
    pub fn hasPre(self: *const HookSet) bool {
        return self.pre_tool_use.len != 0;
    }
    pub fn hasPost(self: *const HookSet) bool {
        return self.post_tool_use.len != 0;
    }
    pub fn hasStop(self: *const HookSet) bool {
        return self.stop.len != 0;
    }
    pub fn hasPreCompact(self: *const HookSet) bool {
        return self.pre_compact.len != 0;
    }
    pub fn hasPostCompact(self: *const HookSet) bool {
        return self.post_compact.len != 0;
    }
};

fn freeEntries(alloc: std.mem.Allocator, entries: []const HookEntry) void {
    for (entries) |e| freeOneEntry(alloc, e);
    alloc.free(entries);
}

/// The hook events metacodes dispatches. `parse` reads exactly these keys, so
/// the dispatch list and the "not a hook event" diagnostic cannot drift apart.
pub const Event = enum {
    PreToolUse,
    PostToolUse,
    Stop,
    PreCompact,
    PostCompact,

    /// Tool events filter entries by `matcher`; lifecycle events run them all.
    fn filtersByMatcher(self: Event) bool {
        return self == .PreToolUse or self == .PostToolUse;
    }
};

const EVENT_COUNT = @typeInfo(Event).@"enum".fields.len;

/// "PreToolUse, PostToolUse, Stop, PreCompact, PostCompact".
pub const EVENT_LIST = blk: {
    var list: []const u8 = "";
    for (std.meta.fieldNames(Event), 0..) |name, i| list = list ++ (if (i == 0) "" else ", ") ++ name;
    break :blk list;
};

/// Claude Code hook events (cc `HOOK_EVENTS`) metacodes does not dispatch. A
/// settings file written for Claude Code, or migrated from Codex or Harness²
/// (`SessionStart`, `UserPromptSubmit`), parses cleanly and then never fires;
/// knowing these names lets the diagnostic say "not run by metacodes" rather
/// than "not a hook event".
const UNDISPATCHED_EVENTS = [_][]const u8{
    "PostToolUseFailure", "Notification",     "UserPromptSubmit", "SessionStart",
    "SessionEnd",         "StopFailure",      "SubagentStart",    "SubagentStop",
    "PermissionRequest",  "PermissionDenied", "Setup",            "TeammateIdle",
    "TaskCreated",        "TaskCompleted",    "Elicitation",      "ElicitationResult",
    "ConfigChange",       "WorktreeCreate",   "WorktreeRemove",   "InstructionsLoaded",
    "CwdChanged",         "FileChanged",
};

/// What is wrong with a piece of hook configuration. Loading does not change
/// because of a problem - the broken piece is skipped as it always was - but
/// each skip is reported: a malformed hook never fails, it just never fires.
pub const ProblemKind = enum {
    /// The settings file is not valid JSON; none of its hooks load.
    invalid_json,
    /// `hooks` is not an object; none of the file's hooks load.
    hooks_not_object,
    /// A Claude Code event metacodes does not dispatch (`SessionStart`, ...).
    unsupported_event,
    /// A key that names no hook event at all (`PostToolUSE`).
    unknown_event,
    /// An event's value is not an array of entries; none of them load.
    event_not_array,
    /// An entry is not an object; skipped.
    entry_not_object,
    /// A tool event's `matcher` is not a string; the entry matches every tool.
    matcher_not_string,
    /// An entry's `hooks` is missing or not an array; the entry runs nothing.
    entry_hooks_not_array,
    /// An element of an entry's `hooks` is not an object; skipped.
    hook_not_object,
    /// `type` is not "command" (prompt, http and agent hooks are Claude Code's).
    unsupported_type,
    /// `command` is missing or not a string; the hook is skipped.
    missing_command,
    /// `timeout` is not a positive number of seconds, or exceeds the cap.
    invalid_timeout,
    /// A settings file metacodes reads, but not for hooks
    /// (`.claude/settings.local.json`, `--settings`), declares `hooks`.
    unread_settings_file,
    invalid_shell,
    invalid_args,
    unsupported_on_failure,
    powershell_without_shell,
    windows_syntax_without_shell,
};

pub const Problem = struct {
    kind: ProblemKind,
    /// The settings file.
    source: []const u8,
    /// JSON path of the offending value (`hooks.PreToolUse[0].hooks[1]`);
    /// "" when the problem concerns the whole file.
    location: []const u8,
    /// What is wrong and what happens because of it.
    message: []const u8,
};

/// Problems found while loading hooks: files in layer order; within a file,
/// undispatched event keys first, then each event in dispatch order. Owns every
/// string; the App keeps the latest load's report for `/hooks`.
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,
    problems: std.ArrayList(Problem) = .empty,

    pub fn init(child: std.mem.Allocator) Diagnostics {
        return .{ .arena = std.heap.ArenaAllocator.init(child) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn items(self: *const Diagnostics) []const Problem {
        return self.problems.items;
    }

    /// The first problem of `kind`, if any.
    pub fn find(self: *const Diagnostics, kind: ProblemKind) ?*const Problem {
        for (self.problems.items) |*problem| {
            if (problem.kind == kind) return problem;
        }
        return null;
    }
};

/// Where parsing reports: one settings file of a Diagnostics.
const Reporter = struct {
    diag: *Diagnostics,
    source: []const u8,
    windows: bool = builtin.os.tag == .windows,

    fn add(
        self: Reporter,
        kind: ProblemKind,
        comptime location_fmt: []const u8,
        location_args: anytype,
        comptime fmt: []const u8,
        args: anytype,
    ) error{OutOfMemory}!void {
        const a = self.diag.arena.allocator();
        try self.diag.problems.append(a, .{
            .kind = kind,
            .source = try a.dupe(u8, self.source),
            .location = try std.fmt.allocPrint(a, location_fmt, location_args),
            .message = try std.fmt.allocPrint(a, fmt, args),
        });
    }
};

/// One settings file's bytes, labelled for diagnostics.
pub const Layer = struct {
    path: []const u8,
    content: []const u8,
};

/// 从 settings JSON root 解析五类 hook 事件。无则返回空 set。
pub fn parse(alloc: std.mem.Allocator, root: std.json.Value) !HookSet {
    return parseReported(alloc, root, null);
}

fn parseReported(alloc: std.mem.Allocator, root: std.json.Value, rep: ?Reporter) !HookSet {
    var lists = [_][]const HookEntry{&.{}} ** EVENT_COUNT;
    errdefer for (lists) |list| freeEntries(alloc, list);

    if (root == .object) if (root.object.get("hooks")) |hooks_v| {
        if (hooks_v != .object) {
            if (rep) |r| try r.add(.hooks_not_object, "hooks", .{}, "`hooks` is not an object keyed by event name; none of this file's hooks load", .{});
        } else {
            if (rep) |r| try reportUnreadEvents(r, hooks_v.object);
            for (std.enums.values(Event)) |event| {
                lists[@intFromEnum(event)] = try parseEventArray(alloc, hooks_v.object.get(@tagName(event)), event, rep);
            }
        }
    };

    return HookSet{
        .pre_tool_use = lists[@intFromEnum(Event.PreToolUse)],
        .post_tool_use = lists[@intFromEnum(Event.PostToolUse)],
        .stop = lists[@intFromEnum(Event.Stop)],
        .pre_compact = lists[@intFromEnum(Event.PreCompact)],
        .post_compact = lists[@intFromEnum(Event.PostCompact)],
        .allocator = alloc,
    };
}

/// Every key of `hooks` that is not a dispatched event: its entries never run.
fn reportUnreadEvents(rep: Reporter, hooks: std.json.ObjectMap) error{OutOfMemory}!void {
    var it = hooks.iterator();
    while (it.next()) |kv| {
        const name = kv.key_ptr.*;
        if (std.meta.stringToEnum(Event, name) != null) continue;
        if (isUndispatchedEvent(name)) {
            try rep.add(.unsupported_event, "hooks.{s}", .{name}, "{s} is a Claude Code event metacodes does not run; these hooks never fire (metacodes runs {s})", .{ name, EVENT_LIST });
        } else if (eventIgnoringCase(name)) |event| {
            try rep.add(.unknown_event, "hooks.{s}", .{name}, "\"{s}\" is not a hook event (did you mean {s}?); these hooks never fire", .{ name, @tagName(event) });
        } else {
            try rep.add(.unknown_event, "hooks.{s}", .{name}, "\"{s}\" is not a hook event; these hooks never fire (metacodes runs {s})", .{ name, EVENT_LIST });
        }
    }
}

fn isUndispatchedEvent(name: []const u8) bool {
    for (UNDISPATCHED_EVENTS) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

fn eventIgnoringCase(name: []const u8) ?Event {
    for (std.enums.values(Event)) |event| {
        if (std.ascii.eqlIgnoreCase(@tagName(event), name)) return event;
    }
    return null;
}

/// metacodes loads hooks from `<project>/.claude/settings.json` and
/// `~/.claude/settings.json` only. A settings file it reads for permissions but
/// not for hooks (`.claude/settings.local.json`, `--settings`) that declares
/// `hooks` is reported instead of ignored silently. A file that is not valid
/// JSON is the settings loader's to report.
pub fn reportUnreadFile(
    alloc: std.mem.Allocator,
    diag: *Diagnostics,
    path: []const u8,
    content: []const u8,
) error{OutOfMemory}!void {
    var parsed = json_depth.parseFromSlice(std.json.Value, alloc, content, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer parsed.deinit();
    if (parsed.value != .object or parsed.value.object.get("hooks") == null) return;
    const rep = Reporter{ .diag = diag, .source = path };
    try rep.add(.unread_settings_file, "hooks", .{}, "metacodes loads hooks only from <project>/.claude/settings.json and ~/.claude/settings.json; these hooks never run", .{});
}

/// 跨层合并:把多层 settings JSON 文本各自 parse 后,5 类事件的 entry 全部并入一个 HookSet
/// (project 与 user 的 hook 并存,不互相覆盖)。解析失败的层跳过。owned,调用方 deinit。
/// 这是 app.loadHooks 的可测 seam——避免"parse 支持但 loadHooks 漏合并某类事件"静默失效。
/// `diag` 非 null 时,每个被跳过的层/事件/entry/hook 都记一条 Problem(加载语义不变)。
pub fn parseAndMerge(alloc: std.mem.Allocator, layers: []const Layer, diag: ?*Diagnostics) !HookSet {
    var pre: std.ArrayList(HookEntry) = .empty;
    var post: std.ArrayList(HookEntry) = .empty;
    var stop_l: std.ArrayList(HookEntry) = .empty;
    var pre_c: std.ArrayList(HookEntry) = .empty;
    var post_c: std.ArrayList(HookEntry) = .empty;
    errdefer {
        for (pre.items) |e| freeOneEntry(alloc, e);
        pre.deinit(alloc);
        for (post.items) |e| freeOneEntry(alloc, e);
        post.deinit(alloc);
        for (stop_l.items) |e| freeOneEntry(alloc, e);
        stop_l.deinit(alloc);
        for (pre_c.items) |e| freeOneEntry(alloc, e);
        pre_c.deinit(alloc);
        for (post_c.items) |e| freeOneEntry(alloc, e);
        post_c.deinit(alloc);
    }
    for (layers) |layer| {
        const rep: ?Reporter = if (diag) |d| .{ .diag = d, .source = layer.path } else null;
        var parsed = json_depth.parseFromSlice(std.json.Value, alloc, layer.content, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (rep) |r| try r.add(.invalid_json, "", .{}, "not valid JSON ({s}); none of this file's hooks load", .{@errorName(err)});
            continue;
        };
        defer parsed.deinit();
        var hs = try parseReported(alloc, parsed.value, rep);
        // **先预留容量(唯一可失败步),在任何 move 之前**——若 OOM,此时 hs 仍完整未移动,整份 deinit
        // 干净返回(不留"半移动"态致泄漏)。之后 appendSliceAssumeCapacity 不会失败。
        pre.ensureUnusedCapacity(alloc, hs.pre_tool_use.len) catch {
            hs.deinit();
            return error.OutOfMemory;
        };
        post.ensureUnusedCapacity(alloc, hs.post_tool_use.len) catch {
            hs.deinit();
            return error.OutOfMemory;
        };
        stop_l.ensureUnusedCapacity(alloc, hs.stop.len) catch {
            hs.deinit();
            return error.OutOfMemory;
        };
        pre_c.ensureUnusedCapacity(alloc, hs.pre_compact.len) catch {
            hs.deinit();
            return error.OutOfMemory;
        };
        post_c.ensureUnusedCapacity(alloc, hs.post_compact.len) catch {
            hs.deinit();
            return error.OutOfMemory;
        };
        // move 各类 entry 进合并列表(内层 matcher/commands 指针转移);只 free 外层数组,不 hs.deinit()。
        pre.appendSliceAssumeCapacity(hs.pre_tool_use);
        post.appendSliceAssumeCapacity(hs.post_tool_use);
        stop_l.appendSliceAssumeCapacity(hs.stop);
        pre_c.appendSliceAssumeCapacity(hs.pre_compact);
        post_c.appendSliceAssumeCapacity(hs.post_compact);
        alloc.free(hs.pre_tool_use);
        alloc.free(hs.post_tool_use);
        alloc.free(hs.stop);
        alloc.free(hs.pre_compact);
        alloc.free(hs.post_compact);
    }
    return HookSet{
        .pre_tool_use = try pre.toOwnedSlice(alloc),
        .post_tool_use = try post.toOwnedSlice(alloc),
        .stop = try stop_l.toOwnedSlice(alloc),
        .pre_compact = try pre_c.toOwnedSlice(alloc),
        .post_compact = try post_c.toOwnedSlice(alloc),
        .allocator = alloc,
    };
}

fn freeOneEntry(alloc: std.mem.Allocator, e: HookEntry) void {
    alloc.free(e.matcher);
    for (e.commands) |hook| freeHookCommand(alloc, hook);
    alloc.free(e.commands);
}

fn freeHookCommand(alloc: std.mem.Allocator, hook: HookCommand) void {
    alloc.free(hook.command);
    freeForm(alloc, hook.form);
}

fn freeForm(alloc: std.mem.Allocator, form: HookForm) void {
    switch (form) {
        .exec => |args| {
            for (args) |arg| alloc.free(arg);
            alloc.free(args);
        },
        .shell, .unrunnable => {},
    }
}

fn parseForm(alloc: std.mem.Allocator, hook: std.json.ObjectMap) error{OutOfMemory}!HookForm {
    if (hook.get("args")) |args_v| {
        if (args_v != .array) return .unrunnable;
        for (args_v.array.items) |item| if (item != .string) return .unrunnable;
        const args = try alloc.alloc([]const u8, args_v.array.items.len);
        var filled: usize = 0;
        errdefer {
            for (args[0..filled]) |arg| alloc.free(arg);
            alloc.free(args);
        }
        for (args_v.array.items, args) |item, *arg| {
            arg.* = try alloc.dupe(u8, item.string);
            filled += 1;
        }
        return .{ .exec = args };
    }
    const shell_v = hook.get("shell") orelse return .{ .shell = null };
    if (shell_v == .string) {
        if (std.meta.stringToEnum(HookShell, shell_v.string)) |shell| return .{ .shell = shell };
    }
    return .unrunnable;
}

/// 解析一个 hook 事件数组([{matcher, hooks:[{command}]}])为 HookEntry 切片。null/非数组 → 空。
/// 跳过的每一处经 `rep` 报告(非数组事件、非对象 entry、缺 hooks、缺 command……)。
fn parseEventArray(alloc: std.mem.Allocator, arr_v: ?std.json.Value, event: Event, rep: ?Reporter) ![]const HookEntry {
    var entries: std.ArrayList(HookEntry) = .empty;
    errdefer {
        for (entries.items) |e| freeOneEntry(alloc, e);
        entries.deinit(alloc);
    }
    const name = @tagName(event);
    const arr = arr_v orelse return entries.toOwnedSlice(alloc);
    if (arr != .array) {
        if (rep) |r| try r.add(.event_not_array, "hooks.{s}", .{name}, "not an array of {{\"matcher\", \"hooks\"}} entries; none of these hooks load", .{});
        return entries.toOwnedSlice(alloc);
    }
    for (arr.array.items, 0..) |item, ei| {
        if (item != .object) {
            if (rep) |r| try r.add(.entry_not_object, "hooks.{s}[{d}]", .{ name, ei }, "entry is not an object; skipped", .{});
            continue;
        }
        const matcher_v = item.object.get("matcher");
        if (rep) |r| if (matcher_v) |m| if (m != .string and event.filtersByMatcher()) {
            try r.add(.matcher_not_string, "hooks.{s}[{d}].matcher", .{ name, ei }, "matcher is not a string; the entry runs for every tool", .{});
        };
        const matcher = if (matcher_v) |m|
            (if (m == .string) try alloc.dupe(u8, m.string) else try alloc.dupe(u8, "*"))
        else
            try alloc.dupe(u8, "*");
        errdefer alloc.free(matcher);

        var cmds: std.ArrayList(HookCommand) = .empty;
        errdefer {
            for (cmds.items) |hook| freeHookCommand(alloc, hook);
            cmds.deinit(alloc);
        }
        const hooks_v = item.object.get("hooks");
        if (hooks_v != null and hooks_v.? == .array) {
            for (hooks_v.?.array.items, 0..) |h, hi| {
                if (h != .object) {
                    if (rep) |r| try r.add(.hook_not_object, "hooks.{s}[{d}].hooks[{d}]", .{ name, ei, hi }, "hook is not an object; skipped", .{});
                    continue;
                }
                if (rep) |r| try reportHookShape(r, h.object, name, ei, hi);
                const cmd_v = h.object.get("command") orelse continue;
                if (cmd_v != .string) continue;
                if (rep) |r| try reportHookForm(r, h.object, cmd_v.string, event, ei, hi);
                const form = try parseForm(alloc, h.object);
                const cmd = alloc.dupe(u8, cmd_v.string) catch |err| {
                    freeForm(alloc, form);
                    return err;
                };
                const hook: HookCommand = .{ .command = cmd, .timeout_ms = parseTimeoutMs(h.object.get("timeout")), .form = form };
                cmds.append(alloc, hook) catch |err| {
                    freeHookCommand(alloc, hook);
                    return err;
                };
            }
        } else if (rep) |r| {
            const what = if (hooks_v == null) "missing" else "not an array";
            try r.add(.entry_hooks_not_array, "hooks.{s}[{d}].hooks", .{ name, ei }, "`hooks` is {s}; the entry runs nothing", .{what});
        }
        const owned_cmds = try cmds.toOwnedSlice(alloc);
        entries.append(alloc, .{ .matcher = matcher, .commands = owned_cmds }) catch |err| {
            for (owned_cmds) |hook| freeHookCommand(alloc, hook);
            alloc.free(owned_cmds);
            return err;
        };
    }
    return entries.toOwnedSlice(alloc);
}

/// `type`, `command` and `timeout` of one hook object. One problem per field;
/// a hook skipped for its type is not reported again for its missing command.
fn reportHookShape(rep: Reporter, hook: std.json.ObjectMap, event: []const u8, entry: usize, index: usize) error{OutOfMemory}!void {
    const command_v = hook.get("command");
    const has_command = command_v != null and command_v.? == .string;
    if (hook.get("type")) |type_v| {
        if (type_v != .string or !std.mem.eql(u8, type_v.string, "command")) {
            const shown = if (type_v == .string) type_v.string else @tagName(type_v);
            const consequence = if (has_command) "its command still runs as a command hook" else "skipped";
            try rep.add(.unsupported_type, "hooks.{s}[{d}].hooks[{d}].type", .{ event, entry, index }, "type \"{s}\" is not supported (metacodes runs only \"command\" hooks); {s}", .{ shown, consequence });
            if (!has_command) return;
        }
    }
    if (command_v) |value| {
        if (value != .string) {
            try rep.add(.missing_command, "hooks.{s}[{d}].hooks[{d}].command", .{ event, entry, index }, "command is not a string; skipped", .{});
            return;
        }
    } else {
        try rep.add(.missing_command, "hooks.{s}[{d}].hooks[{d}]", .{ event, entry, index }, "no `command`; skipped", .{});
        return;
    }
    const timeout_v = hook.get("timeout") orelse return;
    const seconds: f64 = switch (timeout_v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => {
            try rep.add(.invalid_timeout, "hooks.{s}[{d}].hooks[{d}].timeout", .{ event, entry, index }, "timeout is not a number of seconds; the default {d} s applies", .{@divExact(HOOK_TIMEOUT_MS, 1000)});
            return;
        },
    };
    if (!(seconds > 0)) {
        try rep.add(.invalid_timeout, "hooks.{s}[{d}].hooks[{d}].timeout", .{ event, entry, index }, "timeout is not positive; the default {d} s applies", .{@divExact(HOOK_TIMEOUT_MS, 1000)});
    } else if (seconds > @as(f64, @floatFromInt(MAX_HOOK_TIMEOUT_S))) {
        try rep.add(.invalid_timeout, "hooks.{s}[{d}].hooks[{d}].timeout", .{ event, entry, index }, "timeout {d} s exceeds the {d} s cap; {d} s applies", .{ seconds, MAX_HOOK_TIMEOUT_S, MAX_HOOK_TIMEOUT_S });
    }
}

fn reportHookForm(rep: Reporter, hook: std.json.ObjectMap, command: []const u8, event: Event, entry: usize, index: usize) error{OutOfMemory}!void {
    const name = @tagName(event);
    const cannot_run = if (event == .PreToolUse) "it cannot run, so every tool call it matches is blocked" else "it cannot run and is skipped";
    if (hook.get("args")) |args_v| {
        const strings = args_v == .array and for (args_v.array.items) |item| {
            if (item != .string) break false;
        } else true;
        if (!strings) try rep.add(.invalid_args, "hooks.{s}[{d}].hooks[{d}].args", .{ name, entry, index }, "args is not a list of strings; {s}", .{cannot_run});
    } else if (hook.get("shell")) |shell_v| {
        const valid = shell_v == .string and std.meta.stringToEnum(HookShell, shell_v.string) != null;
        if (!valid) {
            const shown = if (shell_v == .string) shell_v.string else @tagName(shell_v);
            try rep.add(.invalid_shell, "hooks.{s}[{d}].hooks[{d}].shell", .{ name, entry, index }, "shell \"{s}\" is not \"bash\" or \"powershell\"; {s}", .{ shown, cannot_run });
        }
    } else if (rep.windows) {
        const verdict = if (event == .PreToolUse) ", where only exit 0 or 2 counts as its verdict" else "";
        switch (windowsShape(command)) {
            .powershell, .powershell_program => try rep.add(.powershell_without_shell, "hooks.{s}[{d}].hooks[{d}]", .{ name, entry, index }, "looks written for PowerShell or cmd and has no \"shell\", so it runs in PowerShell{s}; add \"shell\": \"powershell\"", .{verdict}),
            .windows_syntax => try rep.add(.windows_syntax_without_shell, "hooks.{s}[{d}].hooks[{d}]", .{ name, entry, index }, "uses Windows syntax and has no \"shell\", so it runs in sh{s}; add \"shell\": \"powershell\" or \"shell\": \"bash\"", .{verdict}),
            .none, .posix => {},
        }
    }
    if (hook.get("onFailure") != null) {
        const what = if (event == .PreToolUse) "a PreToolUse hook that cannot run, times out or gives no complete verdict blocks the tool call either way" else "a failed hook does not stop anything";
        try rep.add(.unsupported_on_failure, "hooks.{s}[{d}].hooks[{d}].onFailure", .{ name, entry, index }, "onFailure is not supported and is ignored; {s}", .{what});
    }
}

const POWERSHELL_VERBS = [_][]const u8{
    "Add",  "Clear",  "ConvertFrom", "ConvertTo", "Copy",    "Export", "ForEach", "Format",
    "Get",  "Import", "Invoke",      "Join",      "Measure", "Move",   "New",     "Out",
    "Read", "Remove", "Resolve",     "Select",    "Set",     "Sort",   "Split",   "Start",
    "Stop", "Test",   "Wait",        "Where",     "Write",
};

pub fn looksLikePowerShell(command: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, command, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "& ")) return true;
    for ([_][]const u8{ "$env:", "$lastexitcode", "[console]::" }) |marker| {
        if (std.ascii.indexOfIgnoreCase(command, marker) != null) return true;
    }
    var at: usize = 0;
    while (at < command.len) : (at += 1) {
        if (at != 0 and std.mem.indexOfScalar(u8, ";|{(\n", command[at - 1]) == null) continue;
        const statement = std.mem.trimStart(u8, command[at..], " \t\r");
        if (startsWithCmdlet(statement)) return true;
    }
    return false;
}

pub const WindowsShape = enum { none, posix, windows_syntax, powershell, powershell_program };

pub fn windowsShape(command: []const u8) WindowsShape {
    if (looksLikePowerShell(command)) return .powershell;
    const program = firstWord(command);
    for ([_][]const u8{ "powershell", "powershell.exe", "pwsh", "pwsh.exe", "cmd", "cmd.exe" }) |name| {
        if (std.ascii.eqlIgnoreCase(program, name)) return .powershell_program;
    }
    if (std.ascii.endsWithIgnoreCase(program, ".ps1")) return .powershell_program;
    return if (hasWindowsSyntax(command)) .windows_syntax else .posix;
}

fn firstWord(command: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, command, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, " \t\r\n;|&") orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], "\"'");
}

const WINDOWS_PATH_EXTENSIONS = [_][]const u8{ ".js", ".mjs", ".cjs", ".ts", ".py", ".rb", ".pl", ".sh", ".exe", ".com", ".ps1", ".bat", ".cmd" };

fn isWindowsRelativePath(word: []const u8) bool {
    var separated = false;
    for (word, 0..) |c, i| {
        if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-.\\/:%$", c) != null)) return false;
        if (c == '\\' and i + 1 < word.len and (std.ascii.isAlphanumeric(word[i + 1]) or word[i + 1] == '_')) separated = true;
    }
    if (!separated) return false;
    if (std.mem.startsWith(u8, word, "..\\")) return true;
    for (WINDOWS_PATH_EXTENSIONS) |ext| {
        if (std.ascii.endsWithIgnoreCase(word, ext)) return true;
    }
    return false;
}

fn hasWindowsSyntax(command: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, command, " \t\r\n");
    while (words.next()) |word| {
        if (isWindowsRelativePath(std.mem.trim(u8, word, "\"'"))) return true;
    }
    for (command, 0..) |c, i| {
        const word_start = i == 0 or std.mem.indexOfScalar(u8, " \t\r\n\"'=;|&(", command[i - 1]) != null;
        if (std.ascii.isAlphabetic(c) and i + 2 < command.len and command[i + 1] == ':' and command[i + 2] == '\\' and word_start) return true;
        if (c == '.' and i + 1 < command.len and command[i + 1] == '\\' and word_start) return true;
        if (c == '.') {
            for ([_][]const u8{ "ps1", "bat", "cmd" }) |ext| {
                const rest = command[i + 1 ..];
                if (rest.len < ext.len or !std.ascii.eqlIgnoreCase(rest[0..ext.len], ext)) continue;
                if (rest.len == ext.len or !(std.ascii.isAlphanumeric(rest[ext.len]) or rest[ext.len] == '.' or rest[ext.len] == '_')) return true;
            }
        }
    }
    return false;
}

fn startsWithCmdlet(text: []const u8) bool {
    for (POWERSHELL_VERBS) |verb| {
        if (text.len > verb.len + 1 and std.mem.startsWith(u8, text, verb) and text[verb.len] == '-' and std.ascii.isUpper(text[verb.len + 1])) return true;
    }
    return false;
}

/// `"timeout"`(秒,Claude Code 语义):正数 → ms,封顶 MAX_HOOK_TIMEOUT_S;缺省/非法 → 0(默认)。
fn parseTimeoutMs(value: ?std.json.Value) u32 {
    const v = value orelse return 0;
    const seconds: f64 = switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => return 0,
    };
    if (!(seconds > 0)) return 0;
    const capped = @min(seconds, @as(f64, @floatFromInt(MAX_HOOK_TIMEOUT_S)));
    return @intFromFloat(capped * 1000.0);
}

/// matcher 是否匹配 tool_name。"" / "*" = 所有;"A|B" = A 或 B;否则精确。
pub fn matcherMatches(matcher: []const u8, tool_name: []const u8) bool {
    const m = std.mem.trim(u8, matcher, " \t");
    if (m.len == 0 or std.mem.eql(u8, m, "*")) return true;
    var it = std.mem.splitScalar(u8, m, '|');
    while (it.next()) |part| {
        if (std.mem.eql(u8, std.mem.trim(u8, part, " \t"), tool_name)) return true;
    }
    return false;
}

/// PreToolUse 完整结果:block 决策 + 可选改写后的工具输入(hook stdout 的 updatedInput,owned)。
pub const PreHookResult = struct {
    outcome: PreHookOutcome = .proceed,
    /// hook 改写后的 tool_input(owned by caller allocator)。null=不改写,沿用原 input。
    modified_input: ?[]u8 = null,

    pub fn decision(self: PreHookResult) HookDecision {
        return switch (self.outcome) {
            .proceed => .proceed,
            .block, .lost => .block,
        };
    }
};

pub const PreHookOutcome = union(enum) {
    proceed,
    block,
    lost: LostVerdict,
};

pub const LostCause = union(enum) {
    timed_out: struct { limit_ms: i64 },
    budget_exhausted,
    not_started,
    not_parsed,
    unrunnable,
    strict_exit: struct { code: u8, reason: StrictReason },
    output_cut_off,
    ended_unexpectedly,
    aborted,
    unreadable,
    out_of_memory,
};

pub const StrictReason = enum { no_sh, guessed_powershell, windows_syntax, sh_without_shell };

pub fn strictVerdictLost(reason: StrictReason, exit_code: u8) bool {
    return switch (reason) {
        .no_sh, .guessed_powershell, .windows_syntax => exit_code != 0 and exit_code != 2,
        .sh_without_shell => exit_code == 126 or exit_code == 127,
    };
}

pub const LostVerdict = struct {
    command: []const u8,
    cause: LostCause,

    const shown_command_bytes: usize = 120;

    pub fn format(self: LostVerdict, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll("PreToolUse hook `");
        const shown = utf8Prefix(self.command, shown_command_bytes);
        for (shown) |byte| try w.writeByte(if (byte < 0x20 or byte == 0x7f or byte == '`') ' ' else byte);
        if (shown.len < self.command.len) try w.writeAll("...");
        try w.writeAll("` ");
        switch (self.cause) {
            .timed_out => |t| {
                try w.writeAll("timed out after ");
                if (@rem(t.limit_ms, 1000) == 0) try w.print("{d} s", .{@divTrunc(t.limit_ms, 1000)}) else try w.print("{d} ms", .{t.limit_ms});
                try w.writeAll("; the tool call was blocked. Raise the hook's \"timeout\" in settings if it needs longer.");
            },
            .budget_exhausted => try w.writeAll("did not run: the PreToolUse hooks of this tool call used up their shared time; the tool call was blocked."),
            .not_started => try w.writeAll("could not be started; the tool call was blocked."),
            .not_parsed => try w.writeAll("could not be parsed by PowerShell, so it did not run; the tool call was blocked."),
            .unrunnable => try w.writeAll("has a \"shell\" or \"args\" value it cannot run with (see /hooks); the tool call was blocked."),
            .strict_exit => |strict| switch (strict.reason) {
                .no_sh => try w.print("ran in PowerShell because neither Git Bash nor the bundled sh was found, so only exit 0 or 2 counts as its verdict; it exited {d} and the tool call was blocked.", .{strict.code}),
                .guessed_powershell => try w.print("looks written for PowerShell or cmd and has no \"shell\", so it ran in PowerShell, where only exit 0 or 2 counts as its verdict; it exited {d} and the tool call was blocked. Add \"shell\": \"powershell\" to the hook.", .{strict.code}),
                .windows_syntax => try w.print("has no \"shell\" and uses Windows syntax, so in sh only exit 0 or 2 counts as its verdict; it exited {d} and the tool call was blocked. Add \"shell\": \"powershell\" or \"shell\": \"bash\" to the hook.", .{strict.code}),
                .sh_without_shell => try w.print("has no \"shell\" and its command could not be run in sh (exit {d}); the tool call was blocked. Add \"shell\": \"powershell\" or \"shell\": \"bash\" to the hook.", .{strict.code}),
            },
            .output_cut_off => try w.print("wrote more than {d} bytes, so its verdict was cut off; the tool call was blocked.", .{HOOK_OUTPUT_MAX_BYTES}),
            .ended_unexpectedly => try w.writeAll("did not run to completion; the tool call was blocked."),
            .aborted => try w.writeAll("was stopped before it gave a verdict; the tool call was blocked."),
            .unreadable => try w.writeAll("output could not be read; the tool call was blocked."),
            .out_of_memory => try w.writeAll("could not run for lack of memory; the tool call was blocked."),
        }
    }
};

/// 跑所有匹配 tool_name 的 PreToolUse hook,返回 block 决策 + 最后一个 updatedInput 改写(P0.2)。
/// 任一 block → decision=.block(立即停,已 owned 的 modified_input 一并返回由调用方释放/忽略)。
/// 多个 hook 都给 updatedInput → 后者覆盖前者(串行链式改写)。
pub fn runPreToolUseFull(
    set: *const HookSet,
    alloc: std.mem.Allocator,
    tool_name: []const u8,
    args: []const u8,
    abort: ?*const AbortSignal,
) PreHookResult {
    return runPreToolUseFullWithBudget(set, alloc, tool_name, args, abort, Budget.startFor(set.pre_tool_use, tool_name));
}

/// 内部实现,budget 可注入(测试用过期 deadline 断言跳过语义,免真 sleep)。
fn runPreToolUseFullWithBudget(
    set: *const HookSet,
    alloc: std.mem.Allocator,
    tool_name: []const u8,
    args: []const u8,
    abort: ?*const AbortSignal,
    budget: Budget,
) PreHookResult {
    var out = PreHookResult{};
    const first_command = firstPreCommand(set, tool_name) orelse return out;

    var stdin_builder: std.Io.Writer.Allocating = .init(alloc);
    defer stdin_builder.deinit();
    const stdin_json = preStdin(alloc, &stdin_builder, tool_name, args) catch return lose(out, first_command, .out_of_memory);
    defer alloc.free(stdin_json);

    for (set.pre_tool_use) |entry| {
        if (!matcherMatches(entry.matcher, tool_name)) continue;
        for (entry.commands) |hook| {
            const cmd = hook.command;
            const limit = budget.hookLimit(hook.timeoutMs()) orelse return lose(out, cmd, .budget_exhausted);
            var r = switch (runOneHookFull(alloc, hook, stdin_json, limit, abort, false)) {
                .answered => |answer| answer,
                .cut_short => |cut| blk: {
                    if (cut.partial.decision == .block) break :blk cut.partial;
                    cut.partial.deinit(alloc);
                    return lose(out, cmd, cut.cause);
                },
                .failed => |cause| return lose(out, cmd, cause),
            };
            if (r.strict) |reason| if (r.decision != .block and strictVerdictLost(reason, r.exit_code)) {
                r.deinit(alloc);
                return lose(out, cmd, .{ .strict_exit = .{ .code = r.exit_code, .reason = reason } });
            };
            // 链式改写:新 updatedInput 覆盖旧的(释放旧)。
            if (r.updated_input) |ui| {
                if (out.modified_input) |old| alloc.free(old);
                out.modified_input = ui;
                r.updated_input = null; // 所有权已转给 out
            }
            if (r.additional_context) |ac| alloc.free(ac); // PreToolUse 不消费 additionalContext
            if (r.decision == .block) {
                log.warn("hook", "PreToolUse blocked tool={s} by hook: {s}", .{ tool_name, cmd });
                out.outcome = .block;
                return out;
            }
        }
    }
    return out;
}

fn firstPreCommand(set: *const HookSet, tool_name: []const u8) ?[]const u8 {
    for (set.pre_tool_use) |entry| {
        if (!matcherMatches(entry.matcher, tool_name)) continue;
        if (entry.commands.len > 0) return entry.commands[0].command;
    }
    return null;
}

fn preStdin(alloc: std.mem.Allocator, builder: *std.Io.Writer.Allocating, tool_name: []const u8, args: []const u8) error{ WriteFailed, OutOfMemory }![]u8 {
    try builder.writer.writeAll("{\"hook_event_name\":\"PreToolUse\",\"tool_name\":");
    try util_json.writeJsonString(&builder.writer, tool_name);
    try builder.writer.writeAll(",\"tool_input\":");
    try writeJsonValueOrString(&builder.writer, alloc, args);
    try builder.writer.writeByte('}');
    return builder.toOwnedSlice();
}

fn postStdin(alloc: std.mem.Allocator, builder: *std.Io.Writer.Allocating, tool_name: []const u8, args: []const u8, tool_response: []const u8) error{ WriteFailed, OutOfMemory }![]u8 {
    try builder.writer.writeAll("{\"hook_event_name\":\"PostToolUse\",\"tool_name\":");
    try util_json.writeJsonString(&builder.writer, tool_name);
    try builder.writer.writeAll(",\"tool_input\":");
    try writeJsonValueOrString(&builder.writer, alloc, args);
    try builder.writer.writeAll(",\"tool_response\":");
    try writeJsonValueOrString(&builder.writer, alloc, tool_response);
    try builder.writer.writeByte('}');
    return builder.toOwnedSlice();
}

fn writeJsonValueOrString(w: *std.Io.Writer, alloc: std.mem.Allocator, raw: []const u8) error{ WriteFailed, OutOfMemory }!void {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len > 0 and std.unicode.utf8ValidateSlice(trimmed) and try std.json.validate(alloc, trimmed)) {
        try w.writeAll(trimmed);
        return;
    }
    try util_json.writeJsonString(w, raw);
}

fn lose(out: PreHookResult, command: []const u8, cause: LostCause) PreHookResult {
    const lost: LostVerdict = .{ .command = command, .cause = cause };
    log.warn("hook", "{f}", .{lost});
    return .{ .outcome = .{ .lost = lost }, .modified_input = out.modified_input };
}

/// 兼容旧接口(decision.zig 用):只要 block 决策,丢弃改写。
pub fn runPreToolUse(
    set: *const HookSet,
    alloc: std.mem.Allocator,
    tool_name: []const u8,
    args: []const u8,
) HookDecision {
    const r = runPreToolUseFull(set, alloc, tool_name, args, null);
    if (r.modified_input) |mi| alloc.free(mi);
    return r.decision();
}

/// 跑所有匹配 tool_name 的 PostToolUse hook(工具执行后,P0.2)。喂 {tool_name, tool_input, tool_response}。
/// 收集各 hook stdout 的 additionalContext,拼成一段注入下一轮模型的补充上下文(owned,调用方 free)。
/// 无匹配 / 无 additionalContext → null。block 决策在此仅记 warn(PostToolUse 不拦执行,已执行完)。
pub fn runPostToolUse(
    set: *const HookSet,
    alloc: std.mem.Allocator,
    tool_name: []const u8,
    args: []const u8,
    tool_response: []const u8,
    abort: ?*const AbortSignal,
) ?[]u8 {
    if (!set.hasPost()) return null;

    var stdin_builder: std.Io.Writer.Allocating = .init(alloc);
    defer stdin_builder.deinit();
    const stdin_json = postStdin(alloc, &stdin_builder, tool_name, args, tool_response) catch return null;
    defer alloc.free(stdin_json);

    const budget = Budget.startFor(set.post_tool_use, tool_name);
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(alloc);
    outer: for (set.post_tool_use) |entry| {
        if (!matcherMatches(entry.matcher, tool_name)) continue;
        for (entry.commands) |hook| {
            const limit = budget.hookLimit(hook.timeoutMs()) orelse {
                log.warn("hook", "PostToolUse total budget exhausted, skipping remaining hooks (tool={s})", .{tool_name});
                break :outer;
            };
            const r = runOneHookFull(alloc, hook, stdin_json, limit, abort, false).output() orelse continue;
            defer if (r.updated_input) |ui| alloc.free(ui); // PostToolUse 不消费 updatedInput
            if (r.additional_context) |ac| {
                defer alloc.free(ac);
                if (acc.items.len > 0) acc.append(alloc, '\n') catch {};
                acc.appendSlice(alloc, ac) catch {};
            }
            if (r.decision == .block) {
                log.warn("hook", "PostToolUse hook requested block (post-exec, advisory) tool={s}", .{tool_name});
            }
        }
    }
    return finalizeAdditionalContext(alloc, &acc);
}

/// 生命周期 hook 通用 runner(Stop / PreCompact / PostCompact —— 无 tool matcher,全触发)。
/// `stdin_json` 由调用方按事件构造(含 hook_event_name)。所有 entry 的所有 command 都 spawn,
/// 收集各自 stdout 的 additionalContext 拼接返回(owned,调用方 free;无则 null)。
/// **非阻塞**:block 决策仅记 warn(生命周期 hook 不拦控制流,side-effect 为主)。
/// Stop 通常忽略返回值(纯 side-effect 如记忆提取);PostCompact 消费返回值(注入下轮上下文)。
pub fn runLifecycleHooks(
    entries: []const HookEntry,
    alloc: std.mem.Allocator,
    event_name: []const u8,
    stdin_json: []const u8,
) ?[]u8 {
    if (entries.len == 0) return null;
    const budget = Budget.startFor(entries, null);
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(alloc);
    outer: for (entries) |entry| {
        for (entry.commands) |hook| {
            const limit = budget.hookLimit(hook.timeoutMs()) orelse {
                log.warn("hook", "{s} total budget exhausted, skipping remaining hooks", .{event_name});
                break :outer;
            };
            const r = runOneHookFull(alloc, hook, stdin_json, limit, null, false).output() orelse continue;
            defer if (r.updated_input) |ui| alloc.free(ui); // 生命周期 hook 不消费 updatedInput
            if (r.additional_context) |ac| {
                defer alloc.free(ac);
                if (acc.items.len > 0) acc.append(alloc, '\n') catch {};
                acc.appendSlice(alloc, ac) catch {};
            }
            if (r.decision == .block) {
                log.warn("hook", "{s} hook requested block (advisory, lifecycle hook does not gate)", .{event_name});
            }
        }
    }
    return finalizeAdditionalContext(alloc, &acc);
}

/// 单 hook 的完整结果:block 决策 + updatedInput(owned)+ additionalContext(owned)。
const OneHookResult = struct {
    decision: HookDecision = .proceed,
    updated_input: ?[]u8 = null,
    additional_context: ?[]u8 = null,
    /// 仅 `capture_reason` 时填:block 的理由(stdout `reason` 字段,缺省取 exit 2 的 stderr)。owned。
    reason: ?[]u8 = null,
    exit_code: u8 = 0,
    strict: ?StrictReason = null,

    fn deinit(self: OneHookResult, alloc: std.mem.Allocator) void {
        if (self.updated_input) |ui| alloc.free(ui);
        if (self.additional_context) |ac| alloc.free(ac);
        if (self.reason) |r| alloc.free(r);
    }
};

const HookRun = union(enum) {
    answered: OneHookResult,
    cut_short: struct { partial: OneHookResult, cause: LostCause },
    failed: LostCause,

    fn output(self: HookRun) ?OneHookResult {
        return switch (self) {
            .answered => |result| result,
            .cut_short => |cut| cut.partial,
            .failed => null,
        };
    }
};

const HOOK_OUTPUT_MAX_BYTES: usize = 1024 * 1024;
const MAX_ADDITIONAL_CONTEXT_BYTES: usize = 16 * 1024;

fn capAdditionalContext(alloc: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(text)) {
        return capValidUtf8AdditionalContext(alloc, text);
    }
    var repaired_writer: std.Io.Writer.Allocating = .init(alloc);
    defer repaired_writer.deinit();
    util_json.writeUtf8Repaired(&repaired_writer.writer, text) catch return error.OutOfMemory;
    const repaired = try repaired_writer.toOwnedSlice();
    defer alloc.free(repaired);
    return capValidUtf8AdditionalContext(alloc, repaired);
}

fn capValidUtf8AdditionalContext(alloc: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    if (text.len <= MAX_ADDITIONAL_CONTEXT_BYTES) return alloc.dupe(u8, text);
    const kept = utf8Prefix(text, MAX_ADDITIONAL_CONTEXT_BYTES);
    const omitted = text.len - kept.len;
    return std.fmt.allocPrint(alloc, "{s}\n...[additionalContext truncated: omitted {d} of {d} bytes (16 KiB limit)]", .{ kept, omitted, text.len });
}

fn finalizeAdditionalContext(alloc: std.mem.Allocator, acc: *std.ArrayList(u8)) ?[]u8 {
    if (acc.items.len == 0) return null;
    return capAdditionalContext(alloc, acc.items) catch null;
}
const STARTED_MARK = "\x1e";

const POWERSHELL_EXIT_TAIL =
    "\n$__mc_ok = $?\n" ++
    "if ($__mc_ok) { exit 0 }\n" ++
    "if ($LASTEXITCODE -is [int] -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE }\n" ++
    "exit 1\n";

pub var test_hook_shells: if (builtin.is_test) ?shell_mod.HookShells else void = if (builtin.is_test) null else {};
var test_before_start: if (builtin.is_test) []const u8 else void = if (builtin.is_test) "" else {};

fn hookShells() shell_mod.HookShells {
    if (comptime builtin.is_test) {
        if (test_hook_shells) |forced| return forced;
    }
    return shell_mod.detectHookShells();
}

const Launch = union(enum) {
    shell: struct { shell: shell_mod.Shell, strict: ?StrictReason = null },
    exec: []const []const u8,
    no_shell,
    unrunnable,
};

fn chooseLaunch(hook: HookCommand, shells: shell_mod.HookShells, windows: bool) Launch {
    const requested = switch (hook.form) {
        .exec => |args| return .{ .exec = args },
        .unrunnable => return .unrunnable,
        .shell => |requested| requested,
    };
    if (requested == .powershell) {
        return if (shells.powershell) |ps| .{ .shell = .{ .shell = ps } } else .no_shell;
    }
    const shape: WindowsShape = if (requested == null and windows) windowsShape(hook.command) else .none;
    if (shape == .powershell or shape == .powershell_program) {
        if (shells.powershell) |ps| return .{ .shell = .{ .shell = ps, .strict = .guessed_powershell } };
    }
    if (shells.sh) |sh| return .{ .shell = .{ .shell = sh, .strict = switch (shape) {
        .none => null,
        .posix => .sh_without_shell,
        .windows_syntax, .powershell, .powershell_program => .windows_syntax,
    } } };
    if (shells.powershell) |ps| return .{ .shell = .{ .shell = ps, .strict = .no_sh } };
    return .no_shell;
}

fn startedMarkCommand(kind: shell_mod.ShellType) ?[]const u8 {
    return switch (kind) {
        .sh, .bash, .busybox => "printf '\\036'\n",
        .powershell => "[Console]::Out.Write([char]30); [Console]::Out.Flush(); ",
        .cmd => null,
    };
}

fn withoutBom(stdout: []const u8) []const u8 {
    const bom = "\xEF\xBB\xBF";
    return if (std.mem.startsWith(u8, stdout, bom)) stdout[bom.len..] else stdout;
}

fn startedMarkSeen(stdout: []const u8) bool {
    return std.mem.startsWith(u8, withoutBom(stdout), STARTED_MARK);
}

fn afterStartedMark(stdout: []const u8) []const u8 {
    const rest = withoutBom(stdout);
    return if (std.mem.startsWith(u8, rest, STARTED_MARK)) rest[STARTED_MARK.len..] else rest;
}

const EXEC_PATHEXT = ".COM;.EXE";

fn resolveExecutable(command: []const u8, out: []u8) ?[]const u8 {
    const lookup = platform.exe_lookup;
    if (builtin.os.tag != .windows) return lookup.lookup(command, out);
    const path_env = platform.paths.envOwned(std.heap.page_allocator, "PATH") catch null;
    defer if (path_env) |p| std.heap.page_allocator.free(p);
    const found = lookup.lookupWith(.windows, command, path_env orelse "", EXEC_PATHEXT, lookup.realProbe, null, out) orelse return null;
    const name = std.mem.trimEnd(u8, found, ". ");
    for ([_][]const u8{ ".cmd", ".bat" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(name, ext)) return null;
    }
    return found;
}

const Argv = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const ?[*:0]const u8,
    marked: bool,
    powershell: bool,

    fn deinit(self: *Argv) void {
        self.arena.deinit();
    }
};

const ArgvError = error{ OutOfMemory, NotFound };

fn buildArgv(alloc: std.mem.Allocator, hook: HookCommand, launch: Launch) ArgvError!Argv {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    switch (launch) {
        .no_shell, .unrunnable => unreachable,
        .exec => |args| {
            var path_buf: [platform.exe_lookup.max_exe_path_bytes]u8 = undefined;
            const program = resolveExecutable(hook.command, &path_buf) orelse return error.NotFound;
            const argv = try arena.alloc(?[*:0]const u8, args.len + 2);
            argv[0] = (try arena.dupeZ(u8, program)).ptr;
            for (args, argv[1 .. args.len + 1]) |arg, *slot| slot.* = (try arena.dupeZ(u8, arg)).ptr;
            argv[args.len + 1] = null;
            return .{ .arena = arena_state, .argv = argv, .marked = false, .powershell = false };
        },
        .shell => |chosen| {
            const mark = startedMarkCommand(chosen.shell.kind);
            const powershell = chosen.shell.kind == .powershell;
            const before_start: []const u8 = if (comptime builtin.is_test) test_before_start else "";
            const tail: []const u8 = if (powershell) POWERSHELL_EXIT_TAIL else "";
            const marked = try std.mem.concat(arena, u8, &.{ before_start, mark orelse "", hook.command, tail });
            const cmd_z = try shell_mod.wrapCommand(arena, chosen.shell, marked);
            var exec_args: shell_mod.ExecArgs = undefined;
            shell_mod.deriveExecArgs(chosen.shell, cmd_z.ptr, &exec_args);
            const argv = try arena.dupe(?[*:0]const u8, exec_args[0..]);
            return .{ .arena = arena_state, .argv = argv, .marked = mark != null, .powershell = powershell };
        },
    }
}

/// Stop hook 的合成结果:任一 hook block → blocked;各 block 的理由按序换行拼接(owned)。
pub const StopResult = struct {
    blocked: bool = false,
    reason: ?[]u8 = null,

    pub fn deinit(self: *StopResult, alloc: std.mem.Allocator) void {
        if (self.reason) |r| alloc.free(r);
        self.* = .{};
    }
};

/// Stop 事件 runner(唯一 gate 控制流的生命周期事件,语义对齐 Claude Code):所有 entry 的所有命令都跑
/// (side-effect hook 照常生效),收集 block 决策与理由。是否据此续跑、续几次由调用方的预算决定
/// (`check_gate.stopContinues`)。abort 可中断正在跑的 hook。
pub fn runStopHooks(
    entries: []const HookEntry,
    alloc: std.mem.Allocator,
    stdin_json: []const u8,
    abort: ?*const AbortSignal,
) StopResult {
    var out = StopResult{};
    if (entries.len == 0) return out;
    const budget = Budget.startFor(entries, null);
    var reasons: std.ArrayList(u8) = .empty;
    defer reasons.deinit(alloc);
    outer: for (entries) |entry| {
        for (entry.commands) |hook| {
            const limit = budget.hookLimit(hook.timeoutMs()) orelse {
                log.warn("hook", "Stop total budget exhausted, skipping remaining hooks", .{});
                break :outer;
            };
            const r = runOneHookFull(alloc, hook, stdin_json, limit, abort, true).output() orelse continue;
            defer if (r.updated_input) |ui| alloc.free(ui);
            defer if (r.additional_context) |ac| alloc.free(ac);
            defer if (r.reason) |reason| alloc.free(reason);
            if (r.decision != .block) continue;
            out.blocked = true;
            log.info("hook", "Stop hook blocked the stop: {s}", .{hook.command});
            if (r.reason) |reason| {
                if (reasons.items.len > 0) reasons.append(alloc, '\n') catch {};
                const room = MAX_REASON_BYTES -| reasons.items.len;
                reasons.appendSlice(alloc, utf8Prefix(reason, room)) catch {};
            }
        }
    }
    if (reasons.items.len > 0) out.reason = reasons.toOwnedSlice(alloc) catch null;
    return out;
}

/// `text` 的前 `cap` 字节,截在 UTF-8 码点边界上。
fn utf8Prefix(text: []const u8, cap: usize) []const u8 {
    if (text.len <= cap) return text;
    var end = cap;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

/// 跑单个 hook:把 stdin_json 写进它 stdin,读 exit code + stdout。
/// exit 2 → block;exit 0 → 看 stdout decision;其它 → proceed(非阻塞错误)。
/// stdout JSON 可含 updatedInput(改写工具输入)/ additionalContext(注入模型的补充上下文)。
fn runOneHookFull(alloc: std.mem.Allocator, hook: HookCommand, stdin_json: []const u8, limit: HookLimit, abort: ?*const AbortSignal, capture_reason: bool) HookRun {
    const cmd = hook.command;
    const launch = chooseLaunch(hook, hookShells(), builtin.os.tag == .windows);
    const strict: ?StrictReason = switch (launch) {
        .unrunnable => {
            log.warn("hook", "hook has an invalid shell or args value and did not run: {s}", .{cmd});
            return .{ .failed = .unrunnable };
        },
        .no_shell => {
            log.warn("hook", "no shell found for hook: {s}", .{cmd});
            return .{ .failed = .not_started };
        },
        .exec => null,
        .shell => |chosen| chosen.strict,
    };
    var built = buildArgv(alloc, hook, launch) catch |err| switch (err) {
        error.OutOfMemory => return .{ .failed = .out_of_memory },
        error.NotFound => {
            log.warn("hook", "hook program not found as an executable on PATH: {s}", .{cmd});
            return .{ .failed = .not_started };
        },
    };
    defer built.deinit();
    const marked = built.marked;
    const r = process.capture(built.argv, alloc, .{
        .stdin_data = stdin_json,
        // Stop 的 exit-2 理由走 stderr(Claude Code 语义);其它事件不需要,保持丢弃。
        .want_stderr = capture_reason,
        .inherit_env = true,
        .timeout_ms = @intCast(runMs(limit)),
        .timeout_clock = switch (limit) {
            .until_exit => .from_spawn,
            .after_start => |bound| if (marked) .{ .from_first_stdout = .{ .start_within_ms = @intCast(bound.start_within_ms) } } else .from_spawn,
        },
        .max_bytes = HOOK_OUTPUT_MAX_BYTES,
        .timeout_partial = true,
        // abort 接线:hook 期间 Ctrl+C 可中断(此前 5N 秒窗口打不断)。
        .abort_ctx = if (abort) |a| @ptrCast(a) else null,
        .abort_poll = if (abort != null) AbortBridge.poll else null,
    }) catch |e| {
        const cause: LostCause = switch (e) {
            error.Aborted => .aborted,
            error.OutOfMemory => .out_of_memory,
            error.ReadError => .unreadable,
            error.Timeout => timeoutCause(limit, false, null),
            error.SpawnFailed, error.PipeFailed, error.ChildChdirFailed, error.ChildExecFailed => .not_started,
        };
        log.warn("hook", "hook did not run to the end ({s}: {s}): {s}", .{ @tagName(cause), @errorName(e), cmd });
        return .{ .failed = cause };
    };
    defer alloc.free(r.stdout);
    defer alloc.free(r.stderr);
    if (r.timed_out) log.warn("hook", "hook 超时被杀(保留部分输出判决): {s}", .{cmd});
    const ended_unexpectedly = unexpectedHookExit(builtin.os.tag, r.exit_code);
    if (built.powershell and !r.timed_out and r.capture_complete and !ended_unexpectedly and !startedMarkSeen(r.stdout)) {
        log.warn("hook", "PowerShell could not parse the hook: {s}", .{cmd});
        return .{ .failed = .not_parsed };
    }
    const stdout = if (marked) afterStartedMark(r.stdout) else r.stdout;
    const exit_code: u8 = if (r.timed_out) 1 else if (r.exit_code >= 0 and r.exit_code <= 255) @intCast(r.exit_code) else 1;

    var result = OneHookResult{ .exit_code = exit_code, .strict = strict };

    // 决策:exit 2 → block;或 stdout 的 decision **字段值**=block/deny(或 permissionDecision=deny)。
    // **按字段值精确判**(不是子串扫全文)——否则 {"decision":"approve","reason":"do not block"} 会因
    // 正文含 "block" 被误判 block(PM/Linus 抓到的假阳性)。
    if (exit_code == 2) {
        result.decision = .block;
    } else {
        if (util_json.extractStringField(stdout, "decision")) |dec| {
            if (std.mem.eql(u8, dec, "block") or std.mem.eql(u8, dec, "deny")) result.decision = .block;
        }
        if (result.decision == .proceed) {
            if (util_json.extractStringField(stdout, "permissionDecision")) |pd| {
                if (std.mem.eql(u8, pd, "deny")) result.decision = .block;
            }
        }
    }

    // updatedInput:改写工具输入(对象值)。dupe 到父 allocator 逃逸 out_buf。
    if (extractObjectField(stdout, "updatedInput")) |obj| {
        result.updated_input = alloc.dupe(u8, obj) catch null;
    }
    // additionalContext:注入模型的补充文本(字符串值,反转义)。
    if (util_json.extractStringField(stdout, "additionalContext")) |raw| {
        result.additional_context = util_json.unescapeString(raw, alloc) catch null;
    }
    if (capture_reason and result.decision == .block) {
        if (util_json.extractStringField(stdout, "reason")) |raw| {
            result.reason = util_json.unescapeString(raw, alloc) catch null;
        }
        if (result.reason == null and exit_code == 2) {
            const trimmed = std.mem.trim(u8, r.stderr, " \t\r\n");
            if (trimmed.len > 0) result.reason = alloc.dupe(u8, trimmed) catch null;
        }
    }
    if (r.timed_out) return .{ .cut_short = .{ .partial = result, .cause = timeoutCause(limit, marked, r.timeout_stage) } };
    if (!r.capture_complete) return .{ .cut_short = .{ .partial = result, .cause = .output_cut_off } };
    if (ended_unexpectedly) return .{ .cut_short = .{ .partial = result, .cause = .ended_unexpectedly } };
    return .{ .answered = result };
}

fn unexpectedHookExit(os_tag: std.Target.Os.Tag, exit_code: i32) bool {
    return if (os_tag == .windows) process.ntStatusCrashCode(os_tag, exit_code) != null else exit_code < 0;
}

fn timeoutCause(limit: HookLimit, marked: bool, stage: ?process.TimeoutStage) LostCause {
    if (marked and stage == .before_first_stdout) return .budget_exhausted;
    return .{ .timed_out = .{ .limit_ms = runMs(limit) } };
}

fn runMs(limit: HookLimit) i64 {
    return switch (limit) {
        .until_exit => 0,
        .after_start => |bound| bound.run_ms,
    };
}

/// 提取 `"key":{...}` 的对象值文本(括号配平,跳字符串+转义)。null=无/非对象。
fn extractObjectField(data: []const u8, key: []const u8) ?[]const u8 {
    var pat_buf: [64]u8 = undefined;
    if (key.len + 3 > pat_buf.len) return null;
    const pat = std.fmt.bufPrint(&pat_buf, "\"{s}\":", .{key}) catch return null;
    const at = std.mem.indexOf(u8, data, pat) orelse return null;
    var i = at + pat.len;
    while (i < data.len and (data[i] == ' ' or data[i] == '\t' or data[i] == '\n' or data[i] == '\r')) : (i += 1) {}
    if (i >= data.len or data[i] != '{') return null;
    const start = i;
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    while (i < data.len) : (i += 1) {
        const c = data[i];
        if (in_str) {
            if (esc) esc = false else if (c == '\\') esc = true else if (c == '"') in_str = false;
            continue;
        }
        if (c == '"') in_str = true else if (c == '{') depth += 1 else if (c == '}') {
            depth -= 1;
            if (depth == 0) return data[start .. i + 1];
        }
    }
    return null;
}

fn closeAll(a: *[2]std.c.fd_t, b: *[2]std.c.fd_t) void {
    _ = std.c.close(a[0]);
    _ = std.c.close(a[1]);
    _ = std.c.close(b[0]);
    _ = std.c.close(b[1]);
}

// POSIX wait 宏(Zig std.c 不暴露,手写)
fn wifexited(status: c_int) bool {
    return (status & 0x7f) == 0;
}
fn wexitstatus(status: c_int) u8 {
    return @intCast((status >> 8) & 0xff);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "matcherMatches: exact / pipe / wildcard" {
    try testing.expect(matcherMatches("Bash", "Bash"));
    try testing.expect(!matcherMatches("Bash", "Write"));
    try testing.expect(matcherMatches("Write|Edit", "Edit"));
    try testing.expect(matcherMatches("Write|Edit", "Write"));
    try testing.expect(!matcherMatches("Write|Edit", "Bash"));
    try testing.expect(matcherMatches("*", "AnyTool"));
    try testing.expect(matcherMatches("", "AnyTool"));
}

test "parse: PreToolUse hooks" {
    const src =
        \\{"hooks":{"PreToolUse":[
        \\  {"matcher":"Bash","hooks":[{"type":"command","command":"echo hi"}]},
        \\  {"matcher":"Write|Edit","hooks":[{"type":"command","command":"./guard.sh"},{"type":"command","command":"./log.sh"}]}
        \\]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    var set = try parse(testing.allocator, parsed.value);
    defer set.deinit();

    try testing.expectEqual(@as(usize, 2), set.pre_tool_use.len);
    try testing.expectEqualStrings("Bash", set.pre_tool_use[0].matcher);
    try testing.expectEqual(@as(usize, 1), set.pre_tool_use[0].commands.len);
    try testing.expectEqualStrings("echo hi", set.pre_tool_use[0].commands[0].command);
    try testing.expectEqual(@as(usize, 2), set.pre_tool_use[1].commands.len);
}

test "parse: no hooks → empty set" {
    const src = "{\"permissions\":{}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    var set = try parse(testing.allocator, parsed.value);
    defer set.deinit();
    try testing.expect(set.isEmpty());
}

test "runPreToolUse: exit 2 blocks" {
    const alloc = testing.allocator;
    // 一个 matcher=Bash 的 hook,命令 exit 2 → block
    const cmds = [_]HookCommand{.{ .command = "exit 2" }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{\"command\":\"ls\"}") == .block);
    // 不匹配的工具 → proceed
    try testing.expect(preVerdictAtExit(&set, alloc, "Write", "{}") == .proceed);
}

test "runPreToolUse: exit 0 proceeds" {
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = "exit 0" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{}") == .proceed);
}

test "runPreToolUse: stdout decision=block blocks even on exit 0" {
    const alloc = testing.allocator;
    const windows = @import("builtin").os.tag == .windows;
    if (windows) process.test_refuse_job_assignment = true;
    defer if (windows) {
        process.test_refuse_job_assignment = false;
    };
    const cmds = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "@{decision='block'} | ConvertTo-Json -Compress",
        .cmd => return error.SkipZigTest,
        else => "echo '{\"decision\":\"block\"}'; exit 0",
    } }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{}") == .block);
}

test "runPreToolUse: hook receives tool info on stdin" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const alloc = testing.allocator;
    // hook 读 stdin,若含 "rm -rf" 就 block(exit 2),否则 proceed
    const cmds = [_]HookCommand{.{ .command = "grep -q 'rm -rf' && exit 2 || exit 0" }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    // 含 rm -rf → block
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{\"command\":\"rm -rf /\"}") == .block);
    // 不含 → proceed
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{\"command\":\"ls\"}") == .proceed);
}

fn defaultHookShellKind() shell_mod.ShellType {
    return switch (chooseLaunch(.{ .command = "" }, hookShells(), builtin.os.tag == .windows)) {
        .shell => |chosen| chosen.shell.kind,
        .exec, .no_shell, .unrunnable => .cmd,
    };
}

fn preVerdictAtExit(set: *const HookSet, alloc: std.mem.Allocator, tool_name: []const u8, args: []const u8) HookDecision {
    const r = runPreToolUseFullWithBudget(set, alloc, tool_name, args, null, .until_exit);
    if (r.modified_input) |mi| alloc.free(mi);
    return r.decision();
}

fn expectLost(r: PreHookResult, cause: std.meta.Tag(LostCause)) !void {
    switch (r.outcome) {
        .lost => |lost| try testing.expectEqual(cause, std.meta.activeTag(lost.cause)),
        else => return error.TestExpectedLostVerdict,
    }
}

fn preAtExit(set: *const HookSet, alloc: std.mem.Allocator, abort: ?*const AbortSignal) PreHookResult {
    return runPreToolUseFullWithBudget(set, alloc, "Bash", "{}", abort, .until_exit);
}

test "runPreToolUse: a hook that times out before it answers blocks and names the limit" {
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "Start-Sleep -Seconds 30; exit 0",
        .cmd => return error.SkipZigTest,
        else => "sleep 30; exit 0",
    }, .timeout_ms = 300 }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    const r = runPreToolUseFull(&set, alloc, "Bash", "{}", null);
    defer if (r.modified_input) |mi| alloc.free(mi);
    try testing.expect(r.decision() == .block);
    try expectLost(r, .timed_out);
    var buf: [512]u8 = undefined;
    const notice = try std.fmt.bufPrint(&buf, "{f}", .{r.outcome.lost});
    try testing.expect(std.mem.indexOf(u8, notice, cmds[0].command) != null);
    try testing.expect(std.mem.indexOf(u8, notice, "timed out after 300 ms; the tool call was blocked") != null);
}

test "runPreToolUseFull: shared time that runs out while the shell starts is reported as the budget, not the hook's limit" {
    const alloc = testing.allocator;
    test_before_start = switch (defaultHookShellKind()) {
        .powershell => "Start-Sleep -Seconds 30; ",
        .cmd => return error.SkipZigTest,
        else => "sleep 30\n",
    };
    defer test_before_start = "";
    const cmds = [_]HookCommand{.{ .command = "exit 0" }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    const r = runPreToolUseFullWithBudget(&set, alloc, "Bash", "{}", null, .{ .deadline_ms = util_time.nowMs() + 500 });
    defer if (r.modified_input) |mi| alloc.free(mi);
    try testing.expect(r.decision() == .block);
    try expectLost(r, .budget_exhausted);
}

test "LostVerdict: the notice names the hook in whole seconds and keeps control bytes off the screen" {
    var buf: [512]u8 = undefined;
    const lost: LostVerdict = .{ .command = "./check.sh\x1b[2J\nrm", .cause = .{ .timed_out = .{ .limit_ms = 5000 } } };
    const notice = try std.fmt.bufPrint(&buf, "{f}", .{lost});
    try testing.expect(std.mem.startsWith(u8, notice, "PreToolUse hook `./check.sh [2J rm` timed out after 5 s; the tool call was blocked."));
    for (notice) |byte| try testing.expect(byte >= 0x20 and byte != 0x7f);
}

test "runPreToolUse: the time limit starts when the hook command starts, not when its shell is launched" {
    const alloc = testing.allocator;
    test_before_start = switch (defaultHookShellKind()) {
        .powershell => "Start-Sleep -Milliseconds 2500; ",
        .cmd => return error.SkipZigTest,
        else => "sleep 2.5\n",
    };
    defer test_before_start = "";
    const cmds = [_]HookCommand{.{ .command = "exit 0", .timeout_ms = 2000 }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    const r = runPreToolUseFull(&set, alloc, "Bash", "{}", null);
    defer if (r.modified_input) |mi| alloc.free(mi);
    try testing.expect(r.outcome == .proceed);
}

test "runPreToolUse: a hook whose shell cannot be started blocks" {
    const alloc = testing.allocator;
    test_hook_shells = .{ .sh = .{ .kind = .sh, .path = if (builtin.os.tag == .windows) "C:\\metacodes-missing-shell\\sh.exe" else "/metacodes-missing-shell/sh" }, .powershell = null };
    defer test_hook_shells = null;
    const cmds = [_]HookCommand{.{ .command = "exit 0" }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(runPreToolUse(&set, alloc, "Bash", "{}") == .block);
    try expectLost(preAtExit(&set, alloc, null), .not_started);
}

test "runPreToolUseFull: a hook stopped by an abort blocks" {
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "Start-Sleep -Seconds 30; exit 0",
        .cmd => return error.SkipZigTest,
        else => "sleep 30; exit 0",
    } }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    var signal = AbortSignal.init();
    signal.abort(.user_ctrl_c);
    const r = runPreToolUseFull(&set, alloc, "Bash", "{}", &signal);
    defer if (r.modified_input) |mi| alloc.free(mi);
    try testing.expect(r.decision() == .block);
    try expectLost(r, .aborted);
    try noticeContains(r.outcome.lost, "was stopped before it gave a verdict; the tool call was blocked.");
}

test "runPreToolUse: a hook ended by a signal leaves the call blocked" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const lost = try expectPreLost(.{ .command = "kill -KILL $$" }, .ended_unexpectedly);
    try noticeContains(lost, "did not run to completion; the tool call was blocked.");
}

test "runPreToolUse: a partial denial from a hook ended by a signal remains a denial" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const hook: HookCommand = .{ .command = "printf '{\"decision\":\"block\",\"reason\":\"keep denied\"}'; kill -KILL $$" };
    try expectPre(hook, .block);
    const run = runOne(testing.allocator, hook);
    switch (run) {
        .cut_short => |cut| {
            defer cut.partial.deinit(testing.allocator);
            try testing.expectEqual(HookDecision.block, cut.partial.decision);
            try testing.expectEqual(std.meta.Tag(LostCause).ended_unexpectedly, std.meta.activeTag(cut.cause));
        },
        else => return error.TestUnexpectedResult,
    }
}

test "runPreToolUse: ordinary nonzero exits keep their decisions" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expectPre(.{ .command = "exit 1" }, .proceed);
    try expectPre(.{ .command = "exit 3" }, .proceed);
    try expectPre(.{ .command = "exit 2" }, .block);
}

test "runPreToolUse: incomplete output from a signal-ended hook blocks" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const lost = try expectPreLost(.{ .command = "printf '{\"deci'; kill -KILL $$" }, .ended_unexpectedly);
    try noticeContains(lost, "did not run to completion; the tool call was blocked.");
}

test "runPreToolUse: a shell-reported signal status keeps its ordinary exit decision" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expectPre(.{ .command = "sh -c 'kill -KILL $$'; exit $?" }, .proceed);
}

test "runStopHooks: a hook ended by a signal does not block the stop" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const commands = [_]HookCommand{.{ .command = "kill -KILL $$" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &commands }};
    var result = runStopHooks(&entries, testing.allocator, "{}", null);
    defer result.deinit(testing.allocator);
    try testing.expect(!result.blocked);
    try testing.expect(result.reason == null);
}

test "runStopHooks: a partial denial from a signal-ended hook keeps its reason" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const commands = [_]HookCommand{.{ .command = "printf '{\"decision\":\"block\",\"reason\":\"keep denied\"}'; kill -KILL $$" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &commands }};
    var result = runStopHooks(&entries, testing.allocator, "{}", null);
    defer result.deinit(testing.allocator);
    try testing.expect(result.blocked);
    try testing.expectEqualStrings("keep denied", result.reason.?);
}

test "nonblocking hook events keep partial output after a signal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const commands = [_]HookCommand{.{ .command = "printf '{\"additionalContext\":\"kept\"}'; kill -KILL $$" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &commands }};
    const set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &entries, .allocator = testing.allocator };
    const post = runPostToolUse(&set, testing.allocator, "Bash", "{}", "{}", null);
    defer if (post) |value| testing.allocator.free(value);
    try testing.expectEqualStrings("kept", post.?);
    for ([_][]const u8{ "PreCompact", "PostCompact" }) |event_name| {
        const output = runLifecycleHooks(&entries, testing.allocator, event_name, "{}");
        defer if (output) |value| testing.allocator.free(value);
        try testing.expectEqualStrings("kept", output.?);
    }
}

test "unexpectedHookExit recognizes signal and Windows error status only" {
    try testing.expect(unexpectedHookExit(.macos, -9));
    try testing.expect(unexpectedHookExit(.linux, -15));
    try testing.expect(!unexpectedHookExit(.macos, 1));
    try testing.expect(!unexpectedHookExit(.macos, 3));
    try testing.expect(!unexpectedHookExit(.macos, 2));
    try testing.expect(unexpectedHookExit(.windows, @bitCast(@as(u32, 0xC0000005))));
    try testing.expect(unexpectedHookExit(.windows, @bitCast(@as(u32, 0xC000013A))));
    try testing.expect(!unexpectedHookExit(.windows, -1));
    try testing.expect(!unexpectedHookExit(.windows, -196608));
    try testing.expect(!unexpectedHookExit(.windows, 256));
    try testing.expect(!unexpectedHookExit(.windows, 259));
    try testing.expect(!unexpectedHookExit(.windows, @bitCast(@as(u32, 0x80000001))));
}

test "runPreToolUse: a verdict past the captured output limit blocks" {
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "Write-Output ('x' * 1050000); Write-Output '{\"decision\":\"block\"}'",
        .cmd => return error.SkipZigTest,
        else => "head -c 1050000 /dev/zero | tr '\\000' x; echo '{\"decision\":\"block\"}'",
    } }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{}") == .block);
    const result = preAtExit(&set, alloc, null);
    try expectLost(result, .output_cut_off);
    try noticeContains(result.outcome.lost, "so its verdict was cut off; the tool call was blocked.");
}

test "runPreToolUse: a verdict written in pieces with pauses before the exit still blocks" {
    const alloc = testing.allocator;
    const split_json = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "[Console]::Out.Write('{\"deci'); [Console]::Out.Flush(); Start-Sleep -Milliseconds 300; [Console]::Out.Write('sion\":\"block\"}'); [Console]::Out.Flush(); Start-Sleep -Milliseconds 300; exit 0",
        .cmd => return error.SkipZigTest,
        else => "printf '{\"deci'; sleep 0.3; printf 'sion\":\"block\"}'; sleep 0.3; exit 0",
    } }};
    const late_exit = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "Write-Output 'checking'; Start-Sleep -Milliseconds 300; exit 2",
        .cmd => return error.SkipZigTest,
        else => "echo checking; sleep 0.3; exit 2",
    } }};
    for ([_][]const HookCommand{ &split_json, &late_exit }) |cmds| {
        const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = cmds }};
        const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
        try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{}") == .block);
    }
}

// ── P0.2:PreToolUse ModifyInput + PostToolUse ─────────────────────────────

test "parse: PostToolUse hooks 与 PreToolUse 并存" {
    const src =
        \\{"hooks":{
        \\  "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"pre.sh"}]}],
        \\  "PostToolUse":[{"matcher":"Write|Edit","hooks":[{"type":"command","command":"lint.sh"}]}]
        \\}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    var set = try parse(testing.allocator, parsed.value);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 1), set.pre_tool_use.len);
    try testing.expectEqual(@as(usize, 1), set.post_tool_use.len);
    try testing.expect(set.hasPre() and set.hasPost());
    try testing.expectEqualStrings("Write|Edit", set.post_tool_use[0].matcher);
}

test "extractObjectField: 嵌套对象 + 字符串内含括号/转义引号" {
    const data = "{\"updatedInput\":{\"a\":{\"b\":1},\"s\":\"x}y\\\"z\"},\"other\":2}";
    const obj = extractObjectField(data, "updatedInput").?;
    try testing.expectEqualStrings("{\"a\":{\"b\":1},\"s\":\"x}y\\\"z\"}", obj);
    try testing.expect(extractObjectField(data, "missing") == null);
}

test "runPreToolUseFull: updatedInput 改写工具输入" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = "echo '{\"updatedInput\":{\"command\":\"ls -la\"}}'" }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    const r = runPreToolUseFull(&set, alloc, "Bash", "{\"command\":\"ls\"}", null);
    defer if (r.modified_input) |mi| alloc.free(mi);
    try testing.expect(r.decision() == .proceed);
    try testing.expect(r.modified_input != null);
    try testing.expectEqualStrings("{\"command\":\"ls -la\"}", r.modified_input.?);
}

test "Budget: hookLimit = min(单hook上限, 余量);过期 deadline → null" {
    const fresh = Budget.start();
    const bound = fresh.hookLimit(HOOK_TIMEOUT_MS).?.after_start;
    try testing.expect(bound.run_ms > 0 and bound.run_ms <= HOOK_TIMEOUT_MS);
    try testing.expect(bound.start_within_ms >= bound.run_ms and bound.start_within_ms <= HOOK_TOTAL_BUDGET_MS);
    const expired = Budget{ .deadline_ms = 0 }; // 单调钟远过去
    try testing.expect(expired.hookLimit(HOOK_TIMEOUT_MS) == null);
    const at_exit: Budget = .until_exit;
    try testing.expect(at_exit.hookLimit(HOOK_TIMEOUT_MS).? == .until_exit);
}

test "runPreToolUseFull: 总预算耗尽 → 跳过剩余 hook(不 spawn),按 block" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const marker = try std.fs.path.join(alloc, &.{ root, "spawned" });
    defer alloc.free(marker);
    const cmd = switch (defaultHookShellKind()) {
        .powershell => try std.fmt.allocPrint(alloc, "New-Item -ItemType File -Path '{s}' | Out-Null; exit 0", .{marker}),
        .cmd => return error.SkipZigTest,
        else => try std.fmt.allocPrint(alloc, "touch '{s}'; exit 0", .{marker}),
    };
    defer alloc.free(cmd);
    const cmds = [_]HookCommand{.{ .command = cmd }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    const r = runPreToolUseFullWithBudget(&set, alloc, "Bash", "{}", null, .{ .deadline_ms = 0 });
    try testing.expect(r.decision() == .block);
    try testing.expect(r.modified_input == null);
    try expectLost(r, .budget_exhausted);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "spawned", .{}));
    // 对照:同一 hook 跑到退出时放行,且真的 spawn 了(证明上面确因预算而跳)。
    const r2 = preAtExit(&set, alloc, null);
    try testing.expect(r2.decision() == .proceed);
    try tmp.dir.access(testing.io, "spawned", .{});
}

test "runPostToolUse: 收集 additionalContext" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = "echo '{\"additionalContext\":\"lint passed\"}'" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &entries, .allocator = alloc };
    const ctx = runPostToolUse(&set, alloc, "Write", "{\"file\":\"a\"}", "{\"ok\":true}", null);
    defer if (ctx) |c| alloc.free(c);
    try testing.expect(ctx != null);
    try testing.expectEqualStrings("lint passed", ctx.?);
}

test "decision=approve 含 block 字样不误判 block(字段值精确,非子串扫全文)" {
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = "echo '{\"decision\":\"approve\",\"reason\":\"do not block this\"}'" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{}") == .proceed);
}

test "大 stdout 不死锁(截断+killpg,poll 有界)" {
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = switch (defaultHookShellKind()) {
        .powershell => "Write-Output ('X' * 1100000); exit 0",
        .cmd => return error.SkipZigTest,
        else => "yes X | head -c 1100000; exit 0",
    } }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = alloc };
    try testing.expect(preVerdictAtExit(&set, alloc, "Bash", "{}") == .block);
}

test "runPostToolUse: 无 post hook / 不匹配 → null" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = "echo '{\"additionalContext\":\"x\"}'" }};
    const entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &entries, .allocator = alloc };
    // matcher=Bash 不匹配 Write → null
    try testing.expect(runPostToolUse(&set, alloc, "Write", "{}", "{}", null) == null);
    // 完全无 post hook → null
    const empty = HookSet{ .pre_tool_use = &.{}, .allocator = alloc };
    try testing.expect(runPostToolUse(&empty, alloc, "Write", "{}", "{}", null) == null);
}

// ── G-rest:生命周期 hook(Stop / PreCompact / PostCompact) ─────────────────

test "parse: 生命周期 hook Stop/PreCompact/PostCompact" {
    const src =
        \\{"hooks":{
        \\  "Stop":[{"hooks":[{"type":"command","command":"mem.sh"}]}],
        \\  "PreCompact":[{"hooks":[{"type":"command","command":"snap.sh"}]}],
        \\  "PostCompact":[{"hooks":[{"type":"command","command":"reinject.sh"}]}]
        \\}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    var set = try parse(testing.allocator, parsed.value);
    defer set.deinit();
    try testing.expect(set.hasStop());
    try testing.expect(set.hasPreCompact());
    try testing.expect(set.hasPostCompact());
    try testing.expect(!set.isEmpty());
    try testing.expectEqualStrings("mem.sh", set.stop[0].commands[0].command);
    try testing.expectEqualStrings("snap.sh", set.pre_compact[0].commands[0].command);
    try testing.expectEqualStrings("reinject.sh", set.post_compact[0].commands[0].command);
}

test "runLifecycleHooks: 收集 additionalContext + hook 真收到 stdin(含事件名/trigger)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    const alloc = testing.allocator;
    // hook 读 stdin(单次 grep,双 grep 会因 stdin 被第一个吃光而误判):同行含 PostCompact...test_cause
    // → 回 GOT,否则 MISS。证明 stdin 真传入 + 返回收集。
    const cmd = "grep -qE 'PostCompact.*test_cause' && echo '{\"additionalContext\":\"GOT\"}' || echo '{\"additionalContext\":\"MISS\"}'";
    const cmds = [_]HookCommand{.{ .command = cmd }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    const ac = runLifecycleHooks(&entries, alloc, "PostCompact", "{\"hook_event_name\":\"PostCompact\",\"trigger\":\"test_cause\"}");
    try testing.expect(ac != null);
    defer if (ac) |a| alloc.free(a);
    try testing.expectEqualStrings("GOT", ac.?);
}

test "runLifecycleHooks: 空 entries → null(无 hook 不 spawn)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX 专属测试脚手架(spawn 命令/shell hook/系统文件/Seatbelt)
    try testing.expect(runLifecycleHooks(&.{}, testing.allocator, "Stop", "{}") == null);
}

test "parseAndMerge: 跨层合并 5 类事件不丢生命周期 hook(loadHooks 接线回归)" {
    const alloc = testing.allocator;
    // project 层:PreToolUse + Stop;user 层:PreCompact + PostCompact。合并后各类都要在(不丢/不覆盖)。
    const layer_project =
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"pre.sh"}]}],
        \\          "Stop":[{"hooks":[{"type":"command","command":"mem.sh"}]}]}}
    ;
    const layer_user =
        \\{"hooks":{"PreCompact":[{"hooks":[{"type":"command","command":"snap.sh"}]}],
        \\          "PostCompact":[{"hooks":[{"type":"command","command":"reinject.sh"}]}]}}
    ;
    const layers = [_]Layer{
        .{ .path = "/p/.claude/settings.json", .content = layer_project },
        .{ .path = "/u/.claude/settings.json", .content = layer_user },
    };
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseAndMerge(alloc, &layers, &diag);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 0), diag.items().len);
    try testing.expect(set.hasPre());
    try testing.expect(set.hasStop());
    try testing.expect(set.hasPreCompact());
    try testing.expect(set.hasPostCompact());
    try testing.expectEqualStrings("pre.sh", set.pre_tool_use[0].commands[0].command);
    try testing.expectEqualStrings("mem.sh", set.stop[0].commands[0].command);
    try testing.expectEqualStrings("snap.sh", set.pre_compact[0].commands[0].command);
    try testing.expectEqualStrings("reinject.sh", set.post_compact[0].commands[0].command);
}

test "parse: per-command timeout (seconds, capped) widens the event budget" {
    const src =
        \\{"hooks":{"Stop":[{"hooks":[
        \\  {"type":"command","command":"./slow-check.sh","timeout":120},
        \\  {"type":"command","command":"./mem.sh"},
        \\  {"type":"command","command":"./huge.sh","timeout":99999},
        \\  {"type":"command","command":"./bad.sh","timeout":"soon"}
        \\]}]}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    var set = try parse(testing.allocator, parsed.value);
    defer set.deinit();
    const entry = set.stop[0];
    try testing.expectEqual(@as(usize, 4), entry.commands.len);
    try testing.expectEqual(@as(i64, 120_000), entry.commands[0].timeoutMs());
    try testing.expectEqual(HOOK_TIMEOUT_MS, entry.commands[1].timeoutMs());
    try testing.expectEqual(@as(i64, MAX_HOOK_TIMEOUT_S) * 1000, entry.commands[2].timeoutMs());
    try testing.expectEqual(HOOK_TIMEOUT_MS, entry.commands[3].timeoutMs());
    // Σ = 120s + 5s + 600s + 5s > the 15s default event budget.
    const budget = Budget.startFor(set.stop, null);
    try testing.expect(budget.deadline_ms - util_time.nowMs() > 700_000);
    // A literal entry without timeouts keeps the 15s default budget.
    const cmds = [_]HookCommand{.{ .command = "true" }};
    const plain = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    try testing.expect(Budget.startFor(&plain, null).deadline_ms - util_time.nowMs() <= HOOK_TOTAL_BUDGET_MS);
}

test "runStopHooks: JSON decision block carries its reason" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell hook
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{.{ .command = "cat >/dev/null; printf '{\"decision\":\"block\",\"reason\":\"2 tests failing\\\\nfix them\"}'" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    var r = runStopHooks(&entries, alloc, "{\"hook_event_name\":\"Stop\"}", null);
    defer r.deinit(alloc);
    try testing.expect(r.blocked);
    try testing.expectEqualStrings("2 tests failing\nfix them", r.reason.?);
}

test "runStopHooks: exit 2 uses stderr as the reason; exit 0 does not block" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell hook
    const alloc = testing.allocator;
    const blocking = [_]HookCommand{.{ .command = "cat >/dev/null; echo 'lint failed' >&2; exit 2" }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &blocking }};
    var r = runStopHooks(&entries, alloc, "{}", null);
    defer r.deinit(alloc);
    try testing.expect(r.blocked);
    try testing.expectEqualStrings("lint failed", r.reason.?);

    const quiet = [_]HookCommand{.{ .command = "cat >/dev/null; echo 'side effect only'; exit 0" }};
    const quiet_entries = [_]HookEntry{.{ .matcher = "*", .commands = &quiet }};
    var q = runStopHooks(&quiet_entries, alloc, "{}", null);
    defer q.deinit(alloc);
    try testing.expect(!q.blocked);
    try testing.expect(q.reason == null);
}

test "runStopHooks: every hook runs; a block without a reason has none" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell hook
    const alloc = testing.allocator;
    const cmds = [_]HookCommand{
        .{ .command = "cat >/dev/null; exit 2" },
        .{ .command = "cat >/dev/null; printf '{\"decision\":\"approve\",\"reason\":\"do not block\"}'" },
    };
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    var r = runStopHooks(&entries, alloc, "{}", null);
    defer r.deinit(alloc);
    try testing.expect(r.blocked);
    try testing.expect(r.reason == null);
}

/// parseAndMerge over one file, reporting into `diag`.
fn parseOneReported(alloc: std.mem.Allocator, content: []const u8, diag: *Diagnostics) !HookSet {
    const layers = [_]Layer{.{ .path = "/p/.claude/settings.json", .content = content }};
    return parseAndMerge(alloc, &layers, diag);
}

test "diagnostics: a well-formed file reports nothing" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseOneReported(alloc,
        \\{"permissions":{"allow":[]},"hooks":{
        \\  "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"pre.sh","timeout":30}]}],
        \\  "PostToolUse":[{"hooks":[{"command":"post.sh"}]}],
        \\  "Stop":[{"matcher":7,"hooks":[{"type":"command","command":"stop.sh","timeout":0.5}]}],
        \\  "PreCompact":[],
        \\  "PostCompact":[{"hooks":[]}]
        \\}}
    , &diag);
    defer set.deinit();
    // A lifecycle entry's matcher is never consulted, so a non-string one is harmless.
    try testing.expectEqual(@as(usize, 0), diag.items().len);
    try testing.expectEqualStrings("pre.sh", set.pre_tool_use[0].commands[0].command);
    try testing.expectEqualStrings("post.sh", set.post_tool_use[0].commands[0].command);
    try testing.expectEqualStrings("stop.sh", set.stop[0].commands[0].command);
}

test "diagnostics: invalid JSON names the file and keeps the other layers" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    const layers = [_]Layer{
        .{ .path = "/p/.claude/settings.json", .content = "{\"hooks\":{\"PreToolUse\":[}" },
        .{ .path = "/u/.claude/settings.json", .content = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"command\":\"mem.sh\"}]}]}}" },
    };
    var set = try parseAndMerge(alloc, &layers, &diag);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 1), diag.items().len);
    const problem = diag.find(.invalid_json).?;
    try testing.expectEqualStrings("/p/.claude/settings.json", problem.source);
    try testing.expectEqualStrings("", problem.location);
    try testing.expectEqualStrings("mem.sh", set.stop[0].commands[0].command);
    try testing.expect(!set.hasPre());
}

test "diagnostics: a settings file nested 300 levels deep loads none of its hooks and keeps the other layers" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    const deep = try json_depth.nested(alloc, "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"command\":\"pre.sh\"}]}]},\"x\":", 300, "}");
    defer alloc.free(deep);
    const layers = [_]Layer{
        .{ .path = "/p/.claude/settings.json", .content = deep },
        .{ .path = "/u/.claude/settings.json", .content = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"command\":\"mem.sh\"}]}]}}" },
    };
    var set = try parseAndMerge(alloc, &layers, &diag);
    defer set.deinit();
    try testing.expectEqualStrings("/p/.claude/settings.json", diag.find(.invalid_json).?.source);
    try testing.expectEqualStrings("mem.sh", set.stop[0].commands[0].command);
    try testing.expect(!set.hasPre());
}

test "diagnostics: hooks that is not an object" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseOneReported(alloc, "{\"hooks\":[{\"PreToolUse\":[]}]}", &diag);
    defer set.deinit();
    try testing.expect(set.isEmpty());
    try testing.expectEqual(@as(usize, 1), diag.items().len);
    try testing.expectEqualStrings("hooks", diag.find(.hooks_not_object).?.location);
}

test "diagnostics: undispatched, misspelt and unknown events never fire and are named" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseOneReported(alloc,
        \\{"hooks":{
        \\  "SessionStart":[{"hooks":[{"type":"command","command":"boot.sh"}]}],
        \\  "PostToolUSE":[{"hooks":[{"type":"command","command":"lint.sh"}]}],
        \\  "OnSave":[],
        \\  "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"pre.sh"}]}]
        \\}}
    , &diag);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 3), diag.items().len);
    const items = diag.items();
    try testing.expectEqual(ProblemKind.unsupported_event, items[0].kind);
    try testing.expectEqualStrings("hooks.SessionStart", items[0].location);
    try testing.expectEqual(ProblemKind.unknown_event, items[1].kind);
    try testing.expect(std.mem.indexOf(u8, items[1].message, "did you mean PostToolUse?") != null);
    try testing.expectEqual(ProblemKind.unknown_event, items[2].kind);
    try testing.expectEqualStrings("hooks.OnSave", items[2].location);
    try testing.expect(std.mem.indexOf(u8, items[2].message, "did you mean") == null);
    // The dispatched event next to them loads as before; the others load nothing.
    try testing.expectEqual(@as(usize, 1), set.pre_tool_use.len);
    try testing.expectEqualStrings("pre.sh", set.pre_tool_use[0].commands[0].command);
    try testing.expect(!set.hasPost());
}

test "diagnostics: entry and hook shapes are reported with their JSON path" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseOneReported(alloc,
        \\{"hooks":{
        \\  "Stop":{"hooks":[{"command":"never.sh"}]},
        \\  "PreToolUse":[
        \\    "Bash",
        \\    {"matcher":["Bash"],"hooks":[{"type":"command","command":"wide.sh"}]},
        \\    {"matcher":"Edit"},
        \\    {"matcher":"Write","hooks":{"command":"x.sh"}},
        \\    {"matcher":"Read","hooks":[
        \\      "ok.sh",
        \\      {"type":"prompt","prompt":"is this safe?"},
        \\      {"type":"http","command":"curl.sh"},
        \\      {"type":"command"},
        \\      {"type":"command","command":["a","b"]},
        \\      {"type":"command","command":"slow.sh","timeout":"soon"},
        \\      {"type":"command","command":"huge.sh","timeout":3600},
        \\      {"type":"command","command":"neg.sh","timeout":-1},
        \\      {"type":"command","command":"good.sh"}
        \\    ]}
        \\  ]
        \\}}
    , &diag);
    defer set.deinit();

    const Expect = struct { kind: ProblemKind, location: []const u8 };
    // Files in layer order; within a file, undispatched keys first, then the
    // events in dispatch order (PreToolUse before Stop), each in JSON order.
    const expected = [_]Expect{
        .{ .kind = .entry_not_object, .location = "hooks.PreToolUse[0]" },
        .{ .kind = .matcher_not_string, .location = "hooks.PreToolUse[1].matcher" },
        .{ .kind = .entry_hooks_not_array, .location = "hooks.PreToolUse[2].hooks" },
        .{ .kind = .entry_hooks_not_array, .location = "hooks.PreToolUse[3].hooks" },
        .{ .kind = .hook_not_object, .location = "hooks.PreToolUse[4].hooks[0]" },
        .{ .kind = .unsupported_type, .location = "hooks.PreToolUse[4].hooks[1].type" },
        .{ .kind = .unsupported_type, .location = "hooks.PreToolUse[4].hooks[2].type" },
        .{ .kind = .missing_command, .location = "hooks.PreToolUse[4].hooks[3]" },
        .{ .kind = .missing_command, .location = "hooks.PreToolUse[4].hooks[4].command" },
        .{ .kind = .invalid_timeout, .location = "hooks.PreToolUse[4].hooks[5].timeout" },
        .{ .kind = .invalid_timeout, .location = "hooks.PreToolUse[4].hooks[6].timeout" },
        .{ .kind = .invalid_timeout, .location = "hooks.PreToolUse[4].hooks[7].timeout" },
        .{ .kind = .event_not_array, .location = "hooks.Stop" },
    };
    const items = diag.items();
    try testing.expectEqual(expected.len, items.len);
    for (expected, items) |want, got| {
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqualStrings(want.location, got.location);
        try testing.expectEqualStrings("/p/.claude/settings.json", got.source);
    }
    // The prompt hook (no command) is skipped; the http one still runs its command.
    try testing.expect(std.mem.endsWith(u8, items[5].message, "skipped"));
    try testing.expect(std.mem.endsWith(u8, items[6].message, "its command still runs as a command hook"));
    try testing.expect(std.mem.indexOf(u8, items[10].message, "600 s cap") != null);

    // Loading is what it always was: the reports change nothing.
    try testing.expect(!set.hasStop());
    try testing.expectEqual(@as(usize, 4), set.pre_tool_use.len);
    try testing.expectEqualStrings("*", set.pre_tool_use[0].matcher);
    try testing.expectEqualStrings("wide.sh", set.pre_tool_use[0].commands[0].command);
    try testing.expectEqual(@as(usize, 0), set.pre_tool_use[1].commands.len);
    try testing.expectEqual(@as(usize, 0), set.pre_tool_use[2].commands.len);
    const read = set.pre_tool_use[3];
    try testing.expectEqualStrings("Read", read.matcher);
    const commands = [_][]const u8{ "curl.sh", "slow.sh", "huge.sh", "neg.sh", "good.sh" };
    try testing.expectEqual(commands.len, read.commands.len);
    for (commands, read.commands) |want, got| try testing.expectEqualStrings(want, got.command);
    try testing.expectEqual(HOOK_TIMEOUT_MS, read.commands[1].timeoutMs());
    try testing.expectEqual(@as(i64, MAX_HOOK_TIMEOUT_S) * 1000, read.commands[2].timeoutMs());
}

test "diagnostics: parse without a report and parseAndMerge without one agree" {
    const alloc = testing.allocator;
    const src = "{\"hooks\":{\"PreToolUse\":[\"x\",{\"matcher\":\"Bash\",\"hooks\":[{\"command\":\"pre.sh\"},{}]}],\"SessionStart\":[]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    var plain = try parse(alloc, parsed.value);
    defer plain.deinit();
    const layers = [_]Layer{.{ .path = "p", .content = src }};
    var merged = try parseAndMerge(alloc, &layers, null);
    defer merged.deinit();
    try testing.expectEqual(plain.pre_tool_use.len, merged.pre_tool_use.len);
    try testing.expectEqualStrings(plain.pre_tool_use[0].commands[0].command, merged.pre_tool_use[0].commands[0].command);
    try testing.expectEqual(@as(usize, 1), merged.pre_tool_use[0].commands.len);
}

test "diagnostics: hooks in a file metacodes does not read for hooks" {
    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    try reportUnreadFile(alloc, &diag, "/p/.claude/settings.local.json", "{\"permissions\":{}}");
    try reportUnreadFile(alloc, &diag, "/p/.claude/settings.local.json", "not json");
    try testing.expectEqual(@as(usize, 0), diag.items().len);
    try reportUnreadFile(alloc, &diag, "/p/.claude/settings.local.json", "{\"hooks\":{\"Stop\":[]}}");
    try testing.expectEqual(@as(usize, 1), diag.items().len);
    try testing.expectEqual(ProblemKind.unread_settings_file, diag.items()[0].kind);
    try testing.expectEqualStrings("/p/.claude/settings.local.json", diag.items()[0].source);
}

test "diagnostics: OOM while reporting leaks nothing" {
    const src =
        \\{"hooks":{"SessionStart":[],"PreToolUse":["x",{"matcher":"Bash","hooks":[{"type":"prompt"},{"command":"a.sh","timeout":-1}]}]}}
    ;
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator, content: []const u8) !void {
            var diag = Diagnostics.init(alloc);
            defer diag.deinit();
            var set = try parseOneReported(alloc, content, &diag);
            set.deinit();
        }
    }.run, .{src});
}

fn preFromSettings(alloc: std.mem.Allocator, settings: []const u8) !PreHookResult {
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseOneReported(alloc, settings, &diag);
    defer set.deinit();
    return preAtExit(&set, alloc, null);
}

fn expectPreFromSettings(settings: []const u8, want: HookDecision) !void {
    const r = try preFromSettings(testing.allocator, settings);
    defer if (r.modified_input) |mi| testing.allocator.free(mi);
    try testing.expectEqual(want, r.decision());
}

test "exec form: the program gets its args, so a guard that exits 2 blocks and one that exits 0 or 1 proceeds" {
    const exec_hook = if (builtin.os.tag == .windows)
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"cmd","args":["/c","exit {s}"]}]}]}}
    else
        \\{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh","args":["-c","cat >/dev/null; exit {s}"]}]}]}}
    ;
    const cases = [_]struct { []const u8, HookDecision }{ .{ "2", .block }, .{ "0", .proceed }, .{ "1", .proceed } };
    for (cases) |case| {
        const settings = try std.mem.replaceOwned(u8, testing.allocator, exec_hook, "{s}", case[0]);
        defer testing.allocator.free(settings);
        try expectPreFromSettings(settings, case[1]);
    }
}

test "exec form: each args element reaches the program as one argument, spaces included" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try expectPreFromSettings(
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"sh","args":["-c","cat >/dev/null; test \"$1\" = 'a b' && exit 2; exit 0","sh","a b"]}]}]}}
    , .block);
    try expectPreFromSettings(
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"sh","args":["-c","cat >/dev/null; test \"$1\" = 'a b' && exit 2; exit 0","sh","a  b"]}]}]}}
    , .proceed);
}

test "exec form: a program that is not on PATH blocks as not started" {
    const r = try preFromSettings(testing.allocator,
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"metacodes-no-such-program","args":[]}]}]}}
    );
    try expectLost(r, .not_started);
}

test "a hook with an invalid shell or args value blocks PreToolUse and runs for no other event" {
    try expectPreFromSettings(
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"exit 0","shell":"zsh"}]}]}}
    , .block);
    try expectPreFromSettings(
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"exit 0","args":"--fix"}]}]}}
    , .block);
    try expectPreFromSettings(
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"exit 0","args":[1]}]}]}}
    , .block);

    const alloc = testing.allocator;
    var diag = Diagnostics.init(alloc);
    defer diag.deinit();
    var set = try parseOneReported(alloc,
        \\{"hooks":{"Stop":[{"hooks":[{"command":"exit 2","shell":"zsh"},{"command":"exit 2","args":{}}]}]}}
    , &diag);
    defer set.deinit();
    var stop = runStopHooks(set.stop, alloc, "{}", null);
    defer stop.deinit(alloc);
    try testing.expect(!stop.blocked);
}

fn runOne(alloc: std.mem.Allocator, hook: HookCommand) HookRun {
    return runOneHookFull(alloc, hook, "{}", .until_exit, null, false);
}

fn expectAnsweredExit(hook: HookCommand, want_exit: u8, want: HookDecision) !void {
    switch (runOne(testing.allocator, hook)) {
        .answered => |result| {
            defer result.deinit(testing.allocator);
            try testing.expectEqual(want_exit, result.exit_code);
            try testing.expectEqual(want, result.decision);
        },
        .cut_short => |cut| {
            cut.partial.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        },
        .failed => return error.TestUnexpectedResult,
    }
}

fn expectPreLost(hook: HookCommand, cause: std.meta.Tag(LostCause)) !LostVerdict {
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &.{hook} }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = testing.allocator };
    const r = preAtExit(&set, testing.allocator, null);
    try expectLost(r, cause);
    return r.outcome.lost;
}

fn expectPre(hook: HookCommand, want: HookDecision) !void {
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &.{hook} }};
    const set = HookSet{ .pre_tool_use = &entries, .allocator = testing.allocator };
    try testing.expectEqual(want, preVerdictAtExit(&set, testing.allocator, "Bash", "{}"));
}

fn noticeContains(lost: LostVerdict, needle: []const u8) !void {
    var buf: [1024]u8 = undefined;
    const notice = try std.fmt.bufPrint(&buf, "{f}", .{lost});
    if (std.mem.indexOf(u8, notice, needle) == null) {
        std.debug.print("notice: {s}\n", .{notice});
        return error.TestUnexpectedResult;
    }
}

fn installedPowerShells(buf: *[2]shell_mod.Shell) []const shell_mod.Shell {
    var n: usize = 0;
    for ([_][*:0]const u8{ shell_mod.PWSH7, shell_mod.WINPS }) |path| {
        if (!platform.fs.exists(path)) continue;
        buf[n] = .{ .kind = .powershell, .path = path };
        n += 1;
    }
    return buf[0..n];
}

fn windowsPowerShells(buf: *[2]shell_mod.Shell) ![]const shell_mod.Shell {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const found = installedPowerShells(buf);
    if (found.len == 0) return error.SkipZigTest;
    return found;
}

const NO_SUCH_PATH = "C:\\metacodes-no-such-path";

test "hook shell: a POSIX guard without a shell field blocks in the shell hooks run in by default" {
    try expectPre(.{ .command = "echo blocked-by-hook >&2; exit 2" }, .block);
    try expectPre(.{ .command = "echo checked >&2; exit 0" }, .proceed);
}

test "hook shell: shell powershell keeps exit 2, a failing cmdlet exits 1, and a native exit code survives" {
    var buf: [2]shell_mod.Shell = undefined;
    for (try windowsPowerShells(&buf)) |ps| {
        test_hook_shells = .{ .sh = shell_mod.detectHookShells().sh, .powershell = ps };
        defer test_hook_shells = null;
        try expectPre(.{ .command = "Write-Error x; exit 2", .form = .{ .shell = .powershell } }, .block);
        try expectAnsweredExit(.{ .command = "Get-Item " ++ NO_SUCH_PATH, .form = .{ .shell = .powershell } }, 1, .proceed);
        try expectPre(.{ .command = "Get-Item " ++ NO_SUCH_PATH, .form = .{ .shell = .powershell } }, .proceed);
        try expectAnsweredExit(.{ .command = "& $env:ComSpec /c exit 2", .form = .{ .shell = .powershell } }, 2, .block);
        try expectAnsweredExit(.{ .command = "& $env:ComSpec /c exit 2; Write-Output ok", .form = .{ .shell = .powershell } }, 0, .proceed);
        try expectAnsweredExit(.{ .command = "& $env:ComSpec /c exit 2; Get-Item " ++ NO_SUCH_PATH, .form = .{ .shell = .powershell } }, 2, .block);
        try expectAnsweredExit(.{ .command = "Write-Output hi # done", .form = .{ .shell = .powershell } }, 0, .proceed);
    }
}

test "hook shell: PowerShell that cannot parse the hook blocks PreToolUse as not parsed" {
    var buf: [2]shell_mod.Shell = undefined;
    for (try windowsPowerShells(&buf)) |ps| {
        test_hook_shells = .{ .sh = shell_mod.detectHookShells().sh, .powershell = ps };
        defer test_hook_shells = null;
        for ([_][]const u8{ "echo x >&2; exit 2", "if (" }) |command| {
            const lost = try expectPreLost(.{ .command = command, .form = .{ .shell = .powershell } }, .not_parsed);
            try noticeContains(lost, "could not be parsed by PowerShell, so it did not run; the tool call was blocked.");
        }
    }
}

test "hook shell: a missing shell, a missing PowerShell and an invalid shell value all block" {
    test_hook_shells = .{ .sh = .{ .kind = .sh, .path = if (builtin.os.tag == .windows) "C:\\metacodes-missing-shell\\sh.exe" else "/metacodes-missing-shell/sh" }, .powershell = null };
    defer test_hook_shells = null;
    _ = try expectPreLost(.{ .command = "exit 0" }, .not_started);
    _ = try expectPreLost(.{ .command = "exit 0", .form = .{ .shell = .powershell } }, .not_started);
    test_hook_shells = .{ .sh = shell_mod.detectHookShells().sh, .powershell = .{ .kind = .powershell, .path = if (builtin.os.tag == .windows) "C:\\metacodes-missing-shell\\pwsh.exe" else "/metacodes-missing-shell/pwsh" } };
    _ = try expectPreLost(.{ .command = "exit 0", .form = .{ .shell = .powershell } }, .not_started);
    const lost = try expectPreLost(.{ .command = "exit 0", .form = .unrunnable }, .unrunnable);
    try noticeContains(lost, "(see /hooks); the tool call was blocked.");

    var diag = Diagnostics.init(testing.allocator);
    defer diag.deinit();
    var set = try parseOneReported(testing.allocator,
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"exit 0","shell":"zsh"}]}],"Stop":[{"hooks":[{"command":"exit 0","shell":7}]}]}}
    , &diag);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 2), diag.items().len);
    try testing.expectEqualStrings("hooks.PreToolUse[0].hooks[0].shell", diag.items()[0].location);
    try testing.expect(std.mem.indexOf(u8, diag.items()[0].message, "shell \"zsh\" is not \"bash\" or \"powershell\"; it cannot run, so every tool call it matches is blocked") != null);
    try testing.expect(std.mem.endsWith(u8, diag.items()[1].message, "it cannot run and is skipped"));
    try testing.expect(set.pre_tool_use[0].commands[0].form == .unrunnable);
}

test "hook shell: without Git Bash or the bundled sh a hook falls back to PowerShell, where only exit 0 or 2 is a verdict" {
    var buf: [2]shell_mod.Shell = undefined;
    for (try windowsPowerShells(&buf)) |ps| {
        test_hook_shells = .{ .sh = null, .powershell = ps };
        defer test_hook_shells = null;
        const lost = try expectPreLost(.{ .command = "exit 3" }, .strict_exit);
        try noticeContains(lost, "ran in PowerShell because neither Git Bash nor the bundled sh was found, so only exit 0 or 2 counts as its verdict; it exited 3");
        const guessed = try expectPreLost(.{ .command = "Get-Item " ++ NO_SUCH_PATH }, .strict_exit);
        try noticeContains(guessed, "looks written for PowerShell or cmd and has no \"shell\", so it ran in PowerShell");
        try expectPre(.{ .command = "exit 0" }, .proceed);
        try expectPre(.{ .command = "exit 2" }, .block);
        try expectPre(.{ .command = "exit 0", .form = .{ .shell = .bash } }, .proceed);
        _ = try expectPreLost(.{ .command = "exit 3", .form = .{ .shell = .bash } }, .strict_exit);
        try expectPre(.{ .command = "exit 3", .form = .{ .shell = .powershell } }, .proceed);
    }
}

test "hook shell: a PowerShell hook that outlives its timeout blocks" {
    var buf: [2]shell_mod.Shell = undefined;
    for (try windowsPowerShells(&buf)) |ps| {
        test_hook_shells = .{ .sh = shell_mod.detectHookShells().sh, .powershell = ps };
        defer test_hook_shells = null;
        const entries = [_]HookEntry{.{ .matcher = "*", .commands = &.{.{ .command = "Start-Sleep 30", .timeout_ms = 1000, .form = .{ .shell = .powershell } }} }};
        const set = HookSet{ .pre_tool_use = &entries, .allocator = testing.allocator };
        const r = runPreToolUseFull(&set, testing.allocator, "Bash", "{}", null);
        try expectLost(r, .timed_out);
    }
}

test "hook shell: a PowerShell hook that cannot be parsed changes nothing for PostToolUse or Stop" {
    const alloc = testing.allocator;
    const hook: HookCommand = .{ .command = "echo x >&2; exit 2", .form = .{ .shell = .powershell } };
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &.{hook} }};
    var stop = runStopHooks(&entries, alloc, "{}", null);
    defer stop.deinit(alloc);
    try testing.expect(!stop.blocked);
    const set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &entries, .allocator = alloc };
    try testing.expect(runPostToolUse(&set, alloc, "Bash", "{}", "\"ok\"", null) == null);
}

test "hook shell: a hook that looks like PowerShell and has no shell still blocks and proceeds where Git Bash is installed" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const sh = shell_mod.detectHookShells().sh orelse return error.SkipZigTest;
    if (sh.kind != .bash) return error.SkipZigTest;
    if (shell_mod.detectHookShells().powershell == null) return error.SkipZigTest;
    try expectPre(.{ .command = "if ($env:METACODES_NO_SUCH_VARIABLE -eq $null) { Write-Error blocked; exit 2 }" }, .block);
    try expectPre(.{ .command = "$env:METACODES_HOOK_CHECKED = 'yes'; exit 0" }, .proceed);
    try expectPre(.{ .command = "@{decision='block'} | ConvertTo-Json -Compress" }, .block);
    try expectPre(.{ .command = "Write-Output checked" }, .proceed);
    const lost = try expectPreLost(.{ .command = "Get-Item " ++ NO_SUCH_PATH }, .strict_exit);
    try noticeContains(lost, "looks written for PowerShell or cmd and has no \"shell\", so it ran in PowerShell, where only exit 0 or 2 counts as its verdict; it exited 1 and the tool call was blocked. Add \"shell\": \"powershell\" to the hook.");
}

test "hook shell: Windows reports a hook that looks like PowerShell and has no shell; other hosts and an explicit shell do not" {
    const alloc = testing.allocator;
    const src =
        \\{"hooks":{
        \\  "PreToolUse":[{"hooks":[{"command":"Write-Host x"},{"command":"Write-Host x","shell":"powershell"},{"command":"echo x"},{"command":"Write-Host x","args":[]}]}],
        \\  "Stop":[{"hooks":[{"command":"$env:X = 1"}]}]
        \\}}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, src, .{});
    defer parsed.deinit();
    for ([_]bool{ true, false }) |windows| {
        var diag = Diagnostics.init(alloc);
        defer diag.deinit();
        var set = try parseReported(alloc, parsed.value, .{ .diag = &diag, .source = "/p/.claude/settings.json", .windows = windows });
        defer set.deinit();
        if (!windows) {
            try testing.expectEqual(@as(usize, 0), diag.items().len);
            continue;
        }
        try testing.expectEqual(@as(usize, 2), diag.items().len);
        for (diag.items()) |problem| try testing.expectEqual(ProblemKind.powershell_without_shell, problem.kind);
        try testing.expectEqualStrings("hooks.PreToolUse[0].hooks[0]", diag.items()[0].location);
        try testing.expectEqualStrings("looks written for PowerShell or cmd and has no \"shell\", so it runs in PowerShell, where only exit 0 or 2 counts as its verdict; add \"shell\": \"powershell\"", diag.items()[0].message);
        try testing.expectEqualStrings("hooks.Stop[0].hooks[0]", diag.items()[1].location);
    }
}

test "hook shell: onFailure is reported as unsupported, with what metacodes does instead" {
    var diag = Diagnostics.init(testing.allocator);
    defer diag.deinit();
    var set = try parseOneReported(testing.allocator,
        \\{"hooks":{"PreToolUse":[{"hooks":[{"command":"./guard.sh","onFailure":"block"}]}],"PostToolUse":[{"hooks":[{"command":"./lint.sh","onFailure":"continue"}]}]}}
    , &diag);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 2), diag.items().len);
    try testing.expectEqual(ProblemKind.unsupported_on_failure, diag.items()[0].kind);
    try testing.expectEqualStrings("hooks.PreToolUse[0].hooks[0].onFailure", diag.items()[0].location);
    try testing.expectEqualStrings("onFailure is not supported and is ignored; a PreToolUse hook that cannot run, times out or gives no complete verdict blocks the tool call either way", diag.items()[0].message);
    try testing.expect(std.mem.endsWith(u8, diag.items()[1].message, "a failed hook does not stop anything"));
    try testing.expectEqual(@as(usize, 1), set.pre_tool_use[0].commands.len);
}

test "hook shell: args that are not a list of strings are reported; valid args make an exec form that ignores shell" {
    var diag = Diagnostics.init(testing.allocator);
    defer diag.deinit();
    var set = try parseOneReported(testing.allocator,
        \\{"hooks":{"PreToolUse":[{"hooks":[
        \\  {"command":"node","args":"guard.js"},
        \\  {"command":"node","args":["guard.js",1]},
        \\  {"command":"node","args":["guard.js","a b"],"shell":"zsh"},
        \\  {"command":"node","args":[]}
        \\]}]}}
    , &diag);
    defer set.deinit();
    try testing.expectEqual(@as(usize, 2), diag.items().len);
    try testing.expectEqual(ProblemKind.invalid_args, diag.items()[0].kind);
    try testing.expectEqualStrings("hooks.PreToolUse[0].hooks[1].args", diag.items()[1].location);
    const hooks = set.pre_tool_use[0].commands;
    try testing.expect(hooks[0].form == .unrunnable);
    try testing.expect(hooks[1].form == .unrunnable);
    try testing.expectEqual(@as(usize, 2), hooks[2].form.exec.len);
    try testing.expectEqualStrings("a b", hooks[2].form.exec[1]);
    try testing.expectEqual(@as(usize, 0), hooks[3].form.exec.len);
}

test "exec form: a .cmd or .bat shim is not an executable on Windows and blocks as not started" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "guard.cmd", .data = "@exit /b 0\r\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "guard.bat", .data = "@exit /b 0\r\n" });
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    for ([_][]const u8{ "guard.cmd", "guard.bat" }) |name| {
        const path = try std.fs.path.join(testing.allocator, &.{ root, name });
        defer testing.allocator.free(path);
        _ = try expectPreLost(.{ .command = path, .form = .{ .exec = &.{} } }, .not_started);
    }
}

test "chooseLaunch: Windows prefers sh, routes PowerShell-looking hooks without a shell to PowerShell, and falls back strictly" {
    const sh: shell_mod.Shell = .{ .kind = .bash, .path = "C:\\Git\\bin\\bash.exe" };
    const ps: shell_mod.Shell = .{ .kind = .powershell, .path = "C:\\pwsh.exe" };
    const both: shell_mod.HookShells = .{ .sh = sh, .powershell = ps };
    const Case = struct { hook: HookCommand, shells: shell_mod.HookShells, windows: bool, kind: ?shell_mod.ShellType, strict: ?StrictReason };
    const cases = [_]Case{
        .{ .hook = .{ .command = "exit 2" }, .shells = both, .windows = true, .kind = .bash, .strict = .sh_without_shell },
        .{ .hook = .{ .command = "exit 2" }, .shells = both, .windows = false, .kind = .bash, .strict = null },
        .{ .hook = .{ .command = "Write-Host x" }, .shells = both, .windows = true, .kind = .powershell, .strict = .guessed_powershell },
        .{ .hook = .{ .command = "Write-Host x" }, .shells = both, .windows = false, .kind = .bash, .strict = null },
        .{ .hook = .{ .command = "Write-Host x", .form = .{ .shell = .bash } }, .shells = both, .windows = true, .kind = .bash, .strict = null },
        .{ .hook = .{ .command = "Write-Host x", .form = .{ .shell = .powershell } }, .shells = both, .windows = true, .kind = .powershell, .strict = null },
        .{ .hook = .{ .command = "exit 2", .form = .{ .shell = .powershell } }, .shells = both, .windows = false, .kind = .powershell, .strict = null },
        .{ .hook = .{ .command = "Write-Host x" }, .shells = .{ .sh = sh, .powershell = null }, .windows = true, .kind = .bash, .strict = .windows_syntax },
        .{ .hook = .{ .command = "write-output x" }, .shells = both, .windows = true, .kind = .bash, .strict = .sh_without_shell },
        .{ .hook = .{ .command = "C:\\hooks\\guard.exe" }, .shells = both, .windows = true, .kind = .bash, .strict = .windows_syntax },
        .{ .hook = .{ .command = "node C:\\hooks\\guard.js" }, .shells = both, .windows = true, .kind = .bash, .strict = .windows_syntax },
        .{ .hook = .{ .command = ".\\guard.ps1" }, .shells = both, .windows = true, .kind = .powershell, .strict = .guessed_powershell },
        .{ .hook = .{ .command = "powershell -File C:\\x.ps1" }, .shells = both, .windows = true, .kind = .powershell, .strict = .guessed_powershell },
        .{ .hook = .{ .command = "cmd /c guard.bat" }, .shells = both, .windows = true, .kind = .powershell, .strict = .guessed_powershell },
        .{ .hook = .{ .command = "cmd /c guard.bat" }, .shells = .{ .sh = sh, .powershell = null }, .windows = true, .kind = .bash, .strict = .windows_syntax },
        .{ .hook = .{ .command = "C:\\hooks\\guard.exe", .form = .{ .shell = .bash } }, .shells = both, .windows = true, .kind = .bash, .strict = null },
        .{ .hook = .{ .command = "C:\\hooks\\guard.exe" }, .shells = both, .windows = false, .kind = .bash, .strict = null },
        .{ .hook = .{ .command = "exit 2" }, .shells = .{ .sh = null, .powershell = ps }, .windows = true, .kind = .powershell, .strict = .no_sh },
        .{ .hook = .{ .command = "exit 2", .form = .{ .shell = .bash } }, .shells = .{ .sh = null, .powershell = ps }, .windows = true, .kind = .powershell, .strict = .no_sh },
        .{ .hook = .{ .command = "exit 2" }, .shells = .{ .sh = null, .powershell = null }, .windows = true, .kind = null, .strict = null },
        .{ .hook = .{ .command = "exit 2", .form = .{ .shell = .powershell } }, .shells = .{ .sh = sh, .powershell = null }, .windows = true, .kind = null, .strict = null },
    };
    for (cases) |case| {
        switch (chooseLaunch(case.hook, case.shells, case.windows)) {
            .shell => |chosen| {
                try testing.expectEqual(case.kind.?, chosen.shell.kind);
                try testing.expectEqual(case.strict, chosen.strict);
            },
            .no_shell => try testing.expect(case.kind == null),
            .exec, .unrunnable => return error.TestUnexpectedResult,
        }
    }
    try testing.expect(chooseLaunch(.{ .command = "node", .form = .{ .exec = &.{"guard.js"} } }, both, true) == .exec);
    try testing.expect(chooseLaunch(.{ .command = "Write-Host x", .form = .unrunnable }, both, true) == .unrunnable);
}

test "looksLikePowerShell: only the strong signs count" {
    const yes = [_][]const u8{
        "$env:USERPROFILE\\guard.exe",
        "if ($LASTEXITCODE -ne 0) { exit 2 }",
        "[Console]::Error.WriteLine('no'); exit 2",
        "Get-Content x | ConvertFrom-Json",
        "$x = 1; Write-Host $x",
        "& node guard.js",
        "  & 'C:\\Program Files\\nodejs\\node.exe' guard.js",
        "$input | Select-String rm",
        "if ($true) {\n  Write-Error stop\n}",
    };
    for (yes) |command| try testing.expect(looksLikePowerShell(command));
    const no = [_][]const u8{
        "echo blocked-by-hook >&2; exit 2",
        "./guard.ps1",
        "powershell -NoProfile -File guard.ps1",
        "node guard.js -ErrorAction Stop",
        "git status && npm test",
        "echo $HOME",
        "get-content x",
        "Get-content x",
        "echo Get-Help",
        "a && b &",
    };
    for (no) |command| try testing.expect(!looksLikePowerShell(command));
}

test "windowsShape: Windows syntax, Windows programs and plain POSIX commands" {
    const Case = struct { []const u8, WindowsShape };
    const cases = [_]Case{
        .{ "write-output x", .posix },
        .{ "echo blocked-by-hook >&2; exit 2", .posix },
        .{ "node guard.js", .posix },
        .{ "./guard.sh --strict", .posix },
        .{ "grep -q build.cmdline x", .posix },
        .{ "C:\\hooks\\guard.exe", .windows_syntax },
        .{ "node C:\\hooks\\guard.js", .windows_syntax },
        .{ "node .\\guard.js", .windows_syntax },
        .{ "python3 hooks/check.bat.py", .posix },
        .{ "node run.cmd --fast", .windows_syntax },
        .{ "bash ./guard.BAT", .windows_syntax },
        .{ ".\\guard.ps1", .powershell_program },
        .{ "guard.PS1 -Strict", .powershell_program },
        .{ "powershell -File C:\\x.ps1", .powershell_program },
        .{ "PWSH.EXE -NoProfile -File x.ps1", .powershell_program },
        .{ "cmd /c guard.bat", .powershell_program },
        .{ "\"cmd.exe\" /c exit 2", .powershell_program },
        .{ "node .claude\\hooks\\guard.js", .windows_syntax },
        .{ "node ..\\hooks\\guard.js", .windows_syntax },
        .{ "python \"hooks\\guard.py\"", .windows_syntax },
        .{ "hooks\\guard.exe", .windows_syntax },
        .{ "node ..\\hooks", .windows_syntax },
        .{ "grep '\\.env' .gitignore", .posix },
        .{ "grep 'foo\\.js' src", .posix },
        .{ "sed 's/\\n//' x", .posix },
        .{ "jq -r '.a\\\"b' x.json", .posix },
        .{ "printf 'a\\tb'", .posix },
        .{ "echo hooks\\guard", .posix },
        .{ "Write-Host x", .powershell },
        .{ "& node guard.js", .powershell },
    };
    for (cases) |case| {
        if (windowsShape(case[0]) != case[1]) {
            std.debug.print("{s}: {s}\n", .{ case[0], @tagName(windowsShape(case[0])) });
            return error.TestUnexpectedResult;
        }
    }
}

test "strictVerdictLost: PowerShell and Windows syntax keep only 0 and 2; a plain sh hook loses its verdict only when it did not run" {
    for ([_]StrictReason{ .no_sh, .guessed_powershell, .windows_syntax }) |reason| {
        try testing.expect(!strictVerdictLost(reason, 0));
        try testing.expect(!strictVerdictLost(reason, 2));
        for ([_]u8{ 1, 3, 126, 127, 255 }) |code| try testing.expect(strictVerdictLost(reason, code));
    }
    for ([_]u8{ 0, 1, 2, 3, 125, 128, 255 }) |code| try testing.expect(!strictVerdictLost(.sh_without_shell, code));
    try testing.expect(strictVerdictLost(.sh_without_shell, 126));
    try testing.expect(strictVerdictLost(.sh_without_shell, 127));
}

test "hook shell: a bash hook with no shell that exits 1 still lets the call through" {
    try expectPre(.{ .command = "cat >/dev/null; echo failed >&2; exit 1" }, .proceed);
}

test "hook shell: Windows hooks with no shell that are written for Windows block when they cannot answer and run as before when they can" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const shells = shell_mod.detectHookShells();
    const sh = shells.sh orelse return error.SkipZigTest;
    if (sh.kind != .bash or shells.powershell == null) return error.SkipZigTest;
    const blocked = [_][]const u8{
        "write-output x",
        "C:\\metacodes-no-such-dir\\guard.exe",
        ".\\metacodes-no-such-guard.ps1",
        "node C:\\metacodes-no-such-dir\\guard.js",
        "powershell -NoProfile -File C:\\metacodes-no-such-dir\\x.ps1",
        "cmd /c metacodes-no-such-guard.bat",
    };
    for (blocked) |command| {
        const lost = try expectPreLost(.{ .command = command }, .strict_exit);
        try noticeContains(lost, "Add \"shell\": \"powershell\"");
    }
    try expectPre(.{ .command = "powershell -NoProfile -Command exit 2" }, .block);
    try expectPre(.{ .command = "powershell -NoProfile -Command exit 0" }, .proceed);
    try expectPre(.{ .command = "cmd /c exit 0" }, .proceed);
    try expectPre(.{ .command = "cmd /c exit 2" }, .block);
}

test "chooseLaunch: on Windows a relative backslash path to a script keeps only 0 and 2, while escaped POSIX text stays a plain sh hook" {
    const sh: shell_mod.Shell = .{ .kind = .bash, .path = "C:\\Git\\bin\\bash.exe" };
    const ps: shell_mod.Shell = .{ .kind = .powershell, .path = "C:\\pwsh.exe" };
    const both: shell_mod.HookShells = .{ .sh = sh, .powershell = ps };
    const plain = [_][]const u8{ "grep '\\.env' .gitignore", "grep 'foo\\.js' src", "sed 's/\\n//' x", "jq -r '.a\\\"b' x.json", "printf 'a\\tb'" };
    for (plain) |command| {
        const chosen = chooseLaunch(.{ .command = command }, both, true).shell;
        try testing.expectEqual(StrictReason.sh_without_shell, chosen.strict.?);
        try testing.expect(!strictVerdictLost(chosen.strict.?, 1));
    }
    const windows = [_][]const u8{ "node .claude\\hooks\\guard.js", "node ..\\hooks\\guard.js", "python \"hooks\\guard.py\"", "hooks\\guard.exe" };
    for (windows) |command| {
        const chosen = chooseLaunch(.{ .command = command }, both, true).shell;
        try testing.expectEqual(StrictReason.windows_syntax, chosen.strict.?);
        try testing.expect(strictVerdictLost(chosen.strict.?, 1));
        try testing.expect(strictVerdictLost(chosen.strict.?, 127));
    }
}

test "runPostToolUse: plain text Read, Grep and MCP results reach stdin as valid JSON" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(testing.io, &root_buf)];
    const cap_path = try std.fs.path.join(alloc, &.{ root, "stdin.json" });
    defer alloc.free(cap_path);
    const cmd = try std.fmt.allocPrint(alloc, "cat > '{s}'; echo '{{\"additionalContext\":\"captured\"}}'", .{cap_path});
    defer alloc.free(cmd);
    const cmds = [_]HookCommand{.{ .command = cmd }};
    const entries = [_]HookEntry{.{ .matcher = "*", .commands = &cmds }};
    const set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &entries, .allocator = alloc };

    const Case = struct {
        tool_name: []const u8,
        args: []const u8,
        response: []const u8,
        expect_object: bool,
        expect_str: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{
            .tool_name = "Read",
            .args = "{\"file_path\":\"src/main.zig\"}",
            .response = "const s = \"hello\\nworld\";\nline2\t\x00\x01\x1b",
            .expect_object = false,
            .expect_str = "const s = \"hello\\nworld\";\nline2\t\x00\x01\x1b",
        },
        .{
            .tool_name = "Read",
            .args = "{\"file_path\":\"bad.bin\"}",
            .response = "raw\xff\xfebytes",
            .expect_object = false,
            .expect_str = "raw\u{FFFD}\u{FFFD}bytes",
        },
        .{
            .tool_name = "Grep",
            .args = "{\"pattern\":\"foo\"}",
            .response = "src/a.zig:10:const x = \"foo\";\nsrc/b.zig:20:\treturn x;",
            .expect_object = false,
            .expect_str = "src/a.zig:10:const x = \"foo\";\nsrc/b.zig:20:\treturn x;",
        },
        .{
            .tool_name = "mcp__srv__tool",
            .args = "{\"id\":1}",
            .response = "{\"content\":[{\"type\":\"text\",\"text\":\"truncated",
            .expect_object = false,
            .expect_str = "{\"content\":[{\"type\":\"text\",\"text\":\"truncated",
        },
        .{
            .tool_name = "mcp__srv__tool",
            .args = "{\"id\":2}",
            .response = "{\"ok\":true,\"items\":[1,2]}",
            .expect_object = true,
        },
        .{
            .tool_name = "Read",
            .args = "not-json-args",
            .response = "",
            .expect_object = false,
            .expect_str = "",
        },
    };

    for (cases) |case| {
        const ctx = runPostToolUse(&set, alloc, case.tool_name, case.args, case.response, null);
        defer if (ctx) |c| alloc.free(c);
        try testing.expect(ctx != null);
        try testing.expectEqualStrings("captured", ctx.?);

        const raw = try tmp.dir.readFileAlloc(testing.io, "stdin.json", alloc, .limited(1024 * 1024));
        defer alloc.free(raw);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
        try testing.expectEqualStrings("PostToolUse", parsed.value.object.get("hook_event_name").?.string);
        try testing.expectEqualStrings(case.tool_name, parsed.value.object.get("tool_name").?.string);
        const resp = parsed.value.object.get("tool_response").?;
        if (case.expect_object) {
            try testing.expect(resp == .object);
            try testing.expect(resp.object.get("ok").?.bool);
        } else {
            try testing.expect(resp == .string);
            try testing.expectEqualStrings(case.expect_str.?, resp.string);
        }
    }
}

test "hooks: output larger than 4 KiB completes without being killed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;

    const pre_block_cmds = [_]HookCommand{.{ .command = "cat >/dev/null; head -c 16384 /dev/zero | tr '\\000' x; echo '{\"decision\":\"block\"}'; exit 0" }};
    const pre_block_entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &pre_block_cmds }};
    const pre_block_set = HookSet{ .pre_tool_use = &pre_block_entries, .allocator = alloc };
    const pre_block_res = preAtExit(&pre_block_set, alloc, null);
    defer if (pre_block_res.modified_input) |mi| alloc.free(mi);
    try testing.expect(pre_block_res.outcome == .block);

    const pre_update_cmds = [_]HookCommand{.{ .command = "cat >/dev/null; printf '{\"updatedInput\":{\"content\":\"'; head -c 16384 /dev/zero | tr '\\000' a; printf '\"}}'; exit 0" }};
    const pre_update_entries = [_]HookEntry{.{ .matcher = "Write", .commands = &pre_update_cmds }};
    const pre_update_set = HookSet{ .pre_tool_use = &pre_update_entries, .allocator = alloc };
    const pre_update_res = runPreToolUseFullWithBudget(&pre_update_set, alloc, "Write", "{}", null, .until_exit);
    defer if (pre_update_res.modified_input) |mi| alloc.free(mi);
    try testing.expect(pre_update_res.outcome == .proceed);
    try testing.expect(pre_update_res.modified_input != null);
    try testing.expect(pre_update_res.modified_input.?.len > 16384);

    const post_cmds = [_]HookCommand{.{ .command = "cat >/dev/null; printf '{\"additionalContext\":\"'; head -c 16384 /dev/zero | tr '\\000' b; printf '\"}'; exit 0" }};
    const post_entries = [_]HookEntry{.{ .matcher = "*", .commands = &post_cmds }};
    const post_set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &post_entries, .allocator = alloc };
    const post_ctx = runPostToolUse(&post_set, alloc, "Read", "{}", "\"ok\"", null);
    defer if (post_ctx) |c| alloc.free(c);
    try testing.expect(post_ctx != null);
    try testing.expectEqual(@as(usize, 16384), post_ctx.?.len);

    const stop_cmds = [_]HookCommand{.{ .command = "cat >/dev/null; head -c 16384 /dev/zero | tr '\\000' e >&2; exit 2" }};
    const stop_entries = [_]HookEntry{.{ .matcher = "*", .commands = &stop_cmds }};
    var stop_res = runStopHooks(&stop_entries, alloc, "{}", null);
    defer stop_res.deinit(alloc);
    try testing.expect(stop_res.blocked);
    try testing.expect(stop_res.reason != null);
    try testing.expectEqual(MAX_REASON_BYTES, stop_res.reason.?.len);
}

test "hooks: output_cut_off takes precedence over signal-ended classification" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const alloc = testing.allocator;

    const over_cap_cmds = [_]HookCommand{.{ .command = "cat >/dev/null; yes X | head -c 1100000; exit 0" }};
    const over_cap_entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &over_cap_cmds }};
    const over_cap_set = HookSet{ .pre_tool_use = &over_cap_entries, .allocator = alloc };
    const over_cap_res = preAtExit(&over_cap_set, alloc, null);
    defer if (over_cap_res.modified_input) |mi| alloc.free(mi);
    try expectLost(over_cap_res, .output_cut_off);
    try noticeContains(over_cap_res.outcome.lost, "so its verdict was cut off; the tool call was blocked.");

    const sig_cmds = [_]HookCommand{.{ .command = "cat >/dev/null; kill -TERM $$" }};
    const sig_entries = [_]HookEntry{.{ .matcher = "Bash", .commands = &sig_cmds }};
    const sig_set = HookSet{ .pre_tool_use = &sig_entries, .allocator = alloc };
    const sig_res = preAtExit(&sig_set, alloc, null);
    defer if (sig_res.modified_input) |mi| alloc.free(mi);
    try expectLost(sig_res, .ended_unexpectedly);
    try noticeContains(sig_res.outcome.lost, "did not run to completion; the tool call was blocked.");
}

test "hooks: additionalContext caps single and accumulated output at 16 KiB on UTF-8 boundaries" {
    const alloc = testing.allocator;

    const cjk_count: usize = 5500;
    var cjk_buf: std.ArrayList(u8) = .empty;
    defer cjk_buf.deinit(alloc);
    for (0..cjk_count) |_| try cjk_buf.appendSlice(alloc, "中");
    const capped_cjk = try capAdditionalContext(alloc, cjk_buf.items);
    defer alloc.free(capped_cjk);
    try testing.expect(std.unicode.utf8ValidateSlice(capped_cjk));
    const expected_prefix_len = (MAX_ADDITIONAL_CONTEXT_BYTES / 3) * 3;
    const expected_omitted = cjk_buf.items.len - expected_prefix_len;
    const expected_trailer = try std.fmt.allocPrint(alloc, "\n...[additionalContext truncated: omitted {d} of {d} bytes (16 KiB limit)]", .{ expected_omitted, cjk_buf.items.len });
    defer alloc.free(expected_trailer);
    try testing.expect(std.mem.endsWith(u8, capped_cjk, expected_trailer));
    try testing.expectEqual(expected_prefix_len + expected_trailer.len, capped_cjk.len);

    if (builtin.os.tag == .windows) return;
    const single_cmd = "cat >/dev/null; printf '{\"additionalContext\":\"'; head -c 16384 /dev/zero | tr '\\000' k; printf '\"}'; exit 0";
    const multi_cmds = [_]HookCommand{
        .{ .command = single_cmd },
        .{ .command = single_cmd },
        .{ .command = single_cmd },
        .{ .command = single_cmd },
    };
    const multi_entries = [_]HookEntry{.{ .matcher = "*", .commands = &multi_cmds }};
    const multi_set = HookSet{ .pre_tool_use = &.{}, .post_tool_use = &multi_entries, .allocator = alloc };
    const combined = runPostToolUse(&multi_set, alloc, "Read", "{}", "\"ok\"", null);
    defer if (combined) |c| alloc.free(c);
    try testing.expect(combined != null);
    const total_raw: usize = 4 * 16384 + 3;
    const multi_trailer = try std.fmt.allocPrint(alloc, "\n...[additionalContext truncated: omitted {d} of {d} bytes (16 KiB limit)]", .{ total_raw - MAX_ADDITIONAL_CONTEXT_BYTES, total_raw });
    defer alloc.free(multi_trailer);
    try testing.expect(std.mem.endsWith(u8, combined.?, multi_trailer));
    try testing.expectEqual(MAX_ADDITIONAL_CONTEXT_BYTES + multi_trailer.len, combined.?.len);
}

test "hooks: malformed UTF-8 in additionalContext is repaired before enforcing the 16 KiB cap" {
    const alloc = testing.allocator;

    const short_bad = [_]u8{0xff} ** 100;
    const short_capped = try capAdditionalContext(alloc, &short_bad);
    defer alloc.free(short_capped);
    try testing.expect(std.unicode.utf8ValidateSlice(short_capped));
    try testing.expectEqual(@as(usize, 300), short_capped.len);
    try testing.expect(std.mem.indexOf(u8, short_capped, "additionalContext truncated") == null);

    const long_bad = [_]u8{0xff} ** 17000;
    const long_capped = try capAdditionalContext(alloc, &long_bad);
    defer alloc.free(long_capped);
    try testing.expect(std.unicode.utf8ValidateSlice(long_capped));
    const expected_prefix_len = (MAX_ADDITIONAL_CONTEXT_BYTES / 3) * 3;
    const repaired_len = long_bad.len * 3;
    const expected_omitted = repaired_len - expected_prefix_len;
    const expected_trailer = try std.fmt.allocPrint(alloc, "\n...[additionalContext truncated: omitted {d} of {d} bytes (16 KiB limit)]", .{ expected_omitted, repaired_len });
    defer alloc.free(expected_trailer);
    try testing.expect(std.mem.endsWith(u8, long_capped, expected_trailer));
    try testing.expectEqual(expected_prefix_len + expected_trailer.len, long_capped.len);
}
