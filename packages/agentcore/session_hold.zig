const std = @import("std");
const wire = @import("metask_agentcore_types");
const core = @import("core_imports.zig");
const RequestId = core.session_handoff.RequestId;
const ContentId = core.content_id.ContentId;

pub const Wrote = enum { none, repaired, appended_own, initial };

pub const Overdue = union(enum) {
    nothing,
    repair,
    initial,
    catch_up: core.transcript.CatchUp,
    failed,

    pub fn wrote(self: Overdue) Wrote {
        return switch (self) {
            .nothing, .failed => .none,
            .repair => .repaired,
            .initial => .initial,
            .catch_up => |plan| switch (plan.write) {
                .nothing => if (plan.drops_torn_record) .repaired else .none,
                .initial => .initial,
                .meta, .append, .rewrite => .appended_own,
            },
        };
    }
};

pub const Unconfirmed = struct {
    opened: ContentId,
    overdue: Overdue = .nothing,
};

pub const Hold = union(enum) {
    none,
    syncing: Unconfirmed,
    yielding: ?RequestId,
};

pub const Refused = enum {
    busy,
    syncing,
    yielding,

    pub fn status(self: Refused) u32 {
        return switch (self) {
            .busy, .syncing => wire.STATUS_BUSY,
            .yielding => wire.STATUS_SESSION_HANDOFF_IN_PROGRESS,
        };
    }

    pub fn message(self: Refused) []const u8 {
        return switch (self) {
            .busy => "Session has an active facade call",
            .syncing => "the session is still syncing: confirm the saved conversation the Host shows before changing it",
            .yielding => "the session is being handed over",
        };
    }

    pub fn err(self: Refused) error{ SessionBusy, SessionSyncing, SessionYielding } {
        return switch (self) {
            .busy => error.SessionBusy,
            .syncing => error.SessionSyncing,
            .yielding => error.SessionYielding,
        };
    }
};

pub const Operation = enum {
    session_destroy,
    session_run_input,
    session_run_input_constrained,
    session_abort,
    session_submit_input,
    session_update_credential,
    session_run_shell,
    session_request_background,
    session_abort_shell,
    session_control_describe,
    session_control_set_model,
    session_control_update_permission_rules,
    session_control_compact,
    session_control_abort_compact,
    session_control_export_checkpoint,
    session_control_export_state,
    session_control_export_increment,
    session_control_set_prompt_profile,
    session_control_update_permission_mode,
    session_control_rewind_to_user_message,
    session_control_set_run_policy,
    session_control_reload_hooks,
    session_control_set_reasoning_effort,
    session_control_set_route,
    session_control_set_additional_directories,
    session_control_poll_events,
    session_control_append_input,
    session_control_rollback_for_retry,
    session_control_rename_session,
    session_control_handoff_poll,
    session_control_handoff_decline,
    session_control_handoff_prepare_yield,
    session_control_handoff_abort_yield,
    session_control_handoff_confirm_synced,
    skill_bind_policy,
    mcp_update_selection,
    goal_get,
    goal_set,
    goal_update,
    goal_clear,
    team_describe,
    team_poll,
    team_deliver_message,
    team_read_inbox,
    team_take_spawn,
    jobs_list,
    jobs_describe,
    jobs_cancel,
    jobs_take_due,
    jobs_list_tasks,
    jobs_stop_all,
    teamwork_prepare,
    teamwork_interview,
    teamwork_start,
    teamwork_abort_interview,
};

const Class = enum {
    inspect,
    read,
    setting,
    work,
    leave,
    confirm,
    yield,
    resume_hold,
};

fn class(operation: Operation) Class {
    return switch (operation) {
        .session_control_describe,
        .session_control_export_checkpoint,
        .session_control_export_state,
        .session_control_export_increment,
        .session_control_handoff_poll,
        => .inspect,
        .goal_get,
        .team_describe,
        .team_read_inbox,
        .jobs_list,
        .jobs_describe,
        .jobs_list_tasks,
        => .read,
        .session_abort,
        .session_update_credential,
        .session_request_background,
        .session_abort_shell,
        .session_control_set_model,
        .session_control_update_permission_rules,
        .session_control_abort_compact,
        .session_control_set_prompt_profile,
        .session_control_update_permission_mode,
        .session_control_set_run_policy,
        .session_control_reload_hooks,
        .session_control_set_reasoning_effort,
        .session_control_set_route,
        .session_control_set_additional_directories,
        .session_control_poll_events,
        .session_control_handoff_decline,
        .skill_bind_policy,
        .mcp_update_selection,
        .team_poll,
        .jobs_cancel,
        .jobs_stop_all,
        .teamwork_prepare,
        .teamwork_abort_interview,
        => .setting,
        .session_run_input,
        .session_run_input_constrained,
        .session_submit_input,
        .session_run_shell,
        .session_control_compact,
        .session_control_rewind_to_user_message,
        .session_control_append_input,
        .session_control_rollback_for_retry,
        .session_control_rename_session,
        .goal_set,
        .goal_update,
        .goal_clear,
        .team_deliver_message,
        .team_take_spawn,
        .jobs_take_due,
        .teamwork_interview,
        .teamwork_start,
        => .work,
        .session_destroy => .leave,
        .session_control_handoff_confirm_synced => .confirm,
        .session_control_handoff_prepare_yield => .yield,
        .session_control_handoff_abort_yield => .resume_hold,
    };
}

pub fn refusal(hold: Hold, operation: Operation) ?Refused {
    return switch (hold) {
        .none => null,
        .syncing => switch (class(operation)) {
            .inspect, .read, .setting, .leave, .confirm => null,
            .work, .yield, .resume_hold => .syncing,
        },
        .yielding => switch (class(operation)) {
            .inspect, .leave, .resume_hold => null,
            .read, .setting, .work, .confirm, .yield => .yielding,
        },
    };
}

const SessionTable = struct { prefix: []const u8, table: type };

const session_tables = [_]SessionTable{
    .{ .prefix = "session", .table = wire.SessionApiV1 },
    .{ .prefix = "session_control", .table = wire.SessionControlApiV1 },
    .{ .prefix = "skill", .table = wire.SkillApiV1 },
    .{ .prefix = "mcp", .table = wire.McpApiV1 },
    .{ .prefix = "goal", .table = wire.GoalApiV1 },
    .{ .prefix = "team", .table = wire.TeamApiV1 },
    .{ .prefix = "jobs", .table = wire.JobsApiV1 },
    .{ .prefix = "teamwork", .table = wire.TeamworkApiV1 },
    .{ .prefix = "runtime", .table = wire.RuntimeApiV1 },
    .{ .prefix = "auth", .table = wire.AuthApiV1 },
    .{ .prefix = "provider", .table = wire.ProviderApiV1 },
    .{ .prefix = "models", .table = wire.ModelsApiV1 },
    .{ .prefix = "agents", .table = wire.AgentsApiV1 },
    .{ .prefix = "transcript", .table = wire.TranscriptApiV1 },
    .{ .prefix = "kg", .table = wire.KgApiV1 },
};

fn actsOnSession(comptime Slot: type) bool {
    const pointer = @typeInfo(Slot);
    if (pointer != .optional) return false;
    const target = @typeInfo(pointer.optional.child);
    if (target != .pointer) return false;
    const function = @typeInfo(target.pointer.child);
    if (function != .@"fn" or function.@"fn".params.len == 0) return false;
    return function.@"fn".params[0].type == ?*wire.SessionHandle;
}

fn isClassified(comptime name: []const u8) bool {
    for (@typeInfo(Operation).@"enum".fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return true;
        if (std.mem.eql(u8, name, "session_control_handoff") and std.mem.startsWith(u8, field.name, "session_control_handoff_")) return true;
    }
    return false;
}

comptime {
    @setEvalBranchQuota(200_000);
    for (session_tables) |entry| for (@typeInfo(entry.table).@"struct".fields) |slot| {
        if (!actsOnSession(slot.type)) continue;
        const name = entry.prefix ++ "_" ++ slot.name;
        if (!isClassified(name)) @compileError("session_hold.Operation has no " ++ name ++ ": say whether it reads, changes a setting or does work");
    };
    var tables: usize = 0;
    for (@typeInfo(wire.ApiV1).@"struct".fields) |field| {
        const optional = @typeInfo(field.type);
        if (optional != .optional) continue;
        const target = @typeInfo(optional.optional.child);
        if (target != .pointer or @typeInfo(target.pointer.child) != .@"struct") continue;
        tables += 1;
        var listed = false;
        for (session_tables) |entry| listed = listed or entry.table == target.pointer.child;
        if (!listed) @compileError("session_hold.session_tables misses " ++ field.name);
    }
    std.debug.assert(tables == session_tables.len);
}

test "while syncing only what changes the conversation or starts work waits; while yielding only looking, leaving and giving up the hand-over go on" {
    for (std.enums.values(Operation)) |operation| {
        try std.testing.expectEqual(@as(?Refused, null), refusal(.none, operation));
        const syncing = refusal(.{ .syncing = .{ .opened = .none } }, operation);
        const yielding = refusal(.{ .yielding = null }, operation);
        switch (class(operation)) {
            .inspect, .leave => try std.testing.expect(syncing == null and yielding == null),
            .read, .setting, .confirm => try std.testing.expect(syncing == null and yielding == .yielding),
            .work, .yield => try std.testing.expect(syncing == .syncing and yielding == .yielding),
            .resume_hold => try std.testing.expect(syncing == .syncing and yielding == null),
        }
    }
}
