//! Typed Zig convenience layer shipped beside the binary ABI. No AgentCore
//! implementation source is imported (source-free binary consumption).

pub const RequestGateLease = @import("request_gate.zig").Lease;
pub const RequestGateRequest = @import("request_gate.zig").Request;

pub const types = @import("metask_agentcore_types");
pub const protocol = @import("metask_agentcore_protocol");

pub const Status = types.Status;
pub const StopReason = types.StopReason;
pub const ProviderKind = types.ProviderKind;
pub const CoreEvent = protocol.CoreEvent;
pub const OutputSegmentDisposition = protocol.OutputSegmentDisposition;
pub const FileChangeRecord = protocol.FileChangeRecord;
pub const FileChangeKind = protocol.FileChangeKind;
pub const FileChangeStatus = protocol.FileChangeStatus;
pub const FileReference = protocol.FileReference;
pub const FileReferenceLocator = protocol.FileReferenceLocator;
pub const FileReferencePosition = protocol.FileReferencePosition;
pub const FileReferenceRange = protocol.FileReferenceRange;
pub const DecodedCoreEvent = protocol.DecodedCoreEvent;
pub const UnknownCoreEvent = protocol.UnknownCoreEvent;
pub const UiRequest = protocol.UiRequest;
pub const UiResponse = protocol.UiResponse;
pub const PermissionRequest = protocol.PermissionRequest;
pub const PermissionResponse = protocol.PermissionResponse;
pub const PermissionProvenance = protocol.PermissionProvenance;
pub const SkillCatalog = protocol.SkillCatalog;
pub const SkillDescriptor = protocol.SkillDescriptor;
pub const SkillArgumentSchema = protocol.SkillArgumentSchema;
pub const SkillCatalogIssue = protocol.SkillCatalogIssue;
pub const SkillCatalogHealth = protocol.SkillCatalogHealth;
pub const SkillCatalogIssueCode = protocol.SkillCatalogIssueCode;
pub const SkillCatalogIssueKind = protocol.SkillCatalogIssueKind;
pub const SkillCatalogResourceReason = protocol.SkillCatalogResourceReason;
pub const SkillSourceProjection = protocol.SkillSourceProjection;
pub const SkillSourceScope = protocol.SkillSourceScope;
pub const McpCatalog = protocol.McpCatalog;
pub const SessionDescription = protocol.SessionDescription;
pub const SessionWebSearch = protocol.SessionWebSearch;
pub const WebSearchCredential = protocol.WebSearchCredential;
pub const WebSearchBackend = protocol.WebSearchBackend;
pub const SetRouteRequest = protocol.SetRouteRequest;
pub const PromptManifest = protocol.PromptManifest;
pub const PromptManifestSection = protocol.PromptManifestSection;
pub const PromptProfileSection = protocol.PromptProfileSection;
pub const PromptSectionOp = protocol.PromptSectionOp;
pub const PromptSectionOrigin = protocol.PromptSectionOrigin;
pub const PromptSectionClass = protocol.PromptSectionClass;
pub const RestoreReport = protocol.RestoreReport;
pub const ParsedCoreEvent = protocol.ParsedCoreEvent;
pub const ParsedUiRequest = protocol.ParsedUiRequest;
pub const ParsedSkillCatalog = protocol.ParsedSkillCatalog;
pub const ParsedMcpCatalog = protocol.ParsedMcpCatalog;
pub const ParsedSessionDescription = protocol.ParsedSessionDescription;
pub const ParsedRestoreReport = protocol.ParsedRestoreReport;
pub const DecodeError = protocol.DecodeError;
pub const EncodeError = protocol.EncodeError;
pub const SkillCatalogDecodeError = protocol.SkillCatalogDecodeError;
pub const SkillArgumentsEncodeError = protocol.SkillArgumentsEncodeError;
pub const decodeCoreEvent = protocol.decodeCoreEvent;
pub const decodeUiRequest = protocol.decodeUiRequest;
pub const decodeSkillCatalog = protocol.decodeSkillCatalog;
pub const decodeMcpCatalog = protocol.decodeMcpCatalog;
pub const decodeSessionDescription = protocol.decodeSessionDescription;
pub const decodeRestoreReport = protocol.decodeRestoreReport;
pub const ProviderRefusalKind = protocol.ProviderRefusalKind;
pub const McpRefusalKind = protocol.McpRefusalKind;
pub const ProviderRefusal = protocol.ProviderRefusal;
pub const McpRefusal = protocol.McpRefusal;
pub const decodeProviderRefusal = protocol.decodeProviderRefusal;
pub const decodeMcpRefusal = protocol.decodeMcpRefusal;
pub const AuthRevocation = protocol.AuthRevocation;
pub const AuthReplaced = protocol.AuthReplaced;
pub const AuthImportErrorKind = protocol.AuthImportErrorKind;
pub const AuthHostNotices = protocol.AuthHostNotices;
pub const AuthMetaskLogout = protocol.AuthMetaskLogout;
pub const AuthProviderLogout = protocol.AuthProviderLogout;
pub const AuthLogoutResult = protocol.AuthLogoutResult;
pub const AuthImportRefusal = protocol.AuthImportRefusal;
pub const AuthImportResult = protocol.AuthImportResult;
pub const decodeAuthLogoutResult = protocol.decodeAuthLogoutResult;
pub const decodeAuthImportResult = protocol.decodeAuthImportResult;
pub const decodeGoalDocument = protocol.decodeGoalDocument;
pub const encodeUiResponse = protocol.encodeUiResponse;
pub const encodeSkillArguments = protocol.encodeSkillArguments;
pub const encodeSetRouteRequest = protocol.encodeSetRouteRequest;

comptime {
    if (protocol.MAX_SKILL_CATALOG_SKILLS_V1 != types.MAX_SKILL_CATALOG_SKILLS_V1 or
        protocol.MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1 != types.MAX_SKILL_CATALOG_DESCRIPTOR_BYTES_V1 or
        protocol.MAX_SKILL_FILE_CONTENT_BYTES_V1 != types.MAX_SKILL_FILE_CONTENT_BYTES_V1 or
        protocol.MAX_SKILL_CONTENT_BYTES_V1 != types.MAX_SKILL_CONTENT_BYTES_V1 or
        protocol.MAX_SKILL_FILES_V1 != types.MAX_SKILL_FILES_V1 or
        protocol.MAX_SKILL_ENTRIES_V1 != types.MAX_SKILL_ENTRIES_V1 or
        protocol.MAX_SKILL_DIRECTORY_DEPTH_V1 != types.MAX_SKILL_DIRECTORY_DEPTH_V1 or
        protocol.MAX_SKILL_RELATIVE_PATH_BYTES_V1 != types.MAX_SKILL_RELATIVE_PATH_BYTES_V1 or
        protocol.MAX_SKILL_CATALOG_CONTENT_BYTES_V1 != types.MAX_SKILL_CATALOG_CONTENT_BYTES_V1 or
        protocol.MAX_SKILL_CATALOG_FILES_V1 != types.MAX_SKILL_CATALOG_FILES_V1 or
        protocol.MAX_SKILL_CATALOG_TRAVERSAL_ENTRIES_V1 != types.MAX_SKILL_CATALOG_TRAVERSAL_ENTRIES_V1 or
        protocol.MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1 != types.MAX_SKILL_RUNTIME_RETAINED_SNAPSHOT_BYTES_V1 or
        protocol.MAX_SKILL_ARGUMENT_VALUES_V1 != types.MAX_SKILL_ARGUMENT_VALUES_V1 or
        protocol.MAX_SKILL_ARGUMENT_JSON_BYTES_V1 != types.MAX_SKILL_ARGUMENT_JSON_BYTES_V1 or
        protocol.MAX_DESCRIPTION_JSON_BYTES_V1 != types.MAX_DESCRIPTION_JSON_BYTES_V1 or
        protocol.MAX_MCP_SERVERS_V1 != types.MAX_MCP_SERVERS_V1 or
        protocol.MAX_MCP_TOOLS_V1 != types.MAX_MCP_TOOLS_V1 or
        protocol.MAX_AUTHORITY_ISSUES_V1 != types.MAX_MCP_CATALOG_ISSUES_V1 or
        protocol.MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1 != types.MAX_PERMISSION_ARGUMENT_JSON_BYTES_V1)
        @compileError("JSON codec limits must match the raw ABI contract");
}

pub extern fn metask_agentcore_get_api(requested_abi: u32) callconv(.c) ?*const anyopaque;

pub fn bytesView(bytes: []const u8) types.BytesViewV1 {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

/// One RUN_INPUT_PART_TEXT element: non-empty UTF-8 text, other views
/// canonical empty.
pub fn textPart(part_text: []const u8) types.RunInputPartV1 {
    return .{
        .struct_size = @sizeOf(types.RunInputPartV1),
        .kind_code = types.RUN_INPUT_PART_TEXT,
        .text = bytesView(part_text),
        .media_type = bytesView(""),
        .data = bytesView(""),
        .reserved = [_]u64{0} ** 2,
    };
}

/// One RUN_INPUT_PART_IMAGE element: an allowlisted image media type plus
/// standard base64 payload, `text` canonical empty.
pub fn imagePart(media_type: []const u8, base64_data: []const u8) types.RunInputPartV1 {
    return .{
        .struct_size = @sizeOf(types.RunInputPartV1),
        .kind_code = types.RUN_INPUT_PART_IMAGE,
        .text = bytesView(""),
        .media_type = bytesView(media_type),
        .data = bytesView(base64_data),
        .reserved = [_]u64{0} ** 2,
    };
}

pub fn borrowedBytes(view: types.BytesViewV1) error{InvalidBytesView}![]const u8 {
    const len = std.math.cast(usize, view.len) orelse return error.InvalidBytesView;
    if (len == 0) return "";
    return (view.ptr orelse return error.InvalidBytesView)[0..len];
}

pub const RunContext = struct {
    session: *types.SessionHandle,
    run_id: u64,
    session_id: []const u8,
    job_id: []const u8,
};

/// Validation order is part of the ABI defense: bound the Host-provided length
/// before constructing a slice from its pointer.
pub fn validateRunContext(raw: ?*const types.RunContextV1) error{InvalidRunContext}!RunContext {
    const run = raw orelse return error.InvalidRunContext;
    if (run.struct_size != @sizeOf(types.RunContextV1) or run.reserved0 != 0 or
        run.session == null or run.run_id == 0)
        return error.InvalidRunContext;
    if (run.session_id.len == 0 or run.session_id.len > types.MAX_SESSION_ID_BYTES_V1)
        return error.InvalidRunContext;
    const len: usize = @intCast(run.session_id.len);
    const bytes = (run.session_id.ptr orelse return error.InvalidRunContext)[0..len];
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRunContext;
    const job_id: []const u8 = if (run.job_id.len == 0) "" else blk: {
        if (run.job_id.len > types.MAX_JOB_ID_BYTES_V1) return error.InvalidRunContext;
        const job_len: usize = @intCast(run.job_id.len);
        const job_bytes = (run.job_id.ptr orelse return error.InvalidRunContext)[0..job_len];
        if (!std.unicode.utf8ValidateSlice(job_bytes)) return error.InvalidRunContext;
        break :blk job_bytes;
    };
    return .{ .session = run.session.?, .run_id = run.run_id, .session_id = bytes, .job_id = job_id };
}

pub const Api = struct {
    raw: *const types.ApiV1,

    pub fn discover() error{UnsupportedAbi}!Api {
        const ptr = metask_agentcore_get_api(types.ABI_V1_EXTENSIONS) orelse
            metask_agentcore_get_api(types.ABI_VERSION_V1) orelse return error.UnsupportedAbi;
        return validate(ptr);
    }

    pub fn validate(raw_ptr: ?*const anyopaque) error{UnsupportedAbi}!Api {
        // Offsets 0..7 are the stable discovery prefix. Never read revision or
        // later fields from a differently sized table before the exact check.
        const ptr = raw_ptr orelse return error.UnsupportedAbi;
        if (@intFromPtr(ptr) % @alignOf(types.ApiV1) != 0) return error.UnsupportedAbi;
        const prefix: *const AbiPrefixV1 = @ptrCast(@alignCast(ptr));
        if (prefix.struct_size != @sizeOf(types.ApiV1) or prefix.abi_version != types.ABI_VERSION_V1)
            return error.UnsupportedAbi;
        const raw: *const types.ApiV1 = @ptrCast(@alignCast(ptr));
        if (raw.abi_revision != types.ABI_REVISION or raw.reserved0 != 0 or
            raw.buffer_release == null or !validateRuntimeApi(raw.runtime) or
            !validateSessionApi(raw.session) or
            !validateSessionControlApi(raw.session_control) or
            !validateSkillApi(raw.skill) or !validateMcpApi(raw.mcp) or
            !validateGoalApi(raw.goal) or !validateTeamApi(raw.team) or
            !validateAuthApi(raw.auth) or !validateProviderApi(raw.provider) or
            !validateModelsApi(raw.models) or !validateAgentsApi(raw.agents) or
            !validateTranscriptApi(raw.transcript) or !validateJobsApi(raw.jobs) or
            !validateKgApi(raw.kg) or !validateTeamworkApi(raw.teamwork))
            return error.UnsupportedAbi;
        return .{ .raw = raw };
    }

    pub fn runtime(self: Api) RuntimeApi {
        return .{ .raw = self.raw.runtime.? };
    }
    pub fn session(self: Api) SessionApi {
        return .{ .raw = self.raw.session.? };
    }
    pub fn sessionControl(self: Api) SessionControlApi {
        return .{ .raw = self.raw.session_control.? };
    }
    pub fn skill(self: Api) SkillApi {
        return .{ .raw = self.raw.skill.? };
    }
    pub fn mcp(self: Api) McpApi {
        return .{ .raw = self.raw.mcp.? };
    }
    pub fn goal(self: Api) GoalApi {
        return .{ .raw = self.raw.goal.? };
    }
    pub fn team(self: Api) TeamApi {
        return .{ .raw = self.raw.team.? };
    }
    pub fn auth(self: Api) AuthApi {
        return .{ .raw = self.raw.auth.? };
    }
    pub fn provider(self: Api) ProviderApi {
        return .{ .raw = self.raw.provider.? };
    }
    pub fn models(self: Api) ModelsApi {
        return .{ .raw = self.raw.models.? };
    }
    pub fn agents(self: Api) AgentsApi {
        return .{ .raw = self.raw.agents.? };
    }
    pub fn transcript(self: Api) TranscriptApi {
        return .{ .raw = self.raw.transcript.? };
    }
    pub fn jobs(self: Api) JobsApi {
        return .{ .raw = self.raw.jobs.? };
    }
    pub fn kg(self: Api) KgApi {
        return .{ .raw = self.raw.kg.? };
    }
    pub fn teamwork(self: Api) TeamworkApi {
        return .{ .raw = self.raw.teamwork.? };
    }
    pub fn bufferRelease(self: Api) types.BufferReleaseFnV1 {
        return self.raw.buffer_release.?;
    }
};

const AbiPrefixV1 = extern struct {
    struct_size: u32,
    abi_version: u32,
};

pub const RuntimeApi = struct {
    raw: *const types.RuntimeApiV1,

    pub fn create(self: RuntimeApi) types.RuntimeCreateFnV1 {
        return self.raw.create.?;
    }
    pub fn destroy(self: RuntimeApi) types.RuntimeDestroyFnV1 {
        return self.raw.destroy.?;
    }
    pub fn lockProcessSpawn(self: RuntimeApi) types.LockProcessSpawnFnV1 {
        return self.raw.lock_process_spawn.?;
    }
    pub fn unlockProcessSpawn(self: RuntimeApi) types.UnlockProcessSpawnFnV1 {
        return self.raw.unlock_process_spawn.?;
    }
    pub fn describeDirectories(self: RuntimeApi) types.JsonRequestFnV1 {
        return self.raw.describe_directories.?;
    }
};

pub const SessionApi = struct {
    raw: *const types.SessionApiV1,

    pub fn create(self: SessionApi) types.SessionCreateFnV1 {
        return self.raw.create.?;
    }
    pub fn destroy(self: SessionApi) types.SessionDestroyFnV1 {
        return self.raw.destroy.?;
    }
    pub fn runInputConstrained(self: SessionApi) ?types.SessionRunInputConstrainedFnV1 {
        return optionalSlot(self.raw, "run_input_constrained");
    }
    pub fn abortShell(self: SessionApi) ?types.SessionAbortShellFnV1 {
        return optionalSlot(self.raw, "abort_shell");
    }

    pub fn runInput(self: SessionApi) types.SessionRunInputFnV1 {
        return self.raw.run_input.?;
    }
    pub fn runText(
        self: SessionApi,
        session: ?*types.SessionHandle,
        run_id: u64,
        prompt: types.BytesViewV1,
        options: ?*const types.RunOptionsV1,
        out_result: ?*types.RunResultV1,
        out_diagnostic: ?*types.OwnedBytesV1,
    ) u32 {
        const input = types.RunInputV1{
            .struct_size = @sizeOf(types.RunInputV1),
            .kind_code = types.RUN_INPUT_TEXT,
            .text = prompt,
            .skill_id = bytesView(""),
            .catalog_revision = bytesView(""),
            .arguments_json = bytesView(""),
            .parts = null,
            .part_count = 0,
            .reserved = [_]u64{0} ** 2,
        };
        return self.runInput()(
            session,
            run_id,
            &input,
            options,
            out_result,
            out_diagnostic,
        );
    }
    /// Submit one RUN_INPUT_MULTIMODAL Run: an ordered text/image parts array
    /// borrowed for the synchronous call. Build elements with `textPart` and
    /// `imagePart`.
    pub fn runMultimodal(
        self: SessionApi,
        session: ?*types.SessionHandle,
        run_id: u64,
        parts: []const types.RunInputPartV1,
        options: ?*const types.RunOptionsV1,
        out_result: ?*types.RunResultV1,
        out_diagnostic: ?*types.OwnedBytesV1,
    ) u32 {
        const input = types.RunInputV1{
            .struct_size = @sizeOf(types.RunInputV1),
            .kind_code = types.RUN_INPUT_MULTIMODAL,
            .text = bytesView(""),
            .skill_id = bytesView(""),
            .catalog_revision = bytesView(""),
            .arguments_json = bytesView(""),
            .parts = if (parts.len == 0) null else parts.ptr,
            .part_count = parts.len,
            .reserved = [_]u64{0} ** 2,
        };
        return self.runInput()(
            session,
            run_id,
            &input,
            options,
            out_result,
            out_diagnostic,
        );
    }
    pub fn runSkill(
        self: SessionApi,
        session: ?*types.SessionHandle,
        run_id: u64,
        skill_id: types.BytesViewV1,
        catalog_revision: types.BytesViewV1,
        arguments_json: types.BytesViewV1,
        options: ?*const types.RunOptionsV1,
        out_result: ?*types.RunResultV1,
        out_diagnostic: ?*types.OwnedBytesV1,
    ) u32 {
        const input = types.RunInputV1{
            .struct_size = @sizeOf(types.RunInputV1),
            .kind_code = types.RUN_INPUT_SKILL,
            .text = bytesView(""),
            .skill_id = skill_id,
            .catalog_revision = catalog_revision,
            .arguments_json = arguments_json,
            .parts = null,
            .part_count = 0,
            .reserved = [_]u64{0} ** 2,
        };
        return self.runInput()(
            session,
            run_id,
            &input,
            options,
            out_result,
            out_diagnostic,
        );
    }
    pub fn abort(self: SessionApi) types.SessionAbortFnV1 {
        return self.raw.abort.?;
    }
    pub fn submitInputFn(self: SessionApi) types.SessionSubmitInputFnV1 {
        return self.raw.submit_input.?;
    }
    /// Queue more user text for the active Run `run_id` (Revision 20). On
    /// STATUS_OK `out_receipt.sequence` is the input's acceptance position;
    /// `input_adopted` events and the Run's `RunResultV1` input counts report
    /// whether it reached the Conversation.
    pub fn submitInput(
        self: SessionApi,
        session: ?*types.SessionHandle,
        run_id: u64,
        input_id: u64,
        text: types.BytesViewV1,
        out_receipt: ?*types.InputReceiptV1,
        out_diagnostic: ?*types.OwnedBytesV1,
    ) u32 {
        const input = types.SubmittedInputV1{
            .struct_size = @sizeOf(types.SubmittedInputV1),
            .reserved0 = 0,
            .input_id = input_id,
            .text = text,
            .reserved = [_]u64{0} ** 2,
        };
        return self.submitInputFn()(session, run_id, &input, out_receipt, out_diagnostic);
    }
    /// Replace the Session's provider credential in place (Revision 25). The
    /// bytes are borrowed for the call; safe from any thread and from the
    /// Session's own callbacks, including while a Run is active.
    pub fn updateCredential(self: SessionApi) types.SessionUpdateCredentialFnV1 {
        return self.raw.update_credential.?;
    }
    pub fn runShell(self: SessionApi) types.SessionJsonRequestFnV1 {
        return self.raw.run_shell.?;
    }
    pub fn requestBackground(self: SessionApi) types.SessionRequestBackgroundFnV1 {
        return self.raw.request_background.?;
    }
};

fn TableOf(comptime Pointer: type) type {
    return @typeInfo(Pointer).pointer.child;
}

fn coversSlot(table: anytype, comptime slot: []const u8) bool {
    const Table = TableOf(@TypeOf(table));
    return table.struct_size >= @offsetOf(Table, slot) + @sizeOf(@FieldType(Table, slot));
}

fn optionalSlot(table: anytype, comptime slot: []const u8) @FieldType(TableOf(@TypeOf(table)), slot) {
    return if (coversSlot(table, slot)) @field(table, slot) else null;
}

pub const SessionControlApi = struct {
    raw: *const types.SessionControlApiV1,

    pub fn restore(self: SessionControlApi) types.SessionRestoreFnV1 {
        return self.raw.restore.?;
    }
    pub fn describe(self: SessionControlApi) types.SessionDescribeFnV1 {
        return self.raw.describe.?;
    }
    pub fn setModel(self: SessionControlApi) types.SessionSetModelFnV1 {
        return self.raw.set_model.?;
    }
    pub fn updatePermissionRules(self: SessionControlApi) types.SessionUpdatePermissionRulesFnV1 {
        return self.raw.update_permission_rules.?;
    }
    pub fn compact(self: SessionControlApi) types.SessionCompactFnV1 {
        return self.raw.compact.?;
    }
    pub fn abortCompact(self: SessionControlApi) types.SessionAbortCompactFnV1 {
        return self.raw.abort_compact.?;
    }
    pub fn exportCheckpoint(self: SessionControlApi) types.SessionExportCheckpointFnV1 {
        return self.raw.export_checkpoint.?;
    }
    /// Replaces the Session's prompt profile while idle; null clears it.
    pub fn setPromptProfile(self: SessionControlApi) types.SessionSetPromptProfileFnV1 {
        return self.raw.set_prompt_profile.?;
    }
    /// Replaces the Session's permission mode while idle; a change revokes
    /// every Session grant.
    pub fn updatePermissionMode(self: SessionControlApi) types.SessionUpdatePermissionModeFnV1 {
        return self.raw.update_permission_mode.?;
    }
    /// Revision 27 (#441): drops the user message at a 1-based position and
    /// everything after it while idle, so the next Run reruns from there.
    pub fn rewindToUserMessage(self: SessionControlApi) types.SessionRewindToUserMessageFnV1 {
        return self.raw.rewind_to_user_message.?;
    }
    pub fn setRunPolicy(self: SessionControlApi) types.SessionJsonRequestFnV1 {
        return self.raw.set_run_policy.?;
    }
    pub fn reloadHooks(self: SessionControlApi) types.SessionJsonRequestFnV1 {
        return self.raw.reload_hooks.?;
    }
    pub fn setReasoningEffort(self: SessionControlApi) types.SessionJsonRequestFnV1 {
        return self.raw.set_reasoning_effort.?;
    }
    pub fn setRoute(self: SessionControlApi) types.SessionJsonRequestFnV1 {
        return self.raw.set_route.?;
    }
    pub fn setAdditionalDirectories(self: SessionControlApi) types.SessionJsonRequestFnV1 {
        return self.raw.set_additional_directories.?;
    }
    pub fn pollEvents(self: SessionControlApi) types.SessionPollEventsFnV1 {
        return self.raw.poll_events.?;
    }
    pub fn appendInput(self: SessionControlApi) types.SessionAppendInputFnV1 {
        return self.raw.append_input.?;
    }

    pub fn initialize(self: SessionControlApi) ?types.SessionInitializeFnV1 {
        return optionalSlot(self.raw, "initialize");
    }

    pub fn exportIncrement(self: SessionControlApi) ?types.SessionExportIncrementFnV1 {
        return optionalSlot(self.raw, "export_increment");
    }

    pub fn exportState(self: SessionControlApi) ?types.SessionExportCheckpointFnV1 {
        return optionalSlot(self.raw, "export_state");
    }

    pub fn rollbackForRetry(self: SessionControlApi) ?types.SessionJsonRequestFnV1 {
        return optionalSlot(self.raw, "rollback_for_retry");
    }

    pub fn renameSession(self: SessionControlApi) ?types.SessionJsonRequestFnV1 {
        return optionalSlot(self.raw, "rename_session");
    }

    pub fn handoff(self: SessionControlApi) ?types.SessionJsonRequestFnV1 {
        return optionalSlot(self.raw, "handoff");
    }
};

pub const SkillApi = struct {
    raw: *const types.SkillApiV1,

    pub fn resolveCatalog(self: SkillApi) types.RuntimeQuerySkillCatalogFnV1 {
        return self.raw.resolve_catalog.?;
    }
    pub fn releaseCatalog(self: SkillApi) types.SkillCatalogReleaseFnV1 {
        return self.raw.release_catalog.?;
    }
    /// Atomically binds a complete Catalog plus default-deny policy, or
    /// replaces only the policy when the Catalog argument is null.
    pub fn bindPolicy(self: SkillApi) types.SessionBindSkillsFnV1 {
        return self.raw.bind_policy.?;
    }
    pub fn setOverrides(self: SkillApi) types.JsonRequestFnV1 {
        return self.raw.set_overrides.?;
    }
};

pub const McpApi = struct {
    raw: *const types.McpApiV1,

    pub fn applyConfiguration(self: McpApi) types.RuntimeApplyMcpConfigurationFnV1 {
        return self.raw.apply_configuration.?;
    }
    pub fn refresh(self: McpApi) types.RuntimeRefreshMcpFnV1 {
        return self.raw.refresh.?;
    }
    pub fn describe(self: McpApi) types.RuntimeDescribeMcpFnV1 {
        return self.raw.describe.?;
    }
    pub fn updateSelection(self: McpApi) types.SessionUpdateMcpFnV1 {
        return self.raw.update_selection.?;
    }
    pub fn listConfiguration(self: McpApi) types.JsonRequestFnV1 {
        return self.raw.list_configuration.?;
    }
    pub fn editConfiguration(self: McpApi) types.JsonRequestFnV1 {
        return self.raw.edit_configuration.?;
    }
    pub fn beginLogin(self: McpApi) types.McpBeginLoginFnV1 {
        return self.raw.begin_login.?;
    }
    pub fn pollLogin(self: McpApi) types.McpPollLoginFnV1 {
        return self.raw.poll_login.?;
    }
    pub fn submitLoginInput(self: McpApi) types.McpSubmitLoginInputFnV1 {
        return self.raw.submit_login_input.?;
    }
    pub fn cancelLogin(self: McpApi) types.McpCancelLoginFnV1 {
        return self.raw.cancel_login.?;
    }
    pub fn releaseLogin(self: McpApi) types.McpReleaseLoginFnV1 {
        return self.raw.release_login.?;
    }
    pub fn logout(self: McpApi) types.JsonRequestFnV1 {
        return self.raw.logout.?;
    }
    pub fn connectConfigured(self: McpApi) types.JsonRequestFnV1 {
        return self.raw.connect_configured.?;
    }
};

/// Revision 23: the Session's goal (doc/AGENTCORE_BINARY_ABI.md, "Goals").
pub const GoalApi = struct {
    raw: *const types.GoalApiV1,

    pub fn get(self: GoalApi) types.GoalGetFnV1 {
        return self.raw.get.?;
    }
    pub fn set(self: GoalApi) types.GoalSetFnV1 {
        return self.raw.set.?;
    }
    pub fn update(self: GoalApi) types.GoalUpdateFnV1 {
        return self.raw.update.?;
    }
    pub fn clear(self: GoalApi) types.GoalClearFnV1 {
        return self.raw.clear.?;
    }
};

fn validateGoalApi(raw: ?*const types.GoalApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.GoalApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.GoalApiV1) and api.reserved0 == 0 and
        api.get != null and api.set != null and api.update != null and api.clear != null;
}

/// Revision 24: the Session's host-scheduled team (issue #277).
pub const TeamApi = struct {
    raw: *const types.TeamApiV1,

    pub fn describe(self: TeamApi) types.TeamDescribeFnV1 {
        return self.raw.describe.?;
    }
    pub fn poll(self: TeamApi) types.TeamPollFnV1 {
        return self.raw.poll.?;
    }
    pub fn deliverMessage(self: TeamApi) types.SessionJsonRequestFnV1 {
        return self.raw.deliver_message.?;
    }
    pub fn readInbox(self: TeamApi) types.SessionJsonRequestFnV1 {
        return self.raw.read_inbox.?;
    }
    pub fn takeSpawn(self: TeamApi) types.SessionJsonRequestFnV1 {
        return self.raw.take_spawn.?;
    }
};

fn validateTeamApi(raw: ?*const types.TeamApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.TeamApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.TeamApiV1) and api.reserved0 == 0 and
        api.describe != null and api.poll != null and api.deliver_message != null and
        api.read_inbox != null and api.take_spawn != null;
}

pub const AuthApi = struct {
    raw: *const types.AuthApiV1,

    pub fn status(self: AuthApi) types.AuthStatusFnV1 {
        return self.raw.status.?;
    }
    pub fn beginLogin(self: AuthApi) types.AuthBeginLoginFnV1 {
        return self.raw.begin_login.?;
    }
    pub fn pollLogin(self: AuthApi) types.AuthPollLoginFnV1 {
        return self.raw.poll_login.?;
    }
    pub fn submitLoginInput(self: AuthApi) types.AuthSubmitLoginInputFnV1 {
        return self.raw.submit_login_input.?;
    }
    pub fn completeLogin(self: AuthApi) types.AuthCompleteLoginFnV1 {
        return self.raw.complete_login.?;
    }
    pub fn cancelLogin(self: AuthApi) types.AuthCancelLoginFnV1 {
        return self.raw.cancel_login.?;
    }
    pub fn releaseLogin(self: AuthApi) types.AuthReleaseLoginFnV1 {
        return self.raw.release_login.?;
    }
    pub fn logout(self: AuthApi) types.AuthLogoutFnV1 {
        return self.raw.logout.?;
    }
    pub fn importTokenResponse(self: AuthApi) types.AuthImportTokenResponseFnV1 {
        return self.raw.import_token_response.?;
    }
};

fn validateAuthApi(raw: ?*const types.AuthApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.AuthApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.AuthApiV1) and api.reserved0 == 0 and
        api.status != null and api.begin_login != null and api.poll_login != null and
        api.submit_login_input != null and api.complete_login != null and
        api.cancel_login != null and api.release_login != null and api.logout != null and
        api.import_token_response != null;
}

pub const ProviderApi = struct {
    raw: *const types.ProviderApiV1,

    pub fn list(self: ProviderApi) types.JsonQueryFnV1 {
        return self.raw.list.?;
    }
    pub fn describe(self: ProviderApi) types.JsonRequestFnV1 {
        return self.raw.describe.?;
    }
    pub fn addCustom(self: ProviderApi) types.JsonKeyedRequestFnV1 {
        return self.raw.add_custom.?;
    }
    pub fn removeCustom(self: ProviderApi) types.JsonRequestFnV1 {
        return self.raw.remove_custom.?;
    }
    pub fn setDefault(self: ProviderApi) types.JsonRequestFnV1 {
        return self.raw.set_default.?;
    }
    pub fn probe(self: ProviderApi) types.JsonKeyedRequestFnV1 {
        return self.raw.probe.?;
    }
};

fn validateProviderApi(raw: ?*const types.ProviderApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.ProviderApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.ProviderApiV1) and api.reserved0 == 0 and
        api.list != null and api.describe != null and api.add_custom != null and
        api.remove_custom != null and api.set_default != null and api.probe != null;
}

fn validateRuntimeApi(raw: ?*const types.RuntimeApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.RuntimeApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.RuntimeApiV1) and api.reserved0 == 0 and
        api.create != null and api.destroy != null and
        api.lock_process_spawn != null and api.unlock_process_spawn != null and api.describe_directories != null;
}

fn validateSessionApi(raw: ?*const types.SessionApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.SessionApiV1) != 0) return false;
    return api.struct_size >= 72 and api.reserved0 == 0 and
        api.create != null and api.destroy != null and api.run_input != null and api.abort != null and
        api.submit_input != null and api.update_credential != null and api.run_shell != null and
        api.request_background != null;
}

fn validateSessionControlApi(raw: ?*const types.SessionControlApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.SessionControlApiV1) != 0) return false;
    const has_rename = coversSlot(api, "rename_session");
    const has_handoff = coversSlot(api, "handoff");
    return api.struct_size >= @offsetOf(types.SessionControlApiV1, "initialize") and api.struct_size % @alignOf(types.SessionControlApiV1) == 0 and api.reserved0 == 0 and
        api.restore != null and api.describe != null and api.set_model != null and
        api.update_permission_rules != null and api.compact != null and
        api.abort_compact != null and api.export_checkpoint != null and
        api.set_prompt_profile != null and api.update_permission_mode != null and
        api.rewind_to_user_message != null and api.set_run_policy != null and api.reload_hooks != null and
        api.set_reasoning_effort != null and api.set_route != null and api.set_additional_directories != null and api.poll_events != null and api.append_input != null and
        (!has_rename or api.rename_session != null) and (!has_handoff or api.handoff != null);
}

fn validateSkillApi(raw: ?*const types.SkillApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.SkillApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.SkillApiV1) and api.reserved0 == 0 and
        api.resolve_catalog != null and api.release_catalog != null and api.bind_policy != null and
        api.set_overrides != null;
}

fn validateMcpApi(raw: ?*const types.McpApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.McpApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.McpApiV1) and api.reserved0 == 0 and
        api.apply_configuration != null and api.refresh != null and api.describe != null and
        api.update_selection != null and api.list_configuration != null and
        api.edit_configuration != null and api.begin_login != null and api.poll_login != null and
        api.submit_login_input != null and api.cancel_login != null and api.release_login != null and
        api.logout != null and api.connect_configured != null;
}

pub const ModelsApi = struct {
    raw: *const types.ModelsApiV1,

    pub fn listOffers(self: ModelsApi) types.JsonRequestFnV1 {
        return self.raw.list_offers.?;
    }
    pub fn validateSelection(self: ModelsApi) types.JsonRequestFnV1 {
        return self.raw.validate_selection.?;
    }
    pub fn resolveSelection(self: ModelsApi) types.JsonRequestFnV1 {
        return self.raw.resolve_selection.?;
    }
    pub fn usageQuota(self: ModelsApi) types.JsonRequestFnV1 {
        return self.raw.usage_quota.?;
    }
};

fn validateModelsApi(raw: ?*const types.ModelsApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.ModelsApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.ModelsApiV1) and api.reserved0 == 0 and
        api.list_offers != null and api.validate_selection != null and
        api.resolve_selection != null and api.usage_quota != null;
}

pub const AgentsApi = struct {
    raw: *const types.AgentsApiV1,

    pub fn list(self: AgentsApi) types.JsonRequestFnV1 {
        return self.raw.list.?;
    }
};

fn validateAgentsApi(raw: ?*const types.AgentsApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.AgentsApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.AgentsApiV1) and api.reserved0 == 0 and api.list != null;
}

pub const TranscriptApi = struct {
    raw: *const types.TranscriptApiV1,

    pub fn listSessions(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.list_sessions.?;
    }
    pub fn readMessages(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.read_messages.?;
    }
    pub fn resolveSessionId(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.resolve_session_id.?;
    }
    pub fn importSession(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.import_session.?;
    }
    pub fn deleteSession(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.delete_session.?;
    }
    pub fn exportSession(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.export_session.?;
    }
    pub fn renameSession(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.rename_session.?;
    }
    pub fn setArchived(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.set_archived.?;
    }
    pub fn migrateSessions(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.migrate_sessions.?;
    }
    pub fn sessionOccupancy(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.session_occupancy.?;
    }
    pub fn requestHandoff(self: TranscriptApi) types.JsonRequestFnV1 {
        return self.raw.request_handoff.?;
    }
    pub fn importProgress(self: TranscriptApi) ?types.JsonRequestFnV1 {
        return optionalSlot(self.raw, "import_progress");
    }
};

fn validateTranscriptApi(raw: ?*const types.TranscriptApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.TranscriptApiV1) != 0) return false;
    return api.struct_size >= @offsetOf(types.TranscriptApiV1, "import_progress") and api.struct_size % @alignOf(types.TranscriptApiV1) == 0 and api.reserved0 == 0 and
        api.list_sessions != null and api.read_messages != null and api.resolve_session_id != null and
        api.import_session != null and api.delete_session != null and api.export_session != null and
        api.rename_session != null and api.set_archived != null and api.migrate_sessions != null and
        api.session_occupancy != null and api.request_handoff != null;
}

pub const JobsApi = struct {
    raw: *const types.JobsApiV1,

    pub fn list(self: JobsApi) types.SessionJsonRequestFnV1 {
        return self.raw.list.?;
    }
    pub fn describe(self: JobsApi) types.SessionJsonRequestFnV1 {
        return self.raw.describe.?;
    }
    pub fn cancel(self: JobsApi) types.SessionJsonRequestFnV1 {
        return self.raw.cancel.?;
    }
    pub fn takeDue(self: JobsApi) types.SessionJsonRequestFnV1 {
        return self.raw.take_due.?;
    }

    pub fn listTasks(self: JobsApi) types.SessionJsonRequestFnV1 {
        return self.raw.list_tasks.?;
    }

    pub fn stopAll(self: JobsApi) types.SessionStopBackgroundFnV1 {
        return self.raw.stop_all.?;
    }
};

fn validateJobsApi(raw: ?*const types.JobsApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.JobsApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.JobsApiV1) and api.reserved0 == 0 and
        api.list != null and api.describe != null and api.cancel != null and api.take_due != null and api.list_tasks != null and api.stop_all != null;
}

pub const KgApi = struct {
    raw: *const types.KgApiV1,

    pub fn status(self: KgApi) types.JsonRequestFnV1 {
        return self.raw.status.?;
    }
    pub fn planView(self: KgApi) types.JsonRequestFnV1 {
        return self.raw.plan_view.?;
    }
    pub fn sync(self: KgApi) types.JsonRequestFnV1 {
        return self.raw.sync.?;
    }
};

fn validateKgApi(raw: ?*const types.KgApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.KgApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.KgApiV1) and api.reserved0 == 0 and
        api.status != null and api.plan_view != null and api.sync != null;
}

pub const TeamworkApi = struct {
    raw: *const types.TeamworkApiV1,

    pub fn snapshot(self: TeamworkApi) types.JsonRequestFnV1 {
        return self.raw.snapshot.?;
    }
    pub fn prepare(self: TeamworkApi) types.SessionJsonRequestFnV1 {
        return self.raw.prepare.?;
    }
    pub fn interview(self: TeamworkApi) types.SessionJsonRequestFnV1 {
        return self.raw.interview.?;
    }
    pub fn start(self: TeamworkApi) types.SessionJsonRequestFnV1 {
        return self.raw.start.?;
    }

    pub fn abortInterview(self: TeamworkApi) types.SessionJsonRequestFnV1 {
        return self.raw.abort_interview.?;
    }
};

fn validateTeamworkApi(raw: ?*const types.TeamworkApiV1) bool {
    const api = raw orelse return false;
    if (@intFromPtr(api) % @alignOf(types.TeamworkApiV1) != 0) return false;
    return api.struct_size == @sizeOf(types.TeamworkApiV1) and api.reserved0 == 0 and api.snapshot != null and
        api.prepare != null and api.interview != null and api.start != null and api.abort_interview != null;
}

const std = @import("std");

test "SDK rejects incomplete API tables" {
    var raw: types.ApiV1 = std.mem.zeroes(types.ApiV1);
    try std.testing.expectError(error.UnsupportedAbi, Api.validate(&raw));
}

test "RunContext validator bounds length before pointer slicing" {
    var session_byte: u8 = 0;
    const session: *types.SessionHandle = @ptrCast(&session_byte);
    var run = std.mem.zeroes(types.RunContextV1);
    run.struct_size = @sizeOf(types.RunContextV1);
    run.session = session;
    run.run_id = 9;
    run.session_id = .{ .ptr = null, .len = std.math.maxInt(u64) };
    try std.testing.expectError(error.InvalidRunContext, validateRunContext(&run));

    const id = "0123456789abcdef01234567";
    run.session_id = bytesView(id);
    const valid = try validateRunContext(&run);
    try std.testing.expectEqual(@as(u64, 9), valid.run_id);
    try std.testing.expectEqualStrings(id, valid.session_id);
    try std.testing.expectEqualStrings("", valid.job_id);

    const job = "agent_0123456789";
    run.job_id = bytesView(job);
    const background = try validateRunContext(&run);
    try std.testing.expectEqualStrings(job, background.job_id);
    run.job_id = .{ .ptr = null, .len = types.MAX_JOB_ID_BYTES_V1 + 1 };
    try std.testing.expectError(error.InvalidRunContext, validateRunContext(&run));
}

test "Revision 28 SDK rejects Revision 13 through 27 and stale reference roots" {
    const Revision13Api = extern struct {
        struct_size: u32,
        abi_version: u32,
        abi_revision: u32,
        reserved0: u32,
        tail: [264]u8,
    };
    var revision13: Revision13Api align(@alignOf(types.ApiV1)) =
        std.mem.zeroes(Revision13Api);
    revision13.struct_size = @sizeOf(Revision13Api);
    revision13.abi_version = types.ABI_VERSION_V1;
    revision13.abi_revision = 13;
    try std.testing.expectEqual(@as(usize, 280), @sizeOf(Revision13Api));
    try std.testing.expectError(error.UnsupportedAbi, Api.validate(&revision13));

    // Revisions 14 through 22 (16 withdrawn) had the 64-byte root; Revision 23
    // added the goal table for a 72-byte root. Both are short of the 80-byte
    // root Revisions 24 through 27 share, so the size check rejects every one.
    const Revision22Api = extern struct {
        struct_size: u32,
        abi_version: u32,
        abi_revision: u32,
        reserved0: u32,
        tail: [48]u8,
    };
    const Revision23Api = extern struct {
        struct_size: u32,
        abi_version: u32,
        abi_revision: u32,
        reserved0: u32,
        tail: [56]u8,
    };
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Revision22Api));
    try std.testing.expectEqual(@as(usize, 72), @sizeOf(Revision23Api));
    for ([_]u32{ 14, 15, 16, 17, 18, 19, 20, 21, 22 }) |older| {
        var root: Revision22Api align(@alignOf(types.ApiV1)) = std.mem.zeroes(Revision22Api);
        root.struct_size = @sizeOf(Revision22Api);
        root.abi_version = types.ABI_VERSION_V1;
        root.abi_revision = older;
        try std.testing.expectError(error.UnsupportedAbi, Api.validate(&root));
    }
    {
        var root: Revision23Api align(@alignOf(types.ApiV1)) = std.mem.zeroes(Revision23Api);
        root.struct_size = @sizeOf(Revision23Api);
        root.abi_version = types.ABI_VERSION_V1;
        root.abi_revision = 23;
        try std.testing.expectError(error.UnsupportedAbi, Api.validate(&root));
    }

    // The 80-byte reference layout has Revision 28's size, so it fails at the
    // revision check (a Revision 24 root, whose Session table is 8 bytes
    // short, a Revision 25 root, whose Skill catalog structs carry no source
    // priorities, a Revision 26 root, whose Session Control table is 8 bytes
    // short of the rewind slot, and a Revision 27 root, whose RunOptionsV1
    // has no stream retry budget, included) or, carrying 28, at its missing
    // tables.
    for ([_]u32{ 13, 23, 24, 25, 26, 27, 28, types.ABI_REVISION }) |revision| {
        var stale_reference: types.ApiV1 align(@alignOf(types.ApiV1)) = std.mem.zeroes(types.ApiV1);
        stale_reference.struct_size = @sizeOf(types.ApiV1);
        stale_reference.abi_version = types.ABI_VERSION_V1;
        stale_reference.abi_revision = revision;
        try std.testing.expectError(error.UnsupportedAbi, Api.validate(&stale_reference));
    }
}

test {
    _ = @import("request_gate.zig");
}
