//! L2 组件测试:工具并发执行(批1 对齐 cc isConcurrencySafe + 分批)。
//!
//! 验证:① isConcurrencySafe 分类 ② executeSlots 对 safe 批并发跑、结果按原 index 回填
//! ③ denied slot 不执行、内容保留 ④ 结果顺序严格等于 slot 顺序(tool_result 不能乱序)。
//! 用 Glob(spawn ripgrep,离线可跑)做真实并发执行。

const std = @import("std");
const cc = @import("test_core");
const pfs = @import("platform").fs; // 可移植文件 IO(std.c.open 的 O 在 Windows 是 void)

const tool_exec = cc.tool_exec;
const tools = cc.tools;

test "L2 并发: isConcurrencySafe 分类" {
    try std.testing.expect(tools.isConcurrencySafe("Read"));
    try std.testing.expect(tools.isConcurrencySafe("WebFetch"));
    // 静态 API 保守为 false；tool_exec 只在有 provider factory 时动态升级。
    try std.testing.expect(!tools.isConcurrencySafe("WebSearch"));
    try std.testing.expect(!tools.isConcurrencySafe("Write"));
    try std.testing.expect(!tools.isConcurrencySafe("Edit"));
    try std.testing.expect(!tools.isConcurrencySafe("Bash"));
    try std.testing.expect(!tools.isConcurrencySafe("Task"));
}

test "L2 #5: 没有 provider factory 时两个 WebSearch 不重叠使用 session client" {
    const Probe = struct {
        active: std.atomic.Value(usize) = .init(0),
        max_active: std.atomic.Value(usize) = .init(0),

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools.ToolContext, _: []const u8, _: []const u8) anyerror!tools.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            const now = self.active.fetchAdd(1, .acq_rel) + 1;
            if (now > self.max_active.load(.acquire)) self.max_active.store(now, .release);
            defer _ = self.active.fetchSub(1, .acq_rel);

            // 若 executeSlots 错把 WebSearch 放进并发批，第一项会等到第二项进入，
            // max_active 必然变成 2；串行路径则有限等待后返回，再执行第二项。
            if (now == 1) {
                for (0..100_000) |_| {
                    if (self.active.load(.acquire) > 1) break;
                    std.Thread.yield() catch {};
                }
            }
            return .{ .ok = tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "ok")) };
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools.ToolMeta {
            // .external(非 host)→ 并发判定继续走名字/输入分类,WebSearch 保持串行语义。
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn nameAt(_: *const anyopaque, index: usize) ?[]const u8 {
            return if (index == 0) "WebSearch" else null;
        }
        fn dispatcher(self: *@This()) tools.ToolDispatcher {
            return .{
                .ctx = @ptrCast(self),
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = nameAt,
            };
        }
    };

    const a = std.testing.allocator;
    var probe = Probe{};
    var slots = [_]tool_exec.Slot{
        .{ .decision = .run, .name = "WebSearch", .id = "ws1", .input = "{\"query\":\"one\"}" },
        .{ .decision = .run, .name = "WebSearch", .id = "ws2", .input = "{\"query\":\"two\"}" },
    };
    defer for (&slots) |*slot| slot.deinit(a);
    const ctx = tools.ToolContext{ .allocator = a, .tool_dispatcher = probe.dispatcher() };

    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });
    try std.testing.expectEqual(@as(usize, 1), probe.max_active.load(.acquire));
    try std.testing.expectEqualStrings("ok", slots[0].content.?);
    try std.testing.expectEqualStrings("ok", slots[1].content.?);
}

test "L2 WebSearch 独立 provider 让混合批并发且 Read 不被隔离" {
    const Probe = struct {
        active: std.atomic.Value(usize) = .init(0),
        max_active: std.atomic.Value(usize) = .init(0),
        web_active: std.atomic.Value(bool) = .init(false),
        web_overlap: std.atomic.Value(bool) = .init(false),

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools.ToolContext, name: []const u8, _: []const u8) anyerror!tools.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            const now = self.active.fetchAdd(1, .acq_rel) + 1;
            var seen = self.max_active.load(.acquire);
            while (now > seen) {
                seen = self.max_active.cmpxchgWeak(seen, now, .acq_rel, .acquire) orelse break;
            }
            const is_web = std.mem.eql(u8, name, "WebSearch");
            if (is_web) {
                if (now > 1) self.web_overlap.store(true, .release);
                self.web_active.store(true, .release);
            } else if (self.web_active.load(.acquire)) {
                self.web_overlap.store(true, .release);
            }
            // A provider factory makes all four slots one safe batch. Wait for
            // the whole batch so the assertion is scheduler-deterministic. The
            // wait is wall-clock bounded, not iteration bounded: 100k yields
            // elapse in milliseconds when nothing else is runnable (Windows
            // SwitchToThread returns at once), and on a loaded runner (CI ran
            // the AgentCore gate on the same box) the fourth slot's thread was
            // not scheduled yet, so the peak read 3. A batch that genuinely
            // never runs concurrently still fails: it never reaches 4 and the
            // deadline expires.
            const deadline = cc.util_time.nowMs() + 5_000;
            while (self.active.load(.acquire) != 4 and cc.util_time.nowMs() < deadline) {
                cc.util_time.sleepMs(1);
            }
            if (is_web) self.web_active.store(false, .release);
            _ = self.active.fetchSub(1, .acq_rel);
            return .{ .ok = tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "ok")) };
        }
        fn metadata(_: *const anyopaque, _: []const u8) ?tools.ToolMeta {
            // .external(非 host)→ WebSearch/Read 的并发能力仍由名字/输入分类决定。
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }
        fn nameAt(_: *const anyopaque, index: usize) ?[]const u8 {
            return switch (index) {
                0 => "WebSearch",
                1 => "Read",
                else => null,
            };
        }
        fn dispatcher(self: *@This()) tools.ToolDispatcher {
            return .{
                .ctx = @ptrCast(self),
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = nameAt,
            };
        }
    };

    const a = std.testing.allocator;
    var probe = Probe{};
    const DummyFactory = struct {
        fn make(_: *anyopaque) anyerror!cc.api_provider_factory.OwnedProvider {
            return error.TestFactoryMustNotRun;
        }
    };
    var dummy: u8 = 0;
    var slots = [_]tool_exec.Slot{
        .{ .decision = .run, .name = "WebSearch", .id = "ws1", .input = "{}" },
        .{ .decision = .run, .name = "Read", .id = "r1", .input = "{}" },
        .{ .decision = .run, .name = "Read", .id = "r2", .input = "{}" },
        .{ .decision = .run, .name = "WebSearch", .id = "ws2", .input = "{}" },
    };
    defer for (&slots) |*slot| slot.deinit(a);
    const ctx = tools.ToolContext{
        .allocator = a,
        .tool_dispatcher = probe.dispatcher(),
        .provider_factory = .{ .ctx = @ptrCast(&dummy), .makeFn = &DummyFactory.make },
    };

    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });
    try std.testing.expectEqual(@as(usize, 4), probe.max_active.load(.acquire));
    try std.testing.expect(probe.web_overlap.load(.acquire));
}

test "L2 并发: 3 个 Read safe 批并发执行,结果按原顺序回填" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][]const u8{ "aaa.txt", "bbb.txt", "ccc.txt" };
    var slots: [names.len]tool_exec.Slot = undefined;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for (names, 0..) |name, i| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = name });
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = buf[0..try tmp.dir.realPathFile(std.testing.io, name, &buf)];
        slots[i] = .{ .decision = .run, .name = "Read", .id = name, .input = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .file_path = path }, .{}) };
    }
    const ctx = cc.tool_context.ToolContext{ .allocator = a };
    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });
    defer for (&slots) |*s| s.deinit(a);

    // 每个 slot 拿到自己目录的结果(顺序未乱:t0→aaa,t1→bbb,t2→ccc)
    try std.testing.expect(slots[0].content != null and std.mem.indexOf(u8, slots[0].content.?, "aaa.txt") != null);
    try std.testing.expect(slots[1].content != null and std.mem.indexOf(u8, slots[1].content.?, "bbb.txt") != null);
    try std.testing.expect(slots[2].content != null and std.mem.indexOf(u8, slots[2].content.?, "ccc.txt") != null);
    // 不串台:t0 不含 bbb/ccc
    try std.testing.expect(std.mem.indexOf(u8, slots[0].content.?, "bbb.txt") == null);
    try std.testing.expect(std.mem.indexOf(u8, slots[0].content.?, "ccc.txt") == null);
}

test "L2 并发: denied slot 不执行,content 保留" {
    const a = std.testing.allocator;
    var slots = [_]tool_exec.Slot{
        .{ .decision = .denied, .name = "Read", .id = "x", .input = "{}", .content = try a.dupe(u8, "{\"error\":\"denied\"}"), .is_error = true },
    };
    defer for (&slots) |*s| s.deinit(a);
    const ctx = cc.tool_context.ToolContext{ .allocator = a };
    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });
    // denied 的 content 没被覆盖
    try std.testing.expectEqualStrings("{\"error\":\"denied\"}", slots[0].content.?);
    try std.testing.expect(slots[0].is_error);
}

test "L2 并发: unsafe 工具串行单跑(未知工具→错误,不崩)" {
    const a = std.testing.allocator;
    var slots = [_]tool_exec.Slot{
        .{ .decision = .run, .name = "__unknown__", .id = "u", .input = "{}" },
    };
    defer for (&slots) |*s| s.deinit(a);
    const ctx = cc.tool_context.ToolContext{ .allocator = a };
    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });
    try std.testing.expect(slots[0].is_error);
    // P0.6:UnknownTool 错误现在附"does not exist + 可用工具清单"引导(而非旧的裸 "UnknownTool"),
    // 弱模型据此自纠。断言错误码(unknown_tool)在,且含引导文案 + 至少一个真工具名。
    const content = slots[0].content.?;
    try std.testing.expect(std.mem.indexOf(u8, content, "unknown_tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "does not exist") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "Read") != null); // 可用工具清单含 Read
}

test "L2 并发: executeSlots 保留聚合大结果给 hook/UI 后置投影" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-cc-budget-home");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    // 3 个 denied slot 各预填 ~80k 内容。dispatch 层必须保持原字节；
    // agent_loop 才是唯一投影提交点。
    const big = try a.alloc(u8, 80_000);
    defer a.free(big);
    @memset(big, 'Z');
    var slots = [_]tool_exec.Slot{
        .{ .decision = .denied, .name = "ReadArtifact", .id = "a", .input = "{}", .content = try a.dupe(u8, big), .is_error = false },
        .{ .decision = .denied, .name = "ReadArtifact", .id = "b", .input = "{}", .content = try a.dupe(u8, big), .is_error = false },
        .{ .decision = .denied, .name = "ReadArtifact", .id = "c", .input = "{}", .content = try a.dupe(u8, big), .is_error = false },
    };
    defer for (&slots) |*s| s.deinit(a);
    const ctx = cc.tool_context.ToolContext{ .allocator = a, .home_dir = home };
    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });

    var total: usize = 0;
    for (slots) |s| {
        const c = s.content.?;
        total += c.len;
        try std.testing.expectEqual(@as(usize, 80_000), c.len);
        try std.testing.expectEqual(@as(u8, 'Z'), c[0]);
    }
    try std.testing.expectEqual(@as(usize, 240_000), total);
}

test "L2 并发: per-input 分类(Bash readonly safe / 写 unsafe)" {
    // cmd 一律串行;PowerShell 只认它自己的只读命令(`git status` 是,`ls -la` 不是)。
    const posix = cc.permission_bash_readonly.hostDialect() == .posix_sh;
    const not_cmd = cc.permission_bash_readonly.hostDialect() != .cmd;
    try std.testing.expectEqual(posix, tools.isConcurrencySafeInput("Bash", "{\"command\":\"ls -la\"}"));
    try std.testing.expectEqual(not_cmd, tools.isConcurrencySafeInput("Bash", "{\"command\":\"git status\"}"));
    try std.testing.expect(!tools.isConcurrencySafeInput("Bash", "{\"command\":\"rm -rf x\"}"));
    try std.testing.expect(!tools.isConcurrencySafeInput("Bash", "{\"command\":\"echo hi > f\"}"));
    try std.testing.expect(!tools.isConcurrencySafeInput("Bash", "{\"command\":\"find . -delete\"}"));
    // 非 Bash 沿用名单
    try std.testing.expect(tools.isConcurrencySafeInput("Read", "{\"file_path\":\"/x\"}"));
    try std.testing.expect(!tools.isConcurrencySafeInput("Write", "{\"file_path\":\"/x\",\"content\":\"y\"}"));
}

test "L2 并发: executeSlots 对 Read/ReadArtifact 都不提前投影" {
    const a = std.testing.allocator;
    var home_buf: [512]u8 = undefined;
    const home = cc.util_fs.testing.perPidDir(&home_buf, "cc-zig-cc-budget-home2");
    _ = pfs.mkdir(home.ptr, 0o755);
    defer cc.util_fs.testing.rmrfBestEffort(home);
    // ReadArtifact 的防环由 result_projection 的 inline-only policy 保证；
    // dispatch 层不再按工具名做持久化分叉。
    const big = try a.alloc(u8, 90_000);
    defer a.free(big);
    @memset(big, 'R');
    var slots = [_]tool_exec.Slot{
        .{ .decision = .denied, .name = "Read", .id = "r", .input = "{}", .content = try a.dupe(u8, big), .is_error = false },
        .{ .decision = .denied, .name = "ReadArtifact", .id = "g1", .input = "{}", .content = try a.dupe(u8, big), .is_error = false },
        .{ .decision = .denied, .name = "ReadArtifact", .id = "g2", .input = "{}", .content = try a.dupe(u8, big), .is_error = false },
    };
    defer for (&slots) |*s| s.deinit(a);
    const ctx = cc.tool_context.ToolContext{ .allocator = a, .home_dir = home };
    try tool_exec.executeSlots(&slots, &ctx, a, cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 });

    for (slots) |slot| {
        try std.testing.expectEqual(@as(usize, 90_000), slot.content.?.len);
        try std.testing.expectEqual(@as(u8, 'R'), slot.content.?[0]);
    }
}

test "L2 parallel host tool observer reports fast completion and failure before slow sibling finishes" {
    const State = struct {
        mutex: @import("platform").sync.Mutex = .{},
        cond: @import("platform").sync.Condition = .{},
        fast_ok_observed: bool = false,
        fast_err_observed: bool = false,
        slow_saw_both_early: bool = false,
        order: [3]usize = .{ 99, 99, 99 },
        order_len: usize = 0,
        is_err: [3]bool = .{ false, false, false },

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools.ToolContext, name: []const u8, _: []const u8) anyerror!tools.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            if (std.mem.eql(u8, name, "SlowHost")) {
                self.mutex.lock();
                const deadline_ms = cc.util_time.nowMs() + 5_000;
                while (!(self.fast_ok_observed and self.fast_err_observed)) {
                    const now_ms = cc.util_time.nowMs();
                    if (now_ms >= deadline_ms) break;
                    const rem_ns: u64 = @intCast((deadline_ms - now_ms) * 1_000_000);
                    _ = self.cond.timedWait(&self.mutex, rem_ns);
                }
                self.slow_saw_both_early = self.fast_ok_observed and self.fast_err_observed;
                self.mutex.unlock();
                return .{ .ok = tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "slow-ok")) };
            }
            if (std.mem.eql(u8, name, "FastErrHost")) {
                return .{ .host_failed = try tool_ctx.allocator.dupe(u8, "fast-boom") };
            }
            return .{ .ok = tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "fast-ok")) };
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?tools.ToolMeta {
            return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }

        fn dispatcher(self: *@This()) tools.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }

        fn onComplete(raw: *anyopaque, slot_index: usize, slot: *const tool_exec.Slot, failed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (failed or slot.content == null) return;
            self.mutex.lock();
            if (self.order_len < self.order.len) {
                self.order[self.order_len] = slot_index;
                self.order_len += 1;
            }
            self.is_err[slot_index] = slot.is_error;
            if (slot_index == 1) self.fast_ok_observed = true;
            if (slot_index == 2) self.fast_err_observed = true;
            self.cond.broadcast();
            self.mutex.unlock();
        }
    };

    const a = std.testing.allocator;
    var state = State{};
    var slots = [_]tool_exec.Slot{
        .{ .decision = .run, .name = "SlowHost", .id = "t0", .input = "{}" },
        .{ .decision = .run, .name = "FastOkHost", .id = "t1", .input = "{}" },
        .{ .decision = .run, .name = "FastErrHost", .id = "t2", .input = "{}" },
    };
    defer for (&slots) |*s| s.deinit(a);
    const ctx = tools.ToolContext{ .allocator = a, .tool_dispatcher = state.dispatcher() };

    try tool_exec.executeSlotsObserved(
        &slots,
        &ctx,
        a,
        cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 },
        .{ .ctx = &state, .onCompleteFn = State.onComplete },
    );

    try std.testing.expect(state.slow_saw_both_early);
    try std.testing.expectEqual(@as(usize, 3), state.order_len);
    try std.testing.expectEqual(@as(usize, 0), state.order[2]);
    try std.testing.expect(!state.is_err[0]);
    try std.testing.expect(!state.is_err[1]);
    try std.testing.expect(state.is_err[2]);
    try std.testing.expectEqualStrings("slow-ok", slots[0].content.?);
    try std.testing.expectEqualStrings("fast-ok", slots[1].content.?);
    try std.testing.expect(slots[2].is_error);
}

test "L2 parallel host tool observer streams across multiple execution windows" {
    const State = struct {
        mutex: @import("platform").sync.Mutex = .{},
        cond: @import("platform").sync.Condition = .{},
        w1_fast_observed: bool = false,
        w2_fast_observed: bool = false,
        w1_slow_saw_early: bool = false,
        w2_slow_saw_early: bool = false,
        observed_count: usize = 0,
        observed_mask: u16 = 0,

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools.ToolContext, name: []const u8, _: []const u8) anyerror!tools.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            if (std.mem.eql(u8, name, "SlowW1") or std.mem.eql(u8, name, "SlowW2")) {
                const is_w1 = std.mem.eql(u8, name, "SlowW1");
                self.mutex.lock();
                const deadline_ms = cc.util_time.nowMs() + 5_000;
                while (if (is_w1) !self.w1_fast_observed else !self.w2_fast_observed) {
                    const now_ms = cc.util_time.nowMs();
                    if (now_ms >= deadline_ms) break;
                    const rem_ns: u64 = @intCast((deadline_ms - now_ms) * 1_000_000);
                    _ = self.cond.timedWait(&self.mutex, rem_ns);
                }
                if (is_w1) {
                    self.w1_slow_saw_early = self.w1_fast_observed;
                } else {
                    self.w2_slow_saw_early = self.w2_fast_observed;
                }
                self.mutex.unlock();
            }
            return .{ .ok = tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, name)) };
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?tools.ToolMeta {
            return .{ .kind = .host, .category = .execute, .replay = .never, .prefetch_safe = false };
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }

        fn dispatcher(self: *@This()) tools.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }

        fn onComplete(raw: *anyopaque, slot_index: usize, slot: *const tool_exec.Slot, failed: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (failed or slot.content == null) return;
            self.mutex.lock();
            self.observed_count += 1;
            self.observed_mask |= @as(u16, 1) << @intCast(slot_index);
            if (slot_index == 1) self.w1_fast_observed = true;
            if (slot_index == 9) self.w2_fast_observed = true;
            self.cond.broadcast();
            self.mutex.unlock();
        }
    };

    const a = std.testing.allocator;
    var state = State{};
    var slots = [_]tool_exec.Slot{
        .{ .decision = .run, .name = "SlowW1", .id = "t0", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t1", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t2", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t3", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t4", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t5", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t6", .input = "{}" },
        .{ .decision = .run, .name = "FastW1", .id = "t7", .input = "{}" },
        .{ .decision = .run, .name = "SlowW2", .id = "t8", .input = "{}" },
        .{ .decision = .run, .name = "FastW2", .id = "t9", .input = "{}" },
    };
    defer for (&slots) |*s| s.deinit(a);
    const ctx = tools.ToolContext{ .allocator = a, .tool_dispatcher = state.dispatcher() };

    try tool_exec.executeSlotsObserved(
        &slots,
        &ctx,
        a,
        cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 },
        .{ .ctx = &state, .onCompleteFn = State.onComplete },
    );

    try std.testing.expect(state.w1_slow_saw_early);
    try std.testing.expect(state.w2_slow_saw_early);
    try std.testing.expectEqual(@as(usize, 10), state.observed_count);
    try std.testing.expectEqual(@as(u16, (1 << 10) - 1), state.observed_mask);
}

test "L2 observer notifies onStart per serial slot and per concurrent window, and skips aborted unstarted slots" {
    const Event = struct {
        kind: enum { start, complete },
        slot_index: usize,
    };

    const State = struct {
        mutex: @import("platform").sync.Mutex = .{},
        events: [16]Event = undefined,
        events_len: usize = 0,
        abort_on_second_serial: bool = false,
        abort_signal: ?*cc.util_abort.AbortSignal = null,

        fn record(self: *@This(), kind: @FieldType(Event, "kind"), slot_index: usize) void {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.events_len < self.events.len) {
                self.events[self.events_len] = .{ .kind = kind, .slot_index = slot_index };
                self.events_len += 1;
            }
        }

        fn dispatch(raw: *const anyopaque, tool_ctx: *const tools.ToolContext, name: []const u8, _: []const u8) anyerror!tools.ToolDispatchOutcome {
            const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
            if (self.abort_on_second_serial and std.mem.eql(u8, name, "Write")) {
                if (self.abort_signal) |sig| sig.abort(.user_ctrl_c);
            }
            return .{ .ok = tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, name)) };
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?tools.ToolMeta {
            return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }

        fn dispatcher(self: *@This()) tools.ToolDispatcher {
            return .{ .ctx = @ptrCast(self), .dispatchFn = dispatch, .metadataFn = metadata, .nameAtFn = nameAt };
        }

        fn onStart(raw: *anyopaque, slot_index: usize, _: *const tool_exec.Slot) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.record(.start, slot_index);
        }

        fn onComplete(raw: *anyopaque, slot_index: usize, _: *const tool_exec.Slot, _: bool) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.record(.complete, slot_index);
        }
    };

    const a = std.testing.allocator;
    {
        var state = State{};
        var slots = [_]tool_exec.Slot{
            .{ .decision = .run, .name = "Write", .id = "s0", .input = "{}" },
            .{ .decision = .run, .name = "Edit", .id = "s1", .input = "{}" },
        };
        defer for (&slots) |*s| s.deinit(a);
        const ctx = tools.ToolContext{ .allocator = a, .tool_dispatcher = state.dispatcher() };
        try tool_exec.executeSlotsObserved(
            &slots,
            &ctx,
            a,
            cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 },
            .{ .ctx = &state, .onStartFn = State.onStart, .onCompleteFn = State.onComplete },
        );
        try std.testing.expectEqual(@as(usize, 4), state.events_len);
        try std.testing.expectEqual(Event{ .kind = .start, .slot_index = 0 }, state.events[0]);
        try std.testing.expectEqual(Event{ .kind = .complete, .slot_index = 0 }, state.events[1]);
        try std.testing.expectEqual(Event{ .kind = .start, .slot_index = 1 }, state.events[2]);
        try std.testing.expectEqual(Event{ .kind = .complete, .slot_index = 1 }, state.events[3]);
    }
    {
        var state = State{};
        var slots = [_]tool_exec.Slot{
            .{ .decision = .run, .name = "Read", .id = "p0", .input = "{}" },
            .{ .decision = .run, .name = "Read", .id = "p1", .input = "{}" },
        };
        defer for (&slots) |*s| s.deinit(a);
        const ctx = tools.ToolContext{ .allocator = a, .tool_dispatcher = state.dispatcher() };
        try tool_exec.executeSlotsObserved(
            &slots,
            &ctx,
            a,
            cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 },
            .{ .ctx = &state, .onStartFn = State.onStart, .onCompleteFn = State.onComplete },
        );
        try std.testing.expectEqual(@as(usize, 4), state.events_len);
        try std.testing.expectEqual(Event{ .kind = .start, .slot_index = 0 }, state.events[0]);
        try std.testing.expectEqual(Event{ .kind = .start, .slot_index = 1 }, state.events[1]);
        try std.testing.expectEqual(@as(@FieldType(Event, "kind"), .complete), state.events[2].kind);
        try std.testing.expectEqual(@as(@FieldType(Event, "kind"), .complete), state.events[3].kind);
    }
    {
        var abort_sig = cc.util_abort.AbortSignal.init();
        var state = State{ .abort_on_second_serial = true, .abort_signal = &abort_sig };
        var slots = [_]tool_exec.Slot{
            .{ .decision = .run, .name = "Write", .id = "a0", .input = "{}" },
            .{ .decision = .run, .name = "Edit", .id = "a1", .input = "{}" },
        };
        defer for (&slots) |*s| s.deinit(a);
        const ctx = tools.ToolContext{ .allocator = a, .tool_dispatcher = state.dispatcher(), .abort = &abort_sig };
        try tool_exec.executeSlotsObserved(
            &slots,
            &ctx,
            a,
            cc.util_log.RequestId{ .bytes = [_]u8{0} ** 12 },
            .{ .ctx = &state, .onStartFn = State.onStart, .onCompleteFn = State.onComplete },
        );
        try std.testing.expectEqual(@as(usize, 2), state.events_len);
        try std.testing.expectEqual(Event{ .kind = .start, .slot_index = 0 }, state.events[0]);
        try std.testing.expectEqual(Event{ .kind = .complete, .slot_index = 0 }, state.events[1]);
        try std.testing.expect(slots[1].is_error);
        try std.testing.expect(std.mem.indexOf(u8, slots[1].content.?, "\"code\":\"aborted\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, slots[1].content.?, "aborted before this tool started") != null);
    }
}
