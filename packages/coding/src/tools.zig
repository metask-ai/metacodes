const std = @import("std");
const json = @import("metacodes-ai").json;
const util_json = @import("metacodes-base").util.json;
const permission_category = @import("metacodes-guard").permission.category;
const shell = @import("metacodes-guard").core.shell;

const code_map_tool = @import("tools/code_map.zig");
const find_symbol_tool = @import("tools/find_symbol.zig");
const read_tool = @import("tools/read.zig");
const write_tool = @import("tools/write.zig");
const edit_tool = @import("tools/edit.zig");
const apply_patch_tool = @import("tools/apply_patch.zig");
const task_batch_tool = @import("tools/task_batch.zig");
const glob_tool = @import("tools/glob.zig");
const grep_tool = @import("tools/grep.zig");
const bash_tool = @import("tools/bash.zig");
const bash_output_tool = @import("tools/bash_output.zig");
const read_artifact_tool = @import("tools/read_artifact.zig");
const task_output_tool = @import("tools/task_output.zig");
const swarm_tools = @import("swarm/tools.zig");
const kill_shell_tool = @import("tools/kill_shell.zig");
const monitor_tool = @import("tools/monitor.zig");
const notebook_edit_tool = @import("tools/notebook_edit.zig");
const worktree_tool = @import("tools/worktree.zig");
const mcp_resources_tool = @import("tools/mcp_resources.zig");
const push_notification_tool = @import("tools/push_notification.zig");
const cron_tool = @import("tools/cron.zig");
const web_fetch_tool = @import("tools/web_fetch.zig");
const ask_user_tool = @import("tools/ask_user.zig");
const task_tools = @import("tools/task_tools.zig");
/// pub:v36 读平面 supersede 的纯判定(hitSupersededByArtifact)需 L2 直测。
pub const kg_tools = @import("tools/kg_tools.zig");
const kg_retrieval = @import("kg/retrieval_protocol.zig");
const formal_task_audit = @import("formal/task_audit.zig");
const agent_tool = @import("tools/agent.zig");
const tool_search_tool = @import("tools/tool_search.zig");
const call_tool = @import("tools/call_tool.zig");
const web_search_tool = @import("tools/web_search.zig");

pub const ToolContext = @import("tools/context.zig").ToolContext;
pub const WriteBinding = @import("tools/context.zig").WriteBinding;
pub const BoundPath = @import("tools/context.zig").BoundPath;
pub const Readmit = @import("tools/context.zig").Readmit;
pub const ToolDispatcher = @import("tools/context.zig").ToolDispatcher;
pub const ToolExecutorKind = @import("tools/context.zig").ToolExecutorKind;
pub const ToolMeta = @import("tools/context.zig").ToolMeta;
pub const ToolDispatchOutcome = @import("tools/context.zig").ToolDispatchOutcome;
pub const ToolResultBody = @import("tools/context.zig").ToolResultBody;
pub const ToolExecutionPolicy = @import("tools/context.zig").ToolExecutionPolicy;
pub const RunIdentity = @import("tools/context.zig").RunIdentity;
pub const HostRunIdentity = @import("tools/context.zig").HostRunIdentity;
pub const HostServices = @import("tools/context.zig").HostServices;
pub const PendingRequest = @import("tools/context.zig").PendingRequest;
pub const ToolProgressReporter = @import("tools/context.zig").ToolProgressReporter;
pub const ToolObservationSink = @import("tools/context.zig").ToolObservationSink;
pub const ProjectRuleGate = @import("tools/context.zig").ProjectRuleGate;
pub const ToolObservationOrigin = @import("tools/context.zig").ToolObservationOrigin;
pub const tool_observation = @import("metacodes-guard").tools.observation;
pub const ReplayDeclaration = @import("metacodes-guard").core.execution_effect.ReplayDeclaration;
pub const PromptContext = @import("tools/prompt_context.zig").PromptContext;
pub const descriptions = @import("tools/descriptions.zig");

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

/// 工具执行函数签名（M2 起）：ctx 携带 allocator、abort、未来还有 permission/cwd。
pub const ExecuteFn = *const fn (ctx: *const ToolContext, args: []const u8) anyerror![]u8;
pub const ExecuteBodyFn = *const fn (ctx: *const ToolContext, args: []const u8) anyerror!ToolResultBody;

/// Native tools migrate independently: legacy implementations are adapted at
/// this single boundary, while spool-aware implementations return the typed
/// body directly. The tagged union prevents a ToolEntry from carrying two
/// competing executors or neither.
pub const ToolExecutor = union(enum) {
    legacy_inline: ExecuteFn,
    result_body: ExecuteBodyFn,

    pub fn run(self: ToolExecutor, ctx: *const ToolContext, args: []const u8) anyerror!ToolResultBody {
        return switch (self) {
            .legacy_inline => |execute| ToolResultBody.initInline(try execute(ctx, args)),
            .result_body => |execute| execute(ctx, args),
        };
    }
};

/// Auditable producer classification. `byte_zero_spool` is a correctness
/// contract, not a tuning hint: such entries must use the typed executor and
/// acquire kernel storage before their unbounded producer starts.
pub const ResultProduction = enum {
    bounded_inline,
    input_derived,
    byte_zero_spool,
};

/// 工具长描述生成函数签名（动态耦合）：按 PromptContext 生成 owned 描述。
/// 对应 cc/src/Tool.ts 的 tool.prompt(ctx)。
pub const DescribeFn = *const fn (allocator: std.mem.Allocator, ctx: *const PromptContext) anyerror![]u8;

/// 内置工具执行期依赖的进程外可执行文件。catalog 准入按此探测可用性:
/// Runtime 不得广告一个在当前环境无法执行的工具——依赖缺失是创建期的
/// 类型化配置错误(ToolDependencyUnavailable),不是首调时的执行失败。
pub const RuntimeDependency = enum {
    /// rg / rg.exe,解析顺序见 util/toolchain.zig(RG_BIN → PATH →
    /// Host 可执行文件同目录 → 常见安装位)。
    ripgrep,
};

pub const ToolEntry = struct {
    name: []const u8,
    category: permission_category.ToolCategory,
    /// 静态短描述。describe_fn 为 null 时用它（简单工具）。
    description: []const u8,
    /// 动态长描述生成器。非 null 时优先于 description（核心工具用，支持动态耦合）。
    describe_fn: ?DescribeFn = null,
    input_schema: json.InputSchema,
    execute: ToolExecutor,
    /// Candidate recovery class. The kernel resolves this per invocation and
    /// may always downgrade it; extensions cannot grant their own replay.
    replay: ReplayDeclaration = .never,
    result_production: ResultProduction = .bounded_inline,
    /// 用户可见名(对齐 cc userFacingName):TUI 工具卡标题用它而非 registry 名。
    /// null = 用 name。如 WebSearch → "Web Search"(带空格)。
    display_name: ?[]const u8 = null,
    /// Swarm 门控工具(TeamCreate/TeamDelete/SendMessage):仅 --agent-teams 时进 advertised
    /// tool_defs(F5)。默认 false=常规工具不受门控。
    swarm_gated: bool = false,
    /// Only advertised when the active long-horizon treatment includes TinyKG.
    tinykg_gated: bool = false,
    /// Preview tools require their feature's explicit Host opt-in for advertisement and dispatch.
    preview_feature: ?@import("metacodes-ai").preview.Feature = null,
    /// 执行期必需的进程外可执行依赖。非 null 时 catalog 准入先探测可用性,
    /// 缺失则拒绝创建而不是广告后首调失败。
    runtime_dependency: ?RuntimeDependency = null,
    bash_search_fallback: bool = false,

    pub fn offeredIn(self: *const ToolEntry, offer: ToolOffer) bool {
        return self.registered() and self.previewAllowed(offer.preview) and
            (!self.swarm_gated or offer.agent_teams) and
            (!self.tinykg_gated or offer.tinykg);
    }

    pub fn registered(self: *const ToolEntry) bool {
        return !self.bash_search_fallback or searchToolsRegistered();
    }

    pub fn run(self: *const ToolEntry, ctx: *const ToolContext, args: []const u8) anyerror!ToolResultBody {
        if (!self.previewAllowed(ctx.preview)) return error.PreviewFeatureDisabled;
        return self.execute.run(ctx, args);
    }

    pub fn previewAllowed(self: *const ToolEntry, features: @import("metacodes-ai").preview.Features) bool {
        const feature = self.preview_feature orelse return true;
        return features.has(feature);
    }
};

pub const ToolOffer = struct {
    preview: @import("metacodes-ai").preview.Features = .none,
    agent_teams: bool = false,
    tinykg: bool = true,
};

pub const SEARCH_TOOLS = [_][]const u8{ "Glob", "Grep" };

pub fn searchToolsRegistered() bool {
    const bash_is_posix = switch (shell.detectBashTool().kind) {
        .sh, .bash, .busybox => true,
        .powershell, .cmd => false,
    };
    return !bash_is_posix and @import("metacodes-base").util.toolchain.ripgrepAvailable();
}

const SESSION_TASK_STATUS_VALUES: []const []const u8 = &.{ "pending", "in_progress", "completed", "deleted" };
const SESSION_TASK_UPDATE_PROPS: []const json.PropSpec = &.{
    json.PropSpec{ .name = "taskId", .type = "string", .description = "The id of the in-session task to update" },
    json.PropSpec{ .name = "status", .type = "string", .description = "New in-session status", .enum_values = SESSION_TASK_STATUS_VALUES },
    json.PropSpec{ .name = "subject", .type = "string", .description = "New subject (title)" },
    json.PropSpec{ .name = "description", .type = "string", .description = "New description" },
    json.PropSpec{ .name = "activeForm", .type = "string", .description = "New present-continuous form" },
    json.PropSpec{ .name = "owner", .type = "string", .description = "New owner (agent name)" },
    json.PropSpec{ .name = "addBlocks", .type = "array", .description = "Task ids that this task blocks", .items_type = "string" },
    json.PropSpec{ .name = "addBlockedBy", .type = "array", .description = "Task ids that block this task", .items_type = "string" },
};

const TASK_BASIS_PROP: json.PropSpec = .{ .name = "basis", .type = "string", .description = "Required with status=completed: the rule, requirement or instruction the conclusion rests on, quoted word for word, and where it is written (file, section, or the task statement)." };
const TASK_EVIDENCE_PROP: json.PropSpec = .{ .name = "evidence", .type = "string", .description = "Required with status=completed: what you actually observed that meets the basis (file contents, command output, figures), and where." };
const TASK_OVERTURNED_BY_PROP: json.PropSpec = .{ .name = "overturned_by", .type = "string", .description = "Required to reopen a closed task (status=pending or in_progress): the new evidence or rule text that overturns the recorded basis, quoted, and where it is." };
const TASK_CONCLUSION_PROP: json.PropSpec = .{ .name = "conclusion", .type = "string", .description = "Required with status=completed: the conclusion you reached. Required with failed or deleted: why the task is dropped." };

const TASK_VERIFICATION_PROP: json.PropSpec = .{
    .name = "verification",
    .type = "object",
    .description = "How completing this task is checked. When Bash is available the host refuses status=completed until this exact command has run through Bash in this session, in an earlier turn and after the last file change, and exited 0. Set it when creating the task or later with TaskUpdate, and replace it with TaskUpdate whenever the right check changes.",
    .object_props = &.{
        json.PropSpec{ .name = "criteria", .type = "string", .description = "What is checked and what result counts as passing, including the number for any limit (e.g. 'peak executor memory at most 1.2x the baseline')" },
        json.PropSpec{ .name = "command", .type = "string", .description = "Shell command that exits 0 only when the criteria hold, and non-zero otherwise, also when a value could not be measured. No unquoted ';', '|', '||', '&' or line break, because they hide the exit code; put a longer check in a script file" },
    },
    .object_required = &.{ "criteria", "command" },
};

const TaskVariant = struct { description: []const u8, prop_specs: []const json.PropSpec };

fn taskVariant(name: []const u8, tinykg: bool, preview: @import("metacodes-ai").preview.Features) ?TaskVariant {
    if (preview.task_verification) {
        inline for (.{ "TaskCreate", "TaskUpdate" }) |task_tool| {
            if (std.mem.eql(u8, name, task_tool)) return switch (tinykg) {
                inline else => |graph| switch (preview.task_evidence) {
                    inline else => |evidence| comptime withVerification(task_tool, graph, evidence),
                },
            };
        }
    }
    return if (preview.task_evidence) taskEvidenceVariant(name, tinykg) else null;
}

fn withVerification(comptime name: []const u8, comptime tinykg: bool, comptime evidence: bool) TaskVariant {
    const creating = std.mem.eql(u8, name, "TaskCreate");
    const base: TaskVariant = if (evidence)
        taskEvidenceVariant(name, tinykg).?
    else if (creating) .{
        .description = if (tinykg) descriptions.TASK_CREATE_TINYKG_DESC else descriptions.TASK_CREATE_SESSION_DESC,
        .prop_specs = builtinEntry(name).?.input_schema.prop_specs.?,
    } else .{
        .description = if (tinykg) descriptions.TASK_UPDATE_TINYKG_DESC else descriptions.TASK_UPDATE_SESSION_DESC,
        .prop_specs = if (tinykg) builtinEntry(name).?.input_schema.prop_specs.? else SESSION_TASK_UPDATE_PROPS,
    };
    return .{
        .description = base.description ++ if (creating) descriptions.TASK_CREATE_VERIFICATION_GUIDANCE else descriptions.TASK_UPDATE_VERIFICATION_GUIDANCE,
        .prop_specs = base.prop_specs ++ &[_]json.PropSpec{TASK_VERIFICATION_PROP},
    };
}

fn taskEvidenceVariant(name: []const u8, tinykg: bool) ?TaskVariant {
    if (std.mem.eql(u8, name, "TaskCreate")) return .{
        .description = if (tinykg) descriptions.TASK_CREATE_TINYKG_EVIDENCE_DESC else descriptions.TASK_CREATE_SESSION_EVIDENCE_DESC,
        .prop_specs = comptime builtinEntry("TaskCreate").?.input_schema.prop_specs.? ++ &[_]json.PropSpec{
            .{ .name = "objects", .type = "array", .description = "Create one task per listed object (for example one per claim, file or record), titled \"<subject>: <object>\" with the same description. At most 200.", .items_type = "string" },
        },
    };
    if (std.mem.eql(u8, name, "TaskUpdate")) return if (tinykg) .{
        .description = descriptions.TASK_UPDATE_TINYKG_EVIDENCE_DESC,
        .prop_specs = comptime &(withConclusion(builtinEntry("TaskUpdate").?.input_schema.prop_specs.?) ++ [_]json.PropSpec{ TASK_BASIS_PROP, TASK_EVIDENCE_PROP, TASK_OVERTURNED_BY_PROP }),
    } else .{
        .description = descriptions.TASK_UPDATE_SESSION_EVIDENCE_DESC,
        .prop_specs = SESSION_TASK_UPDATE_PROPS ++ &[_]json.PropSpec{ TASK_CONCLUSION_PROP, TASK_BASIS_PROP, TASK_EVIDENCE_PROP, TASK_OVERTURNED_BY_PROP },
    };
    if (std.mem.eql(u8, name, "TaskStop")) return .{
        .description = descriptions.TASK_STOP_EVIDENCE_DESC,
        .prop_specs = builtinEntry("TaskStop").?.input_schema.prop_specs.?,
    };
    return null;
}

fn withConclusion(comptime specs: []const json.PropSpec) [specs.len]json.PropSpec {
    var out = specs[0..specs.len].*;
    for (&out) |*spec| {
        if (std.mem.eql(u8, spec.name, TASK_CONCLUSION_PROP.name)) spec.* = TASK_CONCLUSION_PROP;
    }
    return out;
}

const MONITOR_EVENTS_PROP_SPECS: []const json.PropSpec = &.{
    .{ .name = "command", .type = "string", .description = "Shell command to run; each stdout line becomes an event" },
    .{ .name = "description", .type = "string", .description = "Short description of what is being monitored, shown in every event notification" },
    .{ .name = "timeout_ms", .type = "integer", .description = "Kill the monitor after this many milliseconds (default 300000, minimum 1000, maximum 3600000)" },
    .{ .name = "persistent", .type = "boolean", .description = "If true, run with no timeout for the session lifetime" },
};

comptime {
    @import("tools/sandbox_routes.zig").requireComplete(registry);
}

pub const registry: []const ToolEntry = &.{
    .{
        .name = "Read",
        .category = .read,
        .description = "Read a file from the local filesystem.",
        .describe_fn = descriptions.describeRead,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "file_path", .type = "string", .description = "The absolute path to the file to read" },
            .{ .name = "offset", .type = "integer", .description = "The line number to start reading from (1-based)" },
            .{ .name = "limit", .type = "integer", .description = "The number of lines to read" },
            .{ .name = "outline", .type = "boolean", .description = "Return a symbol outline (functions/types with line numbers) instead of file contents. Requires an installed language server for the file's language; falls back to normal reading otherwise, naming the reason when the language server is unavailable." },
        }, .required = &.{"file_path"} },
        .execute = .{ .legacy_inline = read_tool.execute },
        .replay = .read_only,
    },
    .{
        .name = "Write",
        .category = .write,
        .description = "Write a file to the local filesystem.",
        .describe_fn = descriptions.describeWrite,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "file_path", .type = "string", .description = "The absolute path to the file to write" },
            .{ .name = "content", .type = "string", .description = "The content to write to the file" },
        }, .required = &.{ "file_path", "content" } },
        .execute = .{ .legacy_inline = write_tool.execute },
        .result_production = .input_derived,
    },
    .{
        .name = "Edit",
        .category = .write,
        .description = "Performs exact string replacements in files.",
        .describe_fn = descriptions.describeEdit,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "file_path", .type = "string", .description = "The absolute path to the file to modify" },
            .{ .name = "old_string", .type = "string", .description = "The text to replace" },
            .{ .name = "new_string", .type = "string", .description = "The text to replace it with (must differ from old_string)" },
            .{ .name = "replace_all", .type = "boolean", .description = "Replace all occurrences of old_string (default false)" },
        }, .required = &.{ "file_path", "old_string", "new_string" } },
        .execute = .{ .legacy_inline = edit_tool.execute },
        .result_production = .input_derived,
    },
    .{
        .name = "ApplyPatch",
        .category = .write,
        .description = "Apply a codex-style patch envelope to add/delete/update/rename one or more files in a single call. The patch format uses '*** Begin Patch' / '*** End Patch' with '*** Add File:', '*** Delete File:', '*** Update File:' (and optional '*** Move to:') sections; update hunks use '@@' context markers plus ' '/'-'/'+' lines (no line numbers — context is located fuzzily). Transactional: if any hunk fails to apply, no files are written.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "patch", .type = "string", .description = "The full patch text, from '*** Begin Patch' to '*** End Patch'." },
        }, .required = &.{"patch"} },
        .execute = .{ .legacy_inline = apply_patch_tool.execute },
        .result_production = .input_derived,
    },
    .{
        .name = "Glob",
        .category = .read,
        .description = "Find files matching a glob pattern",
        .describe_fn = descriptions.describeGlob,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "pattern", .type = "string", .description = "The glob pattern to match files against (e.g. **/*.zig)" },
            .{ .name = "path", .type = "string", .description = "The directory to search in (defaults to cwd)" },
        }, .required = &.{"pattern"} },
        .execute = .{ .result_body = glob_tool.executeBody },
        .replay = .read_only,
        .result_production = .byte_zero_spool,
        .runtime_dependency = .ripgrep,
        .bash_search_fallback = true,
    },
    .{
        .name = "Grep",
        .category = .read,
        .description = "Search for patterns in files, or inside a recovered tool-result artifact, using ripgrep",
        .describe_fn = descriptions.describeGrep,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "pattern", .type = "string", .description = "The regular expression pattern to search for in file contents" },
            .{ .name = "path", .type = "string", .description = "File or directory to search in (defaults to cwd)" },
            .{ .name = "artifact_id", .type = "string", .description = "Search a recovered tool-result artifact instead of a path. Use the sha256 artifact_id from a truncated result to find the part you need in one call, rather than paging it with ReadArtifact. Mutually exclusive with path; output_mode must be content or count" },
            .{ .name = "glob", .type = "string", .description = "Glob pattern to filter files (e.g. *.zig)" },
            .{ .name = "type", .type = "string", .description = "File type to search (rg --type), e.g. zig, py, js" },
            .{ .name = "output_mode", .type = "string", .description = "Output mode", .enum_values = &.{ "content", "files_with_matches", "count" } },
            .{ .name = "-i", .type = "boolean", .description = "Case insensitive search" },
            .{ .name = "-n", .type = "boolean", .description = "Show line numbers (content mode)" },
            .{ .name = "multiline", .type = "boolean", .description = "Let patterns match across lines" },
            .{ .name = "head_limit", .type = "integer", .description = "Maximum output lines (default 250; 0 for no limit)" },
            .{ .name = "offset", .type = "integer", .description = "Output lines to skip before head_limit applies" },
        }, .required = &.{"pattern"} },
        .execute = .{ .result_body = grep_tool.executeBody },
        .replay = .read_only,
        .result_production = .byte_zero_spool,
        .runtime_dependency = .ripgrep,
        .bash_search_fallback = true,
    },
    .{
        .name = "CodeMap",
        .category = .read,
        .description = "Produce a structural outline of source code: functions, types, classes, " ++
            "constants with line numbers and signatures. Operates on SOURCE CODE only (not " ++
            "plain-text, config, JSON, or docs). Pass a file path for one file, or a glob (e.g. " ++
            "src/**/*) to map many files. Far cheaper than reading whole files when you only " ++
            "need to find where things are defined. Requires an installed language server " ++
            "(zls, pyright, typescript-language-server, gopls, rust-analyzer, clangd); when one " ++
            "is unavailable the output says so instead of appearing empty.",
        .describe_fn = descriptions.describeCodeMap,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "path", .type = "string", .description = "A file path OR a glob pattern (e.g. src/**/*)" },
        }, .required = &.{"path"} },
        .execute = .{ .result_body = code_map_tool.executeBody },
        .replay = .read_only,
        .result_production = .byte_zero_spool,
    },
    .{
        .name = "FindSymbol",
        .category = .read,
        .description = "Find where a symbol is DEFINED across the codebase (SOURCE CODE only). " ++
            "Returns definitions with " ++
            "file:line and signature. Use this to jump to a function/type/class definition by " ++
            "name when you don't know which file it lives in. Requires an installed language " ++
            "server (zls, pyright, typescript-language-server, gopls, rust-analyzer, clangd); an " ++
            "empty result is qualified when one is unavailable, so `[]` alone means not defined.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "name", .type = "string", .description = "The symbol name to find the definition of" },
            .{ .name = "kind", .type = "string", .description = "Optional kind filter", .enum_values = &.{ "function", "method", "struct", "enum", "union", "type", "constant", "variable", "class", "interface" } },
            .{ .name = "path", .type = "string", .description = "Optional directory/glob to scope the search (defaults to cwd)" },
        }, .required = &.{"name"} },
        .execute = .{ .result_body = find_symbol_tool.executeBody },
        .replay = .read_only,
        .result_production = .byte_zero_spool,
    },
    .{
        .name = "Bash",
        .category = .execute,
        .description = "Run shell commands for workspace searches, builds, tests, and Git.",
        .describe_fn = descriptions.describeBash,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "command", .type = "string", .description = "The command to execute" },
            .{ .name = "description", .type = "string", .description = "Clear, concise description of what this command does in 5-10 words" },
            .{ .name = "timeout", .type = "integer", .description = std.fmt.comptimePrint("Foreground timeout in milliseconds (default {d}, maximum {d})", .{ bash_tool.DEFAULT_TIMEOUT_MS, bash_tool.MAX_TIMEOUT_MS }) },
            .{ .name = "run_in_background", .type = "boolean", .description = "Set to true to run this command in the background" },
        }, .required = &.{"command"} },
        .execute = .{ .result_body = bash_tool.executeBody },
        .result_production = .byte_zero_spool,
    },
    .{
        .name = "BashOutput",
        .category = .read,
        .description = "A backgrounded job's exit is announced to you automatically; you do not need to call this in a loop. Read stdout/stderr and status of a backgrounded Bash job by job_id. Returns stdout/stderr chunks plus status (running|exited|killed). On a running job the call waits (default 30 seconds, maximum 600 seconds) until the job exits, or returns at once when unread output already fills the result (returned_on \"backlog\": page on with the cursors). until=\"output\" returns on the first unread byte instead (to stream a Monitor), until=\"quiet\" once output pauses for quiet_ms, until=\"pattern\" once output past the cursor contains pattern (pattern_match gives the channel and byte offset; pass it as *_since_byte to read from there; if the search could not reach the end in time, pattern_searched_to says where to resume it). Set wait_ms to 0 for a snapshot. returned_on names what ended the call. Back-to-back waiting polls that keep returning only a few bytes of a still-running job (a progress ticker) engage poll_guard: later waits ignore progress output and may run up to poll_guard.min_wait_ms even when wait_ms is shorter, and a page smaller than 256 bytes (a tiny max_bytes) no longer counts as full; page through a backlog with wait_ms 0. A pattern match ends any wait, guarded or not, and clears the guard's count. Omit stdout_since_byte/stderr_since_byte to continue from the last read, or pass an explicit offset to override it. Do not re-poll in a loop or sleep between polls: one BashOutput call waits for it. max_bytes caps a single read; omit it to get as much as the context budget allows (maximum 262144, and a large explicit value may still be reduced to fit that budget). To follow a long job, pass the previous stdout_next_offset/stderr_next_offset as the next stdout_since_byte/stderr_since_byte — those are the resume cursors. stdout_total_bytes/stderr_total_bytes report the file's current size, NOT a cursor: using them as one skips everything between what was shown and the end of the file. NOTE: if the command used shell redirection (>/>>/2>), the redirected output went to the file you named and BashOutput will not show it — Read that file directly.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "job_id", .type = "string", .description = "The id of the backgrounded Bash job to read" },
            .{ .name = "stdout", .type = "boolean", .description = "Include stdout (default true)" },
            .{ .name = "stderr", .type = "boolean", .description = "Include stderr (default true)" },
            .{ .name = "stdout_since_byte", .type = "integer", .description = "Read stdout starting at this byte offset" },
            .{ .name = "stderr_since_byte", .type = "integer", .description = "Read stderr starting at this byte offset" },
            .{ .name = "wait_ms", .type = "integer", .description = "How long a call on a running job may wait (default 30000 ms, 0 for an immediate snapshot, maximum 600000 ms); until decides what else ends the wait, and poll_guard may extend it" },
            .{ .name = "until", .type = "string", .description = "What ends the wait besides job exit and wait_ms: exit (default) waits for the job to finish; output returns on any unread byte; quiet returns once there is output and it has paused for quiet_ms; pattern returns once output past the cursor contains pattern. Giving only quiet_ms or only pattern implies its mode", .enum_values = bash_output_tool.UNTIL_VALUES },
            .{ .name = "quiet_ms", .type = "integer", .description = "With until quiet: how long output must pause before the call returns (default 2000 ms, minimum 200 ms, maximum 600000 ms)" },
            .{ .name = "pattern", .type = "string", .description = "With until pattern: literal text (not a regex, at most 256 bytes) to wait for in stdout/stderr past the read cursor; the result's pattern_match gives where it matched" },
            .{ .name = "max_bytes", .type = "integer", .description = "Maximum bytes per selected channel (1..262144). There is no fixed default: omit it and the cap is derived from the remaining context budget (24488 bytes on a 200K window, 7680 at the floor), which is usually what you want; a result carrying poll_guard reserves room for it and gets a little less. An explicit value is still capped at 262144 and is not raised above the budget-derived allowance" },
        }, .required = &.{"job_id"} },
        .execute = .{ .legacy_inline = bash_output_tool.execute },
        .replay = .read_only,
    },
    .{
        .name = "ReadArtifact",
        .category = .read,
        .description = "Read a bounded byte range from a recoverable tool-result artifact. Use this whenever a tool result reports it was truncated and names an artifact_id — re-running the tool costs a full round-trip and still will not return the omitted bytes. offset is zero-based bytes; limit is capped at 32768 and may be reduced further to fit the context budget, in which case next_offset carries the remainder. The result is always bounded and never spills recursively. A turn has a recovery allowance of half its result budget; calls beyond it return recovery_allowance_exhausted with the offset to resume from in the next turn.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "artifact_id", .type = "string", .description = "Content-addressed id in sha256:<64 lowercase hex> form" },
            .{ .name = "offset", .type = "integer", .description = "Zero-based byte offset (default 0)" },
            .{ .name = "limit", .type = "integer", .description = "Maximum bytes to return. Omit it to get as much as the context budget allows; an explicit value is capped at 32768 and may still be reduced to fit that budget. Either way next_offset carries whatever did not fit" },
        }, .required = &.{"artifact_id"} },
        .execute = .{ .legacy_inline = read_artifact_tool.execute },
        .replay = .read_only,
    },
    .{
        .name = "KillShell",
        .category = .read,
        .description = "Terminate a running backgrounded Bash job by job_id",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "job_id", .type = "string", .description = "The id of the backgrounded Bash job to terminate" },
        }, .required = &.{"job_id"} },
        .execute = .{ .legacy_inline = kill_shell_tool.execute },
    },
    .{
        .name = "Monitor",
        .category = .execute,
        .description = "Start a background monitor that runs a command and streams stdout line-by-line. Its exit is announced to you automatically. Use to watch logs, poll status, or react to file changes mid-conversation. Each stdout line is collected into a ring buffer readable via BashOutput(job_id, until=\"output\") as lines arrive; a plain BashOutput waits up to wait_ms for the monitor to exit. Stop with KillShell(job_id). Args: command (required), description (required, e.g. 'errors in /var/log/app.log'). Optional: persistent (default false; if true, no timeout).",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "command", .type = "string", .description = "Shell command to run; each stdout line becomes an event" },
            .{ .name = "description", .type = "string", .description = "Short description of what is being monitored" },
            .{ .name = "persistent", .type = "boolean", .description = "If true, run with no timeout for the session lifetime" },
        }, .required = &.{ "command", "description" } },
        .execute = .{ .legacy_inline = monitor_tool.execute },
    },
    .{
        .name = "NotebookEdit",
        .category = .write,
        .description = "Modify a Jupyter notebook (.ipynb) cell. Modes: replace (default) overwrites the cell's source; insert adds a new cell after target (or at start if no cell_id); delete removes the target cell. Args: notebook_path (required), new_source (required, may be empty for delete), cell_id (required for replace/delete; optional for insert), cell_type ('code' or 'markdown', required for insert), edit_mode.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "notebook_path", .type = "string", .description = "The absolute path to the .ipynb file" },
            .{ .name = "new_source", .type = "string", .description = "The new source for the cell (may be empty for delete)" },
            .{ .name = "cell_id", .type = "string", .description = "Target cell id (required for replace/delete)" },
            .{ .name = "cell_type", .type = "string", .description = "Cell type (required for insert)", .enum_values = &.{ "code", "markdown" } },
            .{ .name = "edit_mode", .type = "string", .description = "Edit mode", .enum_values = &.{ "replace", "insert", "delete" } },
        }, .required = &.{ "notebook_path", "new_source" } },
        .execute = .{ .legacy_inline = notebook_edit_tool.execute },
        .result_production = .input_derived,
    },
    .{
        .name = "EnterWorktree",
        .category = .execute,
        .description = "Enter an isolated git worktree. Pass `path` to switch into an existing worktree, OR pass `name` (and optional `base` branch) to create a new worktree under .metacodes/worktrees/<name>/. Changes the session's working directory. Returns {worktree, branch, entered, created}.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "name", .type = "string", .description = "Name for a new worktree to create" },
            .{ .name = "path", .type = "string", .description = "Path of an existing worktree to switch into" },
            .{ .name = "base", .type = "string", .description = "Base branch for a newly created worktree" },
        }, .required = &.{} },
        .execute = .{ .legacy_inline = worktree_tool.enterExecute },
    },
    .{
        .name = "ExitWorktree",
        .category = .execute,
        .description = "Exit the current worktree and return to the original directory. Args: action='keep' (leaves worktree and branch intact) or 'remove' (also deletes the worktree). Optional discard_changes=true to force-remove even with uncommitted changes.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "action", .type = "string", .description = "keep leaves worktree intact; remove deletes it", .enum_values = &.{ "keep", "remove" } },
            .{ .name = "discard_changes", .type = "boolean", .description = "Force-remove even with uncommitted changes" },
        }, .required = &.{"action"} },
        .execute = .{ .legacy_inline = worktree_tool.exitExecute },
    },
    .{
        .name = "ListMcpResourcesTool",
        .category = .read,
        .description = "List resources exposed by all connected MCP servers. Optional server arg to filter to a single server. Returns aggregated list of {server, uri, name, description, mimeType}. A server whose listing exceeds the result budget appears as {server, resource_list_artifact}, carrying the artifact envelope.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "server", .type = "string", .description = "Optional: filter to a single MCP server name" },
        }, .required = &.{} },
        .execute = .{ .result_body = mcp_resources_tool.listExecuteBody },
        .result_production = .byte_zero_spool,
    },
    .{
        .name = "ReadMcpResourceTool",
        .category = .read,
        .description = "Read a specific MCP resource by URI. Required: uri. Optional: server (hint for which connected server to query first; otherwise tries all). Returns the resource content as JSON. Content above the result budget is returned as an artifact envelope rather than inline; local storage failures (for example, a full session quota) are returned as structured errors with category `system_error` instead of `resource_not_found`. A `resource_not_found` response carries `last_err` plus a bounded `last_error_detail` from the last server.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "uri", .type = "string", .description = "The URI of the MCP resource to read" },
            .{ .name = "server", .type = "string", .description = "Optional: hint for which server to query first" },
        }, .required = &.{"uri"} },
        .execute = .{ .result_body = mcp_resources_tool.readExecuteBody },
        .result_production = .byte_zero_spool,
    },
    .{
        .name = "PushNotification",
        .category = .read,
        .description = "Send a desktop notification to pull the user's attention back to the session — e.g. a long task finished, or you need a decision before continuing. Use sparingly: only when there's a real chance the user stepped away. Keep message under 200 chars, one line. Args: message (required).",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "message", .type = "string", .description = "The notification body, under 200 chars, one line" },
        }, .required = &.{"message"} },
        .execute = .{ .legacy_inline = push_notification_tool.execute },
    },
    .{
        .name = "ScheduleWakeup",
        .category = .read,
        .description = "Schedule the next one-shot check-in for a requested task in this live session. Choose a delay from 60 to 3600 seconds, explain it, and pass the prompt to resume. A new call replaces the pending wakeup. Set stop to cancel it. Fixed schedules are managed separately with CronCreate, CronList and CronDelete via ToolSearch.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "delaySeconds", .type = "integer", .description = "Delay in seconds, clamped to 60..3600. Required unless stopping." },
            .{ .name = "prompt", .type = "string", .description = "Instructions for the next check-in. Required unless stopping." },
            .{ .name = "reason", .type = "string", .description = "Short reason for the chosen delay. Required unless stopping." },
            .{ .name = "noop", .type = "boolean", .description = "Whether this iteration found no change. Required unless stopping." },
            .{ .name = "stop", .type = "boolean", .description = "Cancel the pending dynamic wakeup in this session." },
        } },
        .execute = .{ .legacy_inline = cron_tool.wakeupExecute },
    },
    .{
        .name = "CronCreate",
        .category = .read,
        .description = "Schedule a prompt to fire at a future time. Recurring (cron) or one-shot (delaySeconds). Args: cron (5-field 'M H DoM Mon DoW', evaluated in local time; UTC if the system timezone is unavailable) OR delaySeconds; prompt (required); recurring (default true when cron is given; must be false or omitted with delaySeconds only). Session-scoped, fires when you return to the prompt. Returns job id.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "prompt", .type = "string", .description = "The prompt to enqueue at each fire time" },
            .{ .name = "cron", .type = "string", .description = "5-field cron expression 'M H DoM Mon DoW' in local time (UTC if the system timezone is unavailable)" },
            .{ .name = "delaySeconds", .type = "integer", .description = "One-shot delay in seconds (alternative to cron)" },
            .{ .name = "recurring", .type = "boolean", .description = "Fire repeatedly (default true) vs once" },
        }, .required = &.{"prompt"} },
        .execute = .{ .legacy_inline = cron_tool.createExecute },
    },
    .{
        .name = "CronDelete",
        .category = .read,
        .description = "Cancel a scheduled cron job by id.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "id", .type = "string", .description = "The id of the cron job to cancel" },
        }, .required = &.{"id"} },
        .execute = .{ .legacy_inline = cron_tool.deleteExecute },
    },
    .{
        .name = "CronList",
        .category = .read,
        .description = "List all scheduled cron jobs in this session.",
        .input_schema = .{ .type = "object", .prop_specs = &.{}, .required = &.{} },
        .execute = .{ .legacy_inline = cron_tool.listExecute },
    },
    .{
        .name = "WebFetch",
        .category = .read,
        .description = "Fetch a URL and return its text content (HTML stripped). Use for reading web pages, API docs, articles.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "url", .type = "string", .description = "The URL to fetch content from" },
            .{ .name = "prompt", .type = "string", .description = "Optional note about what you're looking for (currently NOT applied server-side — the full page text is returned for you to analyze directly)." },
        }, .required = &.{"url"} },
        .execute = .{ .result_body = web_fetch_tool.executeBody },
        .result_production = .byte_zero_spool,
    },
    .{
        .name = "AskUserQuestion",
        .category = .read,
        .description = "Ask the user a multiple-choice question. This is a possibly-unavailable interactive channel; if it fails, continue with a sensible default and explain. Use only when a decision genuinely belongs to the user and cannot be inferred from the request, code, or a reasonable default.",
        .input_schema = .{
            .type = "object",
            .prop_specs = &.{
                .{
                    .name = "questions",
                    .type = "array",
                    .description = "List of questions to ask the user (1-9). Prefer multiSelect when the user can pick several options for one question, rather than splitting into many single-select questions.",
                    // 嵌套 schema:每个 question 是对象,options 又是 {label,description} 对象数组。
                    .items_props = &.{
                        .{ .name = "question", .type = "string", .description = "The complete question to ask. Clear, specific, ends with '?'." },
                        .{ .name = "header", .type = "string", .description = "Very short label/chip for the question (max 12 chars)." },
                        .{
                            .name = "options",
                            .type = "array",
                            .description = "The available choices (2-4). Each a distinct option object.",
                            .items_props = &.{
                                .{ .name = "label", .type = "string", .description = "Display text the user selects. Concise (1-5 words)." },
                                .{ .name = "description", .type = "string", .description = "Explanation of what this option means / its trade-offs." },
                                .{ .name = "preview", .type = "string", .description = "Optional ASCII/markdown mockup shown side-by-side when this option is focused (single-select only). Use for layouts/code/diagram comparisons." },
                            },
                            .items_required = &.{ "label", "description" },
                        },
                        .{ .name = "multiSelect", .type = "boolean", .description = "Allow selecting multiple options instead of one. Default false." },
                    },
                    .items_required = &.{ "question", "header", "options" },
                },
            },
            .required = &.{"questions"},
        },
        .execute = .{ .legacy_inline = ask_user_tool.execute },
    },
    .{
        .name = "KgRemember",
        .category = .write,
        .description = "Persist a durable memory into the knowledge graph (survives across sessions). Use for SHORT ATOMIC facts: decisions made, user preferences/corrections, non-obvious project facts. Keep it short and structured; do NOT log transient task state. For long-form narrative use a memory markdown file instead (auto-imported into the same graph) — never store the same content both ways. Memories written while a task is in_progress are automatically linked to that task (provenance). The type taxonomy is a living ontology: as your understanding of the project deepens, prefer recording sharper type-specific facts over piling generic observations.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "text", .type = "string", .description = "The fact to remember. Short, self-contained; include Why when it is a correction or decision." },
            .{ .name = "kind", .type = "string", .description = "Memory type: decision | user_preference | module (a code module/component's responsibility or structure) | bug (a defect / wrong behavior) | observation (default, use only when none of the specific types fit). PREFER a specific type over observation — specific types make the memory retrievable by type." },
            .{ .name = "scope", .type = "string", .description = "project (default) | global — global only for cross-project user preferences" },
        }, .required = &.{"text"} },
        .execute = .{ .legacy_inline = kg_tools.executeRemember },
        .tinykg_gated = true,
    },
    .{
        .name = "KgRecall",
        .category = .read,
        .description = kg_retrieval.TOOL_DESCRIPTION,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "query", .type = "string", .description = kg_retrieval.QUERY_DESCRIPTION },
            .{ .name = "type", .type = "string", .description = kg_retrieval.TYPE_DESCRIPTION },
            .{
                .name = "lexical_plan",
                .type = "object",
                .description = kg_retrieval.PLAN_DESCRIPTION,
                .object_props = &.{
                    .{ .name = "schema_version", .type = "string", .enum_values = &.{"lexical-query-plan-v3"} },
                    .{ .name = "intent", .type = "string", .description = "Use enumeration for count/cardinality, exhaustive-list, all/every-match, or absence questions; one positive hit is not complete coverage.", .enum_values = &.{ "fact_lookup", "procedure_reuse", "task_recovery", "enumeration", "temporal", "causal", "entity", "other" } },
                    .{ .name = "stage", .type = "string", .enum_values = &.{ "seed", "semantic_expansion", "focused_refinement" } },
                    .{
                        .name = "variants",
                        .type = "array",
                        .items_props = &.{
                            .{ .name = "kind", .type = "string", .enum_values = &.{ "exact", "alias", "synonym", "paraphrase", "mechanism", "symptom", "outcome", "broader", "narrower", "relation", "type", "time" } },
                            .{ .name = "text", .type = "string", .description = "One compact lexical probe, 1-400 UTF-8 bytes." },
                        },
                        .items_required = &.{ "kind", "text" },
                    },
                },
                .object_required = &.{ "schema_version", "intent", "stage", "variants" },
            },
        }, .required = &.{ "query", "lexical_plan" } },
        .execute = .{ .legacy_inline = kg_tools.executeRecall },
        .tinykg_gated = true,
    },
    .{
        .name = "KgContext",
        .category = .read,
        .description = kg_retrieval.CONTEXT_DESCRIPTION,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "node_id", .type = "integer", .description = "Candidate node_id returned by KgRecall or a prior KgContext graph." },
            .{ .name = "limit", .type = "integer", .description = "Bounded neighboring-edge limit, 1-20 (default 12); the graph also includes the root node." },
            .{ .name = "text_offset", .type = "integer", .description = "Byte offset for paging long authoritative node text (default 0; use next_text_offset)." },
            .{ .name = "text_limit", .type = "integer", .description = "Maximum authoritative text bytes for this page, 4-12000 (default 6000; minimum fits one UTF-8 codepoint)." },
        }, .required = &.{"node_id"} },
        .execute = .{ .legacy_inline = kg_tools.executeContext },
        .tinykg_gated = true,
    },
    .{
        .name = "FormalAuditTask",
        .category = .read,
        .description = "Run a read-only, machine-checked audit of one bounded TinyKG task subgraph. Zig validates and hashes the real snapshot, invokes the deployment-pinned precompiled Lean kernel, verifies every verdict binding, and persists an engineering receipt. This does not mutate the graph and does not claim that reobserve/CAS/rollback are implemented. The checker path and SHA-256 are host configuration, never model arguments.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "root_task_id", .type = "integer", .description = "TinyKG root task id whose bounded task subgraph will be audited" },
        }, .required = &.{"root_task_id"} },
        .execute = .{ .legacy_inline = formal_task_audit.execute },
        .tinykg_gated = true,
    },
    .{
        .name = "TaskCreate",
        .category = .read,
        .description = "Create a task in the in-session task list. Returns the new task id. Use for multi-step work you want to track across turns.",
        .describe_fn = descriptions.describeTaskCreate,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "subject", .type = "string", .description = "A brief title for the task" },
            .{ .name = "description", .type = "string", .description = "What needs to be done" },
            .{ .name = "activeForm", .type = "string", .description = "Present-continuous form shown while in progress (e.g. 'Running tests')" },
        }, .required = &.{ "subject", "description" } },
        .execute = .{ .legacy_inline = task_tools.executeCreate },
    },
    .{
        .name = "TaskGet",
        .category = .read,
        .description = "Fetch a task by id. For persistent kg-* tasks this also returns a bounded TinyKG task_packet with parent objective, dependencies, evidence, truncation diagnostics and continuations. Call it after restart/compaction or whenever claim could not return a packet; do not work from the title alone.",
        .describe_fn = descriptions.describeTaskGet,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "taskId", .type = "string", .description = "The id of the task to fetch" },
        }, .required = &.{"taskId"} },
        .execute = .{ .legacy_inline = task_tools.executeGet },
    },
    .{
        .name = "TaskList",
        .category = .read,
        .description = "List the live task frontier. For kg-* tasks select only an open, ready, unclaimed leaf; then claim it with TaskUpdate status=in_progress before work. This is a summary/projection, so use TaskGet/task_packet for full recovery context.",
        .describe_fn = descriptions.describeTaskList,
        .input_schema = .{ .type = "object", .prop_specs = &.{}, .required = &.{} },
        .execute = .{ .legacy_inline = task_tools.executeList },
    },
    .{
        .name = "TaskUpdate",
        .category = .read,
        .description = "Update a task's status (pending/in_progress/completed/failed/deleted) and/or fields. For persistent kg-* tasks: claim with in_progress before work (the successful response contains the bounded task_packet); completed/failed are terminal while preserving the stable id; deleted is only a compatibility alias for failed. Set completed only after a check run in this session showed the result, and give that result as the conclusion; work that was not measured or could not be compared is not completed, so leave its task open. Add actual acts_on/uses/produces when known, then inspect the returned frontier.",
        .describe_fn = descriptions.describeTaskUpdate,
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "taskId", .type = "string", .description = "The id of the task to update" },
            .{ .name = "status", .type = "string", .description = "New status; failed is for persistent KG tasks", .enum_values = &.{ "pending", "in_progress", "completed", "failed", "deleted" } },
            .{ .name = "subject", .type = "string", .description = "New subject (title)" },
            .{ .name = "description", .type = "string", .description = "New description" },
            .{ .name = "activeForm", .type = "string", .description = "New present-continuous form" },
            .{ .name = "owner", .type = "string", .description = "New owner (agent name)" },
            .{ .name = "addBlocks", .type = "array", .description = "Task ids that this task blocks", .items_type = "string" },
            .{ .name = "addBlockedBy", .type = "array", .description = "Task ids that block this task", .items_type = "string" },
            .{ .name = "conclusion", .type = "string", .description = "On completion: one line with what was done and the result its check showed (used as closure evidence)." },
            .{ .name = "acts_on", .type = "array", .description = "On completion: objects/files/modules this task actually acted on (KG projection).", .items_type = "string" },
            .{ .name = "uses", .type = "array", .description = "On completion: methods/concepts/tools this task actually used (KG projection).", .items_type = "string" },
            .{ .name = "produces", .type = "array", .description = "On completion: artifacts/outputs this task produced (KG projection).", .items_type = "string" },
        }, .required = &.{"taskId"} },
        .execute = .{ .legacy_inline = task_tools.executeUpdate },
    },
    .{
        .name = "TaskStop",
        .category = .read,
        .description = "Stop a task by id. For a backgrounded agent job (agent_* id, or agent_job_id arg), requests termination of the running subagent. For a todo task id, marks it completed (shortcut for TaskUpdate status=completed, under the same condition: a check run in this session showed the result).",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "taskId", .type = "string", .description = "The task id (todo id or agent_* job id) to stop" },
            .{ .name = "agent_job_id", .type = "string", .description = "Alternative: the backgrounded agent job id to terminate" },
        }, .required = &.{"taskId"} },
        .execute = .{ .legacy_inline = task_tools.executeStop },
    },
    .{
        .name = "TaskOutput",
        .category = .read,
        .description = "Read a backgrounded Task subagent by agent_job_id. Omit since_byte to start at offset 0 and wait up to 30 seconds for the first output or terminal status; pass since_byte = previous output_next_offset to wait for incremental output. output_total_bytes is retained as the next cursor for compatibility; output_size_bytes reports the current total. When done, returns final_text + stop_reason. Args: agent_job_id (required), since_byte, max_bytes (optional).",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "agent_job_id", .type = "string", .description = "The backgrounded agent job id to read" },
            .{ .name = "since_byte", .type = "integer", .description = "Byte offset to poll from (previous output_next_offset)" },
            .{ .name = "max_bytes", .type = "integer", .description = "Max bytes to return this call (1..262144)" },
        }, .required = &.{"agent_job_id"} },
        .execute = .{ .legacy_inline = task_output_tool.execute },
    },
    .{
        .name = "Task",
        .category = .read,
        .description = "Launch a subagent in an isolated context to handle a side task. Each subagent starts with a fresh context — it cannot see this conversation, only the prompt you pass. Use for: high-volume operations (running tests, processing logs), parallel research, isolating exploration that would flood your context. Args: subagent_type (Explore/Plan/general-purpose/<custom>), description (3-5 word UI label), prompt (the delegation message). Optional: max_turns, model, run_in_background (true returns an agent_job_id immediately; poll with TaskOutput, stop with TaskStop).",
        .describe_fn = descriptions.describeTask,
        // 工具 name 必须保持 "Task"——这是模型 SFT 训练时学到的工具标识符,改名会降低
        // 模型识别/调用可靠性。用户看到的 "subagent" 概念在 UI 层(tool_card 预览)体现,
        // 不动工具 name。
        // schema required 只列**真正必需**的:subagent_type 缺省 general-purpose、
        // description 只是 UI 标签 → 都不是硬必需(agent.zig 有默认)。只有 prompt 缺会真失败。
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "prompt", .type = "string", .description = "The task/delegation message for the subagent" },
            .{ .name = "subagent_type", .type = "string", .description = "Agent type (Explore/Plan/general-purpose/custom); defaults to general-purpose" },
            .{ .name = "description", .type = "string", .description = "3-5 word UI label for the task" },
            .{ .name = "max_turns", .type = "integer", .description = "Max agent loop turns" },
            .{ .name = "model", .type = "string", .description = "Model override for the subagent" },
            .{ .name = "run_in_background", .type = "boolean", .description = "Run async; returns agent_job_id immediately" },
            .{ .name = "name", .type = "string", .description = "Spawn a persistent teammate with this name (requires an active team via TeamCreate) instead of a one-shot subagent. The teammate joins the team, works, then idles waiting for SendMessage." },
        }, .required = &.{"prompt"} },
        .execute = .{ .legacy_inline = agent_tool.execute },
    },
    .{
        .name = "TaskBatch",
        .category = .read,
        .description = "Fan out a batch of subagents in parallel: one subagent per item, each running the same prompt template with the item's fields substituted. Use `{field}` placeholders in prompt_template (e.g. \"Review the file {path} for {concern}\") and pass items as an array of objects. Prefer this over emitting many individual Task calls when running the SAME task over a list of inputs — it guarantees parallel fan-out, avoids repeating the prompt, and returns aggregated results. Runs up to 8 concurrently; max 32 items. Results are returned inline (not persisted); for long-running detached work use Task with run_in_background.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "prompt_template", .type = "string", .description = "Prompt with {field} placeholders substituted per item. {{ }} are literal braces." },
            .{ .name = "items", .type = "array", .description = "Array of objects; each spawns one subagent with the template filled from its fields.", .items_type = "object" },
            .{ .name = "subagent_type", .type = "string", .description = "Agent type for all items (Explore/Plan/general-purpose/custom); defaults to general-purpose" },
            .{ .name = "max_turns", .type = "integer", .description = "Max agent loop turns per subagent (default 20)" },
        }, .required = &.{ "prompt_template", "items" } },
        .execute = .{ .legacy_inline = task_batch_tool.execute },
    },
    .{
        // 兼容别名:某些上下文可能用 "Agent"。路由到同一 execute。主工具 name 是 "Task"
        // (SFT 锚点)。
        .name = "Agent",
        .category = .read,
        .description = "Alias for Task. Use Task with subagent_type instead. Routes to Task (subagent_type defaults to general-purpose).",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "prompt", .type = "string", .description = "The task/delegation message for the subagent" },
            .{ .name = "subagent_type", .type = "string", .description = "Agent type; defaults to general-purpose" },
            .{ .name = "description", .type = "string", .description = "3-5 word UI label for the task" },
        }, .required = &.{"prompt"} },
        .execute = .{ .legacy_inline = agent_tool.execute },
    },
    .{
        .name = "ToolSearch",
        .category = .read,
        .description = "Fetches schemas only for deferred tools whose names appear under # Deferred tools. NEVER call ToolSearch for a tool whose full schema is already present in the current tools list (including KgRecall); call that tool directly. Pass keywords to find a deferred tool, or `select:<deferred_tool_name>` to fetch a listed deferred tool by exact name. Returns matched deferred schemas; call a returned tool through CallTool.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "query", .type = "string", .description = "Keywords to find deferred tools, or `select:<deferred_tool_name>` for an exact name listed under # Deferred tools. Do not select an already-visible core tool." },
            .{ .name = "max_results", .type = "integer", .description = "Maximum number of results to return (default 5)" },
        }, .required = &.{"query"} },
        .execute = .{ .legacy_inline = tool_search_tool.execute },
    },
    .{
        .name = call_tool.NAME,
        .category = .read,
        .description = "Calls a deferred tool whose schema ToolSearch returned: pass its exact name and its arguments as a JSON object that follows that schema. Tools already in your tools list are called directly, not through CallTool.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "name", .type = "string", .description = "Exact name of the deferred tool, as ToolSearch returned it." },
            .{ .name = "arguments", .type = "object", .description = "The deferred tool's own arguments, following the schema ToolSearch returned." },
        }, .required = &.{ "name", "arguments" } },
        .execute = .{ .legacy_inline = call_tool.execute },
    },
    // WebSearch:普通函数工具(对齐 mecode)。execute 在隔离子请求里用 server tool 真搜,
    // 主请求只暴露此规整 schema——避免 server-tool 异形毒化后端。deferred(按需激活)。
    .{
        .name = "WebSearch",
        .category = .read,
        .description = "Searches the web and returns matching results. allowed_domains narrows the search scope; blocked_domains filters final returned results.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "query", .type = "string", .description = "The search query to use." },
            .{ .name = "allowed_domains", .type = "array", .description = "Restrict search results to these domains.", .items_type = "string" },
            .{ .name = "blocked_domains", .type = "array", .description = "Exclude these domains from final returned results.", .items_type = "string" },
        }, .required = &.{"query"} },
        .execute = .{ .legacy_inline = web_search_tool.execute },
        .display_name = "Web Search",
    },
    // ── Swarm(teams/teammates)。仅在 swarm-enabled(TUI lead)上下文注册;subagent/headless
    //    的 ToolContext.swarm=null → execute 返 SwarmUnavailable。deferred=false(lead 常驻)。
    .{
        .name = "TeamCreate",
        .category = .read,
        .description = "Create a team so you can delegate work to teammate agents that run in parallel and coordinate through a shared task list and mailbox. You become the team lead (not a teammate). One team per lead. After creating a team, spawn a teammate by calling the Task tool with a `name` argument (the team is implicit — one team per lead), then talk to teammates with SendMessage. Args: name (team name), description (optional).",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "name", .type = "string", .description = "Team name" },
            .{ .name = "description", .type = "string", .description = "Optional team description" },
        }, .required = &.{"name"} },
        .execute = .{ .legacy_inline = swarm_tools.executeTeamCreate },
        .swarm_gated = true,
    },
    .{
        .name = "TeamDelete",
        .category = .read,
        .description = "Delete the current team and clean up its directory. Refuses while any teammate is still active — shut teammates down first (SendMessage a shutdown request and wait for approval). Takes no arguments.",
        .input_schema = .{ .type = "object", .prop_specs = &.{}, .required = &.{} },
        .execute = .{ .legacy_inline = swarm_tools.executeTeamDelete },
        .swarm_gated = true,
    },
    .{
        .name = "SendMessage",
        .category = .read,
        .description = "Send a message to a teammate (or the team lead). Plain prose is delivered to the recipient's mailbox and injected into their turn. Args: to (teammate name, or \"*\" to broadcast to all teammates), message (the text), summary (optional 5-10 word preview). Your plain assistant text is NOT visible to teammates — you MUST use this tool to communicate with them.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "to", .type = "string", .description = "Recipient teammate name, or \"*\" to broadcast" },
            .{ .name = "message", .type = "string", .description = "The message text" },
            .{ .name = "summary", .type = "string", .description = "Optional 5-10 word preview shown in the UI" },
        }, .required = &.{ "to", "message" } },
        .execute = .{ .legacy_inline = swarm_tools.executeSendMessage },
        .swarm_gated = true,
    },
    .{
        // Issue #277: AgentCore's host-scheduled spawn. The CLI uses Task(name);
        // AgentCore cannot (Task is process-level, excluded from its Session
        // catalog), so the team surface offers this Session-owned tool. It
        // records a spawn request; the embedding Host creates the teammate.
        .name = "SpawnTeammate",
        .category = .read,
        .description = "Delegate work to a teammate agent that runs in parallel and coordinates through the shared mailbox. You are the team lead. The teammate is created by the host, joins the team, works on the task, then idles waiting for SendMessage. Args: name (the teammate's name), prompt (the task), agent_type (optional role). Talk to it afterwards with SendMessage.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "name", .type = "string", .description = "The teammate's name" },
            .{ .name = "prompt", .type = "string", .description = "The task for the teammate" },
            .{ .name = "agent_type", .type = "string", .description = "Optional role, e.g. general-purpose or explore" },
        }, .required = &.{ "name", "prompt" } },
        .execute = .{ .legacy_inline = swarm_tools.executeSpawnTeammate },
        .swarm_gated = true,
    },
    .{
        .name = "ExecuteCode",
        .category = .read,
        .preview_feature = .execute_code,
        .description = "Execute JavaScript in a persistent per-session context. Use top-level await tools.ToolName(args) to call tools from the current tools list, e.g. var data = await tools.Read({file_path:'/absolute/path'}); data. A deferred tool whose schema ToolSearch returned is called the same way by its exact name, without CallTool, e.g. await tools['mcp__server__tool'](args). Tools retain all permission, hook, sandbox and budget checks. Calls return Promises; await every call. JSON tool results become JS values; text stays a string; tool errors reject with Error.result. Global var/let/const declarations persist across successful calls. The last expression and console.log output are returned; intermediate values stay in the VM. No filesystem, process, network, imports, timers or TypeScript runtime. Up to 128 calls, 64 MiB heap and 64 KiB output. Calls are dispatched sequentially, including Promise.all. Use AskUserQuestion outside scripts. Failed evaluations reset the VM before its next use; tool side effects are retained. timeout_ms bounds JS and time between tools; running tools retain their own timeout/cancellation.",
        .input_schema = .{ .type = "object", .prop_specs = &.{
            .{ .name = "code", .type = "string", .description = "JavaScript source; top-level await and the last expression are supported. Maximum 256 KiB." },
            .{ .name = "timeout_ms", .type = "integer", .description = "JavaScript deadline in milliseconds, 1-120000; default 30000. Checked between host calls as well." },
        }, .required = &.{"code"}, .additional_properties = false },
        .execute = .{ .legacy_inline = @import("tools/execute_code.zig").execute },
    },
};

comptime {
    for (registry) |tool| {
        if (tool.result_production == .byte_zero_spool) switch (tool.execute) {
            .result_body => {},
            .legacy_inline => @compileError("byte-zero native tool must use ToolExecutor.result_body: " ++ tool.name),
        };
    }
}

/// 用户可见名(对齐 cc userFacingName):TUI 工具卡标题用。查 registry display_name,
/// 无则回退原名。tool_card / 底部 spinner 用它显示 `⏺ Web Search` 而非 `WebSearch`。
pub fn displayName(name: []const u8) []const u8 {
    if (getTool(name)) |t| {
        if (t.display_name) |d| return d;
    }
    return name;
}

pub fn builtinCategory(name: []const u8) ?permission_category.ToolCategory {
    const tool = getTool(name) orelse return null;
    return tool.category;
}

pub fn getTool(name: []const u8) ?*const ToolEntry {
    const tool = builtinEntry(name) orelse return null;
    return if (tool.registered()) tool else null;
}

pub fn builtinEntry(name: []const u8) ?*const ToolEntry {
    for (registry) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool;
    }
    return null;
}

/// 把单个工具序列化为 schema JSON(`{"name","description","input_schema":{...}}`)。
/// ToolSearch 用它把命中的 deferred 工具 schema 喂给模型。describe_fn 需 PromptContext,
/// ToolSearch 处无之 → 用静态 description(足够模型理解参数)。caller free。
pub fn toolSchemaJson(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const t = getTool(name) orelse return error.UnknownTool;
    const def = json.ToolDefinition{
        .name = t.name,
        .description = t.description,
        .input_schema = .{
            .type = t.input_schema.type,
            .prop_specs = t.input_schema.prop_specs,
            .properties = null,
            .required = t.input_schema.required,
            .additional_properties = t.input_schema.additional_properties,
        },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    try @import("metacodes-ai").api.request.serializeOneTool(def, &buf, allocator);
    return try buf.toOwnedSlice(allocator);
}

pub fn toToolDefinitions(allocator: std.mem.Allocator) ![]json.ToolDefinition {
    return toToolDefinitionsFull(allocator, null, null);
}

/// 合并静态 + 动态工具 + web_search server tool。`dyn` 为 null 时等价 toToolDefinitions。
/// 顺序：静态 → 动态（Skill/MCP）→ web_search。
pub fn toToolDefinitionsWithDyn(
    allocator: std.mem.Allocator,
    dyn: ?*const @import("tools/dynamic.zig").DynRegistry,
) ![]json.ToolDefinition {
    return toToolDefinitionsFull(allocator, dyn, null);
}

/// 查工具描述的 env override(slot "TOOL_DESC_<UPPER_NAME>")。命中返回 owned slice
/// (挂 allocator,同其它描述),否则 null。用于提示词 A/B:同一二进制热切工具描述。
fn overrideToolDesc(allocator: std.mem.Allocator, tool_name: []const u8) ?[]u8 {
    const prefix = "TOOL_DESC_";
    var slot_buf: [prefix.len + 64]u8 = undefined;
    if (tool_name.len > slot_buf.len - prefix.len) return null;
    @memcpy(slot_buf[0..prefix.len], prefix);
    for (tool_name, 0..) |c, i| slot_buf[prefix.len + i] = std.ascii.toUpper(c);
    const slot = slot_buf[0 .. prefix.len + tool_name.len];
    return @import("core/prompt_override.zig").lookup(allocator, slot);
}

/// 完整版：额外接收 PromptContext。非 null 时，有 describe_fn 的工具用动态长描述
/// （对应 cc 的 tool.prompt(ctx)）；否则回退静态 description。
/// 动态描述在 `allocator` 上分配（调用方用 arena，session 结束统一释放）。
pub fn toToolDefinitionsFull(
    allocator: std.mem.Allocator,
    dyn: ?*const @import("tools/dynamic.zig").DynRegistry,
    prompt_ctx: ?*const PromptContext,
) ![]json.ToolDefinition {
    var defs = try std.ArrayList(json.ToolDefinition).initCapacity(allocator, registry.len + 1);
    defer defs.deinit(allocator);

    const preview: @import("metacodes-ai").preview.Features = if (prompt_ctx) |pc| pc.preview else .none;
    const offer = ToolOffer{
        .preview = preview,
        .agent_teams = if (prompt_ctx) |pc| pc.agent_teams else false,
        .tinykg = if (prompt_ctx) |pc| pc.tinykg_enabled else true,
    };
    for (registry) |*tool| {
        if (!tool.offeredIn(offer)) continue;
        const monitor_events = preview.monitor_events and std.mem.eql(u8, tool.name, "Monitor");
        const task_variant = taskVariant(tool.name, offer.tinykg, preview);
        const desc: []const u8 = blk: {
            // env override(slot "TOOL_DESC_<UPPER_NAME>")优先于 describe_fn / 静态描述。
            // 用于提示词 A/B 实验:同一二进制按 env 切换工具描述,无需重编译。
            if (overrideToolDesc(allocator, tool.name)) |ov| break :blk ov;
            if (monitor_events) break :blk monitor_tool.EVENTS_DESCRIPTION;
            if (task_variant) |variant| break :blk variant.description;
            if (prompt_ctx) |pc| {
                if (tool.describe_fn) |df| break :blk try df(allocator, pc);
            }
            break :blk tool.description;
        };
        const prop_specs = if (task_variant) |variant|
            variant.prop_specs
        else if (!offer.tinykg and std.mem.eql(u8, tool.name, "TaskUpdate"))
            SESSION_TASK_UPDATE_PROPS
        else if (monitor_events)
            MONITOR_EVENTS_PROP_SPECS
        else
            tool.input_schema.prop_specs;
        try defs.append(allocator, .{
            .name = tool.name,
            .description = desc,
            .input_schema = .{
                .type = tool.input_schema.type,
                // 透传 comptime prop_specs（内置工具字段定义）。早先这里硬编码 null，
                // 把 registry 声明的 schema 全抹掉 → 模型只收到空 properties，触发
                // 空参/漏参风暴（TaskCreate MissingRequiredField 即此根因）。
                .prop_specs = prop_specs,
                .properties = null,
                .required = tool.input_schema.required,
                .additional_properties = tool.input_schema.additional_properties,
            },
        });
    }

    // 动态工具(Skill/MCP)按 name 排序后追加(对齐 cc:builtin 前缀稳定 + dyn 排序,
    // 这样增删一个 MCP 工具不会打乱其余顺序、击穿下游 prompt cache)。静态 registry
    // 是 comptime 固定序,不动(reorder 它本身就会击穿缓存)。
    if (dyn) |d| try appendDynamicDefinitions(&defs, allocator, d);

    // 注:不再发 Anthropic server-tool 形态的 web_search(异形对象毒化弱后端 function-calling,
    // 二分实证为根因)。WebSearch 改为普通函数工具(对齐 mecode),见 registry 里的 "WebSearch"
    // 条目;其 execute 在隔离子请求里用 server tool 真搜,主请求只暴露规整 schema。

    return try defs.toOwnedSlice(allocator);
}

pub fn appendDynamicDefinitions(
    defs: *std.ArrayList(json.ToolDefinition),
    allocator: std.mem.Allocator,
    dyn: *const @import("tools/dynamic.zig").DynRegistry,
) !void {
    const dyn_start = defs.items.len;
    try dyn.appendDefinitions(defs, allocator);
    std.sort.block(json.ToolDefinition, defs.items[dyn_start..], {}, struct {
        fn lt(_: void, a: json.ToolDefinition, b: json.ToolDefinition) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
}

/// 就地用新的 PromptContext 重写已有 defs 里"有 describe_fn"工具的 description。
/// 用于 subagent:父 defs 是用主对话 context 建的,subagent(尤其只读 Explore/Plan)
/// 需要不同描述(Bash 去 Git 段 + 加只读提醒)。新描述在 allocator 上分配(arena)。
/// 非 describe_fn 工具 / 动态 Skill / web_search 不动。
pub fn redescribeForContext(
    allocator: std.mem.Allocator,
    defs: []json.ToolDefinition,
    prompt_ctx: *const PromptContext,
) !void {
    for (defs) |*d| {
        if (builtinEntry(d.name)) |t| {
            if (std.mem.eql(u8, d.name, "TaskUpdate")) {
                d.input_schema.prop_specs = if (prompt_ctx.tinykg_enabled)
                    t.input_schema.prop_specs
                else
                    SESSION_TASK_UPDATE_PROPS;
            }
            if (prompt_ctx.preview.monitor_events and std.mem.eql(u8, d.name, "Monitor")) {
                d.description = monitor_tool.EVENTS_DESCRIPTION;
                d.input_schema.prop_specs = MONITOR_EVENTS_PROP_SPECS;
            }
            if (t.describe_fn) |df| {
                d.description = try df(allocator, prompt_ctx);
            }
            if (taskVariant(d.name, prompt_ctx.tinykg_enabled, prompt_ctx.preview)) |variant| {
                d.description = variant.description;
                d.input_schema.prop_specs = variant.prop_specs;
            }
        }
    }
}

pub fn executeTool(tool: *const ToolEntry, ctx: *const ToolContext, args: []const u8) anyerror![]u8 {
    var body = try tool.run(ctx, args);
    errdefer body.deinit(ctx.allocator);
    return (try body.takeModelBytes(ctx.allocator)).bytes;
}

/// Schema 层校验(对齐 cc 的 zod safeParse 层):执行前检查 input JSON 含所有 required
/// 字段。缺则返回字段具名错误(agent_loop 转 invalid_args 现场给模型)。
/// 这是工具自身 MissingX 检查之外的统一前置层——uniform + 在 dispatch 前拦,且对没写
/// 自检的工具也兜底。The field must be a top-level member (the same structural
/// lookup as `extractJsonArg`), not a substring found anywhere in the text.
pub fn validateRequired(name: []const u8, args: []const u8) anyerror!void {
    const t = getTool(name) orelse return; // 动态工具(MCP/Skill)走自己的校验
    const required = t.input_schema.required orelse return;
    for (required) |field| {
        if (util_json.topLevelField(args, field) == null) return missingRequiredFieldError(field);
    }
}

/// 把高频 schema 字段映射成稳定、可行动的错误码。无法枚举的动态字段仍用
/// MissingRequiredField 兜底；不要为了“更具体”拼运行时 error 名（Zig error set 是静态的）。
fn missingRequiredFieldError(field: []const u8) anyerror {
    if (std.mem.eql(u8, field, "file_path")) return error.MissingFilePath;
    if (std.mem.eql(u8, field, "path")) return error.MissingPath;
    if (std.mem.eql(u8, field, "command")) return error.MissingCommand;
    if (std.mem.eql(u8, field, "pattern")) return error.MissingPattern;
    if (std.mem.eql(u8, field, "content")) return error.MissingContent;
    if (std.mem.eql(u8, field, "old_string")) return error.MissingOldString;
    if (std.mem.eql(u8, field, "new_string")) return error.MissingNewString;
    if (std.mem.eql(u8, field, "prompt")) return error.MissingPrompt;
    if (std.mem.eql(u8, field, "prompt_template")) return error.MissingPromptTemplate;
    if (std.mem.eql(u8, field, "subject")) return error.MissingSubject;
    if (std.mem.eql(u8, field, "description")) return error.MissingDescription;
    if (std.mem.eql(u8, field, "taskId")) return error.MissingTaskId;
    if (std.mem.eql(u8, field, "agent_job_id")) return error.MissingAgentJobId;
    if (std.mem.eql(u8, field, "query")) return error.MissingQuery;
    if (std.mem.eql(u8, field, "url")) return error.MissingUrl;
    if (std.mem.eql(u8, field, "items")) return error.MissingItems;
    if (std.mem.eql(u8, field, "artifact_id")) return error.MissingArtifactId;
    return error.MissingRequiredField;
}

/// schema 类型层(对齐 cc zod 的类型校验维度):对 input JSON 中**已出现**的高风险字段,
/// 校验 JSON 值类型匹配(该传 int 传了 string 等)。缺失字段不在此层报(交 validateRequired)。
/// cc-zig 不引入 zod 等价框架,改用 per-tool 显式类型表 + 单点类型探测,只覆盖模型最易
/// 传错类型的字段(offset/limit/timeout=int, replace_all/run_in_background=bool)。
pub const FieldType = enum { string, integer, boolean };
const FieldSpec = struct { name: []const u8, ty: FieldType };

fn fieldSpecs(name: []const u8) []const FieldSpec {
    if (std.mem.eql(u8, name, "Read")) return &.{
        .{ .name = "file_path", .ty = .string },
        .{ .name = "offset", .ty = .integer },
        .{ .name = "limit", .ty = .integer },
    };
    if (std.mem.eql(u8, name, "Write")) return &.{
        .{ .name = "file_path", .ty = .string },
        .{ .name = "content", .ty = .string },
    };
    if (std.mem.eql(u8, name, "Edit")) return &.{
        .{ .name = "file_path", .ty = .string },
        .{ .name = "old_string", .ty = .string },
        .{ .name = "new_string", .ty = .string },
        .{ .name = "replace_all", .ty = .boolean },
    };
    if (std.mem.eql(u8, name, "Bash")) return &.{
        .{ .name = "command", .ty = .string },
        .{ .name = "timeout", .ty = .integer },
        .{ .name = "run_in_background", .ty = .boolean },
    };
    if (std.mem.eql(u8, name, "Grep")) return &.{
        .{ .name = "pattern", .ty = .string },
        .{ .name = "path", .ty = .string },
    };
    if (std.mem.eql(u8, name, "Glob")) return &.{
        .{ .name = "pattern", .ty = .string },
        .{ .name = "path", .ty = .string },
    };
    return &.{};
}

/// schema 类型层:已出现的声明字段值类型必须匹配,否则 error.InvalidFieldType
/// (→ invalid_args 给模型现场)。
pub fn validateTypes(name: []const u8, args: []const u8) error{InvalidFieldType}!void {
    for (fieldSpecs(name)) |spec| {
        const kind = jsonValueKind(args, spec.name) orelse continue; // 字段不存在 → 跳
        const ok = switch (spec.ty) {
            .string => kind == .string,
            .integer => kind == .number,
            .boolean => kind == .boolean,
        };
        if (!ok) return error.InvalidFieldType;
    }
}

const JsonKind = enum { string, number, boolean, null_, array, object };

/// The JSON type of the top-level member `key`, by the structural lookup
/// every executor uses (`util/json.topLevelField`).
fn jsonValueKind(args: []const u8, key: []const u8) ?JsonKind {
    const value = util_json.topLevelField(args, key) orelse return null;
    return switch (value[0]) {
        '"' => .string,
        '[' => .array,
        '{' => .object,
        't', 'f' => .boolean,
        'n' => .null_,
        '-', '0'...'9' => .number,
        else => null,
    };
}

/// 统一派发：先查静态注册表，未命中查 ctx.dyn_registry。
/// 找不到时先做 P0.6 弱模型工具名修复(归一化 + 模糊匹配),命中则改派到真工具;仍找不到
/// 返 error.UnknownTool —— 由 agent_loop 转 tool_error 给模型。
pub fn dispatch(ctx: *const ToolContext, name: []const u8, args: []const u8) anyerror!ToolDispatchOutcome {
    var outcome: ToolDispatchOutcome = undefined;
    try dispatchInto(&outcome, ctx, name, args);
    return outcome;
}

/// `dispatch` writing its outcome to `out`. In a function returning a
/// ToolDispatchOutcome, each `return error.X` would copy a 3.7 KiB constant,
/// one per error name (doc/PERF_MEMORY_PRINCIPLES.md §3g).
fn dispatchInto(out: *ToolDispatchOutcome, ctx: *const ToolContext, name: []const u8, args: []const u8) anyerror!void {
    // Defense in depth: agent_loop/tool_exec normally checks this first, but
    // dispatch is also a public L2 seam and dynamic tools can be called through
    // it directly.  Never let a guessed name bypass a child execution ceiling.
    if (ctx.execution_policy) |policy| {
        if (!policy.allowsInvocation(name, args)) return error.ToolPolicyDenied;
    }
    // An embedding Session's immutable directory is an authority boundary, not
    // a lookup hint. Do not fall through to the process-wide registry on miss.
    if (ctx.tool_dispatcher) |dispatcher| {
        out.* = try dispatcher.dispatch(ctx, name, args);
        return;
    }
    if (ctx.host_run) |host| {
        if (host.hostMeta(name) != null) {
            out.* = try host.session_tools.?.dispatch(ctx, name, args);
            return;
        }
    }
    if (getTool(name)) |t| {
        try validateRequired(name, args); // schema 层:缺 required 字段 → 早拦
        try validateTypes(name, args); // schema 层:字段类型不匹配 → 早拦
        out.* = .{ .ok = try t.run(ctx, args) };
        return;
    }
    if (ctx.dyn_registry) |dr| {
        if (dr.find(name)) |de| {
            out.* = .{ .ok = try de.execute(ctx, args) };
            return;
        }
    }
    // P0.6:弱模型幻觉工具名修复。**只**用确定性无损归一化(大小写/`-`/空格/CamelCase→snake/剥
    // `_tool` 尾缀)自动改派——这些是安全的等价变换。**不**用模糊编辑距离自动执行(那会把 "Wrote"
    // 静默路由到 Write 真跑,用更坏的错误替换诚实的 UnknownTool)。模糊匹配只在错误里当"你是不是
    // 想调 X?"的建议(见 tool_exec.zig 的 suggestToolName),由模型确认后自纠。
    if (resolveToolNameExact(ctx, name)) |repaired| {
        if (!std.mem.eql(u8, repaired, name)) {
            @import("metacodes-base").util.log.warn("tool", "工具名归一化: '{s}' → '{s}'", .{ name, repaired });
            if (getTool(repaired)) |t| {
                try validateRequired(repaired, args);
                try validateTypes(repaired, args);
                out.* = .{ .ok = try t.run(ctx, args) };
                return;
            }
            if (ctx.dyn_registry) |dr| {
                if (dr.find(repaired)) |de| {
                    out.* = .{ .ok = try de.execute(ctx, args) };
                    return;
                }
            }
        }
    }
    return error.UnknownTool;
}

/// Execute the only native operation allowed by an `admit_exact_edit` gate
/// result.  An embedding Session may implement a tool named Edit with
/// arbitrary semantics, so recovery cannot silently delegate to it.  Such a
/// Session fails closed and retains the outstanding recovery obligation.
pub fn dispatchProjectExactEdit(
    ctx: *const ToolContext,
    args: []const u8,
) anyerror!ToolDispatchOutcome {
    try admitProjectExactEdit(ctx, args);
    return .{ .ok = ToolResultBody.initInline(try edit_tool.execute(ctx, args)) };
}

/// The checks before `dispatchProjectExactEdit` runs the native Edit. Apart
/// from it so that its refusals are not literal `return error.X` in a function
/// returning a ToolDispatchOutcome (doc/PERF_MEMORY_PRINCIPLES.md §3g).
fn admitProjectExactEdit(ctx: *const ToolContext, args: []const u8) anyerror!void {
    if (ctx.project_edit_mode != .whole_file_exact)
        return error.ProjectExactEditNotAuthorized;
    if (ctx.execution_policy) |policy| {
        if (!policy.allowsInvocation("Edit", args))
            return error.ToolPolicyDenied;
    }
    if (ctx.tool_dispatcher != null)
        return error.ProjectExactEditNativeUnavailable;
    try validateRequired("Edit", args);
    try validateTypes("Edit", args);
}

pub fn unavailableMcpNotice(ctx: *const ToolContext, name: []const u8, allocator: std.mem.Allocator) ![]u8 {
    if (!std.mem.startsWith(u8, name, "mcp__")) return allocator.dupe(u8, "");
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const late = if (ctx.mcp_late) |probe| probe.late(arena_state.allocator()) else &.{};
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try @import("core/mcp_session.zig").writeNotice(&out.writer, ctx.mcp_unavailable, late);
    return out.toOwnedSlice();
}

/// 逗号分隔的所有真实工具名(静态 + dyn),供 UnknownTool 错误引导模型。caller free。
pub fn availableToolNames(ctx: *const ToolContext, allocator: std.mem.Allocator) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var it = ToolNameIter.init(ctx);
    var first = true;
    while (it.next()) |nm| {
        if (!first) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, nm);
        first = false;
    }
    return out.toOwnedSlice(allocator);
}

/// 确定性工具名归一化解析:把大小写/分隔符/CamelCase/`_tool` 尾缀走样的名字解析回真工具名。
/// **只做无损等价变换**——归一化后精确相等才算命中,绝不做模糊猜测(那是 suggestToolName 的活)。
/// 返回借用的真工具名(dispatch 作用域内有效),无精确匹配 → null。安全到可以自动改派执行。
pub fn resolveToolNameExact(ctx: *const ToolContext, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    var buf: [128]u8 = undefined;
    const norm = normalizeToolName(&buf, name) orelse return null;
    var it = ToolNameIter.init(ctx);
    while (it.next()) |real| {
        var rbuf: [128]u8 = undefined;
        if (normalizeToolName(&rbuf, real)) |rnorm| {
            if (std.mem.eql(u8, norm, rnorm) or normEqualsStripTool(norm, rnorm)) return real;
        }
    }
    return null;
}

/// 模糊建议:归一化解析不中时,用编辑距离相似度(≥0.7,对齐 hermes difflib cutoff)找最接近的真
/// 工具名——**仅供 UnknownTool 错误的"你是不是想调 X?"提示**,绝不自动执行(防把 "Wrote" 静默
/// 路由到 Write 真跑)。返回借用真工具名或 null。
pub fn suggestToolName(ctx: *const ToolContext, name: []const u8) ?[]const u8 {
    if (name.len == 0) return null;
    var best: ?[]const u8 = null;
    var best_score: f32 = 0.7;
    var it = ToolNameIter.init(ctx);
    while (it.next()) |real| {
        const score = similarity(name, real);
        if (score > best_score) {
            best_score = score;
            best = real;
        }
    }
    return best;
}

/// 归一化:小写 + `-`/空格→`_` + CamelCase 边界插 `_`。写入 buf,返回 slice;超长返 null。
fn normalizeToolName(buf: []u8, name: []const u8) ?[]const u8 {
    var n: usize = 0;
    for (name, 0..) |c, i| {
        if (c >= 'A' and c <= 'Z') {
            // CamelCase 边界 = **lower→Upper** 或 **digit→Upper** 过渡才插 `_`(用原文前一字符判定)。
            // 连续大写(缩写 "READ"/"HTML")不插——否则 "READ"→"r_e_a_d" 匹配不上 "read"。
            const prev = if (i > 0) name[i - 1] else 0;
            const boundary = (prev >= 'a' and prev <= 'z') or (prev >= '0' and prev <= '9');
            if (boundary and n > 0 and buf[n - 1] != '_') {
                if (n >= buf.len) return null;
                buf[n] = '_';
                n += 1;
            }
            if (n >= buf.len) return null;
            buf[n] = c - 'A' + 'a';
            n += 1;
        } else if (c == '-' or c == ' ') {
            if (n >= buf.len) return null;
            buf[n] = '_';
            n += 1;
        } else {
            if (n >= buf.len) return null;
            buf[n] = c;
            n += 1;
        }
    }
    return buf[0..n];
}

/// 剥掉 `_tool` 尾缀(≤2 次)后比较是否相等(a 或 b 任一剥后等于另一)。
fn normEqualsStripTool(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, stripToolSuffix(a), stripToolSuffix(b));
}

fn stripToolSuffix(s: []const u8) []const u8 {
    var cur = s;
    var rounds: u8 = 0;
    while (rounds < 2) : (rounds += 1) {
        if (std.mem.endsWith(u8, cur, "_tool")) {
            cur = cur[0 .. cur.len - 5];
        } else if (std.mem.endsWith(u8, cur, "tool") and cur.len > 4) {
            cur = cur[0 .. cur.len - 4];
        } else break;
    }
    return cur;
}

/// 遍历所有真实工具名(静态 registry + dyn_registry)。
const ToolNameIter = struct {
    ctx: *const ToolContext,
    static_idx: usize = 0,
    dyn_idx: usize = 0,

    fn init(ctx: *const ToolContext) ToolNameIter {
        return .{ .ctx = ctx };
    }
    fn next(self: *ToolNameIter) ?[]const u8 {
        if (self.ctx.tool_dispatcher) |dispatcher| {
            while (dispatcher.nameAt(self.static_idx)) |name| {
                self.static_idx += 1;
                if (self.ctx.execution_policy) |policy| {
                    if (!policy.allowsTool(name)) continue;
                }
                return name;
            }
            return null;
        }
        while (self.static_idx < registry.len) {
            if (!registry[self.static_idx].offeredIn(.{ .preview = self.ctx.preview, .agent_teams = true, .tinykg = true })) {
                self.static_idx += 1;
                continue;
            }
            const nm = registry[self.static_idx].name;
            self.static_idx += 1;
            if (self.ctx.execution_policy) |policy| {
                if (!policy.allowsTool(nm)) continue;
            }
            return nm;
        }
        if (self.ctx.dyn_registry) |dr| {
            while (dr.entryAt(self.dyn_idx)) |entry| {
                self.dyn_idx += 1;
                if (!entry.isLive()) continue;
                const nm = entry.name;
                if (self.ctx.execution_policy) |policy| {
                    if (!policy.allowsTool(nm)) continue;
                }
                return nm;
            }
        }
        return null;
    }
};

/// 大小写无关的相似度 [0,1]:1 - 归一化 Levenshtein 距离。对短工具名足够(hermes 用 difflib
/// SequenceMatcher,量级近似)。用栈上定长 DP 行(工具名 < 64)。
fn similarity(a: []const u8, b: []const u8) f32 {
    var abuf: [64]u8 = undefined;
    var bbuf: [64]u8 = undefined;
    if (a.len >= abuf.len or b.len >= bbuf.len) return 0;
    for (a, 0..) |c, i| abuf[i] = std.ascii.toLower(c);
    for (b, 0..) |c, i| bbuf[i] = std.ascii.toLower(c);
    const la = a.len;
    const lb = b.len;
    if (la == 0 and lb == 0) return 1;
    var prev: [65]usize = undefined;
    var curr: [65]usize = undefined;
    var j: usize = 0;
    while (j <= lb) : (j += 1) prev[j] = j;
    var i: usize = 1;
    while (i <= la) : (i += 1) {
        curr[0] = i;
        j = 1;
        while (j <= lb) : (j += 1) {
            const cost: usize = if (abuf[i - 1] == bbuf[j - 1]) 0 else 1;
            const del = prev[j] + 1;
            const ins = curr[j - 1] + 1;
            const sub = prev[j - 1] + cost;
            curr[j] = @min(del, @min(ins, sub));
        }
        @memcpy(prev[0 .. lb + 1], curr[0 .. lb + 1]);
    }
    const dist: f32 = @floatFromInt(prev[lb]);
    const maxlen: f32 = @floatFromInt(@max(la, lb));
    return 1.0 - dist / maxlen;
}

/// 工具是否可与同批工具并发执行(对齐 cc isConcurrencySafe)。
/// 安全 = 只读 + 不写任何共享态(或写的共享态已线程安全)。
///   Read(read_state 已加锁)/ReadArtifact/Glob/Grep/WebFetch/BashOutput → safe。
///   WebSearch 的静态分类仍保守为 unsafe；tool_exec 只有在 ToolContext 提供 per-call
///   provider factory 时才动态升级为 safe，并由专用 admission gate 限制并发为 2。
///   Write/Edit/Bash/Task*/NotebookEdit/MCP/Skill 等有副作用或写共享态 → unsafe。
/// 一期按工具名判定(cc 是 per-input;cc-zig 工具名足够,Bash 即便 readonly 也保守串行)。
pub fn isConcurrencySafe(name: []const u8) bool {
    const safe = [_][]const u8{ "Read", "ReadArtifact", "Glob", "Grep", "WebFetch", "BashOutput" };
    for (safe) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// per-input 并发安全判定（对齐 cc isConcurrencySafe(input)，toolOrchestration.ts）。
/// Tools that move the session's working root (packages/coding/src/tools/worktree.zig). A tool
/// call after one of them in the same response must not be started ahead of
/// it by the stream prefetch: it would run in the directory being left.
pub fn movesWorkingRoot(name: []const u8) bool {
    return std.mem.eql(u8, name, "EnterWorktree") or std.mem.eql(u8, name, "ExitWorktree");
}

/// 非 Bash 工具沿用 per-tool 名单（isConcurrencySafe）；Bash 与权限链免询问共用
/// permission/bash_readonly 的严格只读判定（完整词法、每段只读、无写重定向/替换/写选项）。
/// fail-closed：无法完整判定 → unsafe（串行）。
pub fn isConcurrencySafeInput(name: []const u8, input: []const u8) bool {
    if (!std.mem.eql(u8, name, "Bash")) return isConcurrencySafe(name);
    return bash_readonly.isReadonlyInput(input);
}

const bash_readonly = @import("metacodes-guard").permission.bash_readonly;

test "isConcurrencySafeInput: Bash readonly per-input" {
    // 静态分类保守；拥有独立 provider factory 时由 tool_exec 动态升级。
    try std.testing.expect(!isConcurrencySafe("WebSearch"));
    try std.testing.expect(isConcurrencySafe("WebFetch"));
    try std.testing.expect(isConcurrencySafe("Read"));
    try std.testing.expect(!isConcurrencySafe("Write"));
    try std.testing.expect(!isConcurrencySafe("Edit"));
    // 单命令只读 → safe(cmd 下一律串行;PowerShell 只认它自己的只读命令)
    const posix = bash_readonly.hostDialect() == .posix_sh;
    const not_cmd = bash_readonly.hostDialect() != .cmd;
    try std.testing.expectEqual(posix, isConcurrencySafeInput("Bash", "{\"command\":\"ls -la /tmp\"}"));
    try std.testing.expectEqual(not_cmd, isConcurrencySafeInput("Bash", "{\"command\":\"cat /etc/hosts\"}"));
    try std.testing.expectEqual(not_cmd, isConcurrencySafeInput("Bash", "{\"command\":\"git status\"}"));
    try std.testing.expectEqual(posix, isConcurrencySafeInput("Bash", "{\"command\":\"find . -name x\"}"));
    // 写/破坏类 → unsafe
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"rm -rf /\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"git push\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"npm install\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"mkdir x\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"find . -delete\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"sed -i s/a/b/ f\"}"));
}

test "isConcurrencySafeInput: Bash compound 按最危险段" {
    const not_cmd = bash_readonly.hostDialect() != .cmd;
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"ls && rm -rf x\"}"));
    try std.testing.expectEqual(not_cmd, isConcurrencySafeInput("Bash", "{\"command\":\"ls && cat f && git log\"}"));
    // JSON 转义的换行也是分隔符:判定看 unescape 后 shell 真正收到的字节。
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"ls\\nrm -rf x\"}"));
}

test "isConcurrencySafeInput: Bash 重定向/命令替换 → unsafe" {
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"cat a > b\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"cat a \\u003e b\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Bash", "{\"command\":\"echo $(rm x)\"}"));
}

test "isConcurrencySafeInput: wrapper 剥离后判 readonly" {
    const posix = bash_readonly.hostDialect() == .posix_sh;
    try std.testing.expectEqual(posix, isConcurrencySafeInput("Bash", "{\"command\":\"timeout 5 git status\"}"));
}

test "isConcurrencySafeInput: 非 Bash 工具沿用名单" {
    try std.testing.expect(isConcurrencySafeInput("Read", "{\"file_path\":\"/x\"}"));
    try std.testing.expect(isConcurrencySafeInput("ReadArtifact", "{}"));
    try std.testing.expect(!isConcurrencySafeInput("Write", "{\"file_path\":\"/x\",\"content\":\"y\"}"));
    try std.testing.expect(!isConcurrencySafeInput("Edit", "{\"file_path\":\"/x\"}"));
}

test "builtin permission categories cover the registry and preserve legacy behavior" {
    const expected = std.StaticStringMap(permission_category.ToolCategory).initComptime(.{
        .{ "Read", .read },
        .{ "Write", .write },
        .{ "Edit", .write },
        .{ "Glob", .read },
        .{ "Grep", .read },
        .{ "ApplyPatch", .write },
        .{ "CodeMap", .read },
        .{ "FindSymbol", .read },
        .{ "Bash", .execute },
        .{ "BashOutput", .read },
        .{ "ReadArtifact", .read },
        .{ "KillShell", .read },
        .{ "Monitor", .execute },
        .{ "NotebookEdit", .write },
        .{ "EnterWorktree", .execute },
        .{ "ExitWorktree", .execute },
        .{ "ListMcpResourcesTool", .read },
        .{ "ReadMcpResourceTool", .read },
        .{ "PushNotification", .read },
        .{ "ScheduleWakeup", .read },
        .{ "CronCreate", .read },
        .{ "CronDelete", .read },
        .{ "CronList", .read },
        .{ "WebFetch", .read },
        .{ "AskUserQuestion", .read },
        .{ "KgRemember", .write },
        .{ "KgRecall", .read },
        .{ "KgContext", .read },
        .{ "FormalAuditTask", .read },
        .{ "TaskCreate", .read },
        .{ "TaskGet", .read },
        .{ "TaskList", .read },
        .{ "TaskUpdate", .read },
        .{ "TaskStop", .read },
        .{ "TaskOutput", .read },
        .{ "Task", .read },
        .{ "TaskBatch", .read },
        .{ "Agent", .read },
        .{ "ToolSearch", .read },
        .{ "CallTool", .read },
        .{ "WebSearch", .read },
        .{ "TeamCreate", .read },
        .{ "TeamDelete", .read },
        .{ "SendMessage", .read },
        .{ "SpawnTeammate", .read },
        .{ "ExecuteCode", .read },
    });
    try std.testing.expectEqual(@as(usize, 46), registry.len);
    try std.testing.expectEqual(expected.keys().len, registry.len);
    for (registry) |entry| {
        const category = expected.get(entry.name) orelse return error.UnexpectedBuiltin;
        try std.testing.expectEqual(category, entry.category);
        if (entry.registered()) try std.testing.expectEqual(category, builtinCategory(entry.name).?);
        try std.testing.expectEqual(permission_category.getToolCategory(entry.name), entry.category);
    }
    try std.testing.expectEqual(@as(?permission_category.ToolCategory, null), builtinCategory("UnknownTool"));
    try std.testing.expectEqual(@as(?permission_category.ToolCategory, null), builtinCategory("write"));
    inline for (@typeInfo(ToolEntry).@"struct".fields) |field| {
        if (comptime std.mem.eql(u8, field.name, "category")) {
            try std.testing.expect(field.default_value_ptr == null);
        }
    }
}

test "getTool by name" {
    try std.testing.expect(getTool("Read") != null);
    try std.testing.expect(getTool("Write") != null);
    try std.testing.expect(getTool("Edit") != null);
    try std.testing.expect(getTool("Bash") != null);
    try std.testing.expect(getTool("BashOutput") != null);
    try std.testing.expect(getTool("KillShell") != null);
    try std.testing.expect(getTool("WebFetch") != null);
    try std.testing.expect(getTool("AskUserQuestion") != null);
    try std.testing.expect(getTool("EnterPlanMode") == null);
    try std.testing.expect(getTool("ExitPlanMode") == null);
    try std.testing.expect(getTool("TaskCreate") != null);
    try std.testing.expect(getTool("TaskGet") != null);
    try std.testing.expect(getTool("TaskList") != null);
    try std.testing.expect(getTool("TaskUpdate") != null);
    try std.testing.expect(getTool("TaskStop") != null);
    try std.testing.expect(getTool("Agent") != null);
    try std.testing.expect(getTool("Task") != null);
    try std.testing.expect(getTool("NonExistent") == null);
    try std.testing.expect(getTool("web_search") == null);
}

test "toToolDefinitions keeps every builtin resident and always offers ToolSearch and CallTool" {
    const defs = try toToolDefinitions(std.testing.allocator);
    defer std.testing.allocator.free(defs);
    var non_gated: usize = 0;
    for (registry) |t| {
        if (t.registered() and !t.swarm_gated and t.preview_feature == null) non_gated += 1;
    }
    try std.testing.expect(defs.len == non_gated);
    // WebSearch 作为普通函数工具在 registry 里,带 input_schema、无 server_type。
    var found_ws = false;
    var found_tool_search = false;
    var found_call_tool = false;
    for (defs) |d| {
        if (std.mem.eql(u8, d.name, "WebSearch")) {
            found_ws = true;
            try std.testing.expect(d.server_type == null);
        }
        // 绝不应再出现 server-tool 形态的 web_search。
        try std.testing.expect(!std.mem.eql(u8, d.name, "web_search"));
        if (std.mem.eql(u8, d.name, "ToolSearch")) found_tool_search = true;
        if (std.mem.eql(u8, d.name, "CallTool")) found_call_tool = true;
    }
    try std.testing.expect(found_ws);
    try std.testing.expect(found_tool_search);
    try std.testing.expect(found_call_tool);
}

fn collectArraysWithoutItems(
    arena: std.mem.Allocator,
    value: std.json.Value,
    path: []const u8,
    out: *std.ArrayList(u8),
) !void {
    switch (value) {
        .object => |object| {
            if (object.get("type")) |ty| {
                const is_array = switch (ty) {
                    .string => |s| std.mem.eql(u8, s, "array"),
                    .array => |types| for (types.items) |t| {
                        if (t == .string and std.mem.eql(u8, t.string, "array")) break true;
                    } else false,
                    else => false,
                };
                if (is_array and object.get("items") == null) {
                    try out.appendSlice(arena, path);
                    try out.append(arena, '\n');
                }
            }
            var it = object.iterator();
            while (it.next()) |entry| {
                const child = try std.fmt.allocPrint(arena, "{s}.{s}", .{ path, entry.key_ptr.* });
                try collectArraysWithoutItems(arena, entry.value_ptr.*, child, out);
            }
        },
        .array => |items| for (items.items, 0..) |item, i| {
            const child = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ path, i });
            try collectArraysWithoutItems(arena, item, child, out);
        },
        else => {},
    }
}

test "every builtin tool schema declares items for each array at any depth" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const skill_tool = @import("skills/runtime/model_tool.zig");

    const Named = struct { name: []const u8, schema: json.InputSchema };
    var schemas: std.ArrayList(Named) = .empty;
    for (registry) |tool| try schemas.append(arena, .{ .name = tool.name, .schema = tool.input_schema });
    try schemas.append(arena, .{ .name = "TaskUpdate(session)", .schema = .{ .prop_specs = SESSION_TASK_UPDATE_PROPS } });
    try schemas.append(arena, .{ .name = "Monitor(monitor_events)", .schema = .{ .prop_specs = MONITOR_EVENTS_PROP_SPECS } });
    try schemas.append(arena, .{ .name = skill_tool.TOOL_NAME, .schema = .{ .prop_specs = &skill_tool.INPUT_PROPERTIES } });

    const offer_pc = PromptContext{ .preview = @import("metacodes-ai").preview.Features.all, .agent_teams = true };
    for (try toToolDefinitionsFull(arena, null, &offer_pc)) |def| try schemas.append(arena, .{ .name = def.name, .schema = def.input_schema });

    var missing: std.ArrayList(u8) = .empty;
    for (schemas.items) |named| {
        var buf: std.ArrayList(u8) = .empty;
        try @import("metacodes-ai").api.request.serializeInputSchema(named.schema, &buf, arena);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, buf.items, .{});
        try collectArraysWithoutItems(arena, parsed, named.name, &missing);
    }
    try std.testing.expectEqualStrings("", missing.items);
}

fn monitorDefinition(defs: []const json.ToolDefinition) !json.ToolDefinition {
    for (defs) |d| if (std.mem.eql(u8, d.name, "Monitor")) return d;
    return error.MonitorNotAdvertised;
}

test "Monitor schema and description stay byte-identical unless monitor_events is enabled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const legacy_description = "Start a background monitor that runs a command and streams stdout line-by-line. Its exit is announced to you automatically. Use to watch logs, poll status, or react to file changes mid-conversation. Each stdout line is collected into a ring buffer readable via BashOutput(job_id, until=\"output\") as lines arrive; a plain BashOutput waits up to wait_ms for the monitor to exit. Stop with KillShell(job_id). Args: command (required), description (required, e.g. 'errors in /var/log/app.log'). Optional: persistent (default false; if true, no timeout).";
    const legacy_props = [_][3][]const u8{
        .{ "command", "string", "Shell command to run; each stdout line becomes an event" },
        .{ "description", "string", "Short description of what is being monitored" },
        .{ "persistent", "boolean", "If true, run with no timeout for the session lifetime" },
    };
    const others = @import("metacodes-ai").preview.Features.all.with(.monitor_events, false);
    for ([_]@import("metacodes-ai").preview.Features{ .none, others }) |preview| {
        const pc = PromptContext{ .preview = preview };
        const defs = try toToolDefinitionsFull(a, null, &pc);
        const monitor = try monitorDefinition(defs);
        try std.testing.expectEqualStrings(legacy_description, monitor.description);
        const props = monitor.input_schema.prop_specs.?;
        try std.testing.expectEqual(legacy_props.len, props.len);
        for (legacy_props, props) |expected, actual| {
            try std.testing.expectEqualStrings(expected[0], actual.name);
            try std.testing.expectEqualStrings(expected[1], actual.type);
            try std.testing.expectEqualStrings(expected[2], actual.description);
        }
        try std.testing.expectEqualDeep(@as(?[]const []const u8, &.{ "command", "description" }), monitor.input_schema.required);
    }

    const pc = PromptContext{ .preview = .{ .monitor_events = true } };
    const defs = try toToolDefinitionsFull(a, null, &pc);
    const monitor = try monitorDefinition(defs);
    try std.testing.expectEqualStrings(monitor_tool.EVENTS_DESCRIPTION, monitor.description);
    var has_timeout = false;
    for (monitor.input_schema.prop_specs.?) |prop| {
        if (std.mem.eql(u8, prop.name, "timeout_ms")) has_timeout = true;
    }
    try std.testing.expect(has_timeout);
}

test "Task tool definitions change only while task_evidence or task_verification is enabled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Features = @import("metacodes-ai").preview.Features;
    for ([_]bool{ true, false }) |tinykg| {
        const plain = try toToolDefinitionsFull(a, null, &.{ .tinykg_enabled = tinykg });
        const others = try toToolDefinitionsFull(a, null, &.{ .tinykg_enabled = tinykg, .preview = Features.all.with(.task_evidence, false).with(.task_verification, false) });
        for ([_]Features{ .{ .task_evidence = true }, .{ .task_verification = true }, .{ .task_evidence = true, .task_verification = true } }) |preview| {
            const enabled = try toToolDefinitionsFull(a, null, &.{ .tinykg_enabled = tinykg, .preview = preview });
            const redescribed = try toToolDefinitionsFull(a, null, &.{ .tinykg_enabled = tinykg });
            try redescribeForContext(a, redescribed, &.{ .tinykg_enabled = tinykg, .preview = preview });
            for ([_]struct { tool: []const u8, evidence_field: []const u8 }{
                .{ .tool = "TaskCreate", .evidence_field = "objects" },
                .{ .tool = "TaskUpdate", .evidence_field = "overturned_by" },
            }) |case| {
                const definition = definitionNamed(enabled, case.tool);
                try std.testing.expectEqualDeep(definitionNamed(plain, case.tool), definitionNamed(others, case.tool));
                try std.testing.expectEqualDeep(definition, definitionNamed(redescribed, case.tool));
                for ([_][]const u8{ case.evidence_field, "verification" }) |field| {
                    try std.testing.expect(!hasProp(definitionNamed(plain, case.tool), field));
                }
                try std.testing.expectEqual(preview.task_evidence, hasProp(definition, case.evidence_field));
                try std.testing.expectEqual(preview.task_verification, hasProp(definition, "verification"));
                for (definition.input_schema.prop_specs.?, 0..) |prop, index| {
                    for (definition.input_schema.prop_specs.?[0..index]) |earlier| {
                        try std.testing.expect(!std.mem.eql(u8, earlier.name, prop.name));
                    }
                }
            }
        }
    }
}

fn definitionNamed(defs: []const json.ToolDefinition, name: []const u8) json.ToolDefinition {
    for (defs) |def| if (std.mem.eql(u8, def.name, name)) return def;
    unreachable;
}

fn hasProp(def: json.ToolDefinition, name: []const u8) bool {
    for (def.input_schema.prop_specs.?) |prop| if (std.mem.eql(u8, prop.name, name)) return true;
    return false;
}

test "toToolDefinitionsWithDyn appends dynamic tools after static (no server-tool web_search)" {
    const dyn_mod = @import("tools/dynamic.zig");
    var dyn = dyn_mod.DynRegistry.init(std.testing.allocator);
    defer dyn.deinit();
    const dummy = struct {
        fn exec(_: *const ToolContext, _: []const u8, _: ?*anyopaque) anyerror![]u8 {
            return std.testing.allocator.dupe(u8, "dummy");
        }
    }.exec;
    try dyn.register("MySkill", "a skill", &.{}, dummy, null, false);

    const defs = try toToolDefinitionsWithDyn(std.testing.allocator, &dyn);
    defer std.testing.allocator.free(defs);

    var non_gated: usize = 0;
    for (registry) |t| {
        if (t.registered() and !t.swarm_gated and t.preview_feature == null) non_gated += 1;
    }
    try std.testing.expect(defs.len == non_gated + 1);
    // 动态工具在末尾。
    try std.testing.expectEqualStrings("MySkill", defs[defs.len - 1].name);
}

test "dispatch finds static tool" {
    const ctx = ToolContext.simple(std.testing.allocator);
    // schema 层(validateRequired)先于工具自身校验，但错误仍指出具体缺失字段。
    try std.testing.expectError(error.MissingFilePath, dispatch(&ctx, "Read", "{}"));
    // 带 file_path 但工具内部其它校验:走到工具自身(此处文件不存在 → 工具错误,非 schema 层)。
    try std.testing.expectError(error.FileNotFound, dispatch(&ctx, "Read", "{\"file_path\":\"/no/such/file/xyz123\"}"));
}

test "schema validation returns actionable field-specific errors" {
    const ctx = ToolContext.simple(std.testing.allocator);
    try std.testing.expectError(error.MissingPrompt, dispatch(&ctx, "Task", "{}"));
    try std.testing.expectError(error.MissingSubject, dispatch(&ctx, "TaskCreate", "{}"));
    try std.testing.expectError(
        error.MissingDescription,
        dispatch(&ctx, "TaskCreate", "{\"subject\":\"inspect\"}"),
    );
    try std.testing.expectError(error.MissingTaskId, dispatch(&ctx, "TaskUpdate", "{}"));
}

test "dispatch falls back to dyn_registry" {
    const dyn_mod = @import("tools/dynamic.zig");
    var dyn = dyn_mod.DynRegistry.init(std.testing.allocator);
    defer dyn.deinit();
    const echo = struct {
        fn exec(_: *const ToolContext, args: []const u8, _: ?*anyopaque) anyerror![]u8 {
            return std.testing.allocator.dupe(u8, args);
        }
    }.exec;
    try dyn.register("Echo", "echoes input", &.{}, echo, null, false);

    var ctx = ToolContext.simple(std.testing.allocator);
    ctx.dyn_registry = &dyn;
    var out = try dispatch(&ctx, "Echo", "hello");
    defer out.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hello", out.ok.@"inline".bytes);
}

test "ToolExecutor result_body preserves a native byte-zero artifact receipt" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    const root = root_buffer[0..root_len];
    const Native = struct {
        fn execute(ctx: *const ToolContext, args: []const u8) anyerror!ToolResultBody {
            var spool = try @import("metacodes-guard").core.tool_result_artifact.Spool.begin(ctx.allocator, ctx.artifact_root);
            defer spool.deinit();
            try spool.write("native-head-");
            try spool.write(args);
            try spool.write("-native-tail");
            return ToolResultBody.fromCompletedSpool(
                try spool.finish(),
                .text_utf8,
            );
        }
    };
    const executor = ToolExecutor{ .result_body = Native.execute };
    var ctx = ToolContext{ .allocator = allocator, .artifact_root = root };
    var body = try executor.run(&ctx, "streamed");
    defer body.deinit(allocator);
    try std.testing.expect(body == .artifact);
    var recovered = try @import("metacodes-guard").core.tool_result_artifact.readChunk(
        allocator,
        root,
        body.artifact.stored.id(),
        0,
        64,
    );
    defer recovered.deinit();
    try std.testing.expectEqualStrings("native-head-streamed-native-tail", recovered.bytes);
}

test "native byte-zero roster is declared and wired through typed executors" {
    const expected = [_][]const u8{
        "Glob",
        "Grep",
        "CodeMap",
        "FindSymbol",
        "Bash",
        "ListMcpResourcesTool",
        "ReadMcpResourceTool",
        "WebFetch",
    };
    var observed: usize = 0;
    for (registry) |tool| {
        if (tool.result_production != .byte_zero_spool) continue;
        observed += 1;
        var named = false;
        for (expected) |name| if (std.mem.eql(u8, name, tool.name)) {
            named = true;
            break;
        };
        try std.testing.expect(named);
        try std.testing.expect(tool.execute == .result_body);
    }
    try std.testing.expectEqual(expected.len, observed);
}

test "dispatch returns UnknownTool when missing everywhere" {
    var ctx = ToolContext.simple(std.testing.allocator);
    try std.testing.expectError(error.UnknownTool, dispatch(&ctx, "NoSuchTool", "{}"));
}

test "Glob and Grep are registered only when the Bash tool runs PowerShell or cmd and ripgrep resolves" {
    const toolchain = @import("metacodes-base").util.toolchain;
    defer shell.test_bash_tool_override = null;
    toolchain.test_ripgrep_override = true;
    defer toolchain.test_ripgrep_override = null;
    var ctx = ToolContext.simple(std.testing.allocator);
    ctx.cwd_abs = ".";
    const cases = [_]struct { kind: shell.ShellType, registered: bool }{
        .{ .kind = .sh, .registered = false },
        .{ .kind = .bash, .registered = false },
        .{ .kind = .powershell, .registered = true },
        .{ .kind = .cmd, .registered = true },
    };
    for (cases) |case| {
        shell.test_bash_tool_override = .{ .kind = case.kind, .path = "shell" };
        try std.testing.expectEqual(case.registered, searchToolsRegistered());
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const defs = try toToolDefinitionsFull(arena.allocator(), null, null);
        for (SEARCH_TOOLS) |name| {
            try std.testing.expectEqual(case.registered, getTool(name) != null);
            try std.testing.expectEqual(case.registered, resolveToolNameExact(&ctx, name) != null);
            var advertised = false;
            for (defs) |def| advertised = advertised or std.mem.eql(u8, def.name, name);
            try std.testing.expectEqual(case.registered, advertised);
            if (!case.registered) try std.testing.expectError(error.UnknownTool, dispatch(&ctx, name, "{\"pattern\":\"x\"}"));
        }
    }
    shell.test_bash_tool_override = .{ .kind = .powershell, .path = "pwsh" };
    toolchain.test_ripgrep_override = false;
    try std.testing.expect(!searchToolsRegistered());
    for (SEARCH_TOOLS) |name| try std.testing.expect(getTool(name) == null);
}

test "resolveToolNameExact: 大小写/分隔归一化命中真工具" {
    var ctx = ToolContext.simple(std.testing.allocator);
    // 小写、全大写、连字符/空格 → 归一化命中(无损等价变换)。
    try std.testing.expectEqualStrings("Read", resolveToolNameExact(&ctx, "read").?);
    try std.testing.expectEqualStrings("Read", resolveToolNameExact(&ctx, "READ").?);
    try std.testing.expectEqualStrings("Bash", resolveToolNameExact(&ctx, "bash").?);
}

test "resolveToolNameExact: 剥 _tool 尾缀" {
    var ctx = ToolContext.simple(std.testing.allocator);
    // "bash_tool"/"BashTool" 归一 → "bash_tool" 剥尾 → "bash" == "Bash" 归一。
    try std.testing.expectEqualStrings("Bash", resolveToolNameExact(&ctx, "bash_tool").?);
    try std.testing.expectEqualStrings("Bash", resolveToolNameExact(&ctx, "BashTool").?);
}

test "resolveToolNameExact: 模糊近似**不**自动命中(只归一化,不猜测)" {
    var ctx = ToolContext.simple(std.testing.allocator);
    // "Red" 归一后 ≠ 任何真工具归一名 → exact 返 null(不会静默路由到 Read)。
    try std.testing.expect(resolveToolNameExact(&ctx, "Red") == null);
    try std.testing.expect(resolveToolNameExact(&ctx, "xyzzy_frobnicate") == null);
    try std.testing.expect(resolveToolNameExact(&ctx, "") == null);
}

test "suggestToolName: 模糊近似作建议(≥0.7),差太远返 null" {
    var ctx = ToolContext.simple(std.testing.allocator);
    // "Red" → 建议 "Read"(编辑距离 1/4 = 0.75 ≥ 0.7),但仅供错误提示,不执行。
    try std.testing.expectEqualStrings("Read", suggestToolName(&ctx, "Red").?);
    try std.testing.expect(suggestToolName(&ctx, "xyzzy_frobnicate") == null);
    try std.testing.expect(suggestToolName(&ctx, "") == null);
}

test "dispatch: 确定性归一化幻觉名改派到真工具(端到端)" {
    var ctx = ToolContext.simple(std.testing.allocator);
    ctx.cwd_abs = ".";
    const err = dispatch(&ctx, "read", "{}");
    if (err) |r| {
        var outcome = r;
        outcome.deinit(std.testing.allocator);
    } else |e| {
        try std.testing.expect(e != error.UnknownTool);
    }
}

test "dispatch: 模糊近似名**不**自动执行,仍 UnknownTool(诚实报错留给模型自纠)" {
    // "Wrote"(≈Write,0.8)→ resolveToolNameExact 不中 → UnknownTool(不静默路由到 Write 真跑)。
    var ctx = ToolContext.simple(std.testing.allocator);
    try std.testing.expectError(error.UnknownTool, dispatch(&ctx, "Wrote", "{}"));
}

test "CronCreate tool description states local time with UTC fallback" {
    const def = for (registry) |tool| {
        if (std.mem.eql(u8, tool.name, "CronCreate")) break tool;
    } else return error.MissingCronCreate;
    try std.testing.expect(std.mem.indexOf(u8, def.description, "local time") != null);
    try std.testing.expect(std.mem.indexOf(u8, def.description, "UTC") != null);
    const cron_prop = for (def.input_schema.prop_specs.?) |prop| {
        if (std.mem.eql(u8, prop.name, "cron")) break prop;
    } else return error.MissingCronProp;
    try std.testing.expect(std.mem.indexOf(u8, cron_prop.description, "local time") != null);
    try std.testing.expect(std.mem.indexOf(u8, cron_prop.description, "UTC") != null);
}

test {
    _ = &read_tool;
    _ = &write_tool;
    _ = &edit_tool;
    _ = &@import("tools/file_target.zig");
    _ = &glob_tool;
    _ = &grep_tool;
    _ = &bash_tool;
    _ = &bash_output_tool;
    _ = &kill_shell_tool;
    _ = &monitor_tool;
    _ = &notebook_edit_tool;
    _ = &worktree_tool;
    _ = &mcp_resources_tool;
    _ = &push_notification_tool;
    _ = &cron_tool;
    _ = &web_fetch_tool;
    _ = &ask_user_tool;
    _ = &task_tools;
    _ = &agent_tool;
    _ = &code_map_tool;
    _ = &find_symbol_tool;
    _ = &@import("tools/symbol_provider.zig");
}
