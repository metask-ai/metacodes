//! AgentCore-owned durable checkpoint admission and reservation controller.
//!
//! This module is deliberately a run-scoped decorator around the neutral
//! Provider and ToolDispatcher interfaces. It does not teach the shared agent
//! loop AgentCore policy. Compaction inside a Run stays the shared loop's and
//! compact kernel's; this layer only answers through
//! `core.compaction_control` (issue #430): it asks for compaction under
//! checkpoint pressure, admits the summary request as maintenance, refuses a
//! replacement that does not fit, and re-measures the checkpoint the
//! replacement produced.

const std = @import("std");
const core = @import("core_imports.zig");
const sync = @import("platform").sync;
const checkpoint = @import("session_checkpoint.zig");
const mcp_session = @import("mcp_session.zig");

pub const BUDGET_REQUIRED_MARKER =
    "{\"agentcore\":\"checkpoint_budget_required\"}";
pub const BUDGET_EXHAUSTED_MARKER =
    "{\"agentcore\":\"checkpoint_budget_exhausted\"}";
pub const RESOURCE_LIMIT_MARKER =
    "{\"agentcore\":\"checkpoint_payload_resource_limit\",\"side_effect\":\"indeterminate\"}";

pub const DEFAULT_HARD_BYTES: u64 = 64 * 1024 * 1024;
pub const DEFAULT_SOFT_BYTES: u64 = 48 * 1024 * 1024;
pub const DEFAULT_INPUT_CAP_BYTES: u64 = 8 * 1024 * 1024;
pub const DEFAULT_PROVIDER_REQUEST_CAP_BYTES: u64 = 16 * 1024 * 1024;
pub const DEFAULT_PROVIDER_RESULT_CAP_BYTES: u64 = 4 * 1024 * 1024;
pub const DEFAULT_TOOL_RESULT_CAP_BYTES: u64 = 2 * 1024 * 1024;
pub const DEFAULT_MCP_RESULT_CAP_BYTES: u64 = 2 * 1024 * 1024;
pub const DEFAULT_AUDIT_RESERVE_BYTES: u64 = 4 * 1024;
pub const DEFAULT_TERMINAL_RESERVE_BYTES: u64 = 1024;

pub const Error = error{
    InvalidProfile,
    ResourceLimit,
    BudgetRequired,
    BudgetExhausted,
};

/// `beginOperation` with deferral: the operation did not fit, no outcome was
/// recorded, and compaction may still relieve the capacity it lacked.
pub const AdmissionError = Error || error{CapacityDeferred};

/// Compactions one Run may start for checkpoint capacity (its own pressure,
/// not the token window's). Each is a paid summary request at most; the
/// re-arm rule in `Controller` already stops a fruitless attempt from
/// repeating, so this only bounds a Run whose every compaction worked but
/// whose growth keeps outrunning them.
pub const MAX_CAPACITY_COMPACTIONS_PER_RUN: u8 = 3;

pub const Profile = struct {
    hard_bytes: u64 = DEFAULT_HARD_BYTES,
    soft_bytes: u64 = DEFAULT_SOFT_BYTES,
    input_cap_bytes: u64 = DEFAULT_INPUT_CAP_BYTES,
    provider_request_cap_bytes: u64 = DEFAULT_PROVIDER_REQUEST_CAP_BYTES,
    provider_result_cap_bytes: u64 = DEFAULT_PROVIDER_RESULT_CAP_BYTES,
    tool_result_cap_bytes: u64 = DEFAULT_TOOL_RESULT_CAP_BYTES,
    mcp_result_cap_bytes: u64 = DEFAULT_MCP_RESULT_CAP_BYTES,
    audit_reserve_bytes: u64 = DEFAULT_AUDIT_RESERVE_BYTES,
    terminal_reserve_bytes: u64 = DEFAULT_TERMINAL_RESERVE_BYTES,

    pub fn validate(self: Profile) Error!void {
        (checkpoint.Limits{ .hard_bytes = self.hard_bytes }).validate() catch
            return error.InvalidProfile;
        const exhausted_terminal = checkpoint.encodedTextMessageBytes(
            BUDGET_EXHAUSTED_MARKER,
        ) catch return error.InvalidProfile;
        const resource_terminal = checkpoint.encodedTextMessageBytes(
            RESOURCE_LIMIT_MARKER,
        ) catch return error.InvalidProfile;
        const minimum_terminal = @max(exhausted_terminal, resource_terminal);
        if (self.soft_bytes < checkpoint.MIN_CHECKPOINT_BUDGET or
            self.soft_bytes >= self.hard_bytes or
            self.input_cap_bytes == 0 or
            self.provider_request_cap_bytes == 0 or
            self.provider_result_cap_bytes == 0 or
            self.tool_result_cap_bytes == 0 or
            self.mcp_result_cap_bytes == 0 or
            self.audit_reserve_bytes == 0 or
            self.terminal_reserve_bytes < minimum_terminal)
            return error.InvalidProfile;
        for ([_]u64{
            self.input_cap_bytes,
            self.provider_request_cap_bytes,
            self.provider_result_cap_bytes,
            self.tool_result_cap_bytes,
            self.mcp_result_cap_bytes,
            self.audit_reserve_bytes,
            self.terminal_reserve_bytes,
        }) |value| if (value >= self.hard_bytes) return error.InvalidProfile;
        // Every admitted payload that can become one durable Conversation
        // string must fit the checkpoint codec's per-string limit. Provider
        // request bytes are transient wire data and are intentionally not part
        // of this set.
        const max_durable_string = self.checkpointLimits().max_string_bytes;
        for ([_]u64{
            self.input_cap_bytes,
            self.provider_result_cap_bytes,
            self.tool_result_cap_bytes,
            self.mcp_result_cap_bytes,
        }) |value| if (value > max_durable_string) return error.InvalidProfile;
        _ = try self.minimumRunReserve();
    }

    pub fn checkpointLimits(self: Profile) checkpoint.Limits {
        return .{
            .hard_bytes = self.hard_bytes,
            .max_section_bytes = @min(
                checkpoint.DEFAULT_MAX_SECTION_BYTES,
                self.hard_bytes,
            ),
            .max_string_bytes = @min(
                checkpoint.DEFAULT_MAX_STRING_BYTES,
                self.hard_bytes,
            ),
        };
    }

    /// Intersect caller-requested streaming limits with the Session's durable
    /// budget. The codec measures before the first sink write, so this keeps
    /// the post-sink generation commit infallible.
    pub fn boundCheckpointLimits(
        self: Profile,
        requested: checkpoint.Limits,
    ) Error!checkpoint.Limits {
        requested.validate() catch return error.InvalidProfile;
        const profile_limits = self.checkpointLimits();
        const max_section = @min(
            requested.max_section_bytes,
            profile_limits.max_section_bytes,
        );
        return .{
            .hard_bytes = @min(requested.hard_bytes, profile_limits.hard_bytes),
            .chunk_bytes = requested.chunk_bytes,
            .max_section_bytes = max_section,
            .max_string_bytes = @min(
                requested.max_string_bytes,
                @min(profile_limits.max_string_bytes, max_section),
            ),
            .max_messages = requested.max_messages,
            .max_blocks_per_message = requested.max_blocks_per_message,
        };
    }

    pub fn minimumRunReserve(self: Profile) Error!u64 {
        var result = try checkedAdd(
            self.provider_result_cap_bytes,
            self.audit_reserve_bytes,
        );
        result = try checkedAdd(result, self.terminal_reserve_bytes);
        if (result >= self.hard_bytes) return error.InvalidProfile;
        return result;
    }
};

pub const Outcome = enum(u8) {
    none,
    budget_required,
    budget_exhausted,
    resource_limit,
};

pub const Description = struct {
    hard_bytes: u64,
    soft_bytes: u64,
    durable_usage_bytes: u64,
    available_bytes: u64,
    compaction_recommended: bool,
    last_outcome: Outcome,
    required_bytes: u64,
};

pub const SessionState = struct {
    profile: Profile,
    durable_usage_bytes: u64 = 0,
    last_outcome: Outcome = .none,
    required_bytes: u64 = 0,

    pub fn init(profile: Profile) Error!SessionState {
        try profile.validate();
        return .{ .profile = profile };
    }

    pub fn updateUsage(self: *SessionState, usage: u64) Error!void {
        if (usage > self.profile.hard_bytes) return error.ResourceLimit;
        self.durable_usage_bytes = usage;
    }

    /// Commit a usage value already bounded by the canonical checkpoint
    /// codec. This is intentionally infallible after a Host sink succeeds.
    pub fn commitVerifiedUsage(self: *SessionState, usage: u64) void {
        std.debug.assert(usage <= self.profile.hard_bytes);
        self.durable_usage_bytes = usage;
    }

    pub fn recordRequired(self: *SessionState, required: u64) void {
        self.last_outcome = .budget_required;
        self.required_bytes = required;
    }

    pub fn recordRun(
        self: *SessionState,
        outcome: Outcome,
        required: u64,
        usage: u64,
    ) Error!void {
        try self.updateUsage(usage);
        self.last_outcome = outcome;
        self.required_bytes = required;
    }

    pub fn describe(self: *const SessionState) Description {
        return .{
            .hard_bytes = self.profile.hard_bytes,
            .soft_bytes = self.profile.soft_bytes,
            .durable_usage_bytes = self.durable_usage_bytes,
            .available_bytes = self.profile.hard_bytes - self.durable_usage_bytes,
            .compaction_recommended = self.durable_usage_bytes >= self.profile.soft_bytes,
            .last_outcome = self.last_outcome,
            .required_bytes = self.required_bytes,
        };
    }
};

pub const Preflight = struct {
    input_delta_bytes: u64,
    projected_usage_bytes: u64,
    minimum_required_bytes: u64,
};

pub fn preflight(
    profile: Profile,
    current_usage: u64,
    prompts: []const []const u8,
) Error!Preflight {
    try profile.validate();
    var raw_input: u64 = 0;
    var input_delta: u64 = 0;
    for (prompts) |prompt| {
        raw_input = try checkedAdd(raw_input, prompt.len);
        input_delta = try checkedAdd(
            input_delta,
            checkpoint.encodedTextMessageBytes(prompt) catch
                return error.ResourceLimit,
        );
    }
    return preflightProjected(profile, current_usage, raw_input, input_delta);
}

/// Multimodal companion of `preflight`: one user record built from ordered
/// text/image parts reserves its exact encoded delta, the same admission
/// invariant text prompts use. Raw input counts every borrowed payload byte
/// (text, media_type, base64 data).
pub fn preflightParts(
    profile: Profile,
    current_usage: u64,
    parts: []const core.message.UserContentPart,
) Error!Preflight {
    try profile.validate();
    var raw_input: u64 = 0;
    for (parts) |part| switch (part) {
        .text => |bytes| raw_input = try checkedAdd(raw_input, bytes.len),
        .image => |image| {
            raw_input = try checkedAdd(raw_input, image.media_type.len);
            raw_input = try checkedAdd(raw_input, image.data.len);
        },
    };
    const input_delta = checkpoint.encodedUserPartsMessageBytes(parts) catch
        return error.ResourceLimit;
    return preflightProjected(profile, current_usage, raw_input, input_delta);
}

pub fn preflightProjected(
    profile: Profile,
    current_usage: u64,
    raw_input: u64,
    input_delta: u64,
) Error!Preflight {
    try profile.validate();
    if (raw_input > profile.input_cap_bytes or
        input_delta > profile.input_cap_bytes)
        return error.BudgetRequired;
    const projected = try checkedAdd(current_usage, input_delta);
    const minimum_required = try checkedAdd(
        projected,
        try profile.minimumRunReserve(),
    );
    if (minimum_required > profile.hard_bytes) return error.BudgetRequired;
    return .{
        .input_delta_bytes = input_delta,
        .projected_usage_bytes = projected,
        .minimum_required_bytes = minimum_required,
    };
}

pub const OperationKind = enum(u8) {
    provider,
    tool,
    mcp,
};

/// Whether the bytes an operation produces become Session durable state.
///
/// The Controller's `estimated_usage_bytes` predicts the next checkpoint. A
/// root Run's assistant increments and tool results land in the Session
/// Conversation, so every settle grows the estimate. A child agent (Task /
/// fork / model-invoked Skill) runs on a Conversation that is discarded when
/// it returns: only its final text re-enters the Session — as the parent's
/// tool result, which the parent's ToolEnvironment charges, or through
/// `Controller.commitDurable` on the fork-root path. Charging the child's whole
/// transcript as durable inflated the estimate by bytes the checkpoint never
/// stores, and a subagent-heavy Run then hit `budget_exhausted` (surfaced by
/// hosts as a budget stop) long before the real checkpoint was anywhere near
/// `hard_bytes`.
pub const DurableScope = enum(u8) {
    /// Results become Conversation state; settle charges the durable estimate.
    session,
    /// Results are consumed by a discarded child Conversation; settle enforces
    /// the payload cap and releases the in-flight reservation, nothing more.
    transient,
};

pub const Controller = struct {
    allocator: std.mem.Allocator,
    profile: Profile,
    mutex: sync.Mutex = .{},
    estimated_usage_bytes: u64,
    root_input_delta_bytes: u64,
    /// Encoded durable bytes of the Host inputs this Run accepted through
    /// `submit_input` (#270) and has not released, adopted or pending. With
    /// the root input it is bounded by `input_cap_bytes`.
    submitted_input_delta_bytes: u64 = 0,
    reserved_bytes: u64 = 0,
    outcome_value: Outcome = .none,
    required_bytes_value: u64 = 0,
    provider_operations: u64 = 0,
    tool_operations: u64 = 0,
    mcp_operations: u64 = 0,
    /// A compaction transaction is running (issue #430). Its provider traffic
    /// is maintenance: admitted against the caps and the live reservations
    /// but not against the Conversation it is about to replace, and settled
    /// without growing the durable estimate. Its result becomes durable only
    /// through the guarded replacement, which is re-measured.
    compaction_active: bool = false,
    /// Provider operations admitted as compaction maintenance (a subset of
    /// `provider_operations`): the compaction requests this Run paid for.
    maintenance_operations: u64 = 0,
    /// Compactions started for checkpoint capacity in this Run.
    capacity_compactions: u8 = 0,
    /// The durable estimate when a capacity compaction last relieved nothing
    /// (or found nothing to compact). Capacity pressure re-arms only once the
    /// estimate has grown past it, so an attempt that did not help is never
    /// repeated against the same state.
    capacity_fruitless_at: ?u64 = null,
    /// The bytes the last deferred root request needed (`CapacityDeferred`),
    /// until a root request is admitted again. If the loop gives up on it
    /// (`abandonDeferredCapacity`) this is the requirement the Run's budget
    /// terminal reports — what the re-issued request would have been refused
    /// with.
    deferred_required_bytes: ?u64 = null,

    pub fn init(
        allocator: std.mem.Allocator,
        profile: Profile,
        preflight_result: Preflight,
    ) Controller {
        return .{
            .allocator = allocator,
            .profile = profile,
            .estimated_usage_bytes = preflight_result.projected_usage_bytes,
            .root_input_delta_bytes = preflight_result.input_delta_bytes,
        };
    }

    pub fn beginOperation(
        self: *Controller,
        kind: OperationKind,
        request_bytes: u64,
    ) Error!Reservation {
        return self.beginOperationImpl(kind, request_bytes, .ordinary) catch |err| switch (err) {
            error.CapacityDeferred => unreachable,
            else => |e| return e,
        };
    }

    /// `beginOperation` for a request of the root Run's own Provider
    /// (issue #430), which is the only Provider a Run compacts through.
    ///
    /// - While a compaction is running the request is that compaction's
    ///   summary: maintenance, admitted against the caps and the live
    ///   reservations but not against the Conversation it may replace, and
    ///   settled without charging the durable estimate.
    /// - Otherwise, when it does not fit but a capacity compaction may still
    ///   relieve it, this records **no** outcome and returns
    ///   `error.CapacityDeferred`, so the loop can compact and re-issue the
    ///   turn. Once compaction can no longer help it refuses exactly like
    ///   `beginOperation`.
    pub fn beginRootProviderOperation(
        self: *Controller,
        request_bytes: u64,
    ) AdmissionError!Reservation {
        return self.beginOperationImpl(.provider, request_bytes, .root_provider);
    }

    const AdmissionMode = enum { ordinary, root_provider };

    fn beginOperationImpl(
        self: *Controller,
        kind: OperationKind,
        request_bytes: u64,
        mode: AdmissionMode,
    ) AdmissionError!Reservation {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.outcome_value != .none) return error.BudgetExhausted;
        const maintenance = mode == .root_provider and self.compaction_active;
        const deferrable = mode == .root_provider and !maintenance and
            self.canRelieveCapacityLocked();
        const request_cap = if (kind == .provider)
            self.profile.provider_request_cap_bytes
        else
            self.profile.input_cap_bytes;
        if (request_bytes > request_cap) {
            // The request carries the Conversation, so compaction may shrink
            // it below the cap; an oversized single payload is what the
            // compaction then fails to relieve.
            if (deferrable) {
                self.deferred_required_bytes = request_bytes;
                return error.CapacityDeferred;
            }
            self.markOutcomeLocked(.budget_exhausted, request_bytes);
            return error.BudgetExhausted;
        }
        const payload_cap = switch (kind) {
            .provider => self.profile.provider_result_cap_bytes,
            .tool => self.profile.tool_result_cap_bytes,
            .mcp => self.profile.mcp_result_cap_bytes,
        };
        var reserved = checkedAdd(request_bytes, payload_cap) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        reserved = checkedAdd(reserved, self.profile.audit_reserve_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        // A summary request does not append to the Conversation it reads: its
        // durable effect is decided by the guarded replacement, exactly like
        // the explicit compact transaction. Counting the live Conversation
        // here would make a near-hard Session unable to compact at all.
        const base_usage = if (maintenance) 0 else self.estimated_usage_bytes;
        var required = checkedAdd(
            base_usage,
            self.reserved_bytes,
        ) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        required = checkedAdd(required, self.profile.terminal_reserve_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        required = checkedAdd(required, reserved) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        if (required > self.profile.hard_bytes) {
            if (deferrable) {
                self.deferred_required_bytes = required;
                return error.CapacityDeferred;
            }
            self.markOutcomeLocked(.budget_exhausted, required);
            return error.BudgetExhausted;
        }
        self.reserved_bytes = checkedAdd(self.reserved_bytes, reserved) catch
            unreachable;
        switch (kind) {
            .provider => self.provider_operations += 1,
            .tool => self.tool_operations += 1,
            .mcp => self.mcp_operations += 1,
        }
        if (maintenance) self.maintenance_operations += 1;
        if (mode == .root_provider and !maintenance) self.deferred_required_bytes = null;
        return .{
            .controller = self,
            .reserved_bytes = reserved,
            .payload_cap_bytes = payload_cap,
            .maintenance = maintenance,
        };
    }

    /// Capacity pressure may still be relieved by a compaction this Run.
    fn canRelieveCapacityLocked(self: *const Controller) bool {
        if (self.outcome_value != .none or self.compaction_active) return false;
        if (self.capacity_compactions >= MAX_CAPACITY_COMPACTIONS_PER_RUN) return false;
        if (self.capacity_fruitless_at) |at| return self.estimated_usage_bytes > at;
        return true;
    }

    /// Checkpoint pressure asks for compaction at a safe boundary: the
    /// durable estimate reached `soft_bytes`, the point `describe` already
    /// reports as `compaction_recommended`.
    pub fn wantsCapacityCompaction(self: *Controller) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.canRelieveCapacityLocked() and
            self.estimated_usage_bytes >= self.profile.soft_bytes;
    }

    pub fn beginCompaction(self: *Controller, trigger: core.compaction_control.Trigger) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(!self.compaction_active);
        self.compaction_active = true;
        if (trigger == .durable_capacity) self.capacity_compactions +|= 1;
    }

    /// The commit predicate: the replacement checkpoint, every live
    /// reservation (unfinished operations, accepted but not adopted input)
    /// and the terminal reserve must fit under `hard_bytes`. A refusal is the
    /// Run's budget terminal, so the Host sees the bytes it would have needed.
    pub fn allowCompactionCommit(self: *Controller, replacement_usage: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.outcome_value != .none) return false;
        var required = checkedAdd(replacement_usage, self.reserved_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return false;
        };
        required = checkedAdd(required, self.profile.terminal_reserve_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return false;
        };
        if (required > self.profile.hard_bytes) {
            self.markOutcomeLocked(.budget_exhausted, required);
            return false;
        }
        return true;
    }

    /// End of a compaction attempt. `committed_usage` is the exact checkpoint
    /// size of the state the Run continues from, re-measured after the
    /// replacement; it replaces the running estimate, while reservations for
    /// unfinished operations and pending submitted input stay untouched.
    /// `null` means no replacement happened.
    pub fn settleCompaction(
        self: *Controller,
        trigger: core.compaction_control.Trigger,
        admitted: bool,
        committed_usage: ?u64,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (admitted) {
            std.debug.assert(self.compaction_active);
            self.compaction_active = false;
        }
        if (committed_usage) |usage| self.estimated_usage_bytes = usage;
        const relieved = committed_usage != null and
            self.estimated_usage_bytes < self.profile.soft_bytes;
        if (relieved) {
            self.capacity_fruitless_at = null;
        } else if (trigger == .durable_capacity) {
            self.capacity_fruitless_at = self.estimated_usage_bytes;
        }
    }

    /// The loop gave up on the deferred root request without re-issuing it
    /// (issue #430): its recovery compaction failed, or the turn's recovery
    /// bound is spent. Record the refusal the request would have met, with
    /// the bytes it needed, so the Run ends with the budget terminal.
    pub fn abandonDeferredCapacity(self: *Controller) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const required = self.deferred_required_bytes orelse
            self.profile.hard_bytes +| 1;
        self.deferred_required_bytes = null;
        self.markOutcomeLocked(.budget_exhausted, required);
    }

    pub fn estimatedUsage(self: *Controller) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.estimated_usage_bytes;
    }

    pub fn reservedBytes(self: *Controller) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.reserved_bytes;
    }

    /// Reserve one durable Session mutation that occurs inside a Run, such as
    /// remembering an allow_session/deny_session rule after the Host answers.
    /// The caller must reserve before publishing the mutation and then either
    /// commit or release the returned token.
    pub fn beginDurableDelta(
        self: *Controller,
        durable_delta_bytes: u64,
    ) Error!DurableReservation {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.outcome_value != .none) return error.BudgetExhausted;
        if (durable_delta_bytes == 0 or
            durable_delta_bytes > self.profile.audit_reserve_bytes)
        {
            self.markOutcomeLocked(.resource_limit, durable_delta_bytes);
            return error.BudgetExhausted;
        }
        var required = checkedAdd(
            self.estimated_usage_bytes,
            self.reserved_bytes,
        ) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        required = checkedAdd(required, self.profile.terminal_reserve_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        required = checkedAdd(required, durable_delta_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.BudgetExhausted;
        };
        if (required > self.profile.hard_bytes) {
            self.markOutcomeLocked(.budget_exhausted, required);
            return error.BudgetExhausted;
        }
        self.reserved_bytes = checkedAdd(
            self.reserved_bytes,
            durable_delta_bytes,
        ) catch unreachable;
        return .{
            .controller = self,
            .reserved_bytes = durable_delta_bytes,
        };
    }

    /// Reconcile the exact records produced by an admitted Skill with the
    /// deterministic canonical invocation record reserved before admission.
    /// Dynamic rendering (file references and shell injection) cannot safely
    /// run before Run admission. Its durable expansion is therefore admitted
    /// atomically here, before Conversation mutation; failure records a typed
    /// admitted-Run outcome instead of pretending the effectful render was a
    /// side-effect-free preflight.
    pub fn reconcileGeneratedRootPrompts(
        self: *Controller,
        prompts: []const []const u8,
    ) Error!void {
        return self.reconcileGeneratedRootRecords(null, prompts);
    }

    /// `reconcileGeneratedRootPrompts` where a non-null `lead` is the first
    /// record's leading text part (the Host's context for a Skill Run, #534):
    /// that record is reconciled as the two-part user record it becomes.
    pub fn reconcileGeneratedRootRecords(
        self: *Controller,
        lead: ?[]const u8,
        prompts: []const []const u8,
    ) Error!void {
        var raw_input: u64 = 0;
        var exact_delta: u64 = 0;
        for (prompts, 0..) |prompt, index| {
            const lead_text = if (index == 0) lead else null;
            raw_input = checkedAdd(raw_input, prompt.len) catch {
                self.markResourceLimit(std.math.maxInt(u64));
                return error.ResourceLimit;
            };
            if (lead_text) |text| raw_input = checkedAdd(raw_input, text.len) catch {
                self.markResourceLimit(std.math.maxInt(u64));
                return error.ResourceLimit;
            };
            const record_bytes = (if (lead_text) |text|
                checkpoint.encodedUserPartsMessageBytes(&.{
                    .{ .text = text },
                    .{ .text = prompt },
                })
            else
                checkpoint.encodedTextMessageBytes(prompt)) catch {
                self.markResourceLimit(std.math.maxInt(u64));
                return error.ResourceLimit;
            };
            exact_delta = checkedAdd(exact_delta, record_bytes) catch {
                self.markResourceLimit(std.math.maxInt(u64));
                return error.ResourceLimit;
            };
        }
        self.mutex.lock();
        defer self.mutex.unlock();
        if (raw_input > self.profile.input_cap_bytes or
            exact_delta > self.profile.input_cap_bytes or
            self.estimated_usage_bytes < self.root_input_delta_bytes)
        {
            self.markOutcomeLocked(.resource_limit, exact_delta);
            return error.ResourceLimit;
        }
        const base_usage = self.estimated_usage_bytes - self.root_input_delta_bytes;
        const projected = checkedAdd(base_usage, exact_delta) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        var required = checkedAdd(projected, self.reserved_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        required = checkedAdd(required, self.profile.minimumRunReserve() catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        }) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        if (required > self.profile.hard_bytes) {
            self.markOutcomeLocked(.budget_exhausted, required);
            return error.BudgetExhausted;
        }
        self.estimated_usage_bytes = projected;
        self.root_input_delta_bytes = exact_delta;
    }

    /// Reserve the durable bytes of one Host input accepted while this Run
    /// is active (#270): its exact encoded user record. The Run's host input
    /// — root input plus every accepted input — stays within
    /// `input_cap_bytes`, and what is left under `hard_bytes` must still hold
    /// one whole provider operation at its configured caps (request bytes,
    /// result payload, audit and terminal reserve — what `beginOperation`
    /// demands), so adopting it can never be what makes the Run's next
    /// provider request fail. Unlike every other reservation a refusal does
    /// **not** record a Run outcome: it refuses that one submission and the
    /// Run goes on. Returns the reserved bytes for `commitSubmittedInput` /
    /// `releaseSubmittedInput`.
    pub fn reserveSubmittedInput(self: *Controller, text: []const u8) Error!u64 {
        const delta = checkpoint.encodedTextMessageBytes(text) catch return error.BudgetRequired;
        if (text.len > self.profile.input_cap_bytes) return error.BudgetRequired;
        const run_reserve = self.profile.minimumRunReserve() catch return error.BudgetRequired;
        const next_operation = checkedAdd(run_reserve, self.profile.provider_request_cap_bytes) catch
            return error.BudgetRequired;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.outcome_value != .none) return error.BudgetRequired;
        const host_input = checkedAdd(self.root_input_delta_bytes, self.submitted_input_delta_bytes) catch
            return error.BudgetRequired;
        if ((checkedAdd(host_input, delta) catch return error.BudgetRequired) > self.profile.input_cap_bytes)
            return error.BudgetRequired;
        var required = checkedAdd(self.estimated_usage_bytes, self.reserved_bytes) catch return error.BudgetRequired;
        required = checkedAdd(required, delta) catch return error.BudgetRequired;
        required = checkedAdd(required, next_operation) catch return error.BudgetRequired;
        if (required > self.profile.hard_bytes) return error.BudgetRequired;
        self.reserved_bytes += delta;
        self.submitted_input_delta_bytes += delta;
        return delta;
    }

    /// The input reserved by `reserveSubmittedInput` is now a Conversation
    /// record: its bytes move from reserved to the durable estimate.
    pub fn commitSubmittedInput(self: *Controller, reserved: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.reserved_bytes >= reserved);
        self.reserved_bytes -= reserved;
        self.estimated_usage_bytes = checkedAdd(self.estimated_usage_bytes, reserved) catch unreachable;
    }

    /// The Run ended without adopting the input: give its bytes back.
    pub fn releaseSubmittedInput(self: *Controller, reserved: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        std.debug.assert(self.reserved_bytes >= reserved and self.submitted_input_delta_bytes >= reserved);
        self.reserved_bytes -= reserved;
        self.submitted_input_delta_bytes -= reserved;
    }

    pub fn outcome(self: *Controller) Outcome {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.outcome_value;
    }

    pub fn requiredBytes(self: *Controller) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.required_bytes_value;
    }

    /// Reject a replacement-style maintenance transaction whose candidate
    /// durable state cannot fit. Unlike a Run reservation, compact does not
    /// append its provider response to the live Conversation; its commit
    /// guard evaluates the replacement checkpoint and reports failure here.
    pub fn failReplacementBudget(self: *Controller, required: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.markOutcomeLocked(.budget_exhausted, required);
    }

    /// Charge bytes that enter the Session Conversation outside an operation
    /// reservation: the fork-root child's final text, which `runIsolated`
    /// appends as an assistant message after the transient child returns.
    /// Same requirement convention as `settleSuccess` (usage + live sibling
    /// reservations + terminal reserve must fit under `hard_bytes`); failure
    /// marks `budget_exhausted` so the Run terminates through the ordinary
    /// marker path instead of committing text the checkpoint cannot hold.
    pub fn commitDurable(self: *Controller, durable_delta_bytes: u64) Error!void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.outcome_value != .none) return error.BudgetExhausted;
        const with_audit = checkedAdd(
            durable_delta_bytes,
            self.profile.audit_reserve_bytes,
        ) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        const next = checkedAdd(self.estimated_usage_bytes, with_audit) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        var required = checkedAdd(next, self.reserved_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        required = checkedAdd(required, self.profile.terminal_reserve_bytes) catch {
            self.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        if (required > self.profile.hard_bytes) {
            self.markOutcomeLocked(.budget_exhausted, required);
            return error.BudgetExhausted;
        }
        self.estimated_usage_bytes = next;
    }

    fn markOutcomeLocked(
        self: *Controller,
        next_outcome: Outcome,
        required: u64,
    ) void {
        if (self.outcome_value == .none) {
            self.outcome_value = next_outcome;
            self.required_bytes_value = required;
        }
    }

    fn markResourceLimit(self: *Controller, required: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.markOutcomeLocked(.resource_limit, required);
    }
};

pub const DurableReservation = struct {
    controller: *Controller,
    reserved_bytes: u64,
    active: bool = true,

    pub fn commit(self: *DurableReservation) void {
        if (!self.active) return;
        self.controller.mutex.lock();
        defer self.controller.mutex.unlock();
        self.removeReservedLocked();
        self.controller.estimated_usage_bytes = checkedAdd(
            self.controller.estimated_usage_bytes,
            self.reserved_bytes,
        ) catch unreachable;
    }

    pub fn release(self: *DurableReservation) void {
        if (!self.active) return;
        self.controller.mutex.lock();
        defer self.controller.mutex.unlock();
        self.removeReservedLocked();
    }

    fn removeReservedLocked(self: *DurableReservation) void {
        std.debug.assert(self.active);
        std.debug.assert(self.controller.reserved_bytes >= self.reserved_bytes);
        self.controller.reserved_bytes -= self.reserved_bytes;
        self.active = false;
    }
};

pub const Reservation = struct {
    controller: *Controller,
    reserved_bytes: u64,
    payload_cap_bytes: u64,
    active: bool = true,
    /// Admitted as compaction maintenance (`Controller.compaction_active`).
    maintenance: bool = false,

    pub fn payloadCap(self: *const Reservation) u64 {
        return self.payload_cap_bytes;
    }

    pub fn settleSuccess(
        self: *Reservation,
        payload_bytes: u64,
        durable_delta_bytes: u64,
    ) Error!void {
        if (!self.active) return;
        self.controller.mutex.lock();
        defer self.controller.mutex.unlock();
        self.removeReservedLocked();
        if (payload_bytes > self.payload_cap_bytes) {
            self.controller.markOutcomeLocked(.resource_limit, payload_bytes);
            return error.ResourceLimit;
        }
        const durable_with_audit = checkedAdd(
            durable_delta_bytes,
            self.controller.profile.audit_reserve_bytes,
        ) catch {
            self.controller.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        const next = checkedAdd(
            self.controller.estimated_usage_bytes,
            durable_with_audit,
        ) catch {
            self.controller.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        // Live sibling reservations still own their share of the hard budget.
        // A settle that only fits by eating them (an inline image whose durable
        // bytes exceed its own payload_cap reservation) is a resource limit
        // here, not a surprise the sibling discovers after its own side effect.
        // For a settle within its reservation this is never stricter than the
        // admission check in beginOperation.
        const committed = checkedAdd(next, self.controller.reserved_bytes) catch {
            self.controller.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        // Same convention as beginOperation: the requirement reported as
        // required_checkpoint_bytes is what must fit under hard_bytes, i.e.
        // committed usage plus live sibling reservations plus the terminal
        // reserve. A host can compare it with hard_bytes directly.
        const required = checkedAdd(committed, self.controller.profile.terminal_reserve_bytes) catch {
            self.controller.markOutcomeLocked(.resource_limit, std.math.maxInt(u64));
            return error.ResourceLimit;
        };
        if (required > self.controller.profile.hard_bytes) {
            self.controller.markOutcomeLocked(.resource_limit, required);
            return error.ResourceLimit;
        }
        self.controller.estimated_usage_bytes = next;
    }

    /// `DurableScope.transient` settle: the payload cap still binds (an
    /// oversized child result is a resource limit exactly like a root one) and
    /// the in-flight reservation is returned, but nothing is added to the
    /// durable estimate because these bytes never reach the checkpoint.
    pub fn settleTransient(self: *Reservation, payload_bytes: u64) Error!void {
        if (!self.active) return;
        self.controller.mutex.lock();
        defer self.controller.mutex.unlock();
        self.removeReservedLocked();
        if (payload_bytes > self.payload_cap_bytes) {
            self.controller.markOutcomeLocked(.resource_limit, payload_bytes);
            return error.ResourceLimit;
        }
    }

    /// Dispatch on scope so both decorators settle through one seam. A
    /// compaction summary is transient whatever the Provider's scope: what it
    /// leaves behind is re-measured from the replacement (issue #430).
    pub fn settle(
        self: *Reservation,
        scope: DurableScope,
        payload_bytes: u64,
        durable_delta_bytes: u64,
    ) Error!void {
        if (self.maintenance) return self.settleTransient(payload_bytes);
        return switch (scope) {
            .session => self.settleSuccess(payload_bytes, durable_delta_bytes),
            .transient => self.settleTransient(payload_bytes),
        };
    }

    pub fn failResourceLimit(self: *Reservation, required: u64) void {
        if (!self.active) return;
        self.controller.mutex.lock();
        defer self.controller.mutex.unlock();
        self.removeReservedLocked();
        self.controller.markOutcomeLocked(.resource_limit, required);
    }

    pub fn release(self: *Reservation) void {
        if (!self.active) return;
        self.controller.mutex.lock();
        defer self.controller.mutex.unlock();
        self.removeReservedLocked();
    }

    fn removeReservedLocked(self: *Reservation) void {
        std.debug.assert(self.active);
        std.debug.assert(self.controller.reserved_bytes >= self.reserved_bytes);
        self.controller.reserved_bytes -= self.reserved_bytes;
        self.active = false;
    }
};

pub const ToolEnvironment = struct {
    controller: *Controller,
    base: core.agent_session.RunToolSurface,
    /// `.transient` for a child agent's tool surface (see `DurableScope`).
    scope: DurableScope = .session,

    pub fn surface(self: *const ToolEnvironment) core.agent_session.RunToolSurface {
        return .{
            .definitions = self.base.definitions,
            .dispatcher = .{
                .ctx = self,
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = nameAt,
            },
        };
    }

    fn dispatch(
        raw: *const anyopaque,
        tool_ctx: *const core.tool_context.ToolContext,
        name: []const u8,
        arguments_json: []const u8,
    ) anyerror!core.tools.ToolDispatchOutcome {
        const self: *const ToolEnvironment = @ptrCast(@alignCast(raw));
        // Classification must share dispatch's resolution authority. The old
        // unfiltered-View lookup drifted from the freshness-filtered MCP
        // Environment: a selected-but-expired alias reserved under MCP caps
        // while dispatch answered UnknownTool. The base metadata resolution
        // reports MCP aliases (and every other out-of-process executor) as
        // `.external`, so exactly those reserve under the external/MCP caps;
        // builtin/host and unresolvable names stay on the Tool caps.
        const kind: OperationKind = if (self.base.dispatcher.metadata(name)) |meta|
            switch (meta.kind) {
                .external => .mcp,
                .builtin, .host => .tool,
            }
        else
            .tool;
        const request_bytes = checkedAdd(
            try checkedAdd(name.len, arguments_json.len),
            64,
        ) catch return boundedToolOutcome(tool_ctx.allocator, BUDGET_EXHAUSTED_MARKER);
        var reservation = self.controller.beginOperation(
            kind,
            request_bytes,
        ) catch return boundedToolOutcome(
            tool_ctx.allocator,
            BUDGET_EXHAUSTED_MARKER,
        );
        var outcome = self.base.dispatcher.dispatch(
            tool_ctx,
            name,
            arguments_json,
        ) catch |err| {
            reservation.release();
            return err;
        };
        var outcome_live = true;
        errdefer if (outcome_live) outcome.deinit(tool_ctx.allocator);
        errdefer reservation.release();
        const payload_cap = switch (kind) {
            .tool => self.controller.profile.tool_result_cap_bytes,
            .mcp => self.controller.profile.mcp_result_cap_bytes,
            .provider => unreachable,
        };
        // Image results mirror the Conversation projection seam: promoting a
        // picture to an artifact would hand the dialects an envelope instead of
        // an image, so it stays inline. The payload cap is charged at the vision
        // estimate (what the model actually pays); the durable budget below is
        // charged for the real bytes (what the checkpoint actually stores).
        const inline_image = outcome == .ok and outcome.ok == .@"inline" and
            (core.json.extractImageResult(outcome.ok.@"inline".bytes) != null);
        if (outcome == .ok and outcome.ok == .@"inline" and !inline_image and
            outcome.ok.rawBytes() > payload_cap)
        {
            _ = outcome.ok.promoteInline(
                tool_ctx.allocator,
                tool_ctx.artifact_root,
            ) catch |err| {
                const required = outcome.ok.rawBytes();
                if (err == error.OutOfMemory) {
                    return error.OutOfMemory;
                }
                outcome.deinit(tool_ctx.allocator);
                outcome_live = false;
                reservation.failResourceLimit(required);
                return boundedToolOutcome(tool_ctx.allocator, RESOURCE_LIMIT_MARKER);
            };
        }
        const payload_bytes: u64 = switch (outcome) {
            .ok => |*body| if (inline_image)
                core.result_projection.IMAGE_RESULT_BUDGET_BYTES
            else
                @intCast(try body.modelVisibleBytes(tool_ctx.allocator)),
            .host_failed, .host_rejected => |maybe| if (maybe) |bytes|
                @intCast(bytes.len)
            else
                0,
            .host_fatal => {
                reservation.release();
                return outcome;
            },
        };
        const durable_bytes: u64 = if (inline_image) outcome.ok.rawBytes() else payload_bytes;
        const has_image_trailer = inline_image or switch (outcome) {
            .host_failed, .host_rejected => |maybe| if (maybe) |bytes|
                core.json.extractImageResult(bytes) != null
            else
                false,
            else => false,
        };
        const durable_overhead: u64 = 32 + if (has_image_trailer) checkpoint.SINGLE_IMAGE_DELIVERY_TRAILER_BYTES else 0;
        const durable_delta = checkedAdd(durable_bytes, durable_overhead) catch
            std.math.maxInt(u64);
        reservation.settle(self.scope, payload_bytes, durable_delta) catch {
            outcome.deinit(tool_ctx.allocator);
            outcome_live = false;
            return boundedToolOutcome(tool_ctx.allocator, RESOURCE_LIMIT_MARKER);
        };
        return outcome;
    }

    /// Budgeting is a pure dispatch decorator: name-level execution metadata
    /// is delegated wholesale, so the base resolution (builtin identity,
    /// category, replay, scheduling flags) survives this layer unmodified.
    fn metadata(raw: *const anyopaque, name: []const u8) ?core.tools.ToolMeta {
        const self: *const ToolEnvironment = @ptrCast(@alignCast(raw));
        return self.base.dispatcher.metadata(name);
    }

    fn nameAt(raw: *const anyopaque, index: usize) ?[]const u8 {
        const self: *const ToolEnvironment = @ptrCast(@alignCast(raw));
        return self.base.dispatcher.nameAt(index);
    }
};

fn boundedToolOutcome(
    allocator: std.mem.Allocator,
    marker: []const u8,
) error{OutOfMemory}!core.tools.ToolDispatchOutcome {
    return .{ .host_failed = try allocator.dupe(u8, marker) };
}

pub const BudgetedProvider = struct {
    allocator: std.mem.Allocator,
    controller: *Controller,
    base: core.api_provider.Provider,
    /// `.transient` for the Provider a child agent runs on (see `DurableScope`).
    scope: DurableScope = .session,
    /// The root Run's own Provider, the one its compactions run through
    /// (issue #430): admitted with `Controller.beginRootProviderOperation`.
    /// A child agent's Provider and the explicit idle compact keep the plain
    /// admission.
    run_root: bool = false,

    pub fn provider(self: *BudgetedProvider) core.api_provider.Provider {
        return .{
            .ctx = self,
            .host_capabilities = self.base.host_capabilities,
            .modelFn = model,
            .sendStreamFn = sendStream,
            .sendStreamRetryFn = sendStreamRetry,
            .sendFn = send,
            .cancelFn = cancel,
            .maxTokensFn = maxTokens,
            // The model's real window, output limit and learned-wall identity
            // pass through (issue #430): the shared loop compacts a Run at its
            // usual thresholds and recovers from the provider's own
            // context-window rejection. Budgeting decorates requests; it does
            // not redefine the model.
            .maxInputTokensFn = maxInputTokens,
            .maxTokensForFn = maxTokensFor,
            .maxInputTokensForFn = maxInputTokensFor,
            .outputReserveForFn = outputReserveFor,
            .lastContextWindowNumbersFn = lastContextWindowNumbers,
            .endpointIdFn = endpointId,
            .waitRegistryFn = waitRegistry,
            .bodyWaitEnabledFn = bodyWaitEnabled,
            .reasoningEffortFn = reasoningEffort,
            .supportsFn = supports,
        };
    }

    fn model(raw: *anyopaque) []const u8 {
        return cast(raw).base.model();
    }

    fn sendStream(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        abort: ?*const core.util_abort.AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?core.json.ToolChoice,
        user_query: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        const self = cast(raw);
        var reservation = try self.beginProvider(
            messages,
            system,
            tools,
            tool_choice,
            model_override,
        );
        const base_stream = self.base.sendStream(
            messages,
            system,
            tools,
            abort,
            model_override,
            tool_choice,
            user_query,
        ) catch |err| {
            reservation.release();
            return err;
        };
        return self.wrapStream(base_stream, reservation);
    }

    fn sendStreamRetry(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        abort: ?*const core.util_abort.AbortSignal,
        model_override: ?[]const u8,
        tool_choice: ?core.json.ToolChoice,
        max_retries: u32,
        retry_base_ms: u64,
        reporter: ?core.api_provider.RetryReporter,
        user_query: []const u8,
    ) anyerror!core.api_provider.StreamHandle {
        const self = cast(raw);
        var reservation = try self.beginProvider(
            messages,
            system,
            tools,
            tool_choice,
            model_override,
        );
        const base_stream = self.base.sendStreamRetry(
            messages,
            system,
            tools,
            abort,
            model_override,
            tool_choice,
            max_retries,
            retry_base_ms,
            reporter,
            user_query,
        ) catch |err| {
            reservation.release();
            return err;
        };
        return self.wrapStream(base_stream, reservation);
    }

    fn send(
        raw: *anyopaque,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        model_override: ?[]const u8,
    ) anyerror!core.api_provider.ApiResponse {
        const self = cast(raw);
        var reservation = try self.beginProvider(
            messages,
            system,
            tools,
            null,
            model_override,
        );
        const response = self.base.sendWithModel(
            messages,
            system,
            tools,
            model_override,
        ) catch |err| {
            reservation.release();
            return err;
        };
        const measured = measureApiResponse(response) catch {
            deinitApiResponse(self.allocator, response);
            reservation.failResourceLimit(std.math.maxInt(u64));
            return error.CheckpointPayloadTooLarge;
        };
        reservation.settle(self.scope, measured.payload, measured.durable) catch {
            deinitApiResponse(self.allocator, response);
            return error.CheckpointPayloadTooLarge;
        };
        return response;
    }

    fn beginProvider(
        self: *BudgetedProvider,
        messages: []const core.types.ApiMessage,
        system: ?[]const u8,
        tools: ?[]const core.json.ToolDefinition,
        tool_choice: ?core.json.ToolChoice,
        model_override: ?[]const u8,
    ) anyerror!Reservation {
        // 路由能否原生收图决定图片工具结果在 wire 上是 base64 还是占位符(见
        // request.zig 的序列化);按请求真会命名的模型判定(model_override 优先),
        // 与旁边的 max_tokens 同一派生规则。
        const request_bytes = try canonicalRequestBytes(
            self.allocator,
            model_override orelse self.base.model(),
            // Resolved through the same override as the model beside it: a
            // reservation sized from the parent's output cap is not the
            // request the child will send.
            self.base.maxTokensFor(model_override),
            messages,
            system,
            tools,
            tool_choice,
            self.base.supportsForModel(.image_input, model_override),
        );
        if (!self.run_root)
            return self.controller.beginOperation(.provider, request_bytes) catch
                return error.CheckpointBudgetExhausted;
        return self.controller.beginRootProviderOperation(request_bytes) catch |err| switch (err) {
            // Pre-network deferral: the loop compacts and re-issues the turn.
            error.CapacityDeferred => return error.DurableCapacityExceeded,
            else => return error.CheckpointBudgetExhausted,
        };
    }

    fn wrapStream(
        self: *BudgetedProvider,
        base_stream: core.api_provider.StreamHandle,
        reservation: Reservation,
    ) error{OutOfMemory}!core.api_provider.StreamHandle {
        const wrapper = self.allocator.create(StreamWrapper) catch {
            base_stream.deinit();
            var owned_reservation = reservation;
            owned_reservation.release();
            return error.OutOfMemory;
        };
        wrapper.* = .{
            .allocator = self.allocator,
            .controller = self.controller,
            .base = base_stream,
            .reservation = reservation,
            .scope = self.scope,
        };
        return wrapper.handle();
    }

    fn cancel(raw: *anyopaque, signal: *const core.util_abort.AbortSignal) void {
        cast(raw).base.cancel(signal);
    }

    fn maxTokens(raw: *anyopaque) u32 {
        return cast(raw).base.maxTokens();
    }

    fn maxInputTokens(raw: *anyopaque) u32 {
        return cast(raw).base.maxInputTokens();
    }

    fn maxTokensFor(raw: *anyopaque, name: []const u8) u32 {
        return cast(raw).base.maxTokensFor(name);
    }

    fn maxInputTokensFor(raw: *anyopaque, name: []const u8) u32 {
        return cast(raw).base.maxInputTokensFor(name);
    }

    fn outputReserveFor(raw: *anyopaque, name: []const u8) u32 {
        return cast(raw).base.outputReserveFor(name);
    }

    fn lastContextWindowNumbers(raw: *anyopaque) core.api_error_class.ContextWindowNumbers {
        return cast(raw).base.lastContextWindowNumbers();
    }

    fn endpointId(raw: *anyopaque) []const u8 {
        return cast(raw).base.endpointId();
    }

    fn waitRegistry(raw: *anyopaque) ?*core.api_provider.RequestAbortRegistry {
        return cast(raw).base.waitRegistry();
    }

    fn bodyWaitEnabled(raw: *anyopaque) bool {
        return cast(raw).base.bodyWaitEnabled();
    }

    fn reasoningEffort(raw: *anyopaque) ?core.types.ReasoningEffort {
        return cast(raw).base.reasoningEffort();
    }

    fn supports(raw: *anyopaque, capability: core.api_provider.Capability) bool {
        return cast(raw).base.supports(capability);
    }

    fn cast(raw: *anyopaque) *BudgetedProvider {
        return @ptrCast(@alignCast(raw));
    }
};

/// Streams the Provider response through to the shared agent loop while it is
/// still arriving, measuring as it goes (issue #34).
///
/// This used to buffer the complete response first and release it only once
/// the whole thing was known to fit, so no consumer could see a first content
/// event until the Provider had finished — the E9 behavioral debt. The
/// candidate-response boundary replaces that compensation: an oversized
/// response stops the stream *and* marks the controller outcome, and the
/// observer below refuses the candidate before the agent loop can commit any
/// of it to Conversation. Checkpointability is preserved by the veto rather
/// than by withholding bytes.
const StreamWrapper = struct {
    allocator: std.mem.Allocator,
    controller: *Controller,
    base: core.api_provider.StreamHandle,
    reservation: Reservation,
    scope: DurableScope,
    payload_bytes: u64 = 0,
    durable_delta_bytes: u64 = 0,
    /// The reservation has been settled or released; `deinit` must not do it
    /// again.
    settled: bool = false,

    fn handle(self: *StreamWrapper) core.api_provider.StreamHandle {
        return .{
            .ctx = self,
            // The serialization decision belongs to the base stream; pass it through untouched.
            .image_placeholder_ids = self.base.image_placeholder_ids,
            .signed_thinking_sent = self.base.signed_thinking_sent,
            .nextFn = next,
            .deinitFn = deinit,
            .stopReasonFn = stopReason,
            .requestIdFn = requestId,
            .toolCallStartedFn = toolCallStarted,
        };
    }

    fn toolCallStarted(raw: *anyopaque) bool {
        return cast(raw).base.toolCallStarted();
    }

    fn next(raw: *anyopaque) anyerror!?core.api_stream.StreamEvent {
        const self = cast(raw);
        // An outcome already recorded — by this stream or by an earlier
        // operation in the same Run — means nothing further may be admitted.
        if (self.settled or self.controller.outcome() != .none) {
            self.finish(.release);
            return null;
        }
        const maybe_event = self.base.next() catch |err| {
            self.finish(.release);
            return err;
        };
        const event = maybe_event orelse {
            self.finish(.settle);
            return null;
        };
        const measured = measureStreamEvent(event) catch {
            deinitStreamEvent(self.allocator, event);
            self.failResourceLimit(std.math.maxInt(u64));
            return null;
        };
        const next_payload = checkedAdd(self.payload_bytes, measured.payload) catch {
            deinitStreamEvent(self.allocator, event);
            self.failResourceLimit(std.math.maxInt(u64));
            return null;
        };
        const next_durable = checkedAdd(self.durable_delta_bytes, measured.durable) catch {
            deinitStreamEvent(self.allocator, event);
            self.failResourceLimit(std.math.maxInt(u64));
            return null;
        };
        if (next_payload > self.reservation.payloadCap()) {
            deinitStreamEvent(self.allocator, event);
            self.failResourceLimit(next_payload);
            return null;
        }
        self.payload_bytes = next_payload;
        self.durable_delta_bytes = next_durable;
        return event;
    }

    const Finish = enum { settle, release };

    fn finish(self: *StreamWrapper, mode: Finish) void {
        if (self.settled) return;
        self.settled = true;
        switch (mode) {
            .settle => self.reservation.settle(
                self.scope,
                self.payload_bytes,
                self.durable_delta_bytes,
            ) catch {},
            .release => self.reservation.release(),
        }
    }

    /// Record the overrun and stop the stream. The prefix already delivered is
    /// withdrawn by the candidate observer, which refuses to admit a candidate
    /// while an outcome stands.
    fn failResourceLimit(self: *StreamWrapper, required: u64) void {
        if (self.settled) return;
        self.settled = true;
        self.reservation.failResourceLimit(required);
    }

    fn deinit(raw: *anyopaque) void {
        const self = cast(raw);
        self.base.deinit();
        // A stream torn down before its end — an abort, or a candidate the
        // loop stopped consuming — releases rather than settles: those bytes
        // never become durable state.
        self.finish(.release);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn stopReason(raw: *anyopaque) core.api_stream.StopReason {
        const self = cast(raw);
        return if (self.controller.outcome() == .none)
            self.base.stopReason()
        else
            .end_turn;
    }

    fn requestId(raw: *anyopaque) core.util_log.RequestId {
        return cast(raw).base.requestId();
    }

    fn cast(raw: *anyopaque) *StreamWrapper {
        return @ptrCast(@alignCast(raw));
    }
};

/// The durable-admission side of the candidate-response boundary.
///
/// Deliberately tiny: all the accounting already happens in the Controller and
/// the stream wrapper, so this only has to answer the one question the shared
/// loop asks — may this candidate become Conversation state? It says no
/// exactly when an outcome stands, which is the same condition that makes the
/// Run terminal, so a rejected candidate can never be a false negative that
/// silently drops a response the Session could have kept.
pub const RunAdmission = struct {
    controller: *Controller,

    pub fn observer(self: *RunAdmission) core.response_candidate.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = core.response_candidate.Observer.VTable{
        .begin = beginFn,
        .observe = observeFn,
        .admit = admitFn,
        .settle = settleFn,
    };

    fn beginFn(_: *anyopaque, _: core.response_candidate.CandidateId) void {}

    fn observeFn(
        raw: *anyopaque,
        _: core.response_candidate.CandidateId,
        _: core.response_candidate.Increment,
    ) core.response_candidate.Admission {
        return admission(cast(raw));
    }

    fn admitFn(
        raw: *anyopaque,
        _: core.response_candidate.CandidateId,
    ) core.response_candidate.Admission {
        return admission(cast(raw));
    }

    fn settleFn(
        _: *anyopaque,
        _: core.response_candidate.CandidateId,
        _: core.response_candidate.Settlement,
    ) void {}

    fn admission(self: *RunAdmission) core.response_candidate.Admission {
        return if (self.controller.outcome() == .none) .accept else .reject;
    }

    fn cast(raw: *anyopaque) *RunAdmission {
        return @ptrCast(@alignCast(raw));
    }
};

/// Exact checkpoint size of the Session as it would be exported with the given
/// Conversation in place of the live one. Owned by the facade, which alone
/// knows the other checkpoint sections; null when the state cannot be encoded
/// within the profile's checkpoint limits.
pub const CheckpointMeasurer = struct {
    ctx: *anyopaque,
    measureFn: *const fn (
        ctx: *anyopaque,
        conversation: *const core.conversation.Conversation,
    ) ?u64,

    pub fn measure(
        self: CheckpointMeasurer,
        conversation: *const core.conversation.Conversation,
    ) ?u64 {
        return self.measureFn(self.ctx, conversation);
    }
};

/// The durable-budget side of Run compaction (issue #430): the
/// `core.compaction_control.Control` a root Run installs beside its budgeted
/// Provider and `RunAdmission`. All state lives in the Controller under its
/// mutex; this adapter only adds the checkpoint measurement.
pub const RunCompaction = struct {
    controller: *Controller,
    measurer: CheckpointMeasurer,

    pub fn control(self: *RunCompaction) core.compaction_control.Control {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable = core.compaction_control.Control.VTable{
        .wantsCompaction = wantsFn,
        .begin = beginFn,
        .allowCommit = allowFn,
        .settle = settleFn,
        .abandonDeferred = abandonFn,
    };

    fn wantsFn(raw: *anyopaque) bool {
        return cast(raw).controller.wantsCapacityCompaction();
    }

    fn abandonFn(raw: *anyopaque) void {
        cast(raw).controller.abandonDeferredCapacity();
    }

    fn beginFn(raw: *anyopaque, trigger: core.compaction_control.Trigger) void {
        cast(raw).controller.beginCompaction(trigger);
    }

    fn allowFn(
        raw: *anyopaque,
        replacement: *const core.conversation.Conversation,
    ) bool {
        const self = cast(raw);
        const usage = self.measurer.measure(replacement) orelse {
            self.controller.failReplacementBudget(self.controller.profile.hard_bytes +| 1);
            return false;
        };
        return self.controller.allowCompactionCommit(usage);
    }

    fn settleFn(
        raw: *anyopaque,
        trigger: core.compaction_control.Trigger,
        settlement: core.compaction_control.Settlement,
    ) void {
        const self = cast(raw);
        switch (settlement) {
            // The guard measured this replacement before it was committed, so
            // it encodes; if it no longer does, keep the larger running
            // estimate rather than invent a smaller one.
            .committed => |live| self.controller.settleCompaction(
                trigger,
                true,
                self.measurer.measure(live),
            ),
            .not_committed => self.controller.settleCompaction(trigger, true, null),
            .nothing_to_compact => self.controller.settleCompaction(trigger, false, null),
        }
    }

    fn cast(raw: *anyopaque) *RunCompaction {
        return @ptrCast(@alignCast(raw));
    }
};

const MeasuredPayload = struct { payload: u64, durable: u64 };

fn measureStreamEvent(event: core.api_stream.StreamEvent) Error!MeasuredPayload {
    return switch (event) {
        .text, .thinking => |bytes| .{
            .payload = @intCast(bytes.len),
            .durable = try checkedAdd(bytes.len, 14),
        },
        .tool_use_start => |tool| blk: {
            var payload = try checkedAdd(tool.id.len, tool.name.len);
            payload = try checkedAdd(payload, tool.input_json.len);
            // The provider result stores id/name/input once. A later paired
            // tool_result stores the id again, so reserve that future envelope
            // here while the identifier is available.
            var durable = try checkedAdd(payload, 30);
            durable = try checkedAdd(durable, tool.id.len + 18);
            break :blk .{ .payload = payload, .durable = durable };
        },
        .web_search_result => |result| .{
            .payload = try checkedAdd(result.ui_text.len, result.content_json.len),
            .durable = try checkedAdd(result.ui_text.len, 14),
        },
        .web_search_query => |query| .{
            .payload = @intCast(query.len),
            .durable = 0,
        },
        // Provider-private continuation state: it crosses the wire in both
        // directions and is persisted verbatim in the assistant record, so it
        // is charged like any other stored payload (envelope covers the
        // transcript block's type/model framing).
        .reasoning_item => |bytes| .{
            .payload = @intCast(bytes.len),
            .durable = try checkedAdd(bytes.len, 32),
        },
        .usage, .done => .{ .payload = 0, .durable = 0 },
    };
}

fn measureApiResponse(response: core.api_provider.ApiResponse) Error!MeasuredPayload {
    var payload: u64 = @intCast(response.content.len);
    var durable = try checkedAdd(response.content.len, 14);
    for (response.tool_calls) |tool| {
        payload = try checkedAdd(payload, tool.id.len);
        payload = try checkedAdd(payload, tool.name.len);
        payload = try checkedAdd(payload, tool.input.len);
        var tool_durable = try checkedAdd(tool.id.len, tool.name.len);
        tool_durable = try checkedAdd(tool_durable, tool.input.len);
        tool_durable = try checkedAdd(tool_durable, 30);
        tool_durable = try checkedAdd(tool_durable, try checkedAdd(tool.id.len, 18));
        durable = try checkedAdd(durable, tool_durable);
    }
    return .{ .payload = payload, .durable = durable };
}

fn deinitApiResponse(
    response_allocator: std.mem.Allocator,
    response: core.api_provider.ApiResponse,
) void {
    if (response.content.len != 0)
        response_allocator.free(@constCast(response.content));
    for (response.tool_calls) |tc| {
        if (tc.id.len != 0) response_allocator.free(@constCast(tc.id));
        if (tc.name.len != 0) response_allocator.free(@constCast(tc.name));
        if (tc.input.len != 0) response_allocator.free(@constCast(tc.input));
    }
    if (response.tool_calls.len != 0)
        response_allocator.free(@constCast(response.tool_calls));
}

fn deinitStreamEvent(
    allocator: std.mem.Allocator,
    event: core.api_stream.StreamEvent,
) void {
    switch (event) {
        .text, .thinking => |bytes| allocator.free(bytes),
        .tool_use_start => |tool| {
            allocator.free(tool.id);
            allocator.free(tool.name);
            allocator.free(tool.input_json);
        },
        .web_search_result => |result| {
            allocator.free(result.ui_text);
            allocator.free(result.content_json);
        },
        .web_search_query => |query| allocator.free(query),
        .reasoning_item => |bytes| allocator.free(bytes),
        .usage, .done => {},
    }
}

fn canonicalRequestBytes(
    allocator: std.mem.Allocator,
    model: []const u8,
    max_tokens: u32,
    messages: []const core.types.ApiMessage,
    system: ?[]const u8,
    tools: ?[]const core.json.ToolDefinition,
    tool_choice: ?core.json.ToolChoice,
    images_native: bool,
) anyerror!u64 {
    // 图像经估算投影序列化(占位替换):canonical 测量统一走 Anthropic 序列化器,
    // 非 claude vision 模型带图会因守门报错 → 预算 admission 拒绝一个 provider 本会
    // 接受的请求。真实载荷字节(base64 data + MIME + 每图 ~64B wire 信封)在投影后
    // 加回,保持"每请求 wire 字节"的测量语义与无图请求的既有口径一致。
    // 图片工具结果只在路由原生收图时加回:纯文本路由的真实序列化器发的是短占位符
    // (request.zig),投影后的占位已计入 encoded;若仍按 base64 长度加回,四张接近
    // 16 MiB 图片允量的结果会让纯文本路由误报 checkpoint_budget_exhausted,且这些
    // 结果不可裁剪、后续每轮重复拒绝。首类 .image 块一律加回:不收图的路由在真实
    // 序列化时直接报错,估算偏保守无害。
    const projection = try core.agent_loop.projectPayloadsForEstimation(allocator, messages);
    defer if (projection) |p| p.deinit(allocator);
    const effective: []const core.types.ApiMessage = if (projection) |p| p.messages else messages;
    const encoded = try core.json.serializeMessagesRequest(.{
        .model = model,
        .max_tokens = max_tokens,
        .messages = effective,
        .system = system,
        .stream = true,
        .tools = tools,
        .tool_choice = tool_choice,
        .signed_thinking = .measured_in_full,
    }, allocator);
    defer allocator.free(encoded);
    var payload_bytes: u64 = 0;
    for (messages) |m| for (m.content) |c| switch (c) {
        .image => |img| payload_bytes +|= @as(u64, img.data.len) +| img.media_type.len +| 64,
        .tool_result => |tr| if (images_native and core.json.extractImageResult(tr.content) != null) {
            payload_bytes +|= @as(u64, tr.content.len);
        },
        else => {},
    };
    return @as(u64, @intCast(encoded.len)) +| payload_bytes;
}

fn checkedAdd(left: anytype, right: anytype) Error!u64 {
    return std.math.add(u64, @intCast(left), @intCast(right)) catch
        return error.ResourceLimit;
}

test "run admission refuses a candidate exactly when an outcome stands" {
    // The observer is the only thing standing between an oversized Provider
    // response and Conversation now that the stream is no longer withheld, so
    // the condition it decides on is worth pinning: it must accept while the
    // Run is healthy and refuse the moment the controller has recorded any
    // outcome — never the reverse, which would drop a response the Session
    // could have kept.
    var controller = Controller.init(std.testing.allocator, .{}, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 0,
        .minimum_required_bytes = 0,
    });
    var admission = RunAdmission{ .controller = &controller };
    var recorder = core.response_candidate.Recorder{ .allocator = std.testing.allocator };
    defer recorder.deinit();
    const observer = admission.observer();
    const candidate = core.response_candidate.CandidateId{ .turn = 1, .attempt = 0 };

    observer.begin(candidate);
    try std.testing.expectEqual(
        core.response_candidate.Admission.accept,
        observer.observe(candidate, .{ .text = "early" }),
    );
    try std.testing.expectEqual(
        core.response_candidate.Admission.accept,
        observer.admit(candidate),
    );

    // What the stream wrapper does when a response outgrows its cap.
    controller.markResourceLimit(4096);
    try std.testing.expectEqual(
        core.response_candidate.Admission.reject,
        observer.observe(candidate, .{ .text = "tail" }),
    );
    try std.testing.expectEqual(
        core.response_candidate.Admission.reject,
        observer.admit(candidate),
    );
    // Settling is the loop's business; the observer must not object to any
    // disposition it is told about.
    observer.settle(candidate, .{ .discarded = .rejected });
}

test "pre-admission budget rejection consumes no operation state" {
    const profile = Profile{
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
    const accepted = try preflight(profile, 1000, &.{"small"});
    try std.testing.expect(accepted.projected_usage_bytes > 1000);
    try std.testing.expectError(
        error.BudgetRequired,
        preflight(profile, 3500, &.{"cannot fit"}),
    );
}

test "Skill root budget reserves exact invocation then reconciles admitted expansion" {
    const profile = Profile{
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
    const invocation = "canonical invocation";
    const admitted = try preflight(profile, 1000, &.{invocation});
    try std.testing.expectEqual(
        @as(u64, 1000) + try checkpoint.encodedTextMessageBytes(invocation),
        admitted.projected_usage_bytes,
    );
    try std.testing.expect(admitted.input_delta_bytes < profile.input_cap_bytes);
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    try controller.reconcileGeneratedRootPrompts(&.{ invocation, "rendered body" });
    try std.testing.expectEqual(Outcome.none, controller.outcome());

    const tight = try preflight(profile, 3000, &.{invocation});
    var tight_controller = Controller.init(std.testing.allocator, profile, tight);
    var expansion: [800]u8 = undefined;
    @memset(&expansion, 'x');
    try std.testing.expectError(
        error.BudgetExhausted,
        tight_controller.reconcileGeneratedRootPrompts(&.{ invocation, &expansion }),
    );
    try std.testing.expectEqual(Outcome.budget_exhausted, tight_controller.outcome());
}

test "durable payload caps cannot exceed checkpoint string encoding capacity" {
    const twenty_mib = 20 * 1024 * 1024;
    var profile = Profile{
        .hard_bytes = 64 * 1024 * 1024,
        .soft_bytes = 48 * 1024 * 1024,
        .tool_result_cap_bytes = twenty_mib,
    };
    try std.testing.expectEqual(
        @as(u64, checkpoint.DEFAULT_MAX_STRING_BYTES),
        profile.checkpointLimits().max_string_bytes,
    );
    try std.testing.expectError(error.InvalidProfile, profile.validate());

    // Provider requests are transient wire payloads, not one durable
    // Conversation string, so a larger request cap does not violate the codec
    // invariant.
    profile.tool_result_cap_bytes = DEFAULT_TOOL_RESULT_CAP_BYTES;
    profile.provider_request_cap_bytes = twenty_mib;
    try profile.validate();
}

test "checkpoint limits are intersected with the Session durable profile" {
    const profile = Profile{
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
    const bounded = try profile.boundCheckpointLimits(.{
        .hard_bytes = 1024 * 1024,
        .chunk_bytes = 73,
        .max_section_bytes = 512 * 1024,
        .max_string_bytes = 256 * 1024,
        .max_messages = 321,
        .max_blocks_per_message = 17,
    });
    try std.testing.expectEqual(profile.hard_bytes, bounded.hard_bytes);
    try std.testing.expectEqual(profile.hard_bytes, bounded.max_section_bytes);
    try std.testing.expectEqual(profile.hard_bytes, bounded.max_string_bytes);
    try std.testing.expectEqual(@as(usize, 73), bounded.chunk_bytes);
    try std.testing.expectEqual(@as(u64, 321), bounded.max_messages);
    try std.testing.expectEqual(@as(u64, 17), bounded.max_blocks_per_message);
}

test "settle beyond its own reservation cannot consume a live sibling reservation" {
    const profile = Profile{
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
    const admitted = try preflight(profile, 1000, &.{"run"});
    // Reference: alone, a durable delta that fills the hard budget exactly settles.
    var alone = Controller.init(std.testing.allocator, profile, admitted);
    var solo = try alone.beginOperation(.tool, 32);
    const room = profile.hard_bytes - profile.terminal_reserve_bytes - alone.estimated_usage_bytes - profile.audit_reserve_bytes;
    try solo.settleSuccess(10, room);
    try std.testing.expectEqual(Outcome.none, alone.outcome());

    // With a sibling reservation live, the same delta would eat the sibling's
    // share: it must be refused at settle time, and the sibling keeps its space.
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    var first = try controller.beginOperation(.tool, 32);
    var second = try controller.beginOperation(.tool, 32);
    const sibling_reserved = controller.reserved_bytes / 2;
    try std.testing.expectError(error.ResourceLimit, first.settleSuccess(10, room));
    try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
    try std.testing.expectEqual(sibling_reserved, controller.reserved_bytes);
    // The reported requirement is what would have to fit under hard_bytes:
    // committed usage + the sibling share that caused the refusal + terminal reserve.
    try std.testing.expectEqual(profile.hard_bytes + sibling_reserved, controller.requiredBytes());
    second.release();
    try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);

    // No sibling, but the delta lands between hard - terminal and hard: refused,
    // and the report includes the terminal reserve so it exceeds hard_bytes.
    var terminal_case = Controller.init(std.testing.allocator, profile, admitted);
    var only = try terminal_case.beginOperation(.tool, 32);
    try std.testing.expectError(error.ResourceLimit, only.settleSuccess(10, room + 64));
    try std.testing.expectEqual(profile.hard_bytes + 64, terminal_case.requiredBytes());
}

test "a submitted input is admitted only if the next provider operation still fits after it (#270)" {
    const profile = Profile{
        .hard_bytes = 4096,
        .soft_bytes = 3072,
        .input_cap_bytes = 2048,
        .provider_request_cap_bytes = 1024,
        .provider_result_cap_bytes = 512,
        .tool_result_cap_bytes = 256,
        .mcp_result_cap_bytes = 256,
        .audit_reserve_bytes = 64,
        .terminal_reserve_bytes = 128,
    };
    const admitted = try preflight(profile, 1000, &.{"run"});
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    // Fits the input cap and the durable bytes plus a result turn, but not a
    // request of the configured cap on top: refused, and the Run is untouched.
    try std.testing.expectError(error.BudgetRequired, controller.reserveSubmittedInput(&([_]u8{'x'} ** 1486)));
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
    // An input that leaves that room is reserved, and after adoption a
    // maximal provider request is still admitted.
    const reserved = try controller.reserveSubmittedInput(&([_]u8{'y'} ** 1000));
    controller.commitSubmittedInput(reserved);
    var request = try controller.beginOperation(.provider, profile.provider_request_cap_bytes);
    request.release();
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    // Releasing an unadopted input gives its bytes and its input-cap share back.
    const pending = try controller.reserveSubmittedInput("z");
    controller.releaseSubmittedInput(pending);
    try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
    try std.testing.expectEqual(reserved, controller.submitted_input_delta_bytes);
}

test "operation reservations are atomic and preserve terminal space" {
    const profile = Profile{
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
    const admitted = try preflight(profile, 1000, &.{"run"});
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    var reservation = try controller.beginOperation(.tool, 32);
    try reservation.settleSuccess(10, 42);
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    try std.testing.expectEqual(@as(u64, 1), controller.tool_operations);

    var overflow = try controller.beginOperation(.mcp, 32);
    overflow.failResourceLimit(300);
    try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
    try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
}

const TestProvider = struct {
    allocator: std.mem.Allocator,
    calls: u32 = 0,
    payload_bytes: usize = 0,
    stream_event_kind: TestStream.EventKind = .text,
    stream: TestStream = undefined,

    fn provider(self: *TestProvider) core.api_provider.Provider {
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
        return "budget-test";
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
        const self: *TestProvider = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.stream = .{
            .allocator = self.allocator,
            .payload_bytes = self.payload_bytes,
            .request_id = core.util_log.genRequestId(),
            .event_kind = self.stream_event_kind,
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
        raw: *anyopaque,
        _: []const core.types.ApiMessage,
        _: ?[]const u8,
        _: ?[]const core.json.ToolDefinition,
        _: ?[]const u8,
    ) anyerror!core.api_provider.ApiResponse {
        const self: *TestProvider = @ptrCast(@alignCast(raw));
        self.calls += 1;
        return .{ .content = try self.allocator.alloc(u8, self.payload_bytes) };
    }

    fn maxTokens(_: *anyopaque) u32 {
        return 1024;
    }

    fn maxInputTokens(_: *anyopaque) u32 {
        return 4096;
    }

    fn reasoningEffort(_: *anyopaque) ?core.types.ReasoningEffort {
        return null;
    }

    fn supports(_: *anyopaque, _: core.api_provider.Capability) bool {
        return false;
    }
};

const TestStream = struct {
    const EventKind = enum { text, thinking };

    allocator: std.mem.Allocator,
    payload_bytes: usize,
    request_id: core.util_log.RequestId,
    event_kind: EventKind = .text,
    emitted: bool = false,

    fn handle(self: *TestStream) core.api_provider.StreamHandle {
        return .{
            .ctx = self,
            .nextFn = next,
            .deinitFn = deinit,
            .stopReasonFn = stopReason,
            .requestIdFn = requestId,
        };
    }

    fn next(raw: *anyopaque) anyerror!?core.api_stream.StreamEvent {
        const self: *TestStream = @ptrCast(@alignCast(raw));
        if (self.emitted) return null;
        self.emitted = true;
        const bytes = try self.allocator.alloc(u8, self.payload_bytes);
        @memset(bytes, 'x');
        return switch (self.event_kind) {
            .text => .{ .text = bytes },
            .thinking => .{ .thinking = bytes },
        };
    }

    fn deinit(_: *anyopaque) void {}

    fn stopReason(_: *anyopaque) core.api_stream.StopReason {
        return .end_turn;
    }

    fn requestId(raw: *anyopaque) core.util_log.RequestId {
        const self: *TestStream = @ptrCast(@alignCast(raw));
        return self.request_id;
    }
};

const TestDispatcher = struct {
    calls: u32 = 0,
    payload_bytes: usize,

    fn dispatcher(self: *TestDispatcher) core.tools.ToolDispatcher {
        return .{
            .ctx = self,
            .dispatchFn = dispatch,
            .metadataFn = metadata,
            .nameAtFn = noName,
        };
    }

    fn dispatch(
        raw: *const anyopaque,
        tool_ctx: *const core.tool_context.ToolContext,
        _: []const u8,
        _: []const u8,
    ) anyerror!core.tools.ToolDispatchOutcome {
        const self: *TestDispatcher = @ptrCast(@alignCast(@constCast(raw)));
        self.calls += 1;
        const bytes = try tool_ctx.allocator.alloc(u8, self.payload_bytes);
        @memset(bytes, 't');
        return .{ .ok = core.tools.ToolResultBody.initInline(bytes) };
    }

    fn metadata(_: *const anyopaque, name: []const u8) ?core.tools.ToolMeta {
        if (std.mem.eql(u8, name, "Read")) return .{
            .kind = .builtin,
            .category = .read,
            .replay = .read_only,
            .prefetch_safe = true,
        };
        return null;
    }

    fn noName(_: *const anyopaque, _: usize) ?[]const u8 {
        return null;
    }
};

fn smallTestProfile() Profile {
    return .{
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
}

test "Provider reservation failure performs zero external calls" {
    const profile = smallTestProfile();
    const admitted = try preflight(profile, 3300, &.{"x"});
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    var base = TestProvider{ .allocator = std.testing.allocator };
    var decorated = BudgetedProvider{
        .allocator = std.testing.allocator,
        .controller = &controller,
        .base = base.provider(),
    };
    try std.testing.expectError(
        error.CheckpointBudgetExhausted,
        decorated.provider().sendStream(&.{}, null, null, null, null, null, ""),
    );
    try std.testing.expectEqual(@as(u32, 0), base.calls);
    try std.testing.expectEqual(Outcome.budget_exhausted, controller.outcome());
}

test "oversized Provider stream is never released to the agent loop" {
    var profile = smallTestProfile();
    profile.provider_result_cap_bytes = 64;
    const admitted = try preflight(profile, 1000, &.{"x"});
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    var base = TestProvider{
        .allocator = std.testing.allocator,
        .payload_bytes = 65,
    };
    var decorated = BudgetedProvider{
        .allocator = std.testing.allocator,
        .controller = &controller,
        .base = base.provider(),
    };
    var stream = try decorated.provider().sendStream(
        &.{},
        null,
        null,
        null,
        null,
        null,
        "",
    );
    defer stream.deinit();
    try std.testing.expectEqual(@as(?core.api_stream.StreamEvent, null), try stream.next());
    try std.testing.expectEqual(@as(u32, 1), base.calls);
    try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
}

test "thinking stream is charged as durable payload and freed when over limit" {
    var profile = smallTestProfile();
    profile.provider_result_cap_bytes = 64;
    const admitted = try preflight(profile, 1000, &.{"x"});
    var controller = Controller.init(std.testing.allocator, profile, admitted);
    var base = TestProvider{
        .allocator = std.testing.allocator,
        .payload_bytes = 65,
        .stream_event_kind = .thinking,
    };
    var decorated = BudgetedProvider{
        .allocator = std.testing.allocator,
        .controller = &controller,
        .base = base.provider(),
    };
    var stream = try decorated.provider().sendStream(
        &.{},
        null,
        null,
        null,
        null,
        null,
        "",
    );
    defer stream.deinit();
    try std.testing.expectEqual(@as(?core.api_stream.StreamEvent, null), try stream.next());
    try std.testing.expectEqual(@as(u32, 1), base.calls);
    try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
}

test "Tool reservation failure skips dispatch and oversized payload is replaced" {
    const profile = smallTestProfile();
    var denied_controller = Controller.init(std.testing.allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 3800,
        .minimum_required_bytes = 3800,
    });
    var denied_base = TestDispatcher{ .payload_bytes = 1 };
    var denied_tools = ToolEnvironment{
        .controller = &denied_controller,
        .base = .{
            .definitions = &.{},
            .dispatcher = denied_base.dispatcher(),
        },
    };
    const decorated_dispatcher = denied_tools.surface().dispatcher;
    try std.testing.expect(decorated_dispatcher.prefetchSafe("Read"));
    try std.testing.expect(decorated_dispatcher.isBuiltin("Read"));
    try std.testing.expect(!decorated_dispatcher.isHostSync("Read"));
    try std.testing.expectEqual(core.tool_context.ToolCategory.read, decorated_dispatcher.category("Read").?);
    try std.testing.expectEqual(core.tools.ReplayDeclaration.read_only, decorated_dispatcher.replayDeclaration("Read"));
    try std.testing.expect(!decorated_dispatcher.isBuiltin("unknown"));
    try std.testing.expect(decorated_dispatcher.category("unknown") == null);
    const tool_ctx = core.tool_context.ToolContext{
        .allocator = std.testing.allocator,
    };
    var denied = try denied_tools.surface().dispatcher.dispatch(
        &tool_ctx,
        "Read",
        "{}",
    );
    defer denied.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), denied_base.calls);

    var limited_profile = profile;
    limited_profile.tool_result_cap_bytes = 16;
    var limited_controller = Controller.init(std.testing.allocator, limited_profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 1000,
        .minimum_required_bytes = 1000,
    });
    var limited_base = TestDispatcher{ .payload_bytes = 17 };
    var limited_tools = ToolEnvironment{
        .controller = &limited_controller,
        .base = .{
            .definitions = &.{},
            .dispatcher = limited_base.dispatcher(),
        },
    };
    var limited = try limited_tools.surface().dispatcher.dispatch(
        &tool_ctx,
        "Read",
        "{}",
    );
    defer limited.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), limited_base.calls);
    try std.testing.expectEqual(Outcome.resource_limit, limited_controller.outcome());
    try std.testing.expectEqualStrings(
        RESOURCE_LIMIT_MARKER,
        limited.host_failed.?,
    );
}

test "oversized inline Tool result is promoted before the AgentCore raw cap" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    const profile = Profile{
        .hard_bytes = 64 * 1024,
        .soft_bytes = 48 * 1024,
        .input_cap_bytes = 8 * 1024,
        .provider_request_cap_bytes = 8 * 1024,
        .provider_result_cap_bytes = 8 * 1024,
        .tool_result_cap_bytes = 4 * 1024,
        .mcp_result_cap_bytes = 4 * 1024,
        .audit_reserve_bytes = 256,
        .terminal_reserve_bytes = 256,
    };
    var controller = Controller.init(allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 256,
        .minimum_required_bytes = 256,
    });
    var base = TestDispatcher{ .payload_bytes = 16 * 1024 };
    var environment = ToolEnvironment{
        .controller = &controller,
        .base = .{ .definitions = &.{}, .dispatcher = base.dispatcher() },
    };
    const tool_ctx = core.tool_context.ToolContext{
        .allocator = allocator,
        .artifact_root = root,
    };
    var outcome = try environment.surface().dispatcher.dispatch(&tool_ctx, "HostLarge", "{}");
    defer outcome.deinit(allocator);
    try std.testing.expect(outcome == .ok);
    // Promoted = sealed (#73): the envelope is model-visible now, the blob
    // lands when the batch commits. Publish here as the loop would.
    try std.testing.expect(outcome.ok == .sealed);
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    var rendered = try outcome.ok.render(allocator);
    defer rendered.deinit(allocator);
    try std.testing.expect(std.mem.indexOf(u8, rendered.bytes, "ReadArtifact") != null);
    var promoted = outcome.ok.takeSealed().?;
    defer promoted.spool.deinit();
    const completed = try promoted.spool.publish();
    var recovered = try core.tool_result_artifact.readChunk(
        allocator,
        root,
        completed.receipt.id(),
        0,
        16 * 1024,
    );
    defer recovered.deinit();
    try std.testing.expectEqual(@as(usize, 16 * 1024), recovered.bytes.len);
}

test "artifact envelope allocation failure releases the Tool reservation" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const receipt = try core.tool_result_artifact.persist(allocator, root, "render-oom");

    const ArtifactDispatcher = struct {
        receipt: core.tool_result_artifact.Receipt,

        fn dispatch(
            raw: *const anyopaque,
            _: *const core.tool_context.ToolContext,
            _: []const u8,
            _: []const u8,
        ) anyerror!core.tools.ToolDispatchOutcome {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return .{ .ok = core.tools.ToolResultBody.fromCompletedSpool(
                .{ .receipt = self.receipt, .preview = .{} },
                .text_utf8,
            ) };
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?core.tools.ToolMeta {
            return .{
                .kind = .external,
                .category = .execute,
                .replay = .never,
                .prefetch_safe = false,
            };
        }

        fn noName(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }

        fn dispatcher(self: *const @This()) core.tools.ToolDispatcher {
            return .{
                .ctx = self,
                .dispatchFn = dispatch,
                .metadataFn = metadata,
                .nameAtFn = noName,
            };
        }
    };

    var artifact_dispatcher = ArtifactDispatcher{ .receipt = receipt };
    const profile = smallTestProfile();
    var controller = Controller.init(allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 1000,
        .minimum_required_bytes = 1000,
    });
    var environment = ToolEnvironment{
        .controller = &controller,
        .base = .{ .definitions = &.{}, .dispatcher = artifact_dispatcher.dispatcher() },
    };
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 0 });
    const tool_ctx = core.tool_context.ToolContext{
        .allocator = failing.allocator(),
        .artifact_root = root,
    };
    try std.testing.expectError(
        error.OutOfMemory,
        environment.surface().dispatcher.dispatch(&tool_ctx, "Artifact", "{}"),
    );
    try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
    try std.testing.expectEqual(Outcome.none, controller.outcome());
}

test "bounded replacement allocation failure does not double-free the settled Tool outcome" {
    const allocator = std.testing.allocator;
    var profile = smallTestProfile();
    profile.tool_result_cap_bytes = 16;
    var controller = Controller.init(allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 1000,
        .minimum_required_bytes = 1000,
    });
    var base = TestDispatcher{ .payload_bytes = 17 };
    var environment = ToolEnvironment{
        .controller = &controller,
        .base = .{ .definitions = &.{}, .dispatcher = base.dispatcher() },
    };
    // Allocation zero constructs the original inline body. Allocation one is
    // the bounded resource-limit replacement after settleSuccess rejects it.
    var failing = std.testing.FailingAllocator.init(allocator, .{ .fail_index = 1 });
    const tool_ctx = core.tool_context.ToolContext{ .allocator = failing.allocator() };
    try std.testing.expectError(
        error.OutOfMemory,
        environment.surface().dispatcher.dispatch(&tool_ctx, "TooLarge", "{}"),
    );
    try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
    try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
}

test "MCP reservation failure occurs before connector invocation" {
    const fixture = core.mcp_test_support;
    const mcp_catalog = core.mcp_catalog;
    var server = fixture.Server{};
    const binding = [_]u8{0x94} ** 32;
    const specs = [_]mcp_catalog.ServerSpec{.{
        .binding = binding,
        .namespace = "weather",
        .connector = server.connector(),
        .transport = .stdio,
        .client = .{ .name = "budget-test", .version = "1" },
    }};
    var manager = try mcp_catalog.Manager.init(
        std.testing.allocator,
        &specs,
        .{},
    );
    defer manager.deinit();
    _ = try manager.refresh();
    const snapshot = try manager.retainCurrent();
    defer snapshot.release();
    var view = try mcp_session.View.init(
        std.testing.allocator,
        snapshot,
        &.{.{
            .server_binding_identity = binding,
            .tool_name = "weather",
        }},
        .fresh,
    );
    defer view.deinit();
    var builtin = TestDispatcher{ .payload_bytes = 1 };
    var mcp_environment = try mcp_session.Environment.init(
        std.testing.allocator,
        &view,
        &.{},
        builtin.dispatcher(),
        null,
    );
    defer mcp_environment.deinit();
    const profile = smallTestProfile();
    var controller = Controller.init(std.testing.allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 3800,
        .minimum_required_bytes = 3800,
    });
    var budgeted = ToolEnvironment{
        .controller = &controller,
        .base = mcp_environment.surface(),
    };
    const tool_ctx = core.tool_context.ToolContext{
        .allocator = std.testing.allocator,
    };
    var outcome = try budgeted.surface().dispatcher.dispatch(
        &tool_ctx,
        view.entries[0].model_name,
        "{\"city\":\"Paris\"}",
    );
    defer outcome.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), server.calls);
    try std.testing.expectEqual(Outcome.budget_exhausted, controller.outcome());
}

test "oversized MCP success is promoted to the shared recoverable artifact plane" {
    const allocator = std.testing.allocator;
    const fixture = core.mcp_test_support;
    const mcp_catalog = core.mcp_catalog;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    var server = fixture.Server{ .result_padding_bytes = 16 * 1024 };
    const binding = [_]u8{0x95} ** 32;
    const specs = [_]mcp_catalog.ServerSpec{.{
        .binding = binding,
        .namespace = "weather",
        .connector = server.connector(),
        .transport = .stdio,
        .client = .{ .name = "budget-test", .version = "1" },
    }};
    var manager = try mcp_catalog.Manager.init(allocator, &specs, .{});
    defer manager.deinit();
    _ = try manager.refresh();
    const snapshot = try manager.retainCurrent();
    defer snapshot.release();
    var view = try mcp_session.View.init(
        allocator,
        snapshot,
        &.{.{
            .server_binding_identity = binding,
            .tool_name = "weather",
        }},
        .fresh,
    );
    defer view.deinit();
    var builtin = TestDispatcher{ .payload_bytes = 1 };
    var mcp_environment = try mcp_session.Environment.init(
        allocator,
        &view,
        &.{},
        builtin.dispatcher(),
        null,
    );
    defer mcp_environment.deinit();
    const profile = Profile{
        .hard_bytes = 64 * 1024,
        .soft_bytes = 48 * 1024,
        .input_cap_bytes = 8 * 1024,
        .provider_request_cap_bytes = 8 * 1024,
        .provider_result_cap_bytes = 8 * 1024,
        .tool_result_cap_bytes = 4 * 1024,
        .mcp_result_cap_bytes = 4 * 1024,
        .audit_reserve_bytes = 256,
        .terminal_reserve_bytes = 256,
    };
    var controller = Controller.init(allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 256,
        .minimum_required_bytes = 256,
    });
    var budgeted = ToolEnvironment{
        .controller = &controller,
        .base = mcp_environment.surface(),
    };
    const tool_ctx = core.tool_context.ToolContext{
        .allocator = allocator,
        .artifact_root = root,
    };
    var outcome = try budgeted.surface().dispatcher.dispatch(
        &tool_ctx,
        view.entries[0].model_name,
        "{\"city\":\"Paris\"}",
    );
    defer outcome.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 1), server.calls);
    try std.testing.expect(outcome == .ok);
    try std.testing.expect(outcome.ok == .sealed);
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    var promoted = outcome.ok.takeSealed().?;
    defer promoted.spool.deinit();
    const completed = try promoted.spool.publish();
    var recovered = try core.tool_result_artifact.readChunk(
        allocator,
        root,
        completed.receipt.id(),
        0,
        32 * 1024,
    );
    defer recovered.deinit();
    try std.testing.expect(recovered.bytes.len > profile.mcp_result_cap_bytes);
    try std.testing.expect(std.mem.indexOf(u8, recovered.bytes, "structuredContent") != null);
}

test "exact admission boundary and soft recommendation are deterministic" {
    const profile = smallTestProfile();
    const input_delta = try checkpoint.encodedTextMessageBytes("x");
    const reserve = try profile.minimumRunReserve();
    const boundary_usage = profile.hard_bytes - reserve - input_delta;
    const admitted = try preflight(profile, boundary_usage, &.{"x"});
    try std.testing.expectEqual(profile.hard_bytes, admitted.minimum_required_bytes);
    try std.testing.expectError(
        error.BudgetRequired,
        preflight(profile, boundary_usage + 1, &.{"x"}),
    );
    var state = try SessionState.init(profile);
    try state.updateUsage(profile.soft_bytes - 1);
    try std.testing.expect(!state.describe().compaction_recommended);
    try state.updateUsage(profile.soft_bytes);
    try std.testing.expect(state.describe().compaction_recommended);
}

test "canonicalRequestBytes: 非 claude vision 模型带图可测量,载荷字节计入" {
    // 此前经 Anthropic 序列化器直算 → gpt-4o 带图报 ImageInputUnsupported,
    // 预算 admission 拒绝 provider 本会接受的请求(review 轮修复,此测试锁定)。
    const allocator = std.testing.allocator;
    const contents = [_]core.types.ApiContent{
        .{ .text = "look" },
        .{ .image = .{ .media_type = "image/png", .data = "QUJDREVGRw==" } },
    };
    const messages = [_]core.types.ApiMessage{.{ .role = .user, .content = &contents }};
    const with_image = try canonicalRequestBytes(allocator, "gpt-4o", 1024, &messages, null, null, null, true);

    const text_only = [_]core.types.ApiContent{.{ .text = "look" }};
    const text_messages = [_]core.types.ApiMessage{.{ .role = .user, .content = &text_only }};
    const without_image = try canonicalRequestBytes(allocator, "gpt-4o", 1024, &text_messages, null, null, null, true);

    // 真实载荷字节(base64+MIME+信封)计入测量:带图严格大于纯文本 + 载荷长度。
    try std.testing.expect(with_image > without_image + 12);
}

test "canonicalRequestBytes: 纯文本路由的图片工具结果按占位符计,不按 base64 加回" {
    // review 轮 16 Medium:纯文本路由(deepseek-chat/glm-5.2)真实 wire 是短占位符,
    // 预检却把原始 base64 长度加回 → 四张接近 16 MiB 允量的图误报 budget exhausted。
    const allocator = std.testing.allocator;
    const data = "A" ** 4096;
    const image_result = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"" ++ data ++ "\"}";
    const contents = [_]core.types.ApiContent{
        .{ .tool_result = .{ .tool_use_id = "toolu_1", .content = image_result, .is_error = false } },
    };
    const messages = [_]core.types.ApiMessage{.{ .role = .user, .content = &contents }};
    const text_contents = [_]core.types.ApiContent{
        .{ .tool_result = .{ .tool_use_id = "toolu_1", .content = "[image tool result]", .is_error = false } },
    };
    const text_messages = [_]core.types.ApiMessage{.{ .role = .user, .content = &text_contents }};

    // 模型名只是估算体里的一个标签(会进序列化字节),三次调用固定同一个,路由标志才是变量。
    const placeholder_only = try canonicalRequestBytes(allocator, "deepseek-chat", 1024, &text_messages, null, null, null, false);
    const text_route = try canonicalRequestBytes(allocator, "deepseek-chat", 1024, &messages, null, null, null, false);
    const vision_route = try canonicalRequestBytes(allocator, "deepseek-chat", 1024, &messages, null, null, null, true);

    // 纯文本路由:估算就是投影后的占位符请求,一个字节的 base64 都不加回。
    try std.testing.expectEqual(placeholder_only, text_route);
    // 原生收图的路由:整条图片结果的 JSON 长度加回。
    try std.testing.expectEqual(text_route + image_result.len, vision_route);
}

test "transient scope: child Provider stream reserves and caps but never charges the durable estimate" {
    const a = std.testing.allocator;
    var profile = smallTestProfile();
    profile.provider_result_cap_bytes = 64;
    const admitted = try preflight(profile, 1000, &.{"x"});

    // Positive side: a root (session) stream grows the estimate by text + envelope + audit.
    {
        var controller = Controller.init(a, profile, admitted);
        var base = TestProvider{ .allocator = a, .payload_bytes = 30 };
        var decorated = BudgetedProvider{
            .allocator = a,
            .controller = &controller,
            .base = base.provider(),
        };
        var stream = try decorated.provider().sendStream(&.{}, null, null, null, null, null, "");
        defer stream.deinit();
        while (try stream.next()) |event| deinitStreamEvent(a, event);
        try std.testing.expectEqual(
            admitted.projected_usage_bytes + 30 + 14 + profile.audit_reserve_bytes,
            controller.estimated_usage_bytes,
        );
        try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
        try std.testing.expectEqual(Outcome.none, controller.outcome());
    }

    // Negative side: the same stream in transient scope leaves the estimate untouched,
    // still performs exactly one Provider call, and returns its reservation.
    {
        var controller = Controller.init(a, profile, admitted);
        var base = TestProvider{ .allocator = a, .payload_bytes = 30 };
        var decorated = BudgetedProvider{
            .allocator = a,
            .controller = &controller,
            .base = base.provider(),
            .scope = .transient,
        };
        var stream = try decorated.provider().sendStream(&.{}, null, null, null, null, null, "");
        defer stream.deinit();
        var events: u32 = 0;
        while (try stream.next()) |event| {
            events += 1;
            deinitStreamEvent(a, event);
        }
        try std.testing.expectEqual(@as(u32, 1), events);
        try std.testing.expectEqual(@as(u32, 1), base.calls);
        try std.testing.expectEqual(admitted.projected_usage_bytes, controller.estimated_usage_bytes);
        try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
        try std.testing.expectEqual(Outcome.none, controller.outcome());
    }

    // The payload cap binds in transient scope exactly as it does for a root stream.
    {
        var controller = Controller.init(a, profile, admitted);
        var base = TestProvider{ .allocator = a, .payload_bytes = 65 };
        var decorated = BudgetedProvider{
            .allocator = a,
            .controller = &controller,
            .base = base.provider(),
            .scope = .transient,
        };
        var stream = try decorated.provider().sendStream(&.{}, null, null, null, null, null, "");
        defer stream.deinit();
        try std.testing.expectEqual(@as(?core.api_stream.StreamEvent, null), try stream.next());
        try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
        try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
    }
}

test "transient scope: child Tool results are capped but never charged the durable estimate" {
    const a = std.testing.allocator;
    const profile = smallTestProfile();
    const admitted: @TypeOf(try preflight(profile, 1000, &.{"x"})) = .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 1000,
        .minimum_required_bytes = 1000,
    };
    const tool_ctx = core.tool_context.ToolContext{ .allocator = a };

    // Positive side: session scope charges payload + tool_result envelope + audit.
    {
        var controller = Controller.init(a, profile, admitted);
        var base = TestDispatcher{ .payload_bytes = 40 };
        var tools = ToolEnvironment{
            .controller = &controller,
            .base = .{ .definitions = &.{}, .dispatcher = base.dispatcher() },
        };
        var out = try tools.surface().dispatcher.dispatch(&tool_ctx, "Read", "{}");
        defer out.deinit(a);
        try std.testing.expect(out == .ok);
        try std.testing.expectEqual(
            @as(u64, 1000 + 40 + 32) + profile.audit_reserve_bytes,
            controller.estimated_usage_bytes,
        );
        try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
    }

    // Negative side: transient scope dispatches once, returns the result, charges nothing.
    {
        var controller = Controller.init(a, profile, admitted);
        var base = TestDispatcher{ .payload_bytes = 40 };
        var tools = ToolEnvironment{
            .controller = &controller,
            .base = .{ .definitions = &.{}, .dispatcher = base.dispatcher() },
            .scope = .transient,
        };
        var out = try tools.surface().dispatcher.dispatch(&tool_ctx, "Read", "{}");
        defer out.deinit(a);
        try std.testing.expect(out == .ok);
        try std.testing.expectEqual(@as(u32, 1), base.calls);
        try std.testing.expectEqual(@as(u64, 1000), controller.estimated_usage_bytes);
        try std.testing.expectEqual(@as(u64, 0), controller.reserved_bytes);
        try std.testing.expectEqual(Outcome.none, controller.outcome());
    }

    // An oversized child result is still a resource limit, not a silently admitted payload.
    {
        var limited_profile = profile;
        limited_profile.tool_result_cap_bytes = 16;
        var controller = Controller.init(a, limited_profile, admitted);
        var base = TestDispatcher{ .payload_bytes = 17 };
        var tools = ToolEnvironment{
            .controller = &controller,
            .base = .{ .definitions = &.{}, .dispatcher = base.dispatcher() },
            .scope = .transient,
        };
        var out = try tools.surface().dispatcher.dispatch(&tool_ctx, "Read", "{}");
        defer out.deinit(a);
        try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
        try std.testing.expectEqualStrings(RESOURCE_LIMIT_MARKER, out.host_failed.?);
        try std.testing.expectEqual(@as(u64, 1000), controller.estimated_usage_bytes);
    }
}

test "commitDurable charges the fork root final text once and fails closed at the hard budget" {
    const a = std.testing.allocator;
    const profile = smallTestProfile(); // hard 4096, audit 64, terminal 128
    var controller = Controller.init(a, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = 1000,
        .minimum_required_bytes = 1000,
    });

    // Positive: the text lands in the estimate with the audit reserve, no outcome.
    try controller.commitDurable(100);
    try std.testing.expectEqual(@as(u64, 1000 + 100 + 64), controller.estimated_usage_bytes);
    try std.testing.expectEqual(Outcome.none, controller.outcome());

    // Boundary: 1164 + 2740 + 64 + terminal 128 == 4096 fits exactly …
    try controller.commitDurable(2740);
    try std.testing.expectEqual(@as(u64, 1164 + 2740 + 64), controller.estimated_usage_bytes);
    try std.testing.expectEqual(Outcome.none, controller.outcome());

    // … and one more byte is refused, recorded as budget_exhausted, estimate unchanged.
    try std.testing.expectError(error.BudgetExhausted, controller.commitDurable(1));
    try std.testing.expectEqual(Outcome.budget_exhausted, controller.outcome());
    try std.testing.expectEqual(@as(u64, 1164 + 2740 + 64), controller.estimated_usage_bytes);
    try std.testing.expectEqual(@as(u64, 3968 + 1 + 64 + 128), controller.requiredBytes());

    // Once an outcome stands nothing further is admitted, even a zero-length commit.
    try std.testing.expectError(error.BudgetExhausted, controller.commitDurable(0));
}

fn projectedController(profile: Profile, projected: u64) Controller {
    return Controller.init(std.testing.allocator, profile, .{
        .input_delta_bytes = 0,
        .projected_usage_bytes = projected,
        .minimum_required_bytes = projected,
    });
}

test "issue #430: capacity compaction asks at soft pressure, re-arms only after growth, and is bounded per Run" {
    const profile = smallTestProfile();
    var controller = projectedController(profile, profile.soft_bytes + 28);
    try std.testing.expect(controller.wantsCapacityCompaction());

    for (0..MAX_CAPACITY_COMPACTIONS_PER_RUN) |_| {
        try std.testing.expect(controller.wantsCapacityCompaction());
        controller.beginCompaction(.durable_capacity);
        // Provider traffic while compacting never asks for another one.
        try std.testing.expect(!controller.wantsCapacityCompaction());
        controller.settleCompaction(.durable_capacity, true, null);
        // Fruitless: the same state never asks again...
        try std.testing.expect(!controller.wantsCapacityCompaction());
        // ...until the durable estimate grows past it.
        try controller.commitDurable(10);
    }
    // Every attempt this Run may start is spent.
    try std.testing.expectEqual(MAX_CAPACITY_COMPACTIONS_PER_RUN, controller.capacity_compactions);
    try std.testing.expect(!controller.wantsCapacityCompaction());
    try std.testing.expectEqual(Outcome.none, controller.outcome());

    // Window-triggered compactions do not spend capacity attempts.
    var window = projectedController(profile, 100);
    window.beginCompaction(.context_window);
    window.settleCompaction(.context_window, true, 90);
    try std.testing.expectEqual(@as(u8, 0), window.capacity_compactions);
    try std.testing.expectEqual(@as(u64, 90), window.estimatedUsage());
}

test "issue #430: a root request the checkpoint cannot hold is deferred without an outcome until compaction cannot help" {
    const profile = smallTestProfile();
    // 2600 + terminal 128 + (1000 + 512 + 64) = 4304 > 4096.
    var controller = projectedController(profile, 2600);
    try std.testing.expectError(error.CapacityDeferred, controller.beginRootProviderOperation(1000));
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    try std.testing.expectEqual(@as(u64, 0), controller.provider_operations);
    try std.testing.expectEqual(@as(u64, 0), controller.reservedBytes());
    // An over-cap request (it carries the Conversation) is deferred too.
    try std.testing.expectError(error.CapacityDeferred, controller.beginRootProviderOperation(2000));
    try std.testing.expectEqual(Outcome.none, controller.outcome());

    // The compaction found nothing to drop: the same request now meets the
    // real refusal, with the bytes it needed.
    controller.settleCompaction(.durable_capacity, false, null);
    try std.testing.expectError(error.BudgetExhausted, controller.beginRootProviderOperation(1000));
    try std.testing.expectEqual(Outcome.budget_exhausted, controller.outcome());
    try std.testing.expectEqual(@as(u64, 4304), controller.requiredBytes());

    // Child-agent and Tool admissions never defer.
    var plain = projectedController(profile, 2600);
    try std.testing.expectError(error.BudgetExhausted, plain.beginOperation(.provider, 1000));
    try std.testing.expectEqual(Outcome.budget_exhausted, plain.outcome());
}

test "issue #430: an abandoned deferred request records the budget terminal with the bytes it needed" {
    const profile = smallTestProfile();
    // 2600 + terminal 128 + (1000 + 512 + 64) = 4304 > 4096: deferred.
    var controller = projectedController(profile, 2600);
    try std.testing.expectError(error.CapacityDeferred, controller.beginRootProviderOperation(1000));
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    // The loop gives up without re-issuing: the refusal it would have met.
    controller.abandonDeferredCapacity();
    try std.testing.expectEqual(Outcome.budget_exhausted, controller.outcome());
    try std.testing.expectEqual(@as(u64, 4304), controller.requiredBytes());
    try std.testing.expectError(error.BudgetExhausted, controller.beginRootProviderOperation(1));

    // An over-cap deferral reports the request's own size.
    var over_cap = projectedController(profile, 0);
    try std.testing.expectError(error.CapacityDeferred, over_cap.beginRootProviderOperation(profile.provider_request_cap_bytes + 1));
    over_cap.abandonDeferredCapacity();
    try std.testing.expectEqual(Outcome.budget_exhausted, over_cap.outcome());
    try std.testing.expectEqual(profile.provider_request_cap_bytes + 1, over_cap.requiredBytes());

    // A root request admitted after the deferral clears it; the terminal is
    // still recorded, and its requirement is past hard.
    var cleared = projectedController(profile, 2600);
    try std.testing.expectError(error.CapacityDeferred, cleared.beginRootProviderOperation(1000));
    var admitted = try cleared.beginRootProviderOperation(1);
    admitted.release();
    try std.testing.expect(cleared.deferred_required_bytes == null);
    cleared.abandonDeferredCapacity();
    try std.testing.expectEqual(Outcome.budget_exhausted, cleared.outcome());
    try std.testing.expectEqual(profile.hard_bytes + 1, cleared.requiredBytes());
}

test "issue #430: a compaction summary is maintenance: admitted beside the replaced state, never charged as durable" {
    const profile = smallTestProfile();
    // Near hard: an ordinary request of this size could not be admitted.
    var controller = projectedController(profile, 3900);
    controller.beginCompaction(.durable_capacity);
    var summary = try controller.beginRootProviderOperation(500);
    try std.testing.expect(summary.maintenance);
    try std.testing.expectEqual(@as(u64, 1), controller.maintenance_operations);
    try std.testing.expectEqual(@as(u64, 1), controller.provider_operations);
    try summary.settle(.session, 100, 114);
    try std.testing.expectEqual(@as(u64, 3900), controller.estimatedUsage());
    try std.testing.expectEqual(@as(u64, 0), controller.reservedBytes());

    // The caps still bind: an oversized summary is a resource limit, and a
    // Run with an outcome refuses every replacement.
    var oversized = try controller.beginRootProviderOperation(500);
    try std.testing.expectError(error.ResourceLimit, oversized.settle(.session, 513, 527));
    try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
    try std.testing.expect(!controller.allowCompactionCommit(100));
    controller.settleCompaction(.durable_capacity, true, null);
    try std.testing.expect(!controller.compaction_active);

    // The request cap binds a summary like any request.
    var capped = projectedController(profile, 3900);
    capped.beginCompaction(.context_window);
    try std.testing.expectError(error.BudgetExhausted, capped.beginRootProviderOperation(profile.provider_request_cap_bytes + 1));
    try std.testing.expectEqual(Outcome.budget_exhausted, capped.outcome());
}

test "issue #430: a committed compaction re-measures usage and keeps live reservations" {
    const profile = smallTestProfile();
    var controller = projectedController(profile, 2000);
    // Pending submitted input and one unfinished Tool operation.
    const input = try controller.reserveSubmittedInput("pending host input");
    var tool = try controller.beginOperation(.tool, 10);
    const reserved = controller.reservedBytes();
    try std.testing.expectEqual(input + tool.reserved_bytes, reserved);

    controller.beginCompaction(.durable_capacity);
    try std.testing.expect(controller.allowCompactionCommit(1200));
    controller.settleCompaction(.durable_capacity, true, 1200);
    // The estimate is now the measured checkpoint; every reservation stands.
    try std.testing.expectEqual(@as(u64, 1200), controller.estimatedUsage());
    try std.testing.expectEqual(reserved, controller.reservedBytes());
    try std.testing.expectEqual(input, controller.submitted_input_delta_bytes);
    try std.testing.expect(controller.capacity_fruitless_at == null);
    // Adoption and the Tool settle continue from the re-measured state.
    controller.commitSubmittedInput(input);
    try std.testing.expectEqual(@as(u64, 1200) + input, controller.estimatedUsage());
    try tool.settle(.session, 4, 36);
    try std.testing.expectEqual(@as(u64, 0), controller.reservedBytes());

    // A replacement that does not fit beside the live reservations and the
    // terminal reserve is refused as the Run's budget terminal.
    var tight = projectedController(profile, 2000);
    const pending = try tight.reserveSubmittedInput("pending host input");
    tight.beginCompaction(.context_window);
    const too_large = profile.hard_bytes - pending - profile.terminal_reserve_bytes + 1;
    try std.testing.expect(!tight.allowCompactionCommit(too_large));
    try std.testing.expectEqual(Outcome.budget_exhausted, tight.outcome());
    try std.testing.expectEqual(profile.hard_bytes + 1, tight.requiredBytes());
    tight.settleCompaction(.context_window, true, null);
    try std.testing.expectEqual(@as(u64, 2000), tight.estimatedUsage());
    tight.releaseSubmittedInput(pending);
}

test "issue #430: the budgeted Provider reports the real model window and passes context rejections through" {
    const Fake = struct {
        fn model(_: *anyopaque) []const u8 {
            return "window-model";
        }
        fn sendStream(
            _: *anyopaque,
            _: []const core.types.ApiMessage,
            _: ?[]const u8,
            _: ?[]const core.json.ToolDefinition,
            _: ?*const core.util_abort.AbortSignal,
            _: ?[]const u8,
            _: ?core.json.ToolChoice,
            _: []const u8,
        ) anyerror!core.api_provider.StreamHandle {
            return error.ContextWindowExceeded;
        }
        fn sendStreamRetry(
            _: *anyopaque,
            _: []const core.types.ApiMessage,
            _: ?[]const u8,
            _: ?[]const core.json.ToolDefinition,
            _: ?*const core.util_abort.AbortSignal,
            _: ?[]const u8,
            _: ?core.json.ToolChoice,
            _: u32,
            _: u64,
            _: ?core.api_provider.RetryReporter,
            _: []const u8,
        ) anyerror!core.api_provider.StreamHandle {
            return error.ContextWindowExceeded;
        }
        fn send(
            _: *anyopaque,
            _: []const core.types.ApiMessage,
            _: ?[]const u8,
            _: ?[]const core.json.ToolDefinition,
            _: ?[]const u8,
        ) anyerror!core.api_provider.ApiResponse {
            return error.ContextWindowExceeded;
        }
        fn maxTokens(_: *anyopaque) u32 {
            return 4096;
        }
        fn maxTokensFor(_: *anyopaque, _: []const u8) u32 {
            return 2048;
        }
        fn outputReserveFor(_: *anyopaque, _: []const u8) u32 {
            return 512;
        }
        fn maxInputTokens(_: *anyopaque) u32 {
            return 131_072;
        }
        fn maxInputTokensFor(_: *anyopaque, _: []const u8) u32 {
            return 32_768;
        }
        fn endpointId(_: *anyopaque) []const u8 {
            return "https://endpoint.test";
        }
        fn numbers(_: *anyopaque) core.api_error_class.ContextWindowNumbers {
            return .{ .input_limit = 1000 };
        }
        fn reasoningEffort(_: *anyopaque) ?core.types.ReasoningEffort {
            return null;
        }
        fn supports(_: *anyopaque, _: core.api_provider.Capability) bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const base = core.api_provider.Provider{
        .ctx = &dummy,
        .modelFn = Fake.model,
        .sendStreamFn = Fake.sendStream,
        .sendStreamRetryFn = Fake.sendStreamRetry,
        .sendFn = Fake.send,
        .maxTokensFn = Fake.maxTokens,
        .maxTokensForFn = Fake.maxTokensFor,
        .outputReserveForFn = Fake.outputReserveFor,
        .maxInputTokensFn = Fake.maxInputTokens,
        .maxInputTokensForFn = Fake.maxInputTokensFor,
        .endpointIdFn = Fake.endpointId,
        .lastContextWindowNumbersFn = Fake.numbers,
        .reasoningEffortFn = Fake.reasoningEffort,
        .supportsFn = Fake.supports,
    };
    var controller = projectedController(.{}, 0);
    var budgeted = BudgetedProvider{
        .allocator = std.testing.allocator,
        .controller = &controller,
        .base = base,
        .run_root = true,
    };
    const wrapped = budgeted.provider();
    try std.testing.expectEqual(@as(u32, 131_072), wrapped.maxInputTokens());
    try std.testing.expectEqual(@as(u32, 32_768), wrapped.maxInputTokensFor("child"));
    try std.testing.expectEqual(@as(u32, 2048), wrapped.maxTokensFor("child"));
    try std.testing.expectEqual(@as(u32, 512), wrapped.outputReserveFor("child"));
    try std.testing.expectEqualStrings("https://endpoint.test", wrapped.endpointId());
    try std.testing.expectEqual(@as(?u64, 1000), wrapped.lastContextWindowNumbers().input_limit);
    const messages = [_]core.types.ApiMessage{.{
        .role = .user,
        .content = &[_]core.types.ApiContent{.{ .text = "hello" }},
    }};
    var reservation = try budgeted.beginProvider(&messages, null, null, null, "child");
    try std.testing.expectEqual(
        try canonicalRequestBytes(std.testing.allocator, "child", 2048, &messages, null, null, null, false) +
            controller.profile.provider_result_cap_bytes + controller.profile.audit_reserve_bytes,
        reservation.reserved_bytes,
    );
    try reservation.settleTransient(0);
    // The loop's context-window recovery sees the provider's own error.
    try std.testing.expectError(
        error.ContextWindowExceeded,
        wrapped.sendStream(&messages, null, null, null, null, null, ""),
    );
    try std.testing.expectEqual(Outcome.none, controller.outcome());
    try std.testing.expectEqual(@as(u64, 0), controller.reservedBytes());
}

test "ToolEnvironment charges image delivery trailer bytes and measureApiResponse reserves paired tool_use_id bytes" {
    const a = std.testing.allocator;
    const image_json = "{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"AAAA\"}";
    const ImageDispatcher = struct {
        payload: []const u8,

        fn dispatch(
            raw: *const anyopaque,
            tool_ctx: *const core.tool_context.ToolContext,
            _: []const u8,
            _: []const u8,
        ) anyerror!core.tools.ToolDispatchOutcome {
            const self: *const @This() = @ptrCast(@alignCast(raw));
            return .{ .ok = .{ .@"inline" = .{ .bytes = try tool_ctx.allocator.dupe(u8, self.payload) } } };
        }

        fn metadata(_: *const anyopaque, _: []const u8) ?core.tools.ToolMeta {
            return .{
                .kind = .builtin,
                .category = .read,
                .replay = .read_only,
                .prefetch_safe = true,
            };
        }

        fn nameAt(_: *const anyopaque, _: usize) ?[]const u8 {
            return null;
        }
    };

    var profile = Profile{
        .hard_bytes = 32 * 1024,
        .soft_bytes = 24 * 1024,
        .input_cap_bytes = 4 * 1024,
        .provider_request_cap_bytes = 8 * 1024,
        .provider_result_cap_bytes = 4 * 1024,
        .tool_result_cap_bytes = 8 * 1024,
        .mcp_result_cap_bytes = 4 * 1024,
        .audit_reserve_bytes = 1,
        .terminal_reserve_bytes = 94,
    };
    const exact_charge: u64 = image_json.len + 32 + checkpoint.SINGLE_IMAGE_DELIVERY_TRAILER_BYTES + profile.audit_reserve_bytes;
    const tool_ctx = core.tool_context.ToolContext{ .allocator = a };
    var base = ImageDispatcher{ .payload = image_json };
    const surface = core.agent_session.RunToolSurface{
        .definitions = &.{},
        .dispatcher = .{
            .ctx = &base,
            .dispatchFn = ImageDispatcher.dispatch,
            .metadataFn = ImageDispatcher.metadata,
            .nameAtFn = ImageDispatcher.nameAt,
        },
    };

    {
        var controller = projectedController(profile, 1000);
        var env = ToolEnvironment{ .controller = &controller, .base = surface };
        var out = try env.surface().dispatcher.dispatch(&tool_ctx, "Read", "{}");
        defer out.deinit(a);
        try std.testing.expect(out == .ok);
        try std.testing.expectEqual(@as(u64, 1000) + exact_charge, controller.estimatedUsage());
        try std.testing.expectEqual(Outcome.none, controller.outcome());
    }

    {
        const initial: u64 = 1000;
        profile.hard_bytes = initial + exact_charge + profile.terminal_reserve_bytes - 1;
        profile.soft_bytes = profile.hard_bytes - 1;
        profile.tool_result_cap_bytes = core.result_projection.IMAGE_RESULT_BUDGET_BYTES;
        profile.provider_request_cap_bytes = 4 * 1024;
        profile.provider_result_cap_bytes = 256;
        profile.input_cap_bytes = 256;
        profile.mcp_result_cap_bytes = 256;
        const big_b64 = try a.alloc(u8, 8000);
        defer a.free(big_b64);
        @memset(big_b64, 'A');
        const big_json = try std.fmt.allocPrint(a, "{{\"type\":\"image\",\"media_type\":\"image/png\",\"data\":\"{s}\"}}", .{big_b64});
        defer a.free(big_json);
        const big_charge: u64 = big_json.len + 32 + checkpoint.SINGLE_IMAGE_DELIVERY_TRAILER_BYTES + profile.audit_reserve_bytes;
        profile.hard_bytes = initial + big_charge + profile.terminal_reserve_bytes - 1;
        profile.soft_bytes = profile.hard_bytes - 1;
        var big_base = ImageDispatcher{ .payload = big_json };
        const big_surface = core.agent_session.RunToolSurface{
            .definitions = &.{},
            .dispatcher = .{
                .ctx = &big_base,
                .dispatchFn = ImageDispatcher.dispatch,
                .metadataFn = ImageDispatcher.metadata,
                .nameAtFn = ImageDispatcher.nameAt,
            },
        };
        var controller = projectedController(profile, initial);
        var env = ToolEnvironment{ .controller = &controller, .base = big_surface };
        var out = try env.surface().dispatcher.dispatch(&tool_ctx, "Read", "{}");
        defer out.deinit(a);
        try std.testing.expectEqual(Outcome.resource_limit, controller.outcome());
        try std.testing.expectEqualStrings(RESOURCE_LIMIT_MARKER, out.host_failed.?);
    }

    const long_id = "toolu_0123456789abcdef0123456789abcdef";
    const api_measured = try measureApiResponse(.{
        .content = "",
        .tool_calls = &.{.{ .id = long_id, .name = "Read", .input = "{}" }},
    });
    const stream_measured = try measureStreamEvent(.{
        .tool_use_start = .{
            .id = @constCast(long_id),
            .name = @constCast("Read"),
            .input_json = @constCast("{}"),
        },
    });
    try std.testing.expectEqual(stream_measured.payload, api_measured.payload);
    try std.testing.expectEqual(stream_measured.durable + 14, api_measured.durable);
}
