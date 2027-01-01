const std = @import("std");
const cc = @import("cc");
const cli_args = @import("cli_arguments.zig");
const App = @import("metacodes-runner").app_root.App;
const headless_runner = @import("metacodes-runner").headless;
const hosted_run = @import("../helpers/hosted_run.zig");
const core = @import("test_core");
const harness = @import("harness");
const ppaths = @import("platform").paths;

const session_service = cc.session_service;
const session_intent = cc.session_intent;

const EnvGuard = struct {
    allocator: std.mem.Allocator,
    name: [*:0]const u8,
    previous: ?[:0]u8,

    fn set(allocator: std.mem.Allocator, name: [*:0]const u8, value: [*:0]const u8) !EnvGuard {
        const previous = if (std.c.getenv(name)) |raw| try allocator.dupeZ(u8, std.mem.span(raw)) else null;
        ppaths.setEnv(name, value);
        return .{ .allocator = allocator, .name = name, .previous = previous };
    }

    fn restore(self: *EnvGuard) void {
        if (self.previous) |previous| {
            ppaths.setEnv(self.name, previous.ptr);
            self.allocator.free(previous);
        } else {
            ppaths.unsetEnv(self.name);
        }
        self.* = undefined;
    }
};

/// 真 App fixture(对齐 plugin_runtime_test 惯例):tmp HOME + NO_PROBE,arena 生命周期。
const AppFixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    io_rt: std.Io.Threaded,
    home_guard: EnvGuard,
    probe_guard: EnvGuard,
    app: *App,

    /// **in-place** 初始化(self 必须是 caller 栈上的最终地址):arena.allocator()/io_rt.io()
    /// 捕获 &self.arena/&self.io_rt——按值返回会悬垂(App 持着搬走前的旧地址)。
    fn setup(self: *AppFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const len = try self.tmp.dir.realPath(std.testing.io, &root_buffer);
        const root = root_buffer[0..len];

        self.arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        errdefer self.arena.deinit();
        const allocator = self.arena.allocator();

        const home_z = try allocator.dupeZ(u8, root);
        self.home_guard = try EnvGuard.set(std.testing.allocator, "HOME", home_z.ptr);
        errdefer self.home_guard.restore();
        self.probe_guard = try EnvGuard.set(std.testing.allocator, "METACODES_NO_PROBE", "1");
        errdefer self.probe_guard.restore();

        const argv = [_][*:0]const u8{ "metacodes", "--permission", "bypassPermissions" };
        const config = cli_args.parse(&argv, allocator);
        try std.testing.expect(config.parse_error == null);

        self.io_rt = @import("platform").signal.threadedIo(allocator, .{});
        errdefer self.io_rt.deinit();
        self.app = try App.init(allocator, self.io_rt.io(), config, "test-key");
    }

    fn deinit(self: *AppFixture) void {
        self.app.deinit();
        self.io_rt.deinit();
        self.probe_guard.restore();
        self.home_guard.restore();
        self.arena.deinit();
        self.tmp.cleanup();
    }
};

test "U11 parity: 意图表与 dispatch 分类一致(service 动词必被 service 消化)" {
    // 纯解析层:BUILTIN_VERBS 每个动词 `/verb` 都解析回同名 command + 同 class——
    // 三前端共用此表,新增动词漏登记会在此暴露。
    for (session_intent.BUILTIN_VERBS) |spec| {
        var buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "/{s}", .{spec.name});
        const intent = session_intent.parse(line);
        try std.testing.expect(intent == .command);
        try std.testing.expectEqualStrings(spec.name, intent.command.verb);
        try std.testing.expectEqual(spec.class, intent.command.class);
    }
    // 非表内 head 落 skill 车道(内建优先契约的另一半)。
    try std.testing.expect(session_intent.parse("/definitely-not-a-verb x") == .skill);
}

test "parity: web/daemon 对终端命令 /status 回答 unsupported,不当作 Skill" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const a = std.testing.allocator;
    var journal = core.event_journal.EventJournal.init(a);
    defer journal.deinit();
    var wb = cc.web_backend.WebBackend.init(a, &journal);
    defer wb.deinit();

    for ([_][]const u8{ "/status", "/login", "/logout", "/teamwork", "/transcript", "/release", "/rewind", "/language" }) |line| {
        const intent = session_intent.parse(line);
        try std.testing.expect(intent == .command);
        try std.testing.expectEqual(session_intent.VerbClass.local, intent.command.class);
        var svc = session_service.SessionService.init(fx.app.sessionCommands());
        try std.testing.expectEqual(session_service.CommandOutcome.Kind.unhandled, session_service.configOutcome(&svc, fx.arena.allocator(), session_intent.parse(line)).kind);
        const cursor = journal.count();
        cc.web_session.execConfigCommand(&svc, a, &wb, line, intent);
        const events = (try journal.waitSince(a, cursor, 0)) orelse return error.MissingCommandResult;
        defer {
            for (events) |event| a.free(event);
            a.free(events);
        }
        try std.testing.expectEqual(@as(usize, 1), events.len);
        try std.testing.expect(std.mem.indexOf(u8, events[0], "CommandUnsupported") != null);
        try std.testing.expect(std.mem.indexOf(u8, events[0], line) != null);
    }
}

fn tuiCommandsDir(a: std.mem.Allocator) ![]u8 {
    return std.fs.path.join(a, &.{ "apps", "cli", "tui-rs", "src", "commands" });
}

test "parity: serve's note for an unregistered name is metacodes-tui's, word for word" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const table_path = try std.fs.path.join(a, &.{ "apps", "cli", "tui-rs", "l10n", "en.json" });
    defer a.free(table_path);
    const source = try std.Io.Dir.cwd().readFileAlloc(io, table_path, a, .limited(1 << 20));
    defer a.free(source);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, source, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get("cmd.unregistered") orelse return error.MissingUnregisteredNote;
    const template = switch (value) {
        .string => |text| text,
        else => return error.InvalidUnregisteredNote,
    };
    var buffer: [320]u8 = undefined;
    const note = session_intent.unregisteredNote(&buffer, "x");
    try std.testing.expect(std.mem.startsWith(u8, note, "/x "));
    const expected = try std.fmt.allocPrint(a, "{{head}}{s}", .{note[2..]});
    defer a.free(expected);
    try std.testing.expectEqualStrings(expected, template);

    const suggest_value = parsed.value.object.get("cmd.unregistered_suggest") orelse return error.MissingUnregisteredNote;
    const suggest_template = switch (suggest_value) {
        .string => |text| text,
        else => return error.InvalidUnregisteredNote,
    };
    const suggest_note = session_intent.unregisteredNote(&buffer, "modle");
    try std.testing.expectEqualStrings("/modle is not a registered command or skill, so it was sent as a message. Did you mean /model?", suggest_note);
    const tail_idx = std.mem.indexOf(u8, suggest_note, "/model?").?;
    const expected_suggest = try std.fmt.allocPrint(a, "{{head}}{s}{{suggestion}}{s}", .{ suggest_note[6..tail_idx], suggest_note[tail_idx + "/model".len ..] });
    defer a.free(expected_suggest);
    try std.testing.expectEqualStrings(expected_suggest, suggest_template);
}

test "parity: the terminal commands serve knows are the ones metacodes-tui registers" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const dir_path = try tuiCommandsDir(a);
    defer a.free(dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var registered: std.ArrayList([]u8) = .empty;
    defer {
        for (registered.items) |name| a.free(name);
        registered.deinit(a);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".rs")) continue;
        const source = try dir.readFileAlloc(io, entry.name, a, .limited(1 << 20));
        defer a.free(source);
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const field = "    name: \"";
            if (!std.mem.startsWith(u8, line, field)) continue;
            const rest = line[field.len..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse return error.TestUnreadableCommandName;
            try registered.append(a, try a.dupe(u8, rest[0..end]));
        }
    }
    try std.testing.expect(registered.items.len > 0);
    for (registered.items) |name| {
        const spec = for (session_intent.BUILTIN_VERBS) |spec| {
            if (std.mem.eql(u8, spec.name, name)) break spec;
        } else {
            std.debug.print("metacodes-tui registers /{s}, which session_intent.BUILTIN_VERBS does not list\n", .{name});
            return error.TestUnknownTuiCommand;
        };
        try std.testing.expect(!spec.repl_only);
    }
    for (session_intent.BUILTIN_VERBS) |spec| {
        if (spec.class != .local) continue;
        const in_tui = for (registered.items) |name| {
            if (std.mem.eql(u8, spec.name, name)) break true;
        } else false;
        if (in_tui == spec.repl_only) {
            std.debug.print("/{s}: repl_only is {} but metacodes-tui {s} it\n", .{ spec.name, spec.repl_only, if (in_tui) "registers" else "does not register" });
            return error.TestReplOnlyMismatch;
        }
    }
}

test "SessionService: compact → compacted + 结构化 data + render" {
    const a = std.testing.allocator;
    var app: App = undefined;
    app.conversation = .init(a);
    defer app.conversation.deinit();
    app.api_client.model = "test-model";
    app.api_client.model_context = null;
    app.api_client.host_capabilities = .{};
    app.api_client.catalog = .init(a);
    defer app.api_client.catalog.deinit();
    var svc = session_service.SessionService.init(app.sessionCommands());
    const o = svc.exec(std.testing.allocator, "compact", "");
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.compacted, o.kind);
    try std.testing.expectEqual(@as(usize, 0), o.data.compact.dropped); // 空对话
    var buf: [80]u8 = undefined;
    try std.testing.expectEqualStrings("compacted 0 messages (0 → 0 active)", o.render(&buf));
}

test "SessionService: compact acts past half of the model's input window" {
    const a = std.testing.allocator;
    var app: App = undefined;
    app.conversation = .init(a);
    app.transcript_writer = null;
    app.transcript_not_opened = null;
    defer app.conversation.deinit();
    app.api_client.model = "small-window";
    app.api_client.model_context = null;
    app.api_client.host_capabilities = .{};
    app.api_client.catalog = .init(a);
    defer app.api_client.catalog.deinit();
    for (0..6) |i| try app.conversation.appendText(if (i % 2 == 0) .user else .assistant, "a message long enough to count");
    var svc = session_service.SessionService.init(app.sessionCommands());
    const kept = svc.exec(a, "compact", "").data.compact;
    try std.testing.expectEqual(@as(usize, 100_000), kept.threshold);
    try std.testing.expectEqual(@as(usize, 0), kept.dropped);
    try app.api_client.catalog.entries.append(a, .{ .model_id = try a.dupe(u8, "small-window"), .max_tokens = null, .max_input_tokens = 40 });
    const dropped = svc.exec(a, "compact", "").data.compact;
    try std.testing.expectEqual(@as(usize, 20), dropped.threshold);
    try std.testing.expect(dropped.context_tokens > dropped.threshold);
    try std.testing.expectEqual(@as(usize, 3), dropped.dropped);
}

test "U11 parity: execLine 在真 App 上的 config mutation 语义(mode/compact)" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    var svc = session_service.SessionService.init(app.sessionCommands());
    const alloc = fx.arena.allocator();

    // /mode <name>(web/daemon 的字面路径;TUI /mode 同一调用)。
    const d_mode = session_service.configOutcome(&svc, alloc, session_intent.parse("/mode auto"));

    try std.testing.expectEqual(session_service.CommandOutcome.Kind.mode_changed, d_mode.kind);
    try std.testing.expectEqual(core.types_mod.PermissionMode.auto, app.permMode());
    // 连字符归一(web 客户端习惯)与非法名 fail-closed。
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.mode_changed, session_service.configOutcome(&svc, alloc, session_intent.parse("/mode accept-edits")).kind);
    try std.testing.expectEqual(core.types_mod.PermissionMode.accept_edits, app.permMode());
    const bad = session_service.configOutcome(&svc, alloc, session_intent.parse("/mode not-a-mode"));
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.err, bad.kind);
    try std.testing.expectEqual(core.types_mod.PermissionMode.accept_edits, app.permMode()); // 未变

    // /compact 结构化载荷(TUI/web 各自渲染同一份数据)。
    const d_compact = session_service.configOutcome(&svc, alloc, session_intent.parse("/compact"));
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.compacted, d_compact.kind);
    try std.testing.expectEqual(@as(usize, app.api_client.resolveMaxInputTokens() / 2), d_compact.data.compact.threshold);

    // 终端表达类(.local)动词在 service 层 unhandled——web/daemon 报 unsupported,
    // TUI 自渲染;它们**不产生**任何会话 mutation。
    const before_len = app.conversation.messages.items.len;
    const d_local = session_service.configOutcome(&svc, alloc, session_intent.parse("/help"));
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.unhandled, d_local.kind);

    try std.testing.expectEqual(before_len, app.conversation.messages.items.len);
}

test "parity: /add-dir refuses a missing path and a file and keeps the settings; a directory is added by its absolute path (#1073)" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    var svc = session_service.SessionService.init(app.sessionCommands());
    const alloc = fx.arena.allocator();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try fx.tmp.dir.realPath(std.testing.io, &root_buffer)];
    try fx.tmp.dir.createDirPath(std.testing.io, "extra");
    try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "plain.txt", .data = "" });
    const dirs_before = app.additionalDirs().len;
    try std.testing.expect(app.config.add_dirs == null);

    const refused = [_]struct { path: []const u8, err_name: []const u8 }{
        .{ .path = "missing", .err_name = "FileNotFound" },
        .{ .path = "plain.txt", .err_name = "NotDir" },
    };
    for (refused) |case| {
        const line = try std.fmt.allocPrint(alloc, "/add-dir {s}/{s}", .{ root, case.path });
        const d = session_service.configOutcome(&svc, alloc, session_intent.parse(line));
        try std.testing.expectEqual(session_service.CommandOutcome.Kind.err, d.kind);
        try std.testing.expect(!d.ok);
        try std.testing.expectEqualStrings(case.err_name, d.data.err_name);
        try std.testing.expect(app.config.add_dirs == null);
        try std.testing.expectEqual(dirs_before, app.additionalDirs().len);
    }

    const extra = try std.fs.path.join(alloc, &.{ root, "extra" });
    const line = try std.fmt.allocPrint(alloc, "/add-dir {s}/./extra", .{root});
    const d = session_service.configOutcome(&svc, alloc, session_intent.parse(line));
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.dirs_changed, d.kind);
    try std.testing.expectEqualStrings(extra, app.config.add_dirs.?);
    try std.testing.expectEqual(dirs_before + 1, app.additionalDirs().len);
}

test "parity: /add-dir reads a leading ~ as the home directory (#1073)" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    var svc = session_service.SessionService.init(app.sessionCommands());
    const alloc = fx.arena.allocator();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try fx.tmp.dir.realPath(std.testing.io, &root_buffer)];
    try fx.tmp.dir.createDirPath(std.testing.io, "proj");
    const proj = try std.fs.path.join(alloc, &.{ root, "proj" });

    const d_proj = session_service.configOutcome(&svc, alloc, session_intent.parse("/add-dir ~/proj"));
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.dirs_changed, d_proj.kind);
    try std.testing.expectEqualStrings(proj, app.config.add_dirs.?);

    const d_home = session_service.configOutcome(&svc, alloc, session_intent.parse("/add-dir ~"));
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.dirs_changed, d_home.kind);
    var entries = std.mem.splitScalar(u8, app.config.add_dirs.?, 0);
    try std.testing.expectEqualStrings(proj, entries.next().?);
    try std.testing.expectEqualStrings(root, entries.next().?);
    try std.testing.expect(entries.next() == null);
}

test "parity: a bare /mode reports the mode in force, changes nothing and is worded apart from a change (#1073)" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    var svc = session_service.SessionService.init(app.sessionCommands());
    const alloc = fx.arena.allocator();
    var buf: [128]u8 = undefined;
    const Mode = core.types_mod.PermissionMode;

    const starts = [_]struct { set: ?[]const u8, mode: Mode, shown: []const u8 }{
        .{ .set = null, .mode = .bypass_permissions, .shown = "permission mode: bypass_permissions" },
        .{ .set = "/mode default", .mode = .default, .shown = "permission mode: default" },
        .{ .set = "/mode accept-edits", .mode = .accept_edits, .shown = "permission mode: accept_edits" },
        .{ .set = "/mode dontAsk", .mode = .dont_ask, .shown = "permission mode: dont_ask" },
    };
    for (starts) |start| {
        if (start.set) |line| {
            const set = session_service.configOutcome(&svc, alloc, session_intent.parse(line));
            try std.testing.expectEqual(session_service.CommandOutcome.Kind.mode_changed, set.kind);
            try std.testing.expect(!std.mem.eql(u8, start.shown, set.render(&buf)));
        }
        for (0..2) |_| {
            const shown = session_service.configOutcome(&svc, alloc, session_intent.parse("/mode"));

            try std.testing.expectEqual(session_service.CommandOutcome.Kind.noop, shown.kind);
            try std.testing.expect(shown.ok);
            try std.testing.expectEqual(start.mode, shown.data.mode);
            try std.testing.expectEqualStrings(start.shown, shown.render(&buf));
            try std.testing.expectEqual(start.mode, app.permMode());
        }
    }
}

test "U11 parity: 过程义务门是宿主契约字段,canonical 不带(delivery_cadence 显式排除)" {
    // Codex round 6 (2026-09-21):注入宏 run / web 会话走 canonical 装配,若 canonical 带
    // cadence,一次 `/commit` 就多落一条终局记录,trace 契约(每份 journal 一条)作废。
    // 排除是设计决定,本测试让"顺手接上"变成显式改动。正向面见
    // tests/component/delivery_cadence_test.zig(REPL 主 run 与 headless 都接)。
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    app.config.delivery_cadence = true;
    app.config.delivery_cadence_observe = true;
    app.config.delivery_cadence_first = 1;
    app.config.delivery_cadence_second = 2;
    const canonical = hosted_run.buildRunOptions(app, null);
    const defaults = core.agent_loop.Options{ .session = canonical.session, .abort = canonical.abort };
    try std.testing.expect(!canonical.delivery_cadence);
    try std.testing.expect(!canonical.delivery_cadence_observe);
    try std.testing.expect(std.meta.eql(defaults.delivery_cadence_thresholds, canonical.delivery_cadence_thresholds));
    try std.testing.expect(!canonical.verification_final_gate);
    try std.testing.expect(!canonical.requirement_ledger);
    // 宿主检查门同属宿主契约字段:canonical 不带,宏 run / skill run 不会跑检查命令。
    app.config.host_check_command = "make check";
    app.config.check_gate = true;
    app.config.check_gate_observe = true;
    try std.testing.expect(hosted_run.buildRunOptions(app, null).check_gate == null);
    // The learning turn rides the check gate's contract: canonical never
    // carries it; the headless primary run does once the gate is armed.
    app.config.learning_turn = true;
    try std.testing.expect(hosted_run.buildRunOptions(app, null).learning_turn == null);
    const headless_learning = headless_runner.buildOptions(app, null, null, null, false, null, null, null).learning_turn.?;
    try std.testing.expectEqual(core.learning_turn.Mode.enforce, headless_learning.mode);
    app.config.check_gate = false;
    app.config.check_gate_observe = false;
    try std.testing.expect(headless_runner.buildOptions(app, null, null, null, false, null, null, null).learning_turn == null);
    app.config.learning_turn = false;
    // 测试完整性义务同属宿主契约字段:canonical 不带,宏 run 不比对测试、不发记录。
    app.config.test_integrity = true;
    app.config.test_integrity_observe = true;
    try std.testing.expect(hosted_run.buildRunOptions(app, null).test_integrity == null);
    // #114:进度更新门同样不进 canonical——即便 config 默认开着,宏 run / skill run 也不被提醒。
    app.config.progress_updates = true;
    app.config.progress_updates_observe = true;
    const again = hosted_run.buildRunOptions(app, null);
    try std.testing.expect(!again.progress_updates);
    try std.testing.expect(!again.progress_updates_observe);
    // 停滞闸门同样不进 canonical:宏 run / skill run 不会因"无新结果"被停。
    app.config.stall_gate = .enforce;
    try std.testing.expect(hosted_run.buildRunOptions(app, null).stall_gate == null);
}

test "R3-1回归: Ctrl+B 身份轮换 —— 新 session_id + 新 transcript 目录,权限路由同步" {
    // 缺陷形态:转后台后前台开新空会话(shrink_epoch=0)却复用旧 writer(seen>=1,
    // flushed=N)→ 下一次 flush 把旧 transcript 整个重写成新会话数条(历史被毁)。
    // 修复:App.rotateSessionIdentity 换 id + 新目录 writer,旧 transcript 封存。
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;

    const old_id = app.session_id;
    var old_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const old_dir: ?[]const u8 = if (app.transcript_writer) |*w| blk: {
        @memcpy(old_dir_buf[0..w.dir.len], w.dir);
        break :blk old_dir_buf[0..w.dir.len];
    } else null;

    _ = try app.cron_registry.scheduleWakeup(60, "original session");
    app.rotateSessionIdentity();
    try std.testing.expect(app.cron_registry.pendingWakeup() == null);

    try std.testing.expect(!std.meta.eql(old_id, app.session_id));
    try std.testing.expect(std.meta.eql(app.permission_ctx.session, app.session_id));
    if (old_dir) |d| {
        try std.testing.expect(app.transcript_writer != null);
        try std.testing.expect(!std.mem.eql(u8, d, app.transcript_writer.?.dir));
    }
}

test "#219: a main session handed off with Ctrl+B stays in the new foreground's agent view" {
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    const a = std.testing.allocator;
    const reg = app.agentJobsPtr() orelse return error.TestExpectedAgentRegistry;
    const Registry = @TypeOf(reg.*);

    const old_id = app.session_id;
    // Stands in for the job Ctrl+B spawns: it runs in the session it left.
    try reg.pushTestEntryFull(old_id, "main", "long refactor", 2, 300, "Bash", "{}", .running);
    try app.prepareHandOff();
    app.completeHandOff();
    try std.testing.expect(!std.meta.eql(old_id, app.session_id));

    // What the agent tree, footer and switcher read.
    const shown = try reg.snapshotJobsInScope(a, app.agentJobScope());
    defer Registry.freeSnapshots(a, shown);
    try std.testing.expectEqual(@as(usize, 1), shown.len);
    try std.testing.expectEqualStrings("long refactor", shown[0].desc);
    try std.testing.expectEqual(@as(usize, 1), reg.runningCountInScope(app.agentJobScope()));
    try std.testing.expectEqual(@as(usize, 1), reg.totalCountInScope(app.agentJobScope()));
    const out = (try reg.copyOutputBufInScope(shown[0].id, a, app.agentJobScope())) orelse return error.TestExpectedOutput;
    a.free(out);

    // Routing does not follow the foreground: the job is not the new
    // session's, and the new session's own projections do not see it.
    const routed = try reg.snapshotJobsForSession(a, app.session_id);
    defer Registry.freeSnapshots(a, routed);
    try std.testing.expectEqual(@as(usize, 0), routed.len);
    try std.testing.expectError(error.JobNotFound, reg.abortForSession(shown[0].id, app.session_id));

    // The switcher's stop reaches it through the same scope.
    try reg.abortInScope(shown[0].id, app.agentJobScope());
    try std.testing.expect(reg.entries.items[0].abort.isAborted());
}

const GOAL_FINAL_SSE =
    "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}\n\n" ++
    "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n" ++
    "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
    "data: {\"type\":\"message_stop\"}\n\n";

test "L2 goal (issue #277): every CLI Run charges the App's goal and goal.json follows" {
    const a = std.testing.allocator;
    var fx: AppFixture = undefined;
    try fx.setup();
    defer fx.deinit();
    const app = fx.app;
    const meter = if (app.goal_meter) |*m| m else return error.MissingGoalMeter;

    // REPL, web, daemon and forked Skills build their Options canonically;
    // headless builds its own. Both carry the App's Meter and date announcer.
    const canonical = hosted_run.buildRunOptions(app, null);
    const headless = headless_runner.buildOptions(app, null, null, null, false, null, null, null);
    try std.testing.expect(canonical.hide_deferred_tools);
    try std.testing.expect(headless.hide_deferred_tools);
    try std.testing.expect(canonical.goal_meter == meter);
    try std.testing.expect(headless.goal_meter == meter);
    try std.testing.expect(canonical.time_announcer != null and canonical.time_announcer == headless.time_announcer);

    try app.goal_state.setNew("ship it", null);
    app.persistGoal();
    var srv = try harness.MockServer.startCassette(&.{GOAL_FINAL_SSE}, 0);
    defer srv.stop();
    const url = try srv.urlOwned(a);
    defer a.free(url);
    // The App's allocator throughout, as the REPL uses it: the Run's records
    // join the App's Conversation.
    var client = core.client_mod.Client.initWithBaseUrl(app.allocator, fx.io_rt.io(), "key", "model", url);
    defer client.deinit();
    try app.conversation.appendText(.user, "work on the goal");
    var render = core.writer_backend.WriterBackend.initNull();
    const be = render.backend();
    var options = canonical;
    options.max_turns = 1;
    const result = try core.agent_loop.run(&app.conversation, client.provider(), &.{}, &app.permission_ctx, options, &be, app.allocator);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, result.stop_reason);
    const charged = app.goal_state.current.?.tokens_used;
    try std.testing.expect(charged > 0);

    // The Meter's observer wrote goal.json when the Run settled.
    var loaded = core.core_goal.State.init(a);
    defer loaded.deinit();
    try loaded.loadFromDir(app.sessionDir() orelse return error.NoSessionDir);
    try std.testing.expectEqual(charged, loaded.current.?.tokens_used);
}

test "U11: /mode 命名设置(含连字符归一)与非法名" {
    var app: App = undefined;
    app.config = core.types_mod.Config{};
    app.permission_ctx = @import("metacodes-internal").permission_root.createContext(.default, std.testing.allocator);
    var svc = session_service.SessionService.init(app.sessionCommands());

    const o1 = svc.exec(std.testing.allocator, "mode", "dont-ask");
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.mode_changed, o1.kind);
    try std.testing.expectEqual(core.types_mod.PermissionMode.dont_ask, o1.data.mode);

    const o2 = svc.exec(std.testing.allocator, "mode", "accept-edits");
    try std.testing.expectEqual(core.types_mod.PermissionMode.accept_edits, o2.data.mode);

    const o_plan = svc.exec(std.testing.allocator, "mode", "plan");
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.err, o_plan.kind);
    try std.testing.expectEqual(core.types_mod.PermissionMode.accept_edits, app.permission_ctx.modeValue());

    const o3 = svc.exec(std.testing.allocator, "mode", "nonsense");
    try std.testing.expectEqual(session_service.CommandOutcome.Kind.err, o3.kind);
    try std.testing.expect(!o3.ok);
    try std.testing.expectEqual(core.types_mod.PermissionMode.accept_edits, app.permission_ctx.modeValue());
}
