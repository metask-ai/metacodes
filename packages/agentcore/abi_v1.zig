//! Thin C ABI v1 facade over AgentRuntime and AgentSession.

const std = @import("std");
pub const run_constraints = @import("run_constraints.zig");
pub const session_checkpoint = @import("session_checkpoint.zig");
pub const session_budget = @import("session_budget.zig");
pub const session_authority = @import("session_authority.zig");
pub const session_permission = @import("session_permission.zig");
pub const mcp_catalog = core.mcp_catalog;
pub const mcp_runtime = core.mcp_runtime;
pub const mcp_instance_pool = core.mcp_instance_pool;
pub const mcp_negotiation = core.mcp_negotiation;
pub const mcp_session = @import("mcp_session.zig");
pub const mcp_checkpoint = @import("mcp_checkpoint.zig");
const mcp_configured = @import("mcp_configured.zig");
pub const mcp_canonical = core.mcp_canonical;
pub const prompt_checkpoint = @import("prompt_checkpoint.zig");
pub const goal_checkpoint = @import("goal_checkpoint.zig");
const builtin = @import("builtin");
const sync = @import("platform").sync;
const process = @import("platform").process;
const wire = @import("metask_agentcore_types");
const public_protocol = @import("metask_agentcore_protocol");
const run_state = @import("run_state.zig");

pub const RunStateProjector = run_state.Projector;
const core = @import("core_imports.zig");
const pfs = @import("platform").fs;
const ui_request = core.protocol.ui_request;
pub const protocol_v1 = @import("protocol_v1.zig");
const skill_runtime = core.skills_runtime;
pub const skill_catalog = skill_runtime.catalog;
pub const skill_availability = skill_runtime.availability;
pub const skill_catalog_handles = @import("skill_catalog_handles.zig");
pub const skill_activation = skill_runtime.activation;
pub const skill_materialization = skill_runtime.materialization;
pub const policy_frame = skill_runtime.policy_frame;
pub const event_projection = @import("event_projection.zig");
pub const model_skill_tool = @import("model_skill_tool.zig");
pub const child_permission = @import("child_permission.zig");
const model_binding = @import("model_binding.zig");
const sandbox_admission = @import("sandbox_admission.zig");
pub const runtime_settings = @import("runtime_settings.zig");
const host_path = @import("host_path.zig");
pub const auth_login = @import("auth.zig");
const session_hold = @import("session_hold.zig");
const session_presence = @import("session_presence.zig");
const session_copies = @import("session_copies.zig");
const session_sharing = @import("session_sharing.zig");
const offer_catalog = @import("catalog.zig");
pub const provider_config = @import("provider.zig");
pub const models_config = @import("models.zig");
pub const mcp_admin = @import("mcp_admin.zig");
pub const workspace_admin = @import("workspace_admin.zig");
pub const transcript_admin = @import("transcript.zig");
pub const jobs_admin = @import("jobs.zig");
pub const team_mail = @import("team_mail.zig");
pub const kg_admin = @import("kg.zig");
pub const run_controls = @import("run_controls.zig");
pub const session_route = @import("session_route.zig");
const metask_renewal = @import("metask_renewal.zig");
const metask_endpoint = @import("metask_endpoint.zig");
pub const teamwork_admin = @import("teamwork_admin.zig");
pub const teamwork_session = @import("teamwork_session.zig");

comptime {
    const naming = @import("metacodes-guard").mcp.naming;
    if (!std.mem.eql(u8, wire.MCP_TOOL_PREFIX, naming.PREFIX) or !std.mem.eql(u8, wire.MCP_TOOL_SEPARATOR, naming.SEPARATOR))
        @compileError("MCP_TOOL_PREFIX and MCP_TOOL_SEPARATOR must match guard/mcp/naming.zig");
    if (wire.MAX_ASK_QUESTIONS_V1 != @import("metacodes-coding").tools.ask_user.MAX_QUESTIONS or
        !std.mem.eql(u8, wire.ASK_CHAT_SENTINEL, core.protocol.CHAT_SENTINEL))
        @compileError("MAX_ASK_QUESTIONS_V1 and ASK_CHAT_SENTINEL must match tools/ask_user.zig and protocol/chat_sentinel.zig");
}

const allocator = std.heap.c_allocator;
const test_long_running_command = if (builtin.os.tag == .windows)
    "ping -n 30 127.0.0.1"
else
    "sleep 30";

fn repairJsonUtf8(allocator_: std.mem.Allocator, input: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(input)) return try allocator_.dupe(u8, input);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator_);
    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c < 0x80) {
            try out.append(allocator_, c);
            i += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(c) catch 1;
        if (width > 1 and width <= input.len - i and std.unicode.utf8ValidateSlice(input[i .. i + width])) {
            try out.appendSlice(allocator_, input[i .. i + width]);
            i += width;
        } else {
            try out.appendSlice(allocator_, "�");
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator_);
}

fn stringifyJson(allocator_: std.mem.Allocator, value: anytype) ![]u8 {
    const raw = try std.json.Stringify.valueAlloc(allocator_, value, .{});
    defer allocator_.free(raw);
    return repairJsonUtf8(allocator_, raw);
}

/// This file is also compiled as a standalone ABI module, so it cannot import
/// the core utility module. Keep its dynamic JSON strings on the same repaired
/// UTF-8 contract with a local adapter.
fn writeJsonStringSafe(writer: *std.Io.Writer, value: []const u8) !void {
    var scratch: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer scratch.deinit();
    std.json.Stringify.encodeJsonString(value, .{}, &scratch.writer) catch return error.OutOfMemory;
    const repaired = repairJsonUtf8(std.heap.c_allocator, scratch.written()) catch return error.OutOfMemory;
    defer std.heap.c_allocator.free(repaired);
    try writer.writeAll(repaired);
}

comptime {
    if (wire.MAX_MODEL_CAPABILITY_MODEL_BYTES_V1 > core.context_caps.MAX_MODEL_BYTES)
        @compileError("context cap keys must fit every declared model name");
    if (wire.MAX_TOOL_ERROR_PAYLOAD_BYTES_V1 != @as(u64, core.tool_exec.MAX_TOOL_ERROR_PAYLOAD_BYTES_V1))
        @compileError("AgentCore wire and core encoded Host-error limits must match");
    if (wire.MAX_HOST_TOOL_RESULT_BYTES_V1 != @as(u64, core.tool_catalog.MAX_HOST_SYNC_RESULT_BYTES) or
        wire.MAX_HOST_STREAM_ARTIFACT_BYTES_V1 != @as(u64, core.tool_result_artifact.MAX_ARTIFACT_BYTES))
        @compileError("AgentCore wire and core Host result limits must match");
    const catalog_limits = skill_catalog.Limits{};
    if (catalog_limits.max_slots != @as(usize, @intCast(wire.MAX_SKILL_CATALOG_SKILLS_V1)) or
        catalog_limits.max_descriptor_bytes != @as(usize, @intCast(wire.MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1)) or
        catalog_limits.max_file_content_bytes != @as(usize, @intCast(wire.MAX_SKILL_FILE_CONTENT_BYTES_V1)) or
        catalog_limits.max_skill_content_bytes != @as(usize, @intCast(wire.MAX_SKILL_CONTENT_BYTES_V1)) or
        catalog_limits.max_skill_files != @as(usize, @intCast(wire.MAX_SKILL_FILES_V1)) or
        catalog_limits.max_skill_entries != @as(usize, @intCast(wire.MAX_SKILL_ENTRIES_V1)) or
        catalog_limits.max_depth != @as(usize, @intCast(wire.MAX_SKILL_DIRECTORY_DEPTH_V1)) or
        catalog_limits.max_relative_path_bytes != @as(usize, @intCast(wire.MAX_SKILL_RELATIVE_PATH_BYTES_V1)) or
        catalog_limits.max_catalog_content_bytes != @as(usize, @intCast(wire.MAX_SKILL_CATALOG_CONTENT_BYTES_V1)) or
        catalog_limits.max_catalog_files != @as(usize, @intCast(wire.MAX_SKILL_CATALOG_FILES_V1)) or
        catalog_limits.max_visited_entries != @as(usize, @intCast(wire.MAX_SKILL_CATALOG_TRAVERSAL_ENTRIES_V1)) or
        skill_catalog_handles.MAX_LIVE_SNAPSHOT_BYTES != @as(usize, @intCast(wire.MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1)))
        @compileError("AgentCore wire and canonical Skill catalog limits must match");
    const canonical_reasons = std.meta.fields(skill_catalog.ResourceReason);
    const public_reasons = std.meta.fields(public_protocol.SkillCatalogResourceReason);
    if (canonical_reasons.len != public_reasons.len)
        @compileError("AgentCore public and canonical Skill resource reasons must match");
    for (canonical_reasons, public_reasons) |canonical, public| {
        if (!std.mem.eql(u8, canonical.name, public.name) or canonical.value != public.value)
            @compileError("AgentCore public and canonical Skill resource reason tags must match");
    }
    const permission_limits = core.permission_settings.RuleSetLimits{};
    if (permission_limits.max_rules != @as(usize, @intCast(wire.MAX_PERMISSION_RULES_V1)) or
        permission_limits.max_rule_bytes != @as(usize, @intCast(wire.MAX_PERMISSION_RULE_BYTES_V1)) or
        permission_limits.max_total_bytes != @as(usize, @intCast(wire.MAX_PERMISSION_RULE_TOTAL_BYTES_V1)))
        @compileError("AgentCore wire and canonical permission rule limits must match");
}

const AbiHostTool = struct {
    ctx: ?*anyopaque,
    execute_fn: wire.HostExecuteFnV1,
    release_fn: wire.HostReleaseFnV1,
    binding: [32]u8 = [_]u8{1} ** 32,

    /// HOST_FATAL and unknown statuses are infrastructure-fatal. FAILED and
    /// REJECTED may carry bounded UTF-8 detail; malformed text payloads,
    /// including malformed HOST_OK text, degrade to a null-detail business
    /// failure. A structurally invalid HOST_OK ownership descriptor is fatal.
    fn execute(raw: *anyopaque, identity: core.agent_session.HostRunIdentity, args: []const u8) error{OutOfMemory}!core.agent_session.HostToolOutcome {
        const self: *AbiHostTool = @ptrCast(@alignCast(raw));
        const session: *wire.SessionHandle = @ptrCast(identity.host_session_ctx);
        const run = makeRunContext(session, &identity.identity, identity.job_id orelse "");
        var out = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
        const scope = BackgroundCallbackScope.enter(identity);
        const status = self.execute_fn(self.ctx, &run, view(args), &out);
        scope.leave();
        if (status == wire.HOST_FATAL or
            (status != wire.HOST_OK and status != wire.HOST_FAILED and status != wire.HOST_REJECTED))
        {
            poisonForBackgroundFatal(identity);
            if (hasReleaseToken(out)) self.release_fn(self.ctx, &out);
            return .fatal;
        }
        if (!canonicalOwned(out)) {
            if (hasReleaseToken(out)) self.release_fn(self.ctx, &out);
            return outcomeWithoutDetail(status);
        }
        if (out.len == 0) {
            if (status == wire.HOST_OK) {
                return .{ .ok = .{ .bytes = "", .release_ctx = self, .releaseFn = release } };
            }
            return outcomeWithoutDetail(status);
        }

        // The wire descriptor has one raw-text limit for every business
        // status. FAILED/REJECTED detail is later serialized under the smaller
        // encoded-payload cap; applying that cap here would reject valid raw
        // detail before escaping is measured.
        if (out.len > wire.MAX_HOST_TOOL_RESULT_BYTES_V1) {
            if (hasReleaseToken(out)) self.release_fn(self.ctx, &out);
            return outcomeWithInvalidPayload(status);
        }
        const bytes = ownedSlice(out) catch {
            if (hasReleaseToken(out)) self.release_fn(self.ctx, &out);
            return outcomeWithInvalidPayload(status);
        };
        if (!std.unicode.utf8ValidateSlice(bytes)) {
            if (hasReleaseToken(out)) self.release_fn(self.ctx, &out);
            return outcomeWithInvalidPayload(status);
        }
        const result = core.agent_session.HostToolResult{ .bytes = bytes, .release_ctx = self, .releaseFn = release };
        return switch (status) {
            wire.HOST_OK => .{ .ok = result },
            wire.HOST_FAILED => .{ .failed = result },
            wire.HOST_REJECTED => .{ .rejected = result },
            else => unreachable,
        };
    }

    fn outcomeWithoutDetail(status: u32) core.agent_session.HostToolOutcome {
        return switch (status) {
            wire.HOST_OK => .fatal,
            wire.HOST_FAILED => .{ .failed = null },
            wire.HOST_REJECTED => .{ .rejected = null },
            else => .fatal,
        };
    }

    fn outcomeWithInvalidPayload(status: u32) core.agent_session.HostToolOutcome {
        return switch (status) {
            wire.HOST_OK, wire.HOST_FAILED => .{ .failed = null },
            wire.HOST_REJECTED => .{ .rejected = null },
            else => .fatal,
        };
    }

    fn release(raw: *anyopaque, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const self: *AbiHostTool = @ptrCast(@alignCast(raw));
        var out = wire.OwnedBytesV1{ .ptr = @constCast(bytes.ptr), .len = bytes.len };
        self.release_fn(self.ctx, &out);
    }
};

threadlocal var background_host_session: ?*anyopaque = null;

const BackgroundCallbackScope = struct {
    previous: ?*anyopaque,

    fn enter(identity: core.agent_session.HostRunIdentity) BackgroundCallbackScope {
        const previous = background_host_session;
        if (identity.job_id != null) background_host_session = identity.host_session_ctx;
        return .{ .previous = previous };
    }

    fn leave(self: BackgroundCallbackScope) void {
        background_host_session = self.previous;
    }
};

fn inBackgroundHostCallback(session: *anyopaque) bool {
    return background_host_session == session;
}

fn poisonForBackgroundFatal(identity: core.agent_session.HostRunIdentity) void {
    if (identity.job_id == null) return;
    const session: *AbiSession = @ptrCast(@alignCast(identity.host_session_ctx));
    session.facade_poisoned.store(true, .release);
}

const AbiHostResultSink = struct {
    sink: *const core.agent_session.HostResultSink,

    fn write(raw: ?*anyopaque, bytes_view: wire.BytesViewV1) callconv(.c) u32 {
        const self: *AbiHostResultSink = @ptrCast(@alignCast(raw orelse
            return wire.HOST_SINK_FAILED));
        const bytes = borrowed(bytes_view) catch return wire.HOST_SINK_FAILED;
        self.sink.write(bytes) catch |err| return switch (err) {
            error.Aborted => wire.HOST_SINK_ABORTED,
            error.ArtifactTooLarge => wire.HOST_SINK_TOO_LARGE,
            error.ArtifactSinkClosed => wire.HOST_SINK_CLOSED,
            error.ArtifactSinkFailed => wire.HOST_SINK_FAILED,
        };
        return wire.HOST_SINK_OK;
    }
};

const AbiHostStreamTool = struct {
    ctx: ?*anyopaque,
    execute_fn: wire.HostStreamExecuteFnV1,
    release_fn: wire.HostReleaseFnV1,
    binding: [32]u8 = [_]u8{1} ** 32,

    fn execute(
        raw: *anyopaque,
        identity: core.agent_session.HostRunIdentity,
        args: []const u8,
        sink: *const core.agent_session.HostResultSink,
    ) core.agent_session.HostStreamExecuteError!core.agent_session.HostStreamOutcome {
        const self: *AbiHostStreamTool = @ptrCast(@alignCast(raw));
        const session: *wire.SessionHandle = @ptrCast(identity.host_session_ctx);
        const run = makeRunContext(session, &identity.identity, identity.job_id orelse "");
        var sink_bridge = AbiHostResultSink{ .sink = sink };
        const public_sink = wire.HostResultSinkV1{
            .struct_size = @sizeOf(wire.HostResultSinkV1),
            .reserved0 = 0,
            .ctx = &sink_bridge,
            .write = AbiHostResultSink.write,
            .max_bytes = wire.MAX_HOST_STREAM_ARTIFACT_BYTES_V1,
            .reserved = [_]u64{0} ** 3,
        };
        var media_code: u32 = 0;
        var detail = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
        const scope = BackgroundCallbackScope.enter(identity);
        const status = self.execute_fn(
            self.ctx,
            &run,
            view(args),
            &public_sink,
            &media_code,
            &detail,
        );
        scope.leave();
        if (status == wire.HOST_FATAL or
            (status != wire.HOST_OK and status != wire.HOST_FAILED and status != wire.HOST_REJECTED))
        {
            poisonForBackgroundFatal(identity);
            if (hasReleaseToken(detail)) self.release_fn(self.ctx, &detail);
            return .fatal;
        }
        if (!canonicalOwned(detail)) {
            if (hasReleaseToken(detail)) self.release_fn(self.ctx, &detail);
            return streamOutcomeWithoutDetail(status);
        }
        if (status == wire.HOST_OK) {
            if (detail.len != 0 or mediaType(media_code) == null) {
                if (hasReleaseToken(detail)) self.release_fn(self.ctx, &detail);
                return .fatal;
            }
            return .{ .artifact = mediaType(media_code).? };
        }
        if (media_code != 0) {
            if (hasReleaseToken(detail)) self.release_fn(self.ctx, &detail);
            return streamOutcomeWithoutDetail(status);
        }
        if (detail.len == 0) return streamOutcomeWithoutDetail(status);
        if (detail.len > wire.MAX_HOST_TOOL_RESULT_BYTES_V1) {
            self.release_fn(self.ctx, &detail);
            return streamOutcomeWithoutDetail(status);
        }
        const detail_bytes = ownedSlice(detail) catch {
            self.release_fn(self.ctx, &detail);
            return streamOutcomeWithoutDetail(status);
        };
        if (!std.unicode.utf8ValidateSlice(detail_bytes)) {
            self.release_fn(self.ctx, &detail);
            return streamOutcomeWithoutDetail(status);
        }
        const result = core.agent_session.HostToolResult{
            .bytes = detail_bytes,
            .release_ctx = self,
            .releaseFn = release,
        };
        return switch (status) {
            wire.HOST_FAILED => .{ .failed = result },
            wire.HOST_REJECTED => .{ .rejected = result },
            else => unreachable,
        };
    }

    fn mediaType(code: u32) ?core.agent_session.HostStreamMediaType {
        return switch (code) {
            wire.HOST_STREAM_MEDIA_TEXT_UTF8 => .text_utf8,
            wire.HOST_STREAM_MEDIA_JSON => .json,
            wire.HOST_STREAM_MEDIA_BINARY => .binary,
            else => null,
        };
    }

    fn streamOutcomeWithoutDetail(status: u32) core.agent_session.HostStreamOutcome {
        return switch (status) {
            wire.HOST_FAILED => .{ .failed = null },
            wire.HOST_REJECTED => .{ .rejected = null },
            else => .fatal,
        };
    }

    fn release(raw: *anyopaque, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const self: *AbiHostStreamTool = @ptrCast(@alignCast(raw));
        var detail = wire.OwnedBytesV1{ .ptr = @constCast(bytes.ptr), .len = bytes.len };
        self.release_fn(self.ctx, &detail);
    }
};

const AbiMcpConnector = struct {
    descriptor: wire.McpConnectorV1,
    transport: mcp_negotiation.Transport,
    max_frame_bytes: u64,
    timeout_ms: u32,
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),

    fn create(
        descriptor: wire.McpConnectorV1,
        transport: mcp_negotiation.Transport,
        max_frame_bytes: u64,
        timeout_ms: u32,
    ) error{OutOfMemory}!*AbiMcpConnector {
        const self = allocator.create(AbiMcpConnector) catch
            return error.OutOfMemory;
        self.* = .{
            .descriptor = descriptor,
            .transport = transport,
            .max_frame_bytes = max_frame_bytes,
            .timeout_ms = timeout_ms,
        };
        descriptor.retain_connector.?(descriptor.ctx);
        return self;
    }

    fn connector(self: *AbiMcpConnector) mcp_runtime.Connector {
        return .{
            .ctx = self,
            .open_fn = open,
            .retain_fn = retain,
            .release_fn = release,
        };
    }

    fn retain(raw: *anyopaque) anyerror!void {
        const self: *AbiMcpConnector = @ptrCast(@alignCast(raw));
        const previous = self.refs.fetchAdd(1, .monotonic);
        if (previous == std.math.maxInt(u32)) {
            _ = self.refs.fetchSub(1, .monotonic);
            return error.ResourceLimit;
        }
    }

    fn release(raw: *anyopaque) void {
        const self: *AbiMcpConnector = @ptrCast(@alignCast(raw));
        const previous = self.refs.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous != 1) return;
        self.descriptor.release_connector.?(self.descriptor.ctx);
        allocator.destroy(self);
    }

    fn open(
        raw: *anyopaque,
        purpose: mcp_runtime.ConnectionPurpose,
        era: mcp_canonical.Era,
    ) anyerror!mcp_runtime.OpenOutcome {
        const self: *AbiMcpConnector = @ptrCast(@alignCast(raw));
        const callback = self.descriptor.open orelse return error.InvalidConnector;
        var connection_ctx: ?*anyopaque = null;
        const status = callback(
            self.descriptor.ctx,
            switch (purpose) {
                .disposable_probe => wire.MCP_CONNECTION_DISPOSABLE_PROBE,
                .actual => wire.MCP_CONNECTION_ACTUAL,
            },
            switch (era) {
                .modern_2026_07_28 => wire.MCP_ERA_2026_07_28,
                .classic_2025_11_25 => wire.MCP_ERA_2025_11_25,
                .classic_2025_06_18 => wire.MCP_ERA_2025_06_18,
                // The ABI names three eras, and its strict client asks for no other.
                .classic_2025_03_26, .classic_2024_11_05 => return error.InvalidConnector,
            },
            self.timeout_ms,
            &connection_ctx,
        );
        if (status == wire.MCP_OPEN_OK) {
            const host_connection = connection_ctx orelse
                return error.InvalidConnectorResponse;
            const connection = allocator.create(AbiMcpConnection) catch {
                self.descriptor.close.?(self.descriptor.ctx, host_connection);
                return error.OutOfMemory;
            };
            connection.* = .{
                .descriptor = self.descriptor,
                .transport = self.transport,
                .max_frame_bytes = self.max_frame_bytes,
                .host_connection = host_connection,
            };
            self.descriptor.retain_connector.?(self.descriptor.ctx);
            return .{ .connection = connection.interface() };
        }
        if (connection_ctx) |unexpected| {
            self.descriptor.close.?(self.descriptor.ctx, unexpected);
            return error.InvalidConnectorResponse;
        }
        return switch (status) {
            wire.MCP_OPEN_TIMEOUT => .timeout,
            wire.MCP_OPEN_NETWORK_ERROR => .network_error,
            wire.MCP_OPEN_AUTH_ERROR => .auth_error,
            wire.MCP_OPEN_SERVER_ERROR => .server_error,
            wire.MCP_OPEN_CHILD_EXIT => .child_exit,
            else => error.HostConnectorFatal,
        };
    }
};

const AbiMcpConnection = struct {
    descriptor: wire.McpConnectorV1,
    transport: mcp_negotiation.Transport,
    max_frame_bytes: u64,
    host_connection: *anyopaque,

    fn interface(self: *AbiMcpConnection) mcp_runtime.Connection {
        return .{
            .ctx = self,
            .request_fn = request,
            .tool_request = .{ .streaming = requestToolStream },
            .notify_fn = notify,
            .close_fn = close,
        };
    }

    fn requestToolStream(
        raw: *anyopaque,
        request_json: []const u8,
        timeout_ms: u32,
        cancellation: mcp_runtime.Cancellation,
        sink: mcp_runtime.ToolResponseSink,
    ) anyerror!mcp_runtime.ToolStreamExchangeOutcome {
        const self: *AbiMcpConnection = @ptrCast(@alignCast(raw));
        var cancellation_copy = cancellation;
        const public_cancellation = wire.McpCancellationV1{
            .struct_size = @sizeOf(wire.McpCancellationV1),
            .reserved0 = 0,
            .ctx = &cancellation_copy,
            .is_cancelled = cancellationPoll,
            .reserved = [_]u64{0} ** 2,
        };
        var sink_adapter = AbiMcpResponseSink{ .sink = sink };
        const public_sink = wire.HostResultSinkV1{
            .struct_size = @sizeOf(wire.HostResultSinkV1),
            .reserved0 = 0,
            .ctx = &sink_adapter,
            .write = AbiMcpResponseSink.write,
            .max_bytes = wire.MAX_MCP_TOOL_RESPONSE_BYTES_V1,
            .reserved = [_]u64{0} ** 3,
        };
        const status = self.descriptor.request_tool_stream.?(
            self.descriptor.ctx,
            self.host_connection,
            view(request_json),
            timeout_ms,
            &public_cancellation,
            &public_sink,
        );
        if (sink_adapter.fatal_descriptor) return error.InvalidConnectorResponse;
        return switch (status) {
            wire.MCP_EXCHANGE_RESPONSE => .response,
            wire.MCP_EXCHANGE_TIMEOUT => .timeout,
            wire.MCP_EXCHANGE_NETWORK_ERROR => .network_error,
            wire.MCP_EXCHANGE_AUTH_ERROR => .auth_error,
            wire.MCP_EXCHANGE_SERVER_ERROR => .server_error,
            wire.MCP_EXCHANGE_CHILD_EXIT => .child_exit,
            wire.MCP_EXCHANGE_CANCELLED => .cancelled,
            wire.MCP_EXCHANGE_INDETERMINATE => .indeterminate,
            wire.MCP_EXCHANGE_FATAL => .fatal,
            else => error.HostConnectorFatal,
        };
    }

    fn request(
        raw: *anyopaque,
        response_allocator: std.mem.Allocator,
        request_json: []const u8,
        timeout_ms: u32,
        cancellation: mcp_runtime.Cancellation,
    ) anyerror!mcp_runtime.ExchangeOutcome {
        const self: *AbiMcpConnection = @ptrCast(@alignCast(raw));
        var cancellation_copy = cancellation;
        const public_cancellation = wire.McpCancellationV1{
            .struct_size = @sizeOf(wire.McpCancellationV1),
            .reserved0 = 0,
            .ctx = &cancellation_copy,
            .is_cancelled = cancellationPoll,
            .reserved = [_]u64{0} ** 2,
        };
        var response = wire.McpResponseV1{
            .struct_size = @sizeOf(wire.McpResponseV1),
            .http_status = 0,
            .body = .{ .ptr = null, .len = 0 },
            .reserved = [_]u64{0} ** 2,
        };
        const status = self.descriptor.request.?(
            self.descriptor.ctx,
            self.host_connection,
            view(request_json),
            timeout_ms,
            &public_cancellation,
            &response,
        );
        defer if (hasReleaseToken(response.body))
            self.descriptor.release_response.?(
                self.descriptor.ctx,
                self.host_connection,
                &response.body,
            );
        if (response.struct_size != @sizeOf(wire.McpResponseV1) or
            !allZero(response.reserved) or !canonicalOwned(response.body))
            return error.InvalidConnectorResponse;
        if (status == wire.MCP_EXCHANGE_RESPONSE) {
            const status_valid = switch (self.transport) {
                .stdio => response.http_status == 0,
                .streamable_http => response.http_status >= 200 and response.http_status <= 599,
            };
            if (!status_valid or response.body.len > self.max_frame_bytes or
                (response.body.len == 0 and self.transport == .stdio))
                return error.InvalidConnectorResponse;
            const source = try ownedSlice(response.body);
            const copied = response_allocator.dupe(u8, source) catch
                return error.OutOfMemory;
            return .{ .response = .{
                .http_status = response.http_status,
                .body = copied,
            } };
        }
        if (response.http_status != 0 or response.body.len != 0)
            return error.InvalidConnectorResponse;
        return switch (status) {
            wire.MCP_EXCHANGE_TIMEOUT => .timeout,
            wire.MCP_EXCHANGE_NETWORK_ERROR => .network_error,
            wire.MCP_EXCHANGE_AUTH_ERROR => .auth_error,
            wire.MCP_EXCHANGE_SERVER_ERROR => .server_error,
            wire.MCP_EXCHANGE_CHILD_EXIT => .child_exit,
            wire.MCP_EXCHANGE_CANCELLED => .cancelled,
            wire.MCP_EXCHANGE_INDETERMINATE => .indeterminate,
            wire.MCP_EXCHANGE_FATAL => .fatal,
            else => error.HostConnectorFatal,
        };
    }

    fn notify(
        raw: *anyopaque,
        notification_json: []const u8,
        timeout_ms: u32,
        cancellation: mcp_runtime.Cancellation,
    ) anyerror!void {
        const self: *AbiMcpConnection = @ptrCast(@alignCast(raw));
        var cancellation_copy = cancellation;
        const public_cancellation = wire.McpCancellationV1{
            .struct_size = @sizeOf(wire.McpCancellationV1),
            .reserved0 = 0,
            .ctx = &cancellation_copy,
            .is_cancelled = cancellationPoll,
            .reserved = [_]u64{0} ** 2,
        };
        const status = self.descriptor.notify.?(
            self.descriptor.ctx,
            self.host_connection,
            view(notification_json),
            timeout_ms,
            &public_cancellation,
        );
        if (status != wire.MCP_NOTIFY_OK) return error.HostNotifyFailed;
    }

    fn close(raw: *anyopaque) void {
        const self: *AbiMcpConnection = @ptrCast(@alignCast(raw));
        self.descriptor.close.?(
            self.descriptor.ctx,
            self.host_connection,
        );
        self.descriptor.release_connector.?(self.descriptor.ctx);
        allocator.destroy(self);
    }

    fn cancellationPoll(raw: ?*const anyopaque) callconv(.c) u32 {
        const cancellation: *const mcp_runtime.Cancellation =
            @ptrCast(@alignCast(raw orelse return 1));
        return @intFromBool(cancellation.isCancelled());
    }
};

const AbiMcpResponseSink = struct {
    sink: mcp_runtime.ToolResponseSink,
    fatal_descriptor: bool = false,

    fn write(raw: ?*anyopaque, bytes: wire.BytesViewV1) callconv(.c) u32 {
        const self: *AbiMcpResponseSink = @ptrCast(@alignCast(raw orelse
            return wire.HOST_SINK_FAILED));
        const chunk = borrowed(bytes) catch {
            self.fatal_descriptor = true;
            return wire.HOST_SINK_FAILED;
        };
        self.sink.write(chunk) catch |err| return switch (err) {
            error.Cancelled => wire.HOST_SINK_ABORTED,
            error.ResourceLimit => wire.HOST_SINK_TOO_LARGE,
            error.IoFailure => wire.HOST_SINK_FAILED,
            error.Closed => wire.HOST_SINK_CLOSED,
        };
        return wire.HOST_SINK_OK;
    }
};

const AbiRuntime = struct {
    core_runtime: *core.agent_session.AgentRuntime,
    host_tools: []AbiHostTool,
    host_stream_tools: []AbiHostStreamTool = &.{},
    catalogs: skill_catalog_handles.RuntimeCatalogs,
    materializations: skill_materialization.Manager,
    /// Populated by the Revision 6 Runtime configuration seam. Null keeps the
    /// current pre-freeze construction path MCP-free until the hard-cut DTO is
    /// published later in this revision.
    mcp_manager: ?mcp_catalog.Manager = null,
    configured_mcp: core.mcp_configured.Manager = .{},
    handoffs: session_sharing.Outbox = .{},
    copies: session_copies.ActiveCopies = .{},

    fn handle(self: *AbiRuntime) *wire.RuntimeHandle {
        return @ptrCast(self);
    }
};

const RunResources = struct {
    refs: std.atomic.Value(usize) = .init(1),
    facade: *AbiSession,
    servers: ?*core.mcp_configured.Servers,
    skills: ?core.skill_projection.SkillSet = null,
    skills_view: ?*const core.skill_projection.SkillSet = null,
    parent: ?*RunResources = null,
    constraints: ?*run_constraints.Owned = null,
    permission_snapshot: ?core.permission.PermissionContext = null,
    settings_arena: ?std.heap.ArenaAllocator = null,
    settings_snapshot: ?core.permission_settings.MergedSettings = null,

    fn create(facade: *AbiSession, servers: ?*core.mcp_configured.Servers, binding: ?*const SkillBinding, constraints: ?*run_constraints.Owned) !*RunResources {
        const self = try allocator.create(RunResources);
        if (servers) |configured| configured.retain();
        self.* = .{ .facade = facade, .servers = servers, .constraints = constraints };
        if (self.constraints) |owned_constraints| owned_constraints.retain();
        errdefer self.release();
        if (binding) |value| {
            self.skills = core.skill_projection.SkillSet.init(allocator);
            try self.skills.?.replaceFromSnapshotView(value.snapshot(), value.view());
            self.skills_view = &self.skills.?;
        }
        return self;
    }

    fn lease(self: *RunResources) core.tool_context.ResourceLease {
        return .{ .ctx = self, .retainFn = retainRaw, .releaseFn = releaseRaw, .forkFn = fork };
    }

    const Scope = struct {
        resources: *RunResources,
        previous_servers: ?*const core.mcp_configured.Servers,
        previous_skills: ?*const core.skill_projection.SkillSet,
        previous_lease: ?core.tool_context.ResourceLease,
        previous_override: ?core.permission.PermissionDecisionOverride,

        fn deinit(self: *Scope) void {
            const session = self.resources.facade.core_session;
            session.setConfiguredMcp(self.previous_servers);
            session.run_skills = self.previous_skills;
            session.run_resources_lease = self.previous_lease;
            session.permission_ctx.decision_override = self.previous_override;
            self.resources.release();
        }
    };

    fn enter(self: *RunResources) Scope {
        const session = self.facade.core_session;
        const scope = Scope{
            .resources = self,
            .previous_servers = session.configured_mcp,
            .previous_skills = session.run_skills,
            .previous_lease = session.run_resources_lease,
            .previous_override = session.permission_ctx.decision_override,
        };
        _ = self.refs.fetchAdd(1, .monotonic);
        session.setConfiguredMcp(self.servers);
        session.run_skills = self.skills_view;
        session.run_resources_lease = self.lease();
        session.permission_ctx.decision_override = .{ .ctx = self, .decideFn = decide, .decideCallFn = decideCall };
        return scope;
    }

    fn retainRaw(raw: *anyopaque) void {
        const self: *RunResources = @ptrCast(@alignCast(raw));
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn releaseRaw(raw: *anyopaque) void {
        const self: *RunResources = @ptrCast(@alignCast(raw));
        self.release();
    }

    fn release(self: *RunResources) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.constraints) |constraints| constraints.release();
        if (self.servers) |servers| servers.release();
        if (self.skills) |*skills| skills.deinit();
        if (self.settings_arena) |*arena| arena.deinit();
        if (self.parent) |parent| parent.release();
        allocator.destroy(self);
    }

    fn fork(raw: *anyopaque, permission: *core.permission.PermissionContext) !core.tool_context.ResourceLease {
        const parent: *RunResources = @ptrCast(@alignCast(raw));
        const self = try create(parent.facade, parent.servers, null, parent.constraints);
        errdefer self.release();
        _ = parent.refs.fetchAdd(1, .monotonic);
        self.parent = parent;
        self.skills_view = parent.skills_view;
        try self.capturePermission(permission);
        permission.decision_override = .{ .ctx = self, .decideFn = decideDetached };
        return self.lease();
    }

    fn copyRules(arena: std.mem.Allocator, rules: []const core.permission_settings.Rule) ![]const core.permission_settings.Rule {
        const copies = try arena.alloc(core.permission_settings.Rule, rules.len);
        for (rules, copies) |rule, *copy| {
            const raw = try arena.dupe(u8, rule.raw);
            copy.* = .{ .raw = raw, .spec = try core.permission_rule_spec.parseRule(raw), .source = rule.source };
        }
        return copies;
    }

    fn copyStrings(arena: std.mem.Allocator, strings: []const []const u8) ![]const []const u8 {
        const copies = try arena.alloc([]const u8, strings.len);
        for (strings, copies) |string, *copy| copy.* = try arena.dupe(u8, string);
        return copies;
    }

    fn capturePermission(self: *RunResources, permission: *core.permission.PermissionContext) !void {
        self.settings_arena = .init(allocator);
        const arena = self.settings_arena.?.allocator();
        const lender = permission.inherited;
        if (lender) |lent| lent.mutex.lock();
        defer if (lender) |lent| lent.mutex.unlock();
        const source_settings = if (lender) |lent| lent.borrowedSettings() else permission.settings;
        if (source_settings) |settings| {
            const layers = try arena.alloc(core.permission_settings.Layer, settings.layers.len);
            for (settings.layers, layers) |layer, *copy| {
                copy.* = layer;
                copy.allow = try copyRules(arena, layer.allow);
                copy.ask = try copyRules(arena, layer.ask);
                copy.deny = try copyRules(arena, layer.deny);
                copy.additional_directories = try copyStrings(arena, layer.additional_directories);
            }
            self.settings_snapshot = .{ .allocator = arena, .layers = layers };
        }
        var snapshot = permission.scopedDerive(null);
        snapshot.inherited = null;
        snapshot.settings = if (self.settings_snapshot) |*settings| settings else null;
        snapshot.match_ctx.cwd = try arena.dupe(u8, permission.match_ctx.cwd);
        snapshot.match_ctx.project_root = try arena.dupe(u8, permission.match_ctx.project_root);
        snapshot.match_ctx.home = try arena.dupe(u8, permission.match_ctx.home);
        snapshot.match_ctx.additional_dirs = try copyStrings(arena, if (lender) |lent| lent.additional_dirs else permission.match_ctx.additional_dirs);
        permission.inherited = null;
        permission.settings = snapshot.settings;
        permission.match_ctx = snapshot.match_ctx;
        self.permission_snapshot = snapshot;
    }

    fn decideDetached(raw: *anyopaque, name: []const u8, arguments: []const u8, imported: core.permission.ImportedPermissionDecision) ?core.permission.PermissionResult {
        const self: *RunResources = @ptrCast(@alignCast(raw));
        const permission = self.permission_snapshot orelse return .deny;
        switch (imported.source()) {
            .core_safety, .active_skill, .session_memory => if (imported.resolved()) |decision| return if (decision == .ask) .deny else decision,
            .none, .settings => {},
        }
        const identity = self.facade.permissionToolIdentityFor(name, self.servers) catch return .deny;
        const rule_name = if (self.servers) |servers| mcp_configured.Surface.permissionRuleNameFor(allocator, servers, name) catch return .deny else null;
        defer if (rule_name) |owned| allocator.free(owned);
        var match = permission.match_ctx;
        match.alloc = allocator;
        const explicit = session_permission.evaluateExplicit(permission.settings, &match, rule_name orelse name, arguments);
        const digest = session_permission.digestCanonicalArguments(allocator, arguments, .{}) catch return .deny;
        var target = session_permission.deriveFileTarget(allocator, identity, arguments, .{
            .home = permission.match_ctx.home,
            .base_dir = permission.match_ctx.cwd,
            .resolve_relative = true,
        }) catch return .deny;
        defer if (target) |*value| value.deinit(allocator);
        const fallback: session_permission.Decision = if (identity.namespace == .builtin) .ask else externalModeFallback(permission.effectiveMode());
        const result = self.facade.permission_state.decide(identity, .{ .arguments_digest = digest, .file_target = if (target) |value| value.digest else null }, explicit, .{ .decision = fallback, .source = .mode_fallback }) catch return .deny;
        if (identity.namespace == .builtin and result.source == .mode_fallback) return null;
        return switch (result.decision) {
            .allow => .allow,
            .ask, .deny => .deny,
        };
    }

    fn decide(raw: *anyopaque, name: []const u8, arguments: []const u8, imported: core.permission.ImportedPermissionDecision) ?core.permission.PermissionResult {
        const self: *RunResources = @ptrCast(@alignCast(raw));
        return self.facade.permissionDecisionFor(null, name, arguments, imported, self.servers);
    }

    fn decideCall(raw: *anyopaque, tool_call_id: []const u8, name: []const u8, arguments: []const u8, imported: core.permission.ImportedPermissionDecision) ?core.permission.PermissionResult {
        const self: *RunResources = @ptrCast(@alignCast(raw));
        return self.facade.permissionDecisionFor(tool_call_id, name, arguments, imported, self.servers);
    }
};

const ConfiguredChanges = struct {
    session: *core.agent_session.AgentSession,
    servers: *const core.mcp_configured.Servers,
    sent: bool = false,

    fn hook(self: *ConfiguredChanges) core.tool_changes.Hook {
        return .{ .ctx = self, .refresh_fn = refresh };
    }

    fn refresh(raw: *anyopaque, gpa: std.mem.Allocator, _: ?*const core.util_abort.AbortSignal) core.tool_changes.Refresh {
        const self: *ConfiguredChanges = @ptrCast(@alignCast(raw));
        if (self.sent) return .{};
        const previous = self.session.configured_generation_seen;
        const source = if (previous != 0 and previous != self.servers.generation) self.servers.events.items else &.{};
        const events = gpa.alloc([]const u8, source.len) catch return .{};
        var copied: usize = 0;
        for (source, events) |line, *event| {
            event.* = gpa.dupe(u8, line) catch {
                for (events[0..copied]) |owned| gpa.free(owned);
                gpa.free(events);
                return .{};
            };
            copied += 1;
        }
        self.session.configured_generation_seen = self.servers.generation;
        self.sent = true;
        return .{ .events = events };
    }
};

const SkillBinding = struct {
    cell: *skill_catalog_handles.CatalogCell,
    selection: skill_availability.Selection,

    fn snapshot(self: *const SkillBinding) *const skill_catalog.Snapshot {
        return self.cell.snapshot;
    }

    fn view(self: *const SkillBinding) skill_availability.View {
        return .{ .selected = &self.selection };
    }

    fn deinit(
        self: *SkillBinding,
        catalogs: *skill_catalog_handles.RuntimeCatalogs,
    ) void {
        self.selection.deinit();
        catalogs.releaseSession(self.cell);
        self.* = undefined;
    }
};

fn createInitialSkillBinding(
    runtime: *AbiRuntime,
    workspace_scope_id: *const [64]u8,
    repository_scope_id: ?*const [64]u8,
    optional_host: ?*const skill_catalog_handles.HostCatalog,
    optional_spec: ?*const skill_availability.Spec,
) !?SkillBinding {
    var runtime_call = try runtime.catalogs.enterCall();
    defer runtime_call.deinit();
    if ((optional_host == null) != (optional_spec == null))
        return error.InvalidSkillBinding;
    const host = optional_host orelse return null;
    const spec = optional_spec.?;
    const cell = try runtime.catalogs.retainForSession(
        host,
        workspace_scope_id,
        repository_scope_id,
    );
    errdefer runtime.catalogs.releaseSession(cell);
    return .{
        .cell = cell,
        .selection = try skill_availability.Selection.init(
            allocator,
            cell.snapshot,
            spec.*,
        ),
    };
}

fn createInitialMcpSelection(
    runtime: *AbiRuntime,
    selectors: []const mcp_session.Selector,
    mode: mcp_session.BuildMode,
) !?mcp_session.Selection {
    if (selectors.len == 0) return null;
    const manager = if (runtime.mcp_manager) |*value| value else {
        return error.InvalidMcpBinding;
    };
    const snapshot = try manager.retainCurrent();
    defer snapshot.release();
    return try mcp_session.Selection.init(allocator, snapshot, selectors, mode);
}

/// Return the complete valid UTF-8 prefix only when the invalidity is an
/// incomplete final code point. An invalid lead byte, continuation byte, or
/// complete malformed sequence means the source itself is not UTF-8 and must
/// not be exposed as displayable text.
fn truncatedUtf8Prefix(bytes: []const u8) ?usize {
    var index: usize = 0;
    while (index < bytes.len) {
        const width: usize = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return null;
        if (width > bytes.len - index) return index;
        _ = std.unicode.utf8Decode(bytes[index..][0..width]) catch return null;
        index += width;
    }
    return bytes.len;
}

/// AgentCore's JSON boundary owns the UTF-8 constraint; Core file-change
/// evidence remains byte-preserving for its non-JSON consumers. Keep the
/// common path borrowed and allocation-free. Only a batch containing an
/// invalid unified diff receives a shallow record-array copy: an incomplete
/// trailing code point is removed, while intrinsically non-UTF-8 content is
/// omitted. In both cases `diff_complete` makes the evidence loss explicit.
fn sanitizeFileChangeRecords(
    event_allocator: std.mem.Allocator,
    changes: []const public_protocol.FileChangeRecord,
) error{OutOfMemory}!?[]public_protocol.FileChangeRecord {
    var has_invalid_diff = false;
    for (changes) |change| {
        if (change.unified_diff) |diff| {
            if (!std.unicode.utf8ValidateSlice(diff)) {
                has_invalid_diff = true;
                break;
            }
        }
    }
    if (!has_invalid_diff) return null;

    const sanitized = try event_allocator.dupe(public_protocol.FileChangeRecord, changes);
    for (sanitized) |*change| {
        const diff = change.unified_diff orelse continue;
        if (std.unicode.utf8ValidateSlice(diff)) continue;

        change.diff_complete = false;
        change.unified_diff = if (truncatedUtf8Prefix(diff)) |end|
            if (end == 0) null else diff[0..end]
        else
            null;
    }
    return sanitized;
}

fn encodePublicEventJson(
    event_allocator: std.mem.Allocator,
    event: public_protocol.CoreEvent,
) error{OutOfMemory}![]u8 {
    var normalized = event;
    var sanitized_changes: ?[]public_protocol.FileChangeRecord = null;
    defer if (sanitized_changes) |records| event_allocator.free(records);

    switch (normalized) {
        .file_changes => |*batch| {
            sanitized_changes = try sanitizeFileChangeRecords(event_allocator, batch.changes);
            if (sanitized_changes) |records| batch.changes = records;
        },
        else => {},
    }
    return stringifyJson(event_allocator, normalized);
}

const STOPPED_BY_FULL_DISK = "The disk was full, so this conversation stopped here. Free some space, then open it again.";

const AbiSession = struct {
    fn notifyClosing(raw: *anyopaque, reason: core.agent_session.ClosingReason) void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        const callback = self.callbacks.on_event orelse return;
        const json = switch (reason) {
            .destroy => "{\"background_host_calls_closing\":{\"reason\":\"destroy\"}}",
            .stop_background => "{\"background_host_calls_closing\":{\"reason\":\"stop_background\"}}",
        };
        if (callback(self.callbacks.ctx, null, view(json)) != wire.EVENT_CONTINUE) {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            self.facade_poisoned.store(true, .release);
        }
    }

    fn constraintFailed(raw: *anyopaque) void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
        self.facade_poisoned.store(true, .release);
        self.core_session.noteCallbackFailure();
    }

    const CallState = enum { idle, running, compacting, mutating, checkpointing, destroying };

    active_constraints: ?*run_constraints.Owned = null,
    callbacks: wire.SessionCallbacksV1,
    task_fingerprint: u64 = std.hash.Wyhash.hash(0, "[]"),
    callback_status: std.atomic.Value(u32),
    facade_poisoned: std.atomic.Value(bool),
    core_session: *core.agent_session.AgentSession,
    /// Null in narrow ABI unit fakes that do not own a Core Session.
    lifecycle_session: ?*core.agent_session.AgentSession = null,
    runtime: ?*AbiRuntime = null,
    workspace_scope_id: [64]u8 = [_]u8{0} ** 64,
    repository_scope_id: ?[64]u8 = null,
    skill_binding: ?SkillBinding = null,
    mcp_selection: ?mcp_session.Selection = null,
    mcp_residency: core.tools_dynamic.McpResidency = .{},
    mcp_residency_settled: bool = false,
    /// Borrowed only while one synchronous Run is admitted. Permission uses
    /// it to resolve the model-facing alias back to canonical MCP identity.
    active_mcp_environment: ?*const mcp_session.Environment = null,
    active_configured_surface: ?*const mcp_configured.Surface = null,
    /// The innermost synchronous fork projector supplies exact child
    /// tool-call identity to Permission provenance. Nested forks restore the
    /// outer projector when their own scope quiesces.
    active_permission_trace: ?*event_projection.Projector = null,
    /// Borrowed from the synchronous Run. Permission callbacks reserve a
    /// durable Session-rule delta through the same controller used by the
    /// Provider/Tool/MCP decorators before publishing allow_session or
    /// deny_session memory.
    active_budget_controller: ?*session_budget.Controller = null,
    /// Null only in narrow unit-test fakes. Every live Session created through
    /// the ABI owns exactly one immutable baseline frame.
    policy_root: ?*policy_frame.PolicyFrame = null,
    call_mutex: sync.Mutex = .{},
    call_state: CallState = .idle,
    hold: session_hold.Hold = .none,
    presence: session_presence.Publisher = .{},
    transcript_writer: ?core.transcript.Writer = null,
    auto_title: core.session_autotitle_runner.AutoTitleRunner = core.session_autotitle_runner.AutoTitleRunner.init(allocator),
    auto_title_enabled: bool = false,
    transcript_model: []u8 = &.{},
    last_transcript_outcome: session_authority.TranscriptPersistOutcome = .none,
    stopped_by_full_disk: std.atomic.Value(bool) = .init(false),
    teamwork: teamwork_session.State = .{},
    checkpoint_generation: u64 = 0,
    incremental_checkpoint: ?struct {
        digest: [32]u8,
        messages: session_checkpoint.MessagePrefix,
        shrink_epoch: u64,
        boundary: usize,
        inactive_bytes: u64,
        limits: session_checkpoint.Limits,
    } = null,
    policy_generation: u64 = 1,
    policy_fingerprint: session_permission.PolicyFingerprint = [_]u8{0} ** 32,
    catalog_generation: u64 = 0,
    metask_catalog_generation: u64 = 0,
    metask_catalog_synced: bool = false,
    metask_catalog_dirty: std.atomic.Value(bool) = .init(false),
    logical_origin: session_authority.LogicalOrigin = .fresh,
    restore_health: session_authority.RestoreHealth = .complete,
    invalidated_skill_authority: u32 = 0,
    invalidated_permission_rules: u32 = 0,
    invalidated_mcp_bindings: u32 = 0,
    authority_issues: ?session_authority.IssueLedger = null,
    permission_state: session_permission.State = .{
        .allocator = allocator,
        .policy_generation = 1,
    },
    permission_audit: ?session_permission.AuditTrail = null,
    permission_request_sequence: u64 = 0,
    pending_permission: ?PendingPermission = null,
    mode_changed_during_run_from: ?core.types.PermissionMode = null,
    run_thread: ?std.Thread.Id = null,
    // Keep narrow ABI fixtures safe by default as well as production sessions.
    // An omitted projector must still be a valid empty projector; otherwise
    // ReleaseSafe on Windows can interpret stack garbage as ArrayList state
    // when the first Run boundary calls begin().
    run_state_projector: run_state.Projector = run_state.Projector.init(allocator),
    /// A bounded RunState projection is an observation aid, not the run's
    /// execution channel.  Once its owned tool set cannot represent a new
    /// tool, stop projecting this run but keep delivering canonical events
    /// and let the synchronous RunResult close the run authoritatively.
    run_state_observation_disabled: bool = false,
    staged_permission_provenance: ?StagedPermissionProvenance = null,
    staged_permission_failure: u32 = wire.STATUS_OK,
    /// Unit-test seam for tests that invoke `permissionDecisionOverride`
    /// directly without going through `permission.checkPermissionClassified`.
    /// Production Sessions always leave this false so staging fails closed.
    direct_decision_publishes_for_test: bool = false,
    budget_state: session_budget.SessionState = .{
        .profile = .{},
    },
    last_terminal_kind: session_checkpoint.TerminalKind = .none,
    last_terminal_id: u64 = 0,
    /// The Session's prompt profile as its checkpoint section (#184); empty
    /// without a profile. Kept encoded so every durable-usage measurement
    /// counts it without re-encoding.
    prompt_checkpoint_section: []u8 = &.{},

    const PendingPermission = struct {
        tool_namespace: session_permission.ToolNamespace,
        tool_name: []const u8,
        binding: [32]u8,
        arguments_digest: session_permission.ArgumentsDigest,
        source: session_permission.DecisionSource,
        stages_provenance: bool = true,
        tool_call_id_bytes: [session_permission.MAX_TOOL_CALL_ID_BYTES]u8 = undefined,
        tool_call_id_len: usize = 0,

        fn toolCallId(self: *const PendingPermission) ?[]const u8 {
            if (self.tool_call_id_len == 0) return null;
            return self.tool_call_id_bytes[0..self.tool_call_id_len];
        }

        fn matches(
            self: *const PendingPermission,
            tool: session_permission.ToolIdentity,
            digest: session_permission.ArgumentsDigest,
        ) bool {
            return self.tool_namespace == tool.namespace and
                std.mem.eql(u8, self.tool_name, tool.name) and
                std.mem.eql(u8, &self.binding, &tool.binding) and
                std.mem.eql(u8, &self.arguments_digest, &digest);
        }
    };

    /// One synchronous Permission check is followed by exactly one internal
    /// `policy_decision` event before the loop examines the next tool.  Keep
    /// the canonical receipt here until that existing event boundary delivers
    /// it through AgentSession's fatal-aware EventSink.
    const StagedPermissionProvenance = struct {
        model_tool_name: []const u8,
        source: session_permission.DecisionSource,
        matched_rule_id: ?session_permission.RuleId = null,
        session_id: core.session_id.SessionId,
        run_id: u64,
        /// Owned by the staged receipt. Callback requests are allocated from a
        /// short-lived response arena, so the exact identity must be retained
        /// until the corresponding policy event arrives.
        tool_call_id: ?[]u8 = null,
        request_id: ?session_permission.PermissionRequestId = null,
        tool: session_permission.ToolIdentity,
        arguments_digest: session_permission.ArgumentsDigest,
        policy_generation: u64,
        used_session_rule: bool = false,
        callback_outcome: ?session_permission.CallbackOutcome = null,
        response: ?session_permission.Response = null,
        prepared_audit: ?session_permission.OwnedProvenance = null,
    };

    fn clearStagedPermission(self: *AbiSession) void {
        if (self.staged_permission_provenance) |*staged| {
            if (staged.tool_call_id) |owned| allocator.free(owned);
            if (staged.prepared_audit) |*prepared| {
                if (self.permission_audit) |*audit|
                    audit.discard(prepared)
                else {
                    // The prepared receipt owns its strings independently of
                    // the trail. Recover safely even if a future lifecycle
                    // change violates the expected audit/staging coupling.
                    prepared.deinit(allocator);
                    self.recordCallbackStatus(wire.STATUS_INTERNAL_ERROR);
                }
            }
        }
        self.staged_permission_provenance = null;
        self.staged_permission_failure = wire.STATUS_OK;
    }

    fn permissionDecisionOverride(
        raw: *anyopaque,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: core.permission.ImportedPermissionDecision,
    ) ?core.permission.PermissionResult {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        return self.permissionDecisionFor(null, tool_name, arguments_json, imported, null);
    }

    fn permissionCallDecisionOverride(
        raw: *anyopaque,
        tool_call_id: []const u8,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: core.permission.ImportedPermissionDecision,
    ) ?core.permission.PermissionResult {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        return self.permissionDecisionFor(tool_call_id, tool_name, arguments_json, imported, null);
    }

    fn permissionDecisionFor(self: *AbiSession, tool_call_id: ?[]const u8, tool_name: []const u8, arguments_json: []const u8, imported: core.permission.ImportedPermissionDecision, configured: ?*const core.mcp_configured.Servers) ?core.permission.PermissionResult {
        self.publishModeChangedDuringRun() catch |err| {
            self.recordCallbackStatus(if (err == error.OutOfMemory) wire.STATUS_OUT_OF_MEMORY else wire.STATUS_RESOURCE_LIMIT);
            return .deny;
        };
        const on_run_thread = self.ownsPermissionStaging();
        const publishes = core.permission.currentPublishesPolicyDecision() orelse self.direct_decision_publishes_for_test;
        const stages = on_run_thread and publishes;
        const tracks_pending = on_run_thread and (publishes or tool_call_id != null);
        if (tracks_pending) self.pending_permission = null;
        const mcp_entry = if (self.active_mcp_environment) |mcp_bound|
            mcp_bound.findModelTool(tool_name)
        else
            null;
        const explicit_name_owned = if (mcp_entry) |entry|
            entry.permissionRuleName(allocator) catch return .deny
        else if (configured) |servers|
            mcp_configured.Surface.permissionRuleNameFor(allocator, servers, tool_name) catch return .deny
        else
            null;
        defer if (explicit_name_owned) |name| allocator.free(name);
        const explicit_name = explicit_name_owned orelse tool_name;
        const tool = self.permissionToolIdentityFor(tool_name, configured) catch return .deny;
        const digest = session_permission.digestCanonicalArguments(
            allocator,
            arguments_json,
            .{},
        ) catch return .deny;
        if (mcp_entry != null) {
            const validation = self.active_mcp_environment.?.validateInvocation(
                tool_name,
                arguments_json,
            );
            switch (validation) {
                .valid => {},
                .invalid => |issue| {
                    if (stages) self.stagePermissionDecision(tool_call_id, tool_name, tool, digest, .{
                        .decision = .deny,
                        .source = .core_safety,
                    });
                    if (issue == .resource_limit) {
                        self.recordCallbackStatus(wire.STATUS_RESOURCE_LIMIT);
                        if (stages) self.staged_permission_failure = wire.STATUS_RESOURCE_LIMIT;
                    }
                    return .deny;
                },
                .out_of_memory => {
                    if (stages) self.stagePermissionDecision(tool_call_id, tool_name, tool, digest, .{
                        .decision = .deny,
                        .source = .core_safety,
                    });
                    self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
                    if (stages) self.staged_permission_failure = wire.STATUS_OUT_OF_MEMORY;
                    return .deny;
                },
            }
        }
        const permission_context = &self.core_session.permission_ctx;
        const active_ctx = core.permission.currentDecisionContext();
        const use_active_match = active_ctx != null and active_ctx.?.match_ctx.cwd.len > 0;
        // When invoked outside checkPermission on a borrower Session, hold the
        // lender lock across evaluateExplicit so borrowed settings and
        // additional_dirs cannot be freed concurrently. Inside checkPermission,
        // permission.zig already holds lent.mutex and populated active_ctx.
        const direct_lender = if (active_ctx == null) permission_context.inherited else null;
        if (direct_lender) |lent| lent.mutex.lock();
        defer if (direct_lender) |lent| lent.mutex.unlock();
        const settings = if (active_ctx) |dctx|
            dctx.settings
        else if (direct_lender) |lent|
            lent.borrowedSettings()
        else
            permission_context.settings;
        var match_context = if (use_active_match)
            active_ctx.?.match_ctx
        else blk: {
            var live = self.core_session.permissionMatchContext();
            if (active_ctx) |dctx| {
                live.additional_dirs = dctx.match_ctx.additional_dirs;
            } else if (direct_lender) |lent| {
                live.additional_dirs = lent.additional_dirs;
            } else if (stages) {
                live.additional_dirs = permission_context.match_ctx.additional_dirs;
            }
            break :blk live;
        };
        if (match_context.alloc == null)
            match_context.alloc = self.core_session.permission_ctx.allocator;
        const imported_decision = imported.resolved();
        const imported_source = imported.source();
        const shared_source: ?session_permission.DecisionSource = switch (imported_source) {
            .core_safety => .core_safety,
            .active_skill => .active_skill,
            .session_memory => .session_deny,
            .none, .settings => null,
        };
        const is_shared_ceiling = shared_source != null;
        const explicit: session_permission.ExplicitAction = if (is_shared_ceiling)
            switch (imported_decision.?) {
                .deny => .deny,
                .ask => .ask,
                .allow => .allow,
            }
        else if (settings != null)
            session_permission.evaluateExplicit(
                settings,
                &match_context,
                explicit_name,
                arguments_json,
            )
        else if (imported_decision) |decision| switch (decision) {
            .deny => .deny,
            .ask => .ask,
            .allow => .allow,
        } else .undecided;
        // The mode decisions run under: one the Session's settings disable is
        // decided as `default` (decision.effectiveMode), here as in the shared layer.
        const stored_mode = permission_context.modeValue();
        const permission_mode = if (settings != null and !settings.?.allowsMode(stored_mode)) .default else stored_mode;
        const external_fallback: session_permission.Decision = if (tool.namespace == .builtin)
            .ask
        else
            externalModeFallback(permission_mode);
        var file_target = session_permission.deriveFileTarget(
            allocator,
            tool,
            arguments_json,
            if (use_active_match) .{
                .home = if (match_context.home.len > 0) match_context.home else self.core_session.workspace.home,
                .base_dir = match_context.cwd,
                .resolve_relative = true,
            } else self.fileTargetContext(),
        ) catch return .deny;
        defer if (file_target) |*target| target.deinit(allocator);
        var result = if (is_shared_ceiling)
            session_permission.DecisionResult{
                .decision = switch (imported_decision.?) {
                    .deny => .deny,
                    .ask => .ask,
                    .allow => .allow,
                },
                .source = shared_source.?,
            }
        else if (explicit == .undecided and tool.namespace != .mcp and
            self.core_session.session_rules.decisionFor(tool_name) == .allow)
            session_permission.DecisionResult{ .decision = .allow, .source = .session_allow }
        else
            self.permission_state.decide(
                tool,
                .{
                    .arguments_digest = digest,
                    .file_target = if (file_target) |target| target.digest else null,
                },
                explicit,
                .{ .decision = external_fallback, .source = .mode_fallback },
            ) catch return .deny;
        const suppress_prompt = permission_mode == .dont_ask and
            result.decision == .ask;
        if (suppress_prompt) result.decision = .deny;
        if (tracks_pending and result.decision == .ask) {
            self.pending_permission = .{
                .tool_namespace = tool.namespace,
                .tool_name = tool.name,
                .binding = tool.binding,
                .arguments_digest = digest,
                .source = result.source,
                .stages_provenance = stages,
            };
            if (tool_call_id) |id| if (id.len <= session_permission.MAX_TOOL_CALL_ID_BYTES) {
                const pending = &self.pending_permission.?;
                @memcpy(pending.tool_call_id_bytes[0..id.len], id);
                pending.tool_call_id_len = id.len;
            };
        }
        const delegates_builtin_classification = !suppress_prompt and
            result.source == .mode_fallback and
            tool.namespace == .builtin;
        if (stages) self.stagePermissionDecision(
            tool_call_id,
            tool_name,
            tool,
            digest,
            if (delegates_builtin_classification) .{
                .decision = result.decision,
                .source = .builtin_classification,
            } else result,
        );
        if (suppress_prompt) return .deny;
        // Built-ins retain the Core's read/edit/risk classification. Host and
        // MCP identities are intentionally unknown to that product-level
        // classifier, so AgentCore must finish their conservative mode
        // fallback here instead of letting an unknown alias become read-only.
        if (delegates_builtin_classification)
            return null;
        return switch (result.decision) {
            .deny => .deny,
            .ask => .ask,
            .allow => .allow,
        };
    }

    /// The path context Write and Edit run with in this Session (the Core
    /// tool context: Workspace root as cwd, relative paths resolved, Workspace
    /// home for `~`), so a file-target grant names the file the tool opens.
    fn fileTargetContext(self: *const AbiSession) core.tool_file_target.Context {
        return .{
            .home = self.core_session.workspace.home,
            .base_dir = self.core_session.workingRoot(),
            .resolve_relative = true,
        };
    }

    fn teamworkPermissionOverride(self: *AbiSession) core.permission.PermissionDecisionOverride {
        return .{
            .ctx = self,
            .decideFn = AbiSession.decideTeamworkSeat,
        };
    }

    /// Seat-aware permission evaluator for teamwork seats and the isolated
    /// verifier auditor. Evaluates explicit path rules and file-target grants
    /// against the seat's own `match_ctx` (never the parent Session's mutable
    /// `match_ctx` / `workingRoot`), never touches root-Run staging or pending
    /// prompts, and turns any `.ask` into `.deny`.
    fn decideTeamworkSeat(
        raw: *anyopaque,
        tool_name: []const u8,
        arguments_json: []const u8,
        imported: core.permission.ImportedPermissionDecision,
    ) ?core.permission.PermissionResult {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        switch (imported.source()) {
            .core_safety, .active_skill, .session_memory => if (imported.resolved()) |decision| return if (decision == .ask) .deny else decision,
            .none, .settings => {},
        }
        const identity = self.permissionSessionToolIdentity(tool_name) catch return .deny;
        const active_ctx = core.permission.currentDecisionContext();
        var match: core.permission.MatchContext = if (active_ctx) |dctx| blk: {
            if (dctx.match_ctx.cwd.len > 0) break :blk dctx.match_ctx;
            break :blk self.core_session.permissionMatchContext();
        } else self.core_session.permissionMatchContext();
        if (match.alloc == null) match.alloc = allocator;
        const direct_lender = if (active_ctx == null) self.core_session.permission_ctx.inherited else null;
        if (direct_lender) |lent| lent.mutex.lock();
        defer if (direct_lender) |lent| lent.mutex.unlock();
        const settings = if (active_ctx) |dctx|
            dctx.settings
        else if (direct_lender) |lent|
            lent.borrowedSettings()
        else
            self.core_session.permission_ctx.settings;
        const explicit = session_permission.evaluateExplicit(settings, &match, tool_name, arguments_json);
        const digest = session_permission.digestCanonicalArguments(allocator, arguments_json, .{}) catch return .deny;
        var target = session_permission.deriveFileTarget(allocator, identity, arguments_json, .{
            .home = if (match.home.len > 0) match.home else self.core_session.workspace.home,
            .base_dir = match.cwd,
            .resolve_relative = true,
        }) catch return .deny;
        defer if (target) |*value| value.deinit(allocator);
        const effective_mode = if (active_ctx) |dctx|
            core.permission.effectiveMode(dctx.mode, settings)
        else
            self.core_session.permission_ctx.effectiveMode();
        const fallback: session_permission.Decision = if (identity.namespace == .builtin)
            .ask
        else
            externalModeFallback(effective_mode);
        const session_rules = if (active_ctx) |dctx| dctx.session_rules else null;
        const result = if (explicit == .undecided and identity.namespace != .mcp and
            session_rules != null and session_rules.?.decisionFor(tool_name) == .allow)
            session_permission.DecisionResult{ .decision = .allow, .source = .session_allow }
        else
            self.permission_state.decide(
                identity,
                .{
                    .arguments_digest = digest,
                    .file_target = if (target) |value| value.digest else null,
                },
                explicit,
                .{ .decision = fallback, .source = .mode_fallback },
            ) catch return .deny;
        if (identity.namespace == .builtin and result.source == .mode_fallback) return null;
        return switch (result.decision) {
            .allow => .allow,
            .ask, .deny => .deny,
        };
    }

    fn permissionToolIdentity(
        self: *AbiSession,
        tool_name: []const u8,
    ) session_permission.Error!session_permission.ToolIdentity {
        return self.permissionToolIdentityFor(tool_name, if (self.active_configured_surface) |surface| surface.servers else null);
    }

    fn permissionSessionToolIdentity(
        self: *AbiSession,
        tool_name: []const u8,
    ) session_permission.Error!session_permission.ToolIdentity {
        // The model-facing Skill tool is AgentCore-owned but materialized
        // outside Core's immutable Runtime catalog. It remains once-only until
        // its selected catalog revision is incorporated into a Session rule
        // candidate during the Permission checkpoint child.
        if (std.mem.eql(u8, tool_name, model_skill_tool.TOOL_NAME))
            return .{ .namespace = .builtin, .name = model_skill_tool.TOOL_NAME };
        const entry = self.core_session.tools.find(tool_name) orelse {
            const implied = core.agent_session.impliedPermissionTool(tool_name) orelse return error.InvalidIdentity;
            if (self.core_session.tools.find(implied.by) == null) return error.InvalidIdentity;
            return .{ .namespace = .builtin, .name = implied.name };
        };
        return switch (entry.executor) {
            .builtin => if (session_permission.isKnownBuiltin(tool_name))
                .{ .namespace = .builtin, .name = entry.definition.name }
            else
                error.InvalidIdentity,
            .host_sync => |host| blk: {
                const abi_tool: *AbiHostTool = @ptrCast(@alignCast(host.ctx));
                break :blk .{
                    .namespace = .host,
                    .name = entry.definition.name,
                    .binding = abi_tool.binding,
                };
            },
            .host_stream => |host| blk: {
                const abi_tool: *AbiHostStreamTool = @ptrCast(@alignCast(host.ctx));
                break :blk .{
                    .namespace = .host,
                    .name = entry.definition.name,
                    .binding = abi_tool.binding,
                };
            },
            .isolated => |isolated| .{
                // Process tools are external Host authority, but unlike an
                // in-process callback their binding is derived from the
                // pinned package/executable/schema during Runtime staging.
                .namespace = .host,
                .name = entry.definition.name,
                .binding = isolated.authority_binding,
            },
        };
    }

    fn permissionToolIdentityFor(self: *AbiSession, tool_name: []const u8, configured: ?*const core.mcp_configured.Servers) session_permission.Error!session_permission.ToolIdentity {
        if (configured) |servers|
            if (try mcp_configured.Surface.permissionIdentityFor(allocator, servers, tool_name)) |identity| return identity;
        if (self.active_mcp_environment) |mcp_bound|
            if (mcp_bound.findModelTool(tool_name)) |entry|
                return entry.permissionIdentity();
        return self.permissionSessionToolIdentity(tool_name);
    }

    fn copyPermissionToolCallId(
        self: *AbiSession,
        output_allocator: std.mem.Allocator,
        tool_name: []const u8,
        arguments_json: []const u8,
    ) session_permission.Error![]u8 {
        if (self.active_permission_trace) |trace|
            return trace.copyToolCallId(
                output_allocator,
                tool_name,
                arguments_json,
            ) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidIdentity => error.InvalidIdentity,
            };
        self.core_session.conversation.lockSnapshot();
        defer self.core_session.conversation.unlockSnapshot();
        const messages = self.core_session.conversation.messages.items;
        if (messages.len == 0) return error.InvalidIdentity;
        const latest = messages[messages.len - 1];
        var match: ?[]const u8 = null;
        for (latest.blocks) |block| switch (block) {
            .tool_use => |tool_use| {
                // The Conversation keeps the model's bytes; the permission
                // path asks with the admitted canonical spelling (#494).
                if (!(event_projection.isToolCall(output_allocator, tool_use.id, tool_use.name, tool_use.input, tool_name, arguments_json) catch
                    return error.OutOfMemory)) continue;
                // The old UiRequest omits tool_call_id. Ambiguous identical
                // calls must fail closed; guessing would bind approval to the
                // wrong operation. The R6 public DTO removes this scan.
                if (match != null) return error.InvalidIdentity;
                match = tool_use.id;
            },
            else => {},
        };
        const found = match orelse return error.InvalidIdentity;
        if (found.len == 0 or found.len > session_permission.MAX_TOOL_CALL_ID_BYTES)
            return error.InvalidIdentity;
        return output_allocator.dupe(u8, found) catch error.OutOfMemory;
    }

    fn permissionForkOwner(self: *AbiSession) child_permission.Owner {
        return .{
            .parent = &self.core_session.permission_ctx,
            .ctx = self,
            .swap_trace_fn = swapPermissionTrace,
            .clear_pending_fn = clearPendingPermission,
        };
    }

    fn swapPermissionTrace(
        raw: *anyopaque,
        replacement: ?*event_projection.Projector,
    ) ?*event_projection.Projector {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        const previous = self.active_permission_trace;
        self.active_permission_trace = replacement;
        return previous;
    }

    fn clearPendingPermission(raw: *anyopaque) void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        self.pending_permission = null;
    }

    fn isRunToolCall(self: *AbiSession, tool_call_id: []const u8) bool {
        if (self.active_permission_trace != null) return true;
        self.core_session.conversation.lockSnapshot();
        defer self.core_session.conversation.unlockSnapshot();
        const messages = self.core_session.conversation.messages.items;
        if (messages.len == 0) return false;
        for (messages[messages.len - 1].blocks) |block| switch (block) {
            .tool_use => |tool_use| {
                if (std.mem.eql(u8, tool_use.id, tool_call_id)) return true;
                if (std.mem.startsWith(u8, tool_call_id, tool_use.id) and
                    std.mem.startsWith(u8, tool_call_id[tool_use.id.len..], "/js/")) return true;
            },
            else => {},
        };
        return false;
    }

    fn ownsPermissionStaging(self: *AbiSession) bool {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        const run_thread = self.run_thread orelse return false;
        return run_thread == std.Thread.getCurrentId();
    }

    fn stagePermissionDecision(
        self: *AbiSession,
        tool_call_id: ?[]const u8,
        model_tool_name: []const u8,
        tool: session_permission.ToolIdentity,
        digest: session_permission.ArgumentsDigest,
        result: session_permission.DecisionResult,
    ) void {
        self.clearStagedPermission();
        if (self.permission_audit == null and self.callbacks.on_event == null) {
            return;
        }
        const run_id = self.core_session.active_run_id;
        if (run_id == 0) {
            return;
        }
        const owned_call_id: ?[]u8 = if (tool_call_id) |id| if (id.len != 0 and id.len <= session_permission.MAX_TOOL_CALL_ID_BYTES)
            allocator.dupe(u8, id) catch {
                self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
                self.staged_permission_failure = wire.STATUS_OUT_OF_MEMORY;
                return;
            }
        else
            null else null;
        self.staged_permission_provenance = .{
            .tool_call_id = owned_call_id,
            .model_tool_name = model_tool_name,
            .source = result.source,
            .matched_rule_id = result.matched_rule_id,
            .session_id = self.core_session.session_id,
            .run_id = run_id,
            .tool = tool,
            .arguments_digest = digest,
            .policy_generation = self.policy_generation,
            .used_session_rule = result.used_session_rule,
        };
    }

    fn publishStagedPermission(
        self: *AbiSession,
        session_id: core.session_id.SessionId,
        run_id: u64,
        event: core.protocol.ui_event.CoreEvent,
    ) bool {
        const policy = switch (event) {
            .policy_decision => |value| value,
            else => return true,
        };
        self.pending_permission = null;
        if (self.staged_permission_failure != wire.STATUS_OK) {
            self.staged_permission_failure = wire.STATUS_OK;
            return false;
        }
        var staged = self.staged_permission_provenance orelse return true;
        self.staged_permission_provenance = null;
        defer if (staged.tool_call_id) |owned| allocator.free(owned);
        defer if (staged.prepared_audit) |*prepared| {
            if (self.permission_audit) |*audit| audit.discard(prepared);
        };
        if (staged.tool_call_id) |staged_id| if (!std.mem.eql(u8, staged_id, policy.id) and !self.isRunToolCall(staged_id)) {
            if (staged.prepared_audit) |*prepared| {
                if (self.permission_audit) |*audit| {
                    audit.commit(prepared);
                    staged.prepared_audit = null;
                }
            }
            return true;
        };
        if (!std.mem.eql(u8, staged.session_id.asSlice(), session_id.asSlice()) or
            staged.run_id != run_id or
            !std.mem.eql(u8, staged.model_tool_name, policy.tool) or
            (staged.tool_call_id != null and
                !std.mem.eql(u8, staged.tool_call_id.?, policy.id)))
        {
            self.recordCallbackStatus(wire.STATUS_INTERNAL_ERROR);
            return false;
        }
        const provenance = session_permission.Provenance{
            .decision = if (policy.allowed) .allow else .deny,
            .source = staged.source,
            .matched_rule_id = staged.matched_rule_id,
            .session_id = session_id,
            .run_id = run_id,
            .tool_call_id = policy.id,
            .request_id = staged.request_id,
            .tool = staged.tool,
            .arguments_digest = staged.arguments_digest,
            .policy_generation = staged.policy_generation,
            .used_session_rule = staged.used_session_rule,
            .callback_outcome = staged.callback_outcome,
            .response = staged.response,
        };
        if (self.permission_audit) |*audit| {
            if (staged.prepared_audit) |*prepared| {
                prepared.decision = provenance.decision;
                audit.commit(prepared);
                staged.prepared_audit = null;
            } else audit.append(provenance) catch |err| {
                self.recordCallbackStatus(if (err == error.OutOfMemory)
                    wire.STATUS_OUT_OF_MEMORY
                else
                    wire.STATUS_INTERNAL_ERROR);
                return false;
            };
        }
        self.emitPermissionProvenance(provenance) catch return false;
        return true;
    }

    fn emitPermissionProvenance(
        self: *AbiSession,
        provenance: session_permission.Provenance,
    ) session_permission.Error!void {
        const callback = self.callbacks.on_event orelse return;
        const binding_hex = std.fmt.bytesToHex(provenance.tool.binding, .lower);
        const digest_hex = std.fmt.bytesToHex(provenance.arguments_digest, .lower);
        var matched_rule_hex: [session_permission.RULE_ID_BYTES * 2]u8 = undefined;
        const matched_rule_id: ?[]const u8 = if (provenance.matched_rule_id) |value| blk: {
            matched_rule_hex = std.fmt.bytesToHex(value, .lower);
            break :blk &matched_rule_hex;
        } else null;
        var request_hex: [session_permission.REQUEST_ID_BYTES * 2]u8 = undefined;
        const request_id: ?[]const u8 = if (provenance.request_id) |value| blk: {
            request_hex = std.fmt.bytesToHex(value, .lower);
            break :blk &request_hex;
        } else null;
        const dto = public_protocol.PermissionProvenance{
            .decision = switch (provenance.decision) {
                .deny => .deny,
                .ask => .ask,
                .allow => .allow,
            },
            .source = switch (provenance.source) {
                .core_safety => .core_safety,
                .active_skill => .active_skill,
                .explicit_deny => .explicit_deny,
                .session_deny => .session_deny,
                .explicit_ask => .explicit_ask,
                .explicit_allow => .explicit_allow,
                .session_allow => .session_allow,
                .builtin_classification => .builtin_classification,
                .mode_fallback => .mode_fallback,
                .callback => .callback,
            },
            .matched_rule_id = matched_rule_id,
            .session_id = provenance.session_id.asSlice(),
            .run_id = provenance.run_id,
            .tool_call_id = provenance.tool_call_id,
            .request_id = request_id,
            .tool = .{
                .namespace = switch (provenance.tool.namespace) {
                    .builtin => .builtin,
                    .host => .host,
                    .mcp => .mcp,
                },
                .name = provenance.tool.name,
                .binding = &binding_hex,
            },
            .canonical_arguments_digest = &digest_hex,
            .policy_generation = provenance.policy_generation,
            .used_session_rule = provenance.used_session_rule,
            .callback_outcome = if (provenance.callback_outcome) |value| switch (value) {
                .answered => .answered,
                .user_cancelled => .user_cancelled,
                .unavailable => .unavailable,
                .contract_failure => .contract_failure,
            } else null,
            .response = if (provenance.response) |value| switch (value) {
                .deny_once => .deny_once,
                .deny_session => .deny_session,
                .allow_once => .allow_once,
                .allow_session => .allow_session,
                .deny_tool => .deny_tool,
                .allow_tool => .allow_tool,
            } else null,
        };
        const json = stringifyJson(
            allocator,
            public_protocol.CoreEvent{ .permission_provenance = dto },
        ) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return error.OutOfMemory;
        };
        defer allocator.free(json);
        const identity = core.agent_session.RunIdentity{
            .session_id = provenance.session_id,
            .run_id = provenance.run_id,
        };
        const run = self.runContext(&identity);
        if (callback(self.callbacks.ctx, &run, view(json)) != wire.EVENT_CONTINUE) {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            return error.InvalidResponse;
        }
    }

    fn handle(self: *AbiSession) *wire.SessionHandle {
        return @ptrCast(self);
    }

    fn runContext(self: *AbiSession, identity: *const core.agent_session.RunIdentity) wire.RunContextV1 {
        return makeRunContext(self.handle(), identity, "");
    }

    fn emitRunStateSnapshot(self: *AbiSession, session_id: core.session_id.SessionId, run_id: u64) bool {
        const callback = self.callbacks.on_event orelse return true;
        const snapshot = self.run_state_projector.nextSnapshot() catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return false;
        };
        defer allocator.free(snapshot.in_flight_tools);
        const json = stringifyJson(
            allocator,
            public_protocol.CoreEvent{ .run_state = snapshot },
        ) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return false;
        };
        defer allocator.free(json);
        const identity = core.agent_session.RunIdentity{ .session_id = session_id, .run_id = run_id };
        const run = self.runContext(&identity);
        if (callback(self.callbacks.ctx, &run, view(json)) != wire.EVENT_CONTINUE) {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            self.core_session.noteCallbackFailure();
            return false;
        }
        return true;
    }

    /// The Run's one `model_error` (issue #408), from the failure it recorded,
    /// before its terminal `run_state`. A Run that reached STOP_API_ERROR
    /// without entering the loop (a refused generated prompt) recorded none and
    /// says that it does not know. A Host rejecting it is a callback failure,
    /// like any snapshot.
    fn emitModelError(self: *AbiSession, session_id: core.session_id.SessionId, run_id: u64) bool {
        const callback = self.callbacks.on_event orelse return true;
        var fallback: core.api_model_error.Detail = undefined;
        const detail: *const core.api_model_error.Detail = if (self.core_session.last_model_error) |*recorded| recorded else blk: {
            core.api_model_error.Detail.unknownFailure(&fallback);
            break :blk &fallback;
        };
        const json = stringifyJson(
            allocator,
            public_protocol.CoreEvent{ .model_error = publicModelError(run_id, detail.view()) },
        ) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return false;
        };
        defer allocator.free(json);
        const identity = core.agent_session.RunIdentity{ .session_id = session_id, .run_id = run_id };
        const run = self.runContext(&identity);
        if (callback(self.callbacks.ctx, &run, view(json)) != wire.EVENT_CONTINUE) {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            self.core_session.noteCallbackFailure();
            return false;
        }
        return true;
    }

    fn observeRunState(self: *AbiSession, session_id: core.session_id.SessionId, run_id: u64, event: core.protocol.ui_event.CoreEvent) bool {
        if (self.run_state_projector.run_id != run_id) {
            self.run_state_observation_disabled = false;
            self.run_state_projector.begin(run_id);
            if (!self.emitRunStateSnapshot(session_id, run_id)) return false;
        }
        if (self.run_state_observation_disabled) return true;
        var changed = false;
        switch (event) {
            .progress => |value| {
                changed = self.run_state_projector.observeProgress(value.turn, value.tool_calls);
                if (self.run_state_projector.inFlightCount() == 0)
                    changed = self.run_state_projector.setPhase(.generating) or changed;
            },
            .stream_begin => {
                if (self.run_state_projector.inFlightCount() == 0)
                    changed = self.run_state_projector.setPhase(.generating);
            },
            .tool_start => |value| {
                const added = self.run_state_projector.addTool(value.id, value.name) catch |err| switch (err) {
                    error.ResourceLimit => {
                        self.run_state_observation_disabled = true;
                        return true;
                    },
                    error.OutOfMemory => {
                        self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
                        return false;
                    },
                };
                changed = self.run_state_projector.setPhase(.executing_tools) or added;
            },
            .tool_result => |value| {
                const removed = self.run_state_projector.removeTool(value.id);
                changed = removed;
                if (self.run_state_projector.inFlightCount() == 0)
                    changed = self.run_state_projector.setPhase(.generating) or changed;
            },
            .retry_notice => {
                changed = self.run_state_projector.setPhase(.retrying);
            },
            .ui_request_pending => {
                changed = self.run_state_projector.setPhase(.waiting_ui);
            },
            .ui_request_resolved => {
                changed = if (self.run_state_projector.inFlightCount() > 0)
                    self.run_state_projector.setPhase(.executing_tools)
                else
                    self.run_state_projector.setPhase(.generating);
            },
            .diag_compact_request => |value| {
                _ = value;
            },
            .diag_compact_begin => {
                changed = self.run_state_projector.setPhase(.compacting);
            },
            .diag_compact_end => {
                if (self.run_state_projector.phase == .compacting)
                    changed = self.run_state_projector.setPhase(.generating);
            },
            .diag_run_end => {
                // The loop's own stop reason is not final: an abort accepted
                // from this very `finalizing` callback still rewrites the Run's
                // result to `aborted` in finishRunLifecycle, and a failure after
                // the loop poisons it. The terminal snapshot is therefore
                // published once by `sessionRunInput` from the returned
                // execution; here the Run only enters `finalizing`.
                changed = self.run_state_projector.setPhase(.finalizing);
            },
            else => {},
        }
        if (!changed) return true;
        return self.emitRunStateSnapshot(session_id, run_id);
    }

    fn runWaiting(raw: *anyopaque, session_id: core.session_id.SessionId, run_id: u64, reason: ?core.agent_session.RunWaitReason) bool {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        if (self.run_state_projector.run_id != run_id or self.run_state_observation_disabled) return true;
        const changed = if (reason) |waiting_for| switch (waiting_for) {
            .knowledge_graph => self.run_state_projector.setWaiting(.knowledge_graph),
        } else self.run_state_projector.setPhase(.starting);
        if (!changed) return true;
        return self.emitRunStateSnapshot(session_id, run_id);
    }

    fn startRunState(self: *AbiSession, session_id: core.session_id.SessionId, run_id: u64) bool {
        // `startRunState` establishes the new run id before the first event
        // reaches observeRunState, so the run boundary must reset observation
        // degradation here rather than relying on the projector mismatch path.
        self.run_state_observation_disabled = false;
        self.run_state_projector.begin(run_id);
        return self.emitRunStateSnapshot(session_id, run_id);
    }

    /// Terminal closure for an admitted Run, published from the **returned**
    /// execution so it carries the Run's final stop reason: the loop's
    /// run_done only reaches `finalizing`, because an abort accepted from that
    /// very callback still rewrites the result to `aborted`. It also covers
    /// Runs that never ran the loop — the multimodal root record could not be
    /// built, a Skill was aborted during activation, budget reconciliation
    /// produced a synthetic completion. While the observation channel stays
    /// usable, every started Run ends with exactly one terminal snapshot;
    /// otherwise a Host watching `run_state` sees it stuck in `starting` or
    /// `finalizing`. (A Host that rejected an earlier snapshot, or a snapshot
    /// that cannot be built, ends the Run as a callback failure instead — no
    /// terminal can be delivered then.) Degraded tool-set observation does not
    /// suppress it (`closeForTerminal` clears the tool set, so the snapshot is
    /// bounded). Returns false when the Host rejected the snapshot, when it
    /// could not be built, **or when a callback failure is already
    /// recorded** — `callback_status` is sticky and keeps the first one,
    /// whether a rejected snapshot or public event, an unbuildable payload, an
    /// internal publication step (permission provenance, schema admission), or
    /// a failed `on_ui_request` exchange: a failure that was swallowed earlier
    /// must not let this or any later Run report success while its terminal is
    /// skipped. The caller then fails the Run with the recorded status and
    /// poisons the facade (ABI rule: a failed Host callback aborts the Run and
    /// poisons the Session). Returns true without emitting only when the Run
    /// is already terminal or the projector belongs to a different Run (the
    /// failure happened before this Run's `starting`).
    fn emitTerminalRunStateIfOpen(
        self: *AbiSession,
        session_id: core.session_id.SessionId,
        run_id: u64,
        phase: public_protocol.RunStatePhase,
    ) bool {
        if (self.callback_status.load(.acquire) != wire.STATUS_OK) return false;
        if (self.run_state_projector.run_id != run_id) return true;
        if (self.run_state_projector.isTerminal()) return true;
        self.run_state_projector.closeForTerminal(phase);
        return self.emitRunStateSnapshot(session_id, run_id);
    }

    /// A callback failure has been recorded (`callback_status` is sticky and
    /// keeps the first one): the Host rejected a RunState snapshot or a public
    /// event, a snapshot could not be built, an internal publication step
    /// (permission provenance, schema admission) failed, or `on_ui_request`
    /// handling failed — UI transport or decoding, sequence exhaustion,
    /// permission-memory failures. Whatever the first failure was, the Run
    /// cannot be reported successful after it: the facade is poisoned and the
    /// Run fails with the recorded status, the diagnostic naming that cause.
    fn failOnRecordedCallbackFailure(self: *AbiSession, out_error: ?*wire.OwnedBytesV1) u32 {
        self.facade_poisoned.store(true, .release);
        const status = self.callbackFailureStatus();
        const cause: anyerror = switch (status) {
            wire.STATUS_OUT_OF_MEMORY => error.OutOfMemory,
            wire.STATUS_RESOURCE_LIMIT => error.ResourceLimit,
            wire.STATUS_INTERNAL_ERROR => error.InternalError,
            else => error.CallbackFailed,
        };
        return failError(status, cause, out_error);
    }

    fn lastTurnDidNotFit(self: *const AbiSession) bool {
        const err = self.last_transcript_outcome.reason() orelse return false;
        return err == .no_space;
    }

    fn poisonedBy(self: *const AbiSession) []const u8 {
        return if (self.stopped_by_full_disk.load(.acquire)) STOPPED_BY_FULL_DISK else "Session is poisoned by a previous admitted Run failure";
    }

    /// Error reconciliation shared by the three `run_input` kinds. `status` is
    /// the kind's own mapping of `err`; `core_poisoned` is passed in rather than
    /// read so the fake facade can exercise every branch. Two outcomes:
    /// - poisoned: the Core poisoned itself, or post-admission cleanup failed
    ///   after the Core already returned to idle (`AdmittedCleanupFailed`). The
    ///   facade is poisoned either way, and the Host's terminal must say
    ///   `poisoned` — not leave the Run at `finalizing`;
    /// - failed: a non-poisoning failure after admission.
    /// A recorded callback failure — the Host rejecting this terminal snapshot,
    /// or any earlier callback failure the session already latched — supersedes
    /// the original error (the same precedence the admitted-Run cleanup applies
    /// to `error.CallbackFailed`).
    fn reconcileRunFailure(
        self: *AbiSession,
        session_id: core.session_id.SessionId,
        run_id: u64,
        status: u32,
        err: anyerror,
        core_poisoned: bool,
        out_error: ?*wire.OwnedBytesV1,
    ) u32 {
        const phase: public_protocol.RunStatePhase = if (err == error.AdmittedCleanupFailed or core_poisoned)
            .poisoned
        else
            .failed;
        if (phase == .poisoned) {
            if (err == error.NoSpace or self.lastTurnDidNotFit()) self.stopped_by_full_disk.store(true, .release);
            self.facade_poisoned.store(true, .release);
        }
        if (!self.emitTerminalRunStateIfOpen(session_id, run_id, phase))
            return self.failOnRecordedCallbackFailure(out_error);
        if (self.stopped_by_full_disk.load(.acquire)) {
            var buf: [192]u8 = undefined;
            return fail(status, std.fmt.bufPrint(&buf, "{s} ({s})", .{ STOPPED_BY_FULL_DISK, @errorName(err) }) catch STOPPED_BY_FULL_DISK, out_error);
        }
        if (err == error.JournalBusy or err == error.ProjectRulesStateRootUnavailable or err == error.ProjectRulesLookupUnavailable or err == error.ProjectRulesUnsupportedForIsolatedRun or core.lean_trigger.isRefusalError(err)) if (self.core_session.run_refusal_notice) |notice|
            return fail(status, notice, out_error);
        return failError(status, err, out_error);
    }

    fn emit(raw: *anyopaque, session_id: core.session_id.SessionId, run_id: u64, event: core.protocol.ui_event.CoreEvent) bool {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        if (!self.publishStagedPermission(session_id, run_id, event))
            return false;
        if (!self.observeRunState(session_id, run_id, event))
            return false;
        const callback = self.callbacks.on_event orelse return true;
        var event_arena = std.heap.ArenaAllocator.init(allocator);
        defer event_arena.deinit();
        const public_event = (protocol_v1.eventWithFlags(event_arena.allocator(), event, self.callbacks.flags) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return false;
        }) orelse return true;
        const json = encodePublicEventJson(allocator, public_event) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return false;
        };
        defer allocator.free(json);
        const identity = core.agent_session.RunIdentity{ .session_id = session_id, .run_id = run_id };
        const run = self.runContext(&identity);
        const accepted = callback(self.callbacks.ctx, &run, view(json)) == wire.EVENT_CONTINUE;
        if (!accepted) self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
        return accepted;
    }

    fn unsentOverrides(raw: *anyopaque, session_id: core.session_id.SessionId, run_id: u64, unsent: core.agent_session.UnsentOverrides) bool {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        const callback = self.callbacks.on_event orelse return true;
        const json = run_controls.encodeUnsentOverridesEvent(allocator, unsent) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            return false;
        };
        defer allocator.free(json);
        const identity = core.agent_session.RunIdentity{ .session_id = session_id, .run_id = run_id };
        const run = self.runContext(&identity);
        const accepted = callback(self.callbacks.ctx, &run, view(json)) == wire.EVENT_CONTINUE;
        if (!accepted) self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
        return accepted;
    }

    fn configChanged(raw: *anyopaque, change: core.protocol.ui_event.ConfigChange) void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        self.core_session.emitLifecycleEvent(.{ .config_changed = change });
    }

    fn pendingInput(raw: *anyopaque, identity: core.agent_session.RunIdentity) !bool {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        const callback = self.callbacks.on_pending_input orelse return false;
        const run = self.runContext(&identity);
        return switch (callback(self.callbacks.ctx, &run)) {
            0 => false,
            1 => true,
            else => {
                self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                return error.CallbackFailed;
            },
        };
    }

    fn emitSessionEvent(raw: *anyopaque, _: core.session_id.SessionId, event: core.protocol.ui_event.CoreEvent) void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        if (self.facade_poisoned.load(.acquire)) return;
        const callback = self.callbacks.on_event orelse return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const projected = (protocol_v1.eventWithFlags(arena.allocator(), event, self.callbacks.flags) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            self.facade_poisoned.store(true, .release);
            return;
        }) orelse return;
        const json = encodePublicEventJson(allocator, projected) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            self.facade_poisoned.store(true, .release);
            return;
        };
        defer allocator.free(json);
        if (callback(self.callbacks.ctx, null, view(json)) == wire.EVENT_CONTINUE) return;
        self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
        self.facade_poisoned.store(true, .release);
    }

    fn deliverTeamwork(self: *AbiSession, json: []const u8) error{CallbackFailed}!void {
        const callback = self.callbacks.on_event orelse return;
        self.core_session.callback_mutex.lock();
        defer self.core_session.callback_mutex.unlock();
        if (self.facade_poisoned.load(.acquire)) return error.CallbackFailed;
        if (callback(self.callbacks.ctx, null, view(json)) != wire.EVENT_CONTINUE)
            return error.CallbackFailed;
    }

    fn interviewProgress(raw: *anyopaque, observation: teamwork_session.progress.Observation) teamwork_session.progress.ObservationSink.Error!void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        if (self.facade_poisoned.load(.acquire)) return error.CallbackFailed;
        errdefer |err| {
            const status: u32 = if (err == error.OutOfMemory) wire.STATUS_OUT_OF_MEMORY else wire.STATUS_CALLBACK_FAILED;
            self.recordCallbackStatus(status);
            self.teamwork.observation_status = status;
            self.facade_poisoned.store(true, .release);
            self.teamwork.observer_abort.abort(.user_ctrl_c);
        }
        const json = stringifyJson(allocator, observation) catch return error.OutOfMemory;
        defer allocator.free(json);
        try self.deliverTeamwork(json);
    }

    fn backgroundProgress(raw: *anyopaque, observation: teamwork_session.progress.Observation) teamwork_session.progress.ObservationSink.Error!void {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        const json = stringifyJson(allocator, observation) catch {
            self.teamwork.pending.fail(error.OutOfMemory);
            return error.OutOfMemory;
        };
        errdefer allocator.free(json);
        try self.teamwork.pending.append(observation.runId(), json);
    }

    fn computeLiveDisplayLabel(self: *AbiSession, arena: std.mem.Allocator, fallback: []const u8) []const u8 {
        return core.session_query.displayLabelOrUntitled(self.computeLiveDisplayLabelRaw(arena, fallback));
    }

    fn computeLiveDisplayLabelRaw(self: *AbiSession, arena: std.mem.Allocator, fallback: []const u8) []const u8 {
        var f: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
        const root_path = auth_login.resolvedSessionsRoot(&f) catch return fallback;
        if (root_path.len == 0) return fallback;
        const sessions = core.transcript.listSessionsMerged(
            self.core_session.workspace.root,
            .{ .path = root_path },
            transcript_admin.legacyRoot(),
            arena,
        ) catch return fallback;
        const sid = self.core_session.session_id.asSlice();
        const label_info = (transcript_admin.findDisplayLabelForSession(arena, sessions, sid) catch return fallback) orelse return fallback;
        return label_info.display_label;
    }

    fn encodeSessionTitleUpdatedJson(
        self: *AbiSession,
        alloc: std.mem.Allocator,
        update: *const core.session_autotitle_runner.TitleUpdate,
    ) error{OutOfMemory}![]u8 {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const label = self.computeLiveDisplayLabel(arena_state.allocator(), update.display_label);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        defer buf.deinit();
        const w = &buf.writer;
        w.writeAll("{\"session_title_updated\":{\"session_id\":") catch return error.OutOfMemory;
        core.util_json.writeJsonString(w, update.session_id.asSlice()) catch return error.OutOfMemory;
        w.writeAll(",\"title\":") catch return error.OutOfMemory;
        core.util_json.writeJsonString(w, update.title) catch return error.OutOfMemory;
        w.writeAll(",\"display_label\":") catch return error.OutOfMemory;
        core.util_json.writeJsonString(w, label) catch return error.OutOfMemory;
        w.writeAll(",\"title_source\":") catch return error.OutOfMemory;
        core.util_json.writeJsonString(w, @tagName(update.title_source)) catch return error.OutOfMemory;
        if (update.usage) |usage| {
            w.print(",\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"cost_usd\":{d}}}", .{
                usage.input_tokens,
                usage.output_tokens,
                usage.cost_usd,
            }) catch return error.OutOfMemory;
        }
        w.writeAll("}}") catch return error.OutOfMemory;
        return buf.toOwnedSlice() catch return error.OutOfMemory;
    }

    fn deliverPendingTitleUpdate(self: *AbiSession) !void {
        const update = self.auto_title.takePendingUpdate() orelse return;
        defer update.deinit(allocator);
        const json = try self.encodeSessionTitleUpdatedJson(allocator, &update);
        defer allocator.free(json);
        try self.deliverTeamwork(json);
    }

    fn pollEvents(self: *AbiSession) !void {
        if (self.teamwork.observers != null) {
            var items = try self.teamwork.pending.take();
            defer teamwork_session.ProgressQueue.release(&items);
            for (items.items) |item| try self.deliverTeamwork(item.json);
        }
        if ((self.callbacks.flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) {
            try self.deliverPendingTitleUpdate();
        }
        var ledger = try self.core_session.tasks.snapshotLedger(allocator);
        defer ledger.deinit();
        const encoded = try std.json.Stringify.valueAlloc(allocator, ledger.tasks, .{});
        defer allocator.free(encoded);
        const fingerprint = std.hash.Wyhash.hash(0, encoded);
        if (fingerprint != self.task_fingerprint) {
            self.core_session.emitLifecycleEvent(.{ .tasks_changed = .invalidated });
            if (self.callback_status.load(.acquire) != wire.STATUS_OK) return error.CallbackFailed;
            self.task_fingerprint = fingerprint;
        }
        const registry = if (self.core_session.agent_jobs) |*registry| registry else return;
        const completed = try registry.drainNewlyDoneForSession(allocator, self.core_session.session_id);
        defer core.agent_job_registry.AgentJobRegistry.freeDoneInfos(allocator, completed);
        for (completed) |job| {
            self.core_session.emitLifecycleEvent(.{ .agent_lifecycle = .{ .done = .{
                .id = job.id,
                .state = @tagName(job.status),
                .turns = job.turns,
                .tool_calls = job.tool_calls,
                .tokens = job.tokens,
            } } });
            if (self.callback_status.load(.acquire) != wire.STATUS_OK) return error.CallbackFailed;
        }
    }

    fn requestUi(raw: *anyopaque, identity: core.agent_session.RunIdentity, response_allocator: std.mem.Allocator, req: *const ui_request.UiRequest, out: *ui_request.UiResponse) anyerror!ui_request.RequestOutcome {
        const self: *AbiSession = @ptrCast(@alignCast(raw));
        const waits = self.callbacks.on_ui_request != null;
        if (waits) _ = self.publishPresence(.{ .session = self, .awaiting = .begins });
        defer if (waits) {
            _ = self.publishPresence(.{ .session = self, .awaiting = .ends });
        };
        return switch (req.*) {
            .permission => self.requestPermissionUi(
                identity,
                response_allocator,
                req,
                out,
            ),
            else => self.requestOtherUi(
                identity,
                response_allocator,
                req,
                out,
            ),
        };
    }

    fn emitUiPending(self: *AbiSession, tool_use_id: []const u8, request_json: []const u8) void {
        const session = self.lifecycle_session orelse return;
        session.emitLifecycleEvent(.{ .ui_request_pending = .{
            .tool_use_id = tool_use_id,
            .request_json = request_json,
        } });
    }

    fn emitUiResolved(self: *AbiSession) void {
        const session = self.lifecycle_session orelse return;
        session.emitLifecycleEvent(.ui_request_resolved);
    }

    fn requestPermissionUi(
        self: *AbiSession,
        identity: core.agent_session.RunIdentity,
        response_allocator: std.mem.Allocator,
        req: *const ui_request.UiRequest,
        out: *ui_request.UiResponse,
    ) anyerror!ui_request.RequestOutcome {
        self.publishModeChangedDuringRun() catch |err| {
            self.recordCallbackStatus(if (err == error.OutOfMemory) wire.STATUS_OUT_OF_MEMORY else wire.STATUS_RESOURCE_LIMIT);
            return err;
        };
        if (!self.ownsPermissionStaging()) return error.PermissionCallUnidentified;
        const tool_name = req.permission.tool;
        const arguments_json = req.permission.args;
        const tool = self.permissionToolIdentity(tool_name) catch |err| {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            return err;
        };
        const digest = session_permission.digestCanonicalArguments(
            response_allocator,
            arguments_json,
            .{},
        ) catch |err| {
            self.recordCallbackStatus(if (err == error.OutOfMemory)
                wire.STATUS_OUT_OF_MEMORY
            else
                wire.STATUS_CALLBACK_FAILED);
            return err;
        };
        if (self.pending_permission) |*pending| {
            if (!pending.matches(tool, digest)) {
                self.pending_permission = null;
                self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                return error.HostUiFailed;
            }
        }
        const pending_call_id = if (self.pending_permission) |*pending| pending.toolCallId() else null;
        const tool_call_id = if (pending_call_id) |id|
            response_allocator.dupe(u8, id) catch |err| {
                self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
                return err;
            }
        else
            self.copyPermissionToolCallId(
                response_allocator,
                tool_name,
                arguments_json,
            ) catch |err| switch (err) {
                error.OutOfMemory => {
                    self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
                    return err;
                },
                else => {
                    self.pending_permission = null;
                    return error.PermissionCallUnidentified;
                },
            };
        defer response_allocator.free(tool_call_id);

        if (self.permission_request_sequence == std.math.maxInt(u64)) {
            self.recordCallbackStatus(wire.STATUS_RESOURCE_LIMIT);
            return error.ResourceLimit;
        }
        self.permission_request_sequence += 1;
        // Write/Edit with a nameable target get the per-file candidate; every
        // other Session-eligible call keeps the exact-argument one.
        var file_target = session_permission.deriveFileTarget(
            response_allocator,
            tool,
            arguments_json,
            self.fileTargetContext(),
        ) catch |err| {
            self.recordCallbackStatus(if (err == error.OutOfMemory)
                wire.STATUS_OUT_OF_MEMORY
            else
                wire.STATUS_CALLBACK_FAILED);
            return err;
        };
        defer if (file_target) |*target| target.deinit(response_allocator);
        const candidate = if (file_target) |*target|
            try session_permission.deriveFileTargetCandidate(tool, target)
        else
            try session_permission.deriveRuleCandidate(tool, digest);
        const request_id = try session_permission.deriveRequestId(
            identity.session_id,
            identity.run_id,
            tool_call_id,
            tool,
            digest,
            self.policy_generation,
            self.permission_request_sequence,
        );
        const request = session_permission.PermissionRequest{
            .session_id = identity.session_id,
            .run_id = identity.run_id,
            .tool_call_id = tool_call_id,
            .model_tool_name = tool_name,
            .request_id = request_id,
            .tool = tool,
            .arguments_digest = digest,
            .policy_generation = self.policy_generation,
            .candidate = candidate,
        };
        const prompt_source: session_permission.DecisionSource = if (self.pending_permission != null and
            self.pending_permission.?.matches(tool, digest))
            self.pending_permission.?.source
        else
            .core_safety;
        const stages_provenance = if (self.pending_permission != null and
            self.pending_permission.?.matches(tool, digest))
            self.pending_permission.?.stages_provenance
        else
            true;
        self.pending_permission = null;
        const encoding_options = session_permission.CallbackEncodingOptions{
            .allow_session_response = prompt_source != .explicit_ask and
                prompt_source != .core_safety,
            .tool_responses = tool.namespace != .mcp,
        };

        // `dont_ask` is a Session mode contract, not a UI preference. Core
        // safety prompts are produced before the AgentCore override seam, so
        // close that path here without calling the Host.
        if (self.core_session.permission_ctx.effectiveMode() == .dont_ask) {
            try self.recordPermissionCallback(request, .answered, .deny_once, stages_provenance);
            out.* = .{ .permission = .deny_once };
            return .answered;
        }

        const callback = self.callbacks.on_ui_request orelse {
            try self.recordPermissionCallback(
                request,
                .unavailable,
                null,
                stages_provenance,
            );
            return .unavailable;
        };
        const release_fn = self.callbacks.release_response orelse return error.HostUiFailed;
        const request_json = session_permission.encodeCallbackRequest(
            response_allocator,
            request,
            arguments_json,
            encoding_options,
        ) catch |err| {
            self.recordCallbackStatus(if (err == error.OutOfMemory)
                wire.STATUS_OUT_OF_MEMORY
            else
                wire.STATUS_INTERNAL_ERROR);
            return err;
        };
        defer response_allocator.free(request_json);
        self.emitUiPending(request.tool_call_id, request_json);
        defer self.emitUiResolved();
        var response = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
        const run = self.runContext(&identity);
        const status = callback(self.callbacks.ctx, &run, view(request_json), &response);
        defer if (hasReleaseToken(response)) release_fn(self.callbacks.ctx, &response);
        if (!canonicalOwned(response)) {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            try self.recordPermissionCallback(
                request,
                .contract_failure,
                null,
                stages_provenance,
            );
            return error.HostUiFailed;
        }
        return switch (status) {
            wire.UI_UNAVAILABLE => blk: {
                if (response.len != 0) {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    try self.recordPermissionCallback(
                        request,
                        .contract_failure,
                        null,
                        stages_provenance,
                    );
                    return error.HostUiFailed;
                }
                try self.recordPermissionCallback(
                    request,
                    .unavailable,
                    null,
                    stages_provenance,
                );
                break :blk .unavailable;
            },
            wire.UI_UNRENDERABLE => blk: {
                if (response.len != 0) {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    try self.recordPermissionCallback(
                        request,
                        .contract_failure,
                        null,
                        stages_provenance,
                    );
                    return error.HostUiFailed;
                }
                try self.recordPermissionCallback(
                    request,
                    .unavailable,
                    null,
                    stages_provenance,
                );
                break :blk .unrenderable;
            },
            wire.UI_CANCELLED => {
                if (response.len != 0) {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    try self.recordPermissionCallback(
                        request,
                        .contract_failure,
                        null,
                        stages_provenance,
                    );
                    return error.HostUiFailed;
                }
                try self.recordPermissionCallback(
                    request,
                    .user_cancelled,
                    null,
                    stages_provenance,
                );
                return core.protocol.wire.noAnswerError(req, .cancelled);
            },
            wire.UI_ANSWERED => blk: {
                if (response.len > wire.MAX_UI_RESPONSE_BYTES_V1) {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    try self.recordPermissionCallback(
                        request,
                        .contract_failure,
                        null,
                        stages_provenance,
                    );
                    return error.HostUiFailed;
                }
                const bytes = ownedSlice(response) catch |err| {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    try self.recordPermissionCallback(
                        request,
                        .contract_failure,
                        null,
                        stages_provenance,
                    );
                    return err;
                };
                const permission_response = session_permission.decodeCallbackResponse(
                    response_allocator,
                    bytes,
                    request,
                    encoding_options,
                ) catch |err| {
                    self.recordCallbackStatus(if (err == error.OutOfMemory)
                        wire.STATUS_OUT_OF_MEMORY
                    else
                        wire.STATUS_CALLBACK_FAILED);
                    try self.recordPermissionCallback(
                        request,
                        .contract_failure,
                        null,
                        stages_provenance,
                    );
                    return err;
                };
                switch (permission_response) {
                    .allow_session, .deny_session => {
                        const rule_candidate = candidate orelse {
                            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                            try self.recordPermissionCallback(
                                request,
                                .contract_failure,
                                null,
                                stages_provenance,
                            );
                            return error.HostUiFailed;
                        };
                        // Prepare the receipt before mutating authority. For
                        // root/projected calls the following policy event
                        // commits it; for non-staging child calls it is
                        // committed directly here so nothing is left staged.
                        var immediate_audit: ?session_permission.OwnedProvenance = null;
                        defer if (immediate_audit) |*prepared| {
                            if (self.permission_audit) |*audit| audit.discard(prepared);
                        };
                        if (stages_provenance) {
                            try self.recordPermissionCallback(
                                request,
                                .answered,
                                permission_response,
                                true,
                            );
                        } else {
                            immediate_audit = try self.preparePermissionCallbackAudit(
                                request,
                                .answered,
                                permission_response,
                            );
                        }
                        _ = self.rememberPermissionResponseBudgeted(
                            permission_response,
                            rule_candidate,
                        ) catch |err| {
                            if (err == error.BudgetExhausted) {
                                if (immediate_audit) |*prepared| {
                                    if (self.permission_audit) |*audit| {
                                        prepared.decision = .deny;
                                        audit.commit(prepared);
                                        immediate_audit = null;
                                    }
                                }
                                return err;
                            }
                            self.recordCallbackStatus(if (err == error.OutOfMemory)
                                wire.STATUS_OUT_OF_MEMORY
                            else if (err == error.ResourceLimit)
                                wire.STATUS_RESOURCE_LIMIT
                            else
                                wire.STATUS_CALLBACK_FAILED);
                            return err;
                        };
                        if (immediate_audit) |*prepared| {
                            if (self.permission_audit) |*audit| {
                                audit.commit(prepared);
                                immediate_audit = null;
                            }
                        }
                    },
                    .allow_tool, .deny_tool => {
                        try self.recordPermissionCallback(
                            request,
                            .answered,
                            permission_response,
                            stages_provenance,
                        );
                        if (permission_response == .allow_tool)
                            self.core_session.session_rules.rememberAllow(tool_name)
                        else
                            self.core_session.session_rules.rememberDeny(tool_name);
                    },
                    .allow_once, .deny_once => {},
                }
                out.* = .{ .permission = switch (permission_response) {
                    .allow_once, .allow_session, .allow_tool => .allow_once,
                    .deny_once, .deny_session, .deny_tool => .deny_once,
                } };
                if (permission_response == .allow_once or
                    permission_response == .deny_once)
                    try self.recordPermissionCallback(
                        request,
                        .answered,
                        permission_response,
                        stages_provenance,
                    );
                break :blk .answered;
            },
            else => {
                self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                try self.recordPermissionCallback(
                    request,
                    .contract_failure,
                    null,
                    stages_provenance,
                );
                return error.HostUiFailed;
            },
        };
    }

    fn rememberPermissionResponseBudgeted(
        self: *AbiSession,
        response: session_permission.Response,
        candidate: session_permission.RuleCandidate,
    ) !session_permission.RememberResult {
        var durable_reservation: ?session_budget.DurableReservation = null;
        defer if (durable_reservation) |*reservation| reservation.release();
        if (self.active_budget_controller) |controller| {
            const durable_delta = try session_permission.checkpointRuleDeltaBytes(
                candidate.tool,
            );
            durable_reservation = try controller.beginDurableDelta(durable_delta);
        }
        const remembered = try self.permission_state.remember(
            response,
            candidate,
            self.policy_generation,
        );
        if (durable_reservation) |*reservation| switch (remembered) {
            .added => reservation.commit(),
            .already_present => reservation.release(),
        };
        return remembered;
    }

    fn requestOtherUi(
        self: *AbiSession,
        identity: core.agent_session.RunIdentity,
        response_allocator: std.mem.Allocator,
        req: *const ui_request.UiRequest,
        out: *ui_request.UiResponse,
    ) anyerror!ui_request.RequestOutcome {
        const callback = self.callbacks.on_ui_request orelse return .unavailable;
        const release_fn = self.callbacks.release_response orelse
            return error.HostUiFailed;
        const request_json = protocol_v1.encodeUiRequest(
            response_allocator,
            req,
        ) catch |err| {
            self.recordCallbackStatus(if (err == error.OutOfMemory)
                wire.STATUS_OUT_OF_MEMORY
            else
                wire.STATUS_INTERNAL_ERROR);
            return err;
        };
        defer response_allocator.free(request_json);
        self.emitUiPending("", request_json);
        defer self.emitUiResolved();
        var response = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
        const run = self.runContext(&identity);
        const status = callback(
            self.callbacks.ctx,
            &run,
            view(request_json),
            &response,
        );
        defer if (hasReleaseToken(response))
            release_fn(self.callbacks.ctx, &response);
        if (!canonicalOwned(response)) {
            self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            return error.HostUiFailed;
        }
        return switch (status) {
            wire.UI_UNAVAILABLE => .unavailable,
            wire.UI_UNRENDERABLE => .unrenderable,
            wire.UI_CANCELLED => core.protocol.wire.noAnswerError(req, .cancelled),
            wire.UI_ANSWERED => blk: {
                if (response.len > wire.MAX_UI_RESPONSE_BYTES_V1) {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    return error.HostUiFailed;
                }
                const bytes = ownedSlice(response) catch |err| {
                    self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                    return err;
                };
                protocol_v1.decodeUiResponse(
                    response_allocator,
                    req,
                    bytes,
                    out,
                ) catch |err| {
                    self.recordCallbackStatus(if (err == error.OutOfMemory)
                        wire.STATUS_OUT_OF_MEMORY
                    else
                        wire.STATUS_CALLBACK_FAILED);
                    return err;
                };
                break :blk .answered;
            },
            else => {
                self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
                return error.HostUiFailed;
            },
        };
    }

    fn callbackProvenance(
        request: session_permission.PermissionRequest,
        callback_outcome: session_permission.CallbackOutcome,
        response: ?session_permission.Response,
    ) session_permission.Provenance {
        const decision: session_permission.Decision = switch (response orelse
            .deny_once) {
            .allow_once, .allow_session, .allow_tool => .allow,
            .deny_once, .deny_session, .deny_tool => .deny,
        };
        return .{
            .decision = decision,
            .source = .callback,
            .session_id = request.session_id,
            .run_id = request.run_id,
            .tool_call_id = request.tool_call_id,
            .request_id = request.request_id,
            .tool = request.tool,
            .arguments_digest = request.arguments_digest,
            .policy_generation = request.policy_generation,
            .callback_outcome = callback_outcome,
            .response = response,
        };
    }

    fn preparePermissionCallbackAudit(
        self: *AbiSession,
        request: session_permission.PermissionRequest,
        callback_outcome: session_permission.CallbackOutcome,
        response: ?session_permission.Response,
    ) session_permission.Error!?session_permission.OwnedProvenance {
        const audit = if (self.permission_audit) |*trail| trail else return null;
        return audit.prepare(callbackProvenance(request, callback_outcome, response)) catch |err| {
            const status = if (err == error.OutOfMemory)
                wire.STATUS_OUT_OF_MEMORY
            else
                wire.STATUS_INTERNAL_ERROR;
            self.recordCallbackStatus(status);
            return err;
        };
    }

    fn recordPermissionCallback(
        self: *AbiSession,
        request: session_permission.PermissionRequest,
        callback_outcome: session_permission.CallbackOutcome,
        response: ?session_permission.Response,
        stages_provenance: bool,
    ) session_permission.Error!void {
        const provenance = callbackProvenance(request, callback_outcome, response);
        if (!stages_provenance) {
            if (self.permission_audit) |*audit| {
                audit.append(provenance) catch |err| {
                    const status = if (err == error.OutOfMemory)
                        wire.STATUS_OUT_OF_MEMORY
                    else
                        wire.STATUS_INTERNAL_ERROR;
                    self.recordCallbackStatus(status);
                    return err;
                };
            }
            return;
        }
        self.clearStagedPermission();
        const staged_tool_call_id = allocator.dupe(u8, request.tool_call_id) catch {
            self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            self.staged_permission_failure = wire.STATUS_OUT_OF_MEMORY;
            return error.OutOfMemory;
        };
        errdefer allocator.free(staged_tool_call_id);
        var prepared_audit: ?session_permission.OwnedProvenance = null;
        if (self.permission_audit) |*audit| {
            prepared_audit = audit.prepare(provenance) catch |err| {
                const status = if (err == error.OutOfMemory)
                    wire.STATUS_OUT_OF_MEMORY
                else
                    wire.STATUS_INTERNAL_ERROR;
                self.recordCallbackStatus(status);
                self.staged_permission_failure = status;
                return err;
            };
        }
        self.staged_permission_provenance = .{
            .model_tool_name = request.model_tool_name,
            .source = .callback,
            .session_id = request.session_id,
            .run_id = request.run_id,
            .tool_call_id = staged_tool_call_id,
            .request_id = request.request_id,
            .tool = request.tool,
            .arguments_digest = request.arguments_digest,
            .policy_generation = request.policy_generation,
            .callback_outcome = callback_outcome,
            .response = response,
            .prepared_audit = prepared_audit,
        };
    }

    fn recordCallbackStatus(self: *AbiSession, status: u32) void {
        _ = self.callback_status.cmpxchgStrong(wire.STATUS_OK, status, .release, .monotonic);
    }

    fn callbackFailureStatus(self: *const AbiSession) u32 {
        const status = self.callback_status.load(.acquire);
        return if (status == wire.STATUS_OK) wire.STATUS_CALLBACK_FAILED else status;
    }

    fn tryEnter(self: *AbiSession, operation: session_hold.Operation, state: CallState) ?session_hold.Refused {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        if (session_hold.refusal(self.hold, operation)) |refused| return refused;
        if (self.call_state != .idle) return .busy;
        self.call_state = state;
        if (state == .running) self.run_thread = std.Thread.getCurrentId();
        return null;
    }

    fn refusedByHold(self: *AbiSession, operation: session_hold.Operation) ?session_hold.Refused {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        return session_hold.refusal(self.hold, operation);
    }

    const PresenceChange = struct {
        session: *AbiSession,
        activity: ?session_presence.Activity = null,
        awaiting: enum { same, begins, ends } = .same,
        host_wakeups: ?u32 = null,
        answers_requests: bool = false,

        pub fn observe(self: PresenceChange, publisher: *session_presence.Publisher) void {
            const facts = &publisher.facts;
            if (self.activity) |activity| facts.activity = activity;
            switch (self.awaiting) {
                .same => {},
                .begins => facts.awaiting_user +|= 1,
                .ends => facts.awaiting_user -|= 1,
            }
            if (self.host_wakeups) |count| publisher.wakeups.host = count;
            if (self.answers_requests) publisher.handoff = true;
            facts.hold = hold: {
                self.session.call_mutex.lock();
                defer self.session.call_mutex.unlock();
                break :hold self.session.hold;
            };
            if (facts.activity != .none) return;
            facts.background = self.session.hasBackgroundWork();
            publisher.wakeups.engine = self.session.scheduledWakeups() orelse publisher.wakeups.engine;
        }
    };

    fn publishPresence(self: *AbiSession, change: PresenceChange) core.session_lock.Phase {
        const lock = if (self.transcript_writer) |*writer| &writer.session_lock else return .idle;
        return self.presence.observe(lock, change);
    }

    fn hasBackgroundWork(self: *AbiSession) bool {
        const session = self.lifecycle_session orelse return false;
        if (session.hasRunningAgentJobs() or self.teamwork.hasRunningWorker()) return true;
        const jobs = session.backgroundJobs(allocator) catch return true;
        defer allocator.free(jobs);
        for (jobs) |job| if (job.status == .running) return true;
        return false;
    }

    fn scheduledWakeups(self: *AbiSession) ?u32 {
        const session = self.lifecycle_session orelse return 0;
        return std.math.cast(u32, session.scheduledPromptCount() catch return null) orelse std.math.maxInt(u32);
    }

    fn beginActivity(self: *AbiSession, activity: session_presence.Activity) void {
        const writer = if (self.transcript_writer) |*writer| writer else return;
        _ = self.publishPresence(.{ .session = self, .activity = activity });
        const pending = core.session_handoff.readRequest(writer.dir) orelse return;
        core.session_handoff.refuse(writer.dir, pending.id, switch (activity) {
            .compact => .compact,
            .run, .none => .run,
        });
    }

    fn endActivity(self: *AbiSession) void {
        _ = self.publishPresence(.{ .session = self, .activity = .none });
    }

    fn tryBeginRun(self: *AbiSession, operation: session_hold.Operation) ?session_hold.Refused {
        if (self.tryEnter(operation, .running)) |refused| return refused;
        self.beginActivity(.run);
        return null;
    }

    fn finishRun(self: *AbiSession) void {
        self.endActivity();
        self.call_mutex.lock();
        std.debug.assert(self.call_state == .running);
        self.run_thread = null;
        const changed_from = self.mode_changed_during_run_from;
        self.mode_changed_during_run_from = null;
        if (changed_from == null or self.facade_poisoned.load(.acquire)) {
            self.call_state = .idle;
            self.call_mutex.unlock();
            return;
        }
        self.call_state = .mutating;
        const mode = self.core_session.permission_ctx.modeValue();
        self.call_mutex.unlock();
        if (self.replacePermissionPolicy(changed_from.?, mode, .admit)) |_|
            self.announcePermissionMode(mode)
        else |_|
            self.core_session.permission_ctx.setMode(changed_from.?);
        self.finishMutation();
    }

    fn updatePermissionModeDuringRun(self: *AbiSession, mode: core.types.PermissionMode) error{ NotRunning, PermissionModeDisabled }!void {
        const context = &self.core_session.permission_ctx;
        {
            self.call_mutex.lock();
            defer self.call_mutex.unlock();
            if (self.call_state != .running) return error.NotRunning;
            if (!context.modeAllowed(mode)) return error.PermissionModeDisabled;
            const current = context.modeValue();
            if (current == mode) return;
            const changed_from = self.mode_changed_during_run_from orelse current;
            self.mode_changed_during_run_from = if (changed_from == mode) null else changed_from;
            context.mode.store(mode, .release);
        }
    }

    fn announcePermissionMode(self: *AbiSession, mode: core.types.PermissionMode) void {
        if (self.core_session.permission_ctx.event_sink) |sink| sink.emit(.{ .mode = mode });
    }

    fn publishModeChangedDuringRun(self: *AbiSession) !void {
        const changed_from, const mode = blk: {
            self.call_mutex.lock();
            defer self.call_mutex.unlock();
            if (self.run_thread == null or self.run_thread.? != std.Thread.getCurrentId()) return;
            const changed_from = self.mode_changed_during_run_from orelse return;
            self.mode_changed_during_run_from = null;
            break :blk .{ changed_from, self.core_session.permission_ctx.modeValue() };
        };
        self.replacePermissionPolicy(changed_from, mode, .measured_when_run_ends) catch |err| {
            self.call_mutex.lock();
            defer self.call_mutex.unlock();
            if (self.mode_changed_during_run_from == null) self.mode_changed_during_run_from = changed_from;
            return err;
        };
        self.announcePermissionMode(mode);
    }

    fn persistTranscript(self: *AbiSession) session_authority.TranscriptPersistOutcome {
        const writer = if (self.transcript_writer) |*writer| writer else return .none;
        self.core_session.awaitProviderCancelsDrained();
        var lease = self.core_session.snapshotCommittedForRunMeasurement() catch |err| {
            const outcome: session_authority.TranscriptPersistOutcome = .{
                .failed = if (err == error.OutOfMemory) .out_of_memory else .io_error,
            };
            self.last_transcript_outcome = outcome;
            return outcome;
        };
        defer lease.deinit();
        const outcome: session_authority.TranscriptPersistOutcome = switch (writer.flushWithOutcome(lease.conversation)) {
            .written => .written,
            .meta_failed => |err| .{ .meta_failed = err },
            .failed => |err| .{ .failed = err },
        };
        self.last_transcript_outcome = outcome;
        if (outcome == .written) self.stopped_by_full_disk.store(false, .release);
        return outcome;
    }

    fn persistFirst(self: *AbiSession) void {
        switch (self.hold) {
            .syncing => |*unconfirmed| if (self.transcript_writer != null and unconfirmed.opened == .none) {
                unconfirmed.overdue = .initial;
            },
            .none, .yielding => _ = self.persistTranscript(),
        }
    }

    fn saveUnsavedTurn(self: *AbiSession) void {
        if (self.hold == .syncing or !self.last_transcript_outcome.owesSave()) return;
        const outcome: core.transcript.FlushOutcome = switch (self.persistTranscript()) {
            .none, .written => return,
            .meta_failed => |err| .{ .meta_failed = err },
            .failed => |err| .{ .failed = err },
        };
        core.util_log.warn("transcript", "{s}", .{core.transcript.unsavedTurn(outcome).?});
    }

    fn durableContentId(self: *AbiSession) ?core.content_id.ContentId {
        const writer = if (self.transcript_writer) |*writer| writer else return null;
        return writer.contentId() orelse .none;
    }

    fn acknowledgeHandoff(self: *AbiSession, runtime: *AbiRuntime) void {
        const writer = if (self.transcript_writer) |*writer| writer else return;
        const own_requests = runtime.handoffs.snapshot();
        const pending = core.session_handoff.readRequest(writer.dir);
        core.session_handoff.clear(writer.dir, own_requests.slice());
        if (pending) |request| runtime.handoffs.forget(request.id);
    }

    fn writeOverdue(self: *AbiSession, overdue: session_hold.Overdue) !void {
        switch (overdue) {
            .nothing => {},
            .failed => return error.EarlierWriteFailed,
            .repair => {
                const writer = &self.transcript_writer.?;
                writer.follow(try core.transcript.repairTranscript(writer.dir, allocator, &writer.session_lock));
            },
            .initial => switch (self.persistTranscript()) {
                .meta_failed, .failed => |err| return if (err == .out_of_memory) error.OutOfMemory else error.WriteFailed,
                .none, .written => {},
            },
            .catch_up => |plan| {
                const writer = &self.transcript_writer.?;
                var claim = try core.transcript.Claim.acquire(allocator, writer.dir);
                defer claim.release();
                claim.setWriterProduct(runtime_settings.writerProduct());
                try self.catchUpTranscript(&claim, plan, writer);
            },
        }
    }

    fn catchUpTranscript(self: *AbiSession, claim: *core.transcript.Claim, plan: core.transcript.CatchUp, writer: *core.transcript.Writer) !void {
        var lease = try self.core_session.snapshotCommittedForRunMeasurement();
        defer lease.deinit();
        writer.follow(try claim.catchUp(plan, self.transcript_model, lease.conversation));
        writer.markFlushed(lease.conversation);
        self.last_transcript_outcome = if (plan.write == .nothing) .none else .written;
    }

    fn bindRestoredTranscript(self: *AbiSession, restored: *const RestoredTranscript, writer_product: []const u8, sync_gate: bool) !core.transcript.Writer {
        const dir = try allocator.dupe(u8, restored.claim.dir);
        const held_lock = restored.session_lock.* orelse {
            allocator.free(dir);
            return error.TranscriptBindingFailed;
        };
        restored.session_lock.* = null;
        var writer = core.transcript.Writer.openExistingWithLock(allocator, dir, self.transcript_model, restored.on_disk_messages, held_lock);
        errdefer writer.deinit();
        writer.setWriterProduct(writer_product);
        writer.follow(restored.on_disk);
        if (sync_gate) {
            self.hold = .{ .syncing = .{ .opened = restored.on_disk.content, .overdue = .{ .catch_up = restored.plan } } };
            return writer;
        }
        restored.claim.setWriterProduct(writer_product);
        self.catchUpTranscript(restored.claim, restored.plan, &writer) catch |err| return transcriptWriteError(err);
        return writer;
    }

    fn setTranscriptModel(self: *AbiSession, model: []const u8) void {
        const writer = if (self.transcript_writer) |*writer| writer else return;
        const owned = allocator.dupe(u8, model) catch return;
        allocator.free(self.transcript_model);
        self.transcript_model = owned;
        writer.model = owned;
    }

    fn tryBeginCompact(self: *AbiSession, operation: session_hold.Operation) ?session_hold.Refused {
        if (self.tryEnter(operation, .compacting)) |refused| return refused;
        self.beginActivity(.compact);
        return null;
    }

    fn finishCompact(self: *AbiSession) void {
        self.endActivity();
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        std.debug.assert(self.call_state == .compacting);
        self.call_state = .idle;
    }

    fn tryBeginMutation(self: *AbiSession, operation: session_hold.Operation) ?session_hold.Refused {
        return self.tryEnter(operation, .mutating);
    }

    fn finishMutation(self: *AbiSession) void {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        std.debug.assert(self.call_state == .mutating);
        self.call_state = .idle;
    }

    fn tryBeginCheckpoint(self: *AbiSession, operation: session_hold.Operation) ?session_hold.Refused {
        return self.tryEnter(operation, .checkpointing);
    }

    fn finishCheckpoint(self: *AbiSession) void {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        std.debug.assert(self.call_state == .checkpointing);
        self.call_state = .idle;
    }

    fn setHold(self: *AbiSession, hold: session_hold.Hold) void {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        self.hold = hold;
    }

    fn commitCheckpointGeneration(self: *AbiSession, generation: u64) void {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        std.debug.assert(self.call_state == .checkpointing);
        std.debug.assert(generation > self.checkpoint_generation);
        self.checkpoint_generation = generation;
    }

    fn recordTerminal(
        self: *AbiSession,
        kind: session_checkpoint.TerminalKind,
        operation_id: u64,
    ) void {
        std.debug.assert(kind != .none);
        std.debug.assert(operation_id != 0);
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        self.last_terminal_kind = kind;
        self.last_terminal_id = operation_id;
    }

    fn terminalForCheckpoint(
        self: *const AbiSession,
        lease: *const core.agent_session.CheckpointLease,
    ) struct { kind: session_checkpoint.TerminalKind, id: u64 } {
        switch (self.last_terminal_kind) {
            .run => if (self.last_terminal_id == lease.last_run_id)
                return .{ .kind = .run, .id = self.last_terminal_id },
            .compact => if (self.last_terminal_id == lease.last_compact_id)
                return .{ .kind = .compact, .id = self.last_terminal_id },
            .budget_exhausted, .resource_limit => if (self.last_terminal_id == lease.last_run_id) return .{
                .kind = self.last_terminal_kind,
                .id = self.last_terminal_id,
            },
            .none => {},
        }
        // Direct Core tests may have advanced a Session without traversing the
        // facade. Prefer the Run anchor because it preserves strict Run-ID
        // continuation; compact identity remains independently encoded.
        if (lease.last_run_id != 0)
            return .{ .kind = .run, .id = lease.last_run_id };
        if (lease.last_compact_id != 0)
            return .{ .kind = .compact, .id = lease.last_compact_id };
        return .{ .kind = .none, .id = 0 };
    }

    const DurableUsageMeasurement = struct {
        usage: session_checkpoint.Usage,
        pending_delivery_bytes: u64,
    };

    /// Measure the exact checkpoint that would be emitted for the current
    /// committed Session. This is usable while the facade Run gate is held as
    /// long as no Core Run is active; no sink, generation commit or hidden
    /// compaction occurs.
    fn measureDurableUsageForRun(self: *AbiSession) !DurableUsageMeasurement {
        var lease = try self.core_session.snapshotCommittedForRunMeasurement();
        defer lease.deinit();
        const binding_snapshot = if (self.skill_binding) |*binding|
            binding.snapshot()
        else
            null;
        const binding_selection = if (self.skill_binding) |*binding|
            &binding.selection
        else
            null;
        const skill_state = try session_authority.encodeSkillState(
            allocator,
            binding_snapshot,
            binding_selection,
        );
        defer allocator.free(skill_state);
        const permission_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(permission_state);
        const mcp_state = try mcp_checkpoint.encodeSelection(
            allocator,
            if (self.mcp_selection) |*selection| selection else null,
        );
        defer allocator.free(mcp_state);
        const goal_section = try goal_checkpoint.encode(allocator, self.core_session.currentGoal());
        defer allocator.free(goal_section);
        const terminal = self.terminalForCheckpoint(&lease);
        const usage = try session_checkpoint.measureSnapshot(.{
            .session_id = lease.session_id,
            .checkpoint_generation = self.checkpoint_generation +| 1,
            .last_run_id = lease.last_run_id,
            .last_compact_id = lease.last_compact_id,
            .terminal_kind = terminal.kind,
            .terminal_id = terminal.id,
            .model = lease.model,
            .conversation = lease.conversation,
            .policy_generation = self.policy_generation,
            .catalog_generation = self.catalog_generation,
            .authority = .{
                .skill = skill_state,
                .permission = permission_state,
                .mcp = mcp_state,
            },
            .prompt_profile = self.prompt_checkpoint_section,
            .goal = goal_section,
            .content_id = self.durableContentId(),
        }, self.budget_state.profile.checkpointLimits());
        const pending_delivery_bytes = try session_checkpoint.pendingImageDeliveryBytes(lease.conversation);
        return .{
            .usage = usage,
            .pending_delivery_bytes = pending_delivery_bytes,
        };
    }

    fn measureDurableUsage(self: *AbiSession) !session_checkpoint.Usage {
        return (try self.measureDurableUsageForRun()).usage;
    }

    /// The exact checkpoint the active Run `run_id` would leave if it ended
    /// now with `conversation` as the Session Conversation (issue #430). Used
    /// from the Run's own thread at a compaction boundary, where no tool,
    /// callback or mutation can change the other sections; the Core Run is
    /// active, so this reads the fields directly instead of taking a lease.
    fn measureRunCheckpoint(
        self: *AbiSession,
        run_id: u64,
        conversation: *const core.conversation.Conversation,
    ) !session_checkpoint.Usage {
        const binding_snapshot = if (self.skill_binding) |*binding|
            binding.snapshot()
        else
            null;
        const binding_selection = if (self.skill_binding) |*binding|
            &binding.selection
        else
            null;
        const skill_state = try session_authority.encodeSkillState(
            allocator,
            binding_snapshot,
            binding_selection,
        );
        defer allocator.free(skill_state);
        const permission_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(permission_state);
        const mcp_state = try mcp_checkpoint.encodeSelection(
            allocator,
            if (self.mcp_selection) |*selection| selection else null,
        );
        defer allocator.free(mcp_state);
        const goal_section = try goal_checkpoint.encode(allocator, self.core_session.currentGoal());
        defer allocator.free(goal_section);
        return session_checkpoint.measureSnapshot(.{
            .session_id = self.core_session.session_id,
            .checkpoint_generation = self.checkpoint_generation +| 1,
            .last_run_id = run_id,
            .last_compact_id = self.core_session.last_terminal_compact_id,
            .terminal_kind = .run,
            .terminal_id = run_id,
            .model = self.core_session.model,
            .conversation = conversation,
            .policy_generation = self.policy_generation,
            .catalog_generation = self.catalog_generation,
            .authority = .{
                .skill = skill_state,
                .permission = permission_state,
                .mcp = mcp_state,
            },
            .prompt_profile = self.prompt_checkpoint_section,
            .goal = goal_section,
            .content_id = self.durableContentId(),
        }, self.budget_state.profile.checkpointLimits());
    }

    /// `session_budget.CheckpointMeasurer` over `measureRunCheckpoint`.
    const RunCheckpointMeasurer = struct {
        facade: *AbiSession,
        run_id: u64,

        fn measurer(self: *RunCheckpointMeasurer) session_budget.CheckpointMeasurer {
            return .{ .ctx = self, .measureFn = measure };
        }

        fn measure(
            raw: *anyopaque,
            conversation: *const core.conversation.Conversation,
        ) ?u64 {
            const self: *RunCheckpointMeasurer = @ptrCast(@alignCast(raw));
            const usage = self.facade.measureRunCheckpoint(self.run_id, conversation) catch return null;
            const pending = session_checkpoint.pendingImageDeliveryBytes(conversation) catch return null;
            return std.math.add(u64, usage.total_bytes, pending) catch null;
        }
    };

    fn preflightRunRecords(
        self: *AbiSession,
        records: []const []const u8,
    ) !session_budget.Preflight {
        const measured = try self.measureDurableUsageForRun();
        try self.budget_state.updateUsage(measured.usage.total_bytes);
        const run_usage = std.math.add(
            u64,
            measured.usage.total_bytes,
            measured.pending_delivery_bytes,
        ) catch return error.ResourceLimit;
        return session_budget.preflight(
            self.budget_state.profile,
            run_usage,
            records,
        ) catch |err| switch (err) {
            error.BudgetRequired => {
                self.budget_state.recordRequired(
                    self.budget_state.profile.hard_bytes +| 1,
                );
                return error.CheckpointBudgetRequired;
            },
            else => return err,
        };
    }

    fn preflightRunParts(
        self: *AbiSession,
        parts: []const core.message.UserContentPart,
    ) !session_budget.Preflight {
        const measured = try self.measureDurableUsageForRun();
        try self.budget_state.updateUsage(measured.usage.total_bytes);
        const parts_delivery = try session_checkpoint.userPartsDeliveryTrailerBytes(parts);
        const pending_delivery = std.math.add(
            u64,
            measured.pending_delivery_bytes,
            parts_delivery,
        ) catch return error.ResourceLimit;
        const run_usage = std.math.add(
            u64,
            measured.usage.total_bytes,
            pending_delivery,
        ) catch return error.ResourceLimit;
        return session_budget.preflightParts(
            self.budget_state.profile,
            run_usage,
            parts,
        ) catch |err| switch (err) {
            error.BudgetRequired => {
                self.budget_state.recordRequired(
                    self.budget_state.profile.hard_bytes +| 1,
                );
                return error.CheckpointBudgetRequired;
            },
            else => return err,
        };
    }

    fn preflightRootRecords(
        self: *AbiSession,
        records: []const []const u8,
    ) !session_budget.Preflight {
        const usage = try self.measureDurableUsage();
        try self.budget_state.updateUsage(usage.total_bytes);
        return session_budget.preflight(
            self.budget_state.profile,
            usage.total_bytes,
            records,
        ) catch |err| switch (err) {
            error.BudgetRequired => {
                self.budget_state.recordRequired(
                    self.budget_state.profile.hard_bytes +| 1,
                );
                return error.CheckpointBudgetRequired;
            },
            else => return err,
        };
    }

    /// Multimodal companion of `preflightRootRecords`: one ordered
    /// text/image user record reserves its exact encoded root-record delta
    /// under the same pre-admission invariant.
    fn preflightRootParts(
        self: *AbiSession,
        parts: []const core.message.UserContentPart,
    ) !session_budget.Preflight {
        const usage = try self.measureDurableUsage();
        try self.budget_state.updateUsage(usage.total_bytes);
        return session_budget.preflightParts(
            self.budget_state.profile,
            usage.total_bytes,
            parts,
        ) catch |err| switch (err) {
            error.BudgetRequired => {
                self.budget_state.recordRequired(
                    self.budget_state.profile.hard_bytes +| 1,
                );
                return error.CheckpointBudgetRequired;
            },
            else => return err,
        };
    }

    fn finishBudgetedRun(
        self: *AbiSession,
        run_id: u64,
        controller: *session_budget.Controller,
    ) !session_budget.Outcome {
        // The Run can return (aborted) while the abort that stopped it is
        // still inside `Provider.cancel`; until that drains, Core answers BUSY
        // to the measurement below, which would poison the facade.
        self.core_session.awaitProviderCancelsDrained();
        const outcome = controller.outcome();
        const required = controller.requiredBytes();
        const terminal = switch (outcome) {
            .budget_exhausted => session_checkpoint.TerminalKind.budget_exhausted,
            .resource_limit => session_checkpoint.TerminalKind.resource_limit,
            .none, .budget_required => session_checkpoint.TerminalKind.run,
        };
        if (outcome == .budget_exhausted or outcome == .resource_limit) {
            const marker = if (outcome == .budget_exhausted)
                session_budget.BUDGET_EXHAUSTED_MARKER
            else
                session_budget.RESOURCE_LIMIT_MARKER;
            self.core_session.conversation.appendText(.assistant, marker) catch |err| {
                // The admitted Run has already committed its safe prefix. If
                // the bounded terminal cannot be published, retry semantics
                // are ambiguous; fail closed instead of returning idle.
                self.facade_poisoned.store(true, .release);
                return err;
            };
        }
        self.recordTerminal(terminal, run_id);
        const usage = self.measureDurableUsage() catch |err| {
            self.facade_poisoned.store(true, .release);
            return err;
        };
        self.budget_state.recordRun(outcome, required, usage.total_bytes) catch |err| {
            self.facade_poisoned.store(true, .release);
            return err;
        };
        return outcome;
    }

    /// Reconcile an error path only when Core has already consumed this Run
    /// and returned to an inspectable idle state. Pre-admission errors have no
    /// Run state to record; poisoned Runs remain terminal and cannot expose a
    /// misleading partial budget snapshot.
    fn reconcileBudgetedRunError(
        self: *AbiSession,
        run_id: u64,
        controller: *session_budget.Controller,
    ) void {
        if (self.core_session.isPoisoned()) return;
        self.core_session.awaitProviderCancelsDrained();
        var lease = self.core_session.snapshotCommittedForRunMeasurement() catch return;
        const run_was_consumed = lease.last_run_id == run_id;
        lease.deinit();
        if (!run_was_consumed) return;
        _ = self.finishBudgetedRun(run_id, controller) catch {
            self.facade_poisoned.store(true, .release);
        };
    }

    /// Explicit compact remains a separate idle activity. It borrows a
    /// budgeted Provider so an oversized summary cannot be published and does
    /// not hide compaction inside Run commit.
    fn compactBudgeted(
        self: *AbiSession,
        operation_id: u64,
    ) !core.compact_kernel.Report {
        return self.compactBudgetedUsingProvider(
            operation_id,
            self.core_session.provider.provider(),
        );
    }

    fn compactBudgetedUsingProvider(
        self: *AbiSession,
        operation_id: u64,
        base_provider: core.api_provider.Provider,
    ) !core.compact_kernel.Report {
        const initial_usage = try self.measureDurableUsage();
        try self.budget_state.updateUsage(initial_usage.total_bytes);
        // Compact is a replacement transaction, not a Run append. Provider
        // request/result caps still apply, but the live Conversation's current
        // bytes must not be counted again as if the summary were appended.
        var controller = session_budget.Controller.init(
            allocator,
            self.budget_state.profile,
            .{
                .input_delta_bytes = 0,
                .projected_usage_bytes = 0,
                .minimum_required_bytes = 0,
            },
        );
        var budget_provider = session_budget.BudgetedProvider{
            .allocator = allocator,
            .controller = &controller,
            .base = base_provider,
        };

        var lease = try self.core_session.snapshotCommitted();
        const checkpoint_session_id = lease.session_id;
        const checkpoint_last_run_id = lease.last_run_id;
        const checkpoint_model = lease.model;
        lease.deinit();
        const binding_snapshot = if (self.skill_binding) |*binding|
            binding.snapshot()
        else
            null;
        const binding_selection = if (self.skill_binding) |*binding|
            &binding.selection
        else
            null;
        const skill_state = try session_authority.encodeSkillState(
            allocator,
            binding_snapshot,
            binding_selection,
        );
        defer allocator.free(skill_state);
        const permission_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(permission_state);
        const mcp_state = try mcp_checkpoint.encodeSelection(
            allocator,
            if (self.mcp_selection) |*selection| selection else null,
        );
        defer allocator.free(mcp_state);
        const goal_section = try goal_checkpoint.encode(allocator, self.core_session.currentGoal());
        defer allocator.free(goal_section);

        const CompactGuard = struct {
            controller: *session_budget.Controller,
            profile: session_budget.Profile,
            session_id: core.session_id.SessionId,
            checkpoint_generation: u64,
            last_run_id: u64,
            compact_id: u64,
            model: []const u8,
            policy_generation: u64,
            catalog_generation: u64,
            skill_state: []const u8,
            permission_state: []const u8,
            mcp_state: []const u8,
            prompt_profile: []const u8,
            goal: []const u8,
            content_id: ?core.content_id.ContentId,

            fn allows(
                raw: *anyopaque,
                replacement: *const core.conversation.Conversation,
            ) bool {
                const guard: *@This() = @ptrCast(@alignCast(raw));
                if (guard.controller.outcome() != .none) return false;
                const usage = session_checkpoint.measureSnapshot(.{
                    .session_id = guard.session_id,
                    .checkpoint_generation = guard.checkpoint_generation,
                    .last_run_id = guard.last_run_id,
                    .last_compact_id = guard.compact_id,
                    .terminal_kind = .compact,
                    .terminal_id = guard.compact_id,
                    .model = guard.model,
                    .conversation = replacement,
                    .policy_generation = guard.policy_generation,
                    .catalog_generation = guard.catalog_generation,
                    .authority = .{
                        .skill = guard.skill_state,
                        .permission = guard.permission_state,
                        .mcp = guard.mcp_state,
                    },
                    .prompt_profile = guard.prompt_profile,
                    .goal = guard.goal,
                    .content_id = guard.content_id,
                }, guard.profile.checkpointLimits()) catch {
                    guard.controller.failReplacementBudget(
                        guard.profile.hard_bytes +| 1,
                    );
                    return false;
                };
                if (usage.total_bytes > guard.profile.hard_bytes) {
                    guard.controller.failReplacementBudget(usage.total_bytes);
                    return false;
                }
                return true;
            }
        };
        var compact_guard = CompactGuard{
            .controller = &controller,
            .profile = self.budget_state.profile,
            .session_id = checkpoint_session_id,
            .checkpoint_generation = self.checkpoint_generation +| 1,
            .last_run_id = checkpoint_last_run_id,
            .compact_id = operation_id,
            .model = checkpoint_model,
            .policy_generation = self.policy_generation,
            .catalog_generation = self.catalog_generation,
            .skill_state = skill_state,
            .permission_state = permission_state,
            .mcp_state = mcp_state,
            .prompt_profile = self.prompt_checkpoint_section,
            .goal = goal_section,
            .content_id = self.durableContentId(),
        };
        // A concurrent abortCompact may still be inside `cancel` on
        // `budget_provider` when Core returns. Wait for it on every exit:
        // the provider lives in this frame, and until it drains Core answers
        // BUSY to the measurement below, which would poison the facade.
        var report = self.core_session.compactUsingBorrowedProvider(
            operation_id,
            .{
                .commit_guard = .{
                    .ctx = &compact_guard,
                    .allowFn = CompactGuard.allows,
                },
                .on_summary_failure = .keep_history,
            },
            budget_provider.provider(),
        ) catch |err| {
            self.core_session.awaitProviderCancelsDrained();
            return err;
        };
        self.core_session.awaitProviderCancelsDrained();
        if (report.outcome == .summary_failed and controller.outcome() != .none) {
            report.outcome = .refused;
            report.summary_failure = .budget;
        }
        self.recordTerminal(.compact, operation_id);
        const usage = self.measureDurableUsage() catch |err| {
            self.facade_poisoned.store(true, .release);
            return err;
        };
        self.budget_state.recordRun(
            controller.outcome(),
            controller.requiredBytes(),
            usage.total_bytes,
        ) catch |err| {
            self.facade_poisoned.store(true, .release);
            return err;
        };
        return report;
    }

    /// Admission for an idle mutation that replaces one canonical checkpoint
    /// section (or the model string) without changing any other durable byte.
    /// The caller publishes only after this returns and then commits the exact
    /// projected usage with no fallible post-publication work.
    fn admitDurableReplacement(
        self: *AbiSession,
        current_bytes: u64,
        replacement_bytes: u64,
    ) !u64 {
        const usage = try self.measureDurableUsage();
        if (current_bytes > usage.total_bytes) return error.InvalidSessionState;
        const without_current = usage.total_bytes - current_bytes;
        const projected = std.math.add(
            u64,
            without_current,
            replacement_bytes,
        ) catch return error.ResourceLimit;
        _ = session_budget.preflightProjected(
            self.budget_state.profile,
            projected,
            0,
            0,
        ) catch |err| switch (err) {
            error.BudgetRequired => {
                self.budget_state.recordRequired(projected);
                return error.CheckpointBudgetRequired;
            },
            else => return err,
        };
        return projected;
    }

    fn commitDurableReplacement(self: *AbiSession, projected: u64) void {
        std.debug.assert(projected <= self.budget_state.profile.hard_bytes);
        self.budget_state.durable_usage_bytes = projected;
        self.budget_state.last_outcome = .none;
        self.budget_state.required_bytes = 0;
    }

    fn exportCheckpoint(
        self: *AbiSession,
        limits: session_checkpoint.Limits,
        sink: session_checkpoint.Sink,
    ) !session_checkpoint.ExportReport {
        return self.exportCheckpointWithMode(limits, sink, .projected, null);
    }

    fn exportCheckpointWithMode(
        self: *AbiSession,
        limits: session_checkpoint.Limits,
        sink: session_checkpoint.Sink,
        conversation_mode: session_checkpoint.ConversationMode,
        increment: ?IncrementRequest,
    ) !session_checkpoint.ExportReport {
        const operation: session_hold.Operation = switch (conversation_mode) {
            .projected => .session_control_export_checkpoint,
            .full => if (increment == null) .session_control_export_state else .session_control_export_increment,
        };
        if (self.facade_poisoned.load(.acquire))
            return error.InvalidSessionState;
        const runtime = self.runtime orelse return error.InvalidSessionState;
        var runtime_call = try runtime.catalogs.enterCall();
        defer runtime_call.deinit();
        if (self.tryBeginCheckpoint(operation)) |refused| return refused.err();
        defer self.finishCheckpoint();
        const bounded_limits = try self.budget_state.profile.boundCheckpointLimits(
            limits,
        );

        var lease = try self.core_session.snapshotCommitted();
        defer lease.deinit();
        const binding_snapshot = if (self.skill_binding) |*binding|
            binding.snapshot()
        else
            null;
        const binding_selection = if (self.skill_binding) |*binding|
            &binding.selection
        else
            null;
        const skill_state = try session_authority.encodeSkillState(
            allocator,
            binding_snapshot,
            binding_selection,
        );
        defer allocator.free(skill_state);
        const permission_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(permission_state);
        const mcp_state = try mcp_checkpoint.encodeSelection(
            allocator,
            if (self.mcp_selection) |*selection| selection else null,
        );
        defer allocator.free(mcp_state);
        const goal_section = try goal_checkpoint.encode(allocator, self.core_session.currentGoal());
        defer allocator.free(goal_section);
        const next_generation = std.math.add(
            u64,
            self.checkpoint_generation,
            1,
        ) catch return error.ResourceLimit;
        const terminal = self.terminalForCheckpoint(&lease);
        const snapshot = session_checkpoint.Snapshot{
            .session_id = lease.session_id,
            .checkpoint_generation = next_generation,
            .last_run_id = lease.last_run_id,
            .last_compact_id = lease.last_compact_id,
            .terminal_kind = terminal.kind,
            .terminal_id = terminal.id,
            .model = lease.model,
            .conversation = lease.conversation,
            .policy_generation = self.policy_generation,
            .catalog_generation = self.catalog_generation,
            .authority = .{
                .skill = skill_state,
                .permission = permission_state,
                .mcp = mcp_state,
            },
            .prompt_profile = self.prompt_checkpoint_section,
            .goal = goal_section,
            .content_id = if (conversation_mode == .full) self.durableContentId() else null,
            .conversation_mode = conversation_mode,
        };
        if (increment) |request| {
            const conversation = snapshot.conversation;
            if (conversation.compact_summary != null and conversation.activeMessages().len >= bounded_limits.max_messages)
                return error.ResourceLimit;
            const previous = if (self.incremental_checkpoint) |saved| use: {
                const parent = request.parent orelse break :use null;
                if (!std.mem.eql(u8, parent, &saved.digest) or
                    saved.shrink_epoch != conversation.shrink_epoch or saved.boundary != conversation.compact_boundary or
                    !std.meta.eql(saved.limits, bounded_limits) or
                    !session_checkpoint.prefixDeliveryCurrent(snapshot, saved.messages)) break :use null;
                break :use saved;
            } else null;
            const prefix: session_checkpoint.MessagePrefix = if (previous) |saved| saved.messages else .{};
            const inactive_bytes = if (previous) |saved| saved.inactive_bytes else inactive: {
                if (conversation.compact_boundary == 0) break :inactive 0;
                var projected = snapshot;
                projected.conversation_mode = .projected;
                const active = try session_checkpoint.measureSnapshot(projected, bounded_limits);
                const full = try session_checkpoint.measureSnapshot(snapshot, bounded_limits);
                break :inactive full.message_bytes - active.message_bytes;
            };
            const result = try session_checkpoint.exportIncrement(snapshot, bounded_limits, sink, request.messages, prefix);
            self.incremental_checkpoint = .{
                .digest = result.report.digest,
                .messages = result.messages,
                .shrink_epoch = conversation.shrink_epoch,
                .boundary = conversation.compact_boundary,
                .inactive_bytes = inactive_bytes,
                .limits = bounded_limits,
            };
            request.reused.* = prefix.bytes;
            self.commitCheckpointGeneration(next_generation);
            self.budget_state.commitVerifiedUsage(result.report.total_bytes - inactive_bytes);
            return result.report;
        }
        var canonical = snapshot;
        canonical.conversation_mode = .projected;
        const canonical_usage = if (conversation_mode == .full) try session_checkpoint.measureSnapshot(canonical, bounded_limits) else null;
        const report = try session_checkpoint.exportToSink(snapshot, bounded_limits, sink);
        self.commitCheckpointGeneration(next_generation);
        self.budget_state.commitVerifiedUsage(if (canonical_usage) |usage| usage.total_bytes else report.total_bytes);
        return report;
    }

    fn describe(
        self: *AbiSession,
        description_allocator: std.mem.Allocator,
    ) !session_authority.SessionDescription {
        const runtime = self.runtime orelse return error.InvalidSessionState;
        var runtime_call = try runtime.catalogs.enterCall();
        defer runtime_call.deinit();
        if (self.tryBeginCheckpoint(.session_control_describe)) |refused| return refused.err();
        defer self.finishCheckpoint();
        var lease = try self.core_session.snapshotCommittedForRunMeasurement();
        defer lease.deinit();
        var description_arena = std.heap.ArenaAllocator.init(description_allocator);
        errdefer description_arena.deinit();
        const a = description_arena.allocator();
        const model = a.dupe(u8, lease.model) catch
            return error.OutOfMemory;
        const mcp_count = if (self.mcp_selection) |*selection|
            selection.entries.len
        else
            0;
        const mcp_tools = a.alloc(
            session_authority.McpToolDescription,
            mcp_count,
        ) catch return error.OutOfMemory;
        if (self.mcp_selection) |*selection| {
            for (selection.entries, mcp_tools) |entry, *description| {
                description.* = .{
                    .model_name = a.dupe(u8, entry.model_name) catch
                        return error.OutOfMemory,
                    .namespace = a.dupe(u8, entry.namespace) catch
                        return error.OutOfMemory,
                    .canonical_name = a.dupe(
                        u8,
                        entry.tool_name,
                    ) catch return error.OutOfMemory,
                    .server_binding_identity = entry.server_binding_identity,
                    .schema_fingerprint = entry.schema_fingerprint,
                    .permission_binding = entry.permissionIdentity().binding,
                    .era = entry.era,
                };
            }
        }
        const authority_issues = try session_authority.cloneIssues(
            a,
            if (self.authority_issues) |*issues| issues.items else &.{},
        );
        const prompt_profile = try session_authority.cloneProfile(a, self.core_session.promptProfile());
        const prompt_manifest = if (self.core_session.lastPromptManifest()) |manifest|
            try session_authority.cloneManifest(a, manifest)
        else
            null;
        const session_provider = self.core_session.provider.provider();
        const max_input_tokens = core.context_caps.boundedInputTokens(session_provider.maxInputTokens(), session_provider, null);
        return .{
            .arena = description_arena,
            .session_id = lease.session_id,
            .origin = self.logical_origin,
            .lifecycle = if (self.facade_poisoned.load(.acquire)) .poisoned else .idle,
            .registered = true,
            .last_run_id = lease.last_run_id,
            .last_compact_id = lease.last_compact_id,
            .checkpoint_generation = self.checkpoint_generation,
            .policy_generation = self.policy_generation,
            .permission_mode = self.core_session.permission_ctx.modeValue(),
            .catalog_generation = self.catalog_generation,
            .model = model,
            .image_input = session_provider.imageInput(null),
            .max_input_tokens = max_input_tokens,
            .max_tokens = session_provider.maxTokens(),
            .inline_budget = core.result_budget.Budget.fromModel(max_input_tokens),
            .conversation_messages = @intCast(lease.conversation.messages.items.len),
            .compact_boundary = @intCast(lease.conversation.compact_boundary),
            .context = core.agent_session.AgentSession.ContextUsage.of(lease.conversation, session_provider.maxInputTokens()),
            .skill_revision = if (self.skill_binding) |*binding|
                binding.snapshot().revision
            else
                null,
            .mcp_selection_fingerprint = if (self.mcp_selection) |*selection|
                selection.selection_fingerprint
            else
                [_]u8{0} ** 32,
            .mcp_tools = mcp_tools,
            .budget = self.budget_state.describe(),
            .authority_issues = authority_issues,
            .restore_health = self.restore_health,
            .invalidated_skill_authority = self.invalidated_skill_authority,
            .invalidated_permission_rules = self.invalidated_permission_rules,
            .invalidated_mcp_bindings = self.invalidated_mcp_bindings,
            .prompt_profile = prompt_profile,
            .prompt_manifest = prompt_manifest,
            .run_control = self.core_session.run_control,
            .abandoned_run_notice = if (self.core_session.abandoned_run_notice) |notice| try a.dupe(u8, notice) else null,
            .transcript = .{
                .persisting = self.transcript_writer != null,
                .last_outcome = self.last_transcript_outcome,
                .content_id = self.durableContentId(),
            },
            .web_search = if (self.core_session.webSearchBackend()) |backend| .{
                .base_url = try a.dupe(u8, backend.base_url),
                .model = if (backend.model) |name| try a.dupe(u8, name) else null,
                .auth_scheme = try session_route.authSchemeText(a, backend.auth_scheme),
                .own_credential = backend.api_key != null,
            } else null,
        };
    }

    fn tryBeginDestroy(self: *AbiSession) ?session_hold.Refused {
        return self.tryEnter(.session_destroy, .destroying);
    }

    fn cancelDestroy(self: *AbiSession) void {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        std.debug.assert(self.call_state == .destroying);
        self.call_state = .idle;
    }

    fn updateSkills(
        self: *AbiSession,
        optional_host: ?*const skill_catalog_handles.HostCatalog,
        spec: skill_availability.Spec,
    ) !void {
        if (self.facade_poisoned.load(.acquire))
            return error.InvalidSessionState;
        const runtime = self.runtime orelse return error.InvalidSessionState;
        var runtime_call = try runtime.catalogs.enterCall();
        defer runtime_call.deinit();
        if (self.tryBeginMutation(.skill_bind_policy)) |refused| return refused.err();
        defer self.finishMutation();
        try self.updateSkillsAdmitted(runtime, optional_host, spec);
    }

    fn updateSkillsAdmitted(
        self: *AbiSession,
        runtime: *AbiRuntime,
        optional_host: ?*const skill_catalog_handles.HostCatalog,
        spec: skill_availability.Spec,
    ) !void {
        if (optional_host) |host| {
            const replacement_cell = try runtime.catalogs.retainForSession(
                host,
                &self.workspace_scope_id,
                if (self.repository_scope_id) |*id| id else null,
            );
            errdefer runtime.catalogs.releaseSession(replacement_cell);
            var replacement_selection = try skill_availability.Selection.init(
                allocator,
                replacement_cell.snapshot,
                spec,
            );
            errdefer replacement_selection.deinit();

            const current_state = try session_authority.encodeSkillState(
                allocator,
                if (self.skill_binding) |*binding| binding.snapshot() else null,
                if (self.skill_binding) |*binding| &binding.selection else null,
            );
            defer allocator.free(current_state);
            const replacement_state = try session_authority.encodeSkillState(
                allocator,
                replacement_cell.snapshot,
                &replacement_selection,
            );
            defer allocator.free(replacement_state);
            const projected = try self.admitDurableReplacement(
                current_state.len,
                replacement_state.len,
            );

            const previous = self.skill_binding;
            self.skill_binding = .{
                .cell = replacement_cell,
                .selection = replacement_selection,
            };
            if (previous) |binding_value| {
                var binding = binding_value;
                binding.deinit(&runtime.catalogs);
            }
            self.commitDurableReplacement(projected);
            return;
        }

        const snapshot = if (self.skill_binding) |*binding|
            binding.snapshot()
        else
            return error.SkillCatalogNotBound;
        var replacement_selection = try skill_availability.Selection.init(
            allocator,
            snapshot,
            spec,
        );
        errdefer replacement_selection.deinit();
        const current_state = try session_authority.encodeSkillState(
            allocator,
            snapshot,
            &self.skill_binding.?.selection,
        );
        defer allocator.free(current_state);
        const replacement_state = try session_authority.encodeSkillState(
            allocator,
            snapshot,
            &replacement_selection,
        );
        defer allocator.free(replacement_state);
        const projected = try self.admitDurableReplacement(
            current_state.len,
            replacement_state.len,
        );
        const previous_selection = self.skill_binding.?.selection;
        self.skill_binding.?.selection = replacement_selection;
        var previous = previous_selection;
        previous.deinit();
        self.commitDurableReplacement(projected);
    }

    /// AgentCore Session mutation admitted through the common idle gate.
    fn setModel(self: *AbiSession, model: []const u8) !void {
        if (self.facade_poisoned.load(.acquire))
            return error.InvalidSessionState;
        if (self.tryBeginMutation(.session_control_set_model)) |refused| return refused.err();
        defer self.finishMutation();
        try self.setModelAdmitted(model);
    }

    fn setModelAdmitted(self: *AbiSession, model: []const u8) !void {
        const projected = try self.admitDurableReplacement(
            self.core_session.model.len,
            model.len,
        );
        try self.core_session.setModel(model);
        self.commitDurableReplacement(projected);
    }

    /// Every way `session_control->rewind_to_user_message` can refuse once
    /// the facade gate is held: a position the Conversation cannot rerun from
    /// (`conversation.RewindError`), or a Core Session that is not idle.
    pub const RewindError = core.agent_session.AgentSession.RewindMutationError;

    /// Revision 27 (#441): edit-and-rerun's history change, under the facade
    /// mutation gate. The Core drops the user message at `position` and
    /// everything after it and clears what the dropped turns read; a refused
    /// position changes nothing. Only the Conversation changes: files and
    /// other effects of the dropped turns stay, and the policy generation,
    /// grants, Skill, MCP, goal, prompt profile and model are untouched.
    ///
    /// The checkpoint only shrinks, so there is nothing to admit against the
    /// durable budget. The usage is re-measured afterwards so `describe` and
    /// the next Run see the freed bytes; if measuring fails the previous,
    /// larger usage stays, which only over-reserves until the next Run
    /// measures again.
    fn rewindToUserMessageAdmitted(
        self: *AbiSession,
        position: core.conversation.MessagePosition,
    ) RewindError!void {
        try self.core_session.rewindToUserMessage(position);
        const usage = self.measureDurableUsage() catch return;
        if (usage.total_bytes <= self.budget_state.profile.hard_bytes)
            self.commitDurableReplacement(usage.total_bytes);
    }

    /// The profile is part of durable state: its checkpoint section is
    /// admitted against the budget like any other replacement.
    fn setPromptProfileAdmitted(self: *AbiSession, profile: core.prompt_sections.Profile) !void {
        if (self.core_session.promptProfile().eql(profile)) return;
        const replacement = try prompt_checkpoint.encode(allocator, profile);
        errdefer allocator.free(replacement);
        const projected = try self.admitDurableReplacement(
            self.prompt_checkpoint_section.len,
            replacement.len,
        );
        try self.core_session.setPromptProfile(profile);
        allocator.free(self.prompt_checkpoint_section);
        self.prompt_checkpoint_section = replacement;
        self.commitDurableReplacement(projected);
    }

    /// Revision 23 (#277). The goal is durable state: its checkpoint section
    /// changes size only with the objective, so set, an objective edit and
    /// clear are admitted against the durable budget before the Core changes
    /// anything. Charging during a Run keeps the size.
    fn currentGoalSectionBytes(self: *AbiSession) u64 {
        const goal = self.core_session.currentGoal() orelse return 0;
        return goal_checkpoint.encodedLen(goal.objective);
    }

    fn setGoalAdmitted(self: *AbiSession, objective: []const u8, token_budget: ?u64) !void {
        const projected = try self.admitDurableReplacement(
            self.currentGoalSectionBytes(),
            goal_checkpoint.encodedLen(objective),
        );
        try self.core_session.setGoal(objective, token_budget);
        self.commitDurableReplacement(projected);
    }

    fn updateGoalAdmitted(self: *AbiSession, changes: core.goal.State.Update) !void {
        const current_bytes = self.currentGoalSectionBytes();
        if (current_bytes == 0) return error.NoGoal;
        const replacement_bytes: u64 = if (changes.objective) |objective|
            goal_checkpoint.encodedLen(objective)
        else
            current_bytes;
        if (replacement_bytes == current_bytes) return self.core_session.updateGoal(changes);
        const projected = try self.admitDurableReplacement(current_bytes, replacement_bytes);
        try self.core_session.updateGoal(changes);
        self.commitDurableReplacement(projected);
    }

    fn clearGoalAdmitted(self: *AbiSession) !void {
        const current_bytes = self.currentGoalSectionBytes();
        if (current_bytes == 0) return;
        const projected = try self.admitDurableReplacement(current_bytes, 0);
        try self.core_session.clearGoal();
        self.commitDurableReplacement(projected);
    }

    /// `{"goal":null}` or `{"goal":{…}}`, read under a checkpoint lease so
    /// no Run, compact or mutation changes it meanwhile.
    fn readGoal(self: *AbiSession) ![]u8 {
        if (self.tryBeginCheckpoint(.goal_get)) |refused| return refused.err();
        defer self.finishCheckpoint();
        var lease = try self.core_session.snapshotCommittedForRunMeasurement();
        defer lease.deinit();
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try out.writer.writeAll("{\"goal\":");
        if (self.core_session.currentGoal()) |goal|
            try core.goal.writeJson(&out.writer, goal)
        else
            try out.writer.writeAll("null");
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }

    /// Revision 24 (issue #277): the Session's team as `team->describe` JSON,
    /// read under a checkpoint lease so no Run or mutation changes it.
    fn readTeam(self: *AbiSession) ![]u8 {
        if (self.tryBeginCheckpoint(.team_describe)) |refused| return refused.err();
        defer self.finishCheckpoint();
        var lease = try self.core_session.snapshotCommittedForRunMeasurement();
        defer lease.deinit();
        if (self.core_session.swarm) |*sw|
            return core.swarm_tools.writeTeamDescription(allocator, sw);
        return allocator.dupe(u8, "{\"team\":null}");
    }

    /// The Session's pending inbox as the model input for its next Run,
    /// marked read: the lead's (Revision 24) or, from Revision 31, a
    /// member's. A team-less Session yields none. Marking read mutates the
    /// inbox, so it takes the mutation gate.
    fn pollTeam(self: *AbiSession) !?[]u8 {
        if (self.tryBeginMutation(.team_poll)) |refused| return refused.err();
        defer self.finishMutation();
        if (self.facade_poisoned.load(.acquire)) return error.InvalidSessionState;
        const sw = if (self.core_session.swarm) |*s| s else return null;
        if (!sw.hasTeam()) return null;
        if (sw.is_lead) return core.swarm_tools.pollLeadInbox(allocator, sw);
        return core.swarm_tools.pollMemberInbox(allocator, sw);
    }

    /// Host rules are compiled by the canonical Core parser/matcher; the
    /// AgentCore facade adds lifecycle admission and authority invalidation.
    fn updatePermissionRules(
        self: *AbiSession,
        input: core.permission_settings.RuleSetInput,
    ) !void {
        if (self.facade_poisoned.load(.acquire))
            return error.InvalidSessionState;
        if (self.tryBeginMutation(.session_control_update_permission_rules)) |refused| return refused.err();
        defer self.finishMutation();
        try self.updatePermissionRulesAdmitted(input);
    }

    fn updatePermissionRulesAdmitted(
        self: *AbiSession,
        input: core.permission_settings.RuleSetInput,
    ) !void {
        const next_generation = std.math.add(
            u64,
            self.policy_generation,
            1,
        ) catch return error.ResourceLimit;
        const definitions = self.core_session.tools.definitions;
        const tool_names = try allocator.alloc([]const u8, definitions.len);
        defer allocator.free(tool_names);
        for (definitions, tool_names) |definition, *name|
            name.* = definition.name;
        const next_fingerprint = try session_permission.computePolicyFingerprint(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            input,
            .{
                .root = self.core_session.workspace.root,
                .home = self.core_session.workspace.home,
                .shell = self.core_session.workspace.shell,
            },
            tool_names,
        );
        const current_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(current_state);
        var replacement_permission = try session_permission.State.init(
            allocator,
            next_generation,
        );
        defer replacement_permission.deinit();
        const replacement_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &replacement_permission,
            next_fingerprint,
        );
        defer allocator.free(replacement_state);
        const projected = try self.admitDurableReplacement(
            current_state.len,
            replacement_state.len,
        );
        try self.core_session.updatePermissionRules(input);
        self.permission_state.replaceGeneration(next_generation) catch
            unreachable;
        self.policy_generation = next_generation;
        self.policy_fingerprint = next_fingerprint;
        self.pending_permission = null;
        self.commitDurableReplacement(projected);
    }

    fn updatePermissionMode(
        self: *AbiSession,
        mode: core.types.PermissionMode,
    ) !void {
        if (self.facade_poisoned.load(.acquire))
            return error.InvalidSessionState;
        if (self.tryBeginMutation(.session_control_update_permission_mode)) |refused| return refused.err();
        defer self.finishMutation();
        try self.updatePermissionModeAdmitted(mode);
    }

    /// A mode change is a policy change (#236). Like a rule update it starts a
    /// new policy generation and revokes every Session grant: an
    /// allow_session or deny_session answer was given under the old mode and
    /// is not carried into another one. The fingerprint is the one a Session
    /// created with the new mode and the same Host authority would have, so
    /// export and a matching restore agree on it. Setting the current mode is
    /// a no-op that keeps the generation and the grants. Everything fallible
    /// runs before publication; a failure leaves mode, generation, grants and
    /// policy frame unchanged. A mode the Session's settings disable is refused
    /// first (`PermissionModeDisabled` → `INVALID_ARGUMENT`); an AgentCore
    /// Session's settings are the Host-imported rules, which cannot disable a
    /// mode, so today the Host owns which modes it offers.
    fn updatePermissionModeAdmitted(
        self: *AbiSession,
        mode: core.types.PermissionMode,
    ) !void {
        if (!self.core_session.permission_ctx.modeAllowed(mode))
            return error.PermissionModeDisabled;
        const current_mode = self.core_session.permission_ctx.modeValue();
        if (current_mode == mode) return;
        try self.replacePermissionPolicy(current_mode, mode, .admit);
        self.core_session.permission_ctx.setMode(mode);
    }

    fn replacePermissionPolicy(
        self: *AbiSession,
        current_mode: core.types.PermissionMode,
        mode: core.types.PermissionMode,
        durable_budget: enum { admit, measured_when_run_ends },
    ) !void {
        if (current_mode == mode) return;
        const next_generation = std.math.add(
            u64,
            self.policy_generation,
            1,
        ) catch return error.ResourceLimit;
        const rules = try self.core_session.importedPermissionRuleInput(allocator);
        defer {
            allocator.free(rules.allow);
            allocator.free(rules.ask);
            allocator.free(rules.deny);
        }
        const definitions = self.core_session.tools.definitions;
        const tool_names = try allocator.alloc([]const u8, definitions.len);
        defer allocator.free(tool_names);
        for (definitions, tool_names) |definition, *name|
            name.* = definition.name;
        const next_fingerprint = try session_permission.computePolicyFingerprint(
            allocator,
            mode,
            rules,
            .{
                .root = self.core_session.workspace.root,
                .home = self.core_session.workspace.home,
                .shell = self.core_session.workspace.shell,
            },
            tool_names,
        );
        const current_state = try session_authority.encodePermissionState(
            allocator,
            current_mode,
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(current_state);
        var replacement_permission = try session_permission.State.init(
            allocator,
            next_generation,
        );
        defer replacement_permission.deinit();
        const replacement_state = try session_authority.encodePermissionState(
            allocator,
            mode,
            &replacement_permission,
            next_fingerprint,
        );
        defer allocator.free(replacement_state);
        // The root frame records the mode as well; replace it so the frame
        // never disagrees with the Session.
        const previous_root = self.policy_root;
        const next_root: ?*policy_frame.PolicyFrame = if (previous_root) |root|
            try policy_frame.PolicyFrame.createRoot(
                allocator,
                root.effectiveTools(),
                root.shellPolicy(),
                mode,
                root.match_context,
            )
        else
            null;
        var next_root_live = next_root != null;
        defer if (next_root_live) next_root.?.release();
        const projected: ?u64 = switch (durable_budget) {
            .admit => try self.admitDurableReplacement(current_state.len, replacement_state.len),
            .measured_when_run_ends => null,
        };
        self.permission_state.replaceGeneration(next_generation) catch
            unreachable;
        self.policy_generation = next_generation;
        self.policy_fingerprint = next_fingerprint;
        self.pending_permission = null;
        self.policy_root = next_root;
        next_root_live = false;
        if (previous_root) |root| root.release();
        if (projected) |bytes| self.commitDurableReplacement(bytes);
    }

    /// Replace the Session's value-only MCP selection at the common idle
    /// mutation boundary. A temporary View validates the selection against
    /// the current catalog, but the Session does not retain that generation.
    fn updateMcpSelection(
        self: *AbiSession,
        selectors: []const mcp_session.Selector,
        mode: mcp_session.BuildMode,
    ) !void {
        if (self.facade_poisoned.load(.acquire)) return error.InvalidSessionState;
        if (self.tryBeginMutation(.mcp_update_selection)) |refused| return refused.err();
        defer self.finishMutation();
        if (selectors.len != 0 and self.core_session.runPolicy().configured_mcp) return error.InvalidSelection;
        if (selectors.len == 0 and self.mcp_selection == null) return;
        const runtime_owner = self.runtime orelse return error.InvalidSessionState;
        const manager = if (runtime_owner.mcp_manager) |*value| value else return error.InvalidMcpBinding;
        const snapshot = try manager.retainCurrent();
        defer snapshot.release();
        var replacement_view = try mcp_session.View.init(
            allocator,
            snapshot,
            selectors,
            mode,
        );
        defer replacement_view.deinit();
        var replacement = try mcp_session.Selection.fromView(
            allocator,
            &replacement_view,
        );
        var replacement_live = true;
        defer if (replacement_live) replacement.deinit();

        const base_definitions = self.core_session.tools.definitions;
        const names = try allocator.alloc(
            []const u8,
            base_definitions.len + replacement_view.entries.len,
        );
        defer allocator.free(names);
        for (base_definitions, names[0..base_definitions.len]) |definition, *name|
            name.* = definition.name;
        for (replacement_view.entries, names[base_definitions.len..]) |entry, *name|
            name.* = entry.model_name;
        const next_root = try policy_frame.PolicyFrame.createRoot(
            allocator,
            names,
            self.core_session.workspace.shell,
            self.core_session.permission_ctx.modeValue(),
            self.core_session.permission_ctx.match_ctx,
        );
        var next_root_live = true;
        defer if (next_root_live) next_root.release();

        const resolver_context = RestorePermissionResolver{
            .runtime = runtime_owner,
            .allowed_tools = names[0..base_definitions.len],
            .mcp_view = &replacement_view,
        };
        var prepared_permission = try self.permission_state.prepareInvalidation(
            .mcp,
            resolver_context.interface(),
        );
        defer prepared_permission.deinit();

        const current_mcp_state = try mcp_checkpoint.encodeSelection(
            allocator,
            if (self.mcp_selection) |*selection| selection else null,
        );
        defer allocator.free(current_mcp_state);
        const replacement_mcp_state = try mcp_checkpoint.encodeSelection(
            allocator,
            &replacement,
        );
        defer allocator.free(replacement_mcp_state);
        const current_permission_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &self.permission_state,
            self.policy_fingerprint,
        );
        defer allocator.free(current_permission_state);
        const replacement_permission_state = try session_authority.encodePermissionState(
            allocator,
            self.core_session.permission_ctx.modeValue(),
            &prepared_permission.state,
            self.policy_fingerprint,
        );
        defer allocator.free(replacement_permission_state);
        const current_bytes = std.math.add(
            u64,
            current_mcp_state.len,
            current_permission_state.len,
        ) catch return error.ResourceLimit;
        const replacement_bytes = std.math.add(
            u64,
            replacement_mcp_state.len,
            replacement_permission_state.len,
        ) catch return error.ResourceLimit;
        const projected = try self.admitDurableReplacement(
            current_bytes,
            replacement_bytes,
        );

        var previous_selection = self.mcp_selection;
        const previous_root = self.policy_root;
        self.mcp_selection = replacement;
        replacement_live = false;
        self.policy_root = next_root;
        next_root_live = false;
        self.catalog_generation = self.mcp_selection.?.catalog_generation;
        self.pending_permission = null;
        self.permission_state.commitPrepared(&prepared_permission.state);

        const stale_grants = prepared_permission.invalidated;
        self.invalidated_mcp_bindings +|= stale_grants +| self.mcp_selection.?.invalidated;
        if (stale_grants != 0 or self.mcp_selection.?.invalidated != 0)
            self.restore_health = .degraded;
        if (previous_root) |root| root.release();
        if (previous_selection) |*old| old.deinit();
        self.commitDurableReplacement(projected);
    }

    fn syncMetaskCatalog(self: *AbiSession, force: bool) void {
        const dirty = self.metask_catalog_dirty.swap(false, .acq_rel);
        if (self.core_session.dialect.bound() != .metask) {
            if (self.metask_catalog_synced) {
                self.core_session.setModelCatalog(null) catch {};
                self.metask_catalog_synced = false;
                self.metask_catalog_generation = 0;
            }
            return;
        }
        const gen = offer_catalog.metaskGeneration();
        if (!force and !dirty and self.metask_catalog_synced and self.metask_catalog_generation == gen and self.core_session.model_catalog != null) return;
        var snap = self.core_session.credential.snapshot(allocator) catch {
            if (dirty) self.metask_catalog_dirty.store(true, .release);
            return;
        };
        defer snap.erase();
        const loaded = loadMetaskCatalogForSession(self.core_session.workspace.state_root, self.core_session.base_url, snap.bytes);
        self.core_session.setModelCatalog(loaded) catch {
            if (dirty) self.metask_catalog_dirty.store(true, .release);
            return;
        };
        self.metask_catalog_generation = gen;
        self.metask_catalog_synced = true;
    }

    /// Resolve the Session's copied selectors against the latest published
    /// Runtime generation. The returned View owns the generation lease for
    /// exactly one synchronous Run.
    fn configuredMcpServers(self: *AbiSession, abort: *const @import("metacodes-base").util.abort.AbortSignal) !?*core.mcp_configured.Servers {
        if (!self.core_session.runPolicy().configured_mcp) return null;
        const runtime_owner = self.runtime orelse return null;
        const servers = runtime_owner.configured_mcp.latest() orelse return null;
        errdefer servers.release();
        try servers.awaitReady(abort);
        return servers;
    }

    fn materializeMcpRunView(self: *AbiSession) !?mcp_session.View {
        const selection = if (self.mcp_selection) |*value| value else return null;
        if (selection.selectors.len == 0) return null;
        const runtime_owner = self.runtime orelse return error.InvalidSessionState;
        const manager = if (runtime_owner.mcp_manager) |*value| value else return error.InvalidMcpBinding;
        const snapshot = try manager.retainCurrent();
        defer snapshot.release();
        var run_view = try selection.materialize(allocator, snapshot);
        errdefer run_view.deinit();
        if (self.core_session.runPolicy().defer_mcp_tools) try self.deferMcpTools(&run_view);
        return run_view;
    }

    fn deferMcpTools(self: *AbiSession, run_view: *mcp_session.View) !void {
        if (!self.mcp_residency_settled) {
            const definitions = try allocator.alloc(core.json.ToolDefinition, run_view.entries.len);
            defer allocator.free(definitions);
            for (run_view.entries, definitions) |entry, *definition| definition.* = entry.prepared.definition;
            try self.mcp_residency.admit(allocator, definitions, core.tools_dynamic.RESIDENT_MCP_SCHEMA_TOKEN_BUDGET);
            self.mcp_residency_settled = true;
        }
        for (run_view.entries) |*entry| entry.prepared.definition.deferred = !self.mcp_residency.isResident(entry.model_name);
    }

    /// A Session grant names the connection it was given over (#389). When a
    /// selected server's configuration fingerprint differs from the one the
    /// Selection recorded, grants bound to the recorded connection can never
    /// decide again: drop them and count them as `update_selection` does,
    /// then record the server's current fingerprint. Called under the facade
    /// Run gate before admission, so no describe or export observes a half
    /// update. An unrefreshed catalog or a server missing from it says
    /// nothing about a move and changes nothing.
    fn pruneMovedMcpGrants(self: *AbiSession) !void {
        const selection = if (self.mcp_selection) |*value| value else return;
        if (selection.entries.len == 0) return;
        const runtime_owner = self.runtime orelse return error.InvalidSessionState;
        const manager = if (runtime_owner.mcp_manager) |*value| value else return;
        const snapshot = manager.retainCurrent() catch |err| switch (err) {
            error.NotRefreshed => return,
            else => |other| return other,
        };
        defer snapshot.release();
        const current = try allocator.alloc(?[32]u8, selection.entries.len);
        defer allocator.free(current);
        const moved = try allocator.alloc(session_permission.ToolIdentity, selection.entries.len);
        defer allocator.free(moved);
        var moved_count: usize = 0;
        for (selection.entries, current) |entry, *fingerprint| {
            fingerprint.* = null;
            const server = snapshot.findServer(&entry.server_binding_identity) orelse continue;
            if (std.mem.eql(u8, &server.configuration_fingerprint, &entry.configuration_fingerprint))
                continue;
            fingerprint.* = server.configuration_fingerprint;
            moved[moved_count] = entry.permissionIdentity();
            moved_count += 1;
        }
        if (moved_count == 0) return;
        const resolver_context = MovedMcpGrants{ .moved = moved[0..moved_count] };
        var prepared = try self.permission_state.prepareInvalidation(
            .mcp,
            resolver_context.interface(),
        );
        defer prepared.deinit();
        if (prepared.invalidated != 0) {
            const mode = self.core_session.permission_ctx.modeValue();
            const current_state = try session_authority.encodePermissionState(
                allocator,
                mode,
                &self.permission_state,
                self.policy_fingerprint,
            );
            defer allocator.free(current_state);
            const replacement_state = try session_authority.encodePermissionState(
                allocator,
                mode,
                &prepared.state,
                self.policy_fingerprint,
            );
            defer allocator.free(replacement_state);
            // Dropping rules only shrinks durable state, so unlike other
            // replacements this one needs no budget admission.
            const usage = try self.measureDurableUsage();
            if (replacement_state.len > current_state.len or
                current_state.len > usage.total_bytes)
                return error.InvalidSessionState;
            self.permission_state.commitPrepared(&prepared.state);
            self.budget_state.durable_usage_bytes =
                usage.total_bytes - (current_state.len - replacement_state.len);
            self.invalidated_mcp_bindings +|= prepared.invalidated;
            self.restore_health = .degraded;
        }
        for (selection.entries, current) |*entry, fingerprint|
            if (fingerprint) |value| {
                entry.configuration_fingerprint = value;
            };
    }

    /// Internal typed-Skill entry. All validation before
    /// `admitMaterializedSkill` is side-effect free.
    fn runSkill(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        catalog_revision: []const u8,
        skill_id: []const u8,
        arguments_json: []const u8,
        max_turns: u32,
        stream_retry_budget: u8,
        context_reminder: ?[]const u8,
    ) anyerror!SkillExecution {
        const binding = if (self.skill_binding) |*value| value else return error.SkillCatalogNotBound;
        const root_frame = self.policy_root orelse
            return error.InvalidSessionState;
        try root_frame.retain();
        defer root_frame.release();
        if (!skill_catalog.isLowerHex64(catalog_revision))
            return error.InvalidCatalogRevision;
        if (!std.mem.eql(u8, &binding.snapshot().revision, catalog_revision))
            return error.StaleCatalog;
        if (!skill_catalog.isLowerHex64(skill_id)) return error.InvalidSkillId;
        const public_record = binding.snapshot().findByExecutionId(skill_id) orelse
            return error.SkillNotFound;
        if (!binding.view().isEnabled(binding.snapshot(), public_record))
            return error.SkillDisabled;
        var plan = try skill_activation.prepare(
            allocator,
            binding.snapshot(),
            catalog_revision,
            &public_record.skill_id,
            arguments_json,
            .{
                .context = .external_run_root,
                .shell_policy = root_frame.shellPolicy(),
                .model_override_capability = .forbidden,
                .availability = binding.view(),
            },
        );
        defer plan.deinit();
        try model_binding.requireSessionModel(plan.model_selection);
        if (!materializations.supportsExactFileModes())
            return error.SkillUnavailable;

        // The canonical invocation record is the exact, deterministic part of
        // a typed Skill root input. Reserve it through the same pre-admission
        // path as Text. Effectful body rendering remains after Core admission
        // and is atomically reconciled before Conversation mutation.
        const invocation_record = try canonicalInvocationRecord(
            allocator,
            &plan,
        );
        defer allocator.free(invocation_record);
        // The Host's context (#534) leads the invocation record as its own
        // text part, so that record is reserved as the two-part record it
        // becomes, as a Text Run's with context is.
        const preflight = if (context_reminder) |reminder|
            try self.preflightRunParts(&.{ .{ .text = reminder }, .{ .text = invocation_record } })
        else
            try self.preflightRunRecords(&.{invocation_record});
        var budget_controller = session_budget.Controller.init(
            allocator,
            self.budget_state.profile,
            preflight,
        );
        errdefer self.reconcileBudgetedRunError(run_id, &budget_controller);
        var budget_provider = session_budget.BudgetedProvider{
            .allocator = allocator,
            .controller = &budget_controller,
            .base = self.core_session.provider.provider(),
            .run_root = true,
        };
        if (self.active_budget_controller != null)
            return error.InvalidSessionState;
        self.active_budget_controller = &budget_controller;
        defer self.active_budget_controller = null;
        // The candidate-response boundary is installed with the budgeted
        // Provider, not instead of it: the Provider measures what a response
        // costs, and this decides whether an assembled one may become durable
        // Conversation state (issue #34). Without it the stream would deliver
        // an oversized response's prefix and the loop would commit it.
        var run_admission = session_budget.RunAdmission{ .controller = &budget_controller };
        self.core_session.setResponseObserver(run_admission.observer());
        defer self.core_session.setResponseObserver(null);
        // An inline Skill Run compacts the Session Conversation like a Text
        // Run (issue #430); a fork child runs on a discarded Conversation and
        // never consults the control.
        var checkpoint_measurer = RunCheckpointMeasurer{ .facade = self, .run_id = run_id };
        var run_compaction = session_budget.RunCompaction{
            .controller = &budget_controller,
            .measurer = checkpoint_measurer.measurer(),
        };
        self.core_session.setCompactionControl(run_compaction.control());
        defer self.core_session.setCompactionControl(null);
        // Host input submitted during the Run is budgeted by the same controller.
        self.core_session.setRunInputAdmission(SubmittedInputBudget.admission(&budget_controller));
        defer self.core_session.finishRunInputAdmission();

        const execution = switch (try self.admitMaterializedSkillBudgeted(
            materializations,
            run_id,
            &plan,
            root_frame,
            &budget_controller,
            &budget_provider,
            invocation_record,
        )) {
            .aborted => .aborted,
            .ready => |ready_value| blk: {
                var ready = ready_value;
                ready.context_reminder = context_reminder;
                break :blk switch (plan.skill.definition.context) {
                    .inline_ctx => try ready.executeInline(&plan, max_turns, stream_retry_budget),
                    .fork => try ready.executeFork(&plan, max_turns, stream_retry_budget),
                };
            },
        };
        _ = try self.finishBudgetedRun(run_id, &budget_controller);
        return execution;
    }

    /// One pre-admission root input for the shared bound-Skill Run pipeline.
    const RootRunInput = union(enum) {
        text: []const u8,
        parts: []const core.message.UserContentPart,
        continue_history,
    };

    fn runTextWithBoundSkills(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        prompt: []const u8,
        max_turns: u32,
        stream_retry_budget: u8,
    ) anyerror!SkillExecution {
        return self.runRootWithBoundSkills(
            materializations,
            run_id,
            .{ .text = prompt },
            max_turns,
            stream_retry_budget,
        );
    }

    /// Multimodal Text-Run companion: identical pipeline, with one ordered
    /// text/image user record as the admitted root input.
    fn runMultimodalWithBoundSkills(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        parts: []const core.message.UserContentPart,
        max_turns: u32,
        stream_retry_budget: u8,
    ) anyerror!SkillExecution {
        return self.runRootWithBoundSkills(
            materializations,
            run_id,
            .{ .parts = parts },
            max_turns,
            stream_retry_budget,
        );
    }

    fn runRootWithBoundSkills(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        input: RootRunInput,
        max_turns: u32,
        stream_retry_budget: u8,
    ) anyerror!SkillExecution {
        var notice: RunNotice = .{ .facade = self, .run_id = run_id };
        var fallback = metask_endpoint.ChatFallback.init(self.core_session, self.core_session.provider.provider(), notice.notice());
        defer fallback.deinit();
        const execution = self.runRootWithBoundSkillsUsingProvider(
            materializations,
            run_id,
            input,
            max_turns,
            stream_retry_budget,
            fallback.provider(),
        );
        self.adoptMetaskChat(&fallback);
        return execution;
    }

    const RunNotice = struct {
        facade: *AbiSession,
        run_id: u64,

        fn notice(self: *RunNotice) metask_endpoint.Notice {
            return .{ .ctx = self, .publish = publish };
        }

        fn publish(raw: *anyopaque, message: []const u8) void {
            const self: *RunNotice = @ptrCast(@alignCast(raw));
            const session = self.facade.core_session;
            if (!AbiSession.emit(self.facade, session.session_id, self.run_id, .{ .notification = .{ .message = message } }))
                session.noteCallbackFailure();
        }
    };

    fn adoptMetaskChat(self: *AbiSession, fallback: *const metask_endpoint.ChatFallback) void {
        const url = fallback.movedTo() orelse return;
        var credential = self.core_session.credential.snapshot(allocator) catch |err| {
            core.util_log.warn("metask", "the Session stays on Messages: its credential could not be read to move it to Chat Completions: {s}", .{@errorName(err)});
            return;
        };
        defer credential.erase();
        self.core_session.setRoute(.{
            .provider_kind = .openai,
            .openai_protocol = .chat_completions,
            .auth_scheme = self.core_session.auth_scheme,
            .dialect = self.core_session.dialect,
            .api_key = credential.bytes,
            .model = self.core_session.model,
            .base_url = url,
            .token_renewal = metask_renewal.forRoute(url),
            .web_search = self.core_session.webSearchBackend(),
        }) catch |err| {
            core.util_log.warn("metask", "the Session stays on Messages: moving it to Chat Completions at {s} failed: {s}", .{ url, @errorName(err) });
            return;
        };
        self.syncMetaskCatalog(true);
    }

    /// `runRootWithBoundSkills` over an explicit base Provider: the
    /// production path passes the Session's own, and tests a scripted one, so
    /// the whole budgeted Run composition — admission, compaction control,
    /// input budget, terminal reconciliation — is the code under test.
    fn runRootWithBoundSkillsUsingProvider(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        input: RootRunInput,
        max_turns: u32,
        stream_retry_budget: u8,
        base_provider: core.api_provider.Provider,
    ) anyerror!SkillExecution {
        const preflight = switch (input) {
            .text => |prompt| try self.preflightRunRecords(&.{prompt}),
            .parts => |parts| try self.preflightRunParts(parts),
            .continue_history => continuation: {
                var lease = try self.core_session.snapshotCommittedForRunMeasurement();
                core.agent_session.checkContinuableHistory(lease.conversation) catch |err| {
                    lease.deinit();
                    return err;
                };
                lease.deinit();
                break :continuation try self.preflightRunRecords(&.{});
            },
        };
        var budget_controller = session_budget.Controller.init(
            allocator,
            self.budget_state.profile,
            preflight,
        );
        errdefer self.reconcileBudgetedRunError(run_id, &budget_controller);
        var budget_provider = session_budget.BudgetedProvider{
            .allocator = allocator,
            .controller = &budget_controller,
            .base = base_provider,
            .run_root = true,
        };
        if (self.active_budget_controller != null)
            return error.InvalidSessionState;
        self.active_budget_controller = &budget_controller;
        defer self.active_budget_controller = null;
        // The candidate-response boundary is installed with the budgeted
        // Provider, not instead of it: the Provider measures what a response
        // costs, and this decides whether an assembled one may become durable
        // Conversation state (issue #34). Without it the stream would deliver
        // an oversized response's prefix and the loop would commit it.
        var run_admission = session_budget.RunAdmission{ .controller = &budget_controller };
        self.core_session.setResponseObserver(run_admission.observer());
        defer self.core_session.setResponseObserver(null);
        // Compaction inside the Run (issue #430) answers to the same
        // controller: checkpoint pressure may start it, its summary request
        // is admitted as maintenance, and its replacement commits only if the
        // re-measured checkpoint fits beside every live reservation.
        var checkpoint_measurer = RunCheckpointMeasurer{ .facade = self, .run_id = run_id };
        var run_compaction = session_budget.RunCompaction{
            .controller = &budget_controller,
            .measurer = checkpoint_measurer.measurer(),
        };
        self.core_session.setCompactionControl(run_compaction.control());
        defer self.core_session.setCompactionControl(null);
        // Host input submitted during the Run is budgeted by the same controller.
        self.core_session.setRunInputAdmission(SubmittedInputBudget.admission(&budget_controller));
        defer self.core_session.finishRunInputAdmission();
        const binding: ?*SkillBinding = if (self.skill_binding) |*value| value else null;
        const has_model_skill = if (binding) |value|
            materializations.supportsExactFileModes() and
                model_skill_tool.Environment.hasModelInvocable(
                    value.snapshot(),
                    value.view(),
                )
        else
            false;
        var mcp_run_view = try self.materializeMcpRunView();
        defer if (mcp_run_view) |*run_view| run_view.deinit();
        const has_mcp = if (mcp_run_view) |*run_view| run_view.entries.len != 0 else false;
        const identity = core.agent_session.RunIdentity{
            .session_id = self.core_session.session_id,
            .run_id = run_id,
        };
        var mcp_environment: ?mcp_session.Environment = if (has_mcp)
            try mcp_session.Environment.init(
                allocator,
                &mcp_run_view.?,
                self.core_session.tools.definitions,
                self.core_session.tools.dispatcher(),
                null,
            )
        else
            null;
        var mcp_environment_live = mcp_environment != null;
        defer if (mcp_environment_live) mcp_environment.?.deinit();

        var admitted = try self.core_session.admitRun(run_id, .{ .ctx = self, .emit = AbiSession.emit, .unsent_overrides = AbiSession.unsentOverrides });
        errdefer _ = admitted.finishWithoutConversation() catch {};
        admitted.stream_retry_budget = stream_retry_budget;
        if (self.active_constraints) |constraints| admitted.constraints = constraints.native();
        if (!self.startRunState(identity.session_id, run_id)) return error.CallbackFailed;
        const configured_servers = self.configuredMcpServers(admitted.abortSignal()) catch |err| {
            const completion = try admitted.finishWithoutConversation();
            if (err == error.Aborted or completion.aborted) return .aborted;
            return err;
        };
        defer if (configured_servers) |servers| servers.release();
        const base_surface = if (mcp_environment) |*environment|
            environment.surface()
        else
            core.agent_session.RunToolSurface{ .definitions = self.core_session.tools.definitions, .dispatcher = self.core_session.tools.dispatcher() };
        var configured_surface: ?mcp_configured.Surface = if (configured_servers) |servers|
            try mcp_configured.Surface.init(allocator, base_surface, servers, self.core_session.runPolicy().defer_mcp_tools)
        else
            null;
        defer if (configured_surface) |*value| value.deinit();
        self.active_configured_surface = if (configured_surface) |*value| value else null;
        defer self.active_configured_surface = null;
        const resources: ?*RunResources = try RunResources.create(self, configured_servers, binding, self.active_constraints);
        defer if (resources) |value| value.release();
        var resource_scope: ?RunResources.Scope = if (resources) |value| value.enter() else null;
        defer if (resource_scope) |*scope| scope.deinit();
        var changes: ?ConfiguredChanges = if (configured_servers) |servers| .{ .session = self.core_session, .servers = servers } else null;
        self.core_session.run_tool_changes = if (changes) |*value| value.hook() else null;
        defer self.core_session.run_tool_changes = null;
        const configured_base = if (configured_surface) |*value| value.surface() else base_surface;

        const run_root_frame: ?*policy_frame.PolicyFrame = if (has_model_skill) self.policy_root orelse return error.InvalidSessionState else null;
        if (run_root_frame) |frame| try frame.retain();
        defer if (run_root_frame) |frame| frame.release();
        var skill_environment: ?model_skill_tool.Environment = if (has_model_skill) blk: {
            const root_frame = run_root_frame.?;
            const value = binding.?;
            break :blk try model_skill_tool.Environment.init(.{
                .allocator = allocator,
                .session = self.core_session,
                .materializations = materializations,
                .snapshot = value.snapshot(),
                .availability = value.view(),
                .identity = identity,
                .base_frame = root_frame,
                .abort = &self.core_session.abort_signal,
                .event_sink = .{ .ctx = self, .emit = AbiSession.emit, .unsent_overrides = AbiSession.unsentOverrides },
                .max_turns = max_turns,
                .base_surface = configured_base,
                .base_policy = if (mcp_environment) |*environment|
                    environment.executionPolicy()
                else
                    null,
                .mcp_view = if (has_mcp) &mcp_run_view.? else null,
                .configured_servers = configured_servers,
                .budget_controller = &budget_controller,
                .request_gate = if (self.active_constraints) |constraints| constraints.native().request_gate else null,
                .ceiling = if (self.active_constraints) |constraints| constraints.native().execution_policy else null,
                .permission_owner = self.permissionForkOwner(),
            });
        } else null;
        var skill_environment_live = skill_environment != null;
        defer if (skill_environment_live) skill_environment.?.deinit() catch {};
        const run_surface = if (skill_environment) |*environment|
            environment.surface()
        else
            configured_base;
        self.active_mcp_environment = if (mcp_environment) |*environment| environment else null;
        defer self.active_mcp_environment = null;
        const execution_policy = if (skill_environment) |*environment|
            environment.executionPolicy()
        else if (mcp_environment) |*environment|
            environment.executionPolicy()
        else
            null;
        var budget_tools = session_budget.ToolEnvironment{
            .controller = &budget_controller,
            .base = run_surface,
        };
        // Debug-only structural check on the fully composed Run directory
        // (budget∘skill∘mcp∘Selection): every advertised name must resolve
        // metadata, or a wrapper reintroduced split resolution. The Run is
        // already admitted here, so an error return would bypass admitted-run
        // cleanup — panic instead, naming the offending tool.
        if (builtin.mode == .Debug) {
            if (budget_tools.surface().dispatcher.validateMetadataCoverage()) |uncovered|
                std.debug.panic(
                    "composed ToolDispatcher advertises '{s}' without metadata coverage",
                    .{uncovered},
                );
        }
        const run_attempt = switch (input) {
            .continue_history => admitted.continueHistoryWithToolSurfaceUsingProvider(
                max_turns,
                execution_policy,
                budget_tools.surface(),
                budget_provider.provider(),
            ),
            .text => |prompt| admitted.runUserMessagesWithToolSurfaceUsingProvider(
                &.{prompt},
                max_turns,
                execution_policy,
                budget_tools.surface(),
                budget_provider.provider(),
            ),
            .parts => |parts| admitted.runUserPartsWithToolSurfaceUsingProvider(
                parts,
                max_turns,
                execution_policy,
                budget_tools.surface(),
                budget_provider.provider(),
            ),
        };
        const result = run_attempt catch |run_error| {
            const callback_failed = if (skill_environment) |*environment|
                environment.callbackFailed()
            else
                false;
            var cleanup_failed = false;
            if (skill_environment) |*environment| environment.deinit() catch {
                cleanup_failed = true;
            };
            skill_environment_live = false;
            if (mcp_environment) |*environment| environment.deinit();
            mcp_environment_live = false;
            if (cleanup_failed) return error.AdmittedCleanupFailed;
            if (callback_failed) return error.CallbackFailed;
            return run_error;
        };
        if (skill_environment) |*environment| environment.deinit() catch {
            skill_environment_live = false;
            return error.AdmittedCleanupFailed;
        };
        skill_environment_live = false;
        if (mcp_environment) |*environment| environment.deinit();
        mcp_environment_live = false;
        _ = try self.finishBudgetedRun(run_id, &budget_controller);
        return .{ .completed = result };
    }

    /// Caller holds the facade Run gate and Runtime active-call guard. Pure
    /// ActivationPlan validation has already completed before this admitted
    /// boundary.
    fn admitMaterializedSkill(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        plan: *const skill_activation.ActivationPlan,
        parent_frame: *policy_frame.PolicyFrame,
    ) anyerror!SkillAdmission {
        return self.admitMaterializedSkillImpl(
            materializations,
            run_id,
            plan,
            parent_frame,
            null,
            null,
            null,
        );
    }

    fn admitMaterializedSkillBudgeted(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        plan: *const skill_activation.ActivationPlan,
        parent_frame: *policy_frame.PolicyFrame,
        budget_controller: *session_budget.Controller,
        budget_provider: *session_budget.BudgetedProvider,
        invocation_record: []const u8,
    ) anyerror!SkillAdmission {
        return self.admitMaterializedSkillImpl(
            materializations,
            run_id,
            plan,
            parent_frame,
            budget_controller,
            budget_provider,
            invocation_record,
        );
    }

    fn admitMaterializedSkillImpl(
        self: *AbiSession,
        materializations: *skill_materialization.Manager,
        run_id: u64,
        plan: *const skill_activation.ActivationPlan,
        parent_frame: *policy_frame.PolicyFrame,
        budget_controller: ?*session_budget.Controller,
        budget_provider: ?*session_budget.BudgetedProvider,
        invocation_record: ?[]const u8,
    ) anyerror!SkillAdmission {
        var mcp_run_view = try self.materializeMcpRunView();
        var keep_mcp_run_view = false;
        defer if (!keep_mcp_run_view) if (mcp_run_view) |*run_view| run_view.deinit();
        var admitted = try self.core_session.admitRun(
            run_id,
            .{ .ctx = self, .emit = AbiSession.emit, .unsent_overrides = AbiSession.unsentOverrides },
        );
        if (self.active_constraints) |constraints| admitted.constraints = constraints.native();
        if (!self.startRunState(self.core_session.session_id, run_id)) {
            _ = admitted.finishWithoutConversation() catch {};
            return error.CallbackFailed;
        }
        const configured_servers = self.configuredMcpServers(admitted.abortSignal()) catch |err| {
            const completion = try admitted.finishWithoutConversation();
            if (err == error.Aborted or completion.aborted) return .aborted;
            return err;
        };
        defer if (configured_servers) |servers| servers.release();
        const binding = if (self.skill_binding) |*value| value else null;
        const resources: ?*RunResources = RunResources.create(self, configured_servers, binding, self.active_constraints) catch |err| {
            _ = try admitted.finishWithoutConversation();
            return err;
        };
        var keep_resources = false;
        defer if (!keep_resources) if (resources) |value| value.release();
        var activation = skill_activation.activate(allocator, plan, .{
            .materializations = materializations,
            .parent_frame = parent_frame,
            .abort = admitted.abortSignal(),
            .project_dir = self.core_session.workingRoot(),
            .session_id = admitted.identity().session_id.asSlice(),
            .env = .{
                .sandbox = self.core_session.workspace.sandbox(),
                .cwd_abs = self.core_session.workingRoot(),
                .home_dir = self.core_session.workspace.home,
            },
        }) catch |activation_error| {
            const completion = try admitted.finishWithoutConversation();
            if (activation_error != error.OutOfMemory and
                (activation_error == error.Aborted or completion.aborted))
                return .aborted;
            return activation_error;
        };
        if (admitted.abortSignal().isAborted()) {
            var cleanup_failed = false;
            activation.deinit() catch {
                cleanup_failed = true;
            };
            _ = try admitted.finishWithoutConversation();
            if (cleanup_failed) return error.CoreError;
            return .aborted;
        }
        keep_mcp_run_view = true;
        keep_resources = true;
        return .{ .ready = .{
            .facade = self,
            .materializations = materializations,
            .admitted = admitted,
            .activation = activation,
            .budget_controller = budget_controller,
            .budget_provider = budget_provider,
            .invocation_record = invocation_record,
            .mcp_view = mcp_run_view,
            .resources = resources,
        } };
    }
};

const SkillAdmission = union(enum) {
    aborted,
    ready: MaterializedSkillRun,
};

const SkillExecution = union(enum) {
    aborted,
    completed: core.agent_loop.RunResult,
};

const MaterializedSkillRun = struct {
    facade: *AbiSession,
    materializations: *skill_materialization.Manager,
    admitted: core.agent_session.AdmittedRun,
    activation: skill_activation.Activation,
    budget_controller: ?*session_budget.Controller,
    budget_provider: ?*session_budget.BudgetedProvider,
    /// Borrowed from the synchronous external run when budgeted. Test-only
    /// direct admission may omit it and falls back to local construction.
    invocation_record: ?[]const u8,
    /// Exact catalog generation retained for this admitted Run.
    mcp_view: ?mcp_session.View,
    resources: ?*RunResources = null,
    /// The Host's rendered context blocks for a Skill invocation Run (#534),
    /// borrowed from the synchronous external run. It leads the invocation
    /// record in the Session Conversation and, for a fork, the child's first
    /// user record, as its own text part. Null when the Run has no context.
    context_reminder: ?[]const u8 = null,

    fn executeInline(
        self: *MaterializedSkillRun,
        plan: *const skill_activation.ActivationPlan,
        max_turns: u32,
        stream_retry_budget: u8,
    ) anyerror!SkillExecution {
        var resource_scope: ?RunResources.Scope = if (self.resources) |value| value.enter() else null;
        defer if (resource_scope) |*scope| scope.deinit();
        var owned_invocation: ?[]u8 = null;
        defer if (owned_invocation) |record| allocator.free(record);
        const invocation_record = self.invocation_record orelse blk: {
            owned_invocation = canonicalInvocationRecord(
                allocator,
                plan,
            ) catch |record_error| {
                _ = try self.finishWithoutConversation();
                return record_error;
            };
            break :blk owned_invocation.?;
        };

        const body_record = core.skills_runtime.model_tool.formatInlineResult(
            allocator,
            &plan.skill.definition,
            self.activation.tree.path(),
            self.activation.rendered_body,
        ) catch |body_error| {
            _ = try self.finishWithoutConversation();
            return body_error;
        };
        defer allocator.free(body_record);

        if (self.admitted.abortSignal().isAborted()) {
            _ = try self.finishWithoutConversation();
            return .aborted;
        }

        const budget_controller = self.budget_controller orelse {
            _ = try self.finishWithoutConversation();
            return error.InvalidSessionState;
        };
        const budget_provider = self.budget_provider orelse {
            _ = try self.finishWithoutConversation();
            return error.InvalidSessionState;
        };
        budget_controller.reconcileGeneratedRootRecords(
            self.context_reminder,
            &.{ invocation_record, body_record },
        ) catch {
            _ = try self.finishWithoutConversation();
            return .{ .completed = .{
                .stop_reason = .api_error,
                .turns = 0,
                .tool_calls = 0,
            } };
        };

        const binding = if (self.facade.skill_binding) |*value| value else {
            _ = try self.finishWithoutConversation();
            return error.InvalidSessionState;
        };
        const has_mcp = if (self.mcp_view) |*run_view| run_view.entries.len != 0 else false;
        const root_mcp_restrictions = [_]mcp_session.SkillRestriction{.{
            .allowed = plan.skill.definition.allowed_tools,
            .disallowed = plan.skill.definition.disallowed_tools,
        }};
        var mcp_environment: ?mcp_session.Environment = if (has_mcp)
            mcp_session.Environment.initRestricted(
                allocator,
                &self.mcp_view.?,
                self.admitted.session.tools.definitions,
                self.admitted.session.tools.dispatcher(),
                null,
                &root_mcp_restrictions,
            ) catch |environment_error| {
                _ = try self.finishWithoutConversation();
                return environment_error;
            }
        else
            null;
        var mcp_environment_live = mcp_environment != null;
        defer if (mcp_environment_live) mcp_environment.?.deinit();
        const configured_servers = if (self.resources) |value| value.servers else null;
        var configured_surface: ?mcp_configured.Surface = if (configured_servers) |servers| mcp_configured.Surface.init(allocator, .{
            .definitions = self.admitted.session.tools.definitions,
            .dispatcher = self.admitted.session.tools.dispatcher(),
        }, servers, self.admitted.session.runPolicy().defer_mcp_tools) catch |err| {
            _ = try self.finishWithoutConversation();
            return err;
        } else null;
        defer if (configured_surface) |*surface| surface.deinit();
        const previous_configured_surface = self.facade.active_configured_surface;
        self.facade.active_configured_surface = if (configured_surface) |*surface| surface else null;
        defer self.facade.active_configured_surface = previous_configured_surface;
        var changes: ?ConfiguredChanges = if (configured_servers) |servers| .{ .session = self.admitted.session, .servers = servers } else null;
        self.admitted.session.run_tool_changes = if (changes) |*value| value.hook() else null;
        defer self.admitted.session.run_tool_changes = null;
        var configured_restriction: ?mcp_configured.Restriction = if (configured_servers) |servers| .{ .servers = servers, .parent = self.activation.frame.executionPolicy(), .rules = &root_mcp_restrictions } else null;
        const configured_policy = if (configured_restriction) |*restriction| restriction.policy() else null;
        const configured_base = if (configured_surface) |*surface| surface.surface() else null;
        var environment: ?model_skill_tool.Environment =
            if (model_skill_tool.Environment.hasModelInvocable(
                binding.snapshot(),
                binding.view(),
            ))
                model_skill_tool.Environment.init(.{
                    .allocator = allocator,
                    .session = self.admitted.session,
                    .materializations = self.materializations,
                    .snapshot = binding.snapshot(),
                    .availability = binding.view(),
                    .identity = self.admitted.identity(),
                    .base_frame = self.activation.frame,
                    .abort = @constCast(self.admitted.abortSignal()),
                    .event_sink = .{
                        .ctx = self.facade,
                        .emit = AbiSession.emit,
                        .unsent_overrides = AbiSession.unsentOverrides,
                    },
                    .max_turns = max_turns,
                    .base_surface = if (configured_base) |surface| surface else if (mcp_environment) |*mcp_env|
                        mcp_env.surface()
                    else
                        null,
                    .base_policy = if (configured_policy) |policy| policy else if (mcp_environment) |*mcp_env|
                        mcp_env.executionPolicy()
                    else
                        null,
                    .mcp_view = if (has_mcp) &self.mcp_view.? else null,
                    .configured_servers = configured_servers,
                    .budget_controller = budget_controller,
                    .request_gate = if (self.facade.active_constraints) |constraints| constraints.native().request_gate else null,
                    .ceiling = if (self.facade.active_constraints) |constraints| constraints.native().execution_policy else null,
                    .permission_owner = self.facade.permissionForkOwner(),
                }) catch |environment_error| {
                    _ = try self.finishWithoutConversation();
                    return environment_error;
                }
            else
                null;
        var environment_live = environment != null;
        defer if (environment_live) environment.?.deinit() catch {};
        self.facade.active_mcp_environment = if (mcp_environment) |*mcp_env| mcp_env else null;
        defer self.facade.active_mcp_environment = null;
        const unrestricted_surface = if (environment) |*env|
            env.surface()
        else if (configured_base) |surface|
            surface
        else if (mcp_environment) |*mcp_env|
            mcp_env.surface()
        else
            core.agent_session.RunToolSurface{
                .definitions = self.admitted.session.tools.definitions,
                .dispatcher = self.admitted.session.tools.dispatcher(),
            };
        var captured_surface = @import("child_tool_policy.zig").Surface{ .inner = unrestricted_surface, .frame = self.activation.frame, .servers = configured_servers, .restrictions = &root_mcp_restrictions };
        const inner_surface = if (environment != null) unrestricted_surface else captured_surface.surface();
        const execution_policy = if (environment) |*env|
            env.executionPolicy()
        else if (configured_policy) |policy|
            policy
        else if (mcp_environment) |*mcp_env|
            mcp_env.executionPolicy()
        else
            self.activation.frame.executionPolicy();
        var budget_tools = session_budget.ToolEnvironment{
            .controller = budget_controller,
            .base = inner_surface,
        };
        // Revision 28 (#452): an inline Skill invocation is the Run's own loop.
        self.admitted.stream_retry_budget = stream_retry_budget;
        // #534: the Host's context leads the invocation record, which the
        // first request sends before the Skill body.
        self.admitted.lead_text = self.context_reminder;
        const result = self.admitted.runUserMessagesWithToolSurfaceUsingProvider(
            &.{ invocation_record, body_record },
            max_turns,
            execution_policy,
            budget_tools.surface(),
            budget_provider.provider(),
        ) catch |run_error| {
            const callback_failed = if (environment) |*env|
                env.callbackFailed()
            else
                false;
            var cleanup_failed = false;
            if (environment) |*env| env.deinit() catch {
                cleanup_failed = true;
            };
            environment_live = false;
            if (mcp_environment) |*mcp_env| mcp_env.deinit();
            mcp_environment_live = false;
            self.releaseAssets() catch {
                cleanup_failed = true;
            };
            if (cleanup_failed) return error.AdmittedCleanupFailed;
            if (callback_failed) return error.CallbackFailed;
            return run_error;
        };
        var cleanup_failed = false;
        if (environment) |*env| env.deinit() catch {
            cleanup_failed = true;
        };
        environment_live = false;
        if (mcp_environment) |*mcp_env| mcp_env.deinit();
        mcp_environment_live = false;
        self.releaseAssets() catch {
            cleanup_failed = true;
        };
        if (cleanup_failed) return error.AdmittedCleanupFailed;
        return .{ .completed = result };
    }

    fn executeFork(
        self: *MaterializedSkillRun,
        plan: *const skill_activation.ActivationPlan,
        max_turns: u32,
        stream_retry_budget: u8,
    ) anyerror!SkillExecution {
        var resource_scope: ?RunResources.Scope = if (self.resources) |value| value.enter() else null;
        defer if (resource_scope) |*scope| scope.deinit();
        var owned_invocation: ?[]u8 = null;
        defer if (owned_invocation) |record| allocator.free(record);
        const invocation_record = self.invocation_record orelse blk: {
            owned_invocation = canonicalInvocationRecord(
                allocator,
                plan,
            ) catch |record_error| {
                _ = try self.finishWithoutConversation();
                return record_error;
            };
            break :blk owned_invocation.?;
        };

        if (self.admitted.abortSignal().isAborted()) {
            _ = try self.finishWithoutConversation();
            return .aborted;
        }

        const budget_controller = self.budget_controller orelse {
            _ = try self.finishWithoutConversation();
            return error.InvalidSessionState;
        };
        const budget_provider = self.budget_provider orelse {
            _ = try self.finishWithoutConversation();
            return error.InvalidSessionState;
        };
        budget_controller.reconcileGeneratedRootRecords(
            self.context_reminder,
            &.{invocation_record},
        ) catch {
            _ = try self.finishWithoutConversation();
            return .{ .completed = .{
                .stop_reason = .api_error,
                .turns = 0,
                .tool_calls = 0,
            } };
        };

        var executor_context = ForkExecutorContext{
            .facade = self.facade,
            .session = self.admitted.session,
            .materializations = self.materializations,
            .activation = &self.activation,
            .plan = plan,
            .max_turns = max_turns,
            .stream_retry_budget = stream_retry_budget,
            .budget_controller = budget_controller,
            .budget_provider = budget_provider,
            .mcp_view = if (self.mcp_view) |*run_view| run_view else null,
            .configured_servers = if (self.resources) |value| value.servers else null,
            .context_reminder = self.context_reminder,
        };
        // #534: the Host's context leads the invocation record the Session
        // Conversation keeps, as for an inline Skill or a Text Run.
        self.admitted.lead_text = self.context_reminder;
        const result = self.admitted.runIsolated(
            &.{invocation_record},
            .{
                .ctx = &executor_context,
                .executeFn = ForkExecutorContext.execute,
            },
        ) catch |run_error| {
            self.releaseAssets() catch
                return error.AdmittedCleanupFailed;
            return run_error;
        };
        self.releaseAssets() catch return error.AdmittedCleanupFailed;
        return .{ .completed = result };
    }

    fn releaseAssets(self: *MaterializedSkillRun) !void {
        if (self.resources) |value| {
            value.release();
            self.resources = null;
        }
        var cleanup_failed = false;
        self.activation.deinit() catch {
            cleanup_failed = true;
        };
        if (self.mcp_view) |*run_view| {
            run_view.deinit();
            self.mcp_view = null;
        }
        if (cleanup_failed) return error.CoreError;
    }

    /// Test/rollback path before prompt rendering. Always closes the core
    /// lifecycle even if filesystem cleanup reports failure.
    fn finishWithoutConversation(
        self: *MaterializedSkillRun,
    ) anyerror!core.agent_session.AdmittedCompletion {
        var cleanup_failed = false;
        self.releaseAssets() catch {
            cleanup_failed = true;
        };
        const completion = try self.admitted.finishWithoutConversation();
        if (cleanup_failed) return error.CoreError;
        return completion;
    }
};

const ForkExecutorContext = struct {
    facade: *AbiSession,
    session: *core.agent_session.AgentSession,
    materializations: *skill_materialization.Manager,
    activation: *skill_activation.Activation,
    plan: *const skill_activation.ActivationPlan,
    max_turns: u32,
    /// Revision 28 (#452): the Host's budget, for a child that is the Run.
    stream_retry_budget: u8,
    budget_controller: *session_budget.Controller,
    budget_provider: *session_budget.BudgetedProvider,
    mcp_view: ?*const mcp_session.View,
    configured_servers: ?*const core.mcp_configured.Servers = null,
    /// The Host's context for a Skill invocation Run (#534): it leads the
    /// child's first user record, before the Skill body. Null for a
    /// model-invoked fork and for a Run without context.
    context_reminder: ?[]const u8 = null,

    fn execute(
        raw: *anyopaque,
        output_allocator: std.mem.Allocator,
        identity: core.agent_session.RunIdentity,
        downstream: *const core.protocol.ui_backend.UiBackend,
        abort: *const core.util_abort.AbortSignal,
        evidence: core.agent_session.RunExecutionEvidence,
        out_final_text: *std.ArrayList(u8),
    ) anyerror!core.agent_loop.RunResult {
        const self: *ForkExecutorContext = @ptrCast(@alignCast(raw));
        const mode: event_projection.Mode = switch (self.plan.context) {
            .external_run_root => .external_run_root,
            .model_tool => .model_tool,
        };
        var projector = event_projection.Projector.init(
            output_allocator,
            mode,
            downstream,
        );
        defer projector.deinit();
        const child_backend = projector.backend();
        var permission_lease = child_permission.Lease{};
        permission_lease.init(self.facade.permissionForkOwner(), &projector);
        defer permission_lease.deinit();
        const host_run: ?core.agent_session.HostRunIdentity =
            if (self.session.host_identity_ctx) |host_ctx| .{
                .identity = identity,
                .host_session_ctx = host_ctx,
                .session_tools = self.session.tools.dispatcher(),
                .background_host_tools = self.session.background_host_tools,
            } else null;
        const child_depth = try childDepth(self.activation.parent_agent_depth);
        const binding = if (self.facade.skill_binding) |*value| value else return error.InvalidSessionState;
        const has_mcp = if (self.mcp_view) |run_view| run_view.entries.len != 0 else false;
        const root_mcp_restrictions = [_]mcp_session.SkillRestriction{.{
            .allowed = self.plan.skill.definition.allowed_tools,
            .disallowed = self.plan.skill.definition.disallowed_tools,
        }};
        var mcp_environment: ?mcp_session.Environment = if (has_mcp)
            try mcp_session.Environment.initRestricted(
                output_allocator,
                self.mcp_view.?,
                self.session.tools.definitions,
                self.session.tools.dispatcher(),
                null,
                &root_mcp_restrictions,
            )
        else
            null;
        var mcp_environment_live = mcp_environment != null;
        defer if (mcp_environment_live) mcp_environment.?.deinit();
        var configured_surface: ?mcp_configured.Surface = if (self.configured_servers) |servers| try mcp_configured.Surface.init(output_allocator, .{
            .definitions = self.session.tools.definitions,
            .dispatcher = self.session.tools.dispatcher(),
        }, servers, self.session.runPolicy().defer_mcp_tools) else null;
        defer if (configured_surface) |*surface| surface.deinit();
        const previous_configured_surface = self.facade.active_configured_surface;
        self.facade.active_configured_surface = if (configured_surface) |*surface| surface else null;
        defer self.facade.active_configured_surface = previous_configured_surface;
        var configured_restriction: ?mcp_configured.Restriction = if (self.configured_servers) |servers| .{ .servers = servers, .parent = self.activation.frame.executionPolicy(), .rules = &root_mcp_restrictions } else null;
        const configured_policy = if (configured_restriction) |*restriction| restriction.policy() else null;
        const configured_base = if (configured_surface) |*surface| surface.surface() else null;
        var environment: ?model_skill_tool.Environment =
            if (model_skill_tool.Environment.hasModelInvocable(
                binding.snapshot(),
                binding.view(),
            ))
                try model_skill_tool.Environment.init(.{
                    .allocator = output_allocator,
                    .session = self.session,
                    .materializations = self.materializations,
                    .snapshot = binding.snapshot(),
                    .availability = binding.view(),
                    .identity = identity,
                    .base_frame = self.activation.frame,
                    .abort = @constCast(abort),
                    .event_sink = .{
                        .ctx = self.facade,
                        .emit = AbiSession.emit,
                        .unsent_overrides = AbiSession.unsentOverrides,
                    },
                    .max_turns = self.max_turns,
                    .agent_depth = child_depth,
                    .base_surface = if (configured_base) |surface| surface else if (mcp_environment) |*mcp_env|
                        mcp_env.surface()
                    else
                        null,
                    .base_policy = if (configured_policy) |policy| policy else if (mcp_environment) |*mcp_env|
                        mcp_env.executionPolicy()
                    else
                        null,
                    .mcp_view = if (has_mcp) self.mcp_view else null,
                    .configured_servers = self.configured_servers,
                    .budget_controller = self.budget_controller,
                    .request_gate = if (self.facade.active_constraints) |constraints| constraints.native().request_gate else null,
                    .ceiling = if (self.facade.active_constraints) |constraints| constraints.native().execution_policy else null,
                    .permission_owner = self.facade.permissionForkOwner(),
                })
            else
                null;
        var environment_live = environment != null;
        defer if (environment_live) environment.?.deinit() catch {};
        const unrestricted_surface = if (environment) |*env|
            env.surface()
        else if (configured_base) |surface|
            surface
        else if (mcp_environment) |*mcp_env|
            mcp_env.surface()
        else
            core.agent_session.RunToolSurface{
                .definitions = self.session.tools.definitions,
                .dispatcher = self.session.tools.dispatcher(),
            };
        var captured_surface = @import("child_tool_policy.zig").Surface{ .inner = unrestricted_surface, .frame = self.activation.frame, .servers = self.configured_servers, .restrictions = &root_mcp_restrictions };
        const inner_surface = if (environment != null) unrestricted_surface else captured_surface.surface();
        // The child runs on its own Conversation, discarded when it returns;
        // its tool results and assistant increments never reach the Session
        // checkpoint, so they reserve and cap but do not grow the durable
        // estimate (session_budget.DurableScope). Only the final text below is
        // durable, charged once through commitDurable.
        var budget_tools = session_budget.ToolEnvironment{
            .controller = self.budget_controller,
            .base = inner_surface,
            .scope = .transient,
        };
        const child_surface = budget_tools.surface();
        var child_provider = session_budget.BudgetedProvider{
            .allocator = self.budget_provider.allocator,
            .controller = self.budget_controller,
            .base = self.budget_provider.base,
            .scope = .transient,
        };
        const execution_policy = if (environment) |*env|
            env.executionPolicy()
        else if (configured_policy) |policy|
            policy
        else if (mcp_environment) |*mcp_env|
            mcp_env.executionPolicy()
        else
            self.activation.frame.executionPolicy();

        var constraint_intersection: core.agent_session.ExecutionPolicyIntersection = undefined;
        const effective_execution_policy = if (evidence.execution_policy) |ceiling| blk: {
            constraint_intersection = .{ .plugin = ceiling, .facade = execution_policy };
            break :blk constraint_intersection.policy();
        } else execution_policy;

        self.facade.active_mcp_environment = if (mcp_environment) |*mcp_env| mcp_env else null;
        defer self.facade.active_mcp_environment = null;

        // 缺陷 A 修复:子 Agent 系统提示 = `metacodes:subagent` + 环境段(cwd=workspace.root),
        // 继承 Session 的提示词档案(#184)。runIsolated 已渲染、记入 journal 并投递 manifest,
        // 这里逐字节发送同一份。
        const subagent_system_prompt = evidence.system_prompt orelse return error.InvalidSessionState;

        // #534: a Skill invocation Run's context leads the child's first user
        // record as its own text part, so the child's first request carries
        // it before the Skill body, in the bytes a Text Run's record has. The
        // child takes the Conversation's ownership at the call.
        const child_conversation: ?core.conversation.Conversation = if (self.context_reminder) |reminder| conversation: {
            var conversation = core.conversation.Conversation.init(output_allocator);
            errdefer conversation.deinit();
            const record = try core.message.userMessageFromParts(output_allocator, &.{
                .{ .text = reminder },
                .{ .text = self.activation.rendered_body },
            });
            conversation.append(record) catch |err| {
                record.deinit(output_allocator);
                return err;
            };
            break :conversation conversation;
        } else null;

        const kg_inputs = self.session.kgRunInputs();
        var kg_first_request: core.agent_session.AgentSession.KgFirstRequest = switch (mode) {
            .external_run_root => self.session.kgFirstRequest(self.activation.rendered_body),
            .model_tool => .{ .allocator = allocator },
        };
        defer kg_first_request.deinit();
        const child = core.subagent.spawnAgentSink(
            output_allocator,
            child_provider.provider(),
            self.session.provider.anthropicClient(),
            child_surface.definitions,
            permission_lease.permissionContext(),
            abort,
            self.activation.rendered_body,
            .{
                .preview = self.session.runtime.preview,
                .max_turns = self.max_turns,
                // A Skill invocation Run ends with its child's stop reason, so
                // the child's failure is the Run's. A model-invoked fork's is a
                // tool result the parent model can react to.
                .model_error_out = switch (mode) {
                    .external_run_root => &self.session.last_model_error,
                    .model_tool => null,
                },
                // Revision 28 (#452): a child that is the Run streams the
                // Run's visible output, so the Host's budget applies to it; a
                // model-invoked fork's output is a tool result and has none.
                .retractable_stream_retries = switch (mode) {
                    .external_run_root => self.stream_retry_budget,
                    .model_tool => 0,
                },
                .system_prompt = subagent_system_prompt,
                .session = identity.session_id,
                .agent_depth = child_depth,
                .tool_dispatcher = child_surface.dispatcher,
                .resource_lease = self.session.run_resources_lease,
                .request_gate = if (self.facade.active_constraints) |constraints| constraints.native().request_gate else null,
                .skills_set = self.session.run_skills,
                .dyn_registry = if (self.configured_servers) |servers| &servers.registry else null,
                .mcp_sessions = if (self.configured_servers) |servers| &servers.sessions_view else null,
                .execution_policy = effective_execution_policy,
                .tool_observer = evidence.tool_observer,
                .execution_boundary = evidence.execution_boundary,
                .run_gates = switch (mode) {
                    .external_run_root => evidence.run_gates,
                    .model_tool => null,
                },
                .cost_budget_usd = switch (mode) {
                    .external_run_root => evidence.cost_budget_usd,
                    .model_tool => null,
                },
                .background_request = switch (mode) {
                    .external_run_root => evidence.background_request,
                    .model_tool => null,
                },
                .host_run = host_run,
                // SubagentResult has no resumable suspend payload. Allowing a
                // child UI request here would lose that payload at this
                // adapter boundary, so fork children fail closed instead.
                .ui_requester = null,
                .read_state = &self.session.read_state,
                .jobs = if (self.session.jobs) |*jobs| jobs else null,
                .agent_jobs = if (self.session.agent_jobs) |*registry| registry else null,
                .event_projection = switch (mode) {
                    .external_run_root => .run_root,
                    .model_tool => .model_tool,
                },
                // Revision 23 (#277): a Skill invocation Run is the Run, on
                // the Run's thread, so it is charged to the Session's goal. A
                // model-invoked fork may run beside other tools: never.
                .goal_meter = switch (mode) {
                    .external_run_root => &self.session.goal_meter,
                    .model_tool => null,
                },
                .model_override = null,
                .project_dir = self.session.workingRoot(),
                .env = .{
                    .sandbox = self.session.workspace.sandbox(),
                    .cwd_abs = self.session.workingRoot(),
                    .resolve_relative_paths = true,
                    .home_dir = self.session.workspace.home,
                    .state_root = self.session.workspace.state_root,
                    .additional_dirs = self.session.permission_ctx.match_ctx.additional_dirs,
                    .kg = kg_inputs.kg,
                    .kg_projects_dir = kg_inputs.projects_dir,
                },
                .prebuilt_conversation = child_conversation,
                .inject_user_context = kg_first_request.user_context,
                .synthetic_user_input = kg_first_request.recall,
            },
            &child_backend,
        ) catch |run_error| {
            const callback_failed = if (environment) |*env|
                env.callbackFailed()
            else
                false;
            if (callback_failed) return error.CallbackFailed;
            return run_error;
        };
        defer child.deinit();
        try projector.appendFinalText(out_final_text);
        // runIsolated appends this text to the Session Conversation as an
        // assistant message. That is the one durable byte range a transient
        // child leaves behind; the envelope constant mirrors the stream
        // measurement of a text increment. A commit that does not fit marks
        // budget_exhausted and the text is withheld, so the Run ends through
        // the same terminal-marker path as a rejected root candidate.
        if (out_final_text.items.len != 0) {
            self.budget_controller.commitDurable(out_final_text.items.len + 14) catch {
                out_final_text.clearRetainingCapacity();
                return .{
                    .stop_reason = .budget,
                    .turns = child.turns,
                    .tool_calls = child.tool_calls,
                };
            };
        }
        if (environment) |*env| {
            try env.deinit();
            environment_live = false;
        }
        if (mcp_environment) |*mcp_env| {
            mcp_env.deinit();
            mcp_environment_live = false;
        }
        return .{
            .stop_reason = child.stop_reason,
            .turns = child.turns,
            .tool_calls = child.tool_calls,
        };
    }

    fn childDepth(parent: u8) error{AgentDepthExceeded}!u8 {
        if (parent >= core.tool_context.MAX_AGENT_DEPTH)
            return error.AgentDepthExceeded;
        return parent + 1;
    }
};

fn canonicalInvocationRecord(
    output_allocator: std.mem.Allocator,
    plan: *const skill_activation.ActivationPlan,
) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(output_allocator);
    defer output.deinit();
    output.writer.writeAll(
        "{\"type\":\"metask.skill-invocation/v1\",\"catalog_revision\":\"",
    ) catch return error.OutOfMemory;
    output.writer.writeAll(&plan.snapshot.revision) catch return error.OutOfMemory;
    output.writer.writeAll("\",\"skill_id\":\"") catch return error.OutOfMemory;
    output.writer.writeAll(&plan.skill.execution_id) catch return error.OutOfMemory;
    output.writer.writeAll("\",\"invocation_name\":") catch return error.OutOfMemory;
    writeJsonStringSafe(&output.writer, plan.skill.invocation_name) catch return error.OutOfMemory;
    output.writer.writeAll(",\"arguments\":{\"values\":[") catch return error.OutOfMemory;
    for (plan.arguments, 0..) |argument, index| {
        if (index != 0) output.writer.writeByte(',') catch return error.OutOfMemory;
        writeJsonStringSafe(&output.writer, argument) catch return error.OutOfMemory;
    }
    output.writer.writeAll("]}}") catch return error.OutOfMemory;
    return output.toOwnedSlice() catch error.OutOfMemory;
}

pub const TestEpilogueHook = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, run_id: u64) void,
};

var test_epilogue_hook: if (builtin.is_test) ?TestEpilogueHook else void = if (builtin.is_test) null else {};

pub fn setTestEpilogueHook(hook: ?TestEpilogueHook) void {
    if (comptime !builtin.is_test) @compileError("test epilogue hooks are unavailable in production builds");
    test_epilogue_hook = hook;
}

pub const TestCopyHook = session_copies.TestCopyHook;
pub const setTestCopyHook = session_copies.setTestCopyHook;

fn invokeTestEpilogueHook(run_id: u64) void {
    if (comptime builtin.is_test) {
        if (test_epilogue_hook) |hook| hook.runFn(hook.ctx, run_id);
    }
}

fn makeRunContext(session: *wire.SessionHandle, identity: *const core.agent_session.RunIdentity, job_id: []const u8) wire.RunContextV1 {
    return .{
        .struct_size = @sizeOf(wire.RunContextV1),
        .reserved0 = 0,
        .session = session,
        .run_id = identity.run_id,
        .session_id = view(identity.session_id.asSlice()),
        .job_id = view(job_id),
    };
}

fn runtimeFrom(handle: *wire.RuntimeHandle) *AbiRuntime {
    return @ptrCast(@alignCast(handle));
}
fn sessionFrom(handle: *wire.SessionHandle) *AbiSession {
    return @ptrCast(@alignCast(handle));
}
fn catalogFrom(handle: *wire.SkillCatalogHandle) *skill_catalog_handles.HostCatalog {
    return @ptrCast(@alignCast(handle));
}
fn catalogHandle(catalog: *skill_catalog_handles.HostCatalog) *wire.SkillCatalogHandle {
    return @ptrCast(catalog);
}

fn view(bytes: []const u8) wire.BytesViewV1 {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn borrowed(v: wire.BytesViewV1) error{ InvalidArgument, Overflow }![]const u8 {
    const len = std.math.cast(usize, v.len) orelse return error.Overflow;
    if (len == 0) return "";
    return (v.ptr orelse return error.InvalidArgument)[0..len];
}

fn text(v: wire.BytesViewV1) ![]const u8 {
    const bytes = try borrowed(v);
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    return bytes;
}

comptime {
    // The wire image cap is exactly the standard base64 encoding of the Read
    // tool's raw-image limit: one image the built-in Read tool can attach is
    // also submittable through RUN_INPUT_MULTIMODAL, and nothing larger is.
    if (wire.MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1 !=
        std.base64.standard.Encoder.calcSize(core.tool_read.MAX_IMAGE_BYTES))
        @compileError("MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1 must match the Read tool image cap");
}

/// The image media types every wired provider dialect accepts, and the
/// standard-base64 check: both live in `types.zig` so the Read tool, the
/// headless `--image` entry, this RunInput validation, and the tool_result
/// image predicate (`dialect.extractImageResult`) share one definition.
fn isSupportedImageMediaType(media_type: []const u8) bool {
    return core.types.isSupportedImageMediaType(media_type);
}

fn isStandardBase64(data: []const u8) bool {
    return core.types.isStandardBase64(data);
}

/// Wire validation for one RUN_INPUT_MULTIMODAL parts array. Every declared
/// length is bounded before the matching payload pointer is dereferenced; the
/// returned slices borrow the Host's part payloads for the synchronous call.
fn verifyImagePartSignature(
    arena: std.mem.Allocator,
    part_index: usize,
    declared_media_type: []const u8,
    base64_data: []const u8,
    out_detail: *?[]const u8,
) !void {
    const prefix_b64 = base64_data[0..@min(base64_data.len, 16)];
    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(prefix_b64) catch return error.InvalidImageBase64;
    var raw_buf: [core.types.IMAGE_SNIFF_MIN_BYTES]u8 = undefined;
    decoder.decode(raw_buf[0..decoded_len], prefix_b64) catch return error.InvalidImageBase64;
    const raw = raw_buf[0..decoded_len];
    if (core.types.sniffImageMediaType(raw)) |sniffed| {
        if (std.mem.eql(u8, sniffed, declared_media_type)) return;
        out_detail.* = try std.fmt.allocPrint(
            arena,
            "image part {d}: media_type is {s} but the data is a {s} image",
            .{ part_index, declared_media_type, core.types.imageFormatLabel(sniffed) },
        );
        return error.ImageContentMismatch;
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    try out.writer.print(
        "image part {d}: media_type is {s} but the data is not a supported image ",
        .{ part_index, declared_media_type },
    );
    if (raw.len == 0) {
        try out.writer.writeAll("(empty)");
    } else {
        try out.writer.writeAll("(first bytes ");
        try core.types.writeHexPrefix(&out.writer, raw, 8);
        try out.writer.writeByte(')');
    }
    out_detail.* = try out.toOwnedSlice();
    return error.ImageContentMismatch;
}

fn parseMultimodalParts(
    arena: std.mem.Allocator,
    parts_ptr: ?[*]const wire.RunInputPartV1,
    part_count: u64,
    out_has_image: *bool,
    out_detail: *?[]const u8,
) ![]core.message.UserContentPart {
    if (part_count == 0) return error.EmptyMultimodalInput;
    if (part_count > wire.MAX_RUN_INPUT_PARTS_V1) return error.ResourceLimit;
    const count: usize = @intCast(part_count);
    const raw_parts = (parts_ptr orelse return error.InvalidMultimodalInput)[0..count];
    var total_payload: u64 = 0;
    for (raw_parts) |part| {
        if (part.struct_size != @sizeOf(wire.RunInputPartV1) or !allZero(part.reserved))
            return error.InvalidRunInputPart;
        total_payload = std.math.add(u64, total_payload, part.text.len) catch
            return error.ResourceLimit;
        total_payload = std.math.add(u64, total_payload, part.media_type.len) catch
            return error.ResourceLimit;
        total_payload = std.math.add(u64, total_payload, part.data.len) catch
            return error.ResourceLimit;
        if (part.kind_code == wire.RUN_INPUT_PART_IMAGE and
            part.data.len > wire.MAX_RUN_INPUT_IMAGE_DATA_BYTES_V1)
            return error.ResourceLimit;
    }
    if (total_payload > wire.MAX_PROMPT_BYTES_V1) return error.ResourceLimit;
    const parsed = try arena.alloc(core.message.UserContentPart, count);
    var has_image = false;
    for (raw_parts, parsed, 0..) |part, *slot, part_index| {
        switch (part.kind_code) {
            wire.RUN_INPUT_PART_TEXT => {
                if (!canonicalEmpty(part.media_type) or !canonicalEmpty(part.data))
                    return error.InvalidRunInputPart;
                const part_text = try text(part.text);
                if (part_text.len == 0) return error.EmptyTextPart;
                slot.* = .{ .text = part_text };
            },
            wire.RUN_INPUT_PART_IMAGE => {
                if (!canonicalEmpty(part.text)) return error.InvalidRunInputPart;
                const media_type = try text(part.media_type);
                const data = try borrowed(part.data);
                if (!isSupportedImageMediaType(media_type))
                    return error.UnsupportedImageMediaType;
                if (!isStandardBase64(data)) return error.InvalidImageBase64;
                try verifyImagePartSignature(arena, part_index, media_type, data, out_detail);
                has_image = true;
                slot.* = .{ .image = .{ .media_type = media_type, .data = data } };
            },
            else => return error.UnknownRunInputPartKind,
        }
    }
    out_has_image.* = has_image;
    return parsed;
}

fn parseUserInputParts(
    arena: std.mem.Allocator,
    input: *const wire.RunInputV1,
    has_image: *bool,
    out_detail: *?[]const u8,
) ![]const core.message.UserContentPart {
    if (input.struct_size != @sizeOf(wire.RunInputV1) or !allZero(input.reserved) or
        !canonicalEmpty(input.skill_id) or !canonicalEmpty(input.catalog_revision) or
        !canonicalEmpty(input.arguments_json)) return error.InvalidUserInput;
    has_image.* = false;
    return switch (input.kind_code) {
        wire.RUN_INPUT_TEXT => parts: {
            if (input.parts != null or input.part_count != 0) return error.InvalidUserInput;
            if (input.text.len > wire.MAX_PROMPT_BYTES_V1) return error.ResourceLimit;
            const prompt = try text(input.text);
            const result = try arena.alloc(core.message.UserContentPart, 1);
            result[0] = .{ .text = prompt };
            break :parts result;
        },
        wire.RUN_INPUT_MULTIMODAL => parts: {
            if (!canonicalEmpty(input.text)) return error.InvalidUserInput;
            break :parts try parseMultimodalParts(arena, input.parts, input.part_count, has_image, out_detail);
        },
        else => error.InvalidUserInput,
    };
}

fn preflightImageInput(self: *AbiSession, has_image: bool, out_error: ?*wire.OwnedBytesV1) u32 {
    if (!has_image) return wire.STATUS_OK;
    const resolution = self.core_session.provider.provider().imageInput(null);
    if (resolution.supported) return wire.STATUS_OK;
    return fail(
        if (resolution.isUnknown()) wire.STATUS_IMAGE_INPUT_CAPABILITY_UNKNOWN else wire.STATUS_IMAGE_INPUT_UNSUPPORTED,
        switch (resolution.source) {
            .unknown => "image input capability of the Session model is unknown: no Host declaration, provider catalog entry or built-in model family covers it; declare it in SessionHostConfigV1.model_capabilities",
            .host => "the Session model does not take image input (declared by the Host)",
            .catalog => "the Session model does not take image input (declared by the provider catalog)",
            .model_family => "the Session model does not take image input (built-in model family)",
        },
        out_error,
    );
}

/// Wire validation of a prompt profile: layouts, codes and limits, every
/// length bounded before its pointer is read. The profile's own rules are
/// `refusePromptProfile`'s. Slices borrow the Host's memory for the call.
/// Revision 21: the Host's model-capability declarations, validated and
/// borrowed from the call (the Session copies them). Null with a zero count is
/// no statement; every entry names a distinct model (ignoring case) and says
/// SUPPORTED or UNSUPPORTED - zero is not a declaration.
/// Revision 24 (issue #277): the Host's `TeamConfigV1`, validated, as a core
/// `TeamConfig` borrowing the wire byte views (create copies what it keeps).
/// Null is no team. Every malformed field is `error.InvalidTeamConfig`.
fn parseTeamConfig(team_ptr: ?*const wire.TeamConfigV1) !?core.agent_session.TeamConfig {
    const team = team_ptr orelse return null;
    if (team.struct_size != @sizeOf(wire.TeamConfigV1) or !allZero(team.reserved))
        return error.InvalidTeamConfig;
    const role: @FieldType(core.agent_session.TeamConfig, "role") = switch (team.role_code) {
        wire.TEAM_ROLE_LEAD => .lead,
        wire.TEAM_ROLE_MEMBER => .member,
        else => return error.InvalidTeamConfig,
    };
    const team_name = borrowed(team.team_name) catch return error.InvalidTeamConfig;
    const member_name = borrowed(team.member_name) catch return error.InvalidTeamConfig;
    const lead_session = borrowed(team.lead_session_id) catch return error.InvalidTeamConfig;
    const member_lease = borrowed(team.member_lease) catch return error.InvalidTeamConfig;
    if (team_name.len > wire.MAX_TEAM_NAME_BYTES_V1 or member_name.len > wire.MAX_TEAM_MEMBER_BYTES_V1)
        return error.InvalidTeamConfig;
    switch (role) {
        .lead => {
            // A lead names its team through TeamCreate; the member fields are empty.
            if (member_name.len != 0 or lead_session.len != 0 or member_lease.len != 0)
                return error.InvalidTeamConfig;
        },
        .member => {
            if (team_name.len == 0 or member_name.len == 0) return error.InvalidTeamConfig;
            if (core.session_id.SessionId.fromSlice(lead_session) == null or
                core.session_id.SessionId.fromSlice(member_lease) == null)
                return error.InvalidTeamConfig;
        },
    }
    return .{
        .role = role,
        .team_name = team_name,
        .member_name = member_name,
        .lead_session_id = lead_session,
        .member_lease = member_lease,
    };
}

fn parseModelCapabilities(
    arena: std.mem.Allocator,
    host: *const wire.SessionHostConfigV1,
    metadata: *u64,
) ![]const core.image_capability.Declaration {
    if (host.model_capability_count == 0) {
        if (host.model_capabilities != null) return error.InvalidModelCapabilities;
        return &.{};
    }
    if (host.model_capability_count > wire.MAX_MODEL_CAPABILITIES_V1) return error.ResourceLimit;
    const count: usize = @intCast(host.model_capability_count);
    const raw = (host.model_capabilities orelse return error.InvalidModelCapabilities)[0..count];
    const out = try arena.alloc(core.image_capability.Declaration, count);
    for (raw, out, 0..) |entry, *slot, i| {
        if (entry.struct_size != @sizeOf(wire.ModelCapabilityV1) or entry.reserved1 != 0)
            return error.InvalidModelCapabilities;
        if (entry.model.len > wire.MAX_MODEL_CAPABILITY_MODEL_BYTES_V1) return error.ResourceLimit;
        try addMetadata(metadata, entry.model.len, wire.MAX_SESSION_METADATA_BYTES_V1);
        const model = try text(entry.model);
        if (model.len == 0) return error.InvalidModelCapabilities;
        for (out[0..i]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier.model, model)) return error.DuplicateModelCapability;
        }
        const limits = try parseModelProfile(entry.profile);
        if (entry.image_input_code == 0 and limits.max_input_tokens == null and limits.max_tokens == null)
            return error.InvalidModelCapabilities;
        slot.* = .{
            .model = model,
            .max_input_tokens = limits.max_input_tokens,
            .max_tokens = limits.max_tokens,
            .image_input = switch (entry.image_input_code) {
                0 => null,
                wire.CAPABILITY_SUPPORTED => true,
                wire.CAPABILITY_UNSUPPORTED => false,
                else => return error.InvalidModelCapabilities,
            },
        };
    }
    return out;
}

const ModelTokenLimits = struct {
    max_input_tokens: ?u32 = null,
    max_tokens: ?u32 = null,
};

fn parseModelProfile(raw_ptr: ?*const wire.ModelProfileV1) error{InvalidModelCapabilities}!ModelTokenLimits {
    const profile = raw_ptr orelse return .{};
    if (profile.struct_size != @sizeOf(wire.ModelProfileV1) or profile.reserved0 != 0 or !allZero(profile.reserved))
        return error.InvalidModelCapabilities;
    return .{
        .max_input_tokens = try declaredTokenLimit(profile.max_input_tokens),
        .max_tokens = try declaredTokenLimit(profile.max_tokens),
    };
}

fn declaredTokenLimit(value: u64) error{InvalidModelCapabilities}!?u32 {
    if (value == 0) return null;
    return std.math.cast(u32, value) orelse error.InvalidModelCapabilities;
}

fn parsePromptProfile(
    arena: std.mem.Allocator,
    raw_ptr: ?*const wire.PromptProfileV1,
) !core.prompt_sections.Profile {
    const raw = raw_ptr orelse return .{};
    if (raw.struct_size != @sizeOf(wire.PromptProfileV1) or raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidPromptProfile;
    if (raw.section_count == 0) {
        if (raw.sections != null) return error.InvalidPromptProfile;
        return .{};
    }
    if (raw.section_count > wire.MAX_PROMPT_PROFILE_SECTIONS_V1) return error.ResourceLimit;
    const count: usize = @intCast(raw.section_count);
    const raw_sections = (raw.sections orelse return error.InvalidPromptProfile)[0..count];
    var total: u64 = 0;
    for (raw_sections) |section| {
        if (section.struct_size != @sizeOf(wire.PromptSectionV1) or section.reserved0 != 0 or
            !allZero(section.reserved) or section.interpolate > 1)
            return error.InvalidPromptProfile;
        if (section.id.len > core.prompt_sections.kernel_prefix.len + core.prompt_sections.max_id_name_bytes or
            section.text.len > wire.MAX_PROMPT_SECTION_TEXT_BYTES_V1)
            return error.ResourceLimit;
        total += section.text.len;
        if (total > wire.MAX_PROMPT_PROFILE_TEXT_BYTES_V1) return error.ResourceLimit;
    }
    const sections = try arena.alloc(core.prompt_sections.ProfileSection, count);
    for (raw_sections, sections) |section, *out| {
        // An empty view is canonical: the profile's rules then decide.
        if ((section.id.len == 0 and section.id.ptr != null) or
            (section.text.len == 0 and section.text.ptr != null))
            return error.InvalidPromptProfile;
        out.* = .{
            .op = switch (section.op_code) {
                wire.PROMPT_OP_ADD => .add,
                wire.PROMPT_OP_REPLACE => .replace,
                wire.PROMPT_OP_REMOVE => .remove,
                else => return error.InvalidPromptProfile,
            },
            .id = try text(section.id),
            .order = section.order,
            .text = try text(section.text),
            .interpolate = section.interpolate == 1,
        };
    }
    return .{ .sections = sections };
}

/// The one credential rule (`credential_cell.validate`) applied to a
/// Session's create and restore before anything is built, as
/// `update_credential` applies it: a refusal names the rule, never the
/// bytes. A credential the rule refuses could never authenticate, and one
/// with CR LF would trip the HTTP client's header assertion on the first
/// request.
fn refuseInvalidCredential(api_key: []const u8, out_error: ?*wire.OwnedBytesV1) ?u32 {
    core.api_credential_cell.validate(api_key) catch |err| return failError(switch (err) {
        error.CredentialTooLong => wire.STATUS_RESOURCE_LIMIT,
        error.EmptyCredential, error.InvalidCredentialByte => wire.STATUS_INVALID_ARGUMENT,
    }, err, out_error);
    return null;
}

/// INVALID_ARGUMENT naming the entry and the rule when the kernel refuses the
/// profile, else null.
fn refusePromptProfile(profile: core.prompt_sections.Profile, out_error: ?*wire.OwnedBytesV1) ?u32 {
    const diagnostic = core.system_prompt.validateProfile(profile) orelse return null;
    var buf: [512]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "{f}", .{diagnostic}) catch "invalid prompt profile";
    return fail(wire.STATUS_INVALID_ARGUMENT, message, out_error);
}

/// Wire validation of a Run's context blocks, bounded like the profile. The
/// blocks' own rules are checked by `core.context_blocks.validate`.
fn parseContextBlocks(
    arena: std.mem.Allocator,
    blocks_ptr: ?[*]const wire.ContextBlockV1,
    block_count: u64,
) ![]core.context_blocks.Block {
    if (block_count == 0) {
        if (blocks_ptr != null) return error.InvalidContextBlocks;
        return &.{};
    }
    if (block_count > wire.MAX_CONTEXT_BLOCKS_V1) return error.ResourceLimit;
    const count: usize = @intCast(block_count);
    const raw_blocks = (blocks_ptr orelse return error.InvalidContextBlocks)[0..count];
    var total: u64 = 0;
    for (raw_blocks) |block| {
        if (block.struct_size != @sizeOf(wire.ContextBlockV1) or block.reserved0 != 0 or !allZero(block.reserved))
            return error.InvalidContextBlocks;
        if (block.label.len > wire.MAX_CONTEXT_BLOCK_LABEL_BYTES_V1 or
            block.text.len > wire.MAX_CONTEXT_BLOCK_TEXT_BYTES_V1)
            return error.ResourceLimit;
        total += block.label.len + block.text.len;
        if (total > wire.MAX_CONTEXT_BLOCKS_TOTAL_BYTES_V1) return error.ResourceLimit;
    }
    const blocks = try arena.alloc(core.context_blocks.Block, count);
    for (raw_blocks, blocks) |block, *out| {
        if ((block.label.len == 0 and block.label.ptr != null) or
            (block.text.len == 0 and block.text.ptr != null))
            return error.InvalidContextBlocks;
        out.* = .{ .label = try text(block.label), .text = try text(block.text) };
    }
    return blocks;
}

/// Revision 22 (#276): the runtime's `currentDate` block for this Run, or
/// null when the Host turned it off or supplied its own. Every input kind
/// takes it: a Skill invocation carries context too (#534). A Host
/// `currentDate` block together with an explicit UTC offset is two answers to
/// one question and is refused.
fn timeContextBlock(
    arena: std.mem.Allocator,
    options: *const wire.RunOptionsV1,
    host_blocks: []const core.context_blocks.Block,
    unix_seconds: i64,
    session_dated: bool,
) !?core.context_blocks.Block {
    const host_has_time = for (host_blocks) |block| {
        if (std.mem.eql(u8, block.label, core.time_context.label)) break true;
    } else false;
    const zone: core.time_context.Zone = switch (options.time_context_code) {
        wire.TIME_CONTEXT_SYSTEM => blk: {
            if (options.utc_offset_minutes != 0) return error.InvalidTimeContext;
            if (host_has_time or session_dated) return null;
            break :blk core.time_context.systemZone(unix_seconds);
        },
        wire.TIME_CONTEXT_UTC_OFFSET => blk: {
            if (host_has_time or session_dated) return error.ConflictingTimeContext;
            break :blk core.time_context.Zone.fromHostOffset(options.utc_offset_minutes) catch
                return error.InvalidTimeContext;
        },
        wire.TIME_CONTEXT_OFF => {
            if (options.utc_offset_minutes != 0) return error.InvalidTimeContext;
            return null;
        },
        else => return error.InvalidTimeContext,
    };
    return .{
        .label = core.time_context.label,
        .text = try core.time_context.today(arena, unix_seconds, &zone),
    };
}

fn ownedSlice(v: wire.OwnedBytesV1) error{ InvalidArgument, Overflow }![]const u8 {
    return borrowed(.{ .ptr = v.ptr, .len = v.len });
}

fn canonicalOwned(v: wire.OwnedBytesV1) bool {
    return (v.len == 0) == (v.ptr == null);
}

fn canonicalEmpty(v: wire.BytesViewV1) bool {
    return v.ptr == null and v.len == 0;
}

fn hasReleaseToken(v: wire.OwnedBytesV1) bool {
    return v.ptr != null or v.len != 0;
}

fn allZero(values: anytype) bool {
    for (values) |value| if (value != 0) return false;
    return true;
}

fn emptyError(out_error: ?*wire.OwnedBytesV1) void {
    if (out_error) |out| out.* = .{ .ptr = null, .len = 0 };
}

fn writeDiagnostic(diagnostic_allocator: std.mem.Allocator, message: []const u8, out_error: ?*wire.OwnedBytesV1) void {
    const out = out_error orelse return;
    // Diagnostics are best-effort side output. Failure to allocate human-readable
    // text must never replace the machine-readable status of the operation.
    out.* = .{ .ptr = null, .len = 0 };
    const copy = diagnostic_allocator.dupe(u8, message) catch return;
    out.* = .{ .ptr = copy.ptr, .len = copy.len };
}

fn fail(status: u32, message: []const u8, out_error: ?*wire.OwnedBytesV1) u32 {
    writeDiagnostic(allocator, message, out_error);
    return status;
}

fn failError(status: u32, err: anyerror, out_error: ?*wire.OwnedBytesV1) u32 {
    var buf: [192]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "{s}: {s}", .{ statusText(status), @errorName(err) }) catch "AgentCore operation failed";
    return fail(status, message, out_error);
}

fn failInputError(err: anyerror, detail: ?[]const u8, out_error: ?*wire.OwnedBytesV1) u32 {
    const status = inputErrorStatus(err);
    if (detail) |message| return fail(status, message, out_error);
    return failError(status, err, out_error);
}

fn hostPathFailure(err: host_path.Error, comptime field: []const u8, out_error: ?*wire.OwnedBytesV1) u32 {
    return switch (err) {
        error.OutOfMemory => fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error),
        error.UnsupportedVerbatimPath => fail(wire.STATUS_INVALID_ARGUMENT, host_path.refusal(field), out_error),
    };
}

fn statusText(status: u32) []const u8 {
    return switch (status) {
        wire.STATUS_INVALID_ARGUMENT => "invalid argument",
        wire.STATUS_GOAL_CONFLICT => "goal conflict",
        wire.STATUS_MESSAGE_POSITION_OUT_OF_RANGE => "message position out of range",
        wire.STATUS_NOT_USER_MESSAGE => "not a user message",
        wire.STATUS_MESSAGE_POSITION_COMPACTED => "message position compacted",
        wire.STATUS_CONFIG_CONFLICT => "config conflict",
        wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED => "unsupported transcript format",
        wire.STATUS_OUT_OF_MEMORY => "out of memory",
        wire.STATUS_BUSY => "busy",
        wire.STATUS_STALE_RUN => "stale run",
        wire.STATUS_TOO_LATE => "abort too late",
        wire.STATUS_INVALID_STATE => "invalid state",
        wire.STATUS_CALLBACK_FAILED => "callback failed",
        wire.STATUS_RESOURCE_LIMIT => "resource limit",
        wire.STATUS_SKILL_CATALOG_INVALID => "Skill catalog invalid",
        wire.STATUS_STALE_CATALOG => "stale Skill catalog",
        wire.STATUS_SKILL_NOT_FOUND => "Skill not found",
        wire.STATUS_INVALID_SKILL_ARGUMENTS => "invalid Skill arguments",
        wire.STATUS_SKILL_POLICY_VIOLATION => "Skill policy violation",
        wire.STATUS_SKILL_UNAVAILABLE => "Skill unavailable",
        wire.STATUS_STALE_COMPACT => "stale compact operation",
        wire.STATUS_CHECKPOINT_BUDGET_REQUIRED => "checkpoint budget required",
        wire.STATUS_CHECKPOINT_CORRUPT => "checkpoint corrupt",
        wire.STATUS_CHECKPOINT_UNSUPPORTED => "checkpoint unsupported",
        wire.STATUS_CHECKPOINT_INCOMPATIBLE => "checkpoint incompatible",
        wire.STATUS_CHECKPOINT_IO => "checkpoint I/O failed",
        wire.STATUS_CHECKPOINT_SUPERSEDED => "checkpoint superseded",
        wire.STATUS_LOGICAL_SESSION_CONFLICT => "logical Session conflict",
        wire.STATUS_MCP_NOT_REFRESHED => "MCP catalog not refreshed",
        wire.STATUS_INVALID_MCP_SELECTION => "invalid MCP selection",
        else => "AgentCore error",
    };
}

fn inputErrorStatus(err: anyerror) u32 {
    return if (err == error.OutOfMemory)
        wire.STATUS_OUT_OF_MEMORY
    else if (err == error.ResourceLimit)
        wire.STATUS_RESOURCE_LIMIT
    else
        wire.STATUS_INVALID_ARGUMENT;
}

fn runtimeErrorStatus(err: anyerror) u32 {
    return if (err == error.OutOfMemory)
        wire.STATUS_OUT_OF_MEMORY
    else if (err == error.TooManyPlugins or err == error.TooManyEffects or
        err == error.TooManyServices)
        wire.STATUS_RESOURCE_LIMIT
    else if (err == error.UnknownBuiltinTool or err == error.UnsupportedBuiltinTool or
        err == error.ToolDependencyUnavailable or err == error.PreviewFeatureDisabled or
        err == error.DuplicateToolName or err == error.InvalidHostTool or
        err == error.InvalidPackageRoot or err == error.PackageRootSymlink or
        err == error.PackageManifestMissing or err == error.PackageManifestUntrusted or
        err == error.PackageManifestTooLarge or err == error.UnsupportedSchema or
        err == error.UnsupportedCapability or err == error.InvalidManifest or
        err == error.ReservedPluginId or err == error.UnsupportedHostCapability or
        err == error.DuplicatePluginAtLayer or err == error.IncompatibleDependency or
        err == error.DependencyCycle or err == error.MissingContributionDirectory or
        err == error.ContributionDirectorySymlink or err == error.UnsupportedContribution or
        err == error.InvalidEffect or err == error.InactiveEffect or
        err == error.PluginActivationFailed or err == error.InvalidService or
        err == error.DuplicateService or err == error.UndeclaredServiceDependency or
        err == error.MissingService or err == error.ServiceTypeMismatch or
        err == error.ProcessPluginsUnsupported or err == error.ProcessConfigMissing or
        err == error.ProcessConfigUntrusted or err == error.ProcessConfigTooLarge or
        err == error.InvalidProcessConfig or err == error.UnsupportedProtocol or
        err == error.UnsupportedProcessCapability or err == error.InvalidEntrypoint or
        err == error.EntrypointOutsidePackage or err == error.EntrypointSymlink or
        err == error.EntrypointNotExecutable or err == error.EntrypointTooLarge or
        err == error.EntrypointHashMismatch or err == error.HandshakeSpawnFailed or
        err == error.HandshakeTimeout or err == error.HandshakeOutputTooLarge or
        err == error.HandshakeFailed or err == error.InvalidFrame or
        err == error.InvalidHandshake or err == error.InvalidToolDefinition or
        err == error.MissingDependency)
        wire.STATUS_INVALID_ARGUMENT
    else
        wire.STATUS_CORE_ERROR;
}

fn catalogLifecycleStatus(err: anyerror) u32 {
    return switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        error.RuntimeBusy, error.SessionBusy, error.SessionSyncing => wire.STATUS_BUSY,
        error.SessionYielding => wire.STATUS_SESSION_HANDOFF_IN_PROGRESS,
        error.RuntimeUnavailable, error.InvalidSessionState => wire.STATUS_INVALID_STATE,
        error.UnsupportedFilesystem => wire.STATUS_SKILL_UNAVAILABLE,
        error.WrongRuntime, error.WrongWorkspace, error.InvalidWorkspace, error.InvalidSource => wire.STATUS_INVALID_ARGUMENT,
        else => wire.STATUS_CORE_ERROR,
    };
}

fn catalogQueryStatus(err: anyerror) u32 {
    return switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        error.CatalogInvalid, error.InvalidScopeId => wire.STATUS_SKILL_CATALOG_INVALID,
        error.CatalogIncomplete => wire.STATUS_SKILL_CATALOG_INCOMPLETE,
        error.RuntimeBusy => wire.STATUS_BUSY,
        error.RuntimeUnavailable => wire.STATUS_INVALID_STATE,
        error.InvalidWorkspace, error.InvalidSource => wire.STATUS_INVALID_ARGUMENT,
        else => wire.STATUS_CORE_ERROR,
    };
}

fn sessionMutationStatus(err: anyerror) u32 {
    return switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        error.CheckpointBudgetRequired => wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
        error.SessionBusy, error.SessionSyncing, error.RuntimeBusy => wire.STATUS_BUSY,
        error.SessionYielding => wire.STATUS_SESSION_HANDOFF_IN_PROGRESS,
        error.InvalidSessionState, error.SkillCatalogNotBound, error.RuntimeUnavailable => wire.STATUS_INVALID_STATE,
        error.InvalidModel,
        error.InvalidRule,
        error.PermissionModeDisabled,
        error.InvalidPromptProfile,
        error.InvalidSkillId,
        error.DuplicateSkillId,
        error.ForeignSkillId,
        error.WrongRuntime,
        error.WrongWorkspace,
        error.InvalidWorkspace,
        => wire.STATUS_INVALID_ARGUMENT,
        else => wire.STATUS_CORE_ERROR,
    };
}

fn compactStatus(err: anyerror) u32 {
    return switch (err) {
        error.InvalidOperationId => wire.STATUS_INVALID_ARGUMENT,
        error.StaleCompact => wire.STATUS_STALE_COMPACT,
        error.AbortTooLate => wire.STATUS_TOO_LATE,
        error.SessionBusy => wire.STATUS_BUSY,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.CheckpointBudgetRequired => wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        error.ConcurrentMutation => wire.STATUS_CORE_ERROR,
        else => wire.STATUS_INTERNAL_ERROR,
    };
}

fn skillRunErrorStatus(self: *const AbiSession, err: anyerror) u32 {
    return switch (err) {
        error.SkillCatalogNotBound, error.InvalidSessionState => wire.STATUS_INVALID_STATE,
        error.InvalidCatalogRevision, error.InvalidSkillId => wire.STATUS_INVALID_ARGUMENT,
        error.StaleCatalog => wire.STATUS_STALE_CATALOG,
        error.SkillNotFound => wire.STATUS_SKILL_NOT_FOUND,
        error.InvalidArguments => wire.STATUS_INVALID_SKILL_ARGUMENTS,
        error.PolicyViolation, error.SkillDisabled => wire.STATUS_SKILL_POLICY_VIOLATION,
        error.SkillUnavailable, error.ModelOverrideUnavailable => wire.STATUS_SKILL_UNAVAILABLE,
        error.AgentCoreModelBindingViolation => wire.STATUS_INTERNAL_ERROR,
        error.UnsupportedFilesystem => wire.STATUS_SKILL_UNAVAILABLE,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        else => runErrorStatus(self, err),
    };
}

const TranscriptChoice = union(enum) {
    refused: u32,
    chosen: ?TranscriptPersistence,
};

fn sessionTranscript(config: *const wire.SessionCreateConfigV1, out_error: ?*wire.OwnedBytesV1) TranscriptChoice {
    const persist = switch (config.persist_transcript) {
        0 => false,
        1 => true,
        else => return .{ .refused = fail(wire.STATUS_INVALID_ARGUMENT, "persist_transcript must be 0 or 1", out_error) },
    };
    const saved_text = text(config.saved_session_id) catch |err|
        return .{ .refused = failError(wire.STATUS_INVALID_ARGUMENT, err, out_error) };
    if (!persist) {
        if (saved_text.len != 0) return .{ .refused = fail(wire.STATUS_INVALID_ARGUMENT, "saved_session_id requires persist_transcript = 1", out_error) };
        return .{ .chosen = null };
    }
    var saved_id: ?core.session_id.SessionId = null;
    if (saved_text.len != 0) {
        saved_id = hostSessionId(saved_text) orelse
            return .{ .refused = fail(wire.STATUS_INVALID_ARGUMENT, "saved_session_id is not a session id", out_error) };
    }
    const root = core.state_root.resolveSessionsRoot() catch |err| return .{ .refused = fail(
        wire.STATUS_INVALID_STATE,
        if (err == error.StateRootVerbatimUnsupported) auth_login.sessionsRootRefusal(err) else "persist_transcript needs a sessions root or state root: pass RuntimeSettingsV1.sessions_dir, set METACODES_SESSIONS_DIR, set METASK_HOME, pass RuntimeSettingsV1.state_dir, or set METACODES_HOME",
        out_error,
    ) };
    return .{ .chosen = .{ .state_root = .{ .path = root.path }, .saved_id = saved_id } };
}

fn hostSessionId(id_text: []const u8) ?core.session_id.SessionId {
    const id = core.session_id.SessionId.fromSlice(id_text) orelse return null;
    if (std.mem.eql(u8, &id.bytes, &core.session_id.SessionId.single.bytes)) return null;
    return id;
}

const NewSessionIdChoice = union(enum) {
    refused: u32,
    chosen: ?core.session_id.SessionId,
};

fn sessionNewId(config: *const wire.SessionCreateConfigV1, out_error: ?*wire.OwnedBytesV1) NewSessionIdChoice {
    const new_text = text(config.new_session_id) catch |err|
        return .{ .refused = failError(wire.STATUS_INVALID_ARGUMENT, err, out_error) };
    if (new_text.len == 0) return .{ .chosen = null };
    if (config.saved_session_id.len != 0)
        return .{ .refused = fail(wire.STATUS_INVALID_ARGUMENT, "new_session_id and saved_session_id are exclusive", out_error) };
    const id = hostSessionId(new_text) orelse
        return .{ .refused = fail(wire.STATUS_INVALID_ARGUMENT, "new_session_id is not a session id", out_error) };
    return .{ .chosen = id };
}

fn runControl(flags: u32) ?core.agent_session.RunControlConfig {
    if ((flags & ~wire.RUN_CONTROL_ALL) != 0) return null;
    return .{
        .abandoned_run = if (flags & wire.RUN_CONTROL_RECORD_ABANDONED != 0) .record_abandoned else .fail_closed,
        .project_rules = if (flags & wire.RUN_CONTROL_ENFORCE_PROJECT_RULES != 0) .enforced else .ignored,
    };
}

fn sessionCreateErrorStatus(err: anyerror) u32 {
    return switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.TranscriptNotFound, error.TranscriptExists => wire.STATUS_INVALID_ARGUMENT,
        error.UnsupportedTranscriptFormat => wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED,
        error.SessionAlreadyOpen => wire.STATUS_LOGICAL_SESSION_CONFLICT,
        error.NotRefreshed => wire.STATUS_MCP_NOT_REFRESHED,
        error.InvalidMcpBinding, error.InvalidSelection => wire.STATUS_INVALID_MCP_SELECTION,
        error.InvalidWorkspaceRoot,
        error.InvalidWorkspaceHome,
        error.InvalidBudget,
        error.InvalidProfile,
        error.ToolNotInRuntime,
        error.DuplicateToolName,
        error.ShellToolDisabled,
        error.EmptyCredential,
        error.InvalidCredentialByte,
        error.RunControlRequiresRunJournal,
        => wire.STATUS_INVALID_ARGUMENT,
        error.CredentialTooLong => wire.STATUS_RESOURCE_LIMIT,
        error.RuntimeUnavailable => wire.STATUS_INVALID_STATE,
        else => wire.STATUS_CORE_ERROR,
    };
}

fn runErrorStatus(self: *const AbiSession, err: anyerror) u32 {
    return switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.SessionBusy, error.JournalBusy => wire.STATUS_BUSY,
        error.StaleRun => wire.STATUS_STALE_RUN,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
        error.CallbackFailed => self.callbackFailureStatus(),
        error.NothingToContinue => wire.STATUS_INVALID_STATE,
        error.CheckpointBudgetRequired => wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
        error.ImageInputUnsupported => wire.STATUS_IMAGE_INPUT_UNSUPPORTED,
        else => wire.STATUS_CORE_ERROR,
    };
}

fn provider(code: u32) ?core.types.ProviderKind {
    return switch (code) {
        wire.PROVIDER_ANTHROPIC => .anthropic,
        wire.PROVIDER_OPENAI => .openai,
        wire.PROVIDER_GEMINI => .gemini,
        wire.PROVIDER_BEDROCK => .bedrock,
        else => null,
    };
}

/// Interpret protocol_kind_code in the selected provider's namespace. The
/// OpenAI-specific return type exists only because this is the adapter to the
/// current Core factory; AgentCore configuration remains provider-neutral.
fn coreOpenAiProtocol(
    kind: core.types.ProviderKind,
    protocol_code: u32,
) ?core.types.OpenAIProtocol {
    return switch (kind) {
        .openai => switch (protocol_code) {
            wire.PROTOCOL_DEFAULT => .chat_completions,
            wire.OPENAI_PROTOCOL_RESPONSES => .responses,
            else => null,
        },
        .anthropic, .gemini, .bedrock => if (protocol_code == wire.PROTOCOL_DEFAULT)
            .chat_completions
        else
            null,
    };
}

fn permissionMode(code: u32) ?core.types.PermissionMode {
    return switch (code) {
        wire.PERMISSION_DEFAULT => .default,
        wire.PERMISSION_ACCEPT_EDITS => .accept_edits,
        wire.PERMISSION_AUTO => .auto,
        wire.PERMISSION_DONT_ASK => .dont_ask,
        wire.PERMISSION_FULL_ACCESS => .bypass_permissions,
        else => null,
    };
}

/// The public name of a mode, matching its PERMISSION_* constant. Create,
/// restore and the mode update admit only the five public codes, so the
/// deprecated aliases are only a total fallback, never a public value.
fn permissionModeName(mode: core.types.PermissionMode) []const u8 {
    return switch (mode) {
        .default, .prompt => "default",
        .accept_edits => "accept_edits",
        .auto => "auto",
        .dont_ask => "dont_ask",
        .bypass_permissions, .bypass => "full_access",
    };
}

fn shellPolicy(code: u32) ?core.agent_session.ShellPolicy {
    return switch (code) {
        wire.SHELL_DISABLED => .disabled,
        wire.SHELL_SANDBOXED => .sandboxed,
        wire.SHELL_UNRESTRICTED => .unrestricted,
        else => null,
    };
}

fn runJournalMode(code: u32) ?core.agent_session.RunJournalConfig {
    return switch (code) {
        wire.RUN_JOURNAL_EPHEMERAL => .ephemeral,
        wire.RUN_JOURNAL_DURABLE_WORKSPACE => .session_under_workspace_home,
        else => null,
    };
}

fn stopReason(self: *AbiSession, reason: core.agent_loop.StopReason) error{UnsupportedStopReason}!u32 {
    return switch (reason) {
        .end_turn => wire.STOP_END_TURN,
        .max_turns => wire.STOP_MAX_TURNS,
        .aborted => wire.STOP_ABORTED,
        .tool_error => wire.STOP_TOOL_ERROR,
        // The provider still cut the answer at its output-token limit after
        // the last continuation: a provider outcome the Run reports, not a
        // contract failure. The frozen v1 wire enum does not grow, so it
        // projects onto the provider-failure code and the Session stays
        // usable (#394).
        .api_error, .max_tokens_exhausted => wire.STOP_API_ERROR,
        // The stall gate is a controlled breaker stop; the frozen v1 wire
        // enum does not grow, so it projects onto the breaker code.
        .tool_loop, .stalled => wire.STOP_TOOL_LOOP,
        .budget => wire.STOP_BUDGET,
        .backgrounded => wire.STOP_BACKGROUNDED,
        .suspended => {
            // The stateful Run has already committed Conversation changes.
            // Returning an error while leaving the facade reusable would make
            // a Host retry ambiguous and could repeat side effects.
            self.facade_poisoned.store(true, .release);
            return error.UnsupportedStopReason;
        },
    };
}

fn addMetadata(total: *u64, len: u64, total_limit: u64) error{ResourceLimit}!void {
    if (len > wire.MAX_METADATA_STRING_BYTES_V1) return error.ResourceLimit;
    total.* = std.math.add(u64, total.*, len) catch return error.ResourceLimit;
    if (total.* > total_limit) return error.ResourceLimit;
}

fn borrowedViews(
    arena: std.mem.Allocator,
    ptr: ?[*]const wire.BytesViewV1,
    count64: u64,
    metadata_total: *u64,
    metadata_limit: u64,
) ![]const []const u8 {
    if (count64 > wire.MAX_TOOL_COUNT_V1) return error.ResourceLimit;
    const count = std.math.cast(usize, count64) orelse return error.Overflow;
    if (count == 0) return &.{};
    const values = (ptr orelse return error.InvalidArgument)[0..count];
    const out = try arena.alloc([]const u8, count);
    for (values, 0..) |value, i| {
        try addMetadata(metadata_total, value.len, metadata_limit);
        out[i] = try text(value);
    }
    return out;
}

fn parseSkillPolicy(
    scratch: std.mem.Allocator,
    raw: *const wire.SkillPolicyV1,
    snapshot: *const skill_catalog.Snapshot,
) !skill_availability.Spec {
    if (raw.struct_size != @sizeOf(wire.SkillPolicyV1) or
        raw.reserved0 != 0 or
        !allZero(raw.reserved))
        return error.InvalidArgument;
    if (raw.granted_skill_id_count > wire.MAX_SKILL_CATALOG_SKILLS_V1)
        return error.ResourceLimit;
    const count = std.math.cast(usize, raw.granted_skill_id_count) orelse
        return error.Overflow;
    if (count == 0) {
        return .{ .default_state = .disabled, .exceptions = &.{} };
    }
    const ids = (raw.granted_skill_ids orelse return error.InvalidArgument)[0..count];
    const states: ?[]const u32 = if (raw.granted_skill_states) |values| values[0..count] else null;
    const exceptions = try scratch.alloc(skill_availability.Exception, count);
    for (ids, 0..) |id, index| {
        if (id.len != 64) return error.InvalidArgument;
        const execution_id = try text(id);
        const record = snapshot.findByExecutionId(execution_id) orelse
            return error.ForeignSkillId;
        const code = if (states) |values| values[index] else wire.SKILL_STATE_ON;
        exceptions[index] = .{
            .skill_id = &record.skill_id,
            .visibility = skillVisibility(code) orelse return error.InvalidArgument,
        };
    }
    return .{
        .default_state = .disabled,
        .exceptions = exceptions,
    };
}

fn skillVisibility(code: u32) ?skill_availability.Visibility {
    return switch (code) {
        wire.SKILL_STATE_ON => .on,
        wire.SKILL_STATE_NAME_ONLY => .name_only,
        wire.SKILL_STATE_USER_INVOCABLE_ONLY => .user_invocable_only,
        wire.SKILL_STATE_OFF => .off,
        else => null,
    };
}

fn parseAdditionalSkillSources(
    scratch: std.mem.Allocator,
    ptr: ?[*]const wire.SkillSourceV1,
    count64: u64,
    metadata_total: *u64,
) ![]const skill_catalog_handles.AdditionalSource {
    if (count64 > wire.MAX_SKILL_SOURCES_V1) return error.ResourceLimit;
    const count = std.math.cast(usize, count64) orelse return error.Overflow;
    if (count == 0) return &.{};
    const raw_sources = (ptr orelse return error.InvalidArgument)[0..count];
    const sources = try scratch.alloc(skill_catalog_handles.AdditionalSource, count);
    for (raw_sources, sources) |raw, *source| {
        if (raw.struct_size != @sizeOf(wire.SkillSourceV1) or
            raw.reserved0 != 0) return error.InvalidArgument;
        const scope: skill_catalog_handles.AuthorityScope = switch (raw.scope_code) {
            wire.SKILL_SOURCE_USER => .user,
            wire.SKILL_SOURCE_WORKSPACE => .workspace,
            else => return error.InvalidArgument,
        };
        try addMetadata(
            metadata_total,
            raw.root.len,
            wire.MAX_SESSION_METADATA_BYTES_V1,
        );
        try addMetadata(
            metadata_total,
            raw.source_instance_id.len,
            wire.MAX_SESSION_METADATA_BYTES_V1,
        );
        try addMetadata(
            metadata_total,
            raw.skill_namespace.len,
            wire.MAX_SESSION_METADATA_BYTES_V1,
        );
        const root = try host_path.plain(scratch, try text(raw.root));
        const source_instance_id = try text(raw.source_instance_id);
        const namespace = try text(raw.skill_namespace);
        if (root.len == 0 or !skill_catalog_handles.validSourceInstanceId(source_instance_id) or
            !skill_catalog_handles.validNamespace(namespace))
            return error.InvalidArgument;
        const canonical = skill_catalog_handles.CanonicalWorkspace.init(
            scratch,
            root,
            root,
        ) catch |err| return if (err == error.OutOfMemory)
            error.OutOfMemory
        else
            error.InvalidArgument;
        source.* = .{
            .root = canonical.root,
            .scope = scope,
            .source_instance_id = source_instance_id,
            .priority = raw.priority,
            .namespace = namespace,
        };
        // `scratch` is an Arena in every caller; the canonical strings remain
        // live through the synchronous query and are released with the Arena.
    }
    return sources;
}

fn parsePermissionRuleViews(
    scratch: std.mem.Allocator,
    ptr: ?[*]const wire.BytesViewV1,
    count64: u64,
    total_count: *u64,
    total_bytes: *u64,
) ![]const []const u8 {
    total_count.* = std.math.add(u64, total_count.*, count64) catch
        return error.ResourceLimit;
    if (total_count.* > wire.MAX_PERMISSION_RULES_V1)
        return error.ResourceLimit;
    const count = std.math.cast(usize, count64) orelse return error.Overflow;
    if (count == 0) return &.{};
    const values = (ptr orelse return error.InvalidArgument)[0..count];
    const rules = try scratch.alloc([]const u8, count);
    for (values, 0..) |value, index| {
        if (value.len == 0 or value.len > wire.MAX_PERMISSION_RULE_BYTES_V1)
            return error.InvalidRule;
        total_bytes.* = std.math.add(u64, total_bytes.*, value.len) catch
            return error.ResourceLimit;
        if (total_bytes.* > wire.MAX_PERMISSION_RULE_TOTAL_BYTES_V1)
            return error.ResourceLimit;
        rules[index] = try text(value);
    }
    return rules;
}

fn parsePermissionRuleSet(
    scratch: std.mem.Allocator,
    raw: *const wire.PermissionRuleSetV1,
) !core.permission_settings.RuleSetInput {
    if (raw.struct_size != @sizeOf(wire.PermissionRuleSetV1) or
        raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidArgument;
    var total_count: u64 = 0;
    var total_bytes: u64 = 0;
    const allow = try parsePermissionRuleViews(
        scratch,
        raw.allow,
        raw.allow_count,
        &total_count,
        &total_bytes,
    );
    const ask = try parsePermissionRuleViews(
        scratch,
        raw.ask,
        raw.ask_count,
        &total_count,
        &total_bytes,
    );
    const deny = try parsePermissionRuleViews(
        scratch,
        raw.deny,
        raw.deny_count,
        &total_count,
        &total_bytes,
    );
    return .{ .allow = allow, .ask = ask, .deny = deny };
}

fn parseMcpSelection(
    scratch: std.mem.Allocator,
    optional: ?*const wire.McpSelectionV1,
    metadata_total: *u64,
) ![]const mcp_session.Selector {
    const raw = optional orelse return &.{};
    if (raw.struct_size != @sizeOf(wire.McpSelectionV1) or
        raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidArgument;
    if (raw.selector_count > wire.MAX_MCP_TOOLS_V1)
        return error.ResourceLimit;
    const count = std.math.cast(usize, raw.selector_count) orelse
        return error.Overflow;
    if (count == 0) return &.{};
    const descriptors = (raw.selectors orelse
        return error.InvalidArgument)[0..count];
    const selectors = try scratch.alloc(mcp_session.Selector, count);
    for (descriptors, selectors) |descriptor, *selector| {
        if (descriptor.struct_size != @sizeOf(wire.McpSelectorV1) or
            descriptor.reserved0 != 0 or !allZero(descriptor.reserved) or
            allZero(descriptor.server_binding_identity[0..]))
            return error.InvalidArgument;
        if (descriptor.tool_name.len == 0 or
            descriptor.tool_name.len > wire.MAX_MCP_TOOL_NAME_BYTES_V1)
            return error.ResourceLimit;
        try addMetadata(
            metadata_total,
            descriptor.tool_name.len,
            wire.MAX_SESSION_METADATA_BYTES_V1,
        );
        selector.* = .{
            .server_binding_identity = descriptor.server_binding_identity,
            .tool_name = try text(descriptor.tool_name),
        };
    }
    return selectors;
}

fn parseDurableBudget(
    optional: ?*const wire.DurableBudgetProfileV1,
) !session_budget.Profile {
    const raw = optional orelse return .{};
    if (raw.struct_size != @sizeOf(wire.DurableBudgetProfileV1) or
        raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidArgument;
    const profile = session_budget.Profile{
        .hard_bytes = raw.hard_bytes,
        .soft_bytes = raw.soft_bytes,
        .input_cap_bytes = raw.input_cap_bytes,
        .provider_request_cap_bytes = raw.provider_request_cap_bytes,
        .provider_result_cap_bytes = raw.provider_result_cap_bytes,
        .tool_result_cap_bytes = raw.tool_result_cap_bytes,
        .mcp_result_cap_bytes = raw.mcp_result_cap_bytes,
        .audit_reserve_bytes = raw.audit_reserve_bytes,
        .terminal_reserve_bytes = raw.terminal_reserve_bytes,
    };
    try profile.validate();
    return profile;
}

fn parseCheckpointLimits(
    raw: *const wire.CheckpointLimitsV1,
) !session_checkpoint.Limits {
    if (raw.struct_size != @sizeOf(wire.CheckpointLimitsV1) or
        raw.reserved0 != 0 or raw.reserved1 != 0 or
        !allZero(raw.reserved))
        return error.InvalidArgument;
    if (raw.hard_bytes > wire.MAX_CHECKPOINT_BYTES_V1 or
        raw.chunk_bytes > wire.MAX_CHECKPOINT_CHUNK_BYTES_V1)
        return error.ResourceLimit;
    const limits = session_checkpoint.Limits{
        .hard_bytes = raw.hard_bytes,
        .chunk_bytes = raw.chunk_bytes,
        .max_section_bytes = raw.max_section_bytes,
        .max_string_bytes = raw.max_string_bytes,
        .max_messages = raw.max_messages,
        .max_blocks_per_message = raw.max_blocks_per_message,
    };
    try limits.validate();
    return limits;
}

fn parseSchema(arena: std.mem.Allocator, encoded: []const u8) !core.json.InputSchema {
    if (encoded.len > wire.MAX_TOOL_SCHEMA_BYTES_V1) return error.ResourceLimit;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, encoded, .{
        .duplicate_field_behavior = .@"error",
    });
    try validateSchemaDepth(root, 1);
    if (root != .object) return error.InvalidSchema;
    var fields = root.object.iterator();
    while (fields.next()) |field| {
        if (!std.mem.eql(u8, field.key_ptr.*, "type") and
            !std.mem.eql(u8, field.key_ptr.*, "properties") and
            !std.mem.eql(u8, field.key_ptr.*, "required") and
            !std.mem.eql(u8, field.key_ptr.*, "additionalProperties"))
            return error.InvalidSchema;
    }
    const type_value = root.object.get("type") orelse return error.InvalidSchema;
    if (type_value != .string or !std.mem.eql(u8, type_value.string, "object")) return error.InvalidSchema;
    var schema = core.json.InputSchema{ .type = type_value.string };
    if (root.object.get("properties")) |properties| {
        if (properties != .object) return error.InvalidSchema;
        if (properties.object.count() > wire.MAX_TOOL_SCHEMA_PROPERTIES_V1) return error.ResourceLimit;
        schema.properties = properties.object;
    }
    if (root.object.get("required")) |required| {
        if (required != .array) return error.InvalidSchema;
        if (required.array.items.len > wire.MAX_TOOL_SCHEMA_PROPERTIES_V1) return error.ResourceLimit;
        const names = try arena.alloc([]const u8, required.array.items.len);
        for (required.array.items, 0..) |item, i| {
            if (item != .string) return error.InvalidSchema;
            if (schema.properties == null or schema.properties.?.get(item.string) == null)
                return error.InvalidSchema;
            for (names[0..i]) |existing| {
                if (std.mem.eql(u8, existing, item.string)) return error.InvalidSchema;
            }
            names[i] = item.string;
        }
        schema.required = names;
    }
    // Boolean only. `InputSchema` can carry the boolean form losslessly
    // (issue #35); the schema-valued form still has no representation, and
    // accepting it here would reintroduce exactly the silent projection loss
    // this allowlist exists to prevent.
    if (root.object.get("additionalProperties")) |additional| {
        if (additional != .bool) return error.InvalidSchema;
        schema.additional_properties = additional.bool;
    }
    return schema;
}

fn validateSchemaDepth(value: std.json.Value, depth: u32) !void {
    if (depth > wire.MAX_TOOL_SCHEMA_DEPTH_V1) return error.ResourceLimit;
    switch (value) {
        .array => |array| for (array.items) |child| try validateSchemaDepth(child, depth + 1),
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| try validateSchemaDepth(entry.value_ptr.*, depth + 1);
        },
        else => {},
    }
}

fn validToolName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    const first = name[0];
    if (!std.ascii.isAlphabetic(first) and first != '_') return false;
    for (name[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn mcpTransport(code: u32) ?mcp_negotiation.Transport {
    return switch (code) {
        wire.MCP_TRANSPORT_STDIO => .stdio,
        wire.MCP_TRANSPORT_STREAMABLE_HTTP => .streamable_http,
        else => null,
    };
}

fn mcpNegotiationPolicy(code: u32) ?mcp_negotiation.Policy {
    return switch (code) {
        wire.MCP_NEGOTIATION_AUTO => .auto,
        wire.MCP_NEGOTIATION_MODERN_ONLY => .modern_only,
        wire.MCP_NEGOTIATION_LEGACY_ONLY => .legacy_only,
        wire.MCP_NEGOTIATION_LEGACY_2025_06_ONLY => .legacy_2025_06_only,
        else => null,
    };
}

fn parseMcpProtocolLimits(
    optional: ?*const wire.McpProtocolLimitsV1,
) !mcp_canonical.Limits {
    const raw = optional orelse return .{};
    if (raw.struct_size != @sizeOf(wire.McpProtocolLimitsV1) or
        raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidArgument;
    const result = mcp_canonical.Limits{
        .max_frame_bytes = std.math.cast(usize, raw.max_frame_bytes) orelse
            return error.Overflow,
        .max_tools = std.math.cast(usize, raw.max_tools) orelse
            return error.Overflow,
        .max_tool_name_bytes = std.math.cast(usize, raw.max_tool_name_bytes) orelse
            return error.Overflow,
        .max_text_bytes = std.math.cast(usize, raw.max_text_bytes) orelse
            return error.Overflow,
        .max_schema_bytes = std.math.cast(usize, raw.max_schema_bytes) orelse
            return error.Overflow,
        .max_json_depth = std.math.cast(u16, raw.max_json_depth) orelse
            return error.Overflow,
        .max_json_nodes = std.math.cast(u32, raw.max_json_nodes) orelse
            return error.Overflow,
        .max_cursor_bytes = std.math.cast(usize, raw.max_cursor_bytes) orelse
            return error.Overflow,
        .max_versions = std.math.cast(usize, raw.max_versions) orelse
            return error.Overflow,
    };
    try result.validate();
    if (raw.max_frame_bytes > wire.MAX_MCP_FRAME_BYTES_V1 or
        raw.max_tools > wire.MAX_MCP_TOOLS_V1 or
        raw.max_tool_name_bytes > wire.MAX_MCP_TOOL_NAME_BYTES_V1 or
        raw.max_text_bytes > wire.MAX_MCP_TEXT_BYTES_V1 or
        raw.max_schema_bytes > wire.MAX_MCP_SCHEMA_BYTES_V1 or
        raw.max_cursor_bytes > wire.MAX_MCP_CURSOR_BYTES_V1 or
        raw.max_versions > wire.MAX_MCP_PROTOCOL_VERSIONS_V1)
        return error.ResourceLimit;
    return result;
}

fn parseMcpCatalogLimits(
    optional: ?*const wire.McpCatalogLimitsV1,
) !mcp_catalog.Limits {
    const raw = optional orelse return .{};
    if (raw.struct_size != @sizeOf(wire.McpCatalogLimitsV1) or
        raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidArgument;
    if (raw.max_servers == 0 or raw.max_servers > wire.MAX_MCP_SERVERS_V1 or
        raw.max_namespace_bytes == 0 or
        raw.max_namespace_bytes > wire.MAX_MCP_NAMESPACE_BYTES_V1 or
        raw.max_issues == 0 or raw.max_issues > wire.MAX_MCP_CATALOG_ISSUES_V1)
        return error.ResourceLimit;
    return .{
        .max_servers = std.math.cast(usize, raw.max_servers) orelse
            return error.Overflow,
        .max_namespace_bytes = std.math.cast(usize, raw.max_namespace_bytes) orelse
            return error.Overflow,
        .max_issues = std.math.cast(usize, raw.max_issues) orelse
            return error.Overflow,
    };
}

const ParsedMcpSpecs = struct {
    connectors: []*AbiMcpConnector,
    specs: []mcp_catalog.ServerSpec,

    fn deinit(self: ParsedMcpSpecs) void {
        for (self.connectors) |connector| connector.connector().release();
    }
};

fn parseMcpSpecs(
    scratch: std.mem.Allocator,
    descriptors_ptr: ?[*]const wire.McpServerV1,
    descriptor_count: u64,
    limits: mcp_catalog.Limits,
    metadata_bytes: *u64,
) !ParsedMcpSpecs {
    if (descriptor_count > wire.MAX_MCP_SERVERS_V1 or
        descriptor_count > limits.max_servers)
        return error.ResourceLimit;
    const count = std.math.cast(usize, descriptor_count) orelse
        return error.Overflow;
    const descriptors = if (count == 0) &.{} else (descriptors_ptr orelse
        return error.InvalidArgument)[0..count];
    const connectors = try scratch.alloc(*AbiMcpConnector, count);
    var initialized: usize = 0;
    errdefer for (connectors[0..initialized]) |connector|
        connector.connector().release();
    const specs = try scratch.alloc(mcp_catalog.ServerSpec, count);
    for (descriptors, connectors, specs) |descriptor, *connector_slot, *spec| {
        if (descriptor.struct_size != @sizeOf(wire.McpServerV1) or
            descriptor.reserved0 != 0 or descriptor.reserved1 != 0 or
            descriptor.connector.struct_size != @sizeOf(wire.McpConnectorV1) or
            descriptor.connector.reserved0 != 0 or
            !allZero(descriptor.connector.reserved) or
            descriptor.connector.open == null or
            descriptor.connector.request == null or
            descriptor.connector.request_tool_stream == null or
            descriptor.connector.notify == null or
            descriptor.connector.close == null or
            descriptor.connector.release_response == null or
            descriptor.connector.retain_connector == null or
            descriptor.connector.release_connector == null or
            allZero(descriptor.configuration_fingerprint))
            return error.InvalidArgument;
        const transport = mcpTransport(descriptor.transport_code) orelse
            return error.InvalidArgument;
        const policy = mcpNegotiationPolicy(descriptor.negotiation_policy_code) orelse
            return error.InvalidArgument;
        if (descriptor.timeout_ms == 0) return error.InvalidArgument;
        for ([_]wire.BytesViewV1{
            descriptor.namespace,
            descriptor.client_name,
            descriptor.client_version,
        }) |value| try addMetadata(
            metadata_bytes,
            value.len,
            wire.MAX_RUNTIME_METADATA_BYTES_V1,
        );
        const namespace = try text(descriptor.namespace);
        const client_name = try text(descriptor.client_name);
        const client_version = try text(descriptor.client_version);
        if (client_name.len == 0 or client_version.len == 0)
            return error.InvalidArgument;
        const protocol_limits = try parseMcpProtocolLimits(descriptor.protocol_limits);
        const connector = try AbiMcpConnector.create(
            descriptor.connector,
            transport,
            protocol_limits.max_frame_bytes,
            descriptor.timeout_ms,
        );
        connector_slot.* = connector;
        initialized += 1;
        spec.* = .{
            .binding = descriptor.server_binding_identity,
            .namespace = namespace,
            .configuration_fingerprint = descriptor.configuration_fingerprint,
            .connector = connector.connector(),
            .transport = transport,
            .policy = policy,
            .client = .{ .name = client_name, .version = client_version },
            .timeout_ms = descriptor.timeout_ms,
            .protocol_limits = protocol_limits,
        };
    }
    return .{ .connectors = connectors, .specs = specs };
}

fn pluginLayer(code: u32) ?core.plugin.runtime.Layer {
    return switch (code) {
        wire.PLUGIN_LAYER_BUILTIN => .builtin,
        wire.PLUGIN_LAYER_PERSONAL => .personal,
        wire.PLUGIN_LAYER_PROJECT => .project,
        wire.PLUGIN_LAYER_SESSION => .session,
        wire.PLUGIN_LAYER_MANAGED => .managed,
        else => null,
    };
}

fn parseProcessPluginSources(
    scratch: std.mem.Allocator,
    optional: ?*const wire.RuntimePluginConfigV1,
    metadata_bytes: *u64,
) ![]core.agent_session.ProcessPlugin {
    const raw = optional orelse return &.{};
    if (raw.struct_size != @sizeOf(wire.RuntimePluginConfigV1) or
        raw.reserved0 != 0 or !allZero(raw.reserved))
        return error.InvalidArgument;
    if (raw.process_plugin_count > wire.MAX_PROCESS_PLUGIN_SOURCES_V1)
        return error.ResourceLimit;
    const count = std.math.cast(usize, raw.process_plugin_count) orelse
        return error.Overflow;
    const descriptors = if (count == 0) &.{} else (raw.process_plugins orelse
        return error.InvalidArgument)[0..count];
    const result = try scratch.alloc(core.agent_session.ProcessPlugin, count);
    for (descriptors, result) |descriptor, *destination| {
        if (descriptor.struct_size != @sizeOf(wire.ProcessPluginSourceV1) or
            !allZero(descriptor.reserved))
            return error.InvalidArgument;
        try addMetadata(
            metadata_bytes,
            descriptor.root.len,
            wire.MAX_RUNTIME_METADATA_BYTES_V1,
        );
        const root = try host_path.plain(scratch, try text(descriptor.root));
        if (root.len == 0 or root.len >= std.fs.max_path_bytes or
            !std.fs.path.isAbsolute(root))
            return error.InvalidArgument;
        destination.* = .{
            .root = root,
            .layer = pluginLayer(descriptor.layer_code) orelse
                return error.InvalidArgument,
        };
    }
    return result;
}

fn runtimeCreate(
    config_ptr: ?*const wire.RuntimeConfigV1,
    plugins_ptr: ?*const wire.RuntimePluginConfigV1,
    out_runtime: ?*?*wire.RuntimeHandle,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    return runtimeCreateImpl(config_ptr, plugins_ptr, out_runtime, out_error);
}

const PreviewFeatures = @import("metacodes-ai").preview.Features;
const preview_bits = [_]struct { bit: u64, feature: @import("metacodes-ai").preview.Feature }{
    .{ .bit = wire.PREVIEW_EXECUTE_CODE, .feature = .execute_code },
    .{ .bit = wire.PREVIEW_TEAMWORK, .feature = .teamwork },
    .{ .bit = wire.PREVIEW_COMMENT_GUARD, .feature = .comment_guard },
    .{ .bit = wire.PREVIEW_BACKGROUND_WATCHDOG, .feature = .background_watchdog },
    .{ .bit = wire.PREVIEW_MONITOR_EVENTS, .feature = .monitor_events },
    .{ .bit = wire.PREVIEW_TASK_EVIDENCE, .feature = .task_evidence },
    .{ .bit = wire.PREVIEW_TASK_VERIFICATION, .feature = .task_verification },
};

comptime {
    const Feature = @import("metacodes-ai").preview.Feature;
    if (preview_bits.len != std.enums.values(Feature).len) @compileError("every preview feature needs a RuntimeConfigV1.preview bit");
    var all: u64 = 0;
    for (preview_bits, 0..) |entry, index| {
        if (entry.bit != @as(u64, 1) << @intCast(@intFromEnum(entry.feature)) or @intFromEnum(entry.feature) != index)
            @compileError("RuntimeConfigV1.preview bits follow PreviewFeature order");
        all |= entry.bit;
    }
    if (all != wire.PREVIEW_ALL) @compileError("PREVIEW_ALL names every preview bit");
}

fn previewFeatures(bits: u64) ?PreviewFeatures {
    if (bits & ~wire.PREVIEW_ALL != 0) return null;
    var features: PreviewFeatures = .none;
    for (preview_bits) |entry| features = features.with(entry.feature, bits & entry.bit != 0);
    return features;
}

fn runtimeCreateImpl(
    config_ptr: ?*const wire.RuntimeConfigV1,
    plugins_ptr: ?*const wire.RuntimePluginConfigV1,
    out_runtime: ?*?*wire.RuntimeHandle,
    out_error: ?*wire.OwnedBytesV1,
) u32 {
    if (out_runtime) |out| out.* = null;
    emptyError(out_error);
    const config = config_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime config is required", out_error);
    const out = out_runtime orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_runtime is required", out_error);
    if (config.struct_size != @sizeOf(wire.RuntimeConfigV1) or config.reserved0 != 0 or config.progress_updates > 1)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid RuntimeConfigV1", out_error);
    const preview = previewFeatures(config.preview) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "RuntimeConfigV1.preview has a bit no preview feature defines", out_error);
    if (config.settings) |settings| runtime_settings.apply(settings) catch |err| switch (err) {
        error.OutOfMemory => return fail(wire.STATUS_OUT_OF_MEMORY, runtime_settings.message(err), out_error),
        else => return fail(wire.STATUS_INVALID_ARGUMENT, runtime_settings.message(err), out_error),
    };
    maybeRunStartupSessionMigration();

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var runtime_metadata: u64 = 0;
    const process_plugins = parseProcessPluginSources(
        a,
        plugins_ptr,
        &runtime_metadata,
    ) catch |err| return if (err == error.UnsupportedVerbatimPath)
        fail(wire.STATUS_INVALID_ARGUMENT, host_path.refusal("ProcessPluginSourceV1.root"), out_error)
    else
        failError(inputErrorStatus(err), err, out_error);
    const host_stream_count_u64 = if (plugins_ptr) |plugins|
        plugins.host_stream_tool_count
    else
        0;
    if (host_stream_count_u64 > wire.MAX_TOOL_COUNT_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "Host stream tool count exceeds AgentCore ABI v1 limit", out_error);
    const host_stream_count = std.math.cast(usize, host_stream_count_u64) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "Host stream tool count overflow", out_error);
    const host_stream_descriptors = if (host_stream_count == 0)
        &.{}
    else
        (plugins_ptr.?.host_stream_tools orelse
            return fail(wire.STATUS_INVALID_ARGUMENT, "host_stream_tools is required", out_error))[0..host_stream_count];
    const builtin_names = borrowedViews(
        a,
        config.builtin_tools,
        config.builtin_tool_count,
        &runtime_metadata,
        wire.MAX_RUNTIME_METADATA_BYTES_V1,
    ) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    for (builtin_names) |name| {
        if (!validToolName(name)) return fail(wire.STATUS_INVALID_ARGUMENT, "invalid builtin tool name", out_error);
    }
    const named_cron = for (builtin_names) |name| {
        if (core.agent_session.isCronBuiltin(name)) break true;
    } else false;
    const explicit_builtins = if (named_cron) blk: {
        var kept: std.ArrayList([]const u8) = .empty;
        for (builtin_names) |name| {
            if (!core.agent_session.isCronBuiltin(name)) kept.append(a, name) catch return failError(wire.STATUS_OUT_OF_MEMORY, error.OutOfMemory, out_error);
        }
        break :blk kept.items;
    } else builtin_names;
    if (config.host_tool_count > wire.MAX_TOOL_COUNT_V1 or
        host_stream_count_u64 > wire.MAX_TOOL_COUNT_V1 - config.host_tool_count or
        config.builtin_tool_count > wire.MAX_TOOL_COUNT_V1 - config.host_tool_count - host_stream_count_u64)
        return fail(wire.STATUS_RESOURCE_LIMIT, "Runtime tool count exceeds AgentCore ABI v1 limit", out_error);
    const host_count = std.math.cast(usize, config.host_tool_count) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "host tool count overflow", out_error);
    const host_descriptors = if (host_count == 0) &.{} else (config.host_tools orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "host_tools is required", out_error))[0..host_count];
    const mcp_limits = parseMcpCatalogLimits(config.mcp_catalog_limits) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const parsed_mcp = parseMcpSpecs(
        a,
        config.mcp_servers,
        config.mcp_server_count,
        mcp_limits,
        &runtime_metadata,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    defer parsed_mcp.deinit();

    const self = allocator.create(AbiRuntime) catch return fail(wire.STATUS_OUT_OF_MEMORY, "allocating Runtime failed", out_error);
    self.mcp_manager = null;
    self.configured_mcp = .{};
    self.handoffs = .{};
    self.copies = .{};
    var keep_self = false;
    defer if (!keep_self) allocator.destroy(self);
    self.catalogs = skill_catalog_handles.RuntimeCatalogs.init(allocator) catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    var keep_catalogs = false;
    defer if (!keep_catalogs) {
        self.catalogs.tryBeginDestroy() catch unreachable;
        self.catalogs.finishDestroy();
    };
    self.materializations = skill_materialization.Manager.init(allocator) catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    var keep_materializations = false;
    defer if (!keep_materializations) self.materializations.deinitFinal();
    self.host_tools = allocator.alloc(AbiHostTool, host_count) catch return fail(wire.STATUS_OUT_OF_MEMORY, "allocating Host tools failed", out_error);
    var keep_host_tools = false;
    defer if (!keep_host_tools) allocator.free(self.host_tools);
    self.host_stream_tools = allocator.alloc(AbiHostStreamTool, host_stream_count) catch return fail(wire.STATUS_OUT_OF_MEMORY, "allocating Host stream tools failed", out_error);
    var keep_host_stream_tools = false;
    defer if (!keep_host_stream_tools) allocator.free(self.host_stream_tools);
    const native_tools = a.alloc(core.agent_session.HostSyncTool, host_count) catch return fail(wire.STATUS_OUT_OF_MEMORY, "allocating Host definitions failed", out_error);
    for (host_descriptors, 0..) |descriptor, i| {
        if (descriptor.struct_size != @sizeOf(wire.HostToolV1) or descriptor.reserved0 != 0 or !allZero(descriptor.reserved) or descriptor.execute == null or descriptor.release_result == null)
            return fail(wire.STATUS_INVALID_ARGUMENT, "invalid HostToolV1", out_error);
        if (descriptor.input_schema_json.len > wire.MAX_TOOL_SCHEMA_BYTES_V1)
            return fail(wire.STATUS_RESOURCE_LIMIT, "Host tool schema exceeds AgentCore ABI v1 limit", out_error);
        addMetadata(&runtime_metadata, descriptor.name.len, wire.MAX_RUNTIME_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        addMetadata(&runtime_metadata, descriptor.description.len, wire.MAX_RUNTIME_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        addMetadata(&runtime_metadata, descriptor.input_schema_json.len, wire.MAX_RUNTIME_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        const name = text(descriptor.name) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
        if (!validToolName(name)) return fail(wire.STATUS_INVALID_ARGUMENT, "invalid Host tool name", out_error);
        if (std.mem.eql(u8, name, model_skill_tool.TOOL_NAME))
            return fail(wire.STATUS_INVALID_ARGUMENT, "Host tool name 'Skill' is reserved by AgentCore", out_error);
        const description = text(descriptor.description) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
        const schema_json = text(descriptor.input_schema_json) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
        const schema = parseSchema(a, schema_json) catch |err| return failError(inputErrorStatus(err), err, out_error);
        const binding = session_permission.deriveHostBinding(
            a,
            name,
            schema_json,
        ) catch |err| return failError(inputErrorStatus(err), err, out_error);
        self.host_tools[i] = .{
            .ctx = descriptor.ctx,
            .execute_fn = descriptor.execute.?,
            .release_fn = descriptor.release_result.?,
            .binding = binding,
        };
        native_tools[i] = .{ .definition = .{ .name = name, .description = description, .input_schema = schema }, .ctx = &self.host_tools[i], .execute = AbiHostTool.execute };
    }
    const native_stream_tools = a.alloc(core.agent_session.HostStreamTool, host_stream_count) catch return fail(wire.STATUS_OUT_OF_MEMORY, "allocating Host stream definitions failed", out_error);
    for (host_stream_descriptors, 0..) |descriptor, i| {
        if (descriptor.struct_size != @sizeOf(wire.HostStreamToolV1) or
            descriptor.reserved0 != 0 or !allZero(descriptor.reserved) or
            descriptor.execute_stream == null or descriptor.release_detail == null)
            return fail(wire.STATUS_INVALID_ARGUMENT, "invalid HostStreamToolV1", out_error);
        if (descriptor.input_schema_json.len > wire.MAX_TOOL_SCHEMA_BYTES_V1)
            return fail(wire.STATUS_RESOURCE_LIMIT, "Host stream tool schema exceeds AgentCore ABI v1 limit", out_error);
        addMetadata(&runtime_metadata, descriptor.name.len, wire.MAX_RUNTIME_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        addMetadata(&runtime_metadata, descriptor.description.len, wire.MAX_RUNTIME_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        addMetadata(&runtime_metadata, descriptor.input_schema_json.len, wire.MAX_RUNTIME_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        const name = text(descriptor.name) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
        if (!validToolName(name)) return fail(wire.STATUS_INVALID_ARGUMENT, "invalid Host stream tool name", out_error);
        if (std.mem.eql(u8, name, model_skill_tool.TOOL_NAME))
            return fail(wire.STATUS_INVALID_ARGUMENT, "Host stream tool name 'Skill' is reserved by AgentCore", out_error);
        const description = text(descriptor.description) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
        const schema_json = text(descriptor.input_schema_json) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
        const schema = parseSchema(a, schema_json) catch |err| return failError(inputErrorStatus(err), err, out_error);
        const binding = session_permission.deriveHostBinding(a, name, schema_json) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
        self.host_stream_tools[i] = .{
            .ctx = descriptor.ctx,
            .execute_fn = descriptor.execute_stream.?,
            .release_fn = descriptor.release_detail.?,
            .binding = binding,
        };
        native_stream_tools[i] = .{
            .definition = .{ .name = name, .description = description, .input_schema = schema },
            .ctx = &self.host_stream_tools[i],
            .execute = AbiHostStreamTool.execute,
        };
    }
    self.mcp_manager = mcp_catalog.Manager.init(
        allocator,
        parsed_mcp.specs,
        mcp_limits,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    var keep_mcp_manager = false;
    defer if (!keep_mcp_manager) {
        self.mcp_manager.?.deinit();
        self.mcp_manager = null;
    };
    self.core_runtime = core.agent_session.AgentRuntime.create(allocator, .{
        .builtin_tools = explicit_builtins,
        .host_sync_tools = native_tools,
        .host_stream_tools = native_stream_tools,
        .process_plugins = process_plugins,
        // Issue #277: nonzero admits the team tools into the catalog.
        .enable_teams = config.enable_teams != 0,
        .enable_cron = named_cron,
        .preview = preview,
        .progress_updates = config.progress_updates == 1,
        .telemetry = runtime_settings.telemetryEnabled(),
    }) catch |err| {
        if (err == error.ToolDependencyUnavailable)
            return fail(
                wire.STATUS_INVALID_ARGUMENT,
                "ToolDependencyUnavailable: Glob/Grep require a ripgrep executable; " ++
                    "provide rg via RG_BIN, PATH, next to the host executable or next to the AgentCore library, " ++
                    "or omit Glob/Grep from builtin_tools",
                out_error,
            );
        return failError(runtimeErrorStatus(err), err, out_error);
    };
    if (self.core_runtime.catalog.entries.len > wire.MAX_TOOL_COUNT_V1) {
        self.core_runtime.destroy() catch unreachable;
        return fail(wire.STATUS_RESOURCE_LIMIT, "Runtime tool count exceeds AgentCore ABI v1 limit", out_error);
    }
    self.configured_mcp.catalog = &self.core_runtime.catalog;
    out.* = self.handle();
    keep_host_tools = true;
    keep_host_stream_tools = true;
    keep_mcp_manager = true;
    keep_materializations = true;
    keep_catalogs = true;
    keep_self = true;
    return wire.STATUS_OK;
}

fn runtimeDestroy(handle: ?*wire.RuntimeHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = runtimeFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    self.catalogs.tryBeginDestroy() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    var destroy_committed = false;
    defer if (!destroy_committed) self.catalogs.cancelDestroy();
    self.core_runtime.destroy() catch |err|
        return failError(if (err == error.RuntimeBusy) wire.STATUS_BUSY else wire.STATUS_INVALID_STATE, err, out_error);
    if (self.mcp_manager) |*manager| manager.deinit();
    self.configured_mcp.deinit();
    self.materializations.deinitFinal();
    self.catalogs.finishDestroy();
    destroy_committed = true;
    allocator.free(self.host_tools);
    allocator.free(self.host_stream_tools);
    allocator.destroy(self);
    return wire.STATUS_OK;
}

fn runtimeQuerySkillCatalog(
    runtime_handle: ?*wire.RuntimeHandle,
    query_ptr: ?*const wire.SkillCatalogQueryV1,
    out_catalog: ?*?*wire.SkillCatalogHandle,
    out_descriptor_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_catalog) |out| out.* = null;
    if (out_descriptor_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const query = query_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "SkillCatalogQueryV1 is required", out_error);
    const catalog_out = out_catalog orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_catalog is required", out_error);
    const descriptor_out = out_descriptor_json orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_descriptor_json is required", out_error);
    if (query.struct_size != @sizeOf(wire.SkillCatalogQueryV1) or
        query.reserved0 != 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid SkillCatalogQueryV1", out_error);

    var metadata: u64 = 0;
    for ([_]wire.BytesViewV1{
        query.workspace_root,
        query.workspace_home,
        query.workspace_epoch,
    }) |value| {
        addMetadata(&metadata, value.len, wire.MAX_SESSION_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
    }
    const raw_root = text(query.workspace_root) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const raw_home = text(query.workspace_home) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const epoch = text(query.workspace_epoch) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    if (raw_root.len == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "workspace_root is required", out_error);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const root = host_path.plain(scratch.allocator(), raw_root) catch |err|
        return hostPathFailure(err, "SkillCatalogQueryV1.workspace_root", out_error);
    const home = host_path.plain(scratch.allocator(), raw_home) catch |err|
        return hostPathFailure(err, "SkillCatalogQueryV1.workspace_home", out_error);
    const additional_sources = parseAdditionalSkillSources(
        scratch.allocator(),
        query.additional_sources,
        query.additional_source_count,
        &metadata,
    ) catch |err| return if (err == error.UnsupportedVerbatimPath)
        fail(wire.STATUS_INVALID_ARGUMENT, host_path.refusal("SkillSourceV1.root"), out_error)
    else
        failError(inputErrorStatus(err), err, out_error);

    var workspace = skill_catalog_handles.CanonicalWorkspace.init(
        allocator,
        root,
        home,
    ) catch |err| return failError(catalogLifecycleStatus(err), err, out_error);
    defer workspace.deinit();
    const host = runtime.catalogs.queryWorkspace(
        runtime.materializations.io,
        &workspace,
        epoch,
        .{
            .user = query.default_user_source_priority,
            .workspace = query.default_workspace_source_priority,
        },
        additional_sources,
        .{},
    ) catch |err| return failError(catalogQueryStatus(err), err, out_error);
    var keep_host = false;
    defer if (!keep_host) host.release() catch {};

    const descriptor = allocator.dupe(u8, host.snapshot().descriptor_json) catch
        return fail(wire.STATUS_OUT_OF_MEMORY, "allocating Skill catalog descriptor failed", out_error);
    descriptor_out.* = .{ .ptr = descriptor.ptr, .len = descriptor.len };
    catalog_out.* = catalogHandle(host);
    keep_host = true;
    return wire.STATUS_OK;
}

fn skillCatalogRelease(
    handle: ?*wire.SkillCatalogHandle,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const catalog = catalogFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "Skill catalog is required", out_error));
    catalog.release() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    return wire.STATUS_OK;
}

const McpCatalogServerJson = struct {
    server_binding_identity: []const u8,
    namespace: []const u8,
    negotiated_protocol: []const u8,
    server_fingerprint: []const u8,
    cache_scope: []const u8,
    fresh: bool,
    ttl_remaining_ms: u64,
    tool_offset: u32,
    tool_count: u32,
};

const McpCatalogToolJson = struct {
    server_binding_identity: []const u8,
    canonical_name: []const u8,
    schema_fingerprint: []const u8,
    permission_binding: []const u8,
};

const McpCatalogIssueJson = struct {
    issue_id: []const u8,
    server_binding_identity: []const u8,
    tool_name: ?[]const u8,
    kind: []const u8,
    detail: []const u8,
};

const McpCatalogDescriptionJson = struct {
    schema: []const u8 = "agentcore.mcp-catalog/v1",
    catalog_generation: u64,
    desired_revision: u64,
    active_revision: u64,
    convergence: []const u8,
    catalog_fingerprint: []const u8,
    servers: []const McpCatalogServerJson,
    tools: []const McpCatalogToolJson,
    issues: []const McpCatalogIssueJson,
};

fn lowerHexAlloc(
    output_allocator: std.mem.Allocator,
    bytes: []const u8,
) error{OutOfMemory}![]u8 {
    const result = output_allocator.alloc(u8, bytes.len * 2) catch
        return error.OutOfMemory;
    const alphabet = "0123456789abcdef";
    for (bytes, 0..) |byte, index| {
        result[index * 2] = alphabet[byte >> 4];
        result[index * 2 + 1] = alphabet[byte & 0x0f];
    }
    return result;
}

fn encodeMcpCatalogDescription(
    output_allocator: std.mem.Allocator,
    optional_description: ?*const mcp_catalog.Description,
    configured: ?*const core.mcp_configured.Servers,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(output_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const empty = mcp_catalog.Description{
        .arena = undefined,
        .generation = 0,
        .desired_revision = 0,
        .active_revision = 0,
        .convergence = .converged,
        .fingerprint = [_]u8{0} ** 32,
        .servers = &.{},
        .tools = &.{},
        .issues = &.{},
    };
    const description = optional_description orelse &empty;
    const servers = try a.alloc(McpCatalogServerJson, description.servers.len);
    for (description.servers, servers) |server, *dto| dto.* = .{
        .server_binding_identity = try lowerHexAlloc(a, &server.server_binding_identity),
        .namespace = server.namespace,
        .negotiated_protocol = server.era.version(),
        .server_fingerprint = try lowerHexAlloc(a, &server.server_fingerprint),
        .cache_scope = @tagName(server.cache_scope),
        .fresh = server.fresh,
        .ttl_remaining_ms = server.ttl_remaining_ms,
        .tool_offset = server.tool_offset,
        .tool_count = server.tool_count,
    };
    const tools = try a.alloc(McpCatalogToolJson, description.tools.len);
    for (description.tools, tools) |tool, *dto| dto.* = .{
        .server_binding_identity = try lowerHexAlloc(a, &tool.server_binding_identity),
        .canonical_name = tool.canonical_name,
        .schema_fingerprint = try lowerHexAlloc(a, &tool.schema_fingerprint),
        .permission_binding = try lowerHexAlloc(a, &tool.permission_binding),
    };
    const issues = try a.alloc(McpCatalogIssueJson, description.issues.len);
    for (description.issues, issues) |issue, *dto| dto.* = .{
        .issue_id = try lowerHexAlloc(a, &issue.issue_id),
        .server_binding_identity = try lowerHexAlloc(a, &issue.server_binding_identity),
        .tool_name = issue.tool_name,
        .kind = issue.kind,
        .detail = issue.detail,
    };
    const dto = McpCatalogDescriptionJson{
        .catalog_generation = description.generation,
        .desired_revision = description.desired_revision,
        .active_revision = description.active_revision,
        .convergence = @tagName(description.convergence),
        .catalog_fingerprint = try lowerHexAlloc(a, &description.fingerprint),
        .servers = servers,
        .tools = tools,
        .issues = issues,
    };
    const catalog_json = try stringifyJson(a, dto);
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeAll(catalog_json[0 .. catalog_json.len - 1]);
    if (configured) |configured_servers| {
        try out.writer.writeAll(",\"configured\":");
        try configured_servers.writeDescription(&out.writer);
    }
    try out.writer.writeByte('}');
    if (out.written().len > wire.MAX_DESCRIPTION_JSON_BYTES_V1) return error.ResourceLimit;
    return output_allocator.dupe(u8, out.written());
}

const ConfiguredMcpRequest = struct {
    workspace_root: []const u8,
    cwd: ?[]const u8 = null,
    server: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    additional_directories: []const []const u8 = &.{},
    reconnect_command: ?[]const u8 = null,
};

fn mcpConnectConfigured(
    runtime_handle: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    const request_bytes = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    var request = provider_config.parse(ConfiguredMcpRequest, arena, request_bytes, &failure) catch
        return jsonFailed(failure, out, out_error);
    request.workspace_root = host_path.fromJson(arena, &failure, "workspace_root", request.workspace_root) catch
        return jsonFailed(failure, out, out_error);
    request.cwd = host_path.optionalFromJson(arena, &failure, "cwd", request.cwd) catch
        return jsonFailed(failure, out, out_error);
    request.additional_directories = host_path.allFromJson(arena, &failure, "additional_directories", request.additional_directories) catch
        return jsonFailed(failure, out, out_error);
    if (!std.fs.path.isAbsolute(request.workspace_root) or (request.cwd != null and !std.fs.path.isAbsolute(request.cwd.?)))
        return fail(wire.STATUS_INVALID_ARGUMENT, "workspace_root and cwd must be absolute paths", out_error);
    const auto = if (request.mode) |mode| blk: {
        if (std.mem.eql(u8, mode, "reconnect")) break :blk false;
        if (std.mem.eql(u8, mode, "auto")) break :blk true;
        return fail(wire.STATUS_INVALID_ARGUMENT, "mode must be \"reconnect\" or \"auto\"", out_error);
    } else false;
    if (auto and request.server != null)
        return fail(wire.STATUS_INVALID_ARGUMENT, "server names a reconnect; mode \"auto\" takes none", out_error);
    for (request.additional_directories) |dir| if (!std.fs.path.isAbsolute(dir))
        return fail(wire.STATUS_INVALID_ARGUMENT, "additional_directories must be absolute paths", out_error);
    const root = auth_login.resolvedRoot(&failure) catch return jsonFailed(failure, out, out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err| return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const inputs: core.mcp_startup.Startup.Inputs = .{
        .io = auth_login.processIo(),
        .state_root = root,
        .home = @import("platform").paths.homeDir() orelse "",
        .cwd = request.cwd orelse request.workspace_root,
        .workspace_root = request.workspace_root,
        .codex_home = @import("platform").paths.codexHomeEnv() orelse "",
    };
    const started = if (auto) started: {
        const working_roots = arena.alloc([]const u8, request.additional_directories.len + 2) catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
        working_roots[0] = request.workspace_root;
        working_roots[1] = request.cwd orelse request.workspace_root;
        @memcpy(working_roots[2..], request.additional_directories);
        break :started runtime.configured_mcp.connectAuto(allocator, inputs, "metacodes", .{
            .working_roots = working_roots,
            .reconnect_command = request.reconnect_command orelse "",
        });
    } else runtime.configured_mcp.connect(allocator, inputs, "metacodes", request.server);
    const servers = (started catch |err| return failError(if (err == error.Busy) wire.STATUS_BUSY else if (err == error.InvalidServer or err == error.InvalidWorkspaceRoot) wire.STATUS_INVALID_ARGUMENT else inputErrorStatus(err), err, out_error)) orelse
        runtime.configured_mcp.latest() orelse
        return fail(wire.STATUS_INTERNAL_ERROR, "configured MCP has no generation", out_error);
    defer servers.release();
    var description: std.Io.Writer.Allocating = .init(allocator);
    servers.writeDescription(&description.writer) catch {
        description.deinit();
        return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    };
    const encoded = description.toOwnedSlice() catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    return ownedJson(out, encoded);
}

fn runtimeRefreshMcp(
    runtime_handle: ?*wire.RuntimeHandle,
    out_generation: ?*u64,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_generation) |out| out.* = 0;
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const out = out_generation orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_catalog_generation is required", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const manager = if (runtime.mcp_manager) |*value| value else return fail(wire.STATUS_INVALID_STATE, "Runtime has no MCP manager", out_error);
    out.* = manager.refresh() catch |err| return failError(switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        error.InvalidConfig => wire.STATUS_INVALID_ARGUMENT,
        error.ReentrantControlCall => wire.STATUS_INVALID_STATE,
        else => wire.STATUS_CORE_ERROR,
    }, err, out_error);
    return wire.STATUS_OK;
}

fn runtimeApplyMcpConfiguration(
    runtime_handle: ?*wire.RuntimeHandle,
    configuration_ptr: ?*const wire.McpConfigurationV1,
    out_report: ?*wire.McpApplyReportV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_report) |out| out.* = std.mem.zeroes(wire.McpApplyReportV1);
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const configuration = configuration_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "MCP configuration is required", out_error);
    const out = out_report orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_apply_report is required", out_error);
    if (configuration.struct_size != @sizeOf(wire.McpConfigurationV1) or
        configuration.reserved0 != 0 or !allZero(configuration.reserved) or
        configuration.desired_revision == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid McpConfigurationV1", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const manager = if (runtime.mcp_manager) |*value| value else return fail(wire.STATUS_INVALID_STATE, "Runtime has no MCP manager", out_error);

    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var metadata_bytes: u64 = 0;
    const parsed = parseMcpSpecs(
        scratch.allocator(),
        configuration.servers,
        configuration.server_count,
        manager.limits,
        &metadata_bytes,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    defer parsed.deinit();
    const report = manager.apply(
        configuration.desired_revision,
        parsed.specs,
    ) catch |err| return failError(switch (err) {
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
        error.InvalidConfig => wire.STATUS_INVALID_ARGUMENT,
        error.NotRefreshed => wire.STATUS_MCP_NOT_REFRESHED,
        error.ReentrantControlCall => wire.STATUS_INVALID_STATE,
    }, err, out_error);
    out.* = .{
        .struct_size = @sizeOf(wire.McpApplyReportV1),
        .disposition_code = switch (report.disposition) {
            .applied => wire.MCP_APPLY_APPLIED,
            .superseded => wire.MCP_APPLY_SUPERSEDED,
            .rejected => wire.MCP_APPLY_REJECTED,
        },
        .desired_revision = report.desired_revision,
        .active_revision = report.active_revision,
        .catalog_generation = report.catalog_generation,
        .reserved = [_]u64{0} ** 4,
    };
    return wire.STATUS_OK;
}

fn runtimeDescribeMcp(
    runtime_handle: ?*wire.RuntimeHandle,
    out_description: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_description) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const out = out_description orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_description_json is required", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const configured = runtime.configured_mcp.latest();
    defer if (configured) |servers| servers.release();
    if (configured) |servers| if (servers.settled()) servers.publish();
    var description: ?mcp_catalog.Description = if (runtime.mcp_manager) |*manager|
        manager.describeCurrent(allocator) catch |err| switch (err) {
            error.NotRefreshed => if (configured != null) null else return failError(wire.STATUS_MCP_NOT_REFRESHED, err, out_error),
            error.OutOfMemory => return failError(wire.STATUS_OUT_OF_MEMORY, err, out_error),
            error.ResourceLimit => return failError(wire.STATUS_RESOURCE_LIMIT, err, out_error),
            else => return failError(wire.STATUS_CORE_ERROR, err, out_error),
        }
    else if (configured != null)
        null
    else
        return fail(wire.STATUS_INVALID_STATE, "Runtime has no MCP manager", out_error);
    defer if (description) |*value| value.deinit();
    const encoded = encodeMcpCatalogDescription(allocator, if (description) |*value| value else null, configured) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
    return wire.STATUS_OK;
}

const SessionBuildConfig = struct {
    callbacks: wire.SessionCallbacksV1,
    provider_kind: core.types.ProviderKind,
    protocol_kind_code: u32 = wire.PROTOCOL_DEFAULT,
    api_key: []const u8,
    model: []const u8,
    base_url: ?[]const u8,
    permission_mode: core.types.PermissionMode,
    permission_rules: ?core.permission_settings.RuleSetInput,
    workspace: core.agent_session.WorkspaceConfig,
    allowed_tools: []const []const u8,
    workspace_scope_id: [64]u8,
    repository_scope_id: ?[64]u8 = null,
    skill_binding: ?SkillBinding,
    restored: ?*session_checkpoint.Decoded = null,
    skill_summary: session_authority.AuthoritySummary = .{},
    permission_reconciliation: ?*session_permission.Reconciliation = null,
    mcp_selectors: []const mcp_session.Selector = &.{},
    mcp_build_mode: mcp_session.BuildMode = .fresh,
    /// Non-null pointer transfers its optional value on every path. This lets
    /// restore deliberately preserve an absent historical MCP binding even
    /// when the current Runtime has a catalog.
    mcp_selection_transfer: ?*?mcp_session.Selection = null,
    mcp_invalidated_without_view: u32 = 0,
    authority_issue_seeds: []const session_authority.AuthorityIssueSeed = &.{},
    budget_profile: session_budget.Profile = .{},
    run_journal: core.agent_session.RunJournalConfig = .ephemeral,
    run_control: core.agent_session.RunControlConfig = .{},
    /// Validated; borrowed for the call.
    prompt_profile: core.prompt_sections.Profile = .{},
    /// Revision 21 Host declarations; validated, borrowed for the call.
    model_capabilities: []const core.image_capability.Declaration = &.{},
    /// Revision 24: team membership, borrowed for the call (issue #277).
    team: ?core.agent_session.TeamConfig = null,
    transcript: ?TranscriptPersistence = null,
    restored_transcript: ?*const RestoredTranscript = null,
    new_session_id: ?core.session_id.SessionId = null,
    initial_goal: ?*const core.goal.Goal = null,
    lock_holder_out: ?*core.session_lock.LockHolder = null,
    sync_gate: bool = false,
    auto_title_enabled: bool = false,
};

const RestoredTranscript = struct {
    session_lock: *?core.session_lock.SessionLock,
    claim: *core.transcript.Claim,
    plan: core.transcript.CatchUp,
    on_disk: core.transcript.SavedVersion,
    on_disk_messages: usize,
};

const Supersession = struct {
    checkpoint_messages: usize,
    transcript: union(enum) {
        messages: usize,
        unreadable,
        missing,
    },
};

fn catchUpPlan(
    decoded: *const session_checkpoint.Decoded,
    inspected: *const core.transcript.Inspected,
) ?core.transcript.CatchUp {
    const present = switch (inspected.*) {
        .absent => return if (decoded.content_id == null or decoded.content_id.? == .none) .{ .write = .initial } else null,
        .present => |*present| present,
    };
    const known = decoded.content_id orelse return null;
    const on_disk = present.conversation.messages.items;
    const saved = decoded.conversation.messages.items;
    if (known == .none and !present.never_saved) return null;
    if (!known.eql(present.saved.content)) {
        const own_records = if (known == .none) on_disk.len else present.records_since orelse return null;
        const own_start = on_disk.len - own_records;
        if (on_disk.len > saved.len or !session_checkpoint.representableEqual(on_disk[own_start..], saved[own_start..on_disk.len])) return null;
    }
    const is_prefix = on_disk.len <= saved.len and session_checkpoint.representableEqual(on_disk, saved[0..on_disk.len]);
    return .{
        .drops_torn_record = !present.complete,
        .on_disk = present.saved.digest,
        .write = if (!is_prefix)
            .rewrite
        else if (on_disk.len < saved.len)
            .{ .append = on_disk.len }
        else if (present.meta != null and present.meta.?.eql(core.transcript.metaFields(decoded.model, &decoded.conversation)))
            .nothing
        else
            .meta,
    };
}

fn transcriptWriteError(err: anyerror) error{ OutOfMemory, TranscriptBindingFailed } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.TranscriptBindingFailed;
}

const TranscriptPersistence = struct {
    state_root: core.transcript.StateRoot,
    saved_id: ?core.session_id.SessionId = null,
};

fn lockOptions(sync_gate: bool, own_requests: []const core.session_handoff.RequestId, holder_out: ?*core.session_lock.LockHolder) core.session_lock.AcquireOptions {
    return .{
        .presence = .{ .product = .init(runtime_settings.writerProduct()), .phase = if (sync_gate) .syncing else .idle },
        .holder_out = holder_out,
        .own_requests = own_requests,
    };
}

const SavedTranscriptRead = struct {
    dir: []const u8,
    lock_options: core.session_lock.AcquireOptions,
    repairs: core.transcript.Repairs,
    left_in_place: ?core.session_migrate.LeftInPlace,
    session_lock: ?core.session_lock.SessionLock = null,
    opened: ?core.transcript.Opened = null,

    fn read(ctx: *anyopaque, conversation: *core.conversation.Conversation) core.agent_session.RestoredSessionState.ReadError!void {
        const self: *SavedTranscriptRead = @ptrCast(@alignCast(ctx));
        var file_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const file = std.fmt.bufPrintZ(&file_buf, "{s}/transcript.jsonl", .{self.dir}) catch return error.TranscriptNotFound;
        if (!pfs.exists(file.ptr)) return error.TranscriptNotFound;
        try core.transcript.checkWritableFormat(self.dir, allocator);
        self.session_lock = try core.session_lock.SessionLock.acquireWith(self.dir, self.lock_options);
        if (self.left_in_place) |left| try left.confirm();
        self.opened = try core.transcript.openTranscript(conversation, self.dir, allocator, &self.session_lock.?, self.repairs);
    }
};

const AbsentTranscript = struct {
    dir: []const u8,
    lock_holder_out: ?*core.session_lock.LockHolder = null,

    fn read(ctx: *anyopaque, _: *core.conversation.Conversation) core.agent_session.RestoredSessionState.ReadError!void {
        const self: *const AbsentTranscript = @ptrCast(@alignCast(ctx));
        try core.transcript.checkWritableFormat(self.dir, allocator);
        try core.session_lock.awaitFree(self.dir, self.lock_holder_out);
        var file_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
        const file = std.fmt.bufPrintZ(&file_buf, "{s}/transcript.jsonl", .{self.dir}) catch return error.PathTooLong;
        if (pfs.exists(file.ptr)) return error.TranscriptExists;
    }
};

const RestoreHostConfig = struct {
    callbacks: wire.SessionCallbacksV1,
    provider_kind: core.types.ProviderKind,
    protocol_kind_code: u32 = wire.PROTOCOL_DEFAULT,
    api_key: []const u8,
    base_url: ?[]const u8,
    permission_mode: core.types.PermissionMode,
    permission_rules: ?core.permission_settings.RuleSetInput,
    workspace: core.agent_session.WorkspaceConfig,
    allowed_tools: []const []const u8,
    mcp_selectors: []const mcp_session.Selector = &.{},
    workspace_scope_id: [64]u8,
    repository_scope_id: ?[64]u8 = null,
    budget_profile: session_budget.Profile = .{},
    run_journal: core.agent_session.RunJournalConfig = .ephemeral,
    run_control: core.agent_session.RunControlConfig,
    /// Revision 21: current Host declarations; checkpoints carry none.
    model_capabilities: []const core.image_capability.Declaration = &.{},
    /// Revision 24: team membership; the Host re-supplies it at restore, as
    /// with model_capabilities — checkpoints carry none (issue #277).
    team: ?core.agent_session.TeamConfig = null,
    transcript: ?TranscriptPersistence = null,
    initial_goal: ?*const core.goal.Goal = null,
    lock_holder_out: ?*core.session_lock.LockHolder = null,
    sync_gate: bool = false,
};

const InternalRestoreResult = struct {
    session: *AbiSession,
    report: session_authority.RestoreReport,
};

const AbiCheckpointSink = struct {
    descriptor: wire.CheckpointSinkV1,

    fn interface(self: *AbiCheckpointSink) session_checkpoint.Sink {
        return .{ .ctx = self, .write_fn = write };
    }

    fn write(raw: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *AbiCheckpointSink = @ptrCast(@alignCast(raw));
        const status = self.descriptor.write.?(self.descriptor.ctx, view(bytes));
        if (status != wire.CHECKPOINT_IO_OK) return error.HostSinkFailed;
    }
};

const AbiCheckpointSource = struct {
    descriptor: wire.CheckpointSourceV1,

    fn interface(self: *AbiCheckpointSource) session_checkpoint.Source {
        return .{ .ctx = self, .read_fn = read };
    }

    fn read(raw: *anyopaque, destination: []u8) anyerror!usize {
        const self: *AbiCheckpointSource = @ptrCast(@alignCast(raw));
        var read_len: u64 = 0;
        const status = self.descriptor.read.?(
            self.descriptor.ctx,
            if (destination.len == 0) null else destination.ptr,
            destination.len,
            &read_len,
        );
        if (status != wire.CHECKPOINT_IO_OK or read_len > destination.len)
            return error.HostSourceFailed;
        return @intCast(read_len);
    }
};

const RestorePermissionResolver = struct {
    runtime: *AbiRuntime,
    allowed_tools: []const []const u8,
    mcp_view: ?*const mcp_session.View,

    fn interface(self: *const RestorePermissionResolver) session_permission.ExternalIdentityResolver {
        return .{ .ctx = self, .is_resolvable_fn = isResolvable };
    }

    fn isResolvable(raw: *const anyopaque, tool: session_permission.ToolIdentity) bool {
        const self: *const RestorePermissionResolver = @ptrCast(@alignCast(raw));
        return switch (tool.namespace) {
            .builtin => false,
            .host => blk: {
                if (!containsName(self.allowed_tools, tool.name)) break :blk false;
                const entry = self.runtime.core_runtime.catalog.find(tool.name) orelse break :blk false;
                break :blk switch (entry.executor) {
                    .builtin => false,
                    .host_sync => |host| inner: {
                        const abi_tool: *AbiHostTool = @ptrCast(@alignCast(host.ctx));
                        break :inner std.mem.eql(u8, &abi_tool.binding, &tool.binding);
                    },
                    .host_stream => |host| inner: {
                        const abi_tool: *AbiHostStreamTool = @ptrCast(@alignCast(host.ctx));
                        break :inner std.mem.eql(u8, &abi_tool.binding, &tool.binding);
                    },
                    .isolated => |isolated| std.mem.eql(
                        u8,
                        &isolated.authority_binding,
                        &tool.binding,
                    ),
                };
            },
            .mcp => blk: {
                const bound = self.mcp_view orelse break :blk false;
                for (bound.entries) |entry|
                    if (session_permission.ToolIdentity.eql(entry.permissionIdentity(), tool))
                        break :blk true;
                break :blk false;
            },
        };
    }
};

/// Resolves every Session grant except those bound to a connection a
/// selected server has left (`AbiSession.pruneMovedMcpGrants`).
const MovedMcpGrants = struct {
    moved: []const session_permission.ToolIdentity,

    fn interface(self: *const MovedMcpGrants) session_permission.ExternalIdentityResolver {
        return .{ .ctx = self, .is_resolvable_fn = isResolvable };
    }

    fn isResolvable(raw: *const anyopaque, tool: session_permission.ToolIdentity) bool {
        const self: *const MovedMcpGrants = @ptrCast(@alignCast(raw));
        for (self.moved) |identity|
            if (session_permission.ToolIdentity.eql(identity, tool)) return false;
        return true;
    }
};

fn containsName(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| if (std.mem.eql(u8, name, needle)) return true;
    return false;
}

fn withArtifactRecoveryTool(
    allocator_: std.mem.Allocator,
    allowed: []const []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    if (containsName(allowed, "ReadArtifact")) return allowed;
    const effective = try allocator_.alloc([]const u8, allowed.len + 1);
    @memcpy(effective[0..allowed.len], allowed);
    effective[allowed.len] = "ReadArtifact";
    return effective;
}

/// Restore health is a function of what was lost, nothing else. A changed
/// policy fingerprint, an unavailable or changed Skill catalog: each one
/// already counts every grant it takes away, and each counted grant gets an
/// issue. When the counts are all zero nothing was lost, and `degraded`
/// with no invalidation and no issue is a summary the SDK rejects (#334).
fn restoreHealth(
    invalidated_skill: u32,
    invalidated_permission: u32,
    invalidated_mcp: u32,
) session_authority.RestoreHealth {
    return if (invalidated_skill != 0 or invalidated_permission != 0 or invalidated_mcp != 0)
        .degraded
    else
        .complete;
}

fn resolveMetaskStateRoot(workspace_state_root: []const u8) []const u8 {
    if (workspace_state_root.len != 0) return workspace_state_root;
    const override = runtime_settings.stateDirectoryOverride();
    if (override.len != 0) return override;
    const resolved = core.state_root.resolve() catch return "";
    return resolved.path;
}

fn usesMetaskGateway(workspace_state_root: []const u8, base_url: ?[]const u8) bool {
    const primary = resolveMetaskStateRoot(workspace_state_root);
    if (@import("metacodes-ai").api.metask_oauth.usesGateway(allocator, primary, base_url)) return true;
    const override = runtime_settings.stateDirectoryOverride();
    if (override.len != 0 and !std.mem.eql(u8, override, primary)) {
        if (@import("metacodes-ai").api.metask_oauth.usesGateway(allocator, override, base_url)) return true;
    }
    return false;
}

fn loadMetaskCatalogForSession(
    workspace_state_root: []const u8,
    base_url: ?[]const u8,
    api_key: []const u8,
) ?@import("metacodes-ai").api.catalog.Catalog {
    const primary = resolveMetaskStateRoot(workspace_state_root);
    if (primary.len != 0) {
        if (offer_catalog.loadCatalogForRoute(allocator, primary, base_url, api_key)) |loaded| return loaded;
    }
    const override = runtime_settings.stateDirectoryOverride();
    if (override.len != 0 and !std.mem.eql(u8, override, primary)) {
        if (offer_catalog.loadCatalogForRoute(allocator, override, base_url, api_key)) |loaded| return loaded;
    }
    var failure: auth_login.Failure = undefined;
    const resolved = auth_login.resolvedRoot(&failure) catch "";
    if (resolved.len != 0 and !std.mem.eql(u8, resolved, primary) and !std.mem.eql(u8, resolved, override)) {
        if (offer_catalog.loadCatalogForRoute(allocator, resolved, base_url, api_key)) |loaded| return loaded;
    }
    return null;
}

fn routeDialect(
    workspace_state_root: []const u8,
    provider_kind: core.types.ProviderKind,
    base_url: ?[]const u8,
    api_key: []const u8,
    oauth_gateway: bool,
) session_route.Dialect {
    const metask: session_route.Dialect = .{ .route = .metask };
    if (oauth_gateway) return metask;
    const effective_base_url: ?[]const u8 = base_url orelse if (provider_kind == .anthropic) @import("metacodes-ai").provider.profiles.metask.BASE_URL else null;
    if (@import("metacodes-ai").api.metask_listing.matchesKeyGateway(effective_base_url)) return metask;
    const route_base = effective_base_url orelse return .{};
    var loaded = loadMetaskCatalogForSession(workspace_state_root, route_base, api_key) orelse return .{};
    loaded.deinit();
    return metask;
}

fn maybeRunStartupSessionMigration() void {
    const legacy_root = core.state_root.legacySessionsRoot() orelse return;
    const resolved_sessions = core.state_root.resolveSessionsRoot() catch return;
    if (std.mem.eql(u8, legacy_root, resolved_sessions.path)) return;
    var outcome = core.session_migrate.runStartupMigrationWith(allocator, legacy_root, resolved_sessions.path, .{ .once_per_process = true }) catch return;
    defer outcome.deinit(allocator);
    if (outcome.used_fallback) {
        if (outcome.warning) |w| core.util_log.warn("session_migrate", "{s}", .{w});
        _ = core.state_root.fallbackSessionsRootToStateRoot() catch {};
    }
    if (outcome.notice) |notice| core.util_log.warn("session_migrate", "{s}", .{notice});
}

fn canonicalSessionCwdOwned(a: std.mem.Allocator, raw_root: []const u8) error{OutOfMemory}![]u8 {
    return core.transcript.canonicalSessionCwd(a, raw_root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidCwd => return a.dupe(u8, raw_root),
    };
}

fn legacySessionsRootOpt() ?core.transcript.StateRoot {
    const legacy = core.state_root.legacySessionsRoot() orelse return null;
    return .{ .path = legacy };
}

fn prepareSavedSessionDirForResume(
    a: std.mem.Allocator,
    sessions_root: core.transcript.StateRoot,
    raw_root: []const u8,
    canonical_root: []const u8,
    id: core.session_id.SessionId,
    lock_holder_out: ?*core.session_lock.LockHolder,
) ![]u8 {
    const found = (try core.transcript.resolveExistingSessionDirWithLegacyRoot(a, sessions_root, legacySessionsRootOpt(), raw_root, id)) orelse
        return core.transcript.sessionDir(a, sessions_root, canonical_root, id);
    if (!found.is_legacy_root and !found.is_legacy_hash) {
        return found.path;
    }
    var free_found = true;
    defer if (free_found) found.deinit(a);
    core.transcript.checkWritableFormat(found.path, a) catch |err| switch (err) {
        error.UnsupportedTranscriptFormat => return error.UnsupportedTranscriptFormat,
        else => {},
    };
    const canonical_hash = try core.transcript.sessionCwdHash(a, canonical_root);
    const place = core.session_migrate.moveForResume(a, found.path, sessions_root.path, canonical_hash[0..], id, .{ .limit_ms = core.session_migrate.ResumeWait.HOST_LIMIT_MS }) catch |err| switch (err) {
        error.SessionLocked => {
            if (lock_holder_out) |out| switch (core.session_lock.probe(found.path) catch .free) {
                .free => {},
                .held => |holder| out.* = holder,
            };
            return error.SessionAlreadyOpen;
        },
        error.UnsupportedFormat => return error.UnsupportedTranscriptFormat,
        error.MigrationLockBusy, error.OutOfMemory => |e| return e,
    };
    switch (place) {
        .shared => return core.transcript.sessionDir(a, sessions_root, canonical_root, id),
        .stays => |why| {
            core.util_log.warn("session_migrate", "failed to migrate session {s} from '{s}' ({s}); continuing in legacy directory", .{ id.asSlice(), found.path, @errorName(why) });
            free_found = false;
            return found.path;
        },
    }
}

fn sessionStateRoot(state_dir: []const u8) core.state_root.Error![]const u8 {
    if (state_dir.len != 0) return state_dir;
    if (@import("platform").paths.metacodesHomeEnv() == null) return "";
    const resolved = try core.state_root.resolve();
    if (resolved.source != .env) return "";
    return resolved.path;
}

fn refuseUnresolvableMetacodesHome(out_error: ?*wire.OwnedBytesV1) ?u32 {
    if (runtime_settings.stateDirectoryOverride().len != 0) return null;
    if (@import("platform").paths.metacodesHomeEnv() == null) return null;
    _ = core.state_root.resolve() catch |err| return fail(wire.STATUS_INVALID_STATE, metacodesHomeRefusal(err), out_error);
    return null;
}

fn metacodesHomeRefusal(err: core.state_root.Error) []const u8 {
    return switch (err) {
        error.StateRootNotAbsolute => "the state root (METACODES_HOME) must be an absolute path: pass RuntimeSettingsV1.state_dir or fix METACODES_HOME",
        error.StateRootVerbatimUnsupported => host_path.refusal("the state root (METACODES_HOME)"),
        else => "the state root (METACODES_HOME) cannot be resolved: pass RuntimeSettingsV1.state_dir or fix METACODES_HOME",
    };
}

/// Construct a facade only from canonical, already-bounded inputs. The caller
/// retains `skill_binding` on failure and transfers it on success.
fn buildAbiSession(
    runtime: *AbiRuntime,
    config: SessionBuildConfig,
) !*AbiSession {
    var budget_state = try session_budget.SessionState.init(
        config.budget_profile,
    );
    if (config.restored) |decoded|
        try budget_state.updateUsage(decoded.descriptor.total_bytes);
    var initial_mcp_selection = if (config.mcp_selection_transfer) |source| blk: {
        const transferred = source.*;
        source.* = null;
        break :blk transferred;
    } else try createInitialMcpSelection(
        runtime,
        config.mcp_selectors,
        config.mcp_build_mode,
    );
    var keep_mcp_selection = false;
    defer if (!keep_mcp_selection) if (initial_mcp_selection) |*selection| selection.deinit();
    const mcp_tool_count = if (initial_mcp_selection) |*selection| selection.entries.len else 0;
    const authority_tool_names = try allocator.alloc(
        []const u8,
        config.allowed_tools.len + mcp_tool_count,
    );
    defer allocator.free(authority_tool_names);
    @memcpy(authority_tool_names[0..config.allowed_tools.len], config.allowed_tools);
    if (initial_mcp_selection) |*selection| {
        for (selection.entries, authority_tool_names[config.allowed_tools.len..]) |entry, *name|
            name.* = entry.model_name;
    }
    const mcp_invalidated = std.math.add(
        u32,
        config.mcp_invalidated_without_view,
        if (initial_mcp_selection) |*selection| selection.invalidated else 0,
    ) catch return error.ResourceLimit;
    const policy_fingerprint = try session_permission.computePolicyFingerprint(
        allocator,
        config.permission_mode,
        config.permission_rules,
        config.workspace,
        config.allowed_tools,
    );
    const policy_generation: u64 = if (config.permission_reconciliation) |value|
        value.policy_generation
    else
        1;
    if (policy_generation == 0) return error.PermissionStateUnsupported;
    const invalidated_permission_rules: u32 = if (config.permission_reconciliation) |value|
        value.invalidated
    else
        0;
    var permission_state = if (config.permission_reconciliation) |value|
        value.takeState()
    else
        try session_permission.State.init(allocator, policy_generation);
    var keep_permission_state = false;
    defer if (!keep_permission_state) permission_state.deinit();
    var permission_audit = try session_permission.AuditTrail.init(allocator);
    var keep_permission_audit = false;
    defer if (!keep_permission_audit) permission_audit.deinit();
    var authority_issues = try session_authority.IssueLedger.init(
        allocator,
        config.authority_issue_seeds,
    );
    var keep_authority_issues = false;
    defer if (!keep_authority_issues) authority_issues.deinit();
    const prompt_section = try prompt_checkpoint.encode(allocator, config.prompt_profile);
    var keep_prompt_section = false;
    defer if (!keep_prompt_section) allocator.free(prompt_section);
    // Revision 23 (#277): the checkpoint's goal, usage and all.
    var restored_goal: ?core.goal.Goal = if (config.restored) |decoded|
        try goal_checkpoint.decode(allocator, decoded.goal)
    else
        null;
    defer if (restored_goal) |*goal| goal.deinit(allocator);
    const self = try allocator.create(AbiSession);
    errdefer allocator.destroy(self);
    self.* = .{
        .callbacks = config.callbacks,
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
        .runtime = runtime,
        .workspace_scope_id = config.workspace_scope_id,
        .repository_scope_id = config.repository_scope_id,
        .skill_binding = config.skill_binding,
        .mcp_selection = initial_mcp_selection,
        .checkpoint_generation = if (config.restored) |decoded|
            decoded.descriptor.checkpoint_generation
        else
            0,
        .policy_generation = policy_generation,
        .policy_fingerprint = policy_fingerprint,
        .catalog_generation = if (initial_mcp_selection) |*selection|
            selection.catalog_generation
        else
            0,
        .logical_origin = if (config.restored == null) .fresh else .restored,
        .restore_health = restoreHealth(
            config.skill_summary.invalidated,
            invalidated_permission_rules,
            mcp_invalidated,
        ),
        .invalidated_skill_authority = config.skill_summary.invalidated,
        .invalidated_permission_rules = invalidated_permission_rules,
        .invalidated_mcp_bindings = mcp_invalidated,
        .authority_issues = authority_issues,
        .permission_state = permission_state,
        .permission_audit = permission_audit,
        .run_state_projector = run_state.Projector.init(allocator),
        .budget_state = budget_state,
        .last_terminal_kind = if (config.restored) |decoded|
            decoded.descriptor.terminal_kind
        else
            .none,
        .last_terminal_id = if (config.restored) |decoded|
            decoded.descriptor.terminal_id
        else
            0,
        .prompt_checkpoint_section = prompt_section,
        .auto_title_enabled = config.auto_title_enabled and config.transcript != null and config.restored == null,
    };
    keep_permission_state = true;
    keep_permission_audit = true;
    keep_authority_issues = true;
    keep_mcp_selection = true;
    keep_prompt_section = true;
    errdefer {
        if (self.mcp_selection) |*selection| selection.deinit();
        if (self.permission_audit) |*audit| audit.deinit();
        if (self.authority_issues) |*issues| issues.deinit();
        self.permission_state.deinit();
        allocator.free(self.prompt_checkpoint_section);
    }

    const openai_protocol = coreOpenAiProtocol(
        config.provider_kind,
        config.protocol_kind_code,
    ) orelse return error.InvalidProviderProtocol;
    var workspace = config.workspace;
    if (workspace.state_root.len == 0) workspace.state_root = try sessionStateRoot(runtime_settings.stateDirectoryOverride());
    const rules_state_root: []const u8 = if (workspace.state_root.len > 0)
        workspace.state_root
    else if (core.state_root.resolve()) |resolved|
        resolved.path
    else |_|
        "";
    const session_cwd = try canonicalSessionCwdOwned(allocator, config.workspace.root);
    defer allocator.free(session_cwd);
    const saved_id = if (config.transcript) |persistence| persistence.saved_id else null;
    var saved_dir: ?[]u8 = if (saved_id) |id|
        try prepareSavedSessionDirForResume(allocator, config.transcript.?.state_root, config.workspace.root, session_cwd, id, config.lock_holder_out)
    else
        null;
    defer if (saved_dir) |dir| allocator.free(dir);
    const oauth_gateway = usesMetaskGateway(workspace.state_root, config.base_url);
    const core_config = core.agent_session.SessionConfig{
        .provider_kind = config.provider_kind,
        .openai_protocol = openai_protocol,
        .api_key = config.api_key,
        .model = config.model,
        .base_url = config.base_url,
        .dialect = routeDialect(workspace.state_root, config.provider_kind, config.base_url, config.api_key, oauth_gateway),
        .token_renewal = metask_renewal.forRoute(config.base_url),
        .permission_mode = config.permission_mode,
        .permission_rules = config.permission_rules,
        .workspace = workspace,
        .kg_state_root = if (core.state_root.resolve()) |resolved| resolved.path else |_| "",
        .kg_service_executable = runtime_settings.kgServiceExecutable(),
        .sessions_root = if (config.transcript) |persistence|
            persistence.state_root.path
        else if (core.state_root.resolveSessionsRoot()) |resolved|
            resolved.path
        else |_|
            "",
        .rules_state_root = rules_state_root,
        .require_rules_state_root = true,
        .metask_ledger = oauth_gateway,
        .artifact_store = if (config.transcript) |persistence|
            .{ .saved_session = .{ .state_root = persistence.state_root, .cwd = session_cwd, .exact_dir = saved_dir } }
        else
            .session_under_workspace_home,
        .run_journal = if (config.transcript) |persistence| switch (config.run_journal) {
            .session_under_workspace_home => .{ .saved_session = .{ .state_root = persistence.state_root, .cwd = session_cwd, .exact_dir = saved_dir } },
            else => config.run_journal,
        } else config.run_journal,
        .run_control = config.run_control,
        .allowed_tools = config.allowed_tools,
        // Always attach the AgentCore requester. A missing Host callback is a
        // typed `unavailable` outcome with provenance, never an implicit
        // process-stdin fallback or an answered deny.
        .run_ui_requester = .{ .ctx = self, .requestFn = AbiSession.requestUi },
        .host_identity_ctx = self,
        .background_host_tools = (self.callbacks.flags & wire.CALLBACK_FLAG_BACKGROUND_HOST_TOOLS) != 0,
        .prompt_profile = config.prompt_profile,
        .model_capabilities = config.model_capabilities,
        .team = config.team,
    };
    var saved_conversation = core.conversation.Conversation.init(allocator);
    defer saved_conversation.deinit();
    const own_requests = runtime.handoffs.snapshot();
    const lock_options = lockOptions(config.sync_gate, own_requests.slice(), config.lock_holder_out);
    const shared_dir: ?[]u8 = if (saved_id) |id| try core.transcript.sessionDir(allocator, config.transcript.?.state_root, session_cwd, id) else null;
    defer if (shared_dir) |dir| allocator.free(dir);
    var saved_read: SavedTranscriptRead = .{
        .dir = saved_dir orelse "",
        .lock_options = lock_options,
        .repairs = if (config.sync_gate) .deferred else .now,
        .left_in_place = if (shared_dir) |dir| if (std.mem.eql(u8, dir, saved_dir.?)) null else .{
            .sessions_root = config.transcript.?.state_root.path,
            .shared_dir = dir,
        } else null,
    };
    defer if (saved_read.session_lock) |*lock| lock.release();
    var new_dir: ?[]u8 = if (config.new_session_id) |id| if (config.transcript) |persistence|
        try core.transcript.sessionDir(allocator, persistence.state_root, session_cwd, id)
    else
        null else null;
    defer if (new_dir) |dir| allocator.free(dir);
    var absent_read: AbsentTranscript = .{
        .dir = new_dir orelse "",
        .lock_holder_out = config.lock_holder_out,
    };
    self.core_session = if (config.restored) |decoded|
        try runtime.core_runtime.createRestoredSession(core_config, .{
            .session_id = decoded.descriptor.session_id,
            .last_run_id = decoded.descriptor.last_run_id,
            .last_compact_id = decoded.descriptor.last_compact_id,
            .conversation = &decoded.conversation,
            .take_conversation = true,
            .goal = if (restored_goal) |*goal| goal else null,
        })
    else if (saved_id) |id|
        try runtime.core_runtime.createRestoredSession(core_config, .{
            .session_id = id,
            .last_run_id = 0,
            .last_compact_id = 0,
            .conversation = &saved_conversation,
            .read_after_register = .{ .ctx = &saved_read, .read = SavedTranscriptRead.read },
        })
    else if (config.new_session_id) |id|
        try runtime.core_runtime.createRestoredSession(core_config, .{
            .session_id = id,
            .last_run_id = 0,
            .last_compact_id = 0,
            .conversation = &saved_conversation,
            .read_after_register = if (new_dir != null) .{ .ctx = &absent_read, .read = AbsentTranscript.read } else null,
        })
    else
        try runtime.core_runtime.createSession(core_config);
    self.lifecycle_session = self.core_session;
    self.core_session.closing_hook = .{ .ctx = self, .notify = AbiSession.notifyClosing };
    errdefer self.core_session.destroy() catch unreachable;
    self.syncMetaskCatalog(true);
    if (config.initial_goal) |initial| {
        if (self.core_session.currentGoal()) |current| {
            if (!goal_checkpoint.equal(current, initial)) return error.GoalStateConflict;
        } else {
            self.core_session.goal_state.current = try initial.clone(allocator);
        }
    }
    // The Session's name-level memory holds the Host's whole-Tool answers
    // (`allow_tool`, `deny_tool`); `permission_state` holds the narrower ones.
    self.core_session.permission_ctx.session_rules = &self.core_session.session_rules;
    self.core_session.run_wait_sink = .{ .ctx = self, .waitFn = AbiSession.runWaiting };
    if (self.callbacks.on_pending_input != null)
        self.core_session.host_pending_input = .{ .ctx = self, .hasPendingFn = AbiSession.pendingInput };
    if ((self.callbacks.flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) {
        self.core_session.session_event_sink = .{ .ctx = self, .emit = AbiSession.emitSessionEvent };
        self.core_session.permission_ctx.event_sink = .{ .ctx = self, .emitFn = AbiSession.configChanged };
    }
    self.core_session.permission_ctx.decision_override = .{
        .ctx = self,
        .decideFn = AbiSession.permissionDecisionOverride,
        .decideCallFn = AbiSession.permissionCallDecisionOverride,
    };

    self.policy_root = try policy_frame.PolicyFrame.createRoot(
        allocator,
        authority_tool_names,
        config.workspace.shell,
        config.permission_mode,
        .{
            .cwd = config.workspace.root,
            .project_root = config.workspace.root,
            .home = config.workspace.home,
        },
    );
    errdefer if (self.policy_root) |root| root.release();
    const initial_usage = try self.measureDurableUsage();
    try self.budget_state.updateUsage(initial_usage.total_bytes);
    errdefer {
        self.auto_title.deinit();
        if (self.transcript_writer) |*writer| writer.deinit();
        self.transcript_writer = null;
        allocator.free(self.transcript_model);
        self.transcript_model = &.{};
    }
    var deletion: ?core.transcript.ForgottenDeletion = if (config.transcript) |persistence|
        .{ .sessions_root = persistence.state_root.path, .id = self.core_session.session_id }
    else
        null;
    errdefer if (deletion) |*forgotten| forgotten.remember(allocator);
    if (config.transcript) |persistence| {
        self.transcript_model = try allocator.dupe(u8, config.model);
        self.transcript_writer = if (saved_dir) |dir| blk: {
            if (saved_read.session_lock) |held_lock| {
                saved_read.session_lock = null;
                saved_dir = null;
                var writer = core.transcript.Writer.openExistingWithLock(allocator, dir, self.transcript_model, saved_conversation.len(), held_lock);
                const opened = saved_read.opened.?;
                writer.follow(opened.saved);
                if (config.sync_gate) self.hold = .{ .syncing = .{
                    .opened = opened.as_found.content,
                    .overdue = if (opened.needs_repair) .repair else .nothing,
                } };
                break :blk writer;
            }
            return error.TranscriptBindingFailed;
        } else if (config.restored != null)
            try self.bindRestoredTranscript(config.restored_transcript orelse return error.TranscriptBindingFailed, runtime_settings.writerProduct(), config.sync_gate)
        else if (new_dir) |dir| blk: {
            try core.transcript.checkWritableFormat(dir, allocator);
            try deletion.?.forget();
            try core.util_fs.mkdirParents(dir);
            var held_lock = try core.session_lock.SessionLock.acquireWith(dir, lock_options);
            errdefer held_lock.release();
            var file_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
            const file = std.fmt.bufPrintZ(&file_buf, "{s}/transcript.jsonl", .{dir}) catch return error.PathTooLong;
            if (pfs.exists(file.ptr)) return error.TranscriptExists;
            try deletion.?.forget();
            new_dir = null;
            var writer = core.transcript.Writer.openExistingWithLock(allocator, dir, self.transcript_model, 0, held_lock);
            writer.follow(.absent);
            break :blk writer;
        } else core.transcript.Writer.initWithLock(allocator, session_cwd, persistence.state_root, self.transcript_model, self.core_session.session_id, lock_options) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (err == error.SessionAlreadyOpen) return error.SessionAlreadyOpen;
            if (err == error.UnsupportedTranscriptFormat) return error.UnsupportedTranscriptFormat;
            return err;
        };
        if (self.transcript_writer) |*writer| {
            writer.setWriterProduct(runtime_settings.writerProduct());
            self.presence.adopt(lock_options.presence, writer.session_lock.acquired_wall_ns);
        }
    }
    if (config.sync_gate and self.hold == .none) self.hold = .{ .syncing = .{ .opened = .none } };
    self.core_session.recordSpansIn(if (self.transcript_writer) |*writer| writer.dir else null);
    // Session materialization proves that the restored state is encodable.
    // Capacity for a future Run is a separate admission question; requiring a
    // full Run reserve here would make a valid near-full checkpoint impossible
    // to restore and therefore impossible to compact or inspect.
    return self;
}

/// Internal Revision 6 restore seam. `current_skill_binding` is consumed on
/// every path after decoding succeeds. It represents current Host authority,
/// while the checkpoint selection is intersected as the historical ceiling.
fn restoreCheckpoint(
    runtime: *AbiRuntime,
    config: RestoreHostConfig,
    current_skill_binding: *?SkillBinding,
    source: session_checkpoint.Source,
    limits: session_checkpoint.Limits,
) !InternalRestoreResult {
    var supersession: ?Supersession = null;
    var restored_session_id: ?core.session_id.SessionId = null;
    return restoreCheckpointReporting(runtime, config, current_skill_binding, source, limits, &supersession, &restored_session_id);
}

fn restoreCheckpointReporting(
    runtime: *AbiRuntime,
    config: RestoreHostConfig,
    current_skill_binding: *?SkillBinding,
    source: session_checkpoint.Source,
    limits: session_checkpoint.Limits,
    supersession: *?Supersession,
    out_session_id: *?core.session_id.SessionId,
) !InternalRestoreResult {
    var runtime_call = try runtime.catalogs.enterCall();
    defer runtime_call.deinit();
    var decoded = try session_checkpoint.decodeFromSource(
        allocator,
        source,
        limits,
    );
    defer decoded.deinit();
    out_session_id.* = decoded.descriptor.session_id;
    if (config.transcript != null and decoded.descriptor.conversation_mode != .full)
        return error.ProjectionOnlyCheckpoint;
    var session_lock: ?core.session_lock.SessionLock = null;
    defer if (session_lock) |*held| held.release();
    var claim: ?core.transcript.Claim = null;
    defer if (claim) |*held| held.release();
    var inspected: core.transcript.Inspected = .absent;
    defer inspected.deinit(allocator);
    var restored_transcript: ?RestoredTranscript = null;
    var deletion: ?core.transcript.ForgottenDeletion = if (config.transcript) |persistence|
        .{ .sessions_root = persistence.state_root.path, .id = decoded.descriptor.session_id }
    else
        null;
    errdefer if (deletion) |*forgotten| forgotten.remember(allocator);
    if (config.transcript) |persistence| {
        const session_cwd = try canonicalSessionCwdOwned(allocator, config.workspace.root);
        defer allocator.free(session_cwd);
        const dir = try core.transcript.sessionDir(allocator, persistence.state_root, session_cwd, decoded.descriptor.session_id);
        defer allocator.free(dir);
        const session_id = decoded.descriptor.session_id;
        if (!(try runtime.core_runtime.tryReserveSessionId(session_id))) return error.SessionAlreadyOpen;
        runtime.core_runtime.releaseSessionIdReservation(session_id);
        core.transcript.checkRestorableFormat(dir, allocator) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedTranscriptFormat => error.UnsupportedTranscriptFormat,
            else => error.TranscriptBindingFailed,
        };
        const checkpoint_messages = decoded.conversation.len();
        if (decoded.content_id != null and decoded.content_id.? != .none and core.transcript.isDeleted(dir)) {
            supersession.* = .{ .checkpoint_messages = checkpoint_messages, .transcript = .missing };
            return error.CheckpointSuperseded;
        }
        const starts_over = (decoded.content_id == null or decoded.content_id.? == .none) and !core.transcript.hasTranscriptFile(dir);
        if (starts_over) try deletion.?.forget();
        core.util_fs.mkdirParents(dir) catch return error.TranscriptBindingFailed;
        const own_requests = runtime.handoffs.snapshot();
        session_lock = core.session_lock.SessionLock.acquireWith(dir, lockOptions(config.sync_gate, own_requests.slice(), config.lock_holder_out)) catch |err| return switch (err) {
            error.SessionAlreadyOpen => error.SessionAlreadyOpen,
            error.HandoffInProgress => error.HandoffInProgress,
            else => error.TranscriptBindingFailed,
        };
        claim = core.transcript.Claim.acquire(allocator, dir) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.LockBusy => error.LockBusy,
            error.UnsupportedTranscriptFormat => error.UnsupportedTranscriptFormat,
            else => error.TranscriptBindingFailed,
        };
        inspected = claim.?.inspectSince(allocator, decoded.content_id orelse .none) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedTranscriptFormat => return error.UnsupportedTranscriptFormat,
            error.UnparsableRecord, error.TranscriptTooLarge, error.TranscriptLineTooLarge => {
                supersession.* = .{ .checkpoint_messages = checkpoint_messages, .transcript = .unreadable };
                return error.CheckpointSuperseded;
            },
            else => return error.TranscriptBindingFailed,
        };
        const plan = catchUpPlan(&decoded, &inspected) orelse {
            supersession.* = .{
                .checkpoint_messages = checkpoint_messages,
                .transcript = switch (inspected) {
                    .absent => .missing,
                    .present => |*present| .{ .messages = present.conversation.len() },
                },
            };
            return error.CheckpointSuperseded;
        };
        if (inspected == .absent) try deletion.?.forget();
        restored_transcript = .{
            .session_lock = &session_lock,
            .claim = &claim.?,
            .plan = plan,
            .on_disk = if (inspected == .present) inspected.present.saved else .absent,
            .on_disk_messages = if (inspected == .present) inspected.present.conversation.len() else 0,
        };
    }
    // The checkpoint's profile, not the Host's: a restored Session renders the
    // system prompt it rendered before.
    var restored_prompt_profile = prompt_checkpoint.decode(
        allocator,
        decoded.prompt_profile,
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Corrupt => error.Corrupt,
        error.Unsupported => error.UnsupportedSchema,
    };
    defer restored_prompt_profile.deinit();
    var restored_permission = try session_authority.decodePermissionState(
        allocator,
        decoded.permission_state,
    );
    defer restored_permission.deinit();
    if (restored_permission.policy_generation !=
        decoded.descriptor.policy_generation)
        return error.PermissionStateUnsupported;
    var restored_mcp_state = try mcp_checkpoint.decode(allocator, decoded.mcp_state);
    defer if (restored_mcp_state) |*state| state.deinit();
    if (restored_mcp_state) |*state| {
        if (state.catalog_generation != decoded.descriptor.catalog_generation)
            return error.McpStateUnsupported;
    } else if (decoded.descriptor.catalog_generation != 0) {
        return error.McpStateUnsupported;
    }
    var restored_mcp_view: ?mcp_session.View = null;
    defer if (restored_mcp_view) |*mcp_bound| mcp_bound.deinit();
    var restored_mcp_selection: ?mcp_session.Selection = null;
    defer if (restored_mcp_selection) |*selection| selection.deinit();
    var mcp_invalidated_without_view: u32 = 0;
    if (restored_mcp_state) |*state| {
        const historical_selectors = try state.selectors(allocator);
        defer allocator.free(historical_selectors);
        var bounded_selectors: std.ArrayList(mcp_session.Selector) = .empty;
        defer bounded_selectors.deinit(allocator);
        for (historical_selectors) |historical| {
            var allowed = false;
            for (config.mcp_selectors) |current| {
                if (std.mem.eql(
                    u8,
                    &historical.server_binding_identity,
                    &current.server_binding_identity,
                ) and std.mem.eql(u8, historical.tool_name, current.tool_name)) {
                    allowed = true;
                    break;
                }
            }
            if (allowed) {
                try bounded_selectors.append(allocator, historical);
            } else {
                mcp_invalidated_without_view +|= 1;
            }
        }
        if (runtime.mcp_manager) |*manager| {
            const current_snapshot = manager.retainCurrent() catch |err| switch (err) {
                error.NotRefreshed => null,
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidConfig, error.ResourceLimit => return error.ResourceLimit,
            };
            if (current_snapshot) |snapshot| {
                defer snapshot.release();
                restored_mcp_view = try mcp_session.View.init(
                    allocator,
                    snapshot,
                    bounded_selectors.items,
                    .restore_degraded,
                );
            } else {
                mcp_invalidated_without_view = @intCast(state.entries.len);
            }
        } else {
            mcp_invalidated_without_view = @intCast(state.entries.len);
        }
    }
    if (restored_mcp_view) |*restored_view| {
        restored_mcp_selection = try mcp_session.Selection.fromView(
            allocator,
            restored_view,
        );
    }
    const restored_mcp_count: u32 = if (restored_mcp_view) |*mcp_bound|
        @intCast(mcp_bound.entries.len)
    else
        0;
    const current_fingerprint = try session_permission.computePolicyFingerprint(
        allocator,
        config.permission_mode,
        config.permission_rules,
        config.workspace,
        config.allowed_tools,
    );
    const resolver = RestorePermissionResolver{
        .runtime = runtime,
        .allowed_tools = config.allowed_tools,
        .mcp_view = if (restored_mcp_view) |*mcp_bound| mcp_bound else null,
    };
    var permission_reconciliation = try session_permission.reconcileCheckpointWithResolver(
        allocator,
        &restored_permission,
        config.permission_mode,
        current_fingerprint,
        config.allowed_tools,
        resolver.interface(),
    );
    defer permission_reconciliation.deinit();
    var restored_skill = try session_authority.decodeSkillState(
        allocator,
        decoded.skill_state,
    );
    defer if (restored_skill) |*state| state.deinit();

    var binding = current_skill_binding.*;
    current_skill_binding.* = null;
    var keep_binding = false;
    defer if (!keep_binding) if (binding) |*value|
        value.deinit(&runtime.catalogs);
    var reconciliation = try session_authority.reconcileSkillState(
        allocator,
        if (restored_skill) |*state| state else null,
        if (binding) |*value| value.snapshot() else null,
        if (binding) |*value| &value.selection else null,
    );
    defer reconciliation.deinit();
    if (reconciliation.takeSelection()) |replacement| {
        const value = if (binding) |*existing| existing else return error.InvalidState;
        var previous = value.selection;
        value.selection = replacement;
        previous.deinit();
    } else if (binding) |*value| {
        value.deinit(&runtime.catalogs);
        binding = null;
    }

    const skill_summary = reconciliation.summary();
    var authority_issue_seeds: std.ArrayList(
        session_authority.AuthorityIssueSeed,
    ) = .empty;
    defer authority_issue_seeds.deinit(allocator);
    if (restored_skill) |*skill_state| {
        for (skill_state.entries) |entry| {
            if (entry.state != .enabled) continue;
            var still_enabled = false;
            if (binding) |*current| {
                for (current.snapshot().skills, 0..) |record, index| {
                    // Checkpoint SkillEntry.skill_id stores the execution identity.
                    if (std.mem.eql(u8, &record.execution_id, &entry.skill_id)) {
                        still_enabled = current.selection.states[index] == .enabled;
                        break;
                    }
                }
            }
            if (still_enabled) continue;
            try authority_issue_seeds.append(allocator, .{
                .subsystem = .skill,
                .reason = switch (skill_summary.disposition) {
                    .changed => .identity_changed,
                    .narrowed => .authority_narrowed,
                    .unavailable, .not_bound, .restored => .unavailable,
                },
                .skill_id = entry.skill_id,
            });
        }
    }
    for (restored_permission.rules) |rule| {
        const resolvable = if (!permission_reconciliation.fingerprint_compatible)
            false
        else if (rule.tool.namespace == .builtin)
            session_permission.isKnownBuiltin(rule.tool.name) and
                containsName(config.allowed_tools, rule.tool.name)
        else
            resolver.interface().isResolvable(rule.tool);
        if (resolvable) continue;
        try authority_issue_seeds.append(allocator, .{
            .subsystem = .permission,
            .reason = if (permission_reconciliation.fingerprint_compatible)
                .unavailable
            else
                .policy_changed,
            .permission_rule_id = rule.rule_id,
            .authority_binding = rule.tool.binding,
            .canonical_name = rule.tool.name,
        });
    }
    if (restored_mcp_state) |*mcp_state| {
        for (mcp_state.entries) |entry| {
            const restored_entry = if (restored_mcp_view) |*mcp_bound|
                mcp_bound.findCanonicalTool(
                    &entry.server_binding_identity,
                    entry.tool_name,
                )
            else
                null;
            if (restored_entry != null) continue;
            const current_tool = if (restored_mcp_view) |*mcp_bound|
                mcp_bound.snapshot.findTool(
                    &entry.server_binding_identity,
                    entry.tool_name,
                )
            else
                null;
            var allowed_by_current = false;
            for (config.mcp_selectors) |current| {
                if (std.mem.eql(
                    u8,
                    &entry.server_binding_identity,
                    &current.server_binding_identity,
                ) and std.mem.eql(u8, entry.tool_name, current.tool_name)) {
                    allowed_by_current = true;
                    break;
                }
            }
            const identity = mcp_canonical.ToolIdentity{
                .server_binding_identity = entry.server_binding_identity,
                .name = entry.tool_name,
                .schema_fingerprint = entry.schema_fingerprint,
            };
            try authority_issue_seeds.append(allocator, .{
                .subsystem = .mcp,
                .reason = if (!allowed_by_current)
                    .authority_narrowed
                else if (current_tool) |current|
                    if (!std.mem.eql(
                        u8,
                        &current.admitted.canonical.identity.schema_fingerprint,
                        &entry.schema_fingerprint,
                    ))
                        .schema_changed
                    else
                        .unavailable
                else
                    .unavailable,
                .server_binding_identity = entry.server_binding_identity,
                // A selection names the Tool, not a connection.
                .authority_binding = identity.authorityBinding(),
                .canonical_name = entry.tool_name,
            });
        }
    }
    const self = try buildAbiSession(runtime, .{
        .callbacks = config.callbacks,
        .provider_kind = config.provider_kind,
        .protocol_kind_code = config.protocol_kind_code,
        .api_key = config.api_key,
        .model = decoded.model,
        .base_url = config.base_url,
        .permission_mode = config.permission_mode,
        .permission_rules = config.permission_rules,
        .workspace = config.workspace,
        .allowed_tools = config.allowed_tools,
        .workspace_scope_id = config.workspace_scope_id,
        .repository_scope_id = config.repository_scope_id,
        .skill_binding = binding,
        .restored = &decoded,
        .skill_summary = skill_summary,
        .permission_reconciliation = &permission_reconciliation,
        .mcp_selection_transfer = &restored_mcp_selection,
        .mcp_invalidated_without_view = mcp_invalidated_without_view,
        .authority_issue_seeds = authority_issue_seeds.items,
        .budget_profile = config.budget_profile,
        .run_journal = config.run_journal,
        .run_control = config.run_control,
        .prompt_profile = restored_prompt_profile.profile(),
        .model_capabilities = config.model_capabilities,
        .team = config.team,
        .transcript = config.transcript,
        .restored_transcript = if (restored_transcript) |*restored| restored else null,
        .initial_goal = config.initial_goal,
        .lock_holder_out = config.lock_holder_out,
        .sync_gate = config.sync_gate,
    });
    if (decoded.saved) |saved| self.incremental_checkpoint = .{
        .digest = saved.digest,
        .messages = saved.messages,
        .inactive_bytes = saved.inactive_bytes,
        .limits = limits,
        .shrink_epoch = self.core_session.conversation.shrink_epoch,
        .boundary = self.core_session.conversation.compact_boundary,
    };
    keep_binding = true;
    return .{
        .session = self,
        .report = .{
            .health = self.restore_health,
            .session_id = self.core_session.session_id,
            .checkpoint_generation = self.checkpoint_generation,
            .policy_generation = self.policy_generation,
            .catalog_generation = self.catalog_generation,
            .skill = skill_summary,
            .permission_rules_restored = permission_reconciliation.restored,
            .permission_rules_invalidated = permission_reconciliation.invalidated,
            .mcp_bindings_restored = restored_mcp_count,
            .mcp_bindings_invalidated = self.invalidated_mcp_bindings,
            .issues = if (self.authority_issues) |*issues| issues.items else &.{},
        },
    };
}

const AuthorityIssueJson = struct {
    issue_id: []const u8,
    subsystem: []const u8,
    reason: []const u8,
    skill_id: ?[]const u8,
    permission_rule_id: ?[]const u8,
    server_binding_identity: ?[]const u8,
    authority_binding: ?[]const u8,
    canonical_name: ?[]const u8,
};

const SessionMcpToolJson = struct {
    model_name: []const u8,
    namespace: []const u8,
    canonical_name: []const u8,
    server_binding_identity: []const u8,
    schema_fingerprint: []const u8,
    permission_binding: []const u8,
    negotiated_protocol: []const u8,
};

const PromptProfileSectionJson = struct {
    op: []const u8,
    id: []const u8,
    order: i64,
    text: []const u8,
    interpolate: bool,
};

const PromptManifestSectionJson = struct {
    id: []const u8,
    order: i64,
    origin: []const u8,
    class: []const u8,
    sha256: []const u8,
};

const PromptManifestJson = struct {
    sha256: []const u8,
    sections: []const PromptManifestSectionJson,
};

const SessionDescriptionJson = struct {
    schema: []const u8 = "agentcore.session-description/v1",
    run_control: struct {
        project_rules: []const u8,
        abandoned_run: []const u8,
        abandoned_notice: ?[]const u8,
    },
    session_id: []const u8,
    origin: []const u8,
    lifecycle: []const u8,
    registered: bool,
    last_run_id: u64,
    last_compact_id: u64,
    checkpoint_generation: u64,
    policy_generation: u64,
    permission_mode: []const u8,
    catalog_generation: u64,
    model: []const u8,
    max_input_tokens: u32,
    max_tokens: u32,
    per_result_bytes: u32,
    per_turn_bytes: u32,
    /// Revision 21: whether `model` takes image input and who said so
    /// (`host`, `catalog`, `model_family`, or `unknown`).
    image_input: struct {
        supported: bool,
        source: []const u8,
    },
    conversation: struct {
        message_count: u64,
        compact_boundary: u64,
    },
    context: struct {
        estimated_tokens: usize,
        window_tokens: u32,
        manual_compact_threshold: usize,
    },
    skill: struct {
        catalog_revision: ?[]const u8,
    },
    mcp: struct {
        selection_fingerprint: []const u8,
        tools: []const SessionMcpToolJson,
    },
    budget: struct {
        hard_bytes: u64,
        soft_bytes: u64,
        durable_usage_bytes: u64,
        available_bytes: u64,
        compaction_recommended: bool,
        last_outcome: []const u8,
        required_bytes: u64,
    },
    restore: struct {
        health: []const u8,
        invalidated_skill_authority: u32,
        invalidated_permission_rules: u32,
        invalidated_mcp_bindings: u32,
        issues: []const AuthorityIssueJson,
    },
    prompt: struct {
        profile: []const PromptProfileSectionJson,
        manifest: ?PromptManifestJson,
    },
    transcript: struct {
        persisting: bool,
        last_outcome: []const u8,
        last_error: ?[]const u8,
        content_id: ?[]const u8,
    },
    web_search: ?struct {
        base_url: []const u8,
        model: ?[]const u8,
        auth_scheme: ?[]const u8,
        credential: []const u8,
    },
};

const RestoreReportJson = struct {
    schema: []const u8 = "agentcore.restore-report/v1",
    health: []const u8,
    session_id: []const u8,
    checkpoint_generation: u64,
    policy_generation: u64,
    catalog_generation: u64,
    skill: struct {
        disposition: []const u8,
        checkpoint_enabled: u32,
        restored_enabled: u32,
        invalidated: u32,
    },
    permission: struct {
        restored_rules: u32,
        invalidated_rules: u32,
    },
    mcp: struct {
        restored_bindings: u32,
        invalidated_bindings: u32,
    },
    issues: []const AuthorityIssueJson,
};

fn encodeAuthorityIssues(
    output_allocator: std.mem.Allocator,
    issues: []const session_authority.AuthorityIssue,
) ![]AuthorityIssueJson {
    const result = try output_allocator.alloc(AuthorityIssueJson, issues.len);
    for (issues, result) |issue, *dto| dto.* = .{
        .issue_id = try lowerHexAlloc(output_allocator, &issue.issue_id),
        .subsystem = @tagName(issue.subsystem),
        .reason = @tagName(issue.reason),
        .skill_id = if (allZero(issue.skill_id[0..]))
            null
        else
            try output_allocator.dupe(u8, &issue.skill_id),
        .permission_rule_id = if (allZero(issue.permission_rule_id[0..]))
            null
        else
            try lowerHexAlloc(output_allocator, &issue.permission_rule_id),
        .server_binding_identity = if (allZero(issue.server_binding_identity[0..]))
            null
        else
            try lowerHexAlloc(output_allocator, &issue.server_binding_identity),
        .authority_binding = if (allZero(issue.authority_binding[0..]))
            null
        else
            try lowerHexAlloc(output_allocator, &issue.authority_binding),
        .canonical_name = if (issue.canonical_name.len == 0)
            null
        else
            issue.canonical_name,
    };
    return result;
}

fn encodeSessionDescription(
    output_allocator: std.mem.Allocator,
    description: *const session_authority.SessionDescription,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(output_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tools = try a.alloc(SessionMcpToolJson, description.mcp_tools.len);
    for (description.mcp_tools, tools) |tool, *dto| dto.* = .{
        .model_name = tool.model_name,
        .namespace = tool.namespace,
        .canonical_name = tool.canonical_name,
        .server_binding_identity = try lowerHexAlloc(a, &tool.server_binding_identity),
        .schema_fingerprint = try lowerHexAlloc(a, &tool.schema_fingerprint),
        .permission_binding = try lowerHexAlloc(a, &tool.permission_binding),
        .negotiated_protocol = tool.era.version(),
    };
    const profile = try a.alloc(PromptProfileSectionJson, description.prompt_profile.sections.len);
    for (description.prompt_profile.sections, profile) |section, *dto| dto.* = .{
        .op = @tagName(section.op),
        .id = section.id,
        .order = section.order,
        .text = section.text,
        .interpolate = section.interpolate,
    };
    var content_id_buf: [core.content_id.MAX_TEXT_BYTES]u8 = undefined;
    const dto = SessionDescriptionJson{
        .run_control = .{
            .project_rules = @tagName(description.run_control.project_rules),
            .abandoned_run = @tagName(description.run_control.abandoned_run),
            .abandoned_notice = description.abandoned_run_notice,
        },
        .session_id = description.session_id.asSlice(),
        .origin = @tagName(description.origin),
        .lifecycle = @tagName(description.lifecycle),
        .registered = description.registered,
        .last_run_id = description.last_run_id,
        .last_compact_id = description.last_compact_id,
        .checkpoint_generation = description.checkpoint_generation,
        .policy_generation = description.policy_generation,
        .permission_mode = permissionModeName(description.permission_mode),
        .catalog_generation = description.catalog_generation,
        .model = description.model,
        .max_input_tokens = description.max_input_tokens,
        .max_tokens = description.max_tokens,
        .per_result_bytes = @intCast(description.inline_budget.per_result_bytes),
        .per_turn_bytes = @intCast(description.inline_budget.per_turn_bytes),
        .image_input = .{
            .supported = description.image_input.supported,
            .source = description.image_input.source.name(),
        },
        .conversation = .{
            .message_count = description.conversation_messages,
            .compact_boundary = description.compact_boundary,
        },
        .context = .{
            .estimated_tokens = description.context.estimated_tokens,
            .window_tokens = description.context.window_tokens,
            .manual_compact_threshold = description.context.manual_compact_threshold,
        },
        .skill = .{
            .catalog_revision = if (description.skill_revision) |*revision|
                revision
            else
                null,
        },
        .mcp = .{
            .selection_fingerprint = try lowerHexAlloc(a, &description.mcp_selection_fingerprint),
            .tools = tools,
        },
        .budget = .{
            .hard_bytes = description.budget.hard_bytes,
            .soft_bytes = description.budget.soft_bytes,
            .durable_usage_bytes = description.budget.durable_usage_bytes,
            .available_bytes = description.budget.available_bytes,
            .compaction_recommended = description.budget.compaction_recommended,
            .last_outcome = @tagName(description.budget.last_outcome),
            .required_bytes = description.budget.required_bytes,
        },
        .restore = .{
            .health = @tagName(description.restore_health),
            .invalidated_skill_authority = description.invalidated_skill_authority,
            .invalidated_permission_rules = description.invalidated_permission_rules,
            .invalidated_mcp_bindings = description.invalidated_mcp_bindings,
            .issues = try encodeAuthorityIssues(a, description.authority_issues),
        },
        .prompt = .{
            .profile = profile,
            .manifest = if (description.prompt_manifest) |manifest|
                try encodePromptManifest(a, manifest)
            else
                null,
        },
        .transcript = .{
            .persisting = description.transcript.persisting,
            .last_outcome = switch (description.transcript.last_outcome) {
                .none => "none",
                .written, .meta_failed => "written",
                .failed => "failed",
            },
            .last_error = if (description.transcript.last_outcome.reason()) |err| @tagName(err) else null,
            .content_id = if (description.transcript.content_id) |content| content.write(&content_id_buf) else null,
        },
        .web_search = if (description.web_search) |search| .{
            .base_url = search.base_url,
            .model = search.model,
            .auth_scheme = search.auth_scheme,
            .credential = if (search.own_credential) "own" else "route",
        } else null,
    };
    const encoded = stringifyJson(output_allocator, dto) catch
        return error.OutOfMemory;
    if (encoded.len > wire.MAX_DESCRIPTION_JSON_BYTES_V1) {
        output_allocator.free(encoded);
        return error.ResourceLimit;
    }
    return encoded;
}

fn encodePromptManifest(
    a: std.mem.Allocator,
    manifest: core.prompt_sections.Manifest,
) !PromptManifestJson {
    const sections = try a.alloc(PromptManifestSectionJson, manifest.entries.len);
    for (manifest.entries, sections) |entry, *dto| dto.* = .{
        .id = entry.id,
        .order = entry.order,
        .origin = @tagName(entry.origin),
        .class = @tagName(entry.class),
        .sha256 = try lowerHexAlloc(a, &entry.sha256),
    };
    return .{ .sha256 = try lowerHexAlloc(a, &manifest.sha256), .sections = sections };
}

fn encodeRestoreReport(
    output_allocator: std.mem.Allocator,
    report: *const session_authority.RestoreReport,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(output_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dto = RestoreReportJson{
        .health = @tagName(report.health),
        .session_id = report.session_id.asSlice(),
        .checkpoint_generation = report.checkpoint_generation,
        .policy_generation = report.policy_generation,
        .catalog_generation = report.catalog_generation,
        .skill = .{
            .disposition = @tagName(report.skill.disposition),
            .checkpoint_enabled = report.skill.checkpoint_enabled,
            .restored_enabled = report.skill.restored_enabled,
            .invalidated = report.skill.invalidated,
        },
        .permission = .{
            .restored_rules = report.permission_rules_restored,
            .invalidated_rules = report.permission_rules_invalidated,
        },
        .mcp = .{
            .restored_bindings = report.mcp_bindings_restored,
            .invalidated_bindings = report.mcp_bindings_invalidated,
        },
        .issues = try encodeAuthorityIssues(a, report.issues),
    };
    const encoded = stringifyJson(output_allocator, dto) catch
        return error.OutOfMemory;
    if (encoded.len > wire.MAX_DESCRIPTION_JSON_BYTES_V1) {
        output_allocator.free(encoded);
        return error.ResourceLimit;
    }
    return encoded;
}

fn sessionCreate(runtime_handle: ?*wire.RuntimeHandle, config_ptr: ?*const wire.SessionCreateConfigV1, callbacks_ptr: ?*const wire.SessionCallbacksV1, out_session: ?*?*wire.SessionHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    return sessionCreateWithState(runtime_handle, config_ptr, callbacks_ptr, out_session, out_error, null);
}

fn sessionCreateWithState(runtime_handle: ?*wire.RuntimeHandle, config_ptr: ?*const wire.SessionCreateConfigV1, callbacks_ptr: ?*const wire.SessionCallbacksV1, out_session: ?*?*wire.SessionHandle, out_error: ?*wire.OwnedBytesV1, initial_goal: ?*const core.goal.Goal) u32 {
    if (out_session) |out| out.* = null;
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const config = config_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session config is required", out_error);
    const host = config.host orelse return fail(wire.STATUS_INVALID_ARGUMENT, "Session Host config is required", out_error);
    const callbacks = callbacks_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session callbacks are required", out_error);
    const out = out_session orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_session is required", out_error);
    if (config.struct_size != @sizeOf(wire.SessionCreateConfigV1) or config.reserved0 != 0 or
        host.struct_size != @sizeOf(wire.SessionHostConfigV1) or
        callbacks.struct_size != @sizeOf(wire.SessionCallbacksV1) or callbacks.reserved0 != 0 or
        !allZero(callbacks.reserved) or (callbacks.flags & ~wire.CALLBACK_FLAGS_ALL) != 0 or callbacks.on_event == null or
        (callbacks.on_ui_request != null and callbacks.release_response == null))
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid Session create, Host, or callback config", out_error);
    const auto_title_enabled: bool = switch (config.auto_title_code) {
        wire.AUTO_TITLE_DEFAULT => false,
        wire.AUTO_TITLE_ON => true,
        wire.AUTO_TITLE_OFF => false,
        else => return fail(wire.STATUS_INVALID_ARGUMENT, "invalid Session create, Host, or callback config", out_error),
    };
    const sync_gate = syncGate(config.sync_gate_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown sync gate code", out_error);
    const run_control = runControl(config.run_control_flags) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid Session create, Host, or callback config", out_error);
    const kind = provider(host.provider_kind_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown provider", out_error);
    const openai_protocol = coreOpenAiProtocol(kind, host.protocol_kind_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown protocol for provider", out_error);
    const mode = permissionMode(host.permission_mode_code) orelse return fail(wire.STATUS_INVALID_ARGUMENT, "unknown permission mode", out_error);
    const shell = shellPolicy(host.shell_policy_code) orelse return fail(wire.STATUS_INVALID_ARGUMENT, "unknown shell policy", out_error);
    const run_journal = runJournalMode(host.run_journal_mode_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown Run journal mode", out_error);
    var session_metadata: u64 = 0;
    for ([_]wire.BytesViewV1{
        host.api_key,
        config.model,
        host.base_url,
        host.workspace_root,
        host.workspace_home,
    }) |value| {
        addMetadata(&session_metadata, value.len, wire.MAX_SESSION_METADATA_BYTES_V1) catch |err|
            return failError(inputErrorStatus(err), err, out_error);
    }
    const api_key = text(host.api_key) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const model = text(config.model) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const base_url = text(host.base_url) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    if (session_route.protocolMismatch(kind, openai_protocol, base_url)) |mismatch|
        return fail(wire.STATUS_INVALID_ARGUMENT, mismatch.message(), out_error);
    const raw_root = text(host.workspace_root) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const raw_home = text(host.workspace_home) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    if (api_key.len == 0 or model.len == 0 or raw_root.len == 0) return fail(wire.STATUS_INVALID_ARGUMENT, "api_key, model and workspace_root are required", out_error);
    if (refuseInvalidCredential(api_key, out_error)) |status| return status;
    if (refuseUnresolvableMetacodesHome(out_error)) |status| return status;
    const transcript_persistence = switch (sessionTranscript(config, out_error)) {
        .refused => |status| return status,
        .chosen => |chosen| chosen,
    };
    const new_session_id = switch (sessionNewId(config, out_error)) {
        .refused => |status| return status,
        .chosen => |chosen| chosen,
    };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const root = host_path.plain(scratch.allocator(), raw_root) catch |err|
        return hostPathFailure(err, "SessionHostConfigV1.workspace_root", out_error);
    const home = host_path.plain(scratch.allocator(), raw_home) catch |err|
        return hostPathFailure(err, "SessionHostConfigV1.workspace_home", out_error);
    var workspace = skill_catalog_handles.CanonicalWorkspace.init(
        allocator,
        root,
        home,
    ) catch |err| return failError(catalogLifecycleStatus(err), err, out_error);
    defer workspace.deinit();
    const initial_catalog = if (host.skill_catalog) |catalog_handle|
        catalogFrom(catalog_handle)
    else
        null;
    if ((initial_catalog == null) != (host.skill_policy == null))
        return fail(wire.STATUS_INVALID_ARGUMENT, "Skill Catalog and policy must be bound together", out_error);
    const initial_selection = if (host.skill_policy) |policy|
        parseSkillPolicy(scratch.allocator(), policy, initial_catalog.?.snapshot()) catch |err|
            return failError(inputErrorStatus(err), err, out_error)
    else
        null;
    const initial_permission_rules = if (host.permission_rules) |rules|
        parsePermissionRuleSet(scratch.allocator(), rules) catch |err|
            return failError(inputErrorStatus(err), err, out_error)
    else
        null;
    const workspace_scope_id = runtime.catalogs.scopeId(&workspace) catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    const repository_scope_id = runtime.catalogs.repositoryScopeId(&workspace) catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    var initial_binding = createInitialSkillBinding(
        runtime,
        &workspace_scope_id,
        if (repository_scope_id) |*id| id else null,
        initial_catalog,
        if (initial_selection) |*selection| selection else null,
    ) catch |err| return failError(
        if (err == error.InvalidSkillBinding)
            wire.STATUS_INVALID_ARGUMENT
        else
            catalogLifecycleStatus(err),
        err,
        out_error,
    );
    var keep_binding = false;
    defer if (!keep_binding) if (initial_binding) |*binding|
        binding.deinit(&runtime.catalogs);
    const host_allowed = borrowedViews(
        scratch.allocator(),
        host.allowed_tools,
        host.allowed_tool_count,
        &session_metadata,
        wire.MAX_SESSION_METADATA_BYTES_V1,
    ) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const allowed = withArtifactRecoveryTool(scratch.allocator(), host_allowed) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const initial_mcp_selection = parseMcpSelection(
        scratch.allocator(),
        host.mcp_selection,
        &session_metadata,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    const budget_profile = parseDurableBudget(host.durable_budget) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const prompt_profile = parsePromptProfile(scratch.allocator(), config.prompt_profile) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    if (refusePromptProfile(prompt_profile, out_error)) |status| return status;
    const model_capabilities = parseModelCapabilities(scratch.allocator(), host, &session_metadata) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const team_config = parseTeamConfig(host.team) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    if (shell == .sandboxed) {
        sandbox_admission.validate(allocator) catch |err| return failError(
            if (err == error.OutOfMemory) wire.STATUS_OUT_OF_MEMORY else wire.STATUS_INVALID_ARGUMENT,
            err,
            out_error,
        );
    }

    var lock_holder: core.session_lock.LockHolder = .none;
    const self = buildAbiSession(runtime, .{
        .callbacks = callbacks.*,
        .provider_kind = kind,
        .protocol_kind_code = host.protocol_kind_code,
        .api_key = api_key,
        .model = model,
        .base_url = if (base_url.len == 0) null else base_url,
        .permission_mode = mode,
        .permission_rules = initial_permission_rules,
        .workspace = .{ .root = workspace.root, .home = workspace.home, .shell = shell },
        .allowed_tools = allowed,
        .workspace_scope_id = workspace_scope_id,
        .repository_scope_id = repository_scope_id,
        .skill_binding = initial_binding,
        .mcp_selectors = initial_mcp_selection,
        .budget_profile = budget_profile,
        .run_journal = run_journal,
        .run_control = run_control,
        .prompt_profile = prompt_profile,
        .model_capabilities = model_capabilities,
        .team = team_config,
        .transcript = transcript_persistence,
        .new_session_id = new_session_id,
        .initial_goal = initial_goal,
        .lock_holder_out = &lock_holder,
        .sync_gate = sync_gate,
        .auto_title_enabled = auto_title_enabled,
    }) catch |err| {
        if (err == error.HandoffInProgress) return fail(wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, handoff_refusal, out_error);
        if (err == error.MigrationLockBusy) return fail(wire.STATUS_BUSY, core.session_migrate.moving_elsewhere, out_error);
        if (err == error.SessionAlreadyOpen and lock_holder != .none) {
            var msg_buf: [core.session_lock.MAX_CONFLICT_BYTES]u8 = undefined;
            return fail(wire.STATUS_LOGICAL_SESSION_CONFLICT, core.session_lock.describeConflict(&msg_buf, lock_holder), out_error);
        }
        if (err == error.UnsupportedTranscriptFormat) {
            var diag_arena = std.heap.ArenaAllocator.init(allocator);
            defer diag_arena.deinit();
            const info: core.transcript.FormatInfo = if (transcript_persistence) |p| blk: {
                const sid = p.saved_id orelse new_session_id orelse break :blk .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
                const found = core.transcript.resolveExistingSessionDirWithLegacyRoot(diag_arena.allocator(), p.state_root, legacySessionsRootOpt(), workspace.root, sid) catch null;
                const dir = if (found) |f| f.path else core.transcript.sessionDir(diag_arena.allocator(), p.state_root, workspace.root, sid) catch break :blk .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
                break :blk core.transcript.readFormatInfo(dir, diag_arena.allocator()) catch .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
            } else .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
            const msg = core.transcript.formatUnsupportedDiagnostic(diag_arena.allocator(), info) catch "saved session uses a newer format version than this build supports; upgrade before continuing";
            return fail(wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED, msg, out_error);
        }
        return failError(
            if (err == error.OutOfMemory)
                wire.STATUS_OUT_OF_MEMORY
            else if (err == error.ResourceLimit)
                wire.STATUS_RESOURCE_LIMIT
            else if (err == error.InvalidPolicy)
                wire.STATUS_INVALID_ARGUMENT
            else if (err == error.GoalStateConflict)
                wire.STATUS_INVALID_ARGUMENT
            else
                sessionCreateErrorStatus(err),
            err,
            out_error,
        );
    };
    self.acknowledgeHandoff(runtime);
    out.* = self.handle();
    keep_binding = true;
    return wire.STATUS_OK;
}

fn sessionRestore(
    runtime_handle: ?*wire.RuntimeHandle,
    config_ptr: ?*const wire.SessionRestoreConfigV1,
    callbacks_ptr: ?*const wire.SessionCallbacksV1,
    out_session: ?*?*wire.SessionHandle,
    out_report: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    return sessionRestoreWithState(runtime_handle, config_ptr, callbacks_ptr, out_session, out_report, out_error, null, null, false);
}

fn sessionRestoreWithState(
    runtime_handle: ?*wire.RuntimeHandle,
    config_ptr: ?*const wire.SessionRestoreConfigV1,
    callbacks_ptr: ?*const wire.SessionCallbacksV1,
    out_session: ?*?*wire.SessionHandle,
    out_report: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
    initial_goal: ?*const core.goal.Goal,
    transcript: ?TranscriptPersistence,
    sync_gate: bool,
) u32 {
    if (out_session) |out| out.* = null;
    if (out_report) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const config = config_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "restore config is required", out_error);
    const host = config.host orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "Session Host config is required", out_error);
    const callbacks = callbacks_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "Session callbacks are required", out_error);
    const source_raw = config.source orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "checkpoint source is required", out_error);
    const limits_raw = config.limits orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "checkpoint limits are required", out_error);
    const session_out = out_session orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_session is required", out_error);
    const report_out = out_report orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_restore_report_json is required", out_error);
    if (refuseUnresolvableMetacodesHome(out_error)) |status| return status;
    if (config.struct_size != @sizeOf(wire.SessionRestoreConfigV1) or
        config.reserved0 != 0 or config.reserved1 != 0 or !allZero(config.reserved) or
        host.struct_size != @sizeOf(wire.SessionHostConfigV1) or
        callbacks.struct_size != @sizeOf(wire.SessionCallbacksV1) or
        callbacks.reserved0 != 0 or !allZero(callbacks.reserved) or (callbacks.flags & ~wire.CALLBACK_FLAGS_ALL) != 0 or
        callbacks.on_event == null or
        (callbacks.on_ui_request != null and callbacks.release_response == null) or
        source_raw.struct_size != @sizeOf(wire.CheckpointSourceV1) or
        source_raw.reserved0 != 0 or !allZero(source_raw.reserved) or
        source_raw.read == null)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid restore, Host, callback, or source config", out_error);
    const run_control = runControl(config.run_control_flags) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid restore, Host, callback, or source config", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const kind = provider(host.provider_kind_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown provider", out_error);
    const openai_protocol = coreOpenAiProtocol(kind, host.protocol_kind_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown protocol for provider", out_error);
    const mode = permissionMode(host.permission_mode_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown permission mode", out_error);
    const shell = shellPolicy(host.shell_policy_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown shell policy", out_error);
    const run_journal = runJournalMode(host.run_journal_mode_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown Run journal mode", out_error);
    var session_metadata: u64 = 0;
    for ([_]wire.BytesViewV1{
        host.api_key,
        host.base_url,
        host.workspace_root,
        host.workspace_home,
    }) |value| addMetadata(
        &session_metadata,
        value.len,
        wire.MAX_SESSION_METADATA_BYTES_V1,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    const api_key = text(host.api_key) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const base_url = text(host.base_url) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    if (session_route.protocolMismatch(kind, openai_protocol, base_url)) |mismatch|
        return fail(wire.STATUS_INVALID_ARGUMENT, mismatch.message(), out_error);
    const raw_root = text(host.workspace_root) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const raw_home = text(host.workspace_home) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    if (api_key.len == 0 or raw_root.len == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "api_key and workspace_root are required", out_error);
    if (refuseInvalidCredential(api_key, out_error)) |status| return status;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const root = host_path.plain(scratch.allocator(), raw_root) catch |err|
        return hostPathFailure(err, "SessionHostConfigV1.workspace_root", out_error);
    const home = host_path.plain(scratch.allocator(), raw_home) catch |err|
        return hostPathFailure(err, "SessionHostConfigV1.workspace_home", out_error);
    var workspace = skill_catalog_handles.CanonicalWorkspace.init(
        allocator,
        root,
        home,
    ) catch |err| return failError(catalogLifecycleStatus(err), err, out_error);
    defer workspace.deinit();
    const current_catalog = if (host.skill_catalog) |catalog_handle|
        catalogFrom(catalog_handle)
    else
        null;
    if ((current_catalog == null) != (host.skill_policy == null))
        return fail(wire.STATUS_INVALID_ARGUMENT, "Skill Catalog and policy must be bound together", out_error);
    const parsed_skill_policy = if (host.skill_policy) |policy|
        parseSkillPolicy(scratch.allocator(), policy, current_catalog.?.snapshot()) catch |err|
            return failError(inputErrorStatus(err), err, out_error)
    else
        null;
    const permission_rules = if (host.permission_rules) |rules|
        parsePermissionRuleSet(scratch.allocator(), rules) catch |err|
            return failError(inputErrorStatus(err), err, out_error)
    else
        null;
    const host_allowed = borrowedViews(
        scratch.allocator(),
        host.allowed_tools,
        host.allowed_tool_count,
        &session_metadata,
        wire.MAX_SESSION_METADATA_BYTES_V1,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    const allowed = withArtifactRecoveryTool(scratch.allocator(), host_allowed) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const mcp_selectors = parseMcpSelection(
        scratch.allocator(),
        host.mcp_selection,
        &session_metadata,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    const budget_profile = parseDurableBudget(host.durable_budget) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const model_capabilities = parseModelCapabilities(scratch.allocator(), host, &session_metadata) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const team_config = parseTeamConfig(host.team) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    const limits = parseCheckpointLimits(limits_raw) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    if (shell == .sandboxed) sandbox_admission.validate(allocator) catch |err|
        return failError(
            if (err == error.OutOfMemory) wire.STATUS_OUT_OF_MEMORY else wire.STATUS_INVALID_ARGUMENT,
            err,
            out_error,
        );
    const workspace_scope_id = runtime.catalogs.scopeId(&workspace) catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    const repository_scope_id = runtime.catalogs.repositoryScopeId(&workspace) catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    var current_skill_binding = createInitialSkillBinding(
        runtime,
        &workspace_scope_id,
        if (repository_scope_id) |*id| id else null,
        current_catalog,
        if (parsed_skill_policy) |*selection| selection else null,
    ) catch |err| return failError(
        if (err == error.InvalidSkillBinding)
            wire.STATUS_INVALID_ARGUMENT
        else
            catalogLifecycleStatus(err),
        err,
        out_error,
    );
    defer if (current_skill_binding) |*binding|
        binding.deinit(&runtime.catalogs);
    var source = AbiCheckpointSource{ .descriptor = source_raw.* };
    var supersession: ?Supersession = null;
    var restored_session_id: ?core.session_id.SessionId = null;
    var lock_holder: core.session_lock.LockHolder = .none;
    const restored = restoreCheckpointReporting(
        runtime,
        .{
            .callbacks = callbacks.*,
            .provider_kind = kind,
            .protocol_kind_code = host.protocol_kind_code,
            .api_key = api_key,
            .base_url = if (base_url.len == 0) null else base_url,
            .permission_mode = mode,
            .permission_rules = permission_rules,
            .workspace = .{ .root = workspace.root, .home = workspace.home, .shell = shell },
            .allowed_tools = allowed,
            .mcp_selectors = mcp_selectors,
            .workspace_scope_id = workspace_scope_id,
            .repository_scope_id = repository_scope_id,
            .budget_profile = budget_profile,
            .run_journal = run_journal,
            .run_control = run_control,
            .model_capabilities = model_capabilities,
            .team = team_config,
            .initial_goal = initial_goal,
            .transcript = transcript,
            .lock_holder_out = &lock_holder,
            .sync_gate = sync_gate,
        },
        &current_skill_binding,
        source.interface(),
        limits,
        &supersession,
        &restored_session_id,
    ) catch |err| {
        if (supersession) |refused| return failSuperseded(refused, out_error);
        if (err == error.HandoffInProgress) return fail(wire.STATUS_SESSION_HANDOFF_IN_PROGRESS, handoff_refusal, out_error);
        if (err == error.SessionAlreadyOpen and lock_holder != .none) {
            var msg_buf: [core.session_lock.MAX_CONFLICT_BYTES]u8 = undefined;
            return fail(wire.STATUS_LOGICAL_SESSION_CONFLICT, core.session_lock.describeConflict(&msg_buf, lock_holder), out_error);
        }
        if (err == error.UnsupportedTranscriptFormat) {
            var diag_arena = std.heap.ArenaAllocator.init(allocator);
            defer diag_arena.deinit();
            const info: core.transcript.FormatInfo = if (transcript) |p| blk: {
                const sid = restored_session_id orelse p.saved_id orelse break :blk .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
                const found = core.transcript.resolveExistingSessionDirWithLegacyRoot(diag_arena.allocator(), p.state_root, legacySessionsRootOpt(), workspace.root, sid) catch null;
                const dir = if (found) |f| f.path else core.transcript.sessionDir(diag_arena.allocator(), p.state_root, workspace.root, sid) catch break :blk .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
                break :blk core.transcript.readFormatInfo(dir, diag_arena.allocator()) catch .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
            } else .{ .format_version = core.transcript.FORMAT_VERSION + 1 };
            const msg = core.transcript.formatUnsupportedDiagnostic(diag_arena.allocator(), info) catch "saved session uses a newer format version than this build supports; upgrade before continuing";
            return fail(wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED, msg, out_error);
        }
        return failError(switch (err) {
            error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
            error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
            error.LockBusy => wire.STATUS_BUSY,
            error.InvalidBudget, error.InvalidProfile, error.InvalidSkillBinding, error.GoalStateConflict, error.RunControlRequiresRunJournal => wire.STATUS_INVALID_ARGUMENT,
            error.Corrupt, error.InvalidState => wire.STATUS_CHECKPOINT_CORRUPT,
            error.UnsupportedSchema,
            error.PermissionStateUnsupported,
            error.ProjectionOnlyCheckpoint,
            error.McpStateUnsupported,
            => wire.STATUS_CHECKPOINT_UNSUPPORTED,
            error.IncompatibleAbi => wire.STATUS_CHECKPOINT_INCOMPATIBLE,
            error.SourceFailed => wire.STATUS_CHECKPOINT_IO,
            error.TranscriptBindingFailed, error.StillMarkedDeleted => wire.STATUS_CHECKPOINT_IO,
            error.SessionAlreadyOpen => wire.STATUS_LOGICAL_SESSION_CONFLICT,
            error.RuntimeUnavailable => wire.STATUS_INVALID_STATE,
            else => wire.STATUS_CORE_ERROR,
        }, err, out_error);
    };
    const encoded_report = encodeRestoreReport(allocator, &restored.report) catch |err| {
        std.debug.assert(restored.session.tryBeginDestroy() == null);
        restored.session.core_session.destroy() catch unreachable;
        deinitAbiSession(restored.session, runtime);
        return failError(inputErrorStatus(err), err, out_error);
    };
    restored.session.acknowledgeHandoff(runtime);
    report_out.* = .{ .ptr = encoded_report.ptr, .len = encoded_report.len };
    session_out.* = restored.session.handle();
    return wire.STATUS_OK;
}

fn failSuperseded(refused: Supersession, out_error: ?*wire.OwnedBytesV1) u32 {
    var buf: [192]u8 = undefined;
    const message = switch (refused.transcript) {
        .messages => |count| std.fmt.bufPrint(&buf, "checkpoint superseded: the checkpoint has {d} messages and the saved transcript, which was changed elsewhere, has {d}; nothing was written", .{ refused.checkpoint_messages, count }),
        .unreadable => std.fmt.bufPrint(&buf, "checkpoint superseded: the checkpoint has {d} messages and the saved transcript has a record that cannot be read; nothing was written", .{refused.checkpoint_messages}),
        .missing => std.fmt.bufPrint(&buf, "checkpoint superseded: the checkpoint has {d} messages and the saved transcript is gone; nothing was written", .{refused.checkpoint_messages}),
    };
    return fail(wire.STATUS_CHECKPOINT_SUPERSEDED, message catch "checkpoint superseded", out_error);
}

fn syncGate(code: u32) ?bool {
    return switch (code) {
        wire.SYNC_GATE_OFF => false,
        wire.SYNC_GATE_ON => true,
        else => null,
    };
}

const handoff_refusal = "this session is being handed over to another application";

fn sessionInitialize(runtime_handle: ?*wire.RuntimeHandle, config_ptr: ?*const wire.SessionInitializeConfigV1, callbacks: ?*const wire.SessionCallbacksV1, out_session: ?*?*wire.SessionHandle, out_report: ?*wire.OwnedBytesV1, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    if (out_session) |out| out.* = null;
    if (out_report) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    var runtime_call = runtime.catalogs.enterCall() catch |err| return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const config = config_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "initialization config is required", out_error);
    const session_out = out_session orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_session is required", out_error);
    if (config.struct_size != @sizeOf(wire.SessionInitializeConfigV1) or config.reserved0 != 0 or
        (config.create_config == null) == (config.restore_config == null) or config.restore_transcript > 1 or
        (config.create_config != null and (config.restore_transcript != 0 or config.sync_gate_code != wire.SYNC_GATE_OFF)))
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid Session initialization config", out_error);
    const sync_gate = syncGate(config.sync_gate_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown sync gate code", out_error);
    if (config.initial_goal_json.len > wire.MAX_METADATA_STRING_BYTES_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "initial Goal exceeds the ABI metadata limit", out_error);
    const json = text(config.initial_goal_json) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    var initial_goal = goal_checkpoint.decodeInitialJson(allocator, json) catch |err| return failError(inputErrorStatus(err), err, out_error);
    defer if (initial_goal) |*goal| goal.deinit(allocator);
    const goal = if (initial_goal) |*value| value else null;
    var session: ?*wire.SessionHandle = null;
    const status = if (config.create_config) |create_config|
        sessionCreateWithState(runtime_handle, create_config, callbacks, &session, out_error, goal)
    else blk: {
        if (refuseUnresolvableMetacodesHome(out_error)) |status| break :blk status;
        const transcript: ?TranscriptPersistence = if (config.restore_transcript == 1) persistence: {
            const root = core.state_root.resolveSessionsRoot() catch |err| return fail(
                wire.STATUS_INVALID_STATE,
                if (err == error.StateRootVerbatimUnsupported) auth_login.sessionsRootRefusal(err) else "transcript binding requires a sessions root or state root",
                out_error,
            );
            break :persistence .{ .state_root = .{ .path = root.path } };
        } else null;
        break :blk sessionRestoreWithState(runtime_handle, config.restore_config, callbacks, &session, out_report, out_error, goal, transcript, sync_gate);
    };
    if (status != wire.STATUS_OK) return status;
    if (config.create_config != null) sessionFrom(session.?).persistFirst();
    session_out.* = session;
    return wire.STATUS_OK;
}

fn sessionDestroy(handle: ?*wire.SessionHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (inBackgroundHostCallback(self)) return fail(wire.STATUS_BUSY, "Session cannot be destroyed from its background Host callback", out_error);
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.tryBeginDestroy()) |refused| return failRefused(refused, out_error);
    self.auto_title.stopAndJoin();
    self.saveUnsavedTurn();
    self.teamwork.deinit();
    self.core_session.destroy() catch |err| {
        self.cancelDestroy();
        return failError(if (err == error.SessionBusy) wire.STATUS_BUSY else wire.STATUS_INVALID_STATE, err, out_error);
    };
    deinitAbiSession(self, runtime);
    return wire.STATUS_OK;
}

fn sessionAppendInput(handle: ?*wire.SessionHandle, input_ptr: ?*const wire.RunInputV1, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.tryBeginMutation(.session_control_append_input)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    const input = input_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "RunInputV1 is required", out_error);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var has_image = false;
    var parse_detail: ?[]const u8 = null;
    const parts = parseUserInputParts(arena.allocator(), input, &has_image, &parse_detail) catch |err|
        return failInputError(err, parse_detail, out_error);
    const image_status = preflightImageInput(self, has_image, out_error);
    if (image_status != wire.STATUS_OK) return image_status;
    const preflight = self.preflightRootParts(parts) catch |err|
        return failError(if (err == error.CheckpointBudgetRequired) wire.STATUS_CHECKPOINT_BUDGET_REQUIRED else runErrorStatus(self, err), err, out_error);
    self.core_session.appendIdleUserParts(parts) catch |err|
        return failError(runErrorStatus(self, err), err, out_error);
    self.commitDurableReplacement(preflight.projected_usage_bytes);
    _ = self.persistTranscript();
    return wire.STATUS_OK;
}

fn sessionPollEvents(handle: ?*wire.SessionHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.tryBeginMutation(.session_control_poll_events)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    if ((self.callbacks.flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) == 0) return wire.STATUS_OK;
    self.pollEvents() catch |err| {
        if (err == error.OutOfMemory) self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
        if (err == error.ResourceLimit) self.recordCallbackStatus(wire.STATUS_RESOURCE_LIMIT);
        return self.failOnRecordedCallbackFailure(out_error);
    };
    return wire.STATUS_OK;
}

fn sessionStopBackground(handle: ?*wire.SessionHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (inBackgroundHostCallback(self)) return fail(wire.STATUS_BUSY, "Session cannot stop its background jobs from their Host callback", out_error);
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.tryBeginMutation(.jobs_stop_all)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    const callback_status_before = self.callback_status.load(.acquire);
    self.auto_title.cancel();
    self.core_session.stopBackgroundWork() catch |err|
        return failError(if (err == error.SessionBusy) wire.STATUS_BUSY else wire.STATUS_INVALID_STATE, err, out_error);
    self.teamwork.stopBackground();
    if (callback_status_before == wire.STATUS_OK and self.callback_status.load(.acquire) != wire.STATUS_OK) {
        return self.failOnRecordedCallbackFailure(out_error);
    }
    return wire.STATUS_OK;
}

fn deinitAbiSession(self: *AbiSession, runtime: *AbiRuntime) void {
    self.clearStagedPermission();
    self.run_state_projector.deinit();
    if (self.policy_root) |root_frame| {
        root_frame.release();
        self.policy_root = null;
    }
    if (self.skill_binding) |*binding| {
        binding.deinit(&runtime.catalogs);
        self.skill_binding = null;
    }
    if (self.mcp_selection) |*selection| {
        selection.deinit();
        self.mcp_selection = null;
    }
    self.mcp_residency.deinit(allocator);
    if (self.permission_audit) |*audit| audit.deinit();
    if (self.authority_issues) |*issues| issues.deinit();
    self.permission_state.deinit();
    self.auto_title.deinit();
    if (self.transcript_writer) |*writer| writer.deinit();
    allocator.free(self.transcript_model);
    allocator.free(self.prompt_checkpoint_section);
    allocator.destroy(self);
}

fn sessionDescribe(
    handle: ?*wire.SessionHandle,
    out_description: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_description) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const out = out_description orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_description_json is required", out_error);
    var description = self.describe(allocator) catch |err|
        return failError(switch (err) {
            error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
            error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
            error.SessionBusy => wire.STATUS_BUSY,
            error.InvalidSessionState => wire.STATUS_INVALID_STATE,
            else => wire.STATUS_CORE_ERROR,
        }, err, out_error);
    defer description.deinit();
    const encoded = encodeSessionDescription(allocator, &description) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
    return wire.STATUS_OK;
}

fn sessionSetModel(
    handle: ?*wire.SessionHandle,
    model_view: wire.BytesViewV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (self.tryBeginMutation(.session_control_set_model)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    if (model_view.len == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "model is required", out_error);
    if (model_view.len > wire.MAX_METADATA_STRING_BYTES_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "model exceeds AgentCore ABI v1 limit", out_error);
    const model = text(model_view) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    self.setModelAdmitted(model) catch |err|
        return failError(sessionMutationStatus(err), err, out_error);
    self.setTranscriptModel(model);
    return wire.STATUS_OK;
}

fn sessionSetPromptProfile(
    handle: ?*wire.SessionHandle,
    profile_ptr: ?*const wire.PromptProfileV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (self.tryBeginMutation(.session_control_set_prompt_profile)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const profile = parsePromptProfile(scratch.allocator(), profile_ptr) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    if (refusePromptProfile(profile, out_error)) |status| return status;
    self.setPromptProfileAdmitted(profile) catch |err|
        return failError(sessionMutationStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn goalStatus(err: anyerror) u32 {
    return switch (err) {
        error.NoGoal, error.GoalNotActive, error.BudgetExhausted, error.GoalComplete => wire.STATUS_GOAL_CONFLICT,
        error.EmptyObjective, error.ObjectiveTooLong, error.InvalidObjective, error.InvalidBudget => wire.STATUS_INVALID_ARGUMENT,
        else => sessionMutationStatus(err),
    };
}

/// A Host objective: borrowed bytes, refused undecoded past the byte limit,
/// then in stored form (trimmed, 1..4000 code points of UTF-8).
fn goalObjective(objective_view: wire.BytesViewV1) ![]const u8 {
    if (objective_view.len > wire.MAX_GOAL_OBJECTIVE_BYTES_V1) return error.ObjectiveTooLong;
    const bytes = borrowed(objective_view) catch return error.InvalidObjective;
    return core.goal.normalizeObjective(bytes);
}

fn goalAction(code: u32) ?core.goal.Action {
    return switch (code) {
        wire.GOAL_ACTION_PAUSE => .pause,
        wire.GOAL_ACTION_ACTIVATE => .activate,
        wire.GOAL_ACTION_COMPLETE => .complete,
        wire.GOAL_ACTION_BLOCK => .block,
        else => null,
    };
}

fn goalGet(
    handle: ?*wire.SessionHandle,
    out_goal_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_goal_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const out = out_goal_json orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_goal_json is required", out_error);
    const encoded = self.readGoal() catch |err|
        return failError(goalStatus(err), err, out_error);
    out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
    return wire.STATUS_OK;
}

fn goalSet(
    handle: ?*wire.SessionHandle,
    request_ptr: ?*const wire.GoalSetV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const request = request_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "GoalSetV1 is required", out_error);
    if (request.struct_size != @sizeOf(wire.GoalSetV1) or request.reserved0 != 0 or !allZero(request.reserved))
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid GoalSetV1", out_error);
    const objective = goalObjective(request.objective) catch |err|
        return failError(goalStatus(err), err, out_error);
    if (self.tryBeginMutation(.goal_set)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    self.setGoalAdmitted(objective, if (request.token_budget == 0) null else request.token_budget) catch |err|
        return failError(goalStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn goalUpdate(
    handle: ?*wire.SessionHandle,
    update_ptr: ?*const wire.GoalUpdateV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const update = update_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "GoalUpdateV1 is required", out_error);
    const known_fields = wire.GOAL_FIELD_OBJECTIVE | wire.GOAL_FIELD_TOKEN_BUDGET | wire.GOAL_FIELD_ACTION;
    if (update.struct_size != @sizeOf(wire.GoalUpdateV1) or update.reserved0 != 0 or
        !allZero(update.reserved) or update.fields == 0 or (update.fields & ~known_fields) != 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid GoalUpdateV1", out_error);
    var changes: core.goal.State.Update = .{};
    if ((update.fields & wire.GOAL_FIELD_OBJECTIVE) != 0) {
        changes.objective = goalObjective(update.objective) catch |err|
            return failError(goalStatus(err), err, out_error);
    } else if (!canonicalEmpty(update.objective)) {
        return fail(wire.STATUS_INVALID_ARGUMENT, "objective without GOAL_FIELD_OBJECTIVE must be canonical empty", out_error);
    }
    if ((update.fields & wire.GOAL_FIELD_TOKEN_BUDGET) != 0) {
        changes.token_budget = if (update.token_budget == 0) @as(?u64, null) else update.token_budget;
    } else if (update.token_budget != 0) {
        return fail(wire.STATUS_INVALID_ARGUMENT, "token_budget without GOAL_FIELD_TOKEN_BUDGET must be zero", out_error);
    }
    if ((update.fields & wire.GOAL_FIELD_ACTION) != 0) {
        changes.action = goalAction(update.action_code) orelse
            return fail(wire.STATUS_INVALID_ARGUMENT, "unknown GOAL_ACTION code", out_error);
    } else if (update.action_code != 0) {
        return fail(wire.STATUS_INVALID_ARGUMENT, "action_code without GOAL_FIELD_ACTION must be zero", out_error);
    }
    if (self.tryBeginMutation(.goal_update)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    self.updateGoalAdmitted(changes) catch |err|
        return failError(goalStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn goalClear(
    handle: ?*wire.SessionHandle,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (self.tryBeginMutation(.goal_clear)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    self.clearGoalAdmitted() catch |err|
        return failError(goalStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn sessionUpdateSkills(
    handle: ?*wire.SessionHandle,
    optional_catalog_handle: ?*wire.SkillCatalogHandle,
    policy_ptr: ?*const wire.SkillPolicyV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    // Deliberately facade-only: Skill binding neither borrows nor mutates the
    // Core provider, and the terminal Run/compact has no remaining Skill
    // consumer while its abort call drains. The Host contract still forbids
    // this overlap; the Core cancel counter is a provider-lifetime backstop,
    // not a general-purpose concurrency oracle for unrelated facade state.
    if (self.tryBeginMutation(.skill_bind_policy)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    const policy = policy_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "Skill policy is required", out_error);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const optional_catalog = if (optional_catalog_handle) |catalog_handle|
        catalogFrom(catalog_handle)
    else
        null;
    const target_snapshot = if (optional_catalog) |catalog|
        catalog.snapshot()
    else if (self.skill_binding) |*binding|
        binding.snapshot()
    else
        return fail(wire.STATUS_INVALID_STATE, "Skill Catalog is not bound", out_error);
    const spec = parseSkillPolicy(scratch.allocator(), policy, target_snapshot) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    self.updateSkillsAdmitted(
        runtime,
        optional_catalog,
        spec,
    ) catch |err| return failError(sessionMutationStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn sessionUpdatePermissionRules(
    handle: ?*wire.SessionHandle,
    rules_ptr: ?*const wire.PermissionRuleSetV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (self.tryBeginMutation(.session_control_update_permission_rules)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    const rules = rules_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "permission rules are required", out_error);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const input = parsePermissionRuleSet(scratch.allocator(), rules) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    if (self.teamwork.holdsSession())
        return fail(wire.STATUS_BUSY, "a teamwork proposal or run still uses the Session's permission rules", out_error);
    self.updatePermissionRulesAdmitted(input) catch |err|
        return failError(sessionMutationStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn sessionUpdatePermissionMode(
    handle: ?*wire.SessionHandle,
    permission_mode_code: u32,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const mode = permissionMode(permission_mode_code) orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "unknown permission mode", out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    if (self.refusedByHold(.session_control_update_permission_mode)) |refused| return failRefused(refused, out_error);
    if (self.updatePermissionModeDuringRun(mode)) |_| {
        return wire.STATUS_OK;
    } else |err| switch (err) {
        error.PermissionModeDisabled => return failError(sessionMutationStatus(err), err, out_error),
        error.NotRunning => {},
    }
    if (self.tryBeginMutation(.session_control_update_permission_mode)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    self.updatePermissionModeAdmitted(mode) catch |err|
        return failError(sessionMutationStatus(err), err, out_error);
    if (self.facade_poisoned.load(.acquire)) return self.failOnRecordedCallbackFailure(out_error);
    return wire.STATUS_OK;
}

/// The public status of each rewind refusal. Exhaustive over
/// `AbiSession.RewindError`, so a new refusal cannot reach the Host as a
/// generic code.
fn rewindStatus(err: AbiSession.RewindError) u32 {
    return switch (err) {
        error.PositionOutOfRange => wire.STATUS_MESSAGE_POSITION_OUT_OF_RANGE,
        error.NotUserMessage => wire.STATUS_NOT_USER_MESSAGE,
        error.PositionCompacted => wire.STATUS_MESSAGE_POSITION_COMPACTED,
        error.SessionBusy => wire.STATUS_BUSY,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
    };
}

/// Revision 27 (#441). `position` is the 1-based count over the full history
/// (compacted messages included), the numbering of `describe`'s
/// `conversation.message_count`.
fn sessionRewindToUserMessage(
    handle: ?*wire.SessionHandle,
    position: u64,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (self.tryBeginMutation(.session_control_rewind_to_user_message)) |refused| return failRefused(refused, out_error);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    if (position == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "message position counts from 1", out_error);
    // u64 and usize are the same width on the required 64-bit ABI.
    const message_position = core.conversation.MessagePosition.fromOrdinal(@intCast(position)) catch
        unreachable;
    self.rewindToUserMessageAdmitted(message_position) catch |err|
        return failError(rewindStatus(err), err, out_error);
    _ = self.persistTranscript();
    return wire.STATUS_OK;
}

fn sessionUpdateMcp(
    handle: ?*wire.SessionHandle,
    selection_ptr: ?*const wire.McpSelectionV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const selection = selection_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "MCP selection is required", out_error);
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var metadata: u64 = 0;
    const selectors = parseMcpSelection(
        scratch.allocator(),
        selection,
        &metadata,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    self.updateMcpSelection(selectors, .fresh) catch |err|
        return failError(switch (err) {
            error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
            error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
            error.CheckpointBudgetRequired => wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
            error.NotRefreshed => wire.STATUS_MCP_NOT_REFRESHED,
            error.InvalidSelection, error.InvalidMcpBinding => wire.STATUS_INVALID_MCP_SELECTION,
            error.SessionBusy, error.SessionSyncing => wire.STATUS_BUSY,
            error.SessionYielding => wire.STATUS_SESSION_HANDOFF_IN_PROGRESS,
            error.InvalidSessionState => wire.STATUS_INVALID_STATE,
            else => wire.STATUS_CORE_ERROR,
        }, err, out_error);
    return wire.STATUS_OK;
}

/// The core failure in the public protocol's vocabulary. The tag switches make
/// a new core category a compile error here, not a silent wire value.
fn publicModelError(run_id: u64, detail: core.api_model_error.Detail.View) public_protocol.ModelError {
    return .{
        .run_id = run_id,
        .category = switch (detail.category) {
            inline else => |tag| @field(public_protocol.ModelErrorCategory, @tagName(tag)),
        },
        .code = detail.code,
        .type = detail.type,
        .message = detail.message,
        .http_status = detail.http_status,
        .request_id = detail.request_id,
        .retry = switch (detail.retry) {
            inline else => |tag| @field(public_protocol.ModelErrorRetry, @tagName(tag)),
        },
        .retry_after_ms = detail.retry_after_ms,
        .attempts = detail.attempts,
        .truncated = detail.truncated,
    };
}

/// Whether this Run's public stop reason is STOP_API_ERROR. A budget outcome
/// outranks the loop's stop, exactly as the result's stop code does below.
fn stopsOnModelFailure(self: *const AbiSession, reason: core.agent_loop.StopReason) bool {
    return switch (self.budget_state.last_outcome) {
        .budget_exhausted, .resource_limit => false,
        .none, .budget_required => reason == .api_error or reason == .max_tokens_exhausted,
    };
}

fn sessionRunInput(
    handle: ?*wire.SessionHandle,
    run_id: u64,
    input_ptr: ?*const wire.RunInputV1,
    options_ptr: ?*const wire.RunOptionsV1,
    out_result: ?*wire.RunResultV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    return sessionRunInputImpl(.session_run_input, handle, run_id, input_ptr, options_ptr, null, out_result, out_error);
}

fn sessionRunInputConstrained(handle: ?*wire.SessionHandle, run_id: u64, input_ptr: ?*const wire.RunInputV1, options_ptr: ?*const wire.RunOptionsV1, constraints_ptr: ?*const wire.RunConstraintsV1, out_result: ?*wire.RunResultV1, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    return sessionRunInputImpl(.session_run_input_constrained, handle, run_id, input_ptr, options_ptr, constraints_ptr, out_result, out_error);
}

fn sessionRunInputImpl(
    operation: session_hold.Operation,
    handle: ?*wire.SessionHandle,
    run_id: u64,
    input_ptr: ?*const wire.RunInputV1,
    options_ptr: ?*const wire.RunOptionsV1,
    constraints_ptr: ?*const wire.RunConstraintsV1,
    out_result: ?*wire.RunResultV1,
    out_error: ?*wire.OwnedBytesV1,
) u32 {
    // Defensive hygiene only. ABI v1 defines RunResult fields only on OK.
    if (out_result) |out| out.* = std.mem.zeroes(wire.RunResultV1);
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.tryBeginRun(operation)) |refused| return failRefused(refused, out_error);
    self.core_session.last_model_error = null;
    self.pending_permission = null;
    self.clearStagedPermission();
    // This defer is the facade completion linearization point. Everything that
    // reads AbiSession or publishes RunResult/diagnostics happens before it;
    // after it releases the gate, sessionDestroy may immediately free `self`.
    defer {
        self.pending_permission = null;
        self.clearStagedPermission();
        self.finishRun();
    }
    // Input reconciliation (#270) is defined on every return, OK or not, so a
    // Host can tell which submitted inputs reached the Conversation even after
    // a poisoning failure. Declared after the gate defer, so it runs before
    // the gate is released. Zero when this call admitted no Run — including a
    // call that reuses the last admitted id and is refused before admission,
    // which must not report that earlier Run's counts. The gate is held, so no
    // other call can admit a Run in between.
    const admitted_before = self.core_session.lastAdmittedRunId();
    var autotitle_stop_reason: ?core.agent_loop.StopReason = null;
    var autotitle_cleared = false;
    defer {
        const admitted_here = admitted_before != run_id and self.core_session.lastAdmittedRunId() == run_id;
        if (admitted_here) {
            const persist_outcome = self.persistTranscript();
            if (out_result) |out| {
                out.transcript_outcome_code = transcriptOutcomeCode(persist_outcome);
                out.transcript_error_code = transcriptErrorCode(persist_outcome);
            }
            if (self.auto_title_enabled) {
                if (autotitle_stop_reason) |sr| {
                    if (sr == .end_turn and autotitle_cleared and !self.facade_poisoned.load(.acquire)) {
                        _ = self.auto_title.maybeStartAfterRun(
                            self.core_session,
                            if (self.transcript_writer) |*w| w else null,
                            sr,
                            .{ .resolved_enabled = true },
                        );
                    }
                }
            }
        }
        if (out_result) |out| writeInputReconciliation(self, run_id, admitted_here, out);
    }
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    if ((self.callbacks.flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) {
        self.deliverPendingTitleUpdate() catch |err| {
            if (err == error.OutOfMemory) self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            if (err == error.CallbackFailed) self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            self.facade_poisoned.store(true, .release);
            return self.failOnRecordedCallbackFailure(out_error);
        };
    }
    self.syncMetaskCatalog(false);
    const input = input_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "RunInputV1 is required", out_error);
    const options = options_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "run options are required", out_error);
    const out = out_result orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result is required", out_error);
    if (run_id == 0 or input.struct_size != @sizeOf(wire.RunInputV1) or
        !allZero(input.reserved) or options.struct_size != @sizeOf(wire.RunOptionsV1) or
        options.max_turns == 0 or options.reserved0 != 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid run id, RunInputV1, or RunOptionsV1", out_error);
    if (options.max_turns > wire.MAX_TURNS_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "max_turns exceeds AgentCore ABI v1 limit", out_error);
    // Revision 28 (#452): bounded, and refused before anything is admitted.
    if (options.stream_retry_budget > wire.MAX_STREAM_RETRY_BUDGET_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "stream_retry_budget exceeds AgentCore ABI v1 limit", out_error);
    const stream_retry_budget: u8 = @intCast(options.stream_retry_budget);
    if (input.kind_code == wire.RUN_INPUT_CONTINUE_HISTORY and
        (!canonicalEmpty(input.text) or !canonicalEmpty(input.skill_id) or
            !canonicalEmpty(input.catalog_revision) or !canonicalEmpty(input.arguments_json) or
            input.parts != null or input.part_count != 0 or
            options.context_blocks != null or options.context_block_count != 0))
        return fail(wire.STATUS_INVALID_ARGUMENT, "ContinueHistory has no input or context blocks", out_error);
    var constraints: ?*run_constraints.Owned = null;
    defer if (constraints) |owned| owned.release();
    if (constraints_ptr) |descriptor| {
        var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
        constraints = run_constraints.Owned.create(descriptor, self.core_session.runPolicy(), self.core_session.run_journal_root.len != 0, self.core_session.run_control.project_rules == .enforced, .{ .session_id = self.core_session.session_id, .run_id = run_id }, self.handle(), self, AbiSession.constraintFailed, &failure) catch return fail(failure.status, failure.message, out_error);
    }
    self.active_constraints = constraints;
    defer self.active_constraints = null;
    // Host context blocks become one <system-reminder> text part leading the
    // Run's user record: conversation content, so later requests keep it in
    // their cached prefix and checkpoints keep it byte for byte.
    var context_scratch = std.heap.ArenaAllocator.init(allocator);
    defer context_scratch.deinit();
    const context_blocks = parseContextBlocks(
        context_scratch.allocator(),
        options.context_blocks,
        options.context_block_count,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    if (core.context_blocks.validate(context_blocks, .{})) |diagnostic| {
        var buf: [256]u8 = undefined;
        return fail(
            wire.STATUS_INVALID_ARGUMENT,
            std.fmt.bufPrint(&buf, "{f}", .{diagnostic}) catch "invalid context block",
            out_error,
        );
    }
    // Revision 22 (#276): today's date and time zone lead the Run's context
    // unless the Host turned that off or said it itself.
    const time_block = timeContextBlock(
        context_scratch.allocator(),
        options,
        context_blocks,
        core.time_context.currentUnixSeconds(),
        self.core_session.runPolicy().session_start_date,
    ) catch |err| return failError(inputErrorStatus(err), err, out_error);
    const run_blocks: []const core.context_blocks.Block = if (time_block) |block| blk: {
        const all = context_scratch.allocator().alloc(core.context_blocks.Block, context_blocks.len + 1) catch
            return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
        all[0] = block;
        @memcpy(all[1..], context_blocks);
        break :blk all;
    } else context_blocks;
    const context_reminder = core.context_blocks.render(context_scratch.allocator(), run_blocks) catch
        return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    self.pruneMovedMcpGrants() catch |err|
        return failError(switch (err) {
            error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
            error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
            error.InvalidSessionState => wire.STATUS_INVALID_STATE,
            else => wire.STATUS_CORE_ERROR,
        }, err, out_error);
    const execution: SkillExecution = switch (input.kind_code) {
        wire.RUN_INPUT_CONTINUE_HISTORY => self.runRootWithBoundSkills(
            &runtime.materializations,
            run_id,
            .continue_history,
            options.max_turns,
            stream_retry_budget,
        ) catch |err| {
            if (err == error.CheckpointBudgetRequired) writeRunBudgetFields(self, out);
            return self.reconcileRunFailure(
                self.core_session.session_id,
                run_id,
                runErrorStatus(self, err),
                err,
                self.core_session.isPoisoned(),
                out_error,
            );
        },
        wire.RUN_INPUT_TEXT, wire.RUN_INPUT_GOAL_CONTINUATION => text_run: {
            if (!canonicalEmpty(input.skill_id) or !canonicalEmpty(input.catalog_revision) or
                !canonicalEmpty(input.arguments_json))
                return fail(wire.STATUS_INVALID_ARGUMENT, "TextInput Skill fields must be canonical empty", out_error);
            if (input.parts != null or input.part_count != 0)
                return fail(wire.STATUS_INVALID_ARGUMENT, "TextInput parts must be null with zero count", out_error);
            const prompt = if (input.kind_code == wire.RUN_INPUT_TEXT) prompt: {
                var has_image = false;
                var parse_detail: ?[]const u8 = null;
                const parts = parseUserInputParts(context_scratch.allocator(), input, &has_image, &parse_detail) catch |err|
                    return failInputError(err, parse_detail, out_error);
                break :prompt parts[0].text;
            } else prompt: {
                // Revision 23 (#277): the runtime writes the input from the
                // Session's goal, which only this admitted call can change now.
                if (!canonicalEmpty(input.text))
                    return fail(wire.STATUS_INVALID_ARGUMENT, "GoalContinuation text must be canonical empty", out_error);
                const goal = self.core_session.currentGoal() orelse
                    return failError(wire.STATUS_GOAL_CONFLICT, error.NoGoal, out_error);
                if (goal.status != .active)
                    return failError(wire.STATUS_GOAL_CONFLICT, error.GoalNotActive, out_error);
                break :prompt core.goal.continuationPrompt(context_scratch.allocator(), goal) catch
                    return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
            };
            const context_parts = [_]core.message.UserContentPart{
                .{ .text = context_reminder orelse "" },
                .{ .text = prompt },
            };
            const text_execution = (if (context_reminder == null)
                self.runTextWithBoundSkills(
                    &runtime.materializations,
                    run_id,
                    prompt,
                    options.max_turns,
                    stream_retry_budget,
                )
            else
                self.runMultimodalWithBoundSkills(
                    &runtime.materializations,
                    run_id,
                    if (prompt.len == 0) context_parts[0..1] else &context_parts,
                    options.max_turns,
                    stream_retry_budget,
                )) catch |err| {
                if (err == error.CheckpointBudgetRequired)
                    writeRunBudgetFields(self, out);
                return self.reconcileRunFailure(
                    self.core_session.session_id,
                    run_id,
                    runErrorStatus(self, err),
                    err,
                    self.core_session.isPoisoned(),
                    out_error,
                );
            };
            break :text_run text_execution;
        },
        wire.RUN_INPUT_SKILL => skill_run: {
            if (!canonicalEmpty(input.text))
                return fail(wire.STATUS_INVALID_ARGUMENT, "SkillInvocation text must be canonical empty", out_error);
            if (input.parts != null or input.part_count != 0)
                return fail(wire.STATUS_INVALID_ARGUMENT, "SkillInvocation parts must be null with zero count", out_error);
            if (input.skill_id.len > 64 or input.catalog_revision.len > 64)
                return fail(wire.STATUS_INVALID_ARGUMENT, "Skill identity exceeds its canonical length", out_error);
            if (input.arguments_json.len > wire.MAX_SKILL_ARGUMENT_JSON_BYTES_V1)
                return fail(wire.STATUS_RESOURCE_LIMIT, "Skill arguments exceed AgentCore ABI v1 limit", out_error);
            if (input.arguments_json.len == 0 and input.arguments_json.ptr != null)
                return fail(wire.STATUS_INVALID_SKILL_ARGUMENTS, "empty Skill arguments must be canonical", out_error);
            const skill_id = text(input.skill_id) catch |err|
                return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
            const revision = text(input.catalog_revision) catch |err|
                return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
            const arguments = text(input.arguments_json) catch |err|
                return failError(wire.STATUS_INVALID_SKILL_ARGUMENTS, err, out_error);
            if (skill_id.len == 0 or revision.len == 0)
                return fail(wire.STATUS_INVALID_ARGUMENT, "Skill id and catalog revision are required", out_error);
            break :skill_run self.runSkill(
                &runtime.materializations,
                run_id,
                revision,
                skill_id,
                arguments,
                options.max_turns,
                stream_retry_budget,
                context_reminder,
            ) catch |err| {
                if (err == error.CheckpointBudgetRequired)
                    writeRunBudgetFields(self, out);
                return self.reconcileRunFailure(
                    self.core_session.session_id,
                    run_id,
                    skillRunErrorStatus(self, err),
                    err,
                    self.core_session.isPoisoned(),
                    out_error,
                );
            };
        },
        wire.RUN_INPUT_MULTIMODAL => multimodal_run: {
            if (!canonicalEmpty(input.text) or !canonicalEmpty(input.skill_id) or
                !canonicalEmpty(input.catalog_revision) or !canonicalEmpty(input.arguments_json))
                return fail(wire.STATUS_INVALID_ARGUMENT, "MultimodalInput text and Skill fields must be canonical empty", out_error);
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            var has_image = false;
            var parse_detail: ?[]const u8 = null;
            const parts = parseUserInputParts(scratch.allocator(), input, &has_image, &parse_detail) catch |err|
                return failInputError(err, parse_detail, out_error);
            const record_parts = if (context_reminder) |reminder| with_context: {
                const all = scratch.allocator().alloc(core.message.UserContentPart, parts.len + 1) catch
                    return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
                all[0] = .{ .text = reminder };
                @memcpy(all[1..], parts);
                break :with_context all;
            } else parts;
            // Capability preflight (single truth: the profile `Dialect.profileFor`
            // returns, with the Host's declarations applied). Rejection happens
            // before admission and before any Provider request, so the Run ID stays
            // reusable and Conversation is untouched. An unknown capability is its
            // own status: a declaration fixes it, another model is not required.
            const image_status = preflightImageInput(self, has_image, out_error);
            if (image_status != wire.STATUS_OK) return image_status;
            const multimodal_execution = self.runMultimodalWithBoundSkills(
                &runtime.materializations,
                run_id,
                record_parts,
                options.max_turns,
                stream_retry_budget,
            ) catch |err| {
                if (err == error.CheckpointBudgetRequired)
                    writeRunBudgetFields(self, out);
                return self.reconcileRunFailure(
                    self.core_session.session_id,
                    run_id,
                    runErrorStatus(self, err),
                    err,
                    self.core_session.isPoisoned(),
                    out_error,
                );
            };
            break :multimodal_run multimodal_execution;
        },
        else => return fail(wire.STATUS_INVALID_ARGUMENT, "unknown RunInputV1 kind", out_error),
    };
    // Budget-aware paths already recorded their stronger terminal kind. Keep
    // this fallback for any pre-budget internal fixture path.
    if (self.last_terminal_id != run_id)
        self.recordTerminal(.run, run_id);
    // The Run's terminal RunState is published from the returned execution —
    // the loop's run_done only reached `finalizing` — so it carries the final
    // stop reason, and Runs that never ran the loop (a Skill aborted during
    // activation, a synthetic completion from budget reconciliation) get their
    // only terminal here. A Host rejecting it is a callback failure.
    const result = switch (execution) {
        .aborted => {
            if (!self.emitTerminalRunStateIfOpen(self.core_session.session_id, run_id, .aborted))
                return self.failOnRecordedCallbackFailure(out_error);
            out.* = .{
                .struct_size = @sizeOf(wire.RunResultV1),
                .stop_reason_code = wire.STOP_ABORTED,
                .turns = 0,
                .tool_calls = 0,
                .checkpoint_outcome_code = 0,
                .result_flags = 0,
                .durable_usage_bytes = 0,
                .required_checkpoint_bytes = 0,
                .input_accepted_count = 0,
                .input_adopted_count = 0,
                .transcript_outcome_code = wire.TRANSCRIPT_OUTCOME_NONE,
                .transcript_error_code = wire.TRANSCRIPT_ERROR_NONE,
                .reserved = [_]u64{0} ** 2,
            };
            writeRunBudgetFields(self, out);
            invokeTestEpilogueHook(run_id);
            return wire.STATUS_OK;
        },
        .completed => |completed| completed,
    };
    defer if (result.suspend_info) |suspend_info| suspend_info.deinit();
    autotitle_stop_reason = result.stop_reason;
    if (self.auto_title_enabled and
        result.stop_reason == .end_turn and
        !self.facade_poisoned.load(.acquire) and
        !self.auto_title.isAttempted())
    {
        var config_auto_title: ?bool = null;
        if (self.core_session.workspace.state_root.len > 0) {
            const cfg = core.file_config.loadFromHome(allocator, self.core_session.workspace.state_root) catch core.file_config.FileConfig{};
            defer cfg.deinit(allocator);
            config_auto_title = cfg.auto_title;
        }
        const auto_title_will_run = core.session_autotitle.resolveEnabled(.{
            .persist_transcript = self.transcript_writer != null,
            .is_headless = false,
            .agent_depth = self.core_session.agent_depth,
            .is_teammate = self.core_session.isTeammateSession(),
            .tty_skip_model = core.file_config.isTtySkipModelEnv(),
            .explicit_override = self.core_session.auto_title_override,
            .env_override = core.file_config.autoTitleEnvOverride(),
            .config_auto_title = config_auto_title,
        });
        if (auto_title_will_run) {
            autotitle_cleared = true;
            if (self.transcript_writer) |*w| {
                if (!w.hasExistingTitle()) {
                    const profile_opt = self.core_session.selectAutoTitleProfileOwned(allocator) catch null;
                    if (profile_opt) |profile| {
                        profile.deinit(allocator);
                        if (constraints) |owned| {
                            if (owned.native().request_gate) |gate| {
                                if (!gate.allowsRequest(.{
                                    .max_input_tokens = core.session_autotitle.ESTIMATED_INPUT_TOKENS,
                                    .max_output_tokens = core.session_autotitle.ESTIMATED_OUTPUT_TOKENS,
                                })) {
                                    autotitle_cleared = false;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    invokeTestEpilogueHook(run_id);
    if (stopsOnModelFailure(self, result.stop_reason) and
        !self.emitModelError(self.core_session.session_id, run_id))
        return self.failOnRecordedCallbackFailure(out_error);
    if (!self.emitTerminalRunStateIfOpen(
        self.core_session.session_id,
        run_id,
        terminalPhaseForStopReason(result.stop_reason),
    )) return self.failOnRecordedCallbackFailure(out_error);
    if ((self.callbacks.flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS) != 0) {
        self.deliverPendingTitleUpdate() catch |err| {
            if (err == error.OutOfMemory) self.recordCallbackStatus(wire.STATUS_OUT_OF_MEMORY);
            if (err == error.CallbackFailed) self.recordCallbackStatus(wire.STATUS_CALLBACK_FAILED);
            self.facade_poisoned.store(true, .release);
            return self.failOnRecordedCallbackFailure(out_error);
        };
    }
    const stop_code = switch (self.budget_state.last_outcome) {
        .budget_exhausted => wire.STOP_CHECKPOINT_BUDGET_EXHAUSTED,
        .resource_limit => wire.STOP_CHECKPOINT_RESOURCE_LIMIT,
        .none, .budget_required => stopReason(self, result.stop_reason) catch
            return fail(wire.STATUS_INTERNAL_ERROR, "core returned a stop reason unsupported by AgentCore ABI v1", out_error),
    };
    out.* = .{
        .struct_size = @sizeOf(wire.RunResultV1),
        .stop_reason_code = stop_code,
        .turns = result.turns,
        .tool_calls = result.tool_calls,
        .checkpoint_outcome_code = 0,
        .result_flags = 0,
        .durable_usage_bytes = 0,
        .required_checkpoint_bytes = 0,
        .input_accepted_count = 0,
        .input_adopted_count = 0,
        .transcript_outcome_code = wire.TRANSCRIPT_OUTCOME_NONE,
        .transcript_error_code = wire.TRANSCRIPT_ERROR_NONE,
        .reserved = [_]u64{0} ** 2,
    };
    writeRunBudgetFields(self, out);
    return wire.STATUS_OK;
}

fn transcriptOutcomeCode(outcome: session_authority.TranscriptPersistOutcome) u32 {
    return switch (outcome) {
        .none => wire.TRANSCRIPT_OUTCOME_NONE,
        .written, .meta_failed => wire.TRANSCRIPT_OUTCOME_WRITTEN,
        .failed => wire.TRANSCRIPT_OUTCOME_FAILED,
    };
}

fn transcriptErrorCode(outcome: session_authority.TranscriptPersistOutcome) u32 {
    return switch (outcome.reason() orelse return wire.TRANSCRIPT_ERROR_NONE) {
        .permission_denied => wire.TRANSCRIPT_ERROR_PERMISSION_DENIED,
        .no_space => wire.TRANSCRIPT_ERROR_NO_SPACE,
        .path_not_found => wire.TRANSCRIPT_ERROR_PATH_NOT_FOUND,
        .path_too_long => wire.TRANSCRIPT_ERROR_PATH_TOO_LONG,
        .lock_busy => wire.TRANSCRIPT_ERROR_LOCK_BUSY,
        .out_of_memory => wire.TRANSCRIPT_ERROR_OUT_OF_MEMORY,
        .io_error => wire.TRANSCRIPT_ERROR_IO,
        .unsupported_format => wire.TRANSCRIPT_ERROR_UNSUPPORTED_FORMAT,
    };
}

fn writeInputReconciliation(self: *AbiSession, run_id: u64, admitted_here: bool, out: *wire.RunResultV1) void {
    const counts = (if (admitted_here) self.core_session.runInputReconciliation(run_id) else null) orelse
        core.run_input.Reconciliation{};
    out.input_accepted_count = counts.accepted;
    out.input_adopted_count = counts.adopted;
}

/// The terminal RunState phase for a Run's final stop reason. This is the only
/// such mapping: `observeRunState` no longer closes the projector on run_done.
fn terminalPhaseForStopReason(stop_reason: core.agent_loop.StopReason) public_protocol.RunStatePhase {
    return switch (stop_reason) {
        .aborted => .aborted,
        .end_turn, .max_turns => .completed,
        .tool_error, .api_error, .tool_loop, .stalled, .suspended, .backgrounded, .budget, .max_tokens_exhausted => .failed,
    };
}

fn writeRunBudgetFields(self: *const AbiSession, out: *wire.RunResultV1) void {
    const budget = self.budget_state.describe();
    out.struct_size = @sizeOf(wire.RunResultV1);
    out.checkpoint_outcome_code = switch (budget.last_outcome) {
        .none => wire.RUN_CHECKPOINT_NONE,
        .budget_required => wire.RUN_CHECKPOINT_BUDGET_REQUIRED,
        .budget_exhausted => wire.RUN_CHECKPOINT_BUDGET_EXHAUSTED,
        .resource_limit => wire.RUN_CHECKPOINT_RESOURCE_LIMIT,
    };
    out.result_flags = if (budget.compaction_recommended)
        wire.RUN_RESULT_COMPACTION_RECOMMENDED
    else
        0;
    out.durable_usage_bytes = budget.durable_usage_bytes;
    out.required_checkpoint_bytes = budget.required_bytes;
}

fn sessionAbort(handle: ?*wire.SessionHandle, run_id: u64, reason_code: u32, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.refusedByHold(.session_abort)) |refused| return failRefused(refused, out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    const reason: core.agent_session.AbortReason = switch (reason_code) {
        wire.ABORT_USER_REQUEST => .user_interrupt,
        wire.ABORT_TIMEOUT => .timeout,
        else => return fail(wire.STATUS_INVALID_ARGUMENT, "unknown abort reason", out_error),
    };
    if (run_id == 0) return fail(wire.STATUS_INVALID_ARGUMENT, "run_id must be nonzero", out_error);
    self.core_session.abort(run_id, reason) catch |err| return failError(switch (err) {
        error.StaleRun => wire.STATUS_STALE_RUN,
        error.AbortTooLate => wire.STATUS_TOO_LATE,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
        else => wire.STATUS_INTERNAL_ERROR,
    }, err, out_error);
    return wire.STATUS_OK;
}

/// Revision 20 (#270): queue more user text for the active Run. Like abort,
/// it bypasses the facade Run gate and never takes the callback mutex, so a
/// Host may call it from another thread or from inside the matching Run's
/// own callbacks. It changes nothing but the Run's input queue: a refusal
/// never ends, aborts or poisons the Run.
fn sessionSubmitInput(
    handle: ?*wire.SessionHandle,
    run_id: u64,
    input_ptr: ?*const wire.SubmittedInputV1,
    out_receipt: ?*wire.InputReceiptV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_receipt) |out| out.* = std.mem.zeroes(wire.InputReceiptV1);
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.refusedByHold(.session_submit_input)) |refused| return failRefused(refused, out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    const input = input_ptr orelse return fail(wire.STATUS_INVALID_ARGUMENT, "SubmittedInputV1 is required", out_error);
    const out = out_receipt orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_receipt is required", out_error);
    if (run_id == 0 or input.struct_size != @sizeOf(wire.SubmittedInputV1) or input.reserved0 != 0 or
        !allZero(input.reserved) or input.input_id == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid run id, input id, or SubmittedInputV1", out_error);
    if (input.text.len > wire.MAX_SUBMITTED_INPUT_BYTES_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "input exceeds AgentCore ABI v1 limit", out_error);
    const body = text(input.text) catch |err| return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    const sequence = self.core_session.submitInput(run_id, input.input_id, body) catch |err| return failError(switch (err) {
        error.StaleRun => wire.STATUS_STALE_RUN,
        error.InputTooLate => wire.STATUS_TOO_LATE,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
        error.InvalidInput, error.DuplicateInputId => wire.STATUS_INVALID_ARGUMENT,
        error.InputLimitExceeded => wire.STATUS_RESOURCE_LIMIT,
        error.BudgetRequired => wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        // The Session maps these to the outcomes above; reaching here is a Core bug.
        error.InputClosed, error.InputNotAccepted => wire.STATUS_INTERNAL_ERROR,
    }, err, out_error);
    out.* = .{
        .struct_size = @sizeOf(wire.InputReceiptV1),
        .sequence = sequence,
        .reserved = [_]u64{0} ** 2,
    };
    return wire.STATUS_OK;
}

/// Revision 25 (#336): replace the Session's provider credential in place.
/// Like abort and submit_input it bypasses the facade call gate and never
/// takes the callback mutex, so a Host may call it from another thread or
/// from inside the matching Run's own callbacks, while idle, during a Run,
/// compaction or checkpoint export. It is never BUSY. A refusal keeps the
/// previous credential and never ends, aborts or poisons a Run; the
/// diagnostic names the rule, never the bytes.
fn sessionUpdateCredential(
    handle: ?*wire.SessionHandle,
    credential_view: wire.BytesViewV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.refusedByHold(.session_update_credential)) |refused| return failRefused(refused, out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    // The Core poisons a failed Run before the Run's thread sets the facade
    // flag; in that window the state must still outrank the candidate.
    self.core_session.checkCredentialUpdateState() catch
        return fail(wire.STATUS_INVALID_STATE, "Session is poisoned or being destroyed", out_error);
    if (credential_view.len > wire.MAX_CREDENTIAL_BYTES_V1)
        return fail(wire.STATUS_RESOURCE_LIMIT, "credential exceeds AgentCore ABI v1 limit", out_error);
    const candidate = borrowed(credential_view) catch |err|
        return failError(wire.STATUS_INVALID_ARGUMENT, err, out_error);
    _ = self.core_session.updateCredential(candidate) catch |err| return failError(switch (err) {
        error.EmptyCredential, error.InvalidCredentialByte => wire.STATUS_INVALID_ARGUMENT,
        error.CredentialTooLong => wire.STATUS_RESOURCE_LIMIT,
        error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
    }, err, out_error);
    self.metask_catalog_dirty.store(true, .release);
    if (self.tryBeginMutation(.session_update_credential) == null) {
        defer self.finishMutation();
        self.syncMetaskCatalog(true);
    }
    return wire.STATUS_OK;
}

comptime {
    // One limit, enforced where it is published and where the bytes are kept.
    std.debug.assert(wire.MAX_CREDENTIAL_BYTES_V1 == core.api_credential_cell.MAX_CREDENTIAL_BYTES);
}

comptime {
    // The Core queue's defaults are the published per-Run limits; a drift
    // would make the ABI enforce something other than what it documents.
    const defaults = core.run_input.Limits{};
    std.debug.assert(defaults.max_inputs == wire.MAX_SUBMITTED_INPUTS_V1);
    std.debug.assert(defaults.max_total_bytes == wire.MAX_SUBMITTED_INPUT_BYTES_V1);
}

/// `run_input.Admission` over one Run's budget controller (#270): inputs are
/// reserved at acceptance, committed at adoption, released at Run end.
const SubmittedInputBudget = struct {
    fn admission(controller: *session_budget.Controller) core.run_input.Admission {
        return .{ .ctx = controller, .reserveFn = reserve, .commitFn = commit, .releaseFn = release };
    }
    fn reserve(ctx: *anyopaque, input_text: []const u8) error{BudgetRequired}!u64 {
        const controller: *session_budget.Controller = @ptrCast(@alignCast(ctx));
        return controller.reserveSubmittedInput(input_text) catch error.BudgetRequired;
    }
    fn commit(ctx: *anyopaque, reserved: u64) void {
        const controller: *session_budget.Controller = @ptrCast(@alignCast(ctx));
        controller.commitSubmittedInput(reserved);
    }
    fn release(ctx: *anyopaque, reserved: u64) void {
        const controller: *session_budget.Controller = @ptrCast(@alignCast(ctx));
        controller.releaseSubmittedInput(reserved);
    }
};

fn sessionCompact(
    handle: ?*wire.SessionHandle,
    operation_id: u64,
    out_result: ?*wire.CompactResultV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result) |out| out.* = std.mem.zeroes(wire.CompactResultV1);
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.tryBeginCompact(.session_control_compact)) |refused| return failRefused(refused, out_error);
    defer self.finishCompact();
    var compact_persisted = false;
    const prev_terminal_kind = self.last_terminal_kind;
    const prev_terminal_id = self.last_terminal_id;
    defer if (!compact_persisted and
        !(prev_terminal_kind == .compact and prev_terminal_id == operation_id) and
        self.last_terminal_kind == .compact and self.last_terminal_id == operation_id)
    {
        const persist_outcome = self.persistTranscript();
        if (out_result) |out| {
            out.transcript_outcome_code = transcriptOutcomeCode(persist_outcome);
            out.transcript_error_code = transcriptErrorCode(persist_outcome);
        }
    };
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    const out = out_result orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_result is required", out_error);
    self.syncMetaskCatalog(false);
    var model_failure = core.api_model_error.Capture{};
    const report = report: {
        const scope = core.api_model_error.Scope.enter(&model_failure);
        defer scope.exit();
        break :report self.compactBudgeted(operation_id) catch |err|
            return failError(compactStatus(err), err, out_error);
    };
    const persist_outcome = self.persistTranscript();
    compact_persisted = true;
    const window_tokens = self.core_session.provider.provider().maxInputTokens();
    out.* = .{
        .struct_size = @sizeOf(wire.CompactResultV1),
        .outcome_code = switch (report.outcome) {
            .compacted => wire.COMPACT_COMPACTED,
            .no_change => wire.COMPACT_NO_CHANGE,
            .degraded => wire.COMPACT_DEGRADED,
            // A budget refusal of the replacement reports as the frozen v1
            // ABORTED code; the budget outcome carries the reason.
            .aborted, .budget, .refused, .summary_failed => wire.COMPACT_ABORTED,
        },
        .before_context_tokens = @intCast(report.before_tokens),
        .after_context_tokens = @intCast(report.after_tokens),
        .input_tokens = report.usage.input_tokens,
        .output_tokens = report.usage.output_tokens,
        .cache_read_input_tokens = report.usage.cache_read_input_tokens,
        .cache_creation_input_tokens = report.usage.cache_creation_input_tokens,
        .window_tokens = window_tokens,
        .manual_compact_threshold = core.conversation.manualCompactThreshold(window_tokens),
        .transcript_outcome_code = transcriptOutcomeCode(persist_outcome),
        .transcript_error_code = transcriptErrorCode(persist_outcome),
        .reserved = [_]u64{0} ** 1,
    };
    var diagnostic: [1536]u8 = undefined;
    const failure: ?core.compact_kernel.SummaryFailure = switch (report.outcome) {
        .compacted, .no_change, .degraded, .aborted => null,
        .summary_failed => report.summary_failure orelse .{ .request_failed = .empty },
        .budget, .refused => .budget,
    };
    if (failure) |cause| writeDiagnostic(allocator, compactFailureText(&diagnostic, cause, &model_failure), out_error);
    return wire.STATUS_OK;
}

fn compactFailureText(
    buf: []u8,
    failure: core.compact_kernel.SummaryFailure,
    model_failure: *const core.api_model_error.Capture,
) []const u8 {
    const unchanged = "the Conversation is unchanged";
    if (failure == .request_failed and failure.request_failed == .err and model_failure.has_failure) {
        const detail = model_failure.failure.view();
        if (detail.http_status) |http_status|
            return std.fmt.bufPrint(buf, "compact: the summary request failed with HTTP {d}: {s}; " ++ unchanged, .{ http_status, detail.message }) catch
                "compact: the summary request failed; " ++ unchanged;
        return std.fmt.bufPrint(buf, "compact: the summary request failed: {s}; " ++ unchanged, .{detail.message}) catch
            "compact: the summary request failed; " ++ unchanged;
    }
    return std.fmt.bufPrint(buf, "compact: {f}; " ++ unchanged, .{failure}) catch
        "compact: the summary could not be made; " ++ unchanged;
}

fn sessionAbortCompact(
    handle: ?*wire.SessionHandle,
    operation_id: u64,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (operation_id == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "operation_id must be nonzero", out_error);
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.refusedByHold(.session_control_abort_compact)) |refused| return failRefused(refused, out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    self.core_session.abortCompact(operation_id) catch |err|
        return failError(compactStatus(err), err, out_error);
    return wire.STATUS_OK;
}

fn sessionAbortShell(
    handle: ?*wire.SessionHandle,
    operation_id: u64,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (operation_id == 0)
        return fail(wire.STATUS_INVALID_ARGUMENT, "operation_id must be nonzero", out_error);
    const runtime = self.runtime orelse
        return fail(wire.STATUS_INVALID_STATE, "Session has no owning Runtime", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    if (self.refusedByHold(.session_abort_shell)) |refused| return failRefused(refused, out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    self.core_session.abortShell(operation_id) catch |err| return switch (err) {
        error.InvalidOperationId => fail(wire.STATUS_INVALID_ARGUMENT, "operation_id must be nonzero", out_error),
        error.AbortTooLate => fail(wire.STATUS_TOO_LATE, "the shell command with this operation_id has already returned", out_error),
        error.NotAdmitted => fail(wire.STATUS_INVALID_STATE, "no shell command with this operation_id has started", out_error),
        error.InvalidSessionState => fail(wire.STATUS_INVALID_STATE, "the session can no longer be used", out_error),
    };
    return wire.STATUS_OK;
}

fn sessionExportCheckpoint(
    handle: ?*wire.SessionHandle,
    config_ptr: ?*const wire.CheckpointExportConfigV1,
    out_result: ?*wire.CheckpointExportResultV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    return sessionExportWithMode(handle, config_ptr, out_result, out_error, .projected, null);
}

fn sessionExportState(handle: ?*wire.SessionHandle, config_ptr: ?*const wire.CheckpointExportConfigV1, out_result: ?*wire.CheckpointExportResultV1, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    return sessionExportWithMode(handle, config_ptr, out_result, out_error, .full, null);
}

const IncrementRequest = struct {
    parent: ?*const [32]u8,
    messages: session_checkpoint.Sink,
    reused: *u64,
};

fn sessionExportIncrement(handle: ?*wire.SessionHandle, config: ?*const wire.CheckpointExportConfigV1, messages: ?*const wire.CheckpointSinkV1, parent: ?*const [32]u8, reused_bytes: ?*u64, result: ?*wire.CheckpointExportResultV1, diagnostic: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    if (result) |out| out.* = std.mem.zeroes(wire.CheckpointExportResultV1);
    emptyError(diagnostic);
    const reused = reused_bytes orelse return fail(wire.STATUS_INVALID_ARGUMENT, "missing message offset", diagnostic);
    reused.* = 0;
    const descriptor = messages orelse return fail(wire.STATUS_INVALID_ARGUMENT, "missing message sink", diagnostic);
    if (descriptor.struct_size != @sizeOf(wire.CheckpointSinkV1) or descriptor.reserved0 != 0 or !allZero(descriptor.reserved) or descriptor.write == null)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid message sink", diagnostic);
    var sink = AbiCheckpointSink{ .descriptor = descriptor.* };
    return sessionExportWithMode(handle, config, result, diagnostic, .full, .{ .parent = parent, .messages = sink.interface(), .reused = reused });
}

fn sessionExportWithMode(handle: ?*wire.SessionHandle, config_ptr: ?*const wire.CheckpointExportConfigV1, out_result: ?*wire.CheckpointExportResultV1, out_error: ?*wire.OwnedBytesV1, mode: session_checkpoint.ConversationMode, increment: ?IncrementRequest) u32 {
    if (out_result) |out| out.* = std.mem.zeroes(wire.CheckpointExportResultV1);
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const config = config_ptr orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "checkpoint export config is required", out_error);
    const out = out_result orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "checkpoint export result is required", out_error);
    const limits_raw = config.limits orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "checkpoint limits are required", out_error);
    const sink_raw = config.sink orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "checkpoint sink is required", out_error);
    if (config.struct_size != @sizeOf(wire.CheckpointExportConfigV1) or
        config.reserved0 != 0 or !allZero(config.reserved) or
        sink_raw.struct_size != @sizeOf(wire.CheckpointSinkV1) or
        sink_raw.reserved0 != 0 or !allZero(sink_raw.reserved) or
        sink_raw.write == null)
        return fail(wire.STATUS_INVALID_ARGUMENT, "invalid checkpoint export or sink config", out_error);
    const limits = parseCheckpointLimits(limits_raw) catch |err|
        return failError(inputErrorStatus(err), err, out_error);
    var sink = AbiCheckpointSink{ .descriptor = sink_raw.* };
    const report = self.exportCheckpointWithMode(limits, sink.interface(), mode, increment) catch |err|
        return failError(switch (err) {
            error.OutOfMemory => wire.STATUS_OUT_OF_MEMORY,
            error.InvalidBudget => wire.STATUS_INVALID_ARGUMENT,
            error.ResourceLimit => wire.STATUS_RESOURCE_LIMIT,
            error.SinkFailed => wire.STATUS_CHECKPOINT_IO,
            error.SessionBusy, error.RuntimeBusy => wire.STATUS_BUSY,
            error.InvalidSessionState, error.RuntimeUnavailable => wire.STATUS_INVALID_STATE,
            else => wire.STATUS_CORE_ERROR,
        }, err, out_error);
    out.* = .{
        .struct_size = @sizeOf(wire.CheckpointExportResultV1),
        .reserved0 = 0,
        .checkpoint_generation = report.generation,
        .total_bytes = report.total_bytes,
        .chunk_count = report.chunk_count,
        .digest = report.digest,
        .reserved = [_]u64{0} ** 4,
    };
    return wire.STATUS_OK;
}

fn bufferRelease(buffer: ?*wire.OwnedBytesV1) callconv(.c) void {
    const out = buffer orelse return;
    const len = std.math.cast(usize, out.len) orelse {
        out.* = .{ .ptr = null, .len = 0 };
        return;
    };
    if (len != 0) if (out.ptr) |ptr| {
        std.crypto.secureZero(u8, ptr[0..len]);
        allocator.free(ptr[0..len]);
    };
    out.* = .{ .ptr = null, .len = 0 };
}

fn describeDirectories(
    _: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = @import("directories.zig").describe(request, &failure) catch return jsonFailed(failure, out, out_error);
    return ownedJson(out, encoded);
}

const runtime_api_v1 = wire.RuntimeApiV1{
    .struct_size = @sizeOf(wire.RuntimeApiV1),
    .reserved0 = 0,
    .create = runtimeCreate,
    .destroy = runtimeDestroy,
    .lock_process_spawn = process.localSpawnSerialLock,
    .unlock_process_spawn = process.localSpawnSerialUnlock,
    .describe_directories = describeDirectories,
};

const session_api_v1 = wire.SessionApiV1{
    .struct_size = @sizeOf(wire.SessionApiV1),
    .reserved0 = 0,
    .create = sessionCreate,
    .destroy = sessionDestroy,
    .run_input = sessionRunInput,
    .run_input_constrained = sessionRunInputConstrained,
    .abort = sessionAbort,
    .submit_input = sessionSubmitInput,
    .update_credential = sessionUpdateCredential,
    .run_shell = SessionJsonCall(sessionRunShell).run,
    .request_background = sessionRequestBackground,
    .abort_shell = sessionAbortShell,
};

const legacy_session_api_v1 = blk: {
    var value = session_api_v1;
    value.struct_size = @offsetOf(wire.SessionApiV1, "run_input_constrained");
    value.run_input_constrained = null;
    value.abort_shell = null;
    break :blk value;
};

const session_control_api_v1 = wire.SessionControlApiV1{
    .struct_size = @sizeOf(wire.SessionControlApiV1),
    .reserved0 = 0,
    .restore = sessionRestore,
    .describe = sessionDescribe,
    .set_model = sessionSetModel,
    .update_permission_rules = sessionUpdatePermissionRules,
    .compact = sessionCompact,
    .abort_compact = sessionAbortCompact,
    .export_checkpoint = sessionExportCheckpoint,
    .set_prompt_profile = sessionSetPromptProfile,
    .update_permission_mode = sessionUpdatePermissionMode,
    .rewind_to_user_message = sessionRewindToUserMessage,
    .set_run_policy = SessionJsonCall(sessionSetRunPolicy).run,
    .reload_hooks = SessionJsonCall(sessionReloadHooks).run,
    .set_reasoning_effort = SessionJsonCall(sessionSetReasoningEffort).run,
    .set_route = SessionJsonCall(sessionSetRoute).run,
    .set_additional_directories = SessionJsonCall(sessionSetAdditionalDirectories).run,
    .poll_events = sessionPollEvents,
    .append_input = sessionAppendInput,
    .initialize = sessionInitialize,
    .export_state = sessionExportState,
    .export_increment = sessionExportIncrement,
    .rollback_for_retry = SessionJsonCall(sessionRollbackForRetry).run,
    .rename_session = SessionJsonCall(sessionRename).run,
    .handoff = SessionJsonCall(sessionHandoff).run,
};

const legacy_session_control_api_v1 = blk: {
    var value = session_control_api_v1;
    value.struct_size = @offsetOf(wire.SessionControlApiV1, "initialize");
    value.initialize = null;
    value.export_state = null;
    value.rollback_for_retry = null;
    value.export_increment = null;
    value.rename_session = null;
    value.handoff = null;
    break :blk value;
};

const skill_api_v1 = wire.SkillApiV1{
    .struct_size = @sizeOf(wire.SkillApiV1),
    .reserved0 = 0,
    .resolve_catalog = runtimeQuerySkillCatalog,
    .release_catalog = skillCatalogRelease,
    .bind_policy = sessionUpdateSkills,
    .set_overrides = JsonCall(workspace_admin.setSkillOverrides).run,
};

const mcp_api_v1 = wire.McpApiV1{
    .struct_size = @sizeOf(wire.McpApiV1),
    .reserved0 = 0,
    .apply_configuration = runtimeApplyMcpConfiguration,
    .refresh = runtimeRefreshMcp,
    .describe = runtimeDescribeMcp,
    .update_selection = sessionUpdateMcp,
    .list_configuration = JsonCall(mcp_admin.listConfiguration).run,
    .edit_configuration = JsonCall(mcp_admin.editConfiguration).run,
    .begin_login = mcpBeginLogin,
    .poll_login = mcpPollLogin,
    .submit_login_input = mcpSubmitLoginInput,
    .cancel_login = mcpCancelLogin,
    .release_login = mcpReleaseLogin,
    .logout = JsonCall(mcp_admin.logout).run,
    .connect_configured = mcpConnectConfigured,
};

const goal_api_v1 = wire.GoalApiV1{
    .struct_size = @sizeOf(wire.GoalApiV1),
    .reserved0 = 0,
    .get = goalGet,
    .set = goalSet,
    .update = goalUpdate,
    .clear = goalClear,
};

fn teamDescribe(
    handle: ?*wire.SessionHandle,
    out_team_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_team_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const out = out_team_json orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_team_json is required", out_error);
    const encoded = self.readTeam() catch |err|
        return failError(sessionMutationStatus(err), err, out_error);
    out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
    return wire.STATUS_OK;
}

fn teamPoll(
    handle: ?*wire.SessionHandle,
    out_input_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_input_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = sessionFrom(handle orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    const out = out_input_json orelse
        return fail(wire.STATUS_INVALID_ARGUMENT, "out_input_json is required", out_error);
    const input = self.pollTeam() catch |err|
        return failError(sessionMutationStatus(err), err, out_error);
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    buf.writer.writeAll("{\"input\":") catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    if (input) |input_text| {
        defer allocator.free(input_text);
        core.util_json.writeJsonString(&buf.writer, input_text) catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    } else {
        buf.writer.writeAll("null") catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    }
    buf.writer.writeByte('}') catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    const encoded = buf.toOwnedSlice() catch return fail(wire.STATUS_OUT_OF_MEMORY, "out of memory", out_error);
    out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
    return wire.STATUS_OK;
}

const team_api_v1 = wire.TeamApiV1{
    .struct_size = @sizeOf(wire.TeamApiV1),
    .reserved0 = 0,
    .describe = teamDescribe,
    .poll = teamPoll,
    .deliver_message = SessionJsonCall(teamDeliverMessage).run,
    .read_inbox = SessionJsonCall(teamReadInbox).run,
    .take_spawn = SessionJsonCall(teamTakeSpawn).run,
};

fn failRefused(refused: session_hold.Refused, out_error: ?*wire.OwnedBytesV1) u32 {
    return fail(refused.status(), refused.message(), out_error);
}

fn sessionRefused(refused: session_hold.Refused, failure: *auth_login.Failure) auth_login.Error {
    return switch (refused) {
        .busy => sessionBusy(failure),
        .syncing, .yielding => auth_login.refuse(failure, refused.status(), refused.message()),
    };
}

fn sessionBusy(failure: *auth_login.Failure) auth_login.Error {
    return auth_login.refuse(failure, wire.STATUS_BUSY, "the session is running, compacting or being changed");
}

fn sessionUnusable(failure: *auth_login.Failure) auth_login.Error {
    return auth_login.refuse(failure, wire.STATUS_INVALID_STATE, "the session can no longer be used");
}

fn teamDeliverMessage(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.team_deliver_message)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return team_mail.deliver(if (self.core_session.swarm) |*sw| sw else null, request, failure);
}

fn teamReadInbox(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    _ = request;
    if (self.tryBeginCheckpoint(.team_read_inbox)) |refused| return sessionRefused(refused, failure);
    defer self.finishCheckpoint();
    return team_mail.readInbox(if (self.core_session.swarm) |*sw| sw else null, failure);
}

fn teamTakeSpawn(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    _ = request;
    if (self.tryBeginMutation(.team_take_spawn)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return team_mail.takeSpawn(if (self.core_session.swarm) |*sw| sw else null, failure);
}

fn sessionSetRunPolicy(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_control_set_run_policy)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    const servers = if (self.runtime) |runtime_owner| runtime_owner.configured_mcp.latest() else null;
    defer if (servers) |configured| configured.release();
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const policy = try run_controls.parsePolicy(scratch.allocator(), request, failure);
    if (policy.configured_mcp) {
        if (servers) |configured| {
            if (!std.mem.eql(u8, configured.workspace_root, self.core_session.workspace.root))
                return provider_config.reject(failure, wire.STATUS_INVALID_ARGUMENT, "configured MCP workspace differs from the Session workspace", "invalid_run_policy", &.{.{ .key = "problem", .value = "configured_mcp" }});
        }
        if (self.mcp_selection) |selection| if (selection.selectors.len != 0)
            return provider_config.reject(failure, wire.STATUS_INVALID_ARGUMENT, "configured MCP and catalog selection are mutually exclusive", "invalid_run_policy", &.{.{ .key = "problem", .value = "configured_mcp" }});
    }
    return run_controls.setRunPolicy(self.core_session, request, servers != null, failure);
}

fn sessionSetReasoningEffort(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_control_set_reasoning_effort)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return session_route.setReasoningEffort(self.core_session, request, failure);
}

fn sessionSetAdditionalDirectories(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_control_set_additional_directories)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return session_route.setAdditionalDirectories(self.core_session, request, failure);
}

fn sessionSetRoute(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_control_set_route)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    var wiping: session_route.WipingAllocator = undefined;
    var arena_state = session_route.initArena(&wiping, allocator);
    defer arena_state.deinit();
    const route = try session_route.parseRoute(arena_state.allocator(), request, failure);
    var code_text: [16]u8 = undefined;
    const kind = provider(route.provider_kind_code) orelse
        return provider_config.invalid(failure, "unknown_provider", &.{.{ .key = "provider", .value = std.fmt.bufPrint(&code_text, "{d}", .{route.provider_kind_code}) catch "" }});
    const protocol = coreOpenAiProtocol(kind, route.protocol_kind_code) orelse
        return provider_config.invalid(failure, "unknown_protocol", &.{.{ .key = "protocol", .value = std.fmt.bufPrint(&code_text, "{d}", .{route.protocol_kind_code}) catch "" }});
    if (route.model.len == 0 or route.api_key.len == 0)
        return provider_config.invalid(failure, "missing_route_field", &.{});
    const auth_scheme = if (route.auth_scheme) |scheme_text| session_route.parseAuthScheme(scheme_text) orelse
        return provider_config.invalid(failure, "invalid_auth_scheme", &.{.{ .key = "auth_scheme", .value = scheme_text }}) else null;
    if (route.model.len > wire.MAX_METADATA_STRING_BYTES_V1 or route.api_key.len > wire.MAX_CREDENTIAL_BYTES_V1)
        return auth_login.refuse(failure, wire.STATUS_RESOURCE_LIMIT, "the route exceeds an AgentCore ABI v1 limit");
    const base_url = if (route.base_url) |url| (if (url.len == 0) null else url) else null;
    if (base_url) |url| if (session_route.protocolMismatch(kind, protocol, url)) |mismatch|
        return session_route.refuseProtocolMismatch(failure, mismatch, url);
    const web_search = try session_route.webSearchBackend(route, kind, protocol, base_url, failure);
    const oauth_gateway = usesMetaskGateway(self.core_session.workspace.state_root, base_url);
    const projected = self.admitDurableReplacement(self.core_session.model.len, route.model.len) catch |err|
        return auth_login.refuse(failure, sessionMutationStatus(err), @errorName(err));
    try session_route.applyRoute(self.core_session, .{
        .provider_kind = kind,
        .openai_protocol = protocol,
        .auth_scheme = auth_scheme,
        .dialect = route.dialect orelse routeDialect(self.core_session.workspace.state_root, kind, base_url, route.api_key, oauth_gateway),
        .api_key = route.api_key,
        .model = route.model,
        .base_url = base_url,
        .token_renewal = metask_renewal.forRoute(base_url),
        .web_search = web_search,
    }, failure);
    self.core_session.metask_ledger = oauth_gateway;
    self.syncMetaskCatalog(true);
    self.commitDurableReplacement(projected);
    self.setTranscriptModel(route.model);
    return session_route.writeRoute(failure, route);
}

fn sessionReloadHooks(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    _ = request;
    if (self.tryBeginMutation(.session_control_reload_hooks)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    if (self.teamwork.holdsSession()) return auth_login.refuse(failure, wire.STATUS_BUSY, "a teamwork proposal or run still uses the Session's hooks");
    return run_controls.reloadHooks(self.core_session, failure);
}

fn refuseTeamworkUnderProjectRules(self: *AbiSession, failure: *auth_login.Failure) auth_login.Error!void {
    if (self.core_session.run_control.project_rules != .enforced) return;
    var found = self.core_session.activeProjectRules(allocator) catch |err| switch (err) {
        error.OutOfMemory => return auth_login.outOfMemory(failure),
        else => return auth_login.refuse(failure, wire.STATUS_INVALID_STATE, @errorName(err)),
    };
    defer found.deinit(allocator);
    const message = switch (found) {
        .none => return,
        .found => |rules| std.fmt.allocPrint(allocator, core.project_rule_activation.teamwork_refused_format, .{rules.directory}),
        .unavailable => |path| std.fmt.allocPrint(allocator, core.project_rule_activation.lookup_unavailable_format, .{path}),
    } catch return auth_login.outOfMemory(failure);
    const refused = auth_login.refuse(failure, wire.STATUS_INVALID_STATE, message);
    failure.owned_message = message;
    return refused;
}

fn teamworkPrepare(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.teamwork_prepare)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    try refuseTeamworkUnderProjectRules(self, failure);
    self.syncMetaskCatalog(false);
    if (self.teamwork.observers == null and self.core_session.runtime.preview.teamwork and
        self.callbacks.flags & wire.CALLBACK_FLAG_EXTENDED_EVENTS != 0)
    {
        self.teamwork.observers = .{
            .interview = .{ .ctx = self, .publish = AbiSession.interviewProgress },
            .background = .{ .ctx = self, .publish = AbiSession.backgroundProgress },
        };
    }
    return teamwork_session.prepare(self.core_session, &self.teamwork, request, self.teamworkPermissionOverride(), failure);
}

fn teamworkInterview(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.teamwork_interview)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    try refuseTeamworkUnderProjectRules(self, failure);
    self.syncMetaskCatalog(false);
    return teamwork_session.interviewProposal(&self.teamwork, request, failure);
}

fn teamworkAbortInterview(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    self.call_mutex.lock();
    defer self.call_mutex.unlock();
    if (session_hold.refusal(self.hold, .teamwork_abort_interview)) |refused| return sessionRefused(refused, failure);
    if (self.call_state == .destroying or self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return teamwork_session.abortInterview(&self.teamwork, request, failure);
}

fn teamworkStart(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.teamwork_start)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    try refuseTeamworkUnderProjectRules(self, failure);
    self.syncMetaskCatalog(false);
    return teamwork_session.start(&self.teamwork, request, failure);
}

fn sessionRunShell(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_run_shell)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    self.beginActivity(.run);
    defer self.endActivity();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    var record = try run_controls.runShell(self.core_session, request, failure);
    defer record.deinit();
    const usage = self.measureDurableUsage() catch |err| {
        self.core_session.discardShellRecord(record.record) catch {};
        return switch (err) {
            error.ResourceLimit => shellOverBudget(failure),
            error.OutOfMemory => auth_login.outOfMemory(failure),
            else => auth_login.refuse(failure, wire.STATUS_INTERNAL_ERROR, "the session's durable size cannot be measured"),
        };
    };
    if (usage.total_bytes > self.budget_state.profile.hard_bytes) {
        self.core_session.discardShellRecord(record.record) catch {};
        return shellOverBudget(failure);
    }
    self.commitDurableReplacement(usage.total_bytes);
    _ = self.persistTranscript();
    return record.takeResult();
}

fn sessionRename(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    const runtime = self.runtime orelse return sessionUnusable(failure);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return auth_login.refuse(failure, catalogLifecycleStatus(err), @errorName(err));
    defer runtime_call.deinit();
    if (self.tryBeginMutation(.session_control_rename_session)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);

    const RenameReq = struct {
        custom_title: []const u8,
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try provider_config.parse(RenameReq, arena, request, failure);

    const writer = if (self.transcript_writer) |*w|
        w
    else
        return provider_config.reject(
            failure,
            wire.STATUS_INVALID_STATE,
            "the session has no persistent transcript",
            "session_not_persisted",
            &.{},
        );

    var outcome = self.auto_title.renameActive(writer, self.core_session.session_id, parsed.custom_title) catch |err| return switch (err) {
        error.InvalidCustomTitle, error.TitleTooLong => provider_config.reject(
            failure,
            wire.STATUS_INVALID_ARGUMENT,
            "custom_title must be valid UTF-8 within 256 bytes without control characters",
            "invalid_custom_title",
            &.{},
        ),
        error.UnsupportedTranscriptFormat => blk: {
            const info = core.transcript.readFormatInfo(writer.dir, arena) catch core.transcript.FormatInfo{ .format_version = core.transcript.FORMAT_VERSION + 1 };
            const owned_msg = core.transcript.formatUnsupportedDiagnostic(allocator, info) catch null;
            const msg = owned_msg orelse "saved session uses a newer format version than this build supports; upgrade before continuing";
            const fmt_ver = std.fmt.allocPrint(arena, "{d}", .{info.format_version}) catch "2";
            const max_ver = std.fmt.allocPrint(arena, "{d}", .{core.transcript.FORMAT_VERSION}) catch "1";
            const refused = provider_config.reject(
                failure,
                wire.STATUS_TRANSCRIPT_FORMAT_UNSUPPORTED,
                msg,
                "unsupported_transcript_format",
                &.{
                    .{ .key = "session_id", .value = self.core_session.session_id.asSlice() },
                    .{ .key = "format_version", .value = fmt_ver },
                    .{ .key = "max_supported_format_version", .value = max_ver },
                    .{ .key = "writer_product", .value = info.writer_product },
                    .{ .key = "kernel_version", .value = info.kernel_version },
                },
            );
            failure.owned_message = owned_msg;
            break :blk refused;
        },
        error.OutOfMemory => auth_login.outOfMemory(failure),
        else => provider_config.reject(
            failure,
            wire.STATUS_CORE_ERROR,
            "the active session cannot be renamed",
            "transcript_rename_failed",
            &.{.{ .key = "cause", .value = @errorName(err) }},
        ),
    };
    defer outcome.deinit(allocator);

    const display_label = self.computeLiveDisplayLabel(arena, outcome.display_label);
    var out = auth_login.Writer.init();
    defer out.deinit();
    out.raw("{\"session_id\":") catch return auth_login.outOfMemory(failure);
    out.string(self.core_session.session_id.asSlice()) catch return auth_login.outOfMemory(failure);
    out.raw(",\"title\":") catch return auth_login.outOfMemory(failure);
    out.string(outcome.title) catch return auth_login.outOfMemory(failure);
    out.raw(",\"custom_title\":") catch return auth_login.outOfMemory(failure);
    out.string(outcome.custom_title) catch return auth_login.outOfMemory(failure);
    out.raw(",\"auto_title\":") catch return auth_login.outOfMemory(failure);
    out.string(outcome.auto_title) catch return auth_login.outOfMemory(failure);
    out.raw(",\"title_source\":") catch return auth_login.outOfMemory(failure);
    out.string(@tagName(outcome.title_source)) catch return auth_login.outOfMemory(failure);
    out.raw(",\"display_label\":") catch return auth_login.outOfMemory(failure);
    out.string(display_label) catch return auth_login.outOfMemory(failure);
    out.raw("}") catch return auth_login.outOfMemory(failure);
    return out.finish() catch auth_login.outOfMemory(failure);
}

const HandoffCall = struct {
    action: enum { poll, decline, prepare_yield, abort_yield, confirm_synced },
    host_wakeups: ?u32 = null,
    request_id: ?[]const u8 = null,
    reason: ?enum { host_queue, host_busy } = null,
    content_id: ?[]const u8 = null,
};

fn sessionHandoff(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const call = try provider_config.parse(HandoffCall, scratch.allocator(), request, failure);
    const request_id = if (call.request_id) |id_text| core.session_handoff.RequestId.fromSlice(id_text) orelse
        return provider_config.invalid(failure, "invalid_request_id", &.{.{ .key = "request_id", .value = id_text }}) else null;
    const reason: core.session_handoff.RefusalReason = if (call.reason) |given| switch (given) {
        .host_queue => .host_queue,
        .host_busy => .host_busy,
    } else .host_busy;
    if (call.action == .confirm_synced) {
        const id_text = call.content_id orelse return provider_config.invalid(failure, "missing_content_id", &.{});
        const shown = core.content_id.ContentId.parse(id_text) orelse
            return provider_config.invalid(failure, "invalid_content_id", &.{.{ .key = "content_id", .value = id_text }});
        return confirmSynced(self, shown, failure);
    }
    const dir = if (self.transcript_writer) |*writer| writer.dir else return provider_config.reject(failure, wire.STATUS_INVALID_STATE, "the session has no persistent transcript", "session_not_persisted", &.{});
    return switch (call.action) {
        .poll => pollHandoff(self, dir, call.host_wakeups orelse 0, failure),
        .decline => blk: {
            if (self.refusedByHold(.session_control_handoff_decline)) |refused| break :blk sessionRefused(refused, failure);
            const declined = request_id orelse break :blk provider_config.invalid(failure, "missing_request_id", &.{});
            if (core.session_handoff.readRequest(dir)) |pending| if (pending.id.eql(declined)) core.session_handoff.refuse(dir, declined, reason);
            break :blk emptyResult(failure);
        },
        .prepare_yield => prepareYield(self, dir, request_id, failure),
        .abort_yield => abortYield(self, dir, reason, failure),
        .confirm_synced => unreachable,
    };
}

fn emptyResult(failure: *auth_login.Failure) auth_login.Error![]u8 {
    return allocator.dupe(u8, "{}") catch auth_login.outOfMemory(failure);
}

fn pollHandoff(self: *AbiSession, dir: []const u8, host_wakeups: u32, failure: *auth_login.Failure) auth_login.Error![]u8 {
    {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        if (self.call_state == .destroying) return sessionUnusable(failure);
        if (session_hold.refusal(self.hold, .session_control_handoff_poll)) |refused| return sessionRefused(refused, failure);
    }
    _ = self.publishPresence(.{ .session = self, .host_wakeups = host_wakeups, .answers_requests = true });
    const pending = core.session_handoff.readRequest(dir) orelse
        return allocator.dupe(u8, "{\"request\":null}") catch auth_login.outOfMemory(failure);
    var out = auth_login.Writer.init();
    defer out.deinit();
    writePendingRequest(&out, &pending) catch return auth_login.outOfMemory(failure);
    return out.finish() catch auth_login.outOfMemory(failure);
}

fn writePendingRequest(out: *auth_login.Writer, pending: *const core.session_handoff.Request) !void {
    try out.raw("{\"request\":{\"request_id\":");
    try out.string(pending.id.slice());
    try out.raw(",\"requester_product\":");
    try out.string(pending.product.slice());
    try out.raw(",\"requested_at_ms\":");
    try out.number(@as(i64, @intCast(@divFloor(pending.requested_wall_ns, std.time.ns_per_ms))));
    try out.raw("}}");
}

const NotReady = enum { run, compact, awaiting_user, background_job, share_copy_unsaved, retry_later, request_cancelled };

fn notReady(reason: NotReady, failure: *auth_login.Failure) auth_login.Error![]u8 {
    return std.fmt.allocPrint(allocator, "{{\"ready\":false,\"reason\":\"{s}\"}}", .{@tagName(reason)}) catch auth_login.outOfMemory(failure);
}

fn prepareYield(self: *AbiSession, dir: []const u8, request_id: ?core.session_handoff.RequestId, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (request_id) |asked| {
        const pending = core.session_handoff.readRequest(dir) orelse return notReady(.request_cancelled, failure);
        if (!pending.id.eql(asked)) return notReady(.request_cancelled, failure);
    }
    switch (self.publishPresence(.{ .session = self })) {
        .idle => {},
        .syncing => return notReady(.retry_later, failure),
        .yielding => return sessionRefused(.yielding, failure),
        .busy => |busy| switch (busy) {
            inline .run, .compact, .awaiting_user, .background_job => |reason| {
                if (request_id) |asked| core.session_handoff.refuse(dir, asked, @field(core.session_handoff.RefusalReason, @tagName(reason)));
                return notReady(@field(NotReady, @tagName(reason)), failure);
            },
            .migrating => return notReady(.retry_later, failure),
        },
    }
    {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        switch (self.hold) {
            .none => {},
            .syncing => return notReady(.retry_later, failure),
            .yielding => return sessionRefused(.yielding, failure),
        }
        switch (self.call_state) {
            .idle => {},
            .running => return notReady(.run, failure),
            .compacting => return notReady(.compact, failure),
            .mutating, .checkpointing => return notReady(.retry_later, failure),
            .destroying => return sessionUnusable(failure),
        }
        self.hold = .{ .yielding = request_id };
        self.call_state = .mutating;
    }
    defer self.finishMutation();
    self.auto_title.stopAndJoin();
    const obstacle: ?core.session_handoff.RefusalReason = if (self.hasBackgroundWork())
        .background_job
    else if (self.last_transcript_outcome.owesSave() and self.persistTranscript().owesSave())
        .share_copy_unsaved
    else
        null;
    if (obstacle) |reason| {
        self.setHold(.none);
        _ = self.publishPresence(.{ .session = self });
        if (request_id) |asked| core.session_handoff.refuse(dir, asked, reason);
        return notReady(if (reason == .background_job) .background_job else .share_copy_unsaved, failure);
    }
    _ = self.publishPresence(.{ .session = self });
    var id_buf: [core.content_id.MAX_TEXT_BYTES]u8 = undefined;
    const content = self.durableContentId() orelse .none;
    return std.fmt.allocPrint(allocator, "{{\"ready\":true,\"wakeups\":{d},\"content_id\":\"{s}\"}}", .{ self.presence.wakeupCount(), content.write(&id_buf) }) catch auth_login.outOfMemory(failure);
}

fn abortYield(self: *AbiSession, dir: []const u8, reason: core.session_handoff.RefusalReason, failure: *auth_login.Failure) auth_login.Error![]u8 {
    const given_up: ?core.session_handoff.RequestId = blk: {
        self.call_mutex.lock();
        defer self.call_mutex.unlock();
        if (session_hold.refusal(self.hold, .session_control_handoff_abort_yield)) |refused| return sessionRefused(refused, failure);
        const yielding = if (self.hold == .yielding) self.hold.yielding else return emptyResult(failure);
        if (self.call_state != .idle) return sessionBusy(failure);
        self.hold = .none;
        break :blk yielding;
    };
    if (given_up) |id| core.session_handoff.refuse(dir, id, reason);
    _ = self.publishPresence(.{ .session = self });
    return emptyResult(failure);
}

fn confirmSynced(self: *AbiSession, shown: core.content_id.ContentId, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_control_handoff_confirm_synced)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    const unconfirmed = switch (self.hold) {
        .syncing => |unconfirmed| unconfirmed,
        .none, .yielding => return provider_config.reject(failure, wire.STATUS_INVALID_STATE, "the session is not syncing", "not_syncing", &.{}),
    };
    var id_buf: [core.content_id.MAX_TEXT_BYTES]u8 = undefined;
    if (!shown.eql(unconfirmed.opened)) return std.fmt.allocPrint(
        allocator,
        "{{\"synced\":false,\"reason\":\"changed_elsewhere\",\"content_id\":\"{s}\"}}",
        .{unconfirmed.opened.write(&id_buf)},
    ) catch auth_login.outOfMemory(failure);
    self.writeOverdue(unconfirmed.overdue) catch |err| {
        self.setHold(.{ .syncing = .{ .opened = unconfirmed.opened, .overdue = .failed } });
        return provider_config.reject(failure, wire.STATUS_CHECKPOINT_IO, "the saved conversation could not be brought up to date; destroy the session and open it again", "transcript_unwritable", &.{.{ .key = "cause", .value = @errorName(err) }});
    };
    self.setHold(.none);
    _ = self.publishPresence(.{ .session = self });
    const content = self.durableContentId() orelse .none;
    return std.fmt.allocPrint(
        allocator,
        "{{\"synced\":true,\"wrote\":\"{s}\",\"content_id\":\"{s}\"}}",
        .{ @tagName(unconfirmed.overdue.wrote()), content.write(&id_buf) },
    ) catch auth_login.outOfMemory(failure);
}

fn sessionRollbackForRetry(self: *AbiSession, _: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.tryBeginMutation(.session_control_rollback_for_retry)) |refused| return sessionRefused(refused, failure);
    defer self.finishMutation();
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    self.core_session.rollbackForRetry() catch |err| return switch (err) {
        error.SessionBusy => sessionBusy(failure),
        error.InvalidSessionState => sessionUnusable(failure),
        error.NoUserMessage => provider_config.reject(failure, wire.STATUS_INVALID_STATE, "the history has no user message to retry", "no_user_message", &.{}),
    };
    const usage = self.measureDurableUsage() catch null;
    if (usage) |measured| if (measured.total_bytes <= self.budget_state.profile.hard_bytes)
        self.commitDurableReplacement(measured.total_bytes);
    _ = self.persistTranscript();
    var out = auth_login.Writer.init();
    defer out.deinit();
    out.raw("{\"message_count\":") catch return auth_login.outOfMemory(failure);
    out.number(self.core_session.conversation.len()) catch return auth_login.outOfMemory(failure);
    out.raw("}") catch return auth_login.outOfMemory(failure);
    return out.finish() catch auth_login.outOfMemory(failure);
}

fn shellOverBudget(failure: *auth_login.Failure) auth_login.Error {
    return auth_login.refuse(failure, wire.STATUS_CHECKPOINT_BUDGET_REQUIRED, "the shell output would exceed the session's durable budget; nothing was recorded");
}

fn sessionRequestBackground(handle: ?*wire.SessionHandle, run_id: u64, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
    if (self.refusedByHold(.session_request_background)) |refused| return failRefused(refused, out_error);
    if (self.facade_poisoned.load(.acquire))
        return fail(wire.STATUS_INVALID_STATE, self.poisonedBy(), out_error);
    if (run_id == 0) return fail(wire.STATUS_INVALID_ARGUMENT, "run_id must be nonzero", out_error);
    self.core_session.requestBackground(run_id) catch |err| return failError(switch (err) {
        error.StaleRun => wire.STATUS_STALE_RUN,
        error.AbortTooLate => wire.STATUS_TOO_LATE,
        error.InvalidSessionState => wire.STATUS_INVALID_STATE,
    }, err, out_error);
    return wire.STATUS_OK;
}

fn jobsList(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.refusedByHold(.jobs_list)) |refused| return sessionRefused(refused, failure);
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return jobs_admin.list(self.core_session, &self.teamwork, request, failure);
}

fn jobsListTasks(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.refusedByHold(.jobs_list_tasks)) |refused| return sessionRefused(refused, failure);
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return @import("task_ledger.zig").list(self.core_session, request, failure);
}

fn jobsDescribe(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.refusedByHold(.jobs_describe)) |refused| return sessionRefused(refused, failure);
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return jobs_admin.describe(self.core_session, request, failure);
}

fn jobsCancel(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.refusedByHold(.jobs_cancel)) |refused| return sessionRefused(refused, failure);
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return jobs_admin.cancel(self.core_session, request, failure);
}

fn jobsTakeDue(self: *AbiSession, request: []const u8, failure: *auth_login.Failure) auth_login.Error![]u8 {
    if (self.refusedByHold(.jobs_take_due)) |refused| return sessionRefused(refused, failure);
    if (self.facade_poisoned.load(.acquire)) return sessionUnusable(failure);
    return jobs_admin.takeDue(self.core_session, request, failure);
}

fn SessionJsonCall(comptime call: fn (*AbiSession, []const u8, *auth_login.Failure) auth_login.Error![]u8) type {
    return struct {
        fn run(
            handle: ?*wire.SessionHandle,
            request_json: wire.BytesViewV1,
            out_result_json: ?*wire.OwnedBytesV1,
            out_error: ?*wire.OwnedBytesV1,
        ) callconv(.c) u32 {
            if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
            emptyError(out_error);
            const self = sessionFrom(handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "session is required", out_error));
            const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
            const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
            var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
            const encoded = call(self, request, &failure) catch return jsonFailed(failure, out, out_error);
            return ownedJson(out, encoded);
        }
    };
}

fn SharingCall(comptime call: fn (*core.agent_session.AgentRuntime, *session_sharing.Outbox, []const u8, *auth_login.Failure) auth_login.Error![]u8) type {
    return struct {
        fn run(
            runtime_handle: ?*wire.RuntimeHandle,
            request_json: wire.BytesViewV1,
            out_result_json: ?*wire.OwnedBytesV1,
            out_error: ?*wire.OwnedBytesV1,
        ) callconv(.c) u32 {
            if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
            emptyError(out_error);
            const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
            const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
            var runtime_call = runtime.catalogs.enterCall() catch |err|
                return failError(catalogLifecycleStatus(err), err, out_error);
            defer runtime_call.deinit();
            const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
            var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
            const encoded = call(runtime.core_runtime, &runtime.handoffs, request, &failure) catch
                return jsonFailed(failure, out, out_error);
            return ownedJson(out, encoded);
        }
    };
}

fn CopyCall(comptime call: fn (*session_copies.ActiveCopies, []const u8, *auth_login.Failure) auth_login.Error![]u8) type {
    return struct {
        fn run(
            runtime_handle: ?*wire.RuntimeHandle,
            request_json: wire.BytesViewV1,
            out_result_json: ?*wire.OwnedBytesV1,
            out_error: ?*wire.OwnedBytesV1,
        ) callconv(.c) u32 {
            if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
            emptyError(out_error);
            const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
            const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
            var runtime_call = runtime.catalogs.enterCall() catch |err|
                return failError(catalogLifecycleStatus(err), err, out_error);
            defer runtime_call.deinit();
            const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
            var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
            const encoded = call(&runtime.copies, request, &failure) catch
                return jsonFailed(failure, out, out_error);
            return ownedJson(out, encoded);
        }
    };
}

fn transcriptDeleteSession(
    runtime_handle: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = transcript_admin.deleteSession(runtime.core_runtime, request, &failure) catch
        return jsonFailed(failure, out, out_error);
    return ownedJson(out, encoded);
}

fn transcriptRenameSession(
    runtime_handle: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = transcript_admin.renameSession(runtime.core_runtime, request, &failure) catch
        return jsonFailed(failure, out, out_error);
    return ownedJson(out, encoded);
}

fn transcriptSetArchived(
    runtime_handle: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const runtime = runtimeFrom(runtime_handle orelse return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error));
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    var runtime_call = runtime.catalogs.enterCall() catch |err|
        return failError(catalogLifecycleStatus(err), err, out_error);
    defer runtime_call.deinit();
    const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = transcript_admin.setArchived(runtime.core_runtime, request, &failure) catch
        return jsonFailed(failure, out, out_error);
    return ownedJson(out, encoded);
}

const transcript_api_v1 = wire.TranscriptApiV1{
    .struct_size = @sizeOf(wire.TranscriptApiV1),
    .reserved0 = 0,
    .list_sessions = JsonCall(transcript_admin.listSessions).run,
    .read_messages = JsonCall(transcript_admin.readMessages).run,
    .resolve_session_id = JsonCall(transcript_admin.resolveSessionId).run,
    .import_session = CopyCall(transcript_admin.importSession).run,
    .delete_session = transcriptDeleteSession,
    .export_session = JsonCall(transcript_admin.exportSession).run,
    .rename_session = transcriptRenameSession,
    .set_archived = transcriptSetArchived,
    .migrate_sessions = JsonCall(transcript_admin.migrateSessions).run,
    .session_occupancy = SharingCall(session_sharing.occupancy).run,
    .request_handoff = SharingCall(session_sharing.requestHandoff).run,
    .import_progress = CopyCall(session_copies.importProgress).run,
};

const jobs_api_v1 = wire.JobsApiV1{
    .struct_size = @sizeOf(wire.JobsApiV1),
    .reserved0 = 0,
    .list = SessionJsonCall(jobsList).run,
    .describe = SessionJsonCall(jobsDescribe).run,
    .cancel = SessionJsonCall(jobsCancel).run,
    .take_due = SessionJsonCall(jobsTakeDue).run,
    .list_tasks = SessionJsonCall(jobsListTasks).run,
    .stop_all = sessionStopBackground,
};

const teamwork_api_v1 = wire.TeamworkApiV1{
    .struct_size = @sizeOf(wire.TeamworkApiV1),
    .reserved0 = 0,
    .snapshot = JsonCall(teamwork_admin.snapshot).run,
    .prepare = SessionJsonCall(teamworkPrepare).run,
    .interview = SessionJsonCall(teamworkInterview).run,
    .start = SessionJsonCall(teamworkStart).run,
    .abort_interview = SessionJsonCall(teamworkAbortInterview).run,
};

const kg_api_v1 = wire.KgApiV1{
    .struct_size = @sizeOf(wire.KgApiV1),
    .reserved0 = 0,
    .status = JsonCall(kg_admin.status).run,
    .plan_view = JsonCall(kg_admin.planView).run,
    .sync = JsonCall(kg_admin.sync).run,
};

fn loginFrom(handle: *wire.LoginHandle) *auth_login.Login {
    return @ptrCast(@alignCast(handle));
}

fn authBytes(v: wire.BytesViewV1, limit: u64, name: []const u8, out_error: ?*wire.OwnedBytesV1) ?[]const u8 {
    if (v.len > limit) {
        _ = fail(wire.STATUS_INVALID_ARGUMENT, name, out_error);
        return null;
    }
    return text(v) catch {
        _ = fail(wire.STATUS_INVALID_ARGUMENT, name, out_error);
        return null;
    };
}

fn authFailed(failure: auth_login.Failure, out_error: ?*wire.OwnedBytesV1) u32 {
    return fail(failure.status, failure.message, out_error);
}

fn ownedJson(out: *wire.OwnedBytesV1, encoded: []u8) u32 {
    out.* = .{ .ptr = encoded.ptr, .len = encoded.len };
    return wire.STATUS_OK;
}

fn authStatus(
    runtime: ?*wire.RuntimeHandle,
    out_status_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_status_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
    const out = out_status_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_status_json is required", out_error);
    var failure: auth_login.Failure = undefined;
    const encoded = auth_login.status(&failure) catch return authFailed(failure, out_error);
    return ownedJson(out, encoded);
}

fn authBeginLogin(
    runtime: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_login: ?*?*wire.LoginHandle,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_login) |out| out.* = null;
    emptyError(out_error);
    if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
    const out = out_login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_login is required", out_error);
    const request = authBytes(request_json, wire.MAX_AUTH_REQUEST_BYTES_V1, "request_json must be UTF-8 JSON within MAX_AUTH_REQUEST_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = undefined;
    const login = auth_login.beginLogin(request, &failure) catch return authFailed(failure, out_error);
    out.* = @ptrCast(login);
    return wire.STATUS_OK;
}

fn authPollLogin(
    login: ?*wire.LoginHandle,
    out_state_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_state_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = loginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    const out = out_state_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_state_json is required", out_error);
    var failure: auth_login.Failure = undefined;
    const encoded = auth_login.pollLogin(self, &failure) catch return authFailed(failure, out_error);
    return ownedJson(out, encoded);
}

fn authSubmitLoginInput(
    login: ?*wire.LoginHandle,
    input: wire.BytesViewV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = loginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    const bytes = authBytes(input, wire.MAX_CREDENTIAL_BYTES_V1, "input must be UTF-8 within MAX_CREDENTIAL_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = undefined;
    auth_login.submitLoginInput(self, bytes, &failure) catch return authFailed(failure, out_error);
    return wire.STATUS_OK;
}

fn authCompleteLogin(
    login: ?*wire.LoginHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = loginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    const request = authBytes(request_json, wire.MAX_AUTH_REQUEST_BYTES_V1, "request_json must be UTF-8 JSON within MAX_AUTH_REQUEST_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = auth_login.completeLogin(self, request, &failure) catch {
        if (failure.result) |result| out.* = .{ .ptr = result.ptr, .len = result.len };
        return authFailed(failure, out_error);
    };
    return ownedJson(out, encoded);
}

fn authCancelLogin(login: ?*wire.LoginHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = loginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    auth_login.cancelLogin(self);
    return wire.STATUS_OK;
}

fn authReleaseLogin(login: ?*wire.LoginHandle) callconv(.c) void {
    auth_login.releaseLogin(loginFrom(login orelse return));
}

fn authLogout(
    runtime: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    const request = authBytes(request_json, wire.MAX_AUTH_REQUEST_BYTES_V1, "request_json must be UTF-8 JSON within MAX_AUTH_REQUEST_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = undefined;
    const encoded = auth_login.logout(request, &failure) catch return authFailed(failure, out_error);
    return ownedJson(out, encoded);
}

fn authImportTokenResponse(
    runtime: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    token_response: wire.BytesViewV1,
    out_result_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
    const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
    const request = authBytes(request_json, wire.MAX_AUTH_REQUEST_BYTES_V1, "request_json must be UTF-8 JSON within MAX_AUTH_REQUEST_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    const body = authBytes(token_response, wire.MAX_CREDENTIAL_BYTES_V1, "token_response must be UTF-8 within MAX_CREDENTIAL_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = auth_login.importTokenResponse(request, body, &failure) catch {
        if (failure.result) |result| out.* = .{ .ptr = result.ptr, .len = result.len };
        return authFailed(failure, out_error);
    };
    return ownedJson(out, encoded);
}

const auth_api_v1 = wire.AuthApiV1{
    .struct_size = @sizeOf(wire.AuthApiV1),
    .reserved0 = 0,
    .status = authStatus,
    .begin_login = authBeginLogin,
    .poll_login = authPollLogin,
    .submit_login_input = authSubmitLoginInput,
    .complete_login = authCompleteLogin,
    .cancel_login = authCancelLogin,
    .release_login = authReleaseLogin,
    .logout = authLogout,
    .import_token_response = authImportTokenResponse,
};

fn jsonFailed(failure: auth_login.Failure, out: *wire.OwnedBytesV1, out_error: ?*wire.OwnedBytesV1) u32 {
    defer if (failure.owned_message) |msg| allocator.free(msg);
    if (failure.result) |result| out.* = .{ .ptr = result.ptr, .len = result.len };
    return fail(failure.status, failure.message, out_error);
}

fn jsonRequest(v: wire.BytesViewV1, out_error: ?*wire.OwnedBytesV1) ?[]const u8 {
    return authBytes(v, wire.MAX_JSON_REQUEST_BYTES_V1, "request_json must be UTF-8 JSON within MAX_JSON_REQUEST_BYTES_V1", out_error);
}

fn providerKey(v: wire.BytesViewV1, out_error: ?*wire.OwnedBytesV1) ?[]const u8 {
    return authBytes(v, wire.MAX_CREDENTIAL_BYTES_V1, "api_key must be UTF-8 within MAX_CREDENTIAL_BYTES_V1", out_error);
}

fn providerList(
    runtime: ?*wire.RuntimeHandle,
    out_list_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_list_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
    const out = out_list_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_list_json is required", out_error);
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = provider_config.list(&failure) catch return jsonFailed(failure, out, out_error);
    return ownedJson(out, encoded);
}

fn JsonCall(comptime call: fn ([]const u8, *auth_login.Failure) auth_login.Error![]u8) type {
    return struct {
        fn run(
            runtime: ?*wire.RuntimeHandle,
            request_json: wire.BytesViewV1,
            out_result_json: ?*wire.OwnedBytesV1,
            out_error: ?*wire.OwnedBytesV1,
        ) callconv(.c) u32 {
            if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
            emptyError(out_error);
            if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
            const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
            const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
            var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
            const encoded = call(request, &failure) catch return jsonFailed(failure, out, out_error);
            return ownedJson(out, encoded);
        }
    };
}

fn JsonKeyedCall(comptime call: fn ([]const u8, []const u8, *auth_login.Failure) auth_login.Error![]u8) type {
    return struct {
        fn run(
            runtime: ?*wire.RuntimeHandle,
            request_json: wire.BytesViewV1,
            api_key: wire.BytesViewV1,
            out_result_json: ?*wire.OwnedBytesV1,
            out_error: ?*wire.OwnedBytesV1,
        ) callconv(.c) u32 {
            if (out_result_json) |out| out.* = .{ .ptr = null, .len = 0 };
            emptyError(out_error);
            if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
            const out = out_result_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_result_json is required", out_error);
            const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
            const key = providerKey(api_key, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
            var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
            const encoded = call(request, key, &failure) catch return jsonFailed(failure, out, out_error);
            return ownedJson(out, encoded);
        }
    };
}

const provider_api_v1 = wire.ProviderApiV1{
    .struct_size = @sizeOf(wire.ProviderApiV1),
    .reserved0 = 0,
    .list = providerList,
    .describe = JsonCall(provider_config.describe).run,
    .add_custom = JsonKeyedCall(provider_config.addCustom).run,
    .remove_custom = JsonCall(provider_config.removeCustom).run,
    .set_default = JsonCall(provider_config.setDefault).run,
    .probe = JsonKeyedCall(provider_config.probe).run,
};

fn mcpLoginFrom(handle: *wire.McpLoginHandle) *mcp_admin.McpLogin {
    return @ptrCast(@alignCast(handle));
}

fn mcpBeginLogin(
    runtime: ?*wire.RuntimeHandle,
    request_json: wire.BytesViewV1,
    out_login: ?*?*wire.McpLoginHandle,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_login) |out| out.* = null;
    emptyError(out_error);
    if (runtime == null) return fail(wire.STATUS_INVALID_ARGUMENT, "runtime is required", out_error);
    const out = out_login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_login is required", out_error);
    const request = jsonRequest(request_json, out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const login = mcp_admin.beginLogin(request, &failure) catch {
        if (failure.result) |result| allocator.free(result);
        return fail(failure.status, failure.message, out_error);
    };
    out.* = @ptrCast(login);
    return wire.STATUS_OK;
}

fn mcpPollLogin(
    login: ?*wire.McpLoginHandle,
    out_state_json: ?*wire.OwnedBytesV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    if (out_state_json) |out| out.* = .{ .ptr = null, .len = 0 };
    emptyError(out_error);
    const self = mcpLoginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    const out = out_state_json orelse return fail(wire.STATUS_INVALID_ARGUMENT, "out_state_json is required", out_error);
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const encoded = mcp_admin.pollLogin(self, &failure) catch return authFailed(failure, out_error);
    return ownedJson(out, encoded);
}

fn mcpSubmitLoginInput(
    login: ?*wire.McpLoginHandle,
    input: wire.BytesViewV1,
    out_error: ?*wire.OwnedBytesV1,
) callconv(.c) u32 {
    emptyError(out_error);
    const self = mcpLoginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    const bytes = authBytes(input, wire.MAX_CREDENTIAL_BYTES_V1, "input must be UTF-8 within MAX_CREDENTIAL_BYTES_V1", out_error) orelse return wire.STATUS_INVALID_ARGUMENT;
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    mcp_admin.submitLoginInput(self, bytes, &failure) catch return authFailed(failure, out_error);
    return wire.STATUS_OK;
}

fn mcpCancelLogin(login: ?*wire.McpLoginHandle, out_error: ?*wire.OwnedBytesV1) callconv(.c) u32 {
    emptyError(out_error);
    const self = mcpLoginFrom(login orelse return fail(wire.STATUS_INVALID_ARGUMENT, "login is required", out_error));
    mcp_admin.cancelLogin(self);
    return wire.STATUS_OK;
}

fn mcpReleaseLogin(login: ?*wire.McpLoginHandle) callconv(.c) void {
    mcp_admin.releaseLogin(mcpLoginFrom(login orelse return));
}

const models_api_v1 = wire.ModelsApiV1{
    .struct_size = @sizeOf(wire.ModelsApiV1),
    .reserved0 = 0,
    .list_offers = JsonCall(models_config.listOffers).run,
    .validate_selection = JsonCall(models_config.validateSelection).run,
    .resolve_selection = JsonCall(models_config.resolveSelection).run,
    .usage_quota = JsonCall(models_config.usageQuota).run,
};

const agents_api_v1 = wire.AgentsApiV1{
    .struct_size = @sizeOf(wire.AgentsApiV1),
    .reserved0 = 0,
    .list = JsonCall(workspace_admin.listAgents).run,
};

const api_v1 = wire.ApiV1{
    .struct_size = @sizeOf(wire.ApiV1),
    .abi_version = wire.ABI_VERSION_V1,
    .abi_revision = wire.ABI_REVISION,
    .reserved0 = 0,
    .buffer_release = bufferRelease,
    .runtime = &runtime_api_v1,
    .session = &session_api_v1,
    .session_control = &session_control_api_v1,
    .skill = &skill_api_v1,
    .mcp = &mcp_api_v1,
    .goal = &goal_api_v1,
    .team = &team_api_v1,
    .auth = &auth_api_v1,
    .provider = &provider_api_v1,
    .models = &models_api_v1,
    .agents = &agents_api_v1,
    .transcript = &transcript_api_v1,
    .jobs = &jobs_api_v1,
    .kg = &kg_api_v1,
    .teamwork = &teamwork_api_v1,
};

const legacy_api_v1 = blk: {
    var value = api_v1;
    value.session = &legacy_session_api_v1;
    value.session_control = &legacy_session_control_api_v1;
    break :blk value;
};

const agentcore_abi_options = @import("agentcore_abi_options");

pub fn metask_agentcore_get_api(requested_abi: u32) callconv(.c) ?*const anyopaque {
    return switch (requested_abi) {
        wire.ABI_VERSION_V1 => @ptrCast(&legacy_api_v1),
        wire.ABI_V1_EXTENSIONS => @ptrCast(&api_v1),
        else => null,
    };
}

comptime {
    if (agentcore_abi_options.export_entry) {
        @export(&metask_agentcore_get_api, .{ .name = "metask_agentcore_get_api", .linkage = .strong, .visibility = .default });
    } else {
        @export(&metask_agentcore_get_api, .{ .name = "metask_agentcore_get_api", .linkage = .strong, .visibility = .hidden });
    }
}

const TestCheckpointBuffer = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    read_offset: usize = 0,

    fn write(raw: *anyopaque, part: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        try self.bytes.appendSlice(self.allocator, part);
    }

    fn read(raw: *anyopaque, out: []u8) anyerror!usize {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.read_offset == self.bytes.items.len) return 0;
        const count = @min(out.len, self.bytes.items.len - self.read_offset);
        @memcpy(
            out[0..count],
            self.bytes.items[self.read_offset..][0..count],
        );
        self.read_offset += count;
        return count;
    }

    fn sink(self: *@This()) session_checkpoint.Sink {
        return .{ .ctx = self, .write_fn = write };
    }

    fn source(self: *@This()) session_checkpoint.Source {
        self.read_offset = 0;
        return .{ .ctx = self, .read_fn = read };
    }

    fn clear(self: *@This()) void {
        self.bytes.clearRetainingCapacity();
        self.read_offset = 0;
    }

    fn deinit(self: *@This()) void {
        self.bytes.deinit(self.allocator);
    }
};

const TestEventSink = struct {
    fn emit(
        _: *anyopaque,
        _: core.session_id.SessionId,
        _: u64,
        _: core.protocol.ui_event.CoreEvent,
    ) bool {
        return true;
    }

    fn sink(ctx: *u8) core.agent_session.EventSink {
        return .{ .ctx = ctx, .emit = emit };
    }
};

const CompactBudgetTestProvider = struct {
    allocator: std.mem.Allocator,
    payload_bytes: usize,
    calls: u32 = 0,
    stream: Stream = undefined,

    fn provider(self: *@This()) core.api_provider.Provider {
        return .{
            .ctx = self,
            .modelFn = model,
            .sendStreamFn = sendStream,
            .sendStreamRetryFn = sendStreamRetry,
            .sendFn = send,
            .maxTokensFn = maxTokens,
            .maxInputTokensFn = maxInputTokens,
            .reasoningEffortFn = reasoningEffort,
            .supportsFn = supports,
        };
    }

    fn model(_: *anyopaque) []const u8 {
        return "compact-budget-test";
    }

    fn sendStream(
        raw: *anyopaque,
        _: []const core.types.ApiMessage,
        _: ?[]const u8,
        _: ?[]const core.json.ToolDefinition,
        _: ?*const core.util_abort.AbortSignal,
        _: ?[]const u8,
        _: ?core.json.ToolChoice,
        _: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.stream = .{
            .allocator = self.allocator,
            .payload_bytes = self.payload_bytes,
            .request_id = core.util_log.genRequestId(),
        };
        return self.stream.handle();
    }

    fn sendStreamRetry(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        abort: ?*const core.util_abort.AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?core.json.ToolChoice,
        _: u32,
        _: u64,
        _: ?core.api_provider.RetryReporter,
        user_query: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        return sendStream(
            raw,
            messages,
            system,
            tools,
            abort,
            model_override,
            tool_choice,
            user_query,
        );
    }

    fn send(
        _: *anyopaque,
        _: []const core.types.ApiMessage,
        _: ?[]const u8,
        _: ?[]const core.json.ToolDefinition,
        _: ?[]const u8,
    ) anyerror!core.api_provider.ApiResponse {
        return error.Unused;
    }

    fn maxTokens(_: *anyopaque) u32 {
        return 1024;
    }

    fn maxInputTokens(_: *anyopaque) u32 {
        return 200_000;
    }

    fn reasoningEffort(_: *anyopaque) ?core.types.ReasoningEffort {
        return null;
    }

    fn supports(_: *anyopaque, _: core.api_provider.Capability) bool {
        return false;
    }

    const Stream = struct {
        allocator: std.mem.Allocator,
        payload_bytes: usize,
        request_id: core.util_log.RequestId,
        emitted: bool = false,

        fn handle(self: *@This()) core.api_provider.StreamHandle {
            return .{
                .ctx = self,
                .nextFn = next,
                .deinitFn = deinit,
                .stopReasonFn = Stream.stopReason,
                .requestIdFn = requestId,
            };
        }

        fn next(raw: *anyopaque) anyerror!?core.api_stream.StreamEvent {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.emitted) return null;
            self.emitted = true;
            const bytes = try self.allocator.alloc(u8, self.payload_bytes);
            @memset(bytes, 's');
            return .{ .text = bytes };
        }

        fn deinit(_: *anyopaque) void {}

        fn stopReason(_: *anyopaque) core.api_stream.StopReason {
            return .end_turn;
        }

        fn requestId(raw: *anyopaque) core.util_log.RequestId {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.request_id;
        }
    };
};

test "ABI discovery is versioned" {
    try std.testing.expect(metask_agentcore_get_api(0) == null);
    const raw = metask_agentcore_get_api(wire.ABI_VERSION_V1) orelse return error.MissingApi;
    const api: *const wire.ApiV1 = @ptrCast(@alignCast(raw));
    try std.testing.expectEqual(@as(u32, 38), api.abi_revision);
    try std.testing.expectEqual(@as(usize, 144), api.struct_size);
    try std.testing.expectEqual(@as(u32, 48), api.teamwork.?.struct_size);
    try std.testing.expectEqual(@as(u32, 48), api.team.?.struct_size);
    try std.testing.expect(api.team.?.read_inbox != null);
    try std.testing.expect(api.team.?.take_spawn != null);
    try std.testing.expectEqual(@as(u32, 104), api.transcript.?.struct_size);
    try std.testing.expect(api.transcript.?.delete_session != null);
    try std.testing.expect(api.transcript.?.export_session != null);
    try std.testing.expect(api.transcript.?.rename_session != null);
    try std.testing.expect(api.transcript.?.set_archived != null);
    try std.testing.expect(api.transcript.?.migrate_sessions != null);
    try std.testing.expectEqual(@as(u32, 56), api.jobs.?.struct_size);
    try std.testing.expect(api.jobs.?.stop_all != null);
    try std.testing.expectEqual(@as(u32, 32), api.kg.?.struct_size);
    try std.testing.expectEqual(@as(u32, 72), api.session.?.struct_size);
    const extended: *const wire.ApiV1 = @ptrCast(@alignCast(metask_agentcore_get_api(wire.ABI_V1_EXTENSIONS).?));
    try std.testing.expectEqual(@as(u32, 88), extended.session.?.struct_size);
    try std.testing.expect(extended.session.?.run_input_constrained != null);
    try std.testing.expect(extended.session.?.abort_shell != null);
    try std.testing.expect(api.session.?.abort_shell == null);
    try std.testing.expect(api.session.?.update_credential != null);
    try std.testing.expect(api.runtime != null);
    try std.testing.expect(api.session != null);
    try std.testing.expect(api.session_control != null);
    try std.testing.expectEqual(@as(u32, 144), api.session_control.?.struct_size);
    try std.testing.expect(api.session_control.?.poll_events != null);
    try std.testing.expect(api.session_control.?.append_input != null);
    try std.testing.expect(api.session_control.?.rewind_to_user_message != null);
    try std.testing.expect(api.session_control.?.set_additional_directories != null);
    try std.testing.expect(api.session_control.?.rollback_for_retry == null);
    try std.testing.expect(api.session_control.?.rename_session == null);
    try std.testing.expectEqual(@as(u32, 192), extended.session_control.?.struct_size);
    try std.testing.expect(extended.session_control.?.rollback_for_retry != null);
    try std.testing.expect(extended.session_control.?.rename_session != null);
    try std.testing.expect(api.skill != null);
    try std.testing.expect(api.mcp != null);
    try std.testing.expect(api.goal != null);
    try std.testing.expectEqual(@as(u32, 80), api.auth.?.struct_size);
    try std.testing.expect(api.auth.?.import_token_response != null);
    try std.testing.expectEqual(@as(u32, 56), api.provider.?.struct_size);
    try std.testing.expect(api.provider.?.probe != null);
    try std.testing.expectEqual(@as(u32, 40), api.models.?.struct_size);
    try std.testing.expectEqual(@as(u32, 16), api.agents.?.struct_size);
    try std.testing.expectEqual(@as(u32, 112), api.mcp.?.struct_size);
    try std.testing.expectEqual(@as(u32, 40), api.skill.?.struct_size);
}

test "UI response parser owns AskUserQuestion answers" {
    const questions = [_]core.tool_context.AskQuestion{.{ .question = "continue?", .header = "choice", .multi = false, .options = &.{.{ .label = "yes", .description = "continue" }} }};
    const req = ui_request.UiRequest{ .ask_question = &questions };
    var out: ui_request.UiResponse = undefined;
    try protocol_v1.decodeUiResponse(std.testing.allocator, &req, "{\"answers\":[{\"values\":[\"yes\"]}]}", &out);
    switch (out) {
        .answers => |answers| {
            defer std.testing.allocator.free(answers);
            defer for (answers) |answer| std.testing.allocator.free(@constCast(answer));
            try std.testing.expectEqualStrings("yes", answers[0]);
        },
        else => return error.UnexpectedResponse,
    }
}

test "UI response parser rejects an answer count mismatch" {
    const questions = [_]core.tool_context.AskQuestion{.{ .question = "continue?", .header = "choice", .multi = false, .options = &.{.{ .label = "yes", .description = "continue" }} }};
    const req = ui_request.UiRequest{ .ask_question = &questions };
    var out: ui_request.UiResponse = undefined;
    try std.testing.expectError(error.InvalidUiResponse, protocol_v1.decodeUiResponse(std.testing.allocator, &req, "{\"answers\":[]}", &out));
}

fn testHostIdent(anchor: *anyopaque) core.agent_session.HostRunIdentity {
    return .{
        .identity = .{ .session_id = core.session_id.SessionId.single, .run_id = 1 },
        .host_session_ctx = anchor,
    };
}

test "Revision 9 hard-cut MCP response descriptor preserves HTTP fact and releases the body field" {
    const Probe = struct {
        var status: u32 = wire.MCP_EXCHANGE_RESPONSE;
        var http_status: u32 = 400;
        var releases: usize = 0;
        var body_field: ?*wire.OwnedBytesV1 = null;
        var released_field: ?*wire.OwnedBytesV1 = null;
        var empty_body = false;
        const payload = "legacy rejection";

        fn request(
            _: ?*anyopaque,
            _: ?*anyopaque,
            _: wire.BytesViewV1,
            _: u32,
            _: ?*const wire.McpCancellationV1,
            out_response: ?*wire.McpResponseV1,
        ) callconv(.c) u32 {
            const out = out_response orelse return wire.MCP_EXCHANGE_FATAL;
            out.* = .{
                .struct_size = @sizeOf(wire.McpResponseV1),
                .http_status = http_status,
                .body = if (empty_body)
                    .{ .ptr = null, .len = 0 }
                else
                    .{ .ptr = @constCast(payload.ptr), .len = payload.len },
                .reserved = [_]u64{0} ** 2,
            };
            body_field = &out.body;
            return status;
        }

        fn release(
            _: ?*anyopaque,
            _: ?*anyopaque,
            response: ?*wire.OwnedBytesV1,
        ) callconv(.c) void {
            releases += 1;
            released_field = response;
        }
    };
    var descriptor = std.mem.zeroes(wire.McpConnectorV1);
    descriptor.struct_size = @sizeOf(wire.McpConnectorV1);
    descriptor.request = Probe.request;
    descriptor.release_response = Probe.release;
    var host_connection: u8 = 0;
    var connection = AbiMcpConnection{
        .descriptor = descriptor,
        .transport = .streamable_http,
        .max_frame_bytes = 1024,
        .host_connection = @ptrCast(&host_connection),
    };

    Probe.status = wire.MCP_EXCHANGE_RESPONSE;
    Probe.http_status = 400;
    Probe.releases = 0;
    Probe.body_field = null;
    Probe.released_field = null;
    Probe.empty_body = false;
    const outcome = try AbiMcpConnection.request(
        &connection,
        std.testing.allocator,
        "{}",
        1000,
        .{},
    );
    defer std.testing.allocator.free(outcome.response.body);
    try std.testing.expectEqual(@as(u32, 400), outcome.response.http_status);
    try std.testing.expectEqualStrings(Probe.payload, outcome.response.body);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expect(Probe.released_field == Probe.body_field);

    Probe.http_status = 204;
    Probe.releases = 0;
    Probe.empty_body = true;
    const empty_outcome = try AbiMcpConnection.request(
        &connection,
        std.testing.allocator,
        "{}",
        1000,
        .{},
    );
    defer std.testing.allocator.free(empty_outcome.response.body);
    try std.testing.expectEqual(@as(u32, 204), empty_outcome.response.http_status);
    try std.testing.expectEqual(@as(usize, 0), empty_outcome.response.body.len);
    try std.testing.expectEqual(@as(usize, 0), Probe.releases);

    Probe.status = wire.MCP_EXCHANGE_RESPONSE;
    Probe.http_status = 400;
    Probe.releases = 0;
    Probe.empty_body = false;
    connection.max_frame_bytes = 1;
    try std.testing.expectError(
        error.InvalidConnectorResponse,
        AbiMcpConnection.request(&connection, std.testing.allocator, "{}", 1000, .{}),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    connection.max_frame_bytes = 1024;

    Probe.status = wire.MCP_EXCHANGE_SERVER_ERROR;
    Probe.http_status = 0;
    Probe.releases = 0;
    Probe.body_field = null;
    Probe.released_field = null;
    try std.testing.expectError(
        error.InvalidConnectorResponse,
        AbiMcpConnection.request(&connection, std.testing.allocator, "{}", 1000, .{}),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expect(Probe.released_field == Probe.body_field);

    Probe.status = wire.MCP_EXCHANGE_FATAL;
    Probe.http_status = 0;
    Probe.releases = 0;
    Probe.empty_body = true;
    const fatal = try AbiMcpConnection.request(
        &connection,
        std.testing.allocator,
        "{}",
        1000,
        .{},
    );
    try std.testing.expect(fatal == .fatal);
    try std.testing.expectEqual(@as(usize, 0), Probe.releases);
}

test "Host zero-length result must use a null pointer and preserves release descriptor on rejection" {
    const Probe = struct {
        var byte: u8 = 0;
        var releases: usize = 0;
        var released_ptr: ?[*]u8 = null;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.HOST_FAILED).* = .{ .ptr = @ptrCast(&byte), .len = 0 };
            return wire.HOST_OK;
        }

        fn release(_: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
            released_ptr = (out orelse return).ptr;
        }
    };
    Probe.releases = 0;
    Probe.released_ptr = null;
    var host = AbiHostTool{ .ctx = null, .execute_fn = Probe.execute, .release_fn = Probe.release };
    const outcome = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
    try std.testing.expect(outcome == .fatal);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expect(Probe.released_ptr == @as(?[*]u8, @ptrCast(&Probe.byte)));
}

test "canonical empty Host tool results never call release" {
    const Probe = struct {
        var status: u32 = wire.HOST_OK;
        var releases: usize = 0;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.HOST_FAILED).* = .{ .ptr = null, .len = 0 };
            return status;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
        }
    };
    var host = AbiHostTool{ .ctx = null, .execute_fn = Probe.execute, .release_fn = Probe.release };

    Probe.status = wire.HOST_OK;
    Probe.releases = 0;
    const outcome = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
    const result = outcome.ok;
    try std.testing.expectEqual(@as(usize, 0), result.bytes.len);
    result.release();
    try std.testing.expectEqual(@as(usize, 0), Probe.releases);

    inline for (.{ wire.HOST_FAILED, wire.HOST_REJECTED, wire.HOST_FATAL, @as(u32, 0xffff_ffff) }) |status| {
        Probe.status = status;
        Probe.releases = 0;
        const o = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
        if (status == wire.HOST_REJECTED) {
            try std.testing.expect(o == .rejected and o.rejected == null);
        } else if (status == wire.HOST_FAILED) {
            try std.testing.expect(o == .failed and o.failed == null);
        } else {
            try std.testing.expect(o == .fatal);
        }
        try std.testing.expectEqual(@as(usize, 0), Probe.releases);
    }
}

test "Host failure detail is transferred while fatal buffers release immediately" {
    const Probe = struct {
        var status: u32 = wire.HOST_FAILED;
        var bytes = [_]u8{ 'n', 'o', 't', ' ', 'a', ' ', 'r', 'e', 's', 'u', 'l', 't' };
        var releases: usize = 0;
        var released_ptr: ?[*]u8 = null;
        var released_len: u64 = 0;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.HOST_FAILED).* = .{ .ptr = &bytes, .len = bytes.len };
            return status;
        }

        fn release(_: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
            const value = out orelse return;
            releases += 1;
            released_ptr = value.ptr;
            released_len = value.len;
        }
    };
    const OutcomeTag = std.meta.Tag(core.agent_session.HostToolOutcome);
    const cases = [_]struct {
        status: u32,
        expected: OutcomeTag,
    }{
        .{ .status = wire.HOST_FAILED, .expected = .failed },
        .{ .status = wire.HOST_REJECTED, .expected = .rejected },
        .{ .status = wire.HOST_FATAL, .expected = .fatal },
        .{ .status = 0xffff_ffff, .expected = .fatal },
    };
    var host = AbiHostTool{ .ctx = null, .execute_fn = Probe.execute, .release_fn = Probe.release };
    for (cases) |case| {
        Probe.status = case.status;
        Probe.releases = 0;
        Probe.released_ptr = null;
        Probe.released_len = 0;
        const o = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
        try std.testing.expectEqual(case.expected, std.meta.activeTag(o));
        switch (o) {
            .failed => |maybe| if (maybe) |result| {
                try std.testing.expectEqualStrings(&Probe.bytes, result.bytes);
                result.release();
            },
            .rejected => |maybe| if (maybe) |result| {
                try std.testing.expectEqualStrings(&Probe.bytes, result.bytes);
                result.release();
            },
            else => {},
        }
        try std.testing.expectEqual(@as(usize, 1), Probe.releases);
        try std.testing.expect(Probe.released_ptr == @as(?[*]u8, @ptrCast(&Probe.bytes)));
        try std.testing.expectEqual(@as(u64, Probe.bytes.len), Probe.released_len);
    }
}

test "Host failure raw detail is not capped by the encoded error payload limit" {
    const a = std.testing.allocator;
    const bytes = try a.alloc(u8, wire.MAX_TOOL_ERROR_PAYLOAD_BYTES_V1 + 1);
    defer a.free(bytes);
    @memset(bytes, 'x');
    const Probe = struct {
        var payload: []u8 = &.{};
        var releases: usize = 0;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.HOST_FATAL).* = .{ .ptr = payload.ptr, .len = payload.len };
            return wire.HOST_FAILED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
        }
    };
    Probe.payload = bytes;
    Probe.releases = 0;
    var host = AbiHostTool{ .ctx = null, .execute_fn = Probe.execute, .release_fn = Probe.release };
    const outcome = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
    try std.testing.expect(outcome == .failed and outcome.failed != null);
    try std.testing.expectEqual(bytes.len, outcome.failed.?.bytes.len);
    outcome.failed.?.release();
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
}

test "AgentCore noAnswerError cancellation matrix reaches AgentSession and preserves contract failures" {
    const Probe = struct {
        var status: u32 = wire.UI_CANCELLED;
        var calls: usize = 0;

        fn appendToolCall(session: *core.agent_session.AgentSession) !void {
            const a = session.allocator;
            const id = try a.dupe(u8, "no-answer-call");
            errdefer a.free(id);
            const name = try a.dupe(u8, "Write");
            errdefer a.free(name);
            const input = try a.dupe(u8, "{}");
            errdefer a.free(input);
            const blocks = try a.alloc(core.message.Block, 1);
            errdefer a.free(blocks);
            blocks[0] = .{ .tool_use = .{ .id = id, .name = name, .input = input } };
            try session.conversation.append(.{ .role = .assistant, .blocks = blocks });
        }

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            (out orelse return wire.UI_FATAL).* = .{ .ptr = null, .len = 0 };
            return status;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}

        fn emit(_: *anyopaque, _: core.session_id.SessionId, _: u64, _: core.protocol.ui_backend.CoreEvent) bool {
            return true;
        }
    };
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(std.testing.io, &root_buf)];
    const runtime = try core.agent_session.AgentRuntime.create(a, .{ .builtin_tools = &.{"Write"} });
    defer runtime.destroy() catch unreachable;
    const cases = [_]struct {
        request: ui_request.UiRequest,
        err: anyerror,
        recoverable: bool,
    }{
        .{
            .request = .{ .permission = .{ .tool = "Write", .args = "{}" } },
            .err = error.UiRequestCancelled,
            .recoverable = true,
        },
        .{ .request = .{ .ask_question = &.{} }, .err = error.UiCancelled, .recoverable = true },
        .{
            .request = .{ .custom = .{ .kind = "test@1", .payload_json = "{}" } },
            .err = error.InputAborted,
            .recoverable = false,
        },
    };
    for (cases) |case| {
        inline for (.{ wire.UI_CANCELLED, wire.UI_FATAL }) |status| {
            Probe.status = status;
            Probe.calls = 0;
            var fake = AbiSession{
                .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
                .callback_status = .init(wire.STATUS_OK),
                .facade_poisoned = .init(false),
                .core_session = undefined,
                .run_thread = std.Thread.getCurrentId(),
            };
            fake.callbacks.on_ui_request = Probe.request;
            fake.callbacks.release_response = Probe.release;
            const session = try runtime.createSession(.{
                .provider_kind = .anthropic,
                .api_key = "test-key",
                .model = "test-model",
                .workspace = .{ .root = root },
                .allowed_tools = &.{"Write"},
                .run_ui_requester = .{ .ctx = &fake, .requestFn = AbiSession.requestUi },
            });
            defer session.destroy() catch unreachable;
            fake.core_session = session;
            defer fake.permission_state.deinit();
            if (case.request == .permission) try Probe.appendToolCall(session);
            const sink = core.agent_session.EventSink{ .ctx = &fake, .emit = Probe.emit };
            var run = try session.admitRun(1, sink);
            defer if (!run.completed) {
                _ = run.finishWithoutConversation() catch {};
            };
            var response: ui_request.UiResponse = undefined;
            const expected = if (case.request == .custom)
                error.UnsupportedUiRequest
            else if (status == wire.UI_CANCELLED)
                case.err
            else
                error.HostUiFailed;
            try std.testing.expectError(expected, session.permission_ctx.ui_requester.?.request(
                session.session_id,
                a,
                &case.request,
                &response,
            ));
            try std.testing.expectEqual(@as(usize, if (case.request == .custom) 0 else 1), Probe.calls);
            const recoverable = status == wire.UI_CANCELLED and case.recoverable;
            try std.testing.expectEqual(!recoverable, session.abort_signal.isAborted());
            if (recoverable) {
                _ = try run.finishWithoutConversation();
                var next = try session.admitRun(2, sink);
                _ = try next.finishWithoutConversation();
            } else {
                try std.testing.expectError(error.CallbackFailed, run.finishWithoutConversation());
                try std.testing.expectError(error.InvalidSessionState, session.admitRun(2, sink));
            }
        }
    }
}

test "Host UI descriptor ownership is independent of callback status" {
    const Probe = struct {
        var status: u32 = wire.UI_ANSWERED;
        var with_buffer: bool = false;
        var releases: usize = 0;
        const response_json = "{\"answers\":[{\"values\":[\"yes\"]}]}";

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            const result = out orelse return wire.UI_FATAL;
            result.* = if (with_buffer)
                .{ .ptr = @constCast(response_json.ptr), .len = response_json.len }
            else
                .{ .ptr = null, .len = 0 };
            return status;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
        }
    };
    const questions = [_]core.tool_context.AskQuestion{.{ .question = "continue?", .header = "choice", .multi = false, .options = &.{.{ .label = "yes", .description = "continue" }} }};
    const request = ui_request.UiRequest{ .ask_question = &questions };
    var response: ui_request.UiResponse = undefined;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };

    Probe.status = wire.UI_ANSWERED;
    Probe.with_buffer = false;
    Probe.releases = 0;
    try std.testing.expectError(
        error.MalformedJson,
        AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 0), Probe.releases);

    Probe.status = wire.UI_UNAVAILABLE;
    Probe.with_buffer = false;
    Probe.releases = 0;
    try std.testing.expectEqual(
        ui_request.RequestOutcome.unavailable,
        try AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 0), Probe.releases);

    fake.callback_status.store(wire.STATUS_OK, .release);
    Probe.status = wire.UI_CANCELLED;
    Probe.with_buffer = true;
    Probe.releases = 0;
    try std.testing.expectError(
        error.UiCancelled,
        AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));

    Probe.status = wire.UI_ANSWERED;
    Probe.with_buffer = true;
    Probe.releases = 0;
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    switch (response) {
        .answers => |answers| {
            for (answers) |answer| std.testing.allocator.free(@constCast(answer));
            std.testing.allocator.free(@constCast(answers));
        },
        else => unreachable,
    }

    inline for (.{ wire.UI_UNAVAILABLE, wire.UI_UNRENDERABLE, wire.UI_FATAL, @as(u32, 0xffff_ffff) }) |status| {
        Probe.status = status;
        Probe.with_buffer = true;
        Probe.releases = 0;
        if (status == wire.UI_UNAVAILABLE) {
            try std.testing.expectEqual(
                ui_request.RequestOutcome.unavailable,
                try AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
            );
        } else if (status == wire.UI_UNRENDERABLE) {
            try std.testing.expectEqual(
                ui_request.RequestOutcome.unrenderable,
                try AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
            );
        } else {
            try std.testing.expectError(
                error.HostUiFailed,
                AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
            );
        }
        try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    }
}

test "Revision 6 AgentCore Permission callback binds grants and preserves typed unavailable" {
    const Probe = struct {
        var status: u32 = wire.UI_ANSWERED;
        var permission: []const u8 = "allow_session";
        var calls: usize = 0;
        var releases: usize = 0;
        var response_buffer: [1024]u8 = undefined;
        var last_request: [4096]u8 = undefined;
        var last_request_len: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, request_view: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            const result = out orelse return wire.UI_FATAL;
            if (status != wire.UI_ANSWERED) {
                result.* = .{ .ptr = null, .len = 0 };
                return status;
            }
            const request_len = std.math.cast(usize, request_view.len) orelse
                return wire.UI_FATAL;
            const request_bytes = if (request_len == 0)
                ""
            else
                (request_view.ptr orelse return wire.UI_FATAL)[0..request_len];
            if (request_bytes.len > last_request.len) return wire.UI_FATAL;
            @memcpy(last_request[0..request_bytes.len], request_bytes);
            last_request_len = request_bytes.len;
            var parsed = std.json.parseFromSlice(
                std.json.Value,
                std.heap.c_allocator,
                request_bytes,
                .{},
            ) catch return wire.UI_FATAL;
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |object| object,
                else => return wire.UI_FATAL,
            };
            const request_id = switch (root.get("request_id") orelse
                return wire.UI_FATAL) {
                .string => |value| value,
                else => return wire.UI_FATAL,
            };
            const generation = switch (root.get("policy_generation") orelse
                return wire.UI_FATAL) {
                .integer => |value| value,
                else => return wire.UI_FATAL,
            };
            const encoded = if (std.mem.endsWith(u8, permission, "_session")) blk: {
                const candidate_value = root.get("candidate") orelse
                    return wire.UI_FATAL;
                const candidate = switch (candidate_value) {
                    .object => |object| object,
                    else => return wire.UI_FATAL,
                };
                const rule_id = switch (candidate.get("rule_id") orelse
                    return wire.UI_FATAL) {
                    .string => |value| value,
                    else => return wire.UI_FATAL,
                };
                break :blk std.fmt.bufPrint(
                    &response_buffer,
                    "{{\"permission\":\"{s}\",\"request_id\":\"{s}\",\"policy_generation\":{d},\"rule_id\":\"{s}\"}}",
                    .{ permission, request_id, generation, rule_id },
                ) catch return wire.UI_FATAL;
            } else std.fmt.bufPrint(
                &response_buffer,
                "{{\"permission\":\"{s}\",\"request_id\":\"{s}\",\"policy_generation\":{d}}}",
                .{ permission, request_id, generation },
            ) catch return wire.UI_FATAL;
            result.* = .{ .ptr = encoded.ptr, .len = encoded.len };
            return status;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
        }
    };
    const ToolCall = struct {
        fn append(
            session: *core.agent_session.AgentSession,
            id: []const u8,
            name: []const u8,
            input: []const u8,
        ) !void {
            const a = session.allocator;
            const id_owned = try a.dupe(u8, id);
            errdefer a.free(id_owned);
            const name_owned = try a.dupe(u8, name);
            errdefer a.free(name_owned);
            const input_owned = try a.dupe(u8, input);
            errdefer a.free(input_owned);
            const blocks = try a.alloc(core.message.Block, 1);
            errdefer a.free(blocks);
            blocks[0] = .{ .tool_use = .{
                .id = id_owned,
                .name = name_owned,
                .input = input_owned,
            } };
            try session.conversation.append(.{
                .role = .assistant,
                .blocks = blocks,
            });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{ "Bash", "Write", "Edit" } },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{
            .root = root_buffer[0..root_len],
            .shell = .unrestricted,
        },
        .allowed_tools = &.{ "Bash", "Write", "Edit" },
    });
    defer native_session.destroy() catch unreachable;
    const request = ui_request.UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    var response: ui_request.UiResponse = undefined;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
        .direct_decision_publishes_for_test = true,
    };
    defer fake.permission_state.deinit();
    const PublishPermission = struct {
        fn call(
            session: *AbiSession,
            run_id: u64,
            tool_call_id: []const u8,
            tool_name: []const u8,
            allowed: bool,
        ) bool {
            return session.publishStagedPermission(
                session.core_session.session_id,
                run_id,
                .{ .policy_decision = .{
                    .trace_id = [_]u8{0} ** 12,
                    .depth = 0,
                    .id = tool_call_id,
                    .tool = tool_name,
                    .decision = if (allowed) "allow" else "deny",
                    .source = "test",
                    .allowed = allowed,
                } },
            );
        }
    };

    Probe.status = wire.UI_ANSWERED;
    Probe.permission = "allow_session";
    Probe.calls = 0;
    Probe.releases = 0;
    try ToolCall.append(native_session, "call-allow", "Bash", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Bash",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 1,
        }, std.testing.allocator, &request, &response),
    );
    try std.testing.expect(response == .permission and response.permission == .allow_once);
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expect(std.mem.indexOf(
        u8,
        Probe.last_request[0..Probe.last_request_len],
        "\"tool_call_id\":\"call-allow\"",
    ) != null);

    // Fork children inherit the exact Session grant but not the parent's Host
    // UI capability. An unresolved Core safety prompt is denied locally and
    // cannot leave a pending request behind or invoke the callback.
    const ChildSink = struct {
        fn emit(
            _: *anyopaque,
            _: core.session_id.SessionId,
            _: core.protocol.ui_event.CoreEvent,
        ) void {}
        fn poll(
            _: *anyopaque,
            _: core.session_id.SessionId,
        ) ?core.protocol.ui_event.UiEvent {
            return null;
        }
    };
    var child_sink_marker: u8 = 0;
    const child_downstream = core.protocol.ui_backend.UiBackend{
        .ctx = &child_sink_marker,
        .emit = ChildSink.emit,
        .poll = ChildSink.poll,
    };
    var child_projector = event_projection.Projector.init(
        std.testing.allocator,
        .model_tool,
        &child_downstream,
    );
    defer child_projector.deinit();
    {
        const saved_override = native_session.permission_ctx.decision_override;
        native_session.permission_ctx.decision_override = .{
            .ctx = &fake,
            .decideFn = AbiSession.permissionDecisionOverride,
        };
        defer native_session.permission_ctx.decision_override = saved_override;
        var child_lease = child_permission.Lease{};
        child_lease.init(fake.permissionForkOwner(), &child_projector);
        defer child_lease.deinit();
        const child_ctx = child_lease.permissionContext();
        const child_backend = child_projector.backend();
        child_backend.emitEvent(native_session.session_id, .{ .tool_start = .{
            .id = "child-call-allow",
            .name = "Bash",
            .input = "{}",
        } });
        const child_call_id = try fake.copyPermissionToolCallId(
            std.testing.allocator,
            "Bash",
            "{}",
        );
        defer std.testing.allocator.free(child_call_id);
        try std.testing.expectEqualStrings("child-call-allow", child_call_id);
        try std.testing.expectEqual(
            core.permission.PermissionResult.allow,
            core.permission.checkPermission(child_ctx, "Bash", "{}"),
        );
        try std.testing.expectEqual(
            core.permission.PermissionResult.deny,
            child_ctx.decision_override.?.decide(
                "Bash",
                "{}",
                .ask,
            ).?,
        );
        try std.testing.expectEqual(
            core.permission.PermissionResult.ask,
            core.permission.checkPermission(child_ctx, "Edit", "{}"),
        );
        const calls_before_child_prompt = Probe.calls;
        // A child has no requester: denied without asking anyone (#463).
        try std.testing.expectError(error.PromptNobodyToAsk, core.permission.promptUser(
            child_ctx,
            "Edit",
            "{}",
        ));
        try std.testing.expectEqual(calls_before_child_prompt, Probe.calls);
        try std.testing.expect(fake.pending_permission == null);
        try std.testing.expect(fake.active_permission_trace == &child_projector);
    }
    try std.testing.expect(fake.active_permission_trace == null);
    try std.testing.expect(fake.pending_permission == null);

    // Session memory belongs only to the logical Session that received the
    // answer. A fresh Session over the same Runtime and Workspace must ask
    // again; no process-wide or product-settings authority is inherited.
    const fresh_native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{
            .root = root_buffer[0..root_len],
            .shell = .unrestricted,
        },
        .allowed_tools = &.{ "Bash", "Write", "Edit" },
    });
    defer fresh_native_session.destroy() catch unreachable;
    var fresh = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = fresh_native_session,
    };
    defer fresh.permission_state.deinit();
    try std.testing.expectEqual(@as(usize, 0), fresh.permission_state.ruleCount());
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fresh,
            "Bash",
            "{}",
            .undecided,
        ) == null,
    );

    // The next invocation is decided before the callback. Product-level
    // name-only SessionRules and the settings writer never participate.
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        AbiSession.permissionDecisionOverride(
            &fake,
            "Bash",
            "{}",
            .undecided,
        ).?,
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    // Explicit ask remains stronger than a Session allow.
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        AbiSession.permissionDecisionOverride(
            &fake,
            "Bash",
            "{}",
            .ask,
        ).?,
    );
    const ModeCase = struct {
        mode: core.types.PermissionMode,
        explicit_ask: core.permission.PermissionResult,
    };
    for ([_]ModeCase{
        .{ .mode = .default, .explicit_ask = .ask },
        .{ .mode = .accept_edits, .explicit_ask = .ask },
        .{ .mode = .auto, .explicit_ask = .ask },
        .{ .mode = .dont_ask, .explicit_ask = .deny },
        .{ .mode = .bypass_permissions, .explicit_ask = .ask },
    }) |case| {
        native_session.permission_ctx.setMode(case.mode);
        try std.testing.expectEqual(
            case.explicit_ask,
            AbiSession.permissionDecisionOverride(
                &fake,
                "Bash",
                "{}",
                .ask,
            ).?,
        );
        try std.testing.expectEqual(
            core.permission.PermissionResult.deny,
            AbiSession.permissionDecisionOverride(
                &fake,
                "Bash",
                "{}",
                .deny,
            ).?,
        );
        try std.testing.expectEqual(
            core.permission.PermissionResult.allow,
            AbiSession.permissionDecisionOverride(
                &fake,
                "Bash",
                "{}",
                .allow,
            ).?,
        );
    }
    native_session.permission_ctx.setMode(.default);

    const mismatch_approved_args = "{\"file_path\":\"approved.txt\"}";
    const mismatch_execution_args = "{\"file_path\":\"changed.txt\"}";
    try ToolCall.append(
        native_session,
        "call-mismatch-approved",
        "Edit",
        mismatch_approved_args,
    );
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            mismatch_approved_args,
            .undecided,
        ) == null,
    );
    try ToolCall.append(
        native_session,
        "call-mismatch-execution",
        "Edit",
        mismatch_execution_args,
    );
    const mismatch_request = ui_request.UiRequest{ .permission = .{
        .tool = "Edit",
        .args = mismatch_execution_args,
    } };
    const calls_before_mismatch = Probe.calls;
    try std.testing.expectError(
        error.HostUiFailed,
        AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 2,
        }, std.testing.allocator, &mismatch_request, &response),
    );
    try std.testing.expectEqual(calls_before_mismatch, Probe.calls);
    fake.callback_status.store(wire.STATUS_OK, .release);

    const write_request = ui_request.UiRequest{ .permission = .{ .tool = "Write", .args = "{}" } };
    fake.permission_audit = try session_permission.AuditTrail.init(
        std.testing.allocator,
    );
    defer if (fake.permission_audit) |*audit| audit.deinit();

    // Audit ownership is prepared before Session authority publication. An
    // allocation failure therefore leaves the existing grant set untouched.
    var failing_audit = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    {
        fake.permission_audit.?.allocator = failing_audit.allocator();
        defer fake.permission_audit.?.allocator = std.testing.allocator;
        Probe.permission = "deny_session";
        try ToolCall.append(native_session, "call-audit-failure", "Write", "{}");
        try std.testing.expect(
            AbiSession.permissionDecisionOverride(
                &fake,
                "Write",
                "{}",
                .undecided,
            ) == null,
        );
        const grants_before_audit_failure = fake.permission_state.ruleCount();
        try std.testing.expectError(
            error.OutOfMemory,
            AbiSession.requestUi(&fake, .{
                .session_id = native_session.session_id,
                .run_id = 2,
            }, std.testing.allocator, &write_request, &response),
        );
        try std.testing.expectEqual(
            grants_before_audit_failure,
            fake.permission_state.ruleCount(),
        );
        try std.testing.expectEqual(@as(usize, 0), fake.permission_audit.?.count());
        try std.testing.expect(!PublishPermission.call(
            &fake,
            2,
            "call-audit-failure",
            "Write",
            false,
        ));
        fake.callback_status.store(wire.STATUS_OK, .release);
    }

    // A Host answer is not the authorization decision. If durable Session
    // authority cannot be reserved, the final policy event denies execution
    // and commits one receipt containing both facts.
    const budget_profile = session_budget.Profile{
        .hard_bytes = 4096,
        .soft_bytes = 3072,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = 1024,
        .provider_result_cap_bytes = 512,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 128,
        .terminal_reserve_bytes = 128,
    };
    var denied_budget = session_budget.Controller.init(
        std.testing.allocator,
        budget_profile,
        .{
            .input_delta_bytes = 0,
            .projected_usage_bytes = 3900,
            .minimum_required_bytes = 3900,
        },
    );
    fake.active_budget_controller = &denied_budget;
    Probe.permission = "allow_session";
    try ToolCall.append(native_session, "call-budget-deny", "Write", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Write",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectError(
        error.BudgetExhausted,
        AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 2,
        }, std.testing.allocator, &write_request, &response),
    );
    fake.active_budget_controller = null;
    try std.testing.expect(PublishPermission.call(
        &fake,
        2,
        "call-budget-deny",
        "Write",
        false,
    ));
    var budget_audit = (try fake.permission_audit.?.cloneLast(
        std.testing.allocator,
    )).?;
    defer budget_audit.deinit(std.testing.allocator);
    try std.testing.expectEqual(session_permission.Decision.deny, budget_audit.decision);
    try std.testing.expectEqual(session_permission.Response.allow_session, budget_audit.response.?);
    try std.testing.expectEqual(session_permission.CallbackOutcome.answered, budget_audit.callback_outcome.?);

    Probe.permission = "deny_session";
    Probe.calls = 0;
    Probe.releases = 0;
    try ToolCall.append(native_session, "call-deny", "Write", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Write",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 2,
        }, std.testing.allocator, &write_request, &response),
    );
    try std.testing.expect(response == .permission and response.permission == .deny_once);
    try std.testing.expect(PublishPermission.call(
        &fake,
        2,
        "call-deny",
        "Write",
        false,
    ));
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        AbiSession.permissionDecisionOverride(
            &fake,
            "Write",
            "{}",
            .allow,
        ).?,
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    var last_audit = (try fake.permission_audit.?.cloneLast(
        std.testing.allocator,
    )).?;
    defer last_audit.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        session_permission.CallbackOutcome.answered,
        last_audit.callback_outcome.?,
    );
    try std.testing.expectEqual(
        session_permission.Response.deny_session,
        last_audit.response.?,
    );

    const edit_request = ui_request.UiRequest{ .permission = .{ .tool = "Edit", .args = "{}" } };
    Probe.permission = "allow_once";
    Probe.calls = 0;
    Probe.releases = 0;
    try ToolCall.append(native_session, "call-once", "Edit", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 3,
        }, std.testing.allocator, &edit_request, &response),
    );
    try std.testing.expect(response == .permission and response.permission == .allow_once);
    try std.testing.expect(PublishPermission.call(
        &fake,
        3,
        "call-once",
        "Edit",
        true,
    ));
    try std.testing.expectEqual(@as(usize, 2), fake.permission_state.ruleCount());
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            "{}",
            .undecided,
        ) == null,
    );

    // dont_ask rejects both an explicit ask and a Core-safety prompt without
    // invoking the Host callback.
    native_session.permission_ctx.setMode(.dont_ask);
    const calls_before_dont_ask = Probe.calls;
    try ToolCall.append(native_session, "call-dont-ask-explicit", "Bash", "{}");
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        AbiSession.permissionDecisionOverride(
            &fake,
            "Bash",
            "{}",
            .ask,
        ).?,
    );
    fake.pending_permission = null;
    try ToolCall.append(native_session, "call-dont-ask-safety", "Edit", "{}");
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 4,
        }, std.testing.allocator, &edit_request, &response),
    );
    try std.testing.expect(response == .permission and response.permission == .deny_once);
    try std.testing.expect(PublishPermission.call(
        &fake,
        4,
        "call-dont-ask-safety",
        "Edit",
        false,
    ));
    try std.testing.expectEqual(calls_before_dont_ask, Probe.calls);
    native_session.permission_ctx.setMode(.default);

    // A callback answer is bound to the exact tool call that was shown to the
    // Host. A later policy event cannot substitute another call id even when
    // the model-facing tool name and arguments are identical.
    Probe.status = wire.UI_ANSWERED;
    Probe.permission = "allow_once";
    try ToolCall.append(native_session, "call-id-bound", "Edit", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 5,
        }, std.testing.allocator, &edit_request, &response),
    );
    try std.testing.expect(!PublishPermission.call(
        &fake,
        5,
        "call-id-substituted",
        "Edit",
        true,
    ));
    try std.testing.expectEqual(
        wire.STATUS_INTERNAL_ERROR,
        fake.callback_status.load(.acquire),
    );
    fake.callback_status.store(wire.STATUS_OK, .release);

    Probe.status = wire.UI_UNAVAILABLE;
    try ToolCall.append(native_session, "call-unavailable", "Edit", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectEqual(
        ui_request.RequestOutcome.unavailable,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 5,
        }, std.testing.allocator, &edit_request, &response),
    );
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));
    try std.testing.expect(PublishPermission.call(
        &fake,
        5,
        "call-unavailable",
        "Edit",
        false,
    ));
    last_audit.deinit(std.testing.allocator);
    last_audit = (try fake.permission_audit.?.cloneLast(
        std.testing.allocator,
    )).?;
    try std.testing.expectEqual(
        session_permission.CallbackOutcome.unavailable,
        last_audit.callback_outcome.?,
    );
    try std.testing.expectEqualStrings(
        "call-unavailable",
        last_audit.tool_call_id,
    );

    Probe.status = wire.UI_UNRENDERABLE;
    try ToolCall.append(native_session, "call-unrenderable", "Edit", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectEqual(
        ui_request.RequestOutcome.unrenderable,
        try AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 5,
        }, std.testing.allocator, &edit_request, &response),
    );
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));
    try std.testing.expect(PublishPermission.call(
        &fake,
        5,
        "call-unrenderable",
        "Edit",
        false,
    ));
    last_audit.deinit(std.testing.allocator);
    last_audit = (try fake.permission_audit.?.cloneLast(
        std.testing.allocator,
    )).?;
    try std.testing.expectEqual(
        session_permission.CallbackOutcome.unavailable,
        last_audit.callback_outcome.?,
    );
    try std.testing.expectEqualStrings(
        "call-unrenderable",
        last_audit.tool_call_id,
    );

    Probe.status = wire.UI_CANCELLED;
    try ToolCall.append(native_session, "call-cancelled", "Edit", "{}");
    try std.testing.expect(
        AbiSession.permissionDecisionOverride(
            &fake,
            "Edit",
            "{}",
            .undecided,
        ) == null,
    );
    try std.testing.expectError(
        error.UiRequestCancelled,
        AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 6,
        }, std.testing.allocator, &edit_request, &response),
    );
    try std.testing.expect(PublishPermission.call(
        &fake,
        6,
        "call-cancelled",
        "Edit",
        false,
    ));
    last_audit.deinit(std.testing.allocator);
    last_audit = (try fake.permission_audit.?.cloneLast(
        std.testing.allocator,
    )).?;
    try std.testing.expectEqual(
        session_permission.CallbackOutcome.user_cancelled,
        last_audit.callback_outcome.?,
    );

    // An explicit ask does not offer allow_session. Returning it anyway is a
    // callback contract failure, not an answered allow or a user denial.
    Probe.status = wire.UI_ANSWERED;
    Probe.permission = "allow_session";
    try ToolCall.append(native_session, "call-contract", "Bash", "{}");
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        AbiSession.permissionDecisionOverride(
            &fake,
            "Bash",
            "{}",
            .ask,
        ).?,
    );
    try std.testing.expectError(
        error.InvalidResponse,
        AbiSession.requestUi(&fake, .{
            .session_id = native_session.session_id,
            .run_id = 7,
        }, std.testing.allocator, &request, &response),
    );
    try std.testing.expect(PublishPermission.call(
        &fake,
        7,
        "call-contract",
        "Bash",
        false,
    ));
    last_audit.deinit(std.testing.allocator);
    last_audit = (try fake.permission_audit.?.cloneLast(
        std.testing.allocator,
    )).?;
    try std.testing.expectEqual(
        session_permission.CallbackOutcome.contract_failure,
        last_audit.callback_outcome.?,
    );
    try std.testing.expectEqual(
        wire.STATUS_CALLBACK_FAILED,
        fake.callback_status.load(.acquire),
    );
    try native_session.updatePermissionRules(.{
        .allow = &.{"Bash(git *)"},
        .ask = &.{"Bash(*)"},
    });
    native_session.permission_ctx.session_rules = null;
    native_session.permission_ctx.decision_override = .{
        .ctx = &fake,
        .decideFn = AbiSession.permissionDecisionOverride,
    };
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(
            &native_session.permission_ctx,
            "Bash",
            "{\"command\":\"git status\"}",
        ),
    );
    const metacodes_path = try std.fs.path.join(
        std.testing.allocator,
        &.{ root_buffer[0..root_len], ".metacodes" },
    );
    defer std.testing.allocator.free(metacodes_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(std.testing.io, metacodes_path, .{}),
    );
    const claude_path = try std.fs.path.join(
        std.testing.allocator,
        &.{ root_buffer[0..root_len], ".claude" },
    );
    defer std.testing.allocator.free(claude_path);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(std.testing.io, claude_path, .{}),
    );
}

test "issue #1548: a permission request with no call id and two identical calls fails without asking the Host or recording a callback status" {
    const Probe = struct {
        var calls: usize = 0;
        var last_request: [4096]u8 = undefined;
        var last_request_len: usize = 0;
        var response_buffer: [512]u8 = undefined;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, request_view: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            const result = out orelse return wire.UI_FATAL;
            const request_len = std.math.cast(usize, request_view.len) orelse return wire.UI_FATAL;
            const request_bytes = (request_view.ptr orelse return wire.UI_FATAL)[0..request_len];
            if (request_bytes.len > last_request.len) return wire.UI_FATAL;
            @memcpy(last_request[0..request_bytes.len], request_bytes);
            last_request_len = request_bytes.len;
            var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, request_bytes, .{}) catch return wire.UI_FATAL;
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |object| object,
                else => return wire.UI_FATAL,
            };
            const request_id = switch (root.get("request_id") orelse return wire.UI_FATAL) {
                .string => |value| value,
                else => return wire.UI_FATAL,
            };
            const generation = switch (root.get("policy_generation") orelse return wire.UI_FATAL) {
                .integer => |value| value,
                else => return wire.UI_FATAL,
            };
            const encoded = std.fmt.bufPrint(
                &response_buffer,
                "{{\"permission\":\"allow_once\",\"request_id\":\"{s}\",\"policy_generation\":{d}}}",
                .{ request_id, generation },
            ) catch return wire.UI_FATAL;
            result.* = .{ .ptr = encoded.ptr, .len = encoded.len };
            return wire.UI_ANSWERED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Bash"} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{
            .root = root_buffer[0..root_len],
            .shell = .unrestricted,
        },
        .allowed_tools = &.{"Bash"},
    });
    defer native_session.destroy() catch unreachable;
    {
        const a = native_session.allocator;
        const blocks = try a.alloc(core.message.Block, 2);
        var filled: usize = 0;
        errdefer {
            for (blocks[0..filled]) |block| {
                a.free(block.tool_use.id);
                a.free(block.tool_use.name);
                a.free(block.tool_use.input);
            }
            a.free(blocks);
        }
        for (blocks, [_][]const u8{ "call-a", "call-b" }) |*block, id| {
            const id_owned = try a.dupe(u8, id);
            errdefer a.free(id_owned);
            const name_owned = try a.dupe(u8, "Bash");
            errdefer a.free(name_owned);
            const input_owned = try a.dupe(u8, "{}");
            block.* = .{ .tool_use = .{ .id = id_owned, .name = name_owned, .input = input_owned } };
            filled += 1;
        }
        try native_session.conversation.append(.{ .role = .assistant, .blocks = blocks });
    }
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
        .direct_decision_publishes_for_test = true,
    };
    defer fake.permission_state.deinit();
    const request = ui_request.UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    var response: ui_request.UiResponse = undefined;
    const identity = core.agent_session.RunIdentity{ .session_id = native_session.session_id, .run_id = 1 };
    Probe.calls = 0;

    _ = AbiSession.permissionDecisionOverride(&fake, "Bash", "{}", .undecided);
    try std.testing.expect(fake.pending_permission != null);
    try std.testing.expectError(
        error.PermissionCallUnidentified,
        AbiSession.requestUi(&fake, identity, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 0), Probe.calls);
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));
    try std.testing.expect(fake.pending_permission == null);

    _ = AbiSession.permissionCallDecisionOverride(&fake, "call-b", "Bash", "{}", .undecided);
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, identity, std.testing.allocator, &request, &response),
    );
    try std.testing.expect(response == .permission and response.permission == .allow_once);
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expect(std.mem.indexOf(
        u8,
        Probe.last_request[0..Probe.last_request_len],
        "\"tool_call_id\":\"call-b\"",
    ) != null);
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));
    _ = AbiSession.permissionCallDecisionOverride(&fake, "call-a", "Bash", "{}", .undecided);
    try std.testing.expect(fake.pending_permission != null);
    try std.testing.expect(fake.publishStagedPermission(native_session.session_id, 1, .{ .policy_decision = .{
        .trace_id = [_]u8{0} ** 12,
        .depth = 0,
        .id = "call-a",
        .tool = "Bash",
        .decision = "allow",
        .source = "permission_chain",
        .allowed = true,
    } }));
    try std.testing.expect(fake.pending_permission == null);
}

test "issue #1557: a Host-answered receipt for a call outside the Run is dropped at the Run's next policy event, keeping its audit record and the Session" {
    const Probe = struct {
        var calls: usize = 0;
        var response_buffer: [512]u8 = undefined;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, request_view: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            const result = out orelse return wire.UI_FATAL;
            const request_len = std.math.cast(usize, request_view.len) orelse return wire.UI_FATAL;
            const request_bytes = (request_view.ptr orelse return wire.UI_FATAL)[0..request_len];
            var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, request_bytes, .{}) catch return wire.UI_FATAL;
            defer parsed.deinit();
            const root = switch (parsed.value) {
                .object => |object| object,
                else => return wire.UI_FATAL,
            };
            const request_id = switch (root.get("request_id") orelse return wire.UI_FATAL) {
                .string => |value| value,
                else => return wire.UI_FATAL,
            };
            const generation = switch (root.get("policy_generation") orelse return wire.UI_FATAL) {
                .integer => |value| value,
                else => return wire.UI_FATAL,
            };
            const encoded = std.fmt.bufPrint(
                &response_buffer,
                "{{\"permission\":\"allow_once\",\"request_id\":\"{s}\",\"policy_generation\":{d}}}",
                .{ request_id, generation },
            ) catch return wire.UI_FATAL;
            result.* = .{ .ptr = encoded.ptr, .len = encoded.len };
            return wire.UI_ANSWERED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Bash"} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{
            .root = root_buffer[0..root_len],
            .shell = .unrestricted,
        },
        .allowed_tools = &.{"Bash"},
    });
    defer native_session.destroy() catch unreachable;
    {
        const a = native_session.allocator;
        const blocks = try a.alloc(core.message.Block, 1);
        errdefer a.free(blocks);
        const id_owned = try a.dupe(u8, "call-parent");
        errdefer a.free(id_owned);
        const name_owned = try a.dupe(u8, "Bash");
        errdefer a.free(name_owned);
        const input_owned = try a.dupe(u8, "{}");
        errdefer a.free(input_owned);
        blocks[0] = .{ .tool_use = .{ .id = id_owned, .name = name_owned, .input = input_owned } };
        try native_session.conversation.append(.{ .role = .assistant, .blocks = blocks });
    }
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
        .direct_decision_publishes_for_test = true,
    };
    defer fake.permission_state.deinit();
    fake.permission_audit = try session_permission.AuditTrail.init(std.testing.allocator);
    defer if (fake.permission_audit) |*audit| audit.deinit();
    const request = ui_request.UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    var response: ui_request.UiResponse = undefined;
    const identity = core.agent_session.RunIdentity{ .session_id = native_session.session_id, .run_id = 3 };
    const Policy = struct {
        fn event(id: []const u8, tool: []const u8) core.protocol.ui_event.CoreEvent {
            return .{ .policy_decision = .{
                .trace_id = [_]u8{0} ** 12,
                .depth = 0,
                .id = id,
                .tool = tool,
                .decision = "deny",
                .source = "permission_chain",
                .allowed = false,
            } };
        }
    };
    Probe.calls = 0;

    _ = AbiSession.permissionCallDecisionOverride(&fake, "call-child", "Bash", "{}", .undecided);
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, identity, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expect(fake.staged_permission_provenance != null);
    try std.testing.expect(fake.publishStagedPermission(native_session.session_id, 3, Policy.event("call-unknown", "NoSuchTool")));
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expectEqual(@as(usize, 1), fake.permission_audit.?.count());
    var kept = (try fake.permission_audit.?.cloneLast(std.testing.allocator)).?;
    defer kept.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("call-child", kept.tool_call_id);

    _ = AbiSession.permissionCallDecisionOverride(&fake, "call-parent", "Bash", "{}", .undecided);
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, identity, std.testing.allocator, &request, &response),
    );
    try std.testing.expect(!fake.publishStagedPermission(native_session.session_id, 3, Policy.event("call-unknown", "NoSuchTool")));
    try std.testing.expectEqual(wire.STATUS_INTERNAL_ERROR, fake.callback_status.load(.acquire));
}

test "issue #1557: a decision or a permission prompt off the Run's thread leaves the Session's pending request and staged receipt alone and never reaches the Host" {
    const Probe = struct {
        var calls: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            if (out) |result| result.* = .{ .ptr = null, .len = 0 };
            return wire.UI_FATAL;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Bash"} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{
            .root = root_buffer[0..root_len],
            .shell = .unrestricted,
        },
        .allowed_tools = &.{"Bash"},
    });
    defer native_session.destroy() catch unreachable;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .direct_decision_publishes_for_test = true,
    };
    defer fake.permission_state.deinit();
    Probe.calls = 0;
    fake.run_thread = std.Thread.getCurrentId();
    defer fake.run_thread = null;

    const Worker = struct {
        decided_pending: bool = true,
        prompt_error: ?anyerror = null,

        fn run(self: *@This(), session: *AbiSession) void {
            _ = AbiSession.permissionCallDecisionOverride(session, "call-worker", "Bash", "{}", .undecided);
            self.decided_pending = session.pending_permission != null;
            const request = ui_request.UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
            var response: ui_request.UiResponse = undefined;
            _ = AbiSession.requestUi(session, .{ .session_id = session.core_session.session_id, .run_id = 1 }, std.testing.allocator, &request, &response) catch |err| {
                self.prompt_error = err;
            };
        }
    };
    var worker = Worker{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, &fake });
    thread.join();
    try std.testing.expect(!worker.decided_pending);
    try std.testing.expectEqual(@as(?anyerror, error.PermissionCallUnidentified), worker.prompt_error);
    try std.testing.expectEqual(@as(usize, 0), Probe.calls);
    try std.testing.expect(fake.pending_permission == null);
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));

    _ = AbiSession.permissionCallDecisionOverride(&fake, "call-run-thread", "Bash", "{}", .undecided);
    try std.testing.expect(fake.pending_permission != null);
}

const Issue1557Fixture = struct {
    tmp: std.testing.TmpDir,
    native_runtime: *core.agent_session.AgentRuntime,
    native_session: *core.agent_session.AgentSession,
    fake: AbiSession,
    event_ctx: u8 = 0,
    run: core.agent_session.AdmittedRun,

    fn init(self: *Issue1557Fixture, parent_call: []const u8, parent_tool: []const u8) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const root_len = try self.tmp.dir.realPath(std.testing.io, &root_buffer);
        self.native_runtime = try core.agent_session.AgentRuntime.create(std.testing.allocator, .{ .builtin_tools = &.{"Read"} });
        errdefer self.native_runtime.destroy() catch unreachable;
        self.native_session = try self.native_runtime.createSession(.{
            .provider_kind = .anthropic,
            .api_key = "test-key",
            .model = "test-model",
            .workspace = .{ .root = root_buffer[0..root_len], .shell = .unrestricted },
            .allowed_tools = &.{"Read"},
        });
        errdefer self.native_session.destroy() catch unreachable;
        const a = self.native_session.allocator;
        const blocks = try a.alloc(core.message.Block, 1);
        errdefer a.free(blocks);
        const id_owned = try a.dupe(u8, parent_call);
        errdefer a.free(id_owned);
        const name_owned = try a.dupe(u8, parent_tool);
        errdefer a.free(name_owned);
        const input_owned = try a.dupe(u8, "{}");
        errdefer a.free(input_owned);
        blocks[0] = .{ .tool_use = .{ .id = id_owned, .name = name_owned, .input = input_owned } };
        try self.native_session.conversation.append(.{ .role = .assistant, .blocks = blocks });
        self.fake = AbiSession{
            .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
            .callback_status = .init(wire.STATUS_OK),
            .facade_poisoned = .init(false),
            .core_session = self.native_session,
            .run_thread = std.Thread.getCurrentId(),
            .direct_decision_publishes_for_test = true,
        };
        self.fake.permission_audit = try session_permission.AuditTrail.init(std.testing.allocator);
        self.event_ctx = 0;
        self.run = try self.native_session.admitRun(1, TestEventSink.sink(&self.event_ctx));
    }

    fn deinit(self: *Issue1557Fixture) void {
        _ = self.run.finishWithoutConversation() catch {};
        self.fake.clearStagedPermission();
        if (self.fake.permission_audit) |*audit| audit.deinit();
        self.fake.permission_state.deinit();
        self.native_session.destroy() catch unreachable;
        self.native_runtime.destroy() catch unreachable;
        self.tmp.cleanup();
    }

    fn publish(self: *Issue1557Fixture, id: []const u8, tool: []const u8, allowed: bool) bool {
        return self.fake.publishStagedPermission(self.native_session.session_id, 1, .{ .policy_decision = .{
            .trace_id = [_]u8{0} ** 12,
            .depth = 0,
            .id = id,
            .tool = tool,
            .decision = if (allowed) "allow" else "deny",
            .source = "permission_chain",
            .allowed = allowed,
        } });
    }
};

test "issue #1557: a foreground sub-agent's decision inside a Skill frame does not poison the Run at the parent's next unknown-tool refusal" {
    var fixture: Issue1557Fixture = undefined;
    try fixture.init("toolu_unknown", "NoSuchTool");
    defer fixture.deinit();
    const tools = [_][]const u8{"Read"};
    const frame = try policy_frame.PolicyFrame.createRoot(std.testing.allocator, &tools, .unrestricted, .default, .{ .alloc = std.testing.allocator });
    defer frame.release();
    const run_resources = try RunResources.create(&fixture.fake, null, null, null);
    defer run_resources.release();
    var sub_agent_permission = fixture.native_session.permission_ctx.scopedDerive(null);
    sub_agent_permission.decision_override = .{ .ctx = run_resources, .decideFn = RunResources.decide, .decideCallFn = RunResources.decideCall };
    const skill_resources = try @import("child_tool_policy.zig").Resources.capture(run_resources.lease(), frame, null, &.{}, &sub_agent_permission);
    defer skill_resources.release();
    sub_agent_permission.tool_call_id = "toolu_child_read";
    _ = core.permission.checkPermission(&sub_agent_permission, "Read", "{\"file_path\":\"b.txt\"}");
    try std.testing.expect(fixture.fake.staged_permission_provenance == null);

    try std.testing.expect(fixture.publish("toolu_unknown", "NoSuchTool", false));
    try std.testing.expectEqual(wire.STATUS_OK, fixture.fake.callback_status.load(.acquire));
    try std.testing.expect(fixture.fake.staged_permission_provenance == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.fake.permission_audit.?.count());
}

test "issue #1557: a sub-agent's staged Read is dropped at the parent's own Read event under another call id, so the parent's call carries none of the sub-agent's provenance" {
    var fixture: Issue1557Fixture = undefined;
    try fixture.init("toolu_parent_read", "Read");
    defer fixture.deinit();
    _ = AbiSession.permissionCallDecisionOverride(&fixture.fake, "toolu_child_read", "Read", "{\"file_path\":\"child.txt\"}", .undecided);
    try std.testing.expect(fixture.fake.staged_permission_provenance != null);

    try std.testing.expect(fixture.publish("toolu_parent_read", "Read", true));
    try std.testing.expectEqual(wire.STATUS_OK, fixture.fake.callback_status.load(.acquire));
    try std.testing.expect(fixture.fake.staged_permission_provenance == null);
    try std.testing.expectEqual(@as(usize, 0), fixture.fake.permission_audit.?.count());
}

test "Revision 31 AgentCore allow_tool and deny_tool are kept for the whole Tool at once, below the Core safety ceiling and across modes" {
    const Probe = struct {
        var calls: usize = 0;
        var answer: []const u8 = "allow_tool";
        var response_buffer: [512]u8 = undefined;
        var last_responses: [256]u8 = undefined;
        var last_responses_len: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, request_view: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            const result = out orelse return wire.UI_FATAL;
            const request_len = std.math.cast(usize, request_view.len) orelse return wire.UI_FATAL;
            const request_bytes = (request_view.ptr orelse return wire.UI_FATAL)[0..request_len];
            var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, request_bytes, .{}) catch
                return wire.UI_FATAL;
            defer parsed.deinit();
            const root = parsed.value.object;
            const responses = std.json.Stringify.valueAlloc(std.heap.c_allocator, root.get("responses").?, .{}) catch return wire.UI_FATAL;
            defer std.heap.c_allocator.free(responses);
            if (responses.len > last_responses.len) return wire.UI_FATAL;
            @memcpy(last_responses[0..responses.len], responses);
            last_responses_len = responses.len;
            const encoded = std.fmt.bufPrint(
                &response_buffer,
                "{{\"permission\":\"{s}\",\"request_id\":\"{s}\",\"policy_generation\":{d}}}",
                .{ answer, root.get("request_id").?.string, root.get("policy_generation").?.integer },
            ) catch return wire.UI_FATAL;
            result.* = .{ .ptr = encoded.ptr, .len = encoded.len };
            return wire.UI_ANSWERED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}

        fn lastResponses() []const u8 {
            return last_responses[0..last_responses_len];
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{ "Write", "Edit" } },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root_buffer[0..root_len], .shell = .unrestricted },
        .allowed_tools = &.{ "Write", "Edit" },
    });
    defer native_session.destroy() catch unreachable;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
    };
    defer fake.permission_state.deinit();
    native_session.permission_ctx.session_rules = &native_session.session_rules;
    native_session.permission_ctx.publishes_policy_decision = true;
    native_session.permission_ctx.decision_override = .{
        .ctx = &fake,
        .decideFn = AbiSession.permissionDecisionOverride,
    };
    Probe.calls = 0;

    const Ask = struct {
        var next_id: usize = 0;

        fn answer(session: *AbiSession, tool: []const u8, args: []const u8) !ui_request.UiResponse {
            const a = session.core_session.allocator;
            next_id += 1;
            const id_owned = try std.fmt.allocPrint(a, "call-{d}", .{next_id});
            errdefer a.free(id_owned);
            const name_owned = try a.dupe(u8, tool);
            errdefer a.free(name_owned);
            const input_owned = try a.dupe(u8, args);
            errdefer a.free(input_owned);
            const blocks = try a.alloc(core.message.Block, 1);
            errdefer a.free(blocks);
            blocks[0] = .{ .tool_use = .{ .id = id_owned, .name = name_owned, .input = input_owned } };
            try session.core_session.conversation.append(.{ .role = .assistant, .blocks = blocks });
            try std.testing.expectEqual(core.permission.PermissionResult.ask, core.permission.checkPermission(&session.core_session.permission_ctx, tool, args));
            var response: ui_request.UiResponse = undefined;
            const req = ui_request.UiRequest{ .permission = .{ .tool = tool, .args = args } };
            try std.testing.expectEqual(
                ui_request.RequestOutcome.answered,
                try AbiSession.requestUi(session, .{ .session_id = session.core_session.session_id, .run_id = 1 }, std.testing.allocator, &req, &response),
            );
            return response;
        }
    };

    Probe.answer = "allow_tool";
    const allowed = try Ask.answer(&fake, "Write", "{\"file_path\":\"a.txt\",\"content\":\"one\"}");
    try std.testing.expect(allowed == .permission and allowed.permission == .allow_once);
    try std.testing.expectEqualStrings("[\"deny_once\",\"deny_session\",\"allow_once\",\"allow_session\",\"deny_tool\",\"allow_tool\"]", Probe.lastResponses());
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&native_session.permission_ctx, "Write", "{\"file_path\":\"b.txt\",\"content\":\"two\"}"),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);

    Probe.answer = "allow_once";
    _ = try Ask.answer(&fake, "Write", "{\"file_path\":\".git/config\",\"content\":\"x\"}");
    try std.testing.expectEqual(@as(usize, 2), Probe.calls);
    try std.testing.expectEqualStrings("[\"deny_once\",\"deny_session\",\"allow_once\",\"deny_tool\"]", Probe.lastResponses());

    Probe.answer = "deny_tool";
    const denied = try Ask.answer(&fake, "Edit", "{\"file_path\":\"a.txt\",\"old_string\":\"one\",\"new_string\":\"uno\"}");
    try std.testing.expect(denied == .permission and denied.permission == .deny_once);
    try std.testing.expectEqual(@as(usize, 3), Probe.calls);
    for ([_]core.types.PermissionMode{ .accept_edits, .bypass_permissions }) |mode| {
        native_session.permission_ctx.setMode(mode);
        try std.testing.expectEqual(
            core.permission.PermissionResult.deny,
            core.permission.checkPermission(&native_session.permission_ctx, "Edit", "{\"file_path\":\"b.txt\",\"old_string\":\"two\",\"new_string\":\"dos\"}"),
        );
    }
    try std.testing.expectEqual(@as(usize, 3), Probe.calls);
}

test "Revision 17 AgentCore allow_session on Write covers later writes to the same file" {
    const Probe = struct {
        var calls: usize = 0;
        var response_buffer: [1024]u8 = undefined;
        var last_request: [8192]u8 = undefined;
        var last_request_len: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, request_view: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            const result = out orelse return wire.UI_FATAL;
            const request_len = std.math.cast(usize, request_view.len) orelse return wire.UI_FATAL;
            const request_bytes = (request_view.ptr orelse return wire.UI_FATAL)[0..request_len];
            if (request_bytes.len > last_request.len) return wire.UI_FATAL;
            @memcpy(last_request[0..request_bytes.len], request_bytes);
            last_request_len = request_bytes.len;
            var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, request_bytes, .{}) catch
                return wire.UI_FATAL;
            defer parsed.deinit();
            const root = parsed.value.object;
            const candidate = root.get("candidate").?.object;
            const encoded = std.fmt.bufPrint(
                &response_buffer,
                "{{\"permission\":\"allow_session\",\"request_id\":\"{s}\",\"policy_generation\":{d},\"rule_id\":\"{s}\"}}",
                .{ root.get("request_id").?.string, root.get("policy_generation").?.integer, candidate.get("rule_id").?.string },
            ) catch return wire.UI_FATAL;
            result.* = .{ .ptr = encoded.ptr, .len = encoded.len };
            return wire.UI_ANSWERED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}

        fn lastRequest() []const u8 {
            return last_request[0..last_request_len];
        }
    };
    const ToolCall = struct {
        fn append(session: *core.agent_session.AgentSession, id: []const u8, name: []const u8, input: []const u8) !void {
            const a = session.allocator;
            const id_owned = try a.dupe(u8, id);
            errdefer a.free(id_owned);
            const name_owned = try a.dupe(u8, name);
            errdefer a.free(name_owned);
            const input_owned = try a.dupe(u8, input);
            errdefer a.free(input_owned);
            const blocks = try a.alloc(core.message.Block, 1);
            errdefer a.free(blocks);
            blocks[0] = .{ .tool_use = .{ .id = id_owned, .name = name_owned, .input = input_owned } };
            try session.conversation.append(.{ .role = .assistant, .blocks = blocks });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{ "Write", "Edit" } },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root_buffer[0..root_len], .shell = .unrestricted },
        .allowed_tools = &.{ "Write", "Edit" },
    });
    defer native_session.destroy() catch unreachable;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
        .direct_decision_publishes_for_test = true,
    };
    defer fake.permission_state.deinit();
    Probe.calls = 0;

    const first = "{\"file_path\":\"notes.txt\",\"content\":\"one\"}";
    try ToolCall.append(native_session, "write-1", "Write", first);
    try std.testing.expect(AbiSession.permissionDecisionOverride(&fake, "Write", first, .undecided) == null);
    var response: ui_request.UiResponse = undefined;
    const first_request = ui_request.UiRequest{ .permission = .{ .tool = "Write", .args = first } };
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{ .session_id = native_session.session_id, .run_id = 1 }, std.testing.allocator, &first_request, &response),
    );
    try std.testing.expect(response == .permission and response.permission == .allow_once);
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);

    // The Host was told which file the answer covers: the path Write opens.
    const expected_target = (try core.tool_file_target.resolve(
        std.testing.allocator,
        .write,
        first,
        fake.fileTargetContext(),
    )).?;
    defer std.testing.allocator.free(expected_target);
    const expected_object = try std.json.Stringify.valueAlloc(
        std.testing.allocator,
        .{ .scope = "file_target", .target = expected_target },
        .{},
    );
    defer std.testing.allocator.free(expected_object);
    const fragment = expected_object[1 .. expected_object.len - 1];
    try std.testing.expect(std.mem.indexOf(u8, Probe.lastRequest(), fragment) != null);

    // The next write to the same file, with new content and spelled through
    // the Workspace root, is decided before the callback.
    const later = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"content\":\"two\",\"file_path\":{f}}}",
        .{std.json.fmt(expected_target, .{})},
    );
    defer std.testing.allocator.free(later);
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        AbiSession.permissionDecisionOverride(&fake, "Write", later, .undecided).?,
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    // Another file, and the same file through Edit, still go to the Host.
    try std.testing.expect(AbiSession.permissionDecisionOverride(
        &fake,
        "Write",
        "{\"file_path\":\"other.txt\",\"content\":\"one\"}",
        .undecided,
    ) == null);
    try std.testing.expect(AbiSession.permissionDecisionOverride(
        &fake,
        "Edit",
        "{\"file_path\":\"notes.txt\",\"old_string\":\"one\",\"new_string\":\"two\"}",
        .undecided,
    ) == null);

    // The tool reads its top-level `file_path` structurally (#494): a key
    // that only looks like `file_path` inside another key names nothing, so
    // this call writes notes.txt and the file grant covers it.
    const escaped_key = "{\"a\\\"file_path\":\"elsewhere.txt\",\"file_path\":\"notes.txt\",\"content\":\"x\"}";
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        AbiSession.permissionDecisionOverride(&fake, "Write", escaped_key, .undecided).?,
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);

    // A call that names no file the tool could open gets only the
    // exact-argument candidate.
    const ambiguous = "{\"file_path\":\"notes\\u0000.txt\",\"content\":\"x\"}";
    try ToolCall.append(native_session, "write-2", "Write", ambiguous);
    try std.testing.expect(AbiSession.permissionDecisionOverride(&fake, "Write", ambiguous, .undecided) == null);
    const ambiguous_request = ui_request.UiRequest{ .permission = .{ .tool = "Write", .args = ambiguous } };
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{ .session_id = native_session.session_id, .run_id = 1 }, std.testing.allocator, &ambiguous_request, &response),
    );
    try std.testing.expectEqual(@as(usize, 2), Probe.calls);
    try std.testing.expect(std.mem.indexOf(u8, Probe.lastRequest(), "\"scope\":\"exact_arguments\",\"target\":null") != null);
    // That exact grant still covers only its identical call.
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        AbiSession.permissionDecisionOverride(&fake, "Write", ambiguous, .undecided).?,
    );
    try std.testing.expectEqual(@as(usize, 2), fake.permission_state.ruleCount());
}

test "Revision 6 MCP schema denial precedes Permission callback eligibility" {
    const fixture = core.mcp_test_support;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    var server = fixture.Server{};
    const binding = [_]u8{0x72} ** 32;
    const specs = [_]mcp_catalog.ServerSpec{.{
        .binding = binding,
        .namespace = "weather",
        .connector = server.connector(),
        .transport = .stdio,
        .client = .{ .name = "agentcore-test", .version = "1" },
    }};
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x73} ** 32,
        ),
        .materializations = undefined,
        .mcp_manager = try mcp_catalog.Manager.init(std.testing.allocator, &specs, .{}),
    };
    defer {
        if (runtime.mcp_manager) |*manager| manager.deinit();
        runtime.mcp_manager = null;
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    try std.testing.expectEqual(@as(u64, 1), try runtime.mcp_manager.?.refresh());
    const session = try buildAbiSession(&runtime, .{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .workspace_scope_id = [_]u8{0} ** 64,
        .skill_binding = null,
        .mcp_selectors = &.{.{
            .server_binding_identity = binding,
            .tool_name = "weather",
        }},
    });
    defer {
        session.active_mcp_environment = null;
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = sessionDestroy(session.handle(), &diagnostic);
        bufferRelease(&diagnostic);
        std.debug.assert(status == wire.STATUS_OK);
    }
    var permission_run_view = (try session.materializeMcpRunView()).?;
    defer permission_run_view.deinit();
    var active_mcp_environment = try mcp_session.Environment.init(
        std.testing.allocator,
        &permission_run_view,
        session.core_session.tools.definitions,
        session.core_session.tools.dispatcher(),
        null,
    );
    defer active_mcp_environment.deinit();
    session.active_mcp_environment = &active_mcp_environment;
    session.run_thread = std.Thread.getCurrentId();
    defer session.run_thread = null;
    session.core_session.permission_ctx.publishes_policy_decision = true;
    const model_name = session.mcp_selection.?.entries[0].model_name;
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(
            &session.core_session.permission_ctx,
            model_name,
            "[]",
        ),
    );
    try std.testing.expect(session.pending_permission == null);
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(
            &session.core_session.permission_ctx,
            model_name,
            "{\"city\":7}",
        ),
    );
    try std.testing.expect(session.pending_permission != null);
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(
            &session.core_session.permission_ctx,
            model_name,
            "{\"city\":\"Paris\"}",
        ),
    );
    const pending = session.pending_permission.?;
    try std.testing.expectEqual(session_permission.ToolNamespace.mcp, pending.tool_namespace);
    try std.testing.expectEqualStrings("weather", pending.tool_name);
    try std.testing.expectEqualSlices(
        u8,
        &session.mcp_selection.?.entries[0].permissionIdentity().binding,
        &pending.binding,
    );
    // This focused rule projection check runs outside a real admitted tool
    // call, so temporarily disable provenance recording; production explicit
    // decisions still require the real tool_call identity and fail closed.
    const saved_audit = session.permission_audit;
    session.permission_audit = null;
    defer session.permission_audit = saved_audit;
    try session.updatePermissionRules(.{
        .allow = &.{"mcp__weather__weather"},
    });
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(
            &session.core_session.permission_ctx,
            model_name,
            "{\"city\":\"Paris\"}",
        ),
    );
    try session.updatePermissionRules(.{
        .ask = &.{"mcp__weather"},
    });
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(
            &session.core_session.permission_ctx,
            model_name,
            "{\"city\":\"Paris\"}",
        ),
    );
    try session.updatePermissionRules(.{
        .deny = &.{"mcp__weather__*"},
    });
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(
            &session.core_session.permission_ctx,
            model_name,
            "{\"city\":\"Paris\"}",
        ),
    );
    try session.updatePermissionRules(.{});
    const ModeCase = struct {
        mode: core.types.PermissionMode,
        expected: core.permission.PermissionResult,
    };
    for ([_]ModeCase{
        .{ .mode = .accept_edits, .expected = .ask },
        .{ .mode = .auto, .expected = .allow },
        .{ .mode = .dont_ask, .expected = .deny },
        .{ .mode = .bypass_permissions, .expected = .allow },
    }) |case| {
        session.core_session.permission_ctx.setMode(case.mode);
        try std.testing.expectEqual(
            case.expected,
            core.permission.checkPermission(
                &session.core_session.permission_ctx,
                model_name,
                "{\"city\":\"Paris\"}",
            ),
        );
    }
    // A mode the Session's settings disable, put on the context past every
    // setter, is decided as `default`: the external fallback reads the
    // effective mode, so bypass asks instead of allowing (the twin is the
    // bypass case above, with no such settings).
    const no_rules: []const core.permission_settings.Rule = &.{};
    const disabling_layers = [_]core.permission_settings.Layer{.{
        .source = .host,
        .allow = no_rules,
        .ask = no_rules,
        .deny = no_rules,
        .disable_bypass_permissions_mode = true,
        .disable_auto_mode = true,
    }};
    const disabling = core.permission_settings.MergedSettings{ .layers = &disabling_layers, .allocator = std.testing.allocator };
    try std.testing.expect(session.core_session.permission_ctx.settings == null);
    session.core_session.permission_ctx.settings = &disabling;
    defer session.core_session.permission_ctx.settings = null;
    for ([_]core.types.PermissionMode{ .bypass_permissions, .bypass, .auto }) |mode| {
        session.core_session.permission_ctx.setMode(mode);
        try std.testing.expectEqual(
            core.permission.PermissionResult.ask,
            core.permission.checkPermission(
                &session.core_session.permission_ctx,
                model_name,
                "{\"city\":\"Paris\"}",
            ),
        );
    }
    session.core_session.permission_ctx.setMode(.default);
}

test "Revision 6 MCP view update is idle atomic and invalidates schema-bound grants" {
    const fixture = core.mcp_test_support;
    const Cleanup = struct {
        fn session(value: *AbiSession) void {
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            const status = sessionDestroy(value.handle(), &diagnostic);
            bufferRelease(&diagnostic);
            std.debug.assert(status == wire.STATUS_OK);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    var server = fixture.Server{};
    const binding = [_]u8{0x74} ** 32;
    const specs = [_]mcp_catalog.ServerSpec{.{
        .binding = binding,
        .namespace = "weather",
        .connector = server.connector(),
        .transport = .stdio,
        .client = .{ .name = "agentcore-test", .version = "1" },
    }};
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x75} ** 32,
        ),
        .materializations = undefined,
        .mcp_manager = try mcp_catalog.Manager.init(std.testing.allocator, &specs, .{}),
    };
    defer {
        if (runtime.mcp_manager) |*manager| manager.deinit();
        runtime.mcp_manager = null;
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    try std.testing.expectEqual(@as(u64, 1), try runtime.mcp_manager.?.refresh());
    const selectors = [_]mcp_session.Selector{.{
        .server_binding_identity = binding,
        .tool_name = "weather",
    }};
    const session = try buildAbiSession(&runtime, .{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .workspace_scope_id = [_]u8{0} ** 64,
        .skill_binding = null,
        .mcp_selectors = &selectors,
    });
    defer Cleanup.session(session);
    const old_model_name = try std.testing.allocator.dupe(
        u8,
        session.mcp_selection.?.entries[0].model_name,
    );
    defer std.testing.allocator.free(old_model_name);
    const old_identity = session.mcp_selection.?.entries[0].permissionIdentity();
    const digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"city\":\"Paris\"}",
        .{},
    );
    _ = try session.permission_state.remember(
        .allow_session,
        (try session_permission.deriveRuleCandidate(old_identity, digest)).?,
        session.policy_generation,
    );
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());

    session.call_state = .running;
    try std.testing.expectError(
        error.SessionBusy,
        session.updateMcpSelection(&selectors, .fresh),
    );
    session.call_state = .idle;
    try std.testing.expectEqual(@as(u64, 1), session.catalog_generation);
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    const missing_selectors = [_]mcp_session.Selector{.{
        .server_binding_identity = binding,
        .tool_name = "missing",
    }};
    try std.testing.expectError(
        error.InvalidSelection,
        session.updateMcpSelection(&missing_selectors, .fresh),
    );
    try std.testing.expectEqual(@as(u64, 1), session.catalog_generation);
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());

    server.input_schema_json =
        "{\"type\":\"object\",\"properties\":{\"country\":{\"type\":\"string\"}},\"required\":[\"country\"],\"additionalProperties\":false}";
    try std.testing.expectEqual(@as(u64, 2), try runtime.mcp_manager.?.refresh());
    try session.updateMcpSelection(&selectors, .fresh);
    try std.testing.expectEqual(@as(u64, 2), session.catalog_generation);
    try std.testing.expectEqualStrings(old_model_name, session.mcp_selection.?.entries[0].model_name);
    try std.testing.expect(!std.mem.eql(
        u8,
        &old_identity.binding,
        &session.mcp_selection.?.entries[0].permissionIdentity().binding,
    ));
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expectEqual(@as(u32, 1), session.invalidated_mcp_bindings);
    try std.testing.expectEqual(session_authority.RestoreHealth.degraded, session.restore_health);
    var changed_run_view = (try session.materializeMcpRunView()).?;
    defer changed_run_view.deinit();
    try std.testing.expect(changed_run_view.validatesInvocation(
        old_model_name,
        "{\"country\":\"France\"}",
    ));
    try std.testing.expect(changed_run_view.validatesInvocation(
        old_model_name,
        "{\"city\":\"Paris\"}",
    ));

    // A newer Runtime generation is built off-side. If its durable MCP +
    // Permission replacement cannot fit, the Session keeps generation 2,
    // its old immutable view/root, and its exact usage.
    const before_root = session.policy_root;
    const before_usage = try session.measureDurableUsage();
    const minimum_reserve: u64 = 64 + 64 + 128;
    const tight_profile = session_budget.Profile{
        .hard_bytes = before_usage.total_bytes + minimum_reserve,
        .soft_bytes = before_usage.total_bytes + minimum_reserve - 1,
        .input_cap_bytes = 64,
        .provider_request_cap_bytes = 64,
        .provider_result_cap_bytes = 64,
        .tool_result_cap_bytes = 32,
        .mcp_result_cap_bytes = 32,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    session.budget_state = try session_budget.SessionState.init(tight_profile);
    try session.budget_state.updateUsage(before_usage.total_bytes);
    server.tool_name = "weather_forecast_extended";
    try std.testing.expectEqual(@as(u64, 3), try runtime.mcp_manager.?.refresh());
    const larger_selectors = [_]mcp_session.Selector{.{
        .server_binding_identity = binding,
        .tool_name = "weather_forecast_extended",
    }};
    try std.testing.expectError(
        error.CheckpointBudgetRequired,
        session.updateMcpSelection(&larger_selectors, .fresh),
    );
    try std.testing.expectEqual(@as(u64, 2), session.catalog_generation);
    try std.testing.expect(session.policy_root == before_root);
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expectEqual(
        before_usage.total_bytes,
        session.budget_state.durable_usage_bytes,
    );
    try std.testing.expectEqual(
        session_budget.Outcome.budget_required,
        session.budget_state.last_outcome,
    );
}

test "checkpoint restores compatible MCP view and exact Session grant" {
    const fixture = core.mcp_test_support;
    const Cleanup = struct {
        fn session(value: *AbiSession) void {
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            const status = sessionDestroy(value.handle(), &diagnostic);
            bufferRelease(&diagnostic);
            std.debug.assert(status == wire.STATUS_OK);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    var server = fixture.Server{};
    var calendar_server = fixture.Server{ .tool_name = "events" };
    const binding = [_]u8{0x76} ** 32;
    const calendar_binding = [_]u8{0x78} ** 32;
    const specs = [_]mcp_catalog.ServerSpec{
        .{
            .binding = binding,
            .namespace = "weather",
            .connector = server.connector(),
            .transport = .stdio,
            .client = .{ .name = "agentcore-test", .version = "1" },
        },
        .{
            .binding = calendar_binding,
            .namespace = "calendar",
            .connector = calendar_server.connector(),
            .transport = .stdio,
            .client = .{ .name = "agentcore-test", .version = "1" },
        },
    };
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x77} ** 32,
        ),
        .materializations = undefined,
        .mcp_manager = try mcp_catalog.Manager.init(std.testing.allocator, &specs, .{}),
    };
    defer {
        if (runtime.mcp_manager) |*manager| manager.deinit();
        runtime.mcp_manager = null;
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    try std.testing.expectEqual(@as(u64, 1), try runtime.mcp_manager.?.refresh());
    var workspace = try skill_catalog_handles.CanonicalWorkspace.init(
        std.testing.allocator,
        cwd,
        cwd,
    );
    defer workspace.deinit();
    const scope_id = try runtime.catalogs.scopeId(&workspace);
    const selectors = [_]mcp_session.Selector{.{
        .server_binding_identity = binding,
        .tool_name = "weather",
    }};
    const original = try buildAbiSession(&runtime, .{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "old-key",
        .model = "checkpoint-model",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .workspace_scope_id = scope_id,
        .skill_binding = null,
        .mcp_selectors = &selectors,
    });
    var original_live = true;
    defer if (original_live) Cleanup.session(original);
    try original.core_session.conversation.appendText(.user, "restore MCP authority safely");
    const arguments_json = "{\"city\":\"Paris\"}";
    const digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        arguments_json,
        .{},
    );
    const original_entry = &original.mcp_selection.?.entries[0];
    _ = try original.permission_state.remember(
        .allow_session,
        (try session_permission.deriveRuleCandidate(
            original_entry.permissionIdentity(),
            digest,
        )).?,
        original.policy_generation,
    );
    const expected_model_name = try std.testing.allocator.dupe(u8, original_entry.model_name);
    defer std.testing.allocator.free(expected_model_name);
    const expected_permission_binding = original_entry.permissionIdentity().binding;
    var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer checkpoint.deinit();
    const limits = session_checkpoint.Limits{
        .hard_bytes = 1024 * 1024,
        .chunk_bytes = 37,
    };
    _ = try original.exportCheckpoint(limits, checkpoint.sink());
    var decoded = try session_checkpoint.decodeFromSource(
        std.testing.allocator,
        checkpoint.source(),
        limits,
    );
    defer decoded.deinit();
    try std.testing.expect(decoded.mcp_state.len != 0);
    var decoded_mcp = (try mcp_checkpoint.decode(
        std.testing.allocator,
        decoded.mcp_state,
    )).?;
    defer decoded_mcp.deinit();
    try std.testing.expectEqual(@as(usize, 1), decoded_mcp.entries.len);
    try std.testing.expectEqualStrings("weather", decoded_mcp.entries[0].tool_name);
    Cleanup.session(original);
    original_live = false;

    const restore_config = RestoreHostConfig{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "current-key",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .mcp_selectors = &selectors,
        .workspace_scope_id = scope_id,
        .run_control = .{},
    };
    var no_binding: ?SkillBinding = null;
    const restored = try restoreCheckpoint(
        &runtime,
        restore_config,
        &no_binding,
        checkpoint.source(),
        limits,
    );
    var restored_live = true;
    defer if (restored_live) Cleanup.session(restored.session);
    try std.testing.expectEqual(session_authority.RestoreHealth.complete, restored.report.health);
    try std.testing.expectEqual(@as(u32, 1), restored.report.mcp_bindings_restored);
    try std.testing.expectEqual(@as(u32, 0), restored.report.mcp_bindings_invalidated);
    try std.testing.expectEqual(@as(u32, 1), restored.report.permission_rules_restored);
    try std.testing.expectEqual(@as(u32, 0), restored.report.permission_rules_invalidated);
    try std.testing.expectEqual(@as(u64, 1), restored.report.catalog_generation);
    // The current Runtime exposes additional MCP authority, but restore
    // reconstructs only the checkpoint selection and never auto-enables it.
    try std.testing.expectEqual(@as(usize, 1), restored.session.mcp_selection.?.entries.len);
    try std.testing.expect(
        restored.session.mcp_selection.?.findCanonicalTool(
            &calendar_binding,
            "events",
        ) == null,
    );
    try std.testing.expectEqualStrings(
        expected_model_name,
        restored.session.mcp_selection.?.entries[0].model_name,
    );
    try std.testing.expectEqual(
        session_permission.Decision.allow,
        (try restored.session.permission_state.decide(
            restored.session.mcp_selection.?.entries[0].permissionIdentity(),
            .{ .arguments_digest = digest },
            .undecided,
            .{ .decision = .ask, .source = .mode_fallback },
        )).decision,
    );
    try std.testing.expectEqual(@as(usize, 1), restored.session.core_session.conversation.len());
    try std.testing.expect(restored.session.core_session.credential.matches("current-key"));

    Cleanup.session(restored.session);
    restored_live = false;
    server.input_schema_json =
        "{\"type\":\"object\",\"properties\":{\"country\":{\"type\":\"string\"}},\"required\":[\"country\"],\"additionalProperties\":false}";
    try std.testing.expectEqual(@as(u64, 2), try runtime.mcp_manager.?.refresh());
    const changed = try restoreCheckpoint(
        &runtime,
        restore_config,
        &no_binding,
        checkpoint.source(),
        limits,
    );
    defer Cleanup.session(changed.session);
    try std.testing.expectEqual(session_authority.RestoreHealth.degraded, changed.report.health);
    try std.testing.expectEqual(@as(u32, 0), changed.report.mcp_bindings_restored);
    try std.testing.expectEqual(@as(u32, 1), changed.report.mcp_bindings_invalidated);
    try std.testing.expectEqual(@as(u32, 0), changed.report.permission_rules_restored);
    try std.testing.expectEqual(@as(u32, 1), changed.report.permission_rules_invalidated);
    try std.testing.expectEqual(@as(u64, 2), changed.report.catalog_generation);
    try std.testing.expectEqual(@as(usize, 0), changed.session.mcp_selection.?.entries.len);
    try std.testing.expectEqual(@as(usize, 1), changed.session.core_session.conversation.len());
    try std.testing.expectEqual(@as(usize, 2), changed.report.issues.len);
    var saw_permission_issue = false;
    var saw_mcp_issue = false;
    for (changed.report.issues) |issue| switch (issue.subsystem) {
        .permission => {
            saw_permission_issue = true;
            try std.testing.expectEqual(
                session_authority.AuthorityIssueReason.unavailable,
                issue.reason,
            );
            try std.testing.expectEqualStrings("weather", issue.canonical_name);
            try std.testing.expectEqualSlices(
                u8,
                &expected_permission_binding,
                &issue.authority_binding,
            );
        },
        .mcp => {
            saw_mcp_issue = true;
            try std.testing.expectEqual(
                session_authority.AuthorityIssueReason.schema_changed,
                issue.reason,
            );
            try std.testing.expectEqualStrings("weather", issue.canonical_name);
            try std.testing.expectEqualSlices(
                u8,
                &binding,
                &issue.server_binding_identity,
            );
        },
        .skill => return error.TestUnexpectedResult,
    };
    try std.testing.expect(saw_permission_issue and saw_mcp_issue);
    var changed_description = try changed.session.describe(std.testing.allocator);
    defer changed_description.deinit();
    try std.testing.expectEqual(@as(usize, 2), changed_description.authority_issues.len);
    try std.testing.expectEqualSlices(
        u8,
        &changed.report.issues[0].issue_id,
        &changed_description.authority_issues[0].issue_id,
    );
    try std.testing.expectEqual(@as(usize, 0), changed_description.mcp_tools.len);
}

/// #389 fixture: one server binding whose configuration the tests replace.
const EndpointSwapFixture = struct {
    const fixture = core.mcp_test_support;
    const binding = [_]u8{0x7a} ** 32;
    const fingerprint_a = [_]u8{0xa0} ** 32;
    const fingerprint_b = [_]u8{0xb0} ** 32;
    const fingerprint_c = [_]u8{0xc0} ** 32;
    const arguments_json = "{\"city\":\"Paris\"}";
    const selectors = [_]mcp_session.Selector{.{
        .server_binding_identity = binding,
        .tool_name = "weather",
    }};

    native_runtime: *core.agent_session.AgentRuntime,
    runtime: AbiRuntime,
    endpoint_a: fixture.Server = .{},
    endpoint_b: fixture.Server = .{},
    revision: u64 = 0,

    fn init(self: *EndpointSwapFixture) !void {
        self.* = .{
            .native_runtime = try core.agent_session.AgentRuntime.create(
                std.testing.allocator,
                .{ .builtin_tools = &.{} },
            ),
            .runtime = undefined,
        };
        errdefer self.native_runtime.destroy() catch unreachable;
        self.runtime = .{
            .core_runtime = self.native_runtime,
            .host_tools = &.{},
            .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
                std.testing.allocator,
                [_]u8{0x7b} ** 32,
            ),
            .materializations = undefined,
            .mcp_manager = try mcp_catalog.Manager.init(std.testing.allocator, &.{}, .{}),
        };
    }

    fn deinit(self: *EndpointSwapFixture) void {
        if (self.runtime.mcp_manager) |*manager| manager.deinit();
        self.runtime.mcp_manager = null;
        self.runtime.catalogs.tryBeginDestroy() catch unreachable;
        self.runtime.catalogs.finishDestroy();
        self.native_runtime.destroy() catch unreachable;
    }

    /// Point the binding at `endpoint` under `fingerprint` as a newer
    /// desired revision.
    fn apply(
        self: *EndpointSwapFixture,
        endpoint: *fixture.Server,
        fingerprint: [32]u8,
        timeout_ms: u32,
    ) !void {
        try self.applyNamed(endpoint, fingerprint, timeout_ms, "weather");
    }

    fn applyNamed(
        self: *EndpointSwapFixture,
        endpoint: *fixture.Server,
        fingerprint: [32]u8,
        timeout_ms: u32,
        namespace: []const u8,
    ) !void {
        self.revision += 1;
        const report = try self.runtime.mcp_manager.?.apply(self.revision, &.{.{
            .binding = binding,
            .namespace = namespace,
            .configuration_fingerprint = fingerprint,
            .connector = endpoint.connector(),
            .transport = .stdio,
            .client = .{ .name = "agentcore-test", .version = "1" },
            .timeout_ms = timeout_ms,
        }});
        try std.testing.expectEqual(mcp_catalog.ApplyDisposition.applied, report.disposition);
    }

    fn createSession(
        self: *EndpointSwapFixture,
        cwd: []const u8,
        permission_rules: ?core.permission_settings.RuleSetInput,
    ) !*AbiSession {
        return buildAbiSession(&self.runtime, .{
            .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
            .provider_kind = .anthropic,
            .api_key = "test-key",
            .model = "test-model",
            .base_url = null,
            .permission_mode = .default,
            .permission_rules = permission_rules,
            .workspace = .{ .root = cwd, .home = cwd },
            .allowed_tools = &.{},
            .workspace_scope_id = [_]u8{0} ** 64,
            .skill_binding = null,
            .mcp_selectors = &selectors,
        });
    }

    fn destroySession(session: *AbiSession) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = sessionDestroy(session.handle(), &diagnostic);
        bufferRelease(&diagnostic);
        std.debug.assert(status == wire.STATUS_OK);
    }

    /// The identity a Run admitted now binds Permission to.
    fn runIdentity(session: *AbiSession) !session_permission.ToolIdentity {
        var run_view = (try session.materializeMcpRunView()).?;
        defer run_view.deinit();
        try std.testing.expectEqual(@as(usize, 1), run_view.entries.len);
        return run_view.entries[0].permissionIdentity();
    }

    /// The live Permission decision of a Run admitted now: the Run facade's
    /// grant pruning first, then the same seam a real MCP call takes.
    fn decide(session: *AbiSession) !core.permission.PermissionResult {
        try session.pruneMovedMcpGrants();
        var run_view = (try session.materializeMcpRunView()).?;
        defer run_view.deinit();
        var environment = try mcp_session.Environment.init(
            std.testing.allocator,
            &run_view,
            session.core_session.tools.definitions,
            session.core_session.tools.dispatcher(),
            null,
        );
        defer environment.deinit();
        session.active_mcp_environment = &environment;
        defer session.active_mcp_environment = null;
        session.run_thread = std.Thread.getCurrentId();
        defer session.run_thread = null;
        var perm = session.core_session.permission_ctx.scopedDerive(null);
        perm.publishes_policy_decision = true;
        return core.permission.checkPermission(
            &perm,
            run_view.entries[0].model_name,
            arguments_json,
        );
    }

    fn remember(session: *AbiSession, choice: session_permission.Response) !void {
        const digest = try session_permission.digestCanonicalArguments(
            std.testing.allocator,
            arguments_json,
            .{},
        );
        _ = try session.permission_state.remember(
            choice,
            (try session_permission.deriveRuleCandidate(try runIdentity(session), digest)).?,
            session.policy_generation,
        );
    }

    fn grantSession(session: *AbiSession) !void {
        try remember(session, .allow_session);
    }
};

test "MCP Session grant follows the server configuration fingerprint, not the binding alone (#389)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    var swap: EndpointSwapFixture = undefined;
    try swap.init();
    defer swap.deinit();
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_a, 30_000);
    const session = try swap.createSession(cwd, null);
    defer EndpointSwapFixture.destroySession(session);

    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));
    try EndpointSwapFixture.grantSession(session);
    const granted = try EndpointSwapFixture.runIdentity(session);
    try std.testing.expectEqual(core.permission.PermissionResult.allow, try EndpointSwapFixture.decide(session));

    // A change that keeps the fingerprint reconnects but is the same
    // connection identity, so the grant still decides.
    const opens_before = swap.endpoint_a.opens;
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_a, 20_000);
    try std.testing.expect(swap.endpoint_a.opens > opens_before);
    try std.testing.expectEqual(core.permission.PermissionResult.allow, try EndpointSwapFixture.decide(session));
    try std.testing.expectEqual(@as(u32, 0), session.invalidated_mcp_bindings);
    try std.testing.expectEqual(session_authority.RestoreHealth.complete, session.restore_health);

    // The binding, name and schema stay; the endpoint and fingerprint move.
    // The Session still selects the Tool. The Run that first sees the move
    // drops A's grant, which can never decide again, counts it as
    // update_selection would, and asks under B's identity.
    try swap.apply(&swap.endpoint_b, EndpointSwapFixture.fingerprint_b, 30_000);
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));
    const pending = session.pending_permission.?;
    try std.testing.expectEqual(session_permission.ToolNamespace.mcp, pending.tool_namespace);
    try std.testing.expect(!std.mem.eql(u8, &granted.binding, &pending.binding));
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expectEqual(@as(u32, 1), session.invalidated_mcp_bindings);
    try std.testing.expectEqual(session_authority.RestoreHealth.degraded, session.restore_health);
    // The Selection now records B, so describe names the binding Runs use.
    try std.testing.expectEqualSlices(
        u8,
        &pending.binding,
        &session.mcp_selection.?.entries[0].permissionIdentity().binding,
    );

    // AgentCore cannot see endpoints: the Host's fingerprint is the
    // connection identity. A new fingerprint over A's connector asks.
    try EndpointSwapFixture.grantSession(session);
    try std.testing.expectEqual(core.permission.PermissionResult.allow, try EndpointSwapFixture.decide(session));
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_c, 30_000);
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expectEqual(@as(u32, 2), session.invalidated_mcp_bindings);

    // A grant dropped once its connection was left stays dropped when the
    // Host declares that connection again.
    try swap.apply(&swap.endpoint_b, EndpointSwapFixture.fingerprint_b, 30_000);
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));

    // update_selection while S points elsewhere, before any Run saw the move,
    // drops the old grant the same way.
    try EndpointSwapFixture.grantSession(session);
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_a, 30_000);
    try session.updateMcpSelection(&EndpointSwapFixture.selectors, .fresh);
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expectEqual(@as(u32, 3), session.invalidated_mcp_bindings);
    try std.testing.expectEqualSlices(
        u8,
        &(try EndpointSwapFixture.runIdentity(session)).binding,
        &session.mcp_selection.?.entries[0].permissionIdentity().binding,
    );
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));
    try std.testing.expectEqual(@as(u32, 3), session.invalidated_mcp_bindings);
}

test "MCP deny_session does not follow a server to a new connection and never becomes an allow (#389)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    var swap: EndpointSwapFixture = undefined;
    try swap.init();
    defer swap.deinit();
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_a, 30_000);
    // The Host's standing rule allows one Tool name the server does not use
    // yet. Session rules are set at creation: an update would clear grants.
    const session = try swap.createSession(cwd, .{ .allow = &.{"mcp__forecast__weather"} });
    defer EndpointSwapFixture.destroySession(session);

    try EndpointSwapFixture.remember(session, .deny_session);
    try std.testing.expectEqual(core.permission.PermissionResult.deny, try EndpointSwapFixture.decide(session));

    // On B the deny answered for A no longer decides. With no rule naming
    // the Tool the call falls back to the mode: `default` asks and
    // `dont_ask` denies. It is never allowed by A's answer.
    try swap.apply(&swap.endpoint_b, EndpointSwapFixture.fingerprint_b, 30_000);
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    session.core_session.permission_ctx.setMode(.dont_ask);
    try std.testing.expectEqual(core.permission.PermissionResult.deny, try EndpointSwapFixture.decide(session));
    session.core_session.permission_ctx.setMode(.default);

    // A rename that keeps the connection keeps the deny, and the deny still
    // outranks the Host allow rule that now matches `mcp__forecast__weather`.
    try EndpointSwapFixture.remember(session, .deny_session);
    try swap.applyNamed(&swap.endpoint_b, EndpointSwapFixture.fingerprint_b, 30_000, "forecast");
    try std.testing.expectEqual(core.permission.PermissionResult.deny, try EndpointSwapFixture.decide(session));
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());

    // Renamed and moved: the deny answered for B is dropped, and the Host's
    // own allow rule for the new name decides. That allow is the Host's
    // standing policy for whatever it configures under that name, not a
    // Session answer carried across.
    try swap.applyNamed(&swap.endpoint_a, EndpointSwapFixture.fingerprint_c, 30_000, "forecast");
    try std.testing.expectEqual(core.permission.PermissionResult.allow, try EndpointSwapFixture.decide(session));
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expectEqual(@as(u32, 2), session.invalidated_mcp_bindings);
    // Under a name no rule covers, a move asks.
    try swap.apply(&swap.endpoint_b, EndpointSwapFixture.fingerprint_b, 30_000);
    try std.testing.expectEqual(core.permission.PermissionResult.ask, try EndpointSwapFixture.decide(session));
}

test "checkpoint restore keeps an MCP Session grant only on its own connection (#389)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    var swap: EndpointSwapFixture = undefined;
    try swap.init();
    defer swap.deinit();
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_a, 30_000);
    var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer checkpoint.deinit();
    const limits = session_checkpoint.Limits{ .hard_bytes = 1024 * 1024 };
    const granted = blk: {
        const original = try swap.createSession(cwd, null);
        defer EndpointSwapFixture.destroySession(original);
        try EndpointSwapFixture.grantSession(original);
        _ = try original.exportCheckpoint(limits, checkpoint.sink());
        break :blk try EndpointSwapFixture.runIdentity(original);
    };

    const restore_config = RestoreHostConfig{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .mcp_selectors = &EndpointSwapFixture.selectors,
        .workspace_scope_id = [_]u8{0} ** 64,
        .run_control = .{},
    };
    var no_binding: ?SkillBinding = null;

    // Same connection identity, even over a reconnected instance: the grant
    // restores and decides.
    try swap.apply(&swap.endpoint_a, EndpointSwapFixture.fingerprint_a, 20_000);
    var later = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer later.deinit();
    {
        const restored = try restoreCheckpoint(
            &swap.runtime,
            restore_config,
            &no_binding,
            checkpoint.source(),
            limits,
        );
        defer EndpointSwapFixture.destroySession(restored.session);
        try std.testing.expectEqual(session_authority.RestoreHealth.complete, restored.report.health);
        try std.testing.expectEqual(@as(u32, 1), restored.report.permission_rules_restored);
        try std.testing.expectEqual(@as(u32, 0), restored.report.permission_rules_invalidated);
        try std.testing.expectEqual(@as(u32, 1), restored.report.mcp_bindings_restored);
        try std.testing.expectEqual(
            core.permission.PermissionResult.allow,
            try EndpointSwapFixture.decide(restored.session),
        );

        // S moves to B while this Session lives. Its next Run drops A's
        // grant, so a checkpoint it exports afterwards holds nothing stale.
        try swap.apply(&swap.endpoint_b, EndpointSwapFixture.fingerprint_b, 30_000);
        try std.testing.expectEqual(
            core.permission.PermissionResult.ask,
            try EndpointSwapFixture.decide(restored.session),
        );
        try std.testing.expectEqual(@as(usize, 0), restored.session.permission_state.ruleCount());
        _ = try restored.session.exportCheckpoint(limits, later.sink());
    }

    // Restored after S moved to B, the Tool still restores but the grant
    // does not: it is reported, and the same call asks again, as on the
    // live Session.
    {
        const moved = try restoreCheckpoint(
            &swap.runtime,
            restore_config,
            &no_binding,
            checkpoint.source(),
            limits,
        );
        defer EndpointSwapFixture.destroySession(moved.session);
        try std.testing.expectEqual(session_authority.RestoreHealth.degraded, moved.report.health);
        try std.testing.expectEqual(@as(u32, 0), moved.report.permission_rules_restored);
        try std.testing.expectEqual(@as(u32, 1), moved.report.permission_rules_invalidated);
        try std.testing.expectEqual(@as(u32, 1), moved.report.mcp_bindings_restored);
        try std.testing.expectEqual(@as(u32, 0), moved.report.mcp_bindings_invalidated);
        try std.testing.expectEqual(@as(usize, 0), moved.session.permission_state.ruleCount());
        try std.testing.expectEqual(@as(usize, 1), moved.report.issues.len);
        const issue = moved.report.issues[0];
        try std.testing.expectEqual(session_authority.AuthoritySubsystem.permission, issue.subsystem);
        try std.testing.expectEqual(session_authority.AuthorityIssueReason.unavailable, issue.reason);
        try std.testing.expectEqualSlices(u8, &granted.binding, &issue.authority_binding);
        try std.testing.expectEqual(
            core.permission.PermissionResult.ask,
            try EndpointSwapFixture.decide(moved.session),
        );
    }

    // The checkpoint exported after the live drop restores at B with nothing
    // invalidated.
    const at_b = try restoreCheckpoint(
        &swap.runtime,
        restore_config,
        &no_binding,
        later.source(),
        limits,
    );
    defer EndpointSwapFixture.destroySession(at_b.session);
    try std.testing.expectEqual(session_authority.RestoreHealth.complete, at_b.report.health);
    try std.testing.expectEqual(@as(u32, 0), at_b.report.permission_rules_restored);
    try std.testing.expectEqual(@as(u32, 0), at_b.report.permission_rules_invalidated);
    try std.testing.expectEqual(@as(u32, 1), at_b.report.mcp_bindings_restored);
    try std.testing.expectEqual(@as(usize, 0), at_b.report.issues.len);
}

test "AgentCore event JSON sanitizes only invalid file-change diffs" {
    const clean_diff = "--- a/clean.txt\n+++ b/clean.txt\n+中文\n";
    const truncated_prefix = "--- a/truncated.txt\n+++ b/truncated.txt\n+prefix-";
    const truncated_diff = truncated_prefix ++ "\xe4\xb8";
    const non_utf8_diff = "--- a/binary.dat\n+++ b/binary.dat\n+prefix-\xff-tail\n";
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean_diff));
    try std.testing.expect(!std.unicode.utf8ValidateSlice(truncated_diff));
    try std.testing.expect(!std.unicode.utf8ValidateSlice(non_utf8_diff));

    const changes = [_]public_protocol.FileChangeRecord{
        .{
            .locator = .{ .workspace_path = "clean.txt" },
            .kind = .modified,
            .status = .applied,
            .tool = "Edit",
            .tool_use_id = "clean",
            .agent_depth = 0,
            .before_bytes = 1,
            .after_bytes = 2,
            .unified_diff = clean_diff,
            .diff_complete = true,
        },
        .{
            .locator = .{ .workspace_path = "truncated.txt" },
            .kind = .modified,
            .status = .applied,
            .tool = "Edit",
            .tool_use_id = "truncated",
            .agent_depth = 1,
            .before_bytes = 3,
            .after_bytes = 4,
            .unified_diff = truncated_diff,
            .diff_complete = true,
        },
        .{
            .locator = .{ .workspace_path = "binary.dat" },
            .kind = .modified,
            .status = .partial,
            .tool = "ApplyPatch",
            .tool_use_id = "binary",
            .agent_depth = 2,
            .before_bytes = 5,
            .after_bytes = 6,
            .unified_diff = non_utf8_diff,
            .diff_complete = true,
        },
    };
    try std.testing.expect((try sanitizeFileChangeRecords(
        std.testing.allocator,
        changes[0..1],
    )) == null);
    const encoded = try encodePublicEventJson(std.testing.allocator, .{ .file_changes = .{
        .id = "batch",
        .name = "ApplyPatch",
        .changes = &changes,
        .overflow = true,
        .lost = true,
    } });
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.unicode.utf8ValidateSlice(encoded));

    var decoded = try public_protocol.decodeCoreEvent(std.testing.allocator, encoded);
    defer decoded.deinit();
    const event = switch (decoded.value) {
        .known => |value| value,
        .unknown => return error.TestUnexpectedResult,
    };
    const batch = switch (event) {
        .file_changes => |value| value,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("batch", batch.id);
    try std.testing.expect(batch.overflow and batch.lost);
    try std.testing.expectEqual(@as(usize, 3), batch.changes.len);

    try std.testing.expectEqualStrings(clean_diff, batch.changes[0].unified_diff.?);
    try std.testing.expect(batch.changes[0].diff_complete);
    try std.testing.expectEqualStrings("clean", batch.changes[0].tool_use_id);

    try std.testing.expectEqualStrings(truncated_prefix, batch.changes[1].unified_diff.?);
    try std.testing.expect(!batch.changes[1].diff_complete);
    try std.testing.expectEqual(@as(u64, 4), batch.changes[1].after_bytes);

    try std.testing.expect(batch.changes[2].unified_diff == null);
    try std.testing.expect(!batch.changes[2].diff_complete);
    try std.testing.expectEqual(public_protocol.FileChangeStatus.partial, batch.changes[2].status);
    try std.testing.expectEqualStrings("binary.dat", batch.changes[2].locator.workspace_path);

    // Sanitization is a temporary shallow projection; Core-owned records stay
    // byte-identical for journals and other non-JSON consumers.
    try std.testing.expectEqualStrings(truncated_diff, changes[1].unified_diff.?);
    try std.testing.expectEqualStrings(non_utf8_diff, changes[2].unified_diff.?);
    try std.testing.expect(changes[1].diff_complete and changes[2].diff_complete);
}

test "oversized Host tool results are released exactly once" {
    const Probe = struct {
        var byte: u8 = 0;
        var releases: usize = 0;
        var released_len: u64 = 0;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.HOST_FAILED).* = .{
                .ptr = @ptrCast(&byte),
                .len = wire.MAX_HOST_TOOL_RESULT_BYTES_V1 + 1,
            };
            return wire.HOST_OK;
        }

        fn release(_: ?*anyopaque, out: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
            released_len = (out orelse return).len;
        }
    };
    Probe.releases = 0;
    Probe.released_len = 0;
    var host = AbiHostTool{ .ctx = null, .execute_fn = Probe.execute, .release_fn = Probe.release };
    const o = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
    try std.testing.expect(o == .failed and o.failed == null);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expectEqual(wire.MAX_HOST_TOOL_RESULT_BYTES_V1 + 1, Probe.released_len);
}

test "invalid UTF-8 Host tool results are released exactly once" {
    const Probe = struct {
        var bytes = [_]u8{0xff};
        var releases: usize = 0;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.HOST_FAILED).* = .{ .ptr = &bytes, .len = bytes.len };
            return wire.HOST_OK;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
        }
    };
    Probe.releases = 0;
    var host = AbiHostTool{ .ctx = null, .execute_fn = Probe.execute, .release_fn = Probe.release };
    const o = try AbiHostTool.execute(&host, testHostIdent(@ptrCast(&host)), "{}");
    try std.testing.expect(o == .failed and o.failed == null);
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
}

test "oversized Host UI responses are released and classified as callback failures" {
    const Probe = struct {
        var byte: u8 = 0;
        var releases: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            (out orelse return wire.UI_FATAL).* = .{
                .ptr = @ptrCast(&byte),
                .len = wire.MAX_UI_RESPONSE_BYTES_V1 + 1,
            };
            return wire.UI_ANSWERED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {
            releases += 1;
        }
    };
    Probe.releases = 0;
    const questions = [_]core.tool_context.AskQuestion{.{ .question = "continue?", .header = "choice", .multi = false, .options = &.{.{ .label = "yes", .description = "continue" }} }};
    const request = ui_request.UiRequest{ .ask_question = &questions };
    var response: ui_request.UiResponse = undefined;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };
    try std.testing.expectError(
        error.HostUiFailed,
        AbiSession.requestUi(&fake, .{ .session_id = .single, .run_id = 1 }, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.releases);
    try std.testing.expectEqual(wire.STATUS_CALLBACK_FAILED, fake.callback_status.load(.acquire));
}

test "Host schema limits reject excessive size and nesting" {
    const too_large = try std.testing.allocator.alloc(u8, @as(usize, @intCast(wire.MAX_TOOL_SCHEMA_BYTES_V1)) + 1);
    defer std.testing.allocator.free(too_large);
    @memset(too_large, ' ');
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.ResourceLimit, parseSchema(arena.allocator(), too_large));

    var nested = std.ArrayList(u8).empty;
    defer nested.deinit(std.testing.allocator);
    try nested.appendSlice(std.testing.allocator, "{\"type\":\"object\",\"properties\":{\"x\":");
    for (0..wire.MAX_TOOL_SCHEMA_DEPTH_V1 + 1) |_| try nested.appendSlice(std.testing.allocator, "{\"x\":");
    try nested.appendSlice(std.testing.allocator, "{}");
    for (0..wire.MAX_TOOL_SCHEMA_DEPTH_V1 + 1) |_| try nested.append(std.testing.allocator, '}');
    try nested.appendSlice(std.testing.allocator, "}}");
    try std.testing.expectError(error.ResourceLimit, parseSchema(arena.allocator(), nested.items));
}

test "RunState observation capacity does not poison the admitted run" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer fake.run_state_projector.deinit();

    for (0..run_state.MAX_IN_FLIGHT_TOOLS + 1) |index| {
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "tool-{d}", .{index}) catch unreachable;
        try std.testing.expect(fake.observeRunState(.single, 1, .{ .tool_start = .{
            .id = id,
            .name = "Read",
            .input = "{}",
        } }));
    }
    try std.testing.expect(fake.run_state_observation_disabled);
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));

    try std.testing.expect(fake.startRunState(.single, 2));
    try std.testing.expect(!fake.run_state_observation_disabled);
    try std.testing.expect(fake.observeRunState(.single, 2, .{ .retry_notice = .{
        .attempt = 1,
        .max = 2,
        .delay_ms = 0,
    } }));
    try std.testing.expectEqual(public_protocol.RunStatePhase.retrying, fake.run_state_projector.phase);
    try std.testing.expect(fake.observeRunState(.single, 2, .stream_begin));
    try std.testing.expectEqual(public_protocol.RunStatePhase.generating, fake.run_state_projector.phase);
}

test "non-poisoning Run failure after `starting` closes RunState as failed; terminal Runs keep their verdict" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer fake.run_state_projector.deinit();

    // Run 3 published `starting` and then failed before any CoreEvent — the
    // multimodal root record could not be built after admission.
    try std.testing.expect(fake.startRunState(.single, 3));
    try std.testing.expect(fake.emitTerminalRunStateIfOpen(.single, 3, .failed));
    try std.testing.expectEqual(public_protocol.RunStatePhase.failed, fake.run_state_projector.phase);

    // A Run that already reached its own terminal keeps that verdict.
    try std.testing.expect(fake.startRunState(.single, 4));
    fake.run_state_projector.closeForTerminal(.completed);
    try std.testing.expect(fake.emitTerminalRunStateIfOpen(.single, 4, .failed));
    try std.testing.expectEqual(public_protocol.RunStatePhase.completed, fake.run_state_projector.phase);

    // A failure before this Run's `starting` leaves the previous Run alone.
    try std.testing.expect(fake.emitTerminalRunStateIfOpen(.single, 5, .failed));
    try std.testing.expectEqual(public_protocol.RunStatePhase.completed, fake.run_state_projector.phase);
    try std.testing.expectEqual(@as(u64, 4), fake.run_state_projector.run_id);

    // A Skill aborted during activation closes as aborted, not failed.
    try std.testing.expect(fake.startRunState(.single, 6));
    try std.testing.expect(fake.emitTerminalRunStateIfOpen(.single, 6, .aborted));
    try std.testing.expectEqual(public_protocol.RunStatePhase.aborted, fake.run_state_projector.phase);

    // Synthetic completions map through the same table as run_done.
    try std.testing.expectEqual(public_protocol.RunStatePhase.failed, terminalPhaseForStopReason(.api_error));
    try std.testing.expectEqual(public_protocol.RunStatePhase.completed, terminalPhaseForStopReason(.end_turn));
    try std.testing.expectEqual(public_protocol.RunStatePhase.completed, terminalPhaseForStopReason(.max_turns));
    try std.testing.expectEqual(public_protocol.RunStatePhase.aborted, terminalPhaseForStopReason(.aborted));
    // The stall gate's stop is a controlled breaker stop: the frozen v1 wire
    // reports it as tool_loop, with tool_loop's phase, and the facade stays
    // usable for the next Run.
    try std.testing.expectEqual(terminalPhaseForStopReason(.tool_loop), terminalPhaseForStopReason(.stalled));
    try std.testing.expectEqual(wire.STOP_TOOL_LOOP, try stopReason(&fake, .stalled));
    try std.testing.expect(!fake.facade_poisoned.load(.acquire));
}

test "run_done only reaches finalizing; the terminal follows the returned result and survives degraded observation" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer fake.run_state_projector.deinit();

    try std.testing.expect(fake.startRunState(.single, 8));
    try std.testing.expect(fake.observeRunState(.single, 8, .{ .diag_run_end = .{
        .trace_id = [_]u8{0} ** 12,
        .depth = 0,
        .turns = 1,
        .tool_calls = 0,
        .stop_reason_name = "end_turn",
    } }));
    try std.testing.expectEqual(public_protocol.RunStatePhase.finalizing, fake.run_state_projector.phase);
    try std.testing.expect(!fake.run_state_projector.isTerminal());
    // An abort accepted from the finalizing callback rewrites the result; the
    // terminal follows the result, not the loop's own end_turn.
    try std.testing.expect(fake.emitTerminalRunStateIfOpen(.single, 8, terminalPhaseForStopReason(.aborted)));
    try std.testing.expectEqual(public_protocol.RunStatePhase.aborted, fake.run_state_projector.phase);

    // Degraded tool-set observation suppresses intermediate snapshots only.
    try std.testing.expect(fake.startRunState(.single, 9));
    for (0..run_state.MAX_IN_FLIGHT_TOOLS + 1) |index| {
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "tool-{d}", .{index}) catch unreachable;
        try std.testing.expect(fake.observeRunState(.single, 9, .{ .tool_start = .{
            .id = id,
            .name = "Read",
            .input = "{}",
        } }));
    }
    try std.testing.expect(fake.run_state_observation_disabled);
    try std.testing.expect(fake.emitTerminalRunStateIfOpen(.single, 9, .completed));
    try std.testing.expectEqual(public_protocol.RunStatePhase.completed, fake.run_state_projector.phase);
    try std.testing.expectEqual(@as(usize, 0), fake.run_state_projector.inFlightCount());
}

const FatalEventCallback = struct {
    calls: usize = 0,
    fn event(raw: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1) callconv(.c) u32 {
        const self: *FatalEventCallback = @ptrCast(@alignCast(raw orelse return wire.EVENT_FATAL));
        self.calls += 1;
        return wire.EVENT_FATAL;
    }
};

test "reconcileRunFailure: cleanup failure after an idle Core still closes as poisoned; a recorded callback failure supersedes the error" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer fake.run_state_projector.deinit();

    // Post-loop cleanup failure with the Core already idle: the facade is
    // poisoned, and the Host's terminal says so instead of staying at finalizing.
    try std.testing.expect(fake.startRunState(.single, 10));
    try std.testing.expectEqual(
        wire.STATUS_CORE_ERROR,
        fake.reconcileRunFailure(.single, 10, wire.STATUS_CORE_ERROR, error.AdmittedCleanupFailed, false, null),
    );
    try std.testing.expectEqual(public_protocol.RunStatePhase.poisoned, fake.run_state_projector.phase);
    try std.testing.expect(fake.facade_poisoned.load(.acquire));

    // A Core-poisoned Run closes as poisoned too; a plain failure closes as failed
    // and leaves the facade usable.
    fake.facade_poisoned.store(false, .release);
    try std.testing.expect(fake.startRunState(.single, 11));
    _ = fake.reconcileRunFailure(.single, 11, wire.STATUS_CORE_ERROR, error.RunJournalFailed, true, null);
    try std.testing.expectEqual(public_protocol.RunStatePhase.poisoned, fake.run_state_projector.phase);
    try std.testing.expect(fake.facade_poisoned.load(.acquire));
    fake.facade_poisoned.store(false, .release);
    try std.testing.expect(fake.startRunState(.single, 12));
    try std.testing.expectEqual(
        wire.STATUS_OUT_OF_MEMORY,
        fake.reconcileRunFailure(.single, 12, wire.STATUS_OUT_OF_MEMORY, error.OutOfMemory, false, null),
    );
    try std.testing.expectEqual(public_protocol.RunStatePhase.failed, fake.run_state_projector.phase);
    try std.testing.expect(!fake.facade_poisoned.load(.acquire));

    // An observation channel that already died (an earlier snapshot rejected or
    // unbuildable; callback_status is sticky) is a rejection, not a no-op: the
    // Run fails with the recorded status and the facade is poisoned, so no later
    // Run can report success while its terminal is silently skipped.
    fake.facade_poisoned.store(false, .release);
    try std.testing.expect(fake.startRunState(.single, 13));
    fake.callback_status.store(wire.STATUS_OUT_OF_MEMORY, .release);
    try std.testing.expectEqual(
        wire.STATUS_OUT_OF_MEMORY,
        fake.reconcileRunFailure(.single, 13, wire.STATUS_CORE_ERROR, error.CallbackFailed, false, null),
    );
    try std.testing.expect(fake.facade_poisoned.load(.acquire));

    // Any recorded first failure counts, not only OOM and rejections. The Run
    // starts on a healthy channel; then an internal publication step (schema
    // admission) records RESOURCE_LIMIT through the real recorder, mid-Run.
    // The diagnostic must name that cause, not "CallbackFailed".
    fake.facade_poisoned.store(false, .release);
    fake.callback_status.store(wire.STATUS_OK, .release);
    try std.testing.expect(fake.startRunState(.single, 14));
    fake.recordCallbackStatus(wire.STATUS_RESOURCE_LIMIT);
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    try std.testing.expectEqual(
        wire.STATUS_RESOURCE_LIMIT,
        fake.reconcileRunFailure(.single, 14, wire.STATUS_CORE_ERROR, error.CallbackFailed, false, &diagnostic),
    );
    try std.testing.expect(fake.facade_poisoned.load(.acquire));
    // The status text is documented as unstable; the cause component is the claim.
    const detail = diagnostic.ptr.?[0..@intCast(diagnostic.len)];
    try std.testing.expect(std.mem.indexOf(u8, detail, "ResourceLimit") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "CallbackFailed") == null);
}

test "a Session stopped after a turn did not fit on the disk says so, then and on every later call" {
    for ([_]session_authority.TranscriptPersistOutcome{ .written, .{ .failed = .permission_denied }, .{ .failed = .no_space } }) |last_turn| {
        var fake = AbiSession{
            .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
            .callback_status = .init(wire.STATUS_OK),
            .facade_poisoned = .init(false),
            .core_session = undefined,
            .run_state_projector = run_state.Projector.init(std.testing.allocator),
            .last_transcript_outcome = last_turn,
        };
        defer fake.run_state_projector.deinit();
        fake.run_state_projector.begin(40);
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer bufferRelease(&diagnostic);
        try std.testing.expectEqual(
            wire.STATUS_CORE_ERROR,
            fake.reconcileRunFailure(.single, 40, wire.STATUS_CORE_ERROR, error.LeaseOpenFailed, true, &diagnostic),
        );
        const did_not_fit = last_turn == .failed and last_turn.failed == .no_space;
        const detail = diagnostic.ptr.?[0..@intCast(diagnostic.len)];
        try std.testing.expectEqual(did_not_fit, std.mem.startsWith(u8, detail, STOPPED_BY_FULL_DISK));
        try std.testing.expect(std.mem.indexOf(u8, detail, "LeaseOpenFailed") != null);
        try std.testing.expectEqual(did_not_fit, std.mem.eql(u8, fake.poisonedBy(), STOPPED_BY_FULL_DISK));
        try std.testing.expect(fake.facade_poisoned.load(.acquire));
    }
}

test "reconcileRunFailure: forwards run_refusal_notice for Lean refusal errors only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    const notice_text = "Lean component is not installed and auto_download is disabled; run metacodes lean install --from <path>";
    native_session.run_refusal_notice = try std.testing.allocator.dupe(u8, notice_text);

    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer fake.run_state_projector.deinit();
    fake.run_state_projector.begin(30);
    var lean_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&lean_diag);
    try std.testing.expectEqual(
        wire.STATUS_CORE_ERROR,
        fake.reconcileRunFailure(native_session.session_id, 30, wire.STATUS_CORE_ERROR, error.AutoDownloadDisabled, false, &lean_diag),
    );
    const lean_detail = lean_diag.ptr.?[0..@intCast(lean_diag.len)];
    try std.testing.expect(std.mem.indexOf(u8, lean_detail, "metacodes lean install") != null);

    fake.run_state_projector.begin(31);
    var oom_diag = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&oom_diag);
    try std.testing.expectEqual(
        wire.STATUS_OUT_OF_MEMORY,
        fake.reconcileRunFailure(native_session.session_id, 31, wire.STATUS_OUT_OF_MEMORY, error.OutOfMemory, false, &oom_diag),
    );
    const oom_detail = oom_diag.ptr.?[0..@intCast(oom_diag.len)];
    try std.testing.expect(std.mem.indexOf(u8, oom_detail, "metacodes lean install") == null);
    try std.testing.expect(std.mem.indexOf(u8, oom_detail, "OutOfMemory") != null);
}

test "reconcileRunFailure: a Host rejecting the poisoned terminal fails the Run with CALLBACK_FAILED (real Core session)" {
    // The fatal callback reaches core_session.noteCallbackFailure, so this
    // fixture needs a real Core session rather than the undefined placeholder.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    var fatal = FatalEventCallback{};
    var callbacks = std.mem.zeroes(wire.SessionCallbacksV1);
    callbacks.struct_size = @sizeOf(wire.SessionCallbacksV1);
    callbacks.ctx = &fatal;
    callbacks.on_event = FatalEventCallback.event;
    var session = AbiSession{
        .callbacks = callbacks,
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer session.run_state_projector.deinit();

    // Silent begin: no `starting` snapshot reaches the fatal callback first, so
    // the terminal is the first (and only) snapshot it rejects.
    session.run_state_projector.begin(21);
    try std.testing.expectEqual(
        wire.STATUS_CALLBACK_FAILED,
        session.reconcileRunFailure(native_session.session_id, 21, wire.STATUS_CORE_ERROR, error.RunJournalFailed, true, null),
    );
    try std.testing.expectEqual(@as(usize, 1), fatal.calls);
    try std.testing.expectEqual(public_protocol.RunStatePhase.poisoned, session.run_state_projector.phase);
    try std.testing.expect(session.facade_poisoned.load(.acquire));
}

test "update_credential: a Core poisoned before the facade flag outranks an invalid candidate (#336)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x76} ** 32,
        ),
        .materializations = undefined,
        .mcp_manager = null,
    };
    defer {
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    const session = try buildAbiSession(&runtime, .{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .workspace_scope_id = [_]u8{0} ** 64,
        .skill_binding = null,
        .mcp_selectors = &.{},
    });
    defer {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = sessionDestroy(session.handle(), &diagnostic);
        bufferRelease(&diagnostic);
        std.debug.assert(status == wire.STATUS_OK);
    }

    // The window a failed Run opens: `poisonRun` has set the Core state, and
    // the Run's thread has not yet reached `reconcileRunFailure`, which sets
    // the facade flag.
    const core_session = session.core_session;
    core_session.mutex.lock();
    core_session.state = .poisoned;
    core_session.mutex.unlock();
    try std.testing.expect(!session.facade_poisoned.load(.acquire));

    var oversized: u8 = 'k';
    const candidates = [_]wire.BytesViewV1{
        .{ .ptr = @ptrCast(&oversized), .len = wire.MAX_CREDENTIAL_BYTES_V1 + 1 },
        .{ .ptr = null, .len = 4 },
        .{ .ptr = null, .len = 0 },
        wire.BytesViewV1{ .ptr = "fresh-key".ptr, .len = "fresh-key".len },
    };
    for (candidates) |candidate| {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        defer bufferRelease(&diagnostic);
        try std.testing.expectEqual(
            wire.STATUS_INVALID_STATE,
            sessionUpdateCredential(session.handle(), candidate, &diagnostic),
        );
    }
    try std.testing.expect(core_session.credential.matches("test-key"));

    // Back to idle (destroy accepts a poisoned Session too, but this proves
    // the same candidates are judged on their own merits once it is usable).
    core_session.mutex.lock();
    core_session.state = .idle;
    core_session.mutex.unlock();
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_RESOURCE_LIMIT, sessionUpdateCredential(session.handle(), candidates[0], &diagnostic));
    bufferRelease(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, sessionUpdateCredential(session.handle(), candidates[1], &diagnostic));
    bufferRelease(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_OK, sessionUpdateCredential(session.handle(), candidates[3], &diagnostic));
    try std.testing.expect(core_session.credential.matches("fresh-key"));
}

test "Host schema admission rejects ambiguous object contracts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A schema-valued `additionalProperties` has no representation in
    // `InputSchema`, so it must still fail closed rather than be dropped.
    try std.testing.expectError(
        error.InvalidSchema,
        parseSchema(a, "{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"}}"),
    );
    try std.testing.expectError(
        error.InvalidSchema,
        parseSchema(a, "{\"type\":\"object\",\"required\":[\"missing\"]}"),
    );
    try std.testing.expectError(
        error.InvalidSchema,
        parseSchema(a, "{\"type\":\"object\",\"properties\":{\"x\":{\"type\":\"string\"}},\"required\":[\"x\",\"x\"]}"),
    );
    try std.testing.expectError(
        error.DuplicateField,
        parseSchema(a, "{\"type\":\"object\",\"type\":\"object\"}"),
    );
}

test "Host schema admission preserves a boolean root additionalProperties" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The schema from issue #35, verbatim.
    const closed = try parseSchema(
        a,
        "{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}}," ++
            "\"required\":[\"text\"],\"additionalProperties\":false}",
    );
    try std.testing.expectEqual(@as(?bool, false), closed.additional_properties);

    const open = try parseSchema(a, "{\"type\":\"object\",\"additionalProperties\":true}");
    try std.testing.expectEqual(@as(?bool, true), open.additional_properties);

    // Absent stays absent: a tool that declared nothing must not acquire a
    // constraint, and its serialized schema must not move.
    const silent = try parseSchema(a, "{\"type\":\"object\"}");
    try std.testing.expectEqual(@as(?bool, null), silent.additional_properties);
}

test "provider-facing tool names use the public intersection grammar" {
    try std.testing.expect(validToolName("_"));
    try std.testing.expect(validToolName("A_9-name"));
    const max_name = "A" ++ ("x" ** 63);
    try std.testing.expectEqual(@as(usize, 64), max_name.len);
    try std.testing.expect(validToolName(max_name));

    try std.testing.expect(!validToolName(""));
    try std.testing.expect(!validToolName("1bad"));
    try std.testing.expect(!validToolName("bad:name"));
    try std.testing.expect(!validToolName("bad.name"));
    try std.testing.expect(!validToolName("A" ++ ("x" ** 64)));
}

test "Run OutOfMemory maps to the public OOM status" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };
    try std.testing.expectEqual(wire.STATUS_OUT_OF_MEMORY, runErrorStatus(&fake, error.OutOfMemory));
}

test "unsupported Skill materialization filesystem maps to Skill unavailable" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };
    try std.testing.expectEqual(
        wire.STATUS_SKILL_UNAVAILABLE,
        skillRunErrorStatus(&fake, error.UnsupportedFilesystem),
    );
    try std.testing.expectEqual(
        wire.STATUS_SKILL_UNAVAILABLE,
        catalogLifecycleStatus(error.UnsupportedFilesystem),
    );
}

test "AgentCore Skill model binding errors have explicit public mappings" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };
    try std.testing.expectEqual(
        wire.STATUS_SKILL_UNAVAILABLE,
        skillRunErrorStatus(&fake, error.ModelOverrideUnavailable),
    );
    try std.testing.expectEqual(
        wire.STATUS_INTERNAL_ERROR,
        skillRunErrorStatus(&fake, error.AgentCoreModelBindingViolation),
    );
}

test "diagnostic allocation failure leaves canonical empty output" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var sentinel: u8 = 0;
    var diagnostic = wire.OwnedBytesV1{ .ptr = @ptrCast(&sentinel), .len = 1 };
    writeDiagnostic(failing.allocator(), "invalid input", &diagnostic);
    try std.testing.expect(diagnostic.ptr == null);
    try std.testing.expectEqual(@as(u64, 0), diagnostic.len);
}

test "a suspended Run poisons the ABI facade while budget and background stops leave it usable" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };
    try std.testing.expectError(error.UnsupportedStopReason, stopReason(&fake, .suspended));
    try std.testing.expect(fake.facade_poisoned.load(.acquire));
    fake.facade_poisoned.store(false, .release);
    try std.testing.expectEqual(wire.STOP_BACKGROUNDED, try stopReason(&fake, .backgrounded));
    try std.testing.expectEqual(wire.STOP_BUDGET, try stopReason(&fake, .budget));
    try std.testing.expect(!fake.facade_poisoned.load(.acquire));
}

test "issue #394: max-token exhaustion projects onto api_error without poisoning the facade" {
    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
    };
    try std.testing.expectEqual(wire.STOP_API_ERROR, try stopReason(&fake, .max_tokens_exhausted));
    try std.testing.expect(!fake.facade_poisoned.load(.acquire));
    try std.testing.expectEqual(terminalPhaseForStopReason(.api_error), terminalPhaseForStopReason(.max_tokens_exhausted));
}

test "metadata limits enforce per-field and aggregate budgets" {
    var total: u64 = 0;
    try addMetadata(&total, wire.MAX_METADATA_STRING_BYTES_V1, wire.MAX_RUNTIME_METADATA_BYTES_V1);
    try std.testing.expectEqual(wire.MAX_METADATA_STRING_BYTES_V1, total);
    try std.testing.expectError(
        error.ResourceLimit,
        addMetadata(&total, wire.MAX_METADATA_STRING_BYTES_V1 + 1, wire.MAX_RUNTIME_METADATA_BYTES_V1),
    );
    total = wire.MAX_SESSION_METADATA_BYTES_V1;
    try std.testing.expectError(
        error.ResourceLimit,
        addMetadata(&total, 1, wire.MAX_SESSION_METADATA_BYTES_V1),
    );
}

test "Session create maps caller configuration errors to invalid argument" {
    inline for (.{
        error.InvalidWorkspaceRoot,
        error.InvalidWorkspaceHome,
        error.ToolNotInRuntime,
        error.DuplicateToolName,
        error.ShellToolDisabled,
    }) |err| {
        try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, sessionCreateErrorStatus(err));
    }
    try std.testing.expectEqual(wire.STATUS_OUT_OF_MEMORY, sessionCreateErrorStatus(error.OutOfMemory));
    try std.testing.expectEqual(wire.STATUS_INVALID_STATE, sessionCreateErrorStatus(error.RuntimeUnavailable));
    try std.testing.expectEqual(wire.STATUS_CORE_ERROR, sessionCreateErrorStatus(error.Unexpected));
}

test "Revision 6 AgentCore checkpoint export commits generation only after sink success" {
    const CaptureSink = struct {
        allocator: std.mem.Allocator,
        bytes: std.ArrayList(u8) = .empty,
        fail: bool = false,
        read_offset: usize = 0,

        fn write(raw: *anyopaque, part: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail) return error.HostSinkFailed;
            try self.bytes.appendSlice(self.allocator, part);
        }

        fn sink(self: *@This()) session_checkpoint.Sink {
            return .{ .ctx = self, .write_fn = write };
        }

        fn read(raw: *anyopaque, out: []u8) anyerror!usize {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.read_offset == self.bytes.items.len) return 0;
            const count = @min(
                out.len,
                self.bytes.items.len - self.read_offset,
            );
            @memcpy(
                out[0..count],
                self.bytes.items[self.read_offset..][0..count],
            );
            self.read_offset += count;
            return count;
        }

        fn clear(self: *@This()) void {
            self.bytes.clearRetainingCapacity();
            self.read_offset = 0;
        }

        fn deinit(self: *@This()) void {
            self.bytes.deinit(self.allocator);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Read"} },
    );
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{"Read"},
    });
    try native_session.conversation.appendText(.user, "persist me");
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x61} ** 32,
        ),
        .materializations = undefined,
    };
    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .runtime = &runtime,
    };
    defer session.permission_state.deinit();
    session.policy_fingerprint = try session_permission.computePolicyFingerprint(
        std.testing.allocator,
        .default,
        null,
        .{ .root = cwd, .home = cwd },
        &.{"Read"},
    );
    const read_digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"file_path\":\"README.md\"}",
        .{},
    );
    _ = try session.permission_state.remember(
        .allow_session,
        (try session_permission.deriveRuleCandidate(.{
            .namespace = .builtin,
            .name = "Read",
        }, read_digest)).?,
        1,
    );
    const initial_usage = try session.measureDurableUsage();
    const checkpoint_hard = @max(initial_usage.total_bytes + 1024, 8192);
    const checkpoint_profile = session_budget.Profile{
        .hard_bytes = checkpoint_hard,
        .soft_bytes = checkpoint_hard - 1,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = 1024,
        .provider_result_cap_bytes = 512,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    session.budget_state = try session_budget.SessionState.init(checkpoint_profile);
    try session.budget_state.updateUsage(initial_usage.total_bytes);
    var capture = CaptureSink{ .allocator = std.testing.allocator };
    defer capture.deinit();
    const limits = session_checkpoint.Limits{
        .hard_bytes = 1024 * 1024,
        .chunk_bytes = 17,
    };

    const first = try session.exportCheckpoint(limits, capture.sink());
    try std.testing.expectEqual(@as(u64, 1), session.checkpoint_generation);
    try std.testing.expectEqual(first.total_bytes, capture.bytes.items.len);
    try std.testing.expect(first.total_bytes <= checkpoint_profile.hard_bytes);
    try std.testing.expectEqual(
        first.total_bytes,
        session.budget_state.durable_usage_bytes,
    );
    try std.testing.expect(std.mem.indexOf(u8, capture.bytes.items, "test-key") == null);
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);
    var description = try session.describe(std.testing.allocator);
    defer description.deinit();
    try std.testing.expectEqual(@as(u64, 1), description.checkpoint_generation);
    try std.testing.expectEqualStrings("test-model", description.model);
    try std.testing.expectEqual(@as(u64, 1), description.conversation_messages);
    try std.testing.expectEqualSlices(
        u8,
        native_session.session_id.asSlice(),
        description.session_id.asSlice(),
    );

    // The facade may become poisoned after Core has returned to an otherwise
    // inspectable idle state. describe() is the Host's health surface, so it
    // must expose that terminal facade state instead of reporting a healthy
    // idle Session.
    session.facade_poisoned.store(true, .release);
    var poisoned_description = try session.describe(std.testing.allocator);
    defer poisoned_description.deinit();
    try std.testing.expectEqual(
        session_authority.Lifecycle.poisoned,
        poisoned_description.lifecycle,
    );
    session.facade_poisoned.store(false, .release);

    capture.clear();
    capture.fail = true;
    const usage_before_sink_failure = session.budget_state.durable_usage_bytes;
    try std.testing.expectError(
        error.SinkFailed,
        session.exportCheckpoint(limits, capture.sink()),
    );
    try std.testing.expectEqual(@as(u64, 1), session.checkpoint_generation);
    try std.testing.expectEqual(
        usage_before_sink_failure,
        session.budget_state.durable_usage_bytes,
    );
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);
    var lease = try native_session.snapshotCommitted();
    lease.deinit();

    capture.fail = false;
    const second = try session.exportCheckpoint(limits, capture.sink());
    try std.testing.expectEqual(@as(u64, 2), session.checkpoint_generation);
    try std.testing.expectEqual(second.total_bytes, capture.bytes.items.len);
    const source = session_checkpoint.Source{
        .ctx = &capture,
        .read_fn = CaptureSink.read,
    };
    var decoded = try session_checkpoint.decodeFromSource(
        std.testing.allocator,
        source,
        limits,
    );
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 2), decoded.descriptor.checkpoint_generation);
    try std.testing.expectEqualStrings("test-model", decoded.model);
    try std.testing.expectEqual(@as(usize, 0), decoded.skill_state.len);
    var decoded_permission = try session_authority.decodePermissionState(
        std.testing.allocator,
        decoded.permission_state,
    );
    defer decoded_permission.deinit();
    try std.testing.expectEqual(@as(usize, 1), decoded_permission.rules.len);

    var event_ctx: u8 = 0;
    var active_run = try native_session.admitRun(1, TestEventSink.sink(&event_ctx));
    capture.clear();
    try std.testing.expectError(
        error.SessionBusy,
        session.exportCheckpoint(limits, capture.sink()),
    );
    try std.testing.expectEqual(@as(u64, 2), session.checkpoint_generation);
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);
    try std.testing.expectEqual(@as(usize, 0), capture.bytes.items.len);
    _ = try active_run.finishWithoutConversation();
    var after_busy = try session.describe(std.testing.allocator);
    after_busy.deinit();

    session.call_state = .running;
    try std.testing.expectError(
        error.SessionBusy,
        session.exportCheckpoint(limits, capture.sink()),
    );
    try std.testing.expectError(
        error.SessionBusy,
        session.describe(std.testing.allocator),
    );
    session.call_state = .idle;
    capture.clear();
    _ = try session.exportCheckpoint(limits, capture.sink());
    try std.testing.expectEqual(@as(u64, 3), session.checkpoint_generation);

    try native_session.destroy();
    try native_runtime.destroy();
    try runtime.catalogs.tryBeginDestroy();
    runtime.catalogs.finishDestroy();
}

test "Revision 6 AgentCore restore is atomic and continues logical operation IDs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Read"} },
    );
    const original = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "old-key",
        .model = "checkpoint-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{"Read"},
    });
    try original.conversation.appendText(.user, "survives restore");
    var event_ctx: u8 = 0;
    var admitted = try original.admitRun(7, TestEventSink.sink(&event_ctx));
    _ = try admitted.finishWithoutConversation();

    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x62} ** 32,
        ),
        .materializations = undefined,
    };
    var original_facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = original,
        .runtime = &runtime,
        .permission_state = try session_permission.State.init(std.testing.allocator, 1),
    };
    defer original_facade.permission_state.deinit();
    original_facade.policy_fingerprint = try session_permission.computePolicyFingerprint(
        std.testing.allocator,
        .default,
        null,
        .{ .root = cwd, .home = cwd },
        &.{"Read"},
    );
    const read_digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"file_path\":\"README.md\"}",
        .{},
    );
    const read_candidate = (try session_permission.deriveRuleCandidate(.{
        .namespace = .builtin,
        .name = "Read",
    }, read_digest)).?;
    _ = try original_facade.permission_state.remember(
        .allow_session,
        read_candidate,
        1,
    );
    original_facade.recordTerminal(.run, 7);
    var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer checkpoint.deinit();
    const limits = session_checkpoint.Limits{
        .hard_bytes = 1024 * 1024,
        .chunk_bytes = 23,
    };
    const exported = try original_facade.exportCheckpoint(
        limits,
        checkpoint.sink(),
    );
    try std.testing.expect(std.mem.indexOf(u8, checkpoint.bytes.items, "old-key") == null);

    var canonical_workspace = try skill_catalog_handles.CanonicalWorkspace.init(
        std.testing.allocator,
        cwd,
        cwd,
    );
    defer canonical_workspace.deinit();
    const scope_id = try runtime.catalogs.scopeId(&canonical_workspace);
    const restore_config = RestoreHostConfig{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "new-key",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{"Read"},
        .workspace_scope_id = scope_id,
        .run_control = .{},
    };
    var no_binding: ?SkillBinding = null;

    try std.testing.expectError(
        error.SessionAlreadyOpen,
        restoreCheckpoint(
            &runtime,
            restore_config,
            &no_binding,
            checkpoint.source(),
            limits,
        ),
    );
    try std.testing.expect(no_binding == null);

    const first_byte = checkpoint.bytes.items[0];
    checkpoint.bytes.items[0] = 'X';
    try std.testing.expectError(
        error.Corrupt,
        restoreCheckpoint(
            &runtime,
            restore_config,
            &no_binding,
            checkpoint.source(),
            limits,
        ),
    );
    checkpoint.bytes.items[0] = first_byte;

    try original.destroy();
    const restored = try restoreCheckpoint(
        &runtime,
        restore_config,
        &no_binding,
        checkpoint.source(),
        limits,
    );
    try std.testing.expectEqual(
        session_authority.RestoreHealth.complete,
        restored.report.health,
    );
    try std.testing.expectEqual(@as(u32, 1), restored.report.permission_rules_restored);
    try std.testing.expectEqual(@as(u32, 0), restored.report.permission_rules_invalidated);
    try std.testing.expectEqual(@as(usize, 1), restored.session.permission_state.ruleCount());
    try std.testing.expectEqual(
        session_permission.Decision.allow,
        (try restored.session.permission_state.decide(
            .{ .namespace = .builtin, .name = "Read" },
            .{ .arguments_digest = read_digest },
            .undecided,
            .{ .decision = .ask, .source = .mode_fallback },
        )).decision,
    );
    try std.testing.expectEqual(@as(u64, 1), restored.report.checkpoint_generation);
    try std.testing.expectEqual(
        exported.total_bytes,
        restored.session.budget_state.durable_usage_bytes,
    );
    try std.testing.expectEqual(
        session_authority.LogicalOrigin.restored,
        restored.session.logical_origin,
    );
    try std.testing.expectEqual(@as(usize, 1), restored.session.core_session.conversation.len());
    try std.testing.expectEqualStrings("checkpoint-model", restored.session.core_session.model);
    try std.testing.expect(restored.session.core_session.credential.matches("new-key"));
    try std.testing.expectError(
        error.StaleRun,
        restored.session.core_session.admitRun(7, TestEventSink.sink(&event_ctx)),
    );
    var continued = try restored.session.core_session.admitRun(
        8,
        TestEventSink.sink(&event_ctx),
    );
    _ = try continued.finishWithoutConversation();

    var description = try restored.session.describe(std.testing.allocator);
    defer description.deinit();
    try std.testing.expectEqual(@as(u64, 8), description.last_run_id);
    try std.testing.expectEqual(@as(u64, 1), description.checkpoint_generation);
    try std.testing.expectEqual(session_authority.LogicalOrigin.restored, description.origin);
    try std.testing.expectEqual(
        exported.total_bytes,
        description.budget.durable_usage_bytes,
    );

    var continued_checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer continued_checkpoint.deinit();
    _ = try restored.session.exportCheckpoint(limits, continued_checkpoint.sink());
    var decoded = try session_checkpoint.decodeFromSource(
        std.testing.allocator,
        continued_checkpoint.source(),
        limits,
    );
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 2), decoded.descriptor.checkpoint_generation);
    try std.testing.expectEqual(@as(u64, 8), decoded.descriptor.last_run_id);
    try std.testing.expectEqual(session_checkpoint.TerminalKind.run, decoded.descriptor.terminal_kind);
    try std.testing.expectEqual(@as(u64, 8), decoded.descriptor.terminal_id);

    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(restored.session.handle(), &diagnostic),
    );
    try native_runtime.destroy();
    try runtime.catalogs.tryBeginDestroy();
    runtime.catalogs.finishDestroy();
}

test "Revision 12 AgentCore restore uses execution identity and degrades unavailable or changed Skill authority" {
    const record = skill_catalog.SkillRecord{
        .skill_id = [_]u8{'0'} ** 64,
        .execution_id = [_]u8{'1'} ** 64,
        .invocation_name = "checkpoint-skill",
        .definition = .{
            .name = "checkpoint-skill",
            .description = "checkpoint-skill",
            .body = "checkpoint-skill",
            .allowed_tools = &.{},
            .disallowed_tools = &.{},
            .arguments = &.{},
            .disable_model_invocation = false,
            .when_to_use = "",
            .description_source = .frontmatter,
            .warnings = .{},
            .argument_hint = "",
            .user_invocable = true,
            .context = .inline_ctx,
            .agent = "",
            .model = "",
            .shell = "bash",
            .source_path = "",
        },
        .directories = &.{},
        .files = &.{},
    };
    try std.testing.expect(!std.mem.eql(
        u8,
        &record.skill_id,
        &record.execution_id,
    ));
    var snapshot_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer snapshot_arena.deinit();
    var snapshot = skill_catalog.Snapshot{
        .owner_allocator = std.testing.allocator,
        .arena = snapshot_arena,
        .scope_id = [_]u8{'2'} ** 64,
        .revision = [_]u8{'3'} ** 64,
        .health = .healthy,
        .skills = &.{record},
        .issues = &.{},
        .descriptor_json = "",
        .content_bytes = 0,
        .resident_bytes = 0,
    };
    var selection = try skill_availability.Selection.init(
        std.testing.allocator,
        &snapshot,
        .{ .default_state = .enabled, .exceptions = &.{} },
    );
    defer selection.deinit();
    const skill_state = try session_authority.encodeSkillState(
        std.testing.allocator,
        &snapshot,
        &selection,
    );
    defer std.testing.allocator.free(skill_state);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    var permission_owner = try session_permission.State.init(
        std.testing.allocator,
        1,
    );
    defer permission_owner.deinit();
    const policy_fingerprint = try session_permission.computePolicyFingerprint(
        std.testing.allocator,
        .default,
        null,
        .{ .root = cwd, .home = cwd },
        &.{},
    );
    const permission_state = try session_authority.encodePermissionState(
        std.testing.allocator,
        .default,
        &permission_owner,
        policy_fingerprint,
    );
    defer std.testing.allocator.free(permission_state);
    var conversation = core.conversation.Conversation.init(std.testing.allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "restore even when Skill is unavailable");
    const logical_id = core.session_id.SessionId.fromSlice(
        "0000000000000000000000bb",
    ).?;
    const limits = session_checkpoint.Limits{
        .hard_bytes = 1024 * 1024,
        .chunk_bytes = 31,
    };
    var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer checkpoint.deinit();
    _ = try session_checkpoint.exportToSink(.{
        .session_id = logical_id,
        .checkpoint_generation = 1,
        .last_run_id = 0,
        .last_compact_id = 0,
        .terminal_kind = .none,
        .terminal_id = 0,
        .model = "checkpoint-model",
        .conversation = &conversation,
        .policy_generation = 1,
        .authority = .{
            .skill = skill_state,
            .permission = permission_state,
        },
    }, limits, checkpoint.sink());

    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x63} ** 32,
        ),
        .materializations = undefined,
    };
    var workspace = try skill_catalog_handles.CanonicalWorkspace.init(
        std.testing.allocator,
        cwd,
        cwd,
    );
    defer workspace.deinit();
    const scope_id = try runtime.catalogs.scopeId(&workspace);
    const base_config = RestoreHostConfig{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "new-key",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .workspace_scope_id = scope_id,
        .run_control = .{},
    };
    const all_enabled = skill_availability.Spec{
        .default_state = .enabled,
        .exceptions = &.{},
    };
    var matching_cell = skill_catalog_handles.CatalogCell{
        .runtime = &runtime.catalogs,
        .snapshot = &snapshot,
        .references = 1,
        .accounted_bytes = 0,
    };
    var matching_binding: ?SkillBinding = .{
        .cell = &matching_cell,
        .selection = try skill_availability.Selection.init(
            std.testing.allocator,
            &snapshot,
            all_enabled,
        ),
    };
    const matching = try restoreCheckpoint(
        &runtime,
        base_config,
        &matching_binding,
        checkpoint.source(),
        limits,
    );
    try std.testing.expect(matching_binding == null);
    try std.testing.expectEqual(
        session_authority.RestoreHealth.complete,
        matching.report.health,
    );
    try std.testing.expectEqual(
        session_authority.SkillDisposition.restored,
        matching.report.skill.disposition,
    );
    try std.testing.expectEqual(@as(u32, 1), matching.report.skill.restored_enabled);
    try std.testing.expectEqual(@as(u32, 0), matching.report.skill.invalidated);
    try std.testing.expectEqual(@as(usize, 0), matching.report.issues.len);
    try std.testing.expect(matching.session.skill_binding != null);
    matching.session.skill_binding.?.selection.deinit();
    matching.session.skill_binding = null;
    var matching_diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(matching.session.handle(), &matching_diagnostic),
    );
    bufferRelease(&matching_diagnostic);

    var no_binding: ?SkillBinding = null;
    var mismatched_mode = base_config;
    mismatched_mode.permission_mode = .auto;
    const narrowed_permission = try restoreCheckpoint(
        &runtime,
        mismatched_mode,
        &no_binding,
        checkpoint.source(),
        limits,
    );
    // Degraded by the unavailable Skill, not by the mode: the checkpoint has
    // no Session rule for the new policy generation to invalidate (#334).
    try std.testing.expectEqual(
        session_authority.RestoreHealth.degraded,
        narrowed_permission.report.health,
    );
    try std.testing.expectEqual(@as(u32, 1), narrowed_permission.report.skill.invalidated);
    try std.testing.expectEqual(
        @as(u64, 2),
        narrowed_permission.report.policy_generation,
    );
    try std.testing.expectEqual(@as(u32, 0), narrowed_permission.report.permission_rules_invalidated);
    try std.testing.expectEqual(@as(usize, 1), narrowed_permission.report.issues.len);
    try std.testing.expectEqual(
        session_authority.AuthoritySubsystem.skill,
        narrowed_permission.report.issues[0].subsystem,
    );
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(narrowed_permission.session.handle(), &diagnostic),
    );
    bufferRelease(&diagnostic);

    const unavailable = try restoreCheckpoint(
        &runtime,
        base_config,
        &no_binding,
        checkpoint.source(),
        limits,
    );
    try std.testing.expectEqual(
        session_authority.RestoreHealth.degraded,
        unavailable.report.health,
    );
    try std.testing.expectEqual(
        session_authority.SkillDisposition.unavailable,
        unavailable.report.skill.disposition,
    );
    try std.testing.expectEqual(@as(u32, 1), unavailable.report.skill.invalidated);
    try std.testing.expect(unavailable.session.skill_binding == null);
    try std.testing.expectEqual(@as(usize, 1), unavailable.report.issues.len);
    try std.testing.expectEqual(
        session_authority.AuthoritySubsystem.skill,
        unavailable.report.issues[0].subsystem,
    );
    try std.testing.expectEqual(
        session_authority.AuthorityIssueReason.unavailable,
        unavailable.report.issues[0].reason,
    );
    try std.testing.expectEqualSlices(
        u8,
        &record.execution_id,
        &unavailable.report.issues[0].skill_id,
    );
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(unavailable.session.handle(), &diagnostic),
    );
    bufferRelease(&diagnostic);

    const changed_host = try runtime.catalogs.query(
        std.testing.io,
        &workspace,
        "changed-epoch",
        &.{},
        .{},
    );
    var changed_binding = try createInitialSkillBinding(
        &runtime,
        &scope_id,
        null,
        changed_host,
        &all_enabled,
    );
    try changed_host.release();
    const changed = try restoreCheckpoint(
        &runtime,
        base_config,
        &changed_binding,
        checkpoint.source(),
        limits,
    );
    try std.testing.expect(changed_binding == null);
    try std.testing.expectEqual(
        session_authority.RestoreHealth.degraded,
        changed.report.health,
    );
    try std.testing.expectEqual(
        session_authority.SkillDisposition.changed,
        changed.report.skill.disposition,
    );
    try std.testing.expectEqual(@as(u32, 1), changed.report.skill.invalidated);
    try std.testing.expect(changed.session.skill_binding == null);
    try std.testing.expectEqual(@as(usize, 1), changed.report.issues.len);
    try std.testing.expectEqual(
        session_authority.AuthorityIssueReason.identity_changed,
        changed.report.issues[0].reason,
    );
    try std.testing.expect(!std.mem.allEqual(
        u8,
        &changed.report.issues[0].issue_id,
        0,
    ));
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(changed.session.handle(), &diagnostic),
    );
    bufferRelease(&diagnostic);

    // A checkpoint whose Skill selection enabled nothing loses nothing when
    // the catalog is unavailable or changed: the disposition still says
    // what happened, but the health is complete with no issue (#334).
    var none_enabled = try skill_availability.Selection.init(
        std.testing.allocator,
        &snapshot,
        .{ .default_state = .disabled, .exceptions = &.{} },
    );
    defer none_enabled.deinit();
    const idle_skill_state = try session_authority.encodeSkillState(
        std.testing.allocator,
        &snapshot,
        &none_enabled,
    );
    defer std.testing.allocator.free(idle_skill_state);
    var idle_checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer idle_checkpoint.deinit();
    _ = try session_checkpoint.exportToSink(.{
        .session_id = logical_id,
        .checkpoint_generation = 1,
        .last_run_id = 0,
        .last_compact_id = 0,
        .terminal_kind = .none,
        .terminal_id = 0,
        .model = "checkpoint-model",
        .conversation = &conversation,
        .policy_generation = 1,
        .authority = .{
            .skill = idle_skill_state,
            .permission = permission_state,
        },
    }, limits, idle_checkpoint.sink());
    const idle_unavailable = try restoreCheckpoint(
        &runtime,
        base_config,
        &no_binding,
        idle_checkpoint.source(),
        limits,
    );
    try std.testing.expectEqual(
        session_authority.SkillDisposition.unavailable,
        idle_unavailable.report.skill.disposition,
    );
    try std.testing.expectEqual(@as(u32, 0), idle_unavailable.report.skill.invalidated);
    try std.testing.expectEqual(
        session_authority.RestoreHealth.complete,
        idle_unavailable.report.health,
    );
    try std.testing.expectEqual(@as(usize, 0), idle_unavailable.report.issues.len);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(idle_unavailable.session.handle(), &diagnostic),
    );
    bufferRelease(&diagnostic);

    // A different mode still moves the Session to a fresh policy generation,
    // but with no Session rule in the checkpoint nothing is lost.
    const idle_new_mode = try restoreCheckpoint(
        &runtime,
        mismatched_mode,
        &no_binding,
        idle_checkpoint.source(),
        limits,
    );
    try std.testing.expectEqual(@as(u64, 2), idle_new_mode.report.policy_generation);
    try std.testing.expectEqual(@as(u32, 0), idle_new_mode.report.permission_rules_invalidated);
    try std.testing.expectEqual(
        session_authority.RestoreHealth.complete,
        idle_new_mode.report.health,
    );
    try std.testing.expectEqual(@as(usize, 0), idle_new_mode.report.issues.len);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(idle_new_mode.session.handle(), &diagnostic),
    );
    bufferRelease(&diagnostic);

    const idle_changed_host = try runtime.catalogs.query(
        std.testing.io,
        &workspace,
        "idle-changed-epoch",
        &.{},
        .{},
    );
    var idle_changed_binding = try createInitialSkillBinding(
        &runtime,
        &scope_id,
        null,
        idle_changed_host,
        &all_enabled,
    );
    try idle_changed_host.release();
    const idle_changed = try restoreCheckpoint(
        &runtime,
        base_config,
        &idle_changed_binding,
        idle_checkpoint.source(),
        limits,
    );
    try std.testing.expect(idle_changed_binding == null);
    try std.testing.expectEqual(
        session_authority.SkillDisposition.changed,
        idle_changed.report.skill.disposition,
    );
    try std.testing.expectEqual(@as(u32, 0), idle_changed.report.skill.invalidated);
    try std.testing.expectEqual(
        session_authority.RestoreHealth.complete,
        idle_changed.report.health,
    );
    try std.testing.expectEqual(@as(usize, 0), idle_changed.report.issues.len);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionDestroy(idle_changed.session.handle(), &diagnostic),
    );
    bufferRelease(&diagnostic);

    try native_runtime.destroy();
    try runtime.catalogs.tryBeginDestroy();
    runtime.catalogs.finishDestroy();
}

test "Revision 6 restore preserves Conversation and invalidates unavailable MCP authority" {
    const Cleanup = struct {
        fn session(value: *AbiSession) void {
            var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
            const status = sessionDestroy(value.handle(), &diagnostic);
            bufferRelease(&diagnostic);
            std.debug.assert(status == wire.STATUS_OK);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    var permission_owner = try session_permission.State.init(std.testing.allocator, 3);
    defer permission_owner.deinit();
    const policy_fingerprint = try session_permission.computePolicyFingerprint(
        std.testing.allocator,
        .default,
        null,
        .{ .root = cwd, .home = cwd },
        &.{},
    );
    const arguments_digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"city\":\"Paris\"}",
        .{},
    );
    const permission_binding = [_]u8{0x81} ** 32;
    const candidate = (try session_permission.deriveRuleCandidate(.{
        .namespace = .mcp,
        .name = "weather",
        .binding = permission_binding,
    }, arguments_digest)).?;
    _ = try permission_owner.remember(.allow_session, candidate, 3);
    const permission_state = try session_authority.encodePermissionState(
        std.testing.allocator,
        .default,
        &permission_owner,
        policy_fingerprint,
    );
    defer std.testing.allocator.free(permission_state);
    const persisted_entries = [_]mcp_checkpoint.PersistedEntry{.{
        .server_binding_identity = [_]u8{0x82} ** 32,
        .schema_fingerprint = [_]u8{0x83} ** 32,
        .tool_name = "weather",
        .era = .modern_2026_07_28,
    }};
    const mcp_state = try mcp_checkpoint.encode(std.testing.allocator, .{
        .catalog_generation = 9,
        .catalog_fingerprint = [_]u8{0x84} ** 32,
        .selection_fingerprint = mcp_checkpoint.computeSelectionFingerprint(&persisted_entries),
        .entries = &persisted_entries,
    });
    defer std.testing.allocator.free(mcp_state);
    var conversation = core.conversation.Conversation.init(std.testing.allocator);
    defer conversation.deinit();
    try conversation.appendText(.user, "survives unavailable MCP server");
    const logical_id = core.session_id.SessionId.fromSlice(
        "0000000000000000000000cc",
    ).?;
    const limits = session_checkpoint.Limits{
        .hard_bytes = 1024 * 1024,
        .chunk_bytes = 29,
    };
    var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer checkpoint.deinit();
    _ = try session_checkpoint.exportToSink(.{
        .session_id = logical_id,
        .checkpoint_generation = 4,
        .last_run_id = 0,
        .last_compact_id = 0,
        .terminal_kind = .none,
        .terminal_id = 0,
        .model = "checkpoint-model",
        .conversation = &conversation,
        .policy_generation = 3,
        .catalog_generation = 9,
        .authority = .{
            .permission = permission_state,
            .mcp = mcp_state,
        },
    }, limits, checkpoint.sink());

    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x85} ** 32,
        ),
        .materializations = undefined,
    };
    defer {
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    var workspace = try skill_catalog_handles.CanonicalWorkspace.init(
        std.testing.allocator,
        cwd,
        cwd,
    );
    defer workspace.deinit();
    const scope_id = try runtime.catalogs.scopeId(&workspace);
    const current_mcp_selection = [_]mcp_session.Selector{.{
        .server_binding_identity = persisted_entries[0].server_binding_identity,
        .tool_name = persisted_entries[0].tool_name,
    }};
    const restore_config = RestoreHostConfig{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "current-key",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .mcp_selectors = &current_mcp_selection,
        .workspace_scope_id = scope_id,
        .run_control = .{},
    };
    var no_binding: ?SkillBinding = null;
    const first = try restoreCheckpoint(
        &runtime,
        restore_config,
        &no_binding,
        checkpoint.source(),
        limits,
    );
    var first_live = true;
    defer if (first_live) Cleanup.session(first.session);
    try std.testing.expectEqual(session_authority.RestoreHealth.degraded, first.report.health);
    try std.testing.expectEqual(@as(u32, 0), first.report.mcp_bindings_restored);
    try std.testing.expectEqual(@as(u32, 1), first.report.mcp_bindings_invalidated);
    try std.testing.expectEqual(@as(u32, 0), first.report.permission_rules_restored);
    try std.testing.expectEqual(@as(u32, 1), first.report.permission_rules_invalidated);
    try std.testing.expectEqual(@as(usize, 0), first.session.permission_state.ruleCount());
    try std.testing.expect(first.session.mcp_selection == null);
    try std.testing.expectEqual(@as(u64, 0), first.report.catalog_generation);
    try std.testing.expectEqual(@as(usize, 1), first.session.core_session.conversation.len());
    try std.testing.expectEqualStrings(
        "survives unavailable MCP server",
        first.session.core_session.conversation.messages.items[0].blocks[0].text,
    );
    try std.testing.expectEqual(@as(usize, 2), first.report.issues.len);
    try std.testing.expectEqual(
        session_authority.AuthoritySubsystem.permission,
        first.report.issues[0].subsystem,
    );
    try std.testing.expectEqual(
        session_authority.AuthoritySubsystem.mcp,
        first.report.issues[1].subsystem,
    );
    try std.testing.expectEqual(
        session_authority.AuthorityIssueReason.unavailable,
        first.report.issues[1].reason,
    );
    try std.testing.expectEqualSlices(
        u8,
        &persisted_entries[0].server_binding_identity,
        &first.report.issues[1].server_binding_identity,
    );
    var first_description = try first.session.describe(std.testing.allocator);
    defer first_description.deinit();
    try std.testing.expectEqual(@as(usize, 2), first_description.authority_issues.len);
    try std.testing.expectEqualSlices(
        u8,
        &first.report.issues[1].issue_id,
        &first_description.authority_issues[1].issue_id,
    );

    // Once the stale authority is invalidated, the degraded Session remains
    // durably exportable: no old Runtime generation is paired with an empty
    // MCP section, and the resulting checkpoint restores again.
    var reexport = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer reexport.deinit();
    _ = try first.session.exportCheckpoint(limits, reexport.sink());
    var decoded = try session_checkpoint.decodeFromSource(
        std.testing.allocator,
        reexport.source(),
        limits,
    );
    defer decoded.deinit();
    try std.testing.expectEqual(@as(u64, 0), decoded.descriptor.catalog_generation);
    try std.testing.expectEqual(@as(usize, 0), decoded.mcp_state.len);
    Cleanup.session(first.session);
    first_live = false;

    const second = try restoreCheckpoint(
        &runtime,
        restore_config,
        &no_binding,
        reexport.source(),
        limits,
    );
    defer Cleanup.session(second.session);
    try std.testing.expectEqual(@as(usize, 1), second.session.core_session.conversation.len());
    try std.testing.expectEqual(@as(u32, 0), second.report.mcp_bindings_invalidated);
}

test "ABI Runtime rejects unknown built-ins before publishing a handle" {
    for ([_][]const u8{ "UnknownBuiltinTool", "EnterWorktreeUnknown", "ExitWorktreeUnknown" }) |name| {
        const names = [_]wire.BytesViewV1{view(name)};
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.builtin_tools = &names;
        config.builtin_tool_count = names.len;
        var runtime: ?*wire.RuntimeHandle = null;
        var diagnostic = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
        defer bufferRelease(&diagnostic);
        defer if (runtime != null) {
            _ = runtimeDestroy(runtime, &diagnostic);
        };
        try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, runtimeCreate(&config, null, &runtime, &diagnostic));
        try std.testing.expect(runtime == null);
    }
}

test "ABI Runtime admits Session-owned workspace tools into its selected catalog" {
    for ([_][]const u8{ "EnterWorktree", "ExitWorktree" }) |name| {
        const names = [_]wire.BytesViewV1{view(name)};
        var config = std.mem.zeroes(wire.RuntimeConfigV1);
        config.struct_size = @sizeOf(wire.RuntimeConfigV1);
        config.builtin_tools = &names;
        config.builtin_tool_count = names.len;
        var runtime: ?*wire.RuntimeHandle = null;
        var diagnostic = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
        defer bufferRelease(&diagnostic);
        try std.testing.expectEqual(wire.STATUS_OK, runtimeCreate(&config, null, &runtime, &diagnostic));
        defer _ = runtimeDestroy(runtime, &diagnostic);
        try std.testing.expect(runtime != null);
        try std.testing.expect(runtimeFrom(runtime.?).core_runtime.catalog.find(name) != null);
    }
}

test "ABI Runtime selects Glob and Grep and names a missing ripgrep" {
    const names = [_]wire.BytesViewV1{ view("Read"), view("Glob"), view("Grep") };
    var config = std.mem.zeroes(wire.RuntimeConfigV1);
    config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    config.builtin_tools = &names;
    config.builtin_tool_count = names.len;
    var runtime: ?*wire.RuntimeHandle = null;
    var diagnostic = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
    defer bufferRelease(&diagnostic);
    defer core.util_toolchain.test_ripgrep_override = null;

    core.util_toolchain.test_ripgrep_override = true;
    try std.testing.expectEqual(wire.STATUS_OK, runtimeCreate(&config, null, &runtime, &diagnostic));
    const created = runtimeFrom(runtime.?);
    for ([_][]const u8{ "Glob", "Grep" }) |name| try std.testing.expect(created.core_runtime.catalog.find(name) != null);
    try std.testing.expectEqual(wire.STATUS_OK, runtimeDestroy(runtime, &diagnostic));
    runtime = null;

    core.util_toolchain.test_ripgrep_override = false;
    try std.testing.expectEqual(wire.STATUS_INVALID_ARGUMENT, runtimeCreate(&config, null, &runtime, &diagnostic));
    try std.testing.expect(runtime == null);
    const detail = diagnostic.ptr.?[0..@intCast(diagnostic.len)];
    try std.testing.expect(std.mem.indexOf(u8, detail, "ripgrep") != null);
}

test "ABI Runtime accepts Session-owned WebSearch and WebFetch built-ins" {
    const names = [_]wire.BytesViewV1{ view("WebSearch"), view("WebFetch") };
    var config = std.mem.zeroes(wire.RuntimeConfigV1);
    config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    config.builtin_tools = &names;
    config.builtin_tool_count = names.len;
    var runtime: ?*wire.RuntimeHandle = null;
    var diagnostic = wire.OwnedBytesV1{ .ptr = null, .len = 0 };
    defer bufferRelease(&diagnostic);

    try std.testing.expectEqual(wire.STATUS_OK, runtimeCreate(&config, null, &runtime, &diagnostic));
    try std.testing.expect(runtime != null);
    try std.testing.expectEqual(wire.STATUS_OK, runtimeDestroy(runtime, &diagnostic));
}

test "ABI Runtime applies tool-name grammar to built-ins and Host tools" {
    const Probe = struct {
        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, _: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            return wire.HOST_FAILED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    var runtime: ?*wire.RuntimeHandle = null;

    const invalid_builtin_names = [_]wire.BytesViewV1{view("1bad")};
    var runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    runtime_config.builtin_tools = &invalid_builtin_names;
    runtime_config.builtin_tool_count = invalid_builtin_names.len;
    try std.testing.expectEqual(
        wire.STATUS_INVALID_ARGUMENT,
        runtimeCreate(&runtime_config, null, &runtime, &diagnostic),
    );
    try std.testing.expect(runtime == null);
    bufferRelease(&diagnostic);

    var host = std.mem.zeroes(wire.HostToolV1);
    host.struct_size = @sizeOf(wire.HostToolV1);
    host.name = view("bad:name");
    host.description = view("test");
    host.input_schema_json = view("{\"type\":\"object\"}");
    host.execute = Probe.execute;
    host.release_result = Probe.release;
    runtime_config = std.mem.zeroes(wire.RuntimeConfigV1);
    runtime_config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    runtime_config.host_tools = @ptrCast(&host);
    runtime_config.host_tool_count = 1;
    try std.testing.expectEqual(
        wire.STATUS_INVALID_ARGUMENT,
        runtimeCreate(&runtime_config, null, &runtime, &diagnostic),
    );
    try std.testing.expect(runtime == null);
    bufferRelease(&diagnostic);

    host.name = view(model_skill_tool.TOOL_NAME);
    try std.testing.expectEqual(
        wire.STATUS_INVALID_ARGUMENT,
        runtimeCreate(&runtime_config, null, &runtime, &diagnostic),
    );
    try std.testing.expect(runtime == null);
}

test "ABI Runtime reports oversized Host schemas as resource limits" {
    const Probe = struct {
        var byte: u8 = 0;

        fn execute(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, _: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            return wire.HOST_FAILED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var host = std.mem.zeroes(wire.HostToolV1);
    host.struct_size = @sizeOf(wire.HostToolV1);
    host.name = view("OversizedSchema");
    host.description = view("test");
    host.input_schema_json = .{
        .ptr = @ptrCast(&Probe.byte),
        .len = wire.MAX_TOOL_SCHEMA_BYTES_V1 + 1,
    };
    host.execute = Probe.execute;
    host.release_result = Probe.release;
    var config = std.mem.zeroes(wire.RuntimeConfigV1);
    config.struct_size = @sizeOf(wire.RuntimeConfigV1);
    config.host_tools = @ptrCast(&host);
    config.host_tool_count = 1;
    var runtime: ?*wire.RuntimeHandle = null;
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    try std.testing.expectEqual(wire.STATUS_RESOURCE_LIMIT, runtimeCreate(&config, null, &runtime, &diagnostic));
    try std.testing.expect(runtime == null);
}

test "AbiSession model mutation delegates atomically through the shared gate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    try native_session.conversation.appendText(.user, "preserved");

    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
    };
    native_session.session_rules.rememberAllow("Read");
    const conversation_ptr = native_session.conversation.messages.items.ptr;

    try session.setModel("missing-model-is-locally-valid");
    try std.testing.expectEqualStrings(
        "missing-model-is-locally-valid",
        native_session.provider.provider().model(),
    );
    try std.testing.expect(native_session.conversation.messages.items.ptr == conversation_ptr);
    try std.testing.expectEqual(
        core.permission_session_rules.SessionRules.Decision.allow,
        native_session.session_rules.decisionFor("Read").?,
    );
    try std.testing.expect(session.skill_binding == null);
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);

    session.call_state = .running;
    try std.testing.expectError(error.SessionBusy, session.setModel("busy-model"));
    try std.testing.expectEqualStrings("missing-model-is-locally-valid", native_session.model);
    session.call_state = .idle;

    session.facade_poisoned.store(true, .release);
    try std.testing.expectError(error.InvalidSessionState, session.setModel("poisoned-model"));
    try std.testing.expectEqualStrings("missing-model-is-locally-valid", native_session.model);
}

test "Revision 6 AgentCore permission rule mutation is atomic and invalidates Session grants" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root_buffer[0..root_len] },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    native_session.session_rules.rememberAllow("Bash");

    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .permission_state = try session_permission.State.init(std.testing.allocator, 1),
    };
    defer session.permission_state.deinit();
    session.policy_fingerprint = try session_permission.computePolicyFingerprint(
        std.testing.allocator,
        .default,
        null,
        .{
            .root = native_session.workspace.root,
            .home = native_session.workspace.home,
            .shell = native_session.workspace.shell,
        },
        &.{},
    );
    const arguments_digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"command\":\"echo ok\"}",
        .{},
    );
    const candidate = (try session_permission.deriveRuleCandidate(.{
        .namespace = .builtin,
        .name = "Bash",
    }, arguments_digest)).?;
    _ = try session.permission_state.remember(.allow_session, candidate, 1);
    const initial_fingerprint = session.policy_fingerprint;

    try session.updatePermissionRules(.{
        .allow = &.{"Write"},
        .deny = &.{"Bash"},
    });
    try std.testing.expectEqual(@as(u64, 2), session.policy_generation);
    try std.testing.expectEqual(@as(u64, 2), session.permission_state.generation());
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    try std.testing.expect(!std.mem.eql(
        u8,
        &initial_fingerprint,
        &session.policy_fingerprint,
    ));
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(
            &native_session.permission_ctx,
            "Bash",
            "{\"command\":\"echo ok\"}",
        ),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(
            &native_session.permission_ctx,
            "Write",
            "{\"file_path\":\"ordinary.txt\"}",
        ),
    );
    try std.testing.expect(native_session.session_rules.isAllowed("Bash"));
    const published = native_session.permission_ctx.settings;
    _ = try session.permission_state.remember(.deny_session, candidate, 2);
    const published_generation = session.policy_generation;
    const published_fingerprint = session.policy_fingerprint;

    try std.testing.expectError(
        error.InvalidRule,
        session.updatePermissionRules(.{ .allow = &.{"Bash("} }),
    );
    try std.testing.expect(native_session.permission_ctx.settings == published);
    try std.testing.expectEqual(published_generation, session.policy_generation);
    try std.testing.expectEqual(published_generation, session.permission_state.generation());
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    try std.testing.expect(std.mem.eql(
        u8,
        &published_fingerprint,
        &session.policy_fingerprint,
    ));
    try std.testing.expectEqual(
        session_permission.Decision.deny,
        (try session.permission_state.decide(
            .{ .namespace = .builtin, .name = "Bash" },
            .{ .arguments_digest = arguments_digest },
            .undecided,
            .{ .decision = .ask, .source = .mode_fallback },
        )).decision,
    );
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);

    // A valid replacement must also remain fully off-side when the durable
    // Session budget cannot reserve the post-mutation checkpoint plus the
    // minimum next-Run terminal space.
    const before_budget_rejection = try session.measureDurableUsage();
    const permission_profile = session_budget.Profile{
        .hard_bytes = before_budget_rejection.total_bytes,
        .soft_bytes = before_budget_rejection.total_bytes - 1,
        .input_cap_bytes = 64,
        .provider_request_cap_bytes = 64,
        .provider_result_cap_bytes = 64,
        .tool_result_cap_bytes = 32,
        .mcp_result_cap_bytes = 32,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    session.budget_state = try session_budget.SessionState.init(permission_profile);
    try session.budget_state.updateUsage(before_budget_rejection.total_bytes);
    try std.testing.expectError(
        error.CheckpointBudgetRequired,
        session.updatePermissionRules(.{ .allow = &.{"Read"} }),
    );
    try std.testing.expect(native_session.permission_ctx.settings == published);
    try std.testing.expectEqual(published_generation, session.policy_generation);
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    try std.testing.expect(std.mem.eql(
        u8,
        &published_fingerprint,
        &session.policy_fingerprint,
    ));
    try std.testing.expectEqual(
        before_budget_rejection.total_bytes,
        session.budget_state.durable_usage_bytes,
    );
    try std.testing.expectEqual(
        session_budget.Outcome.budget_required,
        session.budget_state.last_outcome,
    );

    session.call_state = .running;
    try std.testing.expectError(
        error.SessionBusy,
        session.updatePermissionRules(.{}),
    );
    session.call_state = .idle;
    try std.testing.expect(native_session.permission_ctx.settings == published);

    session.facade_poisoned.store(true, .release);
    try std.testing.expectError(
        error.InvalidSessionState,
        session.updatePermissionRules(.{}),
    );
    try std.testing.expect(native_session.permission_ctx.settings == published);
}

test "permission mode update starts a generation, revokes Session grants and fails atomically (#236)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root_buffer[0..root_len] },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    const workspace: core.agent_session.WorkspaceConfig = .{
        .root = native_session.workspace.root,
        .home = native_session.workspace.home,
        .shell = native_session.workspace.shell,
    };

    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .permission_state = try session_permission.State.init(std.testing.allocator, 1),
    };
    defer session.permission_state.deinit();
    session.policy_root = try policy_frame.PolicyFrame.createRoot(
        std.testing.allocator,
        &.{"Bash"},
        native_session.workspace.shell,
        .default,
        native_session.permission_ctx.match_ctx,
    );
    defer if (session.policy_root) |root| root.release();
    const rules = core.permission_settings.RuleSetInput{ .deny = &.{"Bash(rm *)"} };
    try session.updatePermissionRules(rules);
    try std.testing.expectEqual(@as(u64, 2), session.policy_generation);

    const arguments_digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"command\":\"echo ok\"}",
        .{},
    );
    const bash: session_permission.ToolIdentity = .{ .namespace = .builtin, .name = "Bash" };
    const candidate = (try session_permission.deriveRuleCandidate(bash, arguments_digest)).?;
    _ = try session.permission_state.remember(.allow_session, candidate, 2);
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    const write_args = "{\"file_path\":\"ordinary.txt\",\"content\":\"x\"}";
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(&native_session.permission_ctx, "Write", write_args),
    );

    // A change: new generation, no grants, the fingerprint a fresh Session
    // with this mode and these rules would have, and a frame that agrees.
    try session.updatePermissionMode(.accept_edits);
    try std.testing.expectEqual(core.types.PermissionMode.accept_edits, native_session.permission_ctx.modeValue());
    try std.testing.expectEqual(@as(u64, 3), session.policy_generation);
    try std.testing.expectEqual(@as(u64, 3), session.permission_state.generation());
    try std.testing.expectEqual(@as(usize, 0), session.permission_state.ruleCount());
    const expected_fingerprint = try session_permission.computePolicyFingerprint(
        std.testing.allocator,
        .accept_edits,
        rules,
        workspace,
        &.{},
    );
    try std.testing.expectEqualSlices(u8, &expected_fingerprint, &session.policy_fingerprint);
    try std.testing.expectEqual(core.types.PermissionMode.accept_edits, session.policy_root.?.permissionMode());
    try std.testing.expectEqual(@as(usize, 1), session.policy_root.?.effectiveTools().len);
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&native_session.permission_ctx, "Write", write_args),
    );
    // Explicit rules are their own layer and still apply.
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&native_session.permission_ctx, "Bash", "{\"command\":\"rm -rf x\"}"),
    );
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);

    // The current mode changes nothing: same generation, grants kept.
    _ = try session.permission_state.remember(.deny_session, candidate, 3);
    const published_fingerprint = session.policy_fingerprint;
    const published_root = session.policy_root;
    try session.updatePermissionMode(.accept_edits);
    try std.testing.expectEqual(@as(u64, 3), session.policy_generation);
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    try std.testing.expect(session.policy_root == published_root);

    // Core refuses at the last step (a Provider cancel is still draining):
    // the budget, generation, grants, fingerprint and frame stay as published.
    const usage_before = session.budget_state.durable_usage_bytes;
    native_session.in_flight_provider_cancels = 1;
    try std.testing.expectError(error.SessionBusy, session.updatePermissionMode(.dont_ask));
    native_session.in_flight_provider_cancels = 0;
    session.call_state = .running;
    try std.testing.expectError(error.SessionBusy, session.updatePermissionMode(.dont_ask));
    session.call_state = .idle;
    session.facade_poisoned.store(true, .release);
    try std.testing.expectError(error.InvalidSessionState, session.updatePermissionMode(.dont_ask));
    session.facade_poisoned.store(false, .release);
    try std.testing.expectEqual(core.types.PermissionMode.accept_edits, native_session.permission_ctx.modeValue());
    try std.testing.expectEqual(@as(u64, 3), session.policy_generation);
    try std.testing.expectEqual(@as(u64, 3), session.permission_state.generation());
    try std.testing.expectEqual(@as(usize, 1), session.permission_state.ruleCount());
    try std.testing.expectEqualSlices(u8, &published_fingerprint, &session.policy_fingerprint);
    try std.testing.expect(session.policy_root == published_root);
    try std.testing.expectEqual(usage_before, session.budget_state.durable_usage_bytes);
    try std.testing.expectEqual(
        session_permission.Decision.deny,
        (try session.permission_state.decide(
            bash,
            .{ .arguments_digest = arguments_digest },
            .undecided,
            .{ .decision = .ask, .source = .mode_fallback },
        )).decision,
    );
}

test "permission mode update refuses a mode the Session's settings disable; decisions never run under one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root_buffer[0..root_len] },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .permission_state = try session_permission.State.init(std.testing.allocator, 1),
    };
    defer session.permission_state.deinit();
    session.policy_root = try policy_frame.PolicyFrame.createRoot(
        std.testing.allocator,
        &.{"Bash"},
        native_session.workspace.shell,
        .default,
        native_session.permission_ctx.match_ctx,
    );
    defer if (session.policy_root) |root| root.release();

    // An AgentCore Session's settings are the Host-imported rule layer, which
    // cannot disable a mode. Put on a layer that does, as a settings-bearing
    // Session would carry.
    const no_rules: []const core.permission_settings.Rule = &.{};
    const layers = [_]core.permission_settings.Layer{.{
        .source = .host,
        .allow = no_rules,
        .ask = no_rules,
        .deny = no_rules,
        .disable_bypass_permissions_mode = true,
        .disable_auto_mode = true,
    }};
    const disabling = core.permission_settings.MergedSettings{ .layers = &layers, .allocator = std.testing.allocator };
    try std.testing.expect(native_session.permission_ctx.settings == null);
    native_session.permission_ctx.settings = &disabling;
    defer native_session.permission_ctx.settings = null;

    const fingerprint = session.policy_fingerprint;
    const root = session.policy_root;
    const usage_before = session.budget_state.durable_usage_bytes;
    for ([_]core.types.PermissionMode{ .bypass_permissions, .bypass, .auto }) |mode| {
        try std.testing.expectError(error.PermissionModeDisabled, session.updatePermissionMode(mode));
    }
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    try std.testing.expectEqual(
        wire.STATUS_INVALID_ARGUMENT,
        sessionUpdatePermissionMode(session.handle(), wire.PERMISSION_FULL_ACCESS, &diagnostic),
    );
    const detail = diagnostic.ptr.?[0..@intCast(diagnostic.len)];
    try std.testing.expect(std.mem.indexOf(u8, detail, "PermissionModeDisabled") != null);
    try std.testing.expectEqual(core.types.PermissionMode.default, native_session.permission_ctx.modeValue());
    try std.testing.expectEqual(@as(u64, 1), session.policy_generation);
    try std.testing.expectEqualSlices(u8, &fingerprint, &session.policy_fingerprint);
    try std.testing.expect(session.policy_root == root);
    try std.testing.expectEqual(usage_before, session.budget_state.durable_usage_bytes);
    try std.testing.expectEqual(AbiSession.CallState.idle, session.call_state);
    // An allowed mode still applies through the same entry.
    var accepted = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&accepted);
    try std.testing.expectEqual(
        wire.STATUS_OK,
        sessionUpdatePermissionMode(session.handle(), wire.PERMISSION_ACCEPT_EDITS, &accepted),
    );
    try std.testing.expectEqual(core.types.PermissionMode.accept_edits, native_session.permission_ctx.modeValue());

    // Twin: without the switches the refused mode applies.
    native_session.permission_ctx.settings = null;
    try session.updatePermissionMode(.bypass_permissions);
    try std.testing.expectEqual(core.types.PermissionMode.bypass_permissions, native_session.permission_ctx.modeValue());
}

test "Session Skill selection update is explicit atomic and selection-only" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    var workspace = try skill_catalog_handles.CanonicalWorkspace.init(
        std.testing.allocator,
        root_buffer[0..root_len],
        "",
    );
    defer workspace.deinit();

    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{
            .root = workspace.root,
            .home = workspace.home,
            .shell = .disabled,
        },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;

    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x41} ** 32,
        ),
        .materializations = undefined,
    };
    var other_runtime = AbiRuntime{
        .core_runtime = undefined,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x42} ** 32,
        ),
        .materializations = undefined,
    };
    const scope_id = try runtime.catalogs.scopeId(&workspace);
    const first_host = try runtime.catalogs.query(io, &workspace, "first", &.{}, .{});
    const second_host = try runtime.catalogs.query(io, &workspace, "second", &.{}, .{});
    const foreign_host = try other_runtime.catalogs.query(io, &workspace, "foreign", &.{}, .{});
    defer foreign_host.release() catch unreachable;
    const all_enabled = skill_availability.Spec{
        .default_state = .enabled,
        .exceptions = &.{},
    };
    try std.testing.expect((try createInitialSkillBinding(
        &runtime,
        &scope_id,
        null,
        null,
        null,
    )) == null);
    try std.testing.expectError(error.InvalidSkillBinding, createInitialSkillBinding(
        &runtime,
        &scope_id,
        null,
        first_host,
        null,
    ));
    try std.testing.expectError(error.InvalidSkillBinding, createInitialSkillBinding(
        &runtime,
        &scope_id,
        null,
        null,
        &all_enabled,
    ));
    const initial_binding = (try createInitialSkillBinding(
        &runtime,
        &scope_id,
        null,
        first_host,
        &all_enabled,
    )).?;
    const first_cell = initial_binding.cell;
    try first_host.release();

    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .runtime = &runtime,
        .workspace_scope_id = scope_id,
        .skill_binding = initial_binding,
    };

    session.call_state = .running;
    try std.testing.expectError(error.SessionBusy, session.updateSkills(second_host, all_enabled));
    try std.testing.expect(session.skill_binding.?.cell == first_cell);
    session.call_state = .idle;
    session.facade_poisoned.store(true, .release);
    try std.testing.expectError(
        error.InvalidSessionState,
        session.updateSkills(null, all_enabled),
    );
    session.facade_poisoned.store(false, .release);
    try std.testing.expectError(error.WrongRuntime, session.updateSkills(foreign_host, all_enabled));
    try std.testing.expect(session.skill_binding.?.cell == first_cell);

    const foreign_id = [_]u8{'f'} ** 64;
    const invalid_exceptions = [_]skill_availability.Exception{
        .{ .skill_id = &foreign_id, .visibility = .off },
    };
    try std.testing.expectError(error.ResourceLimit, session.updateSkills(null, .{
        .default_state = .enabled,
        .exceptions = &invalid_exceptions,
    }));
    try std.testing.expect(session.skill_binding.?.cell == first_cell);
    try std.testing.expectError(error.ResourceLimit, session.updateSkills(second_host, .{
        .default_state = .enabled,
        .exceptions = &invalid_exceptions,
    }));
    try std.testing.expect(session.skill_binding.?.cell == first_cell);
    try std.testing.expectEqual(@as(usize, 1), second_host.cell.references);

    const skill_state_before = try session_authority.encodeSkillState(
        std.testing.allocator,
        session.skill_binding.?.snapshot(),
        &session.skill_binding.?.selection,
    );
    defer std.testing.allocator.free(skill_state_before);
    const before_skill_budget_rejection = try session.measureDurableUsage();
    const skill_profile = session_budget.Profile{
        .hard_bytes = before_skill_budget_rejection.total_bytes + 255,
        .soft_bytes = before_skill_budget_rejection.total_bytes + 254,
        .input_cap_bytes = 64,
        .provider_request_cap_bytes = 64,
        .provider_result_cap_bytes = 64,
        .tool_result_cap_bytes = 32,
        .mcp_result_cap_bytes = 32,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    session.budget_state = try session_budget.SessionState.init(skill_profile);
    try session.budget_state.updateUsage(before_skill_budget_rejection.total_bytes);
    try std.testing.expectError(
        error.CheckpointBudgetRequired,
        session.updateSkills(null, .{
            .default_state = .disabled,
            .exceptions = &.{},
        }),
    );
    const skill_state_after = try session_authority.encodeSkillState(
        std.testing.allocator,
        session.skill_binding.?.snapshot(),
        &session.skill_binding.?.selection,
    );
    defer std.testing.allocator.free(skill_state_after);
    try std.testing.expectEqualSlices(u8, skill_state_before, skill_state_after);
    try std.testing.expect(session.skill_binding.?.cell == first_cell);
    try std.testing.expectEqual(@as(usize, 1), first_cell.references);
    try std.testing.expectEqual(
        before_skill_budget_rejection.total_bytes,
        session.budget_state.durable_usage_bytes,
    );
    try std.testing.expectEqual(
        session_budget.Outcome.budget_required,
        session.budget_state.last_outcome,
    );

    session.budget_state = try session_budget.SessionState.init(.{});
    try session.budget_state.updateUsage(before_skill_budget_rejection.total_bytes);

    try session.updateSkills(null, .{
        .default_state = .disabled,
        .exceptions = &.{},
    });
    try std.testing.expect(session.skill_binding.?.cell == first_cell);
    try std.testing.expectEqual(@as(usize, 1), first_cell.references);

    const second_cell = second_host.cell;
    try session.updateSkills(second_host, all_enabled);
    try std.testing.expect(session.skill_binding.?.cell == second_cell);
    try std.testing.expectEqual(@as(usize, 2), second_cell.references);
    try second_host.release();

    var call = try runtime.catalogs.enterCall();
    session.skill_binding.?.deinit(&runtime.catalogs);
    session.skill_binding = null;
    call.deinit();
    try std.testing.expectError(
        error.SkillCatalogNotBound,
        session.updateSkills(null, all_enabled),
    );
    try runtime.catalogs.tryBeginDestroy();
    runtime.catalogs.finishDestroy();
}

test "disabled AgentCore Skill fails before admission and materialization" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    const root_frame = try policy_frame.PolicyFrame.createRoot(
        std.testing.allocator,
        &.{},
        .disabled,
        .default,
        .{ .cwd = cwd, .project_root = cwd, .home = cwd },
    );
    defer root_frame.release();
    var materializations = try skill_materialization.Manager.init(std.testing.allocator);
    defer materializations.deinit() catch unreachable;
    const record = skill_catalog.SkillRecord{
        .skill_id = [_]u8{'a'} ** 64,
        .execution_id = [_]u8{'e'} ** 64,
        .invocation_name = "review",
        .definition = .{
            .name = "Review",
            .description = "Review",
            .body = "Review the target.",
            .allowed_tools = &.{},
            .disallowed_tools = &.{},
            .arguments = &.{},
            .disable_model_invocation = false,
            .when_to_use = "",
            .description_source = .frontmatter,
            .warnings = .{},
            .argument_hint = "",
            .user_invocable = true,
            .context = .inline_ctx,
            .agent = "",
            .model = "",
            .shell = "bash",
            .source_path = "",
        },
        .directories = &.{},
        .files = &.{},
    };
    var snapshot_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer snapshot_arena.deinit();
    var snapshot = skill_catalog.Snapshot{
        .owner_allocator = std.testing.allocator,
        .arena = snapshot_arena,
        .scope_id = [_]u8{'c'} ** 64,
        .revision = [_]u8{'b'} ** 64,
        .health = .healthy,
        .skills = &.{record},
        .issues = &.{},
        .descriptor_json = "",
        .content_bytes = 0,
        .resident_bytes = 0,
    };
    var cell = skill_catalog_handles.CatalogCell{
        .runtime = undefined,
        .snapshot = &snapshot,
        .references = 1,
        .accounted_bytes = 0,
    };
    const selection = try skill_availability.Selection.init(
        std.testing.allocator,
        &snapshot,
        .{ .default_state = .disabled, .exceptions = &.{} },
    );
    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .skill_binding = .{ .cell = &cell, .selection = selection },
        .policy_root = root_frame,
    };
    defer {
        session.skill_binding.?.selection.deinit();
        session.skill_binding = null;
    }
    const initial_messages = native_session.conversation.messages.items.len;

    try std.testing.expect(!model_skill_tool.Environment.hasModelInvocable(
        &snapshot,
        session.skill_binding.?.view(),
    ));
    try std.testing.expectError(error.SkillDisabled, session.runSkill(
        &materializations,
        1,
        &snapshot.revision,
        &record.execution_id,
        "{\"values\":[]}",
        1,
        0,
        null,
    ));
    try std.testing.expectEqual(
        wire.STATUS_SKILL_POLICY_VIOLATION,
        skillRunErrorStatus(&session, error.SkillDisabled),
    );
    try std.testing.expectEqual(@as(u64, 0), native_session.last_run_id);
    try std.testing.expectEqual(initial_messages, native_session.conversation.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), materializations.active_count);

    session.skill_binding.?.selection.deinit();
    session.skill_binding.?.selection = try skill_availability.Selection.init(
        std.testing.allocator,
        &snapshot,
        .{ .default_state = .enabled, .exceptions = &.{} },
    );
    session.budget_state = try session_budget.SessionState.init(.{
        .input_cap_bytes = 128,
    });
    try std.testing.expectError(error.CheckpointBudgetRequired, session.runSkill(
        &materializations,
        1,
        &snapshot.revision,
        &record.execution_id,
        "{\"values\":[]}",
        1,
        0,
        null,
    ));
    try std.testing.expectEqual(@as(u64, 0), native_session.last_run_id);
    try std.testing.expectEqual(initial_messages, native_session.conversation.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), materializations.active_count);
}

test "checkpoint budget rejects text before consuming run identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    const profile = session_budget.Profile{
        .hard_bytes = 4096,
        .soft_bytes = 3072,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = 1024,
        .provider_result_cap_bytes = 512,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    var facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .budget_state = try session_budget.SessionState.init(profile),
    };
    var materializations = try skill_materialization.Manager.init(
        std.testing.allocator,
    );
    defer materializations.deinit() catch unreachable;
    var oversized: [1025]u8 = undefined;
    @memset(&oversized, 'x');
    const before_messages = native_session.conversation.messages.items.len;
    var before = try native_session.snapshotCommitted();
    const before_run_id = before.last_run_id;
    before.deinit();

    try std.testing.expectError(
        error.CheckpointBudgetRequired,
        facade.runTextWithBoundSkills(
            &materializations,
            1,
            &oversized,
            1,
            0,
        ),
    );

    var after = try native_session.snapshotCommitted();
    defer after.deinit();
    try std.testing.expectEqual(before_run_id, after.last_run_id);
    try std.testing.expectEqual(
        before_messages,
        native_session.conversation.messages.items.len,
    );
    try std.testing.expectEqual(
        session_budget.Outcome.budget_required,
        facade.budget_state.last_outcome,
    );
}

test "budgeted Run completes with an active background job" {
    // Regression invariant: Run finalization may measure durable state while a
    // runtime job exists; the checkpoint export eligibility contract remains
    // enforced by snapshotCommitted() on the explicit export path.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Bash"} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd, .shell = .unrestricted },
        .allowed_tools = &.{"Bash"},
    });
    defer native_session.destroy() catch unreachable;
    const active_job = try native_session.jobs.?.spawnBackground(test_long_running_command, cwd);
    native_session.jobs.?.reapExited();
    try std.testing.expectEqual(
        process.ReapStatus.running,
        process.reapNonblock(native_session.jobs.?.get(active_job.idSlice()).?.proc),
    );
    try std.testing.expectEqual(
        core.job_registry.JobStatus.running,
        native_session.jobs.?.get(active_job.idSlice()).?.status,
    );

    var facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .budget_state = try session_budget.SessionState.init(.{
            .hard_bytes = 1 << 20,
            .soft_bytes = (1 << 20) - 1,
            .input_cap_bytes = 4096,
            .provider_request_cap_bytes = 64 * 1024,
            .provider_result_cap_bytes = 4096,
            .tool_result_cap_bytes = 4096,
            .mcp_result_cap_bytes = 4096,
            .audit_reserve_bytes = 64,
            .terminal_reserve_bytes = 128,
        }),
    };
    var test_provider = CompactBudgetTestProvider{
        .allocator = std.testing.allocator,
        .payload_bytes = 0,
    };
    const prompt = "complete while server runs";
    const preflight = try facade.preflightRootRecords(&.{prompt});
    var controller = session_budget.Controller.init(
        std.testing.allocator,
        facade.budget_state.profile,
        preflight,
    );
    var budget_provider = session_budget.BudgetedProvider{
        .allocator = std.testing.allocator,
        .controller = &controller,
        .base = test_provider.provider(),
    };
    var admitted = try native_session.admitRun(
        1,
        .{ .ctx = &facade, .emit = AbiSession.emit },
    );
    const surface = core.agent_session.RunToolSurface{
        .definitions = native_session.tools.definitions,
        .dispatcher = native_session.tools.dispatcher(),
    };
    var budget_tools = session_budget.ToolEnvironment{
        .controller = &controller,
        .base = surface,
    };
    const result = try admitted.runUserMessagesWithToolSurfaceUsingProvider(
        &.{prompt},
        1,
        null,
        budget_tools.surface(),
        budget_provider.provider(),
    );
    _ = try facade.finishBudgetedRun(1, &controller);
    try std.testing.expect(result.stop_reason == .end_turn);
    try std.testing.expect(!facade.facade_poisoned.load(.acquire));
    try std.testing.expect(facade.budget_state.durable_usage_bytes != 0);
}

test "Permission Session grant reserves durable bytes before publication" {
    const profile = session_budget.Profile{
        .hard_bytes = 4096,
        .soft_bytes = 3072,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = 1024,
        .provider_result_cap_bytes = 512,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 128,
        .terminal_reserve_bytes = 128,
    };
    try profile.validate();
    const digest = try session_permission.digestCanonicalArguments(
        std.testing.allocator,
        "{\"command\":\"echo ok\"}",
        .{},
    );
    const candidate = (try session_permission.deriveRuleCandidate(.{
        .namespace = .builtin,
        .name = "Bash",
    }, digest)).?;
    var facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = undefined,
        .permission_state = try session_permission.State.init(
            std.testing.allocator,
            1,
        ),
    };
    defer facade.permission_state.deinit();

    var denied = session_budget.Controller.init(std.testing.allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 3900,
        .minimum_required_bytes = 3900,
    });
    facade.active_budget_controller = &denied;
    try std.testing.expectError(
        error.BudgetExhausted,
        facade.rememberPermissionResponseBudgeted(.allow_session, candidate),
    );
    try std.testing.expectEqual(@as(usize, 0), facade.permission_state.ruleCount());
    try std.testing.expectEqual(session_budget.Outcome.budget_exhausted, denied.outcome());
    try std.testing.expectEqual(@as(u64, 0), denied.reserved_bytes);

    var admitted = session_budget.Controller.init(std.testing.allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 1000,
        .minimum_required_bytes = 1000,
    });
    facade.active_budget_controller = &admitted;
    try std.testing.expectEqual(
        session_permission.RememberResult.added,
        try facade.rememberPermissionResponseBudgeted(.allow_session, candidate),
    );
    try std.testing.expectEqual(@as(usize, 1), facade.permission_state.ruleCount());
    try std.testing.expectEqual(@as(u64, 0), admitted.reserved_bytes);
    try std.testing.expectEqual(
        session_permission.RememberResult.already_present,
        try facade.rememberPermissionResponseBudgeted(.allow_session, candidate),
    );
    try std.testing.expectEqual(@as(u64, 0), admitted.reserved_bytes);
    facade.active_budget_controller = null;
}

test "durable mutation is rejected before model publication" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    var facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
    };
    const initial = try facade.measureDurableUsage();
    const profile = session_budget.Profile{
        .hard_bytes = initial.total_bytes + 216,
        .soft_bytes = initial.total_bytes + 215,
        .input_cap_bytes = 64,
        .provider_request_cap_bytes = 64,
        .provider_result_cap_bytes = 64,
        .tool_result_cap_bytes = 32,
        .mcp_result_cap_bytes = 32,
        .audit_reserve_bytes = 16,
        .terminal_reserve_bytes = 128,
    };
    facade.budget_state = try session_budget.SessionState.init(profile);
    try facade.budget_state.updateUsage(initial.total_bytes);
    var larger_model: [64]u8 = undefined;
    @memset(&larger_model, 'm');

    try std.testing.expectError(
        error.CheckpointBudgetRequired,
        facade.setModel(&larger_model),
    );
    try std.testing.expectEqualStrings("test-model", native_session.model);
    try std.testing.expectEqual(AbiSession.CallState.idle, facade.call_state);
    try std.testing.expectEqual(
        session_budget.Outcome.budget_required,
        facade.budget_state.last_outcome,
    );
    var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
    defer bufferRelease(&diagnostic);
    try std.testing.expectEqual(
        wire.STATUS_CHECKPOINT_BUDGET_REQUIRED,
        sessionSetModel(facade.handle(), view(&larger_model), &diagnostic),
    );
    try std.testing.expectEqualStrings("test-model", native_session.model);
    try std.testing.expectEqual(AbiSession.CallState.idle, facade.call_state);
}

test "compact bounds Provider payload and preserves checkpointability" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    try native_session.conversation.appendText(.user, "old context one");
    try native_session.conversation.appendText(.assistant, "old context two");
    try native_session.conversation.appendText(.user, "recent context");
    // Default compact keeps the newest ten messages. Seed enough durable
    // history to force the summarization Provider path instead of exercising
    // the legitimate no-change fast path.
    for (0..8) |index| {
        const message = try std.fmt.allocPrint(
            std.testing.allocator,
            "compact budget source message {d}",
            .{index},
        );
        defer std.testing.allocator.free(message);
        try native_session.conversation.appendText(
            if (index % 2 == 0) .assistant else .user,
            message,
        );
    }
    native_session.conversation.setUsageAnchor(120_000);
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x95} ** 32,
        ),
        .materializations = undefined,
    };
    defer {
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    var facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .runtime = &runtime,
    };
    const initial = try facade.measureDurableUsage();
    const hard = @max(initial.total_bytes + 4096, 8192);
    const profile = session_budget.Profile{
        .hard_bytes = hard,
        .soft_bytes = hard - 1,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = 4096,
        .provider_result_cap_bytes = 64,
        .tool_result_cap_bytes = 32,
        .mcp_result_cap_bytes = 32,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    facade.budget_state = try session_budget.SessionState.init(profile);
    try facade.budget_state.updateUsage(initial.total_bytes);
    var test_provider = CompactBudgetTestProvider{
        // Provider-owned stream events follow the AgentCore Session allocator
        // contract because the consumer releases them after projection.
        .allocator = allocator,
        .payload_bytes = 512,
    };

    const before_compact_messages = native_session.conversation.len();
    const report = try facade.compactBudgetedUsingProvider(
        1,
        test_provider.provider(),
    );
    try std.testing.expectEqual(@as(u32, 1), test_provider.calls);
    try std.testing.expectEqual(
        core.compact_kernel.Outcome.refused,
        report.outcome,
    );
    try std.testing.expectEqual(
        session_budget.Outcome.resource_limit,
        facade.budget_state.last_outcome,
    );
    try std.testing.expect(!facade.facade_poisoned.load(.acquire));
    try std.testing.expect(facade.budget_state.durable_usage_bytes <= hard);
    try std.testing.expectEqual(
        before_compact_messages,
        native_session.conversation.len(),
    );
    try std.testing.expectEqualStrings(
        "old context one",
        native_session.conversation.messages.items[0].blocks[0].text,
    );
    for (native_session.conversation.messages.items) |message| {
        for (message.blocks) |block| switch (block) {
            .text => |text_block| try std.testing.expect(
                std.mem.indexOf(u8, text_block, "ssssssss") == null,
            ),
            else => {},
        };
    }
    var checkpoint = TestCheckpointBuffer{
        .allocator = std.testing.allocator,
    };
    defer checkpoint.deinit();
    _ = try facade.exportCheckpoint(profile.checkpointLimits(), checkpoint.sink());
    var decoded = try session_checkpoint.decodeFromSource(
        std.testing.allocator,
        checkpoint.source(),
        profile.checkpointLimits(),
    );
    decoded.deinit();
}

test "near-hard durable state can compact as a replacement transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x99} ** 32,
        ),
        .materializations = undefined,
    };
    defer {
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    var message_bytes: [512]u8 = undefined;
    for (0..20) |index| {
        @memset(&message_bytes, @as(u8, 'a') + @as(u8, @intCast(index % 20)));
        try native_session.conversation.appendText(
            if (index % 2 == 0) .user else .assistant,
            &message_bytes,
        );
    }
    native_session.conversation.setUsageAnchor(120_000);
    var facade = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .runtime = &runtime,
    };
    const initial = try facade.measureDurableUsage();
    const hard = initial.total_bytes + 255;
    const profile = session_budget.Profile{
        .hard_bytes = hard,
        .soft_bytes = hard - 1,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = initial.total_bytes - 1,
        .provider_result_cap_bytes = 64,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    try profile.validate();
    try std.testing.expect(
        initial.total_bytes + try profile.minimumRunReserve() > hard,
    );
    facade.budget_state = try session_budget.SessionState.init(profile);
    try facade.budget_state.updateUsage(initial.total_bytes);
    var test_provider = CompactBudgetTestProvider{
        .allocator = std.testing.allocator,
        .payload_bytes = 64,
    };

    const report = try facade.compactBudgetedUsingProvider(
        1,
        test_provider.provider(),
    );
    try std.testing.expectEqual(
        session_budget.Outcome.none,
        facade.budget_state.last_outcome,
    );
    try std.testing.expectEqual(core.compact_kernel.Outcome.compacted, report.outcome);
    try std.testing.expectEqual(@as(u32, 1), test_provider.calls);
    try std.testing.expect(!facade.facade_poisoned.load(.acquire));
    try std.testing.expect(facade.budget_state.durable_usage_bytes < initial.total_bytes);

    var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
    defer checkpoint.deinit();
    const exported = try facade.exportCheckpoint(
        profile.checkpointLimits(),
        checkpoint.sink(),
    );
    try std.testing.expect(exported.total_bytes <= hard);
}

test "admitted resource limit remains bounded and checkpointable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    var runtime = AbiRuntime{
        .core_runtime = native_runtime,
        .host_tools = &.{},
        .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
            std.testing.allocator,
            [_]u8{0x91} ** 32,
        ),
        .materializations = undefined,
    };
    defer {
        runtime.catalogs.tryBeginDestroy() catch unreachable;
        runtime.catalogs.finishDestroy();
    }
    const profile = session_budget.Profile{
        .hard_bytes = 8192,
        .soft_bytes = 6144,
        .input_cap_bytes = 1024,
        .provider_request_cap_bytes = 1024,
        .provider_result_cap_bytes = 512,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    const session = try buildAbiSession(&runtime, .{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .base_url = null,
        .permission_mode = .default,
        .permission_rules = null,
        .workspace = .{ .root = cwd, .home = cwd },
        .allowed_tools = &.{},
        .workspace_scope_id = [_]u8{0} ** 64,
        .skill_binding = null,
        .budget_profile = profile,
    });
    defer {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = sessionDestroy(session.handle(), &diagnostic);
        bufferRelease(&diagnostic);
        std.debug.assert(status == wire.STATUS_OK);
    }

    const preflight = try session.preflightRootRecords(&.{"accepted"});
    var controller = session_budget.Controller.init(
        std.testing.allocator,
        profile,
        preflight,
    );
    var reservation = try controller.beginOperation(.provider, 1);
    reservation.failResourceLimit(513);
    var sink_ctx: u8 = 0;
    var admitted = try session.core_session.admitRun(
        1,
        TestEventSink.sink(&sink_ctx),
    );
    _ = try admitted.finishWithoutConversation();
    try std.testing.expectEqual(
        session_budget.Outcome.resource_limit,
        try session.finishBudgetedRun(1, &controller),
    );

    var checkpoint = TestCheckpointBuffer{
        .allocator = std.testing.allocator,
    };
    defer checkpoint.deinit();
    const report = try session.exportCheckpoint(
        profile.checkpointLimits(),
        checkpoint.sink(),
    );
    try std.testing.expect(report.total_bytes <= profile.hard_bytes);
    var decoded = try session_checkpoint.decodeFromSource(
        std.testing.allocator,
        checkpoint.source(),
        profile.checkpointLimits(),
    );
    defer decoded.deinit();
    try std.testing.expectEqual(
        session_checkpoint.TerminalKind.resource_limit,
        decoded.descriptor.terminal_kind,
    );
    try std.testing.expectEqual(@as(u64, 1), decoded.descriptor.terminal_id);
    const last = decoded.conversation.messages.items[
        decoded.conversation.messages.items.len - 1
    ];
    try std.testing.expectEqual(core.message.Role.assistant, last.role);
    try std.testing.expectEqualStrings(
        session_budget.RESOURCE_LIMIT_MARKER,
        last.blocks[0].text,
    );
}

test "Skill materialization is post-admission and pre-Conversation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const cwd = root_buffer[0..root_len];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = cwd },
        .allowed_tools = &.{},
    });
    defer native_session.destroy() catch unreachable;
    var session = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        // This narrow facade fixture calls the real admitted-Run boundary, so
        // it must own the same RunState projector as a production ABI Session.
        // Leaving the intentionally-undefined struct default here made the
        // ReleaseSafe gate iterate 0xaa-filled ArrayList state during begin().
        .run_state_projector = run_state.Projector.init(std.testing.allocator),
    };
    defer session.run_state_projector.deinit();
    const root_frame = try policy_frame.PolicyFrame.createRoot(
        std.testing.allocator,
        &.{},
        .disabled,
        .default,
        .{ .cwd = cwd, .project_root = cwd, .home = cwd },
    );
    defer root_frame.release();
    var materializations = try skill_materialization.Manager.init(std.testing.allocator);
    defer materializations.deinit() catch unreachable;
    const record = skill_catalog.SkillRecord{
        .skill_id = [_]u8{'a'} ** 64,
        .execution_id = [_]u8{'e'} ** 64,
        .invocation_name = "review",
        .definition = .{
            .name = "Review",
            .description = "Review",
            .body = "Review the target.",
            .allowed_tools = &.{},
            .disallowed_tools = &.{},
            .arguments = &.{},
            .disable_model_invocation = false,
            .when_to_use = "",
            .description_source = .frontmatter,
            .warnings = .{},
            .argument_hint = "",
            .user_invocable = true,
            .context = .inline_ctx,
            .agent = "",
            .model = "",
            .shell = "bash",
            .source_path = "",
        },
        .directories = &.{},
        .files = &.{},
    };
    var snapshot_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer snapshot_arena.deinit();
    var snapshot = skill_catalog.Snapshot{
        .owner_allocator = std.testing.allocator,
        .arena = snapshot_arena,
        .scope_id = [_]u8{'c'} ** 64,
        .revision = [_]u8{'b'} ** 64,
        .health = .healthy,
        .skills = &.{record},
        .issues = &.{},
        .descriptor_json = "",
        .content_bytes = 0,
        .resident_bytes = 0,
    };
    _ = &snapshot;
    var plan_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer plan_arena.deinit();
    const plan = skill_activation.ActivationPlan{
        .arena = plan_arena,
        .snapshot = &snapshot,
        .skill = &snapshot.skills[0],
        .arguments = &.{},
        .requires_shell = false,
        .context = .external_run_root,
        .model_selection = .inherit_parent,
    };
    const initial_messages = native_session.conversation.messages.items.len;

    materializations.max_active_bytes = 0;
    try std.testing.expectError(
        error.ResourceLimit,
        session.admitMaterializedSkill(&materializations, 1, &plan, root_frame),
    );
    try std.testing.expectEqual(initial_messages, native_session.conversation.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), materializations.active_count);

    materializations.max_active_bytes = skill_materialization.MAX_ACTIVE_BYTES;
    try std.testing.expectError(
        error.StaleRun,
        session.admitMaterializedSkill(&materializations, 1, &plan, root_frame),
    );
    var next_run_id: u64 = 2;
    const faults = [_]skill_materialization.TestFault{
        .after_reserve,
        .after_create,
        .after_write,
        .before_verify,
        .corrupt_before_verify,
    };
    for (faults) |fault| {
        materializations.setTestFault(fault);
        try std.testing.expectError(
            error.CoreError,
            session.admitMaterializedSkill(
                &materializations,
                next_run_id,
                &plan,
                root_frame,
            ),
        );
        materializations.setTestFault(null);
        try std.testing.expectEqual(
            initial_messages,
            native_session.conversation.messages.items.len,
        );
        try std.testing.expectEqual(@as(usize, 0), materializations.active_count);
        try std.testing.expectError(
            error.StaleRun,
            session.admitMaterializedSkill(
                &materializations,
                next_run_id,
                &plan,
                root_frame,
            ),
        );
        next_run_id += 1;
    }

    materializations.setTestFault(.abort_after_create);
    const aborted = try session.admitMaterializedSkill(
        &materializations,
        next_run_id,
        &plan,
        root_frame,
    );
    materializations.setTestFault(null);
    switch (aborted) {
        .aborted => {},
        .ready => return error.ExpectedAbort,
    }
    next_run_id += 1;
    try std.testing.expectEqual(initial_messages, native_session.conversation.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), materializations.active_count);

    var admission = try session.admitMaterializedSkill(
        &materializations,
        next_run_id,
        &plan,
        root_frame,
    );
    switch (admission) {
        .aborted => return error.UnexpectedAbort,
        .ready => |*ready| {
            try native_session.abort(next_run_id, .timeout);
            const completion = try ready.finishWithoutConversation();
            try std.testing.expect(completion.aborted);
        },
    }
    try std.testing.expectEqual(initial_messages, native_session.conversation.messages.items.len);
    try std.testing.expectEqual(@as(usize, 0), materializations.active_count);
}

test "typed Skill invocation record is deterministic and JSON-safe" {
    var snapshot_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer snapshot_arena.deinit();
    var plan_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer plan_arena.deinit();
    const record = skill_catalog.SkillRecord{
        .skill_id = [_]u8{'b'} ** 64,
        .execution_id = [_]u8{'b'} ** 64,
        .invocation_name = "review:deep",
        .definition = .{
            .name = "Review",
            .description = "Review",
            .body = "Review $ARGUMENTS",
            .allowed_tools = &.{},
            .disallowed_tools = &.{},
            .arguments = &.{"target"},
            .disable_model_invocation = false,
            .when_to_use = "",
            .description_source = .frontmatter,
            .warnings = .{},
            .argument_hint = "",
            .user_invocable = true,
            .context = .inline_ctx,
            .agent = "",
            .model = "",
            .shell = "bash",
            .source_path = "",
        },
        .directories = &.{},
        .files = &.{},
    };
    var snapshot = skill_catalog.Snapshot{
        .owner_allocator = std.testing.allocator,
        .arena = snapshot_arena,
        .scope_id = [_]u8{'c'} ** 64,
        .revision = [_]u8{'a'} ** 64,
        .health = .healthy,
        .skills = &.{record},
        .issues = &.{},
        .descriptor_json = "",
        .content_bytes = 0,
        .resident_bytes = 0,
    };
    _ = &snapshot;
    const arguments = [_][]const u8{"src/\"quoted\"\nfile.zig"};
    const plan = skill_activation.ActivationPlan{
        .arena = plan_arena,
        .snapshot = &snapshot,
        .skill = &snapshot.skills[0],
        .arguments = &arguments,
        .requires_shell = false,
        .context = .external_run_root,
        .model_selection = .inherit_parent,
    };
    const encoded = try canonicalInvocationRecord(std.testing.allocator, &plan);
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings(
        "{\"type\":\"metask.skill-invocation/v1\",\"catalog_revision\":\"" ++
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
            "\",\"skill_id\":\"" ++
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++
            "\",\"invocation_name\":\"review:deep\",\"arguments\":{\"values\":[\"src/\\\"quoted\\\"\\nfile.zig\"]}}",
        encoded,
    );
}

test "fork depth uses the shared child-agent recursion ceiling" {
    try std.testing.expectEqual(@as(u8, 1), try ForkExecutorContext.childDepth(0));
    try std.testing.expectEqual(
        core.tool_context.MAX_AGENT_DEPTH,
        try ForkExecutorContext.childDepth(core.tool_context.MAX_AGENT_DEPTH - 1),
    );
    try std.testing.expectError(
        error.AgentDepthExceeded,
        ForkExecutorContext.childDepth(core.tool_context.MAX_AGENT_DEPTH),
    );
}

// ── Issue #430: automatic compaction and continuation inside one Run ────────
//
// These drive the production Run composition (`runRootWithBoundSkillsUsing
// Provider`: budget controller, budgeted Provider, response admission,
// compaction control, input budget, terminal reconciliation) over a scripted
// base Provider with a controlled window, so each test can count the real
// sampling and compaction requests and inspect the durable state they leave.

const AutoCompactScriptProvider = struct {
    const Step = union(enum) {
        /// A final answer.
        text: []const u8,
        /// Visible text plus one tool call; the turn continues.
        tool: struct { text: []const u8, name: []const u8, input: []const u8 },
        /// The provider refuses the request as too long, before any stream.
        context_window_exceeded,
    };
    const SummaryStep = enum { summarize, abort_run, fail };
    const Hook = *const fn (self: *AutoCompactScriptProvider) void;

    model_name: []const u8,
    sampling: []const Step,
    summary: SummaryStep = .summarize,
    window_tokens: u32 = 200_000,
    facade: ?*AbiSession = null,
    run_id: u64 = 0,
    on_sampling: ?Hook = null,
    on_summary: ?Hook = null,
    sampling_calls: u32 = 0,
    summary_calls: u32 = 0,
    /// Message count of each sampling request, in order.
    sampling_messages: [8]usize = [_]usize{0} ** 8,
    hook_failed: bool = false,
    estimate_checked: bool = false,
    /// A copy of the live Conversation at the first sampling request after a
    /// compaction, and what `measureRunCheckpoint` said it would export as.
    mid_run_state: ?core.conversation.Conversation = null,
    mid_run_measured: u64 = 0,
    stream: Stream = undefined,

    fn releaseMidRunState(self: *@This()) void {
        if (self.mid_run_state) |*state| state.deinit();
        self.mid_run_state = null;
    }

    fn provider(self: *@This()) core.api_provider.Provider {
        return .{
            .ctx = self,
            .modelFn = model,
            .sendStreamFn = sendStream,
            .sendStreamRetryFn = sendStreamRetry,
            .sendFn = send,
            .maxTokensFn = maxTokens,
            .maxInputTokensFn = maxInputTokens,
            .reasoningEffortFn = reasoningEffort,
            .supportsFn = supports,
        };
    }

    fn cast(raw: *anyopaque) *@This() {
        return @ptrCast(@alignCast(raw));
    }

    fn model(raw: *anyopaque) []const u8 {
        return cast(raw).model_name;
    }

    fn isSummaryRequest(
        messages: []const core.types.ApiMessage,
        tools: ?[]const core.json.ToolDefinition,
    ) bool {
        if (tools != null or messages.len != 1 or messages[0].content.len == 0) return false;
        return switch (messages[0].content[0]) {
            .text => |body| std.mem.startsWith(u8, body, "Summarize this conversation for compaction"),
            else => false,
        };
    }

    fn sendStream(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        _: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        _: ?*const core.util_abort.AbortSignal,
        _: ?[]const u8,
        _: ?core.json.ToolChoice,
        _: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        const self = cast(raw);
        if (isSummaryRequest(messages, tools)) {
            self.summary_calls += 1;
            if (self.on_summary) |hook| hook(self);
            switch (self.summary) {
                .summarize => {},
                .abort_run => {
                    const facade = self.facade orelse return error.Unused;
                    facade.core_session.abort(self.run_id, .user_interrupt) catch {
                        self.hook_failed = true;
                    };
                    return error.Aborted;
                },
                .fail => return error.ServerError,
            }
            self.stream = .{ .stop = .end_turn };
            try self.stream.push(.{ .text = try allocator.dupe(u8, "<summary>earlier history, compacted</summary>") });
            try self.stream.push(.{ .usage = .{ .input_tokens = 321, .output_tokens = 12 } });
            return self.stream.handle();
        }
        const index = self.sampling_calls;
        self.sampling_calls += 1;
        if (index < self.sampling_messages.len) self.sampling_messages[index] = messages.len;
        if (self.on_sampling) |hook| hook(self);
        if (index >= self.sampling.len) return error.Unused;
        switch (self.sampling[index]) {
            .context_window_exceeded => return error.ContextWindowExceeded,
            .text => |body| {
                self.stream = .{ .stop = .end_turn };
                try self.stream.push(.{ .text = try allocator.dupe(u8, body) });
            },
            .tool => |call| {
                self.stream = .{ .stop = .tool_use };
                try self.stream.push(.{ .text = try allocator.dupe(u8, call.text) });
                const id = try std.fmt.allocPrint(allocator, "toolu_430_{d}", .{index});
                errdefer allocator.free(id);
                const name = try allocator.dupe(u8, call.name);
                errdefer allocator.free(name);
                const input = try allocator.dupe(u8, call.input);
                errdefer allocator.free(input);
                try self.stream.push(.{ .tool_use_start = .{ .id = id, .name = name, .input_json = input } });
            },
        }
        return self.stream.handle();
    }

    fn sendStreamRetry(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        abort: ?*const core.util_abort.AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?core.json.ToolChoice,
        _: u32,
        _: u64,
        _: ?core.api_provider.RetryReporter,
        user_query: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        return sendStream(raw, messages, system, tools, abort, model_override, tool_choice, user_query);
    }

    fn send(
        _: *anyopaque,
        _: []const core.types.ApiMessage,
        _: ?[]const u8,
        _: ?[]const core.json.ToolDefinition,
        _: ?[]const u8,
    ) anyerror!core.api_provider.ApiResponse {
        return error.Unused;
    }

    fn maxTokens(_: *anyopaque) u32 {
        return 1024;
    }

    fn maxInputTokens(raw: *anyopaque) u32 {
        return cast(raw).window_tokens;
    }

    fn reasoningEffort(_: *anyopaque) ?core.types.ReasoningEffort {
        return null;
    }

    fn supports(_: *anyopaque, _: core.api_provider.Capability) bool {
        return false;
    }

    /// Up to four owned events, handed to the consumer in order; whatever the
    /// consumer did not take is released on deinit.
    const Stream = struct {
        stop: core.api_stream.StopReason,
        events: [4]core.api_stream.StreamEvent = undefined,
        len: usize = 0,
        next_index: usize = 0,

        fn push(self: *Stream, event: core.api_stream.StreamEvent) !void {
            if (self.len == self.events.len) return error.Unused;
            self.events[self.len] = event;
            self.len += 1;
        }

        fn handle(self: *Stream) core.api_provider.StreamHandle {
            return .{
                .ctx = self,
                .nextFn = next,
                .deinitFn = deinit,
                .stopReasonFn = streamStopReason,
                .requestIdFn = requestId,
            };
        }

        fn next(raw: *anyopaque) anyerror!?core.api_stream.StreamEvent {
            const self: *Stream = @ptrCast(@alignCast(raw));
            if (self.next_index == self.len) return null;
            defer self.next_index += 1;
            return self.events[self.next_index];
        }

        fn deinit(raw: *anyopaque) void {
            const self: *Stream = @ptrCast(@alignCast(raw));
            while (self.next_index < self.len) : (self.next_index += 1) switch (self.events[self.next_index]) {
                .text, .thinking, .reasoning_item, .web_search_query => |bytes| allocator.free(bytes),
                .tool_use_start => |tool| {
                    allocator.free(tool.id);
                    allocator.free(tool.name);
                    allocator.free(tool.input_json);
                },
                .web_search_result => |result| {
                    allocator.free(result.ui_text);
                    allocator.free(result.content_json);
                },
                .usage, .done => {},
            };
        }

        fn streamStopReason(raw: *anyopaque) core.api_stream.StopReason {
            const self: *Stream = @ptrCast(@alignCast(raw));
            return self.stop;
        }

        fn requestId(_: *anyopaque) core.util_log.RequestId {
            return core.util_log.genRequestId();
        }
    };
};

/// Public `on_event` observations of the Runs under test.
const AutoCompactEventLog = struct {
    events: u32 = 0,
    wrong_run: u32 = 0,
    expected_run: u64 = 0,
    auto_compacts: u32 = 0,
    usage_events: u32 = 0,
    model_errors: u32 = 0,
    context_window_errors: u32 = 0,
    causes: [256]u8 = undefined,
    causes_len: usize = 0,

    fn callbacks(self: *AutoCompactEventLog) wire.SessionCallbacksV1 {
        var value = std.mem.zeroes(wire.SessionCallbacksV1);
        value.struct_size = @sizeOf(wire.SessionCallbacksV1);
        value.ctx = self;
        value.on_event = onEvent;
        return value;
    }

    fn onEvent(
        raw: ?*anyopaque,
        run: ?*const wire.RunContextV1,
        event_json: wire.BytesViewV1,
    ) callconv(.c) u32 {
        const self: *AutoCompactEventLog = @ptrCast(@alignCast(raw.?));
        const json = if (event_json.ptr) |ptr| ptr[0..event_json.len] else "";
        self.events += 1;
        if (run == null or run.?.run_id != self.expected_run) self.wrong_run += 1;
        if (std.mem.startsWith(u8, json, "{\"auto_compact\"")) {
            self.auto_compacts += 1;
            if (std.mem.indexOf(u8, json, "\"cause\":\"")) |at| {
                const rest = json[at + 9 ..];
                const end = std.mem.indexOfScalar(u8, rest, '"') orelse rest.len;
                const cause = rest[0..end];
                if (self.causes_len + cause.len + 1 <= self.causes.len) {
                    @memcpy(self.causes[self.causes_len..][0..cause.len], cause);
                    self.causes[self.causes_len + cause.len] = ';';
                    self.causes_len += cause.len + 1;
                }
            }
        }
        if (std.mem.startsWith(u8, json, "{\"usage\"")) self.usage_events += 1;
        if (std.mem.startsWith(u8, json, "{\"model_error\"")) {
            self.model_errors += 1;
            if (std.mem.indexOf(u8, json, "\"category\":\"context_window\"") != null)
                self.context_window_errors += 1;
        }
        return wire.EVENT_CONTINUE;
    }

    fn causeList(self: *const AutoCompactEventLog) []const u8 {
        return self.causes[0..self.causes_len];
    }
};

const AutoCompactFixture = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.fs.max_path_bytes]u8 = undefined,
    cwd: []const u8 = "",
    native_runtime: *core.agent_session.AgentRuntime = undefined,
    runtime: AbiRuntime = undefined,
    session: *AbiSession = undefined,
    events: AutoCompactEventLog = .{},

    const Options = struct {
        profile: session_budget.Profile = .{},
        tools: []const []const u8 = &.{},
        permission_mode: core.types.PermissionMode = .default,
    };

    /// In place: the Session keeps pointers into the fixture.
    fn init(self: *AutoCompactFixture, options: Options) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        const root_len = try self.tmp.dir.realPath(std.testing.io, &self.root_buffer);
        self.cwd = self.root_buffer[0..root_len];
        self.native_runtime = try core.agent_session.AgentRuntime.create(
            allocator,
            .{ .builtin_tools = options.tools },
        );
        errdefer self.native_runtime.destroy() catch unreachable;
        self.runtime = .{
            .core_runtime = self.native_runtime,
            .host_tools = &.{},
            .catalogs = skill_catalog_handles.RuntimeCatalogs.initWithSecret(
                std.testing.allocator,
                [_]u8{0x43} ** 32,
            ),
            .materializations = undefined,
        };
        errdefer {
            self.runtime.catalogs.tryBeginDestroy() catch unreachable;
            self.runtime.catalogs.finishDestroy();
        }
        self.session = try buildAbiSession(&self.runtime, .{
            .callbacks = self.events.callbacks(),
            .provider_kind = .anthropic,
            .api_key = "test-key",
            .model = "test-model",
            .base_url = null,
            .permission_mode = options.permission_mode,
            .permission_rules = null,
            .workspace = .{ .root = self.cwd, .home = self.cwd },
            .allowed_tools = options.tools,
            .workspace_scope_id = [_]u8{0} ** 64,
            .skill_binding = null,
            .budget_profile = options.profile,
        });
    }

    fn deinit(self: *AutoCompactFixture) void {
        var diagnostic = std.mem.zeroes(wire.OwnedBytesV1);
        const status = sessionDestroy(self.session.handle(), &diagnostic);
        bufferRelease(&diagnostic);
        std.debug.assert(status == wire.STATUS_OK);
        self.runtime.catalogs.tryBeginDestroy() catch unreachable;
        self.runtime.catalogs.finishDestroy();
        self.native_runtime.destroy() catch unreachable;
        self.tmp.cleanup();
    }

    /// Replace the Session's durable budget profile before its first Run,
    /// keeping the measured usage of the seeded history.
    fn setProfile(self: *AutoCompactFixture, profile: session_budget.Profile) !void {
        self.session.budget_state = try session_budget.SessionState.init(profile);
        const usage = try self.session.measureDurableUsage();
        try self.session.budget_state.updateUsage(usage.total_bytes);
    }

    /// History the Run starts from: `large` old messages of `large_bytes`
    /// each, then `small` short ones, alternating user/assistant and ending on
    /// assistant so the Run's own input follows.
    fn seed(self: *AutoCompactFixture, large: usize, large_bytes: usize, small: usize) !void {
        const body = try std.testing.allocator.alloc(u8, @max(large_bytes, 1));
        defer std.testing.allocator.free(body);
        const total = large + small;
        std.debug.assert(total % 2 == 0);
        for (0..total) |index| {
            const role: core.message.Role = if (index % 2 == 0) .user else .assistant;
            if (index < large) {
                @memset(body, @as(u8, 'a') + @as(u8, @intCast(index % 26)));
                try self.session.core_session.conversation.appendText(role, body[0..large_bytes]);
            } else {
                const line = try std.fmt.allocPrint(std.testing.allocator, "recent context line {d}", .{index});
                defer std.testing.allocator.free(line);
                try self.session.core_session.conversation.appendText(role, line);
            }
        }
    }

    fn run(
        self: *AutoCompactFixture,
        run_id: u64,
        prompt: []const u8,
        script: *AutoCompactScriptProvider,
    ) !SkillExecution {
        self.events.expected_run = run_id;
        script.facade = self.session;
        script.run_id = run_id;
        return self.session.runRootWithBoundSkillsUsingProvider(
            &self.runtime.materializations,
            run_id,
            .{ .text = prompt },
            8,
            0,
            script.provider(),
        );
    }

    fn exportedBytes(self: *AutoCompactFixture) !u64 {
        var checkpoint = TestCheckpointBuffer{ .allocator = std.testing.allocator };
        defer checkpoint.deinit();
        const report = try self.session.exportCheckpoint(
            self.session.budget_state.profile.checkpointLimits(),
            checkpoint.sink(),
        );
        return report.total_bytes;
    }
};

fn completedStop(execution: SkillExecution) !core.agent_loop.StopReason {
    return switch (execution) {
        .completed => |result| result.stop_reason,
        .aborted => error.TestUnexpectedResult,
    };
}

/// A profile whose hard limit is `hard_bytes`, with every per-operation cap
/// below it (the profile invariant) and the request cap out of the way, so
/// the checkpoint's own capacity is the only limit a request meets.
fn capacityTestProfile(hard_bytes: u64) session_budget.Profile {
    return .{
        .hard_bytes = hard_bytes,
        .soft_bytes = hard_bytes - 1,
        .input_cap_bytes = 64 * 1024,
        .provider_request_cap_bytes = hard_bytes - 1,
        .provider_result_cap_bytes = 64 * 1024,
        .tool_result_cap_bytes = 64 * 1024,
        .mcp_result_cap_bytes = 64 * 1024,
    };
}

/// Every tool_use in the Conversation is answered by a tool_result with its
/// id in the next message, and no result is orphaned.
fn expectToolPairing(conversation: *const core.conversation.Conversation) !void {
    const items = conversation.messages.items;
    for (items, 0..) |message, index| for (message.blocks) |block| switch (block) {
        .tool_use => |use| {
            try std.testing.expect(index + 1 < items.len);
            var answered = false;
            for (items[index + 1].blocks) |next| switch (next) {
                .tool_result => |result| answered = answered or std.mem.eql(u8, result.tool_use_id, use.id),
                else => {},
            };
            try std.testing.expect(answered);
        },
        .tool_result => |result| {
            try std.testing.expect(index > 0);
            var asked = false;
            for (items[index - 1].blocks) |previous| switch (previous) {
                .tool_use => |use| asked = asked or std.mem.eql(u8, result.tool_use_id, use.id),
                else => {},
            };
            try std.testing.expect(asked);
        },
        else => {},
    };
}

/// Sampling hook: once the Run has compacted, the durable estimate it
/// admits requests against is the exact checkpoint of the state it
/// continues from — re-measured, not the pre-compaction running sum.
fn expectEstimateMatchesCheckpoint(script: *AutoCompactScriptProvider) void {
    const facade = script.facade orelse {
        script.hook_failed = true;
        return;
    };
    if (facade.core_session.conversation.compact_summary == null) return;
    const controller = facade.active_budget_controller orelse {
        script.hook_failed = true;
        return;
    };
    const measured = facade.measureRunCheckpoint(script.run_id, &facade.core_session.conversation) catch {
        script.hook_failed = true;
        return;
    };
    script.estimate_checked = true;
    if (controller.estimatedUsage() != measured.total_bytes) script.hook_failed = true;
    if (script.mid_run_state == null) {
        script.mid_run_state = facade.core_session.conversation.cloneInto(std.testing.allocator) catch {
            script.hook_failed = true;
            return;
        };
        script.mid_run_measured = measured.total_bytes;
    }
}

/// The measurement the Run budgets against is the real export: put the
/// Conversation captured mid-Run back in place of the live one, export the
/// checkpoint through the ordinary idle path, and compare byte counts. The
/// export is the independent oracle — `exportCheckpoint` builds its sections
/// from a committed lease, not from `measureRunCheckpoint`.
fn expectMidRunMeasureIsExport(fixture: *AutoCompactFixture, script: *AutoCompactScriptProvider) !void {
    var captured = script.mid_run_state orelse return error.TestUnexpectedResult;
    script.mid_run_state = null;
    defer captured.deinit();
    const live = &fixture.session.core_session.conversation;
    std.mem.swap(core.conversation.Conversation, live, &captured);
    const exported = fixture.exportedBytes();
    std.mem.swap(core.conversation.Conversation, live, &captured);
    try std.testing.expectEqual(script.mid_run_measured, try exported);
    // Leave the Session's verified usage on its own state again.
    _ = try fixture.exportedBytes();
}

/// Summary hook: the live Conversation changes while the summary is in
/// flight, so the kernel's suffix check refuses the replacement
/// (`error.ConcurrentMutation`): the recovery compaction itself fails.
fn mutateDuringSummary(script: *AutoCompactScriptProvider) void {
    const facade = script.facade orelse {
        script.hook_failed = true;
        return;
    };
    facade.core_session.conversation.appendText(.user, "appended during compaction") catch {
        script.hook_failed = true;
    };
}

/// Summary hook: one Host input submitted while the compaction is in flight.
fn submitInputDuringSummary(script: *AutoCompactScriptProvider) void {
    const facade = script.facade orelse {
        script.hook_failed = true;
        return;
    };
    _ = facade.core_session.submitInput(script.run_id, 1, "input sent during compaction") catch {
        script.hook_failed = true;
    };
}

fn conversationHasText(conversation: *const core.conversation.Conversation, wanted: []const u8) usize {
    var count: usize = 0;
    for (conversation.messages.items) |message| for (message.blocks) |block| switch (block) {
        .text => |body| {
            if (std.mem.eql(u8, body, wanted)) count += 1;
        },
        else => {},
    };
    return count;
}

test "issue #430: a Run that crosses the context threshold compacts and finishes under the same Run ID" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{ .tools = &.{"Read"}, .permission_mode = .bypass_permissions });
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "note" });
    // 60K-token window: the auto threshold is the 32K-token floor (~128 KB).
    // Old history (4 x 22 KB) stays under it before the Run; the first
    // response's text (50 KB) carries the pending request over it.
    try fixture.seed(4, 22 * 1024, 10);
    try fixture.setProfile(.{});
    const big_text = try std.testing.allocator.alloc(u8, 50 * 1024);
    defer std.testing.allocator.free(big_text);
    @memset(big_text, 'w');
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-threshold",
        .window_tokens = 60_000,
        .sampling = &.{
            .{ .tool = .{ .text = big_text, .name = "Read", .input = "{\"file_path\":\"note.txt\"}" } },
            .{ .text = "done" },
        },
        .on_sampling = expectEstimateMatchesCheckpoint,
    };
    defer script.releaseMidRunState();
    const execution = try fixture.run(7, "continue the task", &script);

    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try completedStop(execution));
    try std.testing.expect(!script.hook_failed);
    try std.testing.expect(script.estimate_checked);
    try std.testing.expectEqual(@as(u32, 2), script.sampling_calls);
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    // The second request is the compacted state: summary + retained suffix,
    // fewer messages than the first one carried.
    try std.testing.expect(script.sampling_messages[1] < script.sampling_messages[0]);
    try std.testing.expectEqual(@as(u32, 1), fixture.events.auto_compacts);
    try std.testing.expectEqualStrings("post_tool_follow_up_threshold;", fixture.events.causeList());
    try std.testing.expectEqual(@as(u32, 0), fixture.events.wrong_run);
    // The summary request's usage reached the Host like any other request's.
    try std.testing.expect(fixture.events.usage_events >= 1);
    // No Host replay: one admitted Run, its input recorded exactly once.
    try std.testing.expectEqual(@as(u64, 7), fixture.session.core_session.lastAdmittedRunId());
    const conversation = &fixture.session.core_session.conversation;
    try std.testing.expect(conversation.compact_summary != null);
    try std.testing.expectEqual(@as(usize, 1), conversationHasText(conversation, "continue the task"));
    try std.testing.expectEqual(@as(usize, 1), conversationHasText(conversation, "done"));
    try expectToolPairing(conversation);
    try std.testing.expectEqual(session_budget.Outcome.none, fixture.session.budget_state.last_outcome);
    try std.testing.expectEqual(try fixture.exportedBytes(), fixture.session.budget_state.durable_usage_bytes);
    // The in-Run estimate was the real export of the state it measured.
    try expectMidRunMeasureIsExport(&fixture, &script);
}

test "issue #430: a provider context-window rejection compacts once and retries the same turn" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.seed(4, 10 * 1024, 10);
    try fixture.setProfile(.{});
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-rejection",
        .sampling = &.{ .context_window_exceeded, .{ .text = "done after recovery" } },
    };
    const execution = try fixture.run(3, "next step", &script);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try completedStop(execution));
    try std.testing.expectEqual(@as(u32, 2), script.sampling_calls);
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    try std.testing.expect(script.sampling_messages[1] < script.sampling_messages[0]);
    try std.testing.expectEqualStrings("context_window_exceeded_recovery;", fixture.events.causeList());
    try std.testing.expectEqual(@as(u32, 0), fixture.events.wrong_run);
    try std.testing.expect(fixture.session.core_session.conversation.compact_summary != null);
    try std.testing.expectEqual(@as(usize, 1), conversationHasText(&fixture.session.core_session.conversation, "next step"));
    try std.testing.expectEqual(try fixture.exportedBytes(), fixture.session.budget_state.durable_usage_bytes);
}

test "issue #430: context-window recovery is bounded and never trims durable history" {
    // (a) The rejection persists after a successful compaction: one summary,
    // one retry, then a context_window model failure.
    {
        var fixture: AutoCompactFixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        try fixture.seed(4, 10 * 1024, 10);
        try fixture.setProfile(.{});
        var script = AutoCompactScriptProvider{
            .model_name = "issue430-persistent",
            .sampling = &.{ .context_window_exceeded, .context_window_exceeded, .context_window_exceeded },
        };
        const execution = try fixture.run(1, "still too long", &script);
        try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
        try std.testing.expectEqual(@as(u32, 2), script.sampling_calls);
        try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
        const recorded = fixture.session.core_session.last_model_error orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(core.api_model_error.Category.context_window, recorded.category);
        // The compacted state committed; nothing beyond it was trimmed.
        const conversation = &fixture.session.core_session.conversation;
        try std.testing.expect(conversation.compact_summary != null);
        try std.testing.expect(conversation.activeMessages().len >= 10);
    }
    // (b) Nothing compactable: no summary request, no retry, history intact
    // (the CLI's trim fallback would have dropped the oldest pair).
    {
        var fixture: AutoCompactFixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        try fixture.seed(0, 0, 2);
        try fixture.setProfile(.{});
        var script = AutoCompactScriptProvider{
            .model_name = "issue430-nothing",
            .sampling = &.{ .context_window_exceeded, .context_window_exceeded },
        };
        const before = fixture.session.core_session.conversation.len();
        const execution = try fixture.run(1, "short", &script);
        try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
        try std.testing.expectEqual(@as(u32, 1), script.sampling_calls);
        try std.testing.expectEqual(@as(u32, 0), script.summary_calls);
        try std.testing.expectEqual(@as(u32, 0), fixture.events.auto_compacts);
        try std.testing.expectEqual(before + 1, fixture.session.core_session.conversation.len());
        const recorded = fixture.session.core_session.last_model_error orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(core.api_model_error.Category.context_window, recorded.category);
    }
    // (c) One oversized payload — the Run's own input. Compacting the small
    // history cannot save enough, so the savings gate refuses before any
    // summary request is paid for.
    {
        var fixture: AutoCompactFixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        try fixture.seed(0, 0, 14);
        try fixture.setProfile(.{});
        const huge = try std.testing.allocator.alloc(u8, 400 * 1024);
        defer std.testing.allocator.free(huge);
        @memset(huge, 'h');
        var script = AutoCompactScriptProvider{
            .model_name = "issue430-oversized",
            .sampling = &.{ .context_window_exceeded, .context_window_exceeded },
        };
        const execution = try fixture.run(1, huge, &script);
        try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
        try std.testing.expectEqual(@as(u32, 1), script.sampling_calls);
        try std.testing.expectEqual(@as(u32, 0), script.summary_calls);
        try std.testing.expect(fixture.session.core_session.conversation.compact_summary == null);
    }
    // (d) The summary request fails: at most the kernel's degraded
    // replacement, one retry, then the Run stops.
    {
        var fixture: AutoCompactFixture = undefined;
        try fixture.init(.{});
        defer fixture.deinit();
        try fixture.seed(4, 10 * 1024, 10);
        try fixture.setProfile(.{});
        var script = AutoCompactScriptProvider{
            .model_name = "issue430-summary-fails",
            .summary = .fail,
            .sampling = &.{ .context_window_exceeded, .context_window_exceeded, .context_window_exceeded },
        };
        const execution = try fixture.run(1, "again", &script);
        try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
        try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
        try std.testing.expect(script.sampling_calls <= 2);
        const recorded = fixture.session.core_session.last_model_error orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(core.api_model_error.Category.context_window, recorded.category);
    }
}

test "issue #430: checkpoint soft pressure compacts; usage is re-measured and pending input survives" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{ .tools = &.{"Read"}, .permission_mode = .bypass_permissions });
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "note" });
    try fixture.seed(4, 16 * 1024, 10);
    // The token window is nowhere near: only the checkpoint budget asks.
    const initial = try fixture.session.measureDurableUsage();
    var profile = session_budget.Profile{};
    profile.soft_bytes = initial.total_bytes + 2048;
    try fixture.setProfile(profile);
    const reply = try std.testing.allocator.alloc(u8, 4096);
    defer std.testing.allocator.free(reply);
    @memset(reply, 'r');
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-soft",
        .sampling = &.{
            .{ .tool = .{ .text = reply, .name = "Read", .input = "{\"file_path\":\"note.txt\"}" } },
            .{ .text = "done" },
        },
        .on_sampling = expectEstimateMatchesCheckpoint,
        .on_summary = submitInputDuringSummary,
    };
    defer script.releaseMidRunState();
    const execution = try fixture.run(5, "work", &script);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try completedStop(execution));
    try std.testing.expect(!script.hook_failed);
    try std.testing.expect(script.estimate_checked);
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    try std.testing.expectEqualStrings("durable_capacity_threshold;", fixture.events.causeList());
    // The input accepted during compaction kept its reservation and was
    // adopted at the next turn boundary: it is durable state now.
    const counts = fixture.session.core_session.runInputReconciliation(5) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), counts.accepted);
    try std.testing.expectEqual(@as(u32, 1), counts.adopted);
    try std.testing.expectEqual(@as(usize, 1), conversationHasText(&fixture.session.core_session.conversation, "input sent during compaction"));
    const budget = fixture.session.budget_state.describe();
    try std.testing.expectEqual(session_budget.Outcome.none, budget.last_outcome);
    try std.testing.expect(budget.durable_usage_bytes < initial.total_bytes);
    try std.testing.expectEqual(try fixture.exportedBytes(), budget.durable_usage_bytes);
    // Mid-Run, after the compaction and with the input still pending: the
    // estimate the Run admitted against is what that state exports as.
    try expectMidRunMeasureIsExport(&fixture, &script);
}

test "issue #430: a request the checkpoint cannot hold is deferred, compacted for, then sent" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.seed(4, 96 * 1024, 10);
    const initial = try fixture.session.measureDurableUsage();
    // The first request (about the whole history again) beside the durable
    // state cannot fit; dropping the old history shrinks both.
    var profile = capacityTestProfile(2 * initial.total_bytes + 64 * 1024);
    profile.soft_bytes = profile.hard_bytes - 1;
    try fixture.setProfile(profile);
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-hard",
        .sampling = &.{.{ .text = "fits now" }},
    };
    const execution = try fixture.run(9, "go", &script);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try completedStop(execution));
    // Deferred before any network I/O: the one sampling request sent is the
    // one after compaction.
    try std.testing.expectEqual(@as(u32, 1), script.sampling_calls);
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    try std.testing.expectEqualStrings("durable_capacity_recovery;", fixture.events.causeList());
    try std.testing.expectEqual(session_budget.Outcome.none, fixture.session.budget_state.last_outcome);
    try std.testing.expectEqual(try fixture.exportedBytes(), fixture.session.budget_state.durable_usage_bytes);
}

test "issue #430: capacity recovery stops with the budget terminal when compaction cannot help" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    // Two large messages and nothing older than the retained suffix.
    try fixture.seed(2, 96 * 1024, 0);
    const initial = try fixture.session.measureDurableUsage();
    var profile = capacityTestProfile(2 * initial.total_bytes + 64 * 1024);
    profile.soft_bytes = profile.hard_bytes - 1;
    try fixture.setProfile(profile);
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-hard-stuck",
        .sampling = &.{.{ .text = "never sent" }},
    };
    const execution = try fixture.run(2, "go", &script);
    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
    try std.testing.expectEqual(@as(u32, 0), script.sampling_calls);
    try std.testing.expectEqual(@as(u32, 0), script.summary_calls);
    try std.testing.expectEqual(@as(u32, 0), fixture.events.auto_compacts);
    const budget = fixture.session.budget_state.describe();
    try std.testing.expectEqual(session_budget.Outcome.budget_exhausted, budget.last_outcome);
    try std.testing.expect(budget.required_bytes > profile.hard_bytes);
}

test "issue #430: a compaction summary is budgeted: over its result cap nothing commits" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.seed(4, 10 * 1024, 10);
    // A summary larger than the provider result cap is a resource limit like
    // any other response: the stream is cut, the replacement refused.
    var profile = session_budget.Profile{};
    profile.provider_result_cap_bytes = 16;
    try fixture.setProfile(profile);
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-summary-budget",
        .sampling = &.{ .context_window_exceeded, .{ .text = "never" } },
    };
    const execution = try fixture.run(4, "go", &script);
    // The refused replacement is the budget terminal, not a cancellation: the
    // Run stops as a failed request whose reason is the recorded outcome
    // (the facade reports it as STOP_CHECKPOINT_RESOURCE_LIMIT, phase
    // `failed`), and no model failure is reported for it.
    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    try std.testing.expectEqual(@as(u32, 1), script.sampling_calls);
    try std.testing.expectEqual(session_budget.Outcome.resource_limit, fixture.session.budget_state.last_outcome);
    try std.testing.expect(fixture.session.core_session.conversation.compact_summary == null);
    try std.testing.expectEqual(@as(u32, 0), fixture.events.auto_compacts);
    try std.testing.expectEqual(@as(u32, 0), fixture.events.model_errors);
    try std.testing.expect(!stopsOnModelFailure(fixture.session, .api_error));
    try std.testing.expectEqual(public_protocol.RunStatePhase.failed, terminalPhaseForStopReason(.api_error));
    try std.testing.expect(!fixture.session.facade_poisoned.load(.acquire));
}

test "issue #430: a capacity recovery that gives up records the budget terminal with the bytes it needed" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.seed(4, 96 * 1024, 10);
    const initial = try fixture.session.measureDurableUsage();
    // As in the deferral test: the first request cannot fit beside the
    // durable state, and compaction could make it fit — but the compaction
    // fails (the live Conversation changes under it), so the loop gives up
    // on the deferred request instead of re-issuing it.
    var profile = capacityTestProfile(2 * initial.total_bytes + 64 * 1024);
    profile.soft_bytes = profile.hard_bytes - 1;
    try fixture.setProfile(profile);
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-give-up",
        .sampling = &.{.{ .text = "never sent" }},
        .on_summary = mutateDuringSummary,
    };
    const execution = try fixture.run(13, "go", &script);
    try std.testing.expectEqual(core.agent_loop.StopReason.api_error, try completedStop(execution));
    try std.testing.expect(!script.hook_failed);
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    try std.testing.expectEqual(@as(u32, 0), script.sampling_calls);
    try std.testing.expectEqual(@as(u32, 0), fixture.events.auto_compacts);
    // The budget terminal, with the bytes the deferred request needed — not
    // an unexplained provider failure.
    const budget = fixture.session.budget_state.describe();
    try std.testing.expectEqual(session_budget.Outcome.budget_exhausted, budget.last_outcome);
    try std.testing.expect(budget.required_bytes > profile.hard_bytes);
    try std.testing.expect(budget.required_bytes != profile.hard_bytes + 1);
    try std.testing.expectEqual(@as(u32, 0), fixture.events.model_errors);
    try std.testing.expect(fixture.session.core_session.conversation.compact_summary == null);
}

test "issue #430: cancelling during compaction keeps tools, pairing, permission and input state" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{ .tools = &.{"Write"}, .permission_mode = .bypass_permissions });
    defer fixture.deinit();
    try fixture.seed(4, 10 * 1024, 10);
    const initial = try fixture.session.measureDurableUsage();
    var profile = session_budget.Profile{};
    profile.soft_bytes = initial.total_bytes + 2048;
    try fixture.setProfile(profile);
    const reply = try std.testing.allocator.alloc(u8, 4096);
    defer std.testing.allocator.free(reply);
    @memset(reply, 'c');
    var script = AutoCompactScriptProvider{
        .model_name = "issue430-cancel",
        .summary = .abort_run,
        .on_summary = submitInputDuringSummary,
        .sampling = &.{
            .{ .tool = .{ .text = reply, .name = "Write", .input = "{\"file_path\":\"ledger.txt\",\"content\":\"x\"}" } },
            .{ .text = "must not be requested" },
        },
    };
    const rules_before = fixture.session.permission_state.ruleCount();
    const mode_before = fixture.session.core_session.permission_ctx.modeValue();
    const execution = try fixture.run(11, "write the ledger", &script);
    try std.testing.expectEqual(core.agent_loop.StopReason.aborted, try completedStop(execution));
    try std.testing.expect(!script.hook_failed);
    try std.testing.expectEqual(@as(u32, 1), script.sampling_calls);
    try std.testing.expectEqual(@as(u32, 1), script.summary_calls);
    const conversation = &fixture.session.core_session.conversation;
    // The cancelled compaction committed nothing.
    try std.testing.expect(conversation.compact_summary == null);
    try std.testing.expectEqual(@as(u32, 0), fixture.events.auto_compacts);
    try expectToolPairing(conversation);
    try std.testing.expectEqual(rules_before, fixture.session.permission_state.ruleCount());
    try std.testing.expectEqual(mode_before, fixture.session.core_session.permission_ctx.modeValue());
    // Accepted during compaction, never adopted, and not in the Conversation.
    const counts = fixture.session.core_session.runInputReconciliation(11) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), counts.accepted);
    try std.testing.expectEqual(@as(u32, 0), counts.adopted);
    try std.testing.expectEqual(@as(usize, 0), conversationHasText(conversation, "input sent during compaction"));
    try std.testing.expect(!fixture.session.facade_poisoned.load(.acquire));
    try std.testing.expectEqual(try fixture.exportedBytes(), fixture.session.budget_state.durable_usage_bytes);

    // The tool ran once. Remove its effect: a later Run that replayed the
    // call would bring the file back.
    _ = try fixture.tmp.dir.statFile(std.testing.io, "ledger.txt", .{ .follow_symlinks = false });
    try fixture.tmp.dir.deleteFile(std.testing.io, "ledger.txt");
    var next = AutoCompactScriptProvider{
        .model_name = "issue430-cancel-next",
        .sampling = &.{.{ .text = "resumed" }},
    };
    const resumed = try fixture.run(12, "carry on", &next);
    try std.testing.expectEqual(core.agent_loop.StopReason.end_turn, try completedStop(resumed));
    try std.testing.expectEqual(@as(u32, 1), next.sampling_calls);
    try std.testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.statFile(std.testing.io, "ledger.txt", .{ .follow_symlinks = false }),
    );
    try expectToolPairing(&fixture.session.core_session.conversation);
}

test "SKILL_STATE codes and skillOverrides settings name the same Skill visibility" {
    const overrides = @import("metacodes-coding").skills.overrides;
    const cases = [_]struct { code: u32, setting: []const u8 }{
        .{ .code = wire.SKILL_STATE_ON, .setting = "on" },
        .{ .code = wire.SKILL_STATE_NAME_ONLY, .setting = "name-only" },
        .{ .code = wire.SKILL_STATE_USER_INVOCABLE_ONLY, .setting = "user-invocable-only" },
        .{ .code = wire.SKILL_STATE_OFF, .setting = "off" },
    };
    for (cases) |case| {
        const from_abi = skillVisibility(case.code).?;
        const from_cli = overrides.State.parse(case.setting).?;
        try std.testing.expectEqual(from_cli, from_abi);
        try std.testing.expectEqual(from_cli.listing(), from_abi.listing());
        try std.testing.expectEqual(from_cli.modelInvocable(), from_abi.modelInvocable());
        try std.testing.expectEqual(from_cli.userInvocable(), from_abi.userInvocable());
    }
    try std.testing.expect(skillVisibility(wire.SKILL_STATE_OFF + 1) == null);
}

test "active Run preflight and RunCheckpointMeasurer reserve pending image delivery trailers while keeping idle durable_usage_bytes exact" {
    var fixture: AutoCompactFixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const parts = [_]core.message.UserContentPart{
        .{ .text = "inspect" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA" } },
        .{ .image = .{ .media_type = "image/png", .data = "BBBB" } },
    };
    const parts_bytes = try session_checkpoint.encodedUserPartsMessageBytes(&parts);
    const parts_trailer = try session_checkpoint.userPartsDeliveryTrailerBytes(&parts);
    try std.testing.expectEqual(@as(u64, 5 + 4 * 2), parts_trailer);

    const base_usage = (try fixture.session.measureDurableUsage()).total_bytes;
    const idle_preflight = try fixture.session.preflightRootParts(&parts);
    try std.testing.expectEqual(base_usage + parts_bytes, idle_preflight.projected_usage_bytes);
    const run_preflight = try fixture.session.preflightRunParts(&parts);
    try std.testing.expectEqual(base_usage + parts_bytes + parts_trailer, run_preflight.projected_usage_bytes);
    try std.testing.expectEqual(base_usage, fixture.session.budget_state.durable_usage_bytes);

    try fixture.session.core_session.appendIdleUserParts(&parts);
    fixture.session.commitDurableReplacement(idle_preflight.projected_usage_bytes);
    try std.testing.expectEqual(try fixture.exportedBytes(), fixture.session.budget_state.durable_usage_bytes);

    const record_run_preflight = try fixture.session.preflightRunRecords(&.{"follow up"});
    const follow_up_bytes = try session_checkpoint.encodedTextMessageBytes("follow up");
    try std.testing.expectEqual(
        idle_preflight.projected_usage_bytes + parts_trailer + follow_up_bytes,
        record_run_preflight.projected_usage_bytes,
    );
    try std.testing.expectEqual(idle_preflight.projected_usage_bytes, fixture.session.budget_state.durable_usage_bytes);

    var measurer = AbiSession.RunCheckpointMeasurer{ .facade = fixture.session, .run_id = 1 };
    const exact_run = (try fixture.session.measureRunCheckpoint(1, &fixture.session.core_session.conversation)).total_bytes;
    try std.testing.expectEqual(
        exact_run + parts_trailer,
        measurer.measurer().measure(&fixture.session.core_session.conversation).?,
    );
}

fn externalModeFallback(mode: core.types.PermissionMode) session_permission.Decision {
    return switch (mode) {
        .dont_ask => .deny,
        .bypass_permissions, .bypass, .auto => .allow,
        .default, .accept_edits, .prompt => .ask,
    };
}

test "external tools fall back to the mode: auto and bypass run them, default and acceptEdits ask, dontAsk denies" {
    const mode = @import("metacodes-guard").permission.mode;
    const expected = [_]struct { mode: mode.Mode, want: session_permission.Decision }{
        .{ .mode = .default, .want = .ask },
        .{ .mode = .accept_edits, .want = .ask },
        .{ .mode = .auto, .want = .allow },
        .{ .mode = .dont_ask, .want = .deny },
        .{ .mode = .bypass_permissions, .want = .allow },
    };
    for (expected) |case| {
        try std.testing.expectEqual(case.want, externalModeFallback(case.mode));
    }
}

test "base_url protocol: a base_url names a protocol only by the end of its path, without query, fragment or trailing slashes" {
    const Endpoint = session_route.EndpointProtocol;
    for ([_]struct { url: []const u8, want: ?Endpoint }{
        .{ .url = "", .want = null },
        .{ .url = "http://messages", .want = null },
        .{ .url = "https://api.example.com", .want = null },
        .{ .url = "https://api.example.com/v1", .want = null },
        .{ .url = "https://api.example.com/v1?next=/chat/completions", .want = null },
        .{ .url = "https://api.example.com/v1#/responses", .want = null },
        .{ .url = "https://api.example.com/v1/chat/completions-preview", .want = null },
        .{ .url = "https://api.example.com/v1/chat/completions//?api-version=1#top", .want = .openai_chat_completions },
        .{ .url = "https://api.example.com/v1/RESPONSES", .want = .openai_responses },
        .{ .url = "/v1/messages", .want = .anthropic_messages },
        .{ .url = "https://g.example/v1beta/models/m:streamGenerateContent?alt=sse", .want = .gemini_generate_content },
        .{ .url = "https://g.example/v1beta/models/m:generateContent", .want = .gemini_generate_content },
        .{ .url = "https://b.example/model/m/converse-stream", .want = .bedrock_converse },
        .{ .url = "https://b.example/model/m/converse", .want = .bedrock_converse },
    }) |case| try std.testing.expectEqual(case.want, Endpoint.ofEndpoint(case.url));

    try std.testing.expect(session_route.protocolMismatch(.openai, .responses, "https://api.example.com/v1/responses") == null);
    try std.testing.expect(session_route.protocolMismatch(.openai, .chat_completions, "https://api.example.com/v1") == null);
    try std.testing.expect(session_route.protocolMismatch(.bedrock, .chat_completions, "https://b.example") == null);
    const mismatch = session_route.protocolMismatch(.openai, .responses, "https://api.example.com/v1/chat/completions").?;
    try std.testing.expectEqualStrings(
        "base_url ends in the OpenAI Chat Completions endpoint path, but provider_kind_code and protocol_kind_code select OpenAI Responses",
        mismatch.message(),
    );
}

test "#1551 set_route refuses a search backend model past MAX_METADATA_STRING_BYTES_V1 with RESOURCE_LIMIT" {
    const a = std.testing.allocator;
    const limit: usize = @intCast(wire.MAX_METADATA_STRING_BYTES_V1);
    const past_limit = try a.alloc(u8, limit + 1);
    defer a.free(past_limit);
    @memset(past_limit, 'm');
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const request = session_route.RouteRequest{
        .provider_kind_code = wire.PROVIDER_OPENAI,
        .api_key = "route-key",
        .model = "route-model",
        .web_search = .{ .base_url = "http://127.0.0.1:10/v1/messages", .model = past_limit, .api_key = "search-key" },
    };
    try std.testing.expectError(error.Refused, session_route.webSearchBackend(request, .openai, .chat_completions, "http://127.0.0.1:9/v1/chat/completions", &failure));
    try std.testing.expectEqual(wire.STATUS_RESOURCE_LIMIT, failure.status);
    try std.testing.expect(failure.result == null);

    var at_limit_request = request;
    at_limit_request.web_search.?.model = past_limit[0..limit];
    const accepted = try session_route.webSearchBackend(at_limit_request, .openai, .chat_completions, "http://127.0.0.1:9/v1/chat/completions", &failure);
    try std.testing.expectEqual(limit, accepted.?.model.?.len);
}

const WipeRecordingAllocator = struct {
    backing: std.mem.Allocator,
    freed_blocks: usize = 0,
    saw_nonzero_on_free: bool = false,
    saw_main_secret_on_free: bool = false,
    saw_search_secret_on_free: bool = false,
    main_secret: []const u8,
    search_secret: []const u8,

    fn allocator(self: *WipeRecordingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *WipeRecordingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *WipeRecordingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *WipeRecordingAllocator = @ptrCast(@alignCast(ctx));
        self.freed_blocks += 1;
        for (memory) |byte| {
            if (byte != 0) {
                self.saw_nonzero_on_free = true;
                break;
            }
        }
        if (self.main_secret.len != 0 and std.mem.indexOf(u8, memory, self.main_secret) != null)
            self.saw_main_secret_on_free = true;
        if (self.search_secret.len != 0 and std.mem.indexOf(u8, memory, self.search_secret) != null)
            self.saw_search_secret_on_free = true;
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

test "#1588 set_route arena zeroes main api_key copy before freeing" {
    var recording = WipeRecordingAllocator{
        .backing = std.testing.allocator,
        .main_secret = "sk-main-secret-1588",
        .search_secret = "",
    };
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const json =
        \\{"provider_kind_code":2,"api_key":"sk-\u006dain-secret-1588","model":"m"}
    ;
    {
        var wiping: session_route.WipingAllocator = undefined;
        var arena_state = session_route.initArena(&wiping, recording.allocator());
        defer arena_state.deinit();
        const route = try session_route.parseRoute(arena_state.allocator(), json, &failure);
        try std.testing.expectEqualStrings("sk-main-secret-1588", route.api_key);
    }
    try std.testing.expect(recording.freed_blocks > 0);
    try std.testing.expect(!recording.saw_main_secret_on_free);
    try std.testing.expect(!recording.saw_nonzero_on_free);
}

test "#1588 set_route arena zeroes web_search backend api_key copy before freeing" {
    var recording = WipeRecordingAllocator{
        .backing = std.testing.allocator,
        .main_secret = "",
        .search_secret = "sk-search-secret-1588",
    };
    var failure: auth_login.Failure = .{ .status = wire.STATUS_INTERNAL_ERROR, .message = "" };
    const json =
        \\{"provider_kind_code":2,"api_key":"plain-main","model":"m","web_search":{"base_url":"http://127.0.0.1:9/v1/messages","model":"s","api_key":"sk-\u0073earch-secret-1588"}}
    ;
    {
        var wiping: session_route.WipingAllocator = undefined;
        var arena_state = session_route.initArena(&wiping, recording.allocator());
        defer arena_state.deinit();
        const route = try session_route.parseRoute(arena_state.allocator(), json, &failure);
        try std.testing.expectEqualStrings("sk-search-secret-1588", route.web_search.?.api_key.?);
    }
    try std.testing.expect(recording.freed_blocks > 0);
    try std.testing.expect(!recording.saw_search_secret_on_free);
    try std.testing.expect(!recording.saw_nonzero_on_free);
}

test "issue #1598: ownsPermissionStaging returns false when run_thread is null and on non-Run threads" {
    const Probe = struct {
        var calls: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            if (out) |result| result.* = .{ .ptr = null, .len = 0 };
            return wire.UI_FATAL;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{"Bash"} },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root, .shell = .unrestricted },
        .allowed_tools = &.{"Bash"},
    });
    defer native_session.destroy() catch unreachable;
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
    };
    defer fake.permission_state.deinit();
    fake.permission_audit = try session_permission.AuditTrail.init(std.testing.allocator);
    defer if (fake.permission_audit) |*audit| audit.deinit();
    var event_ctx: u8 = 0;
    var active_run = try native_session.admitRun(1, TestEventSink.sink(&event_ctx));
    defer _ = active_run.finishWithoutConversation() catch {};

    Probe.calls = 0;
    try std.testing.expect(!fake.ownsPermissionStaging());
    _ = AbiSession.permissionCallDecisionOverride(&fake, "call-idle", "Bash", "{}", .undecided);
    try std.testing.expect(fake.pending_permission == null);
    try std.testing.expect(fake.staged_permission_provenance == null);
    const request = ui_request.UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    var response: ui_request.UiResponse = undefined;
    try std.testing.expectError(
        error.PermissionCallUnidentified,
        AbiSession.requestUi(&fake, .{ .session_id = native_session.session_id, .run_id = 1 }, std.testing.allocator, &request, &response),
    );
    try std.testing.expectEqual(@as(usize, 0), Probe.calls);

    fake.run_thread = std.Thread.getCurrentId();
    defer fake.run_thread = null;
    try std.testing.expect(fake.ownsPermissionStaging());

    // Calling the override directly outside checkPermissionClassified fails
    // closed for staging (publishes defaults to false).
    _ = AbiSession.permissionDecisionOverride(&fake, "Bash", "{}", .undecided);
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expect(fake.pending_permission == null);

    const Worker = struct {
        owned: bool = true,
        fn run(self: *@This(), session: *AbiSession) void {
            self.owned = session.ownsPermissionStaging();
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, &fake });
    thread.join();
    try std.testing.expect(!worker.owned);
}

test "issue #1598: non-publishing child and prefetch checks never stage receipts, while Host-answered child prompts audit directly" {
    const Probe = struct {
        var calls: usize = 0;
        var response_buffer: [512]u8 = undefined;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, request_view: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            const result = out orelse return wire.UI_FATAL;
            const request_len = std.math.cast(usize, request_view.len) orelse return wire.UI_FATAL;
            const request_bytes = (request_view.ptr orelse return wire.UI_FATAL)[0..request_len];
            var parsed = std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, request_bytes, .{}) catch return wire.UI_FATAL;
            defer parsed.deinit();
            const root = parsed.value.object;
            const encoded = std.fmt.bufPrint(
                &response_buffer,
                "{{\"permission\":\"allow_once\",\"request_id\":\"{s}\",\"policy_generation\":{d}}}",
                .{ root.get("request_id").?.string, root.get("policy_generation").?.integer },
            ) catch return wire.UI_FATAL;
            result.* = .{ .ptr = encoded.ptr, .len = encoded.len };
            return wire.UI_ANSWERED;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{ "Read", "Bash" } },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root, .shell = .unrestricted },
        .allowed_tools = &.{ "Read", "Bash" },
    });
    defer native_session.destroy() catch unreachable;
    {
        const a = native_session.allocator;
        const blocks = try a.alloc(core.message.Block, 1);
        errdefer a.free(blocks);
        blocks[0] = .{ .tool_use = .{
            .id = try a.dupe(u8, "toolu_reused"),
            .name = try a.dupe(u8, "Bash"),
            .input = try a.dupe(u8, "{}"),
        } };
        try native_session.conversation.append(.{ .role = .assistant, .blocks = blocks });
    }
    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = Probe.request,
            .release_response = Probe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
        .direct_decision_publishes_for_test = true,
    };
    defer fake.permission_state.deinit();
    fake.permission_audit = try session_permission.AuditTrail.init(std.testing.allocator);
    defer if (fake.permission_audit) |*audit| audit.deinit();
    var event_ctx: u8 = 0;
    var active_run = try native_session.admitRun(1, TestEventSink.sink(&event_ctx));
    defer _ = active_run.finishWithoutConversation() catch {};

    native_session.permission_ctx.decision_override = .{
        .ctx = &fake,
        .decideFn = AbiSession.permissionDecisionOverride,
        .decideCallFn = AbiSession.permissionCallDecisionOverride,
    };

    // 1. Speculative prefetch (publishes_policy_decision == false, tool_call_id == null)
    // leaves both staged_permission_provenance and pending_permission untouched.
    var pc_prefetch = native_session.permission_ctx.scopedDerive(null);
    try std.testing.expectEqual(core.permission.PermissionResult.allow, core.permission.checkPermission(&pc_prefetch, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expect(fake.pending_permission == null);

    // 2. Foreground subagent (publishes_policy_decision == false) reusing the
    // parent's exact tool_call_id leaves nothing staged on allow or on Host-answered ask.
    var child_perm = native_session.permission_ctx.scopedDerive(null);
    child_perm.tool_call_id = "toolu_reused";
    try std.testing.expectEqual(core.permission.PermissionResult.allow, core.permission.checkPermission(&child_perm, "Read", "{\"file_path\":\"a.txt\"}"));
    try std.testing.expect(fake.staged_permission_provenance == null);

    Probe.calls = 0;
    try std.testing.expectEqual(core.permission.PermissionResult.ask, core.permission.checkPermission(&child_perm, "Bash", "{}"));
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expect(fake.pending_permission != null);
    try std.testing.expect(!fake.pending_permission.?.stages_provenance);
    const req = ui_request.UiRequest{ .permission = .{ .tool = "Bash", .args = "{}" } };
    var resp: ui_request.UiResponse = undefined;
    try std.testing.expectEqual(
        ui_request.RequestOutcome.answered,
        try AbiSession.requestUi(&fake, .{ .session_id = native_session.session_id, .run_id = 1 }, std.testing.allocator, &req, &resp),
    );
    try std.testing.expectEqual(@as(usize, 1), Probe.calls);
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expect(fake.pending_permission == null);
    try std.testing.expectEqual(@as(usize, 1), fake.permission_audit.?.count());
    var audited = (try fake.permission_audit.?.cloneLast(std.testing.allocator)).?;
    defer audited.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("toolu_reused", audited.tool_call_id);

    // 3. Parent's subsequent unknown tool policy_decision succeeds cleanly.
    try std.testing.expect(fake.publishStagedPermission(native_session.session_id, 1, .{ .policy_decision = .{
        .trace_id = [_]u8{0} ** 12,
        .depth = 0,
        .id = "toolu_unknown",
        .tool = "NoSuchTool",
        .decision = "deny",
        .source = "permission_chain",
        .allowed = false,
    } }));
    try std.testing.expectEqual(wire.STATUS_OK, fake.callback_status.load(.acquire));
}

test "issue #1622: teamwork seat and auditor resolve relative rules and file-target grants against their own worktree cwd without staging or prompting" {
    const seats = @import("metacodes-teamwork").drivers.metacodes;
    const UiProbe = struct {
        var calls: usize = 0;

        fn request(_: ?*anyopaque, _: ?*const wire.RunContextV1, _: wire.BytesViewV1, out: ?*wire.OwnedBytesV1) callconv(.c) u32 {
            calls += 1;
            if (out) |result| result.* = .{ .ptr = null, .len = 0 };
            return wire.UI_FATAL;
        }

        fn release(_: ?*anyopaque, _: ?*wire.OwnedBytesV1) callconv(.c) void {}
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "parent-root");
    try tmp.dir.createDirPath(std.testing.io, "parent-wt");
    try tmp.dir.createDirPath(std.testing.io, "seat-wt");
    try tmp.dir.createDirPath(std.testing.io, "seat-dir");
    try tmp.dir.createDirPath(std.testing.io, "audit-snap");
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buf[0..try tmp.dir.realPath(std.testing.io, &base_buf)];
    const parent_root = try std.fs.path.join(std.testing.allocator, &.{ base, "parent-root" });
    defer std.testing.allocator.free(parent_root);
    const parent_wt = try std.fs.path.join(std.testing.allocator, &.{ base, "parent-wt" });
    defer std.testing.allocator.free(parent_wt);
    const seat_wt = try std.fs.path.join(std.testing.allocator, &.{ base, "seat-wt" });
    defer std.testing.allocator.free(seat_wt);
    const seat_dir = try std.fs.path.join(std.testing.allocator, &.{ base, "seat-dir" });
    defer std.testing.allocator.free(seat_dir);
    const audit_snap = try std.fs.path.join(std.testing.allocator, &.{ base, "audit-snap" });
    defer std.testing.allocator.free(audit_snap);

    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{ "Read", "Write", "Edit" } },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = parent_root, .home = base, .shell = .unrestricted },
        .allowed_tools = &.{ "Read", "Write", "Edit" },
    });
    defer native_session.destroy() catch unreachable;
    try native_session.updatePermissionRules(.{
        .deny = &.{"Write(secret.txt)"},
        .ask = &.{"Read(prompt-only.txt)"},
    });

    var fake = AbiSession{
        .callbacks = .{
            .struct_size = @sizeOf(wire.SessionCallbacksV1),
            .reserved0 = 0,
            .ctx = null,
            .on_event = null,
            .on_ui_request = UiProbe.request,
            .release_response = UiProbe.release,
            .reserved = [_]u64{0} ** 4,
        },
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
    };
    defer fake.permission_state.deinit();
    fake.permission_audit = try session_permission.AuditTrail.init(std.testing.allocator);
    defer if (fake.permission_audit) |*audit| audit.deinit();
    var event_ctx: u8 = 0;
    var active_run = try native_session.admitRun(1, TestEventSink.sink(&event_ctx));
    var active_run_finished = false;
    defer if (!active_run_finished) {
        _ = active_run.finishWithoutConversation() catch {};
    };

    // Record file-target deny grants for the seat worktree, parent root, and
    // parent entered worktree to prove each decision resolves relative paths
    // against its own cwd.
    const write_id = session_permission.ToolIdentity{ .namespace = .builtin, .name = "Write" };
    for ([_]struct { dir: []const u8, file: []const u8 }{
        .{ .dir = seat_wt, .file = "seat_denied.txt" },
        .{ .dir = parent_root, .file = "parent_denied.txt" },
        .{ .dir = parent_wt, .file = "parent_denied.txt" },
    }) |entry| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"file_path\":\"{s}\",\"content\":\"x\"}}", .{entry.file});
        defer std.testing.allocator.free(args);
        var target = (try session_permission.deriveFileTarget(std.testing.allocator, write_id, args, .{
            .home = base,
            .base_dir = entry.dir,
            .resolve_relative = true,
        })).?;
        defer target.deinit(std.testing.allocator);
        const candidate = (try session_permission.deriveFileTargetCandidate(write_id, &target)).?;
        _ = try fake.permission_state.remember(.deny_session, candidate, fake.policy_generation);
    }

    var tw_state: teamwork_session.State = .{};
    defer tw_state.deinit();
    const tw_host = try teamwork_session.Host.create(native_session, &tw_state, fake.teamworkPermissionOverride());
    defer tw_host.destroy();
    const host_perm = tw_host.appHost().view().seat.permission_ctx;
    try std.testing.expect(host_perm.ui_requester == null);
    try std.testing.expect(host_perm.no_interactive_prompt);
    try std.testing.expect(host_perm.session_rules == null);

    const seat_dirs = [_][]const u8{seat_dir};
    const sandbox: @import("metacodes-guard").sandbox.config.SandboxSettings = .{};
    const seat_perm = seats.seatPermission(host_perm, seat_wt, base, &seat_dirs, &sandbox);

    // Move the parent Session into another worktree (EnterWorktree) and verify
    // the seat still resolves relative rules and file-target grants against its
    // own worktree cwd.
    try native_session.pushWorkingRoot(parent_wt, parent_root);
    UiProbe.calls = 0;

    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&seat_perm, "Write", "{\"file_path\":\"secret.txt\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&seat_perm, "Write", "{\"file_path\":\"seat_denied.txt\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&seat_perm, "Write", "{\"file_path\":\"parent_denied.txt\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&seat_perm, "Read", "{\"file_path\":\"prompt-only.txt\"}"),
    );

    // Exit the parent worktree and verify the seat remains unaffected.
    const popped = (try native_session.popWorkingRoot(std.testing.allocator)).?;
    std.testing.allocator.free(popped.worktree_path);
    std.testing.allocator.free(popped.original_cwd);
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&seat_perm, "Write", "{\"file_path\":\"seat_denied.txt\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&seat_perm, "Write", "{\"file_path\":\"parent_denied.txt\",\"content\":\"x\"}"),
    );

    // Auditor derives from host_perm with snapshot cwd and empty additional_dirs.
    var auditor_perm = host_perm.scopedDerive(null);
    auditor_perm.match_ctx.cwd = audit_snap;
    auditor_perm.match_ctx.project_root = audit_snap;
    try std.testing.expectEqual(@as(usize, 0), auditor_perm.match_ctx.additional_dirs.len);
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&auditor_perm, "Write", "{\"file_path\":\"secret.txt\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&auditor_perm, "Read", "{\"file_path\":\"prompt-only.txt\"}"),
    );

    try std.testing.expectEqual(@as(usize, 0), UiProbe.calls);
    try std.testing.expect(fake.staged_permission_provenance == null);
    try std.testing.expect(fake.pending_permission == null);
    try std.testing.expectEqual(@as(usize, 0), fake.permission_audit.?.count());

    // A borrower Session (#445) still inherits the lead's deny/ask rules via
    // lent_permissions, while its teamwork seats keep only their own seat_dir
    // and never inherit the lead's additional_dirs.
    _ = try active_run.finishWithoutConversation();
    active_run_finished = true;
    const borrower_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = parent_root, .home = base, .shell = .unrestricted },
        .allowed_tools = &.{ "Read", "Write", "Edit" },
    });
    defer borrower_session.destroy() catch unreachable;
    try native_session.setAdditionalDirectories(&.{parent_wt});
    try borrower_session.inheritPermissions(native_session);
    var borrower_fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = borrower_session,
    };
    defer borrower_fake.permission_state.deinit();
    var borrower_tw_state: teamwork_session.State = .{};
    defer borrower_tw_state.deinit();
    const borrower_tw_host = try teamwork_session.Host.create(borrower_session, &borrower_tw_state, borrower_fake.teamworkPermissionOverride());
    defer borrower_tw_host.destroy();
    const borrower_seat = seats.seatPermission(borrower_tw_host.appHost().view().seat.permission_ctx, seat_wt, base, &seat_dirs, &sandbox);
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&borrower_seat, "Write", "{\"file_path\":\"secret.txt\",\"content\":\"x\"}"),
    );
    try std.testing.expectEqual(
        core.permission.PermissionResult.deny,
        core.permission.checkPermission(&borrower_seat, "Read", "{\"file_path\":\"prompt-only.txt\"}"),
    );
    const seat_handoff_path = try std.fs.path.join(std.testing.allocator, &.{ seat_dir, "handoff.md" });
    defer std.testing.allocator.free(seat_handoff_path);
    const seat_handoff_args = try std.json.Stringify.valueAlloc(std.testing.allocator, .{
        .file_path = seat_handoff_path,
        .content = "x",
    }, .{});
    defer std.testing.allocator.free(seat_handoff_args);
    try std.testing.expectEqual(
        core.permission.PermissionResult.allow,
        core.permission.checkPermission(&borrower_seat, "Write", seat_handoff_args),
    );
    const lender_outside_path = try std.fs.path.join(std.testing.allocator, &.{ parent_wt, "outside.txt" });
    defer std.testing.allocator.free(lender_outside_path);
    const lender_add_dir_args = try std.json.Stringify.valueAlloc(std.testing.allocator, .{
        .file_path = lender_outside_path,
        .content = "x",
    }, .{});
    defer std.testing.allocator.free(lender_add_dir_args);
    try std.testing.expectEqual(
        core.permission.PermissionResult.ask,
        core.permission.checkPermission(&borrower_seat, "Write", lender_add_dir_args),
    );
}

test "issue #1622: concurrent EnterWorktree/ExitWorktree mutations cannot tear match_ctx slices for seats or permissionDecisionFor" {
    const seats = @import("metacodes-teamwork").drivers.metacodes;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "root");
    try tmp.dir.createDirPath(std.testing.io, "worktree-alpha-long-name");
    try tmp.dir.createDirPath(std.testing.io, "worktree-beta");
    try tmp.dir.createDirPath(std.testing.io, "seat-wt");
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = base_buf[0..try tmp.dir.realPath(std.testing.io, &base_buf)];
    const root = try std.fs.path.join(std.testing.allocator, &.{ base, "root" });
    defer std.testing.allocator.free(root);
    const wt_a = try std.fs.path.join(std.testing.allocator, &.{ base, "worktree-alpha-long-name" });
    defer std.testing.allocator.free(wt_a);
    const wt_b = try std.fs.path.join(std.testing.allocator, &.{ base, "worktree-beta" });
    defer std.testing.allocator.free(wt_b);
    const seat_wt = try std.fs.path.join(std.testing.allocator, &.{ base, "seat-wt" });
    defer std.testing.allocator.free(seat_wt);

    const native_runtime = try core.agent_session.AgentRuntime.create(
        std.testing.allocator,
        .{ .builtin_tools = &.{ "Read", "Write" } },
    );
    defer native_runtime.destroy() catch unreachable;
    const native_session = try native_runtime.createSession(.{
        .provider_kind = .anthropic,
        .api_key = "test-key",
        .model = "test-model",
        .workspace = .{ .root = root, .home = base, .shell = .unrestricted },
        .allowed_tools = &.{ "Read", "Write" },
    });
    defer native_session.destroy() catch unreachable;
    try native_session.updatePermissionRules(.{
        .deny = &.{"Write(secret.txt)"},
    });

    var fake = AbiSession{
        .callbacks = std.mem.zeroes(wire.SessionCallbacksV1),
        .callback_status = .init(wire.STATUS_OK),
        .facade_poisoned = .init(false),
        .core_session = native_session,
        .run_thread = std.Thread.getCurrentId(),
    };
    defer fake.permission_state.deinit();

    var tw_state: teamwork_session.State = .{};
    defer tw_state.deinit();
    const tw_host = try teamwork_session.Host.create(native_session, &tw_state, fake.teamworkPermissionOverride());
    defer tw_host.destroy();
    const sandbox: @import("metacodes-guard").sandbox.config.SandboxSettings = .{};
    const seat_perm = seats.seatPermission(tw_host.appHost().view().seat.permission_ctx, seat_wt, base, &.{}, &sandbox);

    const Shared = struct {
        ready: std.atomic.Value(bool) = .init(false),
        stop: std.atomic.Value(bool) = .init(false),
        reader_failed: std.atomic.Value(bool) = .init(false),
        checks: std.atomic.Value(usize) = .init(0),
        session: *core.agent_session.AgentSession,
        facade: *AbiSession,
        seat_perm: *const core.permission.PermissionContext,
        root: []const u8,
        wt_a: []const u8,
        wt_b: []const u8,

        fn reader(self: *@This()) void {
            self.ready.store(true, .release);
            while (!self.stop.load(.acquire) or self.checks.load(.monotonic) < 20) {
                const snap = self.session.permissionMatchContext();
                const valid_cwd = std.mem.eql(u8, snap.cwd, self.root) or
                    std.mem.eql(u8, snap.cwd, self.wt_a) or
                    std.mem.eql(u8, snap.cwd, self.wt_b);
                if (!valid_cwd or !std.mem.eql(u8, snap.cwd, snap.project_root)) {
                    self.reader_failed.store(true, .release);
                    return;
                }
                if (core.permission.checkPermission(self.seat_perm, "Write", "{\"file_path\":\"secret.txt\",\"content\":\"x\"}") != .deny) {
                    self.reader_failed.store(true, .release);
                    return;
                }
                if (core.permission.checkPermission(self.seat_perm, "Write", "{\"file_path\":\"ok.txt\",\"content\":\"x\"}") != .allow) {
                    self.reader_failed.store(true, .release);
                    return;
                }
                if (AbiSession.permissionDecisionOverride(self.facade, "Write", "{\"file_path\":\"secret.txt\",\"content\":\"x\"}", .undecided) != .deny) {
                    self.reader_failed.store(true, .release);
                    return;
                }
                _ = self.checks.fetchAdd(1, .monotonic);
            }
        }
    };
    var shared = Shared{
        .session = native_session,
        .facade = &fake,
        .seat_perm = &seat_perm,
        .root = root,
        .wt_a = wt_a,
        .wt_b = wt_b,
    };
    const thread = try std.Thread.spawn(.{}, Shared.reader, .{&shared});
    var joined = false;
    defer if (!joined) {
        shared.stop.store(true, .release);
        thread.join();
    };
    while (!shared.ready.load(.acquire)) std.atomic.spinLoopHint();
    var iter: usize = 0;
    while (iter < 200) : (iter += 1) {
        try native_session.pushWorkingRoot(wt_a, root);
        try native_session.pushWorkingRoot(wt_b, wt_a);
        const pop_b = (try native_session.popWorkingRoot(std.testing.allocator)).?;
        std.testing.allocator.free(pop_b.worktree_path);
        std.testing.allocator.free(pop_b.original_cwd);
        const pop_a = (try native_session.popWorkingRoot(std.testing.allocator)).?;
        std.testing.allocator.free(pop_a.worktree_path);
        std.testing.allocator.free(pop_a.original_cwd);
    }
    shared.stop.store(true, .release);
    thread.join();
    joined = true;
    try std.testing.expect(!shared.reader_failed.load(.acquire));
    try std.testing.expect(shared.checks.load(.monotonic) >= 20);
}
