//! **U11:中立输入意图(issue #3)** —— 所有前端的 raw input 在此归一为 typed
//! InputIntent。纯解析:无 *App、无 IO、无分配。
//!
//! 解析优先级 = loop.zig 既有顺序契约:**内建命令先于同名 Skill**(因而 Skill
//! 不能劫持 /review、/commit 等产品路由);`!` 前缀 = shell;其余 = prompt。
//! 前端(TUI/web/daemon)不得各自另写一份 slash 解析——本表是唯一动词面。

const std = @import("std");

/// 内建动词表(loop.zig 按它生成的 Verb 穷举派发;新增命令必须先登记于此)。
/// 分类只描述"谁负责":`.service` 由宿主处理会话命令,
/// `.local` 是纯展示/终端专属(渲染归各 UI;web/daemon 对 .local 报 unsupported,repl_only 的除外:它们按 TUI 未注册的名字原样发给模型)。
pub const VerbClass = enum { service, local };

pub const VerbSpec = struct {
    name: []const u8,
    class: VerbClass,
    /// `verb:payload` 冒号形式(仅离线测试钩子用;普通命令禁用,否则会劫持
    /// `pkg:skill` 的 Skill 调用语法)。
    colon_payload: bool = false,
    takes_args: bool = false,
    hidden: bool = false,
    test_only: bool = false,
    terminal: bool = true,
    repl_only: bool = false,
};

/// 完整动词表。**次序无关**(精确匹配);展示类动词的渲染留在各 UI,但解析归一。
pub const BUILTIN_VERBS = [_]VerbSpec{
    // ── service:config/会话 mutation 与 run 计划(全前端等价) ──
    .{ .name = "model", .class = .service, .takes_args = true },
    .{ .name = "mode", .class = .service, .takes_args = true },
    .{ .name = "compact", .class = .service },
    .{ .name = "add-dir", .class = .service, .takes_args = true },
    .{ .name = "effort", .class = .service, .takes_args = true },
    .{ .name = "retry", .class = .service },
    .{ .name = "edit", .class = .service, .takes_args = true }, // edit user message n and rerun from it (issue #432)
    .{ .name = "commit", .class = .service },
    .{ .name = "review", .class = .service },
    .{ .name = "init", .class = .service },
    // ── local:纯展示 / 终端专属(TUI 渲染;web/daemon → unsupported;repl_only → 原样发给模型) ──
    .{ .name = "exit", .class = .local },
    .{ .name = "help", .class = .local },
    .{ .name = "clear", .class = .local },
    .{ .name = "tools", .class = .local, .hidden = true, .repl_only = true },
    .{ .name = "skills", .class = .local },
    .{ .name = "hooks", .class = .local },
    .{ .name = "goal", .class = .local, .takes_args = true }, // 状态迁移 + 调度耦合,迁移列 deferred(issue #3 回复)
    .{ .name = "loop", .class = .local, .takes_args = true, .hidden = true, .repl_only = true },
    .{ .name = "kg", .class = .local, .takes_args = true, .repl_only = true },
    .{ .name = "status", .class = .local },
    .{ .name = "theme", .class = .local, .takes_args = true, .repl_only = true },
    .{ .name = "cost", .class = .local, .repl_only = true },
    .{ .name = "models", .class = .local, .repl_only = true },
    .{ .name = "login", .class = .local, .takes_args = true },
    .{ .name = "logout", .class = .local, .takes_args = true },
    .{ .name = "providers", .class = .local, .takes_args = true, .hidden = true, .repl_only = true },
    .{ .name = "alias", .class = .local, .takes_args = true, .hidden = true, .repl_only = true },
    .{ .name = "transcript", .class = .local },
    .{ .name = "release", .class = .local },
    .{ .name = "rewind", .class = .local },
    .{ .name = "resume", .class = .local, .takes_args = true }, // 会话轴(U5/U8),显式排除见 U2 §1.5
    .{ .name = "doctor", .class = .local, .repl_only = true },
    .{ .name = "config", .class = .local, .takes_args = true, .hidden = true, .repl_only = true },
    .{ .name = "mcp", .class = .local, .takes_args = true },
    .{ .name = "teamwork", .class = .local, .takes_args = true },
    .{ .name = "btw", .class = .local, .takes_args = true, .repl_only = true },
    .{ .name = "recap", .class = .local, .repl_only = true },
    .{ .name = "agents", .class = .local },
    .{ .name = "feedback", .class = .local, .takes_args = true },
    .{ .name = "bug", .class = .local, .takes_args = true },
    .{ .name = "permissions", .class = .local },
    .{ .name = "memory", .class = .local, .takes_args = true }, // edit 走 $EDITOR(tty),终端宏
    .{ .name = "terminal-setup", .class = .local, .takes_args = true }, // 改的是本机终端的配置,只对终端前端有意义
    .{ .name = "language", .class = .local, .takes_args = true },
    // 离线渲染测试钩子(终端专属)
    .{ .name = "task-test", .class = .local, .colon_payload = true, .test_only = true, .repl_only = true },
    .{ .name = "task-test-done", .class = .local, .colon_payload = true, .test_only = true, .repl_only = true },
    .{ .name = "agent-test", .class = .local, .colon_payload = true, .test_only = true, .repl_only = true },
    .{ .name = "agent-test-multi", .class = .local, .test_only = true, .repl_only = true },
    .{ .name = "agent-churn-test", .class = .local, .test_only = true, .repl_only = true },
    .{ .name = "md-test", .class = .local, .test_only = true, .repl_only = true },
    .{ .name = "compact-stress-test", .class = .local, .test_only = true, .repl_only = true },
};

pub const Verb = blk: {
    var names: [BUILTIN_VERBS.len][]const u8 = undefined;
    var values: [BUILTIN_VERBS.len]u8 = undefined;
    for (BUILTIN_VERBS, 0..) |spec, i| {
        names[i] = spec.name;
        values[i] = i;
    }
    break :blk @Enum(u8, .exhaustive, &names, &values);
};

pub fn verbSpec(verb: Verb) VerbSpec {
    return BUILTIN_VERBS[@intFromEnum(verb)];
}

/// typed 输入意图。所有 slice 均**借 caller 的 raw 输入**(零拷贝;宿主在
/// dispatch/append 完成前保持 raw 存活——三个前端的输入缓冲都满足)。
pub const InputIntent = union(enum) {
    /// 空提交(纯空白)→ 无操作。
    empty,
    /// 普通用户消息(append → run)。
    prompt: []const u8,
    /// `!cmd` shell 直执行(输出进入对话上下文)。
    shell: []const u8,
    /// `/verb [args]`,verb 在 BUILTIN_VERBS 表内。
    command: Command,
    /// `/head [rest]`,head 不是内建动词 → Skill 候选(宿主经 skill runtime
    /// 解析;不可用时按现契约回落 unknown/文本)。
    skill: Skill,

    pub const Command = struct {
        verb: []const u8,
        args: []const u8,
        class: VerbClass,

        pub fn id(command: Command) Verb {
            return std.meta.stringToEnum(Verb, command.verb).?;
        }
    };
    pub const Skill = struct { head: []const u8, rest: []const u8 };
};

fn lookupVerb(name: []const u8) ?VerbClass {
    for (BUILTIN_VERBS) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec.class;
    }
    return null;
}

/// 解析一条 raw 输入(caller 已/未 trim 均可)。总函数:任何输入恰好落一个意图。
/// 特例对齐 loop.zig:裸 `exit` 与 `/exit` 等价;整行 `?` = shortcuts 帮助(local)。
/// `/task-test:label` 这类 `verb:payload` 形式:冒号前缀匹配表内动词时归 command,
/// args = 冒号后原文。
pub fn parse(raw: []const u8) InputIntent {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .empty;
    if (std.mem.eql(u8, trimmed, "exit"))
        return .{ .command = .{ .verb = "exit", .args = "", .class = .local } };
    if (std.mem.eql(u8, trimmed, "?"))
        return .{ .command = .{ .verb = "help", .args = "shortcuts", .class = .local } };
    if (trimmed[0] == '!') {
        return .{ .shell = std.mem.trim(u8, trimmed[1..], " \t") };
    }
    if (trimmed[0] != '/') return .{ .prompt = trimmed };

    const body = trimmed[1..];
    if (body.len == 0) return .{ .prompt = trimmed }; // 裸 "/" 不是命令
    // `verb:payload` 测试钩子形式(/task-test:my label):冒号后整段(含空格)是
    // payload,须在空格切分**之前**识别。
    // 仅 colon_payload 动词参与:普通动词的 `x:y` 形式留给 Skill 语法(pkg:skill)。
    for (BUILTIN_VERBS) |spec| {
        if (spec.colon_payload and
            body.len > spec.name.len and
            std.mem.startsWith(u8, body, spec.name) and
            body[spec.name.len] == ':')
        {
            return .{ .command = .{
                .verb = spec.name,
                .args = body[spec.name.len + 1 ..],
                .class = spec.class,
            } };
        }
    }
    const head_end = std.mem.indexOfAny(u8, body, " \t\r\n") orelse body.len;
    const head = body[0..head_end];
    const args = std.mem.trim(u8, body[head_end..], " \t\r\n");
    if (lookupVerb(head)) |class| {
        return .{ .command = .{ .verb = head, .args = args, .class = class } };
    }
    return .{ .skill = .{ .head = head, .rest = args } };
}

pub const Unregistered = union(enum) {
    text,
    name: []const u8,
};

pub fn unregistered(raw: []const u8) ?Unregistered {
    const line = std.mem.trim(u8, raw, name_end);
    if (line.len == 0 or line[0] != '/') return null;
    const rest = line[1..];
    const name = rest[0 .. std.mem.indexOfAny(u8, rest, name_end) orelse rest.len];
    if (!invocationName(name)) return .text;
    for (BUILTIN_VERBS) |spec| {
        if (!spec.repl_only and std.mem.eql(u8, spec.name, name)) return null;
    }
    return .{ .name = name };
}

pub fn closestCommand(name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    var best: ?[]const u8 = null;
    var best_dist: usize = 3;
    var best_len_diff: usize = 0;
    for (BUILTIN_VERBS) |spec| {
        if (spec.repl_only or spec.hidden or spec.test_only) continue;
        const dist = editDistance(name, spec.name) orelse continue;
        const len_diff = if (name.len > spec.name.len) name.len - spec.name.len else spec.name.len - name.len;
        if (dist == 0 or dist >= name.len) continue;
        if (dist > best_dist or (dist == best_dist and len_diff >= best_len_diff)) continue;
        best = spec.name;
        best_dist = dist;
        best_len_diff = len_diff;
    }
    return best;
}

fn editDistance(a: []const u8, b: []const u8) ?usize {
    const max_len: usize = 48;
    if (a.len > max_len or b.len > max_len) return null;
    var row_prev2: [max_len + 1]usize = undefined;
    var row_prev: [max_len + 1]usize = undefined;
    var row_curr: [max_len + 1]usize = undefined;
    for (0..b.len + 1) |j| row_prev[j] = j;
    for (1..a.len + 1) |i| {
        row_curr[0] = i;
        const ai = std.ascii.toLower(a[i - 1]);
        for (1..b.len + 1) |j| {
            const bj = std.ascii.toLower(b[j - 1]);
            const cost: usize = if (ai == bj) 0 else 1;
            var v = @min(@min(row_prev[j] + 1, row_curr[j - 1] + 1), row_prev[j - 1] + cost);
            if (i > 1 and j > 1 and ai == std.ascii.toLower(b[j - 2]) and std.ascii.toLower(a[i - 2]) == bj) {
                v = @min(v, row_prev2[j - 2] + 1);
            }
            row_curr[j] = v;
        }
        row_prev2 = row_prev;
        row_prev = row_curr;
    }
    return row_prev[b.len];
}

pub fn unregisteredNote(buffer: []u8, name: []const u8) []const u8 {
    if (closestCommand(name)) |suggestion| {
        return std.fmt.bufPrint(buffer, "/{s} is not a registered command or skill, so it was sent as a message. Did you mean /{s}?", .{ name, suggestion }) catch "";
    }
    return std.fmt.bufPrint(buffer, "/{s} is not a registered command or skill, so it was sent as a message.", .{name}) catch "";
}

pub const max_invocation_name = 128;
const name_end = " \t\r\n";

fn invocationName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_invocation_name) return false;
    const view = std.unicode.Utf8View.init(name) catch return false;
    var it = view.iterator();
    var index: usize = 0;
    while (it.nextCodepoint()) |c| : (index += 1) {
        const allowed = if (c < 0x80)
            std.ascii.isAlphanumeric(@intCast(c)) or c == '_' or (index > 0 and (c == ':' or c == '-'))
        else
            c > 0x9f and !unicodeSpaceOrFormat(c);
        if (!allowed) return false;
    }
    return true;
}

fn unicodeSpaceOrFormat(c: u21) bool {
    return switch (c) {
        0xa0, 0xad, 0x1680, 0x180e, 0x2000...0x200f, 0x2028...0x202f, 0x205f...0x206f, 0x3000, 0xfeff => true,
        else => false,
    };
}

// ============================================================================
// Tests(纯解析,零依赖)
// ============================================================================
const testing = std.testing;

test "parse: 空/纯空白 → empty" {
    try testing.expect(parse("") == .empty);
    try testing.expect(parse("  \t\r\n") == .empty);
}

test "parse: 普通文本与裸 / → prompt" {
    try testing.expectEqualStrings("hello world", parse("  hello world \n").prompt);
    try testing.expect(parse("/") == .prompt);
    try testing.expect(parse("what is 1/2?") == .prompt);
}

test "parse: shell 前缀" {
    try testing.expectEqualStrings("ls -la", parse("!ls -la").shell);
    try testing.expectEqualStrings("", parse("!").shell);
}

test "parse: 内建命令与参数切分" {
    const c = parse("/model use claude-x").command;
    try testing.expectEqualStrings("model", c.verb);
    try testing.expectEqualStrings("use claude-x", c.args);
    try testing.expect(c.class == .service);

    const m = parse("/mode plan").command;
    try testing.expectEqualStrings("mode", m.verb);
    try testing.expectEqualStrings("plan", m.args);

    const h = parse("/help").command;
    try testing.expect(h.class == .local);

    const b = parse("/bug the reply ignored me").command;
    try testing.expectEqualStrings("bug", b.verb);
    try testing.expectEqualStrings("the reply ignored me", b.args);
    try testing.expect(b.class == .local);
    try testing.expect(parse("/feedback").command.class == .local);
}

test "parse: 裸 exit 与 ? 特例" {
    try testing.expectEqualStrings("exit", parse("exit").command.verb);
    const q = parse("?").command;
    try testing.expectEqualStrings("help", q.verb);
    try testing.expectEqualStrings("shortcuts", q.args);
}

test "parse: 非内建 slash → skill 候选(内建优先契约)" {
    const s = parse("/mypkg:deploy prod --fast").skill;
    try testing.expectEqualStrings("mypkg:deploy", s.head);
    try testing.expectEqualStrings("prod --fast", s.rest);
    // 内建同名不会落 skill:
    try testing.expect(parse("/review") == .command);
    // 但 `内建名:skill` 是合法 Skill 语法,不被冒号钩子劫持:
    const hijack = parse("/model:deploy prod").skill;
    try testing.expectEqualStrings("model:deploy", hijack.head);
}

test "parse: task-test 冒号 payload 形式" {
    const t = parse("/task-test:my label").command;
    try testing.expectEqualStrings("task-test", t.verb);
    try testing.expectEqualStrings("my label", t.args);
    // 普通空格形式不受影响
    const t2 = parse("/task-test running").command;
    try testing.expectEqualStrings("running", t2.args);
}

test "parse: 命令名后的换行也分隔参数" {
    const t = parse("/teamwork\nbuild the thing").command;
    try testing.expectEqualStrings("teamwork", t.verb);
    try testing.expectEqualStrings("build the thing", t.args);
}

test "Command.id 与 verbSpec 回到登记的那一项" {
    for (BUILTIN_VERBS) |spec| {
        const command: InputIntent.Command = .{ .verb = spec.name, .args = "", .class = spec.class };
        try testing.expectEqualStrings(spec.name, verbSpec(command.id()).name);
    }
}

test "unregistered: a name metacodes-tui does not register, read as it reads one" {
    try testing.expectEqualStrings("vim", unregistered("/vim").?.name);
    try testing.expectEqualStrings("theme", unregistered("  /theme light\n").?.name);
    try testing.expectEqualStrings("task-test:a", unregistered("/task-test:a label").?.name);
    try testing.expectEqualStrings("model:deploy", unregistered("/model:deploy prod").?.name);
    try testing.expectEqualStrings("中文", unregistered("/中文 x").?.name);
    try testing.expectEqualStrings("a_b-c:d", unregistered("/a_b-c:d").?.name);
    for ([_][]const u8{ "/login", "/status", "/help", "/model", "/mode plan", "/edit 1 x", "/retry", "/teamwork\nbuild" }) |line| {
        try testing.expect(unregistered(line) == null);
    }
    for ([_][]const u8{ "hello", "exit", "?", "!ls", "", "  " }) |line| try testing.expect(unregistered(line) == null);
}

test "unregistered: a / line whose name is no command name is plain text" {
    for ([_][]const u8{ "/", "/ spaced", "/-dash", "/:colon", "/a.b", "/usr/local/bin/tool", "/a\u{00a0}b", "/a\u{200b}b", "/\x80", "/\xff" }) |line| {
        try testing.expect(unregistered(line).? == .text);
    }
    const longest = "/" ++ "n" ** max_invocation_name;
    try testing.expectEqualStrings(longest[1..], unregistered(longest).?.name);
    try testing.expect(unregistered(longest ++ "n").? == .text);
}

test "unregisteredNote: the words metacodes-tui shows" {
    var buffer: [320]u8 = undefined;
    try testing.expectEqualStrings("/vim is not a registered command or skill, so it was sent as a message.", unregisteredNote(&buffer, "vim"));
    try testing.expectEqualStrings("/modle is not a registered command or skill, so it was sent as a message. Did you mean /model?", unregisteredNote(&buffer, "modle"));
    try testing.expectEqualStrings("/clera is not a registered command or skill, so it was sent as a message. Did you mean /clear?", unregisteredNote(&buffer, "clera"));
    try testing.expectEqualStrings("/MODLE is not a registered command or skill, so it was sent as a message. Did you mean /model?", unregisteredNote(&buffer, "MODLE"));
    try testing.expectEqualStrings("/nope is not a registered command or skill, so it was sent as a message. Did you mean /mode?", unregisteredNote(&buffer, "nope"));
    try testing.expect(closestCommand("x") == null);
    try testing.expect(closestCommand("") == null);
    const longest = "n" ** max_invocation_name;
    try testing.expect(unregisteredNote(&buffer, longest).len > longest.len);
}
