//! L2: candidate lifecycle -> fixed Lean promotion -> hash-pinned active
//! bundle -> actual executeOne pre gate. No provider request is involved.

const std = @import("std");
const builtin = @import("builtin");
const cc = @import("test_core");
const pfs = @import("platform").fs;
const harness = @import("harness");

const GovernedGateProbe = struct {
    pre_calls: usize = 0,
    post_calls: usize = 0,
    last_outcome: ?cc.tools.tool_observation.Outcome = null,

    fn pre(raw: *anyopaque, _: cc.project_rule_gate_protocol.PreSignal) cc.project_rule_gate_protocol.PreResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.pre_calls += 1;
        return .admit;
    }

    fn post(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PostSignal) cc.project_rule_gate_protocol.Result {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.post_calls += 1;
        self.last_outcome = signal.outcome;
        return .admit;
    }

    fn gate(self: *@This()) cc.project_rule_gate_protocol.Gate {
        return .{ .ctx = @ptrCast(self), .preFn = pre, .postFn = post };
    }
};

const CreateRaceGate = struct {
    path: [:0]const u8,
    pre_calls: usize = 0,
    post_calls: usize = 0,

    fn pre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) cc.project_rule_gate_protocol.PreResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.pre_calls += 1;
        if (signal.file_target_state != .missing) return .fault;
        const fd = pfs.open(
            self.path.ptr,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true },
            0o600,
        );
        if (fd < 0) return .fault;
        defer pfs.close(fd);
        if (pfs.write(fd, "racer") != 5) return .fault;
        return .admit;
    }

    fn post(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PostSignal) cc.project_rule_gate_protocol.Result {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.post_calls += 1;
        return if (signal.outcome == .tool_error) .admit else .fault;
    }

    fn gate(self: *@This()) cc.project_rule_gate_protocol.Gate {
        return .{ .ctx = @ptrCast(self), .preFn = pre, .postFn = post };
    }
};

/// Wraps the real RuntimeGate and changes the file only after Lean has
/// admitted the recovery transition.  This places the mutation in the exact
/// sensor/checker-to-native-dispatch window that the L2 is meant to cover.
const ExactEditRaceGate = struct {
    inner: cc.project_rule_gate_protocol.Gate,
    path: [:0]const u8,
    raced: bool = false,

    fn pre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) cc.project_rule_gate_protocol.PreResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const result = self.inner.pre(signal);
        if (result == .admit_exact_edit) {
            const fd = pfs.open(
                self.path.ptr,
                .{ .ACCMODE = .WRONLY, .TRUNC = true, .NOFOLLOW = true },
                0,
            );
            if (fd < 0) return .fault;
            defer pfs.close(fd);
            if (pfs.write(fd, "racer\n") != 6) return .fault;
            self.raced = true;
        }
        return result;
    }

    fn post(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PostSignal) cc.project_rule_gate_protocol.Result {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.inner.post(signal);
    }

    fn cancelPre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.inner.cancelPre(signal);
    }

    fn gate(self: *@This()) cc.project_rule_gate_protocol.Gate {
        return .{
            .ctx = @ptrCast(self),
            .preFn = pre,
            .postFn = post,
            .cancelPreFn = cancelPre,
        };
    }
};

/// Changes the file after Lean selected synthesis but before the host reads
/// source bytes for the generated Edit.  The second Lean pre-check must reject
/// the stale obligation and no dispatch may start.
const ExactEditSynthesisRaceGate = struct {
    inner: cc.project_rule_gate_protocol.Gate,
    path: [:0]const u8,
    raced: bool = false,

    fn pre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) cc.project_rule_gate_protocol.PreResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const result = self.inner.pre(signal);
        if (result == .synthesize_exact_edit) {
            const fd = pfs.open(
                self.path.ptr,
                .{ .ACCMODE = .WRONLY, .TRUNC = true, .NOFOLLOW = true },
                0,
            );
            if (fd < 0) return .fault;
            defer pfs.close(fd);
            if (pfs.write(fd, "racer\n") != 6) return .fault;
            self.raced = true;
        }
        return result;
    }

    fn post(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PostSignal) cc.project_rule_gate_protocol.Result {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.inner.post(signal);
    }

    fn cancelPre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.inner.cancelPre(signal);
    }

    fn gate(self: *@This()) cc.project_rule_gate_protocol.Gate {
        return .{
            .ctx = @ptrCast(self),
            .preFn = pre,
            .postFn = post,
            .cancelPreFn = cancelPre,
        };
    }
};

const AutoRecoveryGateProbe = struct {
    inner: cc.project_rule_gate_protocol.Gate,
    pre_calls: usize = 0,
    synthesize_results: usize = 0,
    exact_admissions: usize = 0,
    post_calls: usize = 0,

    fn pre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) cc.project_rule_gate_protocol.PreResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.pre_calls += 1;
        const result = self.inner.pre(signal);
        switch (result) {
            .synthesize_exact_edit => self.synthesize_results += 1,
            .admit_exact_edit => self.exact_admissions += 1,
            else => {},
        }
        return result;
    }

    fn post(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PostSignal) cc.project_rule_gate_protocol.Result {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.post_calls += 1;
        return self.inner.post(signal);
    }

    fn cancelPre(raw: *anyopaque, signal: cc.project_rule_gate_protocol.PreSignal) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.inner.cancelPre(signal);
    }

    fn gate(self: *@This()) cc.project_rule_gate_protocol.Gate {
        return .{
            .ctx = @ptrCast(self),
            .preFn = pre,
            .postFn = post,
            .cancelPreFn = cancelPre,
        };
    }
};

const AutoRecoveryDispatchProbe = struct {
    starts: usize = 0,
    finishes: usize = 0,
    requested_write: bool = false,
    dispatched_edit: bool = false,
    matched_reobservation: bool = false,

    fn emit(raw: *anyopaque, event: cc.tools.tool_observation.Event) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .rule_filter, .rule_coverage_gap, .rule_bounds_overflow, .verification_final_gate, .requirement_ledger, .delivery_cadence, .progress_updates, .stall_gate, .check_gate, .learning_turn, .test_integrity, .test_weakening_candidate, .formal_decision, .formal_decision_batch, .system_one_decision, .isolated_verifier => {},
            .dispatch_started => |started| {
                self.starts += 1;
                self.requested_write = std.mem.eql(u8, started.requested_name, "Write");
                self.dispatched_edit = std.mem.eql(u8, started.dispatched_name, "Edit");
            },
            .dispatch_finished => |finished| {
                self.finishes += 1;
                if (finished.effect) |effect| switch (effect) {
                    .file_mutation_v2 => |mutation| {
                        self.matched_reobservation = mutation.reobservation.state == .matched;
                    },
                    .file_mutation_v1 => {},
                };
            },
        }
        return true;
    }

    fn sink(self: *@This()) cc.tools.ToolObservationSink {
        return .{ .ctx = @ptrCast(self), .emitFn = emit };
    }
};

const DenyExactEditExecutionPolicy = struct {
    fn allowsTool(_: *const anyopaque, _: []const u8) bool {
        return true;
    }

    fn allowsInvocation(
        _: *const anyopaque,
        name: []const u8,
        _: []const u8,
    ) bool {
        return !std.mem.eql(u8, name, "Edit");
    }

    fn policy(self: *const @This()) cc.tool_context.ToolExecutionPolicy {
        return .{
            .ctx = @ptrCast(self),
            .allowsToolFn = allowsTool,
            .allowsInvocationFn = allowsInvocation,
        };
    }
};

const RejectDispatchStartSink = struct {
    formal_events: usize = 0,
    rejected_starts: usize = 0,

    fn emit(raw: *anyopaque, event: cc.tools.tool_observation.Event) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return switch (event) {
            .rule_filter, .rule_coverage_gap, .rule_bounds_overflow, .verification_final_gate, .requirement_ledger, .delivery_cadence, .progress_updates, .stall_gate, .check_gate, .learning_turn, .test_integrity, .test_weakening_candidate, .formal_decision, .formal_decision_batch => blk: {
                self.formal_events += 1;
                break :blk true;
            },
            .system_one_decision, .isolated_verifier => true,
            .dispatch_started => blk: {
                self.rejected_starts += 1;
                break :blk false;
            },
            .dispatch_finished => true,
        };
    }

    fn sink(self: *@This()) cc.tools.ToolObservationSink {
        return .{ .ctx = @ptrCast(self), .emitFn = emit };
    }
};

fn testKernel() !?cc.project_harness_runtime.Config {
    if (builtin.os.tag == .windows) return null;
    const kernel = (try cc.formal_test_kernel.resolve(std.testing.io, .project)) orelse return null;
    return .{ .checker_path = kernel.path, .expected_sha256 = kernel.expected_sha256 };
}

test "L2 Lean-selected source-CAS rewrites existing Write through one host-synthesized exact Edit" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/auto-source-\"cas\".txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "HOST_ONLY_SOURCE_BYTES\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    var gate_probe = AutoRecoveryGateProbe{ .inner = runtime.protocolGate() };
    var dispatch_probe = AutoRecoveryDispatchProbe{};
    var read_state = cc.core_read_state.ReadState.init(allocator);
    defer read_state.deinit();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    // Production always installs ReadState. This file has deliberately not
    // been exposed through Read: the host-captured source and exact native
    // compare must be sufficient for the governed rewrite.
    ctx.read_state = &read_state;
    ctx.project_rule_gate = gate_probe.gate();
    ctx.tool_observer = dispatch_probe.sink();
    try std.testing.expect(read_state.get(path) == null);

    const write_args = try std.json.Stringify.valueAlloc(allocator, .{
        .file_path = path,
        .content = "after\n",
    }, .{});
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "auto-source-cas-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
            const content = done.content orelse return error.MissingToolResult;
            try std.testing.expect(std.mem.indexOf(
                u8,
                content,
                "HOST_ONLY_SOURCE_BYTES",
            ) == null);
            try std.testing.expect(std.mem.indexOf(
                u8,
                content,
                "lean_authorized_source_cas",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }

    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("after\n", after);
    try std.testing.expectEqual(@as(usize, 2), gate_probe.pre_calls);
    try std.testing.expectEqual(@as(usize, 1), gate_probe.synthesize_results);
    try std.testing.expectEqual(@as(usize, 1), gate_probe.exact_admissions);
    try std.testing.expectEqual(@as(usize, 1), gate_probe.post_calls);
    try std.testing.expectEqual(@as(usize, 1), dispatch_probe.starts);
    try std.testing.expectEqual(@as(usize, 1), dispatch_probe.finishes);
    try std.testing.expect(dispatch_probe.requested_write);
    try std.testing.expect(dispatch_probe.dispatched_edit);
    try std.testing.expect(dispatch_probe.matched_reobservation);
    try std.testing.expect(read_state.get(path) != null);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 malformed Write cannot be normalized by source-CAS lowering" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/malformed-source-cas.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    var gate_probe = AutoRecoveryGateProbe{ .inner = runtime.protocolGate() };
    var dispatch_probe = AutoRecoveryDispatchProbe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = gate_probe.gate();
    ctx.tool_observer = dispatch_probe.sink();
    const malformed = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":123}}",
        .{path},
    );
    defer allocator.free(malformed);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        malformed,
        "malformed-source-cas-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            const content = done.content orelse return error.MissingToolResult;
            try std.testing.expect(std.mem.indexOf(
                u8,
                content,
                "InvalidFieldType",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("before\n", after);
    try std.testing.expectEqual(@as(usize, 0), gate_probe.pre_calls);
    try std.testing.expectEqual(@as(usize, 0), gate_probe.post_calls);
    try std.testing.expectEqual(@as(usize, 0), dispatch_probe.starts);
    try std.testing.expectEqual(@as(usize, 0), dispatch_probe.finishes);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);

    // The same native schema-first boundary applies without a formal gate;
    // otherwise malformed calls would create an arm-specific journal shape.
    var signal_probe = AutoRecoveryDispatchProbe{};
    var signal_ctx = cc.tool_context.ToolContext.simple(allocator);
    signal_ctx.tool_observer = signal_probe.sink();
    const signal_result = try cc.tool_exec.executeOne(
        &signal_ctx,
        "Write",
        malformed,
        "malformed-signal-only-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer signal_result.freeFileChanges(allocator);
    switch (signal_result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 0), signal_probe.starts);
    try std.testing.expectEqual(@as(usize, 0), signal_probe.finishes);
    const after_signal = try readArtifact(allocator, path);
    defer allocator.free(after_signal);
    try std.testing.expectEqualStrings("before\n", after_signal);
}

test "L2 host synthesis rejects non-UTF8 source without starting a dispatch" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/binary-source.bin",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    const original = [_]u8{ 0xff, 0x00, '\n' };
    try overwriteArtifact(allocator, path, &original);

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    var gate_probe = AutoRecoveryGateProbe{ .inner = runtime.protocolGate() };
    var dispatch_probe = AutoRecoveryDispatchProbe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = gate_probe.gate();
    ctx.tool_observer = dispatch_probe.sink();
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"text\\n\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "auto-source-cas-non-utf8",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, &original, after);
    try std.testing.expectEqual(@as(usize, 1), gate_probe.pre_calls);
    try std.testing.expectEqual(@as(usize, 1), gate_probe.synthesize_results);
    try std.testing.expectEqual(@as(usize, 0), gate_probe.exact_admissions);
    try std.testing.expectEqual(@as(usize, 0), dispatch_probe.starts);
    try std.testing.expectEqual(@as(usize, 0), dispatch_probe.finishes);
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 execution policy can reject synthesized Edit with zero file effect" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/policy-denied.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    var dispatch_probe = AutoRecoveryDispatchProbe{};
    var policy_state = DenyExactEditExecutionPolicy{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = dispatch_probe.sink();
    ctx.execution_policy = policy_state.policy();
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "auto-source-cas-policy-denied",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("before\n", after);
    try std.testing.expectEqual(@as(usize, 1), dispatch_probe.starts);
    try std.testing.expectEqual(@as(usize, 1), dispatch_probe.finishes);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 rejected auto-recovery dispatch start cancels inflight authorization" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const path = try std.fmt.allocPrint(allocator, "{s}/auto-start-rejected.txt", .{root});
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var sink_state = RejectDispatchStartSink{};
    const sink = sink_state.sink();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .actuation = .enforced,
        .evidence_dir = root,
        .observation_sink = sink,
        .auto_exact_edit_recovery = true,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "auto-source-cas-start-rejected",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    try std.testing.expect(result == .host_fatal);
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("before\n", after);
    // Both the denied Write and its synthesized Edit emit one non-authority
    // filter event before their authority-bearing Lean batch.
    try std.testing.expectEqual(@as(usize, 4), sink_state.formal_events);
    try std.testing.expectEqual(@as(usize, 1), sink_state.rejected_starts);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 source drift between synthesis selection and recovery pre starts no dispatch" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/auto-pre-race.txt",
        .{root_buffer[0..root_len]},
        0,
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    var race = ExactEditSynthesisRaceGate{
        .inner = runtime.protocolGate(),
        .path = path,
    };
    var dispatch_probe = AutoRecoveryDispatchProbe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = race.gate();
    ctx.tool_observer = dispatch_probe.sink();
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "auto-source-cas-pre-race",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("racer\n", after);
    try std.testing.expect(race.raced);
    try std.testing.expectEqual(@as(usize, 0), dispatch_probe.starts);
    try std.testing.expectEqual(@as(usize, 0), dispatch_probe.finishes);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 source drift after recovery admission is reobserved without overwrite" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/auto-dispatch-race.txt",
        .{root_buffer[0..root_len]},
        0,
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    var race = ExactEditRaceGate{
        .inner = runtime.protocolGate(),
        .path = path,
    };
    var dispatch_probe = AutoRecoveryDispatchProbe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = race.gate();
    ctx.tool_observer = dispatch_probe.sink();
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\\n\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "auto-source-cas-dispatch-race",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("racer\n", after);
    try std.testing.expect(race.raced);
    try std.testing.expectEqual(@as(usize, 1), dispatch_probe.starts);
    try std.testing.expectEqual(@as(usize, 1), dispatch_probe.finishes);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 admitted new-file Write cannot truncate a target created after observation" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/raced.txt",
        .{root_buffer[0..root_len]},
        0,
    );
    defer allocator.free(path);
    const args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"agent\"}}",
        .{path},
    );
    defer allocator.free(args);
    var race = CreateRaceGate{ .path = path };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = race.gate();
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        args,
        "write-race",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const bytes = try readArtifact(allocator, path);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("racer", bytes);
    try std.testing.expectEqual(@as(usize, 1), race.pre_calls);
    try std.testing.expectEqual(@as(usize, 1), race.post_calls);
}

test "L2 Lean-admitted exact Edit refuses a source changed before native dispatch" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/exact-race.txt",
        .{root_buffer[0..root_len]},
        0,
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();

    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "race-source-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);

    var race = ExactEditRaceGate{
        .inner = runtime.protocolGate(),
        .path = path,
    };
    ctx.project_rule_gate = race.gate();
    const edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"before\\n\",\"new_string\":\"after\"}}",
        .{path},
    );
    defer allocator.free(edit_args);
    const rejected = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "race-exact-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer rejected.freeFileChanges(allocator);
    switch (rejected) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                allocator,
                done.content orelse return error.MissingToolError,
                .{},
            );
            defer parsed.deinit();
            const envelope = parsed.value.object.get("error") orelse
                return error.MissingErrorEnvelope;
            try std.testing.expectEqualStrings(
                "stale_file",
                (envelope.object.get("code") orelse return error.MissingErrorCode).string,
            );
            try std.testing.expect(std.mem.indexOf(
                u8,
                (envelope.object.get("detail") orelse return error.MissingErrorDetail).string,
                "submit the intended Write proposal again",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expect(race.raced);

    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("racer\n", after);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 exact recovery preserves content CAS across the blocked Write and later Edit" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/between-turns-race.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();

    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "between-turns-source-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);

    // Another actor changes the target after the denied Write. Even an Edit
    // that exactly names this newer content invalidates the old obligation:
    // recovery is a content-CAS, not merely a path-scoped write. A later retry
    // must start from a fresh Write proposal and fresh source observation.
    try overwriteArtifact(allocator, path, "intervening\n");
    const edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"intervening\\n\",\"new_string\":\"after\"}}",
        .{path},
    );
    defer allocator.free(edit_args);
    const rejected = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "between-turns-exact-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer rejected.freeFileChanges(allocator);
    switch (rejected) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("intervening\n", after);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 exact recovery can fill an existing empty file without ordinary empty-needle semantics" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/empty.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"filled\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "empty-source-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);

    const edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"\",\"new_string\":\"filled\"}}",
        .{path},
    );
    defer allocator.free(edit_args);
    const recovered = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "empty-source-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer recovered.freeFileChanges(allocator);
    switch (recovered) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("filled", after);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
}

test "L2 malformed unrelated Edit remains a tool error while an exact obligation is pending" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/pending.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "malformed-source-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }

    const malformed = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        "{}",
        "malformed-unrelated-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer malformed.freeFileChanges(allocator);
    switch (malformed) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
    const unchanged = try readArtifact(allocator, path);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("before\n", unchanged);
}

test "L2 rejected dispatch start cancels exact recovery inflight state" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/start-rejected.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var sink_state = RejectDispatchStartSink{};
    const sink = sink_state.sink();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();

    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "start-rejected-source",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);
    runtime.evidence_dir = root_buffer[0..root_len];
    runtime.observation_sink = sink;
    ctx.tool_observer = sink;

    const edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"before\\n\",\"new_string\":\"after\"}}",
        .{path},
    );
    defer allocator.free(edit_args);
    const rejected = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "start-rejected-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer rejected.freeFileChanges(allocator);
    try std.testing.expect(rejected == .host_fatal);
    try std.testing.expectEqual(@as(usize, 1), sink_state.rejected_starts);
    try std.testing.expectEqual(@as(usize, 2), sink_state.formal_events);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
    const unchanged = try readArtifact(allocator, path);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("before\n", unchanged);
}

const Probe = struct {
    calls: usize = 0,

    fn dispatch(
        raw: *const anyopaque,
        tool_ctx: *const cc.tool_context.ToolContext,
        _: []const u8,
        args: []const u8,
    ) anyerror!cc.tools.ToolDispatchOutcome {
        const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
        self.calls += 1;
        return .{ .ok = cc.tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, args)) };
    }
    fn metadata(_: *const anyopaque, _: []const u8) ?cc.tools.ToolMeta {
        // 与内置 Write 共名的自定义 executor:显式 .external,不冒充内置身份。
        return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
    }
    fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
        return null;
    }
    fn dispatcher(self: *Probe) cc.tools.ToolDispatcher {
        return .{
            .ctx = @ptrCast(self),
            .dispatchFn = dispatch,
            .metadataFn = metadata,
            .nameAtFn = nameAt,
        };
    }
};

test "L2 exact-edit admission never delegates to an embedding Session executor" {
    const ExactAdmission = struct {
        fn pre(_: *anyopaque, _: cc.project_rule_gate_protocol.PreSignal) cc.project_rule_gate_protocol.PreResult {
            return .admit_exact_edit;
        }
        fn post(_: *anyopaque, signal: cc.project_rule_gate_protocol.PostSignal) cc.project_rule_gate_protocol.Result {
            return if (signal.outcome == .tool_error) .admit else .fault;
        }
    };
    const allocator = std.testing.allocator;
    var probe = Probe{};
    var marker: u8 = 0;
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = .{
        .ctx = @ptrCast(&marker),
        .preFn = ExactAdmission.pre,
        .postFn = ExactAdmission.post,
    };
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        "{\"file_path\":\"/must/not/run\",\"old_string\":\"a\",\"new_string\":\"b\"}",
        "embedding-exact-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                allocator,
                done.content orelse return error.MissingToolError,
                .{},
            );
            defer parsed.deinit();
            const envelope = parsed.value.object.get("error") orelse
                return error.MissingErrorEnvelope;
            try std.testing.expectEqualStrings(
                "project_rule_blocked",
                (envelope.object.get("code") orelse return error.MissingErrorCode).string,
            );
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

fn readArtifact(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (fd < 0) return error.ArtifactOpenFailed;
    defer _ = pfs.close(fd);
    const info = try pfs.fileInfo(fd);
    if (!info.is_regular or info.size == 0 or info.size > 8 * 1024 * 1024)
        return error.InvalidArtifact;
    const bytes = try allocator.alloc(u8, @intCast(info.size));
    errdefer allocator.free(bytes);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = pfs.read(fd, bytes[offset..]);
        if (count <= 0) return error.ArtifactReadFailed;
        offset += @intCast(count);
    }
    return bytes;
}

fn overwriteArtifact(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const fd = pfs.open(path_z.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = true,
        .NOFOLLOW = true,
    }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.ArtifactOpenFailed;
    defer _ = pfs.close(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = pfs.write(fd, bytes[offset..]);
        if (count <= 0) return error.ArtifactWriteFailed;
        offset += @intCast(count);
    }
    try pfs.fsyncChecked(fd);
}

test "L2 governed executeOne rejects detached Bash and Monitor before process creation" {
    const allocator = std.testing.allocator;
    var jobs = try cc.job_registry.JobRegistry.init(allocator);
    defer jobs.deinit();
    var probe = GovernedGateProbe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.jobs = &jobs;
    ctx.project_rule_gate = probe.gate();

    const explicit = try cc.tool_exec.executeOne(
        &ctx,
        "Bash",
        "{\"command\":\"echo must-not-spawn\",\"run_in_background\":true}",
        "governed-bash-explicit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer explicit.freeFileChanges(allocator);
    switch (explicit) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            try std.testing.expect(std.mem.indexOf(
                u8,
                done.content orelse return error.MissingToolError,
                "project_rule_blocked",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 0), jobs.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 0), jobs.runningCount());

    // A normal Bash remains usable, but the governed path must bypass
    // JobRegistry entirely so it cannot auto-background after 15 seconds.
    const foreground = try cc.tool_exec.executeOne(
        &ctx,
        "Bash",
        "{\"command\":\"echo governed-sync\"}",
        "governed-bash-foreground",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer foreground.freeFileChanges(allocator);
    switch (foreground) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
            try std.testing.expect(std.mem.indexOf(
                u8,
                done.content orelse return error.MissingToolResult,
                "governed-sync",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }
    // The governed synchronous run still spools through the JobRegistry (the
    // gate disables only auto-backgrounding), so a completed entry may remain;
    // what must hold is that nothing keeps running past the tool return.
    try std.testing.expectEqual(@as(usize, 0), jobs.runningCount());
    const entries_after_foreground = jobs.jobs.items.len;

    const monitor = try cc.tool_exec.executeOne(
        &ctx,
        "Monitor",
        "{\"command\":\"echo must-not-monitor\",\"description\":\"blocked monitor\"}",
        "governed-monitor",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer monitor.freeFileChanges(allocator);
    switch (monitor) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            try std.testing.expect(std.mem.indexOf(
                u8,
                done.content orelse return error.MissingToolError,
                "project_rule_blocked",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }
    // Blocked before process creation: no new registry entry and nothing runs.
    try std.testing.expectEqual(entries_after_foreground, jobs.jobs.items.len);
    try std.testing.expectEqual(@as(usize, 0), jobs.runningCount());
    try std.testing.expectEqual(@as(usize, 3), probe.pre_calls);
    try std.testing.expectEqual(@as(usize, 3), probe.post_calls);
    try std.testing.expectEqual(
        cc.tools.tool_observation.Outcome.tool_error,
        probe.last_outcome orelse return error.MissingPostVerdict,
    );
}

const VerifiedBuildFixture = struct {
    recorded: cc.rule_build_bundle.Recorded,
    trusted: cc.rule_build_bundle.TrustedFiles,
    owned_paths: [3][]u8,

    fn deinit(self: *VerifiedBuildFixture, allocator: std.mem.Allocator) void {
        for (self.owned_paths) |path| allocator.free(path);
        self.* = undefined;
    }
};

/// Construct actual on-disk build artifacts, then let the production host
/// verifier persist and reopen the content-addressed evidence before it emits
/// build/axiom receipts.  The compiled bytes are fixture data; the separate
/// isolated-builder test proves that the producer emits a real Lean `.olean`.
fn recordVerifiedBuild(
    allocator: std.mem.Allocator,
    evidence_dir: []const u8,
    candidate_id: [64]u8,
    project: [64]u8,
) !VerifiedBuildFixture {
    const source_dir = try std.fmt.allocPrint(
        allocator,
        "{s}/build-source-{s}",
        .{ evidence_dir, candidate_id[0..] },
    );
    defer allocator.free(source_dir);
    try cc.util_fs.mkdirParents(source_dir);

    var candidate = try cc.rule_candidate.load(allocator, evidence_dir, candidate_id);
    defer candidate.deinit();
    const spec = try cc.project_rule_spec.renderCanonical(allocator, candidate.rule_spec);
    defer allocator.free(spec);
    const export_output = try std.fmt.allocPrint(allocator, "{s}\n", .{spec});
    defer allocator.free(export_output);
    const audit = "'CandidateRule.spec_valid' does not depend on any axioms\n";

    var result: VerifiedBuildFixture = .{
        .recorded = undefined,
        .trusted = undefined,
        .owned_paths = undefined,
    };
    var owned_count: usize = 0;
    errdefer for (result.owned_paths[0..owned_count]) |path| allocator.free(path);
    const trusted_names = [_][]const u8{ "trusted-lake", "trusted-sdk.lean", "trusted-sdk.olean" };
    const trusted_contents = [_][]const u8{ "lake-binary", "sdk-source", "sdk-olean" };
    for (trusted_names, trusted_contents, 0..) |name, bytes, index| {
        result.owned_paths[index] = try std.fmt.allocPrint(
            allocator,
            "{s}/{s}-{s}",
            .{ evidence_dir, name, candidate_id[0..] },
        );
        owned_count += 1;
        try overwriteArtifact(allocator, result.owned_paths[index], bytes);
    }
    result.trusted = .{
        .toolchain_path = result.owned_paths[0],
        .sdk_source_path = result.owned_paths[1],
        .sdk_olean_path = result.owned_paths[2],
    };

    const authoritative_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}{s}.json",
        .{ evidence_dir, cc.rule_candidate.FILE_PREFIX, candidate_id[0..] },
    );
    defer allocator.free(authoritative_path);
    const authoritative = try readArtifact(allocator, authoritative_path);
    defer allocator.free(authoritative);
    const artifact_contents = [_][]const u8{
        authoritative,
        spec,
        "olean-evidence",
        "",
        "",
        export_output,
        "",
        audit,
        "",
    };
    var artifact_hashes: [cc.rule_build_bundle.ARTIFACT_NAMES.len][64]u8 = undefined;
    var records: [cc.rule_build_bundle.ARTIFACT_NAMES.len]cc.rule_build_bundle.FileRecord = undefined;
    for (cc.rule_build_bundle.ARTIFACT_NAMES, artifact_contents, 0..) |name, bytes, index| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ source_dir, name });
        defer allocator.free(path);
        try overwriteArtifact(allocator, path, bytes);
        artifact_hashes[index] = cc.tools.tool_observation.sha256Hex(bytes);
        records[index] = .{ .name = name, .bytes = bytes.len, .sha256 = artifact_hashes[index][0..] };
    }
    const source_sha = candidate.lean_source_sha256;
    const spec_sha = cc.tools.tool_observation.sha256Hex(spec);
    const compiled_sha = cc.tools.tool_observation.sha256Hex(artifact_contents[2]);
    const toolchain_sha = cc.tools.tool_observation.sha256Hex(trusted_contents[0]);
    const sdk_sha = cc.tools.tool_observation.sha256Hex(trusted_contents[1]);
    const sdk_olean_sha = cc.tools.tool_observation.sha256Hex(trusted_contents[2]);
    const manifest = cc.rule_build_bundle.Manifest{
        .schema_version = cc.rule_build_bundle.MANIFEST_SCHEMA,
        .candidate_id = candidate_id[0..],
        .project_sha256 = project[0..],
        .lean_source_sha256 = source_sha[0..],
        .rule_spec_sha256 = spec_sha[0..],
        .compiled_artifact_sha256 = compiled_sha[0..],
        .compiled_artifact_bytes = artifact_contents[2].len,
        .toolchain_sha256 = toolchain_sha[0..],
        .toolchain_bytes = trusted_contents[0].len,
        .sdk_sha256 = sdk_sha[0..],
        .sdk_bytes = trusted_contents[1].len,
        .sdk_olean_sha256 = sdk_olean_sha[0..],
        .sdk_olean_bytes = trusted_contents[2].len,
        .axiom_policy = "empty",
        .forbidden_declaration_count = 0,
        .unexpected_axiom_count = 0,
        .network_disabled = true,
        .secrets_absent = true,
        .source_bounded = true,
        .output_bounded = true,
        .isolation_backend = "macos-seatbelt-v1",
        .compile_elapsed_ns = 1,
        .export_elapsed_ns = 1,
        .axiom_elapsed_ns = 1,
        .files = &records,
        .completion_marker = true,
    };
    const manifest_bytes = try std.json.Stringify.valueAlloc(allocator, manifest, .{});
    defer allocator.free(manifest_bytes);
    const manifest_path = try std.fmt.allocPrint(allocator, "{s}/manifest.json", .{source_dir});
    defer allocator.free(manifest_path);
    try overwriteArtifact(allocator, manifest_path, manifest_bytes);
    result.recorded = try cc.rule_build_bundle.verifyAndRecord(
        allocator,
        evidence_dir,
        source_dir,
        candidate_id,
        project,
        result.trusted,
        .{
            .builder_sha256 = .{'c'} ** 64,
            .build_checker_sha256 = .{'1'} ** 64,
            .auditor_sha256 = .{'d'} ** 64,
            .axiom_checker_sha256 = .{'2'} ** 64,
        },
    );
    return result;
}

fn loadAndDispatchProbe(
    allocator: std.mem.Allocator,
    rules_dir: []const u8,
    project: [64]u8,
    config: cc.project_harness_runtime.Config,
    probe: *Probe,
) !void {
    var active = (try cc.project_rule_bundle.loadVerifiedActive(
        allocator,
        rules_dir,
        project,
        config,
        null,
    )) orelse return error.MissingActiveBundle;
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Read",
        "{}",
        "tamper-probe",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            if (done.content) |bytes| allocator.free(bytes);
            if (done.is_error) return error.UnexpectedToolError;
        },
        else => return error.UnexpectedToolResult,
    }
}

test "L2 promoted Lean deny rule blocks the real dispatcher before side effects" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    try cc.util_fs.mkdirParents(evidence_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);

    const sid = cc.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "shadow-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 2,
        .input_sha256 = cc.tools.tool_observation.sha256Hex("{}"),
    } }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "shadow-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .outcome = .succeeded,
        .error_code = null,
        .elapsed_ms = 1,
        .result_present = true,
        .result_bytes = 2,
        .result_sha256 = cc.tools.tool_observation.sha256Hex("ok"),
        .effect = null,
        .effect_valid = true,
    } }));
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();
    const proposer = [_]u8{'b'} ** 64;
    const candidate = try cc.rule_candidate.persist(evidence_dir, .{
        .project_sha256 = project,
        .proposer_sha256 = proposer,
        .invariant = "Project policy denies Write before dispatch.",
        .rule_spec = .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        .lean_source = "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
        .source = .{ .agent_reflection = .{
            .observation = binding,
            .reflector_sha256 = proposer,
            .falsifier = "A Write reaches the dispatcher while this bundle is active.",
        } },
    });
    var build = try recordVerifiedBuild(allocator, evidence_dir, candidate.candidate_id, project);
    defer build.deinit(allocator);
    const replay_cases = [_]cc.rule_evaluation.ReplayCase{
        .{
            .case_id = "read-is-admitted",
            .expected_admit = true,
            .signal = .{ .pre = .{
                .tool = "Read",
                .input_bytes = 2,
                .agent_depth = 0,
                .authoritative = true,
            } },
        },
        .{
            .case_id = "write-is-denied",
            .expected_admit = false,
            .signal = .{ .pre = .{
                .tool = "Write",
                .input_bytes = 2,
                .agent_depth = 0,
                .authoritative = true,
            } },
        },
    };
    const replay = try cc.rule_evaluation.evaluateAndRecordReplay(
        allocator,
        evidence_dir,
        evidence_dir,
        candidate.candidate_id,
        project,
        build.recorded.axiom_receipt_id,
        .{'e'} ** 64,
        config,
        &replay_cases,
    );
    const shadow_decisions = [_]cc.rule_evaluation.ShadowDecision{.{
        .decision_id = "shadow-read-pre",
        .dispatch_id = "shadow-read",
        .observed_admit = true,
        .signal = .{ .pre = .{
            .tool = "Read",
            .input_bytes = 2,
            .agent_depth = 0,
            .authoritative = true,
        } },
    }};
    const shadow = try cc.rule_evaluation.evaluateAndRecordShadow(
        allocator,
        evidence_dir,
        evidence_dir,
        candidate.candidate_id,
        project,
        replay.receipt_id,
        .{'f'} ** 64,
        config,
        binding,
        &shadow_decisions,
    );
    const stored_olean = try cc.rule_build_bundle.storedArtifactPath(
        allocator,
        evidence_dir,
        build.recorded.verified.manifest_sha256,
        "candidate.olean",
    );
    defer allocator.free(stored_olean);
    try overwriteArtifact(allocator, stored_olean, "tampered-build-evidence");
    try std.testing.expectError(error.BuildArtifactHashMismatch, cc.project_rule_bundle.promote(allocator, .{
        .evidence_dir = evidence_dir,
        .project_rules_dir = rules_dir,
        .candidate_id = candidate.candidate_id,
        .project_sha256 = project,
        .shadow_receipt_id = shadow.receipt_id,
        .promoter_sha256 = .{'7'} ** 64,
        .trusted_build_files = build.trusted,
        .config = config,
    }));
    try overwriteArtifact(allocator, stored_olean, "olean-evidence");
    const promoted = try cc.project_rule_bundle.promote(allocator, .{
        .evidence_dir = evidence_dir,
        .project_rules_dir = rules_dir,
        .candidate_id = candidate.candidate_id,
        .project_sha256 = project,
        .shadow_receipt_id = shadow.receipt_id,
        .promoter_sha256 = .{'7'} ** 64,
        .trusted_build_files = build.trusted,
        .config = config,
    });
    try std.testing.expectEqual(@as(u64, 1), promoted.revision);
    var active = (try cc.project_rule_bundle.loadVerifiedActive(
        allocator,
        rules_dir,
        project,
        config,
        null,
    )) orelse return error.MissingActiveBundle;
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var probe = Probe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        "{\"file_path\":\"never-created\",\"content\":\"blocked\"}",
        "formal-deny",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, done.content.?, .{});
            defer parsed.deinit();
            const envelope = parsed.value.object.get("error") orelse return error.MissingErrorEnvelope;
            const code = envelope.object.get("code") orelse return error.MissingErrorCode;
            try std.testing.expectEqualStrings("project_rule_blocked", code.string);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
}

fn promoteFixture(
    allocator: std.mem.Allocator,
    evidence_dir: []const u8,
    rules_dir: []const u8,
    project: [64]u8,
    config: cc.project_harness_runtime.Config,
    spec: cc.project_rule_spec.Spec,
    lean_source: []const u8,
) !cc.project_rule_bundle.PromoteResult {
    try cc.util_fs.mkdirParents(evidence_dir);
    const sid = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    try std.testing.expect(sink.emit(.{ .dispatch_started = .{
        .id = "fixture-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .input_bytes = 2,
        .input_sha256 = cc.tools.tool_observation.sha256Hex("{}"),
    } }));
    try std.testing.expect(sink.emit(.{ .dispatch_finished = .{
        .id = "fixture-read",
        .requested_name = "Read",
        .dispatched_name = "Read",
        .origin = .authoritative,
        .agent_depth = 0,
        .outcome = .succeeded,
        .error_code = null,
        .elapsed_ms = 1,
        .result_present = true,
        .result_bytes = 2,
        .result_sha256 = cc.tools.tool_observation.sha256Hex("ok"),
        .effect = null,
        .effect_valid = true,
    } }));
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    const proposer = [_]u8{'b'} ** 64;
    const candidate = try cc.rule_candidate.persist(evidence_dir, .{
        .project_sha256 = project,
        .proposer_sha256 = proposer,
        .invariant = "Successful target effects satisfy the project rule.",
        .rule_spec = spec,
        .lean_source = lean_source,
        .source = .{ .agent_reflection = .{
            .observation = binding,
            .reflector_sha256 = proposer,
            .falsifier = "A concrete dispatch violates the promoted rule.",
        } },
    });
    var build = try recordVerifiedBuild(allocator, evidence_dir, candidate.candidate_id, project);
    defer build.deinit(allocator);
    // Verify-only rules no longer block on the authored envelope (bounds are
    // observational); their honest negative case is the trust boundary. Deny
    // rules keep a matched in-envelope dispatch as the negative case.
    const negative_authoritative = spec.deny_target or !spec.authoritative_only;
    const replay_cases = [_]cc.rule_evaluation.ReplayCase{
        .{
            .case_id = "unrelated-read-admitted",
            .expected_admit = true,
            .signal = .{ .pre = .{
                .tool = "Read",
                .input_bytes = 2,
                .agent_depth = 0,
                .authoritative = true,
            } },
        },
        .{
            .case_id = "target-negative",
            .expected_admit = false,
            .signal = .{ .pre = .{
                .tool = spec.target.tool,
                .input_bytes = 2,
                .agent_depth = 0,
                .authoritative = negative_authoritative,
                .file_target_state = .regular_existing,
            } },
        },
        .{
            .case_id = "target-proven-missing",
            .expected_admit = spec.target_scope == .existing_file or !spec.deny_target,
            .signal = .{ .pre = .{
                .tool = spec.target.tool,
                .input_bytes = 2,
                .agent_depth = 0,
                .authoritative = true,
                .file_target_state = .missing,
            } },
        },
    };
    const replay = try cc.rule_evaluation.evaluateAndRecordReplay(
        allocator,
        evidence_dir,
        evidence_dir,
        candidate.candidate_id,
        project,
        build.recorded.axiom_receipt_id,
        .{'e'} ** 64,
        config,
        &replay_cases,
    );
    const shadow_decisions = [_]cc.rule_evaluation.ShadowDecision{.{
        .decision_id = "fixture-read-pre",
        .dispatch_id = "fixture-read",
        .observed_admit = true,
        .signal = .{ .pre = .{
            .tool = "Read",
            .input_bytes = 2,
            .agent_depth = 0,
            .authoritative = true,
        } },
    }};
    const shadow = try cc.rule_evaluation.evaluateAndRecordShadow(
        allocator,
        evidence_dir,
        evidence_dir,
        candidate.candidate_id,
        project,
        replay.receipt_id,
        .{'f'} ** 64,
        config,
        binding,
        &shadow_decisions,
    );
    return cc.project_rule_bundle.promote(allocator, .{
        .evidence_dir = evidence_dir,
        .project_rules_dir = rules_dir,
        .candidate_id = candidate.candidate_id,
        .project_sha256 = project,
        .shadow_receipt_id = shadow.receipt_id,
        .promoter_sha256 = .{'7'} ** 64,
        .trusted_build_files = build.trusted,
        .config = config,
    });
}

test "L2 exact recovery blocks partial Edit and admits byte-exact whole-file Edit" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    _ = try promoteFixture(
        allocator,
        evidence_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .target_scope = .existing_file,
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", targetScope := .existingFile, denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    var active = (try cc.project_rule_bundle.loadVerifiedActive(
        allocator,
        rules_dir,
        project,
        config,
        null,
    )) orelse return error.MissingActiveBundle;
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const runtime_sid = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, runtime_sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;

    const existing_path = try std.fmt.allocPrint(allocator, "{s}/existing.txt", .{root});
    defer allocator.free(existing_path);
    try overwriteArtifact(allocator, existing_path, "old\n");
    const overwrite_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"new\"}}",
        .{existing_path},
    );
    defer allocator.free(overwrite_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        overwrite_args,
        "existing-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                allocator,
                done.content orelse return error.MissingToolError,
                .{},
            );
            defer parsed.deinit();
            const envelope = parsed.value.object.get("error") orelse
                return error.MissingErrorEnvelope;
            try std.testing.expectEqualStrings(
                "project_rule_blocked",
                (envelope.object.get("code") orelse return error.MissingErrorCode).string,
            );
            try std.testing.expect(
                !(envelope.object.get("recoverable") orelse
                    return error.MissingRecoverable).bool,
            );
            const recovery = envelope.object.get("recovery") orelse
                return error.MissingRecoveryContract;
            try std.testing.expect(
                (recovery.object.get("task_recoverable") orelse
                    return error.MissingTaskRecoverable).bool,
            );
            try std.testing.expectEqualStrings(
                "edit_existing_file_exact",
                (recovery.object.get("action") orelse
                    return error.MissingRecoveryAction).string,
            );
            const requirements = (recovery.object.get("requirements") orelse
                return error.MissingRecoveryRequirements).array.items;
            try std.testing.expectEqual(@as(usize, 4), requirements.len);
            try std.testing.expect(std.mem.indexOf(
                u8,
                requirements[1].string,
                "ends with a newline",
            ) != null);
        },
        else => return error.UnexpectedToolResult,
    }
    const preserved = try readArtifact(allocator, existing_path);
    defer allocator.free(preserved);
    try std.testing.expectEqualStrings("old\n", preserved);

    // An obligation is path-scoped. A normal Edit of another existing file
    // still traverses the ordinary Lean rules and must not be falsely blocked.
    const other_path = try std.fmt.allocPrint(allocator, "{s}/other.txt", .{root});
    defer allocator.free(other_path);
    try overwriteArtifact(allocator, other_path, "alpha");
    const other_edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"alpha\",\"new_string\":\"beta\"}}",
        .{other_path},
    );
    defer allocator.free(other_edit_args);
    const other_edit = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        other_edit_args,
        "unrelated-edit-admitted",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer other_edit.freeFileChanges(allocator);
    switch (other_edit) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const other_changed = try readArtifact(allocator, other_path);
    defer allocator.free(other_changed);
    try std.testing.expectEqualStrings("beta", other_changed);
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);

    // This is the real failure mode found by the first prospective GLM
    // rollout: a local replacement omits the file's terminal newline from
    // old_string and adds one to new_string. The recovery transition must
    // block it before Edit can touch the file.
    const partial_edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"old\",\"new_string\":\"new\\n\"}}",
        .{existing_path},
    );
    defer allocator.free(partial_edit_args);
    const partial = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        partial_edit_args,
        "partial-edit-rejected",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer partial.freeFileChanges(allocator);
    switch (partial) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const still_preserved = try readArtifact(allocator, existing_path);
    defer allocator.free(still_preserved);
    try std.testing.expectEqualStrings("old\n", still_preserved);

    const edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"old\\n\",\"new_string\":\"new\"}}",
        .{existing_path},
    );
    defer allocator.free(edit_args);
    const recovered = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "existing-edit-recovery",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer recovered.freeFileChanges(allocator);
    switch (recovered) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const exact = try readArtifact(allocator, existing_path);
    defer allocator.free(exact);
    try std.testing.expectEqualStrings("new", exact);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);

    const new_path = try std.fmt.allocPrintSentinel(allocator, "{s}/created.txt", .{root}, 0);
    defer allocator.free(new_path);
    const create_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"created\"}}",
        .{new_path},
    );
    defer allocator.free(create_args);
    const created = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        create_args,
        "new-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer created.freeFileChanges(allocator);
    switch (created) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expect(pfs.exists(new_path.ptr));

    const directory_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"must-not-run\"}}",
        .{root},
    );
    defer allocator.free(directory_args);
    const directory_block = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        directory_args,
        "directory-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer directory_block.freeFileChanges(allocator);
    switch (directory_block) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                allocator,
                done.content orelse return error.MissingToolError,
                .{},
            );
            defer parsed.deinit();
            const envelope = parsed.value.object.get("error") orelse
                return error.MissingErrorEnvelope;
            try std.testing.expect(envelope.object.get("recovery") == null);
        },
        else => return error.UnexpectedToolResult,
    }

    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();
    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    // The unrelated Edit, exact recovery and new-file Write reached dispatch;
    // the prohibited Write, partial Edit and directory Write did not.
    try std.testing.expectEqual(@as(usize, 3), observed.dispatches.len);
    // The unrelated Edit now closes through zero-checker filter events. It no
    // longer fabricates two admissions from a Write-targeted rule.
    try std.testing.expectEqual(@as(usize, 7), observed.formal_decisions.len);
    var blocked_regular: usize = 0;
    var admitted_missing: usize = 0;
    var blocked_other: usize = 0;
    for (observed.formal_decisions) |decision| {
        if (decision.phase != .pre) continue;
        if (decision.file_target_state == .regular_existing and decision.result == .block)
            blocked_regular += 1;
        if (decision.file_target_state == .missing and decision.result == .admit)
            admitted_missing += 1;
        if (decision.file_target_state == .other_existing and decision.result == .block)
            blocked_other += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), blocked_regular);
    try std.testing.expectEqual(@as(usize, 1), admitted_missing);
    try std.testing.expectEqual(@as(usize, 1), blocked_other);

    var impact = try cc.rule_impact_stats.derive(allocator, &observed, .{});
    defer impact.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 7), impact.formal_decisions);
    try std.testing.expectEqual(@as(u64, 7), impact.physical_checker_calls);
    try std.testing.expectEqual(@as(u64, 1), impact.exact_edit_recovery_directions);
    try std.testing.expectEqual(@as(u64, 1), impact.exact_edit_recovery_pre_admits);
    try std.testing.expectEqual(@as(u64, 1), impact.exact_edit_recovery_pre_blocks);
    try std.testing.expectEqual(@as(u64, 1), impact.exact_edit_recovery_post_admits);
    try std.testing.expectEqual(@as(u64, 0), impact.exact_edit_recovery_post_blocks);
    try std.testing.expectEqual(@as(u64, 3), impact.enforced_pre_blocks_before_dispatch);
    try std.testing.expectEqual(@as(u64, 3), impact.authoritative_dispatches);
    try std.testing.expectEqual(@as(u64, 3), impact.authoritative_successes);
    try std.testing.expectEqual(@as(u64, 3), impact.realized_file_changes);
    try std.testing.expectEqual(@as(u64, 3), impact.subsequent_authoritative_successes);
    try std.testing.expectEqual(@as(usize, 1), impact.rules.len);
    try std.testing.expectEqual(
        @as(u64, 1),
        impact.rules[0].exact_edit_recovery_directions,
    );
    try std.testing.expectEqual(@as(u64, 1), impact.rules[0].exact_edit_recovery_pre_admits);
    try std.testing.expectEqual(@as(u64, 1), impact.rules[0].exact_edit_recovery_pre_blocks);
    try std.testing.expectEqual(@as(u64, 1), impact.rules[0].exact_edit_recovery_post_admits);
    try std.testing.expectEqual(@as(u64, 3), impact.rules[0].enforced_pre_blocks_before_dispatch);
    // A completed host Run is not automatically labeled as a successful task.
    try std.testing.expect(impact.labels.task_success == null);
}

test "L2 shadow project rule records Lean blocks without changing real dispatch" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    _ = try promoteFixture(
        allocator,
        evidence_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .target_scope = .existing_file,
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", targetScope := .existingFile, denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    var active = (try cc.project_rule_bundle.loadVerifiedActive(
        allocator,
        rules_dir,
        project,
        config,
        null,
    )) orelse return error.MissingActiveBundle;
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .actuation = .shadow,
    };
    const sid = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;

    const existing_path = try std.fmt.allocPrint(allocator, "{s}/existing.txt", .{root});
    defer allocator.free(existing_path);
    try overwriteArtifact(allocator, existing_path, "old");
    const args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"shadow-wrote\"}}",
        .{existing_path},
    );
    defer allocator.free(args);
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        args,
        "shadow-existing-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    const changed = try readArtifact(allocator, existing_path);
    defer allocator.free(changed);
    try std.testing.expectEqualStrings("shadow-wrote", changed);
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);

    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();
    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 1), observed.dispatches.len);
    try std.testing.expectEqual(@as(usize, 2), observed.formal_decisions.len);
    for (observed.formal_decisions) |decision| {
        try std.testing.expectEqual(
            cc.tools.tool_observation.FormalActuation.shadow,
            decision.actuation,
        );
        try std.testing.expectEqual(
            cc.tools.tool_observation.FormalResult.block,
            decision.result,
        );
        try std.testing.expectEqual(
            cc.tools.tool_observation.FileTargetState.regular_existing,
            decision.file_target_state,
        );
    }
    var impact = try cc.rule_impact_stats.derive(allocator, &observed, .{});
    defer impact.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 1), impact.shadow_pre_blocks_followed_by_dispatch);
    try std.testing.expectEqual(@as(u64, 0), impact.enforced_pre_blocks_before_dispatch);
    try std.testing.expectEqual(@as(u64, 1), impact.authoritative_dispatches);
    try std.testing.expectEqual(@as(u64, 1), impact.realized_file_changes);
    try std.testing.expectEqual(@as(usize, 1), impact.rules.len);
    try std.testing.expectEqual(@as(u64, 1), impact.rules[0].shadow_pre_blocks_followed_by_dispatch);
}

test "L2 active project rules fail closed before dispatch on artifact or kernel drift" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    const promoted = try promoteFixture(
        allocator,
        evidence_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    const session_dir = try std.fmt.allocPrint(allocator, "{s}/session", .{root});
    defer allocator.free(session_dir);
    try cc.util_fs.mkdirParents(session_dir);
    try std.testing.expectError(
        error.ProjectObservationSinkMissing,
        cc.project_rule_activation.RunGate.loadWithOptions(allocator, session_dir, root, null, null, .{}),
    );

    const paths = [_][]u8{
        try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rules_dir, cc.project_rule_bundle.ACTIVE_FILE }),
        try std.fmt.allocPrint(allocator, "{s}/{s}{s}.json", .{ rules_dir, cc.project_rule_bundle.BUNDLE_PREFIX, promoted.bundle_sha256[0..] }),
        try std.fmt.allocPrint(allocator, "{s}/{s}{s}.json", .{ rules_dir, cc.rule_lifecycle.FILE_PREFIX, promoted.promotion_receipt_id[0..] }),
        try std.fmt.allocPrint(allocator, "{s}/{s}{s}.json", .{ rules_dir, cc.project_rule_bundle.REQUEST_PREFIX, promoted.request_sha256[0..] }),
        try std.fmt.allocPrint(allocator, "{s}/{s}{s}.json", .{ rules_dir, cc.project_rule_bundle.VERDICT_PREFIX, promoted.verdict_sha256[0..] }),
    };
    defer for (paths) |path| allocator.free(path);

    for (paths) |path| {
        const original = try readArtifact(allocator, path);
        defer allocator.free(original);
        try overwriteArtifact(allocator, path, "{}");
        var probe = Probe{};
        var rejected = false;
        loadAndDispatchProbe(allocator, rules_dir, project, config, &probe) catch {
            rejected = true;
        };
        try std.testing.expect(rejected);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        try overwriteArtifact(allocator, path, original);
    }

    const incomplete_markers = [_][]const u8{
        cc.project_rule_bundle.ACTIVE_LOCK,
        cc.project_rule_bundle.ACTIVE_TEMP,
    };
    for (incomplete_markers) |marker| {
        const marker_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rules_dir, marker });
        defer allocator.free(marker_path);
        try overwriteArtifact(allocator, marker_path, "incomplete");
        var marker_probe = Probe{};
        var marker_rejected = false;
        loadAndDispatchProbe(allocator, rules_dir, project, config, &marker_probe) catch {
            marker_rejected = true;
        };
        try std.testing.expect(marker_rejected);
        try std.testing.expectEqual(@as(usize, 0), marker_probe.calls);
        const marker_z = try allocator.dupeZ(u8, marker_path);
        defer allocator.free(marker_z);
        try pfs.unlinkPath(marker_z.ptr);
    }

    if (builtin.os.tag != .windows) {
        const active_path = paths[0];
        const original = try readArtifact(allocator, active_path);
        defer allocator.free(original);
        const alias_path = try std.fmt.allocPrint(allocator, "{s}/active-hardlink-source.json", .{rules_dir});
        defer allocator.free(alias_path);
        try overwriteArtifact(allocator, alias_path, original);
        const active_z = try allocator.dupeZ(u8, active_path);
        defer allocator.free(active_z);
        const alias_z = try allocator.dupeZ(u8, alias_path);
        defer allocator.free(alias_z);
        try pfs.unlinkPath(active_z.ptr);
        if (std.c.link(alias_z.ptr, active_z.ptr) != 0) return error.SkipZigTest;
        var hardlink_probe = Probe{};
        var hardlink_rejected = false;
        loadAndDispatchProbe(allocator, rules_dir, project, config, &hardlink_probe) catch {
            hardlink_rejected = true;
        };
        try std.testing.expect(hardlink_rejected);
        try std.testing.expectEqual(@as(usize, 0), hardlink_probe.calls);
        try pfs.unlinkPath(active_z.ptr);
        try overwriteArtifact(allocator, active_path, original);
        try pfs.unlinkPath(alias_z.ptr);

        const missing_target = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}/missing-active-target.json",
            .{rules_dir},
            0,
        );
        defer allocator.free(missing_target);
        try pfs.unlinkPath(active_z.ptr);
        if (std.c.symlink(missing_target.ptr, active_z.ptr) != 0) return error.SkipZigTest;
        var dangling_probe = Probe{};
        var dangling_rejected = false;
        loadAndDispatchProbe(allocator, rules_dir, project, config, &dangling_probe) catch {
            dangling_rejected = true;
        };
        try std.testing.expect(dangling_rejected);
        try std.testing.expectEqual(@as(usize, 0), dangling_probe.calls);
        try pfs.unlinkPath(active_z.ptr);
        try overwriteArtifact(allocator, active_path, original);
    }

    var wrong_hash = config.expected_sha256;
    wrong_hash[0] = if (wrong_hash[0] == '0') '1' else '0';
    var mismatch_probe = Probe{};
    var mismatch_rejected = false;
    loadAndDispatchProbe(allocator, rules_dir, project, .{
        .checker_path = config.checker_path,
        .expected_sha256 = wrong_hash,
        .timeout_ms = config.timeout_ms,
    }, &mismatch_probe) catch {
        mismatch_rejected = true;
    };
    try std.testing.expect(mismatch_rejected);
    try std.testing.expectEqual(@as(usize, 0), mismatch_probe.calls);

    // Restoring every artifact makes the exact same production loader and
    // executeOne path reach the dispatcher, proving the zero-call assertions
    // above are caused by fail-closed attestation rather than a dead fixture.
    var healthy_probe = Probe{};
    try loadAndDispatchProbe(allocator, rules_dir, project, config, &healthy_probe);
    try std.testing.expectEqual(@as(usize, 1), healthy_probe.calls);
}

test "L2 normal RunControl finish publishes a bound operational observer" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const session_dir = try std.fmt.allocPrint(allocator, "{s}/session", .{root});
    defer allocator.free(session_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    const promoted = try promoteFixture(
        allocator,
        session_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    const checker_path_z = try allocator.dupeZ(u8, config.checker_path);
    defer allocator.free(checker_path_z);
    const checker_hash_z = try allocator.dupeZ(u8, &config.expected_sha256);
    defer allocator.free(checker_hash_z);
    @import("platform").paths.setEnv("METACODES_LEAN_KERNEL_PATH", checker_path_z.ptr);
    defer @import("platform").paths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    @import("platform").paths.setEnv("METACODES_LEAN_KERNEL_SHA256", checker_hash_z.ptr);
    defer @import("platform").paths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");

    // Promotion and the normal Run share one durable session journal.  The
    // journal deliberately rejects mixed session identities.
    const sid = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    {
        const control = try cc.project_rule_activation.RunControl.initWithOptions(allocator, session_dir, sid, .{ .project_root = root, .abandoned_run = .record_abandoned, .abort = null, .report = null });
        defer control.deinit();
        var probe = Probe{};
        var ctx = cc.tool_context.ToolContext.simple(allocator);
        ctx.tool_dispatcher = probe.dispatcher();
        ctx.tool_observer = control.observer();
        ctx.project_rule_gate = control.formalGate();
        const result = try cc.tool_exec.executeOne(
            &ctx,
            "Read",
            "{}",
            "normal-run-control-read",
            allocator,
            .{ .bytes = [_]u8{'0'} ** 12 },
        );
        defer result.freeFileChanges(allocator);
        switch (result) {
            .done => |done| {
                defer if (done.content) |bytes| allocator.free(bytes);
                defer if (done.file_refs) |refs| {
                    for (refs) |*ref| ref.deinit(allocator);
                    allocator.free(refs);
                };
                try std.testing.expect(!done.is_error);
            },
            else => return error.UnexpectedToolResult,
        }
        try control.finishRun("end_turn");
        const observation_id = control.operationalObservationId() orelse
            return error.MissingOperationalObservation;
        var loaded = try cc.rule_impact_operational_observation.loadBound(
            allocator,
            session_dir,
            observation_id,
            .{
                .project_sha256 = project,
                .bundle_sha256 = promoted.bundle_sha256,
                .bundle_revision = promoted.revision,
            },
        );
        defer loaded.deinit();
        try std.testing.expectEqualStrings("end_turn", loaded.stop_reason);
        // This active rule targets Write; the Read is auditable through two
        // zero-checker filter events and contributes no formal decisions.
        try std.testing.expectEqual(@as(u64, 0), loaded.snapshot.formal_decisions);
        try std.testing.expectEqual(@as(u64, 0), loaded.snapshot.physical_checker_calls);
        try std.testing.expectEqual(@as(u64, 1), loaded.snapshot.authoritative_dispatches);
        try std.testing.expectEqual(@as(u64, 1), loaded.snapshot.authoritative_successes);
        try std.testing.expect(loaded.snapshot.labels.task_success == null);
        try std.testing.expect(!loaded.snapshot.evidence.authenticated);
        try std.testing.expectEqual(@as(usize, 1), probe.calls);
    }

    // A Run stopped by its abort signal (Esc, Ctrl+C, SIGTERM/SIGHUP) still
    // publishes its observer: the signal stops the Run, not the evidence of
    // it, and a lease left publication-pending would close the session.
    {
        var stop = cc.abort.AbortSignal.init();
        const control = try cc.project_rule_activation.RunControl.initWithOptions(allocator, session_dir, sid, .{ .project_root = root, .abandoned_run = .record_abandoned, .abort = &stop, .report = null });
        defer control.deinit();
        stop.abort(.user_ctrl_c);
        try control.finishRun("aborted");
        try std.testing.expect(control.operationalObservationId() != null);
    }
    {
        var next = try cc.tool_observation_journal.Journal.init(session_dir, sid);
        defer next.deinit();
        try next.finishRun("end_turn");
    }

    // Exercise the product failure path, not only Journal helpers. If the
    // active pointer drifts after RunControl admission, finish seals the Run
    // but must keep its lease publication-pending because no observer was
    // published: the next Run is refused even though this owner is gone.
    const drift_control = try cc.project_rule_activation.RunControl.initWithOptions(allocator, session_dir, sid, .{ .project_root = root, .abandoned_run = .record_abandoned, .abort = null, .report = null });
    const active_path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/{s}",
        .{ rules_dir, cc.project_rule_bundle.ACTIVE_FILE },
        0,
    );
    defer allocator.free(active_path);
    try pfs.unlinkPath(active_path.ptr);
    try std.testing.expectError(
        error.ActivePointerDisappeared,
        drift_control.finishRun("end_turn"),
    );
    try std.testing.expect(drift_control.operationalObservationId() == null);
    drift_control.deinit();
    try std.testing.expectError(
        error.RunPublicationPending,
        cc.tool_observation_journal.Journal.init(session_dir, sid),
    );
    try std.testing.expectError(error.RunPublicationPending, cc.project_rule_activation.RunControl.initWithOptions(allocator, session_dir, sid, .{ .project_root = root, .abandoned_run = .record_abandoned, .abort = null, .report = null }));
}

test "L2 extending an active bundle reattests the prior promotion before mutation" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);

    const first = try promoteFixture(
        allocator,
        evidence_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    try std.testing.expectEqual(@as(u64, 1), first.revision);

    const active_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}",
        .{ rules_dir, cc.project_rule_bundle.ACTIVE_FILE },
    );
    defer allocator.free(active_path);
    const active_before = try readArtifact(allocator, active_path);
    defer allocator.free(active_before);
    const verdict_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}{s}.json",
        .{ rules_dir, cc.project_rule_bundle.VERDICT_PREFIX, first.verdict_sha256[0..] },
    );
    defer allocator.free(verdict_path);
    const verdict_before = try readArtifact(allocator, verdict_path);
    defer allocator.free(verdict_before);
    try overwriteArtifact(allocator, verdict_path, "{}");

    try std.testing.expectError(
        error.PromotionVerdictHashMismatch,
        promoteFixture(
            allocator,
            evidence_dir,
            rules_dir,
            project,
            config,
            .{
                .target = .{ .tool = "Edit" },
                .deny_target = true,
                .max_input_bytes = 4096,
                .max_agent_depth = 3,
                .authoritative_only = true,
                .effect_requirement = .none,
            },
            "def spec : RuleSpec := { targetTool := \"Edit\", denyTarget := true, maxInputBytes := 4096, maxAgentDepth := 3, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
        ),
    );
    const active_after = try readArtifact(allocator, active_path);
    defer allocator.free(active_after);
    try std.testing.expectEqualSlices(u8, active_before, active_after);
    const lock_path = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/{s}",
        .{ rules_dir, cc.project_rule_bundle.ACTIVE_LOCK },
        0,
    );
    defer allocator.free(lock_path);
    try std.testing.expect(!pfs.exists(lock_path.ptr));

    try overwriteArtifact(allocator, verdict_path, verdict_before);
    var restored = (try cc.project_rule_bundle.loadVerifiedActive(
        allocator,
        rules_dir,
        project,
        config,
        null,
    )) orelse return error.MissingActiveBundle;
    defer restored.deinit();
    try std.testing.expectEqual(@as(u64, 1), restored.revision);
    try std.testing.expectEqualSlices(u8, &first.bundle_sha256, &restored.bundle_sha256);
}

const VanishingWrite = struct {
    path: [:0]const u8,
    calls: usize = 0,

    fn dispatch(
        raw: *const anyopaque,
        tool_ctx: *const cc.tool_context.ToolContext,
        _: []const u8,
        _: []const u8,
    ) anyerror!cc.tools.ToolDispatchOutcome {
        const self: *@This() = @ptrCast(@alignCast(@constCast(raw)));
        self.calls += 1;
        const bytes = "vanished";
        const fd = pfs.open(self.path.ptr, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .NOFOLLOW = true,
        }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return .{ .host_failed = null };
        defer _ = pfs.close(fd);
        if (pfs.write(fd, bytes) != bytes.len) return .{ .host_failed = null };
        const effect = cc.tools.tool_observation.fileMutation(self.path, .missing, bytes).file_mutation_v1;
        tool_ctx.effect_slot.?.recordFileMutation(self.path, effect);
        try pfs.unlinkPath(self.path.ptr);
        return .{ .ok = cc.tools.ToolResultBody.initInline(try tool_ctx.allocator.dupe(u8, "claimed-success")) };
    }
    fn metadata(_: *const anyopaque, _: []const u8) ?cc.tools.ToolMeta {
        // 与内置 Write 共名的自定义 executor:显式 .external,不冒充内置身份。
        return .{ .kind = .external, .category = .execute, .replay = .never, .prefetch_safe = false };
    }
    fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
        return null;
    }
    fn dispatcher(self: *@This()) cc.tools.ToolDispatcher {
        return .{
            .ctx = @ptrCast(self),
            .dispatchFn = dispatch,
            .metadataFn = metadata,
            .nameAtFn = nameAt,
        };
    }
};

fn syntheticActive(
    allocator: std.mem.Allocator,
    rule_count: usize,
    config: cc.project_harness_runtime.Config,
) !cc.project_rule_bundle.LoadedActive {
    return syntheticActiveForTool(allocator, rule_count, config, "Write");
}

fn syntheticActiveForTool(
    allocator: std.mem.Allocator,
    rule_count: usize,
    config: cc.project_harness_runtime.Config,
    target_tool: []const u8,
) !cc.project_rule_bundle.LoadedActive {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rules = try a.alloc(cc.project_rule_bundle.RuleEntry, rule_count);
    for (rules, 0..) |*rule, index| {
        var name_buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "batch-rule-{d}", .{index});
        const candidate = cc.tools.tool_observation.sha256Hex(name);
        rule.* = .{
            .candidate_id = try a.dupe(u8, &candidate),
            .rule_spec = cc.project_rule_spec.toWire(.{
                .target = .{ .tool = target_tool },
                .deny_target = false,
                .max_input_bytes = 8192,
                .max_agent_depth = 4,
                .authoritative_only = true,
                .effect_requirement = .none,
            }),
        };
    }
    return .{
        .arena = arena,
        .project_sha256 = .{'a'} ** 64,
        .bundle_sha256 = .{'b'} ** 64,
        .revision = 7,
        .kernel_sha256 = config.expected_sha256,
        .promotion_receipt_id = .{'c'} ** 64,
        .promotion_request_sha256 = .{'d'} ** 64,
        .promotion_verdict_sha256 = .{'e'} ** 64,
        .active_pointer_sha256 = .{'f'} ** 64,
        .rules = rules,
    };
}

fn syntheticOrderedRecoveryActive(
    allocator: std.mem.Allocator,
    recovery_first: bool,
    config: cc.project_harness_runtime.Config,
) !cc.project_rule_bundle.LoadedActive {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rules = try a.alloc(cc.project_rule_bundle.RuleEntry, 2);
    const generic_id = cc.tools.tool_observation.sha256Hex("generic-write-deny");
    const recovery_id = cc.tools.tool_observation.sha256Hex("existing-write-deny");
    const generic = cc.project_rule_bundle.RuleEntry{
        .candidate_id = try a.dupe(u8, &generic_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .tool = "Write" },
            .target_scope = .all,
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        }),
    };
    const recovery = cc.project_rule_bundle.RuleEntry{
        .candidate_id = try a.dupe(u8, &recovery_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .tool = "Write" },
            .target_scope = .existing_file,
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        }),
    };
    rules[0] = if (recovery_first) recovery else generic;
    rules[1] = if (recovery_first) generic else recovery;
    return .{
        .arena = arena,
        .project_sha256 = .{'a'} ** 64,
        .bundle_sha256 = .{'b'} ** 64,
        .revision = 7,
        .kernel_sha256 = config.expected_sha256,
        .promotion_receipt_id = .{'c'} ** 64,
        .promotion_request_sha256 = .{'d'} ** 64,
        .promotion_verdict_sha256 = .{'e'} ** 64,
        .active_pointer_sha256 = .{'f'} ** 64,
        .rules = rules,
    };
}

fn syntheticRecoveryWithEditAndBash(
    allocator: std.mem.Allocator,
    config: cc.project_harness_runtime.Config,
) !cc.project_rule_bundle.LoadedActive {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rules = try a.alloc(cc.project_rule_bundle.RuleEntry, 3);
    const source_id = cc.tools.tool_observation.sha256Hex("mixed-recovery-source");
    const edit_id = cc.tools.tool_observation.sha256Hex("mixed-recovery-edit");
    const bash_id = cc.tools.tool_observation.sha256Hex("mixed-recovery-bash");
    const source = cc.project_rule_bundle.RuleEntry{
        .candidate_id = try a.dupe(u8, &source_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .tool = "Write" },
            .target_scope = .existing_file,
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        }),
    };
    const edit = cc.project_rule_bundle.RuleEntry{
        .candidate_id = try a.dupe(u8, &edit_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .tool = "Edit" },
            .deny_target = false,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .file_mutation_v1_reobserved,
        }),
    };
    rules[0] = edit;
    rules[1] = .{
        .candidate_id = try a.dupe(u8, &bash_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .tool = "Bash" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        }),
    };
    // Deliberately place the source obligation after the Edit rule. Runtime
    // recovery ordering must still evaluate and record the source first.
    rules[2] = source;
    return .{
        .arena = arena,
        .project_sha256 = .{'a'} ** 64,
        .bundle_sha256 = .{'b'} ** 64,
        .revision = 7,
        .kernel_sha256 = config.expected_sha256,
        .promotion_receipt_id = .{'c'} ** 64,
        .promotion_request_sha256 = .{'d'} ** 64,
        .promotion_verdict_sha256 = .{'e'} ** 64,
        .active_pointer_sha256 = .{'f'} ** 64,
        .rules = rules,
    };
}

test "L2 multi-target recovery keeps obligations independent and journals one mixed checker batch" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const sid = cc.session_id.SessionId.fromSlice("abcdef0123456789abcdef01").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    errdefer journal.deinit();
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;

    const path_a = try std.fmt.allocPrint(allocator, "{s}/target-a.txt", .{root});
    defer allocator.free(path_a);
    const path_b = try std.fmt.allocPrint(allocator, "{s}/target-b.txt", .{root});
    defer allocator.free(path_b);
    try overwriteArtifact(allocator, path_a, "a-old\n");
    try overwriteArtifact(allocator, path_b, "b-old\n");

    const write_a = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"a-new\"}}",
        .{path_a},
    );
    defer allocator.free(write_a);
    const write_b = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"b-new\\n\"}}",
        .{path_b},
    );
    defer allocator.free(write_b);
    for ([_]struct { args: []const u8, id: []const u8 }{
        .{ .args = write_a, .id = "multi-target-a-write" },
        .{ .args = write_b, .id = "multi-target-b-write" },
    }) |attempt| {
        const result = try cc.tool_exec.executeOne(
            &ctx,
            "Write",
            attempt.args,
            attempt.id,
            allocator,
            .{ .bytes = [_]u8{'0'} ** 12 },
        );
        defer result.freeFileChanges(allocator);
        switch (result) {
            .done => |done| {
                defer if (done.content) |bytes| allocator.free(bytes);
                defer if (done.file_refs) |refs| {
                    for (refs) |*ref| ref.deinit(allocator);
                    allocator.free(refs);
                };
                try std.testing.expect(done.is_error);
            },
            else => return error.UnexpectedToolResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 2), runtime.exact_edit_obligations_len);

    const edit_a = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"a-old\\n\",\"new_string\":\"a-new\"}}",
        .{path_a},
    );
    defer allocator.free(edit_a);
    const recovered_a = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_a,
        "multi-target-a-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer recovered_a.freeFileChanges(allocator);
    switch (recovered_a) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);
    const a_after = try readArtifact(allocator, path_a);
    defer allocator.free(a_after);
    try std.testing.expectEqualStrings("a-new", a_after);
    const b_before = try readArtifact(allocator, path_b);
    defer allocator.free(b_before);
    try std.testing.expectEqualStrings("b-old\n", b_before);

    const edit_b = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"b-old\\n\",\"new_string\":\"b-new\\n\"}}",
        .{path_b},
    );
    defer allocator.free(edit_b);
    const recovered_b = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_b,
        "multi-target-b-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer recovered_b.freeFileChanges(allocator);
    switch (recovered_b) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 0), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
    const b_after = try readArtifact(allocator, path_b);
    defer allocator.free(b_after);
    try std.testing.expectEqualStrings("b-new\n", b_after);

    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();
    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();

    var recovery_pre: usize = 0;
    var ordinary_pre: usize = 0;
    var pre_sequence: ?u64 = null;
    var pre_call: ?[64]u8 = null;
    for (observed.formal_decisions) |decision| {
        if (!std.mem.eql(u8, decision.dispatch_id, "multi-target-a-edit") or
            decision.phase != .pre)
            continue;
        try std.testing.expectEqual(@as(u32, 1), decision.checker_batch_size);
        if (pre_sequence) |sequence|
            try std.testing.expectEqual(sequence, decision.sequence)
        else
            pre_sequence = decision.sequence;
        if (pre_call) |call|
            try std.testing.expectEqualSlices(
                u8,
                &call,
                &(decision.checker_call_sha256 orelse return error.MissingCheckerCall),
            )
        else
            pre_call = decision.checker_call_sha256 orelse return error.MissingCheckerCall;
        switch (decision.operation) {
            .recovery_pre_decision => recovery_pre += 1,
            .pre_decision => ordinary_pre += 1,
            else => return error.UnexpectedFormalOperation,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), recovery_pre);
    try std.testing.expectEqual(@as(usize, 0), ordinary_pre);

    var impact = try cc.rule_impact_stats.derive(allocator, &observed, .{});
    defer impact.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 6), impact.formal_decisions);
    try std.testing.expectEqual(@as(u64, 6), impact.physical_checker_calls);
    try std.testing.expectEqual(@as(u64, 2), impact.exact_edit_recovery_directions);
    try std.testing.expectEqual(@as(u64, 2), impact.exact_edit_recovery_pre_admits);
    try std.testing.expectEqual(@as(u64, 2), impact.exact_edit_recovery_post_admits);
}

test "L2 exact recovery obligation capacity fails closed before a new target" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();

    // RuntimeGate deliberately has a fixed, auditable bound. The first 32
    // distinct targets install obligations; target 33 must fail before any
    // tool dispatch rather than silently dropping a recovery commitment.
    for (0..33) |index| {
        const path = try std.fmt.allocPrint(
            allocator,
            "{s}/bounded-{d}.txt",
            .{ root, index },
        );
        defer allocator.free(path);
        try overwriteArtifact(allocator, path, "old\n");
        const args = try std.fmt.allocPrint(
            allocator,
            "{{\"file_path\":\"{s}\",\"content\":\"new-{d}\"}}",
            .{ path, index },
        );
        defer allocator.free(args);
        const result = try cc.tool_exec.executeOne(
            &ctx,
            "Write",
            args,
            "capacity-write",
            allocator,
            .{ .bytes = [_]u8{'0'} ** 12 },
        );
        defer result.freeFileChanges(allocator);
        if (index < 32) {
            switch (result) {
                .done => |done| {
                    defer if (done.content) |bytes| allocator.free(bytes);
                    defer if (done.file_refs) |refs| {
                        for (refs) |*ref| ref.deinit(allocator);
                        allocator.free(refs);
                    };
                    try std.testing.expect(done.is_error);
                },
                else => return error.UnexpectedToolResult,
            }
        } else {
            try std.testing.expect(result == .host_fatal);
        }
        const unchanged = try readArtifact(allocator, path);
        defer allocator.free(unchanged);
        try std.testing.expectEqualStrings("old\n", unchanged);
    }
    try std.testing.expectEqual(@as(usize, 32), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 multi-rule recovery follows the first blocking Lean verdict only" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/existing.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "preserved\n");
    const args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"replacement\\n\"}}",
        .{path},
    );
    defer allocator.free(args);

    for ([_]bool{ false, true }) |recovery_first| {
        var active = try syntheticOrderedRecoveryActive(allocator, recovery_first, config);
        defer active.deinit();
        var runtime = cc.project_rule_gate.RuntimeGate{
            .allocator = allocator,
            .active = &active,
            .config = config,
            .abort = null,
        };
        var ctx = cc.tool_context.ToolContext.simple(allocator);
        ctx.project_rule_gate = runtime.protocolGate();
        const result = try cc.tool_exec.executeOne(
            &ctx,
            "Write",
            args,
            if (recovery_first) "recovery-first" else "generic-first",
            allocator,
            .{ .bytes = [_]u8{'0'} ** 12 },
        );
        defer result.freeFileChanges(allocator);
        switch (result) {
            .done => |done| {
                defer if (done.content) |bytes| allocator.free(bytes);
                defer if (done.file_refs) |refs| {
                    for (refs) |*ref| ref.deinit(allocator);
                    allocator.free(refs);
                };
                try std.testing.expect(done.is_error);
                var parsed = try std.json.parseFromSlice(
                    std.json.Value,
                    allocator,
                    done.content orelse return error.MissingToolError,
                    .{},
                );
                defer parsed.deinit();
                const envelope = parsed.value.object.get("error") orelse
                    return error.MissingErrorEnvelope;
                try std.testing.expectEqual(
                    recovery_first,
                    envelope.object.get("recovery") != null,
                );
            },
            else => return error.UnexpectedToolResult,
        }
        const preserved = try readArtifact(allocator, path);
        defer allocator.free(preserved);
        try std.testing.expectEqualStrings("preserved\n", preserved);
    }
}

fn runBatchRuntimeFixture(rule_count: usize) !void {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);

    var active = try syntheticActiveForTool(allocator, rule_count, config, "Read");
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const sid = cc.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var probe = Probe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;
    const dispatch_id = try std.fmt.allocPrint(allocator, "batch-runtime-{d}", .{rule_count});
    defer allocator.free(dispatch_id);
    const started = cc.util_time.nowNs();
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Read",
        "{}",
        dispatch_id,
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    const elapsed = cc.util_time.nowNs() - started;
    switch (result) {
        .done => |done| {
            if (done.content) |bytes| allocator.free(bytes);
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(rule_count * 2, observed.formal_decisions.len);
    var pre_call: ?[64]u8 = null;
    var post_call: ?[64]u8 = null;
    var pre_count: usize = 0;
    var post_count: usize = 0;
    var pre_elapsed: u64 = 0;
    var post_elapsed: u64 = 0;
    for (observed.formal_decisions) |formal| {
        try std.testing.expectEqual(cc.tools.tool_observation.FormalResult.admit, formal.result);
        try std.testing.expectEqual(@as(u32, @intCast(rule_count)), formal.checker_batch_size);
        const call = formal.checker_call_sha256 orelse return error.MissingCheckerCallIdentity;
        switch (formal.phase) {
            .pre => {
                pre_count += 1;
                if (pre_call) |expected| {
                    try std.testing.expectEqualSlices(u8, &expected, &call);
                    try std.testing.expectEqual(pre_elapsed, formal.checker_elapsed_ns);
                } else {
                    pre_call = call;
                    pre_elapsed = formal.checker_elapsed_ns;
                }
            },
            .post => {
                post_count += 1;
                if (post_call) |expected| {
                    try std.testing.expectEqualSlices(u8, &expected, &call);
                    try std.testing.expectEqual(post_elapsed, formal.checker_elapsed_ns);
                } else {
                    post_call = call;
                    post_elapsed = formal.checker_elapsed_ns;
                }
            },
        }
    }
    try std.testing.expectEqual(rule_count, pre_count);
    try std.testing.expectEqual(rule_count, post_count);
    try std.testing.expect(!std.mem.eql(u8, &(pre_call orelse unreachable), &(post_call orelse unreachable)));
    // Wall time is reported, never asserted (see the 64-rule test).
    if (std.c.getenv("METACODES_BENCH_REPORT") != null) {
        std.debug.print("batch-runtime-metric rules={d} execute_ms={d:.3} checker_ms={d:.3}\n", .{
            rule_count,
            @as(f64, @floatFromInt(@max(elapsed, 0))) / std.time.ns_per_ms,
            @as(f64, @floatFromInt(pre_elapsed + post_elapsed)) / std.time.ns_per_ms,
        });
    }
}

test "L2 project rule batch runtime uses two checker calls for 1 rule" {
    try runBatchRuntimeFixture(1);
}

test "L2 project rule batch runtime uses two checker calls for 4 rules" {
    try runBatchRuntimeFixture(4);
}

test "L2 target mismatch skips checker while retaining auditable dispatch filters" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);
    const checker_path = try std.fmt.allocPrint(allocator, "{s}/must-not-run", .{root});
    defer allocator.free(checker_path);
    const marker_path = try std.fmt.allocPrint(allocator, "{s}/checker-ran", .{root});
    defer allocator.free(marker_path);
    const checker_script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\nprintf ran > '{s}'\nexit 91\n",
        .{marker_path},
    );
    defer allocator.free(checker_script);
    try overwriteArtifact(allocator, checker_path, checker_script);
    const checker_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_z);
    if (pfs.chmod(checker_z.ptr, 0o700) != 0) return error.SkipZigTest;
    const config = cc.project_harness_runtime.Config{
        .checker_path = checker_path,
        .expected_sha256 = cc.tools.tool_observation.sha256Hex(checker_script),
    };
    var active = try syntheticActive(allocator, 2, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const sid = cc.session_id.SessionId.fromSlice("2123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var probe = Probe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;

    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Read",
        "{}",
        "zero-match-no-checker",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    const marker_z = try allocator.dupeZ(u8, marker_path);
    defer allocator.free(marker_z);
    const marker_fd = pfs.open(marker_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true }, 0);
    if (marker_fd >= 0) {
        _ = pfs.close(marker_fd);
        return error.CheckerUnexpectedlyRan;
    }
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 0), observed.formal_decisions.len);
    try std.testing.expectEqual(@as(usize, 2), observed.rule_filters.len);
    for (observed.rule_filters) |filter| {
        try std.testing.expectEqual(@as(u32, 2), filter.active_rule_count);
        try std.testing.expectEqual(@as(u32, 0), filter.checker_rule_count);
        try std.testing.expectEqual(@as(u32, 2), filter.statically_pruned_rule_count);
    }
}

test "L2 exact recovery retains source and Edit rules while pruning unrelated tools" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);
    const path = try std.fmt.allocPrint(allocator, "{s}/mixed-rules.txt", .{root});
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");

    var active = try syntheticRecoveryWithEditAndBash(allocator, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .auto_exact_edit_recovery = true,
    };
    const sid = cc.session_id.SessionId.fromSlice("3123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var read_state = cc.core_read_state.ReadState.init(allocator);
    defer read_state.deinit();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.read_state = &read_state;
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;
    const write_args = try std.json.Stringify.valueAlloc(allocator, .{
        .file_path = path,
        .content = "after\n",
    }, .{});
    defer allocator.free(write_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "mixed-recovery",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 3), observed.rule_filters.len);
    try std.testing.expectEqual(
        cc.tools.tool_observation.RuleFilterOperation.ordinary,
        observed.rule_filters[0].operation,
    );
    try std.testing.expectEqual(@as(u32, 1), observed.rule_filters[0].checker_rule_count);
    try std.testing.expectEqual(
        @as(u32, 2),
        observed.rule_filters[0].statically_pruned_rule_count,
    );
    for (observed.rule_filters[1..]) |filter| {
        try std.testing.expectEqual(
            cc.tools.tool_observation.RuleFilterOperation.exact_edit_recovery,
            filter.operation,
        );
        try std.testing.expectEqual(@as(u32, 3), filter.active_rule_count);
        try std.testing.expectEqual(@as(u32, 2), filter.checker_rule_count);
        try std.testing.expectEqual(@as(u32, 1), filter.statically_pruned_rule_count);
    }
    try std.testing.expectEqual(@as(usize, 5), observed.formal_decisions.len);
    const after = try readArtifact(allocator, path);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("after\n", after);
}

test "L2 repeated identical signals retain distinct physical checker calls" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);

    var active = try syntheticActiveForTool(allocator, 1, config, "Read");
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const sid = cc.session_id.SessionId.fromSlice("1123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var probe = Probe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;

    for ([_][]const u8{ "same-signal-a", "same-signal-b" }) |dispatch_id| {
        const result = try cc.tool_exec.executeOne(
            &ctx,
            "Read",
            "{}",
            dispatch_id,
            allocator,
            .{ .bytes = [_]u8{'0'} ** 12 },
        );
        defer result.freeFileChanges(allocator);
        switch (result) {
            .done => |done| {
                if (done.content) |bytes| allocator.free(bytes);
                try std.testing.expect(!done.is_error);
            },
            else => return error.UnexpectedToolResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try journal.finishRun("end_turn");
    const binding = try journal.runBinding();
    journal.deinit();

    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 4), observed.formal_decisions.len);

    var calls = std.AutoHashMap([64]u8, void).init(allocator);
    defer calls.deinit();
    var pre_request: ?[64]u8 = null;
    var post_request: ?[64]u8 = null;
    for (observed.formal_decisions) |formal| {
        const call = formal.checker_call_sha256 orelse
            return error.MissingCheckerCallIdentity;
        const entry = try calls.getOrPut(call);
        try std.testing.expect(!entry.found_existing);
        switch (formal.phase) {
            .pre => {
                if (pre_request) |expected|
                    try std.testing.expectEqualSlices(u8, &expected, &formal.request_sha256)
                else
                    pre_request = formal.request_sha256;
            },
            .post => {
                if (post_request) |expected|
                    try std.testing.expectEqualSlices(u8, &expected, &formal.request_sha256)
                else
                    post_request = formal.request_sha256;
            },
        }
    }
    try std.testing.expectEqual(@as(u32, 4), calls.count());
    try std.testing.expect(!std.mem.eql(
        u8,
        &(pre_request orelse unreachable),
        &(post_request orelse unreachable),
    ));
}

test "L2 project rule batch runtime uses two checker calls for 16 rules" {
    try runBatchRuntimeFixture(16);
}

test "L2 project rule batch runtime uses two checker calls for 64 rules" {
    // The fixture proves the two calls from the journal, not the clock: every
    // decision must carry checker_batch_size == 64 and share its phase's one
    // checker call identity. A gate back on one kernel process per rule
    // records batch size 1 and per-request identities and fails there on any
    // machine. A wall-clock ceiling measured something else: the runtime
    // hashes the whole kernel before each spawn, which in this Debug test
    // binary is ~0.55 s per call on Linux against ~10 ms for the two checker
    // runs, whatever the rule count.
    try runBatchRuntimeFixture(64);
}

test "L2 malformed Lean batch verdict fails before the real dispatcher" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);
    const checker_path = try std.fmt.allocPrint(allocator, "{s}/partial-batch-checker", .{root});
    defer allocator.free(checker_path);
    const checker_script =
        "#!/bin/sh\n" ++
        "printf '%s\\n' '{\"schema_version\":\"metacodes-project-harness-batch-verdict-v3\",\"checker_version\":\"metacodes-project-harness-kernel-v3\",\"verdicts\":[]}'\n";
    try overwriteArtifact(allocator, checker_path, checker_script);
    const checker_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_z);
    if (pfs.chmod(checker_z.ptr, 0o700) != 0) return error.SkipZigTest;
    const config = cc.project_harness_runtime.Config{
        .checker_path = checker_path,
        .expected_sha256 = cc.tools.tool_observation.sha256Hex(checker_script),
    };
    var active = try syntheticActiveForTool(allocator, 4, config, "Read");
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const sid = cc.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var probe = Probe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Read",
        "{}",
        "malformed-batch",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    try std.testing.expect(result == .host_fatal);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try journal.finishRun("HostToolFatal");
    const binding = try journal.runBinding();
    journal.deinit();
    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 0), observed.dispatches.len);
    try std.testing.expectEqual(@as(usize, 1), observed.formal_decisions.len);
    try std.testing.expectEqual(
        cc.tools.tool_observation.FormalResult.fault,
        observed.formal_decisions[0].result,
    );
    try std.testing.expectEqualStrings(
        "verdict_binding_mismatch",
        observed.formal_decisions[0].checker_failure orelse return error.MissingCheckerFailure,
    );
    var impact = try cc.rule_impact_stats.derive(allocator, &observed, .{});
    defer impact.deinit(allocator);
    try std.testing.expectEqual(@as(u64, 0), impact.enforced_pre_blocks_before_dispatch);
    try std.testing.expectEqual(@as(u64, 1), impact.enforced_pre_faults_before_dispatch);
    try std.testing.expectEqual(@as(u64, 1), impact.formal_faults);
    try std.testing.expectEqual(@as(u64, 0), impact.authoritative_dispatches);
}

test "L2 exact recovery checker fault fails closed before Edit side effects" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const real_kernel = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const checker_path = try std.fmt.allocPrint(
        allocator,
        "{s}/recovery-fault-checker",
        .{root},
    );
    defer allocator.free(checker_path);
    const checker_script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\ninput=$(cat)\ncase \"$input\" in\n" ++
            "  *recovery_pre_decision*) printf '%s\\n' '{{\"schema_version\":\"metacodes-project-harness-batch-verdict-v3\",\"checker_version\":\"metacodes-project-harness-kernel-v3\",\"verdicts\":[]}}' ;;\n" ++
            "  *) printf '%s' \"$input\" | \"{s}\" \"$@\" ;;\nesac\n",
        .{real_kernel.checker_path},
    );
    defer allocator.free(checker_script);
    try overwriteArtifact(allocator, checker_path, checker_script);
    const checker_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_z);
    if (pfs.chmod(checker_z.ptr, 0o700) != 0) return error.SkipZigTest;
    const config = cc.project_harness_runtime.Config{
        .checker_path = checker_path,
        .expected_sha256 = cc.tools.tool_observation.sha256Hex(checker_script),
    };
    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    const path = try std.fmt.allocPrint(allocator, "{s}/target.txt", .{root});
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "before\n");
    const write_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"after\"}}",
        .{path},
    );
    defer allocator.free(write_args);
    const blocked = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        write_args,
        "fault-source-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer blocked.freeFileChanges(allocator);
    switch (blocked) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);
    const edit_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"old_string\":\"before\\n\",\"new_string\":\"after\"}}",
        .{path},
    );
    defer allocator.free(edit_args);
    const rejected = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "faulted-exact-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer rejected.freeFileChanges(allocator);
    try std.testing.expect(rejected == .host_fatal);
    const unchanged = try readArtifact(allocator, path);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings("before\n", unchanged);
    try std.testing.expectEqual(@as(usize, 1), runtime.exact_edit_obligations_len);
    try std.testing.expectEqual(@as(usize, 0), runtime.inflight_exact_edits_len);
}

test "L2 same-cardinality batch binding drift has no durable verdict and no dispatch" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const real_kernel = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    try cc.util_fs.mkdirParents(evidence_dir);
    const checker_path = try std.fmt.allocPrint(allocator, "{s}/binding-drift-checker", .{root});
    defer allocator.free(checker_path);
    const checker_script = try std.fmt.allocPrint(
        allocator,
        "#!/bin/sh\n\"{s}\" \"$@\" | sed 's/\"candidate_id\":\"[0-9a-f]*\"/\"candidate_id\":\"{s}\"/'\n",
        .{ real_kernel.checker_path, &([_]u8{'f'} ** 64) },
    );
    defer allocator.free(checker_script);
    try overwriteArtifact(allocator, checker_path, checker_script);
    const checker_z = try allocator.dupeZ(u8, checker_path);
    defer allocator.free(checker_z);
    if (pfs.chmod(checker_z.ptr, 0o700) != 0) return error.SkipZigTest;
    const config = cc.project_harness_runtime.Config{
        .checker_path = checker_path,
        .expected_sha256 = cc.tools.tool_observation.sha256Hex(checker_script),
    };
    var active = try syntheticActiveForTool(allocator, 4, config, "Read");
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const sid = cc.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = sink;
    var probe = Probe{};
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_dispatcher = probe.dispatcher();
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = sink;
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Read",
        "{}",
        "binding-drift-batch",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    try std.testing.expect(result == .host_fatal);
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    try journal.finishRun("HostToolFatal");
    const binding = try journal.runBinding();
    journal.deinit();
    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 1), observed.formal_decisions.len);
    const formal = observed.formal_decisions[0];
    try std.testing.expectEqual(cc.tools.tool_observation.FormalResult.fault, formal.result);
    try std.testing.expectEqual(@as(?[64]u8, null), formal.checker_verdict_sha256);
    try std.testing.expectEqualStrings(
        "verdict_binding_mismatch",
        formal.checker_failure orelse return error.MissingCheckerFailure,
    );
}

test "L2 active project-rules bundle ignores legacy kernel env vars" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const paths = @import("platform").paths;
    const saved_legacy = try paths.envOwnedZ(allocator, "METACODES_PROJECT_KERNEL_PATH");
    defer {
        defer if (saved_legacy) |v| allocator.free(v);
        paths.setEnvUtf8("METACODES_PROJECT_KERNEL_PATH", saved_legacy) catch {};
    }
    try paths.setEnvUtf8("METACODES_PROJECT_KERNEL_PATH", "/tmp/old-project");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]);
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const session_dir = try std.fmt.allocPrint(allocator, "{s}/session", .{root});
    defer allocator.free(session_dir);
    try cc.util_fs.mkdirParents(session_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    _ = try promoteFixture(
        allocator,
        evidence_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    const checker_path_z = try allocator.dupeZ(u8, config.checker_path);
    defer allocator.free(checker_path_z);
    const checker_hash_z = try allocator.dupeZ(u8, &config.expected_sha256);
    defer allocator.free(checker_hash_z);
    try paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", checker_path_z);
    defer paths.setEnvUtf8("METACODES_LEAN_KERNEL_PATH", null) catch {};
    try paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", checker_hash_z);
    defer paths.setEnvUtf8("METACODES_LEAN_KERNEL_SHA256", null) catch {};
    const sid = cc.session_id.SessionId.fromSlice("0123456789abcdef01234567").?;
    const control = try cc.project_rule_activation.RunControl.initWithOptions(allocator, session_dir, sid, .{ .project_root = root, .abandoned_run = .record_abandoned, .abort = null, .report = null });
    defer control.deinit();
    try control.finishRun("end_turn");
}

test "L2 promoted Lean post rule admits matched Write and poisons unavailable reobservation" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    const promoted = try promoteFixture(
        allocator,
        evidence_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .deny_target = false,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .file_mutation_v1_reobserved,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := false, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .fileMutationV1Reobserved }; theorem spec_valid : valid spec = true := by rfl",
    );
    try std.testing.expectEqual(@as(u64, 1), promoted.revision);
    var active = (try cc.project_rule_bundle.loadVerifiedActive(
        allocator,
        rules_dir,
        project,
        config,
        null,
    )) orelse return error.MissingActiveBundle;
    defer active.deinit();
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
    };
    const runtime_sid = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    var runtime_journal = try cc.tool_observation_journal.Journal.init(evidence_dir, runtime_sid);
    const runtime_sink = runtime_journal.sink();
    runtime.evidence_dir = evidence_dir;
    runtime.observation_sink = runtime_sink;

    const matched_path = try std.fmt.allocPrintSentinel(allocator, "{s}/matched.txt", .{root}, 0);
    defer allocator.free(matched_path);
    const matched_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"grounded\"}}",
        .{matched_path},
    );
    defer allocator.free(matched_args);
    var matched_ctx = cc.tool_context.ToolContext.simple(allocator);
    matched_ctx.project_rule_gate = runtime.protocolGate();
    matched_ctx.tool_observer = runtime_sink;
    const matched = try cc.tool_exec.executeOne(
        &matched_ctx,
        "Write",
        matched_args,
        "matched-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer matched.freeFileChanges(allocator);
    switch (matched) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    try std.testing.expect(pfs.exists(matched_path.ptr));

    const vanished_path = try std.fmt.allocPrintSentinel(allocator, "{s}/vanished.txt", .{root}, 0);
    defer allocator.free(vanished_path);
    var vanishing = VanishingWrite{ .path = vanished_path };
    var vanished_ctx = cc.tool_context.ToolContext.simple(allocator);
    vanished_ctx.tool_dispatcher = vanishing.dispatcher();
    vanished_ctx.project_rule_gate = runtime.protocolGate();
    vanished_ctx.tool_observer = runtime_sink;
    const vanished = try cc.tool_exec.executeOne(
        &vanished_ctx,
        "Write",
        "{}",
        "vanished-write",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer vanished.freeFileChanges(allocator);
    try std.testing.expect(vanished == .host_fatal);
    try std.testing.expectEqual(@as(usize, 1), vanishing.calls);
    try std.testing.expect(!pfs.exists(vanished_path.ptr));
    try runtime_journal.finishRun("HostToolFatal");
    const runtime_binding = try runtime_journal.runBinding();
    runtime_journal.deinit();

    var observed = try cc.tool_observation_journal.loadRunDispatches(
        allocator,
        evidence_dir,
        runtime_binding,
    );
    defer observed.deinit();
    try std.testing.expectEqual(@as(usize, 2), observed.dispatches.len);
    try std.testing.expectEqual(@as(usize, 4), observed.formal_decisions.len);
    var matched_count: usize = 0;
    var unavailable_count: usize = 0;
    for (observed.dispatches) |dispatch| {
        if (dispatch.effect) |effect| switch (effect) {
            .file_mutation_v1 => {},
            .file_mutation_v2 => |value| switch (value.reobservation.state) {
                .matched => matched_count += 1,
                .unavailable => unavailable_count += 1,
                .mismatched => {},
            },
        };
    }
    try std.testing.expectEqual(@as(usize, 1), matched_count);
    try std.testing.expectEqual(@as(usize, 1), unavailable_count);
    var blocked_verdict: ?[64]u8 = null;
    var blocked_batch_verdict: ?[64]u8 = null;
    for (observed.formal_decisions) |formal| {
        if (formal.phase == .post and formal.result == .block) {
            blocked_verdict = formal.verdict_sha256;
            blocked_batch_verdict = formal.checker_verdict_sha256;
        }
    }
    const verdict_sha256 = blocked_verdict orelse return error.MissingBlockedPostVerdict;
    const batch_verdict_sha256 = blocked_batch_verdict orelse return error.MissingBlockedBatchVerdict;
    const verdict_payload = try cc.project_rule_gate.readRuntimeBatchVerdict(
        allocator,
        evidence_dir,
        batch_verdict_sha256,
    );
    defer allocator.free(verdict_payload);
    try std.testing.expect(std.mem.indexOf(u8, verdict_payload, "\"decision\":\"block\"") != null);
    const verdict_path = try std.fmt.allocPrint(
        allocator,
        "{s}/{s}{s}.json",
        .{ evidence_dir, cc.project_rule_gate.RUNTIME_BATCH_VERDICT_PREFIX, batch_verdict_sha256[0..] },
    );
    defer allocator.free(verdict_path);
    try overwriteArtifact(allocator, verdict_path, "{}");
    try std.testing.expectError(
        error.InvalidRuntimeVerdict,
        cc.project_rule_gate.readRuntimeBatchVerdict(allocator, evidence_dir, batch_verdict_sha256),
    );
    try overwriteArtifact(allocator, verdict_path, verdict_payload);
    const individual_verdict_payload = try cc.project_harness_runtime.extractBatchVerdict(
        allocator,
        verdict_payload,
        verdict_sha256,
    );
    defer allocator.free(individual_verdict_payload);
    var wrong_project = project;
    wrong_project[0] = if (wrong_project[0] == '0') '1' else '0';
    try std.testing.expectError(
        error.ProjectIdentityMismatch,
        cc.rule_source_receipt.persistRuntimeCounterexample(evidence_dir, .{
            .project_sha256 = wrong_project,
            .issuer_sha256 = .{'8'} ** 64,
            .observation = runtime_binding,
            .checker_sha256 = config.expected_sha256,
            .verdict_payload = individual_verdict_payload,
        }),
    );
    const source = try cc.rule_source_receipt.persistRuntimeCounterexample(evidence_dir, .{
        .project_sha256 = project,
        .issuer_sha256 = .{'8'} ** 64,
        .observation = runtime_binding,
        .checker_sha256 = config.expected_sha256,
        .verdict_payload = individual_verdict_payload,
    });
    const next = try cc.rule_candidate.persist(evidence_dir, .{
        .project_sha256 = project,
        .proposer_sha256 = .{'9'} ** 64,
        .invariant = "A successful Write must retain a matched host re-observation.",
        .rule_spec = .{
            .target = .{ .tool = "Write" },
            .deny_target = false,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .file_mutation_v1_reobserved,
        },
        .lean_source = "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := false, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .fileMutationV1Reobserved }; theorem spec_valid : valid spec = true := by rfl",
        .source = .{ .runtime_counterexample = .{
            .receipt_id = source.receipt_id,
            .observation = runtime_binding,
            .verdict_sha256 = verdict_sha256,
        } },
    });
    var next_loaded = try cc.rule_candidate.load(allocator, evidence_dir, next.candidate_id);
    defer next_loaded.deinit();
    try std.testing.expectEqual(cc.rule_candidate.SourceKind.runtime_counterexample, next_loaded.source_kind);
}

/// Records only the coverage-gap signal so the assertion cannot be satisfied
/// by some other event happening to fire.
const CoverageGapSink = struct {
    gaps: usize = 0,
    last_tool: [32]u8 = [_]u8{0} ** 32,
    last_tool_len: usize = 0,
    last_effect_class: [64]u8 = [_]u8{0} ** 64,
    last_effect_class_len: usize = 0,
    last_active_rule_count: u32 = 0,
    last_matching_rule_count: u32 = 1,

    fn emit(raw: *anyopaque, event: cc.tools.tool_observation.Event) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .rule_coverage_gap => |gap| {
                self.gaps += 1;
                self.last_tool_len = @min(gap.tool.len, self.last_tool.len);
                @memcpy(self.last_tool[0..self.last_tool_len], gap.tool[0..self.last_tool_len]);
                self.last_effect_class_len = @min(gap.effect_class.len, self.last_effect_class.len);
                @memcpy(
                    self.last_effect_class[0..self.last_effect_class_len],
                    gap.effect_class[0..self.last_effect_class_len],
                );
                self.last_active_rule_count = gap.active_rule_count;
                self.last_matching_rule_count = gap.matching_rule_count;
            },
            else => {},
        }
        return true;
    }

    fn sink(self: *@This()) cc.tools.tool_observation.Sink {
        return .{ .ctx = @ptrCast(self), .emitFn = emit };
    }

    fn tool(self: *const @This()) []const u8 {
        return self.last_tool[0..self.last_tool_len];
    }

    fn effectClass(self: *const @This()) []const u8 {
        return self.last_effect_class[0..self.last_effect_class_len];
    }
};

test "L2 an Edit that rewrites an existing file under Write-only rules reports a coverage gap" {
    // This is the block-2 failure shape, made observable. Active rules target
    // Write; the model instead rewrites the same existing file with Edit. The
    // rule plane admits (nothing claims Edit) — correct — but the governed
    // effect still happened with zero coverage, and that must be reported
    // rather than reconstructed from transcripts afterwards.
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/coverage-gap-target.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "original-bytes\n");

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var evidence_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const evidence_dir = try std.fmt.bufPrint(
        &evidence_buffer,
        "{s}/evidence",
        .{root_buffer[0..root_len]},
    );
    try std.Io.Dir.createDirAbsolute(std.testing.io, evidence_dir, .default_dir);
    var gap_sink = CoverageGapSink{};
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .evidence_dir = evidence_dir,
        .observation_sink = gap_sink.sink(),
    };
    var read_state = cc.core_read_state.ReadState.init(allocator);
    defer read_state.deinit();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.read_state = &read_state;
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = gap_sink.sink();
    // Ordinary Edit requires a prior model-visible Read; seed that fact.
    const seed_stat = try cc.core_read_state.statPath(path);
    try read_state.record(path, seed_stat.mtime_ns, seed_stat.size);

    const edit_args = try std.json.Stringify.valueAlloc(allocator, .{
        .file_path = path,
        .old_string = "original-bytes",
        .new_string = "replacement-bytes",
    }, .{});
    defer allocator.free(edit_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "coverage-gap-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            // The verdict must be untouched: instrumentation never enforces.
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }

    try std.testing.expectEqual(@as(usize, 1), gap_sink.gaps);
    try std.testing.expectEqualStrings("Edit", gap_sink.tool());
    try std.testing.expectEqualStrings("existing_file_rewritten", gap_sink.effectClass());
    try std.testing.expectEqual(@as(u32, 2), gap_sink.last_active_rule_count);
    try std.testing.expectEqual(@as(u32, 0), gap_sink.last_matching_rule_count);
}

test "L2 a covered dispatch and a harmless uncovered dispatch report no coverage gap" {
    // Negative side: the signal must not fire merely because a tool is
    // uncovered. Creating a new file is not the governed effect class, and a
    // Write is covered by the active rules, so neither may report a gap.
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const fresh_path = try std.fmt.allocPrint(
        allocator,
        "{s}/coverage-gap-fresh.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(fresh_path);

    var active = try syntheticOrderedRecoveryActive(allocator, true, config);
    defer active.deinit();
    var evidence_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const evidence_dir = try std.fmt.bufPrint(
        &evidence_buffer,
        "{s}/evidence",
        .{root_buffer[0..root_len]},
    );
    try std.Io.Dir.createDirAbsolute(std.testing.io, evidence_dir, .default_dir);
    var gap_sink = CoverageGapSink{};
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .evidence_dir = evidence_dir,
        .observation_sink = gap_sink.sink(),
    };
    var read_state = cc.core_read_state.ReadState.init(allocator);
    defer read_state.deinit();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.read_state = &read_state;
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = gap_sink.sink();

    // Edit that creates nothing pre-existing cannot happen, so exercise the
    // uncovered-but-harmless path with an Edit whose target is absent: the
    // dispatch fails and no governed effect is produced.
    const missing_args = try std.json.Stringify.valueAlloc(allocator, .{
        .file_path = fresh_path,
        .old_string = "nothing",
        .new_string = "something",
    }, .{});
    defer allocator.free(missing_args);
    const missing = cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        missing_args,
        "coverage-gap-missing",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    ) catch |err| blk: {
        try std.testing.expect(err == error.FileNotFound or err == error.NotRead);
        break :blk cc.tool_exec.OneResult{ .host_fatal = .{} };
    };
    defer missing.freeFileChanges(allocator);
    switch (missing) {
        .done => |done| {
            if (done.content) |bytes| allocator.free(bytes);
            if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            }
        },
        else => {},
    }
    try std.testing.expectEqual(@as(usize, 0), gap_sink.gaps);
}

/// Counts checker consultations so pruning semantics are directly observable.
const EffectClassRoutingSink = struct {
    formal_batches: usize = 0,
    rule_filters: usize = 0,
    last_checker_rule_count: u32 = 0,
    gaps: usize = 0,

    fn emit(raw: *anyopaque, event: cc.tools.tool_observation.Event) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .formal_decision_batch => self.formal_batches += 1,
            .rule_filter => |filter| {
                self.rule_filters += 1;
                self.last_checker_rule_count = filter.checker_rule_count;
            },
            .rule_coverage_gap => self.gaps += 1,
            else => {},
        }
        return true;
    }

    fn sink(self: *@This()) cc.tools.tool_observation.Sink {
        return .{ .ctx = @ptrCast(self), .emitFn = emit };
    }
};

fn syntheticEffectClassActive(
    allocator: std.mem.Allocator,
    config: cc.project_harness_runtime.Config,
) !cc.project_rule_bundle.LoadedActive {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const rules = try a.alloc(cc.project_rule_bundle.RuleEntry, 1);
    const rule_id = cc.tools.tool_observation.sha256Hex("effect-class-verify");
    rules[0] = .{
        .candidate_id = try a.dupe(u8, &rule_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .effect_class = .existing_file_rewrite },
            .deny_target = false,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .file_mutation_v1_reobserved,
        }),
    };
    return .{
        .arena = arena,
        .project_sha256 = .{'a'} ** 64,
        .bundle_sha256 = .{'b'} ** 64,
        .revision = 9,
        .kernel_sha256 = config.expected_sha256,
        .promotion_receipt_id = .{'c'} ** 64,
        .promotion_request_sha256 = .{'d'} ** 64,
        .promotion_verdict_sha256 = .{'e'} ** 64,
        .active_pointer_sha256 = .{'f'} ** 64,
        .rules = rules,
    };
}

test "L2 effect-class rule reaches the checker for Edit and is pruned for Bash" {
    // The block-2 bypass, closed: under tool targeting an Edit rewriting an
    // existing file never consulted the checker (all rules pruned).  An
    // effect-class rule must route that same Edit INTO the checker — and must
    // still statically prune tools outside the mutating roster (Bash), so the
    // pruning fast path keeps its proof-backed semantics.
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/effect-class-target.txt",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);
    try overwriteArtifact(allocator, path, "effect-original\n");

    var active = try syntheticEffectClassActive(allocator, config);
    defer active.deinit();
    var evidence_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const evidence_dir = try std.fmt.bufPrint(
        &evidence_buffer,
        "{s}/evidence",
        .{root_buffer[0..root_len]},
    );
    try std.Io.Dir.createDirAbsolute(std.testing.io, evidence_dir, .default_dir);
    var routing = EffectClassRoutingSink{};
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .evidence_dir = evidence_dir,
        .observation_sink = routing.sink(),
    };
    var read_state = cc.core_read_state.ReadState.init(allocator);
    defer read_state.deinit();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.read_state = &read_state;
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = routing.sink();
    const seed_stat = try cc.core_read_state.statPath(path);
    try read_state.record(path, seed_stat.mtime_ns, seed_stat.size);

    const edit_args = try std.json.Stringify.valueAlloc(allocator, .{
        .file_path = path,
        .old_string = "effect-original",
        .new_string = "effect-replaced",
    }, .{});
    defer allocator.free(edit_args);
    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Edit",
        edit_args,
        "effect-class-edit",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            // A verify-only rule admits a real, reobserved Edit.
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    // The checker was consulted (pre and post), never statically pruned.
    try std.testing.expect(routing.formal_batches >= 2);
    // The Edit no longer produces a coverage gap: the effect class covers it.
    try std.testing.expectEqual(@as(usize, 0), routing.gaps);

    const before_batches = routing.formal_batches;
    const bash_args = try std.json.Stringify.valueAlloc(allocator, .{
        .command = "true",
    }, .{});
    defer allocator.free(bash_args);
    const bash_result = try cc.tool_exec.executeOne(
        &ctx,
        "Bash",
        bash_args,
        "effect-class-bash",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer bash_result.freeFileChanges(allocator);
    switch (bash_result) {
        .done => |done| {
            if (done.content) |bytes| allocator.free(bytes);
            if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            }
        },
        else => return error.UnexpectedToolResult,
    }
    // Bash is outside the mutating roster: statically pruned, zero checker calls.
    try std.testing.expectEqual(before_batches, routing.formal_batches);
    try std.testing.expectEqual(@as(u32, 0), routing.last_checker_rule_count);
}

const BoundsOverflowSink = struct {
    overflows: usize = 0,
    last_input_bytes: u64 = 0,
    last_max_input_bytes: u64 = 0,
    blocks: usize = 0,

    fn emit(raw: *anyopaque, event: cc.tools.tool_observation.Event) bool {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .rule_bounds_overflow => |overflow| {
                self.overflows += 1;
                self.last_input_bytes = overflow.input_bytes;
                self.last_max_input_bytes = overflow.max_input_bytes;
            },
            .formal_decision_batch => |batch| {
                for (batch.decisions) |decision| {
                    if (decision.result == .block) self.blocks += 1;
                }
            },
            else => {},
        }
        return true;
    }

    fn sink(self: *@This()) cc.tools.tool_observation.Sink {
        return .{ .ctx = @ptrCast(self), .emitFn = emit };
    }
};

test "L2 verify-only rule admits an oversized new-file Write and reports the overflow" {
    // The doubly-reproduced WorkBuddy false intervention, end to end: a
    // deliverable larger than the rule's authored envelope, written to a
    // missing path, under the exact static-bundle rule shape.  The dispatch
    // must run; the envelope overflow must surface as an observation with
    // the real numbers; nothing may block.
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/oversized-deliverable.json",
        .{root_buffer[0..root_len]},
    );
    defer allocator.free(path);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rules = try a.alloc(cc.project_rule_bundle.RuleEntry, 1);
    const rule_id = cc.tools.tool_observation.sha256Hex("static-write-verify");
    rules[0] = .{
        .candidate_id = try a.dupe(u8, &rule_id),
        .rule_spec = cc.project_rule_spec.toWire(.{
            .target = .{ .tool = "Write" },
            .deny_target = false,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .file_mutation_v1_reobserved,
        }),
    };
    var active = cc.project_rule_bundle.LoadedActive{
        .arena = arena,
        .project_sha256 = .{'a'} ** 64,
        .bundle_sha256 = .{'b'} ** 64,
        .revision = 3,
        .kernel_sha256 = config.expected_sha256,
        .promotion_receipt_id = .{'c'} ** 64,
        .promotion_request_sha256 = .{'d'} ** 64,
        .promotion_verdict_sha256 = .{'e'} ** 64,
        .active_pointer_sha256 = .{'f'} ** 64,
        .rules = rules,
    };
    var evidence_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const evidence_dir = try std.fmt.bufPrint(
        &evidence_buffer,
        "{s}/evidence",
        .{root_buffer[0..root_len]},
    );
    try std.Io.Dir.createDirAbsolute(std.testing.io, evidence_dir, .default_dir);
    var overflow_sink = BoundsOverflowSink{};
    var runtime = cc.project_rule_gate.RuntimeGate{
        .allocator = allocator,
        .active = &active,
        .config = config,
        .abort = null,
        .evidence_dir = evidence_dir,
        .observation_sink = overflow_sink.sink(),
    };
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.project_rule_gate = runtime.protocolGate();
    ctx.tool_observer = overflow_sink.sink();

    var big = std.ArrayList(u8).empty;
    defer big.deinit(allocator);
    try big.appendSlice(allocator, "{\"file_path\":\"");
    try big.appendSlice(allocator, path);
    try big.appendSlice(allocator, "\",\"content\":\"");
    try big.appendNTimes(allocator, 'x', 14 * 1024);
    try big.appendSlice(allocator, "\"}");
    try std.testing.expect(big.items.len > 8192);

    const result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        big.items,
        "oversized-deliverable",
        allocator,
        .{ .bytes = [_]u8{'0'} ** 12 },
    );
    defer result.freeFileChanges(allocator);
    switch (result) {
        .done => |done| {
            defer if (done.content) |bytes| allocator.free(bytes);
            defer if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            };
            try std.testing.expect(!done.is_error);
        },
        else => return error.UnexpectedToolResult,
    }
    // Emitted once at pre; the numbers are the real envelope facts.
    try std.testing.expectEqual(@as(usize, 1), overflow_sink.overflows);
    try std.testing.expectEqual(@as(u64, big.items.len), overflow_sink.last_input_bytes);
    try std.testing.expectEqual(@as(u64, 8192), overflow_sink.last_max_input_bytes);
    try std.testing.expectEqual(@as(usize, 0), overflow_sink.blocks);
    // The file really was written: verification, not enforcement.
    const written = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        path,
        allocator,
        .limited(64 * 1024),
    );
    defer allocator.free(written);
    try std.testing.expectEqual(@as(usize, 14 * 1024), written.len);
}

// 2026-08-17 复审:batch/dispatch 事件的 within_root 带默认 true,发射端曾不
// 接线 → journal 恒记 true(两次 /tmp 根外拦截被记成 within_root=true——内核
// 判对了,审计字段说谎)。本测不依赖 Lean checker:tool_observer 存在即触发
// observePre 真分类,断言 dispatch_started 落盘的 within_root 反映真实包含性。
test "dispatch_started 记录真实 within_root(根外 false/根内 true)" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]); // Windows: JSON 字面量里的反斜杠会被当转义
    const root = root_buffer[0..root_len];
    const evidence_dir = try std.fmt.allocPrint(allocator, "{s}/evidence", .{root});
    defer allocator.free(evidence_dir);
    const inner_root = try std.fmt.allocPrint(allocator, "{s}/proj", .{root});
    defer allocator.free(inner_root);
    try cc.util_fs.mkdirParents(evidence_dir);
    try cc.util_fs.mkdirParents(inner_root);

    const sid = cc.session_id.SessionId.fromSlice("aaaabbbbccccddddeeeeffff").?;
    var journal = try cc.tool_observation_journal.Journal.init(evidence_dir, sid);
    const sink = journal.sink();
    var ctx = cc.tool_context.ToolContext.simple(allocator);
    ctx.tool_observer = sink;
    ctx.cwd_abs = inner_root;

    // 根外:写到 tmp 根(inner_root 的父级)——分类器必须判 within_root=false。
    const outside_path = try std.fmt.allocPrint(allocator, "{s}/outside.txt", .{root});
    defer allocator.free(outside_path);
    const outside_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"x\"}}",
        .{outside_path},
    );
    defer allocator.free(outside_args);
    const out_result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        outside_args,
        "wr-outside",
        allocator,
        .{ .bytes = [_]u8{'1'} ** 12 },
    );
    defer out_result.freeFileChanges(allocator);
    switch (out_result) {
        .done => |done| {
            if (done.content) |bytes| allocator.free(bytes);
            if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            }
        },
        else => return error.UnexpectedResult,
    }

    // 根内:写进 inner_root——within_root=true。
    const inside_path = try std.fmt.allocPrint(allocator, "{s}/inside.txt", .{inner_root});
    defer allocator.free(inside_path);
    const inside_args = try std.fmt.allocPrint(
        allocator,
        "{{\"file_path\":\"{s}\",\"content\":\"x\"}}",
        .{inside_path},
    );
    defer allocator.free(inside_args);
    const in_result = try cc.tool_exec.executeOne(
        &ctx,
        "Write",
        inside_args,
        "wr-inside",
        allocator,
        .{ .bytes = [_]u8{'2'} ** 12 },
    );
    defer in_result.freeFileChanges(allocator);
    switch (in_result) {
        .done => |done| {
            if (done.content) |bytes| allocator.free(bytes);
            if (done.file_refs) |refs| {
                for (refs) |*ref| ref.deinit(allocator);
                allocator.free(refs);
            }
        },
        else => return error.UnexpectedResult,
    }

    try journal.finishRun("end_turn");
    journal.deinit();

    const journal_path = try std.fmt.allocPrint(
        allocator,
        "{s}/tool-observations.jsonl",
        .{evidence_dir},
    );
    defer allocator.free(journal_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        journal_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(bytes);
    var outside_line: ?[]const u8 = null;
    var inside_line: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "dispatch_started") == null) continue;
        if (std.mem.indexOf(u8, line, "\"wr-outside\"") != null) outside_line = line;
        if (std.mem.indexOf(u8, line, "\"wr-inside\"") != null) inside_line = line;
    }
    try std.testing.expect(outside_line != null);
    try std.testing.expect(inside_line != null);
    try std.testing.expect(std.mem.indexOf(u8, outside_line.?, "\"within_root\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, inside_line.?, "\"within_root\":true") != null);
}

fn hostedTextSse(comptime text: []const u8) []const u8 {
    return "data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{\"input_tokens\":1,\"output_tokens\":1}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"" ++ text ++ "\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n";
}

fn hostedToolSse(allocator: std.mem.Allocator, name: []const u8, input_json: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "data: {{\"type\":\"message_start\",\"message\":{{\"id\":\"m\",\"role\":\"assistant\",\"model\":\"x\",\"usage\":{{\"input_tokens\":1,\"output_tokens\":1}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"{s}\",\"input\":{{}}}}}}\n\n" ++
        "data: {{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{{\"type\":\"input_json_delta\",\"partial_json\":\"{s}\"}}}}\n\n" ++
        "data: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n" ++
        "data: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":1}}}}\n\n" ++
        "data: {{\"type\":\"message_stop\"}}\n\n", .{ name, input_json });
}

/// Waits until `needle` occurs in at least `count` journal lines.
fn waitForHosted(journal: *cc.event_journal.EventJournal, needle: []const u8, count: usize) !void {
    const allocator = std.testing.allocator;
    var waited: u64 = 0;
    while (waited < 20_000) : (waited += 20) {
        var seen: usize = 0;
        if (try journal.waitSince(allocator, 0, 20)) |lines| {
            defer {
                for (lines) |line| allocator.free(line);
                allocator.free(lines);
            }
            for (lines) |line| {
                if (std.mem.indexOf(u8, line, needle) != null) seen += 1;
            }
        }
        if (seen >= count) return;
        std.Io.sleep(std.testing.io, .fromMilliseconds(20), .awake) catch {};
    }
    std.debug.print("journal never showed {d}x {s}\n", .{ count, needle });
    return error.JournalTimeout;
}

fn countObservations(session_dir: []const u8) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, session_dir, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(std.testing.io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, cc.rule_impact_operational_observation.FILE_PREFIX)) count += 1;
    }
    return count;
}

fn hostedPathExists(path: []const u8) !bool {
    var buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
    return pfs.exists(z.ptr);
}

test "L2 #445 SessionHost project rules: an enforced Session's Runs are gated by the promoted bundle, publish their observer and refuse to run beside a team, as the daemon's RunControl" {
    const config = (try testKernel()) orelse return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    _ = harness.normalizeSlashes(root_buffer[0..root_len]);
    const root = root_buffer[0..root_len];
    // The daemon's layout: each Session's Run journal in its own session
    // directory, the project's bundle beside them.
    const lead_dir = try std.fmt.allocPrint(allocator, "{s}/sessions/lead", .{root});
    defer allocator.free(lead_dir);
    const solo_dir = try std.fmt.allocPrint(allocator, "{s}/sessions/solo", .{root});
    defer allocator.free(solo_dir);
    const ignored_dir = try std.fmt.allocPrint(allocator, "{s}/sessions/ignored", .{root});
    defer allocator.free(ignored_dir);
    const rules_dir = try std.fmt.allocPrint(allocator, "{s}/sessions/project-rules", .{root});
    defer allocator.free(rules_dir);
    const project = cc.project_rule_bundle.projectIdentity(root);
    const checker_path_z = try allocator.dupeZ(u8, config.checker_path);
    defer allocator.free(checker_path_z);
    const checker_hash_z = try allocator.dupeZ(u8, &config.expected_sha256);
    defer allocator.free(checker_hash_z);
    @import("platform").paths.setEnv("METACODES_LEAN_KERNEL_PATH", checker_path_z.ptr);
    defer @import("platform").paths.unsetEnv("METACODES_LEAN_KERNEL_PATH");
    @import("platform").paths.setEnv("METACODES_LEAN_KERNEL_SHA256", checker_hash_z.ptr);
    defer @import("platform").paths.unsetEnv("METACODES_LEAN_KERNEL_SHA256");

    const denied_path = try std.fmt.allocPrint(allocator, "{s}/denied.txt", .{root});
    defer allocator.free(denied_path);
    const allowed_path = try std.fmt.allocPrint(allocator, "{s}/allowed.txt", .{root});
    defer allocator.free(allowed_path);
    const denied_input = try std.fmt.allocPrint(allocator, "{{\\\"file_path\\\":\\\"{s}\\\",\\\"content\\\":\\\"x\\\"}}", .{denied_path});
    defer allocator.free(denied_input);
    const allowed_input = try std.fmt.allocPrint(allocator, "{{\\\"file_path\\\":\\\"{s}\\\",\\\"content\\\":\\\"x\\\"}}", .{allowed_path});
    defer allocator.free(allowed_input);
    const write_denied = try hostedToolSse(allocator, "Write", denied_input);
    defer allocator.free(write_denied);
    const write_allowed = try hostedToolSse(allocator, "Write", allowed_input);
    defer allocator.free(write_allowed);
    const team_create = try hostedToolSse(allocator, "TeamCreate", "{\\\"name\\\":\\\"crew\\\"}");
    defer allocator.free(team_create);
    // The lead's TeamCreate, the solo Session's gated Write, the ignored
    // Session's Write; each followed by the model's answer.
    const bodies = [_][]const u8{
        team_create,   hostedTextSse("formed"),
        write_denied,  hostedTextSse("gated"),
        write_allowed, hostedTextSse("written"),
    };
    var server = try harness.MockServer.startCassette(&bodies, 0);
    defer server.stop();
    const url = try server.urlOwned(allocator);
    defer allocator.free(url);

    const runtime = try cc.agent_session.AgentRuntime.create(allocator, .{ .builtin_tools = &.{"Write"}, .enable_teams = true });
    defer runtime.destroy() catch unreachable;
    var host = cc.session_host.SessionHost.init(allocator, runtime, .{ .transcripts = false });
    defer host.deinit();
    var session_config: cc.agent_session.SessionConfig = .{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = url,
        .permission_mode = .bypass_permissions,
        .workspace = .{ .root = root, .home = root, .state_root = root, .shell = .disabled },
        .rules_state_root = root,
        .allowed_tools = &.{ "Write", "TeamCreate" },
        .run_journal = .{ .exact_root = lead_dir },
        .run_control = .{ .project_rules = .enforced },
        .team = .{ .role = .lead, .team_name = "" },
    };
    // promoteFixture's journal identity: one session journal, one id.
    const lead_id = cc.session_id.SessionId.fromSlice("fedcba9876543210fedcba98").?;
    const lead = try host.open(.{ .config = session_config, .id = lead_id });
    defer host.release(lead);

    // No bundle yet: the gate admits nothing it does not know of, and the
    // lead forms its team.
    try lead.submit(.{ .text = "form a team" });
    try waitForHosted(&lead.journal, "\"type\":\"run_done\"", 1);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    try std.testing.expectEqual(@as(usize, 0), try countObservations(lead_dir));

    const promoted = try promoteFixture(
        allocator,
        lead_dir,
        rules_dir,
        project,
        config,
        .{
            .target = .{ .tool = "Write" },
            .deny_target = true,
            .max_input_bytes = 8192,
            .max_agent_depth = 4,
            .authoritative_only = true,
            .effect_requirement = .none,
        },
        "def spec : RuleSpec := { targetTool := \"Write\", denyTarget := true, maxInputBytes := 8192, maxAgentDepth := 4, authoritativeOnly := true, effectRequirement := .none }; theorem spec_valid : valid spec = true := by rfl",
    );
    try std.testing.expect(promoted.revision > 0);

    // With the bundle active, the team is a detached worker the gate cannot
    // see: the lead's next Run is refused before any provider request.
    try lead.submit(.{ .text = "and now" });
    try waitForHosted(&lead.journal, "\"stop_reason\":null,\"error_name\":\"ProjectRulesRequireDetachedWorkersIdle\"", 1);
    try std.testing.expectEqual(@as(usize, 2), server.requestCount());
    // Only that Run failed, as on the daemon: the lead is not poisoned.
    {
        var snapshot = try lead.snapshot(allocator);
        defer snapshot.deinit(allocator);
        try std.testing.expectEqual(cc.session_host.Phase.idle, snapshot.phase);
    }
    try std.testing.expectEqual(@as(usize, 0), try countHosted(&lead.journal, "\"type\":\"session_poisoned\""));

    // A Session without a team: permissions allow the Write, the bundle's
    // rule blocks it before dispatch.
    session_config.run_journal = .{ .exact_root = solo_dir };
    session_config.team = null;
    const solo = try host.open(.{ .config = session_config });
    defer host.release(solo);
    try solo.submit(.{ .text = "write it" });
    try waitForHosted(&solo.journal, "\"type\":\"run_done\"", 1);
    try std.testing.expectEqual(@as(usize, 1), try countHosted(&solo.journal, "\"stop_reason\":\"end_turn\""));
    try std.testing.expectEqual(@as(usize, 1), try countHosted(&solo.journal, "project_rule_blocked"));
    try std.testing.expect(!try hostedPathExists(denied_path));
    try std.testing.expectEqual(@as(usize, 4), server.requestCount());
    try std.testing.expect(std.mem.indexOf(u8, server.requestAt(3).?.body(), "project_rule_blocked") != null);
    // After the Run the bundle was re-attested and the Run's operational
    // observer published beside its journal.
    try std.testing.expectEqual(@as(usize, 1), try countObservations(solo_dir));

    // The same bundle does not govern a Session that leaves project rules
    // ignored: its Write runs.
    session_config.run_journal = .{ .exact_root = ignored_dir };
    session_config.run_control = .{};
    const ignored = try host.open(.{ .config = session_config });
    defer host.release(ignored);
    try ignored.submit(.{ .text = "write it" });
    try waitForHosted(&ignored.journal, "\"type\":\"run_done\"", 1);
    try std.testing.expect(try hostedPathExists(allowed_path));
    try std.testing.expectEqual(@as(usize, 0), try countHosted(&ignored.journal, "project_rule_blocked"));
    try std.testing.expectEqual(@as(usize, 6), server.requestCount());
    try std.testing.expectEqual(@as(usize, 0), try countObservations(ignored_dir));
}

fn countHosted(journal: *cc.event_journal.EventJournal, needle: []const u8) !usize {
    const allocator = std.testing.allocator;
    const lines = (try journal.waitSince(allocator, 0, 1)) orelse return 0;
    defer {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
    }
    var seen: usize = 0;
    for (lines) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) seen += 1;
    }
    return seen;
}
